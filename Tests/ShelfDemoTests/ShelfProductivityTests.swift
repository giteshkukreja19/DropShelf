import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ShelfDemo

final class ShelfProductivityTests: XCTestCase {
    func testExactDuplicateGroups() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, data) in [("a", "1234"), ("b", "1234"), ("c", "5678"), ("d", "12345")] {
            try Data(data.utf8).write(to: dir.appendingPathComponent(name))
        }
        let result = try ShelfDuplicateScanner.scan([dir])
        XCTAssertEqual(result.examined, 4)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(Set(result.groups.flatMap { $0.map(\.lastPathComponent) }), Set(["a", "b"]))
    }
    func testTargetSizeAlreadyMeetsLimit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("fixture.jpg")
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let image = try XCTUnwrap(ctx.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(input as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: input)
        let out = try ShelfTargetCompression.jpeg(input, limit: original.count, folder: dir)
        XCTAssertNotEqual(input, out)
        XCTAssertEqual(try Data(contentsOf: out), original)
        XCTAssertEqual(try Data(contentsOf: input), original)
        XCTAssertThrowsError(try ShelfTargetCompression.jpeg(input, limit: 1, folder: dir))
    }
    func testCommandSearchAndRecents() {
        XCTAssertEqual(ShelfProductivityPolicy.commandScore("  PDF ", title: "PDF", detail: "document"), 400)
        XCTAssertEqual(ShelfProductivityPolicy.commandScore("clip", title: "Clipboard History", detail: "pasteboard"), 300)
        XCTAssertEqual(ShelfProductivityPolicy.commandScore("history clip", title: "Clipboard History", detail: "pasteboard"), 200)
        XCTAssertEqual(ShelfProductivityPolicy.commandScore("pasteboard", title: "Clipboard History", detail: "pasteboard"), 100)
        XCTAssertNil(ShelfProductivityPolicy.commandScore("unrelated", title: "Clipboard History", detail: "pasteboard"))
        XCTAssertEqual(ShelfProductivityPolicy.commandScore("cafe", title: "Café", detail: ""), 400)
        XCTAssertEqual(ShelfProductivityPolicy.recent("b", in: ["a", "b", "a", "c"], limit: 3), ["b", "a", "c"])
        XCTAssertEqual(ShelfProductivityPolicy.recent("a", in: ["b"], limit: 0), [])
        XCTAssertEqual(ShelfProductivityPolicy.nextIndex(2, delta: 1, count: 3), 2)
        XCTAssertEqual(ShelfProductivityPolicy.nextIndex(0, delta: -1, count: 3), 0)
        XCTAssertEqual(ShelfProductivityPolicy.nextIndex(4, delta: 1, count: 0), 0)
    }
    func testPolicy() {
        XCTAssertEqual(ShelfProductivityPolicy.byteLimit(" 200 "), 200000)
        XCTAssertNil(ShelfProductivityPolicy.byteLimit("0"))
        XCTAssertNil(ShelfProductivityPolicy.byteLimit("500000000000"))
        XCTAssertTrue(ShelfProductivityPolicy.matches("jpeg target", text: "Target size compression JPEG"))
        XCTAssertFalse(ShelfProductivityPolicy.matches("jpeg pdf", text: "JPEG target"))
    }
}
