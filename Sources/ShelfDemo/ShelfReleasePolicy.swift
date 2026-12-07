import Foundation

/// Build-time feature availability. Saved preferences cannot override the public release.
enum ShelfReleasePolicy {
    #if DROPSHELF_PUBLIC_RELEASE
    static let experimentalFeatures = false
    #else
    static let experimentalFeatures = true
    #endif
    static var imageEditor: Bool { experimentalFeatures }
    static var videoEditor: Bool { experimentalFeatures }
    static var dynamicIsland: Bool { experimentalFeatures }
    static func islandEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        dynamicIsland && defaults.bool(forKey: "shelf.notchIsland.enabled")
    }
}
