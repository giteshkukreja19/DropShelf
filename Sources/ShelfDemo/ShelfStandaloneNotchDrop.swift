import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class ShelfStandaloneNotchDrop {
    static let shared = ShelfStandaloneNotchDrop()
    private var panel: NSPanel?
    private var pendingHide: DispatchWorkItem?
    private var sharingService: NSSharingService?
    private var targetFrame: NSRect? {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) else { return nil }
        let width: CGFloat
        let center: CGFloat
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            width = max(80, right.minX - left.maxX + 8); center = (left.maxX + right.minX) / 2
        } else { width = 188; center = screen.frame.midX }
        return NSRect(x: center - width / 2, y: screen.frame.maxY - screen.safeAreaInsets.top - 5, width: width, height: screen.safeAreaInsets.top + 5)
    }
    private var enabled: Bool {
        (UserDefaults.standard.object(forKey: "shelf.notchIsland.dropEnabled") as? Bool ?? true) && !ShelfReleasePolicy.islandEnabled()
    }
    func claims(_ point: NSPoint) -> Bool { enabled && panel?.isVisible == true && (targetFrame?.contains(point) ?? false) }
    @discardableResult
    func update(dragging: Bool) -> Bool {
        // The common non-file mouse gesture does not need screen geometry or preferences.
        if !dragging && panel == nil { return false }
        guard enabled, let frame = targetFrame else { hide(); return false }
        if !dragging {
            if panel != nil && pendingHide == nil {
                let work = DispatchWorkItem { [weak self] in self?.hide() }
                pendingHide = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.20, execute: work)
            }
            return false
        }
        pendingHide?.cancel(); pendingHide = nil
        let mode = UserDefaults.standard.string(forKey: "shelf.notchIsland.dropHighlight") ?? ShelfNotchHighlightPolicy.hover
        let near = frame.insetBy(dx: -10, dy: -14).contains(NSEvent.mouseLocation)
        guard ShelfNotchHighlightPolicy.showsTarget(mode: mode, near: near) else { hide(); return false }
        if panel == nil {
            let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = false
            window.level = .statusBar; window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = ShelfDropView(frame: NSRect(origin: .zero, size: frame.size))
            view.autoresizingMask = [.width, .height]
            view.wantsLayer = true
            // Almost transparent AppKit drag receiver, no label or extra black panel.
            view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.005).cgColor
            view.layer?.cornerRadius = 8
            view.layer?.borderColor = NSColor.controlAccentColor.cgColor
            view.allowDrop = { [weak self] in self?.enabled == true }
            view.onPerformDrop = { [weak self] board in
                guard let self, self.enabled else { return false }
                let urls = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
                guard !urls.isEmpty else { return false }
                let route = UserDefaults.standard.string(forKey: "shelf.notchIsland.dropTarget")
                if route == "AirDrop", let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: urls) {
                    self.sharingService = service; service.perform(withItems: urls); self.hide(); return true
                }
                let reuse = route == "CurrentShelf"
                let result = (NSApp.delegate as? AppDelegate)?.createIslandShelf(urls, reuse: reuse) ?? false
                self.hide(); return result
            }
            window.contentView = view
            panel = window
        }
        if let panel {
            let width: CGFloat = ShelfNotchHighlightPolicy.highlights(mode: mode, near: near) ? 2 : 0
            if panel.contentView?.layer?.borderWidth != width {
                CATransaction.begin(); CATransaction.setDisableActions(true)
                panel.contentView?.layer?.borderWidth = width
                CATransaction.commit()
            }
            if panel.frame != frame { panel.setFrame(frame, display: false) }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        return near
    }
    func hide() { pendingHide?.cancel(); pendingHide = nil; panel?.orderOut(nil); panel = nil }
}
