// Tests for Privacy.swift (starling/privacy.py, Starling @ e369e3e, MIT): tests/test_privacy.py on decoded frames (the
// JPEG step is the client's codec), Pillow's inclusive, clipped rectangles, and the guard's hold-back clock.

import Foundation
import XCTest
@testable import StarlingBrain

final class PrivacyTests: XCTestCase {
    /// A 400x300 frame, black, with filled rectangles (inclusive, as ImageDraw draws them) of gray `level`.
    func frame(_ rects: [(Int, Int, Int, Int, UInt8)], w: Int = 400, h: Int = 300) -> STImage {
        var img = STImage.new("L", w, h, [0])
        for (x0, y0, x1, y1, level) in rects {
            for y in max(0, y0)...min(h - 1, y1) { for x in max(0, x0)...min(w - 1, x1) { img.pixels[y * w + x] = level } }
        }
        return img
    }

    var appOnly: STImage { frame([(250, 150, 380, 280, 255)]) }
    var wholeScreen: STImage { frame([(250, 150, 380, 280, 255), (0, 0, 200, 120, 92)]) }

    func testTargetAppOnlyPasses() throws {
        let box = STPrivacy.boxAround([(260, 160, 100, 20), (260, 240, 40, 20)], marginX: 20, marginY: 20)
        XCTAssertTrue(box == (240, 140, 380, 280))
        XCTAssertLessThan(try STPrivacy.litOutside(appOnly, box), 0.01)
        XCTAssertNoThrow(try STPrivacy.check(appOnly, box))
    }

    func testOtherAppsInFrameFail() throws {
        let box = STPrivacy.boxAround([(260, 160, 100, 20)], marginX: 20, marginY: 20)
        XCTAssertThrowsError(try STPrivacy.check(wholeScreen, box)) {
            XCTAssertTrue("\($0)".hasPrefix("frame shows content outside the target app ("))
            XCTAssertTrue("\($0)".hasSuffix(" lit); refusing to continue"))
        }
    }

    func testLitOutsideShareUsesOnlyPixelsOutsideTheBox() throws {
        // 10x10, the left half lit; a box over the left half: nothing lit outside it.
        var img = STImage.new("L", 10, 10, [0])
        for y in 0..<10 { for x in 0..<5 { img.pixels[y * 10 + x] = 200 } }
        XCTAssertEqual(try STPrivacy.litOutside(img, (0, 0, 4, 9)), 0.0)
        XCTAssertEqual(try STPrivacy.litOutside(img, (5, 0, 9, 9)), 1.0)
        XCTAssertEqual(try STPrivacy.litOutside(img, (-5, -5, 2, 20)), 20.0 / 70.0)  // clipped: 3 columns inside
        XCTAssertThrowsError(try STPrivacy.litOutside(img, (5, 0, 4, 9)))
        // Level 24 is not lit, 25 is.
        XCTAssertEqual(try STPrivacy.litOutside(STImage.new("L", 2, 1, [24]), (0, 0, -1 + 1, 0)), 0.0)
        XCTAssertEqual(try STPrivacy.litOutside(STImage.new("L", 2, 1, [25]), (0, 0, 0, 0)), 1.0)
    }

    func testFrameGuardChecksWindowRectsAndFailsClosed() {
        let g = FrameGuard([[250, 150, 130, 130]])
        XCTAssertTrue(g.check(appOnly))
        XCTAssertFalse(g.check(wholeScreen))
        XCTAssertEqual(g.passed, 1)
        XCTAssertEqual(g.blocked, 1)
        XCTAssertNotNil(g.tripped)
        XCTAssertTrue(g.tripped!.hasPrefix("400x300 frame "))
        XCTAssertFalse(g.check(appOnly))  // tripped: every later frame is refused too
        XCTAssertFalse(FrameGuard([]).check(appOnly))  // no window rects: nothing passes
    }

    func testFrameGuardDropsNewSizesUntilItLearnsTheirRects() {
        let g = FrameGuard([[250, 150, 130, 130]], size: (400, 300))
        let small = frame([(10, 10, 50, 50, 255)], w: 200, h: 150)
        XCTAssertFalse(g.check(small))
        XCTAssertEqual(g.unknown, FrameGuard.Size(200, 150))
        XCTAssertNil(g.tripped)
        g.learn((200, 150), [[0, 0, 100, 100]])
        XCTAssertNil(g.unknown)
        XCTAssertTrue(g.check(small))
        XCTAssertTrue(g.check(appOnly))
    }

    func testFramesHeldOverTwoSecondsTripTheGuard() {
        var now = 100.0
        let g = FrameGuard([[0, 0, 10, 10]], size: (400, 300))
        g.monotonic = { now }
        let other = frame([], w: 300, h: 200)
        XCTAssertFalse(g.check(other))
        now += 1.0
        XCTAssertFalse(g.check(other))
        XCTAssertNil(g.tripped)
        XCTAssertFalse(g.heldTooLong())
        now += 1.5
        XCTAssertTrue(g.heldTooLong())
        XCTAssertEqual(g.tripped, "frames held (unknown size) for over 2 s")
        let g2 = FrameGuard([[0, 0, 10, 10]], size: (400, 300))
        g2.monotonic = { now }
        XCTAssertFalse(g2.check(other))
        now += 2.5
        XCTAssertFalse(g2.check(other))
        XCTAssertEqual(g2.tripped, "frames held (unknown size 300x200) for over 2 s")
    }

    func testAPassingFrameResetsTheHeldStreak() {
        var now = 0.0
        let g = FrameGuard([[250, 150, 130, 130]], size: (400, 300))
        g.monotonic = { now }
        let other = frame([], w: 300, h: 200)
        XCTAssertFalse(g.check(other))
        now = 1.5
        XCTAssertTrue(g.check(appOnly))
        now = 3.0
        XCTAssertFalse(g.check(other))
        XCTAssertNil(g.tripped)
        XCTAssertEqual(g.log.count, 3)
    }

    func testRectsAreFiltered() {
        XCTAssertEqual(STPrivacy.rects([[1, 2, 3, 4], [1, 2, 0, 4], [1, 2, 3], "x", [1.9, 2.5, 3.1, 4.0]]),
                       [[1, 2, 3, 4], [1, 2, 3, 4]])
    }
}
