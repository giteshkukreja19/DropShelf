import AppKit
import Combine
import Darwin
import IOKit.pwr_mgt
import Sparkle
import SwiftUI
import UniformTypeIdentifiers

@main
struct ShelfDemoApp {
    @MainActor static func main() {
        // Must run before any localized lookup — NSBundle reads
        // AppleLanguages once at first resolution.
        LanguagePreference.applyAtLaunch()

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        guard InstallerLifecycle.allowLaunch() else { return }
        // Same-bundle preview builds must not open a second shelf store.
        // Separate bundle IDs (e.g. Beta) use separate locks.
        let lockDirectory = ShelfDataLocation.defaultParent.appendingPathComponent("DropShelf Instance Locks", isDirectory: true)
        do { try FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true) }
        catch { ShelfDataLocation.alert("DropShelf could not start", error.localizedDescription); return }
        let bundleID = Bundle.main.bundleIdentifier ?? "com.boski.dropshelf"
        let lockPath = lockDirectory.appendingPathComponent(bundleID + ".lock").path
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard lockFD >= 0 else { ShelfDataLocation.alert("DropShelf could not start", "Could not open its instance lock."); return }
        defer { Darwin.close(lockFD) }
        guard Darwin.lockf(lockFD, F_TLOCK, 0) == 0 else { return }
        // Older Beta builds may still use the legacy database filename in
        // the same data directory. Never migrate while that build is running.
        if NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleURL?.lastPathComponent.lowercased() == "dropshelf beta.app"
        }) {
            ShelfDataLocation.alert("Quit DropShelf Beta first", "The older Beta cannot read the encrypted shelf database. Quit it before opening this version and do not use it with the same data directory.")
            return
        }
        guard ShelfDataLocation.prepare() else { return }
        let delegate = AppDelegate()
        app.delegate = delegate

        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var statusIconSignature: String?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var resourceRecoveryTask: Task<Void, Never>?
    private var lastShelfMembership: [ShelfMembership]?
    private struct ShelfMembership: Equatable {
        let id: UUID
        let count: Int
        let hasFiles: Bool
    }
    private let manager = ShelfManager()
    private let folderMonitor = ShelfFolderMonitor()
    private var monitoredShelves: [UUID: UUID] = [:]
    private let shakeDetector = ShakeDetector()

    // One panel per shelf.
    private var panels: [UUID: FloatingPanel<ShelfContainerView>] = [:]
    private var expandedShelfIDs: Set<UUID> = []
    private var expandedContentMetrics: [UUID: ShelfExpandedContentMetrics] = [:]

    private var shakeReleaseGlobalMonitor: Any?
    private var shakeReleaseLocalMonitor: Any?
    private var pendingShelfID: UUID?
    private var itemCountOnShakeOpen: Int = 0

    // Shelves created via shake auto-close when emptied; menu-created shelves don't.
    private var ephemeralShelfIDs: Set<UUID> = []
    private var shelvesCancellable: AnyCancellable?
    private var dragLifecycleCancellable: AnyCancellable?

    // Conversion service — owns all in-progress format conversions.
    private let conversionService = ConversionService()
    private var conversionCompletedCancellable: AnyCancellable?
    private var conversionFailedCancellable: AnyCancellable?

    // OCR service — owns all in-progress OCR jobs.
    private let ocrService = OCRService()
    private var ocrCompletedSearchableCancellable: AnyCancellable?
    private var ocrCompletedExtractedCancellable: AnyCancellable?
    private var ocrFailedCancellable: AnyCancellable?
    private var islandProgressCancellable: AnyCancellable?

    // Sparkle-driven auto-update — owns SPUStandardUpdaterController.
    private let updateController = UpdateController()

    // Duplicate-drop toast.
    private var duplicateToastCancellable: AnyCancellable?
    private var toastPanel: NSPanel?
    private var toastHideTimer: Timer?
    private let toastVisibleDuration: TimeInterval = 2.5

    // Settings window (accessory app — created lazily, released on close).
    private var settingsWindow: NSWindow?
    private weak var recentStatusMenu: NSMenu?

    // Hourly check that prunes shelves whose last activity is older than the
    // user's configured retention duration (in @AppStorage as `shelf.expiryDays`).
    private var expiryTimer: Timer?

    // Polls for files that disappeared (e.g. moved to Trash from Finder) so
    // ghost entries vanish from the shelf without requiring user interaction.
    private var missingFileSweepTimer: Timer?

    private var statusItemIconCancellable: AnyCancellable?

    // Caffeine-style "Keep Mac Awake" — holds an IOKit power assertion that
    // blocks user-idle display sleep (which also blocks idle system sleep
    // and screen-saver activation as a side effect).
    private var keepAwakeAssertion: IOPMAssertionID = 0
    private var isKeepAwake: Bool = false
    // nil while indefinite or off; the original duration (in seconds) when
    // a timed activation is in flight, used both for the auto-off timer and
    // to checkmark the right item under "Activate for".
    private var keepAwakeDuration: TimeInterval?
    private var keepAwakeTimer: Timer?
    private var dropTargetActive: Bool = false

    // Auto-park only on the first empty-to-populated transition.
    private var lastItemCounts: [UUID: Int] = [:]
    private var parkedShelfIDs: Set<UUID> = []
    private var parkJobs: [UUID: Task<Void, Never>] = [:]
    private var parkTokens: [UUID: UUID] = [:]
    private var pendingParkIDs: Set<UUID> = []
    private var parkMoveTokens: [UUID: UUID] = [:]
    private var parkedOrder: [UUID] = []
    private var recalledShelf: ShelfParkRecallPolicy.Session?
    private var recallReturnTask: Task<Void, Never>?
    private var recallReturnToken: UUID?

    // Install the global mouse-down monitor only while the feature is enabled.
    // The preferences observer reconciles its lifetime when the setting changes.
    private var outsideClickMonitor: Any?
    private var shortcutGlobalMonitor: Any?
    private var shortcutLocalMonitor: Any?
    private var pasteMonitor: Any?
    private var screenCaptureActive = false
    private var clipboardTimer: Timer?
    private var clipboardPreferencesObserver: NSObjectProtocol?
    private var missingSweepInterval: TimeInterval?
    private var folderMonitoringRequested = false
    private var clipboardChangeCount = 0
    private var clipboardWasEnabled = false
    private var welcomeWindow: NSWindow?
    func refreshKeyboardCleaningPin() {
        // Seed the menu once; subsequent changes are reflected on next opening.
        if let menu = statusItem?.menu, menu.items.isEmpty { rebuildStatusMenu(menu) }
    }

    @objc func openKeyboardCleaning() { KeyboardCleaningController.shared.show() }

    private func showFirstLaunchGuide() {
        guard !UserDefaults.standard.bool(forKey: "guide.welcomeShown") else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 440), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Welcome to DropShelf"
        window.isReleasedWhenClosed = false
        ShelfPopupWindowAppearance.apply(to: window)
        window.contentViewController = NSHostingController(rootView: ShelfQuickGuideView(whatsNew: false, onFinish: { [weak window] in window?.close() }).shelfPopupSurface())
        welcomeWindow = window
        UserDefaults.standard.set(true, forKey: "guide.welcomeShown")
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func updateClipboardMonitoring() {
        let enabled = UserDefaults.standard.bool(forKey: "clipboard.autoCollect")
        if enabled == (clipboardTimer != nil) { return }
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        clipboardWasEnabled = enabled
        clipboardChangeCount = NSPasteboard.general.changeCount
        guard enabled else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollClipboard() }
        }
        timer.tolerance = 0.3
        clipboardTimer = timer
    }

    private func pollClipboard() {
        let enabled = UserDefaults.standard.bool(forKey: "clipboard.autoCollect")
        guard enabled else { updateClipboardMonitoring(); return }
        let pb = NSPasteboard.general
        guard enabled, clipboardWasEnabled else { clipboardWasEnabled = enabled; clipboardChangeCount = pb.changeCount; return }
        guard pb.changeCount != clipboardChangeCount else { return }
        clipboardChangeCount = pb.changeCount
        let previousCount = manager.clipboardShelfID.map { manager.items(of: $0).count } ?? 0
        manager.collectClipboard(pb)
        if UserDefaults.standard.bool(forKey: "clipboard.showOnCopy"), let id = manager.clipboardShelfID,
           manager.items(of: id).count > previousCount {
            openPanel(for: id, nearCursor: true)
        }
    }

    @objc private func openClipboardShelf() { openPanel(for: manager.ensureClipboardShelf(), nearCursor: false) }
    func checkForUpdatesFromSettings() { updateController.updaterController.checkForUpdates(nil) }


    private func applyStatusIcon(dropping: Bool? = nil, awake: Bool? = nil) {
        if let dropping { dropTargetActive = dropping }
        if let awake { isKeepAwake = awake }
        guard let button = statusItem?.button else { return }
        let isDropping = dropTargetActive
        let isAwake = isKeepAwake
        let style = UserDefaults.standard.string(forKey: "shelf.menuBarIconStyle") ?? "Traditional"
        let signature = "\(isDropping)|\(isAwake)|\(style)"
        guard statusIconSignature != signature else { return }
        statusIconSignature = signature
        if !isDropping && !isAwake && style != "Traditional",
           let image = NSImage(systemSymbolName: style == "Stack" ? "square.stack" : "square.fill", accessibilityDescription: "DropShelf") {
            image.isTemplate = true
            button.image = image
            return
        }
        // Custom-drawn glyph: rounded-square outline with the dot fully
        // inside the frame at the top-right (the SF `app.badge` symbol
        // parks the dot at the corner so it pokes out of the outline).
        // When keep-awake is on, the body fills solid and the corner dot
        // becomes a knockout so the icon clearly reads as "active".
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let bodyRect = rect.insetBy(dx: 1.75, dy: 1.75)
            let body = NSBezierPath(roundedRect: bodyRect, xRadius: 4, yRadius: 4)
            if isAwake {
                NSColor.black.setFill()
                body.fill()
            } else {
                body.lineWidth = 1.6
                NSColor.black.setStroke()
                body.stroke()
            }

            // Slightly larger dot when a drop is active for visual emphasis.
            let dotSize: CGFloat = isDropping ? 5 : 4
            let inset: CGFloat = 3.5
            let dotRect = NSRect(
                x: rect.maxX - inset - dotSize,
                y: rect.maxY - inset - dotSize,
                width: dotSize,
                height: dotSize
            )
            let dotPath = NSBezierPath(ovalIn: dotRect)
            if isAwake {
                // Punch the corner dot out of the filled body so the awake
                // state still has a recognizable top-right pip silhouette.
                NSGraphicsContext.current?.compositingOperation = .clear
                dotPath.fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
            } else {
                NSColor.black.setFill()
                dotPath.fill()
            }
            return true
        }
        image.isTemplate = true
        button.image = image
    }

    func applyGeneralAppearance() {
        let defaults = UserDefaults.standard
        let dock = defaults.bool(forKey: "shelf.showInDock")
        let menu = defaults.object(forKey: "shelf.showInMenuBar") as? Bool ?? true
        if !dock { statusItem?.isVisible = true }
        NSApp.setActivationPolicy(dock ? .regular : .accessory)
        statusItem?.isVisible = menu || !dock
        applyStatusIcon()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettingsAction()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let item = NSMenuItem(title: "Settings…", action: #selector(openSettingsAction), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    private var collapsedSize: NSSize {
        let stored = UserDefaults.standard.object(forKey: "shelf.compactSizePercent") as? Int ?? 100
        let scale = CGFloat(min(150, max(90, stored))) / 100
        return NSSize(width: 210 * scale, height: 210 * scale)
    }
    private let dockedSize = NSSize(width: 44, height: 150)
    private let dockedOffscreen: CGFloat = 18

    /// Capture the frontmost visible expanded shelf before changing the lock.
    /// Never capture a docked window or the temporary tool panel dimensions.
    func currentExpandedShelfDimensions() -> String? {
        for window in NSApp.orderedWindows {
            guard let entry = panels.first(where: { $0.value === window }),
                  window.isVisible, expandedShelfIDs.contains(entry.key),
                  !dockedShelfIDs.contains(entry.key),
                  !ShelfToolRouter.activeShelves.contains(entry.key) else { continue }
            let size = window.frame.size
            let encoded = ShelfExpandedGeometry.encode(size)
            if ShelfExpandedGeometry.decode(encoded) != nil { return encoded }
        }
        return nil
    }

    private func expandedSize(for shelfID: UUID) -> NSSize {
        let defaults = UserDefaults.standard
        let percent = defaults.object(forKey: "shelf.expandedSizePercent") as? Int ?? 100
        let fixed = defaults.bool(forKey: "shelf.fixedExpandedSize")
        let screen = panels[shelfID]?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        let preferred = ShelfExpandedGeometry.preferred(percent: percent, fixed: fixed,
            custom: defaults.string(forKey: ShelfExpandedGeometry.dimensionsKey) ?? "", visible: visible)
        if fixed { return preferred }
        let metrics = expandedContentMetrics[shelfID]
        let count = metrics?.count ?? manager.items(of: shelfID).count
        let isList = defaults.string(forKey: "shelf.viewMode") == "list"
        let width = ShelfExpandedGeometry.adaptiveWidth(maximum: preferred.width, count: count, isList: isList)
        let showsSearch = metrics?.showsSearch ?? (defaults.object(forKey: "shelf.showSearch") as? Bool ?? true)
        let height = ShelfExpandedGeometry.adaptiveHeight(width: width, count: count, isList: isList, maximum: preferred.height, showsSearch: showsSearch)
        return NSSize(width: width, height: height)
    }

    // Docked-to-edge state.
    private var dockedShelfIDs: Set<UUID> = []
    private var preDockFrames: [UUID: NSRect] = [:]
    private var dockedFrames: [UUID: NSRect] = [:]
    private var windowMoveObserver: NSObjectProtocol?
    private var animatedPanelMoves: [ObjectIdentifier: UUID] = [:]
    private var deferredShelfResizeIDs: Set<UUID> = []
    private var shelfModeResizeCompletions: [UUID: () -> Void] = [:]

    // MARK: - Lifecycle

    func restartFolderMonitoring() {
        let requested = ShelfModuleLifecyclePolicy.monitorsEnabled(
            preference: ShelfAutomationPreferences.monitoringEnabled,
            enabledRuleCount: ShelfAutomationPreferences.rules().filter(\.enabled).count)
        guard requested != folderMonitoringRequested else { return }
        folderMonitoringRequested = requested
        if !requested { folderMonitor.stop(); return }
        folderMonitor.start { [weak self] rule, urls in
            guard let self else { return }
            let existing = self.monitoredShelves[rule.id]
            let id: UUID
            if !rule.newShelf, let existing, self.manager.shelf(id: existing) != nil { id = existing }
            else { id = self.manager.createShelf(); self.monitoredShelves[rule.id] = id; self.manager.renameShelf(id: id, to: URL(fileURLWithPath: rule.path).lastPathComponent) }
            // Bound each UI insertion batch; give the run loop a chance to handle Settings and input.
            for offset in stride(from: 0, to: urls.count, by: 12) {
                guard !Task.isCancelled, ShelfAutomationPreferences.monitoringEnabled else { break }
                let chunk = Array(urls[offset..<min(offset + 12, urls.count)])
                self.manager.addFiles(urls: chunk, to: id)
                if offset + 12 < urls.count { try? await Task.sleep(nanoseconds: 10_000_000) }
            }
            if !self.manager.items(of: id).isEmpty, self.panels[id]?.isVisible != true { self.openPanel(for: id, nearCursor: false) }
            if ShelfReleasePolicy.dynamicIsland && !urls.isEmpty { NotchIsland.shared.notifyWorkflow("Folder monitoring", detail: "\(urls.count) file(s) detected") }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Scratch cleanup is off the UI thread and leases exclude active editors.
        if ShelfReleasePolicy.videoEditor { Task.detached(priority: .utility) { ShelfVideoWorkspace.cleanAbandoned() } }
        restartFolderMonitoring()
        if ShelfReleasePolicy.dynamicIsland { NotchIsland.shared.start() }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let visible = Set(self.panels.filter { $0.value.isVisible || $0.value.attachedSheet != nil }.keys)
                self.manager.trimThumbnailCache(keeping: visible, forceCacheEviction: true)
            }
        }
        memoryPressureSource = pressure
        pressure.resume()
        NotificationCenter.default.addObserver(self, selector: #selector(resourceWindowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        let defaults = UserDefaults.standard
        // Prior releases could retain fixed dimensions and never auto-fit.
        // Start in automatic mode once; deliberate future fixed-size choices remain available.
        ShelfExpandedGeometry.migrateAutoFit(defaults)
        if !defaults.bool(forKey: "shelf.compactLayoutMigration2") {
            if defaults.string(forKey: ShelfExpandedGeometry.dimensionsKey) == "520,340" {
                defaults.removeObject(forKey: ShelfExpandedGeometry.dimensionsKey)
            }
            defaults.set(true, forKey: "shelf.compactLayoutMigration2")
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        applyStatusIcon(dropping: false)
        // Flip the glyph while any panel is being targeted by a drop so the
        // menubar mirrors the "ready to receive" state visually.
        statusItemIconCancellable = manager.$isAnyShelfDropTarget
            .removeDuplicates()
            .sink { [weak self] dropping in
                self?.applyStatusIcon(dropping: dropping)
                if !dropping {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, NSEvent.pressedMouseButtons == 0 else { return }
                        self.resumePendingParks()
                        if self.recalledShelf != nil, self.recallReturnTask == nil { self.scheduleRecallReturn() }
                    }
                }
            }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        applyGeneralAppearance()

        shakeDetector.shouldSuppress = { [weak self] in self?.manager.isDragging == true }
        shakeDetector.shouldSuppressAutomatic = { [weak self] in
            guard let self else { return false }
            return self.recalledShelf == nil && self.recallCandidate() == nil && self.panels.values.contains(where: { $0.isVisible })
        }
        shakeDetector.onFileDrag = { dragging in
            MainActor.assumeIsolated {
                ShelfStandaloneNotchDrop.shared.update(dragging: dragging)
            }
        }
        shakeDetector.onShake = { [weak self] in self?.handleShake() }
        shakeDetector.onGestureEnded = { [weak self] in
            MainActor.assumeIsolated {
                self?.scheduleRecallReturn()
                self?.resumePendingParks()
            }
        }
        shakeDetector.start()

        QuickLookController.shared.urlsProvider = { [weak self] in
            self?.urlsForKeyPanel() ?? []
        }

        installPasteShortcut()
        installShelfShortcuts()
        clipboardPreferencesObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.updateClipboardMonitoring()
                self?.installOutsideClickWatcher()
                self?.restartFolderMonitoring()
                self?.reconcileMissingFileSweepTimer()
            }
        }
        updateClipboardMonitoring()
        InstallerLifecycle.ejectAfterInstalledLaunch()
        refreshKeyboardCleaningPin()
        DispatchQueue.main.async { [weak self] in self?.showFirstLaunchGuide() }


        shelvesCancellable = manager.$shelves
            .sink { [weak self] shelves in
                guard let self else { return }
                let membership = shelves.map { shelf in
                    ShelfMembership(id: shelf.id, count: shelf.items.count,
                                    hasFiles: shelf.items.contains { $0.type != .text && $0.fileURL != nil })
                }
                guard self.lastShelfMembership != membership else { return }
                self.lastShelfMembership = membership
                self.reconcileEmptyEphemeralShelves(shelves)
                self.checkAutoPark(shelves)
                // @Published sends before assignment; read the committed model next turn.
                DispatchQueue.main.async { [weak self] in self?.reconcileMissingFileSweepTimer() }
            }

        installOutsideClickWatcher()
        dragLifecycleCancellable = manager.$isDragging.removeDuplicates().dropFirst().sink { [weak self] dragging in
            if !dragging {
                self?.scheduleResourceRecovery()
                DispatchQueue.main.async { [weak self] in self?.resumePendingParks(); self?.scheduleRecallReturn() }
            }
        }

        duplicateToastCancellable = manager.duplicateRejected
            .throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] shelfID in
                self?.showDuplicateToast(for: shelfID)
            }

        if ShelfReleasePolicy.dynamicIsland {
            islandProgressCancellable = Publishers.CombineLatest(conversionService.$progress, ocrService.$progress)
                .throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)
                .sink { conversion, ocr in NotchIsland.shared.updateProgress(conversion: conversion, ocr: ocr) }
        }

        conversionCompletedCancellable = conversionService.completed
            .sink { [weak self] (url, shelfID) in
                guard let self else { return }
                self.manager.addFile(url: url, to: shelfID)
                if ShelfReleasePolicy.dynamicIsland { NotchIsland.shared.notifyWorkflow("Conversion finished", detail: url.lastPathComponent) }
            }

        conversionFailedCancellable = conversionService.failed
            .sink { [weak self] error in
                // .cancelled is silent — the user initiated it, no toast needed.
                guard error != .cancelled else { return }
                self?.showConversionFailureToast(message: error.displayMessage)
            }

        ocrCompletedSearchableCancellable = ocrService.completedSearchable
            .sink { [weak self] (url, shelfID) in
                self?.manager.addFile(url: url, to: shelfID)
                if ShelfReleasePolicy.dynamicIsland { NotchIsland.shared.notifyWorkflow("Searchable PDF ready", detail: url.lastPathComponent) }
            }

        ocrCompletedExtractedCancellable = ocrService.completedExtracted
            .sink { [weak self] (text, shelfID) in
                self?.manager.addText(text, to: shelfID)
                if ShelfReleasePolicy.dynamicIsland { NotchIsland.shared.notifyWorkflow("Text extracted", detail: "Added to shelf") }
            }

        ocrFailedCancellable = ocrService.failed
            .sink { [weak self] error in
                guard error != .cancelled else { return }
                self?.showConversionFailureToast(message: error.displayMessage)
            }

        runShelfExpiryPrune()
        expiryTimer = Timer.scheduledTimer(
            withTimeInterval: 120, repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.runShelfExpiryPrune() }
        }

        expiryTimer?.tolerance = 20
        NotificationCenter.default.addObserver(self, selector: #selector(handleAppOrFocusChange),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(toolLifecycleChanged),
                                               name: .shelfToolLifecycleChanged, object: nil)
        manager.scheduleMissingFileSweep()
        reconcileMissingFileSweepTimer()
    }

    // An empty/text-only store has no disk sweep timer. Otherwise use the
    // real maintenance interval, not a 10s heartbeat that mostly does nothing.
    private func reconcileMissingFileSweepTimer() {
        let visible = panels.values.contains { $0.isVisible }
        let interval = ShelfModuleLifecyclePolicy.sweepInterval(hasFiles: manager.hasFileItems,
            visible: visible, constrained: ShelfCorePolicy.energyConstrained)
        guard interval != missingSweepInterval else { return }
        missingFileSweepTimer?.invalidate(); missingFileSweepTimer = nil
        missingSweepInterval = interval
        guard let interval else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.manager.scheduleMissingFileSweep()
                self?.reconcileMissingFileSweepTimer()
            }
        }
        timer.tolerance = interval * 0.25
        missingFileSweepTimer = timer
    }

    @objc private func handleAppOrFocusChange() {
        updateClipboardMonitoring()
        installOutsideClickWatcher()
        manager.scheduleMissingFileSweep()
        reconcileMissingFileSweepTimer()
    }

    @objc private func toolLifecycleChanged() {
        scheduleResourceRecovery()
        resumePendingParks()
        if recalledShelf != nil, NSEvent.pressedMouseButtons == 0, recallReturnTask == nil { scheduleRecallReturn() }
    }

    private func runShelfExpiryPrune() {
        let days = UserDefaults.standard.integer(forKey: "shelf.expiryDays")
        let clipboardDays = UserDefaults.standard.object(forKey: "shelf.expiryDays") as? Int ?? ShelfExpiry.tenDays.rawValue
        if !manager.isDragging { manager.pruneClipboard(olderThanDays: clipboardDays) }
        guard days != 0, !manager.isDragging, !screenCaptureActive else { return }
        let removed = manager.pruneShelves(olderThanDays: days)
        for shelfID in removed {
            discardShelfPanel(shelfID)
            ephemeralShelfIDs.remove(shelfID)
        }
        if manager.shelves.isEmpty {
            _ = manager.createShelf()
        }
    }

    private func urlsForKeyPanel() -> [URL] {
        guard let (shelfID, _) = panels.first(where: { $0.value.isKeyWindow })
                ?? panels.first(where: { $0.value.isVisible })
        else { return [] }
        guard !ShelfToolRouter.activeShelves.contains(shelfID) else { return [] }
        return manager.items(of: shelfID).compactMap { $0.fileURL }
    }

    // MARK: - Status menu

    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            if menu === self.recentStatusMenu {
                _ = self.buildRecentShelvesMenu(menu)
            } else if menu === self.statusItem?.menu {
                self.rebuildStatusMenu(menu)
            }
        }
    }

    @objc private func toggleScreenRecording() {
        if #available(macOS 15.0, *) {
            Task { @MainActor in
                let recorder = ShelfScreenRecorder.shared
                if recorder.recording { await recorder.stop() } else if !recorder.busy { recorder.openLauncher() }
            }
        }
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let keepAwake = NSMenuItem(
            title: L("Keep Mac Awake"),
            action: #selector(toggleKeepAwakeAction),
            keyEquivalent: ""
        )
        keepAwake.target = self
        keepAwake.state = isKeepAwake ? .on : .off
        if ShelfStatusMenuPreference.keepAwake.visible || isKeepAwake { menu.addItem(keepAwake) }

        let activateFor = NSMenuItem(title: L("Activate for"), action: nil, keyEquivalent: "")
        activateFor.submenu = buildKeepAwakeDurationsMenu()
        if ShelfStatusMenuPreference.activateFor.visible { menu.addItem(activateFor) }

        menu.addItem(.separator())

        let newShelf = NSMenuItem(
            title: L("New Shelf"),
            action: #selector(newShelfAction),
            keyEquivalent: "n"
        )
        newShelf.target = self
        ShelfShortcut.new.configure(newShelf)
        if ShelfStatusMenuPreference.newShelf.visible { menu.addItem(newShelf) }

        let newFromClip = NSMenuItem(
            title: "Clipboard Shelf",
            action: #selector(newShelfFromClipboardAction),
            keyEquivalent: "a"
        )
        newFromClip.target = self
        ShelfShortcut.clipboard.configure(newFromClip)
        if ShelfStatusMenuPreference.clipboard.visible { menu.addItem(newFromClip) }
        if ShelfStatusMenuPreference.productivity.visible {
            let tools = NSMenuItem(title: "Productivity Tools", action: #selector(openCommandBar), keyEquivalent: "k")
            tools.target = self; ShelfShortcut.commandBar.configure(tools)
            menu.addItem(tools)
        }

        let captureScreen = NSMenuItem(
            title: L("Capture Screen Text…"),
            action: #selector(captureScreenTextAction),
            keyEquivalent: "c"
        )
        captureScreen.target = self
        ShelfShortcut.capture.configure(captureScreen)
        if ShelfStatusMenuPreference.captureText.visible { menu.addItem(captureScreen) }
        if KeyboardCleaningController.enabled && ShelfStatusMenuPreference.keyboardCleaning.visible {
            let item = NSMenuItem(title: "Keyboard Cleaning…", action: #selector(openKeyboardCleaning), keyEquivalent: "")
            item.target = self
            ShelfShortcut.keyboardCleaning.configure(item)
            menu.addItem(item)
        }
        if #available(macOS 15.0, *) {
            let recorder = ShelfScreenRecorder.existing
            let busy = recorder?.busy == true
            if (UserDefaults.standard.bool(forKey: "recorder.featureEnabled") && ShelfStatusMenuPreference.captureStudio.visible) || busy {
                let item = NSMenuItem(title: busy ? "Stop Screen Recording" : "Record Screen…", action: #selector(toggleScreenRecording), keyEquivalent: "")
                (busy ? ShelfShortcut.stopRecording : ShelfShortcut.recordingControls).configure(item)
                item.target = self
                item.isEnabled = !busy || recorder?.recording == true
                menu.addItem(item)
            }
        }

        let recent = NSMenuItem(title: L("Recent Shelves"), action: nil, keyEquivalent: "")
        if ShelfStatusMenuPreference.recentShelves.visible {
            let submenu = NSMenu()
            submenu.addItem(NSMenuItem(title: "Loading…", action: nil, keyEquivalent: ""))
            submenu.delegate = self
            recentStatusMenu = submenu
            recent.submenu = submenu
            menu.addItem(recent)
        } else { recentStatusMenu = nil }
        if ShelfFavouriteItems.enabled && ShelfFavouriteItems.showInMenuBar { menu.addItem(ShelfFavouriteItems.menuItem()) }

        menu.addItem(.separator())

        let settings = NSMenuItem(
            title: L("Settings…"),
            action: #selector(openSettingsAction),
            keyEquivalent: ","
        )
        settings.target = self
        menu.addItem(settings)

        // Wire the menu item directly to SPUStandardUpdaterController so AppKit's
        // responder chain calls its `validateMenuItem(_:)` — the item auto-grays
        // out while a check or download is already in flight.
        let checkUpdates = NSMenuItem(
            title: L("Check for Updates…"),
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        checkUpdates.target = updateController.updaterController
        if ShelfStatusMenuPreference.checkUpdates.visible { menu.addItem(checkUpdates) }

        let quit = NSMenuItem(
            title: L("Quit"),
            action: #selector(NSApp.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quit)
        // Hide redundant separators when a whole group is switched off.
        for item in menu.items.reversed() where item.isSeparatorItem {
            guard let i = menu.items.firstIndex(of: item) else { continue }
            if i == 0 || i == menu.items.count - 1 || menu.items[i + 1].isSeparatorItem { menu.removeItem(item) }
        }
    }

    @objc private func toggleKeepAwakeAction() {
        setKeepAwake(!isKeepAwake)
    }

    @objc private func keepAwakeForAction(_ sender: NSMenuItem) {
        // representedObject carries the duration in seconds; nil = indefinite.
        let duration = sender.representedObject as? TimeInterval
        setKeepAwake(true, duration: duration)
    }

    /// Holds (or releases) an IOKit power-management assertion that prevents
    /// idle display sleep — which transitively blocks idle system sleep and
    /// the screen saver, matching Caffeine's behavior. When `duration` is
    /// non-nil, schedules an auto-off timer for that many seconds.
    private func setKeepAwake(_ enabled: Bool, duration: TimeInterval? = nil) {
        keepAwakeTimer?.invalidate()
        keepAwakeTimer = nil

        if enabled {
            if !isKeepAwake {
                var assertion: IOPMAssertionID = 0
                let result = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "DropShelf keep-awake" as CFString,
                    &assertion
                )
                guard result == kIOReturnSuccess else { return }
                keepAwakeAssertion = assertion
                applyStatusIcon(awake: true)
            }
            keepAwakeDuration = duration
            if let duration {
                keepAwakeTimer = Timer.scheduledTimer(
                    withTimeInterval: duration, repeats: false
                ) { [weak self] _ in
                    Task { @MainActor in self?.setKeepAwake(false) }
                }
            }
        } else if isKeepAwake {
            IOPMAssertionRelease(keepAwakeAssertion)
            keepAwakeAssertion = 0
            keepAwakeDuration = nil
            applyStatusIcon(awake: false)
        }
    }

    private func buildKeepAwakeDurationsMenu() -> NSMenu {
        let submenu = NSMenu()
        // (title, duration in seconds; nil = indefinite)
        let options: [(String, TimeInterval?)] = [
            (L("Indefinitely"), nil),
            (L("5 minutes"),  5 * 60),
            (L("10 minutes"), 10 * 60),
            (L("15 minutes"), 15 * 60),
            (L("20 minutes"), 20 * 60),
            (L("1 hour"),     60 * 60),
            (L("2 hours"),    2 * 60 * 60),
            (L("3 hours"),    3 * 60 * 60),
            (L("5 hours"),    5 * 60 * 60),
        ]
        for (title, duration) in options {
            let item = NSMenuItem(
                title: title,
                action: #selector(keepAwakeForAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = duration
            // Tick the row that matches the current state. "Indefinitely"
            // matches when keep-awake is on with no auto-off timer.
            if isKeepAwake, duration == keepAwakeDuration {
                item.state = .on
            }
            submenu.addItem(item)
        }
        return submenu
    }

    // All new tools share one compact window and existing shelf state.
    @objc private func openCommandBar() {
        let commands: [ShelfProductivityCommand] = [
            .init(title: "Clipboard History", symbol: "doc.on.clipboard", detail: "Search and reuse copied text, files and images", aliases: "pasteboard copy paste history") { [weak self] in self?.openClipboardHistory() },
            .init(title: "Permanent Shelves", symbol: "pin.fill", detail: "Create and reopen pinned shelves") { [weak self] in self?.openPermanentShelves() },
            .init(title: "Find Duplicate Files", symbol: "doc.on.doc", detail: "Compare file contents without deleting anything") { [weak self] in self?.openDuplicateFinder() },
            .init(title: "Target Size Compression", symbol: "arrow.down.right.and.arrow.up.left", detail: "JPEG quality search with an actual KB limit") { [weak self] in self?.openTargetCompression() },
            .init(title: "Multi-Step Automation", symbol: "arrow.triangle.branch", detail: "Run a saved JPEG processing workflow") { [weak self] in self?.openImageWorkflow() },
            .init(title: "Pin Screenshot", symbol: "photo", detail: "Float the last screenshot or choose an image") { [weak self] in self?.pinScreenshot() },
            .init(title: "New Shelf", symbol: "plus.square", detail: "Create an empty shelf") { [weak self] in self?.newShelfAction() },
            .init(title: "Undo Last File Action", symbol: "arrow.uturn.backward", detail: manager.undoSnapshot?.menuTitle ?? "No reversible action recorded", enabled: manager.canUndo) { [weak self] in self?.manager.performUndo() },
            .init(title: "Capture Screen Text", symbol: "text.viewfinder", detail: "Existing OCR tool") { [weak self] in self?.captureScreenTextAction() },
            .init(title: "Capture Selected Area", symbol: "viewfinder", detail: "Capture a screen region", aliases: "screenshot snip crop", enabled: ShelfScreenshots.enabled) { ShelfScreenshots.shared.capture(.area) },
            .init(title: "Clipboard Shelf", symbol: "tray.full", detail: "Open the existing clipboard shelf", aliases: "pasteboard") { [weak self] in self?.openClipboardShelf() },
            .init(title: "Capture Window", symbol: "macwindow", detail: "Capture a window", aliases: "screenshot", enabled: ShelfScreenshots.enabled) { ShelfScreenshots.shared.capture(.window) },
            .init(title: "Capture Entire Screen", symbol: "display", detail: "Capture the display", aliases: "screenshot", enabled: ShelfScreenshots.enabled) { ShelfScreenshots.shared.capture(.screen) },
            .init(title: "Keyboard Cleaning", symbol: "keyboard", detail: "Open keyboard cleaning mode", enabled: KeyboardCleaningController.enabled) { [weak self] in self?.openKeyboardCleaning() },
            .init(title: "Settings", symbol: "gearshape", detail: "Open DropShelf settings") { [weak self] in self?.openSettingsAction() }
        ]
        ShelfProductivityWindow.shared.show("DropShelf Command Bar", size: CGSize(width: 490, height: 430)) { ShelfCommandBarView(commands: commands) }
    }
    private func openClipboardHistory() {
        ShelfProductivityWindow.shared.show("Clipboard History", size: CGSize(width: 520, height: 420)) {
            ShelfClipboardHistoryView(manager: manager, openShelf: { [weak self] in self?.openClipboardShelf() })
        }
    }
    private func openPermanentShelves() {
        ShelfProductivityWindow.shared.show("Permanent Shelves", size: CGSize(width: 520, height: 360)) {
            ShelfPermanentShelvesView(manager: manager, open: { [weak self] id in self?.openPanel(for: id, nearCursor: false) }, create: { [weak self] in self?.newPermanentShelf() })
        }
    }
    private func newPermanentShelf() {
        guard let name = PDFToolkit.prompt("New permanent shelf", detail: "This shelf is saved and excluded from automatic expiry.", initial: "Permanent Shelf") else { return }
        let id = manager.createShelf(); manager.renameShelf(id: id, to: name); manager.setShelfPinned(id: id, true); manager.flushStore()
        openPanel(for: id, nearCursor: false)
    }
    private func openDuplicateFinder() {
        let picker = NSOpenPanel(); picker.title = "Choose files or folders to compare"; picker.canChooseFiles = true; picker.canChooseDirectories = true; picker.allowsMultipleSelection = true
        guard picker.runModal() == .OK else { return }; let urls = picker.urls
        ShelfProductivityWindow.shared.show("Duplicate File Finder", size: CGSize(width: 620, height: 430)) { ShelfDuplicateFinderView(selected: urls) }
    }
    private func openTargetCompression() {
        let picker = NSOpenPanel(); picker.title = "Choose JPEG image"; picker.allowedContentTypes = [.jpeg]; picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let url = picker.url else { return }
        guard let raw = PDFToolkit.prompt("Target size (KB)", detail: "JPEG only. 1 KB = 1,000 bytes. Dimensions stay unchanged. A new copy is created.", initial: "200") else { return }
        guard let limit = ShelfProductivityPolicy.byteLimit(raw) else { ShelfDataLocation.alert("Invalid target", "Enter a whole number of KB between 1 and 1,000,000."); return }
        ShelfProductivityWindow.shared.show("Target Size Compression", size: CGSize(width: 440, height: 310)) {
            ShelfTargetCompressionView(source: url, limit: limit, onResult: { [weak self] output in
                guard let self else { return }; _ = self.createIslandShelf([output])
            })
        }
    }
    private func openImageWorkflow() {
        let picker = NSOpenPanel(); picker.title = "Choose JPEG images for workflow"; picker.allowedContentTypes = [.jpeg]; picker.allowsMultipleSelection = true
        guard picker.runModal() == .OK, !picker.urls.isEmpty else { return }; let inputs = picker.urls
        ShelfProductivityWindow.shared.show("Multi-Step Automation", size: CGSize(width: 500, height: 390)) {
            ShelfImageWorkflowView(inputs: inputs, onResult: { [weak self] output in _ = self?.createIslandShelf(output) })
        }
    }
    private func pinScreenshot() {
        let last = ShelfScreenshots.shared.lastScreenshot
        let alert = NSAlert(); alert.messageText = "Pin Screenshot"; alert.informativeText = "Keep an image floating above other windows. Only one pin is open at a time."
        let hasLast = last.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if hasLast { alert.addButton(withTitle: "Pin last screenshot") }
        alert.addButton(withTitle: "Choose Image…"); alert.addButton(withTitle: "Cancel")
        let result = alert.runModal()
        if hasLast, result == .alertFirstButtonReturn, let last { ShelfPinnedScreenshot.shared.show(last); return }
        guard result == (hasLast ? .alertSecondButtonReturn : .alertFirstButtonReturn) else { return }
        let picker = NSOpenPanel(); picker.allowedContentTypes = [.image]; picker.allowsMultipleSelection = false
        if picker.runModal() == .OK, let url = picker.url { ShelfPinnedScreenshot.shared.show(url) }
    }

    // One delayed recovery pass after closing windows, never a permanent timer.
    private func scheduleResourceRecovery() {
        resourceRecoveryTask?.cancel()
        resourceRecoveryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.resourceRecoveryTask = nil
            guard !self.manager.isDragging, !DragInitiatorView.hasActiveDrag else { return }
            // A visible shelf or a running embedded tool protects its own content,
            // but must not keep previews belonging to unrelated closed shelves alive.
            let visible = Set(self.panels.filter { $0.value.isVisible || $0.value.attachedSheet != nil }.keys)
            self.manager.trimThumbnailCache(keeping: visible)
        }
    }

    @objc private func resourceWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === settingsWindow || window === welcomeWindow {
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, !window.isVisible else { return }
                if self.settingsWindow === window {
                    window.contentViewController = nil; self.settingsWindow = nil
                }
                if self.welcomeWindow === window {
                    window.contentViewController = nil; self.welcomeWindow = nil
                }
            }
        }
        scheduleResourceRecovery()
    }

    private func discardShelfPanel(_ id: UUID) {
        cancelPark(id); forgetRecall(id)
        parkedShelfIDs.remove(id)
        parkedOrder.removeAll { $0 == id }
        manager.suspendPreviewDemand(in: id)
        guard let panel = panels.removeValue(forKey: id) else { return }
        panel.orderOut(nil)
        reconcileMissingFileSweepTimer()
        // Do not dismantle a hosting hierarchy while executing its button action.
        if panel.attachedSheet == nil && !ShelfToolRouter.activeShelves.contains(id) {
            DispatchQueue.main.async { panel.contentView = nil }
        }
        scheduleResourceRecovery()
    }

    @objc private func openSettingsAction() {
        if settingsWindow == nil {
            let hosting = NSHostingController(rootView: SettingsView())
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 660), styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
            // Set once at creation; the title doesn't refresh on language
            // change. Pre-existing accepted limitation from v1.4.
            window.title = "DropShelf Settings"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
            window.isMovable = true
            window.isMovableByWindowBackground = false
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.toolbar = nil
            window.appearance = nil
            window.backgroundColor = .clear
            window.isOpaque = false
            // The hosting view fills a native material container, including
            // the titlebar. A transparent titlebar alone leaves the backing
            // window surface visible above SwiftUI's safe area.
            let container = NSVisualEffectView(frame: hosting.view.frame)
            container.material = .sidebar
            container.blendingMode = .behindWindow
            container.state = .active
            let controller = NSViewController()
            controller.view = container
            controller.addChild(hosting)
            hosting.view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(hosting.view)
            NSLayoutConstraint.activate([
                hosting.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                hosting.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                hosting.view.topAnchor.constraint(equalTo: container.topAnchor),
                hosting.view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            window.contentViewController = controller
            window.contentMinSize = NSSize(width: 680, height: 520)
            window.setContentSize(NSSize(width: 700, height: 660))
            window.isReleasedWhenClosed = false
            window.center()
            window.setFrameAutosaveName("DropShelfSettingsWindowCompactV4")
            window.initialFirstResponder = hosting.view
            window.makeFirstResponder(hosting.view)
            settingsWindow = window
        }
        // Accessory app: temporarily bring to front so the window receives focus.
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func buildRecentShelvesMenu(_ submenu: NSMenu) -> NSMenu {
        submenu.removeAllItems()

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true

        // Pinned shelves float to the top; remaining shelves stay in
        // most-recent-first order (the tail of the array is newest).
        let nonEmpty = manager.shelves.filter { !$0.items.isEmpty }
        let pinned = nonEmpty.filter { $0.pinned }.reversed()
        let rest = nonEmpty.filter { !$0.pinned }.reversed()
        let ordered = Array(pinned) + Array(rest)

        var shown = 0
        for shelf in ordered {
            shown += 1
            let item = NSMenuItem(
                title: "",
                action: #selector(openShelfAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = shelf.id

            let title: String
            let displayName = shelf.displayShelfName(intelligent: UserDefaults.standard.bool(forKey: "shelf.intelligentNames"))
            if let n = displayName {
                title = n
            } else if shelf.items.count == 1 {
                title = shelf.items[0].displayName
            } else {
                title = String(format: L("%lld Files"), shelf.items.count)
            }
            var subtitle = formatter.string(from: shelf.createdAt)
            if displayName != nil {
                let count = shelf.items.count == 1
                    ? L("1 file")
                    : String(format: L("%lld files"), shelf.items.count)
                subtitle = "\(count) · \(subtitle)"
            }

            let attr = NSMutableAttributedString()
            if shelf.pinned {
                let pin = NSTextAttachment()
                pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
                attr.append(NSAttributedString(attachment: pin))
                attr.append(NSAttributedString(string: " "))
            }
            attr.append(NSAttributedString(string: title + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.labelColor,
            ]))
            attr.append(NSAttributedString(string: subtitle, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            item.attributedTitle = attr

            if let accentImage = recentMenuIcon(for: shelf) {
                item.image = accentImage
            } else if let first = shelf.items.first, let url = first.fileURL {
                let icon = NSWorkspace.shared.icon(forFile: url.path)
                icon.size = NSSize(width: 28, height: 28)
                item.image = icon
            }
            submenu.addItem(item)
        }

        if shown == 0 {
            let empty = NSMenuItem(title: L("No Recent Shelves"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            submenu.addItem(.separator())
            let clear = NSMenuItem(
                title: L("Clear Recent Shelves"),
                action: #selector(clearAllShelvesAction),
                keyEquivalent: ""
            )
            clear.target = self
            submenu.addItem(clear)
        }

        return submenu
    }

    /// When the shelf has an accent (color or emoji), render a 28×28 swatch
    /// for the menu item icon so the accent dominates the visual identity.
    /// Returns nil when no accent is set, letting the caller fall back to
    /// the file icon.
    private func recentMenuIcon(for shelf: Shelf) -> NSImage? {
        guard let accent = shelf.accent else { return nil }
        let size = NSSize(width: 28, height: 28)
        switch accent {
        case .color(let hex):
            return NSImage(size: size, flipped: false) { rect in
                let path = NSBezierPath(ovalIn: rect.insetBy(dx: 4, dy: 4))
                (NSColor(hex: hex) ?? .systemGray).setFill()
                path.fill()
                NSColor.black.withAlphaComponent(0.15).setStroke()
                path.lineWidth = 0.5
                path.stroke()
                return true
            }
        case .emoji(let glyph):
            return NSImage(size: size, flipped: false) { rect in
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 18)
                ]
                let s = (glyph as NSString)
                let measured = s.size(withAttributes: attrs)
                let origin = NSPoint(
                    x: rect.midX - measured.width / 2,
                    y: rect.midY - measured.height / 2
                )
                s.draw(at: origin, withAttributes: attrs)
                return true
            }
        }
    }

    // Reuse the existing shelf store and presentation; no second file database.
    @discardableResult
    func createIslandShelf(_ urls: [URL], reuse: Bool = false) -> Bool {
        let valid = urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
        guard urls.isEmpty || !valid.isEmpty else { return false }
        let recent = manager.shelves.reversed().map(\.id)
        let visible = recent.filter { panels[$0]?.isVisible == true }
        let key = visible.filter { panels[$0]?.isKeyWindow == true }
        let target = IslandShelfRoute.choose(reuse: reuse && !urls.isEmpty, visible: key + visible, recent: recent, clipboard: manager.clipboardShelfID, busy: Set(ShelfToolRouter.activeShelves))
        let id = target ?? manager.createShelf()
        for url in valid { _ = manager.addFile(url: url, to: id) }
        openPanel(for: id, nearCursor: false)
        return true
    }

    func openIslandClipboard() { openClipboardShelf() }

    @objc private func newShelfAction() {
        let shelfID = manager.createShelf()
        openPanel(for: shelfID, nearCursor: false)
    }

    @objc private func newShelfFromClipboardAction() {
        manager.collectClipboard(NSPasteboard.general)
        clipboardChangeCount = NSPasteboard.general.changeCount
        openClipboardShelf()
    }

    func presentScreenshot(_ url: URL, destination: String) {
        let id: UUID
        if destination == "Dedicated screenshot shelf" {
            if let saved = ShelfScreenshots.shared.dedicatedShelf, manager.shelf(id: saved) != nil { id = saved }
            else { id = manager.createShelf(); manager.renameShelf(id: id, to: "Screenshots"); ShelfScreenshots.shared.rememberShelf(id) }
        } else if destination == "Existing shelf" {
            id = activeOrNewShelfID()
        } else { id = manager.createShelf() }
        _ = manager.addFile(url: url, to: id)
        openPanel(for: id, nearCursor: false)
        // Captures may populate the model before its panel is visible. Arm
        // placement after opening, including an existing screenshot shelf.
        if UserDefaults.standard.bool(forKey: "shelf.autoParkTopRight"),
           !expandedShelfIDs.contains(id), recalledShelf?.id != id {
            schedulePark(id)
        }
    }

    @objc private func captureScreenTextAction() { captureScreenText() }

    func captureScreenText(from shelfID: UUID? = nil) {
        guard !screenCaptureActive else { return }
        screenCaptureActive = true
        Task { @MainActor in
            defer { screenCaptureActive = false }
            do {
                let change = NSPasteboard.general.changeCount
                guard let text = try await ScreenOCR.captureAndExtractText() else { return }
                let clipboardID = manager.saveCapturedText(text)
                if let shelfID, shelfID != clipboardID, manager.shelf(id: shelfID) != nil,
                   !manager.items(of: shelfID).contains(where: { $0.textContent == text.text && $0.translation == text.metadata }) {
                    manager.addText(text.text, to: shelfID, translation: text.metadata)
                    manager.flushStore()
                }
                let pb = NSPasteboard.general
                if pb.changeCount == change {
                    pb.clearContents(); pb.setString(text.text, forType: .string)
                    clipboardChangeCount = pb.changeCount
                }
                openPanel(for: clipboardID, nearCursor: true)
                if ShelfReleasePolicy.dynamicIsland { NotchIsland.shared.notifyWorkflow("Screen text captured", detail: "Added to Clipboard Shelf") }
                if let notice = text.notice { showConversionFailureToast(message: notice) }
                else { showConversionFailureToast(message: "OCR text saved to Clipboard Shelf") }
            } catch let error as OCRError {
                guard error != .cancelled else { return }
                showConversionFailureToast(message: error.displayMessage)
            } catch {
                showConversionFailureToast(message: error.localizedDescription)
            }
        }
    }

    private func activeOrNewShelfID() -> UUID {
        if let keyID = panels.first(where: { $0.value.isKeyWindow })?.key {
            return keyID
        }
        if let visibleID = panels.first(where: { $0.value.isVisible })?.key {
            return visibleID
        }
        if let lastID = manager.shelves.last(where: { $0.id != manager.clipboardShelfID })?.id {
            return lastID
        }
        return manager.createShelf()
    }

    @objc private func openShelfAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        openPanel(for: id, nearCursor: false)
    }

    @objc private func clearAllShelvesAction() {
        // Pinned shelves are deliberately preserved — the pin is the user's
        // signal to keep that shelf around regardless of cleanup actions, and
        // matches the auto-expiry behavior (which also skips pinned shelves).
        for shelf in manager.shelves where !shelf.pinned && !ShelfToolRouter.activeShelves.contains(shelf.id) {
            discardShelfPanel(shelf.id)
            manager.removeShelf(id: shelf.id)
            ephemeralShelfIDs.remove(shelf.id)
        }
        if manager.shelves.isEmpty {
            _ = manager.createShelf()
        }
    }

    // MARK: - Shake

    private func handleShake() {
        guard !manager.isDragging, !DragInitiatorView.hasActiveDrag, (!ShelfReleasePolicy.dynamicIsland || !NotchIsland.shared.claimsDropLocation(NSEvent.mouseLocation)), !ShelfStandaloneNotchDrop.shared.claims(NSEvent.mouseLocation) else { return }
        // Recall the last eligible parked shelf once per external drag.
        if recallParkedShelf() { return }
        // Ignore further shakes while a shake-created shelf is still pending.
        // Otherwise rapid shakes pile up panels and only the latest one's
        // release watcher survives, leaving earlier empties on screen.
        if let pending = pendingShelfID,
           let panel = panels[pending], panel.isVisible {
            return
        }
        let shelfID = manager.createShelf()
        ephemeralShelfIDs.insert(shelfID)
        pendingShelfID = shelfID
        itemCountOnShakeOpen = 0
        openPanel(for: shelfID, nearCursor: true)
        armShakeReleaseWatcher(for: shelfID)
    }

    private func armShakeReleaseWatcher(for shelfID: UUID) {
        disarmShakeReleaseWatcher()

        let handle: (NSEvent) -> Void = { [weak self] _ in
            guard let self else { return }
            self.disarmShakeReleaseWatcher()
            // Drop handlers run asynchronously after mouseUp — NSItemProvider
            // load + temp-file write + MainActor hop. 1.2s gives the chain
            // time to land before we decide whether to close the shelf.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                if self.manager.items(of: shelfID).count == self.itemCountOnShakeOpen,
                   let panel = self.panels[shelfID], panel.isVisible {
                    panel.orderOut(nil)
                    self.manager.removeShelf(id: shelfID)
                    self.discardShelfPanel(shelfID)
                    self.ephemeralShelfIDs.remove(shelfID)
                }
                self.pendingShelfID = nil
            }
        }

        shakeReleaseGlobalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: .leftMouseUp
        ) { event in
            handle(event)
        }
        shakeReleaseLocalMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .leftMouseUp
        ) { event in
            handle(event)
            return event
        }
    }

    // MARK: - Auto-close on empty

    private func reconcileEmptyEphemeralShelves(_ shelves: [Shelf]) {
        let existingIDs = Set(shelves.map { $0.id })

        // Remove closed merged shelf panels on the next runloop (Published emits before assignment).
        let removed = Set(panels.keys).subtracting(existingIDs)
        if !removed.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for id in removed where self.manager.shelf(id: id) == nil {
                    self.cancelPark(id)
                    self.discardShelfPanel(id)
                }
            }
        }
        // Drop tracking for shelves that no longer exist.
        ephemeralShelfIDs.formIntersection(existingIDs)
        dockedShelfIDs.formIntersection(existingIDs)
        preDockFrames = preDockFrames.filter { existingIDs.contains($0.key) }
        // A populated shelf stays open until explicitly dismissed.
        expandedShelfIDs.formIntersection(existingIDs)
        expandedContentMetrics = expandedContentMetrics.filter { existingIDs.contains($0.key) }
        deferredShelfResizeIDs.formIntersection(existingIDs)
        shelfModeResizeCompletions = shelfModeResizeCompletions.filter { existingIDs.contains($0.key) }
        dockedFrames = dockedFrames.filter { existingIDs.contains($0.key) }
        ShelfToolRouter.activeShelves.formIntersection(existingIDs)
    }

    private func disarmShakeReleaseWatcher() {
        if let m = shakeReleaseGlobalMonitor { NSEvent.removeMonitor(m) }
        if let m = shakeReleaseLocalMonitor { NSEvent.removeMonitor(m) }
        shakeReleaseGlobalMonitor = nil
        shakeReleaseLocalMonitor = nil
    }

    // MARK: - Panel management

    func convertShelfItems(_ items: [ShelfItem], shelfID: UUID, target: ConversionTarget) {
        for item in items {
            guard let url = item.fileURL, conversionService.progress[item.id] == nil else { continue }
            conversionService.enqueue(sourceItemID: item.id, shelfID: shelfID, source: url, target: target)
        }
    }
    func revealMergedShelves(_ ids: [UUID]) {
        for id in ids where manager.shelf(id: id) != nil { openPanel(for: id, nearCursor: false) }
    }
    func mergeShelves(_ sources: [UUID], into destination: UUID) {
        guard conversionService.progress.isEmpty, ocrService.progress.isEmpty else {
            ShelfDataLocation.alert("Merge Shelves", "Wait for file processing to finish."); return
        }
        if manager.mergeShelves(sources, into: destination) > 0 { openPanel(for: destination, nearCursor: false) }
        else { ShelfDataLocation.alert("Merge Shelves", "No unique items could be moved. Duplicates and busy shelves are left unchanged.") }
    }
    // Option-drag a shelf handle onto another shelf to merge; plain dragging only moves the window.
    func mergeDraggedShelf(window: NSWindow, point: NSPoint) -> Bool {
        guard let source = panels.first(where: { $0.value === window })?.key else { return false }
        let candidates = panels.filter { $0.key != source && $0.value.isVisible && $0.value.frame.contains(point) }
        guard candidates.count == 1, let target = candidates.first?.key,
              manager.mergeTargets(excluding: target).contains(where: { $0.id == source }) else { return false }
        mergeShelves([source], into: target)
        return true
    }
    private func openPanel(for shelfID: UUID, nearCursor: Bool) {
        defer { reconcileMissingFileSweepTimer() }
        // Drop any items whose files have disappeared since we last looked,
        // so a freshly-opened panel never shows ghost entries.
        manager.scheduleMissingFileSweep()
        manager.restoreThumbnails(in: shelfID)

        let panel: FloatingPanel<ShelfContainerView>
        if let existing = panels[shelfID] {
            panel = existing
        } else {
            panel = makePanel(for: shelfID)
            panels[shelfID] = panel
        }

        let expanded = expandedShelfIDs.contains(shelfID)
        let size = expanded ? expandedSize(for: shelfID) : collapsedSize

        if ShelfToolRouter.activeShelves.contains(shelfID) {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        if shelfModeResizeCompletions[shelfID] != nil {
            // A request to show the same shelf must not interrupt its morph.
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if nearCursor {
            cancelPark(shelfID); forgetRecall(shelfID)
            parkedShelfIDs.remove(shelfID)
            parkedOrder.removeAll { $0 == shelfID }
            positionPanelNearCursor(panel, size: size)
        } else if panel.frame.size == .zero || !panel.isVisible {
            positionPanelBelowStatusItem(panel, size: size)
        }

        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        resumePendingParks()
    }

    private func hideIdleDockedPanel(for shelfID: UUID) {
        guard let panel = panels[shelfID], panel.isVisible,
              dockedShelfIDs.contains(shelfID),
              manager.shelf(id: shelfID)?.pinned != true,
              !manager.items(of: shelfID).isEmpty else { return }
        // Keep the shelf model; discard only the window so reopening starts clean.
        discardShelfPanel(shelfID)
        dockedShelfIDs.remove(shelfID)
        dockedFrames.removeValue(forKey: shelfID)
        preDockFrames.removeValue(forKey: shelfID)
        expandedShelfIDs.remove(shelfID)
        expandedContentMetrics.removeValue(forKey: shelfID)
        shelfModeResizeCompletions.removeValue(forKey: shelfID)
        deferredShelfResizeIDs.remove(shelfID)
        if dockedShelfIDs.isEmpty { removeWindowMoveObserver() }
    }

    private func hidePanel(for shelfID: UUID) {
        cancelPark(shelfID); forgetRecall(shelfID)
        parkedShelfIDs.remove(shelfID)
        parkedOrder.removeAll { $0 == shelfID }
        panels[shelfID]?.orderOut(nil)
        manager.suspendPreviewDemand(in: shelfID)
        reconcileMissingFileSweepTimer()
        scheduleResourceRecovery()
        // A dismissed shelf needs its model, not a live blur/hosting window.
        // Leave active tools and attached sheets intact. Reopen in compact mode.
        if let panel = panels[shelfID], !ShelfToolRouter.activeShelves.contains(shelfID), panel.attachedSheet == nil {
            discardShelfPanel(shelfID)
            expandedShelfIDs.remove(shelfID)
            expandedContentMetrics.removeValue(forKey: shelfID)
            shelfModeResizeCompletions.removeValue(forKey: shelfID)
            deferredShelfResizeIDs.remove(shelfID)
            dockedShelfIDs.remove(shelfID)
            dockedFrames.removeValue(forKey: shelfID)
            preDockFrames.removeValue(forKey: shelfID)
            if dockedShelfIDs.isEmpty { removeWindowMoveObserver() }
        }
        // Empty shelves are invisible in Recent Shelves, so dismissing them
        // would otherwise leave a zombie behind. Tear them down completely
        // when the user clicks X on an empty shelf.
        if manager.items(of: shelfID).isEmpty, shelfID != manager.clipboardShelfID, manager.shelf(id: shelfID)?.pinned != true {
            discardShelfPanel(shelfID)
            ephemeralShelfIDs.remove(shelfID)
            manager.removeShelf(id: shelfID)
        }
    }

    private func makePanel(for shelfID: UUID) -> FloatingPanel<ShelfContainerView> {
        let rect = NSRect(origin: .zero, size: collapsedSize)
        let isEphemeral = ephemeralShelfIDs.contains(shelfID)
        let panel = FloatingPanel(contentRect: rect) { [weak self, manager, conversionService, ocrService] in
            ShelfContainerView(
                manager: manager,
                conversionService: conversionService,
                ocrService: ocrService,
                shelfID: shelfID,
                isEphemeral: isEphemeral,
                onClose: { self?.hidePanel(for: shelfID) },
                onIdleHideDocked: { self?.hideIdleDockedPanel(for: shelfID) },
                onResize: { expanded in self?.setPanelExpanded(shelfID, expanded: expanded) },
                onModeResize: { expanded, completion in
                    guard let self else { completion(); return }
                    self.setPanelExpanded(shelfID, expanded: expanded, completion: completion)
                },
                onExpandedMetrics: { metrics in
                    guard let self, self.expandedShelfIDs.contains(shelfID), self.expandedContentMetrics[shelfID] != metrics else { return }
                    let previousSize = self.expandedSize(for: shelfID)
                    self.expandedContentMetrics[shelfID] = metrics
                    if self.expandedSize(for: shelfID) != previousSize {
                        self.setPanelExpanded(shelfID, expanded: true)
                    }
                },
                onDockChanged: { docked in self?.setPanelDocked(shelfID, docked: docked) },
                sizeForShelf: { expanded in
                    guard let self else { return .zero }
                    return expanded ? self.expandedSize(for: shelfID) : self.collapsedSize
                }
            )
        }
        // Native order-in animation competes with the app's own frame motion.
        panel.animationBehavior = .none
        panel.liveResizeDelegate.minimumSize = { [weak self] in
            guard let self, self.expandedShelfIDs.contains(shelfID), !self.dockedShelfIDs.contains(shelfID),
                  !ShelfToolRouter.activeShelves.contains(shelfID) else { return nil }
            return CGSize(width: 340, height: ShelfExpandedGeometry.minimumManualHeight)
        }
        panel.delegate = panel.liveResizeDelegate
        return panel
    }

    private func finishShelfModeResize(_ shelfID: UUID) {
        // Remove before invoking: completion may start a queued opposite mode.
        let completion = shelfModeResizeCompletions.removeValue(forKey: shelfID)
        completion?()
    }

    private func setPanelExpanded(_ shelfID: UUID, expanded: Bool, completion: (() -> Void)? = nil) {
        if let completion {
            forgetRecall(shelfID)
            shelfModeResizeCompletions[shelfID] = completion
            // Explicit user interaction takes priority over an automatic park
            // that has not begun. An in-flight park is still allowed to finish.
            cancelPark(shelfID)
        }
        if expanded { expandedShelfIDs.insert(shelfID) }
        else { expandedShelfIDs.remove(shelfID); expandedContentMetrics.removeValue(forKey: shelfID) }
        guard !ShelfToolRouter.activeShelves.contains(shelfID), !dockedShelfIDs.contains(shelfID), let panel = panels[shelfID] else {
            finishShelfModeResize(shelfID)
            return
        }
        // Never start competing AppKit frame animations. Keep the latest
        // logical mode/metrics and apply them after the active animation.
        if animatedPanelMoves[ObjectIdentifier(panel)] != nil {
            deferredShelfResizeIDs.insert(shelfID)
            return
        }
        guard !panel.inLiveResize else {
            finishShelfModeResize(shelfID)
            return
        }
        let newSize = expanded ? expandedSize(for: shelfID) : collapsedSize
        guard abs(panel.frame.width - newSize.width) > 1 || abs(panel.frame.height - newSize.height) > 1 else {
            finishShelfModeResize(shelfID)
            return
        }
        let shouldRepark = parkJobs[shelfID] != nil
        if shouldRepark { cancelPark(shelfID) }

        let currentFrame = panel.frame
        let topY = currentFrame.maxY
        let centerX = currentFrame.midX

        var originX = centerX - newSize.width / 2
        var originY = topY - newSize.height

        if let screenFrame = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            originX = max(screenFrame.minX + 8,
                          min(originX, screenFrame.maxX - newSize.width - 8))
            originY = max(screenFrame.minY + 8, min(originY, screenFrame.maxY - newSize.height - 8))
        }

        let newFrame = NSRect(x: originX, y: originY,
                              width: newSize.width, height: newSize.height)

        animate(panel: panel, to: newFrame)
        if shouldRepark { schedulePark(shelfID, delay: 520_000_000) }
    }

    private func setPanelDocked(_ shelfID: UUID, docked: Bool) {
        guard !ShelfToolRouter.activeShelves.contains(shelfID), let panel = panels[shelfID] else { return }

        cancelPark(shelfID); forgetRecall(shelfID)
        parkedShelfIDs.remove(shelfID)
        parkedOrder.removeAll { $0 == shelfID }
        if docked {
            let frame = panel.frame
            let visible = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? frame
            preDockFrames[shelfID] = NSRect(x: max(visible.minX, min(frame.minX, visible.maxX - frame.width)),
                                           y: max(visible.minY, min(frame.minY, visible.maxY - frame.height)),
                                           width: frame.width, height: frame.height)
            dockedShelfIDs.insert(shelfID)
            installWindowMoveObserverIfNeeded()

            let currentFrame = panel.frame
            let screenFrame = panel.screen?.visibleFrame
                ?? NSScreen.main?.visibleFrame
                ?? currentFrame
            // Position so the right-side curve sits past the screen edge,
            // giving a flat flush-to-edge look on the visible side.
            let originX = screenFrame.maxX - dockedSize.width + dockedOffscreen
            var originY = currentFrame.midY - dockedSize.height / 2
            originY = max(screenFrame.minY + 4,
                          min(originY, screenFrame.maxY - dockedSize.height - 4))
            let newFrame = NSRect(
                x: originX, y: originY,
                width: dockedSize.width, height: dockedSize.height
            )
            dockedFrames[shelfID] = newFrame
            animate(panel: panel, to: newFrame)
        } else {
            dockedShelfIDs.remove(shelfID)
            dockedFrames.removeValue(forKey: shelfID)
            if dockedShelfIDs.isEmpty { removeWindowMoveObserver() }
            let size = expandedShelfIDs.contains(shelfID) ? expandedSize(for: shelfID) : collapsedSize
            var restore: NSRect
            if let saved = preDockFrames.removeValue(forKey: shelfID) {
                restore = NSRect(x: saved.midX - size.width / 2, y: saved.maxY - size.height,
                                 width: size.width, height: size.height)
            } else {
                let currentFrame = panel.frame
                let screenFrame = panel.screen?.visibleFrame
                    ?? NSScreen.main?.visibleFrame
                    ?? currentFrame
                let originX = max(screenFrame.minX + 8,
                                  screenFrame.maxX - size.width - 8)
                let originY = max(screenFrame.minY + 8,
                                  currentFrame.midY - size.height / 2)
                restore = NSRect(origin: NSPoint(x: originX, y: originY), size: size)
            }
            if let visible = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
                restore = ShelfExpandedGeometry.clampedFrame(restore, in: visible)
            }
            animate(panel: panel, to: restore)
        }
    }

    // MARK: - Auto-park

    private func checkAutoPark(_ shelves: [Shelf]) {
        let live = Set(shelves.map(\.id))
        for id in Array(parkJobs.keys) where !live.contains(id) { cancelPark(id) }
        parkedShelfIDs.formIntersection(live)
        pendingParkIDs.formIntersection(live)
        parkedOrder.removeAll { !live.contains($0) }
        lastItemCounts = lastItemCounts.filter { live.contains($0.key) }
        let enabled = UserDefaults.standard.bool(forKey: "shelf.autoParkTopRight")
        for shelf in shelves {
            let previous = lastItemCounts[shelf.id]
            let prev = previous ?? 0
            let now = shelf.items.count
            lastItemCounts[shelf.id] = now
            if now == 0 {
                cancelPark(shelf.id)
                forgetRecall(shelf.id)
                parkedShelfIDs.remove(shelf.id)
                parkedOrder.removeAll { $0 == shelf.id }
            }
            if enabled, previous != nil, prev == 0, now > 0, !parkedShelfIDs.contains(shelf.id) {
                schedulePark(shelf.id)
            }
        }
    }

    private func cancelPark(_ id: UUID) {
        pendingParkIDs.remove(id)
        parkMoveTokens.removeValue(forKey: id)
        parkJobs.removeValue(forKey: id)?.cancel()
        parkTokens.removeValue(forKey: id)
    }

    private func schedulePark(_ id: UUID, delay: UInt64 = 180_000_000, retryInterrupted: Bool = true) {
        cancelPark(id)
        pendingParkIDs.insert(id)
        let token = UUID()
        parkTokens[id] = token
        parkJobs[id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.parkTokens[id] == token {
                    self.parkJobs.removeValue(forKey: id)
                    self.parkTokens.removeValue(forKey: id)
                }
            }
            do {
                try await Task.sleep(nanoseconds: delay)
                // Bounded retries only during a pending placement. A drag
                // end or a completed shelf morph can re-arm a deferred move.
                for attempt in 0..<40 {
                    guard !Task.isCancelled, self.parkTokens[id] == token else { return }
                    guard UserDefaults.standard.bool(forKey: "shelf.autoParkTopRight"),
                          self.manager.shelf(id: id) != nil, !self.manager.items(of: id).isEmpty,
                          !self.dockedShelfIDs.contains(id), self.recalledShelf?.id != id else {
                        self.pendingParkIDs.remove(id); return
                    }
                    if let panel = self.panels[id], panel.isVisible,
                       self.canMoveParkedPanel(id, panel: panel), NSEvent.pressedMouseButtons == 0,
                       !self.manager.isAnyShelfDropTarget {
                        guard let screen = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
                        let position = ShelfScreenPosition(rawValue: UserDefaults.standard.string(forKey: "shelf.autoParkPosition") ?? "") ?? .topRight
                        let occupied = self.panels.compactMap { entry -> NSRect? in
                            guard entry.key != id, entry.value.isVisible, entry.value.frame.intersects(screen) else { return nil }
                            return entry.value.frame
                        }
                        let target = position.origin(for: panel.frame.size, in: screen, avoiding: occupied)
                        let frame = NSRect(origin: target, size: panel.frame.size)
                        self.parkMoveTokens[id] = token
                        self.animatePlacement(panel: panel, to: frame) { [weak self, weak panel] in
                            guard let self, let panel, self.parkMoveTokens[id] == token else { return }
                            self.parkMoveTokens.removeValue(forKey: id)
                            guard self.panels[id] === panel, panel.isVisible,
                                  UserDefaults.standard.bool(forKey: "shelf.autoParkTopRight") else {
                                self.pendingParkIDs.remove(id); return
                            }
                            guard ShelfParkRecallPolicy.framesMatch(panel.frame, frame) else {
                                // One retry for an interrupted native glide, not an endless loop.
                                if retryInterrupted, NSEvent.pressedMouseButtons == 0,
                                   self.canMoveParkedPanel(id, panel: panel) {
                                    self.schedulePark(id, delay: 100_000_000, retryInterrupted: false)
                                }
                                return
                            }
                            self.parkedShelfIDs.insert(id)
                            self.parkedOrder.removeAll { $0 == id }
                            self.parkedOrder.append(id)
                            self.pendingParkIDs.remove(id)
                        }
                        return
                    }
                    if attempt < 39 { try await Task.sleep(nanoseconds: 50_000_000) }
                }
            } catch { /* Cancelled by a new resize, user action or shutdown. */ }
        }
    }

    // MARK: - Recall a parked shelf for the next external drag

    private func canMoveParkedPanel(_ id: UUID, panel: NSPanel) -> Bool {
        panel.isVisible && panel.attachedSheet == nil && !panel.inLiveResize &&
        !manager.isDragging && !DragInitiatorView.hasActiveDrag &&
        animatedPanelMoves[ObjectIdentifier(panel)] == nil &&
        shelfModeResizeCompletions[id] == nil && !ShelfToolRouter.activeShelves.contains(id)
    }

    private func resumePendingParks(excluding excluded: UUID? = nil) {
        guard UserDefaults.standard.bool(forKey: "shelf.autoParkTopRight") else {
            for id in Array(pendingParkIDs) { cancelPark(id) }
            return
        }
        for id in Array(pendingParkIDs) where id != excluded && parkJobs[id] == nil {
            guard let panel = panels[id], panel.isVisible,
                  animatedPanelMoves[ObjectIdentifier(panel)] == nil else { continue }
            schedulePark(id)
        }
    }

    private func recallCandidate() -> UUID? {
        guard UserDefaults.standard.bool(forKey: "shelf.autoParkTopRight"),
              UserDefaults.standard.object(forKey: "shelf.recallParkedOnDrag") as? Bool ?? true,
              recalledShelf == nil, !manager.isAnyShelfDropTarget else { return nil }
        return ShelfParkRecallPolicy.candidate(order: parkedOrder, eligible: Set(parkedOrder.filter { id in
            guard let panel = panels[id], canMoveParkedPanel(id, panel: panel),
                  !expandedShelfIDs.contains(id), !dockedShelfIDs.contains(id),
                  manager.shelf(id: id)?.pinned != true, !manager.items(of: id).isEmpty,
                  parkJobs[id] == nil else { return false }
            return true
        }))
    }

    private func recallParkedShelf() -> Bool {
        if recalledShelf != nil { return true }
        guard let id = recallCandidate(), let panel = panels[id] else { return false }
        let cursor = NSEvent.mouseLocation
        // Never move a drop target out from under the pointer.
        if panels.values.contains(where: { $0.isVisible && $0.frame.insetBy(dx: -24, dy: -24).contains(cursor) }) { return true }
        let home = panel.frame
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main,
              ShelfExpandedGeometry.fit(home.size, within: screen.visibleFrame.size, margin: 12) == home.size else { return true }
        guard let target = nearCursorFrame(size: home.size),
              !ShelfParkRecallPolicy.framesMatch(home, target) else { return true }
        // Store the destination before the animation. A quick mouse-up must
        // not mistake a mid-flight frame for a manual window move.
        recalledShelf = .init(id: id, home: home, recalled: target)
        panel.orderFrontRegardless()
        animatePlacement(panel: panel, to: target)
        return true
    }

    private func scheduleRecallReturn() {
        guard let session = recalledShelf, recallReturnTask == nil,
              NSEvent.pressedMouseButtons == 0 else { return }
        let token = UUID()
        recallReturnToken = token
        recallReturnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.recallReturnToken == token { self.recallReturnTask = nil; self.recallReturnToken = nil }
            }
            do {
                // Allow native drop callbacks to finish before moving the window.
                try await Task.sleep(nanoseconds: 180_000_000)
                for attempt in 0..<40 {
                    guard !Task.isCancelled, self.recallReturnToken == token,
                          self.recalledShelf == session else { return }
                    guard let panel = self.panels[session.id], panel.isVisible,
                          !self.dockedShelfIDs.contains(session.id), !self.expandedShelfIDs.contains(session.id) else {
                        self.forgetRecall(session.id)
                        return
                    }
                    if ShelfParkRecallPolicy.canReturn(
                        moving: self.animatedPanelMoves[ObjectIdentifier(panel)] != nil,
                        mouseDown: NSEvent.pressedMouseButtons != 0,
                        dropTarget: self.manager.isAnyShelfDropTarget),
                       self.canMoveParkedPanel(session.id, panel: panel) {
                        guard ShelfParkRecallPolicy.unchanged(session, current: panel.frame) else {
                            self.forgetRecall(session.id)
                            return
                        }
                        let screens = NSScreen.screens.map(\.visibleFrame)
                        let home = ShelfParkRecallPolicy.returnOrigin(session, screens: screens)
                        self.recalledShelf = nil
                        self.animatePlacement(panel: panel, to: NSRect(origin: home, size: panel.frame.size))
                        return
                    }
                    if attempt < 39 { try await Task.sleep(nanoseconds: 50_000_000) }
                }
            } catch { /* A newer gesture or an explicit move superseded this return. */ }
        }
    }

    private func forgetRecall(_ id: UUID) {
        guard recalledShelf?.id == id else { return }
        recallReturnTask?.cancel(); recallReturnTask = nil; recallReturnToken = nil
        recalledShelf = nil
        parkedShelfIDs.remove(id)
        parkedOrder.removeAll { $0 == id }
    }

    func didManuallyMoveShelf(_ window: NSWindow) {
        guard let id = panels.first(where: { $0.value === window })?.key else { return }
        cancelPark(id); forgetRecall(id)
        parkedShelfIDs.remove(id)
        parkedOrder.removeAll { $0 == id }
    }

    // MARK: - Close on outside click

    private func installOutsideClickWatcher() {
        guard UserDefaults.standard.bool(forKey: "shelf.closeOnOutsideClick") else {
            if let monitor = outsideClickMonitor { NSEvent.removeMonitor(monitor) }
            outsideClickMonitor = nil
            return
        }
        guard outsideClickMonitor == nil else { return }
        // Global monitor only fires for clicks NOT in our app, so clicks on
        // the panels themselves (and on our menu bar item) don't trigger
        // this — exactly the semantics we want.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleOutsideClick()
            }
        }
    }

    private func handleOutsideClick() {
        guard UserDefaults.standard.bool(forKey: "shelf.closeOnOutsideClick") else { return }
        let visible = panels.filter { $0.value.isVisible }
        guard !visible.isEmpty else { return }
        let location = NSEvent.mouseLocation
        // Inside-panel safety net: a click that lands on a panel's frame is
        // treated as inside even if the global monitor still routed it to
        // us (e.g. the panel is non-activating and the OS counted the click
        // as "outside the app").
        let inside = visible.contains { $0.value.frame.contains(location) }
        guard !inside else { return }
        // Only collapse panels that are currently in expanded mode — the
        // user wants the detail view to fold back to the pill, not for the
        // whole shelf to disappear.
        for shelfID in expandedShelfIDs where visible.keys.contains(shelfID) {
            manager.collapseRequested.send(shelfID)
        }
    }

    private func animatePlacement(panel: NSPanel, to frame: NSRect, completion: (() -> Void)? = nil) {
        let distance = hypot(frame.minX - panel.frame.minX, frame.minY - panel.frame.minY)
        animate(panel: panel, to: frame, duration: ShelfParkRecallPolicy.moveDuration(distance: distance), placementCompletion: completion)
    }

    private func animate(panel: NSPanel, to frame: NSRect, duration: TimeInterval = ActionPanelResizePolicy.morphDuration, placementCompletion: (() -> Void)? = nil) {
        guard panel.frame != frame else {
            if let shelfID = panels.first(where: { $0.value === panel })?.key,
               animatedPanelMoves[ObjectIdentifier(panel)] == nil {
                finishShelfModeResize(shelfID)
            }
            placementCompletion?()
            return
        }
        let key = ObjectIdentifier(panel), token = UUID()
        animatedPanelMoves[key] = token
        ShelfFrameAnimator.animate(panel, to: frame, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, duration: duration) { [weak self] in
            guard let self, self.animatedPanelMoves[key] == token else { return }
            self.animatedPanelMoves.removeValue(forKey: key)
            placementCompletion?()
            guard let shelfID = self.panels.first(where: { $0.value === panel })?.key else { return }
            if self.deferredShelfResizeIDs.remove(shelfID) != nil {
                // Keep the mode completion pending until the final size, not
                // just the first animation, has been reached.
                self.setPanelExpanded(shelfID, expanded: self.expandedShelfIDs.contains(shelfID))
            } else {
                self.finishShelfModeResize(shelfID)
            }
            // A failed placement stays pending until another lifecycle event;
            // do not create an endless retry/animation chain on this callback.
            self.resumePendingParks(excluding: placementCompletion == nil ? nil : shelfID)
            if self.recalledShelf?.id == shelfID, NSEvent.pressedMouseButtons == 0 { self.scheduleRecallReturn() }
        }
    }

    // MARK: - Docked drag-off detection

    private func installWindowMoveObserverIfNeeded() {
        guard windowMoveObserver == nil else { return }
        windowMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let window = note.object as? NSPanel else { return }
            Task { @MainActor in self.handleDockedPanelMoved(window) }
        }
    }

    private func removeWindowMoveObserver() {
        if let obs = windowMoveObserver {
            NotificationCenter.default.removeObserver(obs)
            windowMoveObserver = nil
        }
    }

    private func handleDockedPanelMoved(_ window: NSPanel) {
        if animatedPanelMoves[ObjectIdentifier(window)] != nil { return }
        guard let (shelfID, _) = panels.first(where: { $0.value === window }) else { return }
        guard dockedShelfIDs.contains(shelfID) else { return }
        guard let anchored = dockedFrames[shelfID] else { return }

        let dx = abs(window.frame.minX - anchored.minX)
        let dy = abs(window.frame.minY - anchored.minY)
        guard dx > 4 || dy > 4 else { return }

        undockInPlace(shelfID: shelfID, fromFrame: window.frame)
    }

    private func undockInPlace(shelfID: UUID, fromFrame: NSRect) {
        guard let panel = panels[shelfID] else { return }
        dockedShelfIDs.remove(shelfID)
        dockedFrames.removeValue(forKey: shelfID)
        preDockFrames.removeValue(forKey: shelfID)
        if dockedShelfIDs.isEmpty { removeWindowMoveObserver() }

        let size = expandedShelfIDs.contains(shelfID) ? expandedSize(for: shelfID) : collapsedSize
        // Keep the current top-left roughly where the user let go.
        let topY = fromFrame.maxY
        let newFrame = NSRect(
            x: fromFrame.minX,
            y: topY - size.height,
            width: size.width,
            height: size.height
        )
        animate(panel: panel, to: newFrame)
        manager.undockRequested.send(shelfID)
    }

    // MARK: - Positioning

    private func positionPanelNearCursor(_ panel: NSPanel, size: NSSize) {
        guard let frame = nearCursorFrame(size: size) else { return }
        panel.setFrame(frame, display: true)
    }

    private func nearCursorFrame(size: NSSize) -> NSRect? {
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(cursor) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return nil }
        let size = ShelfExpandedGeometry.fit(size, within: frame.size, margin: 12)

        let edgeMargin: CGFloat = 12
        let dockThreshold: CGFloat = 72
        let cursorGap: CGFloat = 16

        let distLeft = cursor.x - frame.minX
        let distRight = frame.maxX - cursor.x
        let distTop = frame.maxY - cursor.y
        let distBottom = cursor.y - frame.minY

        var originX: CGFloat
        if distRight < dockThreshold {
            originX = frame.maxX - size.width - edgeMargin
        } else if distLeft < dockThreshold {
            originX = frame.minX + edgeMargin
        } else {
            let rightCandidate = cursor.x + cursorGap
            originX = rightCandidate + size.width <= frame.maxX - edgeMargin
                ? rightCandidate
                : cursor.x - size.width - cursorGap
        }

        var originY: CGFloat
        if distTop < dockThreshold {
            originY = frame.maxY - size.height - edgeMargin
        } else if distBottom < dockThreshold {
            originY = frame.minY + edgeMargin
        } else {
            let belowCandidate = cursor.y - size.height - cursorGap
            originY = belowCandidate >= frame.minY + edgeMargin
                ? belowCandidate
                : cursor.y + cursorGap
        }

        originX = max(frame.minX + edgeMargin,
                      min(originX, frame.maxX - size.width - edgeMargin))
        originY = max(frame.minY + edgeMargin,
                      min(originY, frame.maxY - size.height - edgeMargin))

        return NSRect(origin: NSPoint(x: originX, y: originY), size: size)
    }

    private func positionPanelBelowStatusItem(_ panel: NSPanel, size: NSSize) {
        let location = UserDefaults.standard.string(forKey: "shelf.defaultLocation") ?? "Menu bar"
        if let position = ShelfScreenPosition(rawValue: location),
           let frame = (statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame {
            let fitted = NSSize(width: min(size.width, max(1, frame.width - 24)), height: min(size.height, max(1, frame.height - 24)))
            panel.setFrame(NSRect(origin: position.origin(for: fitted, in: frame), size: fitted), display: true)
            return
        }
        guard
            let button = statusItem.button,
            let buttonWindow = button.window
        else {
            if let frame = NSScreen.main?.visibleFrame {
                let fitted = ShelfExpandedGeometry.fit(size, within: frame.size)
                panel.setFrame(NSRect(origin: ShelfScreenPosition.topRight.origin(for: fitted, in: frame), size: fitted), display: true)
            }
            return
        }

        let buttonFrameOnScreen = buttonWindow.convertToScreen(
            button.convert(button.bounds, to: nil)
        )
        let screenFrame = buttonWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let size = ShelfExpandedGeometry.fit(size, within: screenFrame.size)
        let gap: CGFloat = 8

        var originX = buttonFrameOnScreen.midX - size.width / 2
        originX = max(screenFrame.minX + 8,
                      min(originX, screenFrame.maxX - size.width - 8))
        let originY = max(screenFrame.minY + 8, buttonFrameOnScreen.minY - size.height - gap)

        panel.setFrame(NSRect(origin: NSPoint(x: originX, y: originY), size: size),
                       display: true)
    }

    // MARK: - Duplicate toast

    private func showDuplicateToast(for shelfID: UUID) {
        guard let shelfPanel = panels[shelfID], shelfPanel.isVisible else { return }
        showToast(L("toast.duplicate"), near: shelfPanel)
    }

    func showOCRNotice(_ message: String) { showConversionFailureToast(message: message) }

    private func showConversionFailureToast(message: String) {
        // Reuse the toast panel infrastructure with custom text. If no shelf
        // panel is currently visible, fall back to a banner attached to the
        // first available shelf, or no-op (we'd rather drop the toast than
        // pop a modal).
        guard let firstVisible = panels.first(where: { $0.value.isVisible }) else {
            NSLog("Shelf: \(message) (no visible panel for toast)")
            return
        }
        showToast(message, near: firstVisible.value)
    }

    private func showToast(_ message: String, near shelfPanel: NSPanel) {
        let panel = makeToastPanel(message: message)
        toastPanel?.orderOut(nil)
        toastPanel = panel

        let shelfFrame = shelfPanel.frame
        let size = NSSize(width: shelfFrame.width, height: 56)
        let gap: CGFloat = 10
        var originX = shelfFrame.midX - size.width / 2
        var originY = shelfFrame.minY - size.height - gap

        if let screenFrame = shelfPanel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            originX = max(screenFrame.minX + 8,
                          min(originX, screenFrame.maxX - size.width - 8))
            if originY < screenFrame.minY + 8 {
                // Not enough room below; show above the shelf instead.
                originY = shelfFrame.maxY + gap
            }
        }

        panel.setFrame(
            NSRect(origin: NSPoint(x: originX, y: originY), size: size),
            display: true
        )
        panel.orderFront(nil)

        toastHideTimer?.invalidate()
        toastHideTimer = Timer.scheduledTimer(
            withTimeInterval: toastVisibleDuration,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.toastPanel?.orderOut(nil)
                self?.toastPanel = nil
                self?.toastHideTimer = nil
            }
        }
    }

    private func makeToastPanel(message: String) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 56),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .utilityWindow

        let hosting = NSHostingView(rootView: ToastView(message: message))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView(frame: panel.contentView?.bounds ?? .zero)
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        panel.contentView = container
        return panel
    }

    // MARK: - Quit

    func applicationWillTerminate(_ notification: Notification) {
        resourceRecoveryTask?.cancel(); resourceRecoveryTask = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: .shelfToolLifecycleChanged, object: nil)
        memoryPressureSource?.cancel(); memoryPressureSource = nil
        ShelfScreenshots.shared.cancel()
        if ShelfReleasePolicy.dynamicIsland { NotchIsland.shared.hide() }
        ShelfStandaloneNotchDrop.shared.hide()
        KeyboardCleaningController.shared.stop()
        folderMonitor.stop()
        shakeDetector.stop()
        recallReturnTask?.cancel(); recallReturnTask = nil; recalledShelf = nil
        toastHideTimer?.invalidate(); toastHideTimer = nil
        setKeepAwake(false)
        if let observer = windowMoveObserver { NotificationCenter.default.removeObserver(observer); windowMoveObserver = nil }
        for id in Array(parkJobs.keys) { cancelPark(id) }
        ShelfScreenshotHotKeys.shared.stop()
        if let monitor = shortcutGlobalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = shortcutLocalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = pasteMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = outsideClickMonitor { NSEvent.removeMonitor(monitor) }
        missingFileSweepTimer?.invalidate()
        expiryTimer?.invalidate()
        clipboardTimer?.invalidate()
        if let observer = clipboardPreferencesObserver { NotificationCenter.default.removeObserver(observer) }
        clipboardPreferencesObserver = nil
        disarmShakeReleaseWatcher()
        manager.flushStore()
        conversionService.cancelAll()
        ocrService.cancelAll()
    }

    private func installShelfShortcuts() {
        ShelfScreenshotHotKeys.shared.onProductivityShortcut = { [weak self] shortcut in
            switch shortcut {
            case .commandBar: self?.openCommandBar()
            case .clipboardHistory: self?.openClipboardHistory()
            default: break
            }
        }
        ShelfScreenshotHotKeys.shared.start()
        shortcutGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in _ = self?.handleShelfShortcut(event) }
        }
        shortcutLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleShelfShortcut(event) == true ? nil : event
        }
    }

    private func handleShelfShortcut(_ event: NSEvent) -> Bool {
        guard !ShelfShortcut.recording, let shortcut = ShelfShortcut.allCases.first(where: { !$0.isRegisteredHotKey && $0.matches(event) }) else { return false }
        if !event.isARepeat {
            switch shortcut {
            case .screenshotScreen: ShelfScreenshots.shared.capture(.screen)
            case .screenshotWindow: ShelfScreenshots.shared.capture(.window)
            case .screenshotArea: ShelfScreenshots.shared.capture(.area)
            case .commandBar: openCommandBar()
            case .clipboardHistory: openClipboardHistory()
            case .new: newShelfAction()
            case .clipboard: newShelfFromClipboardAction()
            case .capture: captureScreenTextAction()
            case .keyboardCleaning: openKeyboardCleaning()
            case .islandTimer: if ShelfReleasePolicy.dynamicIsland { NotchIsland.shared.showTimerSetup() }
            case .recordingControls:
                if #available(macOS 15.0, *) { ShelfScreenRecorder.shared.openLauncher() }
            case .stopRecording:
                if #available(macOS 15.0, *) { Task { await ShelfScreenRecorder.existing?.stop() } }
            case .pauseRecording:
                if #available(macOS 15.0, *) { ShelfScreenRecorder.existing?.togglePause() }
            }
        }
        return true
    }

    // MARK: - Paste shortcut

    private func installPasteShortcut() {
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard let (shelfID, _) = self.panels.first(where: { $0.value === (event.window ?? NSApp.keyWindow) }) else {
                return event
            }
            if ShelfToolRouter.activeShelves.contains(shelfID) {
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                if (event.keyCode == 53 && modifiers.isEmpty) || (modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "w") {
                    NotificationCenter.default.post(name: .shelfToolBackRequested, object: shelfID)
                    return nil
                }
                // Do not steal Cmd-A/C/V/Z from an action panel's text fields.
                return event
            }
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor { return event }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if self.expandedShelfIDs.contains(shelfID), event.keyCode == 53, modifiers.isEmpty {
                self.manager.deselectAllRequested.send(shelfID)
                return nil
            }
            if self.expandedShelfIDs.contains(shelfID), modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "a" {
                self.manager.deselectAllRequested.send(shelfID)
                return nil
            }
            guard modifiers == .command else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v":
                let added = self.manager.addFromClipboard(to: shelfID)
                return added > 0 ? nil : event
            case "a":
                guard self.expandedShelfIDs.contains(shelfID) else { return event }
                // Forward to the expanded view via Combine; it owns the
                // selection state and decides what "all" means in the
                // current view (shelf root vs folder browse).
                self.manager.selectAllRequested.send(shelfID)
                return nil
            case "c":
                self.manager.copyRequested.send(shelfID)
                return nil
            case "z":
                guard self.manager.canUndo else { return event }
                self.manager.performUndo()
                return nil
            default:
                return event
            }
        }
    }
}

private struct ToastView: View {
    let message: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.85))
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.92))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        )
    }
}
