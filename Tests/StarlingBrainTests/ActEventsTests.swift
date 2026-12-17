// Tests for Act/Events.swift, the port of starling/act/events.py (Starling @ e369e3e, MIT): the recorded fixture
// (docs/starling-port/recorders/act.py: commands as parse_line made them, held state before and after, every event
// field and describe()) and tests/test_act.py's planning tests.

import Foundation
import XCTest
@testable import StarlingBrain

final class ActEventsTests: XCTestCase {
    func event(_ d: STPyJSON) -> OSEvent {
        OSEvent(d["kind"]!.string!, d["x"]?.number, d["y"]?.number, button: d["button"]!.string!,
                clickState: d["click_state"]!.int!, keycode: d["keycode"]?.int, key: d["key"]?.string,
                flags: d["flags"]!.int!, text: d["text"]?.string, dx: d["dx"]!.int!, dy: d["dy"]!.int!, ms: d["ms"]!.int!)
    }

    func held(_ d: STPyJSON) -> HeldState {
        HeldState(keys: FoundationsFixtures.strings(d["keys"]), button: d["button"]?.string)
    }

    func args(_ d: STPyJSON) -> [String: STPyJSON] {
        var out: [String: STPyJSON] = [:]
        for (k, v) in d.object ?? STPyDict() { out[k] = v }
        return out
    }

    let retina = Mapping(shotW: 1280, shotH: 831, originX: 0, originY: 0, widthPt: 1512, heightPt: 982)

    func testFixture() throws {
        let f = try FoundationsFixtures.load("act_events")
        var n = 0
        for c in f["cases"]!.array! {
            let label = FoundationsFixtures.label(c)
            let h = held(c["held"]!)
            do {
                let evs = try STActEvents.planEvents(verb: c["verb"]!.string!, args: args(c["args"]!),
                                                     mapping: c["mapping"]!.bool! ? retina : nil, held: h)
                let want = c["out"]!["events"]?.array
                XCTAssertNotNil(want, label)
                XCTAssertEqual(evs, (want ?? []).map(event), label)
                XCTAssertEqual(evs.map { $0.describe() }, (want ?? []).map { $0["describe"]!.string! }, label)
            } catch {
                XCTAssertEqual("\(error)", c["out"]!["error"]?.string, label)
            }
            XCTAssertEqual(h, held(c["held_after"]!), label)
            XCTAssertEqual(h.describe(), c["held_describe"]!.string!, label)
            XCTAssertEqual(h.flags, c["held_flags"]!.int!, label)
            n += 1
        }
        XCTAssertGreaterThan(n, 80)
        for c in f["release_all"]!.array! {
            let h = held(c["held"]!)
            XCTAssertEqual(STActEvents.releaseAll(h), c["out"]!.array!.map(event))
            XCTAssertEqual(h, held(c["held_after"]!))
        }
        for d in f["describe"]!.array! {
            XCTAssertEqual(event(d).describe(), d["describe"]!.string!)
        }
    }

    /// foundations-rust's sweeps (act_events_sweeps.json): sequences planned against one held state.
    func testSweepsFixture() throws {
        let f = try FoundationsFixtures.load("act_events_sweeps")
        XCTAssertEqual(f["scroll_px_per_line"]?.int, STActEvents.scrollPxPerLine)
        XCTAssertEqual(f["type_chunk"]?.int, STActEvents.typeChunk)
        var n = 0
        for c in f["cases"]!.array! {
            let name = c["name"]!.string!
            var mapping: Mapping? = nil
            if let m = c["mapping"]?.object {
                mapping = Mapping(shotW: m["shot_w"]!.int!, shotH: m["shot_h"]!.int!, originX: m["origin_x"]!.number!,
                                  originY: m["origin_y"]!.number!, widthPt: m["width_pt"]!.number!,
                                  heightPt: m["height_pt"]!.number!, displayId: m["display_id"]!.int!)
            }
            let h = held(c["start"]!)
            for step in c["steps"]!.array! {
                let cmd = step["command"]!
                let command = Command(cmd["verb"]!.string!, cmd["args"]!.object!, cmd["raw"]!.string!, cmd["index"]?.int ?? 0)
                let label = "\(name): \(command.raw)"
                do {
                    let evs = try STActEvents.planEvents(command, mapping, h)
                    let want = step["events"]?.array
                    XCTAssertNotNil(want, label)
                    XCTAssertEqual(evs, (want ?? []).map(event), label)
                    XCTAssertEqual(evs.map { $0.describe() }, (want ?? []).map { $0["describe"]!.string! }, label)
                } catch {
                    XCTAssertEqual("\(error)", step["error"]?.string, label)
                }
                let hs = step["held"]!
                XCTAssertEqual(h, held(hs), label)
                XCTAssertEqual(h.describe(), hs["describe"]!.string!, label)
                XCTAssertEqual(h.flags, hs["flags"]!.int!, label)
                n += 1
            }
            XCTAssertEqual(STActEvents.releaseAll(h), c["release_all"]!.array!.map(event), name)
            XCTAssertEqual(h, held(c["held_end"]!), name)
        }
        XCTAssertGreaterThan(n, 100)
        for d in f["describe"]!.array! {
            XCTAssertEqual(event(d["event"]!).describe(), d["describe"]!.string!)
        }
    }

    // tests/test_act.py

    func plan(_ verb: String, _ args: [String: STPyJSON], _ held: HeldState = HeldState()) -> [OSEvent] {
        (try? STActEvents.planEvents(verb: verb, args: args, mapping: retina, held: held)) ?? []
    }

    func testClickDoubleAndButtons() {
        let evs = plan("click", ["x": 100, "y": 100, "button": "right", "count": 2])
        XCTAssertEqual(evs.map(\.kind), ["mouse_move", "mouse_down", "mouse_up", "mouse_down", "mouse_up"])
        XCTAssertEqual(evs[3].clickState, 2)
        XCTAssertEqual(evs[1].button, "right")
        XCTAssertEqual(plan("double", ["x": 1, "y": 1]).filter { $0.kind == "mouse_down" }.map(\.clickState), [1, 2])
    }

    func testPressComboFlagsAndOrder() {
        let evs = plan("press", ["keys": ["cmd", "shift", "t"]])
        XCTAssertEqual(evs.map { "\($0.kind) \($0.key!)" },
                       ["key_down cmd", "key_down shift", "key_down t", "key_up t", "key_up shift", "key_up cmd"])
        XCTAssertEqual(evs[2].flags, STActKeys.modifierFlags["cmd"]! | STActKeys.modifierFlags["shift"]!)
        XCTAssertEqual(evs[2].keycode, STActKeys.keyCodes["t"])
        XCTAssertEqual(evs.last!.flags, 0)
    }

    func testHoldAppliesFlagsToClicksAndReleaseAll() {
        let held = HeldState()
        XCTAssertEqual(plan("hold", ["key": "cmd"], held)[0].kind, "key_down")
        XCTAssertEqual(plan("hold", ["key": "cmd"], held), [])
        XCTAssertTrue(plan("click", ["x": 10, "y": 10], held).allSatisfy { $0.flags == STActKeys.modifierFlags["cmd"]! })
        XCTAssertEqual(held.describe(), "cmd")
        XCTAssertEqual(STActEvents.releaseAll(held).map { "\($0.kind) \($0.key!)" }, ["key_up cmd"])
        XCTAssertEqual(held.describe(), "none")
    }

    func testTypeChunksAndScrollDirection() {
        XCTAssertEqual(plan("type", ["text": .string(String(repeating: "x", count: 45))]).map { $0.text!.count }, [20, 20, 5])
        let sc = plan("scroll", ["x": 10, "y": 10, "dx": 0, "dy": 400])[1]
        XCTAssertEqual(sc.kind, "scroll")
        XCTAssertLessThan(sc.dy, 0)
        XCTAssertEqual(plan("scroll", ["x": 10, "y": 10, "dx": 0, "dy": -5])[1].dy, 1)
    }

    func testDragHasDownMovesUp() {
        let kinds = plan("drag", ["x1": 0, "y1": 0, "x2": 100, "y2": 100]).map(\.kind).filter { $0 != "sleep" }
        XCTAssertEqual(kinds.first, "mouse_move")
        XCTAssertEqual(kinds[1], "mouse_down")
        XCTAssertEqual(kinds.last, "mouse_up")
        XCTAssertEqual(kinds.filter { $0 == "mouse_drag" }.count, 8)
    }

    func testPointerCommandWithoutAMappingFails() {
        XCTAssertThrowsError(try STActEvents.planEvents(verb: "click", args: ["x": 1, "y": 1], mapping: nil,
                                                        held: HeldState())) { e in
            XCTAssertEqual("\(e)", "pointer command without a frame mapping")
        }
    }
}
