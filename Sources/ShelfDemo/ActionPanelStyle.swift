import AppKit
import QuartzCore
import SwiftUI

@MainActor enum ShelfFrameAnimator {
    static func animate(_ window: NSWindow, to frame: NSRect, reduceMotion: Bool, duration: TimeInterval = ActionPanelResizePolicy.morphDuration, completion: (() -> Void)? = nil) {
        guard window.frame != frame else { completion?(); return }
        if reduceMotion { window.setFrame(frame, display: true); completion?(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = false
            window.animator().setFrame(frame, display: true)
        }, completionHandler: { Task { @MainActor in completion?() } })
    }
}

struct ActionPanelHeader: View {
    let title: String
    let subtitle: String
    let symbol: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 19, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
                .background(Color.primary.opacity(0.07), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 44)
        .overlay {
            ShelfWindowDragHandle()
        }
    }
}

// The AppKit content view owns the viewport size. A hidden shelf can be much
// taller than a compact action, so it must never participate in root sizing.
struct ShelfActionViewport<Shelf: View, Action: View>: View {
    let shelfSize: CGSize?
    let actionWidth: CGFloat?
    let actionHeight: CGFloat?
    let restoringShelf: Bool
    let showingAction: Bool
    let preparingAction: Bool
    let fitActionToViewport: Bool
    let centerRestoringShelf: Bool
    let centerModeResize: Bool
    private let shelf: Shelf
    private let action: Action

    init(shelfSize: CGSize?, actionWidth: CGFloat?, actionHeight: CGFloat? = nil, showingAction: Bool, preparingAction: Bool = false, restoringShelf: Bool = false,
         fitActionToViewport: Bool = false, centerRestoringShelf: Bool = false, centerModeResize: Bool = false,
         @ViewBuilder shelf: () -> Shelf, @ViewBuilder action: () -> Action) {
        self.shelfSize = shelfSize; self.actionWidth = actionWidth
        self.actionHeight = actionHeight; self.restoringShelf = restoringShelf
        self.showingAction = showingAction; self.preparingAction = preparingAction
        self.fitActionToViewport = fitActionToViewport; self.centerRestoringShelf = centerRestoringShelf
        self.centerModeResize = centerModeResize
        self.shelf = shelf(); self.action = action()
    }

    var body: some View {
        GeometryReader { viewport in
            Color.clear
                .frame(width: viewport.size.width, height: viewport.size.height)
                .overlay(alignment: centerModeResize || (centerRestoringShelf && restoringShelf) ? .top : .topLeading) {
                    shelf
                        .frame(width: shelfSize?.width ?? viewport.size.width,
                               height: shelfSize?.height ?? viewport.size.height)
                        .opacity(showingAction ? 0 : 1)
                        .transaction {
                            if showingAction || preparingAction || restoringShelf || centerModeResize {
                                $0.animation = nil; $0.disablesAnimations = true
                            }
                        }
                        .allowsHitTesting(!showingAction && !preparingAction && !restoringShelf)
                        .accessibilityHidden(showingAction || preparingAction || restoringShelf)
                }
                .overlay(alignment: .topLeading) {
                    action
                        .frame(width: fitActionToViewport ? viewport.size.width : (actionWidth ?? viewport.size.width),
                               height: fitActionToViewport ? viewport.size.height : ActionPanelResizePolicy.contentHeight(target: actionHeight, viewport: viewport.size.height, preparing: preparingAction),
                               alignment: .topLeading)
                        .opacity(showingAction ? 1 : 0)
                        .transaction {
                            if preparingAction || restoringShelf || !fitActionToViewport {
                                $0.animation = nil; $0.disablesAnimations = true
                            }
                        }
                        .allowsHitTesting(showingAction && !restoringShelf)
                        .accessibilityHidden(!showingAction || restoringShelf)
                }
                .clipped()
        }
        .transaction {
            if preparingAction || restoringShelf || (showingAction && !fitActionToViewport) {
                $0.animation = nil; $0.disablesAnimations = true
            }
        }
    }
}

// Both shelf faces use stable endpoint sizes during a native frame morph.
// The live viewport drives opacity, so there is no second animation clock.
struct ShelfModeSurface<Compact: View, Expanded: View>: View {
    let isExpanded: Bool
    let pending: ShelfModeResize?
    // Capture only the needed face values outside the live GeometryReader.
    // Resizing the window now changes the viewport and opacity, rather than
    // repeatedly invoking the parent builders for the same endpoint content.
    private let compact: Compact?
    private let expanded: Expanded?

    init(isExpanded: Bool, pending: ShelfModeResize?, @ViewBuilder compact: () -> Compact,
         @ViewBuilder expanded: () -> Expanded) {
        self.isExpanded = isExpanded; self.pending = pending
        self.compact = (!isExpanded || pending != nil) ? compact() : nil
        self.expanded = (isExpanded || pending != nil) ? expanded() : nil
    }

    var body: some View {
        GeometryReader { viewport in
            let opacity = pending?.expandedOpacity(at: viewport.size, fallback: isExpanded) ?? (isExpanded ? 1 : 0)
            Color.clear
                .frame(width: viewport.size.width, height: viewport.size.height)
                .overlay(alignment: .top) {
                    if let compact {
                        compact
                            .frame(width: pending?.compactSize.width ?? viewport.size.width,
                                   height: pending?.compactSize.height ?? viewport.size.height)
                            .opacity(1 - opacity)
                            .transition(.identity)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let expanded {
                        expanded
                            .frame(width: pending?.expandedSize.width ?? viewport.size.width,
                                   height: pending?.expandedSize.height ?? viewport.size.height)
                            .opacity(opacity)
                            .transition(.identity)
                    }
                }
                .clipped()
                .transaction {
                    if pending != nil { $0.animation = nil; $0.disablesAnimations = true }
                }
        }
    }
}

// Compact header keeps navigation available while the options scroll.
struct CompactActionHeader: View {
    let title: String
    let subtitle: String
    let busy: Bool
    let valid: Bool
    let canCancel: Bool
    let close: () -> Void
    let run: () -> Void
    var body: some View {
        HStack(spacing: 9) {
            Button(action: close) {
                Image(systemName: busy ? "xmark" : "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                .disabled(busy && !canCancel).help(busy ? "Cancel processing" : "Back")
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .medium)).lineLimit(2)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .overlay { ShelfWindowDragHandle() }
            if busy { ProgressView().controlSize(.small) }
            Button("Continue", action: run).buttonStyle(ShelfGlassButton(prominent: true))
                .keyboardShortcut(.defaultAction).disabled(busy || !valid)
        }.frame(minHeight: 32)
            .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
            .background(GeometryReader { geometry in
                Color.clear.preference(key: ToolHeightPreference.self,
                                       value: ["header": geometry.size.height, "footer": 0])
            })
    }
}

struct ActionPanelGroup<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct ActionPanelFooter: View {
    let title: String
    let busy: Bool
    let valid: Bool
    let close: () -> Void
    let run: () -> Void
    var primaryLabel: String = "Continue"
    var body: some View {
        HStack(spacing: 12) {
            if busy { ProgressView().controlSize(.small); Text("Processing…").foregroundStyle(.secondary).font(.caption) }
            Spacer()
            Button(action: close) {
                Label("Back", systemImage: "chevron.left")
            }
                .buttonStyle(ShelfGlassButton())
                .keyboardShortcut(.cancelAction).disabled(busy)
            Button(primaryLabel, action: run)
                .buttonStyle(ShelfGlassButton(prominent: true))
                .keyboardShortcut(.defaultAction).disabled(busy || !valid)
        }.controlSize(.regular)
    }
}

struct ActionPanelSafety: View {
    var body: some View {
        Label("Original files are preserved", systemImage: "checkmark.shield")
            .font(.subheadline).foregroundStyle(.secondary)
    }
}

struct ActionPanelError: View {
    let message: String
    var body: some View {
        if !message.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                Text(message).font(.caption).foregroundStyle(.primary).textSelection(.enabled)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(10).background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
        }
    }
}

// Measure the actual intrinsic content, not the scroll viewport. The parent
// window caps the requested height to the screen and leaves scrolling intact.
struct ToolHeightPreference: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}
extension View {
    func measureToolHeight(_ part: String) -> some View {
        background(GeometryReader { geometry in
            Color.clear.preference(key: ToolHeightPreference.self, value: [part: geometry.size.height])
        })
    }
}


struct ActionOutputNameRow: View {
    let label: String
    @Binding var name: String
    let fileExtension: String
    var optional: Bool = false
    var body: some View {
        HStack(spacing: 8) {
            Text(label).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            TextField(optional ? "Automatic" : "Name", text: $name)
                .textFieldStyle(.plain).multilineTextAlignment(.trailing)
                .padding(8).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(label)
            if !fileExtension.isEmpty { Text(".\(fileExtension)").foregroundStyle(.secondary).fixedSize() }
        }.frame(minHeight: 24)
    }
}

struct ActionOutputPicker: View {
    let label: String
    @Binding var destination: ShelfOutputDestination
    let folder: URL?
    let choose: () -> Void
    var body: some View {
        HStack {
            Text("Show output in"); Spacer(minLength: 8)
            ModernSettingsMenu(title: "Show output in", selection: $destination,
                options: [(.shelf, "Current Shelf"), (.folder, "Finder"), (.downloads, "Downloads")])
                .frame(width: 140, alignment: .trailing)
        }.frame(minHeight: 24)
        if destination == .folder {
            Divider()
            HStack(spacing: 10) {
                Text("Save in"); Spacer(minLength: 6)
                Button(action: choose) {
                    Text(folder?.lastPathComponent ?? "Choose Folder…")
                        .lineLimit(1).truncationMode(.middle)
                        .frame(width: 124, alignment: .trailing)
                }.buttonStyle(ShelfGlassButton()).help(folder?.path ?? "Choose an output folder")
            }.frame(minHeight: 24)
        }
    }
}

// Shared sizing policy: scroll only the body, keep navigation in view.
// No intrinsic hosting-view constraints. Used by the shelf morph and by standalone recording tools.
enum ActionPanelSizing {
    static func height(header: CGFloat, body: CGFloat, footer: CGFloat, spacing: CGFloat = 12, available: CGFloat) -> CGFloat? {
        guard [header, body, footer, spacing, available].allSatisfy({ $0.isFinite }),
              header > 0, body > 0, footer >= 0, spacing >= 0, available > 0 else { return nil }
        if footer == 0 { return min(available, ceil(header + body + 24 + spacing + 2)) }
        return min(available, ceil(header + body + footer + 32 + 3 * spacing + 1))
    }
}

// Geometry is independent of AppKit window ownership and can be regression-tested.
enum ShelfActionMorphGeometry {
    static func frame(anchoredTo anchor: CGRect, width: CGFloat, height: CGFloat, in screen: CGRect) -> CGRect {
        let w = max(1, min(width, screen.width - 16))
        let h = max(1, min(height, screen.height - 16))
        let x = max(screen.minX + 8, min(anchor.midX - w / 2, screen.maxX - w - 8))
        let y = max(screen.minY + 8, min(anchor.maxY - h, screen.maxY - h - 8))
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

// Standalone capture tools may still use a window when no shelf initiated them.
@MainActor enum ActionPanelWindow {
    static func make<Content: View>(title: String, width: CGFloat, height: CGFloat, near owner: NSWindow?, back: @escaping () -> Void, @ViewBuilder content: () -> Content) -> NSPanel {
        let screen = owner?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 700)
        let w = min(width, screen.width - 16)
        let h = min(height, screen.height - 16)
        let anchor = owner?.frame ?? NSRect(x: screen.midX, y: screen.midY + h / 2, width: 0, height: 0)
        let right = anchor.maxX + 12
        let left = anchor.minX - w - 12
        let preferredX = owner == nil ? screen.midX - w / 2 : (right + w <= screen.maxX - 8 ? right : (left >= screen.minX + 8 ? left : anchor.midX - w / 2))
        let x = max(screen.minX + 8, min(preferredX, screen.maxX - w - 8))
        let y = max(screen.minY + 8, min(anchor.maxY - h, screen.maxY - h - 8))
        let frame = NSRect(x: x, y: y, width: w, height: h)
        let panel = FloatingPanel(contentRect: frame, content: content)
        panel.styleMask.remove(.resizable)
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.title = title
        panel.actionBack = back
        panel.setFrame(frame, display: false)
        return panel
    }

    static func fit(_ panel: NSPanel, sizes: [String: CGFloat], spacing: CGFloat = 12) {
        guard panel.attachedSheet == nil,
              let header = sizes["header"], let body = sizes["body"], let footer = sizes["footer"] else { return }
        let screen = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
        guard let height = ActionPanelSizing.height(header: header, body: body, footer: footer, spacing: spacing, available: screen.height - 16) else { return }
        var frame = panel.frame
        guard abs(frame.height - height) > 2 else { return }
        frame.origin.y = max(screen.minY + 8, min(frame.maxY - height, screen.maxY - height - 8))
        frame.size.height = height
        panel.setFrame(frame, display: true)
    }
}

struct ActionPanelFileSummary: View {
    let urls: [URL]
    var body: some View {
        ActionPanelGroup {
            HStack(spacing: 12) {
                Image(systemName: urls.first?.pathExtension.lowercased() == "pdf" ? "doc.fill" : "doc.on.doc")
                    .font(.system(size: 22)).foregroundStyle(urls.first?.pathExtension.lowercased() == "pdf" ? Color.red : Color.accentColor)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text(urls.count == 1 ? (urls.first?.lastPathComponent ?? "File") : "\(urls.count) files")
                        .font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text(urls.count == 1 ? (urls.first?.deletingLastPathComponent().lastPathComponent ?? "") : urls.prefix(3).map(\.lastPathComponent).joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

// Used only for app-owned utility/dialog windows, not capture masks, media
// canvases, system permission alerts or the floating Spark shelf.
private struct ShelfPopupVisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct ShelfPopupSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    let radius: CGFloat?
    func body(content: Content) -> some View {
        content.background {
            ZStack {
                if reduceTransparency {
                    Color(nsColor: .windowBackgroundColor)
                } else {
                    ShelfPopupVisualEffect()
                    scheme == .dark ? Color.black.opacity(0.16) : Color.white.opacity(0.10)
                }
            }.allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: radius ?? 0, style: .continuous))
    }
}

extension View {
    func shelfPopupSurface(radius: CGFloat? = nil) -> some View {
        modifier(ShelfPopupSurface(radius: radius))
    }
}

@MainActor enum ShelfPopupWindowAppearance {
    static func apply(to window: NSWindow) {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.titlebarAppearsTransparent = true
        window.hasShadow = true
    }
}
