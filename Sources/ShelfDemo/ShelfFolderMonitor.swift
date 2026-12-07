import Foundation
import UniformTypeIdentifiers

// The monitor deliberately ignores existing files and incomplete downloads.
// A new file must have unchanged size and modification date on two scans.
@MainActor
final class ShelfFolderMonitor {
    private struct Stamp: Equatable, Sendable { let bytes: Int; let date: Date }
    private struct State: Sendable {
        let rule: ShelfFolderRule
        var known: [URL: Stamp]
        var pending: [URL: Stamp] = [:]
        var queued: [URL: Date] = [:]
        var lastDetection = Date.distantPast
    }
    private struct ScanResult: Sendable {
        let rule: ShelfFolderRule
        let state: State?
        let batch: [URL]
    }
    private var states: [UUID: State] = [:]
    private var task: Task<Void, Never>?
    // A cancelled scan or an organization operation must finish before a restart
    // can begin another one. In particular, never overlap destructive moves.
    private var drainingTask: Task<Void, Never>?

    func start(deliver: @escaping @MainActor (ShelfFolderRule, [URL]) async -> Void) {
        stop()
        let previous = drainingTask
        drainingTask = nil
        task = Task { [weak self] in
            await previous?.value
            while !Task.isCancelled && ShelfAutomationPreferences.monitoringEnabled {
                guard let self else { return }
                let rules = ShelfAutomationPreferences.rules().filter(\.enabled)
                let ids = Set(rules.map(\.id))
                self.states = self.states.filter { ids.contains($0.key) }
                if !rules.isEmpty {
                    let snapshot = self.states
                    let worker = Task.detached(priority: .utility) {
                        rules.compactMap { rule -> ScanResult? in
                            guard !Task.isCancelled else { return nil }
                            return autoreleasepool { Self.reconcile(rule, previous: snapshot[rule.id]) }
                        }
                    }
                    let scanned = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
                    guard !Task.isCancelled, ShelfAutomationPreferences.monitoringEnabled else { return }
                    for result in scanned {
                        let rule = result.rule
                        guard ShelfAutomationPreferences.rules().contains(rule) else { self.states.removeValue(forKey: rule.id); continue }
                        guard let state = result.state else { Self.setStatus("Cannot read folder", rule: rule); continue }
                        self.states[rule.id] = state
                        Self.setStatus("Monitoring", rule: rule)
                        let batch = result.batch
                        guard !batch.isEmpty else { continue }
                        var delivered = batch
                        if let organization = rule.organization, organization.action != "Collect only" {
                            let monitored = ShelfAutomationPreferences.rules()
                            let organized = await Task.detached(priority: .utility) { ShelfOrganization.organize(batch, rule: organization, monitors: monitored) }.value
                            ShelfOrganization.record(organized.events)
                            delivered = organized.urls
                            if let failure = organized.events.first(where: { $0.output == nil }) { Self.setStatus(failure.message, rule: rule) }
                        }
                        guard !Task.isCancelled, ShelfAutomationPreferences.monitoringEnabled else { return }
                        guard ShelfAutomationPreferences.rules().contains(rule) else { continue }
                        if rule.newShelf {
                            for url in delivered {
                                guard !Task.isCancelled, ShelfAutomationPreferences.monitoringEnabled else { return }
                                await deliver(rule, [url])
                                await Task.yield()
                            }
                        } else if !delivered.isEmpty { await deliver(rule, delivered) }
                    }
                }
                let lowPower = ShelfCorePolicy.energyConstrained
                let pending = self.states.values.contains { !$0.pending.isEmpty || !$0.queued.isEmpty }
                let interval: UInt64 = rules.isEmpty ? 10_000_000_000 : (pending ? (lowPower ? 2_000_000_000 : 1_000_000_000) : (lowPower ? 5_000_000_000 : 3_000_000_000))
                do { try await Task.sleep(for: .nanoseconds(Int64(interval)), tolerance: .milliseconds(200)) } catch { return }
            }
        }
    }
    func stop() {
        if let task { task.cancel(); drainingTask = task }
        task = nil; states.removeAll()
    }
    private static func setStatus(_ status: String, rule: ShelfFolderRule) {
        let key = "shelf.monitor.status." + rule.id.uuidString
        if UserDefaults.standard.string(forKey: key) != status { UserDefaults.standard.set(status, forKey: key) }
    }
    nonisolated private static func reconcile(_ rule: ShelfFolderRule, previous: State?) -> ScanResult {
        guard let files = scan(rule), !Task.isCancelled else { return ScanResult(rule: rule, state: nil, batch: []) }
        guard var state = previous, state.rule == rule else { return ScanResult(rule: rule, state: State(rule: rule, known: files), batch: []) }
        state.known = state.known.filter { files[$0.key] != nil }
        state.pending = state.pending.filter { files[$0.key] != nil }
        var ready: [URL] = []
        for (url, stamp) in files where state.known[url] == nil {
            if Task.isCancelled { return ScanResult(rule: rule, state: nil, batch: []) }
            if state.pending[url] == stamp {
                state.known[url] = stamp; state.pending.removeValue(forKey: url)
                if matches(url, filter: rule.filter) && (rule.nameContains.isEmpty || url.lastPathComponent.localizedCaseInsensitiveContains(rule.nameContains)) { ready.append(url) }
            } else { state.pending[url] = stamp }
        }
        if !ready.isEmpty { state.lastDetection = Date(); for url in ready { state.queued[url] = Date() } }
        state.queued = state.queued.filter { files[$0.key] != nil }
        var batch: [URL] = []
        if !rule.delayProcessing || Date().timeIntervalSince(state.lastDetection) >= 3 {
            batch = state.queued.keys.sorted { $0.path < $1.path }
            state.queued.removeAll()
        }
        return ScanResult(rule: rule, state: state, batch: batch)
    }
    nonisolated private static func scan(_ rule: ShelfFolderRule) -> [URL: Stamp]? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        let root = URL(fileURLWithPath: rule.path, isDirectory: true)
        let fm = FileManager.default
        var entries: [URL] = []
        if rule.recursive {
            var failed = false
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in failed = true; return false }) else { return nil }
            entries = []
            for case let url as URL in walker { if Task.isCancelled { return nil }; entries.append(url); if entries.count > 10000 { return nil } }
            if failed { return nil }
        } else {
            guard let direct = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return nil }
            entries = direct
        }
        guard entries.count <= 10000 else { return nil }
        var result: [URL: Stamp] = [:]
        for url in entries {
            if Task.isCancelled { return nil }
            guard !["download", "crdownload", "part", "tmp"].contains(url.pathExtension.lowercased()), let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize, size >= 0, let date = v.contentModificationDate else { continue }
            result[url] = Stamp(bytes: size, date: date)
        }
        return result
    }
    nonisolated private static func matches(_ url: URL, filter: String) -> Bool {
        let type = UTType(filenameExtension: url.pathExtension)
        switch filter {
        case "Images": return type?.conforms(to: .image) == true
        case "PDFs": return type?.conforms(to: .pdf) == true
        case "Documents": return type?.conforms(to: .text) == true || ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "pdf", "rtf", "pages", "numbers", "key"].contains(url.pathExtension.lowercased())
        default: return true
        }
    }
}
