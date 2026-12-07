import AppKit
import SwiftUI

@MainActor
final class CloudSharing {
    static let shared = CloudSharing()
    private var busy = false

    static let destinations = ["iCloud Drive", "Google Drive", "OneDrive"]

    static func addActions(to menu: NSMenu, target: AnyObject, action: Selector, enabled: Bool) {
        let google = GoogleDriveCloud.shared, one = OneDriveCloud.shared, icloud = ICloudDrive.shared
        var rows: [(String, String, String, Bool)] = []
        if icloud.configured && icloud.enabled { rows.append(("Upload to iCloud Drive…", "iCloud Direct", "icloud.fill", icloud.busy)) }
        if google.connected && google.enabled { rows.append(("Copy Google Drive Link…", "Google Drive Link", "link", google.busy)) }
        if one.connected && one.enabled { rows.append(("Copy OneDrive Link…", "OneDrive Link", "cloud.fill", one.busy)) }
        guard !rows.isEmpty else { return }
        menu.addItem(.separator())
        for (title, provider, symbol, busy) in rows {
            let row = NSMenuItem(title: title, action: action, keyEquivalent: "")
            row.target = target; row.representedObject = provider
            let mark: NSImage?
            if provider.hasPrefix("Google") {
                let renderer = ImageRenderer(content: DriveBrandMark().frame(width: 18, height: 18))
                renderer.scale = 2; mark = renderer.nsImage
            } else if provider.hasPrefix("OneDrive") {
                let renderer = ImageRenderer(content: OneDriveProviderMark().frame(width: 18, height: 18))
                renderer.scale = 2; mark = renderer.nsImage
            } else {
                let renderer = ImageRenderer(content: Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(Color.blue).frame(width: 18, height: 18))
                renderer.scale = 2; mark = renderer.nsImage
            }
            if let mark { mark.size = NSSize(width:18,height:18); mark.isTemplate = false; row.image = mark }
            else { row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            row.isEnabled = enabled && !busy && ShelfCloudJob.shared.canStart
            menu.addItem(row)
        }
    }

    func copy(items: [ShelfItem], provider: String, shelfID: UUID? = nil) {
        guard !busy else { return }
        let urls = items.compactMap { $0.fileURL }
        guard !urls.isEmpty else { return }
        if let shelfID, ["Google Drive API", "Google Drive Link", "OneDrive API", "OneDrive Link", "iCloud Direct"].contains(provider) {
            DispatchQueue.main.async { ShelfCloudJob.shared.prepare(shelfID: shelfID, provider: provider, urls: urls) }
            return
        }
        if provider == "Google Drive API" || provider == "Google Drive Link" {
            DispatchQueue.main.async { GoogleDriveCloud.shared.confirmUpload(urls, copyLink: provider == "Google Drive Link") }
            return
        }
        if provider == "OneDrive API" || provider == "OneDrive Link" {
            DispatchQueue.main.async { OneDriveCloud.shared.confirmUpload(urls, copyLink: provider == "OneDrive Link") }
            return
        }
        if provider == "iCloud Direct" {
            DispatchQueue.main.async { ICloudDrive.shared.upload(urls) }
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cloud = home.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        let fm = FileManager.default
        let roots = (try? fm.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil)) ?? []
        let candidates: [URL]
        switch provider {
        case "iCloud Drive": candidates = [home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")]
        case "Google Drive": candidates = roots.filter { $0.lastPathComponent.hasPrefix("GoogleDrive") }
        case "OneDrive": candidates = roots.filter { $0.lastPathComponent.hasPrefix("OneDrive") } + [home.appendingPathComponent("OneDrive")]
        default: return
        }
        let panel = NSOpenPanel()
        panel.title = "Choose a \(provider) folder"
        panel.message = "Choose a synced folder. Your cloud provider handles uploading and sharing permissions."
        panel.prompt = "Copy Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = candidates.first { fm.fileExists(atPath: $0.path) } ?? home
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        busy = true
        Task {
            let result = await Task.detached(priority: .utility) { () -> ([URL], [String]) in
                let fm = FileManager.default
                var copied: [URL] = []
                var errors: [String] = []
                for url in urls {
                    do {
                        let target = UniqueDestination.url(preferred: destination.appendingPathComponent(url.lastPathComponent))
                        let sourcePath = url.resolvingSymlinksInPath().standardizedFileURL.path
                        let targetPath = target.resolvingSymlinksInPath().standardizedFileURL.path
                        guard targetPath != sourcePath, !targetPath.hasPrefix(sourcePath + "/") else {
                            errors.append(url.lastPathComponent + ": destination is inside source")
                            continue
                        }
                        try autoreleasepool { try fm.copyItem(at: url, to: target) }
                        copied.append(target)
                    } catch { errors.append(url.lastPathComponent + ": " + error.localizedDescription) }
                }
                return (copied, errors)
            }.value
            busy = false
            let alert = NSAlert()
            alert.messageText = "Copied \(result.0.count) of \(urls.count) items"
            alert.informativeText = "Cloud sync is managed by \(provider); upload completion is not verified." + (result.1.isEmpty ? "" : "\n\n" + result.1.joined(separator: "\n"))
            alert.addButton(withTitle: "Show in Finder")
            alert.addButton(withTitle: "Done")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting(result.0.isEmpty ? [destination] : result.0)
            }
        }
    }
}
