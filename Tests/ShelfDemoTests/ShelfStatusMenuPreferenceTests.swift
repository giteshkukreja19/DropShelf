import XCTest
@testable import ShelfDemo

final class ShelfStatusMenuPreferenceTests: XCTestCase {
    func testVisibilityAndExistingKeys() throws {
        let suite = "DropShelf.menu.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let all = ShelfStatusMenuPreference.allCases
        XCTAssertEqual(all.count, 13)
        XCTAssertEqual(Set(all.map(\.key)).count, all.count)
        for item in all {
            XCTAssertEqual(item.visible(in: defaults), item.defaultVisible)
            defaults.set(false, forKey: item.key)
            XCTAssertEqual(item.visible(in: defaults), item.required)
            defaults.set(true, forKey: item.key)
            XCTAssertTrue(item.visible(in: defaults))
        }
        XCTAssertEqual(ShelfStatusMenuPreference.keyboardCleaning.key, "keyboardCleaning.pin")
        XCTAssertEqual(ShelfStatusMenuPreference.captureStudio.key, "recorder.enabled")
        XCTAssertEqual(ShelfStatusMenuPreference.favourites.key, "favouriteItems.menuBar")
    }
}
