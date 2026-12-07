import AppKit
import SwiftUI
import ScreenCaptureKit
import AVFoundation
import UniformTypeIdentifiers
import CoreVideo

@available(macOS 15.0, *)
@MainActor final class ShelfScreenRecorder: NSObject, ObservableObject, SCRecordingOutputDelegate, SCStreamDelegate {
    // Status/menu checks must not instantiate the capture subsystem.
    private static var instance: ShelfScreenRecorder?
    static var existing: ShelfScreenRecorder? { instance }
    static var shared: ShelfScreenRecorder {
        if let instance { return instance }
        let recorder = ShelfScreenRecorder()
        instance = recorder
        return recorder
    }
    // ScreenCaptureKit copies this CF object during stream initialization.
    // Keep a strong, process-lifetime reference rather than passing a temporary
    // CGColor whose lifetime may end before the framework copies it.
    private static let streamBackgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    static func makeStreamConfiguration() -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.backgroundColor = streamBackgroundColor
        return configuration
    }
    @Published private(set) var busy = false
    @Published private(set) var recording = false
    @Published private(set) var status = "Ready"
    private var stream: SCStream?
    private let recordingShade = ShelfRecordingShade()
    private var startupProbe: ShelfRecordingFrameProbe?
    private let startupQueue = DispatchQueue(label: "DropShelf.recording.firstFrame")
    private var startupWatchdog: Task<Void, Never>?
    private var generation = UUID()
    private var failing = false
    private var finishing = false
    private var displayObserver: NSObjectProtocol?
    private var speech: CaptureSpeech?
    private var captionPanel: NSPanel?
    private var output: SCRecordingOutput?
    private var takeCodec: AVVideoCodecType = .h264
    private var cameraSession: AVCaptureSession?
    private var cameraPanel: NSPanel?
    private var cameraCompositor: ShelfCameraCompositor?
    private var cameraFollow: Task<Void, Never>?
    private var cameraPreviewLayer: AVCaptureVideoPreviewLayer?
    private let cameraQueue = DispatchQueue(label: "DropShelf.camera.session")
    var cameraVerificationConflict: Bool { busy || recording || cameraSession != nil || countdownRemaining > 0 }
    private var skipCameraForTake = false
    private var controls: NSPanel?
    private var destination: URL?
    private var stopping = false
    @Published private(set) var countdownRemaining = 0
    private var countdownCancelled = false
    nonisolated static func countdownDuration(enabled: Bool, stored: Int?) -> Int {
        guard enabled else { return 0 }
        guard let stored, [0, 3, 5, 10].contains(stored) else { return 3 }
        return stored
    }
    func cancelCountdown() { if countdownRemaining > 0 { countdownCancelled = true } }
    private var finishAction = "save"
    @Published private(set) var paused = false
    @Published private(set) var transitioning = false
    @Published private(set) var accumulated: TimeInterval = 0
    @Published private(set) var lastRecording: URL?
    private var segments: [URL] = []
    private var segmentURL: URL?
    private var pausing = false
    func elapsed(at date: Date) -> Int { max(0, Int(accumulated + (startedAt.map { date.timeIntervalSince($0) } ?? 0))) }
    nonisolated static func timerText(_ seconds: Int) -> String {
        let seconds = max(0, seconds)
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60) : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
    func editLastRecording() {
        guard ShelfReleasePolicy.videoEditor else { return }
        if let lastRecording { ShelfSilenceEditor.open(lastRecording); return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.movie]; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { ShelfSilenceEditor.open(url) }
    }
    // Retain the asynchronous chooser until its completion. Do not enter a
    // nested AppKit modal loop from a SwiftUI settings button.
    private var videoPicker: NSOpenPanel?
    func openVideoEditor() {
        guard ShelfReleasePolicy.videoEditor, !busy else { return }
        if let videoPicker { videoPicker.makeKeyAndOrderFront(nil); return }
        let panel = NSOpenPanel()
        panel.title = "Edit Video"
        panel.prompt = "Open"
        panel.allowedContentTypes = [.movie, .image]
        panel.message = "Select one or more videos and optional images. A video is required to establish the project canvas."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let lastRecording { panel.directoryURL = lastRecording.deletingLastPathComponent() }
        videoPicker = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self, let chooser = self.videoPicker else { return }
                let urls = response == .OK ? chooser.urls : []
                self.videoPicker = nil
                guard !urls.isEmpty, !self.busy else { return }
                ShelfTrimWindow.open(urls) { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
            }
        }
    }
    func recoverSegments() {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.movie]; panel.allowsMultipleSelection = true
        panel.message = "Select finalized recording segments. They will be joined in creation-date order (then filename); originals are preserved."
        if panel.runModal() != .OK { return }
        let selected: [URL] = ShelfCorePolicy.recordingOrder(panel.urls)
        guard !selected.isEmpty else { return }
        let save = NSSavePanel(); save.allowedContentTypes = [.mpeg4Movie]; save.nameFieldStringValue = "Recovered Recording.mp4"
        guard save.runModal() == .OK, let output = save.url else { return }
        busy = true; status = "Recovering selected recording segments…"
        Task { @MainActor in
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) { let parts = try await ShelfRecordingEditor.fullParts(selected); try await ShelfRecordingEditor.export(parts, to: output) }.value
                lastRecording = output; status = "Recovered: \(output.lastPathComponent)"; NSWorkspace.shared.activateFileViewerSelecting([output])
            } catch { status = "Recovery failed: \(error.localizedDescription)" }
        }
    }
    func togglePause() {
        guard recording, !stopping, !transitioning, let stream else { return }
        transitioning = true
        if let compositor = cameraCompositor {
            if paused {
                guard let destination else { transitioning = false; return }
                let url = destination.deletingLastPathComponent().appendingPathComponent("Segment-\(UUID().uuidString).mp4")
                segmentURL = url; status = "Resuming…"
                beginCompositeSegment(compositor, url: url)
            } else {
                pausing = true; status = "Pausing…"
                let take = generation
                Task { @MainActor in
                    do {
                        try await compositor.finish()
                        guard generation == take, !failing else { return }
                        await completeSegment()
                    } catch { if generation == take { reportFailure(error) } }
                }
            }
            return
        }
        do {
            if paused {
                guard let destination else { throw failure("Missing recording destination") }
                let url = destination.deletingLastPathComponent().appendingPathComponent("Segment-\(UUID().uuidString).mp4")
                let config = SCRecordingOutputConfiguration(); config.outputURL = url; config.outputFileType = .mp4; config.videoCodecType = takeCodec
                let next = SCRecordingOutput(configuration: config, delegate: self)
                segmentURL = url; output = next; status = "Resuming…"
                try stream.addRecordingOutput(next)
                watchRecordingStart(next)
            } else {
                guard let output else { throw failure("Missing recording output") }
                pausing = true; status = "Pausing…"
                try stream.removeRecordingOutput(output)
            }
        } catch { transitioning = false; pausing = false; status = error.localizedDescription; if paused { output = nil; segmentURL = nil } }
    }
    private var launcher: NSPanel?
    @Published private(set) var startedAt: Date?
    func openLauncher() {
        if !UserDefaults.standard.bool(forKey: "recorder.featureEnabled") && !busy {
            ShelfDataLocation.alert("Screen recording is disabled", "Enable screen recording in Capture Studio settings first."); return
        }
        if let controls { controls.orderFrontRegardless(); return }
        if busy { return }
        if let launcher { launcher.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let panel = CaptureAreaPanel(contentRect: NSRect(x: frame.maxX-364, y: max(frame.minY, frame.maxY-530), width: 360, height: 400), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Capture Studio"; panel.isReleasedWhenClosed = false; panel.level = .floating
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true; panel.isMovableByWindowBackground = true
        let host = NSHostingView(rootView: CaptureLauncher(recorder: self))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        launcher = panel; resizeLauncher(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func resizeLauncher() {
        guard let panel = launcher, let host = panel.contentView as? NSHostingView<CaptureLauncher> else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard size.height.isFinite, size.height > 0 else { return }
        let safe = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
        let height = min(size.height, safe.height - 16)
        let y = max(safe.minY + 8, min(panel.frame.maxY, safe.maxY - 8) - height)
        panel.setFrame(NSRect(x: panel.frame.minX, y: y, width: 360, height: height), display: true)
    }
    func resizeControls() {
        guard let panel = controls, let host = panel.contentView as? NSHostingView<CaptureControlBar> else { return }
        host.layoutSubtreeIfNeeded()
        let measured = host.fittingSize.height
        guard measured.isFinite, measured > 0 else { return }
        let safe = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
        let height = min(measured, safe.height - 16)
        let y = max(safe.minY + 8, min(panel.frame.maxY, safe.maxY - 8) - height)
        let x = max(safe.minX + 8, min(panel.frame.minX, safe.maxX - 76 - 8))
        let target = NSRect(x: x, y: y, width: 76, height: height)
        if panel.frame != target { panel.setFrame(target, display: true) }
    }
    func closeLauncher() { guard !busy else { return }; launcher?.orderOut(nil); launcher?.contentView = nil; launcher = nil }
    private enum PermissionChoice { case without, cancel }
    private func permissionChoice(_ device: String, pane: String) -> PermissionChoice {
        let alert = NSAlert()
        alert.messageText = "\(device) access required"
        alert.informativeText = "Allow access in Privacy & Security, or continue without \(device.lowercased()) for this take."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Continue Without \(device)")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let result = alert.runModal()
        if result == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
        }
        return result == .alertSecondButtonReturn ? .without : .cancel
    }
    private func screenPermissionFailure() -> NSError {
        NSError(domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain", code: -3801,
                userInfo: [NSLocalizedDescriptionKey: "Screen recording access is unavailable."])
    }
    private func showScreenPermissionAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Screen recording access required"
        alert.informativeText = message
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    private var screenPermissionMessage: String {
        "macOS did not authorize this capture. In Privacy & Security → Screen & System Audio Recording, allow the DropShelf build you are running, then quit and reopen it if requested. If testing, avoid running two DropShelf copies at once. Retry the capture after granting access. Existing recording files are preserved.\n\nRunning app: \(Bundle.main.bundleURL.path)"
    }
    private func cameraRequested() -> Bool {
        let prefs = UserDefaults.standard
        return prefs.bool(forKey: "recorder.camera") && !skipCameraForTake
    }
    func beginFromLauncher() async {
        guard UserDefaults.standard.bool(forKey: "recorder.featureEnabled"), !busy, launcher != nil else { return }
        guard !ShelfReleasePolicy.dynamicIsland || !ShelfFaceAssist.shared.busy else { ShelfDataLocation.alert("Authentication in progress", "Finish the DropShelf verification before preparing a recording."); return }
        busy = true
        skipCameraForTake = false
        defer { busy = false }
        // Ask before allocating camera or capture resources; never bypass TCC.
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            showScreenPermissionAlert(screenPermissionMessage)
            return
        }
        if cameraRequested() {
            if await AVCaptureDevice.requestAccess(for: .video) {
                do {
                    if (UserDefaults.standard.string(forKey: "recorder.mode") ?? "Full screen") == "Full screen" { try await showCamera() }
                }
                catch {
                    let alert = NSAlert(); alert.messageText = "Camera preview unavailable"; alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "Continue Without Camera"); alert.addButton(withTitle: "Cancel")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    skipCameraForTake = true
                }
            } else {
                guard permissionChoice("Camera", pane: "Privacy_Camera") == .without else { return }
                skipCameraForTake = true
            }
        }
        launcher?.orderOut(nil); launcher?.contentView = nil; launcher = nil
        for window in NSApp.windows where window.isVisible && window.title == "DropShelf Settings" { window.orderOut(nil) }
        status = "Ready"
        showControls()
    }
    func disablePreparation() {
        guard !busy else { return }
        launcher?.orderOut(nil); launcher?.contentView = nil; launcher = nil
        controls?.orderOut(nil); controls?.contentView = nil; controls = nil
        hideCamera(); status = "Ready"
    }
    func cancelPreparation() {
        guard !busy else { return }
        controls?.orderOut(nil); controls?.contentView = nil; controls = nil
        hideCamera()
        status = "Ready"
        openLauncher()
    }
    func start() async {
        guard UserDefaults.standard.bool(forKey: "recorder.featureEnabled"), !busy, controls != nil, !ShelfScreenshots.shared.busy, !ShelfCaptureSelection.isSelecting else { return }
        guard !ShelfReleasePolicy.dynamicIsland || !ShelfFaceAssist.shared.busy else { ShelfDataLocation.alert("Authentication in progress", "Finish the DropShelf verification before recording."); return }
        busy = true
        generation = UUID()
        let take = generation
        finishAction = "save"
        status = "Preparing…"
        do {
            guard CGPreflightScreenCaptureAccess() else { throw screenPermissionFailure() }
            let defaults = UserDefaults.standard
            var camera = cameraRequested()
            var mic = defaults.bool(forKey: "recorder.microphone")
            if camera && AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                if !allowed {
                    guard permissionChoice("Camera", pane: "Privacy_Camera") == .without else { returnToReady("Recording cancelled"); return }
                    skipCameraForTake = true; hideCamera(); camera = false
                }
            }
            if !camera { hideCamera() }
            if mic {
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                if !allowed {
                    guard permissionChoice("Microphone", pane: "Privacy_Microphone") == .without else { returnToReady("Recording cancelled"); return }
                    mic = false
                }
            }
            if mic && defaults.bool(forKey: "recorder.speechEnabled") {
                do {
                    let recognizer = try await CaptureSpeech.authorized(locale: defaults.string(forKey: "recorder.speechLocale") ?? "en-IN")
                    speech = recognizer
                } catch {
                    let alert = NSAlert(); alert.messageText = "Live speech unavailable"; alert.informativeText = error.localizedDescription + "\nRecording can continue without transcription."; alert.addButton(withTitle: "Continue"); alert.addButton(withTitle: "Cancel")
                    NSApp.activate(ignoringOtherApps: true)
                    if alert.runModal() != .alertFirstButtonReturn { returnToReady("Recording cancelled"); return }
                }
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mode = defaults.string(forKey: "recorder.mode") ?? "Full screen"
            let preferredScreen = mode == "Area" ? ShelfCaptureSelection.screenUnderPointer() : nil
            let preferredID = (preferredScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == preferredID }) ?? content.displays.first else { throw failure("No display available") }
            var selectedWindow: SCWindow?
            var region: CGRect?
            var cameraTarget: CGRect?
            if mode == "Window" {
                guard let target = ShelfCaptureSelection.foregroundWindow(),
                      let window = content.windows.first(where: { $0.windowID == target.id && $0.isOnScreen }) else { throw failure("No eligible foreground window") }
                controls?.orderOut(nil)
                guard let screen = ShelfCaptureSelection.screen(for: target.bounds),
                      await ShelfCaptureSelection.choose(on: screen, windowBounds: target.bounds, recording: true) != nil else { returnToReady("Selection cancelled"); return }
                selectedWindow = window
                cameraTarget = Self.appKitWindowRect(target.bounds)
                try await Task.sleep(nanoseconds: 250_000_000)
                controls?.orderFrontRegardless()
            } else if mode == "Area" {
                guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID }) else { throw failure("Capture display unavailable") }
                controls?.orderOut(nil)
                guard let rect = await ShelfCaptureSelection.choose(on: screen, recording: true) else { returnToReady("Selection cancelled"); return }
                region = rect
                cameraTarget = CGRect(x: screen.frame.minX + rect.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
                recordingShade.show(on: screen, selection: rect)
            }
            let folder = defaults.string(forKey: "recorder.folder").flatMap { $0.isEmpty ? nil : $0 }.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/DropShelf", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("Recording-\(UUID().uuidString).mp4")
            destination = url
            segmentURL = url.deletingLastPathComponent().appendingPathComponent("Segment-\(UUID().uuidString).mp4")
            controls?.orderFrontRegardless()
            if camera {
                if mode == "Full screen" { try await showCamera() }
                else {
                    guard let cameraTarget else { throw failure("Camera capture frame unavailable.") }
                    try await showCamera(target: cameraTarget, windowID: selectedWindow?.windowID)
                }
            }
            countdownCancelled = false
            if defaults.object(forKey: "recorder.countdownEnabled") == nil || defaults.bool(forKey: "recorder.countdownEnabled") {
                let stored = defaults.integer(forKey: "recorder.countdownSeconds")
                let seconds = Self.countdownDuration(enabled: true, stored: defaults.object(forKey: "recorder.countdownSeconds") == nil ? nil : stored)
                for count in stride(from: seconds, through: 1, by: -1) {
                    countdownRemaining = count
                    status = "Starting in \(count)…"
                    // Check cancellation frequently without starting a stream.
                    for _ in 0..<10 {
                        try await Task.sleep(nanoseconds: 100_000_000)
                        if countdownCancelled {
                            countdownRemaining = 0
                            destination = nil; segmentURL = nil
                            cleanup(); status = "Ready"; openLauncher()
                            return
                        }
                    }
                }
            }
            countdownRemaining = 0
            if let speech, defaults.object(forKey: "recorder.speechCaptions") == nil || defaults.bool(forKey: "recorder.speechCaptions") {
                let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
                let width = min(CGFloat(520), frame.width - 40)
                let panel = NSPanel(contentRect: NSRect(x: frame.midX-width/2, y: frame.minY+36, width: width, height: 90), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear; panel.level = .floating; panel.hasShadow = true; panel.isMovableByWindowBackground = true
                panel.contentView = NSHostingView(rootView: CaptureSpeechCaption(speech: speech))
                captionPanel = panel; panel.orderFrontRegardless()
            }
            controls?.orderFrontRegardless()
            let filter: SCContentFilter
            if let selectedWindow {
                // The original list predates the selection and countdown. Refresh the
                // confirmed window, without substituting another window or app.
                let fresh = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let owner = selectedWindow.owningApplication?.processID,
                      let current = fresh.windows.first(where: {
                          $0.windowID == selectedWindow.windowID && $0.isOnScreen &&
                          $0.owningApplication?.processID == owner
                      }) else { throw failure("The selected window is no longer available. Select it again and retry.") }
                filter = SCContentFilter(desktopIndependentWindow: current)
            } else {
                guard let controls, controls.windowNumber > 0 else {
                    throw failure("Recording controls unavailable. Please retry.")
                }
                let toolbarID = CGWindowID(controls.windowNumber)
                // Area recordings composite camera pixels directly. Exclude the preview panel to avoid a second bubble.
                let cameraIDs: [CGWindowID] = cameraCompositor != nil ? (cameraPanel.map { [CGWindowID($0.windowNumber)] } ?? []) : []
                let excludedIDs = [toolbarID] + (captionPanel.map { [CGWindowID($0.windowNumber)] } ?? []) + recordingShade.windowIDs + cameraIDs
                var excludedWindows: [SCWindow] = []
                for _ in 0..<20 {
                    let refreshed = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    excludedWindows = refreshed.windows.filter { excludedIDs.contains($0.windowID) }
                    if excludedWindows.count == excludedIDs.count { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard excludedWindows.count == excludedIDs.count else {
                    throw failure("Could not exclude recording controls. Recording was not started. Please retry.")
                }
                if ShelfReleasePolicy.dynamicIsland {
                    let island = NotchIsland.shared
                    let overlayID = island.overlayWindowID
                    // Optional overlay exclusion must never prevent recording from starting.
                    // If it cannot be resolved, hide the island until this capture ends.
                    var excludedOverlay: UInt32?
                    if let overlayID, let refreshed = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                       let overlay = refreshed.windows.first(where: { $0.windowID == overlayID }), island.overlayWindowID == overlayID {
                        excludedWindows.append(overlay)
                        excludedOverlay = overlayID
                    }
                    island.beginDisplayCapture(excludedWindow: excludedOverlay)
                }
                filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
            }
            let config = Self.makeStreamConfiguration()
            let requested = defaults.integer(forKey: "recorder.height")
            let height = [720, 1080, 1440, 0].contains(requested) && defaults.object(forKey: "recorder.height") != nil ? requested : 0
            let sourceSize = region?.size ?? filter.contentRect.size
            if let region { config.sourceRect = region }
            let pixelScale = Double(filter.pointPixelScale)
            let pixelWidth = Double(sourceSize.width) * pixelScale
            let pixelHeight = Double(sourceSize.height) * pixelScale
            guard let dimensions = ShelfRecordingStartupPolicy.dimensions(width: pixelWidth, height: pixelHeight, requestedHeight: height) else { throw failure("Invalid capture dimensions") }
            config.captureResolution = .best
            config.width = dimensions.width
            config.height = dimensions.height
            config.pixelFormat = kCVPixelFormatType_32BGRA
            let fps = defaults.integer(forKey: "recorder.fps")
            let effectiveFPS = [15, 24, 30, 60].contains(fps) ? fps : 30
            config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(effectiveFPS))
            config.showsCursor = defaults.object(forKey: "recorder.showCursor") == nil || defaults.bool(forKey: "recorder.showCursor")
            config.capturesAudio = defaults.bool(forKey: "recorder.systemAudio")
            config.captureMicrophone = mic
            if let compositor = cameraCompositor {
                config.sampleRate = 48_000; config.channelCount = 2
                if selectedWindow != nil { config.ignoreShadowsSingleWindow = true; config.preservesAspectRatio = true }
                let recognizer = speech
                compositor.configure(width: config.width, height: config.height, fps: effectiveFPS, microphone: mic, systemAudio: config.capturesAudio, microphoneObserver: { [weak recognizer] stream, sample in
                    guard let recognizer else { return }
                    DispatchQueue.main.async { recognizer.stream(stream, didOutputSampleBuffer: sample, of: .microphone) }
                })
            }
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            self.stream = stream
            let probe = cameraCompositor?.probe ?? ShelfRecordingFrameProbe()
            if let compositor = cameraCompositor {
                try stream.addStreamOutput(compositor, type: .screen, sampleHandlerQueue: compositor.queue)
                if config.capturesAudio { try stream.addStreamOutput(compositor, type: .audio, sampleHandlerQueue: compositor.queue) }
                if mic { try stream.addStreamOutput(compositor, type: .microphone, sampleHandlerQueue: compositor.queue) }
            } else {
                startupProbe = probe
                try stream.addStreamOutput(probe, type: .screen, sampleHandlerQueue: startupQueue)
                if let speech { try stream.addStreamOutput(speech, type: .microphone, sampleHandlerQueue: .main) }
            }
            status = "Waiting for capture…"
            NSLog("DropShelf recording startup: %@ %dx%d @ %d fps (source %.0fx%.0f, requested height %d), microphone=%@ systemAudio=%@", mode, config.width, config.height, effectiveFPS, pixelWidth, pixelHeight, height, mic ? "on" : "off", config.capturesAudio ? "on" : "off")
            // Permissions may change while choosing a window or counting down.
            guard CGPreflightScreenCaptureAccess() else { throw screenPermissionFailure() }
            try await stream.startCapture()
            guard self.stream === stream, !failing else { return }
            // Wait up to five seconds for a complete, valid frame. This is not
            // a fixed delay; most streams become ready on their first frame.
            for _ in 0..<100 {
                if probe.hasFrame { break }
                try await Task.sleep(nanoseconds: 50_000_000)
                guard self.stream === stream, !failing else { return }
            }
            guard probe.hasFrame else { throw failure("No complete screen frame received. Check screen recording permission and retry.") }
            let rc = SCRecordingOutputConfiguration()
            guard let segmentURL else { throw failure("Missing segment URL") }
            rc.outputURL = segmentURL
            rc.outputFileType = .mp4
            takeCodec = defaults.string(forKey: "recorder.codec") == "HEVC" && rc.availableVideoCodecTypes.contains(.hevc) ? .hevc : .h264
            rc.videoCodecType = takeCodec
            status = "Starting recording…"
            if let compositor = cameraCompositor {
                beginCompositeSegment(compositor, url: segmentURL)
            } else {
                let output = SCRecordingOutput(configuration: rc, delegate: self)
                self.output = output
                try stream.addRecordingOutput(output)
                watchRecordingStart(output)
            }
            displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.busy, !self.stopping, !self.finishing, !self.failing else { return }
                    if self.recording && !self.transitioning { await self.stop() }
                    else { self.fail("Display configuration changed during recording. Finalized segments were preserved.") }
                }
            }
        } catch { if generation == take { reportFailure(error) } }
    }
    private func watchRecordingStart(_ expected: SCRecordingOutput) {
        startupWatchdog?.cancel()
        startupWatchdog = Task { @MainActor [weak self, weak expected] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard let self, let expected, self.output === expected, !self.failing, !self.stopping,
                  !self.recording || self.paused else { return }
            self.fail("Recording writer did not start. Try again; existing recordings were preserved.")
        }
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream, !self.stopping, !self.finishing, !self.failing else { return }
            self.reportFailure(error)
        }
    }
    private func returnToReady(_ message: String) {
        cleanup(); status = message
        openLauncher()
    }
    func confirmFinish(restart: Bool) {
        guard recording, !stopping, !transitioning else { return }
        let alert = NSAlert(); alert.messageText = restart ? "Restart recording?" : "Discard this recording?"
        alert.informativeText = "Only the current take will be discarded. Previously saved videos are preserved."
        alert.addButton(withTitle: restart ? "Restart" : "Discard"); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        finishAction = restart ? "restart" : "discard"
        Task { await stop() }
    }
    func stop() async {
        guard busy, recording, !stopping, !transitioning, let stream else { return }
        stopping = true; transitioning = true
        recordingShade.hide()
        status = "Saving…"
        let wasPaused = paused
        do {
            try await stream.stopCapture()
            if self.stream === stream && !failing {
                if wasPaused { await finishSegments() }
                else if let compositor = cameraCompositor {
                    let take = generation
                    try await compositor.finish()
                    guard generation == take, !failing else { return }
                    await completeSegment()
                }
            }
        } catch { if self.stream === stream && !finishing { reportFailure(error) } }
    }
    private func beginCompositeSegment(_ compositor: ShelfCameraCompositor, url: URL) {
        let take = generation
        compositor.begin(url: url, codec: takeCodec, started: { [weak self, weak compositor] in
            Task { @MainActor in
                guard let self, let compositor, self.generation == take, self.cameraCompositor === compositor, !self.failing else { return }
                self.segmentDidStart()
            }
        }, failure: { [weak self, weak compositor] error in
            Task { @MainActor in
                guard let self, let compositor, self.generation == take, self.cameraCompositor === compositor, !self.failing else { return }
                self.reportFailure(error)
            }
        })
    }
    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) { Task { @MainActor in
        guard self.output === recordingOutput, !self.failing else { return }
        self.segmentDidStart()
    } }
    private func segmentDidStart() {
        self.startupWatchdog?.cancel(); self.startupWatchdog = nil
        if let probe = self.startupProbe, let stream = self.stream {
            try? stream.removeStreamOutput(probe, type: .screen)
            self.startupProbe = nil
        }
        self.recording = true; self.paused = false; self.transitioning = false; self.startedAt = Date(); self.status = "Recording"
        self.speech?.begin(offset: self.accumulated)
        if ShelfReleasePolicy.islandEnabled() { NotchIsland.shared.show(expanded: NotchIsland.shared.expanded) }
    }
    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) { Task { @MainActor in
        guard self.output === recordingOutput, !self.failing else { return }
        guard self.recording, self.stopping || self.pausing else {
            self.fail("Recording ended unexpectedly. Finalized segments were preserved."); return
        }
        await self.completeSegment()
    } }
    private func completeSegment() async {
        if let url = self.segmentURL { self.segments.append(url) }
        self.segmentURL = nil; self.output = nil
        if let start = self.startedAt { self.accumulated += Date().timeIntervalSince(start) }
        self.startedAt = nil
        self.speech?.end()
        if self.pausing { self.pausing = false; self.paused = true; self.transitioning = false; self.status = "Paused"; return }
        await self.finishSegments()
    }
    private func finishSegments() async {
        guard !finishing, !failing else { return }
        finishing = true
        let saved = segments, url = destination, action = finishAction
        status = "Saving…"; transitioning = true
        speech?.end()
        do {
            if action == "save" {
                guard let url, !saved.isEmpty else { throw failure("No recording segments were saved.") }
                if saved.count == 1 { try FileManager.default.moveItem(at: saved[0], to: url) }
                else {
                    let job = Task.detached(priority: .userInitiated) { let parts = try await ShelfRecordingEditor.fullParts(saved); let preset = try await ShelfRecordingEditor.bestPreset(for: parts); try await ShelfRecordingEditor.export(parts, to: url, preset: preset) }
                    try await job.value
                    for part in saved { try? FileManager.default.removeItem(at: part) }
                }
                var transcriptWarning = ""
                if let speech, UserDefaults.standard.bool(forKey: "recorder.speechEmbed") {
                    do { try await speech.exportCaptionedCopy(of: url) }
                    catch { transcriptWarning += " (Captioned video: \(error.localizedDescription). Original saved.)" }
                }
                if let speech, UserDefaults.standard.object(forKey: "recorder.speechSave") == nil || UserDefaults.standard.bool(forKey: "recorder.speechSave") {
                    do { try speech.save(beside: url) } catch { transcriptWarning += " (Transcript: \(error.localizedDescription))" }
                }
                lastRecording = url; cleanup(); status = "Saved: \(url.lastPathComponent)" + transcriptWarning
                if !transcriptWarning.isEmpty { let alert = NSAlert(); alert.messageText = "Recording saved"; alert.informativeText = transcriptWarning; alert.runModal() }
                let captioned = url.deletingPathExtension().appendingPathExtension("captioned.mp4")
                let files = FileManager.default.fileExists(atPath: captioned.path) ? [url, captioned] : [url]
                let added = ShelfReleasePolicy.islandEnabled() && NotchIsland.shared.flag("recordingToShelf", default: false) && ((NSApp.delegate as? AppDelegate)?.createIslandShelf(files, reuse: true) == true)
                if !added { NSWorkspace.shared.activateFileViewerSelecting(files) }
                if ShelfReleasePolicy.videoEditor && UserDefaults.standard.bool(forKey: "recorder.offerSilenceEdit") { ShelfSilenceEditor.open(url) }
            } else {
                for part in saved { try FileManager.default.trashItem(at: part, resultingItemURL: nil) }
                cleanup(); status = "Ready"
                if action == "restart" { showControls(); await start() } else { openLauncher() }
            }
        } catch { let folder = url?.deletingLastPathComponent(); cleanup(); status = "Save failed: \(error.localizedDescription). Segments preserved."; if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }; showControls() }
    }
    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) { Task { @MainActor in
        guard self.output === recordingOutput, !self.failing else { return }; self.reportFailure(error)
    } }
    private func failure(_ message: String) -> NSError { NSError(domain: "DropShelfRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    private func reportFailure(_ error: Error) {
        let detail = error as NSError
        NSLog("DropShelf recording failure: %@ (%ld), %@", detail.domain, detail.code, String(describing: detail.userInfo))
        if ShelfRecordingStartupPolicy.isScreenPermissionDenied(domain: detail.domain, code: detail.code) {
            fail(screenPermissionMessage, screenPermissionDenied: true)
        } else {
            fail("\(detail.localizedDescription) [\(detail.domain) \(detail.code)]")
        }
    }
    private func fail(_ message: String, screenPermissionDenied: Bool = false) {
        guard !failing, !finishing else { return }
        failing = true
        startupWatchdog?.cancel(); startupWatchdog = nil
        recordingShade.hide()
        // Invalidate the writer before awaiting stream shutdown so late
        // callbacks cannot restart the state machine or save twice.
        let active = stream
        cameraCompositor?.close()
        output = nil
        status = "Stopping failed recording…"
        Task { @MainActor in
            if let active { try? await active.stopCapture() }
            cleanup(); status = message
            openLauncher()
            if screenPermissionDenied {
                showScreenPermissionAlert(message)
            } else {
                let alert = NSAlert(); alert.messageText = "Recording could not start or continue"; alert.informativeText = message; alert.runModal()
            }
        }
    }
    private func cleanup() {
        startupWatchdog?.cancel(); startupWatchdog = nil; startupProbe = nil
        recordingShade.hide()
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil; generation = UUID(); failing = false; finishing = false
        speech?.end(); speech = nil; captionPanel?.orderOut(nil); captionPanel?.contentView = nil; captionPanel = nil
        hideCamera()
        controls?.orderOut(nil); controls?.contentView = nil; controls = nil
        stream = nil; output = nil; destination = nil; busy = false; recording = false; stopping = false; startedAt = nil
        segments = []; segmentURL = nil; paused = false; pausing = false; transitioning = false; accumulated = 0
        countdownRemaining = 0; countdownCancelled = false
        if ShelfReleasePolicy.dynamicIsland { NotchIsland.shared.endDisplayCapture() }
    }
    private func hideCamera() {
        cameraFollow?.cancel(); cameraFollow = nil
        cameraCompositor?.close(); cameraCompositor = nil
        cameraPanel?.orderOut(nil); cameraPanel?.contentView = nil; cameraPanel = nil; cameraPreviewLayer = nil
        if let session = cameraSession { cameraQueue.async { session.stopRunning() } }
        cameraSession = nil
    }
    private static func appKitWindowRect(_ rect: CGRect) -> CGRect {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
    }
    private func placeCameraPreview(in frame: CGRect, size: String, position: String, shape: String) {
        guard let panel = cameraPanel, let box = ShelfCameraGeometry.bubble(in: frame, size: size, position: position),
              NSScreen.screens.contains(where: { $0.frame.contains(box) }) else { cameraPanel?.orderOut(nil); return }
        if panel.frame != box { panel.setFrame(box, display: true) }
        panel.contentView?.layer?.cornerRadius = ShelfCameraGeometry.radius(for: shape, side: box.width)
        if let bounds = panel.contentView?.bounds { cameraPreviewLayer?.frame = bounds }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
    private func showCamera(target: CGRect? = nil, windowID: CGWindowID? = nil) async throws {
        if target == nil, cameraCompositor == nil, let session = cameraSession, session.isRunning, let panel = cameraPanel { panel.orderFrontRegardless(); return }
        hideCamera()
        guard let device = AVCaptureDevice.default(for: .video) else { throw failure("No camera available") }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw failure("Cannot open camera") }
        session.addInput(input)
        let prefs = UserDefaults.standard
        let sizeName = prefs.string(forKey: "recorder.cameraSize") ?? "Medium"
        let position = prefs.string(forKey: "recorder.cameraPosition") ?? "Bottom left"
        let shape = prefs.string(forKey: "recorder.cameraShape") ?? "Circle"
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let size: CGFloat = ["Small": 100, "Medium": 160, "Large": 220][sizeName] ?? 160
        let x = position.contains("right") ? screen.maxX-size-24 : screen.minX+24
        let y = position.contains("Top") ? screen.maxY-size-24 : screen.minY+24
        var frame = CGRect(x: x, y: y, width: size, height: size)
        var compositor: ShelfCameraCompositor?
        if let target {
            guard let box = ShelfCameraGeometry.bubble(in: target, size: sizeName, position: position) else { throw failure("Camera frame is too small.") }
            frame = box
            let next = ShelfCameraCompositor(windowCapture: windowID != nil, size: sizeName, position: position, shape: shape)
            if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
            let cameraOutput = AVCaptureVideoDataOutput()
            cameraOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            cameraOutput.alwaysDiscardsLateVideoFrames = true
            guard session.canAddOutput(cameraOutput) else { throw failure("Cannot create composited camera output.") }
            session.addOutput(cameraOutput)
            cameraOutput.setSampleBufferDelegate(next, queue: next.queue)
            if let connection = cameraOutput.connection(with: .video), connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = false
            }
            compositor = next
        }
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear; panel.level = .floating
        panel.isMovable = target == nil; panel.isMovableByWindowBackground = target == nil; panel.ignoresMouseEvents = target != nil
        if target != nil { panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary] }
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size)); view.wantsLayer = true
        view.layer?.cornerRadius = target == nil ? (shape == "Square" ? 0 : (shape == "Rounded" ? 18 : size / 2)) : ShelfCameraGeometry.radius(for: shape, side: frame.width); view.layer?.masksToBounds = true
        let layer = AVCaptureVideoPreviewLayer(session: session); layer.frame = view.bounds; layer.videoGravity = .resizeAspectFill
        if target != nil, let connection = layer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = false
        }
        view.layer?.addSublayer(layer); panel.contentView = view
        let running: Bool = await withCheckedContinuation { continuation in
            cameraQueue.async { session.startRunning(); continuation.resume(returning: session.isRunning) }
        }
        guard running else { compositor?.close(); throw failure("Camera could not start") }
        cameraSession = session; cameraPanel = panel; cameraPreviewLayer = layer; cameraCompositor = compositor
        if let target { placeCameraPreview(in: target, size: sizeName, position: position, shape: shape) }
        else { panel.orderFrontRegardless() }
        if let windowID {
            // This only follows the on-screen preview. The encoded bubble follows
            // each frame's own content rectangle independently of desktop position.
            cameraFollow = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 250_000_000) } catch { break }
                    guard let self, self.cameraPanel === panel else { break }
                    let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]]
                    if let entry = info?.first, (entry[kCGWindowIsOnscreen as String] as? Bool) == true,
                       let raw = entry[kCGWindowBounds as String] as? [String: Any], let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) {
                        self.placeCameraPreview(in: Self.appKitWindowRect(bounds), size: sizeName, position: position, shape: shape)
                    } else { panel.orderOut(nil) }
                }
            }
        }
    }
    private func showControls() {
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let panel = NSPanel(contentRect: NSRect(x: frame.minX+16, y: frame.midY-120, width: 76, height: 264), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false; panel.level = .floating; panel.isMovable = true; panel.isMovableByWindowBackground = true
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: CaptureControlBar(recorder: self))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        panel.setFrameAutosaveName("DropShelfCaptureToolbarV3")
        panel.setFrameUsingName("DropShelfCaptureToolbarV3")
        let safe = (NSScreen.screens.first { $0.visibleFrame.contains(NSPoint(x: panel.frame.midX, y: panel.frame.midY)) }?.visibleFrame ?? frame)
        let x = min(max(panel.frame.minX, safe.minX + 8), max(safe.minX + 8, safe.maxX - 84))
        let y = min(max(panel.frame.minY, safe.minY + 8), max(safe.minY + 8, safe.maxY - 272))
        panel.setFrame(NSRect(x: x, y: y, width: 76, height: 264), display: false)
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) { panel.setFrameOrigin(NSPoint(x: frame.minX+16, y: frame.midY-120)) }
        controls = panel; resizeControls(); panel.orderFrontRegardless()
    }
}


struct ShelfRecorderSettings: View {
    var body: some View {
        if #available(macOS 15.0, *) { ShelfRecorderOptions() }
        else { Text("Capture Studio requires macOS 15 or later.").foregroundStyle(.secondary) }
    }
}
@available(macOS 15.0, *)
private struct ShelfRecorderOptions: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var recorder = ShelfScreenRecorder.shared
    @AppStorage("recorder.featureEnabled") private var featureEnabled = false
    @AppStorage("recorder.offerSilenceEdit") private var offerSilenceEdit = false
    @AppStorage("recorder.countdownEnabled") private var countdownEnabled = true
    @AppStorage("recorder.countdownSeconds") private var countdownSeconds = 3
    @AppStorage("recorder.camera") private var camera = false
    @AppStorage("recorder.microphone") private var mic = false
    @AppStorage("recorder.systemAudio") private var audio = false
    @AppStorage("recorder.mode") private var mode = "Full screen"
    @AppStorage("recorder.cameraPosition") private var position = "Bottom left"
    @AppStorage("recorder.cameraSize") private var size = "Medium"
    @AppStorage("recorder.cameraShape") private var shape = "Circle"
    @AppStorage("recorder.height") private var height = 0
    @AppStorage("recorder.codec") private var codec = "H.264"
    @AppStorage("recorder.fps") private var fps = 30
    @AppStorage("recorder.showCursor") private var showCursor = true
    @AppStorage("recorder.folder") private var folder = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Enable screen recording"); Spacer()
                Toggle("Enable screen recording", isOn: $featureEnabled).labelsHidden().toggleStyle(ShelfNativeSwitchStyle()).disabled(recorder.busy)
            }.padding(12).background(ShelfSettingsPalette.card(colorScheme), in: RoundedRectangle(cornerRadius: 11))
            if featureEnabled || recorder.busy {
            HStack {
                Image(systemName: "record.circle").foregroundStyle(.red).font(.title2)
                Text("Screen recording").font(.system(size: 13, weight: .medium))
                Spacer()
                Button { recorder.openLauncher() } label: { Text("Start Recording…").foregroundStyle(.red) }.buttonStyle(ShelfGlassButton()).disabled(recorder.busy)
                if recorder.busy { Button("Stop") { Task { await recorder.stop() } }.buttonStyle(ShelfGlassButton()).disabled(!recorder.recording) }
            }.padding(12).background(ShelfSettingsPalette.card(colorScheme), in: RoundedRectangle(cornerRadius: 11))
            ShelfSettingsPair {
            section("Capture and audio") {
                HStack { Text("Capture mode"); Spacer(); ModernSettingsMenu(title: "Capture mode", selection: $mode, options: [("Full screen", "Full screen"), ("Window", "Window"), ("Area", "Area")]) }
                Divider()
                toggle("Camera bubble", $camera).disabled(recorder.busy)
                if camera {
                    picker("Position", $position, ["Bottom left", "Bottom right", "Top left", "Top right"])
                    picker("Size", $size, ["Small", "Medium", "Large"])
                    picker("Shape", $shape, ["Circle", "Rounded", "Square"])
                }
                Divider()
                toggle("Microphone", $mic)
                toggle("System audio", $audio)
            }
            section("Live speech recognition") { CaptureSpeechSettings(microphone: mic) }
            } right: {
            section("Recording countdown") {
                toggle("Enable countdown", $countdownEnabled)
                if countdownEnabled {
                    HStack { Text("Countdown duration"); Spacer(); ModernSettingsMenu(title: "Countdown", selection: $countdownSeconds, options: [(3, "3 seconds"), (5, "5 seconds"), (10, "10 seconds"), (0, "Manual Start")]) }
                }
            }
            section("Output preferences") {
                HStack { Text("Video quality"); Spacer(); ModernSettingsMenu(title: "Video quality", selection: $height, options: [(720, "720p"), (1080, "1080p"), (1440, "1440p"), (0, "Native Retina")]).help("Native Retina uses the source pixel size up to the current encoder safety limit (4096 pixels per side and 8.29 megapixels).") }
                HStack { Text("Encoding"); ShelfSettingsInfo(message: "HEVC may preserve more detail at similar file sizes. H.264 is more widely compatible."); Spacer(); ModernSettingsMenu(title: "Encoding", selection: $codec, options: [("H.264", "H.264"), ("HEVC", "HEVC")]) }
                HStack { Text("Frame rate"); Spacer(); ModernSettingsMenu(title: "Frame rate", selection: $fps, options: [(15, "15 FPS"), (24, "24 FPS"), (30, "30 FPS"), (60, "60 FPS")]) }
                toggle("Show cursor", $showCursor)
                Divider()
                HStack { Text("Save location"); ShelfSettingsInfo(message: "15–30 FPS reduces recording load. Full-screen camera can be dragged. Area and Window use the selected corner and scale the camera to fit."); Spacer(); Button { let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; if p.runModal() == .OK, let url = p.url { folder = url.path } } label: { Label(folder.isEmpty ? "DropShelf" : URL(fileURLWithPath: folder).lastPathComponent, systemImage: "folder").lineLimit(1) }.buttonStyle(ShelfSmallButton()).help(folder.isEmpty ? "~/Movies/DropShelf" : folder) }
            }
            }
            }
            section("Post-recording tools", compact: true) {
                if ShelfReleasePolicy.videoEditor {
                    HStack(spacing: 8) {
                        Label("Offer silence removal", systemImage: "waveform")
                        Spacer(minLength: 8)
                        Toggle("Offer silence removal", isOn: $offerSilenceEdit).labelsHidden().toggleStyle(ShelfNativeSwitchStyle())
                        ShelfSettingsInfo(message: "Offer Remove Silent Parts automatically after a recording finishes.")
                    }.frame(minHeight: 28)
                    Divider()
                    postRecordingRow("Edit recording", icon: "film", button: "Edit…") { recorder.openVideoEditor() }
                    Divider()
                    postRecordingRow("Remove silent parts", icon: "waveform.path", button: "Remove…") { recorder.editLastRecording() }
                    Divider()
                }
                postRecordingRow("Recover segments", icon: "arrow.clockwise", button: "Recover…") { recorder.recoverSegments() }
            }
            if recorder.status != "Ready" { Text(recorder.status).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
        }.frame(maxWidth: .infinity)
            .onChange(of: featureEnabled) { enabled in if !enabled { recorder.disablePreparation() } }
    }
    private func postRecordingRow(_ title: String, icon: String, button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            Text(title)
            Spacer(minLength: 8)
            Button(action: action) { Text(button).frame(width: 66) }
                .buttonStyle(ShelfSmallButton()).accessibilityLabel(title)
        }.disabled(recorder.busy)
    }
    private func section<Content: View>(_ title: String, compact: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: compact ? 4 : 8, content: content).padding(compact ? 9 : 12).frame(maxWidth: .infinity, alignment: .leading)
                .background(ShelfSettingsPalette.card(colorScheme), in: RoundedRectangle(cornerRadius: 11)).disabled(recorder.busy)
        }
    }
    private func toggle(_ title: String, _ value: Binding<Bool>) -> some View { HStack { Text(title); Spacer(); Toggle(title, isOn: value).labelsHidden().toggleStyle(ShelfNativeSwitchStyle()) } }
    private func picker(_ title: String, _ value: Binding<String>, _ options: [String]) -> some View { HStack { Text(title); Spacer(); ModernSettingsMenu(title: title, selection: value, options: options.map { ($0, $0) }) } }
}
@available(macOS 15.0, *)
private struct CaptureLauncher: View {
    @ObservedObject var recorder: ShelfScreenRecorder
    @AppStorage("recorder.speechEnabled") private var speechEnabled = false
    @AppStorage("recorder.mode") private var mode = "Full screen"
    @AppStorage("recorder.camera") private var camera = false
    @AppStorage("recorder.microphone") private var mic = false
    @AppStorage("recorder.systemAudio") private var audio = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Image(systemName: "video.fill").foregroundStyle(.red); Text("Capture Studio").font(.headline); Spacer(); Button { recorder.closeLauncher() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain) }
            HStack { Label("Capture", systemImage: "display"); Spacer(); ModernSettingsMenu(title: "Capture mode", selection: $mode, options: [("Full screen", "Full screen"), ("Window", "Window"), ("Area", "Area")]) }
            Divider()
            HStack { Label("Camera bubble", systemImage: "video"); Spacer(); Toggle("Camera", isOn: $camera).labelsHidden().toggleStyle(ShelfNativeSwitchStyle()) }
            HStack { Label("Microphone", systemImage: "mic"); Spacer(); Toggle("Microphone", isOn: $mic).labelsHidden().toggleStyle(ShelfNativeSwitchStyle()) }
            HStack { Label("System audio", systemImage: "speaker.wave.2"); Spacer(); Toggle("Audio", isOn: $audio).labelsHidden().toggleStyle(ShelfNativeSwitchStyle()) }
            Divider()
            HStack { Label("Live speech recognition", systemImage: "waveform"); Spacer(); Toggle("Live speech recognition", isOn: $speechEnabled).labelsHidden().toggleStyle(ShelfNativeSwitchStyle()).disabled(!mic) }
            if speechEnabled && mic { Text("Language, captions and transcript options are in Capture Studio settings.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Divider()
            Text("Continue opens the preview and controls. Press Record when ready.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button { Task { await recorder.beginFromLauncher() } } label: { Text(recorder.busy ? "Preparing…" : "Continue").frame(maxWidth: .infinity) }.buttonStyle(ShelfGlassButton(prominent: true)).disabled(recorder.busy)
        }.disabled(recorder.busy).padding(18).font(.system(size: 13)).frame(width: 360).fixedSize(horizontal: false, vertical: true).shelfPopupSurface(radius: 18)
            .onChange(of: speechEnabled) { _ in DispatchQueue.main.async { recorder.resizeLauncher() } }
            .onChange(of: mic) { _ in DispatchQueue.main.async { recorder.resizeLauncher() } }
    }
}
@available(macOS 15.0, *)
private struct CaptureControlBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var recorder: ShelfScreenRecorder
    private func timer(_ seconds: Int) -> some View {
        Text(ShelfScreenRecorder.timerText(seconds)).font(.system(size: 11, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 5).padding(.vertical, 4).background(Color.primary.opacity(0.07), in: Capsule())
    }
    var body: some View {
        VStack(spacing: 4) {
            CaptureDragHandle().frame(width: 44, height: 12)
            if recorder.countdownRemaining > 0 {
                Text(String(recorder.countdownRemaining)).font(.system(size: 24, weight: .semibold)).monospacedDigit()
            } else if recorder.recording && !recorder.paused && recorder.startedAt != nil {
                TimelineView(.periodic(from: .now, by: 1)) { context in timer(recorder.elapsed(at: context.date)) }
            } else { timer(recorder.elapsed(at: Date())) }
            if recorder.countdownRemaining == 0 {
            Button { Task { if recorder.recording { await recorder.stop() } else { await recorder.start() } } } label: {
                Image(systemName: recorder.recording ? "stop.fill" : "record.circle.fill")
                    .font(.system(size: 20)).foregroundStyle(.red).frame(width: 42, height: 36).background(Color.red.opacity(0.12), in: Capsule())
            }.buttonStyle(.plain).disabled(recorder.transitioning || (recorder.busy && !recorder.recording))
                .help(recorder.recording ? "Stop and save recording" : "Start recording")
                .accessibilityLabel(recorder.recording ? "Stop recording" : "Start recording")
            }
            if recorder.recording {
                Button { recorder.togglePause() } label: { Image(systemName: recorder.paused ? "play.fill" : "pause.fill").font(.system(size: 19)).frame(width: 42, height: 30) }.buttonStyle(.plain).disabled(recorder.transitioning).help(recorder.paused ? "Resume recording" : "Pause recording")
                Button { recorder.confirmFinish(restart: true) } label: { Image(systemName: "arrow.counterclockwise").font(.system(size: 19)).frame(width: 42, height: 30) }.buttonStyle(.plain).disabled(recorder.transitioning).help("Restart recording")
                Button { recorder.confirmFinish(restart: false) } label: { Image(systemName: "trash").font(.system(size: 19)).frame(width: 42, height: 30) }.buttonStyle(.plain).disabled(recorder.transitioning).help("Discard recording")
            }
            if recorder.countdownRemaining > 0 {
                Button { recorder.cancelCountdown() } label: { Image(systemName: "xmark").font(.system(size: 14)) }.buttonStyle(.plain).help("Cancel countdown").accessibilityLabel("Cancel countdown")
            }
            if !recorder.busy {
                Button { recorder.cancelPreparation() } label: { Image(systemName: "xmark").font(.system(size: 11)) }.buttonStyle(.plain).help("Close recording controls")
            }
            Text(recorder.recording ? (recorder.transitioning ? recorder.status : recorder.paused ? "Paused" : "Recording") : (recorder.busy ? (recorder.status.hasPrefix("Starting in") ? recorder.status : "Preparing") : (recorder.status == "Ready" ? "Ready" : recorder.status)))
                .font(.system(size: 9)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(2).help(recorder.status)
        }.padding(8).frame(width: 76).fixedSize(horizontal: false, vertical: true).shelfPopupSurface(radius: 18)
            .onChange(of: recorder.recording) { _ in DispatchQueue.main.async { recorder.resizeControls() } }
            .onChange(of: recorder.busy) { _ in DispatchQueue.main.async { recorder.resizeControls() } }
            .onChange(of: recorder.countdownRemaining) { _ in DispatchQueue.main.async { recorder.resizeControls() } }
            .onChange(of: recorder.status) { _ in DispatchQueue.main.async { recorder.resizeControls() } }
    }
}


private struct CaptureDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> CaptureDragHandleView { CaptureDragHandleView() }
    func updateNSView(_ nsView: CaptureDragHandleView, context: Context) {}
}
private final class CaptureDragHandleView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.setStroke()
        let path = NSBezierPath(); path.lineWidth = 1.5
        for offset in [-4.0, 0.0, 4.0] { path.move(to: CGPoint(x: bounds.midX-8, y: bounds.midY+offset)); path.line(to: CGPoint(x: bounds.midX+8, y: bounds.midY+offset)) }
        path.stroke()
    }
}
