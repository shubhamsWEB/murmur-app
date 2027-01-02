// Port of Starling's tests/test_pointer.py (Starling @ e369e3e, MIT): the pointer lane end to end against a fake
// dexter-server that speaks protocol 106 over an in-memory socket (the Python's runs over a unix socket), plus the
// gesture and config tests. No network, no model, no real screen: frames are made here and carried by a test codec
// (raw pixels in a small container: Linux has no JPEG codec; the Mac client supplies ImageIO's), lines go to a
// recording dispatch.
//
// Not ported here: the Brain and Session tests (test_planner_point_line_*, test_point_without_a_pointer_*,
// test_pointer_lines_cannot_nest_a_point, test_background_point_*, test_session_builds_a_pointer_*) belong to the
// brain.loop and server.session ports; test_doctor_pointer_check and the CLI half of
// test_url_errors_never_print_a_secret test cli.py, and test_mcp_point_tool_* tests mcp/, neither ported.

import Foundation
import XCTest
import StarlingCore
@testable import StarlingBrain

/// Raw pixels with a header: "RAWIMG", bands (1 or 3), width and height as UInt32 big-endian.
struct PointRawCodec: STJPEGCodec {
    struct Bad: Error {}
    func decode(_ jpeg: Data) throws -> STImage {
        let b = Array(jpeg)
        guard b.count >= 15, String(decoding: b[0..<6], as: UTF8.self) == "RAWIMG" else { throw Bad() }
        let bands = Int(b[6])
        let w = b[7..<11].reduce(0) { $0 << 8 | Int($1) }, h = b[11..<15].reduce(0) { $0 << 8 | Int($1) }
        guard b.count == 15 + w * h * bands else { throw Bad() }
        return STImage(mode: bands == 1 ? "L" : "RGB", width: w, height: h, pixels: Array(b[15...]))
    }

    func encode(_ image: STImage, quality: Int) throws -> Data {
        let img = image.convertRGB()
        var out = Array("RAWIMG".utf8) + [3]
        for v in [img.width, img.height] {
            out += [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]
        }
        return Data(out + img.pixels)
    }
}

typealias PointStep = ([ActionRow], String?)

/// Speaks protocol 106. Answers each requested obs with the next scripted step.
final class PointFakeDexter: DexterConnect, @unchecked Sendable {
    let lock = NSLock()
    var steps: [PointStep]
    var capture = Rect(50, 40, 300, 220)
    /// (type, the map without its frame)
    var seenMessages: [(String, MsgValue)] = []
    var obsSizes = Set<[Int]>()
    let codec = PointRawCodec()

    init(_ steps: [PointStep]) { self.steps = steps }

    var kinds: [String] { lock.withLock { seenMessages.map(\.0) } }
    func seen(_ kind: String) -> [MsgValue] { lock.withLock { seenMessages.filter { $0.0 == kind }.map(\.1) } }
    var sizes: Set<[Int]> { lock.withLock { obsSizes } }

    static func serverConfig() -> [(String, MsgValue)] {
        [("protocol_version", .int(106)), ("control_hz", .int(30)),
         ("image_schedule", .dict([("request_stride", .int(4)), ("images_per_request", .int(1)),
                                   ("image_stride", .int(1)), ("image_on_every_capture", .bool(true))])),
         ("play", .dict([("button_threshold", .float(0.5)), ("cursor_deadzone", .float(0)),
                         ("scroll_threshold", .float(0.5)), ("scroll_gain", .float(1))])),
         ("combine", .dict([("name", .str("play_steps")), ("numbers", .map([]))])),
         ("model", .str("dexter-1-0.8b")), ("allowed_features", .array([]))]
    }

    func handle(_ data: Data) -> [Data] {
        guard let raw = try? STPointWire.unpackb(data), case .map(let items) = raw,
              case .str(let kind)? = raw.get("type") else { return [] }
        lock.lock()
        defer { lock.unlock() }
        seenMessages.append((kind, .map(items.filter { $0.key != .str("frame") })))
        if case .bin(let frame)? = raw.get("frame"), let im = try? codec.decode(Data(frame)) {
            obsSizes.insert([im.width, im.height])
        }
        switch kind {
        case "config": return [STPointWire.pack("server_config", Self.serverConfig())]
        case "view": return [STPointWire.pack("view_set", [("capture", capture.toMap())])]
        case "warmup": return [STPointWire.pack("warmup_done")]
        case "session_begin": return [STPointWire.pack("session_ready", [("session_id", raw.get("session_id")!)])]
        case "session_end": return [STPointWire.pack("session_ended", [("session_id", raw.get("session_id")!)])]
        case "obs":
            guard case .int(let fid)? = raw.get("frame_id") else { return [] }
            var out = [STPointWire.pack("obs_ack", [("session_id", raw.get("session_id")!), ("frame_id", .int(fid))])]
            if raw.get("request") == .bool(true), !steps.isEmpty {
                let (stepRows, status) = steps.removeFirst()
                var msg: [(String, MsgValue)] = [
                    ("session_id", raw.get("session_id")!),
                    ("rows", .array(stepRows.map { .array($0.map { .float($0) }) })),
                    ("first_frame_id", .int(fid + 2)), ("read_frame_id", .int(fid)), ("inference_ms", .float(12.5)),
                ]
                if let status { msg.append(("step_status", .str(status))) }
                out.append(STPointWire.pack("actions", msg))
            }
            return out
        default: return []
        }
    }

    final class Socket: DexterSocket, @unchecked Sendable {
        let fake: PointFakeDexter
        let lock = NSLock()
        var inbox: [Data] = []
        var waiter: CheckedContinuation<WsMessage, Error>?
        var closed = false
        init(_ fake: PointFakeDexter) { self.fake = fake }

        func send(_ data: Data) async throws {
            for reply in fake.handle(data) {
                lock.lock()
                if let w = waiter {
                    waiter = nil
                    lock.unlock()
                    w.resume(returning: .binary(reply))
                } else {
                    inbox.append(reply)
                    lock.unlock()
                }
            }
        }

        func recv() async throws -> WsMessage {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<WsMessage, Error>) in
                    lock.lock()
                    if !inbox.isEmpty {
                        let d = inbox.removeFirst()
                        lock.unlock()
                        cont.resume(returning: .binary(d))
                    } else if closed || Task.isCancelled {
                        lock.unlock()
                        cont.resume(throwing: SocketError("ConnectionClosedOK", "closed"))
                    } else {
                        waiter = cont
                        lock.unlock()
                    }
                }
            } onCancel: {
                lock.lock()
                let w = waiter
                waiter = nil
                lock.unlock()
                w?.resume(throwing: CancellationError())
            }
        }

        func close() async {
            lock.lock()
            closed = true
            let w = waiter
            waiter = nil
            lock.unlock()
            w?.resume(throwing: SocketError("ConnectionClosedOK", "closed"))
        }
    }

    func connect(_ url: String, key: String?) async throws -> DexterSocket { Socket(self) }
}

struct PointRefuse: DexterConnect {
    func connect(_ url: String, key: String?) async throws -> DexterSocket {
        throw SocketError("ConnectionRefusedError", "", os: true)
    }
}

final class PointLines: @unchecked Sendable {
    let lock = NSLock()
    var items: [String] = []
    func add(_ s: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        items.append(s)
        return items.count
    }
    var all: [String] { lock.withLock { items } }
}

final class PointDexterTests: XCTestCase {
    static let W = 400, H = 300
    /// the target app's window in frame px; black elsewhere
    static let app = (100, 80, 300, 220)
    let codec = PointRawCodec()

    func paste(_ img: inout STImage, _ box: (Int, Int, Int, Int), _ color: [UInt8]) {
        for y in box.1..<box.3 {
            for x in box.0..<box.2 { for c in 0..<3 { img.pixels[(y * img.width + x) * 3 + c] = color[c] } }
        }
    }

    func maskedJpeg(outside: Bool = false) -> Data {
        var im = STImage.new("RGB", Self.W, Self.H, [0, 0, 0])
        paste(&im, Self.app, [200, 200, 200])
        if outside { paste(&im, (0, 0, 60, 60), [255, 255, 255]) }  // something that is not the app
        return try! codec.encode(im, quality: 90)
    }

    func ringWith(_ jpeg: Data) -> FrameRing {
        let ring = FrameRing()
        ring.push(Frame(jpeg, Self.W, Self.H, 0.0), seq: 1)
        return ring
    }

    static func rows(_ x: Double, _ y: Double, left: [Double] = [0, 0, 0, 0], right: Double = 0, scroll: Double = 0)
        -> [ActionRow]
    {
        (0..<4).map { [x, y, left[$0], $0 == 0 ? right : 0, $0 == 0 ? scroll : 0] }
    }

    static func mv(_ x: Double, _ y: Double) -> [ActionRow] { rows(x, y) }
    static func click(_ x: Double, _ y: Double) -> [ActionRow] { rows(x, y, left: [1, 0, 0, 0]) }

    func pointer(_ fake: DexterConnect, guardFn: (@Sendable (Data) throws -> Void)? = nil) throws -> DexterPointer {
        try DexterPointer("ws://127.0.0.1:8770/ws", maxSeconds: 3, guard: guardFn, connect: fake, codec: codec)
    }

    func runPointer(_ steps: [PointStep], guardFn: (@Sendable (Data) throws -> Void)? = nil, jpeg: Data? = nil,
                    dispatchOk: Bool = true, stopAfterPress: Bool = false) async throws
        -> (PointResult, [String], PointFakeDexter)
    {
        let fake = PointFakeDexter(steps)
        let p = try pointer(fake, guardFn: guardFn)
        let lines = PointLines()
        let result = await p.point("Click the \"Search\" button", frames: ringWith(jpeg ?? maskedJpeg()),
                                   dispatch: { _ = lines.add($0); return dispatchOk },
                                   shouldStop: { false }, stopAfterPress: stopAfterPress)
        return (result, lines.all, fake)
    }

    func appGuard() throws -> @Sendable (Data) throws -> Void {
        let a = Self.app
        let box = STPrivacy.boxAround([(a.0, a.1, a.2 - a.0, a.3 - a.1)], marginX: 0, marginY: 0)
        let cfg = Config()
        cfg.pointerGuardBox = "\(box.0),\(box.1),\(box.2),\(box.3)"
        return try STPoint.guardFor(cfg, codec: codec)!
    }

    func intOf(_ v: MsgValue?) -> Int? { if case .int(let i)? = v { return Int(i) }; return nil }

    // MARK: gestures

    func testClassifyReadsEachDexterGesture() throws {
        func k(_ r: [ActionRow], _ held: Bool) throws -> Gesture { try STPointGestures.classify(r, held: held) }
        XCTAssertEqual(try k(Self.mv(0.2, 0.3), false).kind, "move")
        XCTAssertEqual(try k(Self.click(0.2, 0.3), false).kind, "click")
        XCTAssertEqual(try k(Self.rows(0.2, 0.3, left: [1, 0, 1, 0]), false).kind, "double")
        XCTAssertEqual(try k(Self.rows(0.2, 0.3, right: 1), false).kind, "right")
        let up = try k(Self.rows(0.2, 0.3, scroll: 1), false), down = try k(Self.rows(0.2, 0.3, scroll: -1), false)
        XCTAssertEqual(up.kind, "scroll")
        XCTAssertEqual([up.ticks, down.ticks], [1, -1])
        XCTAssertEqual(try k(Self.rows(0.2, 0.3, left: [1, 1, 1, 1]), false).kind, "hold")
        XCTAssertEqual(try k(Self.rows(0.2, 0.3, left: [1, 1, 1, 1]), true).kind, "hold")
        XCTAssertEqual(try k(Self.click(0.2, 0.3), true).kind, "release")
    }

    func testLaneMapsGesturesToGatedStarlingLines() {
        let lane = Lane(Rect(50, 40, 300, 200))
        XCTAssertEqual(lane.lines(Gesture("move", 0.5, 0.5)), ["move 200 140"])
        XCTAssertEqual(lane.lines(Gesture("move", 0.501, 0.5)), [])  // under 3 px
        XCTAssertEqual(lane.lines(Gesture("click", 0.0, 0.0)), ["click 50 40"])
        XCTAssertEqual(lane.lines(Gesture("double", 1.0, 1.0)), ["double 349 239"])  // clamped inside the capture
        XCTAssertEqual(lane.lines(Gesture("right", 0.5, 0.5)), ["click 200 140 right"])
        XCTAssertEqual(lane.lines(Gesture("scroll", 0.5, 0.5, ticks: 2)), ["scroll 200 140 0 -80"])  // up
        XCTAssertEqual(lane.lines(Gesture("scroll", 0.5, 0.5, ticks: -1)), ["scroll 200 140 0 40"])  // down
        // A hold presses nothing; the release sends one drag (or a click if it did not move).
        XCTAssertEqual(lane.lines(Gesture("hold", 0.1, 0.1)), [])
        XCTAssertEqual(lane.lines(Gesture("hold", 0.5, 0.1)), [])
        XCTAssertEqual(lane.lines(Gesture("release", 0.9, 0.1)), ["drag 80 60 320 60"])
        XCTAssertEqual(lane.lines(Gesture("hold", 0.1, 0.1)), [])
        XCTAssertEqual(lane.lines(Gesture("release", 0.1, 0.1)), ["click 80 60"])
    }

    // MARK: end to end

    func testPointerStreamsMaskedCaptureAndMapsStepsToLines() async throws {
        let steps: [PointStep] = [(Self.mv(0.5, 0.5), nil), (Self.click(0.5, 0.5), nil),
                                  (Self.mv(0.5, 0.5), "complete")]
        let (result, lines, fake) = try await runPointer(steps)
        XCTAssertEqual(result.status, "done", "\(result)")
        XCTAssertEqual(lines, ["click 200 150"])  // the move is under 3 px from the start point
        XCTAssertEqual(result.steps, 3)
        XCTAssertEqual(result.stepMs.count, 3)
        XCTAssertEqual(result.inferenceMs, [12.5, 12.5, 12.5])
        let kinds = fake.kinds
        XCTAssertEqual(Array(kinds.prefix(5)), ["config", "view", "warmup", "session_begin", "instruction"])
        XCTAssertEqual(kinds.last, "session_end")
        let view = fake.seen("view")[0]
        XCTAssertEqual(view.get("display"), Rect(0, 0, Self.W, Self.H).toMap())
        // The view asks for the lit (unmasked) app region only.
        let wanted = view.get("wanted")!
        XCTAssertLessThanOrEqual(abs(intOf(wanted.get("x"))! - Self.app.0), 2)
        XCTAssertLessThanOrEqual(abs(intOf(wanted.get("w"))! - (Self.app.2 - Self.app.0)), 3)
        XCTAssertEqual(fake.sizes, [[300, 220]])  // every frame cropped to the capture the server set
        XCTAssertEqual(fake.seen("instruction")[0].get("text"), .str("Click the \"Search\" button"))
        let obs = fake.seen("obs")
        for o in obs {
            if case .array(let s)? = o.get("state") { XCTAssertEqual(s.count, 5) } else { XCTFail() }
        }
        let ids = obs.map { intOf($0.get("frame_id"))! }
        XCTAssertEqual(ids, Array(Set(ids)).sorted())
        XCTAssertEqual(result.lines, ["click 200 150"])
    }

    func testPointerTimesOutWithoutTheLastCommandAck() async throws {
        let steps: [PointStep] = [(Self.click(0.5, 0.5), nil), (Self.mv(0.5, 0.5), "complete")]
        let p = try pointer(PointFakeDexter(steps))
        p.stepTimeoutS = 0.01
        let lines = PointLines()
        let result = await p.point("Click Search", frames: ringWith(maskedJpeg()), dispatch: { line in
            _ = lines.add(line)
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return true
        })
        XCTAssertEqual(lines.all, ["click 200 150"])
        XCTAssertEqual(result.steps, 2)
        XCTAssertEqual(result.status, "timeout")
        XCTAssertTrue(result.detail.contains("acknowledgement"), result.detail)
    }

    func testDryRunStopsAfterTheFirstPress() async throws {
        let steps: [PointStep] = [(Self.mv(0.2, 0.2), nil), (Self.rows(0.2, 0.2, left: [1, 0, 1, 0]), nil)]
            + Array(repeating: (Self.mv(0.2, 0.2), nil), count: 20)
        let (result, lines, _) = try await runPointer(steps, stopAfterPress: true)
        XCTAssertEqual(result.status, "pressed")
        XCTAssertEqual(lines, ["move 110 84", "double 110 84"])
        XCTAssertNotNil(result.firstPressMs)
    }

    func testFrameGuardRefusesBeforeAnythingIsSent() async throws {
        let guardFn = try appGuard()
        let (result, lines, fake) = try await runPointer([(Self.mv(0.5, 0.5), "complete")], guardFn: guardFn,
                                                         jpeg: maskedJpeg(outside: true))
        XCTAssertEqual(result.status, "error")
        XCTAssertTrue(result.detail.contains("frame guard"), result.detail)
        XCTAssertEqual(fake.kinds, [])  // no connection, no frame
        XCTAssertEqual(lines, [])
        let (ok, _, fake2) = try await runPointer([(Self.mv(0.5, 0.5), "complete")], guardFn: guardFn)
        XCTAssertEqual(ok.status, "done")
        XCTAssertFalse(fake2.sizes.isEmpty)
    }

    func testGuardFailureMidRunHasItsOwnErrorAndDropsQueuedLines() async throws {
        let ring = ringWith(maskedJpeg())
        let lines = PointLines()
        let outside = maskedJpeg(outside: true)
        let steps: [PointStep] = [(Self.click(0.3, 0.3), nil), (Self.click(0.6, 0.6), nil)]
            + Array(repeating: (Self.mv(0.6, 0.6), nil), count: 30)
        let p = try pointer(PointFakeDexter(steps), guardFn: try appGuard())
        let (w, h) = (Self.W, Self.H)
        let result = await p.point("Click OK", frames: ring, dispatch: { line in
            if lines.add(line) == 1 {
                try await Task.sleep(nanoseconds: 400_000_000)  // the second click gets queued meanwhile
                ring.push(Frame(outside, w, h, 1.0), seq: 2)
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            return true
        })
        XCTAssertEqual(result.status, "error")
        XCTAssertTrue(result.detail.hasPrefix("frame guard refused a frame mid-run"), result.detail)
        XCTAssertEqual(lines.all, ["click 140 106"])  // the queued second click was dropped
    }

    func testADeniedLineStopsThePointer() async throws {
        let steps: [PointStep] = [(Self.click(0.3, 0.3), nil)] + Array(repeating: (Self.mv(0.3, 0.3), nil), count: 20)
        let (result, lines, _) = try await runPointer(steps, dispatchOk: false)
        XCTAssertEqual(result.status, "stopped")
        XCTAssertEqual(lines, ["click 140 106"])
    }

    func testRepeatedPressesStopAtTheLimit() async throws {
        // The app shows no effect (locked screen, slow app): Dexter keeps clicking.
        let (result, lines, _) = try await runPointer(Array(repeating: (Self.click(0.3, 0.3), nil), count: 20))
        XCTAssertEqual(result.status, "stopped")
        XCTAssertTrue(result.detail.contains("press limit"), result.detail)
        XCTAssertEqual(lines, ["click 140 106", "click 140 106"])
    }

    func testUnreachableServerIsAnErrorNotACrash() async throws {
        let p = try DexterPointer("ws://127.0.0.1:9/ws", connect: PointRefuse(), codec: codec)
        let result = await p.point("Click OK", frames: ringWith(maskedJpeg()), dispatch: { _ in true })
        XCTAssertEqual(result.status, "error")
        XCTAssertTrue(result.detail.contains("cannot reach"), result.detail)
    }

    func testShouldStopAndBlankInstructionsEndTheRun() async throws {
        let fake = PointFakeDexter(Array(repeating: (Self.mv(0.5, 0.5), nil), count: 50))
        let p = try pointer(fake)
        var r = await p.point("   ", frames: ringWith(maskedJpeg()), dispatch: { _ in true })
        XCTAssertEqual([r.status, r.detail], ["error", "empty instruction"])
        r = await p.point("Click OK", frames: FrameRing(), dispatch: { _ in true })
        XCTAssertEqual([r.status, r.detail], ["error", "no frame"])
        r = await p.point("Click OK", frames: ringWith(maskedJpeg()), dispatch: { _ in true }, shouldStop: { true })
        XCTAssertEqual([r.status, r.detail], ["stopped", "interrupted"])
        XCTAssertEqual(fake.kinds.last, "session_end")
    }

    func testARunWithoutDoneTimesOut() async throws {
        let fake = PointFakeDexter([])
        let p = try pointer(fake)
        p.maxSeconds = 1
        let r = await p.point("Click OK", frames: ringWith(maskedJpeg()), dispatch: { _ in true })
        XCTAssertEqual([r.status, r.detail], ["timeout", "no done after 1 s"])
        let n = fake.seen("obs").count  // about 30 frames a second, fewer on a busy machine
        XCTAssertTrue((5...35).contains(n), "\(n)")
    }

    // MARK: config

    func emptyConfigFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-point-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let empty = dir.appendingPathComponent("empty.toml")
        try Data().write(to: empty)
        return empty
    }

    func testPointerConfigAndUrlRules() throws {
        let empty = try emptyConfigFile()
        defer { try? FileManager.default.removeItem(at: empty.deletingLastPathComponent()) }
        let cfg = try STConfig.loadConfig(empty.path, environment: ["STARLING_POINTER": "dexter",
                                                                    "STARLING_DEXTER_URL": "ws://127.0.0.1:8770/ws"])
        XCTAssertEqual(try STPoint.pointerUrl(cfg.pointer, cfg), "ws://127.0.0.1:8770/ws")
        XCTAssertEqual(try STPoint.pointerUrl("dexter:wss://gpu.example:443/ws", cfg), "wss://gpu.example:443/ws")
        for bad in ["dexter:http://x/ws", "dexter:ws://x/other", "dexter:ws://x/ws?a=1", "other"] {
            XCTAssertThrowsError(try STPoint.pointerUrl(bad, cfg), bad)
        }
        XCTAssertThrowsError(try STPoint.pointerUrl("dexter", Config()))
        XCTAssertNil(try STPoint.getPointer("", cfg))
        XCTAssertNil(try STPoint.getPointer("off", cfg))
        XCTAssertTrue(try STPointDexter.cleartextRemote("ws://10.0.0.5:8765/ws"))
        XCTAssertFalse(try STPointDexter.cleartextRemote("ws://127.0.0.1:8770/ws"))
        XCTAssertFalse(try STPointDexter.cleartextRemote("wss://gpu.example/ws"))
        for local in ["ws://127.0.0.2:8770/ws", "ws://localhost:8770/ws", "ws://[::1]:8770/ws"] {
            XCTAssertFalse(try STPointDexter.cleartextRemote(local))
            XCTAssertNoThrow(try STPoint.pointerUrl("dexter:" + local, cfg))
        }
        XCTAssertTrue(try STPointDexter.cleartextRemote("ws://gpu.local:8765/ws"))  // a name may resolve anywhere
        XCTAssertThrowsError(try STPoint.pointerUrl("dexter:wss://me:secret" + "@" + "gpu.example/ws", cfg)) {
            XCTAssertTrue("\($0)".contains("user or password"))
        }
    }

    func testUrlErrorsNeverPrintASecret() {
        let at = "@"
        let bad = ["http://user:hunter2\(at)gpu.example/ws", "wss://user:hunter2\(at)gpu.example/ws",
                   "user:hunter2\(at)gpu.example/ws", "ftp://hunter2\(at)gpu.example",
                   "ws://hunter2\(at)gpu.example:99999/ws", "ws://[hunter2/ws", "http://hunter2.example/ws"]
        for url in bad {
            XCTAssertThrowsError(try STPointDexter.checkUrl(url)) { XCTAssertFalse("\($0)".contains("hunter2"), url) }
            XCTAssertThrowsError(try STPoint.pointerUrl("dexter:" + url, Config())) {
                XCTAssertFalse("\($0)".contains("hunter2"), url)
            }
        }
    }

    func testRemoteCleartextNeedsAnExplicitOptIn() throws {
        let empty = try emptyConfigFile()
        defer { try? FileManager.default.removeItem(at: empty.deletingLastPathComponent()) }
        var cfg = try STConfig.loadConfig(empty.path, environment: [:])
        for url in ["dexter:ws://10.0.0.5:8765/ws", "dexter:ws://gpu.example:8765/ws"] {
            XCTAssertThrowsError(try STPoint.pointerUrl(url, cfg)) { XCTAssertTrue("\($0)".contains("unencrypted")) }
        }
        cfg = try STConfig.loadConfig(empty.path, environment: ["STARLING_DEXTER_ALLOW_CLEARTEXT": "1"])
        XCTAssertTrue(cfg.dexterAllowCleartext)
        XCTAssertEqual(try STPoint.pointerUrl("dexter:ws://10.0.0.5:8765/ws", cfg), "ws://10.0.0.5:8765/ws")
    }

    func testProbeHandshakeSendsNoFrames() async throws {
        let fake = PointFakeDexter([])
        let status = try await STPointDexter.probe("ws://127.0.0.1:8770/ws", connect: fake)
        XCTAssertTrue(status.contains("dexter-1-0.8b") && status.contains("30 Hz"), status)
        XCTAssertEqual(fake.kinds, ["config"])
        do {
            _ = try await STPointDexter.probe("ws://127.0.0.1:9/ws", connect: PointRefuse())
            XCTFail()
        } catch {
            XCTAssertEqual("\(error)", "cannot reach ws://127.0.0.1:9/ws (ConnectionRefusedError)")
        }
    }
}
