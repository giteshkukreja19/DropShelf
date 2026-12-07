import AppKit
import SwiftUI
import PDFKit
import CoreText
import UniformTypeIdentifiers

// Retain only currently open utility panels; release their view trees on close.
@MainActor private final class ShelfWorkbenchWindow: NSObject, NSWindowDelegate {
    private static var active: [UUID: ShelfWorkbenchWindow] = [:]
    private let id = UUID()
    private var panel: NSPanel?
    static func show<Content: View>(_ title: String, size: CGSize, @ViewBuilder content: () -> Content) {
        let owner = ShelfWorkbenchWindow()
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = title; panel.isReleasedWhenClosed = false
        ShelfPopupWindowAppearance.apply(to: panel)
        panel.contentView = NSHostingView(rootView: content().shelfPopupSurface()); panel.delegate = owner
        panel.minSize = CGSize(width: min(520, size.width), height: min(400, size.height))
        owner.panel = panel; active[owner.id] = owner
        panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func windowWillClose(_ notification: Notification) { panel = nil; Self.active.removeValue(forKey: id) }
}

private struct PDFPagePlan: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let index: Int
    var included = true
    var rotation = 0
    var note = ""
}

@MainActor enum ShelfPDFOrganizer {
    static func open(_ urls: [URL], completion: @escaping ([URL]) -> Void) {
        var entries: [PDFPagePlan] = []
        var documents: [URL: PDFDocument] = [:]
        for url in urls {
            guard let doc = PDFDocument(url: url), !doc.isLocked, doc.pageCount > 0 else { ShelfDataLocation.alert("PDF Organizer", "Cannot read \(url.lastPathComponent)."); return }
            documents[url] = doc
            guard entries.count + doc.pageCount <= 5000 else { ShelfDataLocation.alert("PDF Organizer", "Open at most 5,000 pages at once."); return }
            entries.append(contentsOf: (0..<doc.pageCount).map { PDFPagePlan(url: url, index: $0) })
        }
        ShelfWorkbenchWindow.show("PDF Page Organizer", size: CGSize(width: 700, height: 620)) {
            PDFOrganizerView(entries: entries, documents: documents, completion: completion)
        }
    }
}

private struct PDFThumbnailRow: View {
    let page: PDFPage?
    let rotation: Int
    @State private var thumbnail: NSImage?
    init(page: PDFPage?, rotation: Int) { self.page = page; self.rotation = rotation }
    var body: some View {
        Group {
            if let thumbnail { Image(nsImage: thumbnail).resizable().scaledToFit().rotationEffect(.degrees(Double(rotation))) }
            else { Image(systemName: "doc.richtext").foregroundStyle(.secondary) }
        }.frame(width: 66, height: 82).clipped().onAppear {
            if thumbnail == nil { thumbnail = page?.thumbnail(of: CGSize(width: 132, height: 164), for: .cropBox) }
        }.onDisappear { thumbnail = nil }
    }
}

@MainActor private struct PDFOrganizerView: View {
    @State var entries: [PDFPagePlan]
    let originalOrder: [PDFPagePlan]
    let documents: [URL: PDFDocument]
    let completion: ([URL]) -> Void
    @State private var busy = false
    @State private var message = "Select pages, rearrange, rotate or add a note. Originals remain unchanged."
    @State private var work: Task<Void, Never>?
    @State private var noteID: UUID?
    @State private var noteText = ""
    @State private var showingNote = false
    init(entries: [PDFPagePlan], documents: [URL: PDFDocument], completion: @escaping ([URL]) -> Void) {
        _entries = State(initialValue: entries); originalOrder = entries; self.documents = documents; self.completion = completion
    }
    private var count: Int { entries.filter(\.included).count }
    private func move(_ id: UUID, _ delta: Int) {
        guard let i = entries.firstIndex(where: { $0.id == id }), entries.indices.contains(i + delta) else { return }
        entries.swapAt(i, i + delta)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("PDF Page Organizer").font(.title2.bold()); Spacer(); Text("\(count) / \(entries.count) pages").monospacedDigit().foregroundStyle(.secondary) }
            HStack {
                Button("Select all") { for i in entries.indices { entries[i].included = true } }
                Button("Deselect all") { for i in entries.indices { entries[i].included = false } }
                Spacer(); Button("Reset order and edits") { entries = originalOrder }
            }.disabled(busy)
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach($entries) { $entry in
                        HStack(spacing: 10) {
                            Toggle("Keep page", isOn: $entry.included).labelsHidden().accessibilityLabel("Keep page \(entry.index + 1)")
                            PDFThumbnailRow(page: documents[entry.url]?.page(at: entry.index), rotation: entry.rotation)
                            VStack(alignment: .leading) {
                                Text(entry.url.lastPathComponent).lineLimit(1).font(.headline)
                                Text("Page \(entry.index + 1) · \(entry.rotation)°").foregroundStyle(.secondary).font(.caption)
                                if !entry.note.isEmpty { Text(entry.note).font(.caption).lineLimit(1) }
                            }
                            Spacer()
                            Button { move(entry.id, -1) } label: { Image(systemName: "arrow.up") }.help("Move earlier")
                            Button { move(entry.id, 1) } label: { Image(systemName: "arrow.down") }.help("Move later")
                            Button { entry.rotation = (entry.rotation + 90) % 360 } label: { Image(systemName: "rotate.right") }.help("Rotate 90°")
                            Button { noteID = entry.id; noteText = entry.note; showingNote = true } label: { Image(systemName: "note.text") }.help("Add or edit a page note")
                        }.buttonStyle(.borderless).padding(8).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }.disabled(busy)
            Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            HStack {
                if busy { ProgressView().controlSize(.small); Button("Cancel") { work?.cancel() }.buttonStyle(ShelfGlassButton()) }
                Spacer(); Button("Split selected pages") { export(split: true) }.buttonStyle(ShelfGlassButton()).disabled(busy || count == 0)
                Button("Save combined copy") { export(split: false) }.buttonStyle(ShelfGlassButton(prominent: true)).disabled(busy || count == 0)
            }
        }.padding(18)
        .sheet(isPresented: $showingNote) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Page note").font(.headline); TextEditor(text: $noteText).frame(width: 350, height: 110).border(Color.secondary.opacity(0.3))
                HStack { Button("Cancel") { showingNote = false }.buttonStyle(ShelfGlassButton()).keyboardShortcut(.cancelAction); Spacer(); Button("Save note") { if let i = entries.firstIndex(where: { $0.id == noteID }) { entries[i].note = String(noteText.prefix(4000)) }; showingNote = false }.buttonStyle(ShelfGlassButton(prominent: true)) }
            }.padding(18)
        }.onDisappear { work?.cancel() }
    }
    private func export(split: Bool) {
        let selected = entries.filter(\.included); guard !selected.isEmpty, !busy else { return }
        busy = true; message = "Exporting selected pages…"
        work = Task { @MainActor in
            let flag = DocumentCancellation()
            do {
                let urls = try await withTaskCancellationHandler(operation: {
                    try await Task.detached(priority: .userInitiated) { try Self.write(selected, split: split, flag: flag) }.value
                }, onCancel: { flag.cancel() })
                completion(urls); message = "Saved \(urls.count) new PDF file(s)."
            } catch { message = error.localizedDescription }
            busy = false; work = nil
        }
    }
    nonisolated private static func write(_ entries: [PDFPagePlan], split: Bool, flag: DocumentCancellation) throws -> [URL] {
        let folder = try ShelfWritableStorage.newFolder("Output")
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: folder) } }
        let result = PDFDocument(); var docs: [URL: PDFDocument] = [:]; var outputs: [URL] = []
        for (number, entry) in entries.enumerated() {
            try flag.check()
            if docs[entry.url] == nil { docs[entry.url] = PDFDocument(url: entry.url) }
            guard let page = docs[entry.url]?.page(at: entry.index)?.copy() as? PDFPage else { throw PDFToolkit.error("Cannot copy selected page.") }
            page.rotation = (page.rotation + entry.rotation) % 360
            if !entry.note.isEmpty {
                let b = page.bounds(for: .cropBox)
                let annotation = PDFAnnotation(bounds: CGRect(x: b.minX + 18, y: max(b.minY, b.maxY - 42), width: 24, height: 24), forType: .text, withProperties: nil)
                annotation.contents = entry.note; page.addAnnotation(annotation)
            }
            if split {
                let doc = PDFDocument(); doc.insert(page, at: 0)
                guard let data = doc.dataRepresentation() else { throw PDFToolkit.error("Cannot save page.") }
                let dest = folder.appendingPathComponent("Page-\(number + 1).pdf")
                try ShelfWritableStorage.commit(data, to: dest); outputs.append(dest)
            } else { result.insert(page, at: result.pageCount) }
        }
        if !split {
            guard let data = result.dataRepresentation() else { throw PDFToolkit.error("Cannot save PDF.") }
            let dest = folder.appendingPathComponent("Organized.pdf"); try ShelfWritableStorage.commit(data, to: dest); outputs.append(dest)
        }
        try flag.check(); complete = true; return outputs
    }
}

@MainActor enum ShelfTextReview {
    static func open(original: String, translated: String?, subtitle: Bool = false) {
        ShelfWorkbenchWindow.show(subtitle ? "Subtitle Editor" : "Text Review", size: CGSize(width: translated == nil ? 600 : 820, height: 540)) {
            ShelfTextReviewView(original: original, translated: translated, subtitle: subtitle)
        }
    }
}

@MainActor private struct ShelfTextReviewView: View {
    @State var original: String
    @State var translated: String?
    let subtitle: Bool
    @State private var exportChoice = "Original"
    @State private var format = "TXT"
    @State private var message = "Changes in this editor do not overwrite the original."
    @State private var busy = false
    init(original: String, translated: String?, subtitle: Bool) { _original = State(initialValue: original); _translated = State(initialValue: translated); self.subtitle = subtitle }
    private var translatedBinding: Binding<String> { Binding(get: { translated ?? "" }, set: { translated = $0 }) }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(subtitle ? "Edit subtitle text and timestamps" : "Review extracted text").font(.title2.bold())
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading) { Text(subtitle ? "Subtitles (SRT)" : "Original").font(.headline); TextEditor(text: $original).font(.system(.body, design: subtitle ? .monospaced : .default)); Button("Copy all") { copy(original) } }
                if translated != nil { VStack(alignment: .leading) { Text("Translation").font(.headline); TextEditor(text: translatedBinding); Button("Copy all") { copy(translated ?? "") } } }
            }.disabled(busy)
            Text(message).font(.caption).foregroundStyle(.secondary)
            HStack {
                if translated != nil { Picker("Export", selection: $exportChoice) { Text("Original").tag("Original"); Text("Translation").tag("Translation"); Text("Both").tag("Both") }.frame(width: 190) }
                if !subtitle { Picker("Format", selection: $format) { ForEach(["TXT", "PDF", "DOCX"], id: \.self) { Text($0).tag($0) } }.frame(width: 140) }
                Spacer(); if busy { ProgressView().controlSize(.small) }; Button("Export Copy…") { save() }.buttonStyle(ShelfGlassButton(prominent: true)).disabled(busy)
            }
        }.padding(18)
    }
    private func copy(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
    private func save() {
        let text = exportChoice == "Both" ? "Original\n\n" + original + "\n\nTranslation\n\n" + (translated ?? "") : exportChoice == "Translation" ? translated ?? "" : original
        let type = subtitle ? "SRT" : format
        let panel = NSSavePanel(); panel.nameFieldStringValue = "\(subtitle ? "Subtitles" : "Recognized Text").\(type.lowercased())"
        if let uti = UTType(filenameExtension: type.lowercased()) { panel.allowedContentTypes = [uti] }
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        busy = true
        Task { @MainActor in
            do {
                let data = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                    if type == "DOCX" { return try PDFWordConverter.textDocument(text) }
                    if type == "PDF" { return try Self.pdf(text) }
                    return Data(text.utf8)
                }.value
                try ShelfWritableStorage.commit(data, to: dest); message = "Saved \(dest.lastPathComponent)."
            } catch { message = error.localizedDescription }
            busy = false
        }
    }
    nonisolated private static func pdf(_ text: String) throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else { throw PDFToolkit.error("Cannot create PDF.") }
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw PDFToolkit.error("Cannot create PDF context.") }
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        let attr = NSAttributedString(string: text.isEmpty ? " " : text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let setter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
        let path = CGPath(rect: box.insetBy(dx: 48, dy: 48), transform: nil)
        var offset = 0
        while offset < attr.length {
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: offset, length: 0), path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.length > 0 else { context.closePDF(); throw PDFToolkit.error("Cannot lay out text.") }
            context.beginPDFPage(nil); CTFrameDraw(frame, context); context.endPDFPage(); offset += visible.length
        }
        context.closePDF(); return data as Data
    }
}
