import AppKit
import Foundation

private struct PersistedShelfItem: Codable {
    let id: UUID
    let type: String          // "file" | "image" | "text"
    let bookmark: Data?
    let text: String?
    let translation: ShelfOCRMetadata?
    let createdAt: Date
    var path: String? = nil
}

private struct PersistedShelf: Codable {
    let id: UUID
    let createdAt: Date
    let items: [PersistedShelfItem]
    // Added in v3 — optional so v2 payloads decode cleanly.
    let name: String?
    let pinned: Bool?
    let accent: ShelfAccent?
}

private struct PersistedStore: Codable {
    let version: Int
    let shelves: [PersistedShelf]
    let currentShelfID: UUID?
}

struct ShelfStoreContents {
    let shelves: [Shelf]
    let currentShelfID: UUID?
}

@MainActor final class ShelfStore {
    private let storage: ShelfProtectedStore
    private let onWriteFailure: (() -> Void)?
    private var reportedWriteFailure = false
    private(set) var readFailure = false
    private var committedBookmarks: [UUID: (path: String?, data: Data)] = [:]
    init(storeURL: URL = ShelfDataLocation.root.appendingPathComponent("shelf.json"),
         protectedStore: ShelfProtectedStore? = nil, onWriteFailure: (() -> Void)? = nil) {
        self.storage = protectedStore ?? ShelfDatabaseCrypto.store(at: storeURL, domain: .shelves)
        self.onWriteFailure = onWriteFailure
    }

    private static func decode(_ data: Data) throws -> PersistedStore {
        let payload = try JSONDecoder().decode(PersistedStore.self, from: data)
        guard (1...3).contains(payload.version) else { throw CocoaError(.fileReadCorruptFile) }
        return payload
    }

    static func prepareProtection(at root: URL) throws {
        let storage = ShelfDatabaseCrypto.store(at: root.appendingPathComponent("shelf.json"), domain: .shelves)
        if try storage.read(decode: decode) == nil { try ShelfDatabaseCrypto.prepareNewStore(.shelves) }
    }

    static func rebaseCopiedStore(from source: URL, to target: URL) throws {
        let fm = FileManager.default
        let file = target.appendingPathComponent("shelf.json")
        let storage = ShelfDatabaseCrypto.store(at: file, domain: .shelves)
        guard let payload = try storage.read(decode: decode) else { return }
        let prefix = source.standardizedFileURL.path + "/"
        let shelves = try payload.shelves.map { shelf in
            let items = try shelf.items.map { record -> PersistedShelfItem in
                guard let bookmark = record.bookmark else { return record }
                var stale = false
                guard let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
                      url.standardizedFileURL.path.hasPrefix(prefix) else { return record }
                let relative = String(url.standardizedFileURL.path.dropFirst(prefix.count))
                let copied = target.appendingPathComponent(relative)
                guard fm.fileExists(atPath: copied.path) else {
                    // Missing original items are not turned into new links.
                    if !fm.fileExists(atPath: url.path) { return record }
                    throw CocoaError(.fileNoSuchFile)
                }
                let data = try copied.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                return PersistedShelfItem(id: record.id, type: record.type, bookmark: data, text: record.text, translation: record.translation, createdAt: record.createdAt, path: copied.path)
            }
            return PersistedShelf(id: shelf.id, createdAt: shelf.createdAt, items: items, name: shelf.name, pinned: shelf.pinned, accent: shelf.accent)
        }
        try storage.write(JSONEncoder().encode(PersistedStore(version: payload.version, shelves: shelves, currentShelfID: payload.currentShelfID)))
    }

    // MARK: - Save

    @discardableResult
    func save(shelves: [Shelf], currentShelfID: UUID?) -> Bool {
        guard !readFailure else { return false }
        let records = shelves.map { shelf in
            PersistedShelf(
                id: shelf.id,
                createdAt: shelf.createdAt,
                items: shelf.items.map(persist),
                name: shelf.name,
                pinned: shelf.pinned ? true : nil,
                accent: shelf.accent
            )
        }
        let payload = PersistedStore(
            version: 3,
            shelves: records,
            currentShelfID: currentShelfID
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(payload)
            try storage.write(data)
            reportedWriteFailure = false
            rememberBookmarks(records)
            return true
        } catch {
            NSLog("DropShelf: protected shelf database save failed; previous data retained")
            if !reportedWriteFailure { reportedWriteFailure = true; onWriteFailure?() }
            return false
        }
    }

    private func rememberBookmarks(_ shelves: [PersistedShelf]) {
        committedBookmarks.removeAll(keepingCapacity: true)
        for shelf in shelves {
            for item in shelf.items {
                if let data = item.bookmark { committedBookmarks[item.id] = (item.path, data) }
            }
        }
    }

    private func persist(_ item: ShelfItem) -> PersistedShelfItem {
        let bookmark: Data? = {
            // Text snippets are backed by a temp `.txt` that's regenerated
            // from the snippet content on load — persisting a bookmark to
            // that path would resolve to a missing file (temp dir is wiped
            // between sessions) and the item would silently drop on load.
            if item.type == .text { return nil }
            guard let url = item.fileURL else { return item.savedBookmark ?? committedBookmarks[item.id]?.data }
            let previous = committedBookmarks[item.id]
            if let previous, previous.path == url.path { return previous.data }
            return (try? url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )) ?? (previous?.path == url.path ? previous?.data : item.savedBookmark)
        }()
        return PersistedShelfItem(
            id: item.id,
            type: typeKey(item.type),
            bookmark: bookmark,
            text: item.textContent,
            translation: item.translation,
            createdAt: item.createdAt,
            path: item.type == .text ? nil : (item.fileURL?.path ?? item.unavailablePath)
        )
    }

    // MARK: - Load

    func load() -> ShelfStoreContents {
        let payload: PersistedStore
        do {
            guard let loaded = try storage.read(decode: Self.decode) else {
                return ShelfStoreContents(shelves: [], currentShelfID: nil)
            }
            payload = loaded
        } catch {
            readFailure = true
            NSLog("DropShelf: shelf database unavailable; writes disabled until restart")
            return ShelfStoreContents(shelves: [], currentShelfID: nil)
        }

        rememberBookmarks(payload.shelves)
        var resolvedShelves: [Shelf] = []
        var anyStale = false
        let fm = FileManager.default

        for shelfRecord in payload.shelves {
            var items: [ShelfItem] = []
            for record in shelfRecord.items {
                if let bookmark = record.bookmark {
                    var stale = false
                    var isDir: ObjCBool = false
                    if let url = try? URL(
                        resolvingBookmarkData: bookmark,
                        options: [.withoutUI, .withoutMounting],
                        relativeTo: nil,
                        bookmarkDataIsStale: &stale
                    ), fm.fileExists(atPath: url.path, isDirectory: &isDir) {
                        let type: ShelfItem.ItemType = (record.type == "image") ? .image : .file
                        let icon = NSWorkspace.shared.icon(forFile: url.path)
                        let pixelSize = (type == .image)
                            ? ShelfItem.readImagePixelSize(url: url) : nil
                        let isPDF = url.pathExtension.lowercased() == "pdf"
                        let pageCount = isPDF ? ShelfItem.readPDFPageCount(url: url) : nil
                        items.append(ShelfItem(
                            id: record.id,
                            type: type,
                            fileURL: url,
                            textContent: nil,
                            thumbnail: icon,
                            createdAt: record.createdAt,
                            pixelSize: pixelSize,
                            pageCount: pageCount,
                            isDirectory: isDir.boolValue,
                            cachedFileBytes: isDir.boolValue ? nil : (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init),
                            savedBookmark: bookmark
                        ))
                        if stale {
                            committedBookmarks.removeValue(forKey: record.id)
                            anyStale = true
                        }
                    } else {
                        items.append(ShelfItem(id: record.id, type: record.type == "image" ? .image : .file,
                            createdAt: record.createdAt, savedBookmark: bookmark, unavailablePath: record.path))
                    }
                } else if let text = record.text {
                    // Re-stage a temp .txt so the loaded snippet has a backing
                    // fileURL — needed for Open / Reveal-in-Finder to work
                    // (the temp dir is wiped between sessions).
                    let url = ShelfItem.writeTextToTemp(text)
                    items.append(ShelfItem(
                        id: record.id,
                        type: .text,
                        fileURL: url,
                        textContent: text,
                        thumbnail: nil,
                        createdAt: record.createdAt,
                        translation: record.translation
                    ))
                } else if let path = record.path {
                    items.append(ShelfItem(id: record.id, type: record.type == "image" ? .image : .file,
                        createdAt: record.createdAt, unavailablePath: path))
                }
            }
            resolvedShelves.append(Shelf(
                id: shelfRecord.id,
                items: items,
                createdAt: shelfRecord.createdAt,
                name: shelfRecord.name,
                pinned: shelfRecord.pinned ?? false,
                accent: shelfRecord.accent
            ))
        }

        let contents = ShelfStoreContents(
            shelves: resolvedShelves,
            currentShelfID: payload.currentShelfID
        )

        if anyStale {
            save(shelves: resolvedShelves, currentShelfID: contents.currentShelfID)
        }

        return contents
    }

    private func typeKey(_ type: ShelfItem.ItemType) -> String {
        switch type {
        case .file: return "file"
        case .image: return "image"
        case .text: return "text"
        }
    }
}
