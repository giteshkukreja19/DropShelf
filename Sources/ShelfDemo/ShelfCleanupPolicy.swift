import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Conservative candidate discovery. No Spotlight-wide, substring or recursive
/// name search. App groups, shared vendor folders and system directories are
/// deliberately not inferred from an app's name.
enum ShelfCleanupPolicy {
    struct Identity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let kind: String
    }
    struct Candidate: Identifiable, Sendable {
        var id: String { url.path }
        let url: URL
        let identity: Identity
        let reason: String
        let bytes: Int64?
        let allocated: Int64?
        let sizeComplete: Bool
        let application: Bool
        let reviewOnly: Bool
    }
    // App bundles are directories, so their eligibility must not use the
    // regular-file filter used by PDF, image and cloud operations.
    static func isApplicationSelection(_ urls: [URL], itemCount: Int) -> Bool {
        itemCount == 1 && urls.count == 1 && urls[0].isFileURL && urls[0].pathExtension.lowercased() == "app"
    }
    // Launch Services can omit a newly copied app or list an older mounted copy.
    // In either case allow only the explicitly selected, installed bundle.
    enum AppScope: Equatable { case rejected, bundleOnly, relatedFiles }
    static func appScope(app: URL, registered: Set<String>, home: URL) -> AppScope {
        let p = path(app)
        guard app.isFileURL, app.pathExtension.lowercased() == "app",
              !contains("/volumes", p.lowercased()),
              !app.deletingLastPathComponent().pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") }) else { return .rejected }
        if registered == Set([p]) { return .relatedFiles }
        let parent = path(app.deletingLastPathComponent())
        let roots = ["/Applications", path(home.appendingPathComponent("Applications"))]
        return roots.contains(parent) ? .bundleOnly : .rejected
    }
    static func selectableIDs(_ candidates: [Candidate]) -> Set<String> {
        Set(candidates.filter { !$0.reviewOnly }.map(\.id))
    }
    static func allSelected(_ selected: Set<String>, eligible: Set<String>) -> Bool {
        !eligible.isEmpty && eligible.isSubset(of: selected)
    }
    static func toggleAll(_ selected: Set<String>, eligible: Set<String>) -> Set<String> {
        allSelected(selected, eligible: eligible) ? [] : eligible
    }
    static func path(_ url: URL) -> String { url.standardizedFileURL.path }
    static func contains(_ parent: String, _ child: String) -> Bool {
        parent == child || child.hasPrefix(parent == "/" ? "/" : parent + "/")
    }
    static func component(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains(":") && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
    static func bundleID(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && value.utf8.count <= 255 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 } }
    }
    static func identity(_ url: URL) -> Identity? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path(url)),
              let device = (a[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (a[.systemFileNumber] as? NSNumber)?.uint64Value,
              let type = a[.type] as? FileAttributeType,
              type == .typeRegular || type == .typeDirectory else { return nil }
        return Identity(device: device, inode: inode, kind: type.rawValue)
    }
    static func safe(_ url: URL, protected: [URL]) -> Bool {
        let p = path(url)
        guard url.isFileURL, p != "/", path(url.resolvingSymlinksInPath()) == p,
              identity(url) != nil else { return false }
        // Reject parent paths as well as anything inside protected trees.
        guard (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) != true else { return false }
        return !protected.contains { value in
            let root = path(value.resolvingSymlinksInPath())
            return contains(root.lowercased(), p.lowercased()) || contains(p.lowercased(), root.lowercased())
        }
    }
    static func overlaps(_ paths: [String]) -> Bool {
        let sorted = Array(Set(paths.map { $0.lowercased() })).sorted()
        return sorted.indices.contains { i in sorted[(i+1)...].contains { contains(sorted[i], $0) } }
    }
    // Exact child names only. No enumeration of personal files, app group
    // containers, Keychain, LaunchAgents, or system-wide Library.
    static func relatedPaths(library: URL, id: String, names: [String]) -> [(URL, String)] {
        guard bundleID(id) else { return [] }
        let exact: [(String, String)] = [
            ("Application Support", id), ("Caches", id), ("Preferences", id + ".plist"),
            ("Saved Application State", id + ".savedState"), ("HTTPStorages", id),
            ("HTTPStorages", id + ".binarycookies"), ("Cookies", id + ".binarycookies"),
            ("Logs", id), ("WebKit", id), ("Containers", id),
            ("LaunchAgents", id + ".plist"), ("Application Scripts", id), ("Preferences/ByHost", id + ".plist")
        ]
        var output = exact.map { (library.appendingPathComponent($0.0).appendingPathComponent($0.1), ($0.0 == "LaunchAgents" ? "Launch agent — protected" : "Bundle identifier match")) }
        let excluded = Set(["application support", "caches", "logs", "preferences", "containers", "shared", "common", "apple", "system", "microsoft", "google", "adobe", "library"])
        for name in Set(names).sorted() where component(name) && name.count >= 3 && !excluded.contains(name.lowercased()) && name.caseInsensitiveCompare(id) != .orderedSame {
            for folder in ["Application Support", "Caches", "Logs"] {
                output.append((library.appendingPathComponent(folder).appendingPathComponent(name), "Name match — verify ownership"))
            }
        }
        return output
    }
    // Optional family matches: direct children only, with a dot boundary.
    // A different app from the same vendor may share this prefix; never preselect.
    static func familyPaths(library: URL, id: String, names: [String], limit: Int = 8_000) -> [(URL, String)] {
        guard bundleID(id), limit > 0 else { return [] }
        let fm = FileManager.default
        var remaining = limit, result: [(URL, String)] = []
        let safeNames = names.filter { component($0) && $0.count >= 3 }
        for folder in ["Application Support", "Caches", "Preferences", "HTTPStorages", "Saved Application State", "Logs", "Application Support/CrashReporter", "LaunchAgents", "Preferences/ByHost", "Containers", "Application Scripts", "Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments"] {
            if Task.isCancelled || remaining <= 0 { break }
            let root = library.appendingPathComponent(folder)
            guard path(root.resolvingSymlinksInPath()) == path(root),
                  let entries = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants], errorHandler: { _, _ in false }) else { continue }
            for case let url as URL in entries {
                if Task.isCancelled || remaining <= 0 { break }
                remaining -= 1
                let name = url.lastPathComponent
                if name.lowercased().hasPrefix(id.lowercased() + "."), !separateVariant(name, id: id) {
                    result.append((url, "Related identifier — verify ownership"))
                } else if folder.hasSuffix("CrashReporter"), safeNames.contains(where: { base in
                    guard name.lowercased().hasPrefix(base.lowercased() + "_"), name.lowercased().hasSuffix(".plist") else { return false }
                    let suffix = String(name.dropFirst(base.count + 1).dropLast(6))
                    return UUID(uuidString: suffix) != nil
                }) {
                    result.append((url, "Crash report — verify ownership"))
                }
                if result.count >= 100 { return result }
            }
        }
        return result
    }
    // Product variants can have their own profiles and must not be included
    // simply because their identifier starts with the stable app identifier.
    static func separateVariant(_ name: String, id: String) -> Bool {
        let suffix = String(name.lowercased().dropFirst(id.count))
        return [".beta", ".dev", ".canary", ".for.testing", ".nightly"].contains {
            suffix == $0 || suffix.hasPrefix($0 + ".") || suffix.hasPrefix($0 + "-")
        }
    }
    // Only a two-level exact vendor/product match, never the vendor directory.
    // Handles e.g. Google/Chrome without selecting Google or another product.
    static func nestedPaths(library: URL, id: String, names: [String], limit: Int = 4000) -> [(URL, String)] {
        let parts = id.split(separator: ".").map(String.init)
        guard bundleID(id), parts.count >= 3, limit > 0 else { return [] }
        let vendor = parts[1].lowercased()
        let products = Set(([parts[2]] + names).filter { component($0) && $0.count >= 3 }.map { $0.lowercased() })
        var remaining = limit, result: [(URL, String)] = []
        let fm = FileManager.default
        for folder in ["Application Support", "Caches", "Logs", "HTTPStorages", "WebKit"] {
            let root = library.appendingPathComponent(folder)
            guard path(root.resolvingSymlinksInPath()) == path(root), let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { continue }
            for parent in entries {
                guard remaining > 0, !Task.isCancelled else { return result }; remaining -= 1
                guard parent.lastPathComponent.lowercased() == vendor, identity(parent)?.kind == FileAttributeType.typeDirectory.rawValue, path(parent.resolvingSymlinksInPath()) == path(parent), let children = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: []) else { continue }
                for child in children {
                    guard remaining > 0, !Task.isCancelled else { return result }; remaining -= 1
                    if products.contains(child.lastPathComponent.lowercased()) { result.append((child, "Vendor/product match — verify ownership")) }
                }
            }
        }
        return result
    }
    // Crash reports: exact display name or Helper process plus timestamp;
    // no generic substring matching. System reports are review-only in UI.
    static func diagnosticPaths(library: URL, names: [String], limit: Int = 8000) -> [(URL, String)] {
        let root = library.appendingPathComponent("Logs/DiagnosticReports")
        guard limit > 0, path(root.resolvingSymlinksInPath()) == path(root), let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) else { return [] }
        let names = names.filter { component($0) && $0.count >= 3 }.map { $0.lowercased() }
        return entries.prefix(limit).compactMap { url in
            guard !Task.isCancelled, ["ips", "crash", "hang", "spin"].contains(url.pathExtension.lowercased()) else { return nil }
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            let matches = names.contains { base in
                guard name.hasPrefix(base) else { return false }
                let tail = String(name.dropFirst(base.count))
                return tail.range(of: #"^(?: helper(?: \([^)]{1,80}\))?)?[_-][0-9]{4}-[0-9]{2}-[0-9]{2}(?:[-_][0-9]{6}|[-_][0-9]{2}[-_][0-9]{2}[-_][0-9]{2})(?:$|[_-])"#, options: .regularExpression) != nil
            }
            return matches ? (url, "Diagnostic report — verify ownership") : nil
        }
    }
    // Known shared services: display only, not selectable. An updater can be
    // used by other installed products; never infer exclusive ownership.
    static func sharedPaths(homeLibrary: URL, systemLibrary: URL, id: String) -> [(URL, String)] {
        guard id.lowercased() == "com.google.chrome" else { return [] }
        return [(homeLibrary.appendingPathComponent("Caches/com.google.GoogleUpdater"), "Shared Google updater — manual review"),
                (homeLibrary.appendingPathComponent("LaunchAgents/com.google.GoogleUpdater.wake.plist"), "Shared Google updater — manual review"),
                (systemLibrary.appendingPathComponent("LaunchDaemons/com.google.GoogleUpdater.wake.system.plist"), "Shared Google updater — manual review")]
    }
    // Discover declared embedded IDs from bounded app-owned directories only.
    static func embeddedBundles(app: URL, id: String, limit: Int = 12_000) -> [String: URL] {
        guard bundleID(id), limit > 0 else { return [:] }
        let fm = FileManager.default
        var found: [String: URL] = [:], remaining = limit
        for relative in ["Contents/PlugIns", "Contents/Extensions", "Contents/XPCServices", "Contents/Library/LoginItems", "Contents/Frameworks"] {
            let root = app.appendingPathComponent(relative)
            guard path(root.resolvingSymlinksInPath()) == path(root), let entries = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [], errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in entries {
                guard remaining > 0, !Task.isCancelled, found.count < 128 else { return found }; remaining -= 1
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), values.isSymbolicLink != true else { entries.skipDescendants(); continue }
                guard values.isDirectory == true, ["appex", "xpc", "app"].contains(url.pathExtension.lowercased()) else { continue }
                // Read only the embedded bundle's own metadata, never execute it.
                let plist = url.appendingPathComponent("Contents/Info.plist")
                guard path(plist.resolvingSymlinksInPath()) == path(plist),
                      let attrs = try? fm.attributesOfItem(atPath: plist.path),
                      let length = attrs[.size] as? NSNumber, length.intValue <= 1_000_000,
                      let data = try? Data(contentsOf: plist),
                      let metadata = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
                      let child = metadata["CFBundleIdentifier"] as? String, bundleID(child), child.caseInsensitiveCompare(id) != .orderedSame else { continue }
                found[child] = url
            }
        }
        return found
    }
    static func groupPaths(library: URL, groups: [String]) -> [(URL, String)] {
        Array(Set(groups.filter { bundleID($0) })).sorted().prefix(128).flatMap { group in
            ["Group Containers", "Application Scripts"].map { (library.appendingPathComponent($0).appendingPathComponent(group), "Shared app group — protected") }
        }
    }
    static func extraPaths(library: URL, home: URL, id: String, names: [String], limit: Int = 18_000) -> [(URL, String)] {
        guard bundleID(id), limit > 0 else { return [] }
        let fm = FileManager.default
        let labels = Set(names.filter { component($0) && $0.count >= 3 }.map { $0.lowercased() }).subtracting(["google", "apple", "microsoft", "adobe", "system", "shared", "common", "library", "app"])
        var remaining = limit, results: [(URL,String)] = []
        var seen = Set<String>()
        // Enumerate explicit absolute paths and count depth ourselves. URL-based
        // directory enumeration and resource-value behavior can differ between
        // Darwin Foundation and swift-corelibs Foundation.
        // Search specific small roots before broad roots so a large cache cannot
        // consume the entire budget before shared lists or dotfiles are checked.
        let roots = ["Application Support/com.apple.sharedfilelist", "Logs/DiagnosticReports/Retired"].map { library.appendingPathComponent($0, isDirectory: true) }
            + [home.appendingPathComponent(".config", isDirectory: true), home.appendingPathComponent(".local/share", isDirectory: true), home.appendingPathComponent(".cache", isDirectory: true)]
            + ["Application Support", "Caches", "WebKit", "HTTPStorages"].map { library.appendingPathComponent($0, isDirectory: true) }
        let identifier = id.lowercased()
        func append(_ url: URL, _ reason: String) {
            if results.count < 200 && seen.insert(path(url)).inserted { results.append((url, reason)) }
        }
        for root in roots {
            guard remaining > 0, !Task.isCancelled, results.count < 200 else { break }
            let rootPath = path(root)
            var rootInfo = stat()
            guard path(root.resolvingSymlinksInPath()) == rootPath,
                  lstat(rootPath, &rootInfo) == 0,
                  (rootInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { continue }
            var pending: [(String, Int)] = [(rootPath, 0)]
            var rootBudget = min(remaining, max(1, limit / roots.count))
            var next = 0
            while next < pending.count && rootBudget > 0 && remaining > 0 && !Task.isCancelled && results.count < 200 {
                let (parent, parentDepth) = pending[next]; next += 1
                // Revalidate directory before reading; do not follow symlinks
                // or enter a different mounted filesystem.
                let parentURL = URL(fileURLWithPath: parent, isDirectory: true)
                var parentInfo = stat()
                guard path(parentURL.resolvingSymlinksInPath()) == parent,
                      lstat(parent, &parentInfo) == 0,
                      (parentInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                      parentInfo.st_dev == rootInfo.st_dev,
                      let children = try? fm.contentsOfDirectory(atPath: parent) else { continue }
                for child in children.sorted() {
                    guard rootBudget > 0, remaining > 0, !Task.isCancelled, results.count < 200 else { break }
                    rootBudget -= 1; remaining -= 1
                    guard component(child) else { continue }
                    let childPath = parent + "/" + child
                    var info = stat()
                    guard lstat(childPath, &info) == 0, info.st_dev == rootInfo.st_dev else { continue }
                    let kind = info.st_mode & mode_t(S_IFMT)
                    guard kind == mode_t(S_IFDIR) || kind == mode_t(S_IFREG) else { continue }
                    let url = URL(fileURLWithPath: childPath, isDirectory: kind == mode_t(S_IFDIR))
                    let name = child.lowercased()
                    let matched = name == identifier || labels.contains(name) || (name.hasPrefix(".") && labels.contains(String(name.dropFirst()))) || ["sfl", "sfl2", "sfl3", "sfl4"].contains(url.pathExtension.lowercased()) && url.deletingPathExtension().lastPathComponent.lowercased() == identifier
                    if matched { append(url, "Deep name match — protected") }
                    else if parentDepth + 1 < 3 && kind == mode_t(S_IFDIR) && !name.hasSuffix(".app") && !name.hasSuffix(".appex") {
                        pending.append((childPath, parentDepth + 1))
                    }
                }
            }
        }
        // Exact hidden home names, not a recursive personal-file search.
        for name in labels.union([identifier]).sorted() where component(name) {
            guard !Task.isCancelled, results.count < 200 else { break }
            let url = home.appendingPathComponent("." + name)
            if safe(url, protected: []) { append(url, "Hidden configuration — protected") }
        }
        return results
    }
    // The application's own exact identifier paths are the only inferred data
    // eligible for removal. Names, prefixes, groups, helpers and system files
    // are read-only even when the user uses the bulk selection control.
    static func removableReason(_ reason: String, application: Bool, cleanApp: Bool) -> Bool {
        !cleanApp || application || reason == "Bundle identifier match"
    }
    // Manual opt-in only for narrowly recognized product paths. Prefix matches,
    // arbitrary deep names, shared groups and system locations remain locked.
    static func androidStudioProductPath(_ url: URL, library: URL, id: String) -> Bool {
        guard id.lowercased() == "com.google.android.studio" else { return false }
        let roots = ["Application Support", "Caches", "Logs"].map { library.appendingPathComponent($0).appendingPathComponent("Google") }
        return roots.contains { path(url.deletingLastPathComponent()).lowercased() == path($0).lowercased() } &&
            url.lastPathComponent.range(of: #"^AndroidStudio[0-9]{4}\.[0-9]+(?:\.[0-9]+)*$"#, options: .regularExpression) != nil
    }
    static func androidStudioPaths(library: URL, id: String, limit: Int = 2000) -> [(URL, String)] {
        guard id.lowercased() == "com.google.android.studio", limit > 0 else { return [] }
        var remaining = limit, found: [(URL, String)] = []
        for folder in ["Application Support", "Caches", "Logs"] {
            let root = library.appendingPathComponent(folder).appendingPathComponent("Google")
            guard path(root.resolvingSymlinksInPath()) == path(root),
                  let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants]) else { continue }
            for case let url as URL in entries {
                guard remaining > 0, !Task.isCancelled else { return found }; remaining -= 1
                if androidStudioProductPath(url, library: library, id: id), identity(url)?.kind == FileAttributeType.typeDirectory.rawValue, safe(url, protected: []) {
                    found.append((url, "Known Android Studio version — verify ownership"))
                }
            }
        }
        return found
    }
    static func manualProductPath(_ url: URL, library: URL, id: String) -> Bool {
        if androidStudioProductPath(url, library: library, id: id) { return true }
        let root = path(library).lowercased() + "/"
        let value = path(url).lowercased()
        guard value.hasPrefix(root) else { return false }
        let relative = String(value.dropFirst(root.count))
        let productPaths: [String: Set<String>] = [
            "com.google.chrome": ["application support/google/chrome", "caches/google/chrome"],
            "com.microsoft.vscode": ["application support/code", "caches/com.microsoft.vscode.shipit"],
            "com.google.antigravity-ide": ["application support/antigravity ide", "caches/com.google.antigravity-ide.shipit"]
        ]
        return productPaths[id.lowercased()]?.contains(relative) == true
    }
    static func manualExtensionPath(_ url: URL, library: URL, parentID: String, childID: String) -> Bool {
        guard bundleID(parentID), bundleID(childID), childID.lowercased().hasPrefix(parentID.lowercased() + "."), !separateVariant(childID, id: parentID) else { return false }
        return ["Containers", "Application Scripts", "Caches", "Preferences", "HTTPStorages", "Saved Application State", "Application Support", "WebKit", "Cookies", "Logs", "Preferences/ByHost"].contains { folder in
            let root = library.appendingPathComponent(folder)
            return path(url.deletingLastPathComponent()) == path(root) && [childID, childID + ".plist", childID + ".savedState", childID + ".binarycookies"].contains(url.lastPathComponent)
        }
    }
    static func recentDocumentPaths(library: URL, id: String) -> [(URL, String)] {
        guard bundleID(id) else { return [] }
        let root = library.appendingPathComponent("Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments")
        guard path(root.resolvingSymlinksInPath()) == path(root), let children = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        let wanted = Set(["sfl", "sfl2", "sfl3", "sfl4"].map { id.lowercased() + "." + $0 })
        return children.filter { wanted.contains($0.lowercased()) }.map { (root.appendingPathComponent($0), "Application recent documents — review") }
    }
    static func isManualReview(_ reason: String) -> Bool { reason.hasPrefix("Manual review · ") }
    struct Measurement: Equatable, Sendable {
        var logical: Int64 = 0
        var allocated: Int64 = 0
        var complete = true
        var visited = 0
    }
    static func measurement(_ url: URL, budget: inout Int) -> Measurement {
        let fm = FileManager.default
        var result = Measurement(), rootStat = stat()
        guard lstat(path(url), &rootStat) == 0 else { result.complete = false; return result }
        var stack = [url], seen = Set<UInt64>()
        while let u = stack.popLast() {
            guard !Task.isCancelled, budget > 0 else { result.complete = false; break }; budget -= 1
            var info = stat()
            guard lstat(path(u), &info) == 0 else { result.complete = false; continue }
            let kind = info.st_mode & mode_t(S_IFMT)
            if kind == mode_t(S_IFLNK) { continue }
            guard info.st_dev == rootStat.st_dev else { result.complete = false; continue }
            if info.st_nlink > 1 && kind == mode_t(S_IFREG) && !seen.insert(UInt64(info.st_ino)).inserted { continue }
            result.visited += 1
            if kind == mode_t(S_IFDIR) {
                guard let children = try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil, options: []) else { result.complete = false; continue }
                let room = max(0, budget - stack.count)
                if children.count > room { result.complete = false }
                stack.append(contentsOf: children.prefix(room))
            } else if kind == mode_t(S_IFREG) {
                let logical = Int64(info.st_size), blocks = Int64(info.st_blocks)
                guard logical >= 0, logical <= Int64.max - result.logical, blocks >= 0, blocks <= (Int64.max - result.allocated) / 512 else { result.complete = false; continue }
                result.logical += logical; result.allocated += blocks * 512
            } else { result.complete = false }
        }
        return result
    }
    static func size(_ url: URL, budget: inout Int) -> Int64? {
        let m = measurement(url, budget: &budget)
        return m.complete ? m.logical : nil
    }
    static func candidate(_ url: URL, reason: String, application: Bool = false, protected: [URL], budget: inout Int, reviewOnly: Bool = false) -> Candidate? {
        guard safe(url, protected: protected), let identity = identity(url) else { return nil }
        let m = measurement(url, budget: &budget)
        return Candidate(url: url.standardizedFileURL, identity: identity, reason: reason, bytes: m.visited > 0 ? m.logical : nil, allocated: m.visited > 0 ? m.allocated : nil, sizeComplete: m.complete, application: application, reviewOnly: reviewOnly)
    }
}
