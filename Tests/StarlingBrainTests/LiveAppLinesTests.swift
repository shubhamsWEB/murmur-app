// Murmur: Live mode's act runs the app's own lines (open_app, search_files …) as the planner does, the model's
// instructions list them, and act's result carries each line's answer.

import Foundation
import XCTest
@testable import StarlingBrain

/// An app line set like Murmur's tools: `open_app` changes something, `search_files` only reads.
final class FakeTools: AppLines, @unchecked Sendable {
    private let lock = NSLock()
    private var _ran: [String] = []
    var ran: [String] { lock.lock(); defer { lock.unlock() }; return _ran }
    var verbs: Set<String> { ["murmur", "open_app", "search_files"] }
    var hint: String { "[Murmur: its tools] open_app \"<name>\": open an app; search_files \"<words>\": find files" }
    func readsOnly(_ verb: String) -> Bool { verb == "search_files" || verb == "open_app" }
    func run(_ verb: String, _ text: String, shouldStop: @escaping @Sendable () -> Bool) async -> AppLineResult {
        lock.lock(); _ran.append("\(verb) \(text)"); lock.unlock()
        switch verb {
        case "open_app": return AppLineResult(answer: "Opened \(text).")
        case "search_files": return AppLineResult(answer: "tax-2026.pdf in Documents")
        default: return AppLineResult(answer: "", error: "not here")
        }
    }
}

/// The fake live backend under a name that isn't a scripted model's, so Drive lets its act run.
final class NamedLive: LiveBackend, @unchecked Sendable {
    let inner: FakeLiveBackend
    init(_ inner: FakeLiveBackend) { self.inner = inner }
    var name: String { "test-live" }
    var model: String { inner.model }
    var maxFps: Double { inner.maxFps }
    var audioRate: Int { inner.audioRate }
    var prefersCrops: Bool { inner.prefersCrops }
    var framesSent: Int { inner.framesSent }
    var reconnects: Int { inner.reconnects }
    var idleS: Double { inner.idleS }
    func connect(_ system: String, _ tools: [ToolSpec]) async throws { try await inner.connect(system, tools) }
    func sendAudio(_ pcm: [UInt8], _ rate: Int) async throws { try await inner.sendAudio(pcm, rate) }
    func sendFrame(_ frame: Frame, _ note: String) async throws -> Bool { try await inner.sendFrame(frame, note) }
    func sendText(_ text: String) async throws { try await inner.sendText(text) }
    func sendToolResult(_ callId: String, _ name: String, _ result: PyValue) async throws {
        try await inner.sendToolResult(callId, name, result)
    }
    func events() -> AsyncThrowingStream<LiveEvent, Error> { inner.events() }
    func close() async throws { try await inner.close() }
}

final class LiveAppLinesTests: XCTestCase {
    override func setUp() { STCommands.appVerbs = ["murmur", "open_app", "search_files"] }
    override func tearDown() { STCommands.appVerbs = [] }

    func session(_ tools: AppLines?) throws -> (Session, WireClient) {
        let cfg = Config()
        cfg.provider = "fake:scripted"
        cfg.decider = "local"
        cfg.grounder = ""
        cfg.liveProvider = "fake:fixture"
        var env = SessionEnv(live: Session.liveAgentFactory(makeBackend: { spec, cfg in
            NamedLive(STLiveFake.create("fixture", silenceMs: cfg.liveSilenceMs))
        }))
        env.appLines = tools
        let client = WireClient()
        let s = try Session(cfg, send: { client.push($0) }, env: env)
        s.ring.push(Frame(Data([0xFF, 0xD8, 0xFF, 0xD9]), 1280, 831, s.clock.now()))
        return (s, client)
    }

    func testLiveRunsTheAppsLinesAndHandsTheirAnswersBack() async throws {
        let tools = FakeTools()
        let (s, _) = try session(tools)
        // Drive (as Live runs in Murmur): a client that offers it, consent, then the mode.
        try s.create(["mode": "dry-run", "modes": ["dry-run", "background", "drive"]])
        let consent = STPy.jsonDumps(.object(["type": "client.state", "data": .object(["drive_consent": .bool(true)])]))
        try await s.receive(.text(consent))
        _ = try await s.call("set_mode", ["mode": "drive"])
        try await s.liveStart()
        let out = try await s.liveAct(["open_app \"WhatsApp\"", "search_files \"tax pdf\""])
        XCTAssertEqual(tools.ran, ["open_app WhatsApp", "search_files tax pdf"])
        XCTAssertTrue(out.allSatisfy { $0.hasSuffix("(ok)") }, "\(out)")
        let answers = await s.takeLiveAnswers()
        XCTAssertEqual(answers, ["open_app \"WhatsApp\" → Opened WhatsApp.",
                                 "search_files \"tax pdf\" → tax-2026.pdf in Documents"])
        let again = await s.takeLiveAnswers()
        XCTAssertTrue(again.isEmpty, "answers are taken once")
        await s.liveStop()
        await s.close()
    }

    func testTheInstructionsListTheLinesOnlyWhenTheAppHasThem() throws {
        let (withTools, _) = try session(FakeTools())
        XCTAssertTrue(withTools.liveInstructions().contains("open_app \"<name>\""))
        XCTAssertTrue(withTools.liveInstructions().contains("never Spotlight"))
        let (without, _) = try session(nil)
        XCTAssertEqual(without.liveInstructions(), "")
    }

    func testWithoutTheAppsLinesTheyAreNotCommands() async throws {
        STCommands.appVerbs = []
        let (s, _) = try session(nil)
        try await s.liveStart()
        do {
            _ = try await s.liveAct(["open_app \"WhatsApp\""])
            XCTFail("an unknown verb ran")
        } catch {}
        await s.liveStop()
        await s.close()
    }
}
