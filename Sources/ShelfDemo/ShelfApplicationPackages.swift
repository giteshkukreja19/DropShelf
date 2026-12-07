import Foundation

/// Native package operations. Never installs, opens or executes extracted software.
enum ShelfApplicationPackages {
    private static let maxBytes: UInt64 = 128 * 1024 * 1024 * 1024
    private static let reserve: UInt64 = 512 * 1024 * 1024
    private static func failure(_ message: String) -> NSError {
        NSError(domain: "DropShelf.Package", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    // Do not permit symlink chains to ascend outside the copied tree. Typical
    // framework Versions/Current links use simple relative targets.
    static func safeLink(_ target: String) -> Bool {
        guard !target.hasPrefix("/"), !target.isEmpty, !target.contains("\\"), !target.contains(":"),
              !target.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        let components = target.split(separator: "/")
        return !components.contains("..") && components.contains(where: { $0 != "." })
    }
    private static func capacity(_ folder: URL, needed: UInt64) throws {
        guard needed <= maxBytes else { throw failure("Package exceeds the 128 GiB expanded size limit.") }
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        guard let available = values.volumeAvailableCapacity, available >= 0, UInt64(available) >= needed + reserve else {
            throw failure("Not enough free disk space (512 MiB reserve).")
        }
    }
    private static let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .isVolumeKey]
    private static func inspect(_ url: URL, bytes: inout UInt64, count: inout Int, sanitize: Bool) throws -> Bool {
        let values = try url.resourceValues(forKeys: keys)
        count += 1
        guard count <= 500_000 else { throw failure("Package contains too many entries.") }
        if values.isSymbolicLink == true {
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            guard safeLink(target) else { throw failure("Unsafe symbolic link: \(url.lastPathComponent)") }
            return false
        }
        guard values.isVolume != true else { throw failure("Nested mounted volumes are not supported.") }
        if sanitize {
            let fm = FileManager.default
            let attrs = try fm.attributesOfItem(atPath: url.path)
            if let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue, mode & 0o7000 != 0 {
                try fm.setAttributes([.posixPermissions: mode & 0o777], ofItemAtPath: url.path)
            }
        }
        if values.isDirectory == true { return true }
        guard values.isRegularFile == true, let size = values.fileSize, size >= 0 else { throw failure("Unsupported package entry.") }
        let n = UInt64(size)
        guard n <= maxBytes - bytes else { throw failure("Package exceeds the 128 GiB expanded size limit.") }
        bytes += n
        return false
    }
    private static func treeSize(_ roots: [URL], cancellation: ShelfArchiveCancellation, sanitize: Bool = false) throws -> UInt64 {
        let fm = FileManager.default
        var count = 0, bytes: UInt64 = 0
        for root in roots {
            try cancellation.check()
            if try inspect(root, bytes: &bytes, count: &count, sanitize: sanitize) {
                var enumerationError: Error?
                guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, error in enumerationError = error; return false }) else { throw failure("Cannot inspect package.") }
                for case let child as URL in enumerator {
                    try cancellation.check()
                    if try !inspect(child, bytes: &bytes, count: &count, sanitize: sanitize) { enumerator.skipDescendants() }
                }
                if let enumerationError { throw enumerationError }
            }
        }
        return bytes
    }
    private static func copy(_ roots: [URL], to tree: URL, cancellation: ShelfArchiveCancellation) throws {
        let fm = FileManager.default
        let size = try treeSize(roots, cancellation: cancellation)
        try capacity(tree, needed: size)
        for root in roots {
            try cancellation.check()
            // FileManager copies bundles and symlinks as filesystem objects;
            // it does not execute them. Do not recurse through symlinks here.
            try fm.copyItem(at: root, to: tree.appendingPathComponent(root.lastPathComponent))
            try cancellation.check()
        }
        // Recheck the private copy before publishing/repacking.
        let children = try fm.contentsOfDirectory(at: tree, includingPropertiesForKeys: nil)
        _ = try treeSize(children, cancellation: cancellation, sanitize: true)
    }
    static func copyApplication(_ source: URL, to tree: URL, cancellation: ShelfArchiveCancellation) throws {
        let actual = source.resolvingSymlinksInPath().standardizedFileURL.path
        let target = tree.resolvingSymlinksInPath().standardizedFileURL.path
        guard target != actual, !target.hasPrefix(actual + "/") else { throw failure("Choose a destination outside the application bundle.") }
        try copy([source], to: tree, cancellation: cancellation)
    }
    #if os(macOS)
    /// Use absolute system executable and argument arrays; never invoke a shell.
    /// Attach/detach are allowed to finish so cancellation cannot leak a mount.
    private static func diskImage(_ args: [String], output: URL? = nil, cancellation: ShelfArchiveCancellation? = nil) throws {
        let fm = FileManager.default
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var handle: FileHandle?
        if let output {
            guard fm.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw failure("Cannot create disk image log.") }
            handle = try FileHandle(forWritingTo: output)
        }
        defer { try? handle?.close() }
        process.standardOutput = handle ?? FileHandle.nullDevice
        try process.run()
        if let cancellation {
            while process.isRunning {
                if cancellation.isCancelled() { process.terminate(); break }
                Thread.sleep(forTimeInterval: 0.10)
            }
        }
        process.waitUntilExit()
        try cancellation?.check()
        guard process.terminationStatus == 0 else { throw failure("Disk image operation failed (\(process.terminationStatus)). Encrypted or unsupported images may require other tools.") }
    }
    static func extractDiskImage(_ source: URL, to tree: URL, cancellation: ShelfArchiveCancellation) throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("DropShelf-DMG-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let mount = scratch.appendingPathComponent("Mount", isDirectory: true)
        let plist = scratch.appendingPathComponent("attach.plist")
        var attached = false
        var device: String?
        defer {
            // Never recursively remove a directory that might still be mounted.
            if !attached { try? fm.removeItem(at: scratch) }
        }
        try fm.createDirectory(at: mount, withIntermediateDirectories: false)
        try cancellation.check()
        // Mark as possibly mounted before attach; even a failed command can
        // leave a mount. The cleanup path always attempts a detach.
        attached = true
        var workError: Error?
        do {
            try diskImage(["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, "-plist", source.path], output: plist)
            let object = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), options: [], format: nil)
            guard let dictionary = object as? [String: Any], let entities = dictionary["system-entities"] as? [[String: Any]] else { throw failure("Cannot identify mounted disk image.") }
            let rootDevice = entities.compactMap { $0["dev-entry"] as? String }.first { $0.range(of: "^/dev/disk[0-9]+$", options: .regularExpression) != nil }
            device = rootDevice
            let mounts = entities.compactMap { $0["mount-point"] as? String }
            guard mounts.count == 1, URL(fileURLWithPath: mounts[0]).resolvingSymlinksInPath().standardizedFileURL.path == mount.resolvingSymlinksInPath().standardizedFileURL.path else { throw failure("Only single-volume disk images are supported.") }
            try cancellation.check()
            let ignored: Set<String> = [".DS_Store", ".Trashes", ".fseventsd", ".Spotlight-V100"]
            let entries = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: Array(keys)).filter { url in
                if ignored.contains(url.lastPathComponent) { return false }
                // Standard drag-install DMGs contain a shortcut to Applications.
                if url.lastPathComponent == "Applications", (try? fm.destinationOfSymbolicLink(atPath: url.path)) == "/Applications" { return false }
                return true
            }
            try copy(entries, to: tree, cancellation: cancellation)
        } catch { workError = error }
        do {
            try diskImage(["detach", device ?? mount.path])
            attached = false
        } catch {
            // If attach never succeeded, the empty directory is not a volume.
            if device == nil, (try? mount.resourceValues(forKeys: [.isVolumeKey]).isVolume) == false { attached = false }
            else { throw failure("Could not eject the disk image. Eject it in Finder before retrying. Mount: \(mount.path)") }
        }
        if let workError { throw workError }
        try cancellation.check()
    }
    static func createDiskImage(from tree: URL, to output: URL, cancellation: ShelfArchiveCancellation) throws {
        let fm = FileManager.default
        let roots = try fm.contentsOfDirectory(at: tree, includingPropertiesForKeys: nil)
        let size = try treeSize(roots, cancellation: cancellation)
        // Conservative preflight; hdiutil may allocate a temporary image.
        try capacity(output.deletingLastPathComponent(), needed: size)
        try cancellation.check()
        guard !fm.fileExists(atPath: output.path) else { throw CocoaError(.fileWriteFileExists) }
        try diskImage(["create", "-srcfolder", tree.path, "-format", "UDZO", "-volname", "DropShelf", output.path], cancellation: cancellation)
    }
    #else
    static func extractDiskImage(_ source: URL, to tree: URL, cancellation: ShelfArchiveCancellation) throws { throw failure("Disk images require macOS.") }
    static func createDiskImage(from tree: URL, to output: URL, cancellation: ShelfArchiveCancellation) throws { throw failure("Disk images require macOS.") }
    #endif
}
