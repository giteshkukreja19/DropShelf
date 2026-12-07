import Foundation

/// Timing and hysteresis for the in-place shelf transition.
enum ActionPanelResizePolicy {
    static let morphDuration: TimeInterval = 0.26
    static let preparationTimeout: UInt64 = 32_000_000
    static func delay(now: TimeInterval, openingUntil: TimeInterval) -> UInt64 {
        UInt64((max(0.016, openingUntil - now) * 1_000_000_000).rounded(.up))
    }
    // Keep the ScrollView's proposed height independent of intermediate NSWindow frames.
    static func contentHeight(target: CGFloat?, viewport: CGFloat, preparing: Bool) -> CGFloat {
        let height = target ?? viewport
        return preparing ? max(500, height) : height
    }
    static func cloudContentHeight(header: CGFloat, body: CGFloat) -> CGFloat? {
        guard header.isFinite, body.isFinite, header > 0, body > 0 else { return nil }
        // 10 pt outer padding on each side, plus the 8 pt header/body gap.
        return ceil(header + body + 28)
    }
    static func initialHeight(measured: CGFloat?, estimate: CGFloat, available: CGFloat) -> CGFloat {
        clampedHeight(measured ?? estimate, available: available)
    }
    static func clampedHeight(_ measured: CGFloat, available: CGFloat) -> CGFloat {
        min(max(1, ceil(measured)), max(1, available))
    }
    static func needsResize(from old: CGFloat, to new: CGFloat) -> Bool {
        old.isFinite && new.isFinite && abs(old - new) > 3
    }
}

/// Cloud configuration and progress have independent sizes; restore the original frame.
/// Keep the right edge stationary where possible (especially for top-right shelves).
enum ShelfCloudGeometry {
    static func fit(_ anchor: CGRect, size: CGSize, visible: CGRect) -> CGRect {
        let inset: CGFloat = 8
        let w = max(1, min(size.width, visible.width - inset * 2))
        let h = max(1, min(size.height, visible.height - inset * 2))
        return CGRect(x: max(visible.minX + inset, min(anchor.maxX - w, visible.maxX - w - inset)),
                      y: max(visible.minY + inset, min(anchor.maxY - h, visible.maxY - h - inset)),
                      width: w, height: h)
    }
    // Restoration must not apply the configuration form's extra screen inset.
    static func restoredFrame(_ frame: CGRect, visible: CGRect) -> CGRect {
        guard !visible.contains(frame) else { return frame }
        let w = min(frame.width, visible.width), h = min(frame.height, visible.height)
        return CGRect(x: max(visible.minX, min(frame.minX, visible.maxX - w)),
                      y: max(visible.minY, min(frame.minY, visible.maxY - h)), width: w, height: h)
    }
    static func resultFrame(shelf: CGRect, visible: CGRect) -> CGRect {
        // Keep result attached to the shelf, without inheriting an expanded
        // workspace's oversized width or adding excessive vertical padding.
        let w = min(max(190, shelf.width), 300, visible.width)
        let h = min(w < 220 ? 88 : 84, visible.height)
        let below = shelf.minY - h - 6
        let above = shelf.maxY + 6
        let y = below >= visible.minY ? below : above + h <= visible.maxY ? above
            : shelf.minY - visible.minY >= visible.maxY - shelf.maxY ? visible.minY : visible.maxY - h
        return restoredFrame(CGRect(x: shelf.midX - w / 2, y: y, width: w, height: h), visible: visible)
    }
    static func progressFrame(original: CGRect, visible: CGRect) -> CGRect {
        fit(original, size: CGSize(width: 200, height: 208), visible: visible)
    }
    static func configurationSize(original: CGSize) -> CGSize {
        CGSize(width: min(400, max(350, original.width)), height: 250)
    }
}

/// Stored as a reference in SwiftUI State, not an observable object: layout
/// preference notifications and task bookkeeping should not trigger view redraws.
final class ShelfActionResizeState {
    var task: Task<Void, Never>?
    var preparationTask: Task<Void, Never>?
    var openingUntil: TimeInterval = 0
    private(set) var returnID: UUID?
    func beginReturn() -> UUID { let id = UUID(); returnID = id; return id }
    func finishReturn(_ id: UUID) -> Bool {
        guard returnID == id else { return false }; returnID = nil; return true
    }
    private(set) var measured: CGFloat?
    func record(_ height: CGFloat) -> Bool {
        guard height.isFinite, height > 0 else { return false }
        if let measured, !ActionPanelResizePolicy.needsResize(from: measured, to: height) { return false }
        measured = height
        return true
    }
    func reset() {
        task?.cancel(); task = nil
        preparationTask?.cancel(); preparationTask = nil
        openingUntil = 0; measured = nil; returnID = nil
    }
}

/// Shared track measurements are expressed in points, independent of state.
enum ShelfCloudBarGeometry {
    static let width: CGFloat = 140
    static let height: CGFloat = 8
    static func determinate(_ progress: Double, width: CGFloat) -> CGFloat {
        max(0, width) * CGFloat(progress.isFinite ? min(1, max(0, progress)) : 0)
    }
    static func indeterminate(time: TimeInterval, width: CGFloat) -> (offset: CGFloat, width: CGFloat) {
        let w = max(0, width)
        let segment = w * 0.25
        let cycle = time.isFinite ? time.truncatingRemainder(dividingBy: 1.6) : 0
        let phase = (1 - cos(cycle * 2 * .pi / 1.6)) / 2
        return ((w - segment) * CGFloat(phase), segment)
    }
}
