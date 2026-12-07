import XCTest
import PDFKit
import AppKit
@testable import ShelfDemo

final class ShelfPhaseOneTests: XCTestCase {
    @MainActor func testExistingFolderRuleDecodesWithoutOrganization() async throws {
        let data = Data("""
        {"id":"00000000-0000-0000-0000-000000000001","path":"/tmp/example","enabled":true,"filter":"All files","newShelf":false,"recursive":false,"delayProcessing":false,"nameContains":""}
        """.utf8)
        let rule = try JSONDecoder().decode(ShelfFolderRule.self, from: data)
        XCTAssertNil(rule.organization)
        XCTAssertTrue(rule.enabled)
    }
    @MainActor func testOrganizationCategories() async {
        XCTAssertEqual(ShelfOrganization.category(URL(fileURLWithPath: "/tmp/file.pdf")), "Documents")
        XCTAssertEqual(ShelfOrganization.category(URL(fileURLWithPath: "/tmp/file.png")), "Images")
        XCTAssertEqual(ShelfOrganization.category(URL(fileURLWithPath: "/tmp/file.dmg")), "Installers")
        XCTAssertEqual(ShelfOrganization.category(URL(fileURLWithPath: "/tmp/file.zip")), "Archives")
    }
    @MainActor func testFileActionsRespectSelection() async {
        XCTAssertTrue(ShelfPhaseOneActions.options([URL(fileURLWithPath: "/tmp/deck.pptx")]).contains("Convert Document to PDF…"))
        XCTAssertFalse(ShelfPhaseOneActions.options([URL(fileURLWithPath: "/tmp/deck.pptx"), URL(fileURLWithPath: "/tmp/image.png")]).contains("Remove Background…"))
        XCTAssertTrue(ShelfPhaseOneActions.options([]).isEmpty)
    }
    @MainActor func testOrganizationCopyDoesNotOverwrite() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let incoming = root.appendingPathComponent("in"), out = root.appendingPathComponent("out")
        try fm.createDirectory(at: incoming, withIntermediateDirectories: true); try fm.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let src = incoming.appendingPathComponent("test.txt"), existing = out.appendingPathComponent("test.txt")
        try Data("new".utf8).write(to: src); try Data("old".utf8).write(to: existing)
        var rule = ShelfOrganizationRule(); rule.action = "Copy"; rule.destination = out.path
        let result = ShelfOrganization.organize([src], rule: rule, monitors: [])
        XCTAssertEqual(result.urls.count, 1)
        XCTAssertEqual(try Data(contentsOf: existing), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: src), Data("new".utf8))
        XCTAssertNotEqual(result.urls.first, existing)
    }
}

extension ShelfPhaseOneTests {
    @MainActor func testExpandedDocumentActions() {
        for ext in ["json", "txt", "md", "pages", "log", "xml", "yaml", "tsv"] {
            let options = ShelfPhaseOneActions.options([URL(fileURLWithPath: "/tmp/input.\(ext)")])
            XCTAssertTrue(options.contains("Convert Document to DOCX…"), ext)
            XCTAssertTrue(options.contains("Convert Document to PDF…"), ext)
            XCTAssertTrue(options.contains("Convert Document to RTF…"), ext)
            XCTAssertEqual(options.contains("Convert Document to TXT…"), ext != "txt", ext)
        }
        let mixed = ShelfPhaseOneActions.options([URL(fileURLWithPath: "/tmp/a.json"), URL(fileURLWithPath: "/tmp/b.png")])
        XCTAssertFalse(mixed.contains("Convert Document to DOCX…"))
    }
    func testJSONLiteralPreservationAndEncoding() throws {
        let text = "{\"large\":9007199254740993, \"name\":\"नमस्ते\", \"a\":1, \"a\":2}"
        XCTAssertEqual(try ShelfDocumentFormats.decode(Data(text.utf8), source: "json"), text)
        XCTAssertEqual(try ShelfDocumentFormats.decode(text.data(using: .utf16)!, source: "json"), text)
        XCTAssertThrowsError(try ShelfDocumentFormats.decode(Data("{bad".utf8), source: "json"))
        XCTAssertThrowsError(try ShelfDocumentFormats.decode(Data([0, 1, 2]), source: "txt"))
    }
    func testNativeTextDocumentOutputs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("input.json")
        let text = "{\"title\": \"Example & text\", \"number\": 9007199254740993}"
        try Data(text.utf8).write(to: source)
        let txt = try XCTUnwrap(ShelfPhaseWorker.process("Convert Document to TXT…", url: source, folder: root).first)
        XCTAssertEqual(try String(contentsOf: txt, encoding: .utf8), text)
        let pdf = try XCTUnwrap(ShelfPhaseWorker.process("Convert Document to PDF…", url: source, folder: root).first)
        let document = try XCTUnwrap(PDFDocument(url: pdf))
        XCTAssertGreaterThan(document.pageCount, 0)
        XCTAssertTrue(document.string?.contains("9007199254740993") == true)
        let docx = try XCTUnwrap(ShelfPhaseWorker.process("Convert Document to DOCX…", url: source, folder: root).first)
        XCTAssertEqual(Array(try Data(contentsOf: docx).prefix(2)), [0x50, 0x4B])
        let rtf = try XCTUnwrap(ShelfPhaseWorker.process("Convert Document to RTF…", url: source, folder: root).first)
        XCTAssertTrue(try String(contentsOf: rtf, encoding: .utf8).hasPrefix("{\\rtf1"))
        XCTAssertEqual(try Data(contentsOf: source), Data(text.utf8))
        XCTAssertThrowsError(try ShelfPhaseWorker.process("Convert Document to TXT…", url: source, folder: root))
    }
}

extension ShelfPhaseOneTests {
    @MainActor func testActionLabelsKeepDispatchIdentity() {
        let menu = NSMenu()
        let row = NSMenuItem(title: "Convert PDF to Word…", action: nil, keyEquivalent: "")
        row.representedObject = "original-action…"
        menu.addItem(row)
        SmartFileActions.cleanMenuLabels(menu)
        XCTAssertEqual(row.title, "Convert PDF to Word")
        XCTAssertEqual(row.representedObject as? String, "original-action…")
        XCTAssertEqual(SmartFileActions.cleanActionLabel("Copy to..."), "Copy to")
        XCTAssertEqual(SmartFileActions.cleanActionLabel("More… options"), "More… options")
    }
    @MainActor func testNewActionsRespectFormats() {
        func options(_ ext: String) -> [String] { ShelfPhaseOneActions.options([URL(fileURLWithPath: "/tmp/sample." + ext)]) }
        XCTAssertTrue(options("pdf").contains("Export PDF Pages as PNG…"))
        XCTAssertTrue(options("pdf").contains("Export PDF Pages as JPEG…"))
        XCTAssertTrue(options("json").contains("Convert JSON Table to CSV…"))
        XCTAssertTrue(options("tsv").contains("Convert TSV to JSON…"))
        XCTAssertFalse(options("csv").contains("Convert First Worksheet to CSV…"))
        XCTAssertFalse(options("odp").contains("Convert Presentation to ODP…"))
        XCTAssertTrue(options("xlsx").contains("Convert Spreadsheet to ODS…"))
        XCTAssertFalse(options("png").contains("Convert JSON Table to CSV…"))
    }
    func testTableAndHTMLConversion() throws {
        let rows = [["a,b", "quoted \"word\"", "line\nbreak", ""], ["नमस्ते", "x\ty", "", ""]]
        for separator: Character in [",", "\t"] {
            let text = String(decoding: ShelfTableConversion.encode(rows, separator: separator), as: UTF8.self)
            XCTAssertEqual(try ShelfTableConversion.parse(text, separator: separator), rows)
        }
        XCTAssertEqual(try ShelfTableConversion.jsonRows("[{\"b\":true,\"a\":12}]"), [["a","b"],["12","true"]])
        XCTAssertThrowsError(try ShelfTableConversion.jsonRows("[{\"a\":{\"b\":1}}]"))
        XCTAssertTrue(String(decoding: ShelfTableConversion.html("<script>&"), as: UTF8.self).contains("&lt;script&gt;&amp;"))
    }
    func testPDFImageExport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("input.txt")
        try Data("PDF image test".utf8).write(to: src)
        let pdf = try XCTUnwrap(ShelfPhaseWorker.process("Convert Document to PDF…", url: src, folder: root).first)
        let png = try XCTUnwrap(ShelfPhaseWorker.process("Export PDF Pages as PNG…", url: pdf, folder: root).first)
        XCTAssertNotNil(NSImage(contentsOf: png))
        let jpg = try XCTUnwrap(ShelfPhaseWorker.process("Export PDF Pages as JPEG…", url: pdf, folder: root).first)
        XCTAssertNotNil(NSImage(contentsOf: jpg))
    }
}

extension ShelfPhaseOneTests {
    func testScalarDelimitersAndZeroColumnRows() throws {
        let rows = [["\u{0301}", "sample"], ["\u{0301}\"", "x\r\ny"]]
        for separator: Character in [",", "\t"] {
            let csv = String(decoding: ShelfTableConversion.encode(rows, separator: separator), as: UTF8.self)
            XCTAssertEqual(try ShelfTableConversion.parse(csv, separator: separator), rows)
        }
        XCTAssertThrowsError(try ShelfTableConversion.jsonRows("[[],[1]]"))
    }
    @MainActor func testCleanLabelPlacement() {
        let name = "Convert JSON Table to CSV…", key = ShelfActionPreferences.key(name)
        let defaults = UserDefaults.standard, old = defaults.object(forKey: key)
        defer { if let old { defaults.set(old, forKey: key) } else { defaults.removeObject(forKey: key) } }
        let root = NSMenu(), sub = NSMenu(), entry = NSMenuItem(title: "All Actions", action: nil, keyEquivalent: "")
        root.addItem(entry); entry.submenu = sub
        let row = NSMenuItem(title: SmartFileActions.cleanActionLabel(name), action: nil, keyEquivalent: "")
        row.representedObject = "phase1:" + name; sub.addItem(row)
        defaults.set("main", forKey: key); ShelfActionPreferences.apply(to: root, submenu: entry)
        XCTAssertTrue(row.menu === root)
        defaults.set("hidden", forKey: key); ShelfActionPreferences.apply(to: root, submenu: entry)
        XCTAssertNil(row.menu)
    }
}

extension ShelfPhaseOneTests {
    @MainActor func testStructuredJSONExports() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("sample.json")
        let original = Data(#"[{"name":"தமிழ்","code":"001","note":"=2+2"}]"#.utf8)
        try original.write(to: source)
        for (action, ext) in ShelfJSONExports.actions {
            XCTAssertTrue(ShelfPhaseOneActions.options([source]).contains(action))
            let output = try XCTUnwrap(ShelfPhaseWorker.process(action, url: source, folder: root).first)
            XCTAssertEqual(output.pathExtension, ext)
            let bytes = try Data(contentsOf: output)
            XCTAssertFalse(bytes.isEmpty)
            if ext == "xlsx" { XCTAssertEqual(Array(bytes.prefix(2)), [0x50, 0x4b]) }
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
        XCTAssertThrowsError(try ShelfJSONExports.workbookParts("[[1],[2,3]]"))
        XCTAssertFalse(ImageActions.conversionFormats().contains { $0.0 == "ico" })
    }
    func testHTMLWriterExports() throws {
        guard FileManager.default.isExecutableFile(atPath: "/Applications/LibreOffice.app/Contents/MacOS/soffice") else { throw XCTSkip("LibreOffice not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("sample.html")
        let original = Data("<!doctype html><html><body><h1>DropShelf</h1><p>Conversion test</p></body></html>".utf8)
        try original.write(to: source)
        for ext in ["DOCX", "RTF", "EPUB"] {
            let result = try XCTUnwrap(ShelfPhaseWorker.process("Convert Document to \(ext)…", url: source, folder: root).first)
            let data = try Data(contentsOf: result)
            XCTAssertFalse(data.isEmpty)
            if ext != "RTF" { XCTAssertEqual(Array(data.prefix(2)), [0x50, 0x4b]) }
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }
}
