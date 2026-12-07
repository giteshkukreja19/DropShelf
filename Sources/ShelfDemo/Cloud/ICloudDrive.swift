import AppKit
import SwiftUI

/// Uses the user's explicitly authorized Finder iCloud Drive location, not a CloudKit container.
@MainActor final class ICloudDrive: ObservableObject {
    static let shared = ICloudDrive()
    private var copyTask: Task<([URL], [String]), Never>?
    @Published private(set) var copiedCount = 0
    @Published private(set) var copyTotal = 0
    func cancelCopy() { copyTask?.cancel() }
    private let key = "cloud.icloud.folderBookmark"
    @Published private(set) var configured = false
    @Published private(set) var available = false
    @Published private(set) var busy = false
    @Published private(set) var status = "Choose an iCloud Drive folder to begin."
    @Published var enabled = UserDefaults.standard.object(forKey: "cloud.icloud.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "cloud.icloud.enabled") }
    }
    private var root: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true) }
    private init() {
        refreshAvailability()
    }
    private func insideCloud(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }
    func destination() -> URL? {
        let data = UserDefaults.standard.data(forKey: key)
        var stale = false
        let resolved = data.flatMap { try? URL(resolvingBookmarkData: $0, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) }
        let saved = UserDefaults.standard.string(forKey: key + ".path").map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard let url = ShelfCorePolicy.cloudDestination(resolved: resolved, saved: saved, root: root, isDirectory: { candidate in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: candidate.path, isDirectory: &directory) && directory.boolValue
        }) else { return nil }
        // Repair stale or unreadable bookmarks when the saved, authorized path
        // is available again. Preserve the old bookmark if repair fails.
        if stale || resolved == nil {
            if let refreshed = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(refreshed, forKey: key)
            }
        }
        if url.path != saved?.path { UserDefaults.standard.set(url.path, forKey: key + ".path") }
        return url
    }
    func refreshAvailability() {
        guard !busy else { return }
        available = destination() != nil
        configured = available || UserDefaults.standard.data(forKey: key) != nil || UserDefaults.standard.string(forKey: key + ".path") != nil
        status = available ? "" : configured ? "Saved iCloud folder is temporarily unavailable. Check iCloud Drive or choose the folder again." : "Choose an iCloud Drive folder to begin."
    }
    func configure() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose iCloud Drive"
        panel.message = "Choose a folder inside iCloud Drive. DropShelf creates a DropShelf Uploads folder there."
        panel.directoryURL = root
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        guard insideCloud(chosen) else { status = "Choose a folder inside iCloud Drive, not a local folder."; return }
        do {
            let folder = chosen.lastPathComponent == "DropShelf Uploads" ? chosen : chosen.appendingPathComponent("DropShelf Uploads", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard insideCloud(folder) else { status = "Invalid iCloud destination."; return }
            let bookmark = try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: key)
            UserDefaults.standard.set(folder.path, forKey: key + ".path")
            configured = true; available = true; enabled = true; status = ""
        } catch { status = error.localizedDescription }
    }
    func openFolder() {
        guard !busy else { return }
        guard let url = destination() else { refreshAvailability(); return }
        available = true; status = ""
        NSWorkspace.shared.open(url)
    }
    func upload(_ urls: [URL], options: ShelfCloudOptions? = nil, shelfResult: ((String, [URL], Bool) -> Void)? = nil) {
        guard enabled, !busy, !urls.isEmpty else { return }
        guard let base = destination() else { available = false; status = "Saved iCloud folder is unavailable. Check iCloud Drive or choose another folder in Settings."; if let shelfResult { shelfResult(status, [], false) } else { let alert = NSAlert(); alert.messageText = status; alert.runModal() }; return }
        available = true; status = ""
        if let name = options?.subfolder, !ShelfCorePolicy.safeCloudFolderComponent(name) {
            status = "Choose a single valid folder name."
            if let shelfResult { shelfResult(status, [], false) }
            else { let alert = NSAlert(); alert.messageText = status; alert.runModal() }
            return
        }
        let folder = options?.subfolder.map { base.appendingPathComponent($0, isDirectory: true) } ?? base
        let cloudRoot = root
        busy = true; copiedCount = 0; copyTotal = urls.count
        let worker = Task.detached(priority: .utility) { () -> ([URL], [String]) in
                var copied: [URL] = []; var errors: [String] = []
                do {
                    try Task.checkCancellation()
                    guard ShelfCorePolicy.cloudPath(folder, isInside: base), ShelfCorePolicy.cloudPath(folder, isInside: cloudRoot) else { return ([], ["Destination is outside the authorized iCloud folder."]) }
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                } catch { return ([], [error.localizedDescription]) }
                for source in urls {
                    if Task.isCancelled { errors.append("Copy cancelled; completed copies remain."); break }
                    do {
                        let target = UniqueDestination.url(preferred: folder.appendingPathComponent(source.lastPathComponent))
                        let a = source.resolvingSymlinksInPath().standardizedFileURL.path
                        let b = target.resolvingSymlinksInPath().standardizedFileURL.path
                        guard a != b, !b.hasPrefix(a + "/") else { errors.append(source.lastPathComponent + ": destination inside source"); continue }
                        guard ShelfCorePolicy.cloudPath(folder, isInside: base), ShelfCorePolicy.cloudPath(target, isInside: cloudRoot), ShelfCorePolicy.cloudPath(target, isInside: base) else { errors.append("iCloud destination changed; no further copies were made."); break }
                        let temporary = ShelfWritableStorage.temporarySibling(of: target)
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        try FileManager.default.copyItem(at: source, to: temporary)
                        try Task.checkCancellation()
                        guard ShelfCorePolicy.cloudPath(folder, isInside: base), ShelfCorePolicy.cloudPath(target, isInside: cloudRoot), ShelfCorePolicy.cloudPath(target, isInside: base) else { errors.append("iCloud destination changed; no further copies were made."); break }
                        try FileManager.default.moveItem(at: temporary, to: target)
                        copied.append(target)
                        await MainActor.run { ICloudDrive.shared.copiedCount += 1 }
                    } catch { if Task.isCancelled { errors.append("Copy cancelled; completed copies remain."); break }; errors.append(source.lastPathComponent + ": " + error.localizedDescription) }
                }
                return (copied, errors)
            }
        copyTask = worker
        Task {
            let result = await worker.value
            copyTask = nil; busy = false
            refreshAvailability()
            if let shelfResult {
                shelfResult("Copied \(result.0.count) of \(urls.count) items. macOS sync pending or unverified." + (result.1.isEmpty ? "" : "\n" + result.1.joined(separator: "\n")), result.0, result.1.isEmpty && result.0.count == urls.count)
                return
            }
            let alert = NSAlert()
            alert.messageText = "Copied \(result.0.count) of \(urls.count) items to iCloud Drive"
            alert.informativeText = "macOS handles cloud sync. Upload completion has not been verified. To share a link, select the files in Finder and use Share / Collaborate, where available." + (result.1.isEmpty ? "" : "\n\n" + result.1.joined(separator: "\n"))
            alert.addButton(withTitle: "Show in Finder")
            alert.addButton(withTitle: "Done")
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting(result.0.isEmpty ? [folder] : result.0) }
        }
    }
}

@MainActor struct ICloudDriveSettings: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var cloud = ICloudDrive.shared
    @State private var show = false
    var body: some View {
        Button { cloud.refreshAvailability(); show = true } label: {
            ShelfCloudProviderLabel(title: "iCloud Drive", status: !cloud.enabled ? "Disabled" : cloud.available ? "Configured" : cloud.configured ? "Unavailable" : "Not configured") {
                Image(systemName: "icloud.fill").foregroundStyle(.blue).font(.title2).frame(width: 28, height: 28)
            }
        }.buttonStyle(.plain).sheet(isPresented: $show) {
            VStack(spacing: 14) {
                HStack { Image(systemName: "icloud.fill").foregroundStyle(.blue); Text("iCloud Drive") }.font(.title2.weight(.semibold))
                Text("Use your Mac’s existing iCloud Drive to store and share files.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                VStack(spacing: 12) {
                    HStack { Text("Upload folder"); Spacer(); Button(cloud.configured ? "Change Folder…" : "Choose Folder…") { cloud.configure() }.disabled(cloud.busy) }
                    if cloud.configured {
                        Divider()
                        HStack { Text("DropShelf Uploads"); Spacer(); if !cloud.available { Button("Check Again") { cloud.refreshAvailability() } } else { Button("Open in Finder") { cloud.openFolder() } } }
                    }
                }.padding(12).background(ShelfSettingsPalette.card(colorScheme), in: RoundedRectangle(cornerRadius: 11))
                Text("Files use your own iCloud storage. macOS manages synchronization and sharing.").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                if !cloud.status.isEmpty { Text(cloud.status).font(.caption).foregroundStyle(.secondary) }
                Divider()
                HStack {
                    if cloud.configured { Button(cloud.enabled ? "Disable" : "Enable") { cloud.enabled.toggle() }.disabled(cloud.busy) }
                    Spacer(); Button("Done") { show = false }.buttonStyle(ShelfGlassButton(prominent: true)).keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 480)
        }
    }
}
