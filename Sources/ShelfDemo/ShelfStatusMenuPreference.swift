import Foundation

/// Only menu visibility, never shortcut or feature enablement.
enum ShelfStatusMenuPreference: String, CaseIterable, Identifiable {
    case keepAwake, activateFor, newShelf, clipboard, productivity, captureText, keyboardCleaning, captureStudio, recentShelves, favourites, settings, checkUpdates, quit
    var id: String { rawValue }
    var title: String {
        switch self {
        case .keepAwake: return "Keep Mac Awake"
        case .activateFor: return "Activate for"
        case .newShelf: return "New Shelf"
        case .clipboard: return "Clipboard Shelf"
        case .productivity: return "Productivity Tools / Command Bar"
        case .captureText: return "Capture Screen Text"
        case .keyboardCleaning: return "Keyboard Cleaning"
        case .captureStudio: return "Capture Studio / Record Screen"
        case .recentShelves: return "Recent Shelves"
        case .favourites: return "Favourite Items"
        case .settings: return "Settings"
        case .checkUpdates: return "Check for Updates"
        case .quit: return "Quit"
        }
    }
    var key: String {
        switch self {
        case .keyboardCleaning: return "keyboardCleaning.pin"
        case .captureStudio: return "recorder.enabled"
        case .favourites: return "favouriteItems.menuBar"
        default: return "statusMenu.visible." + rawValue
        }
    }
    var required: Bool { self == .settings || self == .quit }
    var defaultVisible: Bool { self != .keyboardCleaning && self != .captureStudio }
    func visible(in defaults: UserDefaults) -> Bool { required || (defaults.object(forKey: key) as? Bool ?? defaultVisible) }
    var visible: Bool { visible(in: .standard) }
}
