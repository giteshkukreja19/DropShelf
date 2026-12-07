import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Selection geometry is expressed in screen-local points, with the origin at the top left.
// Keep the cutout and the actual capture rectangle derived from the same rectangle.
enum ShelfCaptureGeometry {
    static func clipped(_ rect: CGRect, to bounds: CGRect) -> CGRect {
        guard !rect.isNull, !rect.isInfinite, !rect.isEmpty else { return .zero }
        let result = rect.standardized.intersection(bounds)
        return result.isNull || result.isEmpty ? .zero : result
    }
    static func captureRect(_ rect: CGRect, in bounds: CGRect) -> CGRect? {
        guard !rect.isNull, !rect.isInfinite, !rect.isEmpty else { return nil }
        let result = clipped(rect.integral, to: bounds)
        return result.width >= 16 && result.height >= 16 ? result : nil
    }
    static func outside(_ rect: CGRect, in bounds: CGRect) -> [CGRect] {
        let r = clipped(rect, to: bounds)
        guard !r.isEmpty else { return [bounds] }
        // Four non-overlapping rectangles. No paint is ever applied to the cutout.
        return [
            CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: r.minY - bounds.minY),
            CGRect(x: bounds.minX, y: r.maxY, width: bounds.width, height: bounds.maxY - r.maxY),
            CGRect(x: bounds.minX, y: r.minY, width: r.minX - bounds.minX, height: r.height),
            CGRect(x: r.maxX, y: r.minY, width: bounds.maxX - r.maxX, height: r.height)
        ].filter { !$0.isEmpty }
    }
    static func toolbar(in bounds: CGRect, selection: CGRect, safeTop: CGFloat) -> CGRect {
        let available = bounds.insetBy(dx: 12, dy: 12)
        let width = min(300, max(1, available.width)), height: CGFloat = 58
        let top = min(max(available.minY, bounds.minY + safeTop + 8), max(available.minY, available.maxY - height))
        let bottom = max(top, available.maxY - height)
        let mid = available.midX - width / 2
        let r = clipped(selection, to: bounds).insetBy(dx: -10, dy: -10)
        let candidates = [
            CGRect(x: mid, y: bottom, width: width, height: height),
            CGRect(x: mid, y: top, width: width, height: height),
            CGRect(x: available.minX, y: bottom, width: width, height: height),
            CGRect(x: available.maxX - width, y: bottom, width: width, height: height),
            CGRect(x: available.minX, y: top, width: width, height: height),
            CGRect(x: available.maxX - width, y: top, width: width, height: height)
        ]
        if selection.isEmpty { return candidates[0] }
        return candidates.min { a, b in
            func overlap(_ frame: CGRect) -> CGFloat {
                let i = r.intersection(frame)
                return i.isNull ? 0 : i.width * i.height
            }
            return overlap(a) < overlap(b)
        } ?? candidates[0]
    }
    static func moving(_ rect: CGRect, by delta: CGPoint, in bounds: CGRect) -> CGRect {
        let r = clipped(rect, to: bounds)
        return CGRect(x: min(max(r.minX + delta.x, bounds.minX), bounds.maxX - r.width),
                      y: min(max(r.minY + delta.y, bounds.minY), bounds.maxY - r.height),
                      width: r.width, height: r.height)
    }
    static func resizing(_ rect: CGRect, edges: Int, point: CGPoint, in bounds: CGRect) -> CGRect {
        let minimum: CGFloat = 16
        let x = min(max(point.x, bounds.minX), bounds.maxX)
        let y = min(max(point.y, bounds.minY), bounds.maxY)
        let left = edges & 1 != 0 ? min(x, rect.maxX - minimum) : rect.minX
        let right = edges & 2 != 0 ? max(x, rect.minX + minimum) : rect.maxX
        let top = edges & 4 != 0 ? min(y, rect.maxY - minimum) : rect.minY
        let bottom = edges & 8 != 0 ? max(y, rect.minY + minimum) : rect.maxY
        return clipped(CGRect(x: left, y: top, width: right - left, height: bottom - top), to: bounds)
    }
}

#if canImport(CoreGraphics)
extension ShelfCaptureGeometry {
    // Shared with the bitmap regression test; no AppKit materials or view tint.
    static func paintShade(in context: CGContext, dirtyRect: CGRect, selection: CGRect, bounds: CGRect) {
        context.saveGState()
        context.clip(to: dirtyRect)
        context.clear(dirtyRect)
        context.setBlendMode(.normal)
        context.setShouldAntialias(false)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.34)
        for rect in outside(selection, in: bounds) { context.fill(rect) }
        context.restoreGState()
    }
}
#endif

// Camera geometry uses a bottom-left coordinate system (Core Image / AppKit).
// A single rule for screen preview and encoded pixels, including portrait windows.
enum ShelfCameraGeometry {
    static func bubble(in frame: CGRect, size: String, position: String) -> CGRect? {
        guard !frame.isNull, !frame.isInfinite, frame.width.isFinite, frame.height.isFinite,
              frame.minX.isFinite, frame.minY.isFinite, frame.width >= 16, frame.height >= 16 else { return nil }
        let short = min(frame.width, frame.height)
        let fraction: CGFloat = size == "Small" ? 0.15 : (size == "Large" ? 0.27 : 0.20)
        let margin = max(1, floor(short * 0.025))
        let side = max(1, min(floor(short * fraction), floor(short - 2 * margin)))
        let x = position.contains("right") ? frame.maxX - margin - side : frame.minX + margin
        let y = position.contains("Top") ? frame.maxY - margin - side : frame.minY + margin
        return CGRect(x: x, y: y, width: side, height: side)
    }
    static func radius(for shape: String, side: CGFloat) -> CGFloat {
        shape == "Square" ? 0 : (shape == "Rounded" ? side * 0.16 : side / 2)
    }
    // Metadata reports a top-left rect in points; convert to the actual pixel surface.
    static func contentBounds(_ rect: CGRect, scale: CGFloat, surface: CGRect) -> CGRect? {
        guard scale.isFinite, scale > 0, !rect.isNull, !rect.isInfinite,
              rect.width.isFinite, rect.height.isFinite, rect.minX.isFinite, rect.minY.isFinite else { return nil }
        let pixels = CGRect(x: rect.minX * scale, y: surface.height - rect.maxY * scale,
                            width: rect.width * scale, height: rect.height * scale)
        let clipped = pixels.intersection(surface)
        return clipped.isNull || clipped.width < 16 || clipped.height < 16 ? nil : clipped
    }
}
