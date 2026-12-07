import AppKit
import SwiftUI

// Preferences are scoped to file type. Mixed selections use General sharing.
enum InstantActionCategory: String, CaseIterable {
    case general = "General", pdf = "PDF", image = "Images"
    var actions: [InstantActionKind] {
        switch self {
        case .general: return [.airDrop, .messages, .mail, .whatsApp, .googleDriveLink, .iCloudUpload, .oneDriveLink, .cleanApplication]
        case .pdf: return [.airDrop, .messages, .mail, .whatsApp, .compressPDF, .mergePDF, .googleDriveLink, .iCloudUpload, .oneDriveLink]
        case .image: return [.airDrop, .messages, .mail, .whatsApp, .enhance, .imageEditor, .googleDriveLink, .iCloudUpload, .oneDriveLink].filter { ShelfReleasePolicy.imageEditor || $0 != .imageEditor }
        }
    }
}
enum InstantActionKind: String, Hashable {
    case airDrop = "AirDrop", messages = "Messages", mail = "Mail", whatsApp = "WhatsApp"
    case compressPDF = "Compress PDF", mergePDF = "Merge PDFs", enhance = "Enhance Image Quality"
    case imageEditor = "Smart Image Editor"
    case googleDriveLink = "Copy Google Drive Link"
    case oneDriveLink = "Copy OneDrive Link"
    case iCloudUpload = "Upload to iCloud Drive"
    case cleanApplication = "Clean Application"
    var symbol: String {
        switch self {
        case .cleanApplication: return "trash"
        case .airDrop: return "wave.3.right"
        case .messages: return "message"
        case .mail: return "envelope"
        case .whatsApp: return "phone.bubble.left"
        case .compressPDF: return "arrow.down.right.and.arrow.up.left"
        case .mergePDF: return "doc.on.doc"
        case .enhance: return "wand.and.stars"
        case .imageEditor: return "slider.horizontal.3"
        case .oneDriveLink: return "link"
        case .googleDriveLink: return "link"
        case .iCloudUpload: return "icloud.and.arrow.up"
        }
    }
    var defaultEnabled: Bool { self != .cleanApplication && self != .compressPDF && self != .mergePDF && self != .imageEditor && self != .googleDriveLink && self != .iCloudUpload && self != .oneDriveLink }
    func key(_ category: InstantActionCategory) -> String { "shelf.instantAction.\(category.rawValue).\(rawValue)" }
}
enum InstantActionSelection {
    static let maximum = 4
    static func selected(_ category: InstantActionCategory, defaults: UserDefaults = .standard) -> [InstantActionKind] {
        Array(category.actions.filter { defaults.object(forKey: $0.key(category)) as? Bool ?? $0.defaultEnabled }.prefix(maximum))
    }
    static func save(_ selected: Set<InstantActionKind>, category: InstantActionCategory, defaults: UserDefaults = .standard) {
        let allowed = Set(category.actions.filter { selected.contains($0) }.prefix(maximum))
        for action in category.actions {
            let value = allowed.contains(action)
            if (defaults.object(forKey: action.key(category)) as? Bool ?? action.defaultEnabled) != value {
                defaults.set(value, forKey: action.key(category))
            }
        }
    }
}
struct InstantActionPreferenceGroup: View {
    let category: InstantActionCategory
    @State private var selected: Set<InstantActionKind>
    @State private var presentedSlot: Int? = nil
    init(category: InstantActionCategory) {
        self.category = category
        _selected = State(initialValue: Set(InstantActionSelection.selected(category)))
    }
    private var ordered: [InstantActionKind] {
        category.actions.filter { selected.contains($0) }
    }
    var body: some View {
        VStack(spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                ForEach(0..<InstantActionSelection.maximum, id: \.self) { index in
                    actionSlot(index)
                        .frame(minWidth: 0, maxWidth: .infinity)
                }
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 6)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            Text("\(selected.count) of \(InstantActionSelection.maximum) actions selected")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .onAppear { selected = Set(InstantActionSelection.selected(category)) }
    }
    // Short names are presentation-only; raw values, preference keys, action
    // menus, accessibility labels and floating Spark behavior stay unchanged.
    private func slotTitle(_ action: InstantActionKind?) -> String {
        guard let action else { return "Add action" }
        switch action {
        case .googleDriveLink: return "Google Drive"
        case .oneDriveLink: return "OneDrive"
        case .iCloudUpload: return "iCloud Drive"
        case .enhance: return "Enhance Image"
        case .imageEditor: return "Image Editor"
        case .cleanApplication: return "Clean App"
        default: return action.rawValue
        }
    }
    private func actionSlot(_ index: Int) -> some View {
        let action = index < ordered.count ? ordered[index] : nil
        return Button {
            presentedSlot = index
        } label: {
            VStack(spacing: 4) {
                Image(systemName: action?.symbol ?? "plus")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(action == nil ? Color.secondary : Color.primary)
                    .frame(width: 38, height: 38)
                    .background {
                        if action != nil {
                            RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.11))
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.secondary.opacity(action == nil ? 0.55 : 0.2),
                                          style: StrokeStyle(lineWidth: 1, dash: action == nil ? [4, 3] : []))
                    }
                Text(slotTitle(action))
                    .font(.caption)
                    .foregroundStyle(action == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(action.map { "Replace or remove \($0.rawValue)" } ?? "Add action")
        .accessibilityLabel(action.map { "Replace or remove \($0.rawValue)" } ?? "Add action \(index + 1)")
        .popover(isPresented: Binding(
            get: { presentedSlot == index },
            set: { if !$0 && presentedSlot == index { presentedSlot = nil } }
        ), arrowEdge: .bottom) {
            actionPicker(action)
        }
    }
    private func actionPicker(_ action: InstantActionKind?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(action == nil ? "Add action" : "Replace action")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 6).padding(.bottom, 2)
            ForEach(category.actions.filter { !selected.contains($0) }, id: \.self) { candidate in
                Button {
                    if let action { selected.remove(action) }
                    guard selected.count < InstantActionSelection.maximum else { return }
                    selected.insert(candidate)
                    InstantActionSelection.save(selected, category: category)
                    presentedSlot = nil
                } label: {
                    Label(candidate.rawValue, systemImage: candidate.symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ShelfSparkPickerRowStyle())
            }
            if let action {
                Divider()
                Button(role: .destructive) {
                    selected.remove(action)
                    InstantActionSelection.save(selected, category: category)
                    presentedSlot = nil
                } label: {
                    Label("Remove action", systemImage: "minus.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ShelfSparkPickerRowStyle())
            }
        }
        .padding(6)
        .frame(minWidth: 218, idealWidth: 230, maxWidth: 250)
    }
}

private struct ShelfSparkPickerRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ShelfSparkPickerRow(label: configuration.label, pressed: configuration.isPressed)
    }
}

private struct ShelfSparkPickerRow<Content: View>: View {
    let label: Content
    let pressed: Bool
    @State private var hover = false
    var body: some View {
        label.background(Color.primary.opacity(pressed ? 0.14 : hover ? 0.075 : 0),
                         in: RoundedRectangle(cornerRadius: 6))
            .onHover { hover = $0 }
    }
}

// A separate transparent panel avoids the shelf's rounded clipping mask.
private final class InstantActionsState: ObservableObject {
    @Published var expanded = false
    @Published var actions: [InstantActionKind] = []
    var values: () -> [Any] = { [] }
    var tool: (InstantActionKind) -> Void = { _ in }
}

private struct InstantShareBar: View {
    @ObservedObject var state: InstantActionsState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            if state.expanded {
                HStack(spacing: 8) {
                    ForEach(state.actions, id: \.self) { action in
                        switch action {
                        case .enhance, .compressPDF, .mergePDF, .imageEditor, .googleDriveLink, .iCloudUpload, .oneDriveLink, .cleanApplication:
                            Button { state.tool(action) } label: {
                                Image(systemName: action.symbol).frame(width: 34, height: 34)
                                    .background(.regularMaterial, in: Circle())
                            }.buttonStyle(.plain).help(action.rawValue).accessibilityLabel(action.rawValue)
                        default:
                            InstantShareButton(name: action.rawValue, symbol: action.symbol, values: state.values)
                        }
                    }
                }.transition(.opacity.combined(with: .scale(scale: 0.7)))
            } else {
                Button { state.expanded = true } label: {
                    Image(systemName: "bolt.fill").frame(width: 34, height: 34)
                        .background(.regularMaterial, in: Circle())
                }.buttonStyle(.plain).accessibilityLabel("Instant Actions")
                    .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: state.expanded)
    }
}

struct InstantActionsAnchor: NSViewRepresentable {
    var enabled: Bool
    var values: () -> [Any]
    var tool: (InstantActionKind) -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.anchor = view
        context.coordinator.enabled = enabled
        context.coordinator.setValues(values, tool: tool)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.enabled = enabled
        context.coordinator.setValues(values, tool: tool)
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }
    @MainActor final class Coordinator {
        weak var anchor: NSView?
        var enabled = false {
            didSet {
                guard oldValue != enabled else { return }
                if enabled { start() } else { stop() }
            }
        }
        private let state = InstantActionsState()
        private var timer: Timer?
        private var panel: NSPanel?
        private var lastNear = Date.distantPast
        private var lastFrame: NSRect?
        private var lastMovement = Date.distantPast
        private var needsFreshHover = true
        private var lastMouse: NSPoint?
        private var lastBarHover = Date.distantPast
        func setValues(_ values: @escaping () -> [Any], tool: @escaping (InstantActionKind) -> Void) { state.values = values; state.tool = tool }
        func start() {
            guard enabled, timer == nil else { return }
            scheduleTick(after: 0.08)
        }
        private func scheduleTick(after interval: TimeInterval) {
            guard enabled, timer == nil else { return }
            // One-shot timer: if the coordinator disappears, there is no
            // repeating run-loop source left behind. Retain fast hover updates.
            let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.timer = nil
                    self.tick()
                    guard self.enabled else { return }
                    let window = self.anchor?.window
                    let visible = window?.isVisible == true && window?.isMiniaturized == false
                    let near = window?.frame.insetBy(dx: -100, dy: -100).contains(NSEvent.mouseLocation) ?? false
                    let delay = ShelfCorePolicy.sparkPollInterval(visible: visible, near: near, barVisible: self.panel?.isVisible == true)
                    self.scheduleTick(after: delay)
                }
            }
            t.tolerance = interval * 0.25
            timer = t
            RunLoop.main.add(t, forMode: .common)
        }
        func stop() {
            timer?.invalidate(); timer = nil
            hide(); panel?.contentView = nil; panel = nil
            lastFrame = nil; lastNear = .distantPast; lastMouse = nil; needsFreshHover = true
        }
        private func hide() {
            if let panel, panel.isVisible { panel.orderOut(nil) }
            if state.expanded { state.expanded = false }
        }
        private func tick() {
            guard enabled, let source = anchor?.window, source.isVisible, !source.isMiniaturized else {
                hide(); lastFrame = nil; lastNear = .distantPast
                needsFreshHover = true; lastMouse = nil
                return
            }
            let shelf = source.frame
            let mouse = NSEvent.mouseLocation
            let movedMouse = lastMouse.map { hypot(mouse.x - $0.x, mouse.y - $0.y) > 0.5 } ?? false
            lastMouse = mouse
            if let old = lastFrame, old != shelf {
                lastFrame = shelf
                lastMovement = Date()
                lastNear = .distantPast
                needsFreshHover = true
                hide()
                return
            }
            lastFrame = shelf
            guard Date().timeIntervalSince(lastMovement) >= 0.25 else { hide(); return }
            guard let screen = source.screen?.visibleFrame else { hide(); return }
            // Do not classify every shelf item while the cursor is far from this shelf.
            if !shelf.insetBy(dx: -12, dy: -12).contains(mouse), panel?.isVisible != true {
                needsFreshHover = true; return
            }
            let values = state.values()
            let urls = values.compactMap { $0 as? URL }.filter { $0.isFileURL }
            let allFiles = !urls.isEmpty && urls.count == values.count
            let category: InstantActionCategory = allFiles && urls.allSatisfy(SmartFileActions.image) ? .image : allFiles && urls.allSatisfy(SmartFileActions.pdf) ? .pdf : .general
            let actions = InstantActionSelection.selected(category).filter { action in
                if action == .googleDriveLink { return allFiles && GoogleDriveCloud.shared.connected && GoogleDriveCloud.shared.enabled && !GoogleDriveCloud.shared.busy && ShelfCloudJob.shared.canStart }
                if action == .oneDriveLink { return allFiles && OneDriveCloud.shared.connected && OneDriveCloud.shared.enabled && !OneDriveCloud.shared.busy && ShelfCloudJob.shared.canStart }
                if action == .iCloudUpload { return allFiles && ICloudDrive.shared.configured && ICloudDrive.shared.enabled && !ICloudDrive.shared.busy && ShelfCloudJob.shared.canStart }
                if action == .cleanApplication { return ShelfCleanupPolicy.isApplicationSelection(urls, itemCount: values.count) }
                if action == .compressPDF { return urls.count == 1 }
                if action == .mergePDF { return urls.count > 1 }
                if action == .imageEditor { return urls.count == 1 && allFiles && ShelfImageEditorPreferences.enabled() }
                return true
            }
            guard !actions.isEmpty else { hide(); needsFreshHover = true; return }
            if state.actions != actions { state.actions = actions }
            let width = CGFloat(max(42, actions.count * 42))
            let x = max(screen.minX, min(shelf.midX - width / 2, screen.maxX - width))
            let below = shelf.minY - 50
            let y = below >= screen.minY ? below : min(shelf.maxY + 8, screen.maxY - 42)
            let frame = NSRect(x: x, y: y, width: width, height: 42)
            let trigger = NSRect(x: frame.midX - 21, y: frame.minY, width: 42, height: 42)
            let overShelf = shelf.insetBy(dx: -6, dy: -6).contains(mouse)
            let hitFrame = state.expanded ? frame : trigger
            let overBar = panel?.isVisible == true && hitFrame.insetBy(dx: -8, dy: -8).contains(mouse)
            if overBar { lastBarHover = Date() }
            if state.expanded && !overBar && Date().timeIntervalSince(lastBarHover) >= 0.20 { state.expanded = false }
            if needsFreshHover {
                guard overShelf && movedMouse else { hide(); return }
                needsFreshHover = false
            }
            if overShelf || overBar { lastNear = Date() }
            guard overShelf || overBar || Date().timeIntervalSince(lastNear) < (state.expanded ? 0.40 : 0.36) else {
                hide(); needsFreshHover = true; return
            }
            if panel == nil {
                let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
                p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false
                p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
                p.contentView = NSHostingView(rootView: InstantShareBar(state: state))
                panel = p
            }
            guard let panel else { return }
            if panel.level != source.level { panel.level = source.level }
            if panel.frame != frame { panel.setFrame(frame, display: true) }
            if !panel.isVisible { panel.orderFrontRegardless() }
            let ignoresMouse = !(state.expanded ? frame : trigger).contains(mouse)
            if panel.ignoresMouseEvents != ignoresMouse { panel.ignoresMouseEvents = ignoresMouse }
            if trigger.contains(mouse) && !state.expanded { lastBarHover = Date(); state.expanded = true }
        }
    }
}

private struct InstantShareButton: View {
    let name: String
    let symbol: String
    let values: () -> [Any]
    @State private var targeted = false
    @AppStorage("shelf.emailProvider") private var emailProvider = "Gmail"
    @AppStorage("shelf.smartAttach") private var smartAttach = false
    var body: some View {
        Button {
            _ = ShareCoordinator.shared.performInstant(name, values: values())
        } label: {
            Image(systemName: symbol)
            .frame(width: 34, height: 34)
            .background(.regularMaterial, in: Circle())
            .overlay(Circle().strokeBorder(targeted ? Color.accentColor : Color.clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
            .overlay(ShelfDropTarget(isTargeted: $targeted, allowDrop: { true }, preferredOperation: .copy, onDrop: perform))
            .help(name == "Mail" && emailProvider == "Gmail" ? (smartAttach ? "Smart Attach in Gmail (experimental)" : "Open Gmail Compose, then drag files from the shelf to attach") : name)
            .accessibilityLabel(name == "Mail" && emailProvider == "Gmail" ? "Open Gmail Compose" : name)
    }
    private func perform(_ pb: NSPasteboard) -> Bool {
        var values: [Any] = []
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            values = urls
        } else if let links = WebDragLinks.read(pb).first {
            values = [links]
        } else if let text = pb.string(forType: .string), !text.isEmpty {
            values = [text]
        } else { return false }
        return ShareCoordinator.shared.performInstant(name, values: values)
    }
}
