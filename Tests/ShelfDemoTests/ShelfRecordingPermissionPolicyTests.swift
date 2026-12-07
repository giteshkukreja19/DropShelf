import XCTest
@testable import ShelfDemo

final class ShelfRecordingPermissionPolicyTests: XCTestCase {
    func testPermissionDenialRequiresMatchingDomainAndCode() {
        let domain = "com.apple.ScreenCaptureKit.SCStreamErrorDomain"
        XCTAssertTrue(ShelfRecordingStartupPolicy.isScreenPermissionDenied(domain: domain, code: -3801))
        XCTAssertFalse(ShelfRecordingStartupPolicy.isScreenPermissionDenied(domain: domain, code: -3802))
        XCTAssertFalse(ShelfRecordingStartupPolicy.isScreenPermissionDenied(domain: "other", code: -3801))
    }
}
