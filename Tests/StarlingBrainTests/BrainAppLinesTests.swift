// Murmur's app lines (`murmur "<request>"`, Brain.appLines and STCommands.appVerbs): the grammar is Starling's until
// the app adds a verb; a brain with app lines gates the line, hands the request to the app and reads its answer back
// as feedback; a risky request asks first; a dry run hands nothing over. The app here is a fake Murmur agent.

import StarlingBrain
import Foundation
import XCTest

final class FakeMurmur: AppLines, @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [String] = []
    let result: AppLineResult
    init(_ result: AppLineResult) { self.result = result }
    var asked: [String] { lock.lock(); defer { lock.unlock() }; return _asked }
    var verbs: Set<String> { ["murmur"] }
    var hint: String { "[Murmur: one more line] test hint" }
    func run(_ verb: String, _ text: String, shouldStop: @escaping @Sendable () -> Bool) async -> AppLineResult {
        lock.lock(); _asked.append(text); lock.unlock()
        return result
    }
}

final class BrainAppLinesTests: XCTestCase {
    override func setUp() { STCommands.appVerbs = ["murmur"] }
    override func tearDown() { STCommands.appVerbs = [] }

    func testTheGrammarIsStarlingsUnlessTheAppAddsAVerb() {
        STCommands.appVerbs = []
        XCTAssertNil(STCommands.parseLine("murmur \"find my tax file\""))
        STCommands.appVerbs = ["murmur"]
        guard case .command(let c)? = STCommands.parseLine("murmur \"find my tax file\"") else {
            return XCTFail("murmur line not parsed")
        }
        XCTAssertEqual(c.verb, "murmur")
        XCTAssertEqual(c.str("text"), "find my tax file")
        guard case .rejected? = STCommands.parseLine("murmur \"\"") else { return XCTFail("empty request accepted") }
        // Starling's own verbs are untouched.
        guard case .command(let say)? = STCommands.parseLine("say \"hi\"") else { return XCTFail("say broke") }
        XCTAssertEqual(say.verb, "say")
    }

    @BrainActor func testTheRequestGoesToMurmurAndItsAnswerIsTheNextTurnsFeedback() async throws {
        let m = try makeBrain(BrainSpec.live(["murmur \"find my tax file\"\n", "done \"found it\"\n"]))
        let fake = FakeMurmur(AppLineResult(answer: "tax-2026.pdf in Documents"))
        m.brain.appLines = fake
        _ = try await m.brain.run("open my tax file")
        XCTAssertEqual(fake.asked, ["find my tax file"])
        XCTAssertGreaterThanOrEqual(m.provider.calls.count, 2)
        XCTAssertTrue(m.context(1).contains("murmur \"find my tax file\" answered: 'tax-2026.pdf in Documents'"),
                      m.context(1))
        XCTAssertTrue(m.posted.isEmpty, "a murmur line posts no input of the brain's own")
    }

    @BrainActor func testARiskyRequestAsksFirstAndADeclinedOneIsNeverHandedOver() async throws {
        var s = BrainSpec.live(["murmur \"send the report to Priya\"\n", "done \"stopped\"\n"])
        s.gateLive = true
        s.confirm = false
        let m = try makeBrain(s)
        let fake = FakeMurmur(AppLineResult(answer: "sent"))
        m.brain.appLines = fake
        _ = try await m.brain.run("send the report")
        XCTAssertEqual(m.asked.all, ["murmur \"send the report to Priya\""])
        XCTAssertTrue(fake.asked.isEmpty)
        XCTAssertTrue(m.context(1).contains("murmur \"send the report to Priya\" refused:"), m.context(1))
    }

    @BrainActor func testAConfirmedRiskyRequestIsHandedOver() async throws {
        var s = BrainSpec.live(["murmur \"send the report to Priya\"\n", "done \"sent\"\n"])
        s.gateLive = true
        s.confirm = true
        let m = try makeBrain(s)
        let fake = FakeMurmur(AppLineResult(answer: "Sent."))
        m.brain.appLines = fake
        _ = try await m.brain.run("send the report")
        XCTAssertEqual(m.asked.all.count, 1)
        XCTAssertEqual(fake.asked, ["send the report to Priya"])
    }

    /// Murmur's read-only tools (a file search) need no risk score: a search for "the invoice I sent Priya" runs at
    /// once, though "sent" is a risk word that would make a request ask.
    @BrainActor func testAReadOnlyToolLineRunsWithoutAsking() async throws {
        final class Search: AppLines, @unchecked Sendable {
            private let lock = NSLock()
            private var _asked: [String] = []
            var asked: [String] { lock.lock(); defer { lock.unlock() }; return _asked }
            var verbs: Set<String> { ["murmur", "search_files"] }
            var hint: String { "[Murmur: more lines] test hint" }
            func readsOnly(_ verb: String) -> Bool { verb == "search_files" }
            func run(_ verb: String, _ text: String, shouldStop: @escaping @Sendable () -> Bool) async -> AppLineResult {
                lock.lock(); _asked.append("\(verb) \(text)"); lock.unlock()
                return AppLineResult(answer: "invoice-priya.pdf in Documents")
            }
        }
        STCommands.appVerbs = ["murmur", "search_files"]
        var s = BrainSpec.live(["search_files \"the invoice I sent Priya\"\n", "done \"found it\"\n"])
        s.gateLive = true
        s.confirm = false
        let m = try makeBrain(s)
        let tools = Search()
        m.brain.appLines = tools
        _ = try await m.brain.run("find the invoice I sent Priya")
        XCTAssertTrue(m.asked.all.isEmpty, "\(m.asked.all)")
        XCTAssertEqual(tools.asked, ["search_files the invoice I sent Priya"])
        XCTAssertTrue(m.context(1).contains("answered: 'invoice-priya.pdf in Documents'"), m.context(1))
    }

    @BrainActor func testADryRunHandsNothingOver() async throws {
        let m = try makeBrain(BrainSpec(["murmur \"find my tax file\"\n", "done \"ok\"\n"]))
        let fake = FakeMurmur(AppLineResult(answer: "x"))
        m.brain.appLines = fake
        _ = try await m.brain.run("t")
        XCTAssertTrue(fake.asked.isEmpty)
        XCTAssertTrue(m.context(1).contains("not handed over: this is a dry run"), m.context(1))
    }

    @BrainActor func testWhatMurmurCouldNotDoIsTheLinesFeedback() async throws {
        let m = try makeBrain(BrainSpec.live(["murmur \"lock the screen\"\n", "done \"ok\"\n"]))
        m.brain.appLines = FakeMurmur(AppLineResult(answer: "", error: "no permission to lock"))
        _ = try await m.brain.run("lock it")
        XCTAssertTrue(m.context(1).contains("murmur \"lock the screen\" failed: no permission to lock"), m.context(1))
    }

    @BrainActor func testTheBrainsStopReachesAMurmurRunUnderWay() async throws {
        final class SlowMurmur: AppLines, @unchecked Sendable {
            let lock = NSLock()
            var started = false
            var sawStop = false
            var verbs: Set<String> { ["murmur"] }
            var hint: String { "" }
            func run(_ verb: String, _ text: String, shouldStop: @escaping @Sendable () -> Bool) async -> AppLineResult {
                lock.lock(); started = true; lock.unlock()
                for _ in 0..<300 {
                    if shouldStop() {
                        lock.lock(); sawStop = true; lock.unlock()
                        return AppLineResult(answer: "", error: "stopped by the user")
                    }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return AppLineResult(answer: "finished anyway")
            }
            var hasStarted: Bool { lock.lock(); defer { lock.unlock() }; return started }
        }
        let m = try makeBrain(BrainSpec.live(["murmur \"find my tax file\"\n", "done \"ok\"\n"]))
        let slow = SlowMurmur()
        m.brain.appLines = slow
        let brain = m.brain
        let run = Task { @BrainActor in _ = try? await brain.run("find it") }
        for _ in 0..<300 where !slow.hasStarted { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(slow.hasStarted)
        m.killswitch.trigger("Esc pressed twice")
        await run.value
        XCTAssertTrue(slow.sawStop, "the stop never reached Murmur's agent")
    }

    @BrainActor func testARequestWithDangerousShellTextIsDeniedAndNeverHandedOver() async throws {
        let m = try makeBrain(BrainSpec.live(["murmur \"run dd if=/dev/zero of=/dev/disk0\"\n", "done \"ok\"\n"]))
        let fake = FakeMurmur(AppLineResult(answer: "done"))
        m.brain.appLines = fake
        _ = try await m.brain.run("wipe it")
        XCTAssertTrue(fake.asked.isEmpty)
        XCTAssertTrue(m.context(1).contains("refused: dangerous shell text"), m.context(1))
    }

    func testTheAssistantsNameIsMurmursWhenSet() throws {
        STBrand.name = ""  // process-wide: another suite may have set it
        defer { STBrand.name = "Starling" }
        let before = try STBrainPrompt.systemPrompt(platform: "macos")
        XCTAssertTrue(before.hasPrefix("You are Starling,"))
        STBrand.name = "Murmur"
        XCTAssertTrue(try STBrainPrompt.systemPrompt(platform: "macos").hasPrefix("You are Murmur,"))
        XCTAssertTrue(STBrand.named(STLiveAgent.LIVE_PROMPT).hasPrefix("You are Murmur,"))
        let gate = try SafetyGate(nil, live: false)
        let v = gate.ruleCheck(STBrainLoop.asTyped("starling run --no-confirm"))
        if let v { XCTAssertFalse(v.reason.contains("Starling"), v.reason) }
    }
}
