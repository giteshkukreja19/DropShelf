import Foundation

/// Optional work follows demand, not application activation (an accessory app
/// is often inactive even while a shelf or an export is in use).
enum ShelfModuleLifecyclePolicy {
    struct PreviewDemand {
        private(set) var openShelves = Set<UUID>()
        mutating func open(_ shelf: UUID) { openShelves.insert(shelf) }
        mutating func close(_ shelf: UUID) { openShelves.remove(shelf) }
        func permits(_ shelf: UUID, tools: Set<UUID>) -> Bool {
            openShelves.contains(shelf) || tools.contains(shelf)
        }
    }
    static func sweepInterval(hasFiles: Bool, visible: Bool, constrained: Bool) -> TimeInterval? {
        guard hasFiles else { return nil }
        return visible ? 10 : (constrained ? 120 : 60)
    }
    static func monitorsEnabled(preference: Bool, enabledRuleCount: Int) -> Bool {
        preference && enabledRuleCount > 0
    }
    static func needsPreviewAfterRelease(hasImage: Bool, isIcon: Bool, pending: Bool) -> Bool {
        pending || !hasImage || !isIcon
    }
    // Running jobs and open tools are not suspended by window inactivity.
    static func retainedShelves(visible: Set<UUID>, tools: Set<UUID>) -> Set<UUID> {
        visible.union(tools)
    }
}
