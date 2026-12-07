import AppKit
import PDFKit
import CoreGraphics
import UniformTypeIdentifiers

enum PDFToolkit {
    static func error(_ message: String) -> NSError {
        NSError(domain: "DropShelf.PDF", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    @MainActor static func prompt(_ title: String, detail: String, initial: String = "", secure: Bool = false) -> String? {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
        let field: NSTextField = secure ? NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24)) : NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = initial; alert.accessoryView = field
        alert.addButton(withTitle: "Continue"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
    static func pages(_ text: String, count: Int) throws -> [Int] {
        var result: [Int] = []
        for token in text.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = token.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard (1...2).contains(parts.count), let a = Int(parts[0]), let b = Int(parts.last ?? ""), a >= 1, b >= a, b <= count else { throw error("Enter valid page numbers or ranges within 1–\(count).") }
            result.append(contentsOf: (a...b).map { $0 - 1 })
        }
        guard !result.isEmpty, Set(result).count == result.count else { throw error("Choose distinct pages.") }
        return result
    }
    static func subset(_ doc: PDFDocument, indices: [Int], cancelled: () -> Bool = { false }) throws -> Data {
        let out = PDFDocument()
        for index in indices {
            if cancelled() { throw CancellationError() }
            try autoreleasepool {
                guard let page = doc.page(at: index)?.copy() as? PDFPage else { throw error("Cannot copy page.") }
                out.insert(page, at: out.pageCount)
            }
        }
        if cancelled() { throw CancellationError() }
        guard let data = out.dataRepresentation(), out.pageCount > 0 else { throw error("No output pages.") }; return data
    }
    static func compress(_ doc: PDFDocument, dpi: CGFloat, quality: CGFloat, cancelled: () -> Bool) throws -> Data {
        guard !doc.isLocked, !doc.isEncrypted, doc.pageCount > 0 else { throw error("Encrypted or empty PDFs are not compressed.") }
        if cancelled() { throw CancellationError() }
        var options: [PDFDocumentWriteOption: Any] = [:]
        // PDFKit image optimization options were introduced in macOS 13.4.
        // On earlier supported systems, use the existing validated PDF rewrite.
        if #available(macOS 13.4, *) {
            if quality < 0.8 { options[.saveImagesAsJPEGOption] = true }
            if quality < 0.4 { options[.optimizeImagesForScreenOption] = true }
        }
        guard let data = doc.dataRepresentation(options: options), let out = PDFDocument(data: data),
              out.pageCount == doc.pageCount, !out.isLocked else { throw error("Cannot verify compressed PDF.") }
        for i in 0..<doc.pageCount {
            if cancelled() { throw CancellationError() }
            guard let a = doc.page(at: i), let b = out.page(at: i), a.string == b.string,
                  a.rotation == b.rotation, a.bounds(for: .mediaBox) == b.bounds(for: .mediaBox),
                  a.bounds(for: .cropBox) == b.bounds(for: .cropBox),
                  a.annotations.count == b.annotations.count,
                  zip(a.annotations, b.annotations).allSatisfy({ $0.0.type == $0.1.type && $0.0.bounds == $0.1.bounds && $0.0.url == $0.1.url && $0.0.widgetStringValue == $0.1.widgetStringValue }) else {
                throw error("Compression changed page content or annotations. Original preserved.")
            }
        }
        guard (doc.outlineRoot?.numberOfChildren ?? 0) == (out.outlineRoot?.numberOfChildren ?? 0) else { throw error("Compression changed document bookmarks.") }
        return data
    }
    static var libreOffice: String? {
        let candidates = ["/Applications/LibreOffice.app/Contents/MacOS/soffice", NSHomeDirectory() + "/Applications/LibreOffice.app/Contents/MacOS/soffice"]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }
    static func wordPDF(_ urls: [URL], cancelled: () -> Bool) throws -> Data {
        guard let executable = libreOffice else { throw error("Install free LibreOffice in Applications to convert Word documents with layout preservation.") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = PDFDocument()
        for (i, url) in urls.enumerated() {
            let folder = root.appendingPathComponent(String(i), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["-env:UserInstallation=\(root.appendingPathComponent("profile").absoluteString)", "--headless", "--convert-to", "pdf:writer_pdf_Export", "--outdir", folder.path, url.path]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            if cancelled() { throw CancellationError() }
            try process.run()
            let deadline = ProcessInfo.processInfo.systemUptime + 120
            while process.isRunning {
                if cancelled() || ProcessInfo.processInfo.systemUptime >= deadline {
                    process.terminate()
                    if cancelled() { throw CancellationError() }
                    throw error("Word conversion timed out after 120 seconds.")
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            let output = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".pdf")
            guard process.terminationStatus == 0, let doc = PDFDocument(url: output), doc.pageCount > 0 else { throw error("Word conversion failed: \(url.lastPathComponent)") }
            for n in 0..<doc.pageCount {
                if cancelled() { throw CancellationError() }
                try autoreleasepool {
                    guard let page = doc.page(at: n)?.copy() as? PDFPage else { throw error("Cannot copy converted page.") }
                    result.insert(page, at: result.pageCount)
                }
            }
        }
        guard let data = result.dataRepresentation() else { throw error("Cannot save converted PDF.") }; return data
    }
}
