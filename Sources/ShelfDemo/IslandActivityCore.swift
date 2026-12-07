import Foundation

// Platform-independent geometry, playback and priority rules. Tested without AppKit.
enum IslandActivity: Equatable { case idle, media, localVideo, timer, recording, battery, volume, bluetooth, network, device, calendar, focus, screenshot, workflow, session, cleaning, processing, faceID, download, vpn }
// A display capture must exclude the same overlay window for its entire lifetime.
struct IslandCapturePolicy {
    private(set) var active = false
    private(set) var excludedWindow: UInt32?
    mutating func begin(excludedWindow: UInt32?) { active = true; self.excludedWindow = excludedWindow }
    mutating func end() { active = false; excludedWindow = nil }
    func allowsOverlay(window: UInt32?) -> Bool {
        !active || (excludedWindow != nil && excludedWindow == window)
    }
}
struct IslandShelfRoute {
    static func choose(reuse: Bool, visible: [UUID], recent: [UUID], clipboard: UUID?, busy: Set<UUID>) -> UUID? {
        guard reuse else { return nil }
        return (visible + recent).first { $0 != clipboard && !busy.contains($0) }
    }
}
// Shared placement and motion rules for all island activities.
enum IslandPresentation: String {
    case automatic = "Automatic", integrated = "Integrated", floating = "Floating"
    func attached(physicalInset: Double) -> Bool { physicalInset > 0 && self != .floating }
    func top(screenTop: Double, visibleTop: Double, physicalInset: Double, gap: Double) -> Double {
        if attached(physicalInset: physicalInset) { return screenTop }
        let distance = gap.isFinite ? min(24, max(4, gap)) : 8
        return min(visibleTop, screenTop - max(0, physicalInset)) - distance
    }
    static func compactWidth(activity: IslandActivity) -> Double {
        activity == .idle ? 112 : (activity == .media || activity == .localVideo ? 150 : 184)
    }
}
enum IslandMotion: String {
    case spring = "Spring", smooth = "Smooth", minimal = "Minimal"
    var duration: Double { self == .spring ? 0.36 : (self == .smooth ? 0.24 : 0) }
    func progress(_ t: Double) -> Double {
        let x = min(1, max(0, t))
        switch self { case .spring: return (1 - (1 + 8*x)*exp(-8*x)) / (1 - 9*exp(-8)); case .smooth: return x*x*(3-2*x); case .minimal: return 1 }
    }
}
// Align window edges to the display backing pixel grid.
enum IslandPlacement {
    static func anchoredFrame(center: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat, screen: CGRect, scale: Double) -> CGRect {
        let w = min(screen.width, max(1, width)), h = min(screen.height, max(1, height))
        let x = min(screen.maxX - w, max(screen.minX, center - w / 2))
        let y = min(screen.maxY - h, max(screen.minY, top - h))
        return pixelAligned(CGRect(x: x, y: y, width: w, height: h), scale: scale)
    }
    static func pixelAligned(_ rect: CGRect, scale: Double) -> CGRect {
        let factor = scale.isFinite && scale > 0 ? scale : 1
        func snap(_ value: CGFloat) -> CGFloat { (value * CGFloat(factor)).rounded() / CGFloat(factor) }
        let x = snap(rect.minX), y = snap(rect.minY)
        return CGRect(x: x, y: y, width: max(1, snap(rect.maxX) - x), height: max(1, snap(rect.maxY) - y))
    }
}
enum IslandCollapsePolicy {
    static func shouldCollapse(now: Date, openedAt: Date, lastInside: Date, manualUntil: Date, delay: Double, simulation: Bool, interacting: Bool) -> Bool {
        guard !simulation, !interacting, now >= manualUntil, now.timeIntervalSince(openedAt) >= 2 else { return false }
        let seconds = delay.isFinite ? min(5, max(1, delay)) : 2
        return now.timeIntervalSince(lastInside) >= seconds
    }
}
// Hover-only presentation hides media chrome, not the underlying playback session.
enum IslandMediaVisibilityPolicy {
    static func applies(enabled: Bool, activity: IslandActivity, simulation: Bool) -> Bool {
        enabled && !simulation && (activity == .media || activity == .localVideo)
    }
    static func hideCompact(enabled: Bool, activity: IslandActivity, expanded: Bool, pointerNear: Bool, simulation: Bool) -> Bool {
        applies(enabled: enabled, activity: activity, simulation: simulation) && !expanded && !pointerNear
    }
}
struct IslandLayout: Equatable {
    static func compactLabel(_ activity: IslandActivity) -> String {
        switch activity { case .calendar: return "Calendar"; case .workflow: return "Done"; case .session: return "Active"; case .screenshot: return "Saved"; default: return "" }
    }
    static func compactWings(_ activity: IslandActivity) -> Double {
        switch activity { case .idle: return 0; case .faceID, .recording, .timer, .cleaning, .processing: return 110; case .volume: return 136; case .calendar, .workflow, .session, .screenshot, .network, .device, .bluetooth, .download, .vpn: return 136; default: return 86 }
    }
    // Keep the physical camera area empty, with safe space for the curved outside edge.
    static func wingContentWidth(total: Double, notch: Double) -> Double {
        max(0, (total - notch) / 2 - 8)
    }
    static func volumeFraction(_ value: Double?) -> Double {
        guard let value, value.isFinite else { return 0 }
        return min(1, max(0, value))
    }
    let width: Double
    let height: Double
    let inset: Double
    static func activity(recording: Bool, timer: Bool, battery: Bool, media: Bool, video: Bool, volume: Bool = false, temporary: IslandActivity? = nil, preferTimer: Bool = false, cleaning: Bool = false, processing: Bool = false, downloading: Bool = false, vpn: Bool = false) -> IslandActivity {
        if recording { return .recording }
        if cleaning { return .cleaning }
        if battery { return .battery }
        if volume { return .volume }
        if preferTimer && timer { return .timer }
        if let temporary { return temporary }
        if timer { return .timer }
        if processing { return .processing }
        if downloading { return .download }
        if video { return .localVideo }
        return media ? .media : (vpn ? .vpn : .idle)
    }
    static func make(notch: Double, inset: Double, screenWidth: Double, screenHeight: Double, expanded: Bool, activity: IslandActivity, volumeControls: Bool = false, detailedBattery: Bool = false, widthOffset: Double = 0, heightOffset: Double = 0, floating: Bool = false, faceScanning: Bool = false) -> Self {
        let attached = inset > 0
        let width: Double
        let body: Double
        if expanded {
            switch activity {
            case .idle: width = 260; body = 48
            case .faceID: width = 300; body = faceScanning ? 270 : 150
            case .recording: width = 286; body = 54
            case .timer: width = 270; body = 58
            case .battery: width = 260; body = detailedBattery ? 72 : 48
            case .media: width = 300; body = volumeControls ? 116 : 94
            case .volume: width = 252; body = 42
            case .bluetooth, .network, .device, .calendar, .focus, .workflow, .session: width = max(260, attached ? notch + compactWings(activity) : 0); body = 42
            case .screenshot: width = max(260, attached ? notch + compactWings(activity) : 0); body = 112
            case .cleaning, .processing: width = 260; body = 48
            case .download: width = 300; body = 64
            case .vpn: width = 260; body = 48
            case .localVideo: width = 300; body = volumeControls ? 242 : 220
            }
        } else {
            width = floating ? IslandPresentation.compactWidth(activity: activity) : (notch + compactWings(activity))
            body = attached ? 0 : 28
        }
        let active = expanded || activity != .idle
        let dw = active ? min(40, max(!expanded && activity == .volume ? 0 : -20, widthOffset)) : 0
        let dh = expanded ? min(16, max(0, heightOffset)) : 0
        return Self(width: min(max(1, screenWidth), max(notch, width + dw)), height: min(max(1, screenHeight), max(1, inset + body + dh + (floating && expanded ? 14 : 0))), inset: inset)
    }
    // Critically bounded damped response; no visible overshoot beyond display bounds.
    static func spring(_ t: Double) -> Double {
        let x = max(0, min(1, t))
        if x == 1 { return 1 }
        return min(1, max(0, 1 - exp(-8*x) * (cos(9*x) + 8.0/9.0*sin(9*x))))
    }
}
struct IslandMediaSnapshot: Equatable, Sendable {
    let title: String, artist: String, source: String
    let fallbackSource: String
    let processIdentifier: Int?
    let duration: Double, position: Double, rate: Double
    let updated: Date
    let artwork: Data?
    var playing: Bool { rate > 0 }
    func elapsed(at date: Date) -> Double {
        let value = max(0, position + max(0, date.timeIntervalSince(updated)) * rate)
        return duration > 0 ? min(duration, value) : value
    }
    static func decode(_ line: Data, now: Date = Date()) -> IslandMediaEvent {
        guard let message = try? JSONDecoder().decode(Message.self, from: line), message.type == nil || message.type == "data" else { return .ignored }
        guard let p = message.payload else { return .snapshot(nil) }
        let title = p.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = p.artist ?? ""
        let duration = finite(p.duration ?? p.durationMicros.map { Double($0)/1e6 } ?? 0)
        let pos = finite(p.elapsedTime ?? p.elapsedTimeMicros.map { Double($0)/1e6 } ?? 0)
        guard !title.isEmpty || !artist.isEmpty || duration > 0 || pos > 0 else { return .snapshot(nil) }
        let timestamp = p.timestampEpochMicros.map { Date(timeIntervalSince1970: Double($0)/1e6) } ?? now
        let date = abs(timestamp.timeIntervalSince(now)) < 86400 ? timestamp : now
        let rate = p.playing == false ? 0 : finite(p.playbackRate ?? (p.playing == true ? 1 : 0))
        let art = p.artworkData.flatMap { $0.utf8.count <= 6_000_000 ? Data(base64Encoded: $0, options: .ignoreUnknownCharacters) : nil }
        return .snapshot(Self(title: title.isEmpty ? "Now Playing" : String(title.prefix(300)), artist: String(artist.prefix(200)), source: [p.parentApplicationBundleIdentifier, p.bundleIdentifier].compactMap { $0 }.first { !$0.isEmpty } ?? "", fallbackSource: p.bundleIdentifier ?? "", processIdentifier: p.processIdentifier, duration: duration, position: pos, rate: min(rate, 16), updated: date, artwork: art))
    }
    private static func finite(_ n: Double) -> Double { n.isFinite ? max(0, n) : 0 }
    private struct Message: Decodable { let type: String?; let payload: Payload? }
    private struct Payload: Decodable {
        let title: String?, artist: String?, bundleIdentifier: String?, parentApplicationBundleIdentifier: String?, artworkData: String?
        let processIdentifier: Int?
        let playing: Bool?, duration: Double?, elapsedTime: Double?, playbackRate: Double?
        let durationMicros: Int64?, elapsedTimeMicros: Int64?, timestampEpochMicros: Int64?
    }
}
enum IslandMediaEvent: Equatable, Sendable { case ignored, snapshot(IslandMediaSnapshot?) }

// Newline-delimited byte framing preserves UTF-8 sequences across pipe chunks.
struct IslandLineBuffer {
    private var bytes = Data()
    private var dropping = false
    mutating func append(_ data: Data) -> [Data] {
        var lines = [Data]()
        for part in data.split(separator: 10, omittingEmptySubsequences: false).enumerated() {
            if part.offset > 0 {
                if !dropping && !bytes.isEmpty { lines.append(bytes) }
                bytes.removeAll(keepingCapacity: true); dropping = false
            }
            if !dropping {
                if bytes.count + part.element.count > 8_000_000 { bytes.removeAll(); dropping = true }
                else { bytes.append(contentsOf: part.element) }
            }
        }
        return lines
    }
}

// Receipt time, rather than a changing adapter timestamp, controls the pause timeout.
struct IslandMediaVisibility {
    private(set) var snapshot: IslandMediaSnapshot?
    private(set) var pausedSince: Date?
    mutating func receive(_ value: IslandMediaSnapshot?, now: Date) {
        if let value, !value.playing {
            let same = snapshot.map { $0.source == value.source && $0.fallbackSource == value.fallbackSource && $0.processIdentifier == value.processIdentifier } ?? false
            if !same || pausedSince == nil { pausedSince = now }
        } else { pausedSince = nil }
        snapshot = value
    }
    func visible(now: Date, sourceAlive: Bool, keepPaused: Bool, delay: Double, filter: String = "Any source") -> Bool {
        guard let snapshot, sourceAlive else { return false }
        let sources = [snapshot.source, snapshot.fallbackSource]
        if filter == "Spotify" && !sources.contains("com.spotify.client") { return false }
        if filter == "Apple Music" && !sources.contains("com.apple.Music") { return false }
        if snapshot.playing || keepPaused { return true }
        guard let pausedSince else { return false }
        return now.timeIntervalSince(pausedSince) < min(30, max(1, delay))
    }
}


// Detect crossings rather than repeatedly announcing a steady battery level.
enum IslandPowerEvent: String { case connected, disconnected, low, full
    var title: String {
        switch self { case .connected: return "Power connected"; case .disconnected: return "On battery"; case .low: return "Low battery"; case .full: return "Battery charged" }
    }
}
struct IslandPowerState {
    private var priorPercent: Int?
    private var priorAC: Bool?
    mutating func update(percent: Int, ac: Bool, low: Int, full: Int) -> [IslandPowerEvent] {
        let p = min(100, max(0, percent)), l = min(50, max(5, low)), f = min(100, max(55, full))
        defer { priorPercent = p; priorAC = ac }
        guard let previous = priorPercent, let wasAC = priorAC else { return [] }
        var events = [IslandPowerEvent]()
        if wasAC != ac { events.append(ac ? .connected : .disconnected) }
        if !ac && p <= l && (previous > l || wasAC) { events.append(.low) }
        if ac && p >= f && (previous < f || !wasAC) { events.append(.full) }
        return events
    }
}

// Match only a uniquely named accessory from the system power report.
// No guessed or combined charge values are displayed.
enum IslandAccessoryBattery {
    static func level(for name: String, report: String, uniqueName: Bool) -> Int? {
        guard uniqueName, !name.isEmpty else { return nil }
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var values: [Int] = []
        for raw in report.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("-"), let percent = line.firstIndex(of: "%") else { continue }
            let head = line[..<percent]
            let digits = head.reversed().prefix(while: { $0.isWhitespace }).count
            let end = head.index(head.endIndex, offsetBy: -digits)
            let numeric = head[..<end].reversed().prefix(while: { $0.isASCII && $0.isNumber })
            guard let value = Int(String(numeric.reversed())), (0...100).contains(value) else { continue }
            let start = head.index(end, offsetBy: -numeric.count)
            var label = head[head.index(after: head.startIndex)..<start].trimmingCharacters(in: .whitespaces)
            if label.hasSuffix(")"), let marker = label.lastIndex(of: "("), label[marker...].hasPrefix("(id=") { label = label[..<marker].trimmingCharacters(in: .whitespaces) }
            if label.lowercased() == target { values.append(value) }
        }
        return values.count == 1 ? values[0] : nil
    }
}

struct IslandProgressSummary: Equatable {
    let count: Int
    let fraction: Double
    init(conversion: [UUID: Double], ocr: [UUID: Double]) {
        let values = Array(conversion.values) + Array(ocr.values)
        count = values.count
        fraction = values.isEmpty ? 0 : values.map { $0.isFinite ? min(1, max(0, $0)) : 0 }.reduce(0, +) / Double(values.count)
    }
}

// Synthetic presentation data only. No system API or persistence in this model.
enum IslandTestScenario: String, CaseIterable, Identifiable {
    case music = "Music playing", video = "Video playing", paused = "Media paused", charging = "Charger connected", unplugged = "Charger disconnected", low = "Low battery", full = "Full battery", bluetooth = "Bluetooth connected", offline = "Network disconnected", online = "Network restored", volume = "Volume change", focusOn = "Focus on", focusOff = "Focus off", recording = "Screen recording", countdown = "Recording countdown", screenshot = "Screenshot saved", timer = "Timer running", timerDone = "Timer finished", calendar = "Upcoming calendar event", device = "External drive connected", processing = "OCR / conversion progress", workflow = "File processing completed", session = "Session active", cleaning = "Keyboard cleaning", download = "Download in progress", vpn = "VPN connected"
    var id: String { rawValue }
    var activity: IslandActivity {
        switch self {
        case .music, .paused: return .media
        case .video: return .localVideo
        case .charging, .unplugged, .low, .full: return .battery
        case .bluetooth: return .bluetooth
        case .offline, .online: return .network
        case .volume: return .volume
        case .focusOn, .focusOff: return .focus
        case .recording, .countdown: return .recording
        case .screenshot: return .screenshot
        case .timer, .timerDone: return .timer
        case .calendar: return .calendar
        case .device: return .device
        case .processing: return .processing
        case .workflow: return .workflow
        case .session: return .session
        case .cleaning: return .cleaning
        case .download: return .download
        case .vpn: return .vpn
        }
    }
    var power: IslandPowerEvent? { switch self { case .charging: return .connected; case .unplugged: return .disconnected; case .low: return .low; case .full: return .full; default: return nil } }
    var detail: String { switch self { case .bluetooth: return "Sample headphones"; case .offline: return "No active network path"; case .online: return "Connection restored"; case .focusOn: return "Notifications silenced"; case .focusOff: return "Focus status changed"; case .calendar: return "10:30 · Sample meeting"; case .device: return "Sample USB drive"; case .workflow: return "Sample file complete"; case .session: return "Welcome back"; default: return "Simulated activity" } }
}
struct IslandTestRun: Equatable {
    let scenario: IslandTestScenario
    let started: Date
    let expires: Date
    var playing: Bool
    var position: Double = 42
    var updated: Date
    var sampleVolume: Double = 0.55
    var favorite = false
    init(_ scenario: IslandTestScenario, now: Date, duration: Double) {
        self.scenario = scenario; started = now; updated = now
        expires = now.addingTimeInterval(min(120, max(1, duration.isFinite ? duration : 5)))
        playing = scenario != .paused
    }
    func active(at now: Date) -> Bool { now < expires }
    func remaining(at now: Date) -> Double { max(0, expires.timeIntervalSince(now)) }
    func media(at now: Date) -> IslandMediaSnapshot {
        IslandMediaSnapshot(title: scenario == .video ? "Sample video" : "Midnight Echo", artist: "TEST · Sample media", source: "", fallbackSource: "", processIdentifier: nil, duration: 200, position: position, rate: playing ? 1 : 0, updated: updated, artwork: nil)
    }
    mutating func toggle(at now: Date) { position = media(at: now).elapsed(at: now); updated = now; playing.toggle() }
    mutating func seek(_ value: Double, at now: Date) { guard value.isFinite else { return }; position = min(200,max(0,value)); updated = now }
}

// Guided image sampling, not a liveness or identity guarantee. Angles are radians.
struct IslandFacePoseSequence {
    private(set) var count = 0
    private var centerYaw = 0.0
    private var firstSign = 0.0
    var progress: Double { Double(count) / 8 }
    var instruction: String {
        switch count {
        case 0...1: return "Look straight at the camera and hold."
        case 2...3: return "Turn slightly to either side and hold."
        case 4...5: return "Turn to the opposite side and hold."
        case 6...7: return "Look straight at the camera again."
        default: return "All angles captured."
        }
    }
    mutating func accept(yaw: Double, pitch: Double? = nil) -> Bool {
        guard yaw.isFinite, abs(yaw) <= 0.95 else { return false }
        if let pitch, (!pitch.isFinite || abs(pitch) > 0.85) { return false }
        let d = yaw - centerYaw, sign = d >= 0 ? 1.0 : -1.0
        switch count {
        case 0: guard abs(yaw) <= 0.42 else { return false }; centerYaw = yaw
        case 1: guard abs(d) <= 0.16 else { return false }; centerYaw = (centerYaw + yaw)/2
        case 2...3: guard abs(d) >= 0.12, firstSign == 0 || firstSign == sign else { return false }; firstSign = sign
        case 4...5: guard abs(d) >= 0.12, firstSign == -sign else { return false }
        case 6...7: guard abs(d) <= 0.12 else { return false }
        default: return false
        }
        count += 1; return true
    }
    // Fallback estimate from nose position relative to the eye midpoint.
    // Only used when Vision yaw is unavailable; not a biometric or liveness check.
    static func landmarkYaw(leftEye: Double, rightEye: Double, nose: Double) -> Double? {
        let span = abs(rightEye - leftEye)
        guard leftEye.isFinite, rightEye.isFinite, nose.isFinite, span >= 0.08 else { return nil }
        return max(-0.9, min(0.9, (nose - (leftEye + rightEye)/2) / span))
    }
}

// Independent bounded transition coordinator. Width settles before height on opening;
// the reverse on closing, preserving the top anchor and avoiding an oversized bounce.
struct IslandFrameTransition {
    let from: CGRect, to: CGRect
    let motion: IslandMotion
    func frame(at t: Double, scale: Double) -> CGRect {
        let x = min(1, max(0, t))
        if x == 1 || motion == .minimal { return IslandPlacement.pixelAligned(to, scale: scale) }
        let opening = to.height >= from.height
        let widthT = motion.progress(opening ? min(1, x / 0.88) : max(0, (x - 0.12) / 0.88))
        let heightT = motion.progress(opening ? max(0, (x - 0.12) / 0.88) : min(1, x / 0.88))
        let p = motion.progress(x)
        let w = from.width + (to.width - from.width) * widthT
        let h = from.height + (to.height - from.height) * heightT
        let cx = from.midX + (to.midX - from.midX) * p
        let top = from.maxY + (to.maxY - from.maxY) * p
        return IslandPlacement.pixelAligned(CGRect(x: cx-w/2, y: top-h, width:w, height:h), scale: scale)
    }
}

struct IslandDownloadEntry: Equatable {
    let name: String
    let bytes: Int64
    static func isPartial(_ name: String) -> Bool {
        let lower = name.lowercased()
        return [".crdownload", ".part", ".download"].contains { lower.hasSuffix($0) }
    }
}

// scutil's configured network-connection listing; no address or credential is stored.
enum IslandVPNListing {
    static func connected(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.trimmingCharacters(in: .whitespaces)
            return fields.hasPrefix("* (Connected)") || fields.hasPrefix("(Connected)")
        }
    }
}


enum IslandHeaderGesture {
    enum Action: Equatable { case expand, collapse }
    static func action(dx: Double, dy: Double) -> Action? {
        guard dx.isFinite, dy.isFinite, abs(dy) >= 22, abs(dy) > abs(dx)*1.3 else { return nil }
        return dy > 0 ? .expand : .collapse
    }
}
enum IslandFullscreenPolicy {
    static func matches(window: CGRect, screen: CGRect) -> Bool {
        guard screen.width > 0, screen.height > 0, window.width > 0, window.height > 0 else { return false }
        let tolerance: CGFloat = 3
        return abs(window.minX-screen.minX) <= tolerance && abs(window.minY-screen.minY) <= tolerance && abs(window.maxX-screen.maxX) <= tolerance && abs(window.maxY-screen.maxY) <= tolerance
    }
}


// Only a matching connected Bluetooth address and explicit whole-device battery
// value are accepted. Do not infer an overall percentage from the case or earbuds.
enum IslandBluetoothProfiler {
    private static func addressKey(_ text: String) -> String {
        text.lowercased().filter { "0123456789abcdef".contains($0) }
    }
    static func level(address: String, data: Data) -> Int? {
        let target = addressKey(address)
        guard target.count == 12, data.count <= 2_000_000,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let services = root["SPBluetoothDataType"] as? [[String: Any]] else { return nil }
        var candidates: [Int] = []
        for service in services {
            guard let devices = service["device_connected"] as? [[String: Any]] else { continue }
            for device in devices {
                for (_, raw) in device {
                    guard let info = raw as? [String: Any],
                          let address = (info["device_address"] ?? info["device_mac_address"]) as? String,
                          addressKey(address) == target else { continue }
                    for key in ["device_batteryLevelCombined", "device_batteryLevelMain", "device_batteryLevel"] {
                        guard let raw = info[key] else { continue }
                        let str = (raw as? String ?? (raw as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let number = str.hasSuffix("%") ? String(str.dropLast()).trimmingCharacters(in: .whitespaces) : str
                        if let value = Int(number), (0...100).contains(value) { candidates.append(value); break }
                    }
                }
            }
        }
        return candidates.count == 1 ? candidates[0] : nil
    }
}
