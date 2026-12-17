// Tests for Act/Executor.swift, the port of starling/act/executor.py (Starling @ e369e3e, MIT): the recorded scenarios
// (docs/starling-port/recorders/act_executor.py) and tests/test_act.py's executor tests (kill switch during typing,
// a failing backend, dry run). Nothing is posted to the OS: DryRunBackend records.

import Foundation
import XCTest
@testable import StarlingBrain

final class ActExecutorTests: XCTestCase {
    // The assistant's name is process-wide: another suite (Murmur's own) may have set it.
    override func setUp() { STBrand.name = "" }

    func event(_ d: STPyJSON) -> OSEvent {
        OSEvent(d["kind"]!.string!, d["x"]?.number, d["y"]?.number, button: d["button"]!.string!,
                clickState: d["click_state"]!.int!, keycode: d["keycode"]?.int, key: d["key"]?.string,
                flags: d["flags"]!.int!, text: d["text"]?.string, dx: d["dx"]!.int!, dy: d["dy"]!.int!, ms: d["ms"]!.int!)
    }

    func frame(_ spec: STPyJSON?) -> Frame? {
        guard let spec, !spec.isNull else { return nil }
        var display: DisplayGeometry? = nil
        if let d = spec["display"]?.object {
            display = DisplayGeometry(displayId: d["display_id"]!.int!, x: d["x"]!.number!, y: d["y"]!.number!,
                                      widthPt: d["width_pt"]!.number!, heightPt: d["height_pt"]!.number!,
                                      scale: d["scale"]!.number!, isMain: d["is_main"]!.bool!)
        }
        return Frame(Data(), spec["width"]!.int!, spec["height"]!.int!, 0.0, display: display)
    }

    func pair(_ p: (Double, Double)?) -> STPyJSON { p.map { .array([.float($0.0), .float($0.1)]) } ?? .null }

    func testScenarios() async throws {
        let f = try FoundationsFixtures.load("act_executor")
        for s in f["scenarios"]!.array! {
            let name = s["name"]!.string!
            let backend = DryRunBackend()
            let ks = KillSwitch()
            let x = Executor(backend, SessionClock(), ks, live: s["live"]!.bool!)
            let fr = frame(s["frame"])
            for row in s["steps"]!.array! {
                let step = row["step"]!.string!
                let label = "\(name): \(step)"
                let before = backend.posted.count
                if step == "release_all" {
                    XCTAssertEqual(x.releaseAll(), row["released"]!.array!.map(event), label)
                } else if step == "stop" {
                    ks.trigger("test")
                } else {
                    let c = row["command"]!
                    let cmd = Command(c["verb"]!.string!, c["args"]!.object!, c["raw"]!.string!)
                    let res = try await x.execute(cmd, fr)
                    let want = row["result"]!
                    XCTAssertEqual(res.events, want["events"]!.array!.map(event), label)
                    XCTAssertEqual(res.error, want["error"]?.string, label)
                    XCTAssertEqual(res.injected, want["injected"]!.bool!, label)
                    XCTAssertEqual(res.postedT != nil, want["posted"]!.bool!, label)
                }
                XCTAssertEqual(Array(backend.posted[before...]), row["posted"]!.array!.map(event), label)
                let st = row["state"]!
                XCTAssertEqual(x.held.keys, FoundationsFixtures.strings(st["keys"]), label)
                XCTAssertEqual(x.held.button, st["button"]?.string, label)
                XCTAssertEqual(pair(x.pointer), st["pointer"]!, label)
                XCTAssertEqual(pair(x.pressedAt), st["pressed_at"]!, label)
            }
        }
    }

    // tests/test_act.py

    func cmd(_ verb: String, _ args: STPyDict, _ raw: String = "") -> Command { Command(verb, args, raw) }

    func testFailedChordReleasesOnlyPostedKeys() async {
        final class Failing: DryRunBackend, @unchecked Sendable {
            struct Unavailable: Error {}
            override func post(_ event: OSEvent) throws {
                if event.key == "a" { throw Unavailable() }
                try super.post(event)
            }
        }
        let backend = Failing()
        let executor = Executor(backend, SessionClock())
        do {
            _ = try await executor.execute(cmd("press", ["keys": ["cmd", "a"]], "press cmd+a"), nil)
            XCTFail("the backend's error is raised")
        } catch {}
        XCTAssertEqual(backend.posted.map { "\($0.kind) \($0.key ?? "")" }, ["key_down cmd", "key_up cmd"])
        XCTAssertTrue(executor.held.keys.isEmpty)
    }

    func testLiveTypingHonoursAStopEvenDuringTheLastChunk() async throws {
        for (size, stopAt) in [(7, 1), (45, 1), (45, 3)] {
            let ks = KillSwitch()
            final class StopDuringTyping: DryRunBackend, @unchecked Sendable {
                var chunks = 0
                var stopAt = 0
                var ks: KillSwitch?
                override func post(_ event: OSEvent) throws {
                    try super.post(event)
                    if event.kind == "unicode" {
                        chunks += 1
                        if chunks == stopAt { ks?.trigger("stop") }
                    }
                }
            }
            let backend = StopDuringTyping()
            backend.stopAt = stopAt
            backend.ks = ks
            let executor = Executor(backend, SessionClock(), ks, live: true)
            _ = try await executor.execute(cmd("hold", ["key": "shift"], "hold shift"), nil)
            let text = String(repeating: "x", count: size)
            let result = try await executor.execute(cmd("type", ["text": .string(text)]), nil)
            XCTAssertEqual(result.error, "stopped by kill switch")
            XCTAssertFalse(result.injected)
            XCTAssertEqual(backend.posted.map(\.kind), ["key_down"] + Array(repeating: "unicode", count: stopAt) + ["key_up"])
            XCTAssertEqual(result.events, Array(backend.posted[1..<(backend.posted.count - 1)]))
            XCTAssertEqual(result.events.compactMap(\.text).joined(), String(repeating: "x", count: min(size, 20 * stopAt)))
            XCTAssertEqual(backend.posted.last?.key, "shift")
            XCTAssertTrue(executor.held.keys.isEmpty)
        }
    }

    func testLiveTypingStopsOnUserInput() async throws {
        final class Counting: DryRunBackend, @unchecked Sendable {
            var userEvents = 0
            override func post(_ event: OSEvent) throws {
                try super.post(event)
                if event.kind == "unicode" && posted.count == 2 { userEvents += 1 }  // the user types during chunk 2
            }
        }
        let backend = Counting()
        let executor = Executor(backend, SessionClock(), live: true)
        executor.userEventCount = { backend.userEvents }
        let text = String(repeating: "a", count: 20) + String(repeating: "b", count: 20) + "last"
        let result = try await executor.execute(cmd("type", ["text": .string(text)]), nil)
        XCTAssertEqual(result.error, "typing interrupted by user input")
        XCTAssertEqual(backend.posted.compactMap(\.text), [String(repeating: "a", count: 20), String(repeating: "b", count: 20)])
    }

    func testLiveTypingIgnoresEarlierInput() async throws {
        let backend = DryRunBackend()
        let executor = Executor(backend, SessionClock(), live: true)
        var earlier = 1
        executor.userEventCount = { earlier }
        earlier = 1
        let text = String(repeating: "a", count: 20) + String(repeating: "b", count: 20) + "last"
        let result = try await executor.execute(cmd("type", ["text": .string(text)]), nil)
        XCTAssertNil(result.error)
        XCTAssertTrue(result.injected)
        XCTAssertEqual(backend.posted.compactMap(\.text),
                       [String(repeating: "a", count: 20), String(repeating: "b", count: 20), "last"])
    }

    func testExecutorDryRunRecordsAndHonoursKillswitch() async throws {
        let ks = KillSwitch()
        let backend = DryRunBackend()
        let ex = Executor(backend, SessionClock(), ks, live: false)
        let frame = Frame(Data(), 1280, 831, 0.0, display: DisplayGeometry(1, 0, 0, 1512, 982))
        var r = try await ex.execute(cmd("click", ["x": 10, "y": 10]), frame)
        XCTAssertNil(r.error)
        XCTAssertFalse(r.injected)
        XCTAssertEqual(backend.posted.count, 3)
        r = try await ex.execute(cmd("say", ["text": "hi"]), frame)
        XCTAssertEqual(r.events, [])
        ks.trigger("test")
        r = try await ex.execute(cmd("click", ["x": 10, "y": 10]), frame)
        XCTAssertEqual(r.error, "stopped by kill switch")
    }

    // tests/test_let_go_where_pressed.py, at the executor: a held button is let go where it went down.

    func testReleaseAllLetsGoWhereTheButtonWentDown() async throws {
        let backend = DryRunBackend()
        let ex = Executor(backend, SessionClock(), live: true)
        let frame = Frame(Data(), 1280, 831, 0.0, display: DisplayGeometry(1, 0, 0, 1512, 982))
        _ = try await ex.execute(cmd("move", ["x": 10, "y": 72]), frame)
        _ = try await ex.execute(cmd("hold", ["key": "mouse", "button": "left"]), frame)
        _ = try await ex.execute(cmd("move", ["x": 70, "y": 74]), frame)
        let down = ex.pressedAt!
        let evs = ex.releaseAll()
        XCTAssertEqual(evs.map(\.kind), ["mouse_drag", "mouse_up"])
        XCTAssertTrue(evs[1].x == down.0 && evs[1].y == down.1)
        XCTAssertNil(ex.held.button)
        XCTAssertTrue(ex.pointer! == down)
    }
}
