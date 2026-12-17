// Tests for Point/ (starling/point/, Starling @ e369e3e, MIT) held to the Python's recordings in
// shell/starling/clients/brain/agent/tests/fixtures/point.json (docs/starling-port/recorders/point.py), the same
// fixture the Rust port reads: the wire codec, gestures, the step pacer, summaries, URL and config rules, and the
// image steps (lit box, Pillow's cursor, the crop). The session is checked by PointDexterTests.

import Foundation
import XCTest
@testable import StarlingBrain

enum PointFixture {
    nonisolated(unsafe) static var cached: STPyJSON?
    static func load() throws -> STPyJSON {
        if let c = cached { return c }
        let f = try FoundationsFixtures.load("point")
        cached = f
        return f
    }

    static func hex(_ s: String) -> Data {
        let u = Array(s.utf8)
        var out = [UInt8]()
        var i = 0
        while i + 1 < u.count {
            out.append(UInt8(String(decoding: u[i...(i + 1)], as: UTF8.self), radix: 16)!)
            i += 2
        }
        return Data(out)
    }

    static func toHex(_ d: Data) -> String { d.map { STPy.hex(Int($0), width: 2) }.joined() }

    static func b64(_ s: String) -> Data { Data(base64Encoded: s)! }

    static func num(_ v: STPyJSON?) -> Double { v!.number! }

    static func int(_ v: STPyJSON?) -> Int { v!.int! }

    static func rect(_ v: STPyJSON?) -> Rect {
        let a = v!.array!
        return Rect(a[0].int!, a[1].int!, a[2].int!, a[3].int!)
    }

    static func rows(_ v: STPyJSON?) -> [ActionRow] { v!.array!.map { $0.array!.map { $0.number! } } }
}

final class PointWireTests: XCTestCase {
    typealias F = PointFixture

    func testConstantsMatch() throws {
        let c = try F.load()["consts"]!
        XCTAssertEqual(F.int(c["PROTOCOL_VERSION"]), STPointWire.protocolVersion)
        XCTAssertEqual(F.int(c["STATE_WIDTH"]), STPointWire.stateWidth)
        XCTAssertEqual(F.int(c["MAX_ROWS"]), STPointWire.maxRows)
        XCTAssertEqual(F.int(c["MOVE_MIN_PX"]), STPointGestures.moveMinPx)
        XCTAssertEqual(F.int(c["DRAG_MIN_PX"]), STPointGestures.dragMinPx)
        XCTAssertEqual(F.int(c["SCROLL_PX"]), STPointGestures.scrollPx)
        XCTAssertEqual(F.int(c["JPEG_QUALITY"]), STPointDexter.jpegQuality)
        XCTAssertEqual(F.int(c["LIT"]), STPointDexter.lit)
        XCTAssertEqual(F.num(c["WARMUP_TIMEOUT_S"]), STPointDexter.warmupTimeoutS)
        XCTAssertEqual(F.num(c["STEP_TIMEOUT_S"]), STPointDexter.stepTimeoutS)
        XCTAssertEqual(F.num(c["OPEN_TIMEOUT_S"]), STPointDexter.openTimeoutS)
        XCTAssertEqual(c["CURSOR"]!.array!.map { [$0.array![0].int!, $0.array![1].int!] },
                       STPointDexter.cursor.map { [$0.0, $0.1] })
        XCTAssertEqual(c["PRESSES"]!.array!.map { $0.string! }, STPointDexter.presses)
    }

    func testWireEncodersMatch() throws {
        let cases = try F.load()["wire_encode"]!.array!
        for c in cases {
            let a = c["args"]!.array!
            let fn = c["fn"]!.string!
            var got: Data?
            var err: String?
            do {
                switch fn {
                case "config": got = STPointWire.config(a[0].string!)
                case "view": got = STPointWire.view(F.rect(a[0]), F.rect(a[1]))
                case "warmup": got = STPointWire.warmup(F.b64(a[0].string!))
                case "session": got = try STPointWire.session(a[0].string!, a[1].string!)
                case "instruction": got = try STPointWire.instruction(a[0].string!, a[1].string!, a[2].int!)
                case "obs":
                    let req = a[5].bool ?? (a[5].int! != 0)
                    got = try STPointWire.obs(a[0].string!, F.b64(a[1].string!), a[2].array!.map { $0.number! },
                                              a[3].int!, a[4].number!, req)
                case "keepalive": got = STPointWire.keepalive()
                default: XCTFail(fn)
                }
            } catch {
                err = "ValueError: \(error)"
            }
            if let out = c["out"]?.string {
                XCTAssertEqual(got.map(F.toHex), out, fn)
            } else {
                XCTAssertEqual(err, c["error"]?.string, fn)
            }
        }
        XCTAssertGreaterThan(cases.count, 200)
    }

    func decodedJSON(_ kind: String, _ v: Decoded) -> STPyJSON {
        switch v {
        case .serverConfig(let c):
            return .object(STPyDict([("server_config", .object(STPyDict([
                ("control_hz", .int(c.controlHz)), ("request_stride", .int(c.requestStride)),
                ("images_per_request", .int(c.imagesPerRequest)), ("image_stride", .int(c.imageStride)),
                ("image_on_every_capture", .bool(c.imageOnEveryCapture)),
                ("button_threshold", .float(c.buttonThreshold)), ("cursor_deadzone", .float(c.cursorDeadzone)),
                ("scroll_threshold", .float(c.scrollThreshold)), ("scroll_gain", .float(c.scrollGain)),
                ("combine", .string(c.combine)), ("model", c.model.map { .string($0) } ?? .null),
            ])))]))
        case .rect(let r): return .object(STPyDict([("rect", .array([.int(r.x), .int(r.y), .int(r.w), .int(r.h)]))]))
        case .reason(let s), .sessionId(let s): return .string(s)
        case .none: return .null
        case .obsAck(let s, let n): return .object(STPyDict([("pair", .array([.string(s), .int(n)]))]))
        case .actions(let a):
            return .object(STPyDict([("actions", .object(STPyDict([
                ("session_id", .string(a.sessionId)),
                ("rows", .array(a.rows.map { .array($0.map { .float($0) }) })),
                ("first_frame_id", .int(a.firstFrameId)), ("read_frame_id", .int(a.readFrameId)),
                ("inference_ms", .float(a.inferenceMs)), ("step_status", a.stepStatus.map { .string($0) } ?? .null),
            ])))]))
        }
    }

    func testWireDecodeMatches() throws {
        let cases = try F.load()["wire_decode"]!.array!
        var errors = 0
        for c in cases {
            let note = c["note"]?.string ?? ""
            do {
                let (kind, v) = try STPointWire.decode(F.hex(c["in"]!.string!))
                XCTAssertEqual(kind, c["kind"]?.string, note)
                XCTAssertEqual(decodedJSON(kind, v), c["value"]!, note)
            } catch {
                errors += 1
                XCTAssertEqual("\(error)", c["error"]?.string, note)
            }
        }
        XCTAssertGreaterThan(cases.count, 4000)
        XCTAssertGreaterThan(errors, 2000)
    }

    func testTextMessagesAreRefused() {
        XCTAssertThrowsError(try STPointWire.decode(.text("{}"))) { XCTAssertEqual("\($0)", "expected a binary message") }
    }

    func testUnpackAndRepackRoundTrip() throws {
        for c in try F.load()["wire_encode"]!.array! {
            guard let out = c["out"]?.string else { continue }
            let bytes = F.hex(out)
            XCTAssertEqual(STPointWire.packb(try STPointWire.unpackb(bytes)), bytes)
        }
    }

    func testClassifyMatches() throws {
        for c in try F.load()["classify"]!.array! {
            let thr = c["thr"]!.array!.map { $0.number! }
            do {
                let g = try STPointGestures.classify(F.rows(c["rows"]), held: c["held"]!.bool!,
                                                     buttonThreshold: thr.count > 0 ? thr[0] : 0.5,
                                                     scrollThreshold: thr.count > 1 ? thr[1] : 0.5,
                                                     scrollGain: thr.count > 2 ? thr[2] : 1.0)
                let out = c["out"]!.array!
                XCTAssertEqual(g.kind, out[0].string)
                XCTAssertEqual(g.x, out[1].number)
                XCTAssertEqual(g.y, out[2].number)
                XCTAssertEqual(STPointGestures.intText(g.ticks), out[3].string, FoundationsFixtures.label(c))
            } catch {
                XCTAssertEqual("\(error)", c["error"]?.string, FoundationsFixtures.label(c))
            }
        }
    }

    func testToPxMatches() throws {
        for c in try F.load()["to_px"]!.array! {
            let (x, y) = STPointGestures.toPx(F.num(c["x"]), F.num(c["y"]), F.rect(c["cap"]))
            XCTAssertEqual([x, y], c["out"]!.array!.map { $0.int! }, FoundationsFixtures.label(c))
        }
    }

    func testPressesTwiceMatches() throws {
        for c in try F.load()["presses_twice"]!.array! {
            let thr = c["thr"]?.number ?? 0.5
            XCTAssertEqual(STPointGestures.pressesTwice(F.rows(c["rows"]), threshold: thr), c["out"]!.bool!)
        }
    }

    func testLanesMatch() throws {
        for c in try F.load()["lanes"]!.array! {
            let cur = c["cursor"]?.array.map { ($0[0].int!, $0[1].int!) }
            let lane = Lane(F.rect(c["cap"]), cursor: cur)
            for st in c["steps"]!.array! {
                let g = st["g"]!.array!
                let ticks = Double(g[3].string!)!
                let out = lane.lines(Gesture(g[0].string!, g[1].number!, g[2].number!, ticks: ticks))
                XCTAssertEqual(out, st["out"]!.array!.map { $0.string! }, FoundationsFixtures.label(st))
                XCTAssertEqual(lane.cursor.map { [$0.0, $0.1] }, st["cursor"]?.array?.map { $0.int! })
                XCTAssertEqual(lane.holdFrom.map { [$0.0, $0.1] }, st["hold_from"]?.array?.map { $0.int! })
                XCTAssertEqual(lane.held, st["held"]!.bool!)
            }
            XCTAssertEqual(lane.sent, c["sent"]!.array!.map { $0.string! })
        }
    }

    func testStepsScriptsMatch() throws {
        for s in try F.load()["steps"]!.array! {
            var st = Steps(s["stride"]!.int!)
            for op in s["ops"]!.array! {
                let frame = op["frame"]!.int!
                switch op["op"]!.string! {
                case "due": XCTAssertEqual(st.due(frame), op["out"]!.bool!)
                case "requested": st.requested(frame)
                case "drain": while let f = st.rows.first, f.0 <= frame { st.rows.removeFirst() }
                case "take":
                    let n = op["n"]!.int!
                    var rows = [ActionRow](repeating: [0.5, 0.5, 0, 0, 0], count: n)
                    if op["double"]!.bool!, n >= 3 {
                        rows[0][2] = 1
                        rows[2][2] = 1
                    }
                    st.take(Actions(sessionId: "s", rows: rows, firstFrameId: 10 + op["offset"]!.int!, readFrameId: 10,
                                    inferenceMs: 1, stepStatus: nil), frame)
                default: XCTFail()
                }
                let w = op["state"]!
                XCTAssertEqual(st.lastRequest, w["last_request"]?.int)
                XCTAssertEqual(st.awaiting, w["awaiting"]!.bool!)
                XCTAssertEqual(st.requestAfter, w["request_after"]!.int!)
                XCTAssertEqual(st.stepsEnd, w["steps_end"]!.int!)
                XCTAssertEqual(st.rows.map(\.0), w["rows"]!.array!.map { $0.int! })
            }
        }
    }

    func testSummariesMatch() throws {
        for c in try F.load()["summary"]!.array! {
            var r = PointResult(c["status"]!.string!, detail: c["detail"]!.string!)
            r.steps = c["steps"]!.int!
            r.stepMs = c["step_ms"]!.array!.map { $0.number! }
            r.inferenceMs = c["inference_ms"]!.array!.map { $0.number! }
            r.setupMs = c["setup_ms"]!.number!
            r.firstPressMs = c["first_press_ms"]?.number
            XCTAssertEqual(r.summary(), c["out"]!.string!)
        }
    }

    func testUrlsMatch() throws {
        let fx = try F.load()
        for c in fx["urls"]!.array! {
            let u = c["url"]!.string!
            do {
                let v = try STPointDexter.checkUrl(u)
                XCTAssertEqual(v, c["check_url"]?.string, u)
            } catch {
                XCTAssertEqual("\(error)", c["check_url_error"]?.string, u)
            }
            do {
                let v = try STPointDexter.cleartextRemote(u)
                XCTAssertEqual(v, c["cleartext_remote"]?.bool, u)
            } catch {
                XCTAssertNotNil(c["cleartext_remote_error"], u)
            }
        }
        for c in fx["hosts"]!.array! {
            XCTAssertEqual(STPointDexter.isLoopback(c["host"]?.string), c["out"]!.bool!, c["host"]?.string ?? "nil")
        }
    }

    func testConfigsMatch() throws {
        for c in try F.load()["configs"]!.array! {
            let cfg = Config()
            cfg.environment = { [:] }
            cfg.dexterUrl = c["dexter_url"]!.string!
            cfg.dexterAllowCleartext = c["allow"]!.bool!
            cfg.pointerMaxSeconds = 7.5
            cfg.pointerMaxPresses = 3
            let spec = c["spec"]!.string!
            do {
                let v = try STPoint.pointerUrl(spec, cfg)
                XCTAssertEqual(v, c["pointer_url"]?.string, spec)
            } catch {
                XCTAssertEqual("\(error)", c["pointer_url_error"]?.string, spec)
            }
            do {
                let p = try STPoint.getPointer(spec, cfg)
                if let want = c["get_pointer"]?.object {
                    XCTAssertEqual(p?.url, want["url"]?.string)
                    XCTAssertEqual(p?.maxSeconds, want["max_seconds"]?.number)
                    XCTAssertEqual(p?.maxPresses, want["max_presses"]?.int)
                    XCTAssertEqual(p?.maxScrolls, want["max_scrolls"]?.int)
                    XCTAssertEqual(p?.packageVersion, want["package_version"]?.string)
                    XCTAssertEqual(p?.guard_ != nil, want["guard"]?.bool)
                    XCTAssertEqual(p?.drawCursor, want["draw_cursor"]?.bool)
                    XCTAssertEqual(p?.name, want["name"]?.string)
                } else {
                    XCTAssertNil(p, spec)
                    XCTAssertEqual(c["get_pointer"], .null, spec)
                }
            } catch {
                XCTAssertEqual("\(error)", c["get_pointer_error"]?.string, spec)
            }
        }
    }

    func testGuardBoxesMatch() throws {
        for c in try F.load()["guards"]!.array! {
            let b = c["box"]!.string!
            let cfg = Config()
            cfg.pointerGuardBox = b
            do {
                let got = try STPoint.guardBox(cfg)
                XCTAssertEqual(got != nil, c["guard"]?.bool, b)
                if let parsed = c["parsed"]?.array {
                    let texts = STPy.split(b, ",").map { p -> String in
                        let (neg, d) = STPoint.pyIntText(p)!
                        return neg ? "-" + d : d
                    }
                    XCTAssertEqual(texts, parsed.map { $0.string! })
                }
            } catch {
                XCTAssertEqual("\(error)", c["error"]?.string, b)
            }
        }
    }

    func rgb(_ c: STPyJSON) -> STImage {
        STImage(mode: "RGB", width: c["w"]!.int!, height: c["h"]!.int!, pixels: Array(F.b64(c["rgb"]!.string!)))
    }

    func testLitBboxMatches() throws {
        for c in try F.load()["images"]!["lit_bbox"]!.array! {
            let got = STPointDexter.litBbox(rgb(c)).map { [$0.0, $0.1, $0.2, $0.3] }
            XCTAssertEqual(got, c["out"]?.array?.map { $0.int! })
        }
    }

    func testCursorIsWhatPillowDraws() throws {
        let want = try F.load()["images"]!["cursor"]!.array!
        XCTAssertEqual(want.count, STPointDexter.cursorPixels.count)
        for (w, p) in zip(want, STPointDexter.cursorPixels) {
            XCTAssertEqual(w.array!.map { $0.int! }, [p.0, p.1, Int(p.2)])
        }
    }

    func testCropsWithTheCursorMatch() throws {
        for c in try F.load()["images"]!["encode"]!.array! {
            let cursor = c["cursor"]?.array.map { ($0[0].int!, $0[1].int!) }
            let cap = F.rect(c["cap"])
            let out = STPointDexter.cropWithCursor(rgb(c), cap, cursor, drawCursor: c["draw"]!.bool!)
            XCTAssertEqual(out.width, cap.w)
            XCTAssertEqual(out.height, cap.h)
            XCTAssertEqual(out.pixels, Array(F.b64(c["out"]!.string!)), "\(cap)")
        }
    }

    // MARK: tests/test_gestures.py

    func testSmallMovesAccumulateInsteadOfBeingLost() {
        let lane = Lane(Rect(0, 0, 300, 200))
        var sent: [String] = []
        for i in 0..<11 {  // eleven 2-px steps: 20 px of real motion
            sent += lane.lines(Gesture("move", Double(i) * 2 / 300, 0.5))
        }
        XCTAssertEqual(sent, ["move 0 100", "move 4 100", "move 8 100", "move 12 100", "move 16 100", "move 20 100"])
        XCTAssertEqual(lane.cursor.map { [$0.0, $0.1] }, [20, 100])
    }

    func testJitterAroundTheLastSentPointIsStillDropped() {
        let lane = Lane(Rect(0, 0, 300, 200))
        XCTAssertEqual(lane.lines(Gesture("move", 0.5, 0.5)), ["move 150 100"])
        XCTAssertEqual(lane.lines(Gesture("move", 0.5033, 0.5)), [])  // 1 px
        XCTAssertEqual(lane.lines(Gesture("move", 0.5, 0.5)), [])  // back to the sent point
        XCTAssertEqual(lane.cursor.map { [$0.0, $0.1] }, [150, 100])
    }
}
