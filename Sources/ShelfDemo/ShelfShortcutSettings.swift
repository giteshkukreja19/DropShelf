import AppKit
import SwiftUI

enum ShelfShortcut: String, CaseIterable, Identifiable {
    case new, clipboard, capture, recordingControls, stopRecording, pauseRecording, keyboardCleaning, islandTimer, screenshotScreen, screenshotWindow, screenshotArea, commandBar, clipboardHistory
    var id: String { rawValue }
    static var recording = false
    static let mask: NSEvent.ModifierFlags = [.command, .option, .shift, .control]
    var title: String {
        switch self { case .new: return "New Shelf"; case .clipboard: return "Clipboard Shelf"; case .capture: return "Capture Screen Text"; case .recordingControls: return "Open Capture Studio"; case .stopRecording: return "Stop Screen Recording"; case .pauseRecording: return "Pause / Resume Recording"; case .keyboardCleaning: return "Keyboard Cleaning"; case .islandTimer: return "Dynamic Island Timer"; case .screenshotScreen: return "Capture entire screen"; case .screenshotWindow: return "Capture window"; case .screenshotArea: return "Capture selected area"; case .commandBar: return "Command Bar"; case .clipboardHistory: return "Clipboard History" }
    }
    var defaultKey: String { switch self { case .new: return "n"; case .clipboard: return "a"; case .capture: return "c"; case .recordingControls: return "r"; case .stopRecording: return "s"; case .pauseRecording: return "p"; case .keyboardCleaning: return "k"; case .islandTimer: return "t"; case .screenshotScreen: return "3"; case .screenshotWindow: return "4"; case .screenshotArea: return "5"; case .commandBar: return "k"; case .clipboardHistory: return "v" } }
    var isScreenshot: Bool { self == .screenshotScreen || self == .screenshotWindow || self == .screenshotArea }
    var isRegisteredHotKey: Bool { isScreenshot || self == .commandBar || self == .clipboardHistory }
    var prefix: String { "shortcut." + rawValue }
    var enabled: Bool {
        if isScreenshot && UserDefaults.standard.object(forKey: "screenshots.enabled") as? Bool == false { return false }
        if self == .keyboardCleaning && !KeyboardCleaningController.enabled { return false }
        if self == .islandTimer && (!ShelfReleasePolicy.islandEnabled() || UserDefaults.standard.object(forKey: "shelf.notchIsland.timerEnabled") as? Bool == false) { return false }
        if isScreenshot && UserDefaults.standard.string(forKey: prefix + ".key") == nil { return false }
        if self == .recordingControls && !UserDefaults.standard.bool(forKey: "recorder.featureEnabled") { return false }
        return UserDefaults.standard.object(forKey: prefix + ".enabled") as? Bool ?? (self != .commandBar && self != .clipboardHistory)
    }
    // Newly recorded shortcuts store the physical key. Legacy letter/number
    // assignments use the standard ANSI Mac key map until recorded again.
    var screenshotKeyCode: UInt32? {
        guard isRegisteredHotKey else { return nil }
        if let stored = UserDefaults.standard.object(forKey: prefix + ".keyCode") as? Int,
           (0...127).contains(stored) { return UInt32(stored) }
        return ShelfQuickCapturePolicy.legacyKeyCode(key)
    }
    var key: String { UserDefaults.standard.string(forKey: prefix + ".key") ?? defaultKey }
    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: UInt(UserDefaults.standard.object(forKey: prefix + ".flags") as? Int ?? Int((isScreenshot ? NSEvent.ModifierFlags([.control, .command]) : isRegisteredHotKey ? NSEvent.ModifierFlags([.control, .option, .command]) : self == .recordingControls || self == .stopRecording || self == .pauseRecording ? NSEvent.ModifierFlags([.command, .option, .shift]) : NSEvent.ModifierFlags([.option, .shift])).rawValue))) }
    var label: String { (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + key.uppercased() }
    func matches(_ event: NSEvent) -> Bool { enabled && event.modifierFlags.intersection(Self.mask) == flags && event.charactersIgnoringModifiers?.lowercased() == key }
    func configure(_ item: NSMenuItem) { item.keyEquivalent = enabled ? key : ""; item.keyEquivalentModifierMask = flags }
}

struct ShelfShortcutSettings: View {
    var onlyScreenshots = false
    var selectedShortcut: ShelfShortcut? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var revision = 0
    @State private var active: ShelfShortcut?
    @State private var monitor: Any?
    @State private var message = ""
    @Environment(\.colorScheme) private var colorScheme
    private var shortcuts: [ShelfShortcut] {
        ShelfShortcut.allCases.filter { (selectedShortcut == nil || $0 == selectedShortcut) && (!onlyScreenshots || $0.isScreenshot) && ($0 != .keyboardCleaning || KeyboardCleaningController.enabled) && ($0 != .islandTimer || ShelfReleasePolicy.islandEnabled()) }
    }
    var body: some View {
        let _ = revision
        VStack(alignment: .leading, spacing: 12) {
            Text("Keyboard Shortcuts").font(.system(size: 19, weight: .semibold))
            Text("Select a shortcut and press a new combination. Escape cancels.").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(shortcuts) { shortcut in
                        HStack(spacing: 10) {
                            Text(shortcut.title).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button(active == shortcut ? "Press shortcut…" : shortcut.isScreenshot && UserDefaults.standard.string(forKey: shortcut.prefix + ".key") == nil ? "Record Shortcut" : shortcut.label) { record(shortcut) }
                                .buttonStyle(ShelfSmallButton()).frame(minWidth: 110, alignment: .trailing)
                            Toggle(shortcut.title, isOn: Binding(get: { shortcut.enabled }, set: { value in
                                if value && shortcut.isScreenshot && UserDefaults.standard.string(forKey: shortcut.prefix + ".key") == nil { record(shortcut); return }
                                if value && ShelfShortcut.allCases.contains(where: { $0 != shortcut && $0.enabled && $0.key == shortcut.key && $0.flags == shortcut.flags }) { record(shortcut); return }
                                UserDefaults.standard.set(value, forKey: shortcut.prefix + ".enabled"); revision += 1
                            })).labelsHidden().toggleStyle(ShelfNativeSwitchStyle())
                        }.padding(.horizontal, 10).padding(.vertical, 5)
                        if shortcut != shortcuts.last { Divider().padding(.horizontal, 10) }
                    }
                }.background(ShelfSettingsPalette.card(colorScheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Button("Restore Defaults") {
                    stop()
                    for shortcut in ShelfShortcut.allCases.filter({ (selectedShortcut == nil || $0 == selectedShortcut) && (!onlyScreenshots || $0.isScreenshot) && (ShelfReleasePolicy.dynamicIsland || $0 != .islandTimer) }) { for suffix in [".key", ".flags", ".enabled", ".keyCode"] { UserDefaults.standard.removeObject(forKey: shortcut.prefix + suffix) } }
                    revision += 1; message = ""
                }.buttonStyle(ShelfSmallButton())
                Spacer()
                Button("Done") { stop(); dismiss() }.buttonStyle(ShelfSmallButton(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 510, height: selectedShortcut == nil ? (onlyScreenshots ? 260 : 510) : 205).onDisappear { stop() }
    }
    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil; active = nil; ShelfShortcut.recording = false; ShelfScreenshotHotKeys.shared.suspend(false)
    }
    private func record(_ shortcut: ShelfShortcut) {
        stop(); active = shortcut; ShelfShortcut.recording = true; ShelfScreenshotHotKeys.shared.suspend(true); message = ""
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stop(); return nil }
            let flags = event.modifierFlags.intersection(ShelfShortcut.mask)
            guard !flags.intersection([.command,.control,.option]).isEmpty, let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1, key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { message = "Use a modifier and a letter or number."; return nil }
            guard !ShelfShortcut.allCases.contains(where: { $0 != shortcut && $0.enabled && $0.key == key && $0.flags == flags }), !(flags == .command && ["q","w","a","v","c","x"].contains(key)) else { message = "That shortcut is already reserved."; return nil }
            UserDefaults.standard.set(key, forKey: shortcut.prefix + ".key")
            UserDefaults.standard.set(Int(event.keyCode), forKey: shortcut.prefix + ".keyCode")
            UserDefaults.standard.set(Int(flags.rawValue), forKey: shortcut.prefix + ".flags")
            UserDefaults.standard.set(true, forKey: shortcut.prefix + ".enabled")
            stop(); revision += 1; return nil
        }
    }
}
