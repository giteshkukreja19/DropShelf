import AppKit
import SwiftUI
import CoreGraphics

// Independent of ScreenOCR and recording settings. Capture is user initiated only.
enum ShelfScreenshotMode: String, CaseIterable, Identifiable {
    case screen, window, area
    var id: String { rawValue }
    var title: String { switch self { case .screen: return "Capture entire screen"; case .window: return "Capture window"; case .area: return "Capture selected area" } }
    var shortcut: ShelfShortcut { switch self { case .screen: return .screenshotScreen; case .window: return .screenshotWindow; case .area: return .screenshotArea } }
}

@MainActor final class ShelfScreenshots: ObservableObject {
    static let shared = ShelfScreenshots()
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    private(set) var lastScreenshot: URL?
    private var process: Process?
    private var cancellationRequested = false
    var dedicatedShelf: UUID? { UserDefaults.standard.string(forKey: "screenshots.shelfID").flatMap(UUID.init(uuidString:)) }
    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/DropShelf/Screenshots", isDirectory: true)
    static var enabled: Bool { UserDefaults.standard.object(forKey: "screenshots.enabled") as? Bool ?? true }
    func reportShortcutIssue(_ message: String) { if !busy { status = message } }
    func rememberShelf(_ id: UUID) { UserDefaults.standard.set(id.uuidString, forKey: "screenshots.shelfID") }
    func cancel() {
        guard let process else { return }
        cancellationRequested = true
        if process.isRunning { process.terminate() }
    }
    func capture(_ mode: ShelfScreenshotMode) {
        guard Self.enabled, !busy, !ShelfCaptureSelection.isSelecting else { return }
        if #available(macOS 15.0, *), let recorder = ShelfScreenRecorder.existing, recorder.busy, !recorder.recording {
            status = "Recording is preparing. Try again when ready."; return
        }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            status = "Allow DropShelf in Screen & System Audio Recording, then try again."; showError(); return
        }
        let defaults = UserDefaults.standard
        let folder = defaults.string(forKey: "screenshots.folder").flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultFolder
        let format = defaults.string(forKey: "screenshots.format") ?? "png"
        let ext = ["png", "jpg", "tiff"].contains(format) ? format : "png"
        let date = DateFormatter(); date.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        let file = folder.appendingPathComponent("Screenshot \(date.string(from: Date()))-\(UUID().uuidString.prefix(6)).\(ext)")
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { status = error.localizedDescription; showError(); return }
        // Native interactive selection captures on mouse release (area) or click
        // (window). No recording overlay, confirmation button or fixed sleep.
        let args = ShelfQuickCapturePolicy.arguments(mode: mode.rawValue, format: ext,
                                                     noShadow: defaults.bool(forKey: "screenshots.noShadow"))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = args + [file.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        cancellationRequested = false
        busy = true
        status = mode == .screen ? "Capturing…" : "Selecting capture…"
        process = p
        p.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            DispatchQueue.main.async {
                guard let self, self.process === finished else { return }
                self.finish(file, mode: mode, code: code)
            }
        }
        do { try p.run() }
        catch {
            process = nil; busy = false; status = error.localizedDescription
            showError()
        }
    }
    private func finish(_ file: URL, mode: ShelfScreenshotMode, code: Int32) {
        process = nil
        defer { busy = false; cancellationRequested = false }
        if cancellationRequested || (mode != .screen && !FileManager.default.fileExists(atPath: file.path)) {
            try? FileManager.default.removeItem(at: file)
            if code != 0 && !cancellationRequested { NSLog("DropShelf interactive screenshot exited with status %d (cancelled or unavailable)", code) }
            status = "Capture cancelled or unavailable."
            return
        }
        guard code == 0, let image = NSImage(contentsOf: file), image.isValid else {
            try? FileManager.default.removeItem(at: file)
            status = "Screenshot could not be saved. Check screen recording permission."
            showError(); return
        }
        lastScreenshot = file
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "screenshots.clipboard") { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) }
        let destination = defaults.string(forKey: "screenshots.destination") ?? "New shelf"
        if destination != "Save only" { (NSApp.delegate as? AppDelegate)?.presentScreenshot(file, destination: destination) }
        status = "Saved: \(file.lastPathComponent)"
    }
    private func showError() { let alert = NSAlert(); alert.messageText = "Screenshot unavailable"; alert.informativeText = status; alert.runModal() }
}

struct ShelfScreenshotSettings: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var capture = ShelfScreenshots.shared
    @AppStorage("screenshots.enabled") private var enabled = true
    @AppStorage("screenshots.folder") private var folder = ""
    @AppStorage("screenshots.destination") private var destination = "New shelf"
    @AppStorage("screenshots.format") private var format = "png"
    @AppStorage("screenshots.noShadow") private var noShadow = false
    @AppStorage("screenshots.clipboard") private var clipboard = false
    @State private var selectedShortcut: ShelfShortcut?
    @State private var shortcutMonitor: Any?
    @State private var shortcutMessage = ""
    @State private var shortcutRevision = 0
    var body: some View {
        let _ = shortcutRevision
        VStack(alignment: .leading, spacing: 9) {
            group("Screenshots") { toggle("Enable screenshots", $enabled) }
            ShelfSettingsPair {
                group("Destination") {
                    HStack { Label("Save to", systemImage: "folder"); Spacer(); Button(folder.isEmpty ? "Screenshots" : URL(fileURLWithPath: folder).lastPathComponent) { chooseFolder() }.buttonStyle(ShelfSmallButton()) }
                    Text(folder.isEmpty ? ShelfScreenshots.defaultFolder.path : folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Divider()
                    HStack { Text("Show in"); Spacer(); ModernSettingsMenu(title: "Show in", selection: $destination, options: ["New shelf", "Existing shelf", "Dedicated screenshot shelf", "Save only"].map { ($0, $0) }) }
                }
                group("Capture Modes") {
                    ForEach(ShelfScreenshotMode.allCases) { mode in
                        HStack(spacing: 8) {
                            Label(mode.title, systemImage: mode == .screen ? "display" : mode == .window ? "macwindow" : "viewfinder")
                            Spacer()
                            HStack(spacing: 4) {
                                Button { recordShortcut(mode.shortcut) } label: {
                                    Text(selectedShortcut == mode.shortcut ? "Press Shortcut" : mode.shortcut.enabled ? mode.shortcut.label : "Record Shortcut")
                                        .font(.system(size: 12, weight: .medium)).frame(maxWidth: .infinity).frame(height: 24).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                Button { stopShortcut(); UserDefaults.standard.set(false, forKey: mode.shortcut.prefix + ".enabled"); shortcutRevision += 1 } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 16, height: 24) }.buttonStyle(.plain).help("Clear shortcut")
                                    .opacity(mode.shortcut.enabled && selectedShortcut != mode.shortcut ? 1 : 0)
                                    .disabled(!mode.shortcut.enabled || selectedShortcut == mode.shortcut)
                                    .accessibilityHidden(!mode.shortcut.enabled || selectedShortcut == mode.shortcut)
                            }.padding(.horizontal, 8).frame(width: 145).background(Color.black.opacity(scheme == .dark ? 0.35 : 0.08), in: Capsule())
                                .overlay(Capsule().strokeBorder(selectedShortcut == mode.shortcut ? Color.accentColor : Color.clear, lineWidth: 2))
                            Menu { Button("Capture now") { capture.capture(mode) }.disabled(capture.busy); Button("Restore shortcut") { stopShortcut(); for suffix in [".key", ".flags", ".enabled", ".keyCode"] { UserDefaults.standard.removeObject(forKey: mode.shortcut.prefix + suffix) }; shortcutRevision += 1 } } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 24, height: 24)
                        }
                        if mode != .area { Divider() }
                    }
                    if !shortcutMessage.isEmpty { Text(shortcutMessage).font(.caption).foregroundStyle(.secondary) }
                }
            } right: {
                group("Options") {
                    HStack { Text("File format"); Spacer(); ModernSettingsMenu(title: "File format", selection: $format, options: [("png", "PNG"), ("jpg", "JPEG"), ("tiff", "TIFF")]) }
                    Divider(); toggle("Exclude window shadows", $noShadow)
                    Divider(); toggle("Copy to clipboard", $clipboard)
                }
            }.disabled(!enabled)
            
            HStack { if !capture.status.isEmpty && capture.status != "Ready" && !capture.status.hasPrefix("Saved:") { Text(capture.status).font(.caption).foregroundStyle(.secondary).lineLimit(2) }; Spacer(); Button("Restore Defaults") { stopShortcut(); enabled = true; folder = ""; destination = "New shelf"; format = "png"; noShadow = false; clipboard = false; shortcutRevision += 1; for mode in ShelfScreenshotMode.allCases { for suffix in [".key", ".flags", ".enabled", ".keyCode"] { UserDefaults.standard.removeObject(forKey: mode.shortcut.prefix + suffix) } } }.buttonStyle(ShelfSmallButton()) }
        }.onDisappear { stopShortcut() }
            .onChange(of: enabled) { value in stopShortcut(); if !value { capture.cancel() } }
    }
    private func stopShortcut() {
        if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        shortcutMonitor = nil; selectedShortcut = nil; ShelfShortcut.recording = false; ShelfScreenshotHotKeys.shared.suspend(false)
    }
    private func recordShortcut(_ shortcut: ShelfShortcut) {
        stopShortcut(); selectedShortcut = shortcut; ShelfShortcut.recording = true; ShelfScreenshotHotKeys.shared.suspend(true); shortcutMessage = ""
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stopShortcut(); return nil }
            let flags = event.modifierFlags.intersection(ShelfShortcut.mask)
            guard !flags.intersection([.command,.control,.option]).isEmpty, let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1, key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { shortcutMessage = "Use a modifier and a letter or number."; return nil }
            guard !ShelfShortcut.allCases.contains(where: { $0 != shortcut && $0.enabled && $0.key == key && $0.flags == flags }), !(flags == .command && ["q","w","a","v","c","x"].contains(key)) else { shortcutMessage = "That shortcut is already reserved."; return nil }
            UserDefaults.standard.set(key, forKey: shortcut.prefix + ".key")
            UserDefaults.standard.set(Int(event.keyCode), forKey: shortcut.prefix + ".keyCode")
            UserDefaults.standard.set(Int(flags.rawValue), forKey: shortcut.prefix + ".flags")
            UserDefaults.standard.set(true, forKey: shortcut.prefix + ".enabled")
            stopShortcut(); shortcutRevision += 1; return nil
        }
    }
    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary); VStack(alignment: .leading, spacing: 8, content: content).padding(12).frame(maxWidth: .infinity, alignment: .leading).background(ShelfSettingsPalette.card(scheme), in: RoundedRectangle(cornerRadius: 11)) }
    }
    private func toggle(_ title: String, _ value: Binding<Bool>) -> some View { HStack { Text(title); Spacer(); Toggle(title, isOn: value).labelsHidden().toggleStyle(ShelfNativeSwitchStyle()) } }
    private func chooseFolder() { let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true; if panel.runModal() == .OK, let url = panel.url { folder = url.path } }
}

struct ShelfCaptureStudioTabs: View {
    @AppStorage("capture.settingsTab") private var section = "Screenshots"
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 4) {
                ForEach(["Screenshots", "Screen Recording"], id: \.self) { tab in
                    Button { section = tab } label: {
                        Label(tab, systemImage: tab == "Screenshots" ? "camera" : "video")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(section == tab ? Color.white : Color.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background { if section == tab { Capsule().fill(Color.accentColor) } }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(4).background(Color.primary.opacity(0.05), in: Capsule())
            if section == "Screenshots" { ShelfScreenshotSettings() } else { ShelfRecorderSettings() }
        }
    }
}
