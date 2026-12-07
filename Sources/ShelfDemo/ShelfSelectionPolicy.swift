import Foundation

/// Shared by the expanded shelf and folder browser. Plain clicks toggle,
/// just like the existing multi-selection workflow; Shift adds a range.
enum ShelfSelectionPolicy {
    static func click<ID: Hashable>(_ id: ID, ordered: [ID], selected: Set<ID>, anchor: ID?, extending: Bool) -> (Set<ID>, ID?) {
        let visible = Set(ordered)
        var next = selected.intersection(visible)
        guard visible.contains(id) else { return (next, nil) }
        if extending, let anchor, let start = ordered.firstIndex(of: anchor), let end = ordered.firstIndex(of: id) {
            next.formUnion(ordered[min(start, end)...max(start, end)])
            return (next, anchor)
        }
        if next.contains(id) { next.remove(id) } else { next.insert(id) }
        return (next, id)
    }
    static func targets<ID: Hashable>(ordered: [ID], selected: Set<ID>) -> [ID] {
        let visibleSelection = Set(ordered).intersection(selected)
        return visibleSelection.isEmpty ? ordered : ordered.filter { visibleSelection.contains($0) }
    }
}
