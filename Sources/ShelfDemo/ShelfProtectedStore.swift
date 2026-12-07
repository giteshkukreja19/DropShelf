import Foundation
import Darwin

/// Versioned, separate encrypted database. Older builds cannot overwrite its
/// filename. Legacy plaintext is removed only after a verified encrypted commit.
/// Both files may coexist after an interruption; never choose between divergent
/// copies automatically. All callers run on the main actor, under the app lock.
@MainActor struct ShelfProtectedStore {
    enum Failure: LocalizedError {
        case conflictingCopies, invalidFile, verificationFailed
        var errorDescription: String? {
            switch self {
            case .conflictingCopies: return "Encrypted and older database copies differ. Both have been preserved. Do not use an older DropShelf build with this data directory."
            case .invalidFile: return "A database path is not a regular file. No data was changed."
            case .verificationFailed: return "Encrypted database verification failed. The previous data has been preserved."
            }
        }
    }
    let legacyURL: URL
    let seal: (Data, Bool) throws -> Data
    let open: (Data) throws -> Data
    var encryptedURL: URL { legacyURL.appendingPathExtension("sealed-v1") }

    // Distinguish an absent file from unreadable files and reject symlinks,
    // directories and special files rather than treating them as empty stores.
    private func readFile(_ url: URL) throws -> Data? {
        var info = stat()
        if Darwin.lstat(url.path, &info) != 0 {
            let code = errno
            if code == ENOENT {
                // A missing database is valid only inside an available directory.
                // In particular, a disconnected custom drive is not an empty store.
                let values = try url.deletingLastPathComponent().resourceValues(forKeys: [.isDirectoryKey])
                guard values.isDirectory == true else { throw Failure.invalidFile }
                return nil
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw Failure.invalidFile }
        return try Data(contentsOf: url)
    }

    private func synchronizeEncryptedFile() throws {
        let fd = Darwin.open(encryptedURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        guard Darwin.fsync(fd) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let parent = Darwin.open(encryptedURL.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(parent) }
        guard Darwin.fsync(parent) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    private func removeLegacy(matching data: Data) throws {
        guard let current = try readFile(legacyURL) else { return }
        guard current == data else { throw Failure.conflictingCopies }
        try synchronizeEncryptedFile()
        try FileManager.default.removeItem(at: legacyURL)
    }

    func read<Value>(decode: (Data) throws -> Value) throws -> Value? {
        let legacy = try readFile(legacyURL)
        if let sealed = try readFile(encryptedURL) {
            let plaintext = try open(sealed)
            let value = try decode(plaintext)
            if let legacy {
                guard legacy == plaintext else { throw Failure.conflictingCopies }
                try removeLegacy(matching: plaintext)
            }
            return value
        }
        guard let legacy else { return nil }
        let value = try decode(legacy) // Never migrate invalid or unsupported data.
        let envelope = try seal(legacy, true)
        guard try readFile(encryptedURL) == nil else { throw Failure.conflictingCopies }
        try ShelfWritableStorage.writePrivate(envelope, to: encryptedURL, synchronize: true)
        guard let stored = try readFile(encryptedURL), try open(stored) == legacy else { throw Failure.verificationFailed }
        try removeLegacy(matching: legacy)
        return value
    }

    func write(_ plaintext: Data) throws {
        // An older build may have recreated the old file. Do not discard it.
        guard try readFile(legacyURL) == nil else { throw Failure.conflictingCopies }
        let previous = try readFile(encryptedURL)
        if let previous {
            // Authentication still runs even when the incoming snapshot is unchanged.
            // Skip encryption, disk writes and fsync for identical private data only.
            let decoded = try open(previous)
            let mode = try FileManager.default.attributesOfItem(atPath: encryptedURL.path)[.posixPermissions] as? NSNumber
            if decoded == plaintext, mode?.intValue == 0o600 { return }
        }
        let envelope = try seal(plaintext, previous == nil)
        guard try open(envelope) == plaintext else { throw Failure.verificationFailed }
        try ShelfWritableStorage.writePrivate(envelope, to: encryptedURL, synchronize: true)
    }
}
