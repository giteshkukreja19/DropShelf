import Foundation
import XCTest
@testable import ShelfDemo

final class ShelfModuleLifecycleTests: XCTestCase {
    func testPreviewDemandOnlyForOpenOrBusyShelf() {
        let a = UUID(), b = UUID(), c = UUID()
        var demand = ShelfModuleLifecyclePolicy.PreviewDemand()
        XCTAssertFalse(demand.permits(a, tools: []))
        demand.open(a)
        XCTAssertTrue(demand.permits(a, tools: []))
        XCTAssertTrue(demand.permits(b, tools: [b]))
        XCTAssertFalse(demand.permits(c, tools: [b]))
        demand.close(a)
        XCTAssertFalse(demand.permits(a, tools: []))
        XCTAssertTrue(demand.permits(a, tools: [a]))
    }
    func testNoTimerWithoutFilesAndAdaptiveInterval() {
        XCTAssertNil(ShelfModuleLifecyclePolicy.sweepInterval(hasFiles: false, visible: true, constrained: false))
        XCTAssertEqual(ShelfModuleLifecyclePolicy.sweepInterval(hasFiles: true, visible: true, constrained: true), 10)
        XCTAssertEqual(ShelfModuleLifecyclePolicy.sweepInterval(hasFiles: true, visible: false, constrained: false), 60)
        XCTAssertEqual(ShelfModuleLifecyclePolicy.sweepInterval(hasFiles: true, visible: false, constrained: true), 120)
    }
    func testMonitoringRequiresOptInAndRule() {
        XCTAssertFalse(ShelfModuleLifecyclePolicy.monitorsEnabled(preference: true, enabledRuleCount: 0))
        XCTAssertFalse(ShelfModuleLifecyclePolicy.monitorsEnabled(preference: false, enabledRuleCount: 2))
        XCTAssertTrue(ShelfModuleLifecyclePolicy.monitorsEnabled(preference: true, enabledRuleCount: 1))
    }
    func testKeepActiveToolsAndVisibleShelves() {
        let a = UUID(), b = UUID(), c = UUID()
        XCTAssertEqual(ShelfModuleLifecyclePolicy.retainedShelves(visible: [a], tools: [b]), [a,b])
        XCTAssertFalse(ShelfModuleLifecyclePolicy.retainedShelves(visible: [a], tools: [b]).contains(c))
    }
    func testPendingPlaceholderAndDecodedPreviewRequireRegeneration() {
        XCTAssertTrue(ShelfModuleLifecyclePolicy.needsPreviewAfterRelease(hasImage: true, isIcon: true, pending: true))
        XCTAssertTrue(ShelfModuleLifecyclePolicy.needsPreviewAfterRelease(hasImage: true, isIcon: false, pending: false))
        XCTAssertTrue(ShelfModuleLifecyclePolicy.needsPreviewAfterRelease(hasImage: false, isIcon: true, pending: false))
        XCTAssertFalse(ShelfModuleLifecyclePolicy.needsPreviewAfterRelease(hasImage: true, isIcon: true, pending: false))
    }
}
