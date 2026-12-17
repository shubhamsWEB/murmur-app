// The session-level tests of Starling's tests/test_live.py (Starling @ e369e3e, MIT): a real `Session` with Live
// started by `Session.liveAgentFactory` (the Python's `live_start`) over the fake backend. live.start and Esc twice
// through the protocol with mic audio routed to the agent, a provider disconnect releasing the session for a restart,
// a late disconnect cleanup that must not turn off the replacement, scripted models' dry-run rule, a missing key
// keeping the session available, and startup errors closing the backend and hiding secrets and proxy passwords.

import Foundation
import XCTest
@testable import StarlingBrain

/// A backend around the fake one: counts closes, and can fail connect / close or hold close until released.
final class LSWrapped: LiveBackend, @unchecked Sendable {
    let inner: FakeLiveBackend
    let connectError: Error?
    let closeError: Error?
    let hold: LSHold?
    let lock = NSLock()
    var closes = 0

    init(_ inner: FakeLiveBackend, connectError: Error?, closeError: Error?, hold: LSHold?) {
        self.inner = inner
        self.connectError = connectError
        self.closeError = closeError
        self.hold = hold
    }

    var name: String { inner.name }
    var model: String { inner.model }
    var maxFps: Double { inner.maxFps }
    var audioRate: Int { inner.audioRate }
    var prefersCrops: Bool { inner.prefersCrops }
    var framesSent: Int { inner.framesSent }
    var reconnects: Int { inner.reconnects }
    var idleS: Double { inner.idleS }
    func connect(_ system: String, _ tools: [ToolSpec]) async throws {
        if let connectError { throw connectError }
        try await inner.connect(system, tools)
    }
    func sendAudio(_ pcm: [UInt8], _ rate: Int) async throws { try await inner.sendAudio(pcm, rate) }
    func sendFrame(_ frame: Frame, _ note: String) async throws -> Bool { try await inner.sendFrame(frame, note) }
    func sendText(_ text: String) async throws { try await inner.sendText(text) }
    func sendToolResult(_ callId: String, _ name: String, _ result: PyValue) async throws {
        try await inner.sendToolResult(callId, name, result)
    }
    func events() -> AsyncThrowingStream<LiveEvent, Error> { inner.events() }
    func close() async throws {
        lock.withLock { closes += 1 }
        if let hold {
            hold.closing.resume(())
            await hold.release.wait()
        }
        if let closeError { throw closeError }
        try await inner.close()
    }
}

final class LSHold: @unchecked Sendable {
    let closing = STLiveOnce<Void>()
    let release = STLiveOnce<Void>()
}

final class LSMade: @unchecked Sendable {
    let lock = NSLock()
    var agents: [LiveAgent] = []
    var backends: [LSWrapped] = []
}

struct LSOpts {
    var connectError: Error?
    var closeError: Error?
    var holdFirstClose: LSHold?
}

final class LiveSessionTests: XCTestCase {
    /// `local_session()`: the Python's test config, a frame in the ring, Live made by the session factory; every
    /// backend and agent it makes is kept.
    func session(_ opts: LSOpts = LSOpts()) throws -> (Session, WireClient, LSMade) {
        var cfg = Config()
        cfg.provider = "fake:scripted"
        cfg.decider = "local"
        cfg.grounder = ""
        cfg.liveProvider = "fake:fixture"
        let made = LSMade()
        let make: Session.LiveBackendMaker = { spec, cfg in
            let real = try STLive.makeBackend(spec, cfg, silenceMs: cfg.liveSilenceMs)
            guard spec.hasPrefix("fake") else { return real }
            let inner = STLiveFake.create(String(spec.split(separator: ":", maxSplits: 1).last ?? ""), silenceMs: cfg.liveSilenceMs)
            return made.lock.withLock {
                let w = LSWrapped(inner, connectError: opts.connectError, closeError: opts.closeError,
                                  hold: made.backends.isEmpty ? opts.holdFirstClose : nil)
                made.backends.append(w)
                return w
            }
        }
        let env = SessionEnv(live: Session.liveAgentFactory(makeBackend: make, onStart: { a in
            made.lock.withLock { made.agents.append(a) }
        }))
        let client = WireClient()
        let s = try Session(cfg, send: { client.push($0) }, env: env)
        s.ring.push(Frame(Data([0xFF, 0xD8, 0xFF, 0xD9]), 1280, 831, s.clock.now()))
        return (s, client, made)
    }

    func liveNow(_ s: Session, _ made: LSMade) -> LiveAgent? {
        made.lock.withLock { made.agents }.last { s.isLive($0) }
    }

    func states(_ c: WireClient) -> [STPyJSON] {
        c.lock.withLock { c.events }.filter { $0["type"] == .string("live.state") }.map { $0["data"]! }
    }

    func receive(_ s: Session, _ kind: String, _ data: STPyJSON) async throws {
        try await s.receive(.text(STPy.jsonDumps(.object(["type": .string(kind), "data": data]))))
    }

    func tone(_ seconds: Double) -> Data {
        let n = Int(seconds * 24000)
        var out = Data()
        for i in 0..<n {
            let v = Int16(0.3 * 32767 * sin(2 * Double.pi * 440 * Double(i) / 24000))
            withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    func testLiveProtocolEventsRouteAudioAndStop() async throws {
        let (s, c, made) = try session()
        try await receive(s, "live.start", .object([:]))
        let agent = try XCTUnwrap(liveNow(s, made))
        try s.media(Data([2]) + Data(count: 12) + tone(0.04))
        try await Task.sleep(nanoseconds: 50_000_000)
        let heard = agent.metrics.audioS
        try await receive(s, "computer.input.nack", .object(["scope": "escape", "cmd_ids": .array([]), "released": .array([])]))
        XCTAssertGreaterThan(heard, 0)
        XCTAssertEqual(s.audio.count, 0)  // live audio is not buffered for push-to-talk
        XCTAssertNil(liveNow(s, made))  // Esc twice ends the live session
        XCTAssertEqual(states(c).count, 2)
        await s.close()
    }

    func testProviderDisconnectReleasesLiveSessionForRestart() async throws {
        let (s, c, made) = try session()
        try await s.liveStart()
        let old = try XCTUnwrap(liveNow(s, made))
        made.backends[0].inner.put(LiveEvent("closed"))
        _ = await STLiveAsync.race(timeout: 2) { await old.loopTasks[0].value }
        XCTAssertNil(liveNow(s, made))
        for t in old.loopTasks { _ = await STLiveAsync.race(timeout: 2) { await t.value } }
        XCTAssertEqual(made.backends[0].lock.withLock { made.backends[0].closes }, 1)
        await s.liveStop()  // A late client stop must not notify twice.
        try await s.liveStart()
        let new = try XCTUnwrap(liveNow(s, made))
        XCTAssertFalse(new === old)
        let st = states(c)
        XCTAssertEqual(st.map { $0["on"]! }, [.bool(true), .bool(false), .bool(true)])
        XCTAssertEqual(st[1]["error"], .string("live session closed"))
        await s.liveStop()
    }

    func testLateDisconnectCleanupDoesNotTurnOffReplacement() async throws {
        let hold = LSHold()
        let (s, c, made) = try session(LSOpts(holdFirstClose: hold))
        try await s.liveStart()
        let old = try XCTUnwrap(liveNow(s, made))
        made.backends[0].inner.put(LiveEvent("closed"))
        let closing: Void? = await STLiveAsync.race(timeout: 2) { await hold.closing.wait() }
        XCTAssertNotNil(closing)
        await s.liveStop()
        try await s.liveStart()
        let replacement = try XCTUnwrap(liveNow(s, made))
        hold.release.resume(())
        _ = await STLiveAsync.race(timeout: 2) { await old.loopTasks[0].value }
        XCTAssertFalse(replacement === old)
        XCTAssertTrue(s.isLive(replacement))
        let on = states(c).map { $0["on"]! }
        XCTAssertEqual(on.last, .bool(true))
        XCTAssertLessThanOrEqual(on.filter { $0 == .bool(false) }.count, 1, "\(on)")
        await s.liveStop()
    }

    func testScriptedModelsNeedDryRunOrADeclaredTargetApp() async throws {
        let (s, _, _) = try session()
        s.modes = ["dry-run", "background", "drive"]
        s.mode = "background"
        let dry = s.scriptedOk("dry-run"), bgNoTarget = s.scriptedOk("background")
        try await s.liveStart()
        let act = try await s.liveAct(["press enter"])
        s.targetApp = "FixtureApp"
        let bgTarget = s.scriptedOk("background")
        s.consent = true
        let driveTarget = s.scriptedOk("drive")
        await s.liveStop()
        XCTAssertTrue(dry && !bgNoTarget && bgTarget && !driveTarget)
        XCTAssertTrue(act[0].hasPrefix("denied"), "\(act)")
    }

    func testLiveMissingKeyKeepsSessionAvailableForRetry() async throws {
        let saved = ["GEMINI_API_KEY", "GOOGLE_API_KEY"].map { ($0, ProcessInfo.processInfo.environment[$0]) }
        for (k, _) in saved { unsetenv(k) }
        defer { for (k, v) in saved { if let v { setenv(k, v, 1) } } }
        let (s, c, made) = try session()
        let spec = "gemini-live:gemini-4-live"
        try await receive(s, "live.start", .object(["provider": .string(spec)]))
        XCTAssertNil(liveNow(s, made))
        let last = try XCTUnwrap(states(c).last)
        XCTAssertEqual(last["on"], .bool(false))
        XCTAssertEqual(last["provider"], .string(spec))
        XCTAssertTrue(last["error"]?.string?.contains("GEMINI_API_KEY") ?? false, "\(last)")
        try await receive(s, "live.start", .object([:]))
        XCTAssertNotNil(liveNow(s, made))
        await s.close()
    }

    func testLiveConnectionFailureClosesBackendAndRedactsError() async throws {
        let secret = "synthetic-proxy-token"
        setenv("TEST_PROXY_TOKEN", secret, 1)
        defer { unsetenv("TEST_PROXY_TOKEN") }
        let error = PyException("ImportError", "python-socks required for socks5://user:proxy-pass@localhost\n\(secret)")
        let (s, c, made) = try session(LSOpts(connectError: error, closeError: PyException("RuntimeError", "cleanup failed")))
        try await receive(s, "live.start", .object([:]))
        XCTAssertEqual(made.backends[0].lock.withLock { made.backends[0].closes }, 1)
        XCTAssertNil(liveNow(s, made))
        let shown = states(c).last?["error"]?.string ?? ""
        XCTAssertTrue(shown.contains("python-socks") && !shown.contains(secret) && !shown.contains("proxy-pass"), shown)
        await s.close()
    }

    func testLiveStartErrorHidesProxyPasswordsWithSlashOrAt() async throws {
        for password in ["ab/Pr0xyS3cretPw", "ab@Pr0xyS3cretPw", "ab/c@Pr0xy:S3cret"] {
            let quoted = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))!
            setenv("SOCKS_PROXY", "socks5://user:\(quoted)@127.0.0.1:9", 1)
            defer { unsetenv("SOCKS_PROXY") }
            let url = "socks5://user:\(password)@127.0.0.1:9"
            let (s, c, made) = try session(LSOpts(connectError: PyException("ValueError", "InvalidProxy: \(url) (password \(password) rejected)")))
            try await receive(s, "live.start", .object([:]))
            XCTAssertNil(liveNow(s, made))
            let shown = states(c).last?["error"]?.string ?? ""
            await s.close()
            XCTAssertTrue(shown.contains("InvalidProxy") && shown.contains("127.0.0.1:9"), shown)
            XCTAssertTrue(!shown.contains("Pr0xy") && !shown.contains("S3cret"), shown)
        }
    }
}
