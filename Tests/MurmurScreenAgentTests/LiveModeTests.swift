// Live mode's portable half (LiveMode.swift) and the brain side of a Live session as MacLiveAgent drives it: the
// client's messages through BrainLink to a real Session, with a fake realtime socket and Murmur's key lookup. Nothing
// leaves the machine.

import Foundation
import XCTest
@testable import StarlingBrain
@testable import MurmurScreenAgent

/// A realtime socket that records what was asked and stays quiet until cancelled.
final class QuietSocket: LiveWsConnection, @unchecked Sendable {
    let lock = NSLock()
    var sent: [String] = []
    func send(_ text: String) async throws { lock.withLock { sent.append(text) } }
    func recv() async throws -> String {
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
        throw CancellationError()
    }
    func close() async {}
}

final class Wire: @unchecked Sendable {
    let lock = NSLock()
    var events: [STPyJSON] = []
    func push(_ o: Outgoing) {
        if case .text(let t) = o, let v = try? STPy.jsonLoads(t) { lock.withLock { events.append(v) } }
    }
    func states() -> [STPyDict] {
        lock.withLock { events }.filter { $0["type"] == .string("live.state") }.compactMap { $0["data"]?.object }
    }
}

final class LiveModeTests: XCTestCase {
    func testCommandEngineUsesOneBrainAndMigratesOldSettings() {
        let d = UserDefaults(suiteName: "LiveModeTests-\(UUID())")!
        XCTAssertEqual(CommandEngine.stored(d), .newBrain)  // the default
        d.set(false, forKey: "useNewAgentBrain")
        XCTAssertEqual(CommandEngine.stored(d), .newBrain)  // old off switch cannot restore the retired path
        d.set("murmur", forKey: "commandEngine")
        XCTAssertEqual(CommandEngine.stored(d), .newBrain)  // old picker choice also migrates
        CommandEngine.store(.live, d)
        XCTAssertEqual(CommandEngine.stored(d), .live)
        XCTAssertTrue(d.bool(forKey: "useNewAgentBrain"))
        CommandEngine.store(.newBrain, d)
        XCTAssertTrue(d.bool(forKey: "useNewAgentBrain"))
        XCTAssertEqual(LiveModel.stored(d), .gemini)
        d.set("qwen", forKey: "liveModel")
        XCTAssertEqual(LiveModel.stored(d), .qwen)
    }

    func testModelsAndConfig() throws {
        XCTAssertEqual(LiveModel.allCases.map(\.spec), ["openai-realtime", "gemini-live", "qwen", "sarvam"])
        XCTAssertEqual(LiveModel.allCases.map(\.keyVendor), ["openai", "gemini", "dashscope", "sarvam"])
        XCTAssertEqual(LiveModel.allCases.filter { !$0.isRealtime }, [.sarvam])  // SarvamLive, not the brain's live
        for m in LiveModel.allCases where m.isRealtime {
            let cfg = LiveMode.config(m)
            XCTAssertEqual(cfg.liveProvider, m.spec)
            XCTAssertEqual(cfg.keyEnvs[m.keyVendor], [])  // Murmur's key only, never the environment
            XCTAssertEqual(cfg.decider, "local")
            XCTAssertEqual(cfg.grounder.isEmpty, m != .gemini)
            // Every model is one the brain's make_backend knows.
            XCTAssertNoThrow(try STLive.makeBackend(m.spec, key: { _ in "k" }, baseUrl: { try cfg.baseUrl($0) }))
        }
        // OpenAI Realtime with Murmur's OpenAI commands model: that model finds targets (same company, same key); the
        // safety gate's questions stay with the offline check (no delay before each click).
        let open = LiveMode.config(.openai, helperModel: "gpt-6-luna")
        XCTAssertEqual(open.grounder, "openai:gpt-6-luna")
        XCTAssertEqual(open.liveChooser, "structured:openai:gpt-6-luna")
        XCTAssertEqual(open.decider, "local")
        // Never another company's model for Gemini or Qwen, and nothing without a helper.
        XCTAssertEqual(LiveMode.config(.qwen, helperModel: "gpt-6-luna").grounder, "")
        XCTAssertEqual(LiveMode.config(.qwen, helperModel: "gpt-6-luna").liveChooser, "")
        XCTAssertEqual(LiveMode.config(.openai).liveChooser, "")
    }

    func testEndMessages() {
        XCTAssertNil(LiveMode.endMessage(error: nil, model: .openai))  // the user ended it
        XCTAssertEqual(LiveMode.endMessage(error: "live session closed", model: .gemini), "Gemini Live ended the session.")
        XCTAssertEqual(LiveMode.endMessage(error: "ProviderError: no Gemini API key (set GEMINI_API_KEY)", model: .gemini),
                       "Live mode needs a Gemini Live key: add it in Murmur's settings (Commands → Live mode).")
        XCTAssertEqual(LiveMode.endMessage(error: "boom", model: .qwen), "Live mode stopped: boom")
        // The brain's error type in front is dropped: what's shown is the reason itself.
        XCTAssertEqual(LiveMode.endMessage(error: "ConnectionError: api.openai.com didn't accept the key (HTTP 401). Check it, or make a new one.", model: .openai),
                       "Live mode stopped: api.openai.com didn't accept the key (HTTP 401). Check it, or make a new one.")
        XCTAssertEqual(LiveMode.endMessage(error: "TimeoutError: api.openai.com didn't answer within 15 s.", model: .openai),
                       "Live mode stopped: api.openai.com didn't answer within 15 s.")
    }

    /// session.create as MacLiveAgent's client sends it (drive, consented), then live.start with the model.
    func start(_ model: LiveModel, key: String?) async throws -> (Wire, BrainInbox, Session, QuietSocket, [LiveWsRequest]) {
        let wire = Wire()
        let socket = QuietSocket()
        final class Seen: @unchecked Sendable { var reqs: [LiveWsRequest] = [] }
        let seen = Seen()
        STLiveOpenAI.connector = { req in seen.reqs.append(req); return socket }
        STLiveGemini.sessionFactory = nil
        ScreenAgentBrain.useKeys { vendor in vendor == model.keyVendor ? key : nil }
        let session = try Session(LiveMode.config(model), send: { wire.push($0) })
        let inbox = BrainInbox()
        let served = Task { @BrainActor in await BrainLink.serve(session, inbox) }
        _ = served
        inbox.push(.text(#"{"type": "session.create", "data": {"modes": ["dry-run", "drive"], "mode": "drive", "drive_consent": true, "capture": "screen", "displays": [{"id": 1}]}}"#))
        inbox.push(.text(#"{"type": "live.start", "data": {"provider": "\#(model.spec)", "speak": false}}"#))
        for _ in 0..<200 where wire.states().isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        return (wire, inbox, session, socket, seen.reqs)
    }

    func testLiveStartsWithMurmursKeyAndEscTwiceEndsIt() async throws {
        defer { ScreenAgentBrain.useKeys(nil) }
        let (wire, inbox, _, socket, reqs) = try await start(.openai, key: "sk-test")
        let on = try XCTUnwrap(wire.states().first)
        XCTAssertEqual(on["on"], .bool(true), "\(on)")
        XCTAssertEqual(reqs.first?.headers.first?.1, "Bearer sk-test")
        XCTAssertTrue(socket.lock.withLock { socket.sent }.first?.contains("session.update") ?? false)
        // Esc twice: the client's kill switch.
        inbox.push(.text(#"{"type": "computer.input.nack", "data": {"scope": "escape", "cmd_ids": [], "released": []}}"#))
        for _ in 0..<200 where wire.states().count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        let off = try XCTUnwrap(wire.states().last)
        XCTAssertEqual(off["on"], .bool(false))
        XCTAssertNil(LiveMode.endMessage(error: off["error"]?.string, model: .openai))  // nothing to show
        inbox.finish()
    }

    func testWithoutAKeyLiveSaysWhereToAddIt() async throws {
        defer { ScreenAgentBrain.useKeys(nil) }
        for model in LiveModel.allCases where model != .sarvam {  // Sarvam Live is SarvamLive, not a brain-server provider
            let (wire, inbox, _, _, reqs) = try await start(model, key: nil)
            let off = try XCTUnwrap(wire.states().last, model.display)
            XCTAssertEqual(off["on"], .bool(false))
            XCTAssertTrue(reqs.isEmpty)  // no socket opened
            XCTAssertEqual(LiveMode.endMessage(error: off["error"]?.string, model: model),
                           "Live mode needs a \(model.display) key: add it in Murmur's settings (Commands → Live mode).",
                           "\(off)")
            inbox.finish()
        }
    }
}
