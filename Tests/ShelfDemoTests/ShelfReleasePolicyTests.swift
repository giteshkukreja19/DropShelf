import XCTest
@testable import ShelfDemo

final class ShelfReleasePolicyTests: XCTestCase {
    func testPublicPolicyOverridesSavedPreferences() throws {
        let name = "ReleasePolicy-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "shelf.notchIsland.enabled")
        defaults.set(true, forKey: ShelfImageEditorPreferences.enabledKey)
        defaults.set(true, forKey: InstantActionKind.imageEditor.key(.image))
        XCTAssertFalse(ShelfReleasePolicy.dynamicIsland)
        XCTAssertFalse(ShelfReleasePolicy.videoEditor)
        XCTAssertFalse(ShelfReleasePolicy.imageEditor)
        XCTAssertFalse(ShelfReleasePolicy.islandEnabled(defaults))
        XCTAssertFalse(ShelfImageEditorPreferences.enabled(defaults))
        XCTAssertFalse(InstantActionSelection.selected(.image, defaults: defaults).contains(.imageEditor))
    }
}
