import AppKit
import SwiftUI
import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// Only one utility window is retained. Navigation is local to that panel.
@MainActor private final class ShelfProductivityPanel: NSPanel {
    var navigation: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, navigation?(event) == true { return }
        super.sendEvent(event)
    }
}

@MainActor final class ShelfProductivityWindow: NSObject, NSWindowDelegate {
    static let shared = ShelfProductivityWindow()
    private var window: ShelfProductivityPanel?
    func show<Content: View>(_ title: String, size: CGSize, @ViewBuilder content: () -> Content) {
        close()
        let panel = ShelfProductivityPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        window = panel
        ShelfPopupWindowAppearance.apply(to: panel)
        panel.contentView = NSHostingView(rootView: content().shelfPopupSurface())
        panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func setNavigation(_ action: @escaping (NSEvent) -> Bool) { window?.navigation = action }
    func close() { window?.navigation = nil; window?.close(); window = nil }
    func windowWillClose(_ notification: Notification) {
        if let panel = notification.object as? ShelfProductivityPanel, panel === window {
            panel.navigation = nil; window = nil
            DispatchQueue.main.async { [weak panel] in
                guard let panel, !panel.isVisible else { return }
                panel.contentViewController = nil; panel.contentView = nil
            }
        }
    }
}

struct ShelfProductivityCommand: Identifiable {
    let title: String
    let symbol: String
    let detail: String
    var aliases: String = ""
    var enabled: Bool = true
    let run: @MainActor () -> Void
    var id: String { title }
}

@MainActor struct ShelfCommandBarView: View {
    let commands: [ShelfProductivityCommand]
    @State private var search = ""
    @State private var selectedID: String?
    @State private var recent = UserDefaults.standard.stringArray(forKey: "productivity.recentCommands") ?? []
    @FocusState private var focused: Bool
    private var matches: [ShelfProductivityCommand] {
        let ranks = Dictionary(recent.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        return commands.enumerated().compactMap { index, command -> (Int, Int, Int, ShelfProductivityCommand)? in
            guard command.enabled, let score = ShelfProductivityPolicy.commandScore(search, title: command.title, detail: command.detail + " " + command.aliases) else { return nil }
            return (score, ranks[command.id] ?? Int.max, index, command)
        }.sorted { a, b in
            if a.0 != b.0 { return a.0 > b.0 }
            if a.1 != b.1 { return a.1 < b.1 }
            return a.2 < b.2
        }.map { $0.3 }
    }
    private var selection: String? {
        let results = matches
        return results.contains(where: { $0.id == selectedID }) ? selectedID : results.first?.id
    }
    private func move(_ delta: Int) {
        let results = matches
        guard !results.isEmpty else { return }
        let current = results.firstIndex(where: { $0.id == selection }) ?? 0
        selectedID = results[ShelfProductivityPolicy.nextIndex(current, delta: delta, count: results.count)].id
    }
    private func executeSelected() {
        if let command = matches.first(where: { $0.id == selection }) { execute(command) }
    }
    private func execute(_ command: ShelfProductivityCommand) {
        guard command.enabled else { return }
        UserDefaults.standard.set(ShelfProductivityPolicy.recent(command.id, in: recent), forKey: "productivity.recentCommands")
        ShelfProductivityWindow.shared.close()
        Task { @MainActor in command.run() }
    }
    var body: some View {
        let results = matches
        let active = results.contains(where: { $0.id == selectedID }) ? selectedID : results.first?.id
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search DropShelf actions", text: $search).textFieldStyle(.plain).focused($focused).onSubmit { executeSelected() }
                if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain).accessibilityLabel("Clear search") }
                Button("Close") { ShelfProductivityWindow.shared.close() }.buttonStyle(ShelfSmallButton()).keyboardShortcut(.cancelAction)
            }.padding(10).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            ScrollViewReader { proxy in
                ScrollView { LazyVStack(spacing: 3) {
                    ForEach(results) { command in
                        commandRow(command, selected: active == command.id).id(command.id)
                    }
                    if results.isEmpty { Text("No matching actions").foregroundStyle(.secondary).padding(24) }
                } }
                .onChange(of: active) { id in if let id { proxy.scrollTo(id, anchor: .center) } }
            }
            HStack(spacing: 12) {
                Text("↑ ↓ Select   ↩ Run   Esc Close").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !recent.isEmpty { Button("Clear Recents") { recent = []; UserDefaults.standard.removeObject(forKey: "productivity.recentCommands") }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary) }
            }
        }.padding(14).frame(minWidth: 430, minHeight: 280)
            .onChange(of: search) { _ in selectedID = nil }
            .onAppear {
                focused = true
                ShelfProductivityWindow.shared.setNavigation { event in
                    guard event.modifierFlags.intersection(ShelfShortcut.mask).isEmpty else { return false }
                    if let editor = event.window?.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
                    switch event.keyCode {
                    case 125: move(1); return true
                    case 126: move(-1); return true
                    case 36, 76: executeSelected(); return true
                    case 53: ShelfProductivityWindow.shared.close(); return true
                    default: return false
                    }
                }
            }
    }
    private func commandRow(_ command: ShelfProductivityCommand, selected: Bool) -> some View {
        Button { execute(command) } label: {
            HStack(spacing: 10) {
                Image(systemName: command.symbol).frame(width: 22).foregroundStyle(selected ? Color.white : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(command.title).font(.system(size: 13, weight: .medium))
                    Text(command.detail).font(.caption).foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary).lineLimit(1)
                }
                Spacer()
                if selected { Image(systemName: "return").font(.caption) }
            }.foregroundStyle(selected ? Color.white : Color.primary).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(selected ? Color.accentColor : Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
    }
}

private enum ShelfClipboardFilter: String, CaseIterable, Identifiable {
    case all = "All", text = "Text", images = "Images", files = "Files"
    var id: String { rawValue }
    func includes(_ item: ShelfItem) -> Bool {
        switch self { case .all: return true; case .text: return item.type == .text; case .images: return item.type == .image; case .files: return item.type == .file }
    }
}

@MainActor struct ShelfClipboardHistoryView: View {
    @ObservedObject var manager: ShelfManager
    let openShelf: () -> Void
    @AppStorage("clipboard.autoCollect") private var collecting = false
    @State private var query = ""
    @State private var filter = ShelfClipboardFilter.all
    @State private var shown = 100
    @State private var message = ""
    @State private var confirmClear = false
    private var allItems: [ShelfItem] {
        guard let id = manager.clipboardShelfID else { return [] }
        return manager.items(of: id)
    }
    private var items: [ShelfItem] {
        allItems.filter { item in
            filter.includes(item) && ShelfProductivityPolicy.matches(query, text: item.textContent ?? item.displayName)
        }.sorted { a, b in a.createdAt == b.createdAt ? a.id.uuidString < b.id.uuidString : a.createdAt > b.createdAt }
    }
    var body: some View {
        let results = items
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Clipboard History").font(.title2.bold())
                Spacer()
                Button("Open Shelf") { ShelfProductivityWindow.shared.close(); openShelf() }.buttonStyle(ShelfSmallButton())
            }
            HStack {
                Toggle("Collect automatically", isOn: $collecting).toggleStyle(.switch)
                Spacer()
                Image(systemName: "info.circle").foregroundStyle(.secondary).help("Local clipboard shelf retention applies. Marked confidential items are skipped; some apps do not mark sensitive content.")
            }
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search history", text: $query).textFieldStyle(.plain)
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain).accessibilityLabel("Clear search") }
            }.padding(8).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            Picker("Filter", selection: $filter) { ForEach(ShelfClipboardFilter.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden()
            ScrollView { LazyVStack(alignment: .leading, spacing: 5) {
                ForEach(Array(results.prefix(shown))) { item in historyRow(item) }
                if results.isEmpty { Text(query.isEmpty && filter == .all ? "No clipboard history yet" : "No matching items").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(24) }
                if results.count > shown { Button("Show more") { shown += 100 }.buttonStyle(ShelfSmallButton()).frame(maxWidth: .infinity).padding(4) }
            } }
            Divider()
            HStack {
                Text(message.isEmpty ? "\(results.count) items" : message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button("Clear History…") { confirmClear = true }.buttonStyle(ShelfSmallButton()).disabled(allItems.isEmpty)
            }
        }.padding(14).frame(minWidth: 440, minHeight: 340)
            .onChange(of: query) { _ in shown = 100; message = "" }
            .onChange(of: filter) { _ in shown = 100; message = "" }
            .confirmationDialog("Clear all clipboard history?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) {
                    if let id = manager.clipboardShelfID, manager.removeClipboardHistory(ids: Set(allItems.map(\.id)), shelfID: id) {
                        message = "History removed. Original files unchanged."
                    } else { message = "Finish the active shelf operation and try again." }
                }
                Button("Cancel", role: .cancel) { }
            } message: { Text("Removes references from the Clipboard Shelf, including saved OCR text. Does not delete source files or securely erase existing copies.") }
    }
    private func historyRow(_ item: ShelfItem) -> some View {
        HStack(spacing: 10) {
            Group {
                if item.type == .image, let thumbnail = item.thumbnail, !item.thumbnailIsIcon {
                    Image(nsImage: thumbnail).resizable().scaledToFit()
                } else { Image(systemName: item.type == .text ? "text.alignleft" : item.isDirectory ? "folder" : item.type == .image ? "photo" : "doc").foregroundStyle(.secondary) }
            }.frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.textContent.map { String($0.prefix(300)) } ?? item.displayName).lineLimit(2)
                Text(item.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Button("Copy") { copy(item) }.buttonStyle(ShelfSmallButton())
            Menu {
                if let url = item.fileURL, item.type != .text { Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
                Button("Remove from History", role: .destructive) { remove(item) }
            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("History actions")
        }.padding(8).background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }
    private func remove(_ item: ShelfItem) {
        if let id = manager.clipboardShelfID, manager.removeClipboardHistory(ids: [item.id], shelfID: id) { message = "Removed from history." }
        else { message = "Finish the active shelf operation and try again." }
    }
    private func copy(_ item: ShelfItem) {
        let pbItem = NSPasteboardItem()
        var fileOnlyImage = false
        if let text = item.textContent { pbItem.setString(text, forType: .string) }
        else if let url = item.fileURL, FileManager.default.fileExists(atPath: url.path) {
            // Write the original file reference. For common image formats also
            // provide original bytes (bounded), avoiding TIFF re-encoding on the UI thread.
            let type = ["png": "public.png", "jpg": "public.jpeg", "jpeg": "public.jpeg", "tif": "public.tiff", "tiff": "public.tiff"][url.pathExtension.lowercased()]
            if item.type == .image, let type, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32 * 1024 * 1024,
               let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 32 * 1024 * 1024 {
                fileOnlyImage = !pbItem.setData(data, forType: NSPasteboard.PasteboardType(type))
            } else { fileOnlyImage = item.type == .image }
            pbItem.setString(url.absoluteString, forType: .fileURL)
        } else { message = "Original file is no longer available."; return }
        pbItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
        let board = NSPasteboard.general; board.clearContents()
        message = board.writeObjects([pbItem]) ? (fileOnlyImage ? "Copied image as a file reference." : "Copied to clipboard.") : "Could not copy item."
    }
}

@MainActor struct ShelfPermanentShelvesView: View {
    @ObservedObject var manager: ShelfManager
    let open: (UUID) -> Void
    let create: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Permanent Shelves").font(.title2.bold()); Spacer(); Button("New permanent shelf") { ShelfProductivityWindow.shared.close(); create() }.buttonStyle(ShelfSmallButton(prominent: true)) }
            Text("Pinned shelves are retained after restart and excluded from automatic expiry. Files remain at their original locations.").font(.caption).foregroundStyle(.secondary)
            ScrollView { LazyVStack(spacing: 6) {
                ForEach(manager.shelves.filter { $0.pinned }) { shelf in
                    HStack { Image(systemName: "pin.fill").foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading) { Text(shelf.name ?? shelf.items.first?.displayName ?? "Untitled shelf"); Text("\(shelf.items.count) items").font(.caption).foregroundStyle(.secondary) }
                        Spacer(); Button("Open") { ShelfProductivityWindow.shared.close(); open(shelf.id) }.buttonStyle(ShelfSmallButton())
                        Button("Unpin") { manager.setShelfPinned(id: shelf.id, false); manager.flushStore() }.buttonStyle(ShelfSmallButton())
                    }.padding(9).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
                if !manager.shelves.contains(where: { $0.pinned }) { Text("No permanent shelves yet.").foregroundStyle(.secondary).padding() }
            } }
        }.padding(16).frame(minWidth: 440, minHeight: 280)
    }
}

struct ShelfDuplicateReport: Sendable {
    let groups: [[URL]]
    let examined: Int
    let skipped: Int
}

enum ShelfDuplicateScanner {
    // Explicitly selected files or immediate folder children only; no background scan.
    static func scan(_ selected: [URL]) throws -> ShelfDuplicateReport {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var seen = Set<String>(), sizes: [Int: [URL]] = [:], examined = 0, skipped = 0
        func add(_ url: URL) throws {
            try Task.checkCancellation()
            let clean = url.standardizedFileURL
            guard seen.insert(clean.path).inserted else { return }
            guard let v = try? clean.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink != true, let bytes = v.fileSize else { skipped += 1; return }
            guard examined < 10000 else { throw ImageActions.error("Select fewer than 10,000 files per scan.") }
            examined += 1; sizes[bytes, default: []].append(clean)
        }
        for url in selected {
            try Task.checkCancellation()
            if let v = try? url.resourceValues(forKeys: keys), v.isDirectory == true, v.isSymbolicLink != true {
                do { for child in try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]) { try add(child) } }
                catch is CancellationError { throw CancellationError() }
                catch { throw error }
            } else { try add(url) }
        }
        var groups: [[URL]] = []
        for (size, urls) in sizes where urls.count > 1 {
            var hashes: [String: [URL]] = [:]
            for url in urls {
                try Task.checkCancellation()
                do {
                    let before = try url.resourceValues(forKeys: keys)
                    let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
                    var hash = SHA256(), read = 0
                    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                        try Task.checkCancellation(); hash.update(data: chunk); read += chunk.count
                        guard read <= size else { throw ImageActions.error("File changed during scan.") }
                    }
                    // Re-read metadata without the URL resource cache.
                    let after = try URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
                    guard read == size, after.fileSize == size, after.contentModificationDate == before.contentModificationDate else { skipped += 1; continue }
                    let key = hash.finalize().map { String(format: "%02x", $0) }.joined()
                    hashes[key, default: []].append(url)
                } catch is CancellationError { throw CancellationError() } catch { skipped += 1 }
            }
            groups += hashes.values.filter { $0.count > 1 }.map { $0.sorted { $0.path < $1.path } }
        }
        return ShelfDuplicateReport(groups: groups.sorted { ($0.first?.path ?? "") < ($1.first?.path ?? "") }, examined: examined, skipped: skipped)
    }
}

@MainActor struct ShelfDuplicateFinderView: View {
    let selected: [URL]
    @State private var report: ShelfDuplicateReport?
    @State private var failure = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Duplicate File Finder").font(.title2.bold())
            Text("Exact content matching using SHA-256. Selected folders are scanned one level deep. Nothing is automatically deleted.").font(.caption).foregroundStyle(.secondary)
            if let report {
                Text("\(report.groups.count) duplicate groups · \(report.examined) files · \(report.skipped) skipped")
                ScrollView { LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(report.groups.enumerated()), id: \.offset) { index, group in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Group \(index + 1) · \(group.count) copies").font(.headline)
                            ForEach(group, id: \.self) { url in HStack { Text(url.path).font(.caption).textSelection(.enabled); Spacer(); Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(ShelfSmallButton()) } }
                        }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                    }
                    if report.groups.isEmpty { Text("No matching duplicates found.").foregroundStyle(.secondary) }
                } }
            } else if !failure.isEmpty { Text(failure).foregroundStyle(.secondary); Spacer() }
            else { ProgressView("Scanning selected files…").frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.padding(16).frame(minWidth: 440, minHeight: 300)
            .task { guard report == nil, failure.isEmpty else { return }; let paths = selected
                let worker = Task.detached(priority: .utility) { try ShelfDuplicateScanner.scan(paths) }
                do { report = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() }) }
                catch { if !Task.isCancelled { failure = error.localizedDescription } }
            }
    }
}

enum ShelfTargetCompression {
    static func jpeg(_ url: URL, limit: Int, folder: URL) throws -> URL {
        let source = try ImageActions.open(url)
        guard CGImageSourceGetCount(source) == 1, let type = CGImageSourceGetType(source), type as String == UTType.jpeg.identifier,
              let size = ImageActions.orientedSize(of: source), size.isSafeToRender,
              let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw ImageActions.error("Choose a valid single-frame JPEG image.") }
        guard limit > 0 else { throw ImageActions.error("Target must be positive.") }
        try Task.checkCancellation()
        func orientation(_ image: CGImageSource) -> Int {
            let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any]
            return (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        }
        let sourceOrientation = orientation(source)
        let output = UniqueDestination.url(preferred: folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + " (target).jpg"))
        if bytes <= limit {
            // A copy, not recompression, when the target is already met.
            try FileManager.default.copyItem(at: url, to: output)
            guard let actual = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, actual <= limit else { try? FileManager.default.removeItem(at: output); throw ImageActions.error("Source changed during copy.") }
            return output
        }
        for quality in ShelfProductivityPolicy.qualities {
            try Task.checkCancellation()
            let data: Data? = autoreleasepool {
                let buffer = NSMutableData()
                guard let encoder = CGImageDestinationCreateWithData(buffer as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
                CGImageDestinationAddImageFromSource(encoder, source, 0, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                guard CGImageDestinationFinalize(encoder), buffer.length <= limit else { return nil }
                let result = buffer as Data
                guard let decoded = CGImageSourceCreateWithData(result as CFData, nil),
                      ImageActions.orientedSize(of: decoded) == size, orientation(decoded) == sourceOrientation,
                      CGImageSourceGetCount(decoded) == 1, CGImageSourceGetType(decoded).map({ $0 as String }) == UTType.jpeg.identifier else { return nil }
                return result
            }
            if let data { try Task.checkCancellation(); try ShelfWritableStorage.commit(data, to: output); return output }
        }
        throw ImageActions.error("Target cannot be reached at original dimensions using the supported JPEG quality levels. Original preserved.")
    }
}

@MainActor final class ShelfPinnedScreenshot: NSObject, NSWindowDelegate {
    static let shared = ShelfPinnedScreenshot()
    private var panel: NSPanel?
    func show(_ url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary) else { ShelfDataLocation.alert("Cannot pin image", "Choose a readable screenshot or image."); return }
        panel?.close()
        let image = NSImage(cgImage: thumb, size: .zero)
        let size = image.size
        let ratio = min(1, 480 / max(1, size.width), 360 / max(1, size.height))
        let win = NSPanel(contentRect: NSRect(x: 0, y: 0, width: max(120, size.width * ratio), height: max(90, size.height * ratio)), styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        win.title = url.lastPathComponent; win.level = .floating; win.hidesOnDeactivate = false
        win.isReleasedWhenClosed = false; win.delegate = self
        let view = NSImageView(image: image); view.imageScaling = .scaleProportionallyUpOrDown
        win.contentView = view; panel = win; win.center(); win.orderFrontRegardless()
    }
    func windowWillClose(_ notification: Notification) { if (notification.object as? NSWindow) === panel { panel = nil } }
}

@MainActor struct ShelfTargetCompressionView: View {
    let source: URL
    let limit: Int
    let onResult: (URL) -> Void
    @State private var result: URL?
    @State private var failure = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Target Size Compression").font(.title2.bold())
            Text(source.lastPathComponent).foregroundStyle(.secondary).lineLimit(2)
            Text("Target: \(limit / 1000) KB · Original dimensions")
            if let result {
                let bytes = (try? result.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                Text("Output: \(bytes.formatted()) bytes").font(.headline)
                Button("Open in Shelf") { ShelfProductivityWindow.shared.close(); onResult(result) }.buttonStyle(ShelfSmallButton(prominent: true))
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result]) }.buttonStyle(ShelfSmallButton())
            } else if !failure.isEmpty { Text(failure).foregroundStyle(.secondary) }
            else { ProgressView("Finding a quality that meets the target…") }
            Spacer(); HStack { Spacer(); Button(result == nil && failure.isEmpty ? "Cancel" : "Close") { ShelfProductivityWindow.shared.close() }.buttonStyle(ShelfSmallButton()) }
        }.padding(16).frame(minWidth: 400, minHeight: 260)
            .task { guard result == nil, failure.isEmpty else { return }; let input = source, cap = limit
                let worker = Task.detached(priority: .userInitiated) { () -> URL in
                    let folder = try ShelfWritableStorage.newFolder("Output")
                    do { return try ShelfTargetCompression.jpeg(input, limit: cap, folder: folder) }
                    catch { try? FileManager.default.removeItem(at: folder); throw error }
                }
                do { result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() }) }
                catch { if !Task.isCancelled { failure = error.localizedDescription } }
            }
    }
}

struct ShelfImageWorkflowPlan: Sendable {
    let maxDimension: Int?
    let targetBytes: Int?
    let zip: Bool
    func run(_ urls: [URL]) throws -> [URL] {
        guard !urls.isEmpty, urls.count <= 100, maxDimension != nil || targetBytes != nil || zip else { throw ImageActions.error("Choose at least one step and no more than 100 JPEG files.") }
        let fm = FileManager.default
        let folder = try ShelfWritableStorage.newFolder("Output")
        let scratch = folder.appendingPathComponent("Intermediate", isDirectory: true)
        let final = folder.appendingPathComponent("Processed", isDirectory: true)
        var success = false
        defer { if !success { try? fm.removeItem(at: folder) } else { try? fm.removeItem(at: scratch) } }
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        try fm.createDirectory(at: final, withIntermediateDirectories: true)
        var processed: [URL] = []
        for url in urls {
            try Task.checkCancellation()
            let source = try ImageActions.open(url)
            guard let size = ImageActions.orientedSize(of: source), size.isSafeToRender,
                  CGImageSourceGetCount(source) == 1, CGImageSourceGetType(source).map({ $0 as String }) == UTType.jpeg.identifier else { throw ImageActions.error("Only single-frame JPEG files are supported: \(url.lastPathComponent)") }
            var current = url
            if let maxDimension { current = try ImageActions.resize(url: current, width: maxDimension, height: maxDimension, folder: scratch) }
            if let targetBytes { current = try ShelfTargetCompression.jpeg(current, limit: targetBytes, folder: scratch) }
            let dest = UniqueDestination.url(preferred: final.appendingPathComponent(url.deletingPathExtension().lastPathComponent + " (processed).jpg"))
            try fm.copyItem(at: current, to: dest); processed.append(dest)
        }
        try Task.checkCancellation()
        if zip {
            let archive = folder.appendingPathComponent("Processed Images.zip")
            try ShelfArchiveAction.build(urls: processed, destination: archive)
            try Task.checkCancellation()
            try fm.removeItem(at: final); processed = [archive]
        }
        success = true; return processed
    }
}

@MainActor struct ShelfImageWorkflowView: View {
    let inputs: [URL]
    let onResult: ([URL]) -> Void
    @AppStorage("productivity.workflow.resize") private var resize = true
    @AppStorage("productivity.workflow.maxPixels") private var pixels = "1600"
    @AppStorage("productivity.workflow.target") private var target = true
    @AppStorage("productivity.workflow.targetKB") private var kb = "300"
    @AppStorage("productivity.workflow.zip") private var zip = false
    @State private var plan: ShelfImageWorkflowPlan?
    @State private var runID: UUID?
    @State private var outputs: [URL] = []
    @State private var failureMessage = ""
    @State private var running = false
    private var validPlan: ShelfImageWorkflowPlan? {
        let dimension = Int(pixels.trimmingCharacters(in: .whitespacesAndNewlines))
        let cap = ShelfProductivityPolicy.byteLimit(kb)
        guard resize || target || zip, !resize || (dimension.map { (1...16000).contains($0) } ?? false), !target || cap != nil, (1...100).contains(inputs.count) else { return nil }
        return ShelfImageWorkflowPlan(maxDimension: resize ? dimension : nil, targetBytes: target ? cap : nil, zip: zip)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Multi-Step Automation").font(.title2.bold())
            Text("\(inputs.count) JPEG files · Steps run in order. Preferences are saved for next time; originals are not changed.").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                HStack { Toggle("1. Resize to fit", isOn: $resize); Spacer(); TextField("Pixels", text: $pixels).frame(width: 80).disabled(!resize); Text("px").foregroundStyle(.secondary) }
                Divider()
                HStack { Toggle("2. Target compression", isOn: $target); Spacer(); TextField("KB", text: $kb).frame(width: 80).disabled(!target); Text("KB").foregroundStyle(.secondary) }
                Divider(); Toggle("3. Create ZIP archive", isOn: $zip)
            }.padding(12).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10)).disabled(running || !outputs.isEmpty)
            if running { ProgressView("Processing selected files…") }
            if !failureMessage.isEmpty { Text(failureMessage).font(.caption).foregroundStyle(.secondary) }
            if !outputs.isEmpty { Text("\(outputs.count) output file(s) ready.").font(.headline) }
            Spacer()
            HStack { Button(running ? "Cancel" : "Close") { ShelfProductivityWindow.shared.close() }.buttonStyle(ShelfSmallButton()); Spacer()
                if outputs.isEmpty {
                    Button("Run Workflow", action: startWorkflow).buttonStyle(ShelfSmallButton(prominent: true)).disabled(validPlan == nil || running)
                } else { Button("Open in Shelf") { ShelfProductivityWindow.shared.close(); onResult(outputs) }.buttonStyle(ShelfSmallButton(prominent: true)) }
            }
        }.padding(16).frame(minWidth: 450, minHeight: 340)
            .task(id: runID) { await executeWorkflow() }
    }

    private func startWorkflow() {
        guard !running, let next = validPlan else { return }
        failureMessage = ""
        plan = next
        running = true
        runID = UUID()
    }

    private func executeWorkflow() async {
        guard runID != nil, let activePlan = plan, running else { return }
        let urls = inputs
        defer { running = false }
        let worker = Task.detached(priority: .userInitiated) { () throws -> [URL] in
            try activePlan.run(urls)
        }
        do {
            let completed = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: {
                worker.cancel()
            })
            if !Task.isCancelled { outputs = completed }
        } catch let workflowError {
            if !Task.isCancelled { failureMessage = workflowError.localizedDescription }
        }
    }
}
