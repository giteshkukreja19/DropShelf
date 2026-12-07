import AppKit
import SwiftUI
import Vision
import CoreImage
import ImageIO
import PDFKit
import CoreText
import CoreGraphics
import UniformTypeIdentifiers

@MainActor enum ShelfPhaseOneActions {
    static func options(_ urls: [URL]) -> [String] {
        guard !urls.isEmpty else { return [] }
        let exts = Set(urls.map { $0.pathExtension.lowercased() })
        var result: [String] = []
        if #available(macOS 14, *), exts.isSubset(of: ["jpg","jpeg","png","heic","heif","webp","tiff","tif"]) { result.append("Remove Background…") }
        if exts.isSubset(of: ["jpg","jpeg","png","heic","heif","webp","tiff","tif"]) { result.append("Enhance Image Quality…") }
        let office: Set<String> = ["ppt","pptx","odp","xls","xlsx","ods","key","numbers"]
        if exts.isSubset(of: office.union(ShelfDocumentFormats.sources)), exts != ["docx"] { result.append("Convert Document to PDF…") }
        if exts.isSubset(of: ["ppt","pptx","odp","key"]) { result += ["Export Slides as PNG…", "Extract Presentation Text…"] }
        if exts.isSubset(of: ["pptx","docx","xlsx"]) { result.append("Extract Embedded Images…") }
        if exts.isSubset(of: ["ppt","pptx","odp"]), !exts.contains("odp") { result.append("Convert Presentation to ODP…") }
        if exts.isSubset(of: ShelfDocumentFormats.sources) {
            if !exts.contains("txt") { result.append("Convert Document to TXT…") }
            if !exts.contains("rtf") { result.append("Convert Document to RTF…") }
        }
        if exts.isSubset(of: ["xls","xlsx","ods","numbers"]) { result.append("Convert First Worksheet to CSV…") }
        if exts == ["csv"] { result.append("Convert CSV to JSON…") }
        if exts == ["json"] { result += ["Convert JSON Table to CSV…", "Convert JSON to XML…", "Convert JSON to YAML…", "Convert JSON Table to SQL…", "Convert JSON Table to XLSX…"] }
        if exts == ["tsv"] { result.append("Convert TSV to JSON…") }
        if exts == ["csv"] { result.append("Convert CSV to TSV…") }
        if exts == ["tsv"] { result.append("Convert TSV to CSV…") }
        if exts == ["pdf"] { result += ["Export PDF Pages as PNG…", "Export PDF Pages as JPEG…"] }
        if exts.isSubset(of: ShelfDocumentFormats.sources), !exts.contains("html"), !exts.contains("htm") { result.append("Convert Document to HTML…") }
        if exts.isSubset(of: ["doc", "docx", "rtf", "odt", "pages", "html", "htm"]), !exts.contains("odt") { result.append("Convert Document to ODT…") }
        if exts.isSubset(of: ["doc", "docx", "rtf", "odt", "pages", "html", "htm"]) { result.append("Convert Document to EPUB…") }
        if exts.isSubset(of: ["xls", "xlsx", "csv", "tsv", "numbers"]) { result.append("Convert Spreadsheet to ODS…") }
        if exts.isSubset(of: ["xlsx", "ods", "csv", "tsv"]) { result.append("Convert Spreadsheet to XLS…") }

        if exts.isSubset(of: ["csv","tsv","xls","ods","numbers"]) { result.append("Convert Spreadsheet to XLSX…") }
        if exts.isSubset(of: ShelfDocumentFormats.sources), !exts.contains("docx") { result.append("Convert Document to DOCX…") }
        if exts.isSubset(of: ["key","ppt","odp"]) { result.append("Convert Presentation to PPTX…") }
        if ShelfReleasePolicy.videoEditor && exts.isSubset(of: ["mov","mp4","m4v"]) && urls.count == 1 { result.append("Remove Silent Parts…") }
        return result
    }
    static func append(to menu: NSMenu, urls: [URL], target: AnyObject, selector: Selector) {
        let actions = options(urls)
        guard !actions.isEmpty else { return }
        let heading = NSMenuItem(title: "More File Actions", action: nil, keyEquivalent: "")
        heading.isEnabled = false; menu.addItem(heading)
        for name in actions {
            let row = NSMenuItem(title: SmartFileActions.cleanActionLabel(name), action: selector, keyEquivalent: "")
            row.target = target; row.representedObject = "phase1:" + name
            row.image = NSImage(systemSymbolName: name.contains("Background") ? "person.crop.rectangle" : "doc.on.doc", accessibilityDescription: nil)
            menu.addItem(row)
        }
        menu.addItem(.separator())
    }
    static func run(_ raw: String, urls: [URL], manager: ShelfManager, shelfID: UUID) {
        let name = String(raw.dropFirst("phase1:".count))
        guard options(urls).contains(name), !ShelfToolRouter.activeShelves.contains(shelfID) else { return }
        if name == "Remove Silent Parts…" {
            if #available(macOS 15, *) { ShelfSilenceEditor.open(urls[0], shelfID: shelfID) { url in _ = manager.addFile(url: url, to: shelfID) } }
            return
        }
        ShelfPhasePanel.open(title: name, urls: urls, shelfID: shelfID, operation: { folder, whiteBackground, enhance, format, quality, strength, progress in
            var result: [URL] = []
            for (i, url) in urls.enumerated() {
                try Task.checkCancellation()
                let output = urls.count == 1 ? folder : folder.appendingPathComponent(String(i + 1), isDirectory: true)
                if urls.count > 1 { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false) }
                result += try autoreleasepool { try ShelfPhaseWorker.process(name, url: url, folder: output, whiteBackground: whiteBackground, enhance: enhance, format: format, quality: quality, strength: strength) }
                await progress(i+1, urls.count)
            }
            return result
        }, completion: { results, target in
            if target == .shelf, manager.shelf(id: shelfID) != nil {
                for url in results { _ = manager.addFile(url: url, to: shelfID) }
            } else { NSWorkspace.shared.activateFileViewerSelecting(results) }
        })
    }
}

@MainActor final class ShelfPhasePanel: ObservableObject {
    @Published var whiteBackground = false
    @Published var enhance = false
    @Published var format = "png"
    @Published var quality = 1.0
    @Published var strength = 0.45
    @Published var progress = "Ready"
    @Published var running = false
    @Published var message = ""
    private var embeddedClose: (() -> Void)?
    private var task: Task<Void, Never>?
    private var worker: Task<[URL], Error>?
    private let operation: @Sendable (URL, Bool, Bool, String, Double, Double, @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> [URL]
    private let completion: ([URL], ShelfOutputDestination) -> Void
    @Published var destination: ShelfOutputDestination = .shelf
    @Published var outputFolder: URL?
    @Published var choosingFolder = false
    @Published var outputName = ""
    private var groupOutput: Bool { ["Extract Embedded Images…", "Export Slides as PNG…", "Export PDF Pages as PNG…", "Export PDF Pages as JPEG…"].contains(title) }
    private var batchPrefix: Bool { urls.count > 1 && !groupOutput }
    private var displayedExtension: String {
        if groupOutput || batchPrefix { return "" }
        if title == "Extract Presentation Text…" { return "txt" }
        if title == "Remove Background…" { return whiteBackground ? format : (["png", "tiff"].contains(format) ? format : "png") }
        if title == "Enhance Image Quality…" { return format == "original" ? "" : format }
        return title.replacingOccurrences(of: "…", with: "").split(separator: " ").last.map { $0.lowercased() } ?? ""
    }
    private let owner = ShelfWindowReference()
    private let title: String
    private let urls: [URL]
    private let shelfID: UUID
    private init(title: String, urls: [URL], shelfID: UUID, operation: @escaping @Sendable (URL, Bool, Bool, String, Double, Double, @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> [URL], completion: @escaping ([URL], ShelfOutputDestination) -> Void) {
        self.title = title; self.urls = urls; self.shelfID = shelfID; self.operation = operation; self.completion = completion
        let stem = urls.first?.deletingPathExtension().lastPathComponent ?? "DropShelf Output"
        if groupOutput { outputName = urls.count == 1 ? stem + "-export" : "DropShelf Export" }
        else if urls.count == 1 {
            if title == "Enhance Image Quality…" { outputName = stem + " (enhanced)" }
            else if title == "Remove Background…" { outputName = stem + "-cutout" }
            else if title == "Extract Presentation Text…" { outputName = "Slides" }
            else { outputName = stem }
        }
    }
    static func open(title: String, urls: [URL], shelfID: UUID, operation: @escaping @Sendable (URL, Bool, Bool, String, Double, Double, @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> [URL], completion: @escaping ([URL], ShelfOutputDestination) -> Void) {
        ShelfToolRouter.openEmbedded(shelfID: shelfID, urls: urls) { close in
            let model = ShelfPhasePanel(title: title, urls: urls, shelfID: shelfID, operation: operation, completion: completion)
            if title == "Enhance Image Quality…" { model.format = "original"; model.enhance = true }
            model.embeddedClose = close
            return AnyView(ShelfPhasePanelView(model: model))
        }
    }
    fileprivate func requestBack() {
        if choosingFolder { ShelfFolderPicker.cancel(owner: owner.window); return }
        if running { worker?.cancel(); progress = "Cancelling…" }
        else { close() }
    }
    private func chooseFolder() {
        guard !choosingFolder, !running else { return }
        choosingFolder = true
        ShelfFolderPicker.choose(owner: owner.window, initial: outputFolder) { [weak self] selected in
            guard let self else { return }; self.choosingFolder = false
            if let selected { self.outputFolder = selected }
        }
    }
    private var valid: Bool { !choosingFolder && ActionOutputName.isValid(outputName, allowEmpty: batchPrefix) && (destination != .folder || outputFolder != nil) }
    fileprivate var view: some View {
        VStack(alignment: .leading, spacing: 12) {
            CompactActionHeader(title: SmartFileActions.cleanActionLabel(title), subtitle: urls.count == 1 ? (urls.first?.lastPathComponent ?? "File") : "\(urls.count) files selected", busy: running, valid: valid, canCancel: progress != "Cancelling…", close: requestBack, run: start)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if urls.count > 1 { ActionPanelFileSummary(urls: urls) }
            if self.title == "Remove Background…" {
                ActionPanelGroup {
                    Text("Output Background").font(.subheadline.weight(.semibold))
                    Picker("Output Background", selection: Binding(get: { self.whiteBackground }, set: { self.whiteBackground = $0 })) {
                        Text("Transparent").tag(false)
                        Text("White background").tag(true)
                    }.pickerStyle(.radioGroup).labelsHidden().disabled(self.running)
                }.disabled(self.running)
            }
            if ["Remove Background…", "Enhance Image Quality…"].contains(self.title) {
                ActionPanelGroup {
                    if self.title == "Remove Background…" { Toggle("Enhance image clarity", isOn: Binding(get: { self.enhance }, set: { self.enhance = $0 })).toggleStyle(.switch) }
                    HStack {
                        Text("Output format"); Spacer()
                        ModernSettingsMenu(title: "Output format", selection: Binding(get: { self.format }, set: { self.format = $0 }), options: self.title == "Enhance Image Quality…" ? [("original","Original"),("png","PNG"),("jpg","JPEG"),("heic","HEIC"),("tiff","TIFF")] : self.whiteBackground ? [("png","PNG"),("jpg","JPEG"),("heic","HEIC"),("tiff","TIFF")] : [("png","PNG"),("tiff","TIFF")])
                    }
                    if self.title == "Enhance Image Quality…" || self.enhance {
                        Divider()
                        HStack { Text("Sharpening strength"); Spacer(); Text("\(Int(self.strength * 100))%").monospacedDigit() }
                        Slider(value: Binding(get: { self.strength }, set: { self.strength = $0 }), in: 0...1)
                        Text("Adjust edge clarity; stronger settings may increase noise.").font(.caption).foregroundStyle(.secondary)
                    }
                    if ["jpg", "heic", "original"].contains(self.format) {
                        HStack { Text(self.format == "original" ? "Encoding quality (JPEG/HEIC)" : "Encoding quality"); Spacer(); Text("\(Int(self.quality * 100))%") }
                        Slider(value: Binding(get: { self.quality }, set: { self.quality = $0 }), in: 0.1...1)
                    }
                    Text("Encoding quality controls lossy compression, not sharpness. PNG and TIFF are lossless. Sharpening cannot recover lost detail.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.disabled(self.running).onChange(of: self.whiteBackground) { white in if !white && !["png","tiff"].contains(self.format) { self.format = "png" } }
            }
            if self.title == "Convert JSON Table to CSV…" {
                Text("Supports arrays of flat objects or rows. Nested objects are not supported; null values become empty cells and numerical precision may change. When opening untrusted CSV data in a spreadsheet, import cells as text.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if ["Convert JSON Table to SQL…", "Convert JSON Table to XLSX…"].contains(self.title) {
                Text("Flat arrays of objects or rectangular rows only. Values are exported as text; null and missing values become empty cells. SQL uses SQLite syntax.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if ["Convert JSON to XML…", "Convert JSON to YAML…"].contains(self.title) {
                Text("Nested data is supported. Key order and arbitrary-precision numbers may change during structured conversion.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if ["Export PDF Pages as PNG…", "Export PDF Pages as JPEG…"].contains(self.title) {
                Text("Creates one image per page, up to 2400 pixels on the longest side.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if self.title == "Convert Document to HTML…" {
                Text("Plain text is exported as escaped readable HTML. Formatted documents may require LibreOffice and companion image files.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
                    ActionPanelGroup {
                        ActionOutputNameRow(label: groupOutput ? "Folder name" : (batchPrefix ? "Name prefix" : "Output name"),
                                            name: Binding(get: { self.outputName }, set: { self.outputName = $0 }),
                                            fileExtension: displayedExtension, optional: batchPrefix)
                        Divider()
                        ActionOutputPicker(label: "Show output in", destination: Binding(get: { self.destination }, set: { self.destination = $0 }), folder: outputFolder, choose: chooseFolder)
                    }
                    ActionPanelError(message: message)
                }.padding(1).fixedSize(horizontal: false, vertical: true).measureToolHeight("body").disabled(running || choosingFolder)
            }
        }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ShelfWindowReader { self.owner.window = $0 })
        .onReceive(NotificationCenter.default.publisher(for: .shelfToolBackRequested)) { event in
            if event.object as? UUID == self.shelfID { self.requestBack() }
        }
    }
    private func start() {
        guard !running, valid else { return }; running = true; progress = "Processing…"; message = ""
        let operation = self.operation
        let whiteBackground = self.whiteBackground
        let enhance = self.enhance, format = self.format, quality = self.quality, strength = self.strength
        let callback: @MainActor @Sendable (Int, Int) -> Void = { [weak self] i, total in self?.progress = "\(i) of \(total) completed" }
        let target = destination, chosen = outputFolder
        let name = ActionOutputName.trimmed(outputName), group = groupOutput, count = urls.count
        let job = Task.detached(priority: .userInitiated) { () throws -> [URL] in
            let parent = try target.directory(chosen: chosen)
            let folder: URL
            if target == .shelf && !group { folder = parent }
            else {
                folder = UniqueDestination.url(preferred: parent.appendingPathComponent(group ? name : "DropShelf Output", isDirectory: true))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
            var committed = false
            defer { if !committed { try? FileManager.default.removeItem(at: target == .shelf ? parent : folder) } }
            var result = try await operation(folder, whiteBackground, enhance, format, quality, strength, callback)
            try Task.checkCancellation()
            // The worker owns the output folder. Rename the generated files there before publishing.
            // Multi-page/embedded exports retain their internal names and use the chosen folder name.
            if !group, result.count == count {
                for index in result.indices {
                    if let requested = ActionOutputName.requested(name, index: index, count: count) {
                        result[index] = try ActionOutputName.rename(result[index], to: requested)
                    }
                }
            }
            try Task.checkCancellation()
            if !group, target != .shelf, result.count == 1, let file = result.first,
               file.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL,
               (try FileManager.default.contentsOfDirectory(atPath: folder.path)).count == 1 {
                let dest = UniqueDestination.url(preferred: parent.appendingPathComponent(file.lastPathComponent))
                try FileManager.default.moveItem(at: file, to: dest)
                try? FileManager.default.removeItem(at: folder)
                committed = true
                return [dest]
            }
            committed = true
            return result
        }; worker = job
        task = Task {
            do { let results = try await job.value; completion(results, target); close() }
            catch { message = error is CancellationError ? "Cancelled." : error.localizedDescription; running = false }
            worker = nil; task = nil
        }
    }
    private func close() {
        let callback = embeddedClose; embeddedClose = nil; callback?()
    }
}

enum ShelfPhaseWorker {
    static func error(_ message: String) -> NSError { NSError(domain: "DropShelf.PhaseOne", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    static func process(_ name: String, url: URL, folder: URL, whiteBackground: Bool = false, enhance: Bool = false, format: String = "png", quality: Double = 1, strength: Double = 0.45) throws -> [URL] {
        try Task.checkCancellation()
        if name == "Enhance Image Quality…" { return [try ImageActions.enhance(url: url, format: format, quality: quality, folder: folder, strength: strength)] }
        if name == "Remove Background…" {
            guard #available(macOS 14, *) else { throw error("Requires macOS 14 or later.") }
            let chosen = !whiteBackground && !["png", "tiff"].contains(format) ? "png" : format
            guard let type = UTType(filenameExtension: chosen), [.png,.jpeg,.heic,.tiff].contains(type) else { throw error("Unsupported output format.") }
            let image = try cutout(url, whiteBackground: whiteBackground, enhance: enhance, strength: strength)
            try Task.checkCancellation()
            return [try ImageActions.write(image, source: url, suffix: whiteBackground ? "-white" : "-transparent", type: type, folder: folder, properties: ImageActions.encodingProperties(type, quality))]
        }
        if let ext = ShelfJSONExports.actions[name] {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard url.pathExtension.lowercased() == "json", size <= ShelfDocumentFormats.maxBytes else { throw error("Choose a JSON file up to 5 MiB.") }
            let text = try ShelfDocumentFormats.decode(Data(contentsOf: url), source: "json")
            let dest = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent).appendingPathExtension(ext)
            let data: Data
            switch ext {
            case "xml": data = try ShelfJSONExports.xml(text)
            case "yaml": data = try ShelfJSONExports.yaml(text)
            case "sql": data = try ShelfJSONExports.sql(text)
            case "xlsx":
                let parts = try ShelfJSONExports.workbookParts(text)
                let staging = folder.appendingPathComponent(".xlsx-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: staging) }
                for (path, bytes) in parts {
                    let file = staging.appendingPathComponent(path)
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try bytes.write(to: file)
                }
                let archive = staging.appendingPathComponent("output.xlsx")
                _ = try run(URL(fileURLWithPath: "/usr/bin/zip"), ["-q", "-r", archive.path, "[Content_Types].xml", "_rels", "xl"], folder: folder, currentDirectory: staging)
                _ = try run(URL(fileURLWithPath: "/usr/bin/unzip"), ["-tq", archive.path], folder: folder)
                data = try Data(contentsOf: archive)
            default: throw error("Unsupported JSON export.")
            }
            try Task.checkCancellation()
            try ShelfWritableStorage.commit(data, to: dest)
            return [dest]
        }
        if name == "Convert CSV to JSON…" {
            let dest = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".json")
            try ShelfWritableStorage.commit(try csvJSON(url), to: dest); return [dest]
        }
        if name == "Export PDF Pages as PNG…" || name == "Export PDF Pages as JPEG…" {
            return try exportPDFPages(url, folder: folder, jpeg: name == "Export PDF Pages as JPEG…")
        }
        if ["Convert JSON Table to CSV…", "Convert TSV to JSON…", "Convert CSV to TSV…", "Convert TSV to CSV…"].contains(name) {
            let source = url.pathExtension.lowercased()
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard size <= ShelfDocumentFormats.maxBytes else { throw error("Choose a data file up to 5 MiB.") }
            let text = try ShelfDocumentFormats.decode(Data(contentsOf: url), source: source)
            let rows: [[String]]
            if source == "json" { rows = try ShelfTableConversion.jsonRows(text) }
            else { rows = try ShelfTableConversion.parse(text, separator: source == "tsv" ? "\t" : ",") }
            let ext = name == "Convert TSV to JSON…" ? "json" : name == "Convert CSV to TSV…" ? "tsv" : "csv"
            let data: Data
            if ext == "json" { data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted]) }
            else { data = ShelfTableConversion.encode(rows, separator: ext == "tsv" ? "\t" : ",") }
            let dest = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent).appendingPathExtension(ext)
            try Task.checkCancellation()
            try ShelfWritableStorage.commit(data, to: dest)
            return [dest]
        }
        if name == "Extract Embedded Images…" { return try extractImages(url, folder) }
        if name == "Export Slides as PNG…" || name == "Extract Presentation Text…" {
            let pdf = try convert(url, to: "pdf", folder: folder)
            guard let doc = PDFDocument(url: pdf), doc.pageCount > 0 else { throw error("Cannot open rendered presentation.") }
            var results: [URL] = []
            if name == "Extract Presentation Text…" {
                let content = (0..<doc.pageCount).map { "Slide \($0+1)\n" + (doc.page(at: $0)?.string ?? "") }.joined(separator: "\n\n")
                guard (doc.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { throw error("No searchable text in the rendered presentation.") }
                let dest = folder.appendingPathComponent("Slides.txt"); try ShelfWritableStorage.commit(Data(content.utf8), to: dest); results.append(dest)
            } else {
                for index in 0..<doc.pageCount {
                    try Task.checkCancellation()
                    guard let page = doc.page(at: index) else { throw error("Missing slide.") }
                    let bounds = page.bounds(for: .mediaBox)
                    let scale = min(2, 2400 / max(bounds.width, bounds.height))
                    let thumb = page.thumbnail(of: CGSize(width: bounds.width*scale, height: bounds.height*scale), for: .mediaBox)
                    guard let tiff = thumb.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { throw error("Cannot render slide.") }
                    let dest = folder.appendingPathComponent(String(format: "Slide-%03d.png", index+1)); try ShelfWritableStorage.commit(png, to: dest); results.append(dest)
                }
            }
            try FileManager.default.removeItem(at: pdf); return results
        }
        let formats = ["Convert Document to PDF…":"pdf", "Convert Presentation to ODP…":"odp", "Convert Document to TXT…":"txt", "Convert Document to RTF…":"rtf", "Convert First Worksheet to CSV…":"csv", "Convert Spreadsheet to XLSX…":"xlsx", "Convert Document to DOCX…":"docx", "Convert Presentation to PPTX…":"pptx", "Convert Document to HTML…":"html", "Convert Document to ODT…":"odt", "Convert Document to EPUB…":"epub", "Convert Spreadsheet to ODS…":"ods", "Convert Spreadsheet to XLS…":"xls"]
        guard let ext = formats[name] else { throw error("Unsupported action.") }
        let source = url.pathExtension.lowercased()
        if ShelfDocumentFormats.nativeText.contains(source), ShelfDocumentFormats.textOutputs.contains(ext), !(source == "csv" && ext == "pdf") {
            return [try convertPlainText(url, to: ext, folder: folder)]
        }
        return [try convert(url, to: ext, folder: folder)]
    }
    @available(macOS 14, *) private static func cutout(_ url: URL, whiteBackground: Bool, enhance: Bool, strength: Double = 0.45) throws -> CGImage {
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]), image.extent.width > 0, image.extent.height > 0 else { throw error("Cannot read image.") }
        let extent = image.extent
        guard extent.width * extent.height <= 80_000_000 else { throw error("Image is too large for safe background removal.") }
        let normalized = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let handler = VNImageRequestHandler(ciImage: normalized, options: [:]); let request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request]); try Task.checkCancellation()
        guard let observation = request.results?.first, !observation.allInstances.isEmpty else { throw error("No foreground subject found.") }
        let mask = CIImage(cvPixelBuffer: try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler))
        let transparent = CIImage(color: whiteBackground ? CIColor(red: 1, green: 1, blue: 1, alpha: 1) : CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: normalized.extent)
        let foreground = enhance ? normalized.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.45]).cropped(to: normalized.extent) : normalized
        let blended = foreground.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: transparent, kCIInputMaskImageKey: mask]).cropped(to: normalized.extent)
        let result = whiteBackground ? blended.composited(over: transparent).cropped(to: normalized.extent) : blended
        guard let output = ShelfStillImageRender.render(result, extent: normalized.extent) else { throw error("Could not render foreground.") }
        return output
    }
    // Plain-text inputs use local system frameworks, not a third-party office suite.
    private static func exportPDFPages(_ url: URL, folder: URL, jpeg: Bool) throws -> [URL] {
        guard let doc = PDFDocument(url: url), !doc.isLocked, doc.pageCount > 0 else { throw error("Cannot read PDF. Unlock it first if password protected.") }
        var output: [URL] = []
        for i in 0..<doc.pageCount {
            try Task.checkCancellation()
            let dest = folder.appendingPathComponent("Page-" + String(i + 1)).appendingPathExtension(jpeg ? "jpg" : "png")
            let data: Data = try autoreleasepool {
                guard let page = doc.page(at: i) else { throw error("Missing PDF page.") }
                let b = page.bounds(for: .cropBox)
                guard b.width.isFinite, b.height.isFinite, b.width > 0, b.height > 0 else { throw error("Invalid page size.") }
                let scale = min(2, 2400 / max(b.width, b.height))
                let thumbnail = page.thumbnail(of: CGSize(width: max(1, b.width * scale), height: max(1, b.height * scale)), for: .cropBox)
                guard let tiff = thumbnail.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                      let bytes = rep.representation(using: jpeg ? .jpeg : .png, properties: jpeg ? [.compressionFactor: 0.92] : [:]) else { throw error("Cannot render PDF page.") }
                return bytes
            }
            try ShelfWritableStorage.commit(data, to: dest)
            output.append(dest)
        }
        return output
    }
    private static func convertPlainText(_ url: URL, to ext: String, folder: URL) throws -> URL {
        let source = url.pathExtension.lowercased()
        guard source != ext else { throw error("Source and output formats are identical.") }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= ShelfDocumentFormats.maxBytes else {
            throw error("Choose a text file up to 5 MiB.")
        }
        let raw = try Data(contentsOf: url)
        let text = try ShelfDocumentFormats.decode(raw, source: source)
        try Task.checkCancellation()
        let dest = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent).appendingPathExtension(ext)
        let data: Data
        switch ext {
        case "txt": data = Data(text.utf8)
        case "rtf": data = ShelfDocumentFormats.rtf(text)
        case "html": data = ShelfTableConversion.html(text)
        case "docx": data = try PDFWordConverter.textDocument(text)
        case "pdf": data = try plainTextPDF(text, monospaced: source != "txt" && source != "text")
        default: throw error("Unsupported text output.")
        }
        try Task.checkCancellation()
        try ShelfWritableStorage.commit(data, to: dest)
        return dest
    }
    private static func plainTextPDF(_ text: String, monospaced: Bool) throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else { throw error("Cannot create PDF.") }
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw error("Cannot create PDF context.") }
        var finalized = false
        defer { if !finalized { context.closePDF() } }
        let font = CTFontCreateWithName((monospaced ? "Menlo" : "Helvetica") as CFString, 11, nil)
        let attr = NSAttributedString(string: text.isEmpty ? " " : text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let setter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
        let path = CGPath(rect: box.insetBy(dx: 42, dy: 42), transform: nil)
        var offset = 0, pages = 0
        while offset < attr.length {
            try Task.checkCancellation()
            guard pages < 2000 else { throw error("Text exceeds the 2,000-page PDF safety limit.") }
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: offset, length: 0), path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.location == offset, visible.length > 0 else { throw error("Cannot lay out text.") }
            context.beginPDFPage(nil); CTFrameDraw(frame, context); context.endPDFPage()
            offset += visible.length; pages += 1
        }
        context.closePDF(); finalized = true
        let result = data as Data
        guard (PDFDocument(data: result)?.pageCount ?? 0) == pages else { throw error("Invalid PDF output.") }
        return result
    }
    private static func convert(_ url: URL, to ext: String, folder: URL) throws -> URL {
        let executable = URL(fileURLWithPath: "/Applications/LibreOffice.app/Contents/MacOS/soffice")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            if url.pathExtension.lowercased() == "pages" { throw error("Pages documents need a compatible LibreOffice import filter. Install LibreOffice, or open the document in Apple Pages and use File > Export To > Word or PDF.") }
            throw error("Install the free LibreOffice app in Applications for document rendering.")
        }
        if ["html", "htm"].contains(url.pathExtension.lowercased()), ["docx", "rtf", "epub"].contains(ext) {
            // Import into Writer first; the HTML/Web document service cannot export every Writer format directly.
            let staging = folder.appendingPathComponent(".writer-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: staging) }
            let writer = try convert(url, to: "odt", folder: staging)
            return try convert(writer, to: ext, folder: folder)
        }
        let profile = folder.appendingPathComponent(".lo-profile", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: profile) }
        _ = try run(executable, ["-env:UserInstallation=\(profile.absoluteString)", "--headless", "--convert-to", ext, "--outdir", folder.path, url.path], folder: folder, captureErrors: true)
        let dest = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent).appendingPathExtension(ext)
        guard let size = try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            if url.pathExtension.lowercased() == "pages" { throw error("This Pages document could not be imported. Open it in Apple Pages and export to Word or PDF, then retry.") }
            throw error("LibreOffice could not convert \(url.lastPathComponent). This format may not be supported.")
        }
        if ext == "pdf", (PDFDocument(url: dest)?.pageCount ?? 0) == 0 { throw error("Invalid PDF output.") }
        return dest
    }
    // CSV fields support quoted commas, escaped quotes and multiline values.
    // Use arrays to preserve duplicate headings and uneven rows without loss.
    private static func csvJSON(_ url: URL) throws -> Data {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 25_000_000 else { throw error("CSV is too large.") }
        guard var text = String(data: try Data(contentsOf: url), encoding: .utf8) else { throw error("CSV must use UTF-8 encoding.") }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        let rows = try ShelfTableConversion.parse(text, separator: ",")
        return try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
    }
    private static func extractImages(_ url: URL, _ folder: URL) throws -> [URL] {
        let unzip = URL(fileURLWithPath: "/usr/bin/unzip")
        let list = try run(unzip, ["-Z1", url.path], folder: folder)
        guard let names = String(data: list, encoding: .utf8) else { throw error("Cannot read document package.") }
        let entries = names.split(separator: "\n").map(String.init).filter { n in
            let parts = n.split(separator: "/")
            return parts.count == 3 && ["ppt","word","xl"].contains(String(parts[0])) && parts[1] == "media" && n.rangeOfCharacter(from: CharacterSet(charactersIn: "*?[]\\")) == nil && UTType(filenameExtension: URL(fileURLWithPath: n).pathExtension)?.conforms(to: .image) == true
        }
        guard !entries.isEmpty, entries.count <= 500 else { throw error("No embedded images, or too many images.") }
        var output: [URL] = []
        for (i, entry) in entries.enumerated() {
            try Task.checkCancellation()
            let data = try run(unzip, ["-p", url.path, entry], folder: folder)
            guard !data.isEmpty else { throw error("Empty embedded image.") }
            let dest = folder.appendingPathComponent("\(i+1)-" + URL(fileURLWithPath: entry).lastPathComponent)
            try ShelfWritableStorage.commit(data, to: dest); output.append(dest)
        }
        return output
    }
    private static func run(_ executable: URL, _ args: [String], folder: URL, captureErrors: Bool = false, currentDirectory: URL? = nil) throws -> Data {
        let log = folder.appendingPathComponent(".process-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: log.path, contents: nil) else { throw error("Cannot create process output.") }
        defer { try? FileManager.default.removeItem(at: log) }
        let handle = try FileHandle(forWritingTo: log); defer { try? handle.close() }
        let p = Process(); p.executableURL = executable; p.arguments = args; p.currentDirectoryURL = currentDirectory; p.standardOutput = handle; p.standardError = captureErrors ? handle : FileHandle.nullDevice
        try p.run(); let started = Date()
        while p.isRunning {
            if Task.isCancelled || Date().timeIntervalSince(started) > 180 || ((try? log.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 100_000_000 {
                p.terminate(); p.waitUntilExit(); try Task.checkCancellation(); throw error("Conversion exceeded time or size limit.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard p.terminationStatus == 0 else {
            let details = captureErrors ? String(decoding: (try? Data(contentsOf: log).suffix(1200)) ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            throw error("Document tool exited with error \(p.terminationStatus)." + (details.isEmpty ? "" : "\n" + details))
        }
        guard ((try? log.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) <= 100_000_000 else { throw error("Process output too large.") }
        return try Data(contentsOf: log)
    }
}


// Foundation-only format rules and lossless text decoding. JSON is validated,
// not reserialized: exact numbers, whitespace, duplicate keys and key order
// are retained in the displayed document text.
enum ShelfDocumentFormats {
    static let nativeText: Set<String> = ["txt", "text", "json", "md", "markdown", "log", "xml", "yaml", "yml", "tsv", "csv"]
    static let sources = nativeText.union(["doc", "docx", "odt", "rtf", "pages", "html", "htm"])
    static let textOutputs: Set<String> = ["txt", "rtf", "docx", "pdf", "html"]
    static let maxBytes = 5 * 1024 * 1024
    private static func error(_ message: String) -> NSError {
        NSError(domain: "DropShelf.DocumentConversion", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    static func decode(_ data: Data, source: String) throws -> String {
        guard data.count <= maxBytes else { throw error("Choose a text file up to 5 MiB.") }
        let text: String?
        if data.starts(with: [0xFF, 0xFE, 0, 0]) || data.starts(with: [0, 0, 0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf32)
        } else if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16)
        } else {
            text = String(data: data, encoding: .utf8)
        }
        guard var value = text else { throw error("Unsupported encoding. Save as UTF-8 or Unicode with a byte-order mark.") }
        if value.first == "\u{FEFF}" { value.removeFirst() }
        guard !value.unicodeScalars.contains(where: { $0.value < 32 && ![9,10,13].contains($0.value) || $0.value == 0xFFFE || $0.value == 0xFFFF }) else {
            throw error("Input contains binary or unsupported control characters.")
        }
        if source == "json" {
            do { _ = try JSONSerialization.jsonObject(with: Data(value.utf8), options: [.fragmentsAllowed]) }
            catch { throw Self.error("Invalid or unsupported JSON. Check its syntax before conversion.") }
        }
        return value
    }
    static func rtf(_ text: String) -> Data {
        var output = "{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0 Helvetica;}}\\uc1\\f0\\fs22\n"
        // Normalize CRLF to a single paragraph break. RTF Unicode is signed UTF-16.
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for unit in normalized.utf16 {
            switch unit {
            case 10: output += "\\par\n"
            case 9: output += "\\tab "
            case 92, 123, 125: output += "\\" + String(UnicodeScalar(unit)!)
            case 32...126: output += String(UnicodeScalar(unit)!)
            default: output += "\\u\(Int16(bitPattern: unit))?"
            }
        }
        output += "}"
        return Data(output.utf8)
    }
}

enum ShelfTableConversion {
    private static func error(_ message: String) -> NSError {
        NSError(domain: "DropShelf.TableConversion", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    static func parse(_ text: String, separator: Character) throws -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = "", quoted = false, closed = false
        guard separator.unicodeScalars.count == 1, let delimiter = separator.unicodeScalars.first else { throw error("Invalid delimiter.") }
        var iterator = text.unicodeScalars.makeIterator(), pending = iterator.next()
        while let c = pending {
            pending = iterator.next()
            if quoted {
                if c == "\"" { if pending == "\"" { field.unicodeScalars.append(c); pending = iterator.next() } else { quoted = false; closed = true } }
                else { field.unicodeScalars.append(c) }
            } else if c == delimiter { row.append(field); field = ""; closed = false }
            else if c == "\n" || c == "\r" {
                if c == "\r", pending == "\n" { pending = iterator.next() }
                row.append(field); rows.append(row); row = []; field = ""; closed = false
                try Task.checkCancellation()
            } else if c == "\"", field.isEmpty, !closed { quoted = true }
            else if closed || c == "\"" { throw error("Malformed CSV quoting.") }
            else { field.unicodeScalars.append(c) }
        }
        guard !quoted else { throw error("Unclosed CSV quoted field.") }
        if !row.isEmpty || !field.isEmpty || closed { row.append(field); rows.append(row) }
        return rows
    }
    static func jsonRows(_ text: String) throws -> [[String]] {
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8))
        func cell(_ value: Any) throws -> String {
            if value is NSNull { return "" }
            if let string = value as? String { return string }
            if let number = value as? NSNumber {
                // JSONSerialization preserves many integers but does not promise arbitrary numeric precision.
                return try String(data: JSONSerialization.data(withJSONObject: number, options: [.fragmentsAllowed]), encoding: .utf8) ?? ""
            }
            throw error("Nested arrays and objects are not flat table cells. Convert to Word or TXT instead.")
        }
        if let matrix = value as? [[Any]], !matrix.isEmpty {
            guard matrix.allSatisfy({ !$0.isEmpty }) else { throw error("Empty JSON rows cannot be represented as CSV without losing information.") }
            return try matrix.map { try $0.map(cell) }
        }
        if let objects = value as? [[String: Any]], !objects.isEmpty {
            let keys = Set(objects.flatMap { $0.keys }).sorted()
            guard !keys.isEmpty, objects.count <= 100_000, keys.count <= 1024, objects.count <= 1_000_000 / keys.count else { throw error("Table is empty or too large.") }
            return [keys] + (try objects.map { row in try keys.map { try cell(row[$0] ?? NSNull()) } })
        }
        throw error("Choose a JSON array of rows or flat objects.")
    }
    static func encode(_ rows: [[String]], separator: Character) -> Data {
        // RFC-style quoted fields preserve delimiters, quotes and newlines.
        let result = rows.map { row in
            row.map { field in
                var escaped = "\""
                for scalar in field.unicodeScalars {
                    if scalar == "\"" { escaped += "\"\"" } else { escaped.unicodeScalars.append(scalar) }
                }
                return escaped + "\""
            }.joined(separator: String(separator))
        }.joined(separator: "\r\n")
        return Data((result + (rows.isEmpty ? "" : "\r\n")).utf8)
    }
    static func html(_ text: String) -> Data {
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        return Data(("<!doctype html><html><head><meta charset=\"utf-8\"><title>Converted document</title></head><body><pre style=\"white-space:pre-wrap;overflow-wrap:anywhere\">" + escaped + "</pre></body></html>").utf8)
    }
}

private struct ShelfPhasePanelView: View {
    @ObservedObject var model: ShelfPhasePanel
    var body: some View {
        model.view
    }
}

// Foundation-only structured JSON exports. Text cells are deliberate: no formula
// evaluation and no spreadsheet inference of dates or leading-zero identifiers.
enum ShelfJSONExports {
    static let actions = ["Convert JSON to XML…":"xml", "Convert JSON to YAML…":"yaml", "Convert JSON Table to SQL…":"sql", "Convert JSON Table to XLSX…":"xlsx"]
    private static func error(_ message: String) -> NSError {
        NSError(domain: "DropShelf.JSONExport", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private static func scalar(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
    }
    private static func escapeXML(_ text: String) throws -> String {
        guard text.unicodeScalars.allSatisfy({ s in
            let v = s.value
            return v == 9 || v == 10 || v == 13 || (0x20...0xD7FF).contains(v) || (0xE000...0xFFFD).contains(v) || (0x10000...0x10FFFF).contains(v)
        }) else { throw error("This value contains a character that XML 1.0 cannot represent.") }
        return text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "\r", with: "&#13;")
    }
    static func xml(_ text: String) throws -> Data {
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        func node(_ v: Any, _ depth: Int) throws -> String {
            guard depth <= 64 else { throw error("JSON nesting exceeds 64 levels.") }
            try Task.checkCancellation()
            if let obj = v as? [String: Any] {
                var out = "<object>"
                for key in obj.keys.sorted() { out += "<entry><key>" + (try escapeXML(key)) + "</key>" + (try node(obj[key]!, depth+1)) + "</entry>" }
                return out + "</object>"
            }
            if let arr = v as? [Any] { return "<array>" + (try arr.map { try node($0, depth+1) }.joined()) + "</array>" }
            if v is NSNull { return "<null/>" }
            if let str = v as? String { return "<string>" + (try escapeXML(str)) + "</string>" }
            let raw = try scalar(v)
            let tag = ["true", "false"].contains(raw) ? "boolean" : "number"
            return "<\(tag)>\(raw)</\(tag)>"
        }
        return Data(("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<json>" + (try node(value, 0)) + "</json>\n").utf8)
    }
    static func yaml(_ text: String) throws -> Data {
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        func container(_ v: Any) -> Bool {
            if let a = v as? [Any] { return !a.isEmpty }
            if let o = v as? [String:Any] { return !o.isEmpty }
            return false
        }
        // JSON quoted strings are valid YAML 1.2 double-quoted scalars.
        func lines(_ v: Any, _ depth: Int) throws -> String {
            guard depth <= 64 else { throw error("JSON nesting exceeds 64 levels.") }
            try Task.checkCancellation()
            let pad = String(repeating: "  ", count: depth)
            if let obj = v as? [String:Any], !obj.isEmpty {
                return try obj.keys.sorted().map { key in
                    let item = obj[key]!, label = try scalar(key)
                    if container(item) { return pad + label + ":\n" + (try lines(item, depth+1)) }
                    return pad + label + ": " + (try scalar(item))
                }.joined(separator: "\n")
            }
            if let arr = v as? [Any], !arr.isEmpty {
                return try arr.map { item in
                    if container(item) { return pad + "-\n" + (try lines(item, depth+1)) }
                    return pad + "- " + (try scalar(item))
                }.joined(separator: "\n")
            }
            return pad + (try scalar(v))
        }
        return Data(("%YAML 1.2\n---\n" + (try lines(value, 0)) + "\n").utf8)
    }
    private static func table(_ text: String) throws -> (headers: [String], rows: [[String]]) {
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8))
        let rows = try ShelfTableConversion.jsonRows(text)
        guard !rows.isEmpty, rows.count <= 100_001, let width = rows.map(\.count).max(), width > 0, width <= 1024, rows.count <= 1_000_000 / width else { throw error("Table exceeds 100,000 rows, 1,024 columns or one million cells.") }
        if value is [[String:Any]] { return (rows[0], Array(rows.dropFirst())) }
        guard rows.allSatisfy({ $0.count == width }) else { throw error("Choose a rectangular JSON table with the same number of cells in each row.") }
        return ((1...width).map { "column_\($0)" }, rows)
    }
    static func sql(_ text: String) throws -> Data {
        let t = try table(text)
        // SQLite-compatible SQL script. Column names are generated, original
        // labels are stored in a metadata table; arbitrary text uses hex literals.
        func literal(_ s: String) -> String { "CAST(X'" + s.utf8.map { String(format: "%02X", $0) }.joined() + "' AS TEXT)" }
        let columns = t.headers.indices.map { "column_\($0+1)" }
        var out = "-- SQLite SQL; import into an empty database. All values are text.\nBEGIN TRANSACTION;\nCREATE TABLE json_data (" + columns.map { $0 + " TEXT" }.joined(separator: ", ") + ");\nCREATE TABLE json_columns (position INTEGER PRIMARY KEY, label TEXT);\n"
        for (i, name) in t.headers.enumerated() { out += "INSERT INTO json_columns VALUES (\(i+1), \(literal(name)));\n" }
        for row in t.rows { try Task.checkCancellation(); out += "INSERT INTO json_data VALUES (" + row.map(literal).joined(separator: ", ") + ");\n" }
        return Data((out + "COMMIT;\n").utf8)
    }
    static func workbookParts(_ text: String) throws -> [String: Data] {
        let t = try table(text)
        let ns = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let pkg = "http://schemas.openxmlformats.org/package/2006/relationships"
        let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        func column(_ i: Int) -> String {
            var n = i+1, s = ""
            while n > 0 { n -= 1; s = String(UnicodeScalar(65 + n % 26)!) + s; n /= 26 }
            return s
        }
        var sheet = declaration + "<worksheet xmlns=\"\(ns)\"><sheetData>"
        for (i, row) in ([t.headers] + t.rows).enumerated() {
            try Task.checkCancellation()
            sheet += "<row r=\"\(i+1)\">"
            for (j, value) in row.enumerated() {
                guard value.utf16.count <= 32767 else { throw error("Excel cells cannot contain more than 32,767 UTF-16 code units.") }
                // Escape OOXML's special _xHHHH_ markers, as well as XML characters.
                let escapedMarkers = value.replacingOccurrences(of: "_(?=[xX][0-9A-Fa-f]{4}_)", with: "_x005F_", options: .regularExpression)
                let body = try escapeXML(escapedMarkers)
                sheet += "<c r=\"\(column(j))\(i+1)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(body)</t></is></c>"
            }
            sheet += "</row>"
        }
        sheet += "</sheetData></worksheet>"
        let parts = [
            "[Content_Types].xml": "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/><Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/></Types>",
            "_rels/.rels": "<Relationships xmlns=\"\(pkg)\"><Relationship Id=\"rId1\" Type=\"\(rel)/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>",
            "xl/workbook.xml": "<workbook xmlns=\"\(ns)\" xmlns:r=\"\(rel)\"><sheets><sheet name=\"JSON Data\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>",
            "xl/_rels/workbook.xml.rels": "<Relationships xmlns=\"\(pkg)\"><Relationship Id=\"rId1\" Type=\"\(rel)/worksheet\" Target=\"worksheets/sheet1.xml\"/></Relationships>",
            "xl/worksheets/sheet1.xml": sheet
        ]
        return parts.mapValues { Data($0.utf8) }
    }
}
