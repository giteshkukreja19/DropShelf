import AppKit
import Combine
import CryptoKit
import Foundation
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ShelfManager: ObservableObject {
    @Published private(set) var shelves: [Shelf]
    @Published var isDragging: Bool = false
    /// True while *any* visible shelf panel is currently being targeted by
    /// an in-flight drop. Used by the status item to swap its icon glyph.
    @Published private(set) var isAnyShelfDropTarget: Bool = false

    private var dropTargetedShelves: Set<UUID> = []

    func setDropTargeted(shelfID: UUID, _ targeted: Bool) {
        if targeted {
            dropTargetedShelves.insert(shelfID)
        } else {
            dropTargetedShelves.remove(shelfID)
        }
        let any = !dropTargetedShelves.isEmpty
        if isAnyShelfDropTarget != any { isAnyShelfDropTarget = any }
    }

    // Emits the shelfID that rejected a duplicate file/folder.
    let duplicateRejected = PassthroughSubject<UUID, Never>()
    // Emits the shelfID when a docked panel was dragged away from the edge
    // and should revert to collapsed state in-place.
    let revealRequested = PassthroughSubject<UUID, Never>()
    let dockRequested = PassthroughSubject<UUID, Never>()
    let undockRequested = PassthroughSubject<UUID, Never>()
    // Emits the key shelfID when Cmd-A is pressed in its panel; the
    // expanded view picks this up to select every shelf-root item.
    let selectAllRequested = PassthroughSubject<UUID, Never>()
    let deselectAllRequested = PassthroughSubject<UUID, Never>()
    // Emits the key shelfID when Cmd-C is pressed in its panel; the
    // expanded view writes the current selection (root or folder) to
    // the pasteboard.
    let copyRequested = PassthroughSubject<UUID, Never>()
    // Emits a shelfID when the AppDelegate wants the corresponding panel
    // to collapse from its expanded state back to the pill view (e.g. on
    // an outside click when the close-on-outside-click setting is on).
    let collapseRequested = PassthroughSubject<UUID, Never>()

    private final class CachedThumbnail: NSObject {
        let image: NSImage
        let isIcon: Bool
        init(image: NSImage, isIcon: Bool) {
            self.image = image
            self.isIcon = isIcon
        }
    }

    private static let thumbnailCache: NSCache<NSString, CachedThumbnail> = {
        let cache = NSCache<NSString, CachedThumbnail>()
        // Conservative cache budget based on installed RAM, not processor name.
        let budgetMiB = ShelfCorePolicy.previewCacheMiB(physicalBytes: ProcessInfo.processInfo.physicalMemory, constrained: false, timeline: false)
        cache.countLimit = budgetMiB * 4
        cache.totalCostLimit = budgetMiB * 1024 * 1024
        return cache
    }()

    private struct PendingPreview {
        let url: URL
        let image: NSImage
        let isIcon: Bool
    }
    private var pendingPreviews: [UUID: PendingPreview] = [:]
    private var evictedPreviewIDs = Set<UUID>()
    private var previewDemand = ShelfModuleLifecyclePolicy.PreviewDemand()
    private var previewRequests: [UUID: UUID] = [:]
    private var deferredFolderIDs = Set<UUID>()
    var hasFileItems: Bool { shelves.contains { $0.items.contains { $0.type != .text && $0.fileURL != nil } } }
    private func previewWanted(_ id: UUID, url: URL) -> Bool {
        guard let shelf = shelves.first(where: { $0.items.contains { $0.id == id && $0.fileURL == url } }) else { return false }
        return previewDemand.permits(shelf.id, tools: ShelfToolRouter.activeShelves)
    }
    func suspendPreviewDemand(in shelfID: UUID) { previewDemand.close(shelfID) }

    private var previewFlushScheduled = false

    private let thumbnailDecodeQueue = DispatchQueue(label: "DropShelf.thumbnail-decode", qos: .utility)
    private struct ImageDecodeWork {
        let url: URL; let id: UUID; let key: NSString; let token: UUID
        let scale: CGFloat; let size: CGSize
    }
    private var imageDecodePending: [ImageDecodeWork] = []
    private var imageDecodeActive = false
    private let folderSizeQueue = DispatchQueue(label: "DropShelf.folder-size", qos: .utility)
    private var folderSizeRequests: [UUID: (url: URL, shelf: UUID, token: UUID)] = [:]
    private struct QuickLookWork {
        let url: URL
        let id: UUID
        let key: NSString
        let request: QLThumbnailGenerator.Request
        let token: UUID
    }
    private var quickLookPending: [QuickLookWork] = []
    private var quickLookActive = 0
    private func refreshPreviewBudget() {
        let budget = ShelfCorePolicy.previewCacheMiB(physicalBytes: ProcessInfo.processInfo.physicalMemory, constrained: ShelfCorePolicy.energyConstrained, timeline: false)
        Self.thumbnailCache.totalCostLimit = budget * 1024 * 1024
        Self.thumbnailCache.countLimit = budget * 4
    }
    private let store = ShelfStore(onWriteFailure: {
        DispatchQueue.main.async {
            ShelfDataLocation.alert("Shelf changes could not be saved", "The previous encrypted database is preserved. New changes may only be in memory. Check disk space and access, do not run an older DropShelf build, and try again before quitting.")
        }
    })
    private var missingSweepInFlight = false
    private var lastMissingSweep = Date.distantPast
    private var cancellables = Set<AnyCancellable>()

    init() {
        let loaded = store.load()
        self.shelves = loaded.shelves.isEmpty ? [Shelf()] : loaded.shelves
        if store.readFailure {
            DispatchQueue.main.async {
                ShelfDataLocation.alert("Shelf data could not be read", "The existing database has not been overwritten. Shelf changes cannot be saved in this session. Restore access or recover the database, then reopen DropShelf.")
            }
        }

        for shelf in shelves {
            for item in shelf.items {
                // Text snippets render their preview from `textContent`; a QL
                // thumbnail would just be the system .txt icon and would replace
                // the snippet preview, so skip them.
                if item.type == .text { continue }
                if item.fileURL != nil {
                    // Loaded shelves are closed at launch. Do not start Quick Look,
                    // image decoding or recursive folder walks just to populate history.
                    if item.isDirectory { deferredFolderIDs.insert(item.id) }
                    else { evictedPreviewIDs.insert(item.id) }
                }
            }
        }

        // Combine retains its previous value for removeDuplicates. Keep only
        // persistent metadata there, never decoded thumbnails or old shelf models.
        $shelves
            .map { shelves in shelves.map(PersistedShelfKey.init) }
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.flushStore()
            }
            .store(in: &cancellables)
    }

    // MARK: - Queries

    func shelf(id: UUID) -> Shelf? {
        shelves.first { $0.id == id }
    }

    func items(of shelfID: UUID) -> [ShelfItem] {
        shelf(id: shelfID)?.items ?? []
    }

    func containsFile(url: URL, in shelfID: UUID) -> Bool {
        let key = url.resolvingSymlinksInPath().standardizedFileURL.path
        return items(of: shelfID).contains { item in
            guard let existing = item.fileURL else { return false }
            return existing.resolvingSymlinksInPath().standardizedFileURL.path == key
        }
    }

    func totalBytes(of shelfID: UUID) -> Int64 {
        items(of: shelfID).reduce(0) { $0 + ($1.byteSize ?? 0) }
    }

    func displayTotalSize(of shelfID: UUID) -> String {
        let total = totalBytes(of: shelfID)
        guard total > 0 else { return "—" }
        return ShelfItem.format(bytes: total)
    }

    // MARK: - Clipboard Shelf

    var clipboardShelfID: UUID? {
        guard let raw = UserDefaults.standard.string(forKey: "clipboard.shelfID"), let id = UUID(uuidString: raw), shelf(id: id) != nil else { return nil }
        return id
    }

    @discardableResult
    func ensureClipboardShelf() -> UUID {
        if let id = clipboardShelfID { return id }
        let shelf = Shelf(name: "Clipboard Shelf")
        shelves.append(shelf)
        UserDefaults.standard.set(shelf.id.uuidString, forKey: "clipboard.shelfID")
        flushStore()
        return shelf.id
    }

    @discardableResult
    private func refreshClipboardItem(in id: UUID, matching: (ShelfItem) -> Bool) -> Bool {
        guard let i = index(of: id), let j = shelves[i].items.firstIndex(where: matching) else { return false }
        shelves[i].items[j] = shelves[i].items[j].refreshingRetention()
        return true
    }

    @discardableResult
    func saveCapturedText(_ result: ShelfOCRResult) -> UUID {
        let id = ensureClipboardShelf()
        if !refreshClipboardItem(in: id, matching: { $0.textContent == result.text && $0.translation == result.metadata }) {
            addText(result.text, to: id, translation: result.metadata)
        }
        flushStore()
        return id
    }

    func retryTranslation(itemID: UUID, shelfID: UUID) async -> String? {
        guard let item = items(of: shelfID).first(where: { $0.id == itemID }), let text = item.translation?.original ?? item.textContent else { return nil }
        let result = await ShelfOCRTranslation.process(text)
        guard let metadata = result.metadata, let i = index(of: shelfID), let j = shelves[i].items.firstIndex(where: { $0.id == itemID }) else { return result.notice ?? "No translation needed or translation is disabled." }
        shelves[i].items[j] = ShelfItem(id: item.id, type: .text, fileURL: ShelfItem.writeTextToTemp(result.text), textContent: result.text, createdAt: item.createdAt, translation: metadata)
        flushStore()
        return "Translation updated in shelf."
    }

    func collectClipboard(_ pb: NSPasteboard) {
        // Respect standard confidential, transient and autogenerated pasteboard markers.
        guard !store.readFailure else { return }
        let denied = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"]
        guard !(pb.pasteboardItems ?? []).contains(where: { item in item.types.contains { denied.contains($0.rawValue) } }) else { return }
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty {
            let id = ensureClipboardShelf()
            for url in urls where FileManager.default.fileExists(atPath: url.path) {
                let key = url.resolvingSymlinksInPath().standardizedFileURL
                if !refreshClipboardItem(in: id, matching: { $0.fileURL?.resolvingSymlinksInPath().standardizedFileURL == key }) { addFile(url: url, to: id) }
            }
            flushStore(); return
        }
        if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Don't create another ordinary text item when OCR already saved it.
            let id = ensureClipboardShelf()
            if !refreshClipboardItem(in: id, matching: { $0.textContent == text }) { addText(text, to: id) }
            flushStore()
            return
        }
        guard let images = pb.readObjects(forClasses: [NSImage.self]) as? [NSImage], !images.isEmpty else { return }
        let id = ensureClipboardShelf()
        for image in images {
            guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) else { continue }
            let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            guard let folder = try? ShelfWritableStorage.stagingDirectory() else { continue }
            let url = folder.appendingPathComponent("Clipboard-" + hash + ".png")
            if refreshClipboardItem(in: id, matching: { $0.fileURL?.standardizedFileURL == url.standardizedFileURL }) { continue }
            do { if !FileManager.default.fileExists(atPath: url.path) { try ShelfWritableStorage.writePrivate(png, to: url) }; addFile(url: url, to: id) }
            catch { NSLog("DropShelf: clipboard image could not be saved") }
        }
        flushStore()
    }

    // Remove references first. Only recognized app-owned clipboard files can
    // be cleaned up, after the database save succeeds and no live/undo references remain.
    func removeClipboardHistory(ids: Set<UUID>, shelfID: UUID) -> Bool {
        guard !store.readFailure, shelfID == clipboardShelfID, let i = index(of: shelfID),
              !ShelfToolRouter.activeShelves.contains(shelfID), !isDragging, !DragInitiatorView.hasActiveDrag else { return false }
        guard shelves[i].items.contains(where: { ids.contains($0.id) }) else { return true }
        let previous = shelves[i].items, previousUndo = undoSnapshot
        let removed = previous.filter { ids.contains($0.id) }
        shelves[i].items.removeAll { ids.contains($0.id) }
        // Do not resurrect cleared clipboard history through an older undo.
        // Preserve unrelated file-action undo; merge already excludes clipboard shelves.
        if let undo = undoSnapshot {
            switch undo {
            case .clearShelf(let id, _), .removeItem(let id, _), .relocate(let id, _, _, _, _), .moveToTrash(let id, _, _, _):
                if id == shelfID { undoSnapshot = nil }
            case .mergeShelves: break
            }
        }
        guard store.save(shelves: shelves, currentShelfID: shelves.last?.id) else {
            shelves[i].items = previous; undoSnapshot = previousUndo; return false
        }
        cleanClipboardFiles(removed)
        return true
    }

    private func cleanClipboardFiles(_ removed: [ShelfItem]) {
        guard undoSnapshot == nil, !isDragging, !DragInitiatorView.hasActiveDrag, ShelfToolRouter.activeShelves.isEmpty else { return }
        let live = Set(shelves.flatMap { $0.items.compactMap { $0.fileURL?.standardizedFileURL } })
        for item in removed {
            guard let url = item.fileURL?.standardizedFileURL, !live.contains(url),
                  ShelfWritableStorage.isStagedFile(url) else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            let prefix = item.type == .text ? "Snippet-" : "Clipboard-"
            let suffix = name.dropFirst(prefix.count)
            guard name.hasPrefix(prefix), suffix.count == 64, suffix.allSatisfy({ "0123456789abcdef".contains($0) }),
                  url.pathExtension == (item.type == .text ? "txt" : "png") else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    func pruneClipboard(olderThanDays days: Int, now: Date = Date()) {
        guard days != 0, !store.readFailure, !isDragging, !DragInitiatorView.hasActiveDrag, let id = clipboardShelfID, let i = index(of: id), !ShelfToolRouter.activeShelves.contains(id) else { return }
        let cutoff = now.addingTimeInterval(days < 0 ? Double(days) * 60 : -Double(days) * 86400)
        let expired = shelves[i].items.filter { $0.createdAt < cutoff }
        guard !expired.isEmpty else { return }
        let ids = Set(expired.map(\.id)), previous = shelves[i].items
        shelves[i].items.removeAll { ids.contains($0.id) }
        guard store.save(shelves: shelves, currentShelfID: shelves.last?.id) else { shelves[i].items = previous; return }
        cleanClipboardFiles(expired)
    }

    // MARK: - Shelves

    @discardableResult
    func createShelf() -> UUID {
        let shelf = Shelf()
        shelves.append(shelf)
        return shelf.id
    }

    func removeShelf(id: UUID) {
        shelves.removeAll { $0.id == id }
    }

    /// Sets a custom display name for a shelf. Pass nil/empty to clear.
    func renameShelf(id: UUID, to name: String?) {
        guard let i = index(of: id) else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let newName = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard shelves[i].name != newName else { return }
        shelves[i].name = newName
    }

    func setShelfPinned(id: UUID, _ pinned: Bool) {
        guard let i = index(of: id) else { return }
        guard shelves[i].pinned != pinned else { return }
        shelves[i].pinned = pinned
    }

    func setShelfAccent(id: UUID, _ accent: ShelfAccent?) {
        guard let i = index(of: id) else { return }
        guard shelves[i].accent != accent else { return }
        shelves[i].accent = accent
    }

    /// Removes shelves whose last activity (most recent item add, falling back
    /// to shelf createdAt) is older than `days`. For each removed shelf, files
    /// that the shelf owns (i.e. live in our private staging directory) are also
    /// deleted from disk; files originally from Finder or anywhere else are
    /// left untouched.
    /// Returns the IDs of the shelves that were pruned so callers can close
    /// any associated UI.
    @discardableResult
    func pruneShelves(olderThanDays days: Int) -> [UUID] {
        guard days != 0, !store.readFailure, !isDragging, !DragInitiatorView.hasActiveDrag else { return [] }
        let seconds = days < 0 ? -Double(days) * 60 : Double(days) * 86_400
        let cutoff = Date().addingTimeInterval(-seconds)

        let expired = shelves.filter { shelf in
            // Pinned shelves are exempt from auto-expiry regardless of age.
            guard shelf.id != clipboardShelfID, !shelf.pinned, !ShelfToolRouter.activeShelves.contains(shelf.id) else { return false }
            let last = shelf.items.map(\.createdAt).max() ?? shelf.createdAt
            return last < cutoff
        }
        guard !expired.isEmpty else { return [] }

        let ids = expired.map(\.id)
        let before = shelves
        shelves.removeAll { ids.contains($0.id) }
        guard store.save(shelves: shelves, currentShelfID: shelves.last?.id) else { shelves = before; return [] }
        // Keep files used by undo or active tools. Never remove Finder originals.
        if undoSnapshot == nil, ShelfToolRouter.activeShelves.isEmpty {
            let live = Set(shelves.flatMap { $0.items.compactMap { $0.fileURL?.standardizedFileURL } })
            for url in Set(expired.flatMap { $0.items.compactMap { $0.fileURL?.standardizedFileURL } }) where !live.contains(url) {
                if ShelfWritableStorage.isStagedFile(url) { try? FileManager.default.removeItem(at: url) }
            }
        }
        return ids
    }

    private func index(of shelfID: UUID) -> Int? {
        shelves.firstIndex { $0.id == shelfID }
    }

    // Move references, never the underlying files. One publication for both shelves.
    @discardableResult
    func transferItems(_ ids: Set<UUID>, from source: UUID, to destination: UUID) -> Int {
        guard source != destination, source != clipboardShelfID, destination != clipboardShelfID,
              !isDragging, !ShelfToolRouter.activeShelves.contains(source), !ShelfToolRouter.activeShelves.contains(destination),
              let a = index(of: source), let b = index(of: destination) else { return 0 }
        var next = shelves
        let existing = next[b].items.map { ($0.id, Self.transferKey($0)) }
        let candidates = next[a].items.filter { ids.contains($0.id) }
        let accepted = ShelfCorePolicy.uniqueTransfers(candidates: candidates.map { ($0.id, Self.transferKey($0)) }, existing: existing)
        let transferred = candidates.filter { accepted.contains($0.id) }
        guard !transferred.isEmpty else { return 0 }
        let movedIDs = Set(transferred.map(\.id))
        next[a].items.removeAll { movedIDs.contains($0.id) }
        next[b].items.append(contentsOf: transferred)
        shelves = next
        undoSnapshot = nil // an older removal undo must not resurrect transferred references
        if previewDemand.openShelves.contains(destination) { restoreThumbnails(in: destination) }
        return transferred.count
    }
    private static func transferKey(_ item: ShelfItem) -> String {
        if let text = item.textContent, item.type == .text { return "text:" + text }
        return "file:" + (item.fileURL?.resolvingSymlinksInPath().standardizedFileURL.path ?? item.id.uuidString)
    }

    func mergeTargets(excluding destination: UUID) -> [Shelf] {
        guard destination != clipboardShelfID, !ShelfToolRouter.activeShelves.contains(destination) else { return [] }
        return shelves.filter { $0.id != destination && $0.id != clipboardShelfID && !$0.items.isEmpty && !ShelfToolRouter.activeShelves.contains($0.id) }
    }

    // A single transaction; duplicates remain at their source, and pinned shelves stay open.
    @discardableResult
    func mergeShelves(_ sources: [UUID], into destination: UUID) -> Int {
        guard !isDragging, !DragInitiatorView.hasActiveDrag, shelf(id: destination) != nil, destination != clipboardShelfID,
              !ShelfToolRouter.activeShelves.contains(destination) else { return 0 }
        let allowed = Set(mergeTargets(excluding: destination).map(\.id))
        guard let result = ShelfMergePolicy.plan(shelves: shelves, sources: Set(sources).intersection(allowed), destination: destination, key: Self.transferKey) else { return 0 }
        withAnimation(.easeInOut(duration: 0.24)) { shelves = result.shelves }
        undoSnapshot = .mergeShelves(before: result.before.map { Self.undoShelf($0) }, after: result.after.map { Self.undoShelf($0) })
        flushStore()
        return result.moved
    }

    // MARK: - Items

    func addItem(_ item: ShelfItem, to shelfID: UUID) {
        guard let idx = index(of: shelfID) else { return }
        // Animate the insertion so dropped tiles slide/fade in instead of
        // popping (and so any layout reflow in the grid is smoothed too).
        shelves[idx].items.append(item)
    }

    func removeItem(id itemID: UUID, from shelfID: UUID, recordUndo: Bool = false) {
        guard let idx = index(of: shelfID) else { return }
        guard let item = shelves[idx].items.first(where: { $0.id == itemID }) else { return }
        if recordUndo { undoSnapshot = .removeItem(shelfID: shelfID, item: Self.undoItem(item)) }
        shelves[idx].items.removeAll { $0.id == itemID }
    }

    func clear(shelfID: UUID) {
        guard let idx = index(of: shelfID) else { return }
        let removed = shelves[idx].items
        shelves[idx].items.removeAll()
        if !removed.isEmpty {
            undoSnapshot = .clearShelf(shelfID: shelfID, items: removed.map { Self.undoItem($0) })
        }
    }

    // MARK: - Undo

    // Undo owns metadata and identity, not decoded preview or icon surfaces.
    // Restored rows request their previews again when a shelf is visible.
    private static func undoItem(_ item: ShelfItem) -> ShelfItem {
        (item.type == .text || item.isDirectory) ? item : item.replacingThumbnail(nil, isIcon: true)
    }
    private static func undoShelf(_ shelf: Shelf) -> Shelf {
        var copy = shelf
        copy.items = shelf.items.map { undoItem($0) }
        return copy
    }
    enum UndoableAction {
        case mergeShelves(before: [Shelf], after: [Shelf])
        case clearShelf(shelfID: UUID, items: [ShelfItem])
        case removeItem(shelfID: UUID, item: ShelfItem)
        case relocate(shelfID: UUID, itemID: UUID, original: URL, current: URL, identity: NSObject)
        /// `trashedURLs` is the original→trashed map returned by
        /// `NSWorkspace.shared.recycle`; empty when the item was a text
        /// snippet or a row removal that didn't touch the filesystem.
        case moveToTrash(
            shelfID: UUID,
            items: [ShelfItem],
            trashedURLs: [URL: URL],
            trashIdentities: [URL: ShelfCleanupPolicy.Identity]
        )

        var menuTitle: String {
            switch self {
            case .mergeShelves: return "Undo Merge Shelves"
            case .clearShelf: return L("undo.clear-shelf")
            case .removeItem: return "Undo Remove from Shelf"
            case .relocate: return "Undo Rename / Move"
            case .moveToTrash(_, let items, let urls, _):
                let count = max(items.count, urls.count)
                return count <= 1
                    ? L("undo.move-to-trash")
                    : String(format: L("undo.move-to-trash-count"), count)
            }
        }
    }

    @Published private(set) var undoSnapshot: UndoableAction?

    var canUndo: Bool { undoSnapshot != nil }

    /// Commit only confirmed filesystem moves; the review list never creates
    /// shelf references to related data before the user chooses to move it.
    func recordReviewedTrash(shelfID: UUID, moved: [URL: URL], completed: Set<URL>, identities: [URL: ShelfCleanupPolicy.Identity]) {
        guard !completed.isEmpty else { return }
        let paths = completed.map { ShelfCleanupPolicy.path($0).lowercased() }
        let removed = items(of: shelfID).filter { item in
            guard let url = item.fileURL else { return false }
            return paths.contains { ShelfCleanupPolicy.contains($0, ShelfCleanupPolicy.path(url).lowercased()) }
        }
        let recoverable = moved.filter { identities[$0.key] != nil }
        let restoreRows = removed.filter { item in
            guard let url = item.fileURL else { return false }
            return recoverable.keys.contains { ShelfCleanupPolicy.contains(ShelfCleanupPolicy.path($0).lowercased(), ShelfCleanupPolicy.path(url).lowercased()) }
        }
        if !recoverable.isEmpty { undoSnapshot = .moveToTrash(shelfID: shelfID, items: restoreRows.map { Self.undoItem($0) }, trashedURLs: recoverable, trashIdentities: identities) }
        else { undoSnapshot = nil }
        for item in removed { removeItem(id: item.id, from: shelfID) }
    }

    func performUndo() {
        guard let snapshot = undoSnapshot else { return }
        undoSnapshot = nil
        defer { restoreDemandedPreviews() }
        switch snapshot {
        case .mergeShelves(let before, let after):
            let affected = Set(before.map(\.id))
            let current = shelves.filter { affected.contains($0.id) }
            guard !isDragging, ShelfToolRouter.activeShelves.isDisjoint(with: affected), Self.samePersistedContent(current, after) else {
                undoSnapshot = snapshot
                ShelfDataLocation.alert("Cannot undo merge", "The merged shelves have changed or are processing files. No items were removed.")
                return
            }
            var next = shelves
            for original in before {
                if let i = next.firstIndex(where: { $0.id == original.id }) { next[i] = original }
                else { next.append(original) }
            }
            shelves = next
            flushStore()
            (NSApp.delegate as? AppDelegate)?.revealMergedShelves(before.map(\.id))
        case .removeItem(let shelfID, let item):
            guard let idx = index(of: shelfID), !shelves[idx].items.contains(where: { $0.id == item.id }) else { return }
            if let url = item.fileURL, !FileManager.default.fileExists(atPath: url.path) || containsFile(url: url, in: shelfID) { return }
            shelves[idx].items.append(item)
        case .clearShelf(let shelfID, let items):
            guard let idx = index(of: shelfID) else { return }
            let restored = items.filter { item in
                !shelves[idx].items.contains(where: { $0.id == item.id }) && (item.fileURL.map { !containsFile(url: $0, in: shelfID) && FileManager.default.fileExists(atPath: $0.path) } ?? true)
            }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { shelves[idx].items.append(contentsOf: restored) }
        case .relocate(let shelfID, let itemID, let original, let current, let identity):
            do {
                guard let item = items(of: shelfID).first(where: { $0.id == itemID }), item.fileURL == current,
                      let actual = try URL(fileURLWithPath: current.path).resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject,
                      actual.isEqual(identity), !FileManager.default.fileExists(atPath: original.path) else { throw RenameError.sourceMissing(current) }
                try renameItem(id: itemID, to: original, in: shelfID, recordUndo: false)
                flushStore()
            } catch {
                undoSnapshot = snapshot
                ShelfDataLocation.alert("Cannot undo move or rename", "The file or destination has changed. No file was replaced.\n" + error.localizedDescription)
            }
        case .moveToTrash(let shelfID, let items, let trashedURLs, let trashIdentities):
            let fm = FileManager.default
            var failures: [URL: URL] = [:], restoredPaths: [String] = []
            for (originalURL, trashedURL) in trashedURLs {
                let parent = originalURL.deletingLastPathComponent()
                guard let identity = trashIdentities[originalURL], ShelfCleanupPolicy.identity(trashedURL) == identity,
                      !fm.fileExists(atPath: originalURL.path),
                      ShelfCleanupPolicy.path(parent.resolvingSymlinksInPath()) == ShelfCleanupPolicy.path(parent) else {
                    failures[originalURL] = trashedURL; continue
                }
                do { try fm.moveItem(at: trashedURL, to: originalURL); restoredPaths.append(ShelfCleanupPolicy.path(originalURL).lowercased()) }
                catch { failures[originalURL] = trashedURL }
            }
            let restored = items.filter { item in
                guard let url = item.fileURL else { return false }
                return restoredPaths.contains { ShelfCleanupPolicy.contains($0, ShelfCleanupPolicy.path(url).lowercased()) } && fm.fileExists(atPath: url.path)
            }
            if let idx = index(of: shelfID) {
                let unique = restored.filter { item in !shelves[idx].items.contains(where: { $0.id == item.id }) && (item.fileURL.map { !containsFile(url: $0, in: shelfID) } ?? true) }
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { shelves[idx].items.append(contentsOf: unique) }
            }
            if !failures.isEmpty {
                undoSnapshot = .moveToTrash(shelfID: shelfID, items: items.filter { item in !restored.contains(where: { $0.id == item.id }) }, trashedURLs: failures, trashIdentities: trashIdentities)
                ShelfDataLocation.alert("Some files could not be restored", "No existing file was replaced. Check the Bin or original locations before retrying.\n" + failures.keys.map(\.path).sorted().joined(separator: "\n"))
            }
        }
    }

    /// Refresh only confirmed missing paths. Filesystem work can block for
    /// disconnected/cloud volumes, so it must not run on the UI thread.
    func scheduleMissingFileSweep() {
        guard !missingSweepInFlight, !isDragging, !DragInitiatorView.hasActiveDrag,
              ShelfToolRouter.activeShelves.isEmpty,
              Date().timeIntervalSince(lastMissingSweep) >= 10 else { return }
        let candidates: [(UUID, URL)] = shelves.flatMap { shelf in
            shelf.items.compactMap { item in
                guard item.type != .text, let url = item.fileURL else { return nil }
                return (item.id, url)
            }
        }
        // Throttle empty scans as well; a text-only shelf otherwise rescans
        // its full item list on every eligible focus or open event.
        lastMissingSweep = Date()
        guard !candidates.isEmpty else { return }
        missingSweepInFlight = true
        Task { @MainActor [weak self] in
            let (missing, sizes) = await Task.detached(priority: .utility) {
                var missingURLs = Set<URL>()
                var sizes: [URL: Int64] = [:]
                for url in Set(candidates.map { $0.1 }) {
                    if Self.confirmedMissing(url) { missingURLs.insert(url); continue }
                    // Use a fresh URL so a previously cached URL resource value
                    // does not keep old sizes after an external edit.
                    let fresh = URL(fileURLWithPath: url.path)
                    if let values = try? fresh.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]),
                       values.isDirectory == false, let bytes = values.fileSize {
                        sizes[url] = Int64(bytes)
                    }
                }
                return (candidates.filter { missingURLs.contains($0.1) }, sizes)
            }.value
            guard let self else { return }
            self.missingSweepInFlight = false
            guard !self.isDragging, !DragInitiatorView.hasActiveDrag, ShelfToolRouter.activeShelves.isEmpty else { return }
            let byID = Dictionary(missing, uniquingKeysWith: { first, _ in first })
            let candidateURLs = Dictionary(candidates, uniquingKeysWith: { first, _ in first })
            var next = self.shelves
            var changed = false
            for index in next.indices {
                let previous = next[index].items.count
                let preserve = next[index].pinned || next[index].id == self.clipboardShelfID
                next[index].items.removeAll { item in
                    guard !preserve, let missingURL = byID[item.id], item.fileURL == missingURL else { return false }
                    return true
                }
                changed = changed || previous != next[index].items.count
                for itemIndex in next[index].items.indices {
                    let item = next[index].items[itemIndex]
                    guard item.type != .text, !item.isDirectory,
                          let url = item.fileURL, candidateURLs[item.id] == url,
                          let bytes = sizes[url], item.cachedFileBytes != bytes else { continue }
                    next[index].items[itemIndex] = item.replacingFileBytes(bytes)
                    changed = true
                }
            }
            if changed { self.shelves = next }
        }
    }

    nonisolated static func confirmedMissing(_ url: URL) -> Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath: url.path); return false }
        catch let error as NSError {
            // Permission/provider errors are not proof that the file vanished.
            guard error.domain == NSCocoaErrorDomain &&
                (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) else { return false }
            // A disconnected volume is not evidence of deletion. Keep external
            // and provider paths conservatively, and require the parent to exist.
            let path = url.standardizedFileURL.path
            guard !path.hasPrefix("/Volumes/"), !path.contains("/Library/CloudStorage/"),
                  !path.contains("/Library/Mobile Documents/") else { return false }
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    struct PersistedItemKey: Equatable {
        let id: UUID; let type: ShelfItem.ItemType; let url: URL?; let text: String?
        let translation: ShelfOCRMetadata?; let createdAt: Date
        let bookmark: Data?; let unavailablePath: String?
        init(_ item: ShelfItem) {
            id = item.id; type = item.type; url = item.fileURL; text = item.textContent
            translation = item.translation; createdAt = item.createdAt
            bookmark = item.savedBookmark; unavailablePath = item.unavailablePath
        }
    }
    struct PersistedShelfKey: Equatable {
        let id: UUID; let name: String?; let pinned: Bool; let accent: ShelfAccent?
        let createdAt: Date; let items: [PersistedItemKey]
        init(_ shelf: Shelf) {
            id = shelf.id; name = shelf.name; pinned = shelf.pinned; accent = shelf.accent
            createdAt = shelf.createdAt; items = shelf.items.map(PersistedItemKey.init)
        }
    }
    private static func samePersistedContent(_ lhs: [Shelf], _ rhs: [Shelf]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { pair in
            let (a, b) = pair
            guard a.id == b.id, a.name == b.name, a.pinned == b.pinned, a.accent == b.accent,
                  a.createdAt == b.createdAt, a.items.count == b.items.count else { return false }
            return zip(a.items, b.items).allSatisfy { pair in
                let (x, y) = pair
                return x.id == y.id && x.type == y.type && x.fileURL == y.fileURL && x.textContent == y.textContent && x.translation == y.translation && x.createdAt == y.createdAt && x.savedBookmark == y.savedBookmark && x.unavailablePath == y.unavailablePath
            }
        }
    }

    func flushStore() {
        store.save(shelves: shelves, currentShelfID: shelves.last?.id)
    }

    enum RenameError: LocalizedError {
        case itemNotFound
        case missingURL
        case sourceMissing(URL)
        case destinationExists(URL)
        case moveFailed(URL, URL, Error)
        case moveDidNotTakeEffect(URL, URL)

        var errorDescription: String? {
            switch self {
            case .itemNotFound: return L("rename.error.item-not-found")
            case .missingURL: return L("rename.error.missing-url")
            case .sourceMissing(let url):
                return String(format: L("rename.error.source-missing"), url.path)
            case .destinationExists(let url):
                return String(format: L("rename.error.destination-exists"), url.lastPathComponent)
            case .moveFailed(_, _, let err):
                return err.localizedDescription
            case .moveDidNotTakeEffect:
                return L("rename.error.no-effect")
            }
        }
    }

    func renameItem(id itemID: UUID, to newURL: URL, in shelfID: UUID, recordUndo: Bool = true) throws {
        guard let sIdx = index(of: shelfID),
              let iIdx = shelves[sIdx].items.firstIndex(where: { $0.id == itemID })
        else { throw RenameError.itemNotFound }
        guard let oldURL = shelves[sIdx].items[iIdx].fileURL
        else { throw RenameError.missingURL }
        guard FileManager.default.fileExists(atPath: oldURL.path)
        else { throw RenameError.sourceMissing(oldURL) }

        if oldURL.standardizedFileURL.path != newURL.standardizedFileURL.path {
            guard !FileManager.default.fileExists(atPath: newURL.path)
            else { throw RenameError.destinationExists(newURL) }
        }

        do {
            try FileManager.default.moveItem(at: oldURL, to: newURL)
        } catch {
            throw RenameError.moveFailed(oldURL, newURL, error)
        }

        // Verify the rename actually took effect — covers weird cases
        // (aliases, sync engines, case-insensitive filesystems).
        guard FileManager.default.fileExists(atPath: newURL.path)
        else { throw RenameError.moveDidNotTakeEffect(oldURL, newURL) }

        let old = shelves[sIdx].items[iIdx]
        shelves[sIdx].items[iIdx] = ShelfItem(
            id: old.id,
            type: old.type,
            fileURL: newURL,
            textContent: old.textContent,
            thumbnail: old.thumbnail,
            thumbnailIsIcon: old.thumbnailIsIcon,
            createdAt: old.createdAt,
            pixelSize: old.pixelSize,
            pageCount: old.pageCount,
            isDirectory: old.isDirectory,
            cachedFolderBytes: old.cachedFolderBytes,
            cachedFileBytes: old.cachedFileBytes,
            translation: old.translation
        )
        if recordUndo {
            if let identity = (try? URL(fileURLWithPath: newURL.path).resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject {
                undoSnapshot = .relocate(shelfID: shelfID, itemID: itemID, original: oldURL, current: newURL, identity: identity)
            } else { undoSnapshot = nil }
        }
    }

    @discardableResult
    func addFile(url: URL, to shelfID: UUID) -> ShelfItem? {
        guard index(of: shelfID) != nil else { return nil }
        if containsFile(url: url, in: shelfID) {
            duplicateRejected.send(shelfID)
            return nil
        }
        let item = makeFileItem(url: url)
        addItem(item, to: shelfID)
        if item.isDirectory {
            if previewDemand.permits(shelfID, tools: ShelfToolRouter.activeShelves) { recomputeFolderSize(itemID: item.id, in: shelfID) }
            else { deferredFolderIDs.insert(item.id) }
        } else { generateThumbnail(for: url, replacing: item.id) }
        return item
    }

    /// Publish a dropped batch once, then schedule its individual previews.
    @discardableResult
    func addFiles(urls: [URL], to shelfID: UUID) -> [ShelfItem] {
        if urls.count == 1, let url = urls.first { return addFile(url: url, to: shelfID).map { [$0] } ?? [] }
        guard !urls.isEmpty, let idx = index(of: shelfID) else { return [] }
        var keys = Set(shelves[idx].items.compactMap { $0.fileURL?.resolvingSymlinksInPath().standardizedFileURL.path })
        var accepted: [ShelfItem] = []
        var rejected = false
        for url in urls {
            let key = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard keys.insert(key).inserted else { rejected = true; continue }
            accepted.append(makeFileItem(url: url))
        }
        if !accepted.isEmpty {
            shelves[idx].items.append(contentsOf: accepted)
            for item in accepted {
                guard let url = item.fileURL else { continue }
                if item.isDirectory {
                    if previewDemand.permits(shelfID, tools: ShelfToolRouter.activeShelves) { recomputeFolderSize(itemID: item.id, in: shelfID) }
                    else { deferredFolderIDs.insert(item.id) }
                } else { generateThumbnail(for: url, replacing: item.id) }
            }
        }
        if rejected { duplicateRejected.send(shelfID) }
        return accepted
    }

    private func makeFileItem(url: URL) -> ShelfItem {
        // Use UTType conformance instead of a hardcoded extension list so RAW
        // formats (CR2, NEF, ARW, DNG, etc.) and newer codecs (AVIF, HEIF) all
        // get image-style flush rendering rather than the doc-card white frame.
        let values = (try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .fileSizeKey]))
        let contentType = values?.contentType
        let isDirectory = values?.isDirectory ?? false
        let isImage = !isDirectory && (contentType?.conforms(to: .image) ?? false)
        let type: ShelfItem.ItemType = isImage ? .image : .file
        let placeholder = NSWorkspace.shared.icon(forFile: url.path)
        let pixelSize = isImage ? ShelfItem.readImagePixelSize(url: url) : nil
        let pageCount = (!isDirectory && (contentType?.conforms(to: .pdf) ?? false))
            ? ShelfItem.readPDFPageCount(url: url) : nil
        let item = ShelfItem(
            type: type,
            fileURL: url,
            thumbnail: placeholder,
            pixelSize: pixelSize,
            pageCount: pageCount,
            isDirectory: isDirectory,
            cachedFileBytes: isDirectory ? nil : values?.fileSize.map(Int64.init)
        )
        return item
    }

    /// Walks the directory at the item's URL and writes the total content
    /// size back to the item. Runs on a detached task so a multi-GB folder
    /// can't block the UI.
    func recomputeFolderSize(itemID: UUID, in shelfID: UUID) {
        guard let sIdx = index(of: shelfID),
              let iIdx = shelves[sIdx].items.firstIndex(where: { $0.id == itemID }),
              shelves[sIdx].items[iIdx].isDirectory,
              let url = shelves[sIdx].items[iIdx].fileURL
        else { return }
        // Coalesce duplicate requests and serialize potentially expensive walks.
        if let current = folderSizeRequests[itemID], current.url == url, current.shelf == shelfID { return }
        let token = UUID()
        folderSizeRequests[itemID] = (url, shelfID, token)
        folderSizeQueue.async { [weak self] in
            let bytes = autoreleasepool { Self.totalBytes(of: url) }
            Task { @MainActor [weak self] in
                guard let self, self.folderSizeRequests[itemID]?.token == token else { return }
                self.folderSizeRequests.removeValue(forKey: itemID)
                // A rename or replacement during a scan must not receive stale data.
                guard self.items(of: shelfID).contains(where: { $0.id == itemID && $0.fileURL == url }) else { return }
                self.applyFolderSize(itemID: itemID, in: shelfID, bytes: bytes)
            }
        }
    }

    private func applyFolderSize(itemID: UUID, in shelfID: UUID, bytes: Int64) {
        guard let sIdx = index(of: shelfID),
              let iIdx = shelves[sIdx].items.firstIndex(where: { $0.id == itemID })
        else { return }
        let old = shelves[sIdx].items[iIdx]
        guard old.cachedFolderBytes != bytes else { return }
        shelves[sIdx].items[iIdx] = ShelfItem(
            id: old.id,
            type: old.type,
            fileURL: old.fileURL,
            textContent: old.textContent,
            thumbnail: old.thumbnail,
            thumbnailIsIcon: old.thumbnailIsIcon,
            createdAt: old.createdAt,
            pixelSize: old.pixelSize,
            pageCount: old.pageCount,
            isDirectory: old.isDirectory,
            cachedFolderBytes: bytes,
            cachedFileBytes: old.cachedFileBytes,
            translation: old.translation,
            savedBookmark: old.savedBookmark, unavailablePath: old.unavailablePath
        )
    }

    private nonisolated static func totalBytes(of url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey]
            )
            if values?.isRegularFile == true, let size = values?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }


    @discardableResult
    func addText(_ text: String, to shelfID: UUID, translation: ShelfOCRMetadata? = nil) -> ShelfItem? {
        guard index(of: shelfID) != nil else { return nil }
        // Stage a backing temp .txt so Open / Reveal-in-Finder work. The
        // snippet preview still renders from `textContent`; the fileURL is
        // there purely to make the standard file actions reachable.
        let url = ShelfItem.writeTextToTemp(text)
        let item = ShelfItem(type: .text, fileURL: url, textContent: text, translation: translation)
        addItem(item, to: shelfID)
        return item
    }

    @discardableResult
    func addFromClipboard(to shelfID: UUID) -> Int {
        let pb = NSPasteboard.general
        var added = 0

        let fileURLs = (pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
        if !fileURLs.isEmpty {
            for url in fileURLs {
                addFile(url: url, to: shelfID)
                added += 1
            }
            return added
        }

        let images = (pb.readObjects(forClasses: [NSImage.self]) as? [NSImage]) ?? []
        if !images.isEmpty {
            for image in images {
                guard
                    let tiff = image.tiffRepresentation,
                    let bitmap = NSBitmapImageRep(data: tiff),
                    let png = bitmap.representation(using: .png, properties: [:])
                else { continue }
                do {
                    let url = try ShelfWritableStorage.stagingDirectory().appendingPathComponent("Shelf-\(UUID().uuidString).png")
                    try png.write(to: url)
                    addFile(url: url, to: shelfID)
                    added += 1
                } catch {
                    NSLog("Shelf: failed to save clipboard image: \(error)")
                }
            }
            if added > 0 { return added }
        }

        if let text = pb.string(forType: .string),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            addText(text, to: shelfID)
            added += 1
        }

        return added
    }

    // MARK: - Thumbnails

    /// Evict reusable previews and images retained by closed shelf models.
    /// Keep active panels and tools intact; opening a closed shelf regenerates previews.
    func trimThumbnailCache(keeping openShelves: Set<UUID>, forceCacheEviction: Bool = false) {
        guard !isDragging, !DragInitiatorView.hasActiveDrag else { return }
        let keep = ShelfModuleLifecyclePolicy.retainedShelves(visible: openShelves, tools: ShelfToolRouter.activeShelves)
        if keep.isEmpty || forceCacheEviction { Self.thumbnailCache.removeAllObjects() }
        var next = shelves, changed = false
        let liveIDs = Set(shelves.flatMap { $0.items.map(\.id) })
        evictedPreviewIDs.formIntersection(liveIDs)
        deferredFolderIDs.formIntersection(liveIDs)
        previewRequests = previewRequests.filter { liveIDs.contains($0.key) }
        pendingPreviews = pendingPreviews.filter { liveIDs.contains($0.key) }
        for i in next.indices where !keep.contains(next[i].id) {
            for j in next[i].items.indices {
                let item = next[i].items[j]
                guard item.type != .text, !item.isDirectory, item.fileURL != nil else { continue }
                // Retain completed fallback icons, but invalidate unfinished work
                // even if the row still displays its initial placeholder icon.
                let pending = previewRequests.removeValue(forKey: item.id) != nil || pendingPreviews[item.id] != nil
                pendingPreviews.removeValue(forKey: item.id)
                guard ShelfModuleLifecyclePolicy.needsPreviewAfterRelease(hasImage: item.thumbnail != nil, isIcon: item.thumbnailIsIcon, pending: pending) else { continue }
                evictedPreviewIDs.insert(item.id)
                if item.thumbnail != nil && !item.thumbnailIsIcon {
                    next[i].items[j] = item.replacingThumbnail(nil, isIcon: true)
                    changed = true
                }
            }
        }
        quickLookPending.removeAll { previewRequests[$0.id] != $0.token }
        imageDecodePending.removeAll { previewRequests[$0.id] != $0.token }
        if changed { shelves = next }
    }
    func restoreThumbnails(in shelfID: UUID) {
        previewDemand.open(shelfID)
        for item in items(of: shelfID) {
            if deferredFolderIDs.remove(item.id) != nil || (item.isDirectory && item.cachedFolderBytes == nil) {
                recomputeFolderSize(itemID: item.id, in: shelfID)
            }
            let deferred = evictedPreviewIDs.remove(item.id) != nil
            if item.type != .text, !item.isDirectory, (deferred || item.thumbnail == nil), let url = item.fileURL {
                generateThumbnail(for: url, replacing: item.id)
            }
        }
    }
    private func restoreDemandedPreviews() {
        for id in previewDemand.openShelves { restoreThumbnails(in: id) }
    }

    private func updateThumbnail(id: UUID, expectedURL: URL, image: NSImage, isIcon: Bool) {
        guard !evictedPreviewIDs.contains(id) else { return }
        pendingPreviews[id] = PendingPreview(url: expectedURL, image: image, isIcon: isIcon)
        guard !previewFlushScheduled else { return }
        previewFlushScheduled = true
        // Coalesce bursts from cache hits and completed background decodes.
        // No extra recurring timer; at most one publication for each batch.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            self?.flushPendingPreviews()
        }
    }

    private func flushPendingPreviews() {
        previewFlushScheduled = false
        let pending = pendingPreviews
        pendingPreviews.removeAll(keepingCapacity: true)
        guard !pending.isEmpty else { return }
        var next = shelves
        var changed = false
        for shelfIndex in next.indices {
            for itemIndex in next[shelfIndex].items.indices {
                let item = next[shelfIndex].items[itemIndex]
                guard let preview = pending[item.id], item.fileURL == preview.url else { continue }
                guard previewDemand.permits(next[shelfIndex].id, tools: ShelfToolRouter.activeShelves) else {
                    evictedPreviewIDs.insert(item.id); continue
                }
                // Read current metadata at commit time; a delayed preview must
                // never restore an old size, filename, or retention timestamp.
                next[shelfIndex].items[itemIndex] = item.replacingThumbnail(preview.image, isIcon: preview.isIcon)
                changed = true
            }
        }
        if changed { shelves = next }
    }

    private func generateThumbnail(for url: URL, replacing id: UUID) {
        guard previewWanted(id, url: url) else { evictedPreviewIDs.insert(id); return }
        guard previewRequests[id] == nil else { return }
        evictedPreviewIDs.remove(id)
        refreshPreviewBudget()
        let key = Self.cacheKey(for: url)
        if let cached = Self.thumbnailCache.object(forKey: key) {
            updateThumbnail(id: id, expectedURL: url, image: cached.image, isIcon: cached.isIcon)
            return
        }

        let token = UUID()
        previewRequests[id] = token
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let size = CGSize(width: 256, height: 320)
        // Decode image previews directly; Quick Look handles supported office
        // documents and PDF previews, with icon fallback for other files.
        let isImage = (try? url.resourceValues(forKeys: [.contentTypeKey])
            .contentType)?.conforms(to: .image) ?? false
        if isImage {
            imageDecodePending.append(ImageDecodeWork(url: url, id: id, key: key, token: token, scale: scale, size: size))
            drainImageDecode()
        } else {
            loadQuickLookThumbnail(url: url, id: id, key: key, scale: scale, size: size, isImage: false, token: token)
        }
    }

    // Only one direct image decode may run. Closed-shelf jobs are discarded
    // before reading the file instead of queuing an unbounded number of workers.
    private func drainImageDecode() {
        guard !imageDecodeActive else { return }
        while !imageDecodePending.isEmpty {
            let work = imageDecodePending.removeFirst()
            guard previewRequests[work.id] == work.token else { continue }
            guard previewWanted(work.id, url: work.url) else {
                previewRequests.removeValue(forKey: work.id); evictedPreviewIDs.insert(work.id); continue
            }
            imageDecodeActive = true
            let queue = thumbnailDecodeQueue
            let url = work.url, id = work.id, token = work.token, key = work.key as String
            let scale = work.scale, size = work.size
            Task { @MainActor [weak self] in
                let preview: CGImage? = await withCheckedContinuation { continuation in
                    queue.async {
                        let image = autoreleasepool { ShelfImagePreview.load(url: url, maxPixel: 512) }
                        continuation.resume(returning: image)
                    }
                }
                guard let self else { return }
                self.imageDecodeActive = false
                defer { self.drainImageDecode() }
                guard self.previewRequests[id] == token else { return }
                guard self.previewWanted(id, url: url) else {
                    self.previewRequests.removeValue(forKey: id); self.evictedPreviewIDs.insert(id); return
                }
                if let preview {
                    let image = NSImage(cgImage: preview, size: NSSize(width: CGFloat(preview.width), height: CGFloat(preview.height)))
                    self.finishPreview(id: id, url: url, key: key as NSString, token: token, image: image, isIcon: false)
                } else {
                    self.loadQuickLookThumbnail(url: url, id: id, key: key as NSString, scale: scale, size: size, isImage: true, token: token)
                }
            }
            return
        }
    }

    private func loadQuickLookThumbnail(url: URL, id: UUID, key: NSString, scale: CGFloat, size: CGSize, isImage: Bool, token: UUID) {
        // Ask for document previews where Quick Look supports them. Keep icons for
        // archives, binaries and plain text; the bounded thumbnail cache is shared.
        let document = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf"].contains(url.pathExtension.lowercased())
        let reprTypes: QLThumbnailGenerator.Request.RepresentationTypes = (isImage || document) ? .all : .icon
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: size,
            scale: scale,
            representationTypes: reprTypes
        )
        quickLookPending.removeAll { $0.id == id }
        quickLookPending.append(QuickLookWork(url: url, id: id, key: key, request: request, token: token))
        drainQuickLook()
    }

    private func drainQuickLook() {
        while quickLookActive < ShelfCorePolicy.previewConcurrency && !quickLookPending.isEmpty {
            let work = quickLookPending.removeFirst()
            guard previewRequests[work.id] == work.token else { continue }
            guard previewWanted(work.id, url: work.url) else {
                previewRequests.removeValue(forKey: work.id); evictedPreviewIDs.insert(work.id); continue
            }
            quickLookActive += 1
            let id = work.id, url = work.url, cacheKey = work.key as String, token = work.token
            QLThumbnailGenerator.shared.generateBestRepresentation(for: work.request) { [weak self] rep, _ in
                // Even failure must release a slot. Avoid indefinite starvation.
                let image = rep?.nsImage
                let isIcon = rep?.type == .icon
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.quickLookActive -= 1
                    self.finishPreview(id: id, url: url, key: cacheKey as NSString, token: token, image: image, isIcon: isIcon)
                    self.drainQuickLook()
                }
            }
        }
    }

    private func finishPreview(id: UUID, url: URL, key: NSString, token: UUID, image: NSImage?, isIcon: Bool) {
        guard previewRequests[id] == token else { return }
        previewRequests.removeValue(forKey: id)
        guard previewWanted(id, url: url) else { evictedPreviewIDs.insert(id); return }
        guard let image else { return }
        cacheAndApplyThumbnail(id: id, url: url, key: key, image: image, isIcon: isIcon)
    }

    private func cacheAndApplyThumbnail(id: UUID, url: URL, key: NSString, image: NSImage, isIcon: Bool) {
        // A completed background decode must not repopulate the cache for a removed item.
        guard !evictedPreviewIDs.contains(id), shelves.contains(where: { shelf in shelf.items.contains(where: { $0.id == id && $0.fileURL == url }) }) else { return }
        let cost = image.representations.reduce(0) { $0 + max(1, $1.pixelsWide) * max(1, $1.pixelsHigh) * 4 }
        Self.thumbnailCache.setObject(CachedThumbnail(image: image, isIcon: isIcon), forKey: key, cost: cost)
        updateThumbnail(id: id, expectedURL: url, image: image, isIcon: isIcon)
    }

    /// Reuse completed background previews rather than decode on mouse drag.
    static func cachedDragThumbnail(for url: URL) -> NSImage? {
        thumbnailCache.object(forKey: cacheKey(for: url))?.image
    }

    private static func cacheKey(for url: URL) -> NSString {
        let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate?.timeIntervalSince1970) ?? 0
        return "\(url.path)#\(mod)" as NSString
    }
}
