import Foundation

/// Pure policies shared by the native UI and tests.
enum ShelfCorePolicy {
    /// Read each timestamp once; keep the compiler's type inference simple.
    static func recordingOrder(_ urls: [URL]) -> [URL] {
        var dated: [(url: URL, date: Date)] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.creationDateKey])
            let date: Date = values?.creationDate ?? Date.distantPast
            dated.append((url: url, date: date))
        }
        dated.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            let order = lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.url.path < rhs.url.path
        }
        return dated.map { $0.url }
    }

    struct BatchProgress: Sendable {
        private let prefix: [Double]
        init(sizes: [Int64?]) {
            var sums: [Double] = [0]
            for size in sizes { sums.append(sums.last! + Double(max(1, size ?? 1))) }
            prefix = sums
        }
        func fraction(index: Int, within: Double) -> Double {
            guard prefix.count > 1, prefix.last! > 0 else { return 0 }
            if index < 0 { return 0 }
            if index >= prefix.count - 1 { return 1 }
            let f = within.isFinite ? min(1, max(0, within)) : 0
            return (prefix[index] + f * (prefix[index+1] - prefix[index])) / prefix.last!
        }
        static func measure(_ urls: [URL]) async -> [Int64?] {
            let worker = Task.detached(priority: .utility) { sizes(of: urls) }
            return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        }
        static func sizes(of urls: [URL]) -> [Int64?] {
            urls.map { url in
                let fresh = URL(fileURLWithPath: url.path)
                guard !Task.isCancelled, let values = try? fresh.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, let bytes = values.fileSize else { return nil }
                return Int64(bytes)
            }
        }
    }

    static func safeCloudFolderComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
        !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
        !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    static func cloudPath(_ child: URL, isInside root: URL) -> Bool {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = child.resolvingSymlinksInPath().standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }

    static func cloudDestination(resolved: URL?, saved: URL?, root: URL,
                                 isDirectory: (URL) -> Bool) -> URL? {
        guard let candidate = resolved ?? saved, candidate.isFileURL,
              cloudPath(candidate, isInside: root), isDirectory(candidate) else { return nil }
        return candidate
    }

    static func downloadPollInterval(hasPartialFiles: Bool) -> TimeInterval {
        hasPartialFiles ? 2 : 10
    }

    static func sparkPollInterval(visible: Bool, near: Bool, barVisible: Bool) -> TimeInterval {
        if !visible { return 0.5 }
        return near || barVisible ? 0.08 : 0.20
    }

    static func missingSweepInterval(shelfVisible: Bool) -> TimeInterval {
        shelfVisible ? 10 : 60
    }

    // Bound optional I/O work to preserve interactive responsiveness.
    static func backgroundConcurrency(activeCores: Int, constrained: Bool) -> Int {
        constrained ? 1 : max(1, min(3, activeCores / 4))
    }
    static func backgroundInterval(normal: TimeInterval, constrained: Bool) -> TimeInterval {
        constrained ? normal * 2 : normal
    }
    // Optional previews and background polling may adapt; explicit export/capture
    // settings and data protection never depend on this resource policy.
    static func previewConcurrency(activeCores: Int, constrained: Bool) -> Int {
        constrained ? 1 : max(1, min(2, activeCores / 4))
    }
    static func previewCacheMiB(physicalBytes: UInt64, constrained: Bool, timeline: Bool) -> Int {
        let gib = Int(physicalBytes / (1024 * 1024 * 1024))
        let normal = timeline ? min(40, max(12, gib * 3)) : min(32, max(12, gib * 2))
        return constrained ? max(8, normal / 2) : normal
    }
    static func downloadRefreshInterval(hasPartialFiles: Bool, constrained: Bool) -> TimeInterval {
        // Active downloads retain responsive updates; idle optional scans back off.
        hasPartialFiles ? 2 : (constrained ? 20 : 10)
    }
    #if os(macOS)
    static var previewConcurrency: Int {
        previewConcurrency(activeCores: ProcessInfo.processInfo.activeProcessorCount, constrained: energyConstrained)
    }
    static var energyConstrained: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
    }
    static var filePromiseConcurrency: Int {
        backgroundConcurrency(activeCores: ProcessInfo.processInfo.activeProcessorCount,
                              constrained: energyConstrained)
    }
    #endif

    // Keep transport and trim timeline visible instead of letting preview consume the viewport.
    static func videoPreviewHeight(available: Double) -> Double {
        guard available.isFinite else { return 64 }
        return max(64, min(235, available - 285))
    }
    static func canPreviewVideo(duration: Double, playable: Bool, videoTrackCount: Int) -> Bool {
        playable && duration.isFinite && duration > 0.1 && videoTrackCount > 0
    }
    static func validRange(start: Double, end: Double, duration: Double) -> Bool {
        start.isFinite && end.isFinite && duration.isFinite && start >= 0 && end > start && duration > 0 && end <= duration + 0.001
    }
    struct VideoInterval: Equatable { let start: Double; let end: Double }
    static func rangesOverlap(_ a: Double,_ b: Double,_ c: Double,_ d: Double) -> Bool {
        max(a,c) < min(b,d)
    }
    static func subtractRange(start: Double,end: Double,cutStart: Double,cutEnd: Double) -> [VideoInterval] {
        guard start.isFinite,end.isFinite,end>start else {return []}
        guard cutStart.isFinite,cutEnd.isFinite,cutEnd>cutStart,rangesOverlap(start,end,cutStart,cutEnd) else {return [.init(start:start,end:end)]}
        var result: [VideoInterval] = []
        if cutStart-start > 0.001 { result.append(.init(start:start,end:min(end,cutStart))) }
        if end-cutEnd > 0.001 { result.append(.init(start:max(start,cutEnd),end:end)) }
        return result
    }
    // Intersect detected speech with the existing edit in its export order.
    // A silence pass must not resurrect a manually removed segment.
    static func intersectRanges(_ kept: [VideoInterval], with speech: [VideoInterval]) -> [VideoInterval] {
        kept.flatMap { part in
            speech.sorted { $0.start < $1.start }.compactMap { candidate in
                let a = max(part.start, candidate.start), b = min(part.end, candidate.end)
                return a.isFinite && b.isFinite && b-a > 0.001 ? VideoInterval(start:a,end:b) : nil
            }
        }
    }
    static func timelineTime(x: Double, width: Double, duration: Double) -> Double {
        guard x.isFinite, width.isFinite, width > 0, duration.isFinite, duration > 0 else { return 0 }
        return min(1,max(0,x/width))*duration
    }
    static func trimBounds(start: Double, end: Double, duration: Double, adjustingStart: Bool) -> (start: Double,end: Double) {
        guard duration.isFinite, duration > 0 else { return (0,0) }
        let gap = min(0.1,duration)
        let a = min(max(0,start.isFinite ? start : 0),duration-gap)
        let b = min(max(gap,end.isFinite ? end : duration),duration)
        if adjustingStart { return (min(a,max(0,b-gap)),b) }
        return (a,max(b,min(duration,a+gap)))
    }
    static func matches(query: String, name: String, text: String?) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || name.localizedCaseInsensitiveContains(q) || text?.localizedCaseInsensitiveContains(q) == true
    }
    static func uniqueTransfers(candidates: [(UUID, String)], existing: [(UUID, String)]) -> Set<UUID> {
        var ids = Set(existing.map { $0.0 }); var keys = Set(existing.map { $0.1 }); var accepted = Set<UUID>()
        for (id, key) in candidates where !ids.contains(id) && !keys.contains(key) {
            ids.insert(id); keys.insert(key); accepted.insert(id)
        }
        return accepted
    }
}
