import AppKit
import Foundation

@MainActor enum InstallerLifecycle {
    static func allowLaunch() -> Bool {
        let url = Bundle.main.bundleURL.standardizedFileURL
        let path = url.path
        guard path.hasPrefix("/Volumes/DropShelf "), url.lastPathComponent == "DropShelf.app", FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent("Applications").path) else { return true }
        let alert = NSAlert(); alert.messageText = "Install DropShelf first"; alert.informativeText = "Drag DropShelf to Applications, then launch the installed copy."; alert.addButton(withTitle: "OK"); alert.runModal(); return false
    }

    static func ejectAfterInstalledLaunch() {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        guard bundle.path == "/Applications/DropShelf.app" || bundle.path == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/DropShelf.app").path else { return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        guard !version.isEmpty else { return }
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = ["info", "-plist"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            guard p.terminationStatus == 0, let info = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any], let images = info["images"] as? [[String: Any]] else { return }
            for image in images {
                guard let entities = image["system-entities"] as? [[String: Any]] else { continue }
                for entity in entities {
                    guard let mount = entity["mount-point"] as? String, let dev = entity["dev-entry"] as? String, dev.hasPrefix("/dev/disk"), mount == "/Volumes/DropShelf " + version else { continue }
                    let root = URL(fileURLWithPath: mount), app = root.appendingPathComponent("DropShelf.app")
                    guard let info = Bundle(url: app)?.infoDictionary, info["CFBundleIdentifier"] as? String == "com.boski.dropshelf", info["CFBundleShortVersionString"] as? String == version, (try? FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("Applications").path)) == "/Applications" else { continue }
                    // Never force an eject or delete the downloaded disk image.
                    let detach = Process(); detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); detach.arguments = ["detach", dev]; detach.standardOutput = FileHandle.nullDevice; detach.standardError = FileHandle.nullDevice
                    try? detach.run(); if detach.isRunning { detach.waitUntilExit() }
                }
            }
        }
    }
}
