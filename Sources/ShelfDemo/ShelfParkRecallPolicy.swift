import Foundation

/// Pure geometry and ordering policy for a single temporary shelf recall.
enum ShelfParkRecallPolicy {
    struct Session: Equatable {
        let id: UUID
        let home: CGRect
        let recalled: CGRect
    }
    static func candidate(order: [UUID], eligible: Set<UUID>) -> UUID? {
        order.reversed().first { eligible.contains($0) }
    }
    static func moveDuration(distance: CGFloat) -> TimeInterval {
        // Original DropShelf native glide: distance adaptive, no independent frame timer.
        min(0.55, max(0.26, Double(distance) / 1800 + 0.16))
    }
    static func canReturn(moving: Bool, mouseDown: Bool, dropTarget: Bool) -> Bool {
        !moving && !mouseDown && !dropTarget
    }
    static func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 &&
        abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }
    static func unchanged(_ session: Session, current: CGRect) -> Bool {
        framesMatch(current, session.recalled)
    }
    static func returnOrigin(_ session: Session, screens: [CGRect]) -> CGPoint {
        if screens.contains(where: { $0.contains(session.home) }) { return session.home.origin }
        // Display removed or changed: retain the window on a visible screen.
        guard let screen = screens.first(where: { $0.intersects(session.home) }) ?? screens.first(where: { $0.intersects(session.recalled) }) ?? screens.first else { return session.recalled.origin }
        let size = session.recalled.size
        return CGPoint(x: max(screen.minX, min(session.home.minX, screen.maxX - size.width)),
                       y: max(screen.minY, min(session.home.minY, screen.maxY - size.height)))
    }
}
