// Tests for Server/Session.swift and Server/Dispatch.swift's WireGate, WireSink and SessionBrain (server/session.py
// and server/dispatch.py, Starling @ e369e3e, MIT):
// - the `sessions` section of shell/starling/clients/brain/agent/tests/fixtures/server.json (recorded by
//   docs/starling-port/recorders/server.py for the Rust port): session.create, frames and their metadata, push to
//   talk, every other event and the control calls, each step's events, exception and session fields;
// - ports of tests/test_server.py's acting tests and of test_pointer.py's session tests, over the in-process
//   transport (the Python's run over a WebSocket), with the real planner loop (Brain/Loop.swift).
// Frames: Linux has no JPEG codec, so the session checks a JPEG's header and end marker (see Session.media); the
// acting tests use small synthetic JPEG files.

import Foundation
import XCTest
import StarlingCore
@testable import StarlingBrain

/// The client's side of one session: what the session sent, and waiting for an event.
final class WireClient: @unchecked Sendable {
    let lock = NSLock()
    var events: [STPyJSON] = []
    var binary: [Data] = []
    var read = 0

    func push(_ o: Outgoing) {
        lock.lock()
        defer { lock.unlock() }
        switch o {
        case .text(let t): events.append(try! STPy.jsonLoads(t))
        case .binary(let d): binary.append(d)
        }
    }

    /// Events not read yet, marked read.
    func drain() -> [STPyJSON] {
        lock.withLock {
            let out = Array(events[read...])
            read = events.count
            return out
        }
    }

    /// The next event of `kind` whose data holds `fields` (3 s at most). Like the Python's `until`, a
    /// computer.commands it passes over fails the test.
    func until(_ kind: String, _ fields: STPyDict = [:], file: StaticString = #filePath, line: UInt = #line) async
        -> STPyDict
    {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let next: STPyJSON? = lock.withLock {
                if read < events.count {
                    read += 1
                    return events[read - 1]
                }
                return nil
            }
            guard let e = next else {
                try? await Task.sleep(nanoseconds: 2_000_000)
                continue
            }
            let data = e["data"]?.object ?? STPyDict()
            if e["type"]?.string == kind && fields.allSatisfy({ data[$0.0] == $0.1 }) { return data }
            if e["type"]?.string == "computer.commands" {
                XCTFail("passed over \(STPy.jsonDumps(e)) waiting for \(kind)", file: file, line: line)
            }
        }
        XCTFail("no \(kind) \(STPy.jsonDumps(.object(fields)))", file: file, line: line)
        return [:]
    }
}

final class ServerSessionTests: XCTestCase {
    nonisolated(unsafe) static var cached: STPyJSON?
    func fixture() throws -> STPyJSON {
        if let c = Self.cached { return c }
        let f = try FoundationsFixtures.load("server")
        Self.cached = f
        return f
    }

    func config() -> Config {
        let cfg = Config()
        cfg.provider = "fake"
        cfg.decider = "fake"
        cfg.stt = "fake:search"
        cfg.dataDir = ""
        cfg.runsDir = "/nonexistent"
        cfg.environment = { [:] }
        return cfg
    }

    // MARK: the fixture's sessions

    func snapshot(_ s: Session) -> STPyJSON {
        func strs(_ x: [String]) -> STPyJSON { .array(x.map { .string($0) }) }
        let frames: [STPyJSON] = s.ring.latest(16).map {
            .array([.int($0.seq), .int($0.width), .int($0.height), .bool($0.changed),
                    .object(STPyDict($0.meta.map { ($0.key, $0.value) }))])
        }
        let tasks: [STPyJSON] = ((try? s.tasks.list()) ?? []).map { .array([.int($0.id), .string($0.title), .string($0.status)]) }
        return .object([
            "mode": .string(s.mode), "modes": strs(s.modes.sorted()), "consent": .bool(s.consent),
            "status": .string(s.status), "display": .int(s.display), "displays": .array(s.displays.keys.sorted().map { .int($0) }),
            "target_app": s.targetApp.map { .string($0) } ?? .null, "capture_mode": .string(s.captureMode),
            "platform": s.platform.map { .string($0) } ?? .null, "confirmations": .bool(s.confirmations),
            "app_notes": .bool(s.appNotes), "capabilities": strs(s.capabilities.sorted()), "memory": .string(s.memory),
            "routines": strs(s.routines.map(\.0).sorted()), "state": .array(s.state.items.map { .array([.string($0.0), $0.1]) }),
            "draw_notes": strs(s.drawNotes), "stopped": .array(s.stopped.sorted().map { .int($0) }), "frames": .array(frames),
            "tasks": .array(tasks), "audio": .int(s.audio.count), "audio_overflow": .bool(s.audioOverflow),
            "request_pointer": s.requestPointer.map { .object($0) } ?? .null, "elements": .int(s.elements.received),
        ])
    }

    func withoutSession(_ e: STPyJSON) -> STPyJSON {
        guard var a = e.array, var d = a[1].object else { return e }
        d["session"] = nil
        a[1] = .object(d)
        return .array(a)
    }

    func runSteps(_ steps: [STPyJSON], _ name: String) async throws {
        let client = WireClient()
        let s = try Session(config(), send: { client.push($0) })
        for (i, step) in steps.enumerated() {
            let msg = step["msg"]!
            var result: STPyJSON = .null
            var failure: PyError?
            do {
                if let m = msg.object, m["__create__"] != nil {
                    try s.create(m["data"]!.object!)
                } else if let m = msg.object, m["__call__"] != nil {
                    result = try await s.call(m["op"]!.string!, m["args"]?.object ?? [:])
                } else if let h = msg["hex"]?.string {
                    try await s.receive(.binary(PointFixture.hex(h)))
                } else if let head = msg["head"]?.string {
                    try await s.receive(.binary(PointFixture.hex(head) + Data(count: msg["zeros"]!.int!)))
                } else {
                    try await s.receive(.text(msg.string!))
                }
            } catch {
                failure = PyError.of(error)
            }
            for _ in 0..<5 { await Task.yield() }
            try? await Task.sleep(nanoseconds: 5_000_000)
            let label = "\(name) step \(i): \(FoundationsFixtures.label(msg))"
            let want = step["outcome"]!
            if let wantErr = want["error"]?.string {
                XCTAssertNotNil(failure, label)
                // Pillow's and the struct module's own texts are not the port's: all of them are bad_event on the wire.
                if ["ValueError", "KeyError", "JSONDecodeError"].contains(wantErr) {
                    XCTAssertEqual(failure?.name, wantErr, label)
                    XCTAssertEqual(failure?.message, want["message"]?.string, label)
                }
            } else {
                XCTAssertNil(failure, "\(label): \(String(describing: failure))")
                XCTAssertEqual(result, want["result"] ?? .null, label)
            }
            let sent: [STPyJSON] = client.drain().map {
                withoutSession(.array([$0["type"]!, $0["data"]!]))
            }
            XCTAssertEqual(sent, step["sent"]!.array!.map(withoutSession), label)
            let snap = snapshot(s)
            let wantState = step["state"]!
            for (k, v) in wantState.object! {
                XCTAssertEqual(snap[k], v, "\(label): \(k)")
            }
        }
        await s.close()
    }

    func testSessionsCreate() async throws {
        for steps in try fixture()["sessions"]!["create"]!.array! { try await runSteps(steps.array!, "create") }
    }

    func testSessionsFrames() async throws {
        try await runSteps(try fixture()["sessions"]!["frames"]!.array!, "frames")
    }

    func testSessionsAudio() async throws {
        try await runSteps(try fixture()["sessions"]!["audio"]!.array!, "audio")
    }

    func testSessionsEvents() async throws {
        try await runSteps(try fixture()["sessions"]!["events"]!.array!, "events")
    }

    // MARK: tests/test_server.py

    /// A JPEG file's structure with this size (header, frame header, end): what the session checks without a codec.
    static func jpeg(_ w: Int = 128, _ h: Int = 96, _ tag: UInt8 = 0) -> Data {
        Data([0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x03, tag, 0xFF, 0xC0, 0x00, 0x11, 0x08, UInt8(h >> 8), UInt8(h & 255),
              UInt8(w >> 8), UInt8(w & 255), 0x03, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1, 0xFF, 0xD9])
    }

    static func frame(_ seq: UInt32 = 17, _ tag: UInt8 = 0) -> Data {
        STServerSession.header(1, 0.5, seq) + jpeg(128, 96, tag)
    }

    func text(_ type: String, _ data: STPyDict = [:]) -> Incoming {
        .text(STPy.jsonDumps(.object(["type": .string(type), "data": .object(data)])))
    }

    func client(_ mode: String = "dry-run", _ create: STPyDict = [:], cfg: Config? = nil,
                env: SessionEnv = SessionEnv()) async throws -> (WireClient, Session)
    {
        let c = WireClient()
        let s = try Session(cfg ?? config(), send: { c.push($0) }, env: env)
        var data: STPyDict = ["mode": .string(mode), "modes": ["dry-run", "background", "drive"]]
        for (k, v) in create { data[k] = v }
        try s.create(data)
        _ = await c.until("session.created", ["brain": "starling/0.2"])
        _ = await c.until("computer.label.updated", ["label": "Listening"])
        try await s.receive(.binary(Self.frame()))
        try await s.receive(text("media.frame.meta", ["seq": 17, "display": 7]))
        _ = await s.ring.waitFirst()
        return (c, s)
    }

    func ack(_ s: Session, _ c: STPyDict, ok: Bool = true) async throws {
        try await s.receive(text("computer.command.results", ["results": .array([.object([
            "cmd_id": c["cmd_id"]!, "at": 1, "ok": .bool(ok), "error": .string(ok ? "" : "stale_target"),
        ])])]))
    }

    func firstCmd(_ d: STPyDict) -> STPyDict { d["cmds"]!.array![0].object! }

    func act(_ s: Session, _ lines: [String]) -> Task<[String], Error> {
        Task { try await s.call("act", ["lines": .array(lines.map { .string($0) })]).array!.map { $0.string! } }
    }

    let DELETE = "press cmd+delete"

    func testHeldModifierRunsWithoutConfirmationButDeleteAsks() async throws {
        let (c, s) = try await client("background")
        // Holding keys is not irreversible: no prompt.
        let lines = ["hold cmd", "press t", "release cmd"]
        var work = act(s, lines)
        for line in lines {
            let cmd = firstCmd(await c.until("computer.commands"))
            XCTAssertEqual(cmd["line"]?.string, line)
            try await ack(s, cmd)
        }
        let r1 = try await work.value
        XCTAssertFalse(r1.contains { $0.contains("denied") })
        XCTAssertTrue(s.held.value.isEmpty)
        // Deleting still asks, and a no is a no.
        work = act(s, [DELETE])
        let q = await c.until("confirm.request")
        try await s.receive(text("confirm.reply", ["confirm_id": q["confirm_id"]!, "approved": false]))
        let r2 = try await work.value
        XCTAssertTrue(r2.last!.contains("denied"))
        await s.close()
    }

    func testConfirmationsOffNeverAsks() async throws {
        let (c, s) = try await client("background", ["confirmations": false])
        XCTAssertFalse(s.confirmations)
        XCTAssertEqual(s.captureMode, "screen")
        let work = act(s, [DELETE])
        let cmd = firstCmd(await c.until("computer.commands"))
        XCTAssertEqual(cmd["line"]?.string, DELETE)
        try await ack(s, cmd)
        let r3 = try await work.value
        XCTAssertEqual(r3, ["\(DELETE) (ok)"])
        await s.close()
    }

    func testConsentConfirmationAndRevocation() async throws {
        let (c, s) = try await client()
        do {
            _ = try await s.call("set_mode", ["mode": "drive"])
            XCTFail("drive without consent")
        } catch {}
        try await s.receive(text("client.state", ["drive_consent": true]))
        _ = try await s.call("set_mode", ["mode": "drive"])
        var work = act(s, [DELETE])
        var q = await c.until("confirm.request")
        try await s.receive(text("confirm.reply", ["confirm_id": q["confirm_id"]!, "approved": false]))
        let r4 = try await work.value
        XCTAssertTrue(r4[0].contains("denied"))
        work = act(s, [DELETE])
        q = await c.until("confirm.request")
        try await s.receive(text("client.state", ["drive_consent": false]))
        do {
            _ = try await work.value
            XCTFail("the act should end with a ValueError")
        } catch {}
        _ = await c.until("computer.label.updated", ["label": "Paused"])
        XCTAssertEqual(s.mode, "dry-run")
        await s.close()
    }

    func testDriveConsentOmittedFromPlannerHints() async throws {
        let (_, s) = try await client()
        try await s.receive(text("client.state", ["drive_consent": false, "frontmost_app": "Notes"]))
        let hints = try await s.brain(planning: false).hints.joined(separator: "\n")
        XCTAssertFalse(hints.contains("drive_consent"))
        XCTAssertTrue(hints.contains("Notes"))
        await s.close()
    }

    func testWireGateHonorsRiskCheckOffInDryRunOnly() throws {
        let cfg = config()
        cfg.riskCheck = "off"
        let s = try Session(cfg)
        XCTAssertEqual(s.mode, "dry-run")
        XCTAssertEqual(try WireGate(s, nil).gate.mode, "off")
        for mode in ["background", "drive"] {
            s.mode = mode
            let g = try WireGate(s, nil)
            XCTAssertEqual(g.gate.mode, "mutating")
            XCTAssertTrue(g.gate.live)
        }
        s.tasks.close()
    }

    func testInspectOverlayAndSay() async throws {
        let (c, s) = try await client()
        let result = act(s, ["inspect 1 2 30 40", "say \"look\""])
        let ink = await c.until("ink.draw", ["shape": "rect"])
        XCTAssertEqual(ink["params"]?["w"], 30)
        try await ack(s, firstCmd(await c.until("computer.commands")))
        _ = await c.until("say", ["text": "look"])
        try await ack(s, firstCmd(await c.until("computer.commands")))
        let r5 = try await result.value
        XCTAssertEqual(r5.count, 2)
        await s.close()
    }

    func testNackStopsPendingAndRequiresFreshFrame() async throws {
        let (c, s) = try await client()
        try await s.receive(text("input.text.append", ["text": "test"]))
        _ = await c.until("computer.commands")
        try await s.receive(text("computer.input.nack", ["scope": "user-input", "cmd_ids": .array([])]))
        _ = await c.until("computer.label.updated", ["label": "Paused"])
        _ = await c.until("task.updated", ["state": "stopped"])
        XCTAssertTrue(s.job?.done ?? true)
        try await s.receive(text("input.text.append", ["text": "retry"]))
        _ = await c.until("computer.label.updated", ["label": "Thinking"])
        try await Task.sleep(nanoseconds: 20_000_000)
        try await s.receive(.binary(Self.frame(18, 1)))
        let seqCmd = firstCmd(await c.until("computer.commands"))
        XCTAssertEqual(seqCmd["seq"], 18)
        await s.close()
    }

    func testRegionFreshness() async throws {
        let s = try Session(config())
        try s.media(Self.frame())
        let old = s.ring.newest()!
        let cmd = STCommands.parseLine("click 5 5")!.command!
        try s.media(Self.frame(18))
        XCTAssertFalse(STServerDispatch.stale(cmd, old, s.ring.newest(), old.t + 2, codec: nil))
        try s.media(Self.frame(19, 1))
        XCTAssertFalse(STServerDispatch.stale(cmd, old, s.ring.newest(), old.t + 1, codec: nil))
        XCTAssertTrue(STServerDispatch.stale(cmd, old, s.ring.newest(), old.t + 2, codec: nil))
        s.tasks.close()
    }

    func testMalformedMediaDoesNotEndSession() async throws {
        let (c, s) = try await client()
        for bad: Incoming in [
            .binary(Data("bad".utf8)), .binary(STServerSession.header(1, .nan, 18) + Self.jpeg()),
            .text("{\"type\":\"client.state\",\"data\":{\"held\":null}}"), .text("{\"type\":\"client.state\",\"data\":[]}"),
            .binary(Self.frame(16)), .binary(STServerSession.header(2, 1, 2) + Data("x".utf8)),
            .binary(STServerSession.header(1, 1, 18) + Data("bad".utf8)),
        ] {
            do {
                try await s.receive(bad)
                XCTFail("\(bad) was accepted")
            } catch {}
        }
        try await s.receive(.binary(Self.frame(18)))
        try await s.receive(text("input.text.append", ["text": "continue"]))
        let seqCmd = firstCmd(await c.until("computer.commands"))
        XCTAssertEqual(seqCmd["seq"], 18)
        await s.close()
    }

    // MARK: tests/test_pointer.py's session tests

    func testSessionBuildsAPointerOnlyForATargetAppClient() async throws {
        let cfg = config()
        cfg.pointer = "dexter:ws://127.0.0.1:8770/ws"
        let local = try Session(cfg)
        XCTAssertNil(try local.pointer())  // local capture is the whole display
        let remote = try Session(cfg, send: { _ in })
        XCTAssertNil(try remote.pointer())  // no target app
        remote.targetApp = "FixtureApp"
        XCTAssertNil(try remote.pointer())  // whole-screen capture: never the pointer lane
        remote.captureMode = "app"  // Private mode: only the app's windows
        XCTAssertNotNil(try remote.pointer())
        let lane = try await remote.brain().pointer
        XCTAssertTrue(lane is DexterPointer)  // wired into the brain as its lane
        remote.cfg = config()
        XCTAssertNil(try remote.pointer())  // off by default
        func create(_ target: STPyJSON?, _ extra: STPyDict = [:]) throws -> Session {
            let s = try Session(cfg, send: { _ in })
            var d: STPyDict = ["modes": ["dry-run"]]
            if let target { d["target_app"] = target }
            for (k, v) in extra { d[k] = v }
            try s.create(d)
            return s
        }
        XCTAssertEqual(try create("FixtureApp").targetApp, "FixtureApp")
        XCTAssertTrue(try create("FixtureApp").privateCapture)  // a client from before capture modes
        XCTAssertTrue(try create("FixtureApp", ["capture": "app"]).privateCapture)
        XCTAssertFalse(try create("FixtureApp", ["capture": "screen"]).privateCapture)
        XCTAssertEqual(try create(nil).captureMode, "screen")
        XCTAssertThrowsError(try create("FixtureApp", ["capture": "everything"]))
        XCTAssertNil(try create("").targetApp)  // no target app: no pointer
        for bad: STPyJSON in [5, .string(String(repeating: "x", count: 300)), "a\nb"] {
            XCTAssertThrowsError(try create(bad))
        }
    }

    final class ScriptedPointer: BrainPointer, @unchecked Sendable {
        let name = "scripted"
        let lines: [String]
        var calls: [(String, Bool)] = []
        init(_ lines: [String]) { self.lines = lines }
        func point(_ instruction: String, frames: FrameSource, dispatch: @escaping (String) async throws -> Bool,
                   shouldStop: @escaping @Sendable () -> Bool, stopAfterPress: Bool) async throws -> PointResult
        {
            calls.append((instruction, stopAfterPress))
            for line in lines where !(try await dispatch(line)) { return PointResult("stopped", detail: "denied", lines: lines) }
            return PointResult("done", lines: lines)
        }
    }

    /// A point line in background mode: each pointer line gets a cmd id, the gate and a computer.commands round
    /// trip in background mode; nothing else.
    func testBackgroundPointGoesThroughSessionBrainAndWireSink() async throws {
        let pointer = ScriptedPointer(["move 150 100", "click 200 150"])
        let c = WireClient()
        let s = try Session(config(), send: { c.push($0) })
        s.pointerLane = { $0.targetApp != nil ? pointer : nil }
        try s.create(["mode": "background", "modes": ["dry-run", "background"], "target_app": "FixtureApp"])
        try await s.receive(.binary(STServerSession.header(1, 0.5, 17) + Self.jpeg(400, 300)))
        _ = await s.ring.waitFirst()
        XCTAssertEqual(s.targetApp, "FixtureApp")
        XCTAssertEqual(s.mode, "background")
        _ = c.drain()
        let work = act(s, ["point \"Click the Search button\""])
        var sent: [(String, String, STPyDict?)] = []
        var safety = 0
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            for e in c.drain() {
                let data = e["data"]!.object!
                switch e["type"]!.string! {
                case "computer.safety.started": safety += 1
                case "confirm.request":
                    try await s.receive(text("confirm.reply", ["confirm_id": data["confirm_id"]!, "approved": true]))
                case "computer.commands":
                    let item = firstCmd(data)
                    sent.append((item["line"]!.string!, item["mode"]!.string!, item["target"]?.object))
                    try await s.receive(text("computer.command.results", ["results": .array([.object([
                        "cmd_id": item["cmd_id"]!, "at": 1, "ok": true, "error": "",
                    ])])]))
                default: break
                }
            }
            if sent.count == 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let confirmed = try await work.value
        XCTAssertEqual(sent.map { [$0.0, $0.1] }, [["move 150 100", "background"], ["click 200 150", "background"]])
        XCTAssertEqual(sent.last?.2?["x"], 200)  // pixels, never a grid rewrite
        XCTAssertEqual(sent.last?.2?["y"], 150)
        XCTAssertEqual(safety, 2)  // one gate per pointer line; the point line itself is never sent
        XCTAssertEqual(pointer.calls.map(\.0), ["Click the Search button"])
        XCTAssertEqual(pointer.calls.map(\.1), [false])  // live mode: no stop after press
        XCTAssertTrue(confirmed.last!.hasPrefix("point \"Click the Search button\" (pointer done"), confirmed.last!)
        await s.close()
    }

    // MARK: tests/test_gate_preview.py

    /// Every event of one typed task with a planner that writes `lines`: commands acknowledged, confirmations
    /// answered with `approve`, until the task ends.
    func runTask(_ lines: [String], mode: String = "dry-run", approve: Bool = true) async throws
        -> ([STPyJSON], [String])
    {
        let script = lines.map { $0 + "\n" }.joined()
        let env = SessionEnv(provider: { _, _ in FakeProvider("", script: [script]) })
        let (c, s) = try await client(mode, ["platform": "macos"], env: env)
        _ = c.drain()
        try await s.receive(text("input.text.append", ["text": "do the task"]))
        var seen: [STPyJSON] = []
        let deadline = Date().addingTimeInterval(5)
        loop: while Date() < deadline {
            for e in c.drain() {
                seen.append(e)
                let d = e["data"]!.object!
                switch e["type"]!.string! {
                case "computer.commands":
                    for cmd in d["cmds"]!.array! { try await ack(s, cmd.object!) }
                case "confirm.request":
                    try await s.receive(text("confirm.reply", ["confirm_id": d["confirm_id"]!, "approved": .bool(approve)]))
                case "task.updated" where d["state"] == "done" || d["state"] == "stopped":
                    break loop
                default: break
                }
            }
            try await Task.sleep(nanoseconds: 3_000_000)
        }
        await s.stop()
        let acted = s.acted.map(\.2)
        await s.close()
        return (seen, acted)
    }

    func withdrawn(_ seen: [STPyJSON]) -> [STPyJSON] {
        seen.filter { $0["type"] == "computer.safety.finished" && $0["data"]?["withdrawn"] == .bool(true) }
            .map { $0["data"]!["cmd_id"]! }
    }

    func testStartedCarriesTheTargetBeforeTheGateAnswers() async throws {
        let (seen, acted) = try await runTask(["click 4 6", "done \"ok\""])
        let kinds = seen.map { $0["type"]!.string! }
        let started = seen[kinds.firstIndex(of: "computer.safety.started")!]["data"]!.object!
        XCTAssertEqual(started["target"], .object(["x": 4, "y": 6, "display": 7]))
        XCTAssertEqual(started["frame_seq"], 17)
        let first = seen.first { $0["type"] == "computer.commands" }!["data"]!["cmds"]!.array![0].object!
        XCTAssertEqual(first["cmd_id"], started["cmd_id"])
        XCTAssertEqual(first["target"], started["target"])
        XCTAssertLessThan(kinds.firstIndex(of: "computer.safety.started")!, kinds.firstIndex(of: "computer.commands")!)
        XCTAssertEqual(acted, ["click 4 6"])
        XCTAssertEqual(withdrawn(seen), [])  // test_a_sent_line_is_never_withdrawn
    }

    func testLinesWithoutAPointSendNoTarget() async throws {
        let (seen, _) = try await runTask(["say \"hello\"", "done \"ok\""])
        let started = seen.filter { $0["type"] == "computer.safety.started" }.map { $0["data"]!.object! }
        XCTAssertFalse(started.isEmpty)
        XCTAssertTrue(started.allSatisfy { $0["target"] == nil && $0["frame_seq"] == nil })
    }

    func testAPlannedTaskEndsDoneWithClockReports() async throws {
        let (seen, acted) = try await runTask(["click 4 6", "done \"ok\""])
        let kinds = seen.map { $0["type"]!.string! }
        XCTAssertTrue(kinds.contains("clock.report"))
        XCTAssertTrue(seen.contains { $0["type"] == "task.updated" && $0["data"]?["state"] == "done" })
        XCTAssertEqual(acted, ["click 4 6"])
    }
}
