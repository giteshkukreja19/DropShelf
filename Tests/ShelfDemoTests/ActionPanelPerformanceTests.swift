import XCTest
import Foundation
import SwiftUI
import AppKit
@testable import ShelfDemo

final class ActionPanelPerformanceTests: XCTestCase {
    @MainActor func testShortStitchOrderListsUseIntrinsicHeight() throws {
        // Known 24 pt rows plus the existing 3 pt spacing and 6 pt padding.
        // Verify the real list wrapper, not a separate estimated-height formula.
        for count in 1...4 {
            let renderer = ImageRenderer(content: StitchImageOrderList(count: count) {
                ForEach(0..<count, id: \.self) { _ in
                    Color.blue.frame(height: 24)
                }
            }.frame(width: 320))
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.height, count * 24 + (count - 1) * 3 + 12)
        }
    }

    @MainActor func testCompactSurfaceRemainsCenteredAndFixedDuringModeResize() throws {
        for width in [210, 275, 400] {
            let content = ShelfActionViewport(shelfSize: CGSize(width: 210, height: 210),
                                              actionWidth: nil, showingAction: false,
                                              centerModeResize: true) {
                Color.blue
            } action: { Color.clear }
            .frame(width: CGFloat(width), height: 320)
            .background(Color.black)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 1
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            XCTAssertEqual(bitmap.pixelsWide, width)
            let y = 160 // Lies inside the fixed top-aligned surface in either coordinate convention.
            let blueCount = (0..<width).filter { x in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.blueComponent > 0.8
            }.count
            XCTAssertLessThanOrEqual(abs(blueCount - 210), 2)
            let center = try XCTUnwrap(bitmap.colorAt(x: width / 2, y: y)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(center.blueComponent, 0.8)
            if width > 210 {
                let left = try XCTUnwrap(bitmap.colorAt(x: 3, y: y)?.usingColorSpace(.sRGB))
                let right = try XCTUnwrap(bitmap.colorAt(x: width - 4, y: y)?.usingColorSpace(.sRGB))
                XCTAssertLessThan(left.blueComponent, 0.1)
                XCTAssertLessThan(right.blueComponent, 0.1)
            }
        }
    }

    @MainActor func testModeSurfaceRendersBothFacesDuringResize() throws {
        let compact = CGSize(width: 210, height: 210)
        let expanded = CGSize(width: 510, height: 390)
        let pending = ShelfModeResize(compactSize: compact, expandedSize: expanded)
        // Test alpha coverage instead of RGB: macOS color management must not
        // determine whether geometry or a crossfade is correct. Leave a clear
        // 130-point strip at the left of the expanded fixture to distinguish
        // compact-only, expanded-only, overlapping and empty regions.
        for targetExpanded in [true, false] {
            for t in [0.0, 0.6, 1.0] {
                let width = Int(210 + 300 * t), height = Int(210 + 180 * t)
                let content = ShelfModeSurface(isExpanded: targetExpanded, pending: pending) {
                    Color.white
                } expanded: {
                    HStack(spacing: 0) {
                        Color.clear.frame(width: 130)
                        Color.white
                    }
                }
                let renderer = ImageRenderer(content: content.frame(width: CGFloat(width), height: CGFloat(height)))
                renderer.scale = 1
                renderer.isOpaque = false
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertEqual(bitmap.pixelsWide, width)
                XCTAssertEqual(bitmap.pixelsHigh, height)
                XCTAssertTrue(bitmap.hasAlpha, "The fixture must retain transparency.")
                let xs = [20, 110, 195, width - 20]
                // At t=0.6 smoothstep opacity is exactly 0.5. With ordinary
                // source-over blending, overlap alpha is 1 - (0.5 * 0.5) = 0.75.
                let expected: [CGFloat] = t == 0 ? [1, 1, 1, 1] :
                    (t == 1 ? [0, 0, 1, 1] : [0, 0.5, 0.75, 0.5])
                for (x, alpha) in zip(xs, expected) {
                    let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: height / 2))
                    XCTAssertEqual(pixel.alphaComponent, alpha, accuracy: 0.035,
                                   "Unexpected face coverage at x=\(x), progress=\(t), expanding=\(targetExpanded)")
                }
            }
        }
    }

    @MainActor func testImageStackCardDoesNotPaintDocumentBacking() throws {
        let thumb = NSImage(size: CGSize(width: 20, height: 80), flipped: false) { rect in
            NSColor.red.setFill()
            NSBezierPath(rect: rect).fill()
            return true
        }
        let image = ShelfItem(type: .image, thumbnail: thumb, thumbnailIsIcon: false,
                              pixelSize: CGSize(width: 20, height: 80))
        let doc = ShelfItem(type: .file)
        for item in [image, doc] {
            let renderer = ImageRenderer(content: ShelfStackedCard(item: item, isFront: true).background(Color.black))
            renderer.scale = 1
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            XCTAssertEqual(bitmap.pixelsWide, 92)
            XCTAssertEqual(bitmap.pixelsHigh, 118)
            let edge = try XCTUnwrap(bitmap.colorAt(x: 5, y: 59)?.usingColorSpace(.sRGB))
            if item.type == .image {
                XCTAssertLessThan(edge.redComponent, 0.1)
                XCTAssertLessThan(edge.greenComponent, 0.1)
                XCTAssertLessThan(edge.blueComponent, 0.1)
                let center = try XCTUnwrap(bitmap.colorAt(x: 46, y: 59)?.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(center.redComponent, 0.8)
            } else {
                XCTAssertGreaterThan(edge.redComponent, 0.8)
                XCTAssertGreaterThan(edge.greenComponent, 0.8)
                XCTAssertGreaterThan(edge.blueComponent, 0.8)
            }
        }
    }

    func testInitialMorphAndSubsequentFitTiming() {
        XCTAssertEqual(ActionPanelResizePolicy.delay(now: 1, openingUntil: 1), 16_000_000)
        XCTAssertEqual(Double(ActionPanelResizePolicy.delay(now: 1, openingUntil: 1.20)), 200_000_000, accuracy: 2)
        XCTAssertEqual(ActionPanelResizePolicy.delay(now: 2, openingUntil: 1.20), 16_000_000)
    }
    func testFixedActionHeightAcrossIntermediateFrames() {
        for viewport in [CGFloat(100), 170, 260, 400] {
            XCTAssertEqual(ActionPanelResizePolicy.contentHeight(target: 170, viewport: viewport, preparing: false), 170)
            XCTAssertEqual(ActionPanelResizePolicy.contentHeight(target: 170, viewport: viewport, preparing: true), 500)
        }
        XCTAssertEqual(ActionPanelResizePolicy.contentHeight(target: nil, viewport: 240, preparing: false), 240)
        XCTAssertEqual(ActionPanelResizePolicy.preparationTimeout, 32_000_000)
    }
    func testStaleReturnCompletionCannotReleaseNewTransition() {
        let state = ShelfActionResizeState()
        let old = state.beginReturn()
        state.reset()
        let next = state.beginReturn()
        XCTAssertFalse(state.finishReturn(old))
        XCTAssertEqual(state.returnID, next)
        XCTAssertTrue(state.finishReturn(next))
        XCTAssertFalse(state.finishReturn(next))
        XCTAssertNil(state.returnID)
    }
    func testMeasuredHeightIsFirstMorphTarget() {
        XCTAssertEqual(ActionPanelResizePolicy.initialHeight(measured: 122, estimate: 160, available: 700), 122)
        XCTAssertEqual(ActionPanelResizePolicy.initialHeight(measured: nil, estimate: 160, available: 700), 160)
        XCTAssertEqual(ActionPanelResizePolicy.initialHeight(measured: 1000, estimate: 160, available: 700), 700)
    }
    @MainActor func testPreparingActionDoesNotShowOutgoingControls() throws {
        let content = ShelfActionViewport(shelfSize: CGSize(width: 200, height: 180),
                                          actionWidth: 400, showingAction: false, preparingAction: true) {
            Color(red: 0, green: 0, blue: 1)
        } action: {
            Color(red: 1, green: 0, blue: 0)
        }.frame(width: 200, height: 180)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let pixel = try XCTUnwrap(bitmap.colorAt(x: 30, y: 30)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(pixel.blueComponent, 0.8)
        XCTAssertLessThan(pixel.redComponent, 0.2)
    }
    func testMeasurementsIgnoreJitterAndResetOnClose() {
        let state = ShelfActionResizeState()
        XCTAssertTrue(state.record(200))
        XCTAssertFalse(state.record(201))
        XCTAssertFalse(state.record(203))
        XCTAssertTrue(state.record(204))
        XCTAssertFalse(state.record(.infinity))
        XCTAssertEqual(state.measured, 204)
        state.reset()
        XCTAssertNil(state.measured)
        XCTAssertNil(state.task)
        XCTAssertTrue(state.record(204))
    }
    func testCompactPanelDoesNotHaveArtificialMinimumHeight() {
        let height = ActionPanelSizing.height(header: 34, body: 50, footer: 0, available: 700)
        XCTAssertEqual(height, 122)
        XCTAssertEqual(ActionPanelResizePolicy.clampedHeight(height ?? 0, available: 700), 122)
        XCTAssertEqual(ActionPanelResizePolicy.clampedHeight(122.2, available: 700), 123)
    }
    @MainActor func testOversizedHiddenShelfDoesNotClipVisibleHeader() throws {
        let content = ShelfActionViewport(shelfSize: CGSize(width: 520, height: 360),
                                          actionWidth: 400, showingAction: true) {
            Color.blue
        } action: {
            VStack(spacing: 0) {
                Color(red: 1, green: 0, blue: 0).frame(height: 24)
                Color.green.frame(height: 40)
                Spacer(minLength: 0)
            }.padding(12)
        }.frame(width: 400, height: 110)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 400)
        XCTAssertEqual(image.height, 110)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let redRows = (0..<image.height).filter { y in
            guard let color = bitmap.colorAt(x: 20, y: y)?.usingColorSpace(.sRGB) else { return false }
            return color.redComponent > 0.8 && color.greenComponent < 0.2 && color.blueComponent < 0.2
        }
        XCTAssertEqual(redRows.count, 24, "The entire header must remain visible when a tall shelf morphs into a short action.")
        // Accept either bitmap coordinate convention; the stripe must be at an inset edge,
        // not shifted to the middle or clipped outside the panel.
        XCTAssertTrue(redRows.first == 12 || redRows.last == image.height - 13)
    }
    func testSharedProgressTrackGeometry() {
        XCTAssertEqual(ShelfCloudBarGeometry.width, 140)
        XCTAssertEqual(ShelfCloudBarGeometry.height, 8)
        XCTAssertEqual(ShelfCloudBarGeometry.determinate(0.25, width: 140), 35)
        XCTAssertEqual(ShelfCloudBarGeometry.determinate(.nan, width: 140), 0)
        for tick in 0...200 {
            let segment = ShelfCloudBarGeometry.indeterminate(time: Double(tick) / 30, width: 140)
            XCTAssertEqual(segment.width, 35)
            XCTAssertGreaterThanOrEqual(segment.offset, 0)
            XCTAssertLessThanOrEqual(segment.offset + segment.width, 140.000001)
        }
    }
    @MainActor func testPreparingAndUploadingTrackRenderSameSize() throws {
        // Reduced-motion path makes the indeterminate frame deterministic.
        // 25% determinate fill matches the static indeterminate marker.
        let preparing = ImageRenderer(content: ShelfCloudProgressBar(progress: nil, reduceMotion: true)
            .frame(width: ShelfCloudBarGeometry.width).environment(\.colorScheme, .dark))
        let uploading = ImageRenderer(content: ShelfCloudProgressBar(progress: 0.25, reduceMotion: true)
            .frame(width: ShelfCloudBarGeometry.width).environment(\.colorScheme, .dark))
        preparing.scale = 2; uploading.scale = 2
        let a = try XCTUnwrap(preparing.cgImage), b = try XCTUnwrap(uploading.cgImage)
        XCTAssertEqual(a.width, 280); XCTAssertEqual(a.height, 16)
        XCTAssertEqual(b.width, a.width); XCTAssertEqual(b.height, a.height)
        let aa = NSBitmapImageRep(cgImage: a), bb = NSBitmapImageRep(cgImage: b)
        for x in [20, 100, 260] {
            let c = try XCTUnwrap(aa.colorAt(x: x, y: 8)?.usingColorSpace(.sRGB))
            let d = try XCTUnwrap(bb.colorAt(x: x, y: 8)?.usingColorSpace(.sRGB))
            XCTAssertEqual(c.redComponent, d.redComponent, accuracy: 0.02)
            XCTAssertEqual(c.greenComponent, d.greenComponent, accuracy: 0.02)
            XCTAssertEqual(c.blueComponent, d.blueComponent, accuracy: 0.02)
            XCTAssertEqual(c.alphaComponent, d.alphaComponent, accuracy: 0.02)
        }
    }
    func testCloudFormExpandsButProgressRestoresExactShelf() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 850)
        let shelf = CGRect(x: 1220, y: 610, width: 210, height: 220)
        let form = ShelfCloudGeometry.fit(shelf, size: ShelfCloudGeometry.configurationSize(original: shelf.size), visible: screen)
        XCTAssertEqual(form.width, 350)
        XCTAssertEqual(form.maxX, shelf.maxX)
        XCTAssertEqual(form.maxY, shelf.maxY)
        let progress = ShelfCloudGeometry.progressFrame(original: shelf, visible: screen)
        XCTAssertEqual(progress.size, CGSize(width: 200, height: 208))
        XCTAssertEqual(progress.maxX, shelf.maxX)
        XCTAssertEqual(ShelfCloudGeometry.restoredFrame(shelf, visible: screen), shelf)
    }
    func testCloudGeometryClampsToSecondaryDisplay() {
        let screen = CGRect(x: -1000, y: 100, width: 900, height: 550)
        let shelf = CGRect(x: -990, y: 120, width: 200, height: 190)
        let form = ShelfCloudGeometry.fit(shelf, size: CGSize(width: 400, height: 900), visible: screen)
        XCTAssertEqual(form.height, 534)
        XCTAssertGreaterThanOrEqual(form.minX, screen.minX + 8)
        XCTAssertGreaterThanOrEqual(form.minY, screen.minY + 8)
        XCTAssertLessThanOrEqual(form.maxY, screen.maxY - 8)
    }
    func testCloudRestorePreservesEdgeFrame() {
        let screen = CGRect(x: -1000, y: 100, width: 900, height: 550)
        let shelf = CGRect(x: -1000, y: 100, width: 210, height: 150)
        XCTAssertEqual(ShelfCloudGeometry.restoredFrame(shelf, visible: screen), shelf)
        let card = ShelfCloudGeometry.resultFrame(shelf: shelf, visible: screen)
        XCTAssertEqual(card.width, shelf.width)
        XCTAssertEqual(card.minY, shelf.maxY + 6)
        XCTAssertTrue(screen.contains(card))
    }
    func testCloudResultBelowWhenSpaceAvailable() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 850)
        let shelf = CGRect(x: 1230, y: 610, width: 210, height: 220)
        let card = ShelfCloudGeometry.resultFrame(shelf: shelf, visible: screen)
        XCTAssertEqual(card.maxY, shelf.minY - 6)
        XCTAssertEqual(card.minX, shelf.minX)
        XCTAssertTrue(screen.contains(card))
    }
    func testCloudResultDoesNotExpandToWorkspaceWidth() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shelf = CGRect(x: 500, y: 400, width: 520, height: 250)
        let card = ShelfCloudGeometry.resultFrame(shelf: shelf, visible: screen)
        XCTAssertEqual(card.width, 300)
        XCTAssertEqual(card.height, 84)
        XCTAssertEqual(card.midX, shelf.midX)
        XCTAssertEqual(card.maxY, shelf.minY - 6)
        XCTAssertTrue(screen.contains(card))
    }
    func testCloudContentHeightMatchesFormPadding() {
        XCTAssertEqual(ActionPanelResizePolicy.cloudContentHeight(header: 32, body: 120), 180)
        XCTAssertNil(ActionPanelResizePolicy.cloudContentHeight(header: 32, body: .infinity))
    }
    func testResizeBounds() {
        XCTAssertEqual(ActionPanelResizePolicy.clampedHeight(120, available: 700), 120)
        XCTAssertEqual(ActionPanelResizePolicy.clampedHeight(900, available: 700), 700)
        XCTAssertFalse(ActionPanelResizePolicy.needsResize(from: 200, to: 202))
        XCTAssertTrue(ActionPanelResizePolicy.needsResize(from: 200, to: 235))
    }
}
