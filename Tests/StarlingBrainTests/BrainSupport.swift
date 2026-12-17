// Test setup for Brain/Loop.swift: tests/test_brain.py's `make` (a brain on the fakes) and the deciders the Python
// tests subclass FakeDecider into.

import StarlingBrain
import Foundation

let brainDisplay = DisplayGeometry(1, 0, 0, 1512, 982, 2.0)

struct DecideCall: Equatable {
    var questions: [String]
    var text: String
    var images: Int
}

/// decide/fake.py's FakeDecider, plus the deciders the Python tests make of it (`mode`).
final class ScenarioDecider: Decider, @unchecked Sendable {
    let name = "fake"
    let lock = NSLock()
    var answers: STPyDict
    let mode: String?
    var delayS = 0.0
    private var recorded: [DecideCall] = []
    /// Called on every risk question (the takeover-while-deciding test).
    var onRisk: (() -> Void)?

    init(_ answers: STPyDict, mode: String? = nil) {
        self.answers = answers
        self.mode = mode
    }

    var calls: [DecideCall] { lock.lock(); defer { lock.unlock() }; return recorded }

    func record(_ c: DecideCall) { lock.lock(); recorded.append(c); lock.unlock() }

    static func float(_ v: STPyJSON) -> Double {
        if case .bool(let b) = v { return b ? 1 : 0 }
        return v.number ?? 0
    }

    func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer] {
        let names = questions.map(\.name)
        let call = DecideCall(questions: names, text: text, images: images.count)
        switch mode {
        case "release_risky":
            lock.lock(); answers = ["risk": .int(STPy.contains(text, "Proposed action: release") ? 4 : 0), "step_done": 0.0]; lock.unlock()
        case "press_risky":
            lock.lock(); answers = ["risk": .int(STPy.contains(text, "Proposed action: press") ? 4 : 0), "step_done": 0.0]; lock.unlock()
        case "step_done_timeout" where names[0] == "step_done":
            record(call)
            throw DecideError.other(typeName: "TimeoutError", message: "offline test")
        case "no_probability":
            record(call)
            return [Answer("step_done", "predicate", backend: "fake")]
        case "step_done_error" where names[0] == "step_done":
            record(call)
            throw DecideError.value(typeName: "ValueError", message: "bad reply " + String(repeating: "x", count: 200))
        default: break
        }
        if names.contains("risk"), let f = onRisk {
            f()
            await Task.yield()
        }
        record(call)
        if delayS > 0 { try await Task.sleep(nanoseconds: UInt64(delayS * 1e9)) }
        lock.lock()
        let a = answers
        lock.unlock()
        return questions.map { q in
            var v = a[q.name]
            if case .null? = v { v = Optional.none }
            var ans = Answer(q.name, q.kind, backend: "fake")
            switch q.kind {
            case "predicate": ans.probability = v.map(Self.float) ?? 0.5
            case "choice": ans.choice = v?.string ?? q.options?.first
            default: ans.score = v.map(Self.float) ?? 0.0
            }
            return ans
        }
    }
}

/// The executor of the tests: the brain's own, pushing a changed frame after each line when the test says the
/// screen moves (test_brain.py `_screen_moves_after_each_action`), and running a test's own hook.
final class TestExecutor: Executor, @unchecked Sendable {
    enum Moves { case never, each, first(Int) }
    var moves: Moves = .never
    var ring: FrameRing?
    var size = (1280, 831)
    var withDisplay = true
    var count = 0
    var after: ((Command) -> Void)?

    override func execute(_ cmd: Command, _ frame: Frame?) async throws -> ExecResult {
        let res = try await super.execute(cmd, frame)
        count += 1
        let push: Bool
        switch moves {
        case .never: push = false
        case .each: push = true
        case .first(let k): push = count <= k
        }
        if push, let ring {
            let t = ring.newest()?.t ?? 0
            ring.push(Frame(Data([0xff, 0xd8, 0x6d, UInt8(ring.seq % 256)]), size.0, size.1, t,
                            display: withDisplay ? brainDisplay : nil))
        }
        after?(cmd)
        return res
    }
}

struct BrainSpec {
    var scripts: [String]
    var chunk = 5
    var delayS = 0.0
    var unreliableSeed: Int?
    var restartAfter: Int?
    var answers: STPyDict? = ["risk": 0, "step_done": 0.9]
    var deciderMode: String?
    var cfg = BrainConfig(maxTurns: 3)
    var gatePlatform: String?
    var gateLive = false
    var gateConfirmations = true
    var confirm: Bool?
    var executorLive = false
    var moves: TestExecutor.Moves = .never
    var frame = (1280, 831)
    var withDisplay = true

    init(_ scripts: [String]) { self.scripts = scripts }

    /// test_brain.py `_live`: live, app_response_timeout 0.01 s, six turns, step_done 0.1.
    static func live(_ scripts: [String]) -> BrainSpec {
        var s = BrainSpec(scripts)
        s.cfg.dryRun = false
        s.cfg.appResponseTimeoutS = 0.01
        s.cfg.maxTurns = 6
        s.answers = ["risk": 0, "step_done": 0.1]
        return s
    }
}

final class Lines: @unchecked Sendable {
    let lock = NSLock()
    var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

@BrainActor
struct Made {
    let brain: Brain
    let provider: FakeProvider
    let backend: DryRunBackend
    let decider: ScenarioDecider?
    let gate: SafetyGate
    let ring: FrameRing
    let executor: TestExecutor
    let killswitch: KillSwitch
    let telemetryPath: String
    let telemetry: Telemetry
    let asked: Lines
    let prints: Lines

    var posted: [OSEvent] { backend.posted }
    var clicks: Int { backend.posted.filter { $0.kind == "mouse_down" }.count }
    var typed: [String] { backend.posted.filter { $0.kind == "unicode" }.map { $0.text ?? "" } }
    func context(_ i: Int) -> String { provider.calls[i].messages[1].content }

    func telemetryEvents() -> [STPyDict] {
        telemetry.close()
        return (try? STTelemetry.readRun(telemetryPath)) ?? []
    }
}

@BrainActor
func makeBrain(_ spec: BrainSpec) throws -> Made {
    let clock = SessionClock()
    let ring = FrameRing()
    ring.push(Frame(Data([0xff, 0xd8, 0x6a, 0x70, 0x65, 0x67]), spec.frame.0, spec.frame.1, 0.0,
                    display: spec.withDisplay ? brainDisplay : nil))
    let backend = DryRunBackend()
    let ks = KillSwitch()
    let provider = FakeProvider("", script: spec.scripts, chunk: spec.chunk, delayS: spec.delayS,
                                unreliableSeed: spec.unreliableSeed, restartAfter: spec.restartAfter)
    let decider = spec.answers.map { ScenarioDecider($0, mode: spec.deciderMode) }
    let asked = Lines()
    var confirm: ((Command, Verdict) async throws -> Bool)?
    if let yes = spec.confirm {
        confirm = { cmd, _ in
            asked.add(cmd.raw)
            return yes
        }
    }
    let gate = try SafetyGate(decider, confirm: confirm, live: spec.gateLive, confirmations: spec.gateConfirmations,
                              platform: spec.gatePlatform)
    let executor = TestExecutor(backend, clock, ks, live: spec.executorLive)
    executor.ring = ring
    executor.moves = spec.moves
    executor.size = spec.frame
    executor.withDisplay = spec.withDisplay
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("brain-loop-\(UUID().uuidString)").path
    let telemetry = try Telemetry(dir, clock, sessionId: "run")
    let prints = Lines()
    let brain = try Brain(provider: provider, decider: decider, ring: ring, executor: executor, gate: gate, clock: clock,
                          telemetry: telemetry, killswitch: ks, config: spec.cfg, printer: { prints.add($0) })
    return Made(brain: brain, provider: provider, backend: backend, decider: decider, gate: gate, ring: ring,
                executor: executor, killswitch: ks, telemetryPath: dir + "/run.jsonl", telemetry: telemetry,
                asked: asked, prints: prints)
}
