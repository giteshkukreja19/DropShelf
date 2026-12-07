import Foundation

/// Reference-only shelf merge. No disk operations; caller checks activity and clipboard eligibility.
enum ShelfMergePolicy {
    struct Result {
        let shelves: [Shelf]
        let before: [Shelf]
        let after: [Shelf]
        let moved: Int
    }
    static func plan(shelves: [Shelf], sources: Set<UUID>, destination: UUID, key: (ShelfItem) -> String) -> Result? {
        guard let target = shelves.first(where: { $0.id == destination }) else { return nil }
        var next = shelves
        var before = [target]
        var moved = 0
        // Preserve store order, not arbitrary UUID order.
        for source in shelves.map(\.id) where source != destination && sources.contains(source) {
            guard let a = next.firstIndex(where: { $0.id == source }), let b = next.firstIndex(where: { $0.id == destination }) else { continue }
            let original = next[a]
            let accepted = ShelfCorePolicy.uniqueTransfers(candidates: original.items.map { ($0.id, key($0)) }, existing: next[b].items.map { ($0.id, key($0)) })
            guard !accepted.isEmpty else { continue }
            before.append(original)
            next[b].items.append(contentsOf: original.items.filter { accepted.contains($0.id) })
            next[a].items.removeAll { accepted.contains($0.id) }
            moved += accepted.count
            if next[a].items.isEmpty && !next[a].pinned { next.remove(at: a) }
        }
        guard moved > 0 else { return nil }
        let affected = Set(before.map(\.id))
        return Result(shelves: next, before: before, after: next.filter { affected.contains($0.id) }, moved: moved)
    }
}
