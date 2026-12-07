import XCTest
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PDFKit
@testable import ShelfDemo

final class CompressionRepairTests: XCTestCase {
    func testCompactHeaderOnlySizing() {
        XCTAssertEqual(ActionPanelSizing.height(header: 34, body: 90, footer: 0, available: 800), 162)
        XCTAssertEqual(ActionPanelSizing.height(header: 34, body: 1800, footer: 0, available: 650), 650)
    }
    private func fixture(_ folder: URL, type: UTType, alpha: Bool) throws -> URL {
        let w = 240, h = 240
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue))
        // Deterministic textured fixture: high-quality JPEG is larger than a low-quality copy.
        var seed: UInt32 = 42
        for y in 0..<h { for x in 0..<w {
            seed = 1664525 &* seed &+ 1013904223
            ctx.setFillColor(red: CGFloat(seed & 255)/255, green: CGFloat((seed >> 8) & 255)/255, blue: CGFloat((seed >> 16) & 255)/255, alpha: alpha && x < w/2 ? 0.35 : 1)
            ctx.fill(CGRect(x: x, y: y, width: 1, height: 1))
        } }
        let image = try XCTUnwrap(ctx.makeImage())
        let url = folder.appendingPathComponent("fixture").appendingPathExtension(type.preferredFilenameExtension ?? "png")
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        return url
    }
    func testJPEGCompressedInSameFormatWithoutChangingOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = try fixture(root, type: .jpeg, alpha: false), original = try Data(contentsOf: src)
        let dest = try ImageActions.compress(url: src, quality: 0.25, folder: root)
        XCTAssertLessThan(try Data(contentsOf: dest).count, original.count)
        let output = try ImageActions.open(dest)
        XCTAssertEqual(CGImageSourceGetType(output).map { $0 as String }, UTType.jpeg.identifier)
        XCTAssertEqual(ImageActions.orientedSize(of: output), ShelfPixelSize(width: 240, height: 240))
        XCTAssertEqual(try Data(contentsOf: src), original)
    }
    func testPNGNeverProducesLargerOrFlattenedOutput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = try fixture(root, type: .png, alpha: true), original = try Data(contentsOf: src)
        // An already optimized PNG may correctly return no result.
        if let dest = try? ImageActions.compress(url: src, quality: 0.1, folder: root) {
            XCTAssertLessThan(try Data(contentsOf: dest).count, original.count)
            let output = try ImageActions.open(dest)
            XCTAssertEqual(CGImageSourceGetType(output).map { $0 as String }, UTType.png.identifier)
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(output, 0, nil))
            XCTAssertTrue([CGImageAlphaInfo.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo))
        } else { XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [src.lastPathComponent]) }
        XCTAssertEqual(try Data(contentsOf: src), original)
    }
    func testPDFOptimizationRetainsSearchableText() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("fixture.txt")
        try Data("Searchable compression test 123456".utf8).write(to: src)
        let url = try XCTUnwrap(ShelfPhaseWorker.process("Convert Document to PDF…", url: src, folder: root).first)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(doc.string?.contains("123456") == true)
        let bytes = try PDFToolkit.compress(doc, dpi: 120, quality: 0.2, cancelled: { false })
        let compressed = try XCTUnwrap(PDFDocument(data: bytes))
        XCTAssertEqual(compressed.string, doc.string)
        XCTAssertEqual(compressed.pageCount, doc.pageCount)
    }
}
