import XCTest
@testable import ShelfDemo

final class ShelfQuickCapturePolicyTests: XCTestCase {
    func testAreaUsesNativeDragReleaseWithoutToolbar() {
        XCTAssertEqual(ShelfQuickCapturePolicy.arguments(mode: "area", format: "png", noShadow: false), ["-x", "-t", "png", "-i", "-s"])
    }
    func testWindowUsesNativeWindowSelectionAndShadowPreference() {
        XCTAssertEqual(ShelfQuickCapturePolicy.arguments(mode: "window", format: "jpg", noShadow: true), ["-x", "-t", "jpg", "-i", "-w", "-W", "-o"])
        XCTAssertFalse(ShelfQuickCapturePolicy.arguments(mode: "window", format: "jpg", noShadow: false).contains("-o"))
    }
    func testScreenUsesNoDelayAndValidFormat() {
        XCTAssertEqual(ShelfQuickCapturePolicy.arguments(mode: "screen", format: "unknown", noShadow: true), ["-x", "-t", "png", "-D", "1", "-T", "0"])
    }
    func testLegacyScreenshotKeys() {
        XCTAssertEqual(ShelfQuickCapturePolicy.legacyKeyCode("3"), 20)
        XCTAssertEqual(ShelfQuickCapturePolicy.legacyKeyCode("4"), 21)
        XCTAssertEqual(ShelfQuickCapturePolicy.legacyKeyCode("5"), 23)
        XCTAssertEqual(ShelfQuickCapturePolicy.legacyKeyCode("C"), 8)
        XCTAssertNil(ShelfQuickCapturePolicy.legacyKeyCode("?"))
    }
    func testRecordingDimensionsAreEvenAndBounded() throws {
        let dimensions = try XCTUnwrap(ShelfRecordingStartupPolicy.dimensions(width: 2560, height: 1664, requestedHeight: 1080))
        XCTAssertEqual(dimensions.height, 1080)
        XCTAssertEqual(dimensions.width % 2, 0)
        let large = try XCTUnwrap(ShelfRecordingStartupPolicy.dimensions(width: 7680, height: 4320, requestedHeight: 0))
        XCTAssertEqual(large.width, 3840)
        XCTAssertEqual(large.height, 2160)
        XCTAssertNil(ShelfRecordingStartupPolicy.dimensions(width: .infinity, height: 100, requestedHeight: 1080))
        XCTAssertNil(ShelfRecordingStartupPolicy.dimensions(width: 1, height: 100, requestedHeight: 1080))
    }
    func testHighlightModesAreDistinctWithoutDisablingDrop() {
        let p = ShelfNotchHighlightPolicy.self
        XCTAssertTrue(p.highlights(mode: p.always, near: false))
        XCTAssertFalse(p.highlights(mode: p.hover, near: false))
        XCTAssertTrue(p.highlights(mode: p.hover, near: true))
        XCTAssertFalse(p.highlights(mode: p.none, near: true))
        XCTAssertTrue(p.showsTarget(mode: p.none, near: true))
        XCTAssertFalse(p.showsTarget(mode: p.none, near: false))
    }
}
