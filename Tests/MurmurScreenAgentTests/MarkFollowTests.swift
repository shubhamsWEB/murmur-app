import XCTest
@testable import MurmurScreenAgent

/// 27 Dec: outlines stayed where they were first drawn while the page moved on under them.
final class MarkFollowTests: XCTestCase {
    private func at(_ y: CGFloat) -> CGRect { CGRect(x: 100, y: y, width: 80, height: 20) }

    func testAMarkIsNotDrawnWhileItsThingMovesAndComesBackWhereItStopped() {
        var mark = MarkFollow(at(500))
        XCTAssertFalse(mark.look(at(500)), "still there: nothing to redraw")
        XCTAssertTrue(mark.look(at(460)))
        XCTAssertNil(mark.shown, "moving")
        mark.look(at(400))
        XCTAssertNil(mark.shown)
        mark.look(at(380))
        mark.look(at(380))
        XCTAssertNil(mark.shown)
        XCTAssertTrue(mark.look(at(380)))
        XCTAssertEqual(mark.shown, at(380))
    }

    func testOneThatLeavesTheViewGoesAndReturnsWithIt() {
        var mark = MarkFollow(at(500))
        XCTAssertTrue(mark.look(nil))
        XCTAssertNil(mark.shown)
        XCTAssertFalse(mark.look(nil))
        for _ in 0..<3 { mark.look(at(300)) }
        XCTAssertEqual(mark.shown, at(300))
    }

    func testAHairsBreadthIsNotAMove() {
        var mark = MarkFollow(at(500))
        XCTAssertFalse(mark.look(at(500.6)))
        XCTAssertNotNil(mark.shown)
    }
}
