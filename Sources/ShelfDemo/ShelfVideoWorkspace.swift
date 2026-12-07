import Foundation
import Darwin

/// Only files created by the editor in this private, versioned workspace are disposable.
/// A lease protects concurrent editors (including Beta) and surviving processes.
final class ShelfVideoWorkspace: @unchecked Sendable {
    let folder: URL
    private let fd: Int32
    private static let marker = ".dropshelf-video-workspace-v1"
    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("DropShelf-VideoScratch-v1", isDirectory: true)
    }
    private static func directory(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return v.isDirectory == true && v.isSymbolicLink != true
    }
    private static func regular(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return v.isRegularFile == true && v.isSymbolicLink != true
    }
    init(root: URL = ShelfVideoWorkspace.root) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.directory(root) else { throw CocoaError(.fileWriteInvalidFileName) }
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let lock = dir.appendingPathComponent(Self.marker)
        let handle = Darwin.open(lock.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard handle >= 0 else { try? fm.removeItem(at: dir); throw CocoaError(.fileWriteUnknown) }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(handle); try? fm.removeItem(at: dir); throw CocoaError(.fileWriteUnknown)
        }
        folder = dir; fd = handle
    }
    deinit { Darwin.close(fd) }
    func output(_ ext: String) -> URL {
        folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }
    func owns(_ url: URL) -> Bool {
        url.isFileURL && url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL && Self.regular(url)
    }
    /// Caller has drained its tasks. If recovery failed, remove the marker instead;
    /// no future automatic sweep can delete that workspace.
    func finish(preserve: Bool) {
        if preserve { try? FileManager.default.removeItem(at: folder.appendingPathComponent(Self.marker)) }
        else if Self.directory(folder) { try? FileManager.default.removeItem(at: folder) }
    }
    /// No recursion into unrelated roots, no symlink traversal, no deletion by age alone.
    static func cleanAbandoned(root: URL = ShelfVideoWorkspace.root, now: Date = Date(), grace: TimeInterval = 24*60*60) {
        guard directory(root), let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for dir in children where UUID(uuidString: dir.lastPathComponent) != nil && directory(dir) {
            let lock = dir.appendingPathComponent(marker)
            guard regular(lock), let modified = try? lock.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) >= grace else { continue }
            let handle = Darwin.open(lock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            guard handle >= 0 else { continue }
            if flock(handle, LOCK_EX | LOCK_NB) == 0 {
                // Recheck ownership after taking the lease. Preserved folders have no marker.
                if directory(dir), regular(lock) { try? FileManager.default.removeItem(at: dir) }
            }
            Darwin.close(handle)
        }
    }
}

/// A committed recovery JSON is the authority for saved media. Only copies made
/// by the current session may be retired; unknown/legacy assets are never candidates.
enum ShelfVideoRecoveryCleanup {
    static func unused(owned: Set<URL>, referenced: Set<URL>, folder: URL) -> Set<URL> {
        let base = folder.standardizedFileURL
        let protected = Set(referenced.map { $0.standardizedFileURL.resolvingSymlinksInPath() })
        return Set(owned.filter { url in
            guard url.isFileURL, url.deletingLastPathComponent().standardizedFileURL == base,
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  v.isRegularFile == true, v.isSymbolicLink != true else { return false }
            return !protected.contains(url.standardizedFileURL.resolvingSymlinksInPath())
        })
    }
}
