import AppKit
import CoreGraphics

// One pass-through window and one transparent cutout per recording session.
@MainActor
final class ShelfRecordingShade {
    private var panel: NSPanel?
    var windowIDs: [CGWindowID] {
        guard let panel, panel.windowNumber > 0 else { return [] }
        return [CGWindowID(panel.windowNumber)]
    }
    func show(on screen: NSScreen, selection: CGRect) {
        hide()
        let bounds = CGRect(origin: .zero, size: screen.frame.size)
        guard let selection = ShelfCaptureGeometry.captureRect(selection, in: bounds), selection != bounds else { return }
        let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let mask = RecordingShadeView(frame: bounds, selection: selection)
        window.contentView = mask
        window.setFrame(screen.frame, display: false)
        panel = window
        mask.needsDisplay = true
        window.orderFrontRegardless()
    }
    func hide() {
        guard let window = panel else { return }
        panel = nil
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }
}

@MainActor private final class RecordingShadeView: NSView {
    private let selection: CGRect
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    init(frame: CGRect, selection: CGRect) {
        self.selection = selection
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        ShelfCaptureGeometry.paintShade(in: context, dirtyRect: dirtyRect, selection: selection, bounds: bounds)
    }
}
