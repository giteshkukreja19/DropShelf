import AppKit
import SwiftUI

protocol ShelfPanelMarker: AnyObject {}

@MainActor final class ShelfLiveResizeDelegate: NSObject, NSWindowDelegate {
    var minimumSize: (() -> NSSize?)?
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender.inLiveResize, let minimum = minimumSize?() else { return frameSize }
        let visible = sender.screen?.visibleFrame.size ?? minimum
        return NSSize(width: max(min(minimum.width, visible.width), frameSize.width),
                      height: max(min(minimum.height, visible.height), frameSize.height))
    }
}

final class FloatingPanel<Content: View>: NSPanel, ShelfPanelMarker {
    let liveResizeDelegate = ShelfLiveResizeDelegate()
    private weak var shelfBlur: NSVisualEffectView?
    // Set only for independent action windows, not ordinary shelves.
    var actionBack: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if let actionBack, attachedSheet == nil, event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 || (modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "w") {
                if !event.isARepeat { actionBack() }
                return
            }
        }
        super.sendEvent(event)
    }

    private func setBlurActive(_ active: Bool) {
        let state: NSVisualEffectView.State = active ? .active : .inactive
        if let blur = shelfBlur, blur.state != state { blur.state = state }
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        setBlurActive(false)
    }

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if place != .out { setBlurActive(true) }
        super.order(place, relativeTo: otherWin)
        if place == .out { setBlurActive(false) }
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        setBlurActive(true)
        super.makeKeyAndOrderFront(sender)
    }
    init(contentRect: NSRect, @ViewBuilder content: () -> Content) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless, .resizable],
            backing: .buffered,
            defer: false
        )

        acceptsMouseMovedEvents = true
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovable = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false

        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .utilityWindow
        tabbingMode = .disallowed

        let root = FloatingPanelRootView(frame: NSRect(origin: .zero, size: contentRect.size))
        root.wantsLayer = true
        root.layer?.cornerRadius = 22
        root.layer?.cornerCurve = .continuous
        root.layer?.masksToBounds = true

        // Liquid-glass approximation: HUD-style vibrant blur behind a
        // specular highlight gradient and a subtle inner stroke. When the
        // project moves to the macOS 26 SDK, swap `FloatingPanelContent`
        // for a `.glassEffect(in: RoundedRectangle(...))` wrapper and
        // drop the blur view.
        let blur = NSVisualEffectView()
        blur.material = .sidebar
        blur.blendingMode = .behindWindow
        blur.state = .inactive
        shelfBlur = blur
        blur.isEmphasized = false
        blur.appearance = nil

        blur.frame = root.bounds
        blur.autoresizingMask = [.width, .height]

        let hosting = FirstMouseHostingView(
            rootView: FloatingPanelContent(content: content)
        )
        // The app controls panel frames. Do not let the hosting view add
        // intrinsic/minimum content-size constraints during a tool morph.
        hosting.sizingOptions = []
        hosting.frame = root.bounds
        hosting.autoresizingMask = [.width, .height]

        root.addSubview(blur)
        root.addSubview(hosting)

        // Fixed-edge children resize with the panel without a constraint solve.
        contentView = root
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Hosting view that delivers the first click even when the panel isn't key.
/// Without this, clicks on a non-key `.nonactivatingPanel` only bring the panel
/// to key state and the underlying SwiftUI view never sees the event.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Injects `QuickLookController.shared` into the shelf panel's responder chain
/// so QLPreviewPanel can discover a controller and the space key is routed to it.
private final class FloatingPanelRootView: NSView {
    override var nextResponder: NSResponder? {
        get {
            QuickLookController.shared.nextResponder = super.nextResponder
            return QuickLookController.shared
        }
        set { super.nextResponder = newValue }
    }

    override var acceptsFirstResponder: Bool { true }
}

private struct FloatingPanelContent<Content: View>: View {
    let content: Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ZStack {
            // Keep the native material visible; use a solid semantic fill
            // when Reduce Transparency is enabled.
            if reduceTransparency {
                Color(nsColor: .windowBackgroundColor).allowsHitTesting(false)
            } else {
                (colorScheme == .dark ? Color.black.opacity(0.20) : Color.white.opacity(0.12))
                    .allowsHitTesting(false)
            }

            // Subtle even stroke — no top-weighted gradient.
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)

            // No padding here — each shelf view applies its own margin so
            // that compact states (e.g. docked) can fill the panel edge-to-
            // edge and accept drops across the full visible surface.
            content
        }
        .ignoresSafeArea()
    }
}
