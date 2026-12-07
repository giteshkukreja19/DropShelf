import XCTest
@testable import ShelfDemo

final class ShelfSelectionPolicyTests: XCTestCase {
    func testClickToggleRangeAndReveal() {
        let ordered = [1, 2, 3, 4]
        let first = ShelfSelectionPolicy.click(2, ordered: ordered, selected: [], anchor: nil, extending: false)
        XCTAssertEqual(first.0, [2])
        let second = ShelfSelectionPolicy.click(4, ordered: ordered, selected: first.0, anchor: first.1, extending: true)
        XCTAssertEqual(second.0, [2, 3, 4])
        let third = ShelfSelectionPolicy.click(3, ordered: ordered, selected: second.0, anchor: second.1, extending: false)
        XCTAssertEqual(third.0, [2, 4])
        XCTAssertEqual(ShelfSelectionPolicy.targets(ordered: ordered, selected: third.0), [2, 4])
        XCTAssertEqual(ShelfSelectionPolicy.targets(ordered: ordered, selected: []), ordered)
        XCTAssertEqual(ShelfSelectionPolicy.click(2, ordered: ordered, selected: [2, 99], anchor: nil, extending: false).0, [])
    }
    func testAdaptiveHeightWithSearchDisabled() {
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveHeight(width: 380, count: 2, isList: false, maximum: 560, showsSearch: false), 226)
        XCTAssertEqual(ShelfExpandedGeometry.adaptiveHeight(width: 380, count: 4, isList: false, maximum: 560, showsSearch: false), 358)
    }
}
