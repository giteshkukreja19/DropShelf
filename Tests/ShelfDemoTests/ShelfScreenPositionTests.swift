import XCTest
@testable import ShelfDemo

final class ShelfScreenPositionTests: XCTestCase {
    func testNinePositionsAndOffsetDisplay() {
        let screen = CGRect(x: -1200, y: 50, width: 1200, height: 800)
        let size = CGSize(width: 200, height: 100)
        let expected: [CGPoint] = [CGPoint(x: -1188, y: 738), CGPoint(x: -700, y: 738), CGPoint(x: -212, y: 738), CGPoint(x: -1188, y: 400), CGPoint(x: -700, y: 400), CGPoint(x: -212, y: 400), CGPoint(x: -1188, y: 62), CGPoint(x: -700, y: 62), CGPoint(x: -212, y: 62)]
        for (position, point) in zip(ShelfScreenPosition.allCases, expected) {
            XCTAssertEqual(position.origin(for: size, in: screen), point)
        }
    }
    func testAvoidsExistingShelf() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let size = CGSize(width: 200, height: 200)
        let first = CGRect(origin: ShelfScreenPosition.topRight.origin(for: size, in: screen), size: size)
        let second = CGRect(origin: ShelfScreenPosition.topRight.origin(for: size, in: screen, avoiding: [first]), size: size)
        XCTAssertFalse(first.intersects(second))
        XCTAssertTrue(screen.contains(second))
    }
    func testSmoothstepEndpointsAndMonotonicity() {
        XCTAssertEqual(ShelfScreenPosition.progress(-1), 0)
        XCTAssertEqual(ShelfScreenPosition.progress(1), 1)
        XCTAssertEqual(ShelfScreenPosition.progress(0.5), 0.5)
        let values = (0...100).map { ShelfScreenPosition.progress(Double($0) / 100) }
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0.0 <= $0.1 })
    }
    func testFixedManualSizeAndPreset() {
        let visible = CGSize(width: 1400, height: 900)
        let manual = CGSize(width: 430, height: 310)
        let stored = ShelfExpandedGeometry.encode(manual)
        XCTAssertEqual(ShelfExpandedGeometry.decode(stored), manual)
        XCTAssertEqual(ShelfExpandedGeometry.preferred(percent: 100, fixed: true, custom: stored, visible: visible), manual)
        XCTAssertEqual(ShelfExpandedGeometry.preferred(percent: 100, fixed: false, custom: stored, visible: visible), CGSize(width: 520, height: 560))
        XCTAssertEqual(ShelfExpandedGeometry.preferred(percent: 100, fixed: true, custom: "", visible: visible), CGSize(width: 420, height: 284))
        XCTAssertNil(ShelfExpandedGeometry.decode("nan,400"))
        XCTAssertNil(ShelfExpandedGeometry.decode("10,10"))
    }
    func testSmallerDisplayClampsWithoutChangingStoredSize() {
        let stored = "700,600"
        XCTAssertEqual(ShelfExpandedGeometry.preferred(percent: 100, fixed: true, custom: stored, visible: CGSize(width: 500, height: 400)), CGSize(width: 484, height: 384))
        XCTAssertEqual(ShelfExpandedGeometry.decode(stored), CGSize(width: 700, height: 600))
    }

    func testCompactExpandedLayout() {
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveWidth(maximum: 520, count: 1, isList: false), 340)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveWidth(maximum: 520, count: 2, isList: false), 340)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveWidth(maximum: 520, count: 3, isList: false), 356)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveWidth(maximum: 520, count: 1, isList: true), 405.6, accuracy: 0.01)
        XCTAssertEqual(ShelfExpandedGeometry.columns(contentWidth: 500, count: 1), 1)
        XCTAssertEqual(ShelfExpandedGeometry.columns(contentWidth: 500, count: 2), 2)
        XCTAssertEqual(ShelfExpandedGeometry.columns(contentWidth: 500, count: 10), 4)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveHeight(width: 520, count: 1, isList: false, maximum: 560), 258)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveHeight(width: 520, count: 4, isList: false, maximum: 560), 258)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveHeight(width: 520, count: 5, isList: false, maximum: 560), 390)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveHeight(width: 520, count: 50, isList: false, maximum: 560), 560)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveHeight(width: 520, count: 1, isList: true, maximum: 560), 162)
    }
    func testModeResizeCrossfadeFollowsViewportInEitherDirection() {
        let compact = CGSize(width: 210, height: 210)
        let expanded = CGSize(width: 520, height: 390)
        let pending = ShelfModeResize(compactSize: compact, expandedSize: expanded)
        XCTAssertEqual(pending.expandedOpacity(at: compact, fallback: true), 0)
        XCTAssertEqual(pending.expandedOpacity(at: expanded, fallback: false), 1)
        var previous = 0.0
        for step in 0...100 {
            let t = CGFloat(step) / 100
            let size = CGSize(width: 210 + 310 * t, height: 210 + 180 * t)
            let value = pending.expandedOpacity(at: size, fallback: true)
            XCTAssertGreaterThanOrEqual(value, previous)
            XCTAssertEqual(value, pending.expandedOpacity(at: size, fallback: false))
            previous = value
        }
        let middle = pending.expandedOpacity(at: CGSize(width: 365, height: 300), fallback: true)
        XCTAssertGreaterThan(middle, 0)
        XCTAssertLessThan(middle, 1)
        let same = ShelfModeResize(compactSize: compact, expandedSize: compact)
        XCTAssertEqual(same.expandedOpacity(at: compact, fallback: true), 1)
        XCTAssertEqual(same.expandedOpacity(at: compact, fallback: false), 0)
    }

    func testImageStackAspectFitsInsideOriginalSlot() {
        let portrait = ShelfCompactPreviewGeometry.imageSize(pixelSize: CGSize(width: 400, height: 800))
        XCTAssertEqual(portrait, CGSize(width: 59, height: 118))
        let landscape = ShelfCompactPreviewGeometry.imageSize(pixelSize: CGSize(width: 1600, height: 800))
        XCTAssertEqual(landscape, CGSize(width: 92, height: 46))
        XCTAssertEqual(ShelfCompactPreviewGeometry.imageSize(pixelSize: nil), ShelfCompactPreviewGeometry.cardSize)
        XCTAssertEqual(ShelfCompactPreviewGeometry.imageSize(pixelSize: CGSize(width: 0, height: 100)), ShelfCompactPreviewGeometry.cardSize)
    }

    func testCompactPreviewsRestoreOverlappingStack() {
        let viewport = CGRect(origin: .zero, size: ShelfCompactPreviewGeometry.stackSize)
        for count in 1...ShelfCompactPreviewGeometry.maximumVisible {
            let front = ShelfCompactPreviewGeometry.slot(index: count - 1, count: count)
            XCTAssertEqual(front.x, 0)
            XCTAssertEqual(front.y, 0)
            XCTAssertEqual(front.rotation, 0)
            XCTAssertEqual(front.scale, 1)
            let face = ShelfCompactPreviewGeometry.boundingBox(front)
            for i in 0..<count {
                let slot = ShelfCompactPreviewGeometry.slot(index: i, count: count)
                let bounds = ShelfCompactPreviewGeometry.boundingBox(slot)
                XCTAssertTrue(viewport.contains(bounds))
                if i < count - 1 {
                    XCTAssertNotEqual(slot.rotation, 0)
                    XCTAssertTrue(bounds.intersects(face))
                    XCTAssertFalse(face.contains(bounds))
                }
            }
        }
    }
    func testAutoFitMigrationDisablesOldFixedSizeOnce() throws {
        let name = "DropShelf.AutoFitTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "shelf.fixedExpandedSize")
        defaults.set("520,340", forKey: ShelfExpandedGeometry.dimensionsKey)
        ShelfExpandedGeometry.migrateAutoFit(defaults)
        XCTAssertFalse(defaults.bool(forKey: "shelf.fixedExpandedSize"))
        XCTAssertEqual(defaults.string(forKey: ShelfExpandedGeometry.dimensionsKey), "520,340")
        defaults.set(true, forKey: "shelf.fixedExpandedSize")
        ShelfExpandedGeometry.migrateAutoFit(defaults)
        XCTAssertTrue(defaults.bool(forKey: "shelf.fixedExpandedSize"))
    }
}
