import AppKit
import SwiftUI

enum ShelfExpiry: Int, CaseIterable, Identifiable {
    case never = 0
    case tenMinutes = -10
    case fifteenMinutes = -15
    case oneHour = -60
    case oneDay = 1
    case sevenDays = 7
    case tenDays = 10
    case thirtyDays = 30

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .never: return L("Never")
        case .tenMinutes: return "After 10 minutes"
        case .fifteenMinutes: return "After 15 minutes"
        case .oneHour: return "After 1 hour"
        case .oneDay: return L("After 1 day")
        case .sevenDays: return L("After 7 days")
        case .tenDays: return L("After 10 days")
        case .thirtyDays: return L("After 30 days")
        }
    }
}

enum ShelfActivation: String, CaseIterable, Identifiable {
    case instant, oneSecond, twoSeconds, dragOnly, shakeOnly, doubleClick, singleClick, halfSecond
    var id: String { rawValue }
    var label: String {
        switch self {
        case .doubleClick: return "Double-click"
        case .singleClick: return "Single-click"
        case .halfSecond: return "Hover for 0.5 seconds"
        case .instant: return "Instant hover"
        case .oneSecond: return "Hover for 1 second"
        case .twoSeconds: return "Hover for 2 seconds"
        case .dragOnly: return "While dragging files only"
        case .shakeOnly: return "Shake / click only"
        }
    }
    var delay: Double? {
        switch self {
        case .halfSecond: return 0.5
        case .instant: return 0
        case .oneSecond: return 1
        case .twoSeconds: return 2
        default: return nil
        }
    }
}

enum ShelfSummon: String, CaseIterable, Identifiable {
    case instant, oneSecond, twoSeconds, shakeOnly
    var id: String { rawValue }
    var label: String {
        switch self {
        case .instant: return "Immediately while dragging a file"
        case .oneSecond: return "After dragging for 1 second"
        case .twoSeconds: return "After dragging for 2 seconds"
        case .shakeOnly: return "Shake only"
        }
    }
    var delay: Double? {
        switch self {
        case .instant: return 0
        case .oneSecond: return 1
        case .twoSeconds: return 2
        case .shakeOnly: return nil
        }
    }
}

// Two logical groups share the available width only when both columns fit.
// Layout, rather than conditional view reconstruction, preserves controls and focus.
struct ShelfSettingsPair<Left: View, Right: View>: View {
    @Environment(\.shelfWideSettings) private var wide
    private let left: Left
    private let right: Right
    private let allowColumns: Bool

    init(allowColumns: Bool = true, @ViewBuilder left: () -> Left, @ViewBuilder right: () -> Right) {
        self.allowColumns = allowColumns
        self.left = left()
        self.right = right()
    }

    var body: some View {
        let layout = wide && allowColumns
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 11))
        layout {
            VStack(alignment: .leading, spacing: 11) { left }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: 11) { right }
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

// Provider cards become a three-column overview only when the shared rail is wide.
// Each provider retains the same button, observed object and sheet in either layout.
struct ShelfCloudProviderLayout<First: View, Second: View, Third: View>: View {
    @Environment(\.shelfWideSettings) private var wide
    private let first: First
    private let second: Second
    private let third: Third
    init(@ViewBuilder first: () -> First, @ViewBuilder second: () -> Second, @ViewBuilder third: () -> Third) {
        self.first = first(); self.second = second(); self.third = third()
    }
    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 10)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
        layout {
            first.frame(maxWidth: .infinity, alignment: .leading)
            if !wide { Divider() }
            second.frame(maxWidth: .infinity, alignment: .leading)
            if !wide { Divider() }
            third.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ShelfCloudProviderLabel<Mark: View>: View {
    @Environment(\.shelfWideSettings) private var wide
    let title: String
    let status: String
    private let mark: Mark
    init(title: String, status: String, @ViewBuilder mark: () -> Mark) {
        self.title = title; self.status = status; self.mark = mark()
    }
    var body: some View {
        Group {
            if wide {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        mark
                        Text(title).fontWeight(.medium)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    Text(status).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
            } else {
                HStack(spacing: 8) {
                    mark
                    Text(title)
                    Spacer(minLength: 6)
                    Text(status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }.padding(4)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct ShelfWideSettingsKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var shelfWideSettings: Bool {
        get { self[ShelfWideSettingsKey.self] }
        set { self[ShelfWideSettingsKey.self] = newValue }
    }
}

struct SettingsView: View {
    @AppStorage("shelf.monitor.enabled") private var monitoringEnabled = true
    @AppStorage("favouriteItems.enabled") private var favouriteItemsEnabled = false
    @AppStorage("shelf.intelligentNames") private var intelligentNames = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var showActionPreferences = false
    @State private var showShortcuts = false
    @AppStorage("shelf.shakeSensitivity") private var shakeSensitivity = "Default"
    @AppStorage("shelf.modifierActivation") private var modifierActivation = "Off"
    @AppStorage("shelf.defaultLocation") private var defaultLocation = "Menu bar"
    @AppStorage("shelf.sortOrder") private var sortOrder = "Date Added"
    @AppStorage("shelf.idleCollapseSeconds") private var idleCollapseSeconds = 0
    @AppStorage("shelf.idleDockSeconds") private var idleDockSeconds = 0
    @AppStorage("shelf.idleHideDockedSeconds") private var idleHideDockedSeconds = 0
    @AppStorage("shelf.celebration") private var celebration = true
    @AppStorage("pdf.wordMode") private var pdfWordMode = "automatic"
    @AppStorage("shelf.closeAfterDrag") private var closeAfterDrag = false
    @AppStorage("shelf.edgeDock") private var edgeDock = true
    @AppStorage("shelf.shakeEnabled") private var shakeEnabled = true
    @AppStorage("shelf.handleGlow") private var handleGlow = true
    @AppStorage("shelf.summon") private var summon: ShelfSummon = .instant
    @AppStorage("shelf.activation") private var activation: ShelfActivation = .oneSecond
    @AppStorage("shelf.expiryDays") private var expiryDays: Int = ShelfExpiry.tenDays.rawValue
    @AppStorage("shelf.autoParkTopRight") private var autoParkTopRight: Bool = false
    @AppStorage("shelf.autoParkPosition") private var autoParkPosition = "Top right"
    @AppStorage("shelf.recallParkedOnDrag") private var recallParkedOnDrag = true
    @AppStorage("shelf.closeOnOutsideClick") private var closeOnOutsideClick: Bool = false
    @AppStorage("SUEnableAutomaticChecks") private var autoCheckUpdates: Bool = true
    @AppStorage("clipboard.showOnCopy") private var clipboardShowOnCopy = false
    @AppStorage("keyboardCleaning.enabled") private var keyboardCleaningEnabled = true
    @AppStorage("keyboardCleaning.seconds") private var keyboardCleaningSeconds = 120
    @AppStorage("clipboard.autoCollect") private var clipboardAutoCollect = false
    private enum GuidePresentation: String, Identifiable {
        case quickGuide, whatsNew
        var id: String { rawValue }
    }
    @State private var guide: GuidePresentation?

    /// Source of truth is whether our LaunchAgent plist exists in
    /// `~/Library/LaunchAgents/`. Mirrored into local state so the toggle
    /// stays in sync if the file is removed externally.
    @State private var launchAtLogin: Bool = LaunchAtLoginManager.isEnabled

    @State private var pickedLanguage: AppLanguage = LanguagePreference.current

    @State private var section = "Shelf Activation"
    @State private var showingPermissions = false
    @AppStorage("shelf.notchIsland.headerSwipes") private var islandHeaderSwipes = true
    @AppStorage("shelf.notchIsland.hideFullscreen") private var islandHideFullscreen = false
    @AppStorage("shelf.notchIsland.vpnActivity") private var islandVPNActivity = false
    @AppStorage("shelf.notchIsland.downloadEnabled") private var islandDownloadEnabled = false
    @AppStorage("shelf.notchIsland.downloadFolder") private var islandDownloadFolder = ""
    @AppStorage("shelf.notchIsland.enabled") private var notchIslandEnabled = false
    @AppStorage("shelf.notchIsland.hoverDelay") private var islandHoverDelay = 0.15
    @AppStorage("shelf.notchIsland.collapseDelay") private var islandCollapseDelay = 2.0
    @AppStorage("shelf.notchIsland.hoverEnabled") private var islandHoverEnabled = true
    @AppStorage("shelf.notchIsland.mediaEnabled") private var islandMediaEnabled = true
    @AppStorage("shelf.notchIsland.mediaHoverOnly") private var islandMediaHoverOnly = false
    @AppStorage("shelf.notchIsland.animations") private var islandAnimations = true
    @AppStorage("shelf.notchIsland.batteryAlerts") private var islandBatteryAlerts = true
    @AppStorage("shelf.notchIsland.volumeAlerts") private var islandVolumeAlerts = true
    @State private var islandCategory = ""
    @AppStorage("shelf.notchIsland.showFavorite") private var islandFavorite = false
    @AppStorage("shelf.notchIsland.showOutput") private var islandOutput = false
    @AppStorage("shelf.notchIsland.showVolumeControl") private var islandVolumeControl = true
    @AppStorage("shelf.notchIsland.chargingDetailed") private var islandChargingDetailed = false
    @AppStorage("shelf.notchIsland.lowBatteryDetailed") private var islandLowDetailed = false
    @AppStorage("shelf.notchIsland.fullBatteryDetailed") private var islandFullDetailed = false
    @AppStorage("shelf.notchIsland.chargingSound") private var islandChargingSound = false
    @AppStorage("shelf.notchIsland.fullBatterySound") private var islandFullSound = false
    @AppStorage("shelf.notchIsland.batterySoundName") private var islandBatterySoundName = "System alert"
    @AppStorage("shelf.notchIsland.timerSound") private var islandTimerSound = true
    @AppStorage("shelf.notchIsland.timerSoundName") private var islandTimerSoundName = "System alert"
    @AppStorage("shelf.notchIsland.calendarEnabled") private var islandCalendar = false
    @AppStorage("shelf.notchIsland.calendarAlerts") private var islandCalendarAlerts = false
    @AppStorage("shelf.notchIsland.calendarLead") private var islandCalendarLead = 5.0
    @AppStorage("shelf.notchIsland.calendarDuration") private var islandCalendarDuration = 5.0
    @AppStorage("shelf.notchIsland.focusAlerts") private var islandFocus = false
    @AppStorage("shelf.notchIsland.focusOffAlerts") private var islandFocusOff = true
    @AppStorage("shelf.notchIsland.focusDuration") private var islandFocusDuration = 3.0
    @AppStorage("shelf.notchIsland.focusOffDuration") private var islandFocusOffDuration = 3.0
    @AppStorage("shelf.notchIsland.focusIconOnly") private var islandFocusIconOnly = false
    @AppStorage("shelf.notchIsland.screenshotAlerts") private var islandScreenshot = false
    @AppStorage("shelf.notchIsland.screenshotFolder") private var islandScreenshotFolder = ""
    @AppStorage("shelf.notchIsland.screenshotDuration") private var islandScreenshotDuration = 5.0
    @AppStorage("shelf.notchIsland.screenshotAutoDismiss") private var islandScreenshotAuto = true
    @AppStorage("shelf.notchIsland.workflowAlerts") private var islandWorkflow = false
    @AppStorage("shelf.notchIsland.workflowDuration") private var islandWorkflowDuration = 4.0
    @AppStorage("shelf.notchIsland.sessionAlerts") private var islandSession = false
    @AppStorage("shelf.notchIsland.sessionDuration") private var islandSessionDuration = 3.0
    @AppStorage("shelf.notchIsland.preferTimer") private var islandPreferTimer = false
    @State private var focusPermissionRevision = UUID()
    @AppStorage("shelf.notchIsland.presentation") private var islandPresentation = "Automatic"
    @AppStorage("shelf.notchIsland.motion") private var islandMotion = "Spring"
    @AppStorage("shelf.notchIsland.expandGesture") private var islandExpandGesture = ""
    @AppStorage("shelf.notchIsland.curvature") private var islandCurvature = 0.0
    @AppStorage("shelf.notchIsland.floatingGap") private var islandFloatingGap = 8.0
    @AppStorage("shelf.notchIsland.strokeColor") private var islandStrokeColor = "Automatic"
    @AppStorage("shelf.notchIsland.shadow") private var islandShadow = false
    @AppStorage("shelf.notchIsland.animateIndicator") private var islandAnimateIndicator = true
    @AppStorage("shelf.notchIsland.stroke") private var islandStroke = false
    @AppStorage("shelf.notchIsland.strokeOpacity") private var islandStrokeOpacity = 0.35
    @AppStorage("shelf.notchIsland.widthOffset") private var islandWidth = 0.0
    @AppStorage("shelf.notchIsland.heightOffset") private var islandHeight = 0.0
    @AppStorage("shelf.notchIsland.haptics") private var islandHaptics = false
    @AppStorage("shelf.notchIsland.collapseOnExit") private var islandCollapseOnExit = true
    @AppStorage("shelf.notchIsland.keepPaused") private var islandKeepPaused = false
    @AppStorage("shelf.notchIsland.pauseDelay") private var islandPauseDelay = 5.0
    @AppStorage("shelf.notchIsland.sourceFilter") private var islandSourceFilter = "Any source"
    @AppStorage("shelf.notchIsland.bluetoothAlerts") private var islandBluetooth = false
    @AppStorage("shelf.notchIsland.bluetoothDuration") private var islandBluetoothDuration = 4.0
    @AppStorage("shelf.notchIsland.bluetoothBattery") private var islandBluetoothBattery = false
    @AppStorage("shelf.notchIsland.bluetoothBatteryRing") private var islandBluetoothRing = false
    @AppStorage("shelf.notchIsland.cleaningActivity") private var islandCleaningActivity = false
    @AppStorage("shelf.notchIsland.bluetoothDetailed") private var islandBluetoothDetailed = false
    @AppStorage("shelf.notchIsland.networkAlerts") private var islandNetwork = false
    @AppStorage("shelf.notchIsland.deviceAlerts") private var islandDevices = false
    @AppStorage("shelf.notchIsland.recordingActivity") private var islandRecording = true
    @AppStorage("shelf.notchIsland.recordingTimer") private var islandRecordingTimer = true
    @AppStorage("shelf.notchIsland.recordingToShelf") private var islandRecordingToShelf = false
    @AppStorage("shelf.notchIsland.lowBatteryAlerts") private var islandLowBattery = false
    @AppStorage("shelf.notchIsland.fullBatteryAlerts") private var islandFullBattery = false
    @AppStorage("shelf.notchIsland.chargingDuration") private var islandChargingDuration = 4.0
    @AppStorage("shelf.notchIsland.lowBatteryDuration") private var islandLowDuration = 4.0
    @AppStorage("shelf.notchIsland.fullBatteryDuration") private var islandFullDuration = 4.0
    @AppStorage("shelf.notchIsland.lowBatteryThreshold") private var islandLowThreshold = 20.0
    @AppStorage("shelf.notchIsland.fullBatteryThreshold") private var islandFullThreshold = 100.0
    @AppStorage("shelf.notchIsland.lowBatterySound") private var islandLowSound = false
    @AppStorage("shelf.notchIsland.volumeDuration") private var islandVolumeDuration = 4.0
    @AppStorage("shelf.notchIsland.volumeStyle") private var islandVolumeStyle = "Bar"
    @AppStorage("shelf.notchIsland.volumeColor") private var islandVolumeColor = "Green"
    @AppStorage("shelf.notchIsland.shortcutShelf") private var islandShortcutShelf = true
    @AppStorage("shelf.notchIsland.shortcutClipboard") private var islandShortcutClipboard = true
    @AppStorage("shelf.notchIsland.shortcutTimer") private var islandShortcutTimer = true
    @AppStorage("shelf.notchIsland.shortcutCalendar") private var islandShortcutCalendar = true
    @AppStorage("shelf.notchIsland.shortcutCapture") private var islandShortcutCapture = true
    @AppStorage("shelf.notchIsland.networkDuration") private var islandNetworkDuration = 4.0
    @AppStorage("shelf.notchIsland.networkRestored") private var islandNetworkRestored = true
    @AppStorage("shelf.notchIsland.deviceDuration") private var islandDeviceDuration = 4.0
    @AppStorage("shelf.notchIsland.compactArtwork") private var islandCompactArtwork = true
    @AppStorage("shelf.notchIsland.compactMediaIndicator") private var islandCompactIndicator = true
    @AppStorage("shelf.notchIsland.dropEnabled") private var islandDropEnabled = true
    @AppStorage("shelf.notchIsland.dropHighlight") private var notchDropHighlight = "Highlight When Hovering Over Notch"
    @AppStorage("shelf.notchIsland.dropTarget") private var islandDropTarget = "Shelf"
    @AppStorage("shelf.notchIsland.timerEnabled") private var islandTimerEnabled = true
    @AppStorage(ShelfImageEditorPreferences.enabledKey) private var imageEditorEnabled = true
    @AppStorage("shelf.instantActions") private var instantActions = true
    @State private var showStatusMenuEditor = false
    @State private var sparkCategory = InstantActionCategory.general.rawValue
    @AppStorage("shelf.emailProvider") private var emailProvider = "Gmail"
    @AppStorage("shelf.smartAttach") private var smartAttach = false
    @AppStorage("shelf.smartAttachStatus") private var smartAttachStatus = "Not attempted yet."
    @AppStorage("shelf.compactSizePercent") private var compactSizePercent = 100
    @AppStorage("shelf.expandedSizePercent") private var expandedSizePercent = 100
    @AppStorage("shelf.fixedExpandedSize") private var fixedExpandedSize = false
    @AppStorage("shelf.fixedExpandedDimensions") private var fixedExpandedDimensions = ""
    @AppStorage("shelf.showInDock") private var showInDock = false
    @AppStorage("shelf.showInMenuBar") private var showInMenuBar = true
    @AppStorage("shelf.menuBarIconStyle") private var menuBarIconStyle = "Traditional"
    @AppStorage("shelf.showSearch") private var showShelfSearch = true
    @State private var advancedShelf = false
    @State private var generalPage = ""
    @State private var customPage = false
    @AppStorage(ShelfCustomAction.key) private var customActionLayoutData = Data()
    @State private var settingsQuery = ""
    @State private var searchFocusRequest = 0
    private var sections: [String] { ["Shelf Activation", "Shelf Interaction", "General", "Cloud Sharing", "Custom Actions", "Instant Actions"] + (ShelfReleasePolicy.dynamicIsland && notchIslandEnabled ? ["Dynamic Island"] : []) + ["File & Tools", "Capture Studio", "About & Updates"] }
    private let iconOrder = ["Shelf Activation", "Shelf Interaction", "General", "Cloud Sharing", "Custom Actions", "Instant Actions", "File & Tools", "Capture Studio", "About & Updates", "Dynamic Island", "Permissions"]
    private let symbols = ["cursorarrow", "rectangle.on.rectangle", "gearshape", "cloud", "slider.horizontal.3", "bolt", "doc.text", "video", "info.circle", "capsule", "checkmark.shield"]
    var body: some View {
        GeometryReader { geometry in
        let sidebarWidth: CGFloat = geometry.size.width >= 1200 ? 224 : 200
        let availableWidth = max(0, geometry.size.width - sidebarWidth - 1)
        // One shared content rail for every page. Width is derived from the
        // actual content pane, not the display size or selected section.
        let wide = availableWidth >= 1040
        let contentWidth: CGFloat = min(availableWidth, wide ? 1200 : 960)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {

                Text("SETTINGS")
                    .font(.system(
                        size: 10,
                        weight: .semibold
                    ))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)

                ShelfNativeSearchField(text: $settingsQuery, focusRequest: searchFocusRequest)
                    .frame(height: 26)
                    .padding(.horizontal, 3)
                    .padding(.bottom, 9)
                    .overlay(alignment: .topLeading) {
                        Button { searchFocusRequest += 1 } label: { Color.clear.frame(width: 1, height: 1) }
                            .buttonStyle(.plain).keyboardShortcut("f", modifiers: .command)
                            .accessibilityHidden(true)
                    }
                ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                ForEach(filteredSections, id: \.self) { item in
                    let i = iconOrder.firstIndex(of: item) ?? 0
                    Button {
                        // Swap the page once, without animating every settings row.
                        withTransaction(Transaction(animation: nil)) {
                            section = item
                            showingPermissions = false
                            advancedShelf = false
                            generalPage = ""
                            customPage = false
                            islandCategory = ""
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: symbols[i])
                                .font(.system(
                                    size: 13,
                                    weight: .semibold
                                ))
                                .foregroundStyle(.white)
                                .frame(width: 19, height: 19)
                                .background(
                                    [
                                        Color.green,
                                        .purple,
                                        .gray,
                                        .blue,
                                        .yellow,
                                        .pink,
                                        .orange,
                                        .red, .cyan, .indigo, .green
                                    ][i],
                                    in: RoundedRectangle(
                                        cornerRadius: 8
                                    )
                                )

                            Text(item)
                                .foregroundStyle(section == item ? Color.white : Color.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.88)
                                .font(.system(
                                    size: 13,
                                    weight: .regular
                                ))

                            Spacer(minLength: 0)
                        }
                        .padding(5)
                        .background(
                            section == item
                                ? ShelfSettingsPalette.accent
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                }
                if filteredSections.isEmpty { Text("No matching sections").font(.caption).foregroundStyle(.secondary).padding(8) }
                }

                Divider()

                HStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 38, height: 38)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("DropShelf")
                            .font(.system(
                                size: 13,
                                weight: .semibold
                            ))

                        Text(
                            Bundle.main.object(
                                forInfoDictionaryKey:
                                    "CFBundleShortVersionString"
                            ) as? String ?? "Development"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()
                }
                .padding(8)
            }
            .padding(14)
            .padding(.top, 22)
            .frame(width: sidebarWidth)
            .background { ShelfAdaptiveSettingsSidebar().modifier(ShelfSettingsWindowDrag()).ignoresSafeArea(edges: .top) }

            Divider().ignoresSafeArea(edges: .top)

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(section == "Shelf Interaction" && advancedShelf ? "Advanced Shelf Settings" : section == "General" && !generalPage.isEmpty ? generalPage : section == "Custom Actions" && customPage ? "Folder Monitoring" : section == "About & Updates" && showingPermissions ? "Permissions" : section)
                        .font(.system(
                            size: 22,
                            weight: .semibold
                        ))

                    Text(section == "Custom Actions" && customPage ? "Collect new files from selected folders automatically." : section == "About & Updates" && showingPermissions ? "Review system access used by DropShelf." : sectionDescription)
                        .multilineTextAlignment(.leading)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 12)
                .frame(maxWidth: contentWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .modifier(ShelfSettingsWindowDrag())

                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        switch section {
                        case "Shelf Activation":
                            activationSettings

                        case "Shelf Interaction":
                            interactionSettings

                        case "General":
                            generalSettings


                        case "Cloud Sharing":
                            settingsGroup("Cloud services") {
                                ShelfCloudProviderLayout {
                                    ICloudDriveSettings()
                                } second: {
                                    GoogleDriveCloudSettings()
                                } third: {
                                    OneDriveCloudSettings()
                                }
                            }

                        case "Custom Actions":
                            if customPage {
                                Button { customPage = false } label: { Label("Custom Actions", systemImage: "chevron.left") }.buttonStyle(.borderless)
                            settingsGroup("Folder Monitoring") {
                                HStack {
                                    Text("Enable Folder Monitoring")
                                    ShelfSettingsInfo(message: "Turning this off preserves rules and stops new monitoring work.")
                                    Spacer()
                                    Toggle("Enable Folder Monitoring", isOn: $monitoringEnabled).labelsHidden().toggleStyle(ShelfNativeSwitchStyle())
                                        .onChange(of: monitoringEnabled) { _ in (NSApp.delegate as? AppDelegate)?.restartFolderMonitoring() }
                                }
                                if monitoringEnabled {
                                    Divider()
                                    ShelfAutomationSettings(monitoring: true)
                                }
                            }
                            } else {
                                ShelfSettingsPair(allowColumns: ShelfCustomAction.decode(customActionLayoutData).isEmpty) {
                                    settingsGroup("Your presets") { ShelfCustomActionsSettings() }
                                } right: {
                                    settingsGroup("Automation") {
                                        Button { customPage = true } label: { HStack { Label("Folder Monitoring", systemImage: "folder"); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
                                    }
                                }
                            }

                        case "Instant Actions":
                            ShelfSettingsPair {
                            settingsGroup("Spark") {
                                HStack {
                                    Label("Enable Spark", systemImage: "bolt.fill")
                                    ShelfSettingsInfo(message: "Hover over the lightning icon below a shelf to reveal up to four selected actions.")
                                    Spacer(minLength: 8)
                                    Toggle("Enable Spark", isOn: $instantActions).labelsHidden().toggleStyle(ShelfNativeSwitchStyle())
                                }
                                if instantActions {
                                    Divider()
                                    HStack(spacing: 3) {
                                        ForEach(InstantActionCategory.allCases, id: \.rawValue) { category in
                                            let selected = sparkCategory == category.rawValue
                                            Button { sparkCategory = category.rawValue } label: {
                                                Text(category.rawValue)
                                                    .font(.system(.body, weight: selected ? .semibold : .regular))
                                                    .foregroundStyle(selected ? Color.white : Color.secondary)
                                                    .frame(maxWidth: .infinity)
                                                    .padding(.vertical, 6)
                                                    .background {
                                                        if selected {
                                                            Capsule().fill(ShelfSettingsPalette.accent)
                                                        }
                                                    }
                                                    .contentShape(Rectangle())
                                            }.buttonStyle(.plain)
                                                .accessibilityAddTraits(selected ? .isSelected : [])
                                        }
                                    }
                                    .padding(3)
                                    .background(Color.primary.opacity(0.05), in: Capsule())
                                    .accessibilityLabel("Action category")
                                    let category = InstantActionCategory(rawValue: sparkCategory) ?? .general
                                    InstantActionPreferenceGroup(category: category).id(category.rawValue)
                                }
                            }

                            } right: {
                            if ShelfReleasePolicy.dynamicIsland {
                                settingsGroup("Dynamic Island") {
                                    settingsToggle("Enable Dynamic Island", isOn: $notchIslandEnabled)
                                        .onChange(of: notchIslandEnabled) { enabled in
                                            if enabled { NotchIsland.shared.start() } else { NotchIsland.shared.hide() }
                                        }
                                    if notchIslandEnabled {
                                        Divider()
                                        HStack {
                                            Label("Notch controls", systemImage: "capsule")
                                            Spacer()
                                            Button("Launch…") { NotchIsland.shared.show(expanded: true) }
                                            Button("Collapse") { NotchIsland.shared.setExpanded(false) }
                                        }
                                        Divider()
                                        HStack { Text("Dynamic Island settings"); Spacer(); Button("Open…") { section = "Dynamic Island" } }
                                    }
                                }
                            }
                            if ShelfReleasePolicy.imageEditor {
                                settingsGroup("Smart Image Editor") {
                                    settingsToggle("Enable Smart Image Editor", isOn: $imageEditorEnabled)
                                    if imageEditorEnabled {
                                        Divider()
                                        HStack { Text("Open image or project"); Spacer(); Button("Open…") { ShelfBasicImageEditor.chooseImage() } }
                                    }
                                }
                            }
                            settingsGroup("Keyboard Cleaning") {
                                settingsToggle("Enable Keyboard Cleaning", isOn: $keyboardCleaningEnabled)
                                    .onChange(of: keyboardCleaningEnabled) { enabled in
                                        if !enabled { KeyboardCleaningController.shared.disable() }
                                        (NSApp.delegate as? AppDelegate)?.refreshKeyboardCleaningPin()
                                    }
                                if keyboardCleaningEnabled {
                                    Divider()
                                    HStack { Label("Keyboard Cleaning Mode", systemImage: "keyboard"); Spacer(); Button("Open…") { (NSApp.delegate as? AppDelegate)?.openKeyboardCleaning() } }
                                    Divider()
                                    HStack { choice("Auto unlock after", selection: $keyboardCleaningSeconds, options: [(120, "2 minutes"), (300, "5 minutes"), (600, "10 minutes"), (900, "15 minutes"), (0, "Manual unlock")])
                                    ShelfSettingsInfo(message: "Mouse and trackpad remain active. Manual mode has a 15-minute safety limit. Menu visibility and shortcuts are in General.") }
                                }
                            }

                            }
                        case "Dynamic Island":
                            if ShelfReleasePolicy.dynamicIsland && notchIslandEnabled { islandSettings }

                        case "Capture Studio":
                            ShelfCaptureStudioTabs()

                        case "File & Tools":
                            pdfSettings

                        default:
                            if showingPermissions {
                                Button { showingPermissions = false } label: { Label("About & Updates", systemImage: "chevron.left") }.buttonStyle(.borderless)
                                IslandPermissionsView()
                            } else { updateSettings }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                    .padding(.bottom, 20)
                    .frame(maxWidth: contentWidth, alignment: .leading)
                    .environment(\.shelfWideSettings, wide)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .toggleStyle(.switch)
                    .buttonStyle(ShelfSmallButton())
                    .id(section + generalPage + (advancedShelf ? ".advanced" : "") + (customPage ? ".monitoring" : "") + (showingPermissions ? ".permissions" : ""))
                    .transition(.opacity)
                }
            }
            .padding(.top, 22)
            .background(
                ShelfSettingsContentMaterial().modifier(ShelfSettingsWindowDrag()).ignoresSafeArea(edges: .top)
            )
        }
        }
        .frame(
            minWidth: 680,
            idealWidth: 700,
            minHeight: 520,
            idealHeight: 660
        )
        .ignoresSafeArea(.container, edges: .top)
        .font(.system(size: 13))
        .tint(ShelfSettingsPalette.accent)
        // Present from the stable settings root, not an adaptive content group.
        .sheet(item: $guide) { presentation in
            ShelfQuickGuideView(whatsNew: presentation == .whatsNew)
                .frame(width: 580, height: 440)
                .fixedSize(horizontal: true, vertical: true)
        }
        .onChange(of: notchIslandEnabled) { enabled in
            if !enabled { islandCategory = ""; if section == "Dynamic Island" { section = "Instant Actions" } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if section == "Dynamic Island" { focusPermissionRevision = UUID() }
        }
        .onAppear {
            if ![0, 120, 300, 600, 900].contains(keyboardCleaningSeconds) { keyboardCleaningSeconds = 120 }
            launchAtLogin = LaunchAtLoginManager.isEnabled
            pickedLanguage = LanguagePreference.current
        }
    }

    private var filteredSections: [String] {
        let query = settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sections }
        let keywords: [String: String] = ["Shelf Activation": "shake drag modifier notch placement", "Shelf Interaction": "size search sort collapse dock timing animation names appearance", "General": "menu dock shortcut language startup storage clipboard favourite expiry login email gmail mail smart attach sharing", "Cloud Sharing": "google drive onedrive icloud account upload link", "Custom Actions": "presets folder monitoring automation", "Instant Actions": "spark keyboard cleaning island", "Dynamic Island": "notch media battery timer alerts gestures", "File & Tools": "pdf word OCR translation conversion", "Capture Studio": "screen screenshot recording audio microphone speech captions transcript countdown video", "About & Updates": "permissions guide version updates"]
        return sections.filter { ($0 + " " + (keywords[$0] ?? "")).localizedCaseInsensitiveContains(query) }
    }
    private var sectionDescription: String {
        switch section {
        case "Shelf Activation": return "Choose when and where new shelves appear."
        case "Shelf Interaction": return "Customize shelf appearance, behavior and timing."
        case "General": return "Manage storage, language and startup preferences."
        case "Cloud Sharing": return "Manage your connected cloud services."
        case "Custom Actions": return "Save frequently used image and document action parameters."
        case "Instant Actions": return "Configure quick sharing, image shortcuts and keyboard cleaning."
        case "Dynamic Island": return "Customize notch appearance and live activities."
        case "Permissions": return "Review system access used by DropShelf."
        case "Capture Studio": return "Capture screenshots and record your screen."
        case "File & Tools": return "Manage file tools and folder automation."
        default: return "Manage DropShelf update preferences."
        }
    }
    @ViewBuilder private var islandSettings: some View {
        if islandCategory.isEmpty {
            ShelfSettingsPair {
            settingsGroup("Activity setup") {
                HStack { Text("Enable available activities"); Spacer(); Button("Enable All") { enableIslandActivities() } }
                note("Turns on available activity switches. Calendar, Focus and screenshot features still need their own permission or folder selection. Existing safety settings are preserved.")
            }
            #if DROPSHELF_ACTIVITY_TESTING
            settingsGroup("Internal testing") {
                islandPageRow("Activity Test Lab", "testtube.2", .orange)
                note("Testing build only. Simulate events on the real island without changing your Mac.")
            }
            #endif
            settingsGroup("Customization") {
                islandPageRow("Appearance", "capsule", .purple)
                Divider()
                islandPageRow("Gestures & Animations", "hand.tap", .orange)
                Divider()
                islandPageRow("Activity Priorities", "list.number", .pink)
            }
            } right: {
            settingsGroup("Live Activities") {
                islandPageRow("Now Playing", "play.fill", .pink)
                Divider()
                islandPageRow("Downloads", "arrow.down.circle.fill", .blue)
                Divider()
                islandPageRow("Bluetooth", "headphones", .blue)
                Divider()
                islandPageRow("Battery", "battery.100.bolt", .green)
                Divider()
                islandPageRow("Network", "wifi", .blue)
                Divider()
                islandPageRow("Volume", "speaker.wave.2.fill", .teal)
                Divider()
                islandPageRow("Screen Capture", "record.circle", .red)
                Divider()
                islandPageRow("Timer", "timer", .orange)
                Divider()
                islandPageRow("Calendar", "calendar", .blue)
                Divider()
                islandPageRow("Focus", "moon.fill", .purple)
                Divider()
                islandPageRow("Session", "lock.fill", .gray)
                Divider()
                islandPageRow("Face ID", "lock.shield", .green)
            }
            settingsGroup("DropShelf integration") {
                islandPageRow("Drag & Drop", "tray.and.arrow.down.fill", .gray)
                Divider()
                islandPageRow("External Devices", "externaldrive.fill", .gray)
                Divider()
                islandPageRow("DropShelf Activities", "square.stack", .indigo)
            }
            }
        } else {
            HStack {
                Button { islandCategory = "" } label: { Label("Dynamic Island", systemImage: "chevron.left") }.buttonStyle(.borderless)
                Spacer()
                Text(islandCategory).fontWeight(.semibold)
                Spacer()
                #if DROPSHELF_ACTIVITY_TESTING
                IslandCategoryTestMenu(category: islandCategory, island: .shared)
                #endif
                if islandCategory != "Face ID" && islandCategory != "Activity Test Lab" { Button("Reset") { resetIslandCategory() }.controlSize(.small) }
            }
            islandDetail
        }
    }
    private func enableIslandActivities() {
        for key in ["mediaEnabled", "batteryAlerts", "lowBatteryAlerts", "fullBatteryAlerts", "volumeAlerts", "bluetoothAlerts", "bluetoothBattery", "networkAlerts", "networkRestored", "deviceAlerts", "recordingActivity", "timerEnabled", "calendarEnabled", "calendarAlerts", "focusAlerts", "focusOffAlerts", "screenshotAlerts", "workflowAlerts", "cleaningActivity", "sessionAlerts", "dropEnabled", "downloadEnabled", "vpnActivity"] {
            UserDefaults.standard.set(true, forKey: "shelf.notchIsland." + key)
        }
    }
    private func resetIslandCategory() {
        let keys: [String]
        switch islandCategory {
        case "Appearance": keys = ["stroke", "strokeOpacity", "widthOffset", "heightOffset", "presentation", "curvature", "floatingGap", "strokeColor", "shadow", "shortcutShelf", "shortcutClipboard", "shortcutTimer", "shortcutCalendar", "shortcutCapture"]
        case "Gestures & Animations": keys = ["animations", "haptics", "hoverEnabled", "hoverDelay", "collapseOnExit", "collapseDelay", "motion", "expandGesture", "animateIndicator", "headerSwipes", "hideFullscreen"]
        case "Activity Priorities": keys = ["preferTimer"]
        case "Now Playing": keys = ["mediaEnabled", "sourceFilter", "keepPaused", "pauseDelay", "mediaHoverOnly", "compactArtwork", "compactMediaIndicator", "showFavorite", "showOutput", "showVolumeControl"]
        case "Battery": keys = ["batteryAlerts", "chargingDuration", "lowBatteryAlerts", "lowBatteryThreshold", "lowBatteryDuration", "lowBatterySound", "fullBatteryAlerts", "fullBatteryThreshold", "fullBatteryDuration", "chargingDetailed", "lowBatteryDetailed", "fullBatteryDetailed", "chargingSound", "fullBatterySound", "batterySoundName"]
        case "Bluetooth": keys = ["bluetoothAlerts", "bluetoothDuration", "bluetoothDetailed", "bluetoothBattery", "bluetoothBatteryRing"]
        case "Downloads": keys = ["downloadEnabled", "downloadFolder"]
        case "Network": keys = ["networkAlerts", "networkRestored", "networkDuration", "vpnActivity"]
        case "Volume": keys = ["volumeAlerts", "volumeDuration", "volumeStyle", "volumeColor"]
        case "Screen Capture": keys = ["recordingActivity", "recordingTimer", "recordingToShelf", "screenshotAlerts", "screenshotFolder", "screenshotDuration", "screenshotAutoDismiss"]
        case "Timer": keys = ["timerEnabled", "timerSound", "timerSoundName"]
        case "Calendar": keys = ["calendarEnabled", "calendarAlerts", "calendarLead", "calendarDuration"]
        case "Focus": keys = ["focusAlerts", "focusOffAlerts", "focusDuration", "focusOffDuration", "focusIconOnly"]
        case "Session": keys = ["sessionAlerts", "sessionDuration"]
        case "Drag & Drop": keys = ["dropEnabled", "dropTarget"]
        case "External Devices": keys = ["deviceAlerts", "deviceDuration"]
        case "DropShelf Activities": keys = ["workflowAlerts", "workflowDuration", "cleaningActivity"]
        default: keys = []
        }
        for key in keys { UserDefaults.standard.removeObject(forKey: "shelf.notchIsland." + key) }
    }
    private func islandPageRow(_ name: String, _ symbol: String, _ color: Color) -> some View {
        Button { islandCategory = name } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 25, height: 25).background(color, in: RoundedRectangle(cornerRadius: 6))
                Text(name).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private func islandStylePreview(_ label: String, symbol: String, trailing: String, tint: Color, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                HStack {
                    Image(systemName: symbol).foregroundStyle(tint)
                    Spacer(minLength: 5)
                    Text(trailing).font(.system(size: 10, weight: .medium)).foregroundStyle(tint).lineLimit(1)
                }.padding(.horizontal, 9).frame(height: 25).background(.black, in: Capsule())
                Text(label).font(.caption).foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }.padding(9).frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: selected ? 2 : 1) }
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    @ViewBuilder private var islandDetail: some View {
        switch islandCategory {
        #if DROPSHELF_ACTIVITY_TESTING
        case "Activity Test Lab":
            settingsGroup("Simulate live activities") { IslandTestLabView(island: .shared) }
        #endif
        case "Face ID":
            settingsGroup("Face ID & app security") { ShelfFaceAssistSettings() }
        case "Downloads":
            settingsGroup("Download activity") {
                settingsToggle("Monitor downloads", isOn: $islandDownloadEnabled)
                HStack { Text(islandDownloadFolder.isEmpty ? "No folder selected" : islandDownloadFolder).lineLimit(1).truncationMode(.middle); Spacer(); Button("Choose Folder…") {
                    let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url { islandDownloadFolder = url.path }
                } }
                note("Monitors partial downloads in the selected folder. Shows observed bytes, not an invented percentage. Unsupported browsers or download locations may not appear.")
            }
        case "Now Playing":
            settingsGroup("Player preview") {
                let attached = islandPresentation != "Floating" && (NSScreen.main?.safeAreaInsets.top ?? 0) > 0
                islandSample(attached: attached, expanded: false)
                islandSample(attached: attached, expanded: true)
                note("Sample media only. Changes below update these previews immediately.")
            }
            settingsGroup("Playback activity") {
                settingsToggle("Now Playing live activity", isOn: $islandMediaEnabled)
                    .onChange(of: islandMediaEnabled) { _ in NotchIsland.shared.mediaPreferenceChanged() }
                if islandMediaEnabled {
                    Divider()
                    choice("Playback source", selection: $islandSourceFilter, options: ["Any source", "Spotify", "Apple Music"].map { ($0, $0) })
                    Divider()
                    settingsToggle("Keep visible when paused", isOn: $islandKeepPaused)
                    if !islandKeepPaused { islandSlider("Close delay", value: $islandPauseDelay, range: 1...30, step: 1, suffix: " s") }
                    Divider()
                    HStack { Text("System media connection"); Spacer(); Button("Retry") { NotchIsland.shared.retryMedia() } }
                    IslandMediaStatusView(island: .shared)
                }
            }
            settingsGroup("Compact player appearance") {
                settingsToggle("Show only near notch", isOn: $islandMediaHoverOnly)
                    .onChange(of: islandMediaHoverOnly) { _ in NotchIsland.shared.layout(animated: false) }
                note("Hide music and video controls when the pointer leaves. Move the pointer near the notch to reveal them; playback continues. Recording and other activities are unaffected. The expanded player uses the configured collapse delay.")
                Divider()
                settingsToggle("Show album artwork", isOn: $islandCompactArtwork)
                Divider()
                settingsToggle("Show playback indicator", isOn: $islandCompactIndicator)
            }
            settingsGroup("Expanded player") {
                settingsToggle("Show favorite button", isOn: $islandFavorite)
                note("Favorites are saved locally in DropShelf, not in Spotify or Apple Music.")
                Divider()
                settingsToggle("Show volume control", isOn: $islandVolumeControl)
                Divider()
                settingsToggle("Show audio output selector", isOn: $islandOutput)
                note("The indicator shows playback state, not measured audio levels.")
            }
        case "Battery":
            settingsGroup("Battery activity") {
                settingsToggle("Power connection alerts", isOn: $islandBatteryAlerts)
                if islandBatteryAlerts {
                    islandSlider("Power connection duration", value: $islandChargingDuration, range: 1...10, step: 1, suffix: " s")
                    settingsToggle("Charging sound", isOn: $islandChargingSound)
                    batteryStyles($islandChargingDetailed, symbol: "battery.100.bolt", tint: .green, sample: "78%")
                }
                Divider()
                settingsToggle("Low battery alert", isOn: $islandLowBattery)
                if islandLowBattery {
                    islandSlider("Low battery threshold", value: $islandLowThreshold, range: 5...50, step: 5, suffix: "%")
                    islandSlider("Low battery duration", value: $islandLowDuration, range: 1...10, step: 1, suffix: " s")
                    settingsToggle("Low battery sound", isOn: $islandLowSound)
                    batteryStyles($islandLowDetailed, symbol: "battery.25", tint: .red, sample: "20%")
                }
                Divider()
                settingsToggle("Battery charged alert", isOn: $islandFullBattery)
                if islandFullBattery {
                    islandSlider("Charged threshold", value: $islandFullThreshold, range: 55...100, step: 5, suffix: "%")
                    islandSlider("Charged duration", value: $islandFullDuration, range: 1...10, step: 1, suffix: " s")
                    settingsToggle("Full battery sound", isOn: $islandFullSound)
                    batteryStyles($islandFullDetailed, symbol: "battery.100", tint: .green, sample: "100%")
                }
            }
                    settingsGroup("Alert sound") {
                choice("Sound", selection: $islandBatterySoundName, options: IslandSounds.names.map { ($0, $0) })
                HStack { Spacer(); Button("Preview sound") { IslandSounds.play(islandBatterySoundName) } }
            }
        case "Bluetooth":
            settingsGroup("Bluetooth activity") {
                settingsToggle("Bluetooth connection activity", isOn: $islandBluetooth)
                if islandBluetooth {
                    islandSlider("Bluetooth duration", value: $islandBluetoothDuration, range: 1...10, step: 1, suffix: " s")
                    Divider()
                    Text("Compact appearance").fontWeight(.medium)
                    HStack(spacing: 10) {
                        islandStylePreview("Icon only", symbol: "headphones", trailing: "✓", tint: .green, selected: !islandBluetoothDetailed) { islandBluetoothDetailed = false }
                        islandStylePreview("Device name", symbol: "headphones", trailing: "Headphones", tint: .blue, selected: islandBluetoothDetailed) { islandBluetoothDetailed = true }
                    }
                    settingsToggle("Show accessory battery if available", isOn: $islandBluetoothBattery)
                    if islandBluetoothBattery {
                        settingsToggle("Circular battery indicator", isOn: $islandBluetoothRing)
                        note("Uses the macOS accessory power report, with an address-matched Bluetooth system report as fallback. Unsupported accessories show connection status only. A longer alert duration may be needed for the fallback.")
                    }
                    note("Paired-device connections only. Battery levels depend on accessory support.")
                }
            }
        case "Network":
            settingsGroup("Network activity") {
                settingsToggle("Network disconnected alert", isOn: $islandNetwork)
                if islandNetwork {
                    settingsToggle("Connection restored alert", isOn: $islandNetworkRestored)
                    islandSlider("Network alert duration", value: $islandNetworkDuration, range: 1...10, step: 1, suffix: " s")
                    note("Uses macOS network path availability, not an internet reachability probe.")
                }
                Divider()
                settingsToggle("Configured VPN live activity", isOn: $islandVPNActivity)
                note("Shows connected VPN services reported by macOS when no higher-priority activity is active. Some third-party tunnels are not reported.")
            }
        case "Volume":
            settingsGroup("Volume activity") {
                settingsToggle("Volume change indicator", isOn: $islandVolumeAlerts)
                if islandVolumeAlerts {
                    islandSlider("Volume alert duration", value: $islandVolumeDuration, range: 1...10, step: 1, suffix: " s")
                    Divider()
                    choice("Indicator style", selection: $islandVolumeStyle, options: ["Bar", "Percent", "Bar + percent"].map { ($0, $0) })
                    choice("Indicator color", selection: $islandVolumeColor, options: ["Green", "White", "Artwork"].map { ($0, $0) })
                    note("Use Test → Volume change to preview the current style on the notch.")
                }
                note("The native macOS volume indicator remains available.")
            }
        case "External Devices":
            settingsGroup("Mounted volumes") {
                settingsToggle("Mounted volume alerts", isOn: $islandDevices)
                if islandDevices { islandSlider("Notification duration", value: $islandDeviceDuration, range: 1...10, step: 1, suffix: " s") }
                note("Displays mounted volumes, including external disks and disk images.")
            }
        case "Screen Capture":
            settingsGroup("Screen recording activity") {
                settingsToggle("DropShelf recording live activity", isOn: $islandRecording)
                if islandRecording {
                    Divider()
                    HStack(spacing: 10) {
                        islandStylePreview("Compact", symbol: "circle.fill", trailing: "", tint: .red, selected: !islandRecordingTimer) { islandRecordingTimer = false }
                        islandStylePreview("With timer", symbol: "circle.fill", trailing: "00:10", tint: .red, selected: islandRecordingTimer) { islandRecordingTimer = true }
                    }
                }
                note("Controls and countdown use Capture Studio. The notch is excluded from display recordings when available; if exclusion is unavailable it hides until recording ends. The original recording toolbar remains available.")
                Divider()
                settingsToggle("Add saved recordings to shelf", isOn: $islandRecordingToShelf)
                if islandRecordingToShelf { note("Uses an existing normal shelf when available. Original videos stay in their save folder.") }
            }
                    settingsGroup("Screenshot activity") {
                settingsToggle("Show saved screenshots", isOn: $islandScreenshot)
                if islandScreenshot {
                    HStack { Text(islandScreenshotFolder.isEmpty ? "Select screenshot folder" : URL(fileURLWithPath: islandScreenshotFolder).lastPathComponent).lineLimit(1); Spacer(); Button("Choose Folder…") { chooseScreenshotFolder() } }
                    settingsToggle("Auto-dismiss screenshot", isOn: $islandScreenshotAuto)
                    if islandScreenshotAuto { islandSlider("Duration", value: $islandScreenshotDuration, range: 1...10, step: 1, suffix: " s") }
                    note("Only new screenshot files identified by Spotlight in the selected folder are shown. No screen recording or continuous screen analysis is used. Click to open or collect into a shelf.")
                }
            }
        case "Drag & Drop":
            settingsGroup("Notch drop target") {
                settingsToggle("Accept files at the notch", isOn: $islandDropEnabled)
                if islandDropEnabled {
                    choice("Target", selection: $islandDropTarget, options: [("Shelf", "New shelf"), ("CurrentShelf", "Current shelf"), ("AirDrop", "AirDrop")])
                    note("Current shelf uses an open or recent normal shelf, avoiding the Clipboard Shelf and active tool dialogs. AirDrop uses native sharing. Original files are not moved.")
                }
            }
        case "Timer":
            settingsGroup("Countdown timer") {
                settingsToggle("Show timer shortcut", isOn: $islandTimerEnabled)
                note("Turning this off cancels an active notch countdown.")
                if islandTimerEnabled {
                    HStack { Text("Timer shortcut"); Spacer(); Text(ShelfShortcut.islandTimer.label).foregroundStyle(.secondary); Button("Edit…") { showShortcuts = true } }
                    HStack { Spacer(); Button("Start Timer…") { NotchIsland.shared.showTimerSetup() } }
                    Divider()
                    settingsToggle("Timer sound", isOn: $islandTimerSound)
                    if islandTimerSound {
                        choice("Sound", selection: $islandTimerSoundName, options: IslandSounds.names.map { ($0, $0) })
                        HStack { Spacer(); Button("Preview sound") { IslandSounds.play(islandTimerSoundName) } }
                    }
                }
            }
        case "Calendar":
            settingsGroup("Upcoming events") {
                settingsToggle("Calendar activity", isOn: $islandCalendar)
                if islandCalendar {
                    IslandCalendarSettingsView()
                    settingsToggle("Upcoming event alerts", isOn: $islandCalendarAlerts)
                    if islandCalendarAlerts { islandSlider("Remind before event", value: $islandCalendarLead, range: 1...30, step: 1, suffix: " min") }
                    islandSlider("Display duration", value: $islandCalendarDuration, range: 1...10, step: 1, suffix: " s")
                }
            }
        case "Focus":
            settingsGroup("Focus status") {
                settingsToggle("Focus status changes", isOn: $islandFocus)
                if islandFocus {
                    HStack {
                        Text(IslandFocusAccess.status); Spacer()
                        if IslandFocusAccess.status == "Granted" {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                        } else if IslandFocusAccess.status != "Restricted" && IslandFocusAccess.status != "Unavailable" {
                            Button(IslandPermissions.actionTitle(IslandFocusAccess.status)) { IslandFocusAccess.request { focusPermissionRevision = UUID() } }
                        }
                        Button("Check") { IslandFocusAccess.invalidateStatus(); focusPermissionRevision = UUID() }.controlSize(.small)
                    }.id(focusPermissionRevision)
                    if IslandFocusAccess.status == "Denied" || IslandFocusAccess.status == "Authorized; status not shared" {
                        note("In System Settings → Privacy & Security → Focus, allow DropShelf. Under Focus → Focus Status, enable sharing for the desired Focus modes. Return here and click Check.")
                    }
                    if IslandFocusAccess.status == "Restricted" { note("macOS restricts Focus access. Check device management or parental restrictions.") }
                    settingsToggle("Show Focus off notification", isOn: $islandFocusOff)
                    islandSlider("Focus on duration", value: $islandFocusDuration, range: 1...10, step: 1, suffix: " s")
                    if islandFocusOff { islandSlider("Focus off duration", value: $islandFocusOffDuration, range: 1...10, step: 1, suffix: " s") }
                    HStack {
                        islandStylePreview("Icon only", symbol: "moon.fill", trailing: "", tint: .purple, selected: islandFocusIconOnly) { islandFocusIconOnly = true }
                        islandStylePreview("Status", symbol: "moon.fill", trailing: "On", tint: .purple, selected: !islandFocusIconOnly) { islandFocusIconOnly = false }
                    }
                    note("Uses Apple's shared Focus status if authorized. If macOS or the current Focus mode does not share it, no alert is generated.")
                }
            }
        case "Session":
            settingsGroup("Session privacy") {
                settingsToggle("Show session return notification", isOn: $islandSession)
                if islandSession { islandSlider("Duration", value: $islandSessionDuration, range: 1...10, step: 1, suffix: " s") }
                note("The island hides when macOS reports the user session is inactive. It does not display private media on the secure login screen or unlock your Mac.")
            }
        case "DropShelf Activities":
            settingsGroup("Workflow feedback") {
                settingsToggle("Show OCR, conversion and file activity", isOn: $islandWorkflow)
                if islandWorkflow { islandSlider("Duration", value: $islandWorkflowDuration, range: 1...10, step: 1, suffix: " s") }
                note("Shows progress for existing queued OCR and conversion jobs, and completion for OCR, folder monitoring and image export. No separate jobs are started.")
                Divider()
                settingsToggle("Keyboard cleaning live activity", isOn: $islandCleaningActivity)
                if islandCleaningActivity { note("Displays the existing cleaning countdown with a mouse-accessible Unlock button. Does not change the safety timeout.") }
            }
        case "Activity Priorities":
            settingsGroup("Activity priority") {
                settingsToggle("Keep active timer above temporary alerts", isOn: $islandPreferTimer)
                note("Recording and keyboard cleaning always take priority, followed by battery and volume alerts. The timer can take priority over other temporary activities. Media resumes when higher priority activities finish.")
            }
        case "Gestures & Animations":
            settingsGroup("Gestures & animations") {
                settingsToggle("Enable animations", isOn: $islandAnimations)
                if islandAnimations { choice("Animation style", selection: $islandMotion, options: [("Spring", "Spring"), ("Smooth", "Smooth"), ("Minimal", "Minimal")]) }
                settingsToggle("Animated playback indicator", isOn: $islandAnimateIndicator)
                note("Playback bars are decorative, not a live audio spectrum. Reduce Motion disables movement.")
                Divider()
                settingsToggle("Hover haptic feedback", isOn: $islandHaptics)
                Divider()
                choice("Expand gesture", selection: Binding(get: { islandExpandGesture.isEmpty ? (islandHoverEnabled ? "Hover" : "Click") : islandExpandGesture }, set: { islandExpandGesture = $0; islandHoverEnabled = $0 == "Hover" }), options: [("Hover", "Hover"), ("Click", "Click"), ("Press and hold", "Press and hold")])
                if islandExpandGesture == "Hover" || (islandExpandGesture.isEmpty && islandHoverEnabled) { choice("Hover delay", selection: $islandHoverDelay, options: [(0.0, "Instant"), (0.15, "Short"), (0.3, "Normal"), (0.5, "Long")]) }
                settingsToggle("Drag notch header to expand or collapse", isOn: $islandHeaderSwipes)
                settingsToggle("Hide over fullscreen windows", isOn: $islandHideFullscreen)
                note("Fullscreen detection is based on foreground window bounds; borderless fullscreen windows can also hide the island. Active recording, cleaning and face setup remain visible when permitted.")
                settingsToggle("Collapse when cursor leaves", isOn: $islandCollapseOnExit)
                if islandCollapseOnExit { choice("Collapse delay", selection: $islandCollapseDelay, options: [(1.0, "1 second"), (2.0, "2 seconds"), (3.0, "3 seconds"), (5.0, "5 seconds")]) }
                HStack { Text("Notch preview"); Spacer(); Button("Launch…") { NotchIsland.shared.show(expanded: true) }; Button("Collapse") { NotchIsland.shared.setExpanded(false) } }
            }
        default:
            settingsGroup("Notch appearance") {
                choice("Island style", selection: $islandPresentation, options: [("Automatic", "Automatic"), ("Integrated", "Integrated"), ("Floating", "Floating")])
                HStack(spacing: 10) {
                    islandAppearancePreview("Integrated", attached: true)
                    islandAppearancePreview("Floating", attached: false)
                }
                note("Automatic follows the display. Floating stays below the physical camera and menu bar. Integrated falls back to Floating on displays without a notch. Preview cards use sample media; size is illustrative.")
                islandSlider("Corner curvature", value: $islandCurvature, range: -4...12, step: 1, suffix: " pt")
                if islandPresentation != "Integrated" { islandSlider("Floating top gap", value: $islandFloatingGap, range: 4...24, step: 1, suffix: " pt") }
                settingsToggle("Floating shadow", isOn: $islandShadow)
                Divider()
                settingsToggle("Show stroke", isOn: $islandStroke)
                if islandStroke {
                    islandSlider("Stroke opacity", value: $islandStrokeOpacity, range: 0...1, step: 0.05, suffix: "%", percent: true)
                    choice("Stroke color", selection: $islandStrokeColor, options: [("Automatic", "Automatic"), ("Artwork", "Artwork")])
                }
                islandSlider("Width adjustment", value: $islandWidth, range: -20...40, step: 2, suffix: " pt")
                islandSlider("Expanded height adjustment", value: $islandHeight, range: 0...16, step: 2, suffix: " pt")
                islandSample(attached: islandPresentation != "Floating" && (NSScreen.main?.safeAreaInsets.top ?? 0) > 0, expanded: true)
                HStack { Spacer(); Button("Reset appearance") { islandStroke = false; islandStrokeOpacity = 0.35; islandWidth = 0; islandHeight = 0; islandPresentation = "Automatic"; islandCurvature = 0; islandFloatingGap = 8; islandStrokeColor = "Automatic"; islandShadow = false } }
            }
            settingsGroup("Quick controls") {
                settingsToggle("New Shelf", isOn: $islandShortcutShelf)
                Divider(); settingsToggle("Clipboard Shelf", isOn: $islandShortcutClipboard)
                Divider(); settingsToggle("Timer", isOn: $islandShortcutTimer)
                Divider(); settingsToggle("Calendar", isOn: $islandShortcutCalendar)
                Divider(); settingsToggle("Capture Studio", isOn: $islandShortcutCapture)
                note("Controls keep their positions. Timer and Calendar also need their activity enabled.")
            }
        }
    }
    private func islandSample(attached: Bool, expanded: Bool) -> some View {
        IslandVisualPreview(attached: attached, expanded: expanded, artwork: islandCompactArtwork,
                            indicator: islandCompactIndicator, favorite: islandFavorite, output: islandOutput,
                            volume: islandVolumeControl, outline: islandStroke, opacity: islandStrokeOpacity,
                            curvature: islandCurvature, widthOffset: islandWidth, heightOffset: islandHeight,
                            topGap: islandFloatingGap, shadow: islandShadow)
    }
    private func islandAppearancePreview(_ name: String, attached: Bool) -> some View {
        Button { islandPresentation = name } label: {
            VStack(spacing: 6) {
                islandSample(attached: attached, expanded: false)
                Text("Compact").font(.caption2).foregroundStyle(.secondary)
                islandSample(attached: attached, expanded: true)
                Text("Expanded").font(.caption2).foregroundStyle(.secondary)
                Text(name).font(.caption.weight(.medium)).foregroundStyle(islandPresentation == name ? Color.accentColor : Color.primary)
            }.padding(5).frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(islandPresentation == name ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: islandPresentation == name ? 2 : 1) }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(Text(name + " island style, compact and expanded preview"))
            .accessibilityAddTraits(islandPresentation == name ? .isSelected : [])
    }
    private func chooseScreenshotFolder() {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { islandScreenshotFolder = url.path }
    }
    private func batteryStyles(_ detailed: Binding<Bool>, symbol: String, tint: Color, sample: String) -> some View {
        HStack(spacing: 10) {
            islandStylePreview("Compact", symbol: symbol, trailing: sample, tint: tint, selected: !detailed.wrappedValue) { detailed.wrappedValue = false }
            islandStylePreview("Detailed", symbol: symbol, trailing: "Battery " + sample, tint: tint, selected: detailed.wrappedValue) { detailed.wrappedValue = true }
        }
    }
    private func islandSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, suffix: String, percent: Bool = false) -> some View {
        HStack(spacing: 10) {
            Text(title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Slider(value: value, in: range, step: step).frame(maxWidth: 155).accessibilityLabel(Text(title))
            Text("\(Int(((value.wrappedValue.isFinite ? min(range.upperBound, max(range.lowerBound, value.wrappedValue)) : range.lowerBound) * (percent ? 100 : 1)).rounded()))\(suffix)").monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 44, alignment: .trailing)
        }
    }
    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 4)
            VStack(alignment: .leading, spacing: 7) { content() }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ShelfSettingsPalette.card(colorScheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }
    private func settingsToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(ShelfNativeSwitchStyle())
        }
    }
    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    private func choice<T: Hashable>(_ title: String, selection: Binding<T>, options: [(T, String)]) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            ModernSettingsMenu(title: title, selection: selection, options: options)
        }
    }
    private func timerRow(_ title: String, value: Binding<Int>, values: [Int], detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack { choice(title, selection: value, options: values.map { ($0, $0 == 0 ? "Never" : "\($0) seconds") }); ShelfSettingsInfo(message: detail) }
        }
    }
    @ViewBuilder private var activationSettings: some View {
        ShelfSettingsPair {
        settingsGroup("Drag activation") {
            HStack { ShelfSettingsInfo(message: "Drag a file from Finder or the desktop to summon a shelf."); choice("Show new shelf", selection: $summon, options: ShelfSummon.allCases.map { ($0, $0.label) }) }
            Divider()
            settingsToggle("Shake to show shelf during file drag", isOn: $shakeEnabled).disabled(summon == .shakeOnly)
            choice("Shake sensitivity", selection: $shakeSensitivity, options: ["Low", "Default", "High"].map { ($0, $0) })
        }
        settingsGroup("Modifier key") {
            HStack { ShelfSettingsInfo(message: "Hold the selected modifier key while dragging."); choice("Activate while dragging with", selection: $modifierActivation, options: ["Off", "Shift", "Option", "Control"].map { ($0, $0) }) }
        }
        } right: {
        settingsGroup("Drop to notch") {
            HStack {
                ShelfSettingsInfo(message: "Drag files from Finder to the notch. Works independently of Dynamic Island.")

                settingsToggle("Drop to notch", isOn: $islandDropEnabled)

            }
            if islandDropEnabled {
                Divider()
                choice("Highlight", selection: $notchDropHighlight, options: [(ShelfNotchHighlightPolicy.always, "While dragging"), (ShelfNotchHighlightPolicy.hover, "On notch hover"), (ShelfNotchHighlightPolicy.none, "Off")])
            }
        }
        settingsGroup("Placement") {
            choice("New shelf location", selection: $defaultLocation, options: (["Menu bar"] + ShelfScreenPosition.allCases.map { $0.rawValue }).map { ($0, $0) })
        }
        }
    }
    @ViewBuilder private var interactionSettings: some View {
        if advancedShelf {
            Button { advancedShelf = false } label: { Label("Shelf Interaction", systemImage: "chevron.left") }.buttonStyle(.borderless)
            ShelfSettingsPair {
            settingsGroup("Shelf size") {
            HStack { Text("Compact shelf size"); Spacer(); Text("\(compactSizePercent)%").monospacedDigit() }
            HStack(spacing: 10) {
                Slider(value: Binding(get: { Double(compactSizePercent) }, set: { compactSizePercent = Int($0) }), in: 90...150).frame(maxWidth: 300)
                Spacer(minLength: 8)
                Button("Reset") { compactSizePercent = 100 }
            }
            Divider()
            HStack { Text("Expanded shelf size"); Spacer(); Text("\(expandedSizePercent)%").monospacedDigit() }
            HStack(spacing: 10) {
                Slider(value: Binding(get: { Double(expandedSizePercent) }, set: {
                    fixedExpandedDimensions = ""
                    expandedSizePercent = Int($0.rounded())
                }), in: 70...150).frame(maxWidth: 300)
                Spacer(minLength: 8)
                Button("Reset") { fixedExpandedDimensions = ""; expandedSizePercent = 100 }
                ShelfSettingsInfo(message: "Controls width and adaptive maximum height. Reset clears saved fixed dimensions.")
            }
            HStack {
                ShelfSettingsInfo(message: "Save the current expanded window size. Resize manually to remember a new size, or use the slider preset. Overflow scrolls inside the shelf.")

                settingsToggle("Keep expanded shelf size fixed", isOn: Binding(
                    get: { fixedExpandedSize },
                    set: { enabled in
                        if enabled && !fixedExpandedSize {
                            fixedExpandedDimensions = (NSApp.delegate as? AppDelegate)?.currentExpandedShelfDimensions() ?? ""
                        }
                        fixedExpandedSize = enabled
                    }
                ))

            }
            if fixedExpandedSize, let size = ShelfExpandedGeometry.decode(fixedExpandedDimensions) {
                HStack {
                    Text("\(Int(size.width)) × \(Int(size.height)) pt").foregroundStyle(.secondary)
                    Spacer()
                    Button("Use slider size") { fixedExpandedDimensions = "" }
                    }
            }
            }
        } right: {
        settingsGroup("Inactivity") {
            timerRow("Collapse expanded shelf", value: $idleCollapseSeconds, values: [0, 3, 5, 10, 15, 30, 60], detail: "When inactive and the pointer is outside.")
            Divider()
            timerRow("Dock compact shelf", value: $idleDockSeconds, values: [0, 3, 5, 10, 15, 30, 60], detail: "Pinned shelves are excluded.")
            Divider()
            timerRow("Hide docked shelf", value: $idleHideDockedSeconds, values: [0, 5, 10, 15, 30, 60, 300], detail: "Items remain in Recent Shelves. Pinned shelves are excluded.")
        }
        settingsGroup("Visual effects") {
            settingsToggle("Glow on shelf handle hover", isOn: $handleGlow)
            Divider()
            settingsToggle("Celebration animation after dragging out files", isOn: $celebration)
        }
        }
        } else {
        ShelfSettingsPair {
        settingsGroup("Shelf behavior") {
            settingsToggle("Close shelf after dragging out", isOn: $closeAfterDrag)
            Divider()
            settingsToggle("Automatically dock shelves", isOn: $edgeDock)
            Divider()
            settingsToggle("Automatically move shelf after first drop", isOn: $autoParkTopRight)
            HStack {
                ShelfSettingsInfo(message: "Glide to the selected position on the current display after the first file is added. Existing shelves stay in place.")

                choice("Move shelf to", selection: $autoParkPosition, options: ShelfScreenPosition.allCases.map { ($0.rawValue, $0.rawValue) }).disabled(!autoParkTopRight)

            }
            Divider()
            HStack {
                ShelfSettingsInfo(message: "While dragging another file, bring the most recently parked compact shelf near the pointer. Return it to its original position when the drag ends. Pinned, docked and expanded shelves stay in place.")
                settingsToggle("Bring parked shelf near cursor while dragging", isOn: $recallParkedOnDrag)
            }.disabled(!autoParkTopRight)
            Divider()
            HStack { ShelfSettingsInfo(message: L("settings.collapse.description")); settingsToggle(L("Collapse expanded shelf when clicking outside"), isOn: $closeOnOutsideClick) }
        }
        settingsGroup("Everyday interaction") {
            settingsToggle("Show shelf search", isOn: $showShelfSearch)
            Divider()
            choice("Default file sorting", selection: $sortOrder, options: ["Date Added", "Name", "Size"].map { ($0, $0) })
            Divider()
            HStack { ShelfSettingsInfo(message: "Double-click the file stack to expand, or drag files directly from it."); choice("Expand existing shelf", selection: $activation, options: ShelfActivation.allCases.map { ($0, $0.label) }) }
        }
        } right: {
        settingsGroup("Shelf preferences") {
            HStack { ShelfSettingsInfo(message: "Automatically name shelves using file types. Manually assigned names are always preserved."); settingsToggle("Intelligent Shelf Names", isOn: $intelligentNames) }
        }
        settingsGroup("More options") {
            Button { advancedShelf = true } label: { HStack { Label("Advanced shelf settings", systemImage: "slider.horizontal.3"); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)

        }
        }
        }
    }
    private func generalLink(_ title: String, _ icon: String) -> some View {
        Button { generalPage = title } label: { HStack { Label(title, systemImage: icon); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
    }
    @ViewBuilder private var generalSettings: some View {
        if generalPage.isEmpty {
        ShelfSettingsPair {
        settingsGroup("Storage and preferences") {
            VStack(alignment: .leading, spacing: 6) {
                HStack { ShelfSettingsInfo(message: L("settings.expiry.description")); choice(L("Auto-delete shelves"), selection: $expiryDays, options: ShelfExpiry.allCases.map { ($0.rawValue, $0.label) }).id(pickedLanguage) }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {

                // Custom binding so the LanguagePreference write happens
                // synchronously inside the Picker's setter, before SwiftUI
                // tears down anything in response to the @State change.
                // .onChange is unreliable here — when the surrounding view
                // gets re-identified by a peer Picker's .id(), the handler
                // can be discarded before it runs.
                HStack { choice(L("Language"), selection: Binding(
                    get: { pickedLanguage },
                    set: { newValue in
                        pickedLanguage = newValue
                        LanguagePreference.current = newValue
                    }
                ), options: AppLanguage.allCases.map { ($0, $0.displayName) })

                 }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack { settingsToggle(L("Launch at login"), isOn: Binding(
                    get: { launchAtLogin },
                    set: { newValue in applyLaunchAtLogin(newValue) }
                ))
                .toggleStyle(.switch)
                 }
            }


        }
            } right: {
            settingsGroup("Email configuration") {
                HStack {
                    Label("Email provider", systemImage: "envelope")
                    Spacer(minLength: 8)
                    ModernSettingsMenu(title: "Email provider", selection: $emailProvider, options: [("Gmail", "Gmail"), ("System Mail", "System Mail")])
                }
                if emailProvider == "Gmail" {
                    Divider()
                    HStack {
                        Text("Smart Attach in Gmail")
                        ShelfSettingsInfo(message: "Experimental browser accessibility attachment for one local file. Never sends email. If verification fails, attach manually.")
                        Spacer(minLength: 8)
                        Toggle("Smart Attach in Gmail", isOn: $smartAttach).labelsHidden().toggleStyle(ShelfNativeSwitchStyle())
                    }
                    if smartAttach {
                        HStack {
                            Text("Accessibility permission"); Spacer()
                            Button("Allow…") { ShelfSmartAttach.requestPermission() }
                            Button("Check") { ShelfSmartAttach.report(ShelfSmartAttach.permissionGranted() ? "Accessibility granted. Click Mail on a single local file to test." : "Accessibility not granted. Enable DropShelf in Privacy & Security → Accessibility.") }
                        }
                        Text(smartAttachStatus).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            settingsGroup("Personalization") {
                generalLink("Menu Bar & Shortcuts", "command")
                Divider()
                generalLink("Favourites & Clipboard", "star")
            }
            }
        } else {
            Button { generalPage = "" } label: { Label("General", systemImage: "chevron.left") }.buttonStyle(.borderless)
            if generalPage == "Menu Bar & Shortcuts" {
        ShelfSettingsPair {
        settingsGroup("Actions and shortcuts") {
            HStack { Label("Action menu", systemImage: "slider.horizontal.3"); Spacer(); Button("Edit…") { showActionPreferences = true } }
            Divider()
            HStack { Label("Keyboard shortcuts", systemImage: "keyboard"); Spacer(); Button("Edit…") { showShortcuts = true } }
        }.sheet(isPresented: $showActionPreferences) { ShelfActionPreferencesView() }
         .sheet(isPresented: $showShortcuts) { ShelfShortcutSettings() }
        settingsGroup("DropShelf menu") {
            HStack { Label("Menu items", systemImage: "list.bullet"); Spacer(); Button("Edit…") { showStatusMenuEditor = true } }
        }.sheet(isPresented: $showStatusMenuEditor) { ShelfStatusMenuEditor() }
        } right: {
        settingsGroup("Application appearance") {
            HStack {
                ShelfSettingsInfo(message: "Keep the menu bar enabled when the Dock icon is hidden.")
 settingsToggle("Show in menu bar", isOn: Binding(get: { showInMenuBar }, set: { value in
                showInMenuBar = value
                (NSApp.delegate as? AppDelegate)?.applyGeneralAppearance()
            })).disabled(!showInDock)

            }
            Divider()
            choice("Menu bar icon", selection: $menuBarIconStyle, options: ["Traditional", "Stack", "Filled"].map { ($0, $0) })
                .onChange(of: menuBarIconStyle) { _ in (NSApp.delegate as? AppDelegate)?.applyGeneralAppearance() }
            Divider()
            settingsToggle("Show in Dock", isOn: Binding(get: { showInDock }, set: { value in
                showInDock = value
                if !value { showInMenuBar = true }
                (NSApp.delegate as? AppDelegate)?.applyGeneralAppearance()
            }))
            Divider()
            ShelfDataLocationSettings()
        }
        }
            } else {
        ShelfSettingsPair {
        settingsGroup("Favourite items") { ShelfFavouriteSettings() }
        if favouriteItemsEnabled {
            settingsGroup("Favourite locations") { ShelfAutomationSettings(monitoring: false) }
        }
        } right: {
        settingsGroup("Clipboard Shelf") {
            HStack { ShelfSettingsInfo(message: "Supported clipboard changes are saved locally. Turn off for sensitive work; some apps do not mark confidential clipboard contents. OCR text is saved even when this is off. Items follow Auto-delete shelves individually."); settingsToggle("Copy to Shelf (⌘C)", isOn: $clipboardAutoCollect) }
            if clipboardAutoCollect {
                Divider()
                settingsToggle("Show shelf when copying", isOn: $clipboardShowOnCopy)
            }
        }
        }
            }
        }
    }
    @ViewBuilder private var pdfSettings: some View {
        ShelfSettingsPair {
        settingsGroup("OCR Translation") {
            if #available(macOS 15.0, *) {
                ShelfOCRTranslationSettings()
            } else {
                note("Screen translation requires macOS 15 or later. OCR remains available.")
            }
        }
        } right: {
        settingsGroup("Document conversion") {
            HStack { choice("PDF to Word mode", selection: $pdfWordMode, options: [("automatic", "Automatic"), ("editable", "Editable Word"), ("appearance", "Preserve appearance")])
            ShelfSettingsInfo(message: "Automatic uses editable layout for text PDFs and preserves page images for scanned or mixed PDFs. Preserve appearance keeps fonts, borders and graphics visually but is not editable. Editable Word uses OCR for scans; complex formatting may be lost.") }

        }
        }
    }
    @ViewBuilder private var updateSettings: some View {
        ShelfSettingsPair {
        settingsGroup("About DropShelf") {
            HStack { Text("Version " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development")); Spacer(); Button("Check for Updates") { (NSApp.delegate as? AppDelegate)?.checkForUpdatesFromSettings() } }
            Divider()
            HStack { Label("Quick Guide", systemImage: "book"); Spacer(); Button("Open…") { guide = .quickGuide } }
            HStack { Label("What's New", systemImage: "sparkles"); Spacer(); Button("View…") { guide = .whatsNew } }
        }
        } right: {
        settingsGroup("System access") {
            Button { showingPermissions = true } label: {
                HStack { Label("Permissions", systemImage: "checkmark.shield"); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        settingsGroup("Software updates") {
            VStack(alignment: .leading, spacing: 6) {
                HStack { settingsToggle(L("Automatically check for updates"), isOn: $autoCheckUpdates)
                    .toggleStyle(.switch)
                 }
            }
        }
        }
    }
    private func applyLaunchAtLogin(_ enable: Bool) {
        do {
            try LaunchAtLoginManager.setEnabled(enable)
            launchAtLogin = LaunchAtLoginManager.isEnabled
        } catch {
            NSLog("Shelf: launch-at-login toggle failed — \(error)")
            launchAtLogin = LaunchAtLoginManager.isEnabled
            let alert = NSAlert()
            alert.messageText = L("Couldn't Update Login Items")
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: L("OK"))
            alert.runModal()
        }
    }
}

/// Writes a LaunchAgent plist to `~/Library/LaunchAgents/` so launchd will
/// start Shelf at the next login. Works for both `.app` bundles (uses
/// `/usr/bin/open -a` so the app activates with the right policy) and raw
/// SwiftPM debug binaries (executes them directly). Toggling off just
/// removes the plist — already-running processes keep running until the
/// user logs out, which is fine because the user is editing settings inside
/// that running process.
enum LaunchAtLoginManager {
    static let label = "com.shelf.ShelfDemo.LaunchAgent"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enable: Bool) throws {
        if enable {
            try install()
        } else {
            try uninstall()
        }
    }

    private static func install() throws {
        let dir = plistURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true
        )

        let arguments: [String]
        if let appURL = appBundleURL() {
            // Activation through `open -a` — launchd execs the binary directly
            // otherwise, which doesn't give a `.app` its expected activation
            // policy and would cause a duplicate process.
            arguments = ["/usr/bin/open", "-a", appURL.path]
        } else {
            // Dev / raw executable — launch it directly. Path is captured at
            // toggle time, so if the user later moves the binary they need
            // to re-toggle.
            arguments = [Bundle.main.executablePath ?? CommandLine.arguments[0]]
        }

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": arguments,
            "RunAtLoad": true,
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0
        )
        try data.write(to: plistURL, options: .atomic)
    }

    private static func uninstall() throws {
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
    }

    private static func appBundleURL() -> URL? {
        let path = Bundle.main.bundlePath
        return path.hasSuffix(".app") ? URL(fileURLWithPath: path) : nil
    }
}

// Native menu with a lightweight, appearance-aware settings label.

struct ModernSettingsMenu<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(Value, String)]

    @State private var hovering = false

    private var selectedTitle: String {
        options.first {
            $0.0 == selection
        }?.1 ?? String(describing: selection)
    }

    var body: some View {
        Button {
            let menu = NSMenu()

            for (value, label) in options {
                let item = NSMenuItem(
                    title: label,
                    action: nil,
                    keyEquivalent: ""
                )

                let target = ShelfPopupTarget {
                    selection = value
                }

                item.target = target
                item.action = #selector(
                    ShelfPopupTarget.invoke
                )
                item.representedObject = target
                item.state = selection == value
                    ? .on : .off

                menu.addItem(item)
            }

            let location = NSEvent.mouseLocation

            menu.popUp(
                positioning: nil,
                at: location,
                in: nil
            )
        } label: {
            HStack(spacing: 8) {
                Text(selectedTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(
                        size: 10,
                        weight: .semibold
                    ))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 18)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                Color.primary.opacity(
                    hovering ? 0.08 : 0
                ),
                in: RoundedRectangle(cornerRadius: 9)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(selectedTitle))
    }
}

private final class ShelfPopupTarget: NSObject {
    let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func invoke() {
        handler()
    }
}

private struct ShelfSettingsContentMaterial: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
        } else {
            ZStack {
                ShelfSettingsSidebarMaterial(material: .windowBackground)
                if colorScheme == .dark { Color.black.opacity(0.14) }
            }
        }
    }
}

private struct ShelfAdaptiveSettingsSidebar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        ZStack {
            ShelfSettingsSidebarMaterial(material: .sidebar)
            Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency ? 1 : 0.08)
            if !reduceTransparency && colorScheme == .dark { Color.black.opacity(0.08) }
        }
    }
}

private struct ShelfSettingsSidebarMaterial: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) { if nsView.material != material { nsView.material = material } }
}

private struct ShelfDataLocationSettings: View {
    @State private var pending = ShelfDataLocation.pendingParent
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Application data"); Spacer()
                ShelfSettingsActionMenu(title: "Manage…", commands: [
                    ShelfSettingsCommand(title: "Show in Finder…") { NSWorkspace.shared.open(ShelfDataLocation.root) },
                    ShelfSettingsCommand(title: "Change Location…") {
                        ShelfFolderPicker.choose(owner: NSApp.keyWindow, initial: ShelfDataLocation.root.deletingLastPathComponent()) { url in
                            if let url { schedule(url) }
                        }
                    },
                    ShelfSettingsCommand(title: "Use Application Support") { schedule(ShelfDataLocation.defaultParent) }
                ] + (pending == nil ? [] : [ShelfSettingsCommand(title: "Cancel pending change") { ShelfDataLocation.cancel(); pending = nil }]))
            }
            Text(ShelfDataLocation.root.path).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            if let pending {
                Text("Next launch: copy data into \(pending). Quit normally and reopen DropShelf. The previous directory is retained as a backup.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func schedule(_ url: URL) {
        do { try ShelfDataLocation.schedule(parent: url); pending = ShelfDataLocation.pendingParent }
        catch { ShelfDataLocation.alert("Cannot change location", error.localizedDescription) }
    }
}

private struct ShelfSettingsWindowDrag: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.contentShape(Rectangle()).gesture(WindowDragGesture())
        } else {
            content
        }
    }
}

@MainActor private struct IslandMediaStatusView: View {
    @ObservedObject var island: NotchIsland
    var body: some View { if !island.mediaStatus.isEmpty { Text(island.mediaStatus).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) } }
}

#if DROPSHELF_ACTIVITY_TESTING
@MainActor private struct IslandCategoryTestMenu: View {
    let category: String
    @ObservedObject var island: NotchIsland
    private var scenarios: [IslandTestScenario] {
        switch category {
        case "Appearance", "Gestures & Animations", "Now Playing": return [.music,.video,.paused]
        case "Battery": return [.charging,.unplugged,.low,.full]
        case "Bluetooth": return [.bluetooth]
        case "Downloads": return [.download]
        case "Network": return [.offline,.online,.vpn]
        case "Volume": return [.volume]
        case "Focus": return [.focusOn,.focusOff]
        case "Screen Capture": return [.countdown,.recording,.screenshot]
        case "Timer": return [.timer,.timerDone]
        case "Calendar": return [.calendar]
        case "External Devices": return [.device]
        case "Session": return [.session]
        case "DropShelf Activities": return [.processing,.workflow,.cleaning]
        default: return []
        }
    }
    var body: some View {
        if !scenarios.isEmpty {
            Menu("Test") {
                ForEach(scenarios) { scenario in Button(scenario.rawValue) { island.beginSimulation(scenario, hold: true, open: false) } }
                Divider()
                Button("Stop test") { island.endSimulation() }.disabled(island.simulation == nil)
            }.fixedSize().controlSize(.small)
        }
    }
}
@MainActor private struct IslandTestLabView: View {
    @ObservedObject var island: NotchIsland
    @State private var hold = true
    @State private var open = false
    private let groups: [(String,[IslandTestScenario])] = [
        ("Media", [.music,.video,.paused]), ("Battery", [.charging,.unplugged,.low,.full]),
        ("System", [.bluetooth,.offline,.online,.vpn,.volume,.focusOn,.focusOff,.device,.session]),
        ("Capture and timer", [.countdown,.recording,.screenshot,.timer,.timerDone,.calendar]),
        ("DropShelf", [.processing,.workflow,.cleaning,.download])]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("TEST BUILD · Orange outline = simulated activity").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            Text("Uses the actual notch appearance and animation engine. No charger, Bluetooth accessory, camera, recording, real playback or file operation is started. Activity switches are bypassed for preview only.").font(.caption).foregroundStyle(.secondary)
            Toggle("Keep visible for 30 seconds", isOn: $hold)
            Text("Expanded tests stay open for at least five seconds, or 30 seconds when enabled. Compact tests use configured durations.").font(.caption).foregroundStyle(.secondary)
            Toggle("Start expanded", isOn: $open)
            HStack {
                Text(island.simulation?.scenario.rawValue ?? "No active test").fontWeight(.medium)
                Spacer()
                if let run = island.simulation { TimelineView(.periodic(from:.now,by:1)) { c in Text("\(Int(ceil(run.remaining(at:c.date)))) s").monospacedDigit().foregroundStyle(.secondary) } }
                Button("Stop test") { island.endSimulation() }.disabled(island.simulation == nil)
            }
            HStack { Button("Expand") { island.show(expanded: true) }; Button("Collapse") { island.setExpanded(false) } }
            ForEach(groups.indices,id:\.self) { index in
                Divider()
                Text(groups[index].0).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(groups[index].1) { scenario in
                    HStack { Text(scenario.rawValue); Spacer(); Button("Test") { island.beginSimulation(scenario, hold: hold, open: open) }.accessibilityLabel("Test " + scenario.rawValue) }
                }
            }
            Text("Real recording or keyboard cleaning cancels a test. Stop test returns to the actual activity. Camera and authentication must be tested using their real controls.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
#endif


// Let SwiftUI use the system switch instead of embedding legacy NSSwitch views.
struct ShelfNativeSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(isOn: configuration.$isOn) { configuration.label }
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.regular)
    }
}

// Do not create a text editor until the user explicitly clicks or presses Cmd-F.
// This prevents AppKit from selecting the search field when the window opens.
struct ShelfNativeSearchField: View {
    @Binding var text: String
    var focusRequest: Int = 0
    var placeholder = "Search settings"
    @State private var editing = false
    @FocusState private var focused: Bool
    private func beginEditing() { editing = true; focused = true }
    private func endEditing() { focused = false; editing = false }
    var body: some View {
        HStack(spacing: 6) {
            if editing {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onAppear { focused = true }
                    .onSubmit { endEditing() }
                    .onExitCommand { text = ""; endEditing() }
                    .accessibilityLabel(Text(placeholder))
            } else {
                Button(action: beginEditing) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        Text(text.isEmpty ? placeholder : text)
                            .foregroundStyle(text.isEmpty ? Color.secondary : Color.primary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(Text(placeholder))
                    .accessibilityValue(Text(text))
            }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onChange(of: focusRequest) { _ in beginEditing() }
        .onChange(of: focused) { value in if !value { editing = false } }
    }
}

private struct ShelfStatusMenuVisibilityRow: View {
    let entry: ShelfStatusMenuPreference
    @AppStorage private var shown: Bool
    init(entry: ShelfStatusMenuPreference) {
        self.entry = entry
        _shown = AppStorage(wrappedValue: entry.defaultVisible, entry.key)
    }
    var body: some View {
        HStack(spacing: 8) {
            Text(entry.title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Toggle(entry.title, isOn: entry.required ? .constant(true) : $shown)
                .labelsHidden().toggleStyle(ShelfNativeSwitchStyle())
                .disabled(entry.required)
        }
    }
}

private struct ShelfStatusMenuEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Customize DropShelf Menu").font(.title2.bold())
            Text("Choose which items appear in the menu bar.").foregroundStyle(.secondary).font(.caption)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(ShelfStatusMenuPreference.allCases) { entry in
                        ShelfStatusMenuVisibilityRow(entry: entry)
                        if entry != ShelfStatusMenuPreference.allCases.last { Divider() }
                    }
                }.padding(12).background(ShelfSettingsPalette.card(scheme), in: RoundedRectangle(cornerRadius: 12))
            }.frame(height: 380)
            Text("Settings and Quit always remain available. Active recording and Keep Mac Awake can always be stopped.").font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done") { dismiss() }.buttonStyle(ShelfGlassButton(prominent: true)).keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 420).tint(ShelfSettingsPalette.accent)
    }
}
