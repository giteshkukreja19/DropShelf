
import AppKit
import SwiftUI

// One request, one existing shelf window. Embedded actions own their worker
// state but use the same shelf morph as the standard image/document tools.
final class ShelfToolRequest: Identifiable {
    let id = UUID()
    let shelfID: UUID
    let action: SmartFileActions.Action?
    let urls: [URL]
    let preset: ShelfCustomAction?
    let embedded: (@MainActor (@escaping () -> Void) -> AnyView)?
    let usesCloudGeometry: Bool
    let fixedReviewSize: CGSize?
    var accepted = false

    init(shelfID: UUID, action: SmartFileActions.Action?, urls: [URL], preset: ShelfCustomAction? = nil,
         usesCloudGeometry: Bool = false, fixedReviewSize: CGSize? = nil, embedded: (@MainActor (@escaping () -> Void) -> AnyView)? = nil) {
        self.shelfID = shelfID; self.action = action; self.urls = urls
        self.preset = preset; self.embedded = embedded; self.usesCloudGeometry = usesCloudGeometry; self.fixedReviewSize = fixedReviewSize
    }
}

extension Notification.Name {
    static let shelfToolLifecycleChanged = Notification.Name("DropShelf.ToolLifecycleChanged")
    static let shelfToolRequested =
        Notification.Name("DropShelf.ToolRequested")
    static let shelfToolBackRequested = Notification.Name("DropShelf.ToolBackRequested")
    static let shelfCloudResultPositionRequested = Notification.Name("DropShelf.CloudResultPositionRequested")
    static let shelfCloudCompactRequested = Notification.Name("DropShelf.CloudCompactRequested")
}

@MainActor
enum ShelfToolRouter {
    static var activeShelves = Set<UUID>() {
        didSet {
            guard oldValue != activeShelves else { return }
            NotificationCenter.default.post(name: .shelfToolLifecycleChanged, object: nil)
        }
    }

    static func open(
        action: SmartFileActions.Action,
        urls: [URL],
        shelfID: UUID, preset: ShelfCustomAction? = nil
    ) {
        guard !urls.isEmpty else { return }
        let request = ShelfToolRequest(
            shelfID: shelfID,
            action: action,
            urls: urls, preset: preset
        )

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .shelfToolRequested,
                object: request
            )
        }
    }

    static func openEmbedded(shelfID: UUID, urls: [URL], usesCloudGeometry: Bool = false, fixedReviewSize: CGSize? = nil, onReject: @escaping () -> Void = {},
                             content: @escaping @MainActor (@escaping () -> Void) -> AnyView) {
        guard !urls.isEmpty, !activeShelves.contains(shelfID) else { onReject(); return }
        let request = ShelfToolRequest(shelfID: shelfID, action: nil, urls: urls, usesCloudGeometry: usesCloudGeometry, fixedReviewSize: fixedReviewSize, embedded: content)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .shelfToolRequested, object: request)
            if !request.accepted { onReject() }
        }
    }

}

final class ShelfWindowReference {
    weak var window: NSWindow?
}

struct ShelfWindowReader: NSViewRepresentable {
    let update: (NSWindow?) -> Void

    final class ReaderView: NSView {
        var callback: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = self.window
            DispatchQueue.main.async {
                self.callback?(window)
            }
        }
    }

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.callback = update
        return view
    }

    func updateNSView(
        _ nsView: ReaderView,
        context: Context
    ) {
        nsView.callback = update
    }
}

// Standard text-action metrics. Icon-only controls and timeline tools keep their
// compact hit targets; normal dialog buttons share these exact metrics.
enum ShelfPopupMetrics {
    static let buttonHeight: CGFloat = 30
    static let buttonRadius: CGFloat = 8
    static let horizontalPadding: CGFloat = 12
}

struct ShelfGlassButton: ButtonStyle {
    var prominent = false
    var tint: Color = .accentColor
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    init(prominent: Bool = false, tint: Color = .accentColor) {
        self.prominent = prominent; self.tint = tint
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .padding(.horizontal, ShelfPopupMetrics.horizontalPadding)
            .padding(.vertical, 4)
            .frame(minHeight: ShelfPopupMetrics.buttonHeight)
            .background {
                RoundedRectangle(cornerRadius: ShelfPopupMetrics.buttonRadius, style: .continuous)
                    .fill(prominent ? tint.opacity(configuration.isPressed ? 0.78 : 1) :
                          Color.primary.opacity(configuration.isPressed ? 0.16 : (contrast == .increased ? 0.15 : 0.08)))
            }
            .overlay {
                RoundedRectangle(cornerRadius: ShelfPopupMetrics.buttonRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.36 : 0.08), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .opacity(enabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: ShelfPopupMetrics.buttonRadius, style: .continuous))
    }
}
