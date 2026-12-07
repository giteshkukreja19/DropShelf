import AppKit
import Carbon

// Register screenshot and opt-in productivity shortcuts here. Unlike a global NSEvent monitor,
// a registered hot key is delivered to this app instead of Finder's view menu.
@MainActor
final class ShelfScreenshotHotKeys {
    static let shared = ShelfScreenshotHotKeys()
    private let modes: [ShelfScreenshotMode] = [.screen, .window, .area]
    var onProductivityShortcut: ((ShelfShortcut) -> Void)?
    private var registeredShortcuts: [ShelfShortcut] { modes.map(\.shortcut) + [.commandBar, .clipboardHistory] }
    private var registrations: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var observer: NSObjectProtocol?
    private var lastConfiguration: [String]?
    private var suspended = false
    private static let signature: OSType = 0x44535343 // DSSC

    func start() {
        guard handler == nil else { return }
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let result = types.withUnsafeMutableBufferPointer { buffer in
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let code = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                             MemoryLayout<EventHotKeyID>.size, nil, &identifier)
                guard code == noErr, identifier.signature == 0x44535343 else { return OSStatus(eventNotHandledErr) }
                if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
                    let id = identifier.id
                    Task { @MainActor in ShelfScreenshotHotKeys.shared.fire(id) }
                }
                return noErr
            }, buffer.count, buffer.baseAddress, nil, &handler)
        }
        guard result == noErr else { NSLog("DropShelf screenshot hot-key handler failed: %d", result); return }
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in ShelfScreenshotHotKeys.shared.refresh() }
        }
        refresh()
    }
    func stop() {
        unregister()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let handler { RemoveEventHandler(handler) }
        handler = nil; lastConfiguration = nil
    }
    func suspend(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        refresh()
    }
    func refresh() {
        guard handler != nil else { return }
        let shortcuts = suspended ? [] : registeredShortcuts.filter(\.enabled)
        let configuration = shortcuts.map { "\($0.rawValue):\($0.key):\($0.flags.rawValue):\($0.screenshotKeyCode ?? 65535)" }
        guard configuration != lastConfiguration else { return }
        unregister(); lastConfiguration = configuration
        for (index, shortcut) in registeredShortcuts.enumerated() where shortcuts.contains(shortcut) {
            guard let keyCode = shortcut.screenshotKeyCode else {
                reportIssue(shortcut, "Record a new shortcut for \(shortcut.title.lowercased()).")
                continue
            }
            var modifiers: UInt32 = 0
            if shortcut.flags.contains(.command) { modifiers |= UInt32(cmdKey) }
            if shortcut.flags.contains(.control) { modifiers |= UInt32(controlKey) }
            if shortcut.flags.contains(.option) { modifiers |= UInt32(optionKey) }
            if shortcut.flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
            var reference: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: UInt32(index + 1))
            let result = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &reference)
            if result == noErr, let reference { registrations.append(reference) }
            else {
                NSLog("DropShelf screenshot hot-key %@ registration failed: %d", shortcut.label, result)
                reportIssue(shortcut, "\(shortcut.label) is unavailable. Choose another shortcut.")
            }
        }
    }
    private func reportIssue(_ shortcut: ShelfShortcut, _ message: String) {
        if shortcut.isScreenshot { ShelfScreenshots.shared.reportShortcutIssue(message) }
        else { NSLog("DropShelf productivity hot-key: %@", message) }
    }
    private func unregister() { for reference in registrations { UnregisterEventHotKey(reference) }; registrations.removeAll() }
    private func fire(_ id: UInt32) {
        guard !suspended, !ShelfShortcut.recording, id >= 1, id <= UInt32(registeredShortcuts.count) else { return }
        let shortcut = registeredShortcuts[Int(id - 1)]
        guard shortcut.enabled else { return }
        if let mode = modes.first(where: { $0.shortcut == shortcut }) { ShelfScreenshots.shared.capture(mode) }
        else { onProductivityShortcut?(shortcut) }
    }
}
