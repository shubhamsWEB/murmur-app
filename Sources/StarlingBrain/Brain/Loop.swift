// Port of starling/brain/loop.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt): the planner loop.
//
// Per turn: take the newest frame, build context, stream the model, parse each complete line and push it onto a
// dispatch queue while the model keeps writing. A single dispatcher task runs safety -> executor in order. After the
// stream ends, wait for the screen to react, then start the next turn with the newest frame, held modifiers and
// confirmed commands.
//
// Swift shape. The Python runs on one asyncio loop; here that loop is the global actor `BrainActor`: the brain and
// every task it starts (the dispatcher, the streamed lines' safety assessments, the app-response watchers, the
// stale-plan watch, the overlapped step_done) run on it, so its state is touched by one task at a time and only
// changes hands at an `await`, as in the Python. Calls into the gate, the decider, the executor and the frame ring
// leave the actor and come back. A cancelled task (`Task.cancel()`) stops at its next wait, as an asyncio task gets
// CancelledError there; awaiting a task passes a cancel on to it, as asyncio does. `interrupt` is safe from any
// thread (the input monitor). The app's brain (server/dispatch.py's SessionBrain) subclasses `Brain`: the methods it
// overrides are `open`.

import Foundation
import StarlingCore

/// The brain's event loop: the Python's single asyncio loop.
@globalActor public actor BrainActor {
    public static let shared = BrainActor()
}

/// Module-level names of brain/loop.py.
public enum STBrainLoop {
    /// Murmur: an app line's request as the line the gate's text rules read: `type "<request>"`.
    public static func asTyped(_ text: String) -> Command {
        Command("type", STPyDict([("text", .string(text))]), "type \(STCommands.quote(text))", 0)
    }

    /// DEICTIC
    public static let DEICTIC = PyPattern(#"\b(this|that|these|those|here|there|it)\b"#, ignoreCase: true)
    /// How long a run or batch that ends on an error, a cancel or a closed connection waits for the move back and
    /// release that let go of the mouse.
    public static let LET_GO_TIMEOUT_S = 3.0
    /// The CLI input monitor's interrupt for a key the user pressed: while a terminal confirmation is open it is the
    /// user's answer, not a takeover.
    public static let ANSWER_KEY = "user key_down"
    public static let ANSWER_GRACE_S = 0.1
    /// RETURN_KEYCODES: Return and keypad Enter on a Mac, VK_RETURN on Windows (the brain's own OS). Settable.
    nonisolated(unsafe) public static var RETURN_KEYCODES: Set<Int> = STActKeys.hostIsWindows ? [0x0D] : [36, 76]
    /// The sink saw a stop after its last await before posting the line: the line was never sent.
    public static let STOPPED_BEFORE_SEND = "stopped_before_send"
    /// Roles that keep keyboard focus once clicked or pressed ("field" and "combobox": the Rust clients' roles).
    public static let TEXT_ROLES: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "field",
                                                 "combobox"]

    static func keys(_ cmd: Command) -> [String] { (cmd.args["keys"]?.array ?? []).compactMap(\.string) }

    /// `moves_focus(cmd)`: a line after which keyboard focus may be somewhere else.
    public static func movesFocus(_ cmd: Command) -> Bool {
        let v = cmd.verb
        if ["el_focus", "el_type", "el_press", "click", "double", "drag", "open", "type"].contains(v) { return true }
        if v == "hold" || v == "release" {
            // Any key but a lone modifier.
            let k = cmd.args["key"]?.string
            return k == "all" || !(k.map { STSafetyGate.MODIFIER_KEYS.contains($0) } ?? false)
        }
        // Every press but plain modifiers.
        return v == "press" && !Set(keys(cmd)).isSubset(of: STSafetyGate.MODIFIER_KEYS)
    }

    /// GLOBAL_COMBOS: shortcuts the system handles, not the app in front (parsed key names).
    public static let GLOBAL_COMBOS: [String: [Set<String>]] = [
        "macos": [["cmd", "space"], ["cmd", "option", "space"], ["cmd", "tab"], ["cmd", "shift", "tab"]],
        "windows": [["cmd"], ["cmd", "s"], ["cmd", "r"], ["cmd", "tab"], ["control", "escape"], ["option", "tab"],
                    ["option", "shift", "tab"]],
        "linux": [["cmd"], ["cmd", "space"], ["cmd", "tab"], ["option", "tab"], ["option", "shift", "tab"],
                  ["option", "f2"]],
    ]

    /// `global_shortcut(cmd, platform)`: a `press` of a system-wide shortcut on this platform. Throws for an unknown
    /// platform.
    public static func globalShortcut(_ cmd: Command, _ platform: String? = nil) throws -> Bool {
        if cmd.verb != "press" { return false }
        let k = Set(keys(cmd).map { STPy.startsWith($0, "right") && $0 != "right" ? STPy.removePrefix($0, "right") : $0 })
        return GLOBAL_COMBOS[try STPlatforms.resolvePlatform(platform)]!.contains(k)
    }

    /// `same_app(opened, front)`: "Chrome" matches "Google Chrome"; a folder opens in Finder.
    public static func sameApp(_ opened: String, _ front: String) -> Bool {
        func norm(_ s: String) -> String { STPy.strip(STPy.removeSuffix(STPy.lower(STPy.strip(s)), ".app")) }
        let a = norm(opened), b = norm(front)
        return !a.isEmpty && !b.isEmpty && (STPy.contains(b, a) || STPy.contains(a, b) || b == "finder")
    }

    /// `timing_table(timings)`
    public static func timingTable(_ timings: [ActionTiming]) -> String {
        let cols = ["observation", "transport", "inference", "line", "dispatch", "app_response", "feedback", "total"]
        let short = ["obs", "net", "inf", "line", "disp", "app", "fb", "total"]
        func rpad(_ s: String, _ n: Int) -> String { String(repeating: " ", count: max(0, n - STPy.len(s))) + s }
        func lpad(_ s: String, _ n: Int) -> String { s + String(repeating: " ", count: max(0, n - STPy.len(s))) }
        let head = "\(rpad("#", 5))  \(lpad("command", 34))" + short.map { rpad($0, 7) }.joined()
        var rows = [head, String(repeating: "-", count: STPy.len(head))]
        for t in timings {
            let c = t.clocks()
            let cells = cols.map { k in rpad((c[k] ?? nil).map { STPy.formatFixed($0, 0) } ?? "-", 7) }.joined()
            let cmd = STPy.len(t.command) <= 34 ? t.command : STPy.slice(t.command, 0, 31) + "..."
            rows.append("\(t.turn).\(lpad(String(t.index), 3))  \(lpad(cmd, 34))\(cells)")
        }
        return rows.joined(separator: "\n")
    }

    static func monoToSession(_ clock: SessionClock, _ mono: Double?) -> Double? { mono.map { clock.fromMono($0) } }
}

/// `BrainConfig` (a class: the Python dataclass is shared and changed in place).
public final class BrainConfig: @unchecked Sendable {
    public var maxTurns = 6
    public var maxSeconds = 120.0
    public var maxTokens = 600
    public var framesPerTurn = 1
    public var appResponseTimeoutS = 1.5
    public var dryRun = true
    public var verifyDone = true
    /// step_done below this: keep going, or report unverified.
    public var doneThreshold = 0.5
    /// After a turn that acted but did not say done, ask step_done about the whole task while the next planner turn
    /// starts; at or above this the task ends verified and that turn's commands never run. nil disables it.
    public var earlyDoneThreshold: Double? = 0.8
    /// nil: on in live mode only.
    public var replanCheck: Bool?
    public var replanMinArea = 0.02
    public var showEvents = true
    /// "auto", "pixels" or "norm1000".
    public var coordinateSpace = "auto"
    /// The user's spoken language (ISO 639-1, "" = not set).
    public var language = ""
    /// Guide mode: the teaching prompt; every line outside GUIDE_VERBS is refused here.
    public var guide = false
    /// The client's OS; nil: the brain's own.
    public var platform: String?
    public var draw = true
    public var drawVisible = false
    public var appClient = false
    public var background = false

    public init(maxTurns: Int = 6, maxSeconds: Double = 120.0, maxTokens: Int = 600, framesPerTurn: Int = 1,
                appResponseTimeoutS: Double = 1.5, dryRun: Bool = true, verifyDone: Bool = true,
                doneThreshold: Double = 0.5, earlyDoneThreshold: Double? = 0.8, replanCheck: Bool? = nil,
                replanMinArea: Double = 0.02, showEvents: Bool = true, coordinateSpace: String = "auto",
                language: String = "", guide: Bool = false, platform: String? = nil, draw: Bool = true,
                drawVisible: Bool = false, appClient: Bool = false, background: Bool = false)
    {
        self.maxTurns = maxTurns
        self.maxSeconds = maxSeconds
        self.maxTokens = maxTokens
        self.framesPerTurn = framesPerTurn
        self.appResponseTimeoutS = appResponseTimeoutS
        self.dryRun = dryRun
        self.verifyDone = verifyDone
        self.doneThreshold = doneThreshold
        self.earlyDoneThreshold = earlyDoneThreshold
        self.replanCheck = replanCheck
        self.replanMinArea = replanMinArea
        self.showEvents = showEvents
        self.coordinateSpace = coordinateSpace
        self.language = language
        self.guide = guide
        self.platform = platform
        self.draw = draw
        self.drawVisible = drawVisible
        self.appClient = appClient
        self.background = background
    }
}

/// `RunResult`
public final class RunResult: @unchecked Sendable {
    /// done | asked | unverified | max_turns | timeout | stopped | stuck | error
    public var status: String
    public var summary = ""
    public var turns = 0
    public var commands = 0
    public var timings: [ActionTiming] = []
    public var error: String?
    /// step_done probability when the model said done.
    public var verifiedP: Double?
    /// status "error": the provider's name when the model call itself failed; "" for any other failure.
    public var failedModel = ""

    public init(_ status: String, error: String? = nil) {
        self.status = status
        self.error = error
    }
}

/// `Printer`: "[  1.234] message" lines on the session clock.
public final class Printer: @unchecked Sendable {
    public let clock: SessionClock
    public let write: (String) -> Void

    public init(_ clock: SessionClock, write: ((String) -> Void)? = nil) {
        self.clock = clock
        self.write = write ?? { s in FileHandle.standardOutput.write(Data((s + "\n").utf8)) }
    }

    public func callAsFunction(_ msg: String) {
        write("[\(STPy.cFormat("%7.3f", clock.now()))] \(msg)")
    }

    public func raw(_ msg: String) { write(msg) }
}

// MARK: - what the loop drives

/// `FrameSource`: where frames come from (capture.ring.FrameRing).
public protocol FrameSource: AnyObject, Sendable {
    func latest(_ n: Int) -> [Frame]
    func newest() -> Frame?
    func waitFirst(timeout: Double) async -> Frame?
    func waitChangeAfter(_ t: Double, timeout: Double, clientT: Double?) async -> Frame?
    /// `getattr(ring, "changes", None)`
    var ringChanges: Int? { get }
    /// `getattr(ring, "seq", None)`
    var ringSeq: Int? { get }
}

extension FrameRing: FrameSource {
    public var ringChanges: Int? { changes }
    public var ringSeq: Int? { seq }
}

/// `CommandSink`: where lines run (act.executor.Executor, or the app's wire sink).
public protocol CommandSink: AnyObject {
    var held: HeldState { get }
    var killswitch: KillSwitch { get }
    func execute(_ cmd: Command, _ frame: Frame?) async throws -> ExecResult
    @discardableResult func releaseAll() -> [OSEvent]
}

extension Executor: CommandSink {}

/// What the loop needs of the safety gate (safety.gate.SafetyGate; the app's WireGate).
public protocol BrainGate: AnyObject {
    var confirm: ((Command, Verdict) async throws -> Bool)? { get set }
    var held: Set<String> { get set }
    func mouseHeld(_ held: [String]) -> Bool
    func assess(_ cmd: Command, _ frame: Frame?, _ context: String, under: String, targets: [STPyJSON], held: [String],
                allowFast: Bool) async -> Verdict
    func finalize(_ cmd: Command, _ v: Verdict) async -> Verdict
}

extension SafetyGate: BrainGate {}

/// Murmur: lines the embedding app carries out itself. Murmur's `murmur "<request>"` hands one request to Murmur's
/// own agent (files, meetings, memory, quick commands, system actions, browser tools, messages, coding helpers) and
/// reads its answer back. Each verb takes one quoted string; the app registers its verbs in `STCommands.appVerbs` so
/// the grammar takes them. A brain without `appLines` (the default) has Starling's grammar and prompt.
public protocol AppLines: AnyObject, Sendable {
    var verbs: Set<String> { get }
    /// The prompt addition: a short, clearly marked section the planner gets with its hints.
    var hint: String { get }
    /// Carry out `text`: what was done or found, or why not. `shouldStop` turns true on a stop.
    func run(_ verb: String, _ text: String, shouldStop: @escaping @Sendable () -> Bool) async -> AppLineResult
    /// A verb that only reads (no risk score needed; the hard rules still apply).
    func readsOnly(_ verb: String) -> Bool
}

extension AppLines {
    /// Whether `verb`'s request needs the gate's risk score. A verb that only reads (a file search, a memory question)
    /// needs none: its hard rules still apply. Default: every verb does.
    public func readsOnly(_ verb: String) -> Bool { false }
}

public struct AppLineResult: Equatable, Sendable {
    public var answer: String
    public var error: String?
    public init(answer: String, error: String? = nil) {
        self.answer = answer
        self.error = error
    }
}

/// act/ax.py's `AXElement`: what the accessibility chain under a point reports.
public struct AXElement: Equatable, Sendable {
    public var role: String
    public var title: String
    public var description: String
    public var value: String
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(_ role: String = "", _ title: String = "", description: String = "", value: String = "", x: Double = 0,
                y: Double = 0, w: Double = 0, h: Double = 0)
    {
        self.role = role
        self.title = title
        self.description = description
        self.value = value
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    /// `label()`: `Button 'Save'`.
    public func label() -> String {
        let name = [title, description, value].first { !$0.isEmpty } ?? ""
        let shown = STPy.slice(STPy.replace(name, "\n", " "), 0, 60)
        let r = STPy.removePrefix(role, "AX")
        return STPy.strip("\(r.isEmpty ? "element" : r) \(STPy.repr(shown))")
    }
}

/// point/dexter.py's `PointResult`: how one `point "..."` instruction ended.
public struct PointResult: Equatable, Sendable {
    /// done | pressed (dry-run) | impossible | timeout | stopped | error
    public var status: String
    public var detail = ""
    public var steps = 0
    public var stepMs: [Double] = []
    public var inferenceMs: [Double] = []
    public var lines: [String] = []
    public var setupMs = 0.0
    public var firstPressMs: Double?

    public init(_ status: String, detail: String = "", steps: Int = 0, stepMs: [Double] = [], inferenceMs: [Double] = [],
                lines: [String] = [], setupMs: Double = 0, firstPressMs: Double? = nil)
    {
        self.status = status
        self.detail = detail
        self.steps = steps
        self.stepMs = stepMs
        self.inferenceMs = inferenceMs
        self.lines = lines
        self.setupMs = setupMs
        self.firstPressMs = firstPressMs
    }

    public func summary() -> String {
        var s = "pointer \(status)"
        if !detail.isEmpty { s += " (\(detail))" }
        if !stepMs.isEmpty {
            let o = stepMs.sorted()
            s += ", \(steps) steps, step median \(STPy.formatFixed(o[o.count / 2], 0)) ms, max \(STPy.formatFixed(o[o.count - 1], 0)) ms"
        }
        if !inferenceMs.isEmpty {
            let o = inferenceMs.sorted()
            s += ", inference median \(STPy.formatFixed(o[o.count / 2], 0)) ms"
        }
        s += ", setup \(STPy.formatFixed(setupMs, 0)) ms"
        if let f = firstPressMs { s += ", first press \(STPy.formatFixed(f, 0)) ms" }
        return s
    }
}

/// The pointer lane for `point "..."` lines (point/dexter.py).
public protocol BrainPointer: AnyObject {
    var name: String { get }
    func point(_ instruction: String, frames: FrameSource, dispatch: @escaping (String) async throws -> Bool,
               shouldStop: @escaping @Sendable () -> Bool, stopAfterPress: Bool) async throws -> PointResult
}

/// asyncio.Event, safe from any thread.
public final class AsyncEvent: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var waiters: [Int: CheckedContinuation<Void, Error>] = [:]
    private var next = 0

    public init() {}

    public var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flag }

    public func set() {
        lock.lock()
        flag = true
        let ws = waiters
        waiters = [:]
        lock.unlock()
        ws.values.forEach { $0.resume() }
    }

    public func clear() { lock.lock(); flag = false; lock.unlock() }

    /// Until set; throws CancellationError when the waiting task is cancelled.
    public func wait() async throws {
        lock.lock()
        if flag { lock.unlock(); return }
        next += 1
        let id = next
        lock.unlock()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                if flag {
                    lock.unlock()
                    c.resume()
                } else if Task.isCancelled {
                    lock.unlock()
                    c.resume(throwing: CancellationError())
                } else {
                    waiters[id] = c
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let c = waiters.removeValue(forKey: id)
            lock.unlock()
            c?.resume(throwing: CancellationError())
        }
    }
}

/// asyncio.Queue for the dispatcher (on the brain's loop).
@BrainActor final class BrainQueue<T> {
    private var items: [T] = []
    private var waiter: CheckedContinuation<T, Error>?

    func put(_ x: T) {
        if let w = waiter {
            waiter = nil
            w.resume(returning: x)
        } else {
            items.append(x)
        }
    }

    func get() async throws -> T {
        if !items.isEmpty { return items.removeFirst() }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in self.waiter = c }
        } onCancel: {
            Task { @BrainActor in self.cancelWaiter() }
        }
    }

    private func cancelWaiter() {
        if let w = waiter {
            waiter = nil
            w.resume(throwing: CancellationError())
        }
    }
}

/// `_plan(cmd)`: the gate's keywords for a line, and its planning number (the Python's `id(cmd)`).
public struct Plan: Equatable, Sendable {
    public var targets: [STPyJSON]
    public var held: [String]
    public var key: Int
}

/// A streamed line's assessment, running as its own task.
public typealias Assessment = Task<Verdict, Never>

/// The Python's TimeoutError (asyncio.timeout).
public struct BrainTimeoutError: Error, STPyError {
    public var pyTypeName: String { "TimeoutError" }
    public var pyMessage: String { "" }
    public var requestHost: String? { nil }
}

/// Await a task as asyncio awaits one: a cancel of the awaiting task cancels it, and throws.
@BrainActor func awaitTask<T>(_ t: Task<T, Error>) async throws -> T {
    try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
}

@BrainActor func awaitTask<T>(_ t: Task<T, Never>) async throws -> T {
    let v = await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
    try Task.checkCancellation()
    return v
}

/// What runs after a caught cancel (Python goes on after catching CancelledError; a Swift task stays cancelled).
@BrainActor func uncancelled(_ body: @escaping @BrainActor () async -> Void) async {
    await Task { @BrainActor in await body() }.value
}

/// The answer window of a terminal confirmation and the takeover count, read by `interrupt` from any thread.
final class AnswerState: @unchecked Sendable {
    let lock = NSLock()
    var answering = false
    var askedT = Double.infinity
    var answeredT = -Double.infinity
    var takeovers = 0
}

// MARK: - the brain

@BrainActor
open class Brain {
    /// A mutating line, or a line a `point` returns, that is denied, declined or fails stops the run. The app's brain
    /// stops or recovers on each line in its own dispatch.
    open var stopsOnRefusedLine: Bool { true }

    public var provider: Provider
    /// The user's per-app notes; nil = none sent.
    public var appNotes: AppNotes?
    /// Pointer lane for `point "..."` lines; nil = not available here.
    public var pointer: BrainPointer?
    /// Accessibility element tables from the client; nil = coordinates only.
    public var elements: ElementStore?
    /// The table shown to the model this turn.
    public var table: ElementTable?
    public var _pointerAt: (Int, Int)?
    public var _focus: STPyDict?
    public var _clientStale = false
    public var _plannedHeld: Set<String> = []
    public var _holdPoints: [Int: (Int, Int)?] = [:]
    public var _heldAt: (Int, Int)?
    public var _focusMovedT = 0.0
    public var _releasing = false
    public var _movingBack = false
    public var decider: Decider?
    public let ring: FrameSource
    public var space: String
    public let executor: CommandSink
    public let gate: BrainGate
    public let clock: SessionClock
    nonisolated public let telemetry: Telemetry?
    public let tasks: TaskStore
    /// The CLI shares its database with other processes.
    public var noteTaskId: Int?
    nonisolated public let killswitch: KillSwitch
    public var cfg: BrainConfig
    public var print: (String) -> Void
    public var cursor: (() throws -> (Double, Double))?
    public var axChain: ((Double, Double) throws -> [AXElement])?
    public var userIdle: (() -> Double)?
    public var confirmed: [String] = []
    public var feedback: [String] = []
    public var transcript: [String] = []
    public var hints: [String] = []
    /// Hints that go to the model but stay out of run logs (the user's memory).
    public var privateHints: [String] = []
    /// Murmur: the app's own lines (see `AppLines`); nil in Starling.
    public var appLines: AppLines?
    public var timings: [ActionTiming] = []
    public var extraImages: [Frame] = []
    nonisolated public let interrupted = AsyncEvent()
    nonisolated let answer = AnswerState()
    public var taskFromPartial = false
    public var task: String?
    public var _doneSummary: String?
    public var _lastDispatchT: Double?
    public var _lastDispatchClientT: Double?
    public var _lastPostedClientT: Double?
    public var _lastMutatingCmd: Command?
    /// Murmur in Live: when the last thing a task did before done was to draw (an outline, an arrow, an answer), done
    /// needs no screen check. An answer is typed in Murmur's own box, which no screenshot shows; an outline may not be
    /// in the newest frame yet (drawing isn't a change the check waits for). Either way the check said "not done
    /// yet" and the model drew it again, turn after turn (17 Dec: the same highlight again and again).
    nonisolated(unsafe) public static var answersShownOffScreen = false
    var _drewSinceChange = false
    public var _changesAtMutation: Int?
    public var _seqAtMutation: Int?
    public var _watchers: [Task<Void, Never>] = []
    public var _hold: AsyncEvent?
    public var _turnMutated = false
    public var _modelFailed = false
    public var lastPoint: PointResult?
    public var _inspected = false
    public var _showed = false
    public var _refusedTurn = false
    public var _turnStrokes = 0
    public var _strokePoints = 0
    public var _strokeCapped = false
    public var _opened: String?
    public var said: [String] = []
    public var _turnVerbs: Set<String> = []
    public var drawBudget = DrawBudget()
    public var _turnActions: [String] = []
    /// Murmur: what the app's own lines did this task (`mute "on"` → "Muted."), for step_done. Their effect (the
    /// volume, a file opened in the background, a setting) often shows nowhere on screen, and the verifier judged from
    /// the screenshot alone sent the planner round again (mute/unmute ten times, 17 Dec). Empty without app lines.
    public var _appDone: [String] = []
    /// Murmur: each app line's answer or error in full (to 1500 characters), for Live's act result.
    public var appAnswers: [String] = []
    public var _prevActions: [String] = []
    public var _repeatStreak = 0
    public var replansSkipped = 0
    public var _changingAreas: [[Double]] = []
    public var _repeatBlocked: [String] = []
    var planKeys = 0

    /// `Brain(provider=..., ...)`. Throws for an unknown coordinate space in the config.
    public init(provider: Provider, decider: Decider?, ring: FrameSource, executor: CommandSink, gate: BrainGate,
                clock: SessionClock, telemetry: Telemetry? = nil, tasks: TaskStore? = nil,
                killswitch: KillSwitch? = nil, config: BrainConfig? = nil, printer: ((String) -> Void)? = nil,
                cursor: (() throws -> (Double, Double))? = nil,
                axChain: ((Double, Double) throws -> [AXElement])? = nil, userIdle: (() -> Double)? = nil,
                pointer: BrainPointer? = nil, elements: ElementStore? = nil, appNotes: AppNotes? = nil) throws
    {
        self.provider = provider
        self.appNotes = appNotes
        self.pointer = pointer
        self.elements = elements
        self.decider = decider
        self.ring = ring
        let cfg = config ?? BrainConfig()
        space = try STCommands.coordinateSpace(provider.coordinateSpace, cfg.coordinateSpace)
        self.executor = executor
        self.gate = gate
        self.clock = clock
        self.telemetry = telemetry
        self.tasks = try tasks ?? TaskStore()
        self.killswitch = killswitch ?? executor.killswitch
        self.cfg = cfg
        self.print = printer ?? Printer(clock).callAsFunction
        self.cursor = cursor
        self.axChain = axChain
        self.userIdle = userIdle
    }

    // MARK: utils

    nonisolated public func _log(_ type: String, _ fields: [(String, STPyJSON)] = []) {
        telemetry?.event(type, fields: STPyDict(fields))
    }

    /// User takeovers that were not ignored (the CLI stops a type line when this changes while it types).
    nonisolated public var takeovers: Int { answer.lock.lock(); defer { answer.lock.unlock() }; return answer.takeovers }

    /// Was a key pressed at `at` (monotonic, on the monitor's thread) part of the answer to a terminal confirmation?
    /// Judged by when the key was pressed, never by when the loop got to it.
    nonisolated func _answersPrompt(_ keycode: Int?, _ at: Double) -> Bool {
        if at < answer.askedT { return false }  // pressed before the last prompt opened: a takeover
        if answer.answering { return true }
        return at < answer.answeredT
            || (keycode.map { STBrainLoop.RETURN_KEYCODES.contains($0) } ?? false && at - answer.answeredT < STBrainLoop.ANSWER_GRACE_S)
    }

    /// Called from the input monitor when the user takes over. `at`: when the key was pressed (monotonic; nil: now).
    /// Safe from any thread.
    nonisolated public func interrupt(_ reason: String = "user input", keycode: Int? = nil, at: Double? = nil) {
        answer.lock.lock()
        if reason == STBrainLoop.ANSWER_KEY && _answersPrompt(keycode, at ?? STClock.monotonic()) {
            answer.lock.unlock()
            // The user is typing the answer to a terminal confirmation, or its Return arrived late: not a takeover.
            _log("interrupt_ignored", [("reason", .string(reason))])
            return
        }
        if STPy.startsWith(reason, "user") { answer.takeovers += 1 }
        answer.lock.unlock()
        interrupted.set()
        _log("interrupt", [("reason", .string(reason))])
    }

    /// The terminal confirmation's window (tests and the CLI read it; `_finalize` sets it).
    nonisolated public func setAnswering(_ open: Bool, at: Double = STClock.monotonic()) {
        answer.lock.lock()
        defer { answer.lock.unlock() }
        if open {
            answer.answering = true
            answer.askedT = at
        } else {
            answer.answering = false
            answer.answeredT = at
        }
    }

    /// Final transcript. If the task started from a partial, upgrade it.
    public func addUtterance(_ text: String) {
        transcript.append(text)
        if taskFromPartial, let t = task, !t.isEmpty {
            taskFromPartial = false
            if !STPy.eq(STPy.strip(text), STPy.strip(t)) {
                feedback.append("The user finished speaking; full request: \(STPy.repr(text))")
                task = text
            }
        }
    }

    func _cursorPx(_ frame: Frame) -> (Int, Int)? {
        guard let cursor, frame.display != nil else { return nil }
        guard let (gx, gy) = try? cursor() else { return nil }
        return Mapping.forFrame(frame).toShot(gx, gy)
    }

    /// The decider's answers within 8 s, or nil (it failed or timed out: printed and logged). Throws only a cancel.
    func _decide(_ questions: [Question], text: String, images: [Frame] = []) async throws -> [Answer]? {
        guard let decider else { return nil }
        let t0 = STDecideBase.perfCounter()
        let answers: [Answer]
        do {
            answers = try await withThrowingTaskGroup(of: [Answer]?.self) { group in
                group.addTask { try await decider.decide(questions, text: text, images: images, state: nil) }
                group.addTask {
                    try await Task.sleep(nanoseconds: 8_000_000_000)
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let a = first else { throw BrainTimeoutError() }
                return a
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            let names = questions.map(\.name)
            let message = Brain.message(error)
            print("decide \(names.joined(separator: ",")) failed: \(SafetyGate.typeName(error)): \(STPy.slice(message, 0, 120))")
            _log("decision_error", [("questions", .array(names.map { .string($0) })),
                                    ("error", .string(STPy.slice(message, 0, 300)))])
            return nil
        }
        let ms = (STDecideBase.perfCounter() - t0) * 1000
        _log("decision", [("backend", .string(decider.name)), ("ms", .float(STPy.round(ms, 1))),
                          ("answers", .array(answers.map { a in
                              .object(STPyDict((a.asDict.object ?? STPyDict()).items.filter { !$0.1.isNull }))
                          }))])
        return answers
    }

    /// `str(exc)`
    static func message(_ error: Error) -> String {
        if let e = error as? DecideError { return e.message }
        if let e = error as? STPyError { return e.pyMessage }
        return String(describing: error)
    }

    // MARK: grounding

    /// Resolve 'this/that' to an AX element near the cursor via `target`.
    public func groundTarget(_ utterance: String, _ frame: Frame) async throws {
        guard STBrainLoop.DEICTIC.isSearch(utterance), let axChain, let cursor, frame.display != nil else { return }
        let chain: [AXElement]
        do {
            let (gx, gy) = try cursor()
            chain = try axChain(gx, gy)
        } catch {
            return
        }
        var labels: [(String, AXElement)] = []
        for el in chain {
            let l = el.label()
            if !labels.contains(where: { STPy.eq($0.0, l) }) { labels.append((l, el)) }
        }
        if labels.count < 2 {
            if let first = labels.first { hints.append("Element under the cursor: \(first.0)") }
            return
        }
        guard let answers = try await _decide([STDecideBase.target(labels.map(\.0))], text: "User said: \(utterance)",
                                              images: [frame]),
            let choice = answers.first?.choice else { return }
        // dict(labels)[choice]: an unknown choice ends grounding (the Python's KeyError).
        guard let el = labels.last(where: { STPy.eq($0.0, choice) })?.1 else { return }
        let m = Mapping.forFrame(frame)
        var center = el.w != 0 ? m.toShot(el.x + el.w / 2, el.y + el.h / 2) : nil
        if let c = center, space == STCommands.NORM1000 {
            center = (Int(STPy.round(Double(c.0) * 1000 / Double(frame.width))),
                      Int(STPy.round(Double(c.1) * 1000 / Double(frame.height))))
        }
        let whereText = center.map { " at \($0.0) \($0.1)" } ?? ""
        hints.append("User most likely means: \(choice)\(whereText)")
        print("target -> \(choice)\(whereText)")
    }

    // MARK: dispatch

    /// Guide mode never acts: true for every line it does not allow. Background mode: true for global shortcuts and
    /// the rest of their turn, but never for the move back and release that let go of the mouse.
    open func refuses(_ cmd: Command) throws -> Bool {
        if cfg.background && !_releasing {
            if _refusedTurn { return true }
            if try STBrainLoop.globalShortcut(cmd, cfg.platform) { return true }
        }
        return cfg.guide && !STCommands.GUIDE_VERBS.contains(cmd.verb)
    }

    /// A line that did not run was planned at stream time as if it would: drop the focus it planned.
    public func _notRun(_ cmd: Command) {
        if STBrainLoop.movesFocus(cmd) { _focus = nil }
    }

    func _refuse(_ cmd: Command, _ timing: ActionTiming, _ assessment: Assessment?) {
        _notRun(cmd)
        assessment?.cancel()
        timing.dispatchedT = clock.now()
        timing.extra["verdict"] = "deny"
        if !cfg.guide {
            // Background: never a `done` from a turn whose plan could not run.
            if _refusedTurn {
                confirmed.append("\(cmd.asWritten) (skipped: an earlier line was refused)")
            } else {
                _refusedTurn = true
                confirmed.append("\(cmd.asWritten) (refused: background mode)")
                let canOpen = cfg.appClient && (try? STPlatforms.resolvePlatform(cfg.platform)) == "macos"
                let how = canOpen ? "To launch or switch to an app write open \"App Name\"."
                    : "Work inside the app you are given, or click inside one of its windows."
                feedback.append("\(cmd.asWritten) refused: in Background mode keys reach only the app in front, so system "
                    + "shortcuts (app search, the app switcher) do nothing. \(how) The rest of that turn was skipped.")
                print("  REFUSED \(cmd.raw): background mode")
                _log("background_refused", [("line", .string(cmd.raw))])
            }
            _finishTiming(timing)
            return
        }
        confirmed.append("\(cmd.asWritten) (refused: guide mode never acts)")
        feedback.append("\(cmd.asWritten) refused: Guide mode never acts. Show it with point, circle or arrow "
            + "and let the user do it.")
        print("  REFUSED \(cmd.raw): guide mode")
        _log("guide_refused", [("line", .string(cmd.raw))])
        _finishTiming(timing)
    }

    /// Check a draw line once (capability and limits). True: refused here, with feedback; the run goes on.
    public func refusesDraw(_ cmd: Command, _ timing: ActionTiming, _ assessment: Assessment?) -> Bool {
        if !STDraw.ALL_DRAW_VERBS.contains(cmd.verb) { return false }
        timing.extra["draw_checked"] = true
        guard let why = _drawRefusal(cmd) else { return false }
        assessment?.cancel()
        timing.dispatchedT = clock.now()
        timing.extra["verdict"] = "deny"
        timing.extra["soft"] = true
        confirmed.append("\(cmd.asWritten) (not drawn: \(why))")
        feedback.append("\(cmd.asWritten) not drawn: \(why)")
        print("  NOT DRAWN \(cmd.raw): \(why)")
        _log("draw_refused", [("line", .string(cmd.raw)), ("reason", .string(why))])
        _finishTiming(timing)
        return true
    }

    /// Count a line against this turn's mouse-drawing limits, once, in command order. True: skipped (it or an
    /// earlier line went past a limit). Not a denial: the run goes on.
    public func skipsPastStrokeLimit(_ cmd: Command, _ timing: ActionTiming, _ assessment: Assessment?,
                                     key: Int? = nil) -> Bool
    {
        timing.extra["stroke_checked"] = true
        guard let why = _strokeLimit(cmd) else { return false }
        let first = !_strokeCapped
        _strokeCapped = true
        _notRun(cmd)
        assessment?.cancel()
        if cmd.verb == "hold" && cmd.args["key"]?.string == "mouse" {
            if let key { _holdPoints.removeValue(forKey: key) }
            _plannedHeld.remove("mouse")  // the button never goes down
        }
        timing.dispatchedT = clock.now()
        timing.extra["verdict"] = "deny"
        timing.extra["soft"] = true
        timing.extra["stroke_limit"] = true
        confirmed.append("\(cmd.asWritten) (skipped: \(why))")
        if first {
            feedback.append("\(cmd.asWritten) and the rest of that turn were skipped: \(why). One turn draws at most "
                + "\(STCommands.MAX_STROKES_PER_TURN) strokes and \(STCommands.MAX_STROKE_POINTS) move points in one stroke; "
                + "look at the new screenshot and draw the rest now.")
            print("  SKIPPED \(cmd.raw): \(why)")
            _log("stroke_limit", [("line", .string(cmd.raw)), ("reason", .string(why))])
        }
        _finishTiming(timing)
        return true
    }

    func _strokeLimit(_ cmd: Command) -> String? {
        let held = _heldAt != nil || gate.mouseHeld([])
        let key = cmd.args["key"]?.string
        if _strokeCapped {
            if cmd.verb == "release" && (key != "mouse" || held) { return nil }
            return "an earlier line went past the drawing limit"
        }
        if cmd.verb == "drag" || (cmd.verb == "hold" && key == "mouse") {
            if _turnStrokes >= STCommands.MAX_STROKES_PER_TURN {
                return "more than \(STCommands.MAX_STROKES_PER_TURN) strokes in one turn"
            }
            _turnStrokes += 1
            if cmd.verb == "hold" { _strokePoints = 0 }
        } else if cmd.verb == "move" && held {
            if _strokePoints >= STCommands.MAX_STROKE_POINTS {
                return "more than \(STCommands.MAX_STROKE_POINTS) move points in one stroke"
            }
            _strokePoints += 1
        }
        return nil
    }

    func _drawRefusal(_ cmd: Command) -> String? {
        if !cfg.draw && !STDraw.isLegacy(cmd) {
            return "this client cannot draw that; use say, point, or plain circle, arrow and highlight lines without "
                + "labels, ids or options"
        }
        return drawBudget.check(cmd, clock.now())
    }

    /// The client reported something about the drawings (`draw.event`).
    public func drawEvent(_ kind: String, _ ids: [String]? = nil, _ by: String = "user") {
        if kind == "cleared" {
            drawBudget.cleared()
        } else if kind == "dismissed" {
            drawBudget.dismissed(ids ?? [])
        }
        let line = STDraw.feedbackLine(kind, ids, by)
        // The same news twice tells the model nothing new: keep the first copy.
        if !feedback.contains(where: { STPy.eq($0, line) }) { feedback.append(line) }
    }

    static func n(_ el: STPyDict, _ k: String) -> Double { el[k]?.number ?? 0 }

    /// The smallest element of this turn's table under a point, or nil.
    public func _hit(_ x: Int, _ y: Int) -> STPyDict? {
        guard let table else { return nil }
        let (x, y) = (Double(x), Double(y))
        let hits = table.elements.filter { (_, el) in
            Brain.n(el, "x") <= x && x < Brain.n(el, "x") + Brain.n(el, "w") && Brain.n(el, "y") <= y
                && y < Brain.n(el, "y") + Brain.n(el, "h")
        }.map { (Brain.n($0.1, "w") * Brain.n($0.1, "h"), $0.0, $0.1) }
        return hits.min { ($0.0, $0.1) < ($1.0, $1.1) }?.2
    }

    /// For a pixel click, the smallest element of this turn's table under the point; "" otherwise.
    public func _under(_ cmd: Command) -> String {
        if !["click", "double"].contains(cmd.verb) || cmd.args["x"] == nil { return "" }
        return _hit(cmd.int("x"), cmd.int("y")).map(STCommands.elementDescribe) ?? ""
    }

    /// The element with keyboard focus as the client last reported it; nil here.
    open func clientFocus() -> STPyDict? { nil }

    /// A line that may have moved keyboard focus just ran: older focus reports from the client no longer count.
    open func _noteFocusMoved() { _focusMovedT = STClock.monotonic() }

    func _focused() -> [STPyDict] {
        var out = _focus.map { [$0] } ?? []
        if !_clientStale, let f = clientFocus(), !f.isEmpty { out.append(f) }
        return out
    }

    /// What the safety gate needs about where a line lands. Call once per command in command order: it also
    /// advances the planned pointer, keyboard focus and held keys.
    public func _plan(_ cmd: Command) -> Plan {
        planKeys += 1
        let planKey = planKeys
        let v = cmd.verb, a = cmd.args
        let key = a["key"]?.string
        let held = _plannedHeld.sorted()
        var out: [STPyDict?] = []
        let keys = STBrainLoop.keys(cmd)
        let focusKey = (v == "press" && !Set(keys).isDisjoint(with: STSafetyGate.FOCUS_KEYS))
            || (v == "hold" && key.map { STSafetyGate.FOCUS_KEYS.contains($0) } ?? false)
        if ["click", "double"].contains(v), a["x"] != nil {
            out.append(_hit(cmd.int("x"), cmd.int("y")))
        } else if v == "drag" {
            out.append(_hit(cmd.int("x2"), cmd.int("y2")))
        } else if (v == "hold" || v == "release") && (key == "mouse" || (key == "all" && _plannedHeld.contains("mouse"))),
                  let p = _pointerAt
        {
            out.append(_hit(p.0, p.1))
        } else if focusKey || (v == "type" && (a["text"]?.string ?? "").unicodeScalars.contains { " \n\r".unicodeScalars.contains($0) }) {
            out += _focused().map { Optional($0) }
        }
        let targets = out.compactMap { $0 }.filter { !$0.isEmpty }
        // Planned state after this line.
        if ["move", "click", "double", "scroll"].contains(v), a["x"] != nil {
            _pointerAt = (cmd.int("x"), cmd.int("y"))
        } else if v == "drag" {
            _pointerAt = (cmd.int("x2"), cmd.int("y2"))
        }
        if v == "hold" && key == "mouse" {
            _holdPoints[planKey] = _pointerAt
            _plannedHeld.insert("mouse")
        } else if v == "hold" {
            _plannedHeld.insert(key ?? "")
        } else if v == "release" && key == "all" {
            _plannedHeld.removeAll()
        } else if v == "release" {
            _plannedHeld.remove(key ?? "")
        }
        if STBrainLoop.movesFocus(cmd) {
            _clientStale = true
            if (v == "el_type" || v == "type") && STSafetyGate.leavesFieldAt(a["text"]?.string ?? "") >= 0 {
                // A typed Tab, backtab or Escape can move focus to a control the brain cannot name.
                _focus = nil
            } else if v == "el_focus" || v == "el_type" {
                _focus = a["element"]?.object
            } else if v == "type" {
                // typing stays in the focused element
            } else if ["el_press", "click", "double"].contains(v) || focusKey {
                // A text field keeps focus once clicked; a button may open a dialog whose default button takes it.
                let el = v == "el_press" ? a["element"]?.object : targets.first
                _focus = el.flatMap { e in
                    !e.isEmpty && (e["role"]?.string.map { STBrainLoop.TEXT_ROLES.contains($0) } ?? false) ? e : nil
                }
            } else {
                _focus = nil
            }
        }
        return Plan(targets: targets.map { .object($0) }, held: held, key: planKey)
    }

    /// A run is ending with the mouse button still down: move back to where the button went down and let go there
    /// first, even after a stop. Best effort.
    public func _letGoBeforeExit(_ why: String) async throws {
        guard _heldAt != nil, let frame = ring.newest(),
              case .command(let release)? = STCommands.parseLine("release mouse") else { return }
        let now = clock.now()
        let timing = ActionTiming(turn: 0, index: 0, command: "release mouse  [\(why)]", frameT: frame.t, requestT: now,
                                  headersT: now, lineStartT: now, lineDoneT: now)
        _releasing = true
        defer { _releasing = false }
        try await _releaseWherePressed(release, timing, frame)
    }

    /// `_let_go_before_exit` within LET_GO_TIMEOUT_S, for a run or a batch that is ending on an error, a cancel or a
    /// closed connection. When the move back stalls, the release still goes out after it.
    public func _letGoBounded(_ why: String) async {
        await Brain.bounded(STBrainLoop.LET_GO_TIMEOUT_S) { try await self._letGoBeforeExit(why) }
        if _movingBack {
            _movingBack = false
            await Brain.bounded(1) { await self._releaseAfterStalledMove() }
        }
    }

    /// `async with asyncio.timeout(s)` around `body`, every error swallowed (best effort).
    static func bounded(_ seconds: Double, _ body: @escaping @BrainActor () async throws -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @BrainActor in try? await body() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Send `release mouse` without waiting for it to run. Commands run in this process here, so a move back cannot
    /// stall: nothing to do.
    open func _releaseAfterStalledMove() async {}

    /// A refused `release mouse` still leaves the button down: move back to where the button went down and let go
    /// there, only once the move ran. Both lines skip the gate: they undo a press the gate allowed.
    func _releaseWherePressed(_ release: Command, _ timing: ActionTiming, _ frame: Frame) async throws {
        let at = _heldAt
        _heldAt = nil
        guard let at, case .command(let back)? = STCommands.parseLine("move \(at.0) \(at.1)", width: frame.width,
                                                                       height: frame.height) else { return }
        _pointerAt = at
        for c in [back, release] {
            let done: Assessment = Task { Verdict("allow", "release where pressed (the release was refused)") }
            let now = clock.now()
            let t = ActionTiming(turn: timing.turn, index: timing.index, command: "\(c.raw)  [release where pressed]",
                                 frameT: timing.frameT, requestT: now, headersT: now, lineStartT: now, lineDoneT: now)
            _movingBack = c == back  // stays set if the move stalls and is cancelled
            try await _dispatch(c, t, frame, done)
            _movingBack = false
            let ran = timings.last === t && t.extra["verdict"] == "allow" && !(t.extra["error"]?.truthy ?? false)
            if !ran {
                // Not let go here: releasing held input takes the button back to where it went down first.
                print("  \(c.raw) did not run: held input is let go where the button went down")
                return
            }
        }
    }

    /// `point X Y` on an element of this turn's table becomes `point #N`. The smallest element under the point wins;
    /// with none, the pixel point stays.
    public func _snap(_ cmd: Command) -> Command {
        guard let table, cmd.verb == "point_at" else { return cmd }
        let (x, y) = (Double(cmd.int("x")), Double(cmd.int("y")))
        let hits = table.elements.filter { (_, el) in
            Brain.n(el, "x") <= x && x < Brain.n(el, "x") + Brain.n(el, "w") && Brain.n(el, "y") <= y
                && y < Brain.n(el, "y") + Brain.n(el, "h")
        }.map { (Brain.n($0.1, "w") * Brain.n($0.1, "h"), $0.0, $0.1) }
        guard let (_, n, el) = hits.min(by: { ($0.0, $0.1) < ($1.0, $1.1) }) else { return cmd }
        let given = cmd.args["label"].flatMap { $0.truthy ? $0.string : nil }
        let label = given ?? STPy.slice(STCommands.elementName(el), 0, STCommands.MAX_LABEL_CHARS)
        let line = "point #\(n)" + (given.map { " " + STCommands.quote($0) } ?? "")
        return Command("el_point", STPyDict([("el", .int(n)), ("element", .object(el)), ("table", .string(table.table)),
                                             ("label", .string(label))]), line, cmd.index, source: cmd.asWritten)
    }

    /// The kill switch or an interrupt is set, outside the move back and release that let go of a held mouse button.
    public func _stopping() -> Bool { (killswitch.stopped || interrupted.isSet) && !_releasing }

    /// The run stopped while this line waited for the gate: it is not sent. `held` is the gate's held keys before this
    /// line's finalize.
    func _skipStopped(_ cmd: Command, _ timing: ActionTiming, _ held: Set<String>? = nil) {
        timing.dispatchedT = clock.now()
        timing.extra["skipped"] = "interrupted"
        if let held, held != gate.held {
            gate.held = held  // finalize counted a hold (or a release) that never reached the OS
        }
        if STCommands.MUTATING.contains(cmd.verb), let last = _turnActions.last, STPy.eq(last, cmd.asWritten) {
            _turnActions.removeLast()  // _repeats recorded a line that never ran
        }
        if STDraw.ALL_DRAW_VERBS.contains(cmd.verb) { drawBudget.release(cmd) }
        if cmd.verb == "hold" && cmd.args["key"]?.string == "mouse" { _plannedHeld.remove("mouse") }
        _notRun(cmd)
        confirmed.append("\(cmd.asWritten) (skipped: interrupted)")
        print("  SKIPPED \(cmd.raw): stopped before it was sent")
        _log("stop_skipped", [("line", .string(cmd.raw))])
        _finishTiming(timing)
    }

    /// gate.finalize. In the CLI the user answers a confirmation at the terminal, and the input monitor sees those
    /// keys: while the prompt is open they are the answer, not a takeover.
    open func _finalize(_ cmd: Command, _ assessed: Verdict) async -> Verdict {
        guard let confirm = gate.confirm, !cfg.appClient else { return await gate.finalize(cmd, assessed) }
        gate.confirm = { [weak self] c, v in
            self?.setAnswering(true)
            defer { self?.setAnswering(false) }
            return try await confirm(c, v)
        }
        defer { gate.confirm = confirm }
        return await gate.finalize(cmd, assessed)
    }

    func _context() -> String { "Task: \(task ?? "")\nRecent: \(confirmed.suffix(4).joined(separator: "; "))" }

    func _assess(_ cmd: Command, _ frame: Frame, _ plan: Plan, allowFast: Bool = true) -> Assessment {
        let context = _context()
        let gate = self.gate
        return Task { await gate.assess(cmd, frame, context, under: "", targets: plan.targets, held: plan.held,
                                        allowFast: allowFast) }
    }

    /// `_dispatch`: gate and run one line. `plan` is the `_plan(cmd)` the caller made for `assessment`; a fast line
    /// checked again gets the same keywords.
    open func _dispatch(_ cmd: Command, _ timing: ActionTiming, _ frame: Frame, _ assessment: Assessment? = nil,
                        _ plan: Plan? = nil) async throws
    {
        if _stopping() {
            _notRun(cmd)
            confirmed.append("\(cmd.asWritten) (skipped: interrupted)")
            assessment?.cancel()
            return
        }
        _turnVerbs.insert(cmd.verb)
        if try refuses(cmd) {
            _refuse(cmd, timing, assessment)
            return
        }
        if timing.extra["draw_checked"] == nil && refusesDraw(cmd, timing, assessment) { return }
        if timing.extra["stroke_checked"] == nil && skipsPastStrokeLimit(cmd, timing, assessment, key: plan?.key) {
            return
        }
        if STCommands.MUTATING.contains(cmd.verb) && _repeats(cmd) {
            _notRun(cmd)
            assessment?.cancel()
            // Close the client's pending check without asking or posting the action.
            _ = await gate.finalize(cmd, Verdict("deny", "repeated action"))
            timing.dispatchedT = clock.now()
            timing.extra["verdict"] = "deny"
            timing.extra["repeat_skipped"] = true
            _repeatBlocked.append(["type", "el_type"].contains(cmd.verb) ? "type [redacted]" : cmd.asWritten)
            confirmed.append("\(cmd.asWritten) (skipped: the same action already ran in the last two turns)")
            print("  SKIPPED \(cmd.raw): repeated")
            _log("repeat_skipped", [("line", .string(cmd.raw))])
            _finishTiming(timing)
            return
        }
        _showed = true
        if cmd.verb == "inspect" { _inspected = true }
        let cmd = _snap(cmd)
        if let app = appLines, app.verbs.contains(cmd.verb), !STCommands.VERBS.contains(cmd.verb) {
            assessment?.cancel()  // the gate's screen checks don't know this verb: _appLine asks about the request
            try await _appLine(app, cmd, timing, frame)
            return
        }
        if cmd.verb == "point" {
            assessment?.cancel()  // each line the pointer returns is gated on its own
            try await _point(cmd, timing, frame)
            return
        }
        // A note belongs to the task at dispatch, even if the active task changes while the client accepts it.
        var noteTaskId: Int?
        if cmd.verb == "note" { noteTaskId = try _noteTaskForDispatch() }
        switch cmd.verb {
        case "task": try _taskCmd(cmd)
        case "say":
            let t = cmd.str("text") ?? ""
            print("say: \"\(t)\"")
            said.append(t)
        case "answer", "el_answer":
            let t = cmd.str("text") ?? ""
            print("answer: \(STPy.len(t)) chars")
            said.append(t)
        case "inspect": _inspect(cmd, frame)
        case "done":
            let t = cmd.str("text") ?? ""
            _doneSummary = t.isEmpty ? "done" : t
        default: break
        }
        var plan = plan
        let assessment: Assessment = assessment ?? {
            let p = _plan(cmd)
            plan = p
            return _assess(cmd, frame, p)
        }()
        let key = cmd.args["key"]?.string
        let mouse = (cmd.verb == "hold" || cmd.verb == "release") && key == "mouse"
        var holdAt: (Int, Int)?
        if mouse && cmd.verb == "hold", let k = plan?.key { holdAt = _holdPoints.removeValue(forKey: k) ?? nil }
        let held = gate.held  // restored if a stop skips this line after finalize
        var verdict: Verdict
        if mouse && cmd.verb == "hold" && holdAt == nil {
            // With no known point, a refused release could not move back to where the button went down.
            assessment.cancel()
            verdict = Verdict("deny", "hold mouse needs a move or click first, so a refused release can let go safely")
            feedback.append("\(cmd.asWritten) refused: move the pointer to the start point first (move X Y), then hold mouse.")
        } else {
            verdict = await _finalize(cmd, try await awaitTask(assessment))
        }
        timing.extra["verdict"] = .string(verdict.action)
        if verdict.fast { timing.extra["risk_backend"] = .string(verdict.backend) }
        if let r = verdict.risk {
            timing.extra["risk"] = .float(STPy.round(r, 3))
            timing.extra["risk_ms"] = .float(STPy.round(verdict.decisionMs ?? 0, 1))
            timing.extra["risk_backend"] = .string(verdict.backend)
        }
        if verdict.action == "deny" {
            if STDraw.ALL_DRAW_VERBS.contains(cmd.verb) { drawBudget.release(cmd) }
            timing.dispatchedT = clock.now()
            confirmed.append("\(cmd.asWritten) (denied: \(verdict.reason))")
            print("  DENIED \(cmd.raw): \(verdict.reason)")
            _finishTiming(timing)
            let letsGo = cmd.verb == "release" && (key == "mouse" || (key == "all" && _heldAt != nil))
            if letsGo {
                try await _releaseWherePressed(cmd, timing, frame)
            } else if mouse && cmd.verb == "hold" {
                _plannedHeld.remove("mouse")  // the button never went down
            }
            _notRun(cmd)  // the planned focus never happened
            _stopOnRefused(cmd, "\(cmd.verb) denied")  // after the let-go above, which a stop would skip
            return
        }
        if _stopping() {
            // Stopped while the gate ran: a stopped run sends nothing more.
            _skipStopped(cmd, timing, held)
            return
        }
        let changes0 = ring.ringChanges  // counted, not timed: see _settle
        let seq0 = ring.ringSeq
        var sent = cmd
        if verdict.fast { sent.args["ax_only"] = true }
        var res = try await executor.execute(sent, frame)
        if res.error == STBrainLoop.STOPPED_BEFORE_SEND {
            _skipStopped(cmd, timing, held)  // the sink saw the stop before it posted
            return
        }
        if verdict.fast, let e = res.error, STPy.startsWith(e, STSafetyGate.AX_FOCUS_FAILED) {
            // The fast path assumed AX focus and the field refused it: check the line the normal way, then send it
            // without the flag.
            print("  \(cmd.raw): AX focus failed, checking it the normal way")
            _log("fast_path_fallback", [("line", .string(cmd.raw))])
            let p = plan ?? Plan(targets: [], held: [], key: 0)
            let again = await gate.assess(cmd, frame, _context(), under: "", targets: p.targets, held: p.held,
                                          allowFast: false)
            verdict = await _finalize(cmd, again)
            timing.extra["verdict"] = .string(verdict.action)
            timing.extra["risk_backend"] = .string(verdict.backend)
            if let r = verdict.risk { timing.extra["risk"] = .float(STPy.round(r, 3)) }
            if verdict.action == "deny" {
                res = ExecResult(cmd, error: "denied: \(verdict.reason)")
            } else if _stopping() {
                _skipStopped(cmd, timing, held)  // stopped during the re-check: no re-send
                return
            } else {
                res = try await executor.execute(cmd, frame)
                if res.error == STBrainLoop.STOPPED_BEFORE_SEND {
                    _skipStopped(cmd, timing, held)
                    return
                }
            }
        }
        timing.dispatchedT = res.postedT ?? clock.now()
        if STBrainLoop.movesFocus(cmd) { _noteFocusMoved() }
        if mouse && res.error == nil {
            _heldAt = cmd.verb == "hold" ? holdAt : nil
        } else if cmd.verb == "release" && key == "all" && res.error == nil {
            _heldAt = nil
        }
        if STCommands.MUTATING.contains(cmd.verb) {
            // The settle wait is for the last line sent, failed or not; the no-change check is for the last line that
            // succeeded.
            _lastDispatchT = timing.dispatchedT
            _lastDispatchClientT = res.postedClientT
            if res.error == nil {
                _drewSinceChange = false
                _lastMutatingCmd = cmd
                _changesAtMutation = changes0
                _seqAtMutation = seq0
                _lastPostedClientT = res.postedClientT
            }
        }
        var status = res.error == nil ? "ok" : "error: \(res.error!)"
        if cfg.dryRun && !res.events.isEmpty { status = "ok, simulated" }
        if verdict.action == "confirm" { status += cfg.dryRun ? ", would ask user" : "" }
        if res.error == nil, let browser = res.openedIn { status += ", opened in \(browser)" }
        confirmed.append("\(cmd.asWritten) (\(status))")
        _report(cmd, res.events, verdict, timing)
        if cmd.verb == "note" && res.error == nil { try tasks.noteFor(noteTaskId, cmd.str("text") ?? "") }
        if STDraw.ALL_DRAW_VERBS.contains(cmd.verb) && cmd.verb != "erase" && cmd.verb != "clear" && res.error == nil {
            _drewSinceChange = true
        }
        if cmd.verb == "open" && res.error == nil {
            // A URL names a resource, not the browser or mail app that handles it.
            let t = cmd.str("text") ?? ""
            _opened = STOpenLinks.scheme.match(STPy.strip(t)) != nil ? nil : (res.openedApp ?? t)
        }
        if let err = res.error, !err.isEmpty {
            timing.extra["error"] = .string(err)
            _notRun(cmd)
            if STDraw.ALL_DRAW_VERBS.contains(cmd.verb) { drawBudget.release(cmd) }  // not on screen: its slot is free
            feedback.append("\(cmd.asWritten) failed: \(err)")
            _stopOnRefused(cmd, "\(cmd.verb) failed: \(err)")
        }
        _finishTiming(timing)
    }

    func _noteTaskForDispatch() throws -> Int? {
        if let id = self.noteTaskId { return id }
        return try tasks.active()?.id
    }

    func _stopOnRefused(_ cmd: Command, _ why: String) {
        // A release counts too: a declined `release mouse` lets go where the button went down.
        if stopsOnRefusedLine && (STCommands.MUTATING.contains(cmd.verb) || cmd.verb == "release") {
            killswitch.trigger(why)
        }
    }

    /// Murmur: gate one app line and hand its request to the app; its answer is the line's feedback. The gate's rules
    /// and confirmation apply as to any line; its risk question is about the request itself (the gate's screen checks
    /// know only Starling's verbs), and a request naming a risky act (send, delete, pay, credentials...) always asks.
    /// A dry run hands nothing over.
    func _appLine(_ app: AppLines, _ cmd: Command, _ timing: ActionTiming, _ frame: Frame) async throws {
        let text = cmd.str("text") ?? ""
        let context = _context()
        let safety = (gate as? SafetyGate) ?? (gate as? WireGate)?.gate
        // The gate's hard rules on the request itself, read as text an agent would type: dangerous shell text is
        // denied here as it is in a `type` line.
        let rules = safety?.ruleCheck(STBrainLoop.asTyped(text))
            ?? (STSafetyGate.deniedText(text, windows: cfg.platform == "windows")
                ? Verdict("deny", "dangerous shell text") : nil)
        var v: Verdict
        if let r = rules, r.action == "deny" {
            v = r
        } else {
            v = await gate.assess(cmd, frame, context, under: "", targets: [], held: [], allowFast: false)
        }
        if v.action != "deny", app.readsOnly(cmd.verb) {
            if let r = rules, r.action == "confirm" { v = r }
        } else if v.action != "deny" {
            let risky = STDecideLocal.isRisky(text)
            if let safety {
                let (score, ms, backend) = await safety.risk(cmd, frame, context)
                if let score, score >= safety.threshold {
                    v = Verdict("confirm", "risk \(STSafetyGate.fixed2(score)) >= \(STSafetyGate.floatRepr(safety.threshold))",
                                score, ms, backend)
                } else if risky {
                    v = Verdict("confirm", "the request may send, delete, pay or sign in", score, ms, backend)
                } else if score == nil {
                    v = Verdict("confirm", "no usable risk score: \(backend)", nil, ms, backend)
                } else {
                    v = Verdict("allow", "", score, ms, backend)
                }
            } else if risky {
                v = Verdict("confirm", "the request may send, delete, pay or sign in")
            }
            if let r = rules, r.action == "confirm", v.action == "allow" {
                v = Verdict("confirm", r.reason, v.risk, v.decisionMs, v.backend)
            }
        }
        let held = gate.held
        let verdict = await _finalize(cmd, v)
        timing.extra["verdict"] = .string(verdict.action)
        if let r = verdict.risk {
            timing.extra["risk"] = .float(STPy.round(r, 3))
            timing.extra["risk_backend"] = .string(verdict.backend)
        }
        if verdict.action == "deny" {
            timing.dispatchedT = clock.now()
            confirmed.append("\(cmd.asWritten) (denied: \(verdict.reason))")
            feedback.append("\(cmd.asWritten) refused: \(verdict.reason)")
            print("  DENIED \(cmd.raw): \(verdict.reason)")
            _finishTiming(timing)
            return
        }
        if _stopping() {
            _skipStopped(cmd, timing, held)
            return
        }
        if cfg.dryRun {
            timing.dispatchedT = clock.now()
            confirmed.append("\(cmd.asWritten) (ok, simulated)")
            feedback.append("\(cmd.asWritten) not handed over: this is a dry run.")
            _finishTiming(timing)
            return
        }
        print("\(cmd.verb): \(STPy.repr(text))")
        let ks = killswitch, ev = interrupted
        let result = await app.run(cmd.verb, text, shouldStop: { ks.stopped || ev.isSet })
        timing.dispatchedT = clock.now()
        if let err = result.error, !err.isEmpty {
            timing.extra["error"] = .string(err)
            confirmed.append("\(cmd.asWritten) (error: \(err))")
            feedback.append("\(cmd.asWritten) failed: \(err)")
            appAnswers.append("\(cmd.asWritten) failed: \(STPy.slice(err, 0, 300))")
        } else {
            let answer = STPy.strip(result.answer)
            confirmed.append("\(cmd.asWritten) (ok)")
            appAnswers.append("\(cmd.asWritten) → " + (answer.isEmpty ? "done" : STPy.slice(answer, 0, 1500)))
            _appDone.append("\(cmd.asWritten) → " + (answer.isEmpty ? "done" : STPy.slice(answer, 0, 300)))
            feedback.append("\(cmd.asWritten) answered: "
                + (answer.isEmpty ? "(done, nothing to report)" : STPy.repr(STPy.slice(answer, 0, 1500))))
        }
        _log(cmd.verb, [("request", .string(text)), ("ok", .bool(result.error == nil)),
                        ("answer_chars", .int(STPy.len(result.answer)))])
        _finishTiming(timing)
    }

    /// Hand one instruction to the pointer lane; gate and run each line it returns.
    func _point(_ cmd: Command, _ timing: ActionTiming, _ frame: Frame) async throws {
        timing.extra["verdict"] = "allow"
        guard let pointer else {
            timing.dispatchedT = clock.now()
            timing.extra["error"] = "no_pointer"
            confirmed.append("\(cmd.raw) (error: no pointer lane)")
            feedback.append("point is unavailable here: it needs STARLING_POINTER and a client with a target app. "
                + "Use click/move/scroll lines instead.")
            _finishTiming(timing)
            return
        }
        var subIndex = 0
        let dispatch: @BrainActor (String) async throws -> Bool = { [self] line in
            if killswitch.stopped || interrupted.isSet { return false }
            let f = ring.newest() ?? frame
            guard case .command(let sub)? = STCommands.parseLine(line, width: f.width, height: f.height),
                  sub.verb != "point" else { return false }
            subIndex += 1
            let now = clock.now()
            let t = ActionTiming(turn: timing.turn, index: timing.index, command: "\(line)  [point \(subIndex)]",
                                 frameT: f.t, requestT: now, headersT: now, lineStartT: now, lineDoneT: now)
            print("  point -> \(line)")
            do {
                try await _dispatch(sub, t, f)
            } catch {
                // A line that raised is a failed line, so the run stops.
                if stopsOnRefusedLine { killswitch.trigger("\(line) inside \(cmd.raw) failed with an error") }
                throw error
            }
            let ok = timings.last === t && t.extra["verdict"] != "deny" && !(t.extra["error"]?.truthy ?? false)
            if !ok && stopsOnRefusedLine { killswitch.trigger("\(line) inside \(cmd.raw) was denied or failed") }
            return ok
        }
        let instruction = cmd.str("text") ?? ""
        print("point: \(STPy.repr(instruction)) -> \(pointer.name)")
        let ks = killswitch, ev = interrupted
        let result = try await pointer.point(instruction, frames: ring, dispatch: { try await dispatch($0) },
                                             shouldStop: { ks.stopped || ev.isSet }, stopAfterPress: cfg.dryRun)
        timing.dispatchedT = clock.now()
        let summary = result.summary()
        print("  \(summary)")
        confirmed.append("\(cmd.raw) (\(summary))")
        if result.status != "done" && result.status != "pressed" {
            feedback.append(STPy.strip("\(cmd.raw) ended: \(result.status) \(result.detail)"))
        }
        if result.status == "error" || result.status == "stopped" { timing.extra["error"] = .string("point_\(result.status)") }
        _log("point", [("instruction", .string(instruction)), ("status", .string(result.status)),
                       ("detail", .string(result.detail)), ("steps", .int(result.steps)),
                       ("step_ms", .array(result.stepMs.map { .float(STPy.round($0, 1)) })),
                       ("inference_ms", .array(result.inferenceMs.map { .float(STPy.round($0, 1)) })),
                       ("setup_ms", .float(STPy.round(result.setupMs, 1))),
                       ("first_press_ms", result.firstPressMs.map { .float($0) } ?? .null),
                       ("lines", .array(result.lines.map { .string($0) }))])
        lastPoint = result
        _finishTiming(timing)
    }

    func _report(_ cmd: Command, _ events: [OSEvent], _ verdict: Verdict, _ timing: ActionTiming) {
        var g = verdict.action
        if let r = verdict.risk {
            g += " risk=\(STPy.formatFixed(r, 2)) (\(verdict.backend), \(STPy.formatFixed(verdict.decisionMs ?? 0, 0)) ms)"
        }
        if verdict.fast || verdict.action == "confirm" { g += " [\(verdict.reason)]" }
        let evs = events.filter { $0.kind != "sleep" }.map { $0.describe() }.joined(separator: " ")
        if cfg.showEvents && !evs.isEmpty { print("  \(cfg.dryRun ? "would post" : "posted"): \(evs)") }
        print("  gate: \(g) | \(timing.format())")
    }

    func _finishTiming(_ timing: ActionTiming) { timings.append(timing) }

    func _taskCmd(_ cmd: Command) throws {
        let op = cmd.str("op") ?? ""
        let id = cmd.int("id")
        if op == "add" {
            let t = try tasks.add(cmd.str("text") ?? "")
            if noteTaskId != nil && t.status == "active" { noteTaskId = t.id }
            feedback.append("task #\(t.id) added (\(t.status))")
        } else if op == "activate" {
            let ok = try tasks.activate(id)
            if noteTaskId != nil, let ok { noteTaskId = ok.id }
            feedback.append("task #\(id) \(ok != nil ? "activated" : "not found")")
        } else if op == "done" {
            let ok = try tasks.done(id)
            feedback.append("task #\(id) \(ok != nil ? "done" : "not found")")
        }
    }

    /// Crop the region from the newest frame for the next turn, plus AX info.
    func _inspect(_ cmd: Command, _ frame: Frame) {
        let (x, y, w, h) = (cmd.int("x"), cmd.int("y"), cmd.int("w"), cmd.int("h"))
        let (left, top) = (max(0, x), max(0, y))
        let (right, bottom) = (min(frame.width, x + w), min(frame.height, y + h))
        if right <= left || bottom <= top {
            feedback.append("inspect failed: region outside the screenshot")
            return
        }
        let box = "(\(left), \(top), \(right), \(bottom))"
        do {
            let (jpeg, cw, ch) = try STBrainLoop.cropJpeg(frame.jpeg, left, top, right, bottom)
            extraImages.append(Frame(jpeg: jpeg, width: cw, height: ch, t: frame.t, label: "inspect \(box)"))
        } catch {
            feedback.append("inspect failed: \(error)")
            return
        }
        if let axChain, frame.display != nil {
            // The right and bottom edges are exclusive. Mapping uses pixel centers.
            let (gx, gy) = Mapping.forFrame(frame).toGlobal(Double(left + right - 1) / 2, Double(top + bottom - 1) / 2)
            let chain = (try? axChain(gx, gy)) ?? []
            if !chain.isEmpty {
                feedback.append("AX at inspect \(box) center: " + chain.prefix(3).map { $0.label() }.joined(separator: " < "))
            }
        }
    }

    // MARK: app watch

    func _watchAppResponse(_ timing: ActionTiming) async {
        guard let t = timing.dispatchedT else { return }
        if let f = await ring.waitChangeAfter(t, timeout: cfg.appResponseTimeoutS, clientT: nil), !Task.isCancelled {
            timing.appResponseT = f.t
            timing.extra["app_frame_seq"] = .int(f.seq)
        }
    }

    // MARK: turn

    typealias Item = (Command, ActionTiming, Assessment, Plan)

    /// The app-response watchers this turn started (the dispatcher adds them).
    final class WatcherBox: @unchecked Sendable {
        var tasks: [Task<Void, Never>] = []
    }

    /// Run one planner turn. Returns (#commands, stopped_early).
    open func _turn(_ turn: Int) async throws -> (Int, Bool) {
        let frames = ring.latest(cfg.framesPerTurn)
        guard let frame = frames.last else { throw STPyValueError("list index out of range") }
        drawBudget.newTurn()
        // The element table read for this frame; none when the client sends no tables or its newest one is for
        // another frame size.
        if let elements {
            table = await elements.waitFor(frame.seq, frame.width, frame.height)
            try Task.checkCancellation()
        } else {
            table = nil
        }
        // A new turn: lines that move focus have run.
        _clientStale = false
        _plannedHeld = gate.held
        let table = self.table
        let requestT = clock.now()
        let obsT = max(frame.t, frame.meta["verified_t"]?.number ?? frame.t)
        // Feedback clock: this request includes the frames that showed earlier effects.
        for t in timings where t.appResponseT != nil && t.feedbackT == nil
            && (t.extra["app_frame_seq"]?.int ?? (1 << 30)) <= frame.seq
        {
            t.feedbackT = requestT
        }
        if !extraImages.isEmpty {
            // The number of full screenshots is only known on this turn.
            let zooms = extraImages.enumerated().map { "Image \($0.offset + frames.count + 1) shows \($0.element.label)" }
            feedback.append("Use image \(frames.count) for screen coordinates. Zooms from the previous turn use pixel "
                + "bounds (left, top, right, bottom). \(zooms.joined(separator: ". ")).")
        }
        let cursorPx = _cursorPx(frame)
        let a = try noteTaskId.map { try tasks.get($0) } ?? (try tasks.active())
        let notes = a.map { $0.status != "done" } ?? false ? try tasks.notes(a!.id) : []
        let appNoteLines = appNotes?.forApp(notesApp())
        func context(_ hints: [String], _ appNotes: (String, [String])?) throws -> String {
            STBrainPrompt.buildContext(
                task: task ?? "", frame: frame, turn: turn, maxTurns: cfg.maxTurns, held: executor.held.describe(),
                confirmed: confirmed, feedback: feedback, tasksSummary: try tasks.summary(), notes: notes,
                transcript: transcript, cursorPx: cursorPx, hints: hints, dryRun: cfg.dryRun, space: space,
                elements: table?.lines(space), elementsTruncated: table?.truncated ?? false, guide: cfg.guide,
                appNotes: appNotes, images: provider.supportsImages)
        }
        let contextText = try context(hints, appNoteLines)
        // Private hints (the user's memory) and per-app notes reach the model but never the run log.
        let logged = try context(hints.filter { h in !privateHints.contains(where: { STPy.eq($0, h) }) }, nil)
        feedback = []
        let images = frames + extraImages
        extraImages = []
        let prompt = try STBrainPrompt.systemPrompt(
            space, pointer: pointer != nil && !cfg.guide, elements: table != nil, guide: cfg.guide,
            platform: cfg.platform, language: cfg.language, appClient: cfg.appClient, draw: cfg.draw,
            drawVisible: cfg.drawVisible, images: provider.supportsImages)
        let messages = [Message(role: "system", content: prompt), Message(role: "user", content: contextText)]
        print("turn \(turn): frame #\(frame.seq) age \(STPy.formatFixed(1000 * (requestT - obsT), 0)) ms, "
            + "\(frame.width)x\(frame.height), \(frame.jpeg.count / 1024) KB -> \(provider.name)")
        _log("turn", [("turn", .int(turn)), ("frame_seq", .int(frame.seq)), ("frame_t", .float(frame.t)),
                      ("request_t", .float(requestT)), ("context", .string(logged)), ("elements", .int(table?.count ?? 0))])

        var parser = try LineParser(width: frame.width, height: frame.height, space: space, elements: table)
        let queue = BrainQueue<Item?>()
        var nCmds = 0
        let watchers = WatcherBox()
        var assessments: [Assessment] = []
        let dispTask = Task { @BrainActor () throws -> Void in
            while true {
                guard let (cmd, timing, assessment, plan) = try await queue.get() else { return }
                if let hold = self._hold { try await hold.wait() }  // an overlapped step_done may still end the task
                try await self._dispatch(cmd, timing, frame, assessment, plan)
                if self.killswitch.stopped || timing.extra["skipped"] != nil { continue }  // the rest are skipped
                if STCommands.MUTATING.contains(cmd.verb) && timing.extra["verdict"] != "deny" { self._turnMutated = true }
                if !self.cfg.dryRun && STCommands.MUTATING.contains(cmd.verb) {
                    let w = Task { @BrainActor in await self._watchAppResponse(timing) }
                    watchers.tasks.append(w)
                    self._watchers.append(w)
                }
            }
        }
        let replan = cfg.replanCheck ?? !cfg.dryRun
        let replanTask: Task<Void, Error>? = replan && !cfg.guide
            ? Task { @BrainActor in try await self._replanWatch(requestT) } : nil
        defer { replanTask?.cancel() }
        var lineStart: Double?
        var stopped = false
        var textParts: [String] = []
        var doneQueued = false

        func handle(_ parsed: [Parsed], _ now: Double, _ ls: Double?) {
            let headersT = STBrainLoop.monoToSession(clock, provider.timing?.headersAt)
            for p in parsed {
                if doneQueued {
                    // `done` ends the turn: lines the model wrote after it never run.
                    print("ignored after done: \(p.raw)")
                    _log("after_done", [("turn", .int(turn)), ("raw", .string(p.raw))])
                    continue
                }
                guard case .command(let c) = p else {
                    let r = p.rejected!
                    print("rejected: \(STPy.repr(r.raw)) (\(r.reason))")
                    feedback.append("rejected \(STPy.repr(r.raw)): \(r.reason)")
                    _log("rejected", [("raw", .string(r.raw)), ("reason", .string(r.reason))])
                    continue
                }
                nCmds += 1
                let t = ActionTiming(turn: turn, index: nCmds, command: c.raw, frameT: obsT, requestT: requestT,
                                     headersT: headersT, lineStartT: ls ?? now, lineDoneT: now)
                print("cmd \(turn).\(nCmds)  \(c.raw)")
                let plan = _plan(c)
                let assessment = _assess(c, frame, plan)
                assessments.append(assessment)
                queue.put((c, t, assessment, plan))
                if c.verb == "done" { doneQueued = true }
            }
        }

        let guardS = StreamGuard()
        var fromDispatcher = false
        do {
            let stream = provider.stream(messages, images: images, maxTokens: cfg.maxTokens)
            var finished = true
            for try await rawChunk in stream {
                let now = clock.now()
                if killswitch.stopped || interrupted.isSet {
                    stopped = true
                    finished = false
                    break
                }
                // Each part of the reply once, in order.
                let chunk = guardS.feed(rawChunk)
                if let why = guardS.diverged {
                    print("reply not trusted: \(why); stopping this turn")
                    _log("stream_diverged", [("turn", .int(turn)), ("why", .string(why))])
                    feedback.append("Your reply started over with different lines after some had already run. "
                        + "Look at the new screenshot and plan from there.")
                    stopped = true
                    finished = false
                    break
                }
                if chunk.isEmpty { continue }
                textParts.append(chunk)
                if lineStart == nil && !STPy.strip(chunk).isEmpty { lineStart = now }
                if chunk.unicodeScalars.contains("\n") {
                    let parsed = parser.feed(chunk)
                    handle(parsed, now, lineStart)
                    lineStart = STPy.strip(parser.buffer).isEmpty ? nil : now
                } else {
                    _ = parser.feed(chunk)
                }
            }
            // A cancelled reader sees the stream end: that is the CancelledError, not the reply's end.
            try Task.checkCancellation()
            if finished {
                if guardS.missing > 0 {
                    // A gap that was never filled: the lines after it never run.
                    print("reply incomplete: \(guardS.missing) chunk(s) arrived after a gap that never filled")
                    _log("stream_gap", [("turn", .int(turn)), ("waiting", .int(guardS.missing))])
                    feedback.append("Part of your reply was lost in transit; the lines after it did not run.")
                } else {
                    handle(parser.flush(), clock.now(), lineStart)
                }
            }
            queue.put(nil)
            fromDispatcher = true
            try await awaitTask(dispTask)
        } catch {
            if !(error is CancellationError) {
                // The dispatcher re-raises its own failures here too; only the stream's are the model's.
                _modelFailed = !fromDispatcher
                let detail = STRedact.errorText(error, limit: 500)
                print("provider error: \(STPy.slice(detail, 0, 300))")
                _log("provider_error", [("error", .string(detail))])
            }
            dispTask.cancel()
            assessments.forEach { $0.cancel() }
            watchers.tasks.forEach { $0.cancel() }
            _ = await dispTask.result
            for a in assessments { _ = await a.value }
            for w in watchers.tasks { await w.value }
            throw error
        }
        let pt = provider.timing
        let ttft = pt.flatMap { t in t.firstTokenAt.map { ($0 - t.requestStart) * 1000 } }
        _log("turn_done", [("turn", .int(turn)), ("commands", .int(nCmds)), ("text", .string(textParts.joined())),
                           ("prose", .array(parser.prose.suffix(5).map { .string($0) })),
                           ("ttft_ms", ttft.map { .float($0) } ?? .null),
                           ("input_tokens", pt?.inputTokens.map { .int($0) } ?? .null),
                           ("output_tokens", pt?.outputTokens.map { .int($0) } ?? .null),
                           ("repeated_chunks", .int(guardS.repeats)), ("reordered_chunks", .int(guardS.reordered)),
                           ("restarts", .int(guardS.restarts))])
        if nCmds == 0 {
            feedback.append("Your last reply had no valid command lines. Reply with commands only.")
            if let last = parser.prose.last { print("model prose (ignored): \(STPy.repr(STPy.slice(last, 0, 160)))") }
        }
        // App-response watchers keep running into the next turn: they only fill in clocks.
        return (nCmds, stopped || killswitch.stopped)
    }

    /// This turn said something and did nothing else: no action, no wait, no pointing or inspecting, no done.
    func _asked() -> Bool { _turnVerbs.contains("say") && _turnVerbs.isSubset(of: ["say", "note", "task"]) }

    /// Record an action line; true when it should not run: the last two turns ran these same actions and this turn
    /// is starting a third copy.
    func _repeats(_ cmd: Command) -> Bool {
        let i = _turnActions.count
        _turnActions.append(cmd.asWritten)
        return _repeatStreak >= 1 && _turnActions == Array(_prevActions.prefix(i + 1))
    }

    /// After a turn: update the repeat streak, warn on the first repeat. True when the turn only tried to repeat
    /// itself again: the run is stuck. A repeat counts only when the screen did not change during the turn.
    func _afterRepeat(_ changes0: Int?, _ result: RunResult) -> Bool {
        let acts = _turnActions
        if acts.isEmpty { return false }  // a turn without actions neither repeats nor resets
        let moved = changes0.map { c0 in (ring.ringChanges ?? c0) > c0 } ?? false
        if acts == _prevActions && !moved { _repeatStreak += 1 } else { _repeatStreak = 0 }
        _prevActions = acts
        if _repeatBlocked.count == acts.count {
            result.status = "stuck"
            result.error = STPy.slice("skipped a third attempt at the same actions: "
                + _repeatBlocked.joined(separator: "; "), 0, 300)
            return true
        }
        if _repeatStreak == 1 {
            feedback.append("You wrote exactly the same actions as last turn: " + acts.joined(separator: "; ")
                + ". They did not finish the task. Do something different, or say what is blocking you. The same "
                + "actions again will be skipped.")
        }
        return false
    }

    /// Mid-stream stale-plan detection: an unexpected screen change (not right after our own action) triggers a
    /// `needs_replan` question.
    func _replanWatch(_ requestT: Double) async throws {
        var checkedSeq = 0
        let base = ring.newest()  // what the planner was shown
        while true {
            try await Task.sleep(nanoseconds: 100_000_000)
            guard let f = ring.newest(), f.changed, f.t > requestT, f.seq > checkedSeq else { continue }
            if let last = _lastDispatchT, f.t - last < 1.0 { continue }
            checkedSeq = f.seq
            if _smallChange(f, base) { continue }  // a caret, a counter, the pointer: not a stale plan
            if _alreadyChanging(f), await _sameElements(f, base) {
                // The area that changed was already changing and accessibility sees nothing new: the plan holds.
                replansSkipped += 1
                _log("replan_skipped", [("frame_seq", .int(f.seq)), ("why", .string("same elements, area already changing"))])
                continue
            }
            let recent = confirmed.suffix(6).joined(separator: "; ")
            let plan = recent.isEmpty ? (task ?? "") : recent
            let answers = try await _decide([STDecideBase.needsReplan()], text: "Task: \(task ?? "")\nPlan so far: \(plan)",
                                            images: [f])
            if let a = answers?.first, (a.probability ?? 0) >= 0.6 {
                print("needs_replan p=\(STPy.formatFixed(a.probability ?? 0, 2)): stopping this turn")
                feedback.append("The screen changed unexpectedly; re-plan from the new screenshot.")
                interrupt("needs_replan")
                return
            }
        }
    }

    /// True when the area that changed in `f` lies inside an area that already changed on its own earlier in this
    /// task. Records the area either way.
    public func _alreadyChanging(_ f: Frame, margin: Double = 8) -> Bool {
        guard case .array(let rect)? = f.meta["changed_rect"], rect.count == 4,
              rect.allSatisfy({ if case .bool = $0 { return false }; return $0.number != nil }) else { return false }
        let r = rect.map { $0.number! }
        let (x, y, w, h) = (r[0], r[1], r[2], r[3])
        let known = _changingAreas.contains { a in
            x >= a[0] - margin && y >= a[1] - margin && x + w <= a[0] + a[2] + margin && y + h <= a[1] + a[3] + margin
        }
        if !known { _changingAreas = Array((_changingAreas + [r]).suffix(16)) }
        return known
    }

    /// True when the accessibility table read for frame `f` is the one this turn planned on.
    public func _sameElements(_ f: Frame, _ base: Frame?) async -> Bool {
        guard let planned = table, let elements, let base else { return false }
        if f.meta["windows"] != base.meta["windows"] || (f.width, f.height) != (base.width, base.height) { return false }
        guard let now = await elements.waitFor(f.seq, f.width, f.height, timeout: 0.2), now.frameSeq >= f.seq else {
            return false
        }
        if now === planned || now.table == planned.table { return true }
        let a = Dictionary(uniqueKeysWithValues: now.elements), b = Dictionary(uniqueKeysWithValues: planned.elements)
        return a == b
    }

    /// True when the client says only a small region changed ([] = none). Never small when a window appeared or
    /// closed, or the captured area changed size, compared with `base`.
    public func _smallChange(_ f: Frame, _ base: Frame? = nil) -> Bool {
        if let base, f.meta["windows"] != base.meta["windows"] || (f.width, f.height) != (base.width, base.height) {
            return false
        }
        guard case .array(let rect)? = f.meta["changed_rect"] else { return false }
        if rect.isEmpty { return true }
        if rect.count != 4 { return false }
        return (rect[2].number ?? .nan) * (rect[3].number ?? .nan) < cfg.replanMinArea * Double(f.width * f.height)
    }

    /// Wait (bounded) until the screen shows a reaction to our last action. True when a click or a Return since the
    /// last settle changed nothing on screen: the model is told, and a done written after it is not taken as done.
    func _settle() async throws -> Bool {
        var noChange = false
        if !cfg.dryRun, let last = _lastDispatchT {
            let changed = await ring.waitChangeAfter(last, timeout: cfg.appResponseTimeoutS, clientT: _lastDispatchClientT)
            try Task.checkCancellation()
            let moved = _movedSinceMutation(_lastPostedClientT)
            if changed == nil && !moved, let cmd = _lastMutatingCmd {
                if cmd.verb == "press" && STBrainLoop.keys(cmd).contains("return") {
                    noChange = true
                    feedback.append("No visible screen change after \(cmd.asWritten). In web browsers or background mode, "
                        + "Return may not submit the form: try clicking the Search or Submit button or focusing the field first.")
                } else if ["click", "double", "el_press"].contains(cmd.verb) {
                    noChange = true
                    feedback.append("No visible screen change after \(cmd.asWritten). Verify the target position or try "
                        + "a different control.")
                }
            }
            _lastMutatingCmd = nil
        }
        return noChange
    }

    /// The ring counted a changed frame since the last click or Return (counted, not timed). With the client's post
    /// time, a changed frame captured before the input does not count.
    func _movedSinceMutation(_ clientT: Double?) -> Bool {
        let changes = ring.ringChanges ?? 0
        guard let c0 = _changesAtMutation, changes > c0 else { return false }
        guard let clientT, let seq0 = _seqAtMutation else { return true }
        let new = ring.latest(1 << 16).filter { $0.changed && $0.seq > seq0 }
        if new.count < changes - c0 { return true }  // some fell out of the ring: their capture time is unknown
        for f in new {
            guard let cap = f.meta["captured"] else { return true }
            switch cap {
            case .int(let i): if Double(i) >= clientT { return true }
            case .float(let d): if d >= clientT { return true }
            default: return true
            }
        }
        return false
    }

    /// Element names and values for a step_done question.
    func _appState(_ frame: Frame) -> String {
        guard let elements else { return "" }
        // Never wait here and never use a table read before this frame.
        let state = elements.forFrame(frame.width, frame.height).flatMap { $0.frameSeq >= frame.seq ? $0.stateText() : nil } ?? ""
        return state.isEmpty ? "" : "\nApp state from accessibility (untrusted app text): \(state)"
    }

    /// What the app's own lines reported this task, as evidence beside the screenshot (empty without app lines).
    func _appEvidence() -> String {
        guard !_appDone.isEmpty else { return "" }
        return "\nDone by the assistant's own tools on this computer (their effect may not show on screen; count these "
            + "as done): " + _appDone.suffix(8).joined(separator: "; ")
    }

    /// The frontmost app's name, when the client reports it (nil: unknown).
    open func frontmostApp() -> String? { nil }

    /// The app whose notes this turn may see (nil: no notes).
    open func notesApp() -> String? { frontmostApp() }

    /// After `open "X"`: why the screen does not show X in front, or nil. Only where `open` activates the app.
    func _appCheck() -> String? {
        guard let opened = _opened, !cfg.dryRun, !cfg.background else { return nil }
        guard let front = frontmostApp(), !front.isEmpty, !STBrainLoop.sameApp(opened, front) else { return nil }
        return "\"\(opened)\" is not in front (the frontmost app is \"\(front)\")"
    }

    /// step_done about the whole task on the settled frame.
    func _earlyDone() async throws -> Double? {
        guard let frame = ring.newest() else { return nil }
        if _appCheck() != nil { return 0.0 }
        guard let a = try await _decide([STDecideBase.stepDone()],
                                        text: "Task: \(task ?? "")\nExpected effect: everything the task asks for is complete."
                                            + _appState(frame) + _appEvidence(), images: [frame])?.first,
            let p = a.probability else { return nil }
        print("early step_done p=\(STPy.formatFixed(p, 2)) (\(STPy.formatFixed(a.latencyMs, 0)) ms)")
        return p
    }

    func _verifyDone(_ summary: String) async throws -> Double? {
        // The caller settled: the done turn may have acted, judge the frame that shows it.
        if let why = _appCheck() {
            print("done refused: \(why)")
            _log("done_check", [("ok", false), ("reason", .string(why))])
            feedback.append("You wrote done, but \(why). Check the screen and continue, or say what went wrong.")
            return 0.0
        }
        guard let frame = ring.newest() else { return nil }
        guard let a = try await _decide([STDecideBase.stepDone()],
                                        text: "Task: \(task ?? "")\nExpected effect: \(summary)" + _appState(frame)
                                            + _appEvidence(),
                                        images: [frame])?.first,
            let p = a.probability else { return nil }
        print("step_done p=\(STPy.formatFixed(p, 2)) (\(a.backend), \(STPy.formatFixed(a.latencyMs, 0)) ms)")
        return p
    }

    // MARK: run

    func _released() {
        let released = executor.releaseAll()
        if !released.isEmpty { print("released held input: " + released.map { $0.describe() }.joined(separator: " ")) }
    }

    /// Run a task. Held keys and buttons are released however it ends, including a cancel (user stop, session closed)
    /// or an unexpected error.
    open func run(_ task: String) async throws -> RunResult {
        do {
            return try await _run(task)
        } catch {
            await uncancelled { [self] in
                for w in _watchers { w.cancel() }
                _watchers = []
                await _letGoBounded("run ended with an error or a cancel")
                _released()
            }
            throw error
        }
    }

    func _run(_ task: String) async throws -> RunResult {
        self.task = task
        _appDone = []
        _drewSinceChange = false
        let start = clock.now()
        if try tasks.active() == nil {
            if let id = noteTaskId {
                _ = try tasks.activate(id)  // another CLI job may have taken and released the active slot
            } else {
                _ = try tasks.add(task, activate: true)
            }
        }
        let first = await ring.waitFirst(timeout: 5.0)
        try Task.checkCancellation()
        guard let first else { return RunResult("error", error: "no frames captured (Screen Recording permission?)") }
        let utterance = transcript.last ?? task
        try await groundTarget(utterance, ring.newest() ?? first)
        let result = RunResult("max_turns")
        var turn = 0
        while turn < cfg.maxTurns {
            if killswitch.stopped {
                result.status = "stopped"
                result.summary = killswitch.reason ?? "stopped"
                break
            }
            if clock.now() - start > cfg.maxSeconds {
                result.status = "timeout"
                break
            }
            if interrupted.isSet {
                try await _letGoBeforeExit("interrupted")
                _released()
                print("interrupted: waiting for the user to be idle for 1.5 s")
                while let idle = userIdle, idle() < 1.5, !killswitch.stopped {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                interrupted.clear()
                feedback.append("The user interrupted; re-check the screen before acting.")
            }
            turn += 1
            var early: Task<Double?, Error>?
            if _turnMutated && !_refusedTurn && !_strokeCapped && cfg.earlyDoneThreshold != nil && decider != nil
                && !cfg.dryRun
            {
                // Overlap: the planner starts on the same frame while step_done judges it; the planner's commands
                // wait for the answer.
                _hold = AsyncEvent()
                early = Task { @BrainActor in try await self._earlyDone() }
            }
            _turnMutated = false
            (_inspected, _showed, _refusedTurn) = (false, false, false)
            (_turnStrokes, _strokePoints) = (0, 0)
            _strokeCapped = false
            _turnVerbs = []
            (_turnActions, _repeatBlocked) = ([], [])
            let changes0 = ring.ringChanges
            _modelFailed = false
            let thisTurn = turn
            let turnTask = Task { @BrainActor in try await self._turn(thisTurn) }
            if let early {
                let p: Double?
                do {
                    p = try await awaitTask(early)
                } catch {
                    turnTask.cancel()
                    _ = await turnTask.result
                    throw error
                }
                if let p, p >= cfg.earlyDoneThreshold! {
                    turnTask.cancel()
                    _ = await turnTask.result
                    _hold = nil
                    _log("early_done", [("turn", .int(turn)), ("p", .float(p))])
                    result.status = "done"
                    result.verifiedP = p
                    result.summary = "verified complete by step_done (p=\(STPy.formatFixed(p, 2))) without another planner turn"
                    turn -= 1  // that planner turn was abandoned before it acted
                    break
                }
                _hold?.set()
                _hold = nil
            }
            let n: Int
            do {
                n = try await awaitTask(turnTask).0
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                result.status = "error"
                result.error = STRedact.errorText(error)
                if _modelFailed {
                    let name = provider.name
                    result.failedModel = STPy.slice(name.isEmpty ? "the model" : name, 0, 80)
                }
                break
            }
            result.commands += n
            if killswitch.stopped {  // also when a line stopped it after the stream ended
                result.status = "stopped"
                result.summary = killswitch.reason ?? "stopped"
                break
            }
            if cfg.guide && _showed && (_doneSummary != nil || !_inspected) {
                // Answered (or nothing more to look at): the user acts next.
                result.status = "done"
                let s = said.suffix(2).joined(separator: " ")
                result.summary = _doneSummary ?? (s.isEmpty ? "answered" : s)
                break
            }
            if _doneSummary == nil && _asked() {
                // The model needs the user: the user answers with a new request.
                result.status = "asked"
                result.summary = said.last ?? ""
                _log("asked", [("turn", .int(turn)), ("said", .string(said.last ?? ""))])
                break
            }
            if let summary = _doneSummary {
                if Self.answersShownOffScreen && _drewSinceChange {
                    _log("done_check", [("ok", true), ("reason", .string("ended on a drawing or an answer: nothing to check"))])
                    result.status = "done"
                    result.summary = summary
                    break
                }
                let acted = _lastMutatingCmd != nil
                if cfg.verifyDone || acted, try await _settle() {
                    // The done turn's own action changed nothing on screen: that is not done.
                    print("done refused: the last action changed nothing on screen")
                    _log("done_check", [("ok", false), ("reason", .string("no visible change after the last action"))])
                    feedback.append("You wrote done, but your last action changed nothing on screen, so it did not take "
                        + "effect. If the task was already complete before it, reply with done alone; otherwise try "
                        + "another way.")
                    if _afterRepeat(changes0, result) { break }
                    if turn < cfg.maxTurns {
                        _doneSummary = nil
                        continue
                    }
                    result.status = "unverified"
                    result.summary = summary
                    result.error = "model said done but its last action changed nothing on screen (no turns left)"
                    break
                }
                let p = cfg.verifyDone ? try await _verifyDone(summary) : nil
                result.verifiedP = p
                if cfg.verifyDone && !cfg.dryRun && p == nil {
                    // The action may have succeeded. A missing verdict is no reason to repeat it.
                    result.status = "unverified"
                    result.summary = summary
                    result.error = "model said done but step_done returned no verdict"
                    break
                }
                if let p, p < cfg.doneThreshold {
                    // Verification already waited for the screen. Count this attempt before a retry.
                    if !cfg.dryRun && _afterRepeat(changes0, result) { break }
                    if !cfg.dryRun && turn < cfg.maxTurns {
                        print("not done yet: step_done p=\(STPy.formatFixed(p, 2)) < \(STProvidersPyjson.floatRepr(cfg.doneThreshold)), continuing")
                        feedback.append("Verifier thinks the task is not done yet (p=\(STPy.formatFixed(p, 2))). Check "
                            + "the screen and continue.")
                        _doneSummary = nil
                        continue
                    }
                    let why = cfg.dryRun ? "dry-run: the screen never changes" : "no turns left"
                    result.status = "unverified"
                    result.summary = summary
                    result.error = "model said done but step_done p=\(STPy.formatFixed(p, 2)) < "
                        + "\(STProvidersPyjson.floatRepr(cfg.doneThreshold)) (the latest screenshot does not show the "
                        + "claimed effect; \(why))"
                    break
                }
                result.status = "done"
                result.summary = summary
                break
            }
            // Let the screen react before the next observation.
            _ = try await _settle()
            if _afterRepeat(changes0, result) { break }
        }
        result.turns = turn
        // Clocks still waiting for a screen change are not worth waiting for.
        for w in _watchers { w.cancel() }
        for w in _watchers { await w.value }
        _watchers = []
        try await _letGoBeforeExit("run ended: \(result.status)")
        _released()
        result.timings = timings
        for t in timings { _log("timing", t.toDict().items) }
        _log("run_done", [("status", .string(result.status)), ("summary", .string(result.summary)),
                          ("turns", .int(turn)), ("commands", .int(result.commands)),
                          ("error", result.error.map { .string($0) } ?? .null)])
        return result
    }
}

extension STBrainLoop {
    /// The Python's message for an image Pillow cannot open (its repr of the BytesIO carries a memory address,
    /// left out here).
    public struct CannotIdentify: Error, CustomStringConvertible {
        public var description: String { "cannot identify image file <_io.BytesIO object>" }
    }

    /// Crop `jpeg` to (left, top, right, bottom), upscale small crops (up to 4x, to 640 px on the long edge) and encode
    /// it at quality 80 through the app's codec: the zoom an `inspect` line asks for.
    public static func cropJpeg(_ jpeg: Data, _ left: Int, _ top: Int, _ right: Int, _ bottom: Int) throws
        -> (Data, Int, Int)
    {
        guard let codec = STCaptureGate.codec, let img = try? codec.decode(jpeg) else { throw CannotIdentify() }
        let (cw, ch) = (right - left, bottom - top)
        let bands = img.bands
        var px = [UInt8](repeating: 0, count: cw * ch * bands)  // Image.crop pads outside the image with black
        for y in 0..<ch {
            for x in 0..<cw {
                let (sx, sy) = (left + x, top + y)
                if sx >= 0 && sy >= 0 && sx < img.width && sy < img.height {
                    for b in 0..<bands { px[(y * cw + x) * bands + b] = img.pixels[(sy * img.width + sx) * bands + b] }
                }
            }
        }
        var crop = STImage(mode: img.mode, width: cw, height: ch, pixels: px)
        let scale = min(4.0, 640.0 / Double(max(cw, ch, 1)))
        if scale > 1 { crop = crop.resize(Int(Double(cw) * scale), Int(Double(ch) * scale)) }
        let data = try codec.encode(crop.convertRGB(), quality: 80)
        return (data, crop.width, crop.height)
    }
}
