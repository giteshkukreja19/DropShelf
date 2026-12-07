import AppKit
import SwiftUI

struct CollapsedShelfView: View {
    let namespace: Namespace.ID
    @ObservedObject var manager: ShelfManager
    let shelfID: UUID
    var items: [ShelfItem] = []
    var isDragging: Bool = false
    /// Owned by the parent so the flag survives the expanded↔collapsed
    /// view swap. Lets us show the X on the empty state after the user
    /// has emptied a shelf, while keeping it hidden during an in-flight
    /// shake gesture (shelf starts empty and items haven't landed yet).
    var showCloseWhenEmpty: Bool = false
    var onClose: () -> Void = {}
    var onOpenDocuments: () -> Void = {}
    var onDock: () -> Void = {}
    var onDragStart: () -> Void = {}
    var onDragEnd: () -> Void = {}

    @AppStorage("shelf.intelligentNames") private var intelligentNames = false
    @AppStorage("shelf.activation") private var activation: ShelfActivation = .oneSecond
    @State private var stackHovering = false
    @State private var hoverTask: Task<Void, Never>?

    private func scheduleHover(_ inside: Bool) {
        stackHovering = inside
        hoverTask?.cancel()
        hoverTask = nil
        guard inside, !isDragging, let delay = activation.delay else { return }
        hoverTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, stackHovering, !manager.isDragging, !DragInitiatorView.hasActiveDrag,
                  NSEvent.pressedMouseButtons == 0 else { return }
            onOpenDocuments()
        }
    }

    private var shelf: Shelf? { manager.shelf(id: shelfID) }

    private var pillTitle: String {
        if let n = shelf?.displayShelfName(intelligent: intelligentNames) { return n }
        if items.count == 1 { return items[0].displayName }
        return String(format: L("%lld Files"), items.count)
    }

    var body: some View {
        ZStack {
            ShelfWindowDragHandle(onDoubleTap: {
                if !items.isEmpty { onOpenDocuments() }
            }, onEdge: onDock)
            if items.isEmpty {
                Text(L("Drop files here"))
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(Color.primary.opacity(0.55))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                GrabHandle(onTap: onDock, onEdge: onDock)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .offset(y: -12)

                if showCloseWhenEmpty {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            CircularIconButton(systemName: "xmark", action: onClose)
                            Spacer()
                        }
                        Spacer(minLength: 0)
                    }
                }
            } else {
                StackedDocumentPreview(
                    namespace: namespace,
                    items: items,
                    manager: manager,
                    shelfID: shelfID,
                    onDragStart: onDragStart,
                    onDragEnd: onDragEnd,
                    onOpen: onOpenDocuments
                )
                .onDisappear { hoverTask?.cancel() }
                .onChange(of: activation) { _ in scheduleHover(stackHovering) }
                .onChange(of: isDragging) { dragging in if dragging { scheduleHover(false) } }
                .opacity(isDragging ? 0 : 1)
                .scaleEffect(isDragging ? 0.9 : 1)
                .animation(.easeOut(duration: 0.2), value: isDragging)

                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        CircularIconButton(systemName: "xmark", action: onClose)
                        Spacer()
                        if let accent = shelf?.accent {
                            ShelfAccentBadge(accent: accent, size: 10)
                                .padding(.trailing, 2)
                        }
                        if shelf?.pinned == true {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.primary.opacity(0.75))
                                .padding(.trailing, 2)
                        }
                        ShelfActionMenu(manager: manager, shelfID: shelfID)
                    }

                    Spacer(minLength: 0)

                    DocumentsPill(title: pillTitle, doubleClick: activation == .doubleClick, action: onOpenDocuments)
                        .onHover { scheduleHover($0) }
                        .onDisappear { hoverTask?.cancel() }
                }

                GrabHandle(onTap: onDock, onEdge: onDock)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .offset(y: -12)
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            guard !items.isEmpty, !isDragging, !DragInitiatorView.hasActiveDrag else { return }
            onOpenDocuments()
        })
    }
}

private struct StackedDocumentPreview: View {
    let namespace: Namespace.ID
    let items: [ShelfItem]
    let manager: ShelfManager
    let shelfID: UUID
    var onDragStart: () -> Void = {}
    var onDragEnd: () -> Void = {}

    var onOpen: () -> Void = {}

    private var visibleStack: [ShelfItem] {
        Array(items.suffix(ShelfCompactPreviewGeometry.maximumVisible))
    }

    var body: some View {
        let stack = visibleStack
        ZStack {
            ForEach(Array(stack.enumerated()), id: \.element.id) { idx, item in
                let slot = ShelfCompactPreviewGeometry.slot(index: idx, count: stack.count)
                Group {
                    if stack.count == 1 {
                        cardView(for: item, isFront: true)
                    } else {
                        stackedCard(for: item, isFront: idx == stack.count - 1)
                    }
                }
                .scaleEffect(slot.scale)
                .rotationEffect(.degrees(slot.rotation))
                .offset(x: slot.x, y: slot.y)
                .zIndex(Double(idx))
                .allowsHitTesting(false)
            }
        }
        .frame(width: ShelfCompactPreviewGeometry.stackSize.width,
               height: ShelfCompactPreviewGeometry.stackSize.height)
        .overlay {
            ShelfDragOverlay(
                provider: { items.compactMap { $0.fileURL } },
                onStart: onDragStart, onEnd: onDragEnd,
                menuBuilder: { [manager, shelfID] in
                    ShelfActionMenuBuilder.make(manager: manager, shelfID: shelfID)
                }, onDoubleClick: { onOpen() }, visibleCardSize: {
                    guard stack.count == 1, let item = stack.first else { return CGSize(width: 132, height: 146) }
                    return item.type == .image ? Self.cardSize(for: item) : CGSize(width: 92, height: 118)
                }, allowsShelfCelebration: true
            )
        }
        // A stable snapshot of the newest previews. No geometry morph while
        // Quick Look completes or a batch of files is arriving.
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .accessibilityLabel(Text("\(items.count) files"))
    }

    private func stackedCard(for item: ShelfItem, isFront: Bool) -> some View {
        ShelfStackedCard(item: item, isFront: isFront)
    }

    /// Card footprint that honors the image's true aspect ratio so a landscape
    /// photo isn't cropped into a portrait box (and vice versa). The longer
    /// side is capped at `longSide` to keep the stack visually balanced.
    /// Prefers `item.pixelSize` (set synchronously from file metadata) over
    /// the thumbnail's pixel dimensions — otherwise the card resizes when QL
    /// replaces the placeholder icon, which reads as a jitter on drop.
    private static func cardSize(for item: ShelfItem) -> CGSize {
        let portraitFallback = CGSize(width: 92, height: 118)
        let longSide: CGFloat = 122
        let aspect: CGFloat? = {
            if let s = item.pixelSize, s.width > 0, s.height > 0 {
                return s.width / s.height
            }
            return nil // Thumbnail arrival must not change the card footprint.
        }()
        guard let aspect, aspect.isFinite, aspect > 0
        else { return portraitFallback }
        if aspect >= 1 {
            return CGSize(width: longSide, height: longSide / aspect)
        } else {
            return CGSize(width: longSide * aspect, height: longSide)
        }
    }

    @ViewBuilder
    private func cardView(for item: ShelfItem, isFront: Bool) -> some View {
        if item.type == .image {
            let size = Self.cardSize(for: item)
            Group {
                if item.thumbnailIsIcon || item.thumbnail == nil {
                    // QL preview pending — show a quiet skeleton sized at
                    // the photo's real aspect, not the JPEG-icon's aspect.
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                        )
                } else if let thumb = item.thumbnail {
                    Image(nsImage: thumb)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5)
                        )
                        .transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height)
            .shadow(color: .black.opacity(isFront ? 0.28 : 0.18),
                    radius: items.count > 1 ? 4 : (isFront ? 14 : 8),
                    x: 0, y: isFront ? 6 : 3)
        } else if item.thumbnailIsIcon, let thumb = item.thumbnail {
            Image(nsImage: thumb)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 92, height: 118)
                .shadow(color: .black.opacity(isFront ? 0.28 : 0.18),
                        radius: items.count > 1 ? 4 : (isFront ? 14 : 8),
                        x: 0, y: isFront ? 6 : 3)
        } else {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.97))
                .overlay(
                    ThumbnailView(item: item)
                        .padding(6)
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5)
                )
                .frame(width: 92, height: 118)
                .shadow(color: .black.opacity(isFront ? 0.20 : 0.14),
                        radius: items.count > 1 ? 4 : (isFront ? 18 : 12),
                        x: 0, y: isFront ? 10 : 6)
                .shadow(color: .black.opacity(0.06), radius: 2, x: 0, y: 1)
        }
    }

}

/// Stable outer slot preserves the existing overlapping geometry. The inner
/// image surface uses the true photo aspect ratio and never paints white.
struct ShelfStackedCard: View {
    let item: ShelfItem
    let isFront: Bool

    var body: some View {
        Group {
            if item.type == .image {
                let size = ShelfCompactPreviewGeometry.imageSize(pixelSize: item.pixelSize)
                Group {
                    if let thumb = item.thumbnail, !item.thumbnailIsIcon {
                        Image(nsImage: thumb)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.98))
                    .overlay { ThumbnailView(item: item).padding(6) }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
                    }
            }
        }
        .frame(width: ShelfCompactPreviewGeometry.cardSize.width,
               height: ShelfCompactPreviewGeometry.cardSize.height)
        .shadow(color: .black.opacity(isFront ? 0.18 : 0.10),
                radius: isFront ? 5 : 2, x: 0, y: 2)
    }
}

private struct ThumbnailView: View {
    let item: ShelfItem

    var body: some View {
        Group {
            if let thumb = item.thumbnail {
                Image(nsImage: thumb)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else if item.type == .text, let text = item.textContent {
                Text(text)
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.75))
                    .multilineTextAlignment(.leading)
                    .lineSpacing(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .mask(
                        LinearGradient(
                            colors: [.black, .black, .black.opacity(0)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
            } else {
                Image(systemName: "doc")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(Color.black.opacity(0.35))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EmptyStackPreview: View {
    let namespace: Namespace.ID

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "tray")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(Color.primary.opacity(0.38))
            Text(L("Drop or shake here"))
                .font(.system(size: 11))
                .foregroundStyle(Color.primary.opacity(0.45))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 8)
        .frame(width: 92, height: 118)
    }
}

struct CircularIconButton: View {
    let systemName: String
    let action: () -> Void
    /// Diameter of the circular button. Defaults to the standard 30pt; pass
    /// a smaller value for inline header affordances that shouldn't compete
    /// visually with primary back/close buttons.
    var size: CGFloat = 30
    /// Icon point size inside the circle. Scales with `size` if not set
    /// explicitly; the default keeps backward compatibility with all
    /// existing 30pt callers.
    var iconSize: CGFloat = 11

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(hovering ? 0.20 : 0.10))
                    .overlay(
                        Circle().strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5)
                    )
                Image(systemName: systemName)
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.92))
            }
            .frame(width: size, height: size)
            .scaleEffect(hovering ? 1.08 : 1.0)
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.28, dampingFraction: 0.7), value: hovering)
        .onHover { hovering = $0 }
    }
}

private struct DocumentsPill: View {
    let title: String
    var doubleClick = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("›")
                    .font(.system(size: 12, weight: .semibold))
                    .offset(y: -1)
            }
            .foregroundStyle(Color.primary.opacity(0.95))
            .frame(height: 26)
            .padding(.horizontal, 10)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.18 : 0.10))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5)
            )
            .scaleEffect(hovering ? 1.03 : 1.0)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: doubleClick ? 2 : 1, perform: action)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
        .animation(.spring(response: 0.28, dampingFraction: 0.7), value: hovering)
        .onHover { hovering = $0 }
    }
}

struct GrabHandle: View {
    var onTap: (() -> Void)? = nil
    var onEdge: (() -> Void)? = nil
    @AppStorage("shelf.handleGlow") private var glow = true
    @State private var hovering = false

    var body: some View {
        Capsule(style: .continuous)
            .fill(Color.primary.opacity(hovering && glow ? 0.75 : 0.28))
            .frame(width: 40, height: 4)
            .shadow(color: Color.primary.opacity(hovering && glow ? 0.55 : 0),
                    radius: hovering && glow ? 6 : 0)
            .padding(.vertical, 10)
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
            .overlay {
                ShelfWindowDragHandle(onTap: onTap, onEdge: onEdge, onHover: { hovering = $0 })
            }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

struct ShelfWindowDragHandle: NSViewRepresentable {
    var onDoubleTap: (() -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var onEdge: (() -> Void)? = nil
    var onHover: ((Bool) -> Void)? = nil
    var onMoved: (() -> Void)? = nil

    func makeNSView(context: Context) -> ShelfWindowDragView {
        let view = ShelfWindowDragView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ShelfWindowDragView, context: Context) {
        view.onTap = onTap
        view.onDoubleTap = onDoubleTap
        view.onEdge = onEdge
        view.onHover = onHover
        view.onMoved = onMoved
    }
}

final class ShelfWindowDragView: NSView {
    var onDoubleTap: (() -> Void)?
    var onTap: (() -> Void)?
    var onEdge: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    var onMoved: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var startMouse: NSPoint?
    private var startOrigin: NSPoint?
    private var moved = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let parent = superview else { return nil }
        return bounds.contains(convert(point, from: parent)) ? self : nil
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func mouseDown(with event: NSEvent) {
        startMouse = NSEvent.mouseLocation
        startOrigin = window?.frame.origin
        moved = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let startMouse, let startOrigin, let window else { return }
        let point = NSEvent.mouseLocation
        let dx = point.x - startMouse.x, dy = point.y - startMouse.y
        guard moved || hypot(dx, dy) > 3 else { return }
        moved = true
        let next = NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy)
        if window.frame.origin != next { window.setFrameOrigin(next) }
    }
    override func mouseUp(with event: NSEvent) {
        guard startMouse != nil else { return }
        let didMove = moved
        startMouse = nil; startOrigin = nil; moved = false
        guard didMove else {
            if event.clickCount == 2, let onDoubleTap {
                onDoubleTap()
            } else {
                onTap?()
            }
            return
        }
        if let window { (NSApp.delegate as? AppDelegate)?.didManuallyMoveShelf(window) }
        if event.modifierFlags.contains(.option), let window,
           (NSApp.delegate as? AppDelegate)?.mergeDraggedShelf(window: window, point: NSEvent.mouseLocation) == true { return }
        if let onMoved { onMoved(); return }
        let enabled = UserDefaults.standard.object(forKey: "shelf.edgeDock") as? Bool ?? true
        let point = NSEvent.mouseLocation
        if enabled, let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? window?.screen,
           point.x >= screen.visibleFrame.maxX - 28 {
            onEdge?()
        }
    }
}
