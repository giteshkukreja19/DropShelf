import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import SwiftUI

// Only keyboard events are intercepted. The deadline is checked even if the UI timer is delayed.
private func cleaningEventCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        DispatchQueue.main.async { KeyboardCleaningController.shared.stop() }
        return Unmanaged.passUnretained(event)
    }
    guard let context else { return Unmanaged.passUnretained(event) }
    let deadline = context.assumingMemoryBound(to: Double.self).pointee
    guard ProcessInfo.processInfo.systemUptime < deadline else { return Unmanaged.passUnretained(event) }
    switch type {
    case .keyDown, .keyUp, .flagsChanged: return nil
    default: return Unmanaged.passUnretained(event)
    }
}

// Match Capture Studio's continuous, rounded surface without a separate titlebar.
@MainActor
private final class KeyboardCleaningPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performClose(_ sender: Any?) { close() }
}

@MainActor
final class KeyboardCleaningController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = KeyboardCleaningController()
    @Published private(set) var remaining = 0
    @Published private(set) var message = ""
    @Published private(set) var manualMode = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var deadline: UnsafeMutablePointer<Double>?
    private var timer: Timer?
    private var window: NSPanel?
    private var sleepObserver: NSObjectProtocol?

    nonisolated static var enabled: Bool { UserDefaults.standard.object(forKey: "keyboardCleaning.enabled") as? Bool ?? true }

    func disable() {
        stop()
        window?.close()
    }

    func show() {
        guard Self.enabled else { return }
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let panel = KeyboardCleaningPanel(contentRect: NSRect(x: 0, y: 0, width: 410, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.title = "Keyboard Cleaning"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.contentViewController = NSHostingController(rootView: KeyboardCleaningView(controller: self).shelfPopupSurface(radius: 18))
        window = panel
        panel.delegate = self
        panel.contentViewController?.view.layoutSubtreeIfNeeded()
        if let size = panel.contentViewController?.view.fittingSize,
           size.height.isFinite, size.height > 0 {
            panel.setContentSize(NSSize(width: 410, height: size.height))
        }
        panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func closeWindow() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        stop()
        window = nil
    }

    private func resizeForContent() {
        DispatchQueue.main.async { [weak self] in
            guard let panel = self?.window, let view = panel.contentViewController?.view else { return }
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            guard size.height.isFinite, size.height > 0 else { return }
            // Keep the title and close button stable when the lock state or a
            // permission message changes the content height.
            let safe = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
            let width: CGFloat = 410
            let height = size.height
            let x = max(safe.minX, min(panel.frame.minX, safe.maxX - width))
            let y = max(safe.minY, min(panel.frame.maxY, safe.maxY) - height)
            let target = NSRect(x: x, y: y, width: width, height: height)
            if panel.frame != target { panel.setFrame(target, display: true) }
        }
    }

    func openPermissions() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func start() {
        guard Self.enabled, tap == nil else { return }
        message = ""
        guard AXIsProcessTrusted() else {
            message = "Allow DropShelf in Accessibility, then click Lock Keyboard again."
            resizeForContent()
            return
        }
        let stored = UserDefaults.standard.object(forKey: "keyboardCleaning.seconds") as? Int ?? 120
        manualMode = stored == 0
        let seconds = manualMode ? 3600 : ([120, 300, 600, 900].contains(stored) ? stored : 120)
        let deadline = UnsafeMutablePointer<Double>.allocate(capacity: 1)
        deadline.initialize(to: ProcessInfo.processInfo.systemUptime + Double(seconds))
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: cleaningEventCallback, userInfo: UnsafeMutableRawPointer(deadline)) else {
            deadline.deinitialize(count: 1); deadline.deallocate()
            message = "Keyboard locking is unavailable. Check Accessibility and Input Monitoring permissions."
            resizeForContent()
            return
        }
        guard let loopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port); deadline.deinitialize(count: 1); deadline.deallocate(); message = "Could not start keyboard cleaning."; return
        }
        self.deadline = deadline; tap = port; source = loopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), loopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        remaining = 1 // Active-state sentinel; no countdown publication.
        resizeForContent()
        let timer = Timer(timeInterval: Double(seconds), repeats: false) { [weak self] _ in Task { @MainActor in self?.stop() } }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.stop() } }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        source = nil; tap = nil
        if let deadline { deadline.deinitialize(count: 1); deadline.deallocate() }
        deadline = nil; remaining = 0; manualMode = false
        resizeForContent()
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver); self.sleepObserver = nil }
    }
}

private struct KeyboardCleaningView: View {
    @ObservedObject var controller: KeyboardCleaningController
    @AppStorage("keyboardCleaning.seconds") private var seconds = 120
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Label("Keyboard Cleaning", systemImage: "keyboard")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .overlay { ShelfWindowDragHandle() }
                Button { controller.closeWindow() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close Keyboard Cleaning")
                .help("Close and unlock keyboard")
            }
            Divider()
            Image(systemName: controller.remaining > 0 ? "lock.fill" : "keyboard")
                .font(.system(size: 32, weight: .medium)).foregroundStyle(Color.accentColor)
                .frame(width: 62, height: 56).background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            Text(controller.remaining > 0 ? "Keyboard locked" : "Clean your keyboard").font(.title2.bold())
            Text("Mouse and trackpad remain active.").font(.subheadline).foregroundStyle(.secondary)
            if controller.remaining > 0 {
                Text("Use your trackpad or mouse to unlock.").font(.caption).foregroundStyle(.secondary)
                Button { controller.stop() } label: { Label("Unlock Keyboard", systemImage: "lock.open").frame(maxWidth: .infinity) }
                    .buttonStyle(ShelfGlassButton(prominent: true))
            } else {
                HStack {
                    Text("Unlock after"); Spacer()
                    ModernSettingsMenu(title: "Unlock after", selection: $seconds, options: [(120,"2 minutes"),(300,"5 minutes"),(600,"10 minutes"),(900,"15 minutes"),(0,"Manual unlock")])
                }.padding(12).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                Button { controller.start() } label: { Label("Lock Keyboard", systemImage: "lock").frame(maxWidth: .infinity) }
                    .buttonStyle(ShelfGlassButton(prominent: true))
            }
            if !controller.message.isEmpty {
                VStack(spacing: 6) {
                    Text(controller.message).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    Button("Open System Settings…") { controller.openPermissions() }.buttonStyle(ShelfGlassButton())
                }
            }
            Text(seconds == 0 ? "Manual mode automatically unlocks after one hour for safety." : "Some system-reserved keys may remain active.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(18).frame(width: 410).fixedSize(horizontal: false, vertical: true)
            .onAppear { if ![0, 120, 300, 600, 900].contains(seconds) { seconds = 120 } }
    }
}
