import AppKit
import SwiftUI
import AVFoundation
import AVKit
import UniformTypeIdentifiers
import IOKit.ps
import CoreAudio
import ImageIO
import Network
import IOBluetooth
import Darwin
import QuartzCore

@MainActor private final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class NotchIsland: ObservableObject {
    static let shared = NotchIsland()
    static let enabledKey = "shelf.notchIsland.enabled"
    @Published private(set) var expanded = false
    @Published private(set) var fileDragHighlight = false
    private var fileDropActive = false
    @Published private(set) var mediaURL: URL?
    // Local playback is optional. Do not allocate AVFoundation playback
    // resources simply because shelf progress or drag detection uses the island.
    private var localPlayer: AVPlayer?
    var player: AVPlayer {
        if let localPlayer { return localPlayer }
        let created = AVPlayer()
        localPlayer = created
        return created
    }
    @Published private(set) var media: IslandMediaSnapshot?
    @Published private(set) var artwork: NSImage?
    @Published private(set) var artworkTint: Color = .white
    @Published private(set) var mediaStatus = ""
    @Published private(set) var notchInset: CGFloat = 0
    @Published private(set) var notchWidth: CGFloat = 150
    @Published private(set) var targetContentWidth: CGFloat = 150
    @Published private(set) var timerEnd: Date?
    @Published private(set) var timerFinished = false
    @Published private(set) var timerPausedRemaining: TimeInterval?
    func remainingTimer(at date: Date) -> TimeInterval? { timerPausedRemaining ?? timerEnd.map { max(0,$0.timeIntervalSince(date)) } }
    func toggleTimerPause() {
        if let paused = timerPausedRemaining { timerPausedRemaining = nil; timerEnd = Date().addingTimeInterval(paused) }
        else if let end = timerEnd { let remaining = end.timeIntervalSinceNow; if remaining > 0 { timerPausedRemaining = remaining; timerEnd = nil } }
        reconcileActivity()
    }
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var charging = false
    @Published private(set) var batteryAlert = false
    @Published private(set) var volume: Double?
    @Published private(set) var volumeControls = false
    @Published private(set) var alertTitle = ""
    @Published private(set) var alertDetail = ""
    @Published private(set) var appearanceRevision = 0
    private var temporary: IslandActivity?
    private let downloads = IslandDownloadMonitor()
    @Published private(set) var vpnConnected = false
    private var vpnToken = UUID()
    private var vpnPending = false
    private var nextVPNCheck = Date.distantPast
    @Published private(set) var downloadEntries: [IslandDownloadEntry] = []
    var downloadText: String { if simulation?.scenario == .download { return "Sample.zip · 24 MB" }; guard let first = downloadEntries.first else { return "Downloads" }; return first.name }
    var downloadBytes: String { if simulation?.scenario == .download { return "24 MB" }; let bytes = downloadEntries.reduce(Int64(0)) { $0 + $1.bytes }; return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    @Published private(set) var accessoryBattery: Int?
    @Published private(set) var cleaningRemaining = 0
    @Published private(set) var progressSummary = IslandProgressSummary(conversion: [:], ocr: [:])
    private var accessoryRequest = UUID()
    #if DROPSHELF_ACTIVITY_TESTING
    @Published private(set) var simulation: IslandTestRun?
    private var expandedBeforeSimulation = false
    func beginSimulation(_ scenario: IslandTestScenario, hold: Bool, open: Bool) {
        guard enabled, sessionActive, !facePresentation, !recordingActive, KeyboardCleaningController.shared.remaining == 0 else { NSSound.beep(); return }
        start()
        guard panel != nil else { return }
        let duration: Double
        if hold { duration = 30 }
        else if let power = scenario.power { duration = powerDuration(power) }
        else if scenario == .paused { duration = flag("keepPaused", default: false) ? 30 : number("pauseDelay", fallback: 5, range: 1...30) }
        else if scenario.activity == .volume { duration = number("volumeDuration", fallback: 4, range: 1...10) }
        else if [.media, .localVideo, .recording, .timer, .cleaning, .processing].contains(scenario.activity) { duration = 30 }
        else if scenario == .screenshot && !flag("screenshotAutoDismiss") { duration = 30 }
        else { duration = number(scenario == .focusOff ? "focusOffDuration" : durationKey(scenario.activity), fallback: 4, range: 1...10) }
        if simulation == nil { expandedBeforeSimulation = expanded }
        simulation = IslandTestRun(scenario, now: Date(), duration: open ? max(5, duration) : duration)
        volumeControls = false
        setExpanded(open); if open { openedAt = Date(); lastInside = openedAt }; reconcileActivity(); layout(animated: true)
    }
    func endSimulation() {
        guard simulation != nil else { return }; simulation = nil; volumeControls = false
        setExpanded(expandedBeforeSimulation); reconcileActivity(); layout(animated: true)
    }
    func testMediaCommand(_ command: String) -> Bool {
        guard var run = simulation else { return false }
        let now = Date()
        switch command { case "toggle": run.toggle(at: now); case "previous": run.seek(run.media(at: now).elapsed(at: now)-10, at: now); case "next": run.seek(run.media(at: now).elapsed(at: now)+10, at: now); default: break }
        simulation = run; return true
    }
    #else
    var simulation: IslandTestRun? { nil }
    #endif
    var displayPowerEvent: IslandPowerEvent { simulation?.scenario.power ?? powerEvent }
    var displayMedia: IslandMediaSnapshot? { simulation.map { $0.media(at: Date()) } ?? media }
    var displayMediaURL: URL? { simulation == nil ? mediaURL : nil }
    var displayBattery: Int? { guard let power = simulation?.scenario.power else { return batteryPercent }; switch power { case .low: return Int(number("lowBatteryThreshold", fallback: 20, range: 5...50)); case .full: return Int(number("fullBatteryThreshold", fallback: 100, range: 55...100)); default: return 62 } }
    var displayVolume: Double? { simulation?.sampleVolume ?? volume }
    var volumeStyle: String { UserDefaults.standard.string(forKey: "shelf.notchIsland.volumeStyle") ?? "Bar" }
    var volumeTint: Color {
        switch UserDefaults.standard.string(forKey: "shelf.notchIsland.volumeColor") ?? "Green" {
        case "White": return .white
        case "Artwork": return artworkTint
        default: return Color(red: 0.52, green: 0.88, blue: 0.32)
        }
    }
    var displayAccessory: Int? { simulation?.scenario == .bluetooth ? 78 : accessoryBattery }
    var displayAlertTitle: String { simulation?.scenario.rawValue ?? alertTitle }
    var displayAlertDetail: String { simulation?.scenario.detail ?? alertDetail }
    var displayProgress: Double { simulation.map { min(0.98, 0.25 + max(0, Date().timeIntervalSince($0.started))/40) } ?? progressSummary.fraction }
    var displayCleaning: Int { simulation.map { Int(ceil($0.remaining(at: Date()))) } ?? cleaningRemaining }
    private var facePresentation: Bool { ShelfFaceAssist.shared.presenting && ShelfFaceAssist.shared.usesIsland }
    var displayExpanded: Bool {
        if activity == .faceID { return ShelfFaceAssist.shared.busy || !UserDefaults.standard.bool(forKey: "shelf.faceID.compactResult") }
        return expanded || (activity == .battery && detailedBattery)
    }
    func refreshFacePresentation() {
        guard enabled else { return }
        #if DROPSHELF_ACTIVITY_TESTING
        if facePresentation { endSimulation() }
        #endif
        start(); objectWillChange.send(); reconcileActivity(); layout(animated: true)
    }
    func updateProgress(conversion: [UUID: Double], ocr: [UUID: Double]) {
        let next = IslandProgressSummary(conversion: conversion, ocr: ocr)
        if progressSummary != next { progressSummary = next; if enabled { reconcileActivity() } }
    }
    private var focusState: Bool?
    private var lastFocusCheck = Date.distantPast
    private var nextBackgroundRefresh = Date.distantPast
    private var lastCalendarCheck = Date.distantPast
    private var lastScreenshotCheck = Date.distantPast
    private var sessionActive = true
    private let screenshotMonitor = IslandScreenshotMonitor()
    @Published private(set) var screenshotURL: URL?
    @Published private(set) var screenshotPreview: NSImage?
    @Published private(set) var favoriteKeys = Set<String>()
    @Published private(set) var outputs: [IslandOutputs.Device] = []
    var detailedBattery: Bool { flag(displayPowerEvent == .low ? "lowBatteryDetailed" : (displayPowerEvent == .full ? "fullBatteryDetailed" : "chargingDetailed"), default: false) }
    var favoriteKey: String? { mediaURL == nil ? media.map { "\($0.source)|\($0.artist)|\($0.title)" } : mediaURL?.absoluteString }
    var isFavorite: Bool { simulation?.favorite ?? (favoriteKey.map { favoriteKeys.contains($0) } ?? false) }
    func toggleFavorite() {
        #if DROPSHELF_ACTIVITY_TESTING
        if var run = simulation { run.favorite.toggle(); simulation = run; return }
        #endif
        guard let key = favoriteKey, !key.isEmpty else { return }
        if favoriteKeys.contains(key) { favoriteKeys.remove(key) } else if favoriteKeys.count < 2000 { favoriteKeys.insert(key) }
        UserDefaults.standard.set(Array(favoriteKeys).sorted(), forKey: "shelf.notchIsland.favorites")
    }
    func refreshOutputs() { outputs = IslandOutputs.list() }
    func selectOutput(_ id: AudioDeviceID) { guard simulation == nil else { return }; if IslandOutputs.select(id) { volume = IslandAudioVolume.read(); previousVolume = volume; previousVolumeDevice = IslandAudioVolume.device(); if volume == nil { volumeControls = false; layout(animated: true) } } else { NSSound.beep() } }
    func showCalendar() {
        guard enabled, flag("calendarEnabled", default: false) else { return }
        IslandCalendar.shared.refresh()
        guard IslandCalendar.shared.allowed else { IslandCalendar.shared.request(); return }
        let cal = IslandCalendar.shared
        let detail = cal.nextDate.map { "\(DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short)) · \(cal.nextTitle)" } ?? cal.nextTitle
        presentAlert(.calendar, title: "Calendar", detail: detail); show(expanded: true)
    }
    func notifyWorkflow(_ title: String, detail: String = "") {
        guard enabled, flag("workflowAlerts", default: false) else { return }
        presentAlert(.workflow, title: title, detail: detail)
    }
    private func alertScreenshot(_ url: URL) {
        guard enabled, sessionActive, flag("screenshotAlerts", default: false) else { return }
        screenshotURL = url
        screenshotPreview = nil
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 200, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) {
            screenshotPreview = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        presentAlert(.screenshot, title: "Screenshot saved", detail: "Click to preview")
    }
    func openScreenshot() { guard let url = screenshotURL, FileManager.default.fileExists(atPath: url.path) else { return }; NSWorkspace.shared.open(url); clearTemporary() }
    func collectScreenshot() { guard let url = screenshotURL, FileManager.default.fileExists(atPath: url.path) else { return }; _ = (NSApp.delegate as? AppDelegate)?.createIslandShelf([url], reuse: true); clearTemporary() }
    private func clearTemporary() { temporary = nil; screenshotURL = nil; screenshotPreview = nil; accessoryRequest = UUID(); accessoryBattery = nil; reconcileActivity() }
    func clearAlert() { clearTemporary() }
    private func resetVPN() { vpnToken = UUID(); vpnPending = false; nextVPNCheck = .distantPast; vpnConnected = false }
    private func refreshVPN(now: Date) {
        guard flag("vpnActivity", default: false) else { if vpnPending || vpnConnected { resetVPN() }; return }
        guard !vpnPending, now >= nextVPNCheck else { return }
        nextVPNCheck = now.addingTimeInterval(10); vpnPending = true; let token = vpnToken
        Task { [weak self] in
            let connected = await Task.detached(priority: .utility) { IslandVPNProbe.connected() }.value
            guard let self, self.vpnToken == token else { return }; self.vpnPending = false
            if self.vpnConnected != (connected ?? false) { self.vpnConnected = connected ?? false; self.reconcileActivity() }
        }
    }
    private func refreshExtras(now: Date) {
        refreshVPN(now: now)
        if flag("focusAlerts", default: false), now.timeIntervalSince(lastFocusCheck) >= (ProcessInfo.processInfo.isLowPowerModeEnabled ? 30 : 15) {
            lastFocusCheck = now
            let state = IslandFocusAccess.focused
            if let state, let old = focusState, state != old {
                if state || flag("focusOffAlerts") { presentAlert(.focus, title: state ? "Focus on" : "Focus off", detail: state ? "Notifications silenced" : "Focus status changed") }
            }
            focusState = state
        } else if !flag("focusAlerts", default: false) { focusState = nil }
        if flag("calendarEnabled", default: false), flag("calendarAlerts", default: false), now.timeIntervalSince(lastCalendarCheck) >= 60 {
            lastCalendarCheck = now
            if let event = IslandCalendar.shared.upcomingAlert(now: now, lead: number("calendarLead", fallback: 5, range: 1...30)) { presentAlert(.calendar, title: event.0, detail: event.1) }
        }
        downloads.poll(folder: flag("downloadEnabled", default: false) ? UserDefaults.standard.string(forKey: "shelf.notchIsland.downloadFolder") : nil, now: now) { [weak self] entries in
            guard let self, self.downloadEntries != entries else { return }; self.downloadEntries = entries; self.reconcileActivity()
        }
        if now.timeIntervalSince(lastScreenshotCheck) >= 2 {
            lastScreenshotCheck = now
            let path = flag("screenshotAlerts", default: false) ? UserDefaults.standard.string(forKey: "shelf.notchIsland.screenshotFolder") : nil
            screenshotMonitor.update(folder: path)
        }
    }
    private func activityEnabled(_ kind: IslandActivity) -> Bool {
        switch kind { case .bluetooth: return flag("bluetoothAlerts", default: false); case .network: return flag("networkAlerts", default: false); case .device: return flag("deviceAlerts", default: false); case .focus: return flag("focusAlerts", default: false); case .calendar: return flag("calendarEnabled", default: false); case .screenshot: return flag("screenshotAlerts", default: false); case .workflow: return flag("workflowAlerts", default: false); case .session: return flag("sessionAlerts", default: false); default: return true }
    }
    private func durationKey(_ kind: IslandActivity) -> String {
        switch kind { case .bluetooth: return "bluetoothDuration"; case .network: return "networkDuration"; case .device: return "deviceDuration"; case .focus: return "focusDuration"; case .calendar: return "calendarDuration"; case .screenshot: return "screenshotDuration"; case .workflow: return "workflowDuration"; case .session: return "sessionDuration"; default: return "alertDuration" }
    }
    private var alertUntil = Date.distantPast
    private var networkMonitor: NWPathMonitor?
    private var networkGeneration = UUID()
    private var networkConnected: Bool?
    private var bluetoothDevices: Set<String>?
    private var lastBluetoothCheck = Date.distantPast
    private var workspaceObservers: [NSObjectProtocol] = []
    private var mediaVisibility = IslandMediaVisibility()
    private var sourceAlive = false
    private var mediaVisible = false
    private var lastSourceCheck = Date.distantPast
    private var lastAppearance = ""
    private var nextAppearanceCheck = Date.distantPast
    private var nextSimulationRefresh = Date.distantPast
    private var fullscreenDetected = false
    private var nextFullscreenCheck = Date.distantPast
    private var lastHeaderSwipe = Date.distantPast
    private var volumeUntil = Date.distantPast
    private var previousVolume: Double?
    private var previousVolumeDevice: AudioDeviceID?
    private let systemMedia = IslandSystemMedia()
    private var panel: IslandPanel?
    private var tickTimer: Timer?
    private var animationTimer: Timer?
    private var frameGoal: NSRect?
    private var screenObserver: NSObjectProtocol?
    private var endObserver: NSObjectProtocol?
    private var lastInside = Date.distantPast
    private var openedAt = Date.distantPast
    private var manualOpenUntil = Date.distantPast
    private var pointerInteraction = false
    private var hoverSince: Date?
    private var pressSince: Date?
    private var previousMouseDown = false
    private var consumedHold = false
    private var holdConsumedAt = Date.distantPast
    private var suppressedUntilExit = false
    @Published private(set) var activity = IslandActivity.idle
    private var lastMediaEnabled = false
    private var lastBatteryCheck = Date.distantPast
    private var lastVolumeCheck = Date.distantPast
    private var batteryUntil = Date.distantPast
    private var powerState = IslandPowerState()
    @Published private(set) var powerEvent = IslandPowerEvent.connected
    private var dropService: NSSharingService?
    var powerTitle: String { displayPowerEvent.title }
    var powerColor: Color { displayPowerEvent == .low ? .red : (displayPowerEvent == .disconnected ? .secondary : .green) }
    var powerIcon: String { displayPowerEvent == .low ? "battery.25" : (displayPowerEvent == .connected ? "battery.100.bolt" : "battery.100") }
    private func powerEnabled(_ event: IslandPowerEvent) -> Bool {
        switch event { case .connected, .disconnected: return flag("batteryAlerts"); case .low: return flag("lowBatteryAlerts", default: false); case .full: return flag("fullBatteryAlerts", default: false) }
    }
    private func powerDuration(_ event: IslandPowerEvent) -> Double {
        let key = event == .low ? "lowBatteryDuration" : (event == .full ? "fullBatteryDuration" : "chargingDuration")
        return number(key, fallback: 4, range: 1...10)
    }
    private var loadingDrop = false
    private var dropGeneration = UUID()
    private var capturePolicy = IslandCapturePolicy()
    var overlayWindowID: UInt32? {
        guard let panel, panel.windowNumber > 0 else { return nil }
        return UInt32(panel.windowNumber)
    }
    func beginDisplayCapture(excludedWindow: UInt32?) {
        #if DROPSHELF_ACTIVITY_TESTING
        endSimulation()
        #endif
        capturePolicy.begin(excludedWindow: excludedWindow)
        layout(animated: false)
    }
    func endDisplayCapture() {
        capturePolicy.end()
        reconcileActivity()
        layout(animated: false)
    }
    func claimsDropLocation(_ point: NSPoint) -> Bool {
        guard !facePresentation, !suppressForFullscreen, simulation == nil, enabled, sessionActive, flag("dropEnabled"), let screen = targetScreen(), capturePolicy.allowsOverlay(window: overlayWindowID) else { return false }
        let g = geometry(screen)
        let hot = hotFrame(g)
        return hot.contains(point) || (panel?.isVisible == true && panel?.frame.contains(point) == true)
    }
    private var mediaToken = UUID()
    private var recordingActive: Bool {
        if #available(macOS 15.0, *), let recorder = ShelfScreenRecorder.existing { return recorder.recording || recorder.countdownRemaining > 0 }
        return false
    }
    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
    func flag(_ key: String, default fallback: Bool = true) -> Bool { UserDefaults.standard.object(forKey: "shelf.notchIsland." + key) as? Bool ?? fallback }
    private func delay(_ key: String, fallback: Double) -> Double { min(2, max(0, (UserDefaults.standard.object(forKey: "shelf.notchIsland." + key) as? NSNumber)?.doubleValue ?? fallback)) }
    func number(_ key: String, fallback: Double, range: ClosedRange<Double>) -> Double {
        let value = (UserDefaults.standard.object(forKey: "shelf.notchIsland." + key) as? NSNumber)?.doubleValue ?? fallback
        return value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }
    var presentation: IslandPresentation { IslandPresentation(rawValue: UserDefaults.standard.string(forKey: "shelf.notchIsland.presentation") ?? "Automatic") ?? .automatic }
    var motion: IslandMotion {
        guard flag("animations"), !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return .minimal }
        return IslandMotion(rawValue: UserDefaults.standard.string(forKey: "shelf.notchIsland.motion") ?? "Spring") ?? .spring
    }
    var expandGesture: String {
        let value = UserDefaults.standard.string(forKey: "shelf.notchIsland.expandGesture") ?? ""
        return ["Hover", "Click", "Press and hold"].contains(value) ? value : (flag("hoverEnabled") ? "Hover" : "Click")
    }
    var shapeRadius: CGFloat {
        let base = notchInset > 0 ? (displayExpanded ? 18.0 : 6.0) : (displayExpanded ? 22.0 : 18.0)
        return CGFloat(max(4, base + number("curvature", fallback: 0, range: -4...12)))
    }
    var strokeTint: Color { UserDefaults.standard.string(forKey: "shelf.notchIsland.strokeColor") == "Artwork" && activity == .media && mediaURL == nil ? artworkTint : .white }
    func headerSwipe(dx: Double, dy: Double) {
        guard flag("headerSwipes", default: true), !facePresentation, !recordingActive, KeyboardCleaningController.shared.remaining == 0, !loadingDrop, let action = IslandHeaderGesture.action(dx: dx, dy: dy) else { return }
        lastHeaderSwipe = Date(); setExpanded(action == .expand)
        if action == .expand { manualOpenUntil = Date().addingTimeInterval(2) }
    }
    private var suppressForFullscreen: Bool { flag("hideFullscreen", default: false) && fullscreenDetected && simulation == nil && !facePresentation && !recordingActive && KeyboardCleaningController.shared.remaining == 0 && !loadingDrop }
    private func refreshFullscreen(screen: NSScreen, now: Date) {
        guard flag("hideFullscreen", default: false) else { if fullscreenDetected { fullscreenDetected = false; layout(animated: false) }; return }
        guard now >= nextFullscreenCheck else { return }; nextFullscreenCheck = now.addingTimeInterval(1)
        var detected = false
        if let foreground = NSWorkspace.shared.frontmostApplication, foreground.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           let displayNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            let bounds = CGDisplayBounds(CGDirectDisplayID(displayNumber.uint32Value))
            for window in windows {
                guard let owner = window[kCGWindowOwnerPID as String] as? NSNumber, owner.int32Value == foreground.processIdentifier,
                      let layer = window[kCGWindowLayer as String] as? NSNumber, layer.intValue == 0,
                      let raw = window[kCGWindowBounds as String] as? [String: Any], let rect = CGRect(dictionaryRepresentation: raw as CFDictionary) else { continue }
                if IslandFullscreenPolicy.matches(window: rect, screen: bounds) { detected = true; break }
            }
        }
        if detected != fullscreenDetected { fullscreenDetected = detected; if detected && suppressForFullscreen { expanded = false }; layout(animated: false) }
    }
    func compactClick() {
        guard Date().timeIntervalSince(lastHeaderSwipe) >= 0.25 else { return }
        if facePresentation { if !ShelfFaceAssist.shared.busy { ShelfFaceAssist.shared.dismiss() }; return }
        if consumedHold && Date().timeIntervalSince(holdConsumedAt) < 1 { consumedHold = false; return }
        consumedHold = false
        if expandGesture == "Click" { setExpanded(!expanded) }
        else if activity == .media && canOpenPlaybackSource { openPlaybackSource() }
        else if expandGesture != "Press and hold" { setExpanded(!expanded) }
    }
    func headerClick() {
        guard Date().timeIntervalSince(lastHeaderSwipe) >= 0.25 else { return }
        if facePresentation { return }
        if consumedHold && Date().timeIntervalSince(holdConsumedAt) < 1 { consumedHold = false; return }
        consumedHold = false
        if expanded { if notchInset > 0 && activity == .media && expandGesture == "Hover" && flag("collapseOnExit") && canOpenPlaybackSource { openPlaybackSource() } else { setExpanded(false) } } else { compactClick() }
    }
    private func contentAnimation() -> Animation? {
        switch motion { case .spring: return .spring(response: 0.36, dampingFraction: 0.82); case .smooth: return .easeInOut(duration: 0.24); case .minimal: return nil }
    }
    private var sourceFilter: String { UserDefaults.standard.string(forKey: "shelf.notchIsland.sourceFilter") ?? "Any source" }
    private var desiredActivity: IslandActivity {
        if facePresentation && !recordingActive && KeyboardCleaningController.shared.remaining == 0 { return .faceID }
        if let simulation, !recordingActive, KeyboardCleaningController.shared.remaining == 0 { return simulation.scenario.activity }
        return IslandLayout.activity(recording: recordingActive && flag("recordingActivity"), timer: timerEnd != nil || timerPausedRemaining != nil || timerFinished, battery: batteryAlert, media: mediaURL != nil || mediaVisible, video: mediaURL.map { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .movie) == true } ?? false, volume: !expanded && flag("volumeAlerts") && Date() < volumeUntil, temporary: temporary, preferTimer: flag("preferTimer", default: false), cleaning: cleaningRemaining > 0, processing: flag("workflowAlerts", default: false) && progressSummary.count > 0, downloading: flag("downloadEnabled", default: false) && !downloadEntries.isEmpty, vpn: flag("vpnActivity", default: false) && vpnConnected)
    }
    private func targetScreen() -> NSScreen? { NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens.first }
    private func geometry(_ screen: NSScreen) -> (center: CGFloat, width: CGFloat, top: CGFloat, inset: CGFloat) {
        let physical = screen.safeAreaInsets.top
        let attached = presentation.attached(physicalInset: Double(physical))
        let top = CGFloat(presentation.top(screenTop: Double(screen.frame.maxY), visibleTop: Double(screen.visibleFrame.maxY), physicalInset: Double(physical), gap: number("floatingGap", fallback: 8, range: 4...24)))
        if attached, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            return ((l.maxX + r.minX)/2, max(80, r.minX-l.maxX), top, physical)
        }
        if attached { return (screen.frame.midX, 180, top, physical) }
        return (screen.visibleFrame.midX, 112, top, 0)
    }
    private var mediaHoverVisibility: Bool {
        IslandMediaVisibilityPolicy.applies(enabled: flag("mediaHoverOnly", default: false), activity: activity, simulation: simulation != nil)
    }
    private func hotFrame(_ g: (center: CGFloat, width: CGFloat, top: CGFloat, inset: CGFloat)) -> NSRect {
        let height = max(g.inset + 18, 28) + 5
        return NSRect(x: g.center-g.width/2-8, y: g.top-height, width: g.width+16, height: height)
    }
    func start() {
        guard enabled, tickTimer == nil else { return }
        let defaults = UserDefaults.standard
        if let oldDelay = defaults.object(forKey: "shelf.notchIsland.collapseDelay") as? NSNumber, oldDelay.doubleValue < 1 { defaults.set(2.0, forKey: "shelf.notchIsland.collapseDelay") }
        if let old = defaults.object(forKey: "shelf.notchIsland.alertDuration") as? NSNumber {
            for key in ["chargingDuration", "volumeDuration", "networkDuration", "deviceDuration"] {
                let name = "shelf.notchIsland." + key
                if defaults.object(forKey: name) == nil { defaults.set(min(10, max(1, old.doubleValue)), forKey: name) }
            }
        }
        let p = IslandPanel(contentRect: NSRect(x: 0, y: 0, width: 150, height: 28), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false; p.isOpaque = false; p.backgroundColor = .clear
        p.level = .statusBar; p.hidesOnDeactivate = false; p.hasShadow = false
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingView(rootView: NotchIslandView(island: self)); host.sizingOptions = []
        p.contentView = host; panel = p
        systemMedia.onMedia = { [weak self] next in self?.receive(next) }
        systemMedia.onStatus = { [weak self] status in if let self, self.mediaStatus != status { self.mediaStatus = status } }
        favoriteKeys = Set((defaults.stringArray(forKey: "shelf.notchIsland.favorites") ?? []).prefix(2000))
        sessionActive = true
        screenshotMonitor.onCapture = { [weak self] url in self?.alertScreenshot(url) }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.enabled else { return }
                self.sessionActive = false
                self.tickTimer?.fireDate = .distantFuture
                ShelfFaceAssist.shared.cancel()
                #if DROPSHELF_ACTIVITY_TESTING
                self.endSimulation()
                #endif
                self.animationTimer?.invalidate(); self.animationTimer = nil; self.frameGoal = nil
                self.panel?.orderOut(nil); self.downloads.stop(); self.downloadEntries = []; self.resetVPN(); self.screenshotMonitor.stop(); self.systemMedia.stop(); self.lastMediaEnabled = false
                self.clearTemporary(); IslandCalendar.shared.clear()
            }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.enabled else { return }
                self.sessionActive = true; self.lastCalendarCheck = .distantPast; self.lastScreenshotCheck = .distantPast
                self.nextAppearanceCheck = .distantPast
                self.tickTimer?.fireDate = Date()
                if self.flag("sessionAlerts", default: false) { self.presentAlert(.session, title: "Session active", detail: "Welcome back") }
                self.tick(); self.layout(animated: false)
            }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app.map { Int($0.processIdentifier) }, id = app?.bundleIdentifier
            Task { @MainActor in
                guard let self, self.enabled else { return }
                if let current = self.media, (pid != nil && current.processIdentifier == pid) || (id != nil && (current.source == id || current.fallbackSource == id)) {
                    self.receive(nil)
                }
                self.refreshMediaVisibility(force: true)
            }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] note in
            let name = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.lastPathComponent ?? "External volume"
            Task { @MainActor in
                guard let self, self.enabled, self.flag("deviceAlerts", default: false) else { return }
                self.presentAlert(.device, title: "Volume mounted", detail: name)
            }
        })
        lastMediaEnabled = flag("mediaEnabled")
        if lastMediaEnabled { systemMedia.start() }
        powerState = IslandPowerState(); lastBatteryCheck = .distantPast; lastVolumeCheck = .distantPast
        previousVolume = nil; previousVolumeDevice = nil; volumeUntil = .distantPast
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.layout(animated: false) }
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        timer.tolerance = 0.025
        nextAppearanceCheck = .distantPast
        nextBackgroundRefresh = .distantPast
        RunLoop.main.add(timer, forMode: .common); tickTimer = timer
        layout(animated: false); tick()
    }
    func retryMedia() {
        guard enabled, flag("mediaEnabled") else { return }
        systemMedia.stop(); systemMedia.start()
    }
    private func receive(_ next: IslandMediaSnapshot?) {
        guard enabled, flag("mediaEnabled") || next == nil else { return }
        let next = next.flatMap { isSourceRunning($0) ? $0 : nil }
        mediaVisibility.receive(next, now: Date())
        sourceAlive = next != nil
        if media?.artwork != next?.artwork {
            artwork = next?.artwork.flatMap { bytes in
                guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 128, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
                return NSImage(cgImage: image, size: NSSize(width: 64, height: 64))
            }
        }
        if media?.artwork != next?.artwork {
            artworkTint = .white
            if let art = artwork, let data = art.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data),
               bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0,
               let sample = bitmap.colorAt(x: bitmap.pixelsWide/2, y: bitmap.pixelsHigh/2)?.usingColorSpace(NSColorSpace.deviceRGB) {
                artworkTint = Color(nsColor: sample.blended(withFraction: 0.4, of: .white) ?? .white)
            }
        }
        if media != next { media = next }
        if next != nil && mediaStatus != "System Now Playing connected." { mediaStatus = "System Now Playing connected." }
        refreshMediaVisibility(force: false)
    }
    private func isSourceRunning(_ snapshot: IslandMediaSnapshot) -> Bool {
        let ids = [snapshot.source, snapshot.fallbackSource].filter { !$0.isEmpty }
        let running = ids.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }.filter { !$0.isTerminated }
        let namedPlayer = ids.first { $0 == "com.spotify.client" || $0 == "com.apple.Music" }
        if let namedPlayer, !running.contains(where: { $0.bundleIdentifier == namedPlayer }) { return false }
        // Require a living PID when supplied. A browser helper may not be an NSRunningApplication.
        if let pid = snapshot.processIdentifier, pid > 0, pid <= Int(Int32.max) {
            let processID = pid_t(pid)
            guard Darwin.kill(processID, 0) == 0 || errno == EPERM else { return false }
            if let app = NSRunningApplication(processIdentifier: processID) {
                guard !app.isTerminated else { return false }
                if let launch = app.launchDate, launch.timeIntervalSince(snapshot.updated) > 2 { return false }
                if ids.isEmpty || ids.contains(app.bundleIdentifier ?? "") { return true }
            }
            return !running.isEmpty
        }
        return running.contains { app in
            app.launchDate.map { $0.timeIntervalSince(snapshot.updated) <= 2 } ?? true
        }
    }
    private func refreshMediaVisibility(force: Bool) {
        guard enabled, panel != nil else { return }
        let now = Date()
        if force || now.timeIntervalSince(lastSourceCheck) >= 1 {
            lastSourceCheck = now
            sourceAlive = media.map(isSourceRunning) ?? false
            if !sourceAlive, media != nil {
                media = nil; artwork = nil; mediaVisibility.receive(nil, now: now)
                mediaStatus = "Playback source closed; waiting for active media."
            }
        }
        mediaVisible = mediaVisibility.visible(now: now, sourceAlive: sourceAlive, keepPaused: flag("keepPaused", default: false), delay: number("pauseDelay", fallback: 5, range: 1...30), filter: sourceFilter)
        if simulation == nil, !mediaVisible, mediaURL == nil, activity == .media, expanded { setExpanded(false) }
        reconcileActivity()
    }
    private func presentAlert(_ kind: IslandActivity, title: String, detail: String) {
        guard enabled, sessionActive, activityEnabled(kind) else { return }
        if kind != .screenshot { screenshotURL = nil; screenshotPreview = nil }
        temporary = kind; alertTitle = title; alertDetail = detail
        if kind != .bluetooth { accessoryRequest = UUID(); accessoryBattery = nil }
        let key = kind == .focus && title == "Focus off" ? "focusOffDuration" : durationKey(kind)
        alertUntil = Date().addingTimeInterval(number(key, fallback: number("alertDuration", fallback: 4, range: 1...10), range: 1...10))
        reconcileActivity()
    }
    private func updateNetworkMonitor() {
        let on = flag("networkAlerts", default: false)
        if on && networkMonitor == nil {
            let monitor = NWPathMonitor(); networkMonitor = monitor
            networkGeneration = UUID(); let token = networkGeneration
            monitor.pathUpdateHandler = { [weak self] path in
                let connected = path.status == .satisfied
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.enabled, self.networkGeneration == token else { return }
                    let old = self.networkConnected; self.networkConnected = connected
                    if old == true && !connected { self.presentAlert(.network, title: "Network disconnected", detail: "No active network path") }
                    if old == false && connected && self.flag("networkRestored", default: true) { self.presentAlert(.network, title: "Network connected", detail: "Connection restored") }
                }
            }
            monitor.start(queue: DispatchQueue(label: "dropshelf.island.network", qos: .utility))
        } else if !on && networkMonitor != nil { stopNetworkMonitor() }
    }
    private func stopNetworkMonitor() {
        networkGeneration = UUID(); networkMonitor?.cancel(); networkMonitor = nil; networkConnected = nil
    }
    private func refreshBluetooth() {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return }
        let connected = paired.filter { $0.isConnected() && $0.addressString != nil }
        let ids = Set(connected.compactMap { $0.addressString })
        if let previous = bluetoothDevices, let first = connected.first(where: { device in device.addressString.map { !previous.contains($0) } ?? false }) {
            let name = first.name ?? "Bluetooth device"
            accessoryBattery = nil; accessoryRequest = UUID()
            presentAlert(.bluetooth, title: "Bluetooth connected", detail: name)
            if flag("bluetoothBattery", default: false) {
                let token = accessoryRequest
                let unique = connected.filter { $0.name == name }.count == 1
                let address = first.addressString ?? ""
                Task { [weak self] in
                    let level = await Task.detached(priority: .utility) { () -> Int? in
                        let report = IslandAccessoryPowerReport.read()
                        return IslandAccessoryBattery.level(for: name, report: report, uniqueName: unique) ?? IslandAccessoryPowerReport.profilerLevel(address: address)
                    }.value
                    guard let self, self.enabled, self.temporary == .bluetooth, self.accessoryRequest == token, self.flag("bluetoothBattery", default: false) else { return }
                    self.accessoryBattery = level
                }
            }
        }
        bluetoothDevices = ids
    }
    func mediaPreferenceChanged() {
        guard enabled else { return }
        let on = flag("mediaEnabled")
        guard on != lastMediaEnabled else { return }
        lastMediaEnabled = on
        if on { systemMedia.start() } else { systemMedia.stop(); mediaStatus = "Automatic media detection off." }
    }
    private func tick() {
        guard enabled else { hide(); return }
        guard sessionActive, let screen = targetScreen(), let panel else { return }
        #if DROPSHELF_ACTIVITY_TESTING
        if let simulation {
            if !simulation.active(at: Date()) || recordingActive || KeyboardCleaningController.shared.remaining > 0 { endSimulation() }
            else if Date() >= nextSimulationRefresh {
                nextSimulationRefresh = Date().addingTimeInterval(0.25)
                objectWillChange.send()
            }
        }
        #endif
        let now = Date(), g = geometry(screen)
        refreshFullscreen(screen: screen, now: now)
        refreshMediaVisibility(force: false)
        if now >= nextBackgroundRefresh {
            let interval: TimeInterval = expanded ? 0.5 : 1.0
            nextBackgroundRefresh = now.addingTimeInterval(ShelfCorePolicy.backgroundInterval(normal: interval, constrained: ShelfCorePolicy.energyConstrained))
            mediaPreferenceChanged()
            updateNetworkMonitor()
            refreshExtras(now: now)
        }
        let clean = flag("cleaningActivity", default: false) ? KeyboardCleaningController.shared.remaining : 0
        if clean != cleaningRemaining { cleaningRemaining = clean }
        if flag("bluetoothAlerts", default: false) {
            if now.timeIntervalSince(lastBluetoothCheck) >= 10 { lastBluetoothCheck = now; refreshBluetooth() }
        } else { bluetoothDevices = nil; lastBluetoothCheck = .distantPast }
        if let kind = temporary, !activityEnabled(kind) || (now >= alertUntil && !(kind == .screenshot && !flag("screenshotAutoDismiss"))) { clearTemporary() }
        if now >= nextAppearanceCheck {
            nextAppearanceCheck = now.addingTimeInterval(2.0)
            let signature = "\(volumeStyle)|\(UserDefaults.standard.string(forKey: "shelf.notchIsland.volumeColor") ?? "Green")|\(flag("shortcutShelf"))|\(flag("shortcutClipboard"))|\(flag("shortcutTimer"))|\(flag("shortcutCalendar"))|\(flag("shortcutCapture"))|\(presentation.rawValue)|\(motion.rawValue)|\(expandGesture)|\(number("floatingGap", fallback: 8, range: 4...24))|\(number("curvature", fallback: 0, range: -4...12))|\(flag("shadow", default: false))|\(UserDefaults.standard.string(forKey: "shelf.notchIsland.strokeColor") ?? "Automatic")|\(flag("animateIndicator"))|\(flag("bluetoothBattery", default: false))|\(flag("bluetoothBatteryRing", default: false))|\(detailedBattery)|\(flag("showFavorite", default: false))|\(flag("showOutput", default: false))|\(flag("showVolumeControl"))|\(flag("focusIconOnly", default: false))|\(flag("calendarEnabled", default: false))|\(number("widthOffset", fallback: 0, range: -20...40))|\(number("heightOffset", fallback: 0, range: 0...16))|\(flag("stroke", default: false))|\(number("strokeOpacity", fallback: 0.35, range: 0...1))|\(flag("recordingTimer"))|\(flag("bluetoothDetailed", default: false))|\(flag("compactArtwork"))|\(flag("compactMediaIndicator"))|\(flag("mediaHoverOnly", default: false))|\(flag("dropEnabled"))|\(flag("timerEnabled"))|\(flag("hoverEnabled"))"
            if signature != lastAppearance { lastAppearance = signature; appearanceRevision += 1; if !flag("showVolumeControl") { volumeControls = false }; if expanded && flag("showOutput", default: false) { refreshOutputs() }; layout(animated: true) }
        }
        if !flag("timerEnabled"), timerEnd != nil || timerPausedRemaining != nil || timerFinished { cancelTimer() }
        if let end = timerEnd, now >= end { timerEnd = nil; timerFinished = true; if flag("timerSound") { IslandSounds.play(UserDefaults.standard.string(forKey: "shelf.notchIsland.timerSoundName") ?? "System alert") } }
        if batteryAlert && (now >= batteryUntil || !powerEnabled(powerEvent)) { batteryAlert = false }
        if flag("batteryAlerts") || flag("lowBatteryAlerts", default: false) || flag("fullBatteryAlerts", default: false) {
            if now.timeIntervalSince(lastBatteryCheck) > 10 { lastBatteryCheck = now; refreshBattery() }
        } else if lastBatteryCheck != .distantPast { powerState = IslandPowerState(); lastBatteryCheck = .distantPast }
        if (expanded || flag("volumeAlerts")) && now.timeIntervalSince(lastVolumeCheck) > (flag("volumeAlerts") ? 0.25 : 2) {
            lastVolumeCheck = now
            refreshVolume(now: now)
        }
        reconcileActivity()
        if suppressForFullscreen { if panel.isVisible { layout(animated: false) }; return }
        if facePresentation {
            if recordingActive || KeyboardCleaningController.shared.remaining > 0 { ShelfFaceAssist.shared.cancel() }; return
        }
        let hot = hotFrame(g)
        let mouse = NSEvent.mouseLocation
        let down = NSEvent.pressedMouseButtons & 1 != 0
        let draggingFile = down && flag("dropEnabled") && NSPasteboard(name: .drag).canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        let dragAtNotch = draggingFile && claimsDropLocation(mouse)
        let mode = UserDefaults.standard.string(forKey: "shelf.notchIsland.dropHighlight") ?? ShelfNotchHighlightPolicy.hover
        let highlight = draggingFile && flag("dropEnabled") && ShelfNotchHighlightPolicy.highlights(mode: mode, near: dragAtNotch)
        let targetActive = draggingFile && flag("dropEnabled") && ShelfNotchHighlightPolicy.showsTarget(mode: mode, near: dragAtNotch)
        if fileDragHighlight != highlight || fileDropActive != targetActive {
            fileDropActive = targetActive
            fileDragHighlight = highlight
            layout(animated: false)
        }
        let inside = hot.contains(mouse) || (panel.isVisible && panel.frame.insetBy(dx: -8, dy: -12).contains(mouse)) || (expanded && frameGoal?.insetBy(dx: -8, dy: -12).contains(mouse) == true)
        // The physical hot region remains monitored even when the media panel is hidden.
        // Only change window visibility when needed; do not redraw on each idle tick.
        if !fileDropActive && mediaHoverVisibility && !displayExpanded && capturePolicy.allowsOverlay(window: overlayWindowID) && panel.isVisible != inside {
            layout(animated: true)
        }
        if down && !previousMouseDown { pointerInteraction = inside }
        if !down { if pointerInteraction { lastInside = now }; pointerInteraction = false }
        if inside {
            lastInside = now
            if !draggingFile && hoverSince == nil { hoverSince = now; if flag("haptics", default: false) { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) } }
            if !draggingFile && !suppressedUntilExit && !expanded && expandGesture == "Hover" && now.timeIntervalSince(hoverSince ?? now) >= delay("hoverDelay", fallback: 0.15) { setExpanded(true) }
        } else {
            hoverSince = nil; suppressedUntilExit = false
            if expanded && (flag("collapseOnExit") || mediaHoverVisibility) && IslandCollapsePolicy.shouldCollapse(now: now, openedAt: openedAt, lastInside: lastInside, manualUntil: manualOpenUntil, delay: number("collapseDelay", fallback: 2, range: 1...5), simulation: simulation != nil, interacting: loadingDrop || pointerInteraction) { setExpanded(false) }
        }
        if draggingFile { pressSince = nil; hoverSince = nil }
        if !down { if previousMouseDown && consumedHold { holdConsumedAt = now }; pressSince = nil }
        else if !previousMouseDown { consumedHold = false; pressSince = inside && !draggingFile ? now : nil }
        if !inside || draggingFile { pressSince = nil }
        if expandGesture == "Press and hold", !expanded, !suppressedUntilExit, let start = pressSince, now.timeIntervalSince(start) >= 0.40 {
            consumedHold = true; holdConsumedAt = now; pressSince = nil; setExpanded(true)
        }
        previousMouseDown = down
        // Layout on display changes and activity transitions, not every hover tick.
    }
    private func reconcileActivity() {
        let next = desiredActivity
        if next != activity {
            activity = next
            layout(animated: true)
        }
    }
    func show(expanded: Bool = false) {
        guard enabled else { return }
        start()
        setExpanded(expanded)
        if expanded { manualOpenUntil = Date().addingTimeInterval(5) }
        layout(animated: motion != .minimal)
    }
    func setExpanded(_ value: Bool) {
        guard !facePresentation, expanded != value, panel != nil else { return }
        if !value { suppressedUntilExit = true; volumeControls = false; manualOpenUntil = .distantPast }
        if value { openedAt = Date(); lastInside = openedAt; volume = IslandAudioVolume.read(); if flag("showOutput", default: false) { refreshOutputs() } }
        let animate = motion != .minimal
        expanded = value
        reconcileActivity()
        layout(animated: animate)
    }
    func layout(animated: Bool) {
        guard let panel, let screen = targetScreen() else { return }
        guard sessionActive, !suppressForFullscreen else { animationTimer?.invalidate(); animationTimer = nil; frameGoal = nil; if panel.isVisible { panel.orderOut(nil) }; return }
        guard capturePolicy.allowsOverlay(window: overlayWindowID) else {
            animationTimer?.invalidate(); animationTimer = nil; frameGoal = nil
            if panel.isVisible { panel.orderOut(nil) }; return
        }
        let g = geometry(screen)
        let pointer = NSEvent.mouseLocation
        let pointerNear = hotFrame(g).contains(pointer) || (panel.isVisible && panel.frame.insetBy(dx: -8, dy: -12).contains(pointer))
        if !fileDropActive && !fileDragHighlight && IslandMediaVisibilityPolicy.hideCompact(enabled: flag("mediaHoverOnly", default: false), activity: activity, expanded: displayExpanded, pointerNear: pointerNear, simulation: simulation != nil) {
            animationTimer?.invalidate(); animationTimer = nil; frameGoal = nil
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        let wantsShadow = flag("shadow", default: false) && g.inset == 0
        if panel.hasShadow != wantsShadow { panel.hasShadow = wantsShadow }
        let attachmentChanged = (notchInset > 0) != (g.inset > 0)
        if notchInset != g.inset { notchInset = g.inset }; if notchWidth != g.width { notchWidth = g.width }
        let size = IslandLayout.make(notch: Double(g.width), inset: Double(g.inset), screenWidth: Double(screen.frame.width), screenHeight: Double(max(1, g.top-screen.frame.minY)), expanded: displayExpanded, activity: activity, volumeControls: volumeControls, detailedBattery: detailedBattery, widthOffset: number("widthOffset", fallback: 0, range: -20...40), heightOffset: number("heightOffset", fallback: 0, range: 0...16), floating: g.inset == 0, faceScanning: activity == .faceID && ShelfFaceAssist.shared.phase == .scanning)
        let w = CGFloat(size.width), h = CGFloat(size.height)
        if targetContentWidth != w { targetContentWidth = w }
        let target = IslandPlacement.anchoredFrame(center: g.center, top: g.top, width: w, height: h, screen: screen.frame, scale: Double(screen.backingScaleFactor))
        let shouldHide = !fileDropActive && !fileDragHighlight && !expanded && activity == .idle && g.inset > 0 && expandGesture == "Hover"
        // Hidden idle notch panels do not need a starting frame or a redraw.
        if shouldHide && !panel.isVisible {
            animationTimer?.invalidate(); animationTimer = nil; frameGoal = target
            return
        }
        if frameGoal == target && animationTimer == nil && shouldHide && panel.isVisible { panel.orderOut(nil); return }
        guard frameGoal != target || !panel.isVisible || (animationTimer != nil && (!animated || motion == .minimal)) else { return }
        animationTimer?.invalidate(); animationTimer = nil; frameGoal = target
        let wasVisible = panel.isVisible
        if !wasVisible {
            let startSize = IslandLayout.make(notch: Double(g.width), inset: Double(g.inset), screenWidth: Double(screen.frame.width), screenHeight: Double(max(1, g.top-screen.frame.minY)), expanded: false, activity: .idle, floating: g.inset == 0)
            let sw = CGFloat(startSize.width), sh = CGFloat(startSize.height)
            let startFrame = IslandPlacement.anchoredFrame(center: g.center, top: g.top, width: sw, height: sh, screen: screen.frame, scale: Double(screen.backingScaleFactor))
            if panel.frame != startFrame { panel.setFrame(startFrame, display: false) }
            if shouldHide { return }
            panel.orderFrontRegardless()
        }
        let animation = motion
        guard animated && animation != .minimal && !attachmentChanged && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && panel.frame != target else {
            if panel.frame != target { panel.setFrame(target, display: true) }; if shouldHide { panel.orderOut(nil) }; return
        }
        let initial = panel.frame, start = ProcessInfo.processInfo.systemUptime
        let transition = IslandFrameTransition(from: initial, to: target, motion: animation)
        let scale = Double(screen.backingScaleFactor)
        let cap = ShelfCorePolicy.energyConstrained ? 30.0 : 60.0
        let refresh = Double(screen.maximumFramesPerSecond)
        let fps = refresh > 0 ? min(cap, refresh) : cap
        let timer = Timer(timeInterval: 1.0/fps, repeats: true) { [weak self, weak panel] timer in
            // Scheduled exclusively on RunLoop.main below; do not queue stale frames.
            MainActor.assumeIsolated {
                guard let self, let panel, self.frameGoal == target, self.animationTimer === timer else { timer.invalidate(); return }
                let t = min(1, (ProcessInfo.processInfo.systemUptime-start)/animation.duration)
                let next = t >= 1 ? target : transition.frame(at: t, scale: scale)
                if panel.frame != next { panel.setFrame(next, display: true) }
                if t >= 1 { timer.invalidate(); self.animationTimer = nil; if shouldHide { panel.orderOut(nil) } }
            }
        }
        RunLoop.main.add(timer, forMode: .common); animationTimer = timer
    }
    func showTimerSetup() {
        guard enabled, flag("timerEnabled"), !recordingActive else { return }
        let alert = NSAlert(); alert.messageText = "Start Dynamic Island timer"; alert.informativeText = "Choose a duration in minutes."
        let field = NSTextField(string: "5"); field.frame = NSRect(x:0,y:0,width:120,height:24); alert.accessoryView = field
        alert.addButton(withTitle: "Start"); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, let minutes = Int(field.stringValue), (1...120).contains(minutes) { startTimer(minutes: minutes); show(expanded: true) }
    }
    func startTimer(minutes: Int) { guard enabled, flag("timerEnabled"), (1...120).contains(minutes) else { return }; timerFinished = false; timerPausedRemaining = nil; timerEnd = Date().addingTimeInterval(Double(minutes)*60); reconcileActivity() }
    func cancelTimer() { timerEnd = nil; timerPausedRemaining = nil; timerFinished = false; reconcileActivity() }
    private func refreshBattery() {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any], let current = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let pct = min(100, Swift.max(0, Int((Double(current)/Double(max)*100).rounded()))), ac = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            if batteryPercent != pct { batteryPercent = pct }; if charging != ac { charging = ac }
            let events = powerState.update(percent: pct, ac: ac, low: Int(number("lowBatteryThreshold", fallback: 20, range: 5...50)), full: Int(number("fullBatteryThreshold", fallback: 100, range: 55...100)))
            if let event = events.last(where: powerEnabled) {
                powerEvent = event; batteryAlert = true
                batteryUntil = Date().addingTimeInterval(powerDuration(event))
                if event == .low && flag("lowBatterySound", default: false) || event == .full && flag("fullBatterySound", default: false) || event == .connected && flag("chargingSound", default: false) { IslandSounds.play(UserDefaults.standard.string(forKey: "shelf.notchIsland.batterySoundName") ?? "System alert") }
            }
            break
        }
    }
    private func refreshVolume(now: Date) {
        let device = IslandAudioVolume.device()
        let next = IslandAudioVolume.read()
        if let next, let before = previousVolume, device != nil, device == previousVolumeDevice,
           abs(next - before) >= 0.005, !expanded, flag("volumeAlerts") {
            volumeUntil = now.addingTimeInterval(number("volumeDuration", fallback: number("alertDuration", fallback: 4, range: 1...10), range: 1...10))
        }
        previousVolume = next; previousVolumeDevice = device
        if volume != next { volume = next }
    }
    func toggleVolumeControls() {
        guard expanded else { return }
        volumeControls.toggle()
        layout(animated: true)
    }
    func setVolume(_ value: Double) {
        #if DROPSHELF_ACTIVITY_TESTING
        if var run = simulation { if value.isFinite { run.sampleVolume = min(1,max(0,value)); simulation = run }; return }
        #endif
        if IslandAudioVolume.write(value) {
            volume = IslandAudioVolume.read(); previousVolume = volume
        }
    }
    var canOpenPlaybackSource: Bool {
        simulation == nil && mediaURL == nil && mediaVisible && media.map { !$0.source.isEmpty || !$0.fallbackSource.isEmpty || ($0.processIdentifier ?? 0) > 0 } == true
    }
    func openPlaybackSource() {
        guard canOpenPlaybackSource, let media else { return }
        // Activate an existing playback source only; never launch an unrelated player.
        let ids = [media.source, media.fallbackSource].filter { !$0.isEmpty && $0 != Bundle.main.bundleIdentifier }
        var app = ids.lazy.compactMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first { !$0.isTerminated } }.first
        if app == nil, let pid = media.processIdentifier, pid > 0, pid <= Int(Int32.max),
           let candidate = NSRunningApplication(processIdentifier: pid_t(pid)), !candidate.isTerminated,
           candidate.bundleIdentifier != Bundle.main.bundleIdentifier,
           ids.isEmpty || ids.contains(candidate.bundleIdentifier ?? "") { app = candidate }
        guard let app else { refreshMediaVisibility(force: true); return }
        suppressedUntilExit = true
        setExpanded(false)
        _ = app.unhide()
        _ = app.activate(options: [.activateIgnoringOtherApps])
    }
    func control(_ command: String) {
        #if DROPSHELF_ACTIVITY_TESTING
        if testMediaCommand(command) { return }
        #endif
        if mediaURL != nil {
            switch command { case "toggle": togglePlayback(); case "previous": seek(by: -10); case "next": seek(by: 10); default: break }; return
        }
        refreshMediaVisibility(force: true)
        guard mediaVisible else { return }
        switch command { case "toggle": systemMedia.send(["send", "2"]); case "previous": systemMedia.send(["send", "5"]); case "next": systemMedia.send(["send", "4"]); default: break }
    }
    func seekExternal(_ position: Double) {
        #if DROPSHELF_ACTIVITY_TESTING
        if var run = simulation { run.seek(position, at: Date()); simulation = run; return }
        #endif
        refreshMediaVisibility(force: true)
        guard mediaVisible, let media, position.isFinite, media.duration > 0 else { return }
        let micros = Int64(min(1e9, min(media.duration,max(0,position)))*1e6)
        systemMedia.send(["seek", String(micros)])
    }
    func chooseMedia() {
        let chooser = NSOpenPanel(); chooser.allowedContentTypes = [.audio,.movie]; chooser.allowsMultipleSelection = false
        loadingDrop = true; defer { loadingDrop = false }
        NSApp.activate(ignoringOtherApps: true)
        if chooser.runModal() == .OK, let url = chooser.url { load(url) }
    }
    func load(_ url: URL) {
        guard enabled else { return }; start(); clearMedia()
        let item = AVPlayerItem(url: url); player.replaceCurrentItem(with: item); mediaURL = url
        let token = mediaToken
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in Task { @MainActor in guard let self, self.mediaToken == token else { return }; self.player.pause(); self.player.seek(to: .zero); self.objectWillChange.send() } }
        player.play(); show(expanded: true); reconcileActivity()
    }
    func togglePlayback() { if player.timeControlStatus == .paused { player.play() } else { player.pause() }; objectWillChange.send() }
    func seek(by delta: Double) { let t = player.currentTime().seconds, d = player.currentItem?.duration.seconds ?? 0; guard t.isFinite,d.isFinite,d>0 else { return }; player.seek(to: CMTime(seconds: min(d,max(0,t+delta)),preferredTimescale: 600)) }
    func clearMedia() { mediaToken = UUID(); localPlayer?.pause(); localPlayer?.replaceCurrentItem(with:nil); localPlayer = nil; mediaURL = nil; if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }; reconcileActivity() }
    func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !facePresentation, simulation == nil, enabled, flag("dropEnabled") else { return false }
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }; guard !files.isEmpty, !loadingDrop else { return false }
        loadingDrop = true
        let generation = dropGeneration
        Task { @MainActor in
            var urls = [URL]()
            for provider in files {
                if let url = await withCheckedContinuation({ (c: CheckedContinuation<URL?, Never>) in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options:nil) { item, _ in
                        if let u = item as? URL { c.resume(returning: u) }
                        else if let d = item as? Data { c.resume(returning: URL(dataRepresentation: d,relativeTo:nil)) }
                        else { c.resume(returning:nil) }
                    }
                }), url.isFileURL { urls.append(url) }
            }
            guard generation == dropGeneration else { return }
            loadingDrop = false
            var seen = Set<URL>()
            urls = urls.filter { FileManager.default.fileExists(atPath: $0.path) && seen.insert($0.standardizedFileURL).inserted }
            if enabled, flag("dropEnabled"), !urls.isEmpty {
                if UserDefaults.standard.string(forKey: "shelf.notchIsland.dropTarget") == "AirDrop",
                   let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: urls) {
                    dropService = service
                    service.perform(withItems: urls)
                } else {
                    (NSApp.delegate as? AppDelegate)?.createIslandShelf(urls, reuse: UserDefaults.standard.string(forKey: "shelf.notchIsland.dropTarget") == "CurrentShelf")
                }
                setExpanded(false)
            }
        }
        return true
    }
    func hide() {
        if facePresentation { ShelfFaceAssist.shared.cancel() }
        #if DROPSHELF_ACTIVITY_TESTING
        simulation = nil
        #endif
        dropGeneration = UUID(); loadingDrop = false
        tickTimer?.invalidate(); tickTimer = nil; animationTimer?.invalidate(); animationTimer = nil; frameGoal = nil
        panel?.orderOut(nil); panel?.contentView = nil; panel = nil; fileDragHighlight = false; fileDropActive = false; expanded = false; activity = .idle; fullscreenDetected = false; nextFullscreenCheck = .distantPast
        systemMedia.stop(); media = nil; artwork = nil; mediaStatus = ""; clearMedia(); timerEnd = nil; timerPausedRemaining = nil; timerFinished = false; batteryAlert = false
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver); self.screenObserver = nil }
        hoverSince = nil; pressSince = nil; consumedHold = false; previousMouseDown = false; suppressedUntilExit = false; pointerInteraction = false; openedAt = .distantPast; lastInside = .distantPast; manualOpenUntil = .distantPast; activity = .idle
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; workspaceObservers.removeAll()
        stopNetworkMonitor(); bluetoothDevices = nil; lastBluetoothCheck = .distantPast
        downloads.stop(); downloadEntries = []; resetVPN(); screenshotMonitor.stop(); screenshotURL = nil; screenshotPreview = nil; accessoryRequest = UUID(); accessoryBattery = nil; cleaningRemaining = 0; IslandCalendar.shared.clear(); focusState = nil; lastFocusCheck = .distantPast; lastCalendarCheck = .distantPast; lastScreenshotCheck = .distantPast
        temporary = nil; alertUntil = .distantPast; mediaVisibility.receive(nil, now: Date()); sourceAlive = false; mediaVisible = false
        volumeControls = false; volumeUntil = .distantPast; previousVolume = nil; previousVolumeDevice = nil; dropService = nil; powerState = IslandPowerState()
    }
}

private enum IslandAudioVolume {
    static func device() -> AudioDeviceID? {
        var d = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0,nil,&size,&d) == noErr && d != 0 ? d : nil
    }
    static func address(_ element: UInt32) -> AudioObjectPropertyAddress { .init(mSelector:kAudioDevicePropertyVolumeScalar,mScope:kAudioDevicePropertyScopeOutput,mElement:element) }
    static func read() -> Double? {
        guard let d = device() else { return nil }; var values = [Double]()
        for element: UInt32 in [0,1,2] { var a = address(element), v: Float32 = 0, n = UInt32(MemoryLayout<Float32>.size); if AudioObjectGetPropertyData(d,&a,0,nil,&n,&v) == noErr { if element == 0 { return Double(v) }; values.append(Double(v)) } }
        return values.isEmpty ? nil : values.reduce(0,+)/Double(values.count)
    }
    static func write(_ value: Double) -> Bool {
        guard let d = device(), value.isFinite else { return false }; var changed = false
        for element: UInt32 in [0,1,2] { var a = address(element), writable = DarwinBoolean(false), v = Float32(min(1,max(0,value))); if AudioObjectIsPropertySettable(d,&a,&writable) == noErr && writable.boolValue && AudioObjectSetPropertyData(d,&a,0,nil,UInt32(MemoryLayout<Float32>.size),&v) == noErr { if element == 0 { return true }; changed = true } }
        return changed
    }
}

@MainActor private struct NotchIslandView: View {
    @ObservedObject var island: NotchIsland
    @State private var dropTarget = false
    @State private var seekValue: Double?
    private var headerGesture: some Gesture { DragGesture(minimumDistance: 18).onEnded { value in island.headerSwipe(dx: Double(value.translation.width), dy: Double(value.translation.height)) } }
    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                if island.notchInset > 0 {
                    if !island.displayExpanded && island.activity != .idle {
                        Button { island.compactClick() } label: {
                            let centerWidth = min(island.notchWidth, geo.size.width)
                            let wing = max(0, (geo.size.width - centerWidth) / 2)
                            let safeWing = CGFloat(IslandLayout.wingContentWidth(total: Double(geo.size.width), notch: Double(centerWidth)))
                            HStack(spacing: 0) {
                                compactLeading.frame(width: safeWing).frame(width: wing, height: island.notchInset).clipped().opacity(safeWing >= 18 ? 1 : 0)
                                Color.clear.frame(width: centerWidth)
                                compactTrailing.lineLimit(1).minimumScaleFactor(0.75).frame(width: safeWing).frame(width: wing, height: island.notchInset).clipped().opacity(safeWing >= 18 ? 1 : 0)
                            }.frame(height:island.notchInset).contentShape(Rectangle())
                        }.buttonStyle(.plain).simultaneousGesture(headerGesture).accessibilityLabel(island.canOpenPlaybackSource && island.activity == .media ? "Open playback app" : "Expand Dynamic Island")
                    } else {
                        Color.clear.frame(height:island.notchInset)
                            .contentShape(Rectangle())
                            .onTapGesture { island.headerClick() }.simultaneousGesture(headerGesture)
                    }
                }
                if island.displayExpanded {
                    if island.notchInset == 0 {
                        Button { island.headerClick() } label: { Capsule().fill(Color.white.opacity(0.28)).frame(width: 30, height: 3).frame(maxWidth: .infinity).frame(height: 14).contentShape(Rectangle()) }
                            .buttonStyle(.plain).simultaneousGesture(headerGesture).accessibilityLabel("Collapse Dynamic Island")
                    }
                    VStack(spacing: 8) {
                        switch island.activity {
                        case .faceID: ShelfFaceIDContent(service: .shared)
                        case .recording:
                            if let run = island.simulation { HStack { Circle().fill(.red).frame(width:8,height:8); Text(run.scenario == .countdown ? "Countdown" : "Recording · TEST"); Spacer(); Text(testRecordingTime(run)); testStopButton } }
                            else if #available(macOS 15.0, *) { IslandRecordingControls(recorder: .shared) }
                        case .timer: timerContent
                        case .battery: batteryContent
                        case .volume: volumeContent
                        case .bluetooth, .network, .device, .calendar, .focus, .workflow, .session: temporaryContent
                        case .screenshot: screenshotContent
                        case .vpn: HStack { Image(systemName:"lock.shield.fill").foregroundStyle(.blue); Text("VPN connected"); Spacer(); if island.simulation != nil { testStopButton } else { Text("Active").foregroundStyle(.secondary) } }
                        case .download: HStack { Image(systemName:"arrow.down.circle.fill").foregroundStyle(.blue); VStack(alignment:.leading) { Text(island.downloadText).lineLimit(1); Text("Observed data · " + island.downloadBytes).font(.caption).foregroundStyle(.secondary) }; Spacer(); ProgressView().controlSize(.small) }
                        case .cleaning: HStack { Image(systemName:"keyboard").foregroundStyle(.orange); Text("Keyboard cleaning"); Spacer(); Text("Locked").foregroundStyle(.secondary); if island.simulation != nil { testStopButton } else { Button("Unlock") { KeyboardCleaningController.shared.stop() }.buttonStyle(.plain) } }
                        case .processing: HStack { Image(systemName:"gearshape.2"); Text("Processing"); Spacer(); ProgressView(value:island.displayProgress).frame(width:65); Text("\(Int(island.displayProgress*100))%").monospacedDigit() }
                        case .media, .localVideo: mediaContent
                        case .idle: shortcuts
                        }
                    }.padding(.horizontal,14).padding(.vertical,4)
                    // Use final layout width while the outer window animates. Controls do not reflow on each frame.
                    .frame(width: max(1, island.targetContentWidth))
                    .frame(width: geo.size.width, alignment: .center)
                    .clipped()
                } else if island.notchInset == 0 {
                    Button { island.compactClick() } label: { HStack(spacing:8) { compactLeading; if island.activity != .media && island.activity != .localVideo { Text(compactTitle).lineLimit(1) }; Spacer(minLength:0); compactTrailing }.padding(.horizontal,10).frame(height:28).contentShape(Rectangle()) }.buttonStyle(.plain).simultaneousGesture(headerGesture)
                }
            }.frame(width: geo.size.width, height: geo.size.height, alignment:.top)
            .background(Color.black, in: IslandShape(attached:island.notchInset>0, radius:island.shapeRadius))
            .clipShape(IslandShape(attached:island.notchInset>0, radius:island.shapeRadius))
             .overlay { if island.simulation != nil { IslandShape(attached:island.notchInset>0,radius:island.shapeRadius).stroke(Color.orange.opacity(0.8),lineWidth:1).mask { Rectangle().padding(.top, island.notchInset > 0 ? 1 : 0) }.allowsHitTesting(false) } else if (dropTarget || island.fileDragHighlight) && island.flag("dropEnabled") && UserDefaults.standard.string(forKey: "shelf.notchIsland.dropHighlight") != "No Highlighting" { IslandShape(attached:island.notchInset>0,radius:island.shapeRadius).stroke(Color.accentColor,lineWidth:2).mask { Rectangle().padding(.top, island.notchInset > 0 ? 2 : 0) }.allowsHitTesting(false) }
                else if island.flag("stroke", default: false) { IslandShape(attached:island.notchInset>0,radius:island.shapeRadius).stroke(island.strokeTint.opacity(island.number("strokeOpacity", fallback: 0.35, range: 0...1)), lineWidth: 1).mask { Rectangle().padding(.top, island.notchInset > 0 ? 1 : 0) }.allowsHitTesting(false) } }
            .contentShape(Rectangle())
            .onDrop(of:island.activity != .faceID && island.simulation == nil && island.flag("dropEnabled") ? [UTType.fileURL] : [],isTargeted:$dropTarget,perform:island.acceptDrop)
            .contextMenu {
                Button(island.expanded ? "Collapse Island" : "Expand Island") { island.setExpanded(!island.expanded) }
                if island.simulation != nil { testStopButton }
                else { Button("New Shelf") { (NSApp.delegate as? AppDelegate)?.createIslandShelf([]); island.setExpanded(false) }
                Button("Clipboard Shelf") { (NSApp.delegate as? AppDelegate)?.openIslandClipboard(); island.setExpanded(false) }
                if #available(macOS 15.0, *) {
                    Button("Capture Studio…") { ShelfScreenRecorder.shared.openLauncher(); island.setExpanded(false) }
                } }
            }

        }.font(.system(size:12)).foregroundStyle(.white).environment(\.colorScheme,.dark)
    }
    private var compactTitle: String {
        switch island.activity { case .faceID:return "Face ID"; case .recording:return "Recording"; case .timer:return "Timer"; case .battery:return island.powerTitle; case .media,.localVideo:return island.displayMediaURL?.deletingPathExtension().lastPathComponent ?? island.displayMedia?.title ?? "Media"; case .volume:return "Volume"; case .idle:return "DropShelf"; case .cleaning:return "Keyboard cleaning"; case .processing:return "Processing"; case .download:return "Downloads"; case .vpn:return "VPN"; case .bluetooth,.network,.device,.calendar,.focus,.workflow,.session,.screenshot:return island.displayAlertTitle }
    }
    @ViewBuilder private var compactLeading: some View {
        switch island.activity {
        case .faceID: Image(systemName:"faceid").foregroundStyle(.green)
        case .recording: Circle().fill(.red).frame(width:8,height:8)
        case .timer: Image(systemName:"timer").foregroundStyle(.orange)
        case .battery: Image(systemName:island.powerIcon).foregroundStyle(island.powerColor)
        case .volume: Image(systemName: (island.displayVolume ?? 0) == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
        case .media,.localVideo: if island.flag("compactArtwork") { artwork(size:20) } else { Image(systemName:"music.note") }
        case .bluetooth: Image(systemName:"headphones").foregroundStyle(.blue)
        case .network: Image(systemName:"wifi").foregroundStyle(.blue)
        case .device: Image(systemName:"externaldrive").foregroundStyle(.green)
        case .calendar: Image(systemName:"calendar").foregroundStyle(.blue)
        case .focus: Image(systemName:"moon.fill").foregroundStyle(.purple)
        case .workflow: Image(systemName:"checkmark.circle.fill").foregroundStyle(.green)
        case .session: Image(systemName:"lock.open.fill")
        case .screenshot: Image(systemName:"camera.viewfinder").foregroundStyle(.blue)
        case .cleaning: Image(systemName:"keyboard").foregroundStyle(.orange)
        case .vpn: Image(systemName:"lock.shield.fill").foregroundStyle(.blue)
        case .download: Image(systemName:"arrow.down.circle.fill").foregroundStyle(.blue)
        case .processing: Image(systemName:"gearshape.2").foregroundStyle(.blue)
        case .idle: Image(systemName:"tray")
        }
    }
    @ViewBuilder private var compactTrailing: some View {
        switch island.activity {
        case .faceID: Image(systemName: ShelfFaceAssist.shared.phase == .success ? "checkmark" : "xmark").foregroundStyle(ShelfFaceAssist.shared.phase == .success ? Color.green : Color.red)
        case .recording:
            if let run = island.simulation { if run.scenario == .countdown || island.flag("recordingTimer") { Text(testRecordingTime(run)).font(.system(size:9)).monospacedDigit() } }
            else if #available(macOS 15.0, *) { IslandRecordingTime(recorder:.shared, showTimer: island.flag("recordingTimer")).font(.system(size:9)) }
        case .timer:
            TimelineView(.periodic(from:.now,by:1)) { c in Text(island.simulation.map { $0.scenario == .timerDone ? "Done" : clock($0.remaining(at:c.date)) } ?? (island.remainingTimer(at:c.date).map { clock($0) } ?? "Done")).font(.system(size:9)).monospacedDigit() }
        case .battery: Text(island.displayBattery.map { "\($0)%" } ?? "—").font(.system(size:10)).foregroundStyle(island.powerColor)
        case .volume: volumeIndicator
        case .media,.localVideo: if island.flag("compactMediaIndicator") { playbackIndicator }
        case .bluetooth:
            if island.flag("bluetoothBattery", default: false), let level = island.displayAccessory {
                if island.flag("bluetoothBatteryRing", default: false) { ZStack { Circle().stroke(Color.gray.opacity(0.4),lineWidth:2); Circle().trim(from:0,to:CGFloat(level)/100).stroke(level <= 20 ? Color.red : Color.green,lineWidth:2).rotationEffect(.degrees(-90)); Text("\(level)").font(.system(size:8,weight:.medium)) }.frame(width:21,height:21) }
                else { Text("\(level)%").font(.system(size:10)).foregroundStyle(level <= 20 ? Color.red : Color.green) }
            } else if island.flag("bluetoothDetailed", default: false) { Text(island.displayAlertDetail).font(.system(size:8)).lineLimit(1) } else { Image(systemName:"checkmark").foregroundStyle(.green) }
        case .network: if island.notchInset > 0 { Text(island.displayAlertTitle.lowercased().contains("disconnect") || island.displayAlertTitle.lowercased().contains("offline") ? "Offline" : "Online").font(.system(size:10,weight:.medium)) } else { Image(systemName:"checkmark.circle").foregroundStyle(.secondary) }
        case .device: if island.notchInset > 0 { Text("Drive").font(.system(size:10,weight:.medium)) } else { Image(systemName:"checkmark.circle").foregroundStyle(.secondary) }
        case .focus: if !island.flag("focusIconOnly", default: false) { Text(island.displayAlertTitle == "Focus on" ? "On" : "Off").foregroundStyle(.purple).font(.system(size:10)) }
        case .calendar,.workflow,.session,.screenshot:
            if island.notchInset > 0 { Text(IslandLayout.compactLabel(island.activity)).font(.system(size:10,weight:.medium)) } else { Image(systemName:"chevron.down").foregroundStyle(.secondary) }
        case .cleaning: Image(systemName: "lock.fill").font(.system(size:9)).foregroundStyle(.orange)
        case .vpn: Text("VPN").font(.system(size:10,weight:.medium)).foregroundStyle(.blue)
        case .download: Text(island.downloadBytes).font(.system(size:9)).lineLimit(1)
        case .processing: Text("\(Int(island.displayProgress*100))%").font(.system(size:9)).monospacedDigit()
        case .idle: Image(systemName:"chevron.down")
        }
    }
    private func shortcutSlot<Content: View>(_ visible: Bool, @ViewBuilder content: () -> Content) -> some View {
        content().frame(maxWidth: .infinity).frame(height: 34).opacity(visible ? 1 : 0)
            .allowsHitTesting(visible).accessibilityHidden(!visible)
    }
    private var shortcuts: some View {
        HStack(spacing: 0) {
            shortcutSlot(island.flag("shortcutShelf")) { Button { (NSApp.delegate as? AppDelegate)?.createIslandShelf([]); island.setExpanded(false) } label: { Image(systemName:"tray.and.arrow.down").font(.title3) }.accessibilityLabel("New shelf").help("New shelf or drop files here") }
            shortcutSlot(island.flag("shortcutClipboard")) { Button { (NSApp.delegate as? AppDelegate)?.openIslandClipboard(); island.setExpanded(false) } label: { Image(systemName:"list.clipboard").font(.title3) }.accessibilityLabel("Clipboard shelf") }
            shortcutSlot(island.flag("shortcutTimer") && island.flag("timerEnabled")) { timerMenu }
            shortcutSlot(island.flag("shortcutCalendar") && island.flag("calendarEnabled", default: false)) { Button { island.showCalendar() } label: { Image(systemName:"calendar").font(.title3) }.accessibilityLabel("Upcoming calendar events") }
            shortcutSlot(island.flag("shortcutCapture")) {
                if #available(macOS 15.0, *) { Button { ShelfScreenRecorder.shared.openLauncher(); island.setExpanded(false) } label: { Image(systemName:"record.circle").foregroundStyle(.red).font(.title3) }.accessibilityLabel("Capture Studio") }
                else { Color.clear.accessibilityHidden(true) }
            }
        }.buttonStyle(.plain).frame(maxWidth:.infinity,minHeight:34)
    }
    private var timerMenu: some View {
        Menu { ForEach([1,5,10,15,25,45,60],id:\.self) { m in Button("\(m) min") { island.startTimer(minutes:m) } } } label: { Image(systemName:"timer").font(.title3) }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Start timer")
    }
    @ViewBuilder private var timerContent: some View {
        if let run = island.simulation { HStack { Image(systemName:"timer").foregroundStyle(.orange); Text(run.scenario == .timerDone ? "Timer finished" : clock(run.remaining(at: Date()))).monospacedDigit(); Spacer(); testStopButton } }
        else { HStack { Image(systemName:"timer").foregroundStyle(.orange); TimelineView(.periodic(from:.now,by:1)) { c in Text(island.remainingTimer(at:c.date).map { clock($0) } ?? "Timer finished").font(.title3.monospacedDigit()) }; Spacer(); if !island.timerFinished { Button { island.toggleTimerPause() } label: { Image(systemName:island.timerPausedRemaining == nil ? "pause.fill" : "play.fill") }.accessibilityLabel(island.timerPausedRemaining == nil ? "Pause timer" : "Resume timer") }; Button(island.timerFinished ? "Dismiss" : "Cancel") { island.cancelTimer() }.buttonStyle(.bordered) } }
    }
    private var batteryContent: some View {
        HStack { Image(systemName:island.powerIcon).foregroundStyle(island.powerColor).font(.title2); VStack(alignment: .leading, spacing: 3) { Text(island.powerTitle); if island.detailedBattery { Text(island.displayPowerEvent == .low ? "Connect power when available" : (island.displayPowerEvent == .full ? "Charge target reached" : "Power source changed")).font(.caption).foregroundStyle(.secondary) } }; Spacer(); Text(island.displayBattery.map { "\($0)%" } ?? "—").monospacedDigit().foregroundStyle(island.powerColor) }
    }
    private var temporaryContent: some View {
        HStack(spacing: 8) { compactLeading; VStack(alignment: .leading, spacing: 2) { Text(island.displayAlertTitle).fontWeight(.semibold); Text(island.displayAlertDetail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }; Spacer(minLength: 0); if island.activity == .bluetooth, island.flag("bluetoothBattery", default: false), let level = island.displayAccessory { Text("\(level)%").foregroundStyle(level <= 20 ? Color.red : Color.green).monospacedDigit() } }
    }
    @ViewBuilder private var screenshotContent: some View {
        if island.simulation != nil { VStack { RoundedRectangle(cornerRadius:6).fill(Color.blue.opacity(0.35)).frame(height:60).overlay { Image(systemName:"photo").font(.title2) }; HStack { Text("Sample screenshot"); Spacer(); testStopButton } } }
        else { VStack(spacing: 5) {
            if let image = island.screenshotPreview { Image(nsImage: image).resizable().scaledToFit().frame(height: 60).clipShape(RoundedRectangle(cornerRadius: 6)) }
            HStack(spacing: 12) { Button("Open") { island.openScreenshot() }; Button("To Shelf") { island.collectScreenshot() }; Button { island.clearAlert() } label: { Image(systemName: "xmark") }.accessibilityLabel("Dismiss screenshot") }.buttonStyle(.plain)
        } }
    }
    private var volumeIndicator: some View {
        let level = IslandLayout.volumeFraction(island.displayVolume)
        let percent = "\(Int((level * 100).rounded()))%"
        return HStack(spacing: 3) {
            if island.volumeStyle != "Percent" {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18))
                    Capsule().fill(island.volumeTint).frame(width: CGFloat(level) * (island.volumeStyle == "Bar + percent" ? 25 : 43))
                }.frame(width: island.volumeStyle == "Bar + percent" ? 25 : 43, height: 4)
            }
            if island.volumeStyle != "Bar" { Text(percent).font(.system(size: 9, weight: .semibold)).monospacedDigit().foregroundStyle(island.volumeTint).fixedSize() }
        }.accessibilityLabel("Volume \(percent)")
    }
    private var volumeContent: some View {
        HStack(spacing: 10) {
            Image(systemName: (island.displayVolume ?? 0) <= 0 ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 24)
            Slider(value:Binding(get:{island.displayVolume ?? 0},set:island.setVolume),in:0...1).controlSize(.small).tint(island.volumeTint)
            Text("\(Int((IslandLayout.volumeFraction(island.displayVolume)*100).rounded()))%").monospacedDigit().foregroundStyle(island.volumeTint).frame(width: 40, alignment: .trailing)
        }
    }
    private var playbackIndicator: some View {
        IslandPlaybackBars(playing: island.displayMediaURL == nil ? island.displayMedia?.playing == true : island.player.rate > 0,
                           animated: island.flag("animateIndicator") && island.motion != .minimal,
                           tint: island.simulation != nil ? .purple : (island.displayMediaURL == nil ? island.artworkTint : .white)).frame(width:20,height:16).accessibilityLabel("Playback activity")
    }
    private func artwork(size: CGFloat) -> some View {
        ZStack {
            Group { if let art = island.artwork, island.displayMediaURL == nil, island.simulation == nil { Image(nsImage:art).resizable().scaledToFill() } else { ZStack { if island.simulation != nil { LinearGradient(colors:[.indigo,.purple],startPoint:.topLeading,endPoint:.bottomTrailing) } else { Color.white.opacity(0.12) }; Image(systemName:"music.note").foregroundStyle(.white.opacity(0.75)) } } }
                .id(island.favoriteKey ?? "idle").transition(.opacity)
        }.frame(width:size,height:size).clipShape(RoundedRectangle(cornerRadius:size/6))
            .animation(island.motion == .minimal ? nil : .easeInOut(duration: 0.18), value: island.favoriteKey)
    }
    private var mediaContent: some View {
        VStack(spacing:4) {
            if island.activity == .localVideo {
                if island.simulation != nil { RoundedRectangle(cornerRadius:8).fill(LinearGradient(colors:[.indigo,.blue,.black], startPoint:.topLeading,endPoint:.bottomTrailing)).frame(height:118).overlay { Label("Sample video · TEST", systemImage: island.displayMedia?.playing == true ? "play.rectangle.fill" : "pause.rectangle.fill") } }
                else { VideoPlayer(player:island.player).frame(height:118).clipShape(RoundedRectangle(cornerRadius:8)) }
            }
            Button { island.openPlaybackSource() } label: {
                HStack(spacing:8) {
                    artwork(size:36)
                    VStack(alignment:.leading,spacing:2) { Text(island.displayMediaURL?.deletingPathExtension().lastPathComponent ?? island.displayMedia?.title ?? "Media").font(.system(size:12,weight:.semibold)).lineLimit(1); Text(island.displayMediaURL != nil ? "Local media" : (island.displayMedia?.artist.isEmpty == false ? island.displayMedia?.artist ?? "" : "System Now Playing")).font(.caption).foregroundStyle(.secondary).lineLimit(1) }.frame(maxWidth: .infinity, alignment: .leading)
                    playbackIndicator.frame(width: 24)
                }.frame(height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).allowsHitTesting(island.canOpenPlaybackSource).help(island.canOpenPlaybackSource ? "Open playback app" : "Local media")
            TimelineView(.periodic(from:.now,by:0.5)) { c in
                let local = island.displayMediaURL != nil
                let rawDuration = local ? (island.player.currentItem?.duration.seconds ?? 0) : (island.displayMedia?.duration ?? 0)
                let duration = rawDuration.isFinite ? max(0,rawDuration) : 0
                let rawElapsed = local ? island.player.currentTime().seconds : (island.displayMedia?.elapsed(at:c.date) ?? 0)
                let elapsed = rawElapsed.isFinite ? max(0,rawElapsed) : 0
                let playing = local ? island.player.timeControlStatus != .paused : island.displayMedia?.playing == true
                VStack(spacing: 4) {
                HStack(spacing:5) { Text(clock(elapsed)).monospacedDigit().font(.system(size:9)).frame(width: 34, alignment: .leading); if duration > 0 { Slider(value:Binding(get:{min(duration,max(0,seekValue ?? elapsed))},set:{seekValue=$0}),in:0...duration,onEditingChanged:{editing in if !editing, let v=seekValue { if local { island.seek(by:v-elapsed) } else { island.seekExternal(v) }; seekValue=nil } }).controlSize(.mini).tint(.white) } else { Spacer() }; Text(clock(duration)).monospacedDigit().font(.system(size:9)).frame(width: 34, alignment: .trailing) }.frame(height: 16)
                // Equal side rails keep play/pause exactly at the center for every option combination.
                HStack(spacing: 0) {
                    HStack(spacing: 0) {
                        if island.flag("showFavorite", default: false) { Button { island.toggleFavorite() } label: { Image(systemName: island.isFavorite ? "star.fill" : "star").foregroundStyle(island.isFavorite ? Color.yellow : Color.secondary) }.accessibilityLabel("DropShelf local favorite").frame(width: 26) }
                        if local { Button { island.clearMedia() } label: { Image(systemName:"stop.fill") }.accessibilityLabel("Stop local media").frame(width: 26) }
                    }.frame(width: 56, alignment: .leading)
                    HStack(spacing: 0) {
                        Button { island.control("previous") } label: { Image(systemName:local ? "gobackward.10" : "backward.fill").frame(maxWidth: .infinity, minHeight: 26) }.accessibilityLabel("Previous")
                        Button { island.control("toggle") } label: { Image(systemName:playing ? "pause.fill" : "play.fill").font(.title2).frame(maxWidth: .infinity, minHeight: 26) }.accessibilityLabel(playing ? "Pause" : "Play")
                        Button { island.control("next") } label: { Image(systemName:local ? "goforward.10" : "forward.fill").frame(maxWidth: .infinity, minHeight: 26) }.accessibilityLabel("Next")
                    }.frame(maxWidth: .infinity)
                    HStack(spacing: 0) {
                        if island.displayVolume != nil && island.flag("showVolumeControl") { Button { island.toggleVolumeControls() } label: { Image(systemName:"speaker.wave.2") }.accessibilityLabel("System volume").frame(width: 26) }
                        if island.flag("showOutput", default: false) {
                            if island.simulation != nil { Image(systemName:"airplayaudio").foregroundStyle(.secondary).help("Sample output control; no device changes").frame(width: 30) }
                            else { Menu { ForEach(island.outputs) { device in Button(device.name) { island.selectOutput(device.id) } }; Button("Refresh devices") { island.refreshOutputs() } } label: { Image(systemName:"airplayaudio") }.menuStyle(.borderlessButton).frame(width: 30).accessibilityLabel("Audio output") }
                        }
                    }.frame(width: 56, alignment: .trailing)
                }.buttonStyle(.plain).frame(height: 26)
                }
            }
            if island.volumeControls, let value = island.displayVolume { Slider(value:Binding(get:{island.displayVolume ?? value},set:island.setVolume),in:0...1).controlSize(.mini).tint(island.volumeTint).frame(height: 18) }
        }
    }
    private func testRecordingTime(_ run: IslandTestRun) -> String {
        let elapsed = max(0, Date().timeIntervalSince(run.started))
        return run.scenario == .countdown && elapsed < 3 ? String(max(1,3-Int(elapsed))) : clock(run.scenario == .countdown ? max(0,elapsed-3) : 10+elapsed)
    }
    @ViewBuilder private var testStopButton: some View {
        #if DROPSHELF_ACTIVITY_TESTING
        Button("Stop test") { island.endSimulation() }.buttonStyle(.bordered)
        #else
        EmptyView()
        #endif
    }
    private func clock(_ n:Double)->String { guard n.isFinite else {return "0:00"};let s=Int(min(1e9,max(0,n)));return String(format:"%d:%02d",s/60,s%60) }
}
@available(macOS 15.0, *) @MainActor private struct IslandRecordingTime: View {
    @ObservedObject var recorder: ShelfScreenRecorder
    var showTimer = true
    var body: some View {
        if recorder.countdownRemaining > 0 { Text("\(recorder.countdownRemaining)").monospacedDigit().foregroundStyle(.red) }
        else if showTimer { TimelineView(.periodic(from:.now,by:1)) { c in let t=recorder.elapsed(at:c.date); Text(String(format:"%02d:%02d",t/60,t%60)).monospacedDigit() } }
    }
}
@available(macOS 15.0, *) @MainActor private struct IslandRecordingControls: View {
    @ObservedObject var recorder: ShelfScreenRecorder
    var body: some View {
        HStack(spacing:10) {
            Circle().fill(.red).frame(width:8,height:8)
            IslandRecordingTime(recorder:recorder).font(.title3)
            Spacer(minLength: 0)
            if recorder.countdownRemaining > 0 {
                Button("Cancel") { recorder.cancelCountdown() }
            } else {
                Button { recorder.togglePause() } label: { Image(systemName: recorder.paused ? "play.fill" : "pause.fill") }
                    .accessibilityLabel(recorder.paused ? "Resume recording" : "Pause recording").disabled(!recorder.recording || recorder.transitioning)
                Button { Task { await recorder.stop() } } label: { Image(systemName: "stop.fill").foregroundStyle(.red) }
                    .accessibilityLabel("Stop and save recording").disabled(!recorder.recording || recorder.transitioning)
            }
        }.buttonStyle(.bordered)
    }
}
// Decorative playback animation, not a microphone or audio-spectrum measurement.
@MainActor private struct IslandPlaybackBars: NSViewRepresentable {
    let playing: Bool
    let animated: Bool
    let tint: Color
    func makeNSView(context: Context) -> IslandBarView { IslandBarView(frame: .zero) }
    func updateNSView(_ view: IslandBarView, context: Context) { view.configure(playing: playing, animated: animated, color: NSColor(tint)) }
    static func dismantleNSView(_ view: IslandBarView, coordinator: ()) { view.stop() }
}
@MainActor private final class IslandBarView: NSView {
    private let bars = (0..<5).map { _ in CALayer() }
    private var running = false
    override init(frame: NSRect) {
        super.init(frame: frame); wantsLayer = true
        for bar in bars { bar.cornerRadius = 1; layer?.addSublayer(bar) }
    }
    required init?(coder: NSCoder) { return nil }
    override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() { bar.bounds = CGRect(x: 0, y: 0, width: 2, height: 14); bar.position = CGPoint(x: bounds.midX + CGFloat(i-2)*4, y: bounds.midY) }
        CATransaction.commit()
    }
    func stop() { bars.forEach { $0.removeAllAnimations() }; running = false }
    func configure(playing: Bool, animated: Bool, color: NSColor) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() { bar.backgroundColor = color.cgColor; bar.transform = CATransform3DMakeScale(1, playing ? CGFloat([0.45,0.75,1.0,0.64,0.4][i]) : 0.22, 1) }
        CATransaction.commit()
        let active = playing && animated
        if active == running { return }; stop()
        if active { for (i, bar) in bars.enumerated() { let a = CAKeyframeAnimation(keyPath: "transform.scale.y"); a.values = [0.25, 0.85, 0.4, 1.0, 0.25]; a.duration = 0.75 + Double(i)*0.11; a.repeatCount = .infinity; a.beginTime = CACurrentMediaTime() + Double(i)*0.09; a.calculationMode = .linear; bar.add(a, forKey: "playback") }; running = true }
    }
}
struct IslandShape: Shape {
    var attached: Bool; var radius: CGFloat
    var animatableData: CGFloat { get {radius} set {radius=newValue} }
    func path(in rect:CGRect)->Path {
        if !attached {return RoundedRectangle(cornerRadius:min(radius,rect.height/2),style:.continuous).path(in:rect)}
        let r=min(radius,rect.height/2,rect.width/4), shoulder=min(7,r/2)
        var p=Path(); p.move(to:.zero); p.addLine(to:CGPoint(x:rect.maxX,y:0)); p.addQuadCurve(to:CGPoint(x:rect.maxX-shoulder,y:shoulder),control:CGPoint(x:rect.maxX-shoulder,y:0)); p.addLine(to:CGPoint(x:rect.maxX-shoulder,y:rect.maxY-r)); p.addQuadCurve(to:CGPoint(x:rect.maxX-shoulder-r,y:rect.maxY),control:CGPoint(x:rect.maxX-shoulder,y:rect.maxY)); p.addLine(to:CGPoint(x:shoulder+r,y:rect.maxY)); p.addQuadCurve(to:CGPoint(x:shoulder,y:rect.maxY-r),control:CGPoint(x:shoulder,y:rect.maxY)); p.addLine(to:CGPoint(x:shoulder,y:shoulder)); p.addQuadCurve(to:.zero,control:CGPoint(x:shoulder,y:0));p.closeSubpath();return p
    }
}
