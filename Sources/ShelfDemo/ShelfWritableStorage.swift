import Foundation
import Darwin

enum ShelfWritableStorage {
    static func stagingDirectory() throws -> URL {
        let folder = ShelfDataLocation.root.appendingPathComponent("Staged", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteInvalidFileName) }
        let permissions = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
        if permissions?.intValue != 0o700 { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        return folder
    }
    // Create a private sibling before atomically replacing an app-owned file.
    static func writePrivate(_ data: Data, to url: URL, synchronize: Bool = false) throws {
        let fm = FileManager.default
        let temp = temporarySibling(of: url)
        // O_EXCL prevents opening/replacing an existing entry, including a
        // symlink. The file is private before the first byte is written.
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? fm.removeItem(at: temp) }
        try handle.write(contentsOf: data)
        // Do not replace a committed database until the new bytes have been flushed.
        if synchronize, Darwin.fsync(fd) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try handle.close()
        guard Darwin.rename(temp.path, url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    static func isStagedFile(_ url: URL) -> Bool {
        guard let folder = try? stagingDirectory(),
              url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    static func newFolder(_ category: String) throws -> URL {
        let fm = FileManager.default
        let folder = ShelfDataLocation.root.appendingPathComponent(category, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }
}


enum ShelfOutputDestination: String, CaseIterable, Sendable {
    case shelf = "Current Shelf"
    case downloads = "Downloads"
    case folder = "Choose Folder…"

    func directory(chosen: URL?) throws -> URL {
        switch self {
        case .shelf: return try ShelfWritableStorage.newFolder("Output")
        case .downloads:
            return try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        case .folder:
            guard let chosen else {
                throw NSError(domain: "DropShelf.Output", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose an output folder first."])
            }
            return chosen
        }
    }
}

extension ShelfWritableStorage {
    // Always create the temporary file alongside the final output. A move on
    // the same volume commits it without replacing an existing user file.
    static func temporarySibling(of destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(".DropShelf-\(UUID().uuidString).partial")
    }

    static func commit(_ data: Data, to destination: URL) throws {
        let temporary = temporarySibling(of: destination)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}
