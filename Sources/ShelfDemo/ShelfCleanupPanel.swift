import AppKit
import SwiftUI
import Security

// Entitlements provide discovery hints, not authorization to remove data.
private enum ShelfCleanupSigning {
    static func validatedTeam(_ url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(rawValue: 0), &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: 0), nil) == errSecSuccess else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any], let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty else { return nil }
        return team
    }
    static func groups(_ url: URL) -> [String] {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(rawValue: 0), &code) == errSecSuccess, let code else { return [] }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let entitlements = dictionary[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return [] }
        let groups = entitlements["com.apple.security.application-groups"] as? [String] ?? []
        let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        return groups + groups.compactMap { group in
            guard let team, group.hasPrefix("group."), ShelfCleanupPolicy.component(team) else { return nil }
            return team + "." + group
        }
    }
}


@MainActor
struct ShelfCleanupPanel: View {
    let inputs: [URL]
    let cleanApp: Bool
    let manager: ShelfManager
    let shelfID: UUID
    let close: () -> Void
    @State private var candidates: [ShelfCleanupPolicy.Candidate] = []
    @State private var selected = Set<String>()
    @State private var scanning = true
    @State private var moving = false
    @State private var confirmation = false
    @State private var message = ""
    @State private var finished = false
    @State private var bundleID: String?
    @State private var relatedFilesAllowed = false
    private static func registeredPaths(_ id: String) -> Set<String> {
        Set(NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id).map { ShelfCleanupPolicy.path($0.resolvingSymlinksInPath()) })
    }
    private static func validApp(_ app: URL, blocked: [URL]) -> String? {
        guard ShelfCleanupPolicy.safe(app, protected: blocked),
              let bundle = Bundle(url: app), let id = bundle.bundleIdentifier,
              ShelfCleanupPolicy.bundleID(id), id != Bundle.main.bundleIdentifier,
              !id.lowercased().hasPrefix("com.apple."), !id.lowercased().hasPrefix("com.boski.dropshelf"),
              let executable = bundle.executableURL?.resolvingSymlinksInPath(),
              ShelfCleanupPolicy.contains(ShelfCleanupPolicy.path(app), ShelfCleanupPolicy.path(executable)),
              ShelfCleanupPolicy.identity(executable)?.kind == FileAttributeType.typeRegular.rawValue,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return id
    }
    @State private var protected: [URL] = []
    @State private var scanToken = UUID()
    @State private var appIcon: NSImage?
    @State private var scanNotice = ""
    @State private var showAllocated = true

    static func canClean(_ items: [ShelfItem]) -> Bool {
        ShelfCleanupPolicy.isApplicationSelection(items.compactMap(\.fileURL), itemCount: items.count)
    }
    static func open(items: [ShelfItem], manager: ShelfManager, shelfID: UUID, cleanApp: Bool) {
        let urls = items.compactMap(\.fileURL)
        guard !urls.isEmpty, !cleanApp || canClean(items) else { return }
        ShelfToolRouter.openEmbedded(shelfID: shelfID, urls: urls, fixedReviewSize: CGSize(width: 480, height: 460), onReject: {
            ShelfDataLocation.alert("Shelf is busy", "Finish the current action before opening another one.")
        }) { close in
            AnyView(Self(inputs: urls, cleanApp: cleanApp, manager: manager, shelfID: shelfID, close: close))
        }
    }
    private static func protectedPaths() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // The system and DropShelf's own app/data are never candidates.
        // Protect broad home roots themselves, while permitting user files
        // below Desktop, Documents, Downloads, etc. (see directRoot check).
        return ["/System", "/usr", "/bin", "/sbin", "/private", "/Library", "/Applications/DropShelf.app"].map { URL(fileURLWithPath: $0) } +
            [Bundle.main.bundleURL, ShelfDataLocation.root, home.appendingPathComponent(".Trash")]
    }
    private static func directRoot(_ url: URL) -> Bool {
        let p = ShelfCleanupPolicy.path(url), home = FileManager.default.homeDirectoryForCurrentUser
        let roots = ["/Applications", "/Users", "/Volumes", "/Network", "/opt"].map { URL(fileURLWithPath: $0) } + [home] +
            ["Library", "Desktop", "Documents", "Downloads", "Applications", "Pictures", "Movies", "Music", "Public"].map { home.appendingPathComponent($0) }
        return roots.contains { ShelfCleanupPolicy.path($0).lowercased() == p.lowercased() } || (url.deletingLastPathComponent().path.lowercased() == "/volumes")
    }
    private var picked: [ShelfCleanupPolicy.Candidate] { candidates.filter { !$0.reviewOnly && selected.contains($0.id) } }
    private func amount(_ rows: [ShelfCleanupPolicy.Candidate]) -> String {
        let total = rows.compactMap { showAllocated ? $0.allocated : $0.bytes }.reduce(Int64(0)) { sum, value in sum > Int64.max - value ? Int64.max : sum + value }
        let text = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return (rows.contains { !$0.sizeComplete } ? "≥ " : "") + text
    }
    private var summary: String { "\(picked.count) selected · \(amount(picked))" }
    private var selectableIDs: Set<String> { ShelfCleanupPolicy.selectableIDs(candidates) }
    private var protectedCount: Int { candidates.count - selectableIDs.count }
    private var foundSize: String { amount(candidates) }
    private func rowSize(_ row: ShelfCleanupPolicy.Candidate) -> String {
        guard let size = showAllocated ? row.allocated : row.bytes else { return "Unknown" }
        if !row.sizeComplete && size == 0 { return "Unreadable / incomplete" }
        return (row.sizeComplete ? "" : "≥ ") + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                Button(action: back) {
                    Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold)).frame(width: 32, height: 32)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction).disabled(moving).help("Back to shelf")
                VStack(alignment: .leading, spacing: 3) {
                    Text(cleanApp ? "Clean Application" : "Move to Bin").font(.system(size: 13, weight: .semibold))
                    Text(inputs.count == 1 ? inputs[0].lastPathComponent : "\(inputs.count) files").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }.frame(maxWidth: .infinity, alignment: .leading).overlay { ShelfWindowDragHandle() }
                if moving { ProgressView().controlSize(.small) }
            }
            if scanning {
                VStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ProgressView().controlSize(.regular)
                    Text("Finding related files…").font(.system(size: 13, weight: .medium))
                    Text("Checking ownership and storage sizes").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if finished {
                ScrollView { Text(message).font(.caption).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 5) {
                    Text("\(candidates.count) items found").font(.system(size: 13, weight: .medium))
                    Spacer(minLength: 2)
                    Button { showAllocated.toggle() } label: {
                        HStack(spacing: 3) {
                            Text(foundSize).font(.system(size: 13, weight: .medium))
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9))
                        }.foregroundStyle(Color.accentColor)
                    }.buttonStyle(.plain).help("Switch logical file size / allocated blocks. Neither guarantees recovered space.")
                }
                Text(showAllocated ? "Allocated blocks · may include shared storage" : "Logical file size · not guaranteed freed space")
                    .font(.caption2).foregroundStyle(.secondary)
                if cleanApp {
                    Text(relatedFilesAllowed ? "Select All includes eligible related files. Review app data before confirming. Shared and uncertain files remain locked." : "Only the selected app can be removed. Related files may belong to another installation.")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if candidates.isEmpty {
                            Text("No eligible files").font(.headline).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 20)
                        }
                        ForEach(candidates) { row in
                            HStack(spacing: 7) {
                                Toggle(isOn: Binding(get: { selected.contains(row.id) }, set: { value in
                                    guard !row.reviewOnly else { return }
                                    if value { selected.insert(row.id) } else { selected.remove(row.id) }; confirmation = false
                                })) { EmptyView() }
                                .toggleStyle(.checkbox).labelsHidden().disabled(row.reviewOnly).accessibilityLabel("Select \(row.url.lastPathComponent)")
                                .help(row.reviewOnly ? "Protected: \(row.reason). Reveal in Finder to inspect." : "Select for removal")
                                if row.application, let appIcon {
                                    Image(nsImage: appIcon).resizable().aspectRatio(contentMode: .fit).frame(width: 22, height: 22).accessibilityHidden(true)
                                } else {
                                    Image(systemName: row.identity.kind == FileAttributeType.typeDirectory.rawValue ? "folder.fill" : "doc")
                                        .font(.system(size: 18)).foregroundStyle(row.identity.kind == FileAttributeType.typeDirectory.rawValue ? Color.accentColor : Color.secondary)
                                        .frame(width: 22, height: 22).accessibilityHidden(true)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.url.lastPathComponent).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                                    Text(row.url.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path + "/", with: "~/", options: .anchored)).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(row.url.path)
                                    if cleanApp { Text(row.reviewOnly ? "Protected · " + row.reason : row.reason).font(.caption2).foregroundStyle(.secondary).lineLimit(1).help(row.reason) }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Text(rowSize(row)).font(.caption2).foregroundStyle(.secondary).lineLimit(1).help(row.sizeComplete ? "Estimated size" : "Incomplete measurement: known lower bound only")
                                Button { NSWorkspace.shared.activateFileViewerSelecting([row.url]) } label: { Image(systemName: "magnifyingglass") }.buttonStyle(.plain).help("Reveal in Finder")
                            }.padding(6).background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7)).disabled(moving || confirmation)
                        }
                    }.padding(1)
                }.frame(maxHeight: .infinity).layoutPriority(1)
                Text(summary + (protectedCount > 0 ? " · \(protectedCount) protected" : "")).font(.caption).foregroundStyle(.secondary).lineLimit(1).help("Only eligible items can be moved to the Bin.")
                if !scanNotice.isEmpty { Text(scanNotice).font(.caption2).foregroundStyle(.secondary).lineLimit(2).help(scanNotice) }
                if confirmation { Text("Confirm Bin: this includes selected related files, profiles and settings. Review their paths before confirming; shared and protected items will not be moved.").font(.caption).fixedSize(horizontal: false, vertical: true) }
                if !message.isEmpty { Text(message).font(.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            }
            HStack(spacing: 8) {
                if !scanning && !finished && !moving && !confirmation {
                    Button(ShelfCleanupPolicy.allSelected(selected, eligible: selectableIDs) ? "Select None" : "Select All") {
                        selected = ShelfCleanupPolicy.toggleAll(selected, eligible: selectableIDs)
                    }.buttonStyle(ShelfGlassButton()).disabled(selectableIDs.isEmpty)
                        .help("Select all eligible items, including manual-review items. Protected files remain unselected.")
                }
                Spacer(minLength: 2)
                Button(finished ? "Done" : confirmation ? "Back to Review" : "Cancel", action: back).buttonStyle(ShelfGlassButton()).disabled(moving)
                if !finished {
                    Button(confirmation ? "Confirm Bin" : "Move to Bin") { if confirmation { move() } else { confirmation = true } }
                        .buttonStyle(ShelfGlassButton(prominent: true)).disabled(scanning || moving || picked.isEmpty)
                }
            }
        }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
        .task { await scan() }
        .onDisappear { scanToken = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .shelfToolBackRequested)) { event in if event.object as? UUID == shelfID { back() } }
    }
    private func back() {
        guard !moving else { return }
        if confirmation { confirmation = false; return }
        close()
    }
    private func scan() async {
        let token = UUID(); scanToken = token
        let blocked = Self.protectedPaths(); protected = blocked
        let roots = Array(Set(inputs.map { $0.standardizedFileURL })).filter { !Self.directRoot($0) }.sorted { $0.path < $1.path }
        var possible: [(URL, String, Bool)] = roots.map { ($0, "Selected shelf file", $0.pathExtension.lowercased() == "app") }
        var family: (library: URL, id: String, names: [String])?
        if cleanApp {
            guard roots.count == 1, let app = roots.first, let id = Self.validApp(app, blocked: blocked) else {
                scanning = false; message = "This is not an eligible application bundle. System apps, DropShelf and invalid bundles are protected."; return
            }
            let home = FileManager.default.homeDirectoryForCurrentUser
            let scope = ShelfCleanupPolicy.appScope(app: app, registered: Self.registeredPaths(id), home: home)
            guard scope != .rejected, let bundle = Bundle(url: app) else {
                scanning = false; message = "Move the app to Applications before scanning. Mounted installers and unregistered copies outside Applications are excluded."; return
            }
            relatedFilesAllowed = scope == .relatedFiles
            bundleID = id
            appIcon = NSWorkspace.shared.icon(forFile: app.path)
            let library = home.appendingPathComponent("Library", isDirectory: true).resolvingSymlinksInPath()
            let names = [app.deletingPathExtension().lastPathComponent, bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String].compactMap { $0 }
            family = (library, id, names)
            possible = [(app, "Application bundle", true)] + ShelfCleanupPolicy.relatedPaths(library: library, id: id, names: names).map { ($0.0, $0.1, false) }
        }
        let plan = possible, familyQuery = family
        let isCleaner = cleanApp, allowRelated = relatedFilesAllowed
        let worker = Task.detached(priority: .utility) { () -> ([ShelfCleanupPolicy.Candidate], String) in
            var all = plan.map { ($0.0, $0.1, $0.2, false) }
            var unreadable = 0
            var manuallyEligible = Set<String>()
            if let query = familyQuery {
                let system = URL(fileURLWithPath: "/Library", isDirectory: true)
                all += ShelfCleanupPolicy.recentDocumentPaths(library: query.library, id: query.id).map { ($0.0, $0.1, false, true) }
                all += ShelfCleanupPolicy.familyPaths(library: query.library, id: query.id, names: query.names).map { ($0.0, $0.1, false, false) }
                all += ShelfCleanupPolicy.androidStudioPaths(library: query.library, id: query.id).map { ($0.0, $0.1, false, true) }
                all += ShelfCleanupPolicy.nestedPaths(library: query.library, id: query.id, names: query.names).map { ($0.0, $0.1, false, false) }
                all += ShelfCleanupPolicy.diagnosticPaths(library: query.library, names: query.names).map { ($0.0, $0.1, false, false) }
                all += ShelfCleanupPolicy.diagnosticPaths(library: system, names: query.names).map { ($0.0, "System diagnostic — manual review", false, true) }
                all += ShelfCleanupPolicy.sharedPaths(homeLibrary: query.library, systemLibrary: system, id: query.id).map { ($0.0, $0.1, false, true) }
                if let app = plan.first?.0 {
                    let embedded = ShelfCleanupPolicy.embeddedBundles(app: app, id: query.id)
                    var groups = ShelfCleanupSigning.groups(app)
                    let parentTeam = ShelfCleanupSigning.validatedTeam(app)
                    for extensionID in embedded.keys.sorted() {
                        all += ShelfCleanupPolicy.relatedPaths(library: query.library, id: extensionID, names: []).map { ($0.0, "Embedded extension \(extensionID)", false, true) }
                        if Task.isCancelled { break }
                        if let url = embedded[extensionID] {
                            groups += ShelfCleanupSigning.groups(url)
                            if let parentTeam, ShelfCleanupSigning.validatedTeam(url) == parentTeam {
                                let registeredElsewhere = await MainActor.run {
                                    NSWorkspace.shared.urlsForApplications(withBundleIdentifier: extensionID).contains { !ShelfCleanupPolicy.contains(app.path, $0.resolvingSymlinksInPath().standardizedFileURL.path) }
                                }
                                if !registeredElsewhere {
                                    for (candidate, _) in ShelfCleanupPolicy.relatedPaths(library: query.library, id: extensionID, names: []) where ShelfCleanupPolicy.manualExtensionPath(candidate, library: query.library, parentID: query.id, childID: extensionID) {
                                        manuallyEligible.insert(ShelfCleanupPolicy.path(candidate))
                                    }
                                }
                            }
                        }
                    }
                    all += ShelfCleanupPolicy.groupPaths(library: query.library, groups: groups).map { ($0.0, $0.1, false, true) }
                }
                all += ShelfCleanupPolicy.extraPaths(library: query.library, home: query.library.deletingLastPathComponent(), id: query.id, names: query.names).map { ($0.0, $0.1, false, true) }
                // Distinguish inaccessible scan roots from absent optional roots.
                for root in ["Containers", "Group Containers", "Application Scripts", "Application Support", "Logs/DiagnosticReports", "Preferences/ByHost"].map({ query.library.appendingPathComponent($0) }) + [system.appendingPathComponent("Logs/DiagnosticReports")] {
                    if Task.isCancelled { break }
                    do { _ = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) }
                    catch { let e = error as NSError; if !(e.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(e.code)) { unreadable += 1 } }
                }
            }
            var totalBudget = 800_000, seen = Set<String>(), seenIdentity = Set<String>(), result: [ShelfCleanupPolicy.Candidate] = []
            // Validate candidates before measuring. Exact/explicit matches come first.
            var eligible: [(URL, String, Bool, Bool)] = []
            for (url, reason, application, originalReview) in all where seen.insert(ShelfCleanupPolicy.path(url)).inserted {
                if Task.isCancelled { break }
                let manualProduct = familyQuery.map { ShelfCleanupPolicy.manualProductPath(url, library: $0.library, id: $0.id) } ?? false
                let manual = isCleaner && (manuallyEligible.contains(ShelfCleanupPolicy.path(url)) || manualProduct || reason == "Application recent documents — review")
                let ambiguous = isCleaner && !allowRelated && !application
                let review = ambiguous || (!manual && (originalReview || !ShelfCleanupPolicy.removableReason(reason, application: application, cleanApp: isCleaner)))
                let displayReason = ambiguous ? "Installation ownership not confirmed — protected" : manual ? "Manual review · " + (manualProduct ? "Known product path" : reason == "Application recent documents — review" ? "Application recent documents" : "Signed embedded extension") : reason
                let restrictions = review ? blocked.filter { $0.path != "/Library" } : blocked
                guard ShelfCleanupPolicy.safe(url, protected: restrictions), let identity = ShelfCleanupPolicy.identity(url), seenIdentity.insert("\(identity.device):\(identity.inode)").inserted else { continue }
                eligible.append((url, displayReason, application, review))
            }
            // Collapse duplicate descendants for non-overlapping totals; a
            // review-only ancestor must never make its child removable.
            let topLevel = eligible.filter { row in
                !eligible.contains { other in other.0.path.lowercased() != row.0.path.lowercased() && ShelfCleanupPolicy.contains(other.0.path.lowercased(), row.0.path.lowercased()) }
            }
            for (url, reason, application, reviewOnly) in topLevel {
                if Task.isCancelled { break }
                let restrictions = reviewOnly ? blocked.filter { $0.path != "/Library" } : blocked
                var budget = min(totalBudget, application ? 400_000 : 160_000)
                let startingBudget = budget
                let protectedDescendant = eligible.contains { other in other.3 && other.0.path != url.path && ShelfCleanupPolicy.contains(url.path.lowercased(), other.0.path.lowercased()) }
                if let c = ShelfCleanupPolicy.candidate(url, reason: reason, application: application, protected: restrictions, budget: &budget, reviewOnly: reviewOnly || protectedDescendant) {
                    result.append(c)
                }
                totalBudget -= startingBudget - budget
            }
            let partial = result.filter { !$0.sizeComplete }.count
            var warnings: [String] = []
            if unreadable > 0 { warnings.append("\(unreadable) scan roots inaccessible; check Full Disk Access.") }
            if partial > 0 { warnings.append("\(partial) incomplete sizes (≥ known bytes).") }
            if isCleaner && !allowRelated { warnings.insert("App can be removed; related data is locked because registration is missing or ambiguous. Eject installer copies and rescan.", at: 0) }
            if isCleaner { warnings.append("Bounded search; shared or restricted files may remain. Check Full Disk Access for incomplete sizes.") }
            return (result, warnings.joined(separator: " "))
        }
        let (found, notice) = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard token == scanToken, !Task.isCancelled else { return }
        var transaction = Transaction(animation: nil); transaction.disablesAnimations = true
        withTransaction(transaction) {
            candidates = found; scanning = false; scanNotice = notice
            selected = Set(found.filter { !$0.reviewOnly && (!cleanApp || $0.application) }.map(\.id))
        }
        if found.isEmpty { message = "No eligible files were found. Check file availability and permissions." }
        else if !cleanApp && found.count < inputs.count { message = "Some files were unavailable or protected and were skipped." }
    }
    private func move() {
        let rows = picked.sorted { !$0.application && $1.application }, blocked = protected
        guard !moving, !rows.isEmpty else { return }
        guard !ShelfCleanupPolicy.overlaps(rows.map(\.id)) else { confirmation = false; message = "Select either a parent folder or its children, not both."; return }
        if let id = bundleID {
            guard let app = inputs.first, Bundle(url: app)?.bundleIdentifier == id,
                  let original = candidates.first(where: { $0.application }), ShelfCleanupPolicy.identity(app) == original.identity,
                  Self.validApp(app, blocked: blocked) == id,
                  ShelfCleanupPolicy.appScope(app: app, registered: Self.registeredPaths(id), home: FileManager.default.homeDirectoryForCurrentUser) != .rejected,
                  (rows.allSatisfy { $0.application } || (relatedFilesAllowed && ShelfCleanupPolicy.appScope(app: app, registered: Self.registeredPaths(id), home: FileManager.default.homeDirectoryForCurrentUser) == .relatedFiles)) else {
                confirmation = false; message = "Application identity or installation changed. Cancel and scan again."; return
            }
            if NSWorkspace.shared.runningApplications.contains(where: { running in
                let runningID = running.bundleIdentifier?.lowercased() ?? ""
                return runningID == id.lowercased() || runningID.hasPrefix(id.lowercased() + ".") || [running.bundleURL, running.executableURL].compactMap { $0 }.contains { ShelfCleanupPolicy.contains(app.path, $0.path) }
            }) {
                confirmation = false; message = "Quit the application and its running helpers before cleaning."; return
            }
        }
        if rows.contains(where: { row in NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.standardizedFileURL.path.lowercased() == row.url.path.lowercased() } }) {
            confirmation = false; message = "Quit the selected running application before moving it to the Bin."; return
        }
        moving = true; message = ""
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> (moved: [URL: URL], completed: Set<URL>, identities: [URL: ShelfCleanupPolicy.Identity], errors: [String]) in
                var completed = Set<URL>()
                var moved: [URL: URL] = [:], identities: [URL: ShelfCleanupPolicy.Identity] = [:], errors: [String] = []
                for row in rows {
                    guard !row.reviewOnly, ShelfCleanupPolicy.safe(row.url, protected: blocked), ShelfCleanupPolicy.identity(row.url) == row.identity else { errors.append(row.url.lastPathComponent + ": changed or unavailable"); continue }
                    do {
                        var destination: NSURL?
                        try FileManager.default.trashItem(at: row.url, resultingItemURL: &destination)
                        completed.insert(row.url)
                        if let dest = destination.map({ $0 as URL }) {
                            moved[row.url] = dest
                            if let identity = ShelfCleanupPolicy.identity(dest) { identities[row.url] = identity }
                        } else { errors.append(row.url.lastPathComponent + ": moved, but Bin location unavailable for undo") }
                    } catch { errors.append(row.url.lastPathComponent + ": " + error.localizedDescription) }
                }
                return (moved, completed, identities, errors)
            }.value
            manager.recordReviewedTrash(shelfID: shelfID, moved: result.moved, completed: result.completed, identities: result.identities)
            moving = false; confirmation = false; finished = !result.completed.isEmpty
            if result.completed.isEmpty { selected = Set(rows.map(\.id)) }
            message = "\(result.completed.count) items moved to the Bin." + (result.moved.isEmpty ? "" : " Use Undo from the shelf menu where available, or Put Back in Finder.") + (result.errors.isEmpty ? "" : "\n\n" + result.errors.joined(separator: "\n"))
        }
    }
}
