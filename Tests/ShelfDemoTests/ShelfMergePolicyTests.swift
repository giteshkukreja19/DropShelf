import Foundation
import XCTest
@testable import ShelfDemo

final class ShelfMergePolicyTests: XCTestCase {
    func testMultipleSourcesKeepDuplicatesAndPinnedShelves() throws {
        let a = ShelfItem(type: .text, textContent: "A")
        let b = ShelfItem(type: .text, textContent: "B")
        let duplicate = ShelfItem(type: .text, textContent: "A")
        let c = ShelfItem(type: .text, textContent: "C")
        let target = Shelf(items: [a])
        let source = Shelf(items: [b])
        let mixed = Shelf(items: [duplicate])
        let pinned = Shelf(items: [c], pinned: true)
        let unrelated = Shelf()
        let result = try XCTUnwrap(ShelfMergePolicy.plan(shelves: [source, target, mixed, pinned, unrelated], sources: [source.id, mixed.id, pinned.id, target.id], destination: target.id, key: { $0.textContent ?? "" }))
        XCTAssertEqual(result.moved, 2)
        XCTAssertEqual(result.shelves.first(where: { $0.id == target.id })?.items.map(\.id), [a.id, b.id, c.id])
        XCTAssertNil(result.shelves.first(where: { $0.id == source.id }))
        XCTAssertEqual(result.shelves.first(where: { $0.id == mixed.id }), mixed)
        XCTAssertEqual(result.shelves.first(where: { $0.id == pinned.id })?.items.count, 0)
        XCTAssertEqual(result.shelves.first(where: { $0.id == unrelated.id }), unrelated)
        XCTAssertEqual(Set(result.before.map(\.id)), [source.id, target.id, pinned.id])
        XCTAssertEqual(Set(result.after.map(\.id)), [target.id, pinned.id])
    }
    func testDuplicateOnlyAndInvalidTargetAreNoOps() {
        let a = Shelf(items: [ShelfItem(type: .text, textContent: "A")])
        let b = Shelf(items: [ShelfItem(type: .text, textContent: "A")])
        XCTAssertNil(ShelfMergePolicy.plan(shelves: [a,b], sources: [a.id], destination: b.id, key: { $0.textContent ?? "" }))
        XCTAssertNil(ShelfMergePolicy.plan(shelves: [a,b], sources: [a.id], destination: UUID(), key: { $0.textContent ?? "" }))
    }
}
