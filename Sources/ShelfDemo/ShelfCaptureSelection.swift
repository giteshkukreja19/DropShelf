import AppKit
import CoreGraphics

@MainActor enum ShelfCaptureSelection {
    struct Target { let id: CGWindowID; let bounds: CGRect }
    static func foregroundWindow() -> Target? {
        let own = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in windows {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != own,
                  front == own || front == nil || pid == front,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let dict = w[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary), bounds.width > 40, bounds.height > 40,
                  let number = w[kCGWindowNumber as String] as? NSNumber else { continue }
            return Target(id: number.uint32Value, bounds: bounds)
        }
        return nil
    }
    static func globalBounds(_ screen: NSScreen) -> CGRect {
        let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        return CGRect(x: screen.frame.minX, y: top - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
    }
    static func screen(for rect: CGRect) -> NSScreen? {
        NSScreen.screens.max { a, b in
            let x = globalBounds(a).intersection(rect), y = globalBounds(b).intersection(rect)
            return (x.isNull ? 0 : x.width*x.height) < (y.isNull ? 0 : y.width*y.height)
        }
    }
    private static var active: CaptureSelectionSession?
    static var isSelecting: Bool { active != nil }
    static func screenUnderPointer() -> NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main ?? NSScreen.screens.first
    }
    static func cancel(recording: Bool) {
        guard let active, active.recording == recording else { return }
        active.finish(nil)
    }
    static func choose(on screen: NSScreen, windowBounds: CGRect? = nil, recording: Bool) async -> CGRect? {
        guard active == nil, !Task.isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            let session = CaptureSelectionSession(screen: screen, windowBounds: windowBounds, recording: recording, continuation: continuation)
            active = session
            session.didFinish = { [weak session] in
                if active === session { active = nil }
            }
            session.show()
        }
    }
}

// Own the panel and continuation until the event callback has returned. A double
// click, Escape, display change or external close cannot complete a session twice.
@MainActor
private final class CaptureSelectionSession: NSObject, NSWindowDelegate {
    let recording: Bool
    private let panel: CaptureAreaPanel
    private let view: CaptureAreaView
    private weak var previousKeyWindow: NSWindow?
    private var continuation: CheckedContinuation<CGRect?, Never>?
    private var screenObserver: NSObjectProtocol?
    var didFinish: (() -> Void)?

    init(screen: NSScreen, windowBounds: CGRect?, recording: Bool, continuation: CheckedContinuation<CGRect?, Never>) {
        self.recording = recording
        self.continuation = continuation
        previousKeyWindow = NSApp.keyWindow
        panel = CaptureAreaPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        view = CaptureAreaView(frame: CGRect(origin: .zero, size: screen.frame.size))
        super.init()
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        view.safeTop = max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY)
        view.pixelScale = screen.backingScaleFactor
        view.recording = recording
        if let windowBounds {
            let global = ShelfCaptureSelection.globalBounds(screen)
            view.selection = ShelfCaptureGeometry.clipped(windowBounds.offsetBy(dx: -global.minX, dy: -global.minY), to: view.bounds)
            view.fixedWindow = true
        }
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.layerContentsRedrawPolicy = .onSetNeedsDisplay
        panel.contentView = view
        view.finish = { [weak self] rect in self?.finish(rect) }
    }
    func show() {
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.finish(nil) }
        }
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(view)
    }
    func windowWillClose(_ notification: Notification) { finish(nil, alreadyClosing: true) }
    func finish(_ rect: CGRect?, alreadyClosing: Bool = false) {
        guard let pending = continuation else { return }
        continuation = nil
        view.finish = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        let result = rect.flatMap { ShelfCaptureGeometry.captureRect($0, in: view.bounds) }
        if !alreadyClosing { panel.orderOut(nil) }
        // Close outside mouseDown/keyDown and clear the active session before resuming.
        DispatchQueue.main.async { [self] in
            panel.delegate = nil
            if !alreadyClosing { panel.close() }
            if NSApp.isActive, let previousKeyWindow, previousKeyWindow.isVisible { previousKeyWindow.makeKey() }
            didFinish?()
            didFinish = nil
            pending.resume(returning: result)
        }
    }
}

@MainActor
final class CaptureAreaPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class CaptureAreaView: NSView {
    var finish: ((CGRect?) -> Void)?
    var selection = CGRect.zero
    var fixedWindow = false
    var recording = false
    private var origin = CGPoint.zero
    private var previous = CGRect.zero
    private var edges = 0
    private var edgeOffset = CGPoint.zero
    private var dragging = false
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var allowsVibrancy: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    private func clamped(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
    }
    private var valid: Bool { selection.width >= 16 && selection.height >= 16 }
    var safeTop: CGFloat = 0
    var pixelScale: CGFloat = 1
    private var toolbar: CGRect { ShelfCaptureGeometry.toolbar(in: bounds, selection: selection, safeTop: safeTop) }
    private var cancelRect: CGRect { CGRect(x: toolbar.minX + 8, y: toolbar.minY + 6, width: 72, height: 29) }
    private var confirmRect: CGRect { CGRect(x: toolbar.maxX - 100, y: toolbar.minY + 6, width: 92, height: 29) }
    private func redraw(from old: CGRect, oldToolbar: CGRect) {
        let changed = old.union(selection).insetBy(dx: -8, dy: -8)
        setNeedsDisplay(changed.union(oldToolbar).union(toolbar).intersection(bounds))
    }
    override func mouseDown(with event: NSEvent) {
        let p = clamped(convert(event.locationInWindow, from: nil))
        if cancelRect.contains(p) { finish?(nil); return }
        if valid && confirmRect.contains(p) { finish?(selection); return }
        if toolbar.contains(p) { return }
        if fixedWindow { if valid && selection.contains(p) { finish?(selection) }; return }
        let old = selection, oldToolbar = toolbar
        origin = p; previous = selection; edges = 0; edgeOffset = .zero
        if valid && selection.insetBy(dx: -9, dy: -9).contains(p) {
            let left = abs(p.x-selection.minX), right = abs(p.x-selection.maxX)
            let top = abs(p.y-selection.minY), bottom = abs(p.y-selection.maxY)
            if min(left, right) <= 9 {
                if left <= right { edges |= 1; edgeOffset.x = selection.minX-p.x }
                else { edges |= 2; edgeOffset.x = selection.maxX-p.x }
            }
            if min(top, bottom) <= 9 {
                if top <= bottom { edges |= 4; edgeOffset.y = selection.minY-p.y }
                else { edges |= 8; edgeOffset.y = selection.maxY-p.y }
            }
            if edges == 0 && selection.contains(p) { edges = 16 }
        }
        if edges == 0 { selection = CGRect(origin: p, size: .zero) }
        dragging = true; redraw(from: old, oldToolbar: oldToolbar)
    }
    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        let p = clamped(convert(event.locationInWindow, from: nil))
        let old = selection, oldToolbar = toolbar
        if edges == 16 {
            selection = ShelfCaptureGeometry.moving(previous, by: CGPoint(x: p.x-origin.x, y: p.y-origin.y), in: bounds)
        } else if edges != 0 {
            selection = ShelfCaptureGeometry.resizing(previous, edges: edges, point: CGPoint(x: p.x+edgeOffset.x, y: p.y+edgeOffset.y), in: bounds)
        } else {
            selection = CGRect(x: min(origin.x,p.x), y: min(origin.y,p.y), width: abs(p.x-origin.x), height: abs(p.y-origin.y))
        }
        redraw(from: old, oldToolbar: oldToolbar)
    }
    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        mouseDragged(with: event)
        let old = selection, oldToolbar = toolbar
        dragging = false
        selection = ShelfCaptureGeometry.captureRect(selection, in: bounds) ?? .zero
        redraw(from: old, oldToolbar: oldToolbar)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { finish?(nil) }
        else if (event.keyCode == 36 || event.keyCode == 76) && valid { finish?(selection) }
        else { super.keyDown(with: event) }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Explicitly clear the backing pixels, including pixels that belonged to
        // the previous selection. Shade only four outside rectangles, not a tinted view.
        ShelfCaptureGeometry.paintShade(in: context, dirtyRect: dirtyRect, selection: selection, bounds: bounds)
        if !selection.isEmpty {
            let border = NSBezierPath(rect: selection)
            border.lineWidth = 3
            NSColor.black.withAlphaComponent(0.65).setStroke(); border.stroke()
            border.lineWidth = 1.5
            NSColor.white.setStroke(); border.stroke()
            if !fixedWindow {
                for x in [selection.minX, selection.midX, selection.maxX] {
                    for y in [selection.minY, selection.midY, selection.maxY] where x != selection.midX || y != selection.midY {
                        let handle = NSBezierPath(ovalIn: CGRect(x: x-3, y: y-3, width: 6, height: 6))
                        NSColor.white.setFill(); handle.fill()
                        NSColor.black.withAlphaComponent(0.65).setStroke(); handle.lineWidth = 0.7; handle.stroke()
                    }
                }
            }
        }
        // The toolbar is not drawn while dragging, and is placed outside the
        // cutout whenever space permits. It is removed before the capture begins.
        guard !dragging else { return }
        func text(_ title: String, in rect: CGRect, size: CGFloat, color: NSColor, weight: NSFont.Weight = .medium) {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color]
            let label = title as NSString; let measured = label.size(withAttributes: attrs)
            label.draw(at: CGPoint(x: rect.midX-measured.width/2, y: rect.midY-measured.height/2), withAttributes: attrs)
        }
        func button(_ title: String, _ rect: CGRect, _ color: NSColor, enabled: Bool = true) {
            color.setFill(); NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).fill()
            text(title, in: rect, size: 12, color: NSColor.white.withAlphaComponent(enabled ? 1 : 0.5), weight: .semibold)
        }
        let surface = NSBezierPath(roundedRect: toolbar, xRadius: 15, yRadius: 15)
        NSColor(white: 0.10, alpha: 0.96).setFill(); surface.fill()
        NSColor(white: 1, alpha: 0.18).setStroke(); surface.lineWidth = 1; surface.stroke()
        button("Cancel", cancelRect, NSColor(white: 1, alpha: 0.12))
        button(recording ? "Record" : "Capture", confirmRect, valid ? .systemBlue : NSColor(white: 1, alpha: 0.10), enabled: valid)
        let modeRect = CGRect(x: cancelRect.maxX + 3, y: cancelRect.minY, width: confirmRect.minX-cancelRect.maxX-6, height: cancelRect.height)
        text(fixedWindow ? "Window" : "Area", in: modeRect, size: 12, color: .white)
        let message: String
        if valid {
            let r = ShelfCaptureGeometry.captureRect(selection, in: bounds) ?? selection
            let width = Int((r.width * pixelScale).rounded()), height = Int((r.height * pixelScale).rounded())
            message = fixedWindow ? "Return to confirm · Esc to cancel" : "\(width) × \(height) px · Return to confirm"
        } else { message = "Drag to select an area · Esc to cancel" }
        text(message, in: CGRect(x: toolbar.minX+4, y: toolbar.minY+36, width: toolbar.width-8, height: 19), size: 11, color: NSColor(white: 0.86, alpha: 1))
    }
}
