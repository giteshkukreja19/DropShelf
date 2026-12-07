import Foundation

/// Screen-relative placement, using AppKit's bottom-left coordinate system.
enum ShelfScreenPosition: String, CaseIterable {
    case topLeft = "Top left", topCenter = "Top center", topRight = "Top right"
    case centerLeft = "Center left", center = "Center", centerRight = "Center right"
    case bottomLeft = "Bottom left", bottomCenter = "Bottom center", bottomRight = "Bottom right"

    func origin(for size: CGSize, in screen: CGRect, avoiding occupied: [CGRect] = [], margin: CGFloat = 12) -> CGPoint {
        let left = screen.minX + margin
        let right = max(left, screen.maxX - size.width - margin)
        let bottom = screen.minY + margin
        let top = max(bottom, screen.maxY - size.height - margin)
        let middleX = (left + right) / 2, middleY = (bottom + top) / 2
        let x: CGFloat, y: CGFloat
        switch self {
        case .topLeft, .centerLeft, .bottomLeft: x = left
        case .topRight, .centerRight, .bottomRight: x = right
        default: x = middleX
        }
        switch self {
        case .topLeft, .topCenter, .topRight: y = top
        case .bottomLeft, .bottomCenter, .bottomRight: y = bottom
        default: y = middleY
        }
        let preferred = CGPoint(x: x, y: y)
        // Try nearby free slots before overlapping another shelf. No existing
        // window is moved to make room for the new one.
        var candidates = [preferred]
        let stepX = max(1, size.width + margin), stepY = max(1, size.height + margin)
        for row in -4...4 {
            for column in -4...4 where row != 0 || column != 0 {
                let point = CGPoint(x: x + CGFloat(column) * stepX, y: y + CGFloat(row) * stepY)
                if point.x >= left, point.x <= right, point.y >= bottom, point.y <= top { candidates.append(point) }
            }
        }
        candidates.sort { hypot($0.x - x, $0.y - y) < hypot($1.x - x, $1.y - y) }
        return candidates.first { point in
            !occupied.contains { $0.insetBy(dx: -margin / 2, dy: -margin / 2).intersects(CGRect(origin: point, size: size)) }
        } ?? preferred
    }

    static func progress(_ value: Double) -> CGFloat {
        let t = min(1, max(0, value))
        // Quintic smoothstep: zero velocity and acceleration at both ends.
        return CGFloat(t * t * t * (10 + t * (-15 + 6 * t)))
    }
}

/// One preference owns expanded-window dimensions. A user-resized fixed
/// window stores points, not a file-count-dependent percentage.
enum ShelfExpandedGeometry {
    static let dimensionsKey = "shelf.fixedExpandedDimensions"

    static func migrateAutoFit(_ defaults: UserDefaults) {
        let key = "shelf.autoFitMigration36"
        guard !defaults.bool(forKey: key) else { return }
        defaults.set(false, forKey: "shelf.fixedExpandedSize")
        defaults.set(true, forKey: key)
    }

    static func encode(_ size: CGSize) -> String {
        "\(Int(size.width.rounded())),\(Int(size.height.rounded()))"
    }

    static func decode(_ value: String) -> CGSize? {
        let parts = value.split(separator: ",")
        guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]),
              w.isFinite, h.isFinite, (340...4000).contains(w), (210...4000).contains(h) else { return nil }
        return CGSize(width: w, height: h)
    }

    static func fit(_ size: CGSize, within visible: CGSize, margin: CGFloat = 8) -> CGSize {
        CGSize(width: min(size.width, max(1, visible.width - margin * 2)),
               height: min(size.height, max(1, visible.height - margin * 2)))
    }

    static func preferred(percent: Int, fixed: Bool, custom: String, visible: CGSize) -> CGSize {
        let scale = CGFloat(min(150, max(70, percent))) / 100
        let preset = CGSize(width: 520 * scale, height: 560 * scale)
        let compactPreset = CGSize(width: 420 * scale, height: max(280, 284 * scale))
        return fit(fixed ? (decode(custom) ?? compactPreset) : preset, within: visible)
    }

    static func adaptiveWidth(maximum: CGFloat, count: Int, isList: Bool) -> CGFloat {
        // The header needs room for the count and controls even with one item.
        // Increase width only when another grid column is useful.
        let headerMinimum: CGFloat = min(maximum, 340)
        if isList { return min(maximum, max(headerMinimum, maximum * 0.78)) }
        let needed = 20 + gridWidth(contentWidth: maximum - 20, count: count)
        return min(maximum, max(headerMinimum, needed))
    }

    // Match the v1.7.0 one-row height while keeping the tile's full
    // compact preview and 8-point padding on each side.
    static let tileWidth: CGFloat = 104
    static let columnSpacing: CGFloat = 12
    static let rowSpacing: CGFloat = 8
    static let tileHeight: CGFloat = 124
    static let footerHeight: CGFloat = 26
    static let minimumManualHeight: CGFloat = 210

    static func columns(contentWidth: CGFloat, count: Int) -> Int {
        let capacity = max(1, Int((max(0, contentWidth) + columnSpacing) / (tileWidth + columnSpacing)))
        return max(1, min(max(1, count), capacity))
    }

    static func gridWidth(contentWidth: CGFloat, count: Int) -> CGFloat {
        let cols = columns(contentWidth: contentWidth, count: count)
        return CGFloat(cols) * tileWidth + CGFloat(cols - 1) * columnSpacing
    }

    static func adaptiveHeight(width: CGFloat, count: Int, isList: Bool, maximum: CGFloat, showsSearch: Bool = true) -> CGFloat {
        let items = max(1, count)
        let cols = columns(contentWidth: width - 20, count: items)
        let rows = (items + cols - 1) / cols
        // Header 36 + footer 26 + two gaps 12 + outer padding 20 +
        // scrolling padding 8. Extra search row consumes 32 points.
        let chrome: CGFloat = 36 + footerHeight + 12 + 20 + 8 + (showsSearch ? 32 : 0)
        let content = isList ? CGFloat(items) * 28 + CGFloat(items - 1) * 2 : CGFloat(rows) * tileHeight + CGFloat(rows - 1) * rowSpacing
        return min(maximum, max(124, chrome + content))
    }

    static func clampedFrame(_ frame: CGRect, in visible: CGRect) -> CGRect {
        let size = fit(frame.size, within: visible.size)
        return CGRect(x: max(visible.minX + 8, min(frame.minX, visible.maxX - size.width - 8)),
                      y: max(visible.minY + 8, min(frame.minY, visible.maxY - size.height - 8)),
                      width: size.width, height: size.height)
    }
}

/// Center the toolbar under its shelf, keeping the hover target stable when expanding.
enum ShelfInstantGeometry {
    static func width(expanded: Bool, hasImages: Bool) -> CGFloat {
        expanded ? (hasImages ? 190 : 168) : 42
    }
    static func frame(shelf: CGRect, screen: CGRect, width: CGFloat, hasImages: Bool) -> CGRect {
        let w = min(width, screen.width)
        let full = min(Self.width(expanded: true, hasImages: hasImages), screen.width)
        let center = max(screen.minX + full / 2, min(shelf.midX, screen.maxX - full / 2))
        let x = max(screen.minX, min(center - w / 2, screen.maxX - w))
        let below = shelf.minY - 50
        let y = below >= screen.minY ? below : max(screen.minY, min(shelf.maxY + 8, screen.maxY - 42))
        return CGRect(x: x, y: y, width: w, height: 42)
    }
}

/// The compact surface is the only visible shelf content while the native
/// frame moves. Retain its exact dimensions until AppKit finishes resizing.
struct ShelfModeResize: Equatable {
    let id = UUID()
    let compactSize: CGSize
    let expandedSize: CGSize

    // Project the live viewport onto the segment between the two endpoints.
    // Works in either direction, for width-only or height-only transitions.
    func expandedOpacity(at size: CGSize, fallback: Bool) -> Double {
        let dx = expandedSize.width - compactSize.width
        let dy = expandedSize.height - compactSize.height
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0.5 else { return fallback ? 1 : 0 }
        let progress = ((size.width - compactSize.width) * dx + (size.height - compactSize.height) * dy) / lengthSquared
        // Keep the compact stack while there is too little space for the grid.
        // Smoothstep avoids an opacity discontinuity at either endpoint.
        let t = Double(max(0, min(1, (progress - 0.25) / 0.70)))
        return t * t * (3 - 2 * t)
    }
}

struct ShelfExpandedContentMetrics: Equatable {
    let count: Int
    let showsSearch: Bool
}

/// Restore the overlapping compact stack. All multi-item cards have the same
/// footprint, independent of their thumbnail aspect ratios or load status.
enum ShelfCompactPreviewGeometry {
    static let maximumVisible = 4
    static let cardSize = CGSize(width: 92, height: 118)
    static let stackSize = CGSize(width: 160, height: 150)

    /// Metadata is available before decoding; thumbnail arrival must not
    /// change the visible image's aspect-ratio bounds or the outer stack slot.
    static func imageSize(pixelSize: CGSize?) -> CGSize {
        guard let size = pixelSize, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return cardSize }
        let aspect = size.width / size.height
        guard aspect.isFinite, aspect > 0 else { return cardSize }
        if aspect >= cardSize.width / cardSize.height {
            return CGSize(width: cardSize.width, height: max(1, cardSize.width / aspect))
        }
        return CGSize(width: max(1, cardSize.height * aspect), height: cardSize.height)
    }
    struct Slot {
        let x: CGFloat
        let y: CGFloat
        let scale: CGFloat
        let rotation: Double
    }
    // Old stack-style rotations, with enough offset to expose the rear edges.
    // The last item is always the straight, centered front card.
    private static let layers: [Slot] = [
        Slot(x: 12, y: -7, scale: 0.98, rotation: 9),
        Slot(x: -11, y: -5, scale: 0.98, rotation: -9),
        Slot(x: 9, y: 2, scale: 0.98, rotation: 7),
        Slot(x: 0, y: 0, scale: 1, rotation: 0),
    ]
    static func slot(index: Int, count: Int) -> Slot {
        let n = min(maximumVisible, max(1, count))
        return layers[maximumVisible - n + min(n - 1, max(0, index))]
    }
    static func boundingBox(_ slot: Slot) -> CGRect {
        let radians = slot.rotation * .pi / 180
        let w = cardSize.width * slot.scale, h = cardSize.height * slot.scale
        let bw = w * CGFloat(abs(cos(radians))) + h * CGFloat(abs(sin(radians)))
        let bh = h * CGFloat(abs(cos(radians))) + w * CGFloat(abs(sin(radians)))
        return CGRect(x: stackSize.width / 2 + slot.x - bw / 2,
                      y: stackSize.height / 2 + slot.y - bh / 2, width: bw, height: bh)
    }
}
