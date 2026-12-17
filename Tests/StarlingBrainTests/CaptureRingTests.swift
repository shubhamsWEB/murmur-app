// Tests for Capture/Ring.swift (starling/capture/ring.py, Starling @ e369e3e, MIT): the Python's ring tests
// (tests/test_safety_tasks_capture.py, test_frame_notifications.py, test_settle_race.py) in Swift concurrency.

import Foundation
import XCTest
@testable import StarlingBrain

final class CaptureRingTests: XCTestCase {
    func frame(_ t: Double, changed: Bool = true, captured: STPyJSON? = nil) -> Frame {
        Frame(Data(), 1, 1, t, changed: changed, meta: captured.map { ["captured": $0] } ?? [:])
    }

    func testRingWaitForChange() async {
        let ring = FrameRing(4)
        ring.push(frame(1.0))
        let none = await ring.waitChangeAfter(1.0, timeout: 0.05)
        XCTAssertNil(none)
        Task {
            try? await Task.sleep(nanoseconds: 30_000_000)
            ring.push(self.frame(2.0))
        }
        let f = await ring.waitChangeAfter(1.0, timeout: 1.0)
        XCTAssertEqual(f?.t, 2.0)
        XCTAssertEqual(f?.seq, 2)
    }

    func testDefaultWaitWakesOnPush() async {
        let ring = FrameRing()
        let fr = frame(1)
        let start = Date()
        async let reader = ring.waitFirst(timeout: 60)
        try? await Task.sleep(nanoseconds: 10_000_000)
        ring.push(fr)
        let got = await reader
        XCTAssertTrue(got === fr)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        let again = await ring.waitFirst(timeout: 0)
        XCTAssertTrue(again === fr)
    }

    func testAThreadWakesReadersAndEachRechecksItsPredicate() async {
        let ring = FrameRing()
        async let first = ring.waitFirst(timeout: 60)
        async let change = ring.waitFor({ $0.changed }, timeout: 60)
        try? await Task.sleep(nanoseconds: 10_000_000)
        let heartbeat = frame(1, changed: false)
        DispatchQueue.global().async { ring.push(heartbeat) }
        let a = await first
        XCTAssertTrue(a === heartbeat)
        let new = frame(2)
        DispatchQueue.global().async { ring.push(new) }
        let b = await change
        XCTAssertTrue(b === new)
        XCTAssertEqual(ring.changes, 1)
    }

    func testCancelAndTimeoutDetachWaiters() async {
        let ring = FrameRing()
        let none = await ring.waitFirst(timeout: 0.01)
        XCTAssertNil(none)
        let pending = Task { await ring.waitFirst() }
        try? await Task.sleep(nanoseconds: 10_000_000)
        pending.cancel()
        let cancelled = await pending.value
        XCTAssertNil(cancelled)  // the Python raises CancelledError; here the cancelled reader gets nil at once
        let zero = await ring.waitFirst(timeout: 0)
        XCTAssertNil(zero)
        ring.push(frame(1))  // no stale reader to wake
    }

    func testExplicitPollRechecksAPredicateThatChangesWithoutAPush() async {
        let ring = FrameRing()
        let fr = ring.push(frame(1))
        let ready = Date().addingTimeInterval(0.02)
        let got = await ring.waitFor({ _ in Date() >= ready }, timeout: 1, poll: 0.001)
        XCTAssertTrue(got === fr)
    }

    func testNotifyWakesAReaderWhoseFrameChangedInPlace() async {
        let ring = FrameRing()
        let fr = ring.push(frame(1))
        async let reader = ring.waitFor({ $0.meta["captured"] == .float(2.0) }, timeout: 60)
        try? await Task.sleep(nanoseconds: 20_000_000)
        fr.meta["captured"] = .float(2.0)
        ring.notify()
        let got = await reader
        XCTAssertTrue(got === fr)
    }

    func testLatestNewestAndChangedAfter() {
        let ring = FrameRing(3)
        for t in 1...5 { ring.push(frame(Double(t), changed: t % 2 == 1)) }
        XCTAssertEqual(ring.latest(2).map(\.t), [4, 5])
        XCTAssertEqual(ring.latest(10).map(\.t), [3, 4, 5])
        XCTAssertEqual(ring.latest(0).count, 0)
        XCTAssertEqual(ring.newest()?.seq, 5)
        XCTAssertEqual(ring.seq, 5)
        XCTAssertEqual(ring.changedAfter(3)?.t, 5)
        XCTAssertNil(ring.changedAfter(5))
        XCTAssertEqual(ring.lastChangedT, 5)
        XCTAssertEqual(ring.changes, 3)
        ring.push(frame(6), seq: 42)
        XCTAssertEqual(ring.seq, 42)
        XCTAssertEqual(ring.push(frame(7)).seq, 43)
    }

    // tests/test_settle_race.py

    func testShowsAfterRules() {
        let ackT = 10.0, at = 1.5
        XCTAssertTrue(STCaptureRing.showsAfter(frame(9.9, captured: .float(1.6)), ackT, at))
        XCTAssertFalse(STCaptureRing.showsAfter(frame(10.5, captured: .float(1.4)), ackT, at))
        XCTAssertTrue(STCaptureRing.showsAfter(frame(10.5), ackT, at))
        XCTAssertFalse(STCaptureRing.showsAfter(frame(9.9), ackT, at))
        XCTAssertFalse(STCaptureRing.showsAfter(frame(9.9, captured: .float(1.6)), ackT, nil))
        XCTAssertFalse(STCaptureRing.showsAfter(frame(9.9, captured: .bool(true)), ackT, at))
        XCTAssertTrue(STCaptureRing.showsAfter(frame(9.9, captured: .int(2)), ackT, at))
    }

    func testRingWaitsByCaptureTime() async {
        let ring = FrameRing(4)
        ring.push(frame(9.9, captured: .float(1.6)))
        let f = await ring.waitChangeAfter(10.0, timeout: 0.05, clientT: 1.5)
        XCTAssertEqual(f?.seq, 1)
        let none = await ring.waitChangeAfter(10.0, timeout: 0.05)
        XCTAssertNil(none)
    }
}
