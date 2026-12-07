import Foundation

/// Finder-style "(1), (2), ..." suffix resolver. Stateless; only reads
/// the filesystem to test for existence.
enum UniqueDestination {
    static func url(preferred: URL, fileManager: FileManager = .default) -> URL {
        guard fileManager.fileExists(atPath: preferred.path) else { return preferred }
        let dir = preferred.deletingLastPathComponent()
        let ext = preferred.pathExtension
        let stem = preferred.deletingPathExtension().lastPathComponent
        var i = 1
        while true {
            let withSuffix = "\(stem) (\(i))"
            var candidate = dir.appendingPathComponent(withSuffix)
            if !ext.isEmpty { candidate.appendPathExtension(ext) }
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            i += 1
        }
    }
}

/// Filename components only; never interpret an editable name as a path.
enum ActionOutputName {
    static func trimmed(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func isValid(_ name: String, allowEmpty: Bool = false) -> Bool {
        let value = trimmed(name)
        if value.isEmpty { return allowEmpty }
        return !value.hasPrefix(".") && !value.contains("/") && !value.contains(":") &&
            !value.contains("\\") && value.utf8.count <= 200 &&
            value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
    static func stem(_ name: String, extension ext: String) -> String {
        let value = trimmed(name)
        let suffix = "." + ext
        if !ext.isEmpty, value.lowercased().hasSuffix(suffix.lowercased()) {
            return String(value.dropLast(suffix.count))
        }
        return value
    }
    static func requested(_ name: String, index: Int, count: Int) -> String? {
        let value = trimmed(name)
        guard !value.isEmpty else { return nil }
        return count > 1 ? value + "-\(index + 1)" : value
    }
    static func destination(folder: URL, name: String?, fallback: String, extension ext: String) throws -> URL {
        let base = name.map { stem($0, extension: ext) } ?? fallback
        guard isValid(base) else { throw CocoaError(.fileWriteInvalidFileName) }
        return UniqueDestination.url(preferred: folder.appendingPathComponent(base).appendingPathExtension(ext))
    }
    static func rename(_ file: URL, to name: String) throws -> URL {
        let base = stem(name, extension: file.pathExtension)
        guard isValid(base) else { throw CocoaError(.fileWriteInvalidFileName) }
        let preferred = file.deletingLastPathComponent().appendingPathComponent(base).appendingPathExtension(file.pathExtension)
        if preferred.standardizedFileURL == file.standardizedFileURL { return file }
        let destination = UniqueDestination.url(preferred: preferred)
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }
}
