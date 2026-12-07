import AppKit
import CryptoKit
import Foundation
import ImageIO
import Quartz

struct ShelfItem: Identifiable, Equatable {
    enum ItemType: Equatable {
        case file
        case image
        case text
    }

    let id: UUID
    let type: ItemType
    let fileURL: URL?
    let textContent: String?
    let translation: ShelfOCRMetadata?
    let thumbnail: NSImage?
    let thumbnailIsIcon: Bool
    let createdAt: Date
    let pixelSize: CGSize?
    let pageCount: Int?
    let isDirectory: Bool
    /// Recursive total of bytes owned by a directory item. Populated lazily
    /// in the background by `ShelfManager.recomputeFolderSize` because
    /// `URLResourceKey.fileSizeKey` on a directory returns ~0 instead of the
    /// content total. nil for regular files and for
    /// directories whose computation hasn't finished yet.
    let cachedFolderBytes: Int64?
    // Snapshot read at admission/restore or by the existing background sweep.
    // Rendering and sorting never ask the filesystem for the size.
    let cachedFileBytes: Int64?
    let savedBookmark: Data?
    let unavailablePath: String?

    init(
        id: UUID = UUID(),
        type: ItemType,
        fileURL: URL? = nil,
        textContent: String? = nil,
        thumbnail: NSImage? = nil,
        thumbnailIsIcon: Bool = true,
        createdAt: Date = Date(),
        pixelSize: CGSize? = nil,
        pageCount: Int? = nil,
        isDirectory: Bool = false,
        cachedFolderBytes: Int64? = nil,
        cachedFileBytes: Int64? = nil,
        translation: ShelfOCRMetadata? = nil,
        savedBookmark: Data? = nil,
        unavailablePath: String? = nil
    ) {
        self.id = id
        self.type = type
        self.fileURL = fileURL
        self.textContent = textContent
        self.translation = translation
        self.thumbnail = thumbnail
        self.thumbnailIsIcon = thumbnailIsIcon
        self.createdAt = createdAt
        self.pixelSize = pixelSize
        self.pageCount = pageCount
        self.isDirectory = isDirectory
        self.cachedFolderBytes = cachedFolderBytes
        self.cachedFileBytes = cachedFileBytes
        self.savedBookmark = savedBookmark
        self.unavailablePath = unavailablePath
    }

    func refreshingRetention(at date: Date = Date()) -> ShelfItem {
        ShelfItem(id: id, type: type, fileURL: fileURL, textContent: textContent,
                  thumbnail: thumbnail, thumbnailIsIcon: thumbnailIsIcon,
                  createdAt: date, pixelSize: pixelSize, pageCount: pageCount,
                  isDirectory: isDirectory, cachedFolderBytes: cachedFolderBytes,
                  cachedFileBytes: cachedFileBytes, translation: translation, savedBookmark: savedBookmark, unavailablePath: unavailablePath)
    }

    func replacingFileBytes(_ bytes: Int64) -> ShelfItem {
        ShelfItem(id: id, type: type, fileURL: fileURL, textContent: textContent,
                  thumbnail: thumbnail, thumbnailIsIcon: thumbnailIsIcon,
                  createdAt: createdAt, pixelSize: pixelSize, pageCount: pageCount,
                  isDirectory: isDirectory, cachedFolderBytes: cachedFolderBytes,
                  cachedFileBytes: bytes, translation: translation, savedBookmark: savedBookmark, unavailablePath: unavailablePath)
    }

    func replacingThumbnail(_ image: NSImage?, isIcon: Bool) -> ShelfItem {
        ShelfItem(id: id, type: type, fileURL: fileURL, textContent: textContent,
                  thumbnail: image, thumbnailIsIcon: isIcon,
                  createdAt: createdAt, pixelSize: pixelSize, pageCount: pageCount,
                  isDirectory: isDirectory, cachedFolderBytes: cachedFolderBytes,
                  cachedFileBytes: cachedFileBytes, translation: translation, savedBookmark: savedBookmark, unavailablePath: unavailablePath)
    }

    var displayName: String {
        // Text snippets prefer the snippet preview as the visible label, even
        // when they're backed by a temp file (so Open / Reveal-in-Finder can
        // route through the standard file path). Falling back to the temp
        // filename would surface gibberish like "Snippet-1a2b3c4d.txt".
        if type == .text, let text = textContent {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Untitled Text" : String(trimmed.prefix(40))
        }
        if let url = fileURL { return url.lastPathComponent }
        if let unavailablePath { return URL(fileURLWithPath: unavailablePath).lastPathComponent }
        if savedBookmark != nil { return "Unavailable file" }
        if let text = textContent {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Untitled Text" : String(trimmed.prefix(40))
        }
        return "Untitled"
    }

    /// Writes a pasted/dropped text snippet to an opaque `.txt` filename in
    /// private app staging so the snippet has a real backing fileURL. That URL
    /// is what makes "Open" (TextEdit) and "Reveal in Finder" work for text
    /// items — both go through `NSWorkspace` APIs that need a file path. The
    /// content hash makes the path stable across re-pastes of the same text.
    static func writeTextToTemp(_ text: String) -> URL? {
        let data = Data(text.utf8)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        do {
            let url = try ShelfWritableStorage.stagingDirectory().appendingPathComponent("Snippet-\(hash).txt")
            if ShelfWritableStorage.isStagedFile(url), (try? Data(contentsOf: url)) == data {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } else { try ShelfWritableStorage.writePrivate(data, to: url) }
            return url
        } catch {
            NSLog("Shelf: failed to write text snippet to temp: \(error)")
            return nil
        }
    }

    var byteSize: Int64? {
        if isDirectory { return cachedFolderBytes }
        if type == .text, let textContent { return Int64(textContent.utf8.count) }
        return cachedFileBytes
    }

    var displayMeta: String {
        if fileURL == nil && (savedBookmark != nil || unavailablePath != nil) { return "File unavailable • reconnect and reopen DropShelf" }
        if isDirectory {
            if let bytes = cachedFolderBytes {
                return Self.format(bytes: bytes)
            }
            return "Folder"
        }
        switch type {
        case .image:
            let size = byteSize.map { Self.format(bytes: $0) }
            let dims = pixelSize.map { "\(Int($0.width))x\(Int($0.height))" }
            let parts = [size, dims].compactMap { $0?.isEmpty == false ? $0 : nil }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
            return fileURL?.pathExtension.uppercased() ?? ""
        case .file:
            let size = byteSize.map { Self.format(bytes: $0) }
            let pages = pageCount.map { "\($0) page\($0 == 1 ? "" : "s")" }
            let ext = fileURL?.pathExtension.uppercased()
            let detail = pages ?? ext
            let parts = [size, detail].compactMap { $0?.isEmpty == false ? $0 : nil }
            return parts.joined(separator: " · ")
        case .text:
            let chars = textContent?.count ?? 0
            return translation?.label ?? "Text · \(chars) chars"
        }
    }

    /// Reads pixel dimensions from an image file's metadata (no pixel decode).
    /// Works for RAW formats (CR2/NEF/ARW/DNG) too, via ImageIO.
    static func readImagePixelSize(url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let size = ImageActions.orientedSize(of: src) else { return nil }
        return CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
    }

    static func readPDFPageCount(url: URL) -> Int? {
        guard let doc = CGPDFDocument(url as CFURL) else { return nil }
        let count = doc.numberOfPages
        return count > 0 ? count : nil
    }

    static func format(bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }
}
