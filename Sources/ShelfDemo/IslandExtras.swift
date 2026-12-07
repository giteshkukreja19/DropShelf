import AppKit
import SwiftUI
import EventKit
import AVFoundation
import ApplicationServices
import CoreBluetooth
import CoreAudio
import Speech
import Intents
import LocalAuthentication
import ImageIO

// Public, user-authorized services. No account password handling or private preference reads.
@MainActor final class IslandCalendar: ObservableObject {
    static let shared = IslandCalendar()
    private let store = EKEventStore()
    @Published private(set) var status = "Not checked"
    @Published private(set) var nextTitle = ""
    @Published private(set) var nextDate: Date?
    private var lastEventID: String?
    var allowed: Bool {
        let s = EKEventStore.authorizationStatus(for: .event)
        if #available(macOS 14.0, *) { return s == .fullAccess || s == .authorized }
        return s == .authorized
    }
    func refreshStatus() {
        let s = EKEventStore.authorizationStatus(for: .event)
        if allowed { status = "Granted" }
        else if s == .notDetermined { status = "Not requested" }
        else if s == .denied { status = "Denied" }
        else if s == .restricted { status = "Restricted" }
        else { status = "Full access needed" }
        if !allowed { clear() }
    }
    func refresh() {
        refreshStatus()
        guard allowed, UserDefaults.standard.bool(forKey: "shelf.notchIsland.calendarEnabled") else { clear(); return }
        let now = Date(), end = now.addingTimeInterval(86400)
        let events = store.events(matching: store.predicateForEvents(withStart: now, end: end, calendars: nil))
        let next = events.filter { !$0.isAllDay && $0.startDate >= now && $0.status != .canceled }.min { $0.startDate < $1.startDate }
        nextTitle = next?.title ?? "No upcoming timed events"; nextDate = next?.startDate
    }
    func request() {
        if allowed { refresh(); return }
        let state = EKEventStore.authorizationStatus(for: .event)
        guard state != .restricted else { refreshStatus(); return }
        guard state == .notDetermined else { IslandPermissions.open("Privacy_Calendars"); refreshStatus(); return }
        if #available(macOS 14.0, *) {
            store.requestFullAccessToEvents { [weak self] _, _ in Task { @MainActor in self?.refresh() } }
        } else {
            store.requestAccess(to: .event) { [weak self] _, _ in Task { @MainActor in self?.refresh() } }
        }
    }
    func upcomingAlert(now: Date, lead: Double) -> (String, String)? {
        refresh()
        guard allowed, let date = nextDate, date.timeIntervalSince(now) >= 0, date.timeIntervalSince(now) <= lead * 60 else { return nil }
        let id = "\(nextTitle)|\(date.timeIntervalSince1970)"
        guard id != lastEventID else { return nil }; lastEventID = id
        return ("Upcoming event", nextTitle)
    }
    func clear() { nextTitle = ""; nextDate = nil; lastEventID = nil }
}

@MainActor enum IslandFocusAccess {
    private static var cachedStatus: (value: String, time: TimeInterval)?
    static func invalidateStatus() { cachedStatus = nil }
    static var status: String {
        let now = ProcessInfo.processInfo.systemUptime
        if let cachedStatus, now - cachedStatus.time < 5 { return cachedStatus.value }
        let value = readStatus()
        cachedStatus = (value, now)
        return value
    }
    private static func readStatus() -> String {
        switch INFocusStatusCenter.default.authorizationStatus {
        case .authorized: return INFocusStatusCenter.default.focusStatus.isFocused == nil ? "Authorized; status not shared" : "Granted"
        case .notDetermined: return "Not requested"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        @unknown default: return "Unavailable"
        }
    }
    static var focused: Bool? {
        guard INFocusStatusCenter.default.authorizationStatus == .authorized else { return nil }
        return INFocusStatusCenter.default.focusStatus.isFocused
    }
    static func request(_ completion: @escaping @MainActor () -> Void) {
        invalidateStatus()
        switch INFocusStatusCenter.default.authorizationStatus {
        case .notDetermined:
            INFocusStatusCenter.default.requestAuthorization { _ in Task { @MainActor in invalidateStatus(); completion() } }
        case .denied: IslandPermissions.open("Privacy_Focus"); completion()
        case .authorized:
            if focused == nil { IslandPermissions.open("Privacy_Focus") }
            completion()
        case .restricted: completion()
        @unknown default: completion()
        }
    }
}

@MainActor enum IslandSounds {
    static let names = ["System alert", "Glass", "Ping", "Pop", "Hero", "Submarine"]
    static func play(_ name: String) {
        guard names.contains(name), name != "System alert", let sound = NSSound(named: NSSound.Name(name)) else { NSSound.beep(); return }
        sound.play()
    }
}

@MainActor enum IslandPermissions {
    static func open(_ suffix: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + suffix), NSWorkspace.shared.open(url) { return }
        if let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.security") { NSWorkspace.shared.open(fallback) }
    }
    static func actionTitle(_ status: String) -> String {
        switch status {
        case "Not requested": return "Request Access"
        case "Restricted", "Unavailable": return "Unavailable"
        default: return "Open System Settings"
        }
    }
    static func captureStatus(_ type: AVMediaType) -> String {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return "Granted"
        case .notDetermined: return "Not requested"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        @unknown default: return "Unavailable"
        }
    }
    static var speechStatus: String {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return "Granted"
        case .notDetermined: return "Not requested"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        @unknown default: return "Unavailable"
        }
    }
    static var bluetoothStatus: String {
        switch CBManager.authorization {
        case .allowedAlways: return "Granted"
        case .notDetermined: return "Not requested"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        @unknown default: return "Unavailable"
        }
    }
}

@MainActor struct IslandPermissionsView: View {
    @State private var revision = UUID()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("System access").fontWeight(.semibold); Spacer(); Button("Check Permissions") { refresh() } }
            VStack(spacing: 9) {
                Self.row("Accessibility", "hand.raised.fill", AXIsProcessTrusted() ? "Granted" : "Needs access", "Open Settings") { IslandPermissions.open("Privacy_Accessibility") }
                Divider()
                Self.row("Screen recording", "record.circle", CGPreflightScreenCaptureAccess() ? "Granted" : "Needs access", "Open Settings") { IslandPermissions.open("Privacy_ScreenCapture") }
                Divider()
                Self.row("Camera", "camera.fill", IslandPermissions.captureStatus(.video), IslandPermissions.actionTitle(IslandPermissions.captureStatus(.video))) { requestCapture(.video, "Privacy_Camera") }
                Divider()
                Self.row("Microphone", "mic.fill", IslandPermissions.captureStatus(.audio), IslandPermissions.actionTitle(IslandPermissions.captureStatus(.audio))) { requestCapture(.audio, "Privacy_Microphone") }
                Divider()
                Self.row("Speech recognition", "waveform", IslandPermissions.speechStatus, IslandPermissions.actionTitle(IslandPermissions.speechStatus)) {
                    if SFSpeechRecognizer.authorizationStatus() == .notDetermined { SFSpeechRecognizer.requestAuthorization { _ in Task { @MainActor in refresh() } } }
                    else { IslandPermissions.open("Privacy_SpeechRecognition") }
                }
                if ShelfReleasePolicy.dynamicIsland {
                    IslandPermissionDetails(refresh: refresh)
                }
                Divider()
                Self.row("Automation", "gearshape.2", "Per application — check macOS settings", "Open Settings") { IslandPermissions.open("Privacy_Automation") }
            }.padding(12).background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10)).id(revision)
            Text(ShelfReleasePolicy.dynamicIsland ? "No Full Disk Access is required by these controls. Media adapter status is not a macOS permission grant. Access is requested only when you choose to request it." : "No Full Disk Access is required by these controls. Access is requested only when you choose to request it.").font(.caption).foregroundStyle(.secondary)
        }.onAppear { refresh() }.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }
    private func refresh() {
        if ShelfReleasePolicy.dynamicIsland {
            IslandFocusAccess.invalidateStatus()
            IslandCalendar.shared.refreshStatus()
        }
        revision = UUID()
    }
    private func requestCapture(_ type: AVMediaType, _ pane: String) {
        if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
            AVCaptureDevice.requestAccess(for: type) { _ in Task { @MainActor in refresh() } }
        } else { IslandPermissions.open(pane) }
    }
    fileprivate static func row(_ title: String, _ icon: String, _ status: String, _ button: String, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) { Text(title); Text(status).font(.caption).foregroundStyle(status == "Granted" ? Color.accentColor : Color.secondary).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 6)
            if status == "Granted" {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor).accessibilityLabel("Granted")
            } else if status == "Restricted" || status == "Unavailable" {
                Text("Restricted by system").font(.caption).foregroundStyle(.secondary)
            } else {
                Button(button, action: action).controlSize(.small)
            }
        }
    }
}

@MainActor private struct IslandPermissionDetails: View {
    @ObservedObject private var calendar = IslandCalendar.shared
    @ObservedObject private var island = NotchIsland.shared
    let refresh: () -> Void
    var body: some View {
        Group {
                Divider()
                IslandPermissionsView.row("Bluetooth (CoreBluetooth)", "antenna.radiowaves.left.and.right", IslandPermissions.bluetoothStatus, "Open Settings") { IslandPermissions.open("Privacy_Bluetooth") }
                Divider()
                IslandPermissionsView.row("Calendar", "calendar", calendar.status, IslandPermissions.actionTitle(calendar.status)) {
                    if EKEventStore.authorizationStatus(for: .event) == .notDetermined { calendar.request() }
                    else { IslandPermissions.open("Privacy_Calendars") }
                }
                Divider()
                IslandPermissionsView.row("Focus status", "moon.fill", IslandFocusAccess.status, IslandPermissions.actionTitle(IslandFocusAccess.status)) {
                    if INFocusStatusCenter.default.authorizationStatus == .notDetermined { IslandFocusAccess.request { refresh() } }
                    else { IslandPermissions.open("Privacy_Focus") }
                }
                Divider()
                IslandPermissionsView.row("System media adapter", "play.circle", island.mediaStatus.isEmpty ? "Not running" : island.mediaStatus, "Retry") { island.retryMedia() }
        }
    }
}

// Real CoreAudio output selector; only show devices that advertise output streams.
@MainActor enum IslandOutputs {
    struct Device: Identifiable { let id: AudioDeviceID; let name: String }
    private static var defaultAddress: AudioObjectPropertyAddress { .init(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
    static func current() -> AudioDeviceID? {
        var a = defaultAddress, d: AudioDeviceID = 0, size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &d) == noErr && d != 0 ? d : nil
    }
    static func list() -> [Device] {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioDeviceID>.size), size <= 65536 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        let result = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, $0.baseAddress!) }
        guard result == noErr else { return [] }
        return ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size).compactMap { id in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain), bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr, bytes > 0 else { return nil }
            var nameAddress = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var name: CFString = "Audio device" as CFString, n = UInt32(MemoryLayout<CFString>.size)
            guard AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &n, &name) == noErr else { return nil }
            return Device(id: id, name: name as String)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    static func select(_ id: AudioDeviceID) -> Bool {
        guard list().contains(where: { $0.id == id }) else { return false }
        var a = defaultAddress, d = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &d) == noErr
    }
}

// Only watches the folder explicitly selected by the user. Spotlight metadata is best effort.
@MainActor final class IslandScreenshotMonitor {
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var folder: String?
    private var seen = Set<String>()
    private var since = Date()
    var onCapture: ((URL) -> Void)?
    func update(folder path: String?) {
        guard path != folder else { return }; stop()
        guard let path, !path.isEmpty else { return }
        let q = NSMetadataQuery(); q.searchScopes = [path]; since = Date()
        q.predicate = NSPredicate(format: "kMDItemIsScreenCapture == 1 AND kMDItemFSCreationDate >= %@", since as NSDate)
        q.notificationBatchingInterval = 1
        q.sortDescriptors = [NSSortDescriptor(key: "kMDItemFSCreationDate", ascending: false)]
        query = q; folder = path
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, Notification.Name.NSMetadataQueryDidUpdate] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: q, queue: .main) { [weak self] _ in Task { @MainActor in self?.read() } })
        }
        if !q.start() { stop() }
    }
    private func read() {
        guard let q = query, let folder else { return }; q.disableUpdates(); defer { q.enableUpdates() }
        for result in q.results.prefix(200) {
            guard let item = result as? NSMetadataItem, let path = item.value(forAttribute: "kMDItemPath") as? String,
                  let created = item.value(forAttribute: "kMDItemFSCreationDate") as? Date, created >= since else { continue }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.deletingLastPathComponent().path == URL(fileURLWithPath: folder).standardizedFileURL.path,
                  !seen.contains(path), FileManager.default.fileExists(atPath: path) else { continue }
            // Bound the session cache without replaying the old query results.
            guard seen.count < 2000 else { continue }; seen.insert(path); onCapture?(url)
        }
    }
    func stop() {
        query?.stop(); query = nil; folder = nil; seen.removeAll(); observers.forEach { NotificationCenter.default.removeObserver($0) }; observers.removeAll()
    }
}

@MainActor struct IslandCalendarSettingsView: View {
    @ObservedObject private var calendar = IslandCalendar.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Calendar access"); Spacer(); Text(calendar.status).foregroundStyle(.secondary)
                if calendar.allowed { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green) }
                else if calendar.status != "Restricted" && calendar.status != "Unavailable" {
                    Button(IslandPermissions.actionTitle(calendar.status)) { calendar.request() }
                }
            }
            if calendar.status == "Denied" || calendar.status == "Full access needed" {
                Text("Allow DropShelf under System Settings → Privacy & Security → Calendars. Full access is required to read upcoming events.").font(.caption).foregroundStyle(.secondary)
            }
            if calendar.allowed { HStack { Text(calendar.nextTitle).lineLimit(1); Spacer(); Button("Show in notch") { NotchIsland.shared.showCalendar() } } }
        }.onAppear { calendar.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in calendar.refresh() }
    }
}

// pmset exposes battery data for some accessories. This is a read-only, bounded
// best-effort query after a new connection, never a permanent polling process.
enum IslandAccessoryPowerReport {
    static func read() -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["-g", "accps"]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let end = ProcessInfo.processInfo.systemUptime + 2
        while p.isRunning && ProcessInfo.processInfo.systemUptime < end { Thread.sleep(forTimeInterval: 0.05) }
        guard !p.isRunning else { p.terminate(); return "" }
        guard p.terminationStatus == 0 else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard data.count < 65536 else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}


// Opt-in download folder monitor. Only known partial suffixes are tracked.
// Runs off the UI thread; no browser databases, subprocesses or private APIs.
@MainActor final class IslandDownloadMonitor {
    private var folder: String?
    private var generation = UUID()
    private var busy = false
    private let queue = DispatchQueue(label: "DropShelf.download-monitor", qos: .utility)
    private var next = Date.distantPast
    func stop() { folder = nil; generation = UUID(); busy = false; next = .distantPast }
    func poll(folder path: String?, now: Date, report: @escaping ([IslandDownloadEntry]) -> Void) {
        guard let path, !path.isEmpty else { if folder != nil { stop(); report([]) }; return }
        if folder != path { stop(); folder = path; report([]) }
        guard !busy, now >= next else { return }
        next = now.addingTimeInterval(2); busy = true; let token = generation
        queue.async { [weak self] in
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
            let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            var entries: [IslandDownloadEntry] = []
            for file in children.prefix(5000) where IslandDownloadEntry.isPartial(file.lastPathComponent) {
                guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true,
                      let changed = values.contentModificationDate, now.timeIntervalSince(changed) < 120 else { continue }
                entries.append(IslandDownloadEntry(name: file.lastPathComponent, bytes: Int64(max(0, values.fileSize ?? 0))))
            }
            let result = entries.sorted { $0.name < $1.name }
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.busy = false
                self.next = Date().addingTimeInterval(ShelfCorePolicy.downloadRefreshInterval(hasPartialFiles: !result.isEmpty, constrained: ShelfCorePolicy.energyConstrained))
                report(result)
            }
        }
    }
}


// Read configured macOS VPN connections only, off the main thread.
// Third-party tunnels that do not register a service may be absent.
enum IslandVPNProbe {
    static func connected() -> Bool? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        process.arguments = ["--nc", "list"]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
        guard !process.isRunning else { process.terminate(); return nil }
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard data.count < 65536, let listing = String(data: data, encoding: .utf8) else { return nil }
        return IslandVPNListing.connected(listing)
    }
}


extension IslandAccessoryPowerReport {
    static func profilerLevel(address: String) -> Int? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dropshelf-battery-" + UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) } catch { return nil }
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("bluetooth.json")
        guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]), let handle = try? FileHandle(forWritingTo: output) else { return nil }
        defer { try? handle.close() }
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPBluetoothDataType", "-json"]; process.standardOutput = handle; process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
        guard !process.isRunning else { process.terminate(); return nil }
        guard process.terminationStatus == 0, let size = try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2_000_000, let data = try? Data(contentsOf: output) else { return nil }
        return IslandBluetoothProfiler.level(address: address, data: data)
    }
}
