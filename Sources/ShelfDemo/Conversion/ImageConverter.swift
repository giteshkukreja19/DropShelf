import Foundation
import ShelfMediaCore
import ImageIO
import UniformTypeIdentifiers

/// Synchronous ImageIO-backed converter. Designed to be called from a
/// background queue (the service handles dispatch).
enum ImageConverter {
    /// Convert `source` to `target`. Writes next to the source; falls back
    /// to `~/Library/Caches/DropShelf/Converted` if the source dir refuses
    /// writes. Atomic: writes to a sibling `<name>.partXXXX.<ext>` and
    /// renames into place on success.
    @discardableResult
    static func convert(
        source: URL,
        target: ConversionTarget,
        fileManager: FileManager = .default,
        control: ShelfMediaWorkerClient.Control = .init()
    ) throws -> URL {
        guard target != .mp4 else {
            preconditionFailure("ImageConverter cannot produce mp4")
        }
        guard fileManager.fileExists(atPath: source.path) else {
            throw ConversionError.sourceMissing
        }
        let finalDestination = try resolveDestination(
            for: source, target: target, fileManager: fileManager
        )

        // Create a private staging directory on the destination volume. Only
        // this job owns it. The final move remains in the parent process.
        try control.check()
        let staging = finalDestination.deletingLastPathComponent()
            .appendingPathComponent(".DropShelf-Image-" + UUID().uuidString, isDirectory: true)
        do { try fileManager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { throw ConversionError.destinationUnwritable }
        defer { try? fileManager.removeItem(at: staging) }
        let tempURL = staging.appendingPathComponent("result").appendingPathExtension(target.fileExtension)
        let request = MediaWorkerRequest.image(source: source, destination: tempURL, format: target.rawValue)
        var response: MediaWorkerReply?
        do { response = try ShelfMediaWorkerClient.run(request, control: control) }
        catch is CancellationError { throw ConversionError.cancelled }
        catch ShelfMediaWorkerClient.Failure.launch(_) { response = nil }
        catch { throw ConversionError.encodingFailed(reason: error.localizedDescription) }
        // In-process fallback for dev/tests and permission differences. Remove
        // only our own unique staging output before retrying.
        if response == nil || response?.status == .sourceMissing || response?.status == .sourceUnreadable || response?.status == .destinationUnwritable {
            try? fileManager.removeItem(at: tempURL)
            try control.check()
            response = MediaOperations.perform(request)
        }
        guard let reply = response else { throw ConversionError.encodingFailed(reason: "No media result.") }
        switch reply.status {
        case .success:
            guard let values = try? tempURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { throw ConversionError.destinationUnwritable }
        case .sourceMissing: throw ConversionError.sourceMissing
        case .sourceUnreadable: throw ConversionError.sourceUnreadable
        case .destinationUnwritable: throw ConversionError.destinationUnwritable
        default: throw ConversionError.encodingFailed(reason: reply.reason ?? "Image encoder failed.")
        }
        try control.check()
        do {
            try fileManager.moveItem(at: tempURL, to: finalDestination)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw ConversionError.destinationUnwritable
        }
        return finalDestination
    }

    // MARK: - Internals

    private static func resolveDestination(
        for source: URL,
        target: ConversionTarget,
        fileManager: FileManager
    ) throws -> URL {
        let stem = source.deletingPathExtension().lastPathComponent
        let preferred = source
            .deletingLastPathComponent()
            .appendingPathComponent(stem)
            .appendingPathExtension(target.fileExtension)
        let candidate = UniqueDestination.url(preferred: preferred, fileManager: fileManager)

        // Probe writability empirically: try to create an empty placeholder.
        // If that fails with a permission-class error, redirect to the
        // fallback cache dir.
        if canCreateFile(at: candidate, fileManager: fileManager) {
            return candidate
        }
        return try fallbackDestination(stem: stem, target: target, fileManager: fileManager)
    }

    private static func canCreateFile(at url: URL, fileManager: FileManager) -> Bool {
        let probe = url
            .deletingPathExtension()
            .appendingPathExtension("probe\(UUID().uuidString.prefix(6))")
        do {
            try Data().write(to: probe)
            try? fileManager.removeItem(at: probe)
            return true
        } catch let error as NSError {
            // EACCES (13), EPERM (1), EROFS (30) → not writable.
            let writeFailures: Set<Int> = [1, 13, 30]
            if writeFailures.contains(error.code) { return false }
            // Some other failure (e.g., parent dir doesn't exist) — also bail.
            return false
        }
    }

    private static func fallbackDestination(
        stem: String,
        target: ConversionTarget,
        fileManager: FileManager
    ) throws -> URL {
        let cache = try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("DropShelf/Converted", isDirectory: true)

        try fileManager.createDirectory(
            at: cache, withIntermediateDirectories: true
        )

        let preferred = cache
            .appendingPathComponent(stem)
            .appendingPathExtension(target.fileExtension)
        return UniqueDestination.url(preferred: preferred, fileManager: fileManager)
    }
}
