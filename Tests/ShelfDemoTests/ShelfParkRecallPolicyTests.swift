import XCTest
@testable import ShelfDemo

final class ShelfParkRecallPolicyTests: XCTestCase {
    func testOriginalGlideDuration() {
        XCTAssertEqual(ShelfParkRecallPolicy.moveDuration(distance: 0), 0.26, accuracy: 0.001)
        XCTAssertEqual(ShelfParkRecallPolicy.moveDuration(distance: 540), 0.46, accuracy: 0.001)
        XCTAssertEqual(ShelfParkRecallPolicy.moveDuration(distance: 1500), 0.55, accuracy: 0.001)
    }
    func testReturnWaitsForAnimationAndDrop() {
        for moving in [false, true] {
            for mouseDown in [false, true] {
                for dropTarget in [false, true] {
                    XCTAssertEqual(ShelfParkRecallPolicy.canReturn(moving: moving, mouseDown: mouseDown, dropTarget: dropTarget), !moving && !mouseDown && !dropTarget)
                }
            }
        }
    }
    func testFrameTolerance() {
        let target = CGRect(x: 200, y: 300, width: 200, height: 200)
        XCTAssertTrue(ShelfParkRecallPolicy.framesMatch(target, target.offsetBy(dx: 0.5, dy: -0.5)))
        XCTAssertFalse(ShelfParkRecallPolicy.framesMatch(target, target.offsetBy(dx: 20, dy: 0)))
    }
    func testMostRecentEligibleShelf() {
        let a = UUID(), b = UUID(), c = UUID()
        XCTAssertEqual(ShelfParkRecallPolicy.candidate(order: [a,b,c], eligible: [a,b]), b)
        XCTAssertNil(ShelfParkRecallPolicy.candidate(order: [a,b,c], eligible: []))
    }
    func testReturnExactHomeAcrossDisplays() {
        let home = CGRect(x: -300, y: 600, width: 200, height: 200)
        let recalled = CGRect(x: 400, y: 200, width: 200, height: 200)
        let session = ShelfParkRecallPolicy.Session(id: UUID(), home: home, recalled: recalled)
        XCTAssertEqual(ShelfParkRecallPolicy.returnOrigin(session, screens: [CGRect(x: -1200,y: 0,width: 1200,height: 900),CGRect(x: 0,y: 0,width: 1200,height: 900)]), home.origin)
        XCTAssertTrue(ShelfParkRecallPolicy.unchanged(session, current: recalled))
        XCTAssertFalse(ShelfParkRecallPolicy.unchanged(session, current: recalled.offsetBy(dx: 20,dy: 0)))
        XCTAssertFalse(ShelfParkRecallPolicy.unchanged(session, current: recalled.insetBy(dx: -10,dy: -10)))
    }
    func testRemovedDisplayFallback() {
        let session = ShelfParkRecallPolicy.Session(id: UUID(), home: CGRect(x: -300,y: 600,width: 200,height: 200), recalled: CGRect(x: 400,y: 200,width: 200,height: 200))
        let screen = CGRect(x: 0,y: 0,width: 1000,height: 700)
        let origin = ShelfParkRecallPolicy.returnOrigin(session, screens: [screen])
        XCTAssertTrue(screen.contains(CGRect(origin: origin,size: session.recalled.size)))
        XCTAssertEqual(ShelfParkRecallPolicy.returnOrigin(session, screens: []), session.recalled.origin)
    }
}
