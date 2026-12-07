import XCTest
import Security
@testable import ShelfDemo

final class ShelfCloudKeychainTests: XCTestCase {
    @MainActor func testSilentReadRestoresInteractionAfterDenial() {
        var enabled = true
        let result = ShelfCloudKeychain.withInteraction(interactive: false, readState: { (errSecSuccess, enabled) }, setState: { enabled = $0; return errSecSuccess }, operation: {
            XCTAssertFalse(enabled)
            return errSecInteractionNotAllowed
        })
        XCTAssertEqual(result, errSecInteractionNotAllowed)
        XCTAssertTrue(enabled)
    }
    @MainActor func testSilentReadFailsClosedIfSuppressionFails() {
        let result = ShelfCloudKeychain.withInteraction(interactive: false, readState: { (errSecSuccess, true) }, setState: { _ in errSecAuthFailed }, operation: {
            XCTFail("Must not access Keychain if suppression fails")
            return errSecSuccess
        })
        XCTAssertEqual(result, errSecAuthFailed)
    }
    @MainActor func testExplicitAuthorizationDoesNotChangeInteraction() {
        let result = ShelfCloudKeychain.withInteraction(interactive: true, readState: { XCTFail("Unexpected read"); return (errSecSuccess, true) }, setState: { _ in XCTFail("Unexpected write"); return errSecSuccess }, operation: { errSecSuccess })
        XCTAssertEqual(result, errSecSuccess)
    }
}
