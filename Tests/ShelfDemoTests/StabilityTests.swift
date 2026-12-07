import XCTest
import AppKit
@testable import ShelfDemo

final class StabilityTests: XCTestCase {
    func testRetentionRefreshPreservesIdentityAndMetadata() {
        let original = ShelfItem(type: .text, textContent: "Hello", createdAt: Date(timeIntervalSince1970: 10), translation: ShelfOCRMetadata(original: "Hallo", source: "de", target: "en"))
        let date = Date(timeIntervalSince1970: 20)
        let refreshed = original.refreshingRetention(at: date)
        XCTAssertEqual(refreshed.id, original.id)
        XCTAssertEqual(refreshed.textContent, original.textContent)
        XCTAssertEqual(refreshed.translation, original.translation)
        XCTAssertEqual(refreshed.createdAt, date)
    }
    @MainActor func testFileSizeIsSnapshotAndPreservedAcrossPreviewAndRetention() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0, count: 12).write(to: url)
        let item = ShelfItem(type: .file, fileURL: url, cachedFileBytes: 12)
        try Data(repeating: 0, count: 48).write(to: url)
        XCTAssertEqual(item.byteSize, 12)
        let refreshed = item.replacingFileBytes(48)
        let image = NSImage(size: NSSize(width: 10, height: 10))
        let preview = refreshed.replacingThumbnail(image, isIcon: false).refreshingRetention()
        XCTAssertEqual(preview.byteSize, 48)
        XCTAssertEqual(preview.id, item.id)
        XCTAssertEqual(preview.fileURL, url)
        XCTAssertFalse(preview.thumbnailIsIcon)
        XCTAssertTrue(preview.thumbnail === image)
        XCTAssertNil(ShelfItem(type: .file, fileURL: url).byteSize)
    }
    func testFolderAndTextSizesDoNotNeedFilesystemAccess() {
        XCTAssertEqual(ShelfItem(type: .file, isDirectory: true, cachedFolderBytes: 50, cachedFileBytes: 12).byteSize, 50)
        let text = "Hello नमस्ते"
        XCTAssertEqual(ShelfItem(type: .text, textContent: text).byteSize, Int64(text.utf8.count))
    }
    func testTranslationChunkBoundAndLosslessInput() {
        let text = String(repeating: "Hello world. नमस्ते। 日本語。 ", count: 400)
        let chunks = OCRTextPreparation.translationChunks(text, limit: 100)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.count <= 100 })
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertEqual(OCRTextPreparation.translationChunks(""), [])
        XCTAssertEqual(OCRTextPreparation.translationChunks("abc", limit: 0), ["a", "b", "c"])
    }
    func testFitPreservesAspectAndBounds() {
        XCTAssertEqual(ShelfPixelSize(width: 1920, height: 1080).fitted(maxWidth: 500, maxHeight: 500), ShelfPixelSize(width: 500, height: 281))
        XCTAssertEqual(ShelfPixelSize(width: 1080, height: 1920).fitted(maxWidth: 500, maxHeight: 500), ShelfPixelSize(width: 281, height: 500))
        XCTAssertEqual(ShelfPixelSize(width: 300, height: 200).fitted(maxWidth: 500, maxHeight: 500), ShelfPixelSize(width: 300, height: 200))
        XCTAssertEqual(ShelfPixelSize(width: 300, height: 200).fitted(maxWidth: 600, maxHeight: 400, allowEnlargement: true), ShelfPixelSize(width: 600, height: 400))
        XCTAssertNil(ShelfPixelSize(width: 0, height: 200).fitted(maxWidth: 500, maxHeight: 500))
        XCTAssertFalse(ShelfPixelSize(width: 16000, height: 16000).isSafeToRender)
    }
    func testCommitNeverOverwrites() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("output.txt")
        try ShelfWritableStorage.commit(Data("first".utf8), to: output)
        XCTAssertThrowsError(try ShelfWritableStorage.commit(Data("second".utf8), to: output))
        XCTAssertEqual(try Data(contentsOf: output), Data("first".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["output.txt"])
    }
}


final class ActionPanelSizingTests: XCTestCase {
    func testCompactPanelShrinksWhenOptionsDisappear() {
        let short = ActionPanelSizing.height(header: 44, body: 90, footer: 32, available: 800)
        let long = ActionPanelSizing.height(header: 44, body: 290, footer: 32, available: 800)
        XCTAssertEqual(short, 235)
        XCTAssertEqual(long, 435)
    }
    func testLongContentCappedAndInvalidMeasurementsIgnored() {
        XCTAssertEqual(ActionPanelSizing.height(header: 44, body: 1800, footer: 32, available: 650), 650)
        XCTAssertNil(ActionPanelSizing.height(header: 0, body: 90, footer: 32, available: 650))
        XCTAssertNil(ActionPanelSizing.height(header: 44, body: .infinity, footer: 32, available: 650))
        XCTAssertEqual(ActionPanelSizing.height(header: 44, body: 90, footer: 32, spacing: 8, available: 650), 223)
    }
}

final class ShelfActionMorphGeometryTests: XCTestCase {
    func testExpandsAndShrinksAtSameTopAnchor() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let shelf = CGRect(x: 400, y: 500, width: 200, height: 200)
        let action = ShelfActionMorphGeometry.frame(anchoredTo: shelf, width: 460, height: 340, in: screen)
        XCTAssertEqual(action.midX, shelf.midX)
        XCTAssertEqual(action.maxY, shelf.maxY)
        let restored = ShelfActionMorphGeometry.frame(anchoredTo: action, width: 200, height: 200, in: screen)
        XCTAssertEqual(restored, shelf)
    }
    func testClampsToOffsetMonitorAndFitsLongContent() {
        let screen = CGRect(x: -900, y: 80, width: 900, height: 650)
        let shelf = CGRect(x: -180, y: 110, width: 170, height: 160)
        let action = ShelfActionMorphGeometry.frame(anchoredTo: shelf, width: 460, height: 1000, in: screen)
        XCTAssertTrue(screen.insetBy(dx: 8, dy: 8).contains(action))
        XCTAssertEqual(action.height, 634)
    }
}
