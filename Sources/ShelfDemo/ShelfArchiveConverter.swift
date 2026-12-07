import Foundation
import ArchiveBridge

// Compound extensions are matched before single-file stream extensions.
enum ShelfArchiveFormat: String, CaseIterable, Sendable {
    case zip, sevenZip = "7z", tar, tarGzip = "tar.gz", tarBzip = "tar.bz2", tarXz = "tar.xz", tarZstd = "tar.zst"
    case gzip = "gz", bzip = "bz2", xz, zstd = "zst", dmg
    var label: String { rawValue.uppercased() }
    static let suffixes = ["tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tar.bz", "tgz", "tbz2", "tbz", "txz", "tzst", "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "zst", "app", "dmg", "pkg", "xip", "ipa", "apk", "aab", "iso", "deb", "rpm"]
    static func suffix(_ url: URL) -> String? {
        suffixes.first { url.lastPathComponent.lowercased().hasSuffix("." + $0) }
    }
    static func stem(_ url: URL) -> String {
        guard let ext = suffix(url) else { return url.deletingPathExtension().lastPathComponent }
        let name = String(url.lastPathComponent.dropLast(ext.count + 1))
        return ActionOutputName.isValid(name) ? name : "Archive"
    }
    static func eligible(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.count <= 16 && urls.allSatisfy { url in
            guard let ext = suffix(url), let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]), values.isSymbolicLink != true else { return false }
            return ext == "app" ? values.isDirectory == true : values.isRegularFile == true
        }
    }
    static func canExtract(_ urls: [URL]) -> Bool {
        eligible(urls) && urls.allSatisfy { suffix($0) != "app" }
    }
    static func isContainerOnly(_ url: URL) -> Bool {
        guard let ext = suffix(url) else { return false }
        return ["pkg", "xip"].contains(ext)
    }
    static func rawName(_ url: URL) -> String? {
        guard let ext = suffix(url), ["gz", "bz2", "xz", "zst"].contains(ext) else { return nil }
        return stem(url)
    }
}

enum ShelfArchiveOperation: Equatable, Sendable { case extract, convert }

final class ShelfArchiveCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func check() throws { if isCancelled() { throw CancellationError() } }
}

struct ShelfArchiveResult: Sendable {
    let committed: URL
    let shelfItems: [URL]
}

enum ShelfArchiveConverter {
    private static func failure(_ message: String) -> NSError {
        NSError(domain: "DropShelf.Archive", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private static func bridgeError(_ buffer: [CChar]) -> String {
        buffer.withUnsafeBufferPointer { ptr in
            guard let address = ptr.baseAddress else { return "Archive operation failed." }
            return String(validatingUTF8: address) ?? "Archive operation failed."
        }
    }
    private static let callback: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { context in
        guard let context else { return 0 }
        return Unmanaged<ShelfArchiveCancellation>.fromOpaque(context).takeUnretainedValue().isCancelled() ? 1 : 0
    }
    private static func uniqueArchive(folder: URL, base: String, format: ShelfArchiveFormat) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(base + "." + format.rawValue)
        var number = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) (\(number)).\(format.rawValue)")
            number += 1
        }
        return candidate
    }
    private static func extract(_ source: URL, into tree: URL, raw: String, cancellation: ShelfArchiveCancellation) throws {
        var message = [CChar](repeating: 0, count: 2048)
        let context = Unmanaged.passUnretained(cancellation).toOpaque()
        let status = ds_archive_extract(source.path, tree.path, raw, callback, context, &message, 2048)
        try cancellation.check()
        guard status == 0 else { throw failure("\(source.lastPathComponent): \(bridgeError(message))") }
    }
    private static func expandDebian(_ tree: URL, cancellation: ShelfArchiveCancellation) throws {
        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(at: tree, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        let allowed = ["", ".gz", ".bz2", ".xz", ".zst", ".lzma"]
        guard entries.contains(where: { $0.lastPathComponent == "debian-binary" }) else { throw failure("Invalid Debian package.") }
        for (prefix, output) in [("data.tar", "Payload"), ("control.tar", "Control")] {
            let matches = entries.filter { entry in allowed.contains { entry.lastPathComponent == prefix + $0 } }
            guard matches.count == 1, let input = matches.first,
                  let values = try? input.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), values.isRegularFile == true, values.isSymbolicLink != true else {
                throw failure("Debian package is missing a supported \(prefix) member.")
            }
            let destination = tree.appendingPathComponent(output, isDirectory: true)
            try fm.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try extract(input, into: destination, raw: "", cancellation: cancellation)
            try fm.removeItem(at: input)
        }
    }
    private static func copyQuarantine(_ source: URL, to output: URL) throws -> Bool {
        var message = [CChar](repeating: 0, count: 2048)
        let status = ds_archive_copy_quarantine(source.path, output.path, &message, 2048)
        guard status >= 0 else { throw failure(bridgeError(message)) }
        return status == 1
    }
    private static func quarantineTree(_ source: URL, tree: URL, cancellation: ShelfArchiveCancellation) throws {
        guard try copyQuarantine(source, to: tree) else { return }
        var traversalError: Error?
        guard let entries = FileManager.default.enumerator(at: tree, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [], errorHandler: { _, error in traversalError = error; return false }) else { throw failure("Cannot inspect extracted files.") }
        for case let item as URL in entries {
            try cancellation.check()
            if try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { entries.skipDescendants(); continue }
            _ = try copyQuarantine(source, to: item)
        }
        if let traversalError { throw traversalError }
    }
    static func run(urls: [URL], operation: ShelfArchiveOperation, format: ShelfArchiveFormat,
                    name: String, folder: URL, cancellation: ShelfArchiveCancellation) throws -> ShelfArchiveResult {
        guard ShelfArchiveFormat.eligible(urls), (operation == .convert || ShelfArchiveFormat.canExtract(urls)), ActionOutputName.isValid(name) else { throw failure("Select up to 16 supported archives and enter a valid output name.") }
        let fm = FileManager.default
        let destinationPath = folder.resolvingSymlinksInPath().standardizedFileURL.path
        for source in urls where ShelfArchiveFormat.suffix(source) == "app" {
            let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
            guard destinationPath != sourcePath, !destinationPath.hasPrefix(sourcePath + "/") else { throw failure("Choose an output folder outside the selected application.") }
        }
        let staging = folder.appendingPathComponent(".DropShelf-Archive-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let results = staging.appendingPathComponent("Results", isDirectory: true)
        try fm.createDirectory(at: results, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let context = Unmanaged.passUnretained(cancellation).toOpaque()
        var produced: [URL] = []
        for (index, source) in urls.enumerated() {
            try cancellation.check()
            let base = urls.count == 1 ? (operation == .convert ? ActionOutputName.stem(name, extension: format.rawValue) : ActionOutputName.trimmed(name)) : ShelfArchiveFormat.stem(source)
            guard ActionOutputName.isValid(base) else { throw failure("Invalid output name.") }
            let tree = operation == .extract ? UniqueDestination.url(preferred: results.appendingPathComponent(base, isDirectory: true)) : staging.appendingPathComponent("Tree-\(index)", isDirectory: true)
            try fm.createDirectory(at: tree, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let raw = ShelfArchiveFormat.rawName(source) ?? ""
            switch ShelfArchiveFormat.suffix(source) {
            case "app": try ShelfApplicationPackages.copyApplication(source, to: tree, cancellation: cancellation)
            case "dmg": try ShelfApplicationPackages.extractDiskImage(source, to: tree, cancellation: cancellation)
            default:
                try extract(source, into: tree, raw: raw, cancellation: cancellation)
                if ShelfArchiveFormat.suffix(source) == "deb" { try expandDebian(tree, cancellation: cancellation) }
            }
            if operation == .extract {
                try quarantineTree(source, tree: tree, cancellation: cancellation)
                produced.append(tree); continue
            }
            let target = uniqueArchive(folder: results, base: base, format: format)
            var message = [CChar](repeating: 0, count: 2048)
            if format == .dmg {
                try ShelfApplicationPackages.createDiskImage(from: tree, to: target, cancellation: cancellation)
            } else {
                let packed = ds_archive_pack(tree.path, target.path, format.rawValue, callback, context, &message, 2048)
                try cancellation.check()
                guard packed == 0 else { throw failure("\(source.lastPathComponent): \(bridgeError(message))") }
            }
            _ = try copyQuarantine(source, to: target)
            produced.append(target)
            try fm.removeItem(at: tree)
        }
        try cancellation.check()
        // Publish only a completed file or directory. A batch commits as one
        // directory, so a failing later archive never leaves partial results.
        let publish = urls.count == 1 ? produced[0] : results
        let preferred = folder.appendingPathComponent(urls.count == 1 ? publish.lastPathComponent : ActionOutputName.trimmed(name))
        let final: URL
        if operation == .convert && urls.count == 1 {
            let basename = String(publish.lastPathComponent.dropLast(format.rawValue.count + 1))
            final = uniqueArchive(folder: folder, base: basename, format: format)
        } else { final = UniqueDestination.url(preferred: preferred) }
        // Inspect before the commit: if enumeration fails, no output is published.
        var relativeNames: [String] = []
        if urls.count > 1 || operation == .extract {
            let children = try fm.contentsOfDirectory(at: publish, includingPropertiesForKeys: nil, options: [])
            if !children.isEmpty && children.count <= 100 && !children.contains(where: { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true }) { relativeNames = children.map(\.lastPathComponent).sorted() }
        }
        try cancellation.check()
        try fm.moveItem(at: publish, to: final)
        return ShelfArchiveResult(committed: final, shelfItems: relativeNames.isEmpty ? [final] : relativeNames.map { final.appendingPathComponent($0) })
    }
}
