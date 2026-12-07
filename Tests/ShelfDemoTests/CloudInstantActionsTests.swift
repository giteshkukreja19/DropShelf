import XCTest
@testable import ShelfDemo

final class CloudInstantActionsTests: XCTestCase {
    func testCloudActionsAreOptInAndAvailableForAllCategories() {
        for category in InstantActionCategory.allCases {
            XCTAssertTrue(category.actions.contains(.googleDriveLink))
            XCTAssertTrue(category.actions.contains(.iCloudUpload))
        }
        XCTAssertFalse(InstantActionKind.googleDriveLink.defaultEnabled)
        XCTAssertFalse(InstantActionKind.iCloudUpload.defaultEnabled)
    }
    func testCleanerIsOptInAndGeneralOnly() {
        XCTAssertTrue(InstantActionCategory.general.actions.contains(.cleanApplication))
        XCTAssertFalse(InstantActionCategory.pdf.actions.contains(.cleanApplication))
        XCTAssertFalse(InstantActionCategory.image.actions.contains(.cleanApplication))
        XCTAssertFalse(InstantActionKind.cleanApplication.defaultEnabled)
    }

}
