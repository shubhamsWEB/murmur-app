// Murmur's commands on the ported brain (StarlingBrain): the model Murmur uses for commands as the brain's provider,
// and the connection loop that joins Starling's Mac client to the brain's Session in this process (in Starling a
// WebSocket and the Python's Hub join them).
//
// This file uses StarlingBrain and Foundation only, so it builds and is tested on Linux with the brain. The Mac half
// (the client, the screen and the input) is MacScreenAgent.swift.

import Foundation
import StarlingBrain

/// The AI Murmur uses for commands (Commands & Assistants), as the brain's provider. Murmur Cloud is never one: the
/// brain plans from screenshots, and Murmur Cloud never gets screen pictures (`RouterChoice.allowedForPrivateWork`).
public struct ScreenAgentModel: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// Ollama on this Mac.
        case local
        case anthropic
        case openai
        /// Sarvam's Token Factory with your key: the brain's `sarvam:` provider, which reads text only.
        case sarvam
    }

    public var kind: Kind
    public var model: String
    /// Where Sarvam's chat API is, without `/chat/completions` (Murmur sends to `<base>/chat/completions` too).
    public var sarvamBase = "https://api.sarvam.ai/v2"

    public init(_ kind: Kind, model: String, sarvamBase: String? = nil) {
        self.kind = kind
        self.model = model
        if let sarvamBase { self.sarvamBase = sarvamBase }
    }

    /// The brain's provider spec ("anthropic:claude-…", "sarvam:sarvam-105b").
    public var spec: String {
        switch kind {
        case .local: return "ollama:\(model)"
        case .anthropic: return "anthropic:\(model)"
        case .openai: return "openai:\(model)"
        case .sarvam: return "sarvam:\(model)"
        }
    }
}

public enum ScreenAgentBrain {
    /// How long one task may run. The brain's own defaults (6 turns, 10 when driving, 2 minutes) stopped real tasks
    /// part way: "open my LinkedIn and get the portfolio link" used its 10 turns in 51 s. Runaway runs are still caught
    /// by the brain's repeat guard (the same actions with no change on screen), by this time limit, and by Stop.
    public static let maxTurns = 60
    public static let maxSeconds = 600.0

    /// The brain's config for Murmur: Sarvam through the brain's own `sarvam:` provider (text only: the model gets the
    /// element table, never a screenshot) at Murmur's URL, Ollama on this Mac, keys from Murmur only (`environment` is
    /// empty: never the environment the app was started with), and the offline checker for the safety gate's risk
    /// questions (no key; nothing leaves the Mac for them).
    public static func config(for m: ScreenAgentModel) -> Config {
        murmurBrain()
        let cfg = Config()
        cfg.maxTurns = maxTurns
        cfg.maxSeconds = maxSeconds
        // 600 was spent on thinking alone by models that think before they answer, and cut a report off mid-line
        // (then the whole line was refused). Only what's written is paid for.
        cfg.maxTokens = 6000
        cfg.confirmPolicy = confirmPolicy
        cfg.environment = { [:] }
        cfg.dataDir = dataDir
        cfg.baseUrls["sarvam"] = m.sarvamBase
        cfg.keyEnvs["sarvam"] = []
        cfg.baseUrls["ollama"] = "http://127.0.0.1:11434/v1"
        cfg.provider = m.spec
        // The safety gate's risk question. A model that already sees the screen answers it with the screenshot (as
        // Starling's default decider does); the offline keyword check alone reads the task's words, so a task like
        // "stats of my recent post" made every click ask. The offline check stays the floor (risky buttons, a slow or
        // failed answer). The model on this Mac, and Sarvam (text only), keep the offline check.
        switch m.kind {
        case .anthropic, .openai: cfg.decider = "structured:\(m.spec)"
        default: cfg.decider = "local"
        }
        return cfg
    }

    /// Murmur's key lookup (vendor name -> key: "anthropic", "openai", "sarvam") for the brain's providers and for the
    /// session's check that the model has a key. Nil clears it.
    public static func useKeys(_ key: (@Sendable (String) -> String?)?) {
        guard let key else {
            STProvidersBase.keyLookup = nil
            return
        }
        // Every key handed over is scrubbed from errors and logs by value too.
        STProvidersBase.keyLookup = { vendor in
            let k = key(vendor)
            if let k { STRedact.rememberSecret(k) }
            return k
        }
    }

    /// Which actions stop to ask: only payments and purchases, deletions, and account or security changes (the
    /// default), or every one the safety gate flags (`defaults write com.copico.Murmur agentConfirmPolicy all`).
    public static var confirmPolicy: String {
        if live { return liveAsksBeforeRisky ? STConfirmPolicy.liveRisky : STConfirmPolicy.never }
        return UserDefaults.standard.string(forKey: "agentConfirmPolicy") == STConfirmPolicy.all
            ? STConfirmPolicy.all : STConfirmPolicy.paymentsAndDeletions
    }

    /// A Live session is on: nothing asks "Go ahead?" until it ends (the user's choice; Esc twice stops it), but
    /// what can't be taken back (`liveAsksBeforeRisky`).
    nonisolated(unsafe) public static var live = false

    /// A realtime Live session (OpenAI, Gemini, Qwen) is told who it answers (`STLiveAgent.SELECTIVE`): set from
    /// Murmur's "Listen selectively" setting before the session starts.
    public static var listensSelectively: Bool {
        get { STLiveAgent.listensSelectively }
        set { STLiveAgent.listensSelectively = newValue }
    }

    /// In Live, paying, deleting and account changes still ask first (Settings; on unless turned off): a session
    /// that acts on what it hears shouldn't be able to spend or delete on a sentence from a film.
    public static var liveAsksBeforeRisky: Bool {
        UserDefaults.standard.object(forKey: "liveAsksBeforeRisky") as? Bool ?? true
    }

    /// What the brain is in Murmur: it is called Murmur in its prompts and messages.
    public static func murmurBrain() {
        STBrand.name = "Murmur"
    }

    /// Where the brain keeps its tasks, notes and runs: Murmur's own Application Support folder, not `~/.starling`.
    public static var dataDir: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Murmur/brain").path
    }

    /// The same words (case, punctuation and spacing aside): a partial transcript against the final one.
    public static func sameWords(_ a: String, _ b: String) -> Bool {
        func words(_ s: String) -> [String] {
            s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        return words(a) == words(b)
    }

    /// What to show for a request the session refused before any task started ("missing_key" and the like): the
    /// brain's text names its own settings page and an environment variable, Murmur keeps keys in its settings.
    public static func refusal(_ code: String, _ message: String) -> String {
        if code == "missing_key", let range = message.range(of: ". Add it") {
            return message[..<range.lowerBound] + ". Add it in Murmur's settings (AI for commands)."
        }
        return "The agent brain didn't take that: \(message)"
    }
}

/// Murmur's own agent as the app handles it: the request in, its answer (or why not) out. `shouldStop` turns true when
/// the task is stopped.
public typealias MurmurDelegate = @Sendable (_ request: String, _ shouldStop: @escaping @Sendable () -> Bool) async
    -> (answer: String, error: String?)

/// One of Murmur's own tools the planner may call directly as a line of its own (`search_files "tax pdf"`).
public struct MurmurTool: Sendable, Equatable {
    public var name: String
    public var argument: String
    public var use: String
    /// Only reads (a search, a question): no risk score needed.
    public var readsOnly: Bool
    public init(name: String, argument: String, use: String, readsOnly: Bool) {
        self.name = name
        self.argument = argument
        self.use = use
        self.readsOnly = readsOnly
    }
}

/// Runs one of Murmur's tools: its name, the line's string; what it did or found (or why not).
public typealias MurmurToolCall = @Sendable (_ tool: String, _ value: String, _ shouldStop: @escaping @Sendable () -> Bool)
    async -> (answer: String, error: String?)

/// Murmur's tools for the brain, and how to run them.
public struct MurmurTools: Sendable {
    public var list: [MurmurTool]
    public var call: MurmurToolCall
    public init(list: [MurmurTool], call: @escaping MurmurToolCall) {
        self.list = list
        self.call = call
    }
}

/// `murmur "<request>"`: the planner hands one request to Murmur's own agent (CommandAgent on the Mac, agent.rs on
/// Windows), so Murmur's features the brain has no line for stay reachable. Its answer is the line's feedback. Murmur's
/// tools that need no screen (file search, system settings, memory, calendar…) are lines of their own too, run at
/// once. The brain gates these lines like any other (see `Brain._appLine`), and Murmur's tools keep their own
/// confirmations.
public final class MurmurLines: AppLines, @unchecked Sendable {
    public static let verb = "murmur"
    /// The prompt addition, marked as Murmur's, only on brains that have this.
    public static let hint = """
        [Murmur: more lines] This agent runs inside Murmur, the user's voice assistant. Besides the lines above you \
        may write: murmur "<request>". It hands the request, in plain words, to Murmur's own agent, which can find \
        files on this computer, answer from the user's memory and meeting notes, run quick commands and system \
        settings (volume, brightness, Wi-Fi, Bluetooth, lock screen, media), read and use browser tabs, search the \
        web, send messages and run coding helpers. Its answer comes back next turn. Use it for those things, not for \
        steps you can do on the screen, and write it as the last line of a turn.
        """

    let delegate: MurmurDelegate
    let tools: MurmurTools?

    public init(_ delegate: @escaping MurmurDelegate, tools: MurmurTools? = nil) {
        self.delegate = delegate
        self.tools = tools
    }

    public var verbs: Set<String> { Set([Self.verb] + (tools?.list.map(\.name) ?? [])) }

    public var hint: String {
        guard let tools, !tools.list.isEmpty else { return Self.hint }
        let lines = tools.list.map { "\($0.name) \"<\($0.argument)>\": \($0.use)" }
        return Self.hint + "\n" + """
            [Murmur: its tools, one line each, run at once] Prefer these over murmur "<request>" and over doing the \
            same on the screen (murmur "<request>" is for what they don't cover: meetings, messages, browser tabs, \
            coding helpers). To find \
            a file never search in Finder or Spotlight, write search_files; for volume, brightness, Wi-Fi, Bluetooth, \
            media or the lock screen never open System Settings or Control Center, write the line. The result comes \
            back next turn; when it says it was shown to the user, the task is usually done. Each takes one string in \
            quotes:
            """ + "\n" + lines.joined(separator: "\n")
    }

    public func readsOnly(_ verb: String) -> Bool {
        tools?.list.first(where: { $0.name == verb })?.readsOnly ?? false
    }

    public func run(_ verb: String, _ text: String, shouldStop: @escaping @Sendable () -> Bool) async -> AppLineResult {
        if verb != Self.verb, let tools, tools.list.contains(where: { $0.name == verb }) {
            let (answer, error) = await tools.call(verb, text, shouldStop)
            return AppLineResult(answer: answer, error: error)
        }
        let (answer, error) = await delegate(text, shouldStop)
        return AppLineResult(answer: answer, error: error)
    }

    /// Add `murmur` and the tools' verbs to the brain's grammar (on) or take them out (off).
    public static func register(_ on: Bool, tools: [String] = []) {
        var verbs = STCommands.appVerbs
        let mine = Set([verb] + tools)
        if on { verbs.formUnion(mine) } else { verbs = verbs.filter { $0 != verb && !registered.contains($0) } }
        registered = on ? Set(tools) : []
        STCommands.appVerbs = verbs
    }

    nonisolated(unsafe) private static var registered: Set<String> = []
}

/// Between a request handed to Murmur's agent and a restart on the user's final words, whichever comes first wins,
/// at once (not on the main actor later): once a request is handed over, the task never starts again (it could do it
/// twice); once a restart is decided, no request is handed over any more (the old task is being replaced).
public final class HandOver: @unchecked Sendable {
    private let lock = NSLock()
    private var state = 0  // 0 open, 1 handed over, 2 restarting

    public init() {}

    /// A request is about to go to Murmur's agent: false when a restart was decided first (then it doesn't go).
    public func handOver() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if state == 0 { state = 1 }
        return state == 1
    }

    /// The task is to start again: false when a request was handed over first (then it must not).
    public func restart() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == 0 else { return false }
        state = 2
        return true
    }

    public var handed: Bool { lock.lock(); defer { lock.unlock() }; return state == 1 }
}

/// What the screen agent tells Murmur while it works.
public struct ScreenAgentHost {
    /// What it is doing now (a step, or what it said), for the HUD.
    public var status: @MainActor (String) -> Void
    /// A step that didn't work.
    public var problem: @MainActor (String) -> Void
    /// Ask before an action the safety gate wants confirmed (title, detail). True: go ahead.
    public var confirm: @MainActor (String, String) async -> Bool
    /// Log lines.
    public var log: @MainActor (String) -> Void
    /// Live mode: what the session is doing now (the bar at the top of the screen), with a line to show.
    public var live: (@MainActor (LivePhase, String) -> Void)?
    /// Live mode: how loud the microphone is, 0 to 1 (the orb moves with your voice).
    public var level: (@MainActor (Float) -> Void)?

    public init(status: @escaping @MainActor (String) -> Void, problem: @escaping @MainActor (String) -> Void,
                confirm: @escaping @MainActor (String, String) async -> Bool, log: @escaping @MainActor (String) -> Void)
    {
        self.status = status
        self.problem = problem
        self.confirm = confirm
        self.log = log
    }
}

/// Where a Live session is: the label on the bar at the top of the screen.
public enum LivePhase: String, Sendable {
    case starting, listening, hearing, thinking, working, speaking
}

/// The client's messages to the brain, in order: the in-process stand-in for the WebSocket's receiving end.
public final class BrainInbox: @unchecked Sendable {
    public enum Next: Sendable {
        case message(Incoming)
        /// The client hung up (nothing more will come).
        case closed
        case timedOut
    }

    private let lock = NSLock()
    private var queue: [Incoming] = []
    private var finished = false
    private var waiter: CheckedContinuation<Next, Never>?
    private var waiterToken = 0

    public init() {}

    /// A message from the client.
    public func push(_ message: Incoming) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: .message(message))
            return
        }
        queue.append(message)
        lock.unlock()
    }

    /// The client hung up: what is queued is still read, then `next` answers `.closed`.
    public func finish() {
        lock.lock()
        finished = true
        let w = waiter  // someone waits only on an empty queue
        waiter = nil
        lock.unlock()
        w?.resume(returning: .closed)
    }

    /// The next message; `.timedOut` when `timeout` seconds pass first. One reader at a time.
    public func next(timeout: Double? = nil) async -> Next {
        await withCheckedContinuation { (c: CheckedContinuation<Next, Never>) in
            lock.lock()
            if !queue.isEmpty {
                let m = queue.removeFirst()
                lock.unlock()
                c.resume(returning: .message(m))
                return
            }
            if finished {
                lock.unlock()
                c.resume(returning: .closed)
                return
            }
            waiterToken += 1
            let token = waiterToken
            waiter = c
            lock.unlock()
            if let timeout {
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                    self.expire(token)
                }
            }
        }
    }

    private func expire(_ token: Int) {
        lock.lock()
        guard token == waiterToken, let w = waiter else {
            lock.unlock()
            return
        }
        waiter = nil
        lock.unlock()
        w.resume(returning: .timedOut)
    }
}

/// The Python's `Hub.websocket` (as the Rust port's `server::connection`), for a client in this process.
public enum BrainLink {
    /// Why a connection ended without a session (the Python closes the WebSocket with code 1008 and this reason).
    public static let invalidCreate = "invalid session.create or missing consent"

    /// The first message must be a `session.create` (within `firstWait` seconds); then every message goes to the
    /// session, and one it refuses gets an `error` event (`dry_run_only`, `missing_key` or `bad_event`) while the
    /// session stays open. Returns when the client hangs up (nil), or the close reason for a bad start. The session is
    /// closed either way.
    @BrainActor
    public static func serve(_ session: Session, _ inbox: BrainInbox, firstWait: Double = 10) async -> String? {
        let out = await run(session, inbox, firstWait)
        await session.close()
        return out
    }

    @BrainActor
    static func run(_ session: Session, _ inbox: BrainInbox, _ firstWait: Double) async -> String? {
        let first: Incoming
        switch await inbox.next(timeout: firstWait) {
        case .message(let m): first = m
        case .closed: return nil
        case .timedOut: return invalidCreate
        }
        guard case .text(let raw) = first, let event = (try? STPy.jsonLoads(raw))?.object,
              event["type"] == .string("session.create"), let data = event["data"]?.object
        else { return invalidCreate }
        do {
            try session.create(data)
        } catch {
            return invalidCreate
        }
        while case .message(let message) = await inbox.next() {
            do {
                try await session.receive(message)
            } catch {
                let e = PyError.of(error)
                let (code, text): (String, String)
                switch e.name {
                case "DryRunOnly": (code, text) = ("dry_run_only", e.message)
                case "MissingKey": (code, text) = ("missing_key", e.message)
                default: (code, text) = ("bad_event", "Invalid event or busy session")
                }
                session.emit("error", [("code", .string(code)), ("message", .string(text))])
            }
        }
        return nil
    }
}
