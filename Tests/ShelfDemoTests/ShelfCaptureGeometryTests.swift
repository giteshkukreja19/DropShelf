import XCTest
import CoreGraphics
import CoreImage
import ScreenCaptureKit
@testable import ShelfDemo

final class ShelfCaptureGeometryTests: XCTestCase {
    func testOutsideRectanglesExactlyPartitionScreen() {
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
        for selection in [CGRect.zero, bounds, CGRect(x: 250, y: 200, width: 500, height: 300), CGRect(x: -40, y: 0, width: 100, height: 100)] {
            let clipped = ShelfCaptureGeometry.clipped(selection, to: bounds)
            let pieces = ShelfCaptureGeometry.outside(selection, in: bounds)
            XCTAssertEqual(pieces.reduce(0) { $0 + $1.width * $1.height } + clipped.width * clipped.height, bounds.width * bounds.height, accuracy: 0.001)
            for (i, piece) in pieces.enumerated() {
                XCTAssertTrue(piece.intersection(clipped).isEmpty)
                for other in pieces.dropFirst(i + 1) { XCTAssertTrue(piece.intersection(other).isEmpty) }
            }
        }
    }
    func testActualShadeErasesPreviousAlpha() throws {
        let bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { data[y * 256 + x * 4 + 3] }
        ShelfCaptureGeometry.paintShade(in: context, dirtyRect: bounds, selection: CGRect(x: 0, y: 0, width: 12, height: 64), bounds: bounds)
        XCTAssertEqual(alpha(5, 32), 0)
        XCTAssertGreaterThan(alpha(32, 32), 0)
        ShelfCaptureGeometry.paintShade(in: context, dirtyRect: bounds, selection: CGRect(x: 24, y: 16, width: 16, height: 32), bounds: bounds)
        XCTAssertEqual(alpha(32, 32), 0, "Previously shaded pixels must become fully transparent")
        XCTAssertGreaterThan(alpha(5, 32), 0, "The previous cutout must now be shaded")
        XCTAssertEqual(alpha(5, 32), alpha(60, 32), "Outside shading is uniform")
        XCTAssertLessThan(alpha(5, 32), 100)
    }
    func testSelectionClampsAndToolbarAvoidsIt() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let rect = CGRect(x: 100, y: 100, width: 500, height: 300)
        let moved = ShelfCaptureGeometry.moving(rect, by: CGPoint(x: 5000, y: -1000), in: bounds)
        XCTAssertEqual(moved.maxX, bounds.maxX)
        XCTAssertEqual(moved.minY, bounds.minY)
        XCTAssertEqual(moved.size, rect.size)
        let resized = ShelfCaptureGeometry.resizing(rect, edges: 1 | 4, point: CGPoint(x: 1000, y: 1000), in: bounds)
        XCTAssertEqual(resized.width, 16); XCTAssertEqual(resized.height, 16)
        XCTAssertNil(ShelfCaptureGeometry.captureRect(CGRect(x: 10, y: 10, width: 1, height: 1), in: bounds))
        let capture = try XCTUnwrap(ShelfCaptureGeometry.captureRect(CGRect(x: 10.2, y: 20.1, width: 50.1, height: 40.3), in: bounds))
        XCTAssertEqual(capture, CGRect(x: 10, y: 20, width: 51, height: 41))
        let lowerSelection = CGRect(x: 200, y: 450, width: 900, height: 350)
        let toolbar = ShelfCaptureGeometry.toolbar(in: bounds, selection: lowerSelection, safeTop: 38)
        XCTAssertTrue(bounds.contains(toolbar)); XCTAssertTrue(toolbar.intersection(lowerSelection).isEmpty)
        XCTAssertGreaterThanOrEqual(toolbar.minY, 46)
    }
}

final class ShelfCameraGeometryTests: XCTestCase {
    func testBubbleFitsEveryCornerAndAspectRatio() throws {
        for frame in [CGRect(x: 0, y: 0, width: 1920, height: 1080), CGRect(x: 20, y: 30, width: 1080, height: 1920), CGRect(x: -800, y: 60, width: 320, height: 180), CGRect(x: 0, y: 0, width: 16, height: 16)] {
            for pos in ["Bottom left", "Bottom right", "Top left", "Top right"] {
                let small = try XCTUnwrap(ShelfCameraGeometry.bubble(in: frame, size: "Small", position: pos))
                let medium = try XCTUnwrap(ShelfCameraGeometry.bubble(in: frame, size: "Medium", position: pos))
                let large = try XCTUnwrap(ShelfCameraGeometry.bubble(in: frame, size: "Large", position: pos))
                for rect in [small, medium, large] { XCTAssertTrue(frame.contains(rect)); XCTAssertEqual(rect.width, rect.height) }
                XCTAssertLessThanOrEqual(small.width, medium.width); XCTAssertLessThanOrEqual(medium.width, large.width)
                XCTAssertEqual(medium.midX > frame.midX, pos.contains("right")); XCTAssertEqual(medium.midY > frame.midY, pos.contains("Top"))
            }
        }
        XCTAssertNil(ShelfCameraGeometry.bubble(in: .zero, size: "Large", position: "Top left"))
    }
    func testContentRectAndMasks() throws {
        let surface = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let bounds = try XCTUnwrap(ShelfCameraGeometry.contentBounds(CGRect(x: 40, y: 20, width: 800, height: 400), scale: 2, surface: surface))
        XCTAssertEqual(bounds, CGRect(x: 80, y: 240, width: 1600, height: 800))
        XCTAssertNil(ShelfCameraGeometry.contentBounds(.zero, scale: 2, surface: surface))
        XCTAssertEqual(ShelfCameraGeometry.radius(for: "Circle", side: 100), 50)
        XCTAssertEqual(ShelfCameraGeometry.radius(for: "Square", side: 100), 0)
        XCTAssertEqual(ShelfCameraGeometry.radius(for: "Rounded", side: 100), 16)
    }
}

@available(macOS 15.0, *)
final class ShelfCameraCompositeTests: XCTestCase {
    func testCameraMaskOverActualContentPixels() throws {
        let output = CGRect(x: 0, y: 0, width: 240, height: 180)
        let content = CGRect(x: 20, y: 30, width: 180, height: 120)
        let screen = CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: output)
        let camera = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 128, height: 72))
        let result = try XCTUnwrap(ShelfCameraCompositor.composite(screen: screen, camera: camera, content: content, output: output, size: "Large", position: "Top right", shape: "Circle"))
        let target = try XCTUnwrap(ShelfCameraGeometry.bubble(in: content, size: "Large", position: "Top right"))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        func pixel(_ x: CGFloat, _ y: CGFloat) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            bytes.withUnsafeMutableBytes { ptr in
                context.render(result, toBitmap: ptr.baseAddress!, rowBytes: 4, bounds: CGRect(x: floor(x), y: floor(y), width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            }
            return bytes
        }
        let center = pixel(target.midX, target.midY), corner = pixel(target.minX, target.minY), outside = pixel(5, 5)
        XCTAssertGreaterThan(center[0], 220); XCTAssertLessThan(center[2], 35)
        XCTAssertGreaterThan(corner[2], 220); XCTAssertLessThan(corner[0], 35)
        XCTAssertGreaterThan(outside[2], 220); XCTAssertLessThan(outside[0], 35)
    }
}

// This test runs on the target Mac before the installer replaces the app.
// The crash reports fail at SCStreamConfiguration.copyWithZone: while copying
// its CGColor, so explicitly exercise that copy path without recording a screen.
final class ShelfStreamConfigurationLifetimeTests: XCTestCase {
    @MainActor func testStreamConfigurationColorSurvivesCopy() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("Capture Studio requires macOS 15") }
        for composite in [false, true] {
            for _ in 0..<8 {
                let config = ShelfScreenRecorder.makeStreamConfiguration()
                config.width = 1280
                config.height = 720
                config.showsCursor = true
                if composite {
                    config.sampleRate = 48_000
                    config.channelCount = 2
                    config.ignoreShadowsSingleWindow = true
                    config.preservesAspectRatio = true
                }
                let copied = try XCTUnwrap(config.copy() as? SCStreamConfiguration)
                XCTAssertEqual(copied.width, 1280)
                XCTAssertEqual(copied.height, 720)
                XCTAssertEqual(copied.backgroundColor.alpha, 1, accuracy: 0.001)
            }
        }
    }
}
