// Port of src/starling/decide/base.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Decider contract: bounded, typed judgments answered by a fast backend.
//
// Backends: OpenAI Decisions API (`openai:<model>`), structured output on any provider (`structured:<provider spec>`),
// TypeSafe Jev (`jev:...`), Nemotron Decision on your own server (`nemotron[:<model>]`), and the offline `local`
// heuristic decider in Decide/Local.swift.
//
// Adapter convention: each backend exposes `create(specRest, config) -> Decider`, where `specRest` is the decider
// string after the first colon (for "structured:openrouter:x/y" it is "openrouter:x/y").
//
// Python's exceptions come back as `DecideError`, which keeps the Python class name (callers print
// `type(exc).__name__`).

import Foundation

/// An exception a decider raises, with its Python class.
public enum DecideError: Error, Equatable, CustomStringConvertible, Sendable {
    /// `MalformedDecision(message)` (a ValueError): the backend answered, but with nothing usable: an error status, no
    /// JSON, an empty or incomplete answer set, a wrong type or an out-of-range value. Unlike a backend that cannot be
    /// reached, this fails closed: the safety gate asks instead of falling back to the offline check. The message
    /// never carries the reply body or the URL.
    case malformed(String)
    /// `ValueError` or a subclass other than MalformedDecision (`JSONDecodeError`): class name and `str(exc)`.
    case value(typeName: String, message: String)
    /// Any other exception (`KeyError` for a missing key variable, httpx's `HTTPStatusError`, `ConnectError`,
    /// `ReadTimeout`, the providers' `ProviderError`, `TypeError`, `RecursionError`...): class name and `str(exc)`.
    case other(typeName: String, message: String)

    /// `ValueError(message)`
    public static func valueError(_ message: String) -> DecideError { .value(typeName: "ValueError", message: message) }

    /// `type(exc).__name__`
    public var typeName: String {
        switch self {
        case .malformed: return "MalformedDecision"
        case .value(let t, _), .other(let t, _): return t
        }
    }

    /// `str(exc)`
    public var message: String {
        switch self {
        case .malformed(let m): return m
        case .value(_, let m), .other(_, let m): return m
        }
    }

    public var description: String { message }

    /// `isinstance(exc, MalformedDecision)`
    public var isMalformed: Bool { if case .malformed = self { return true }; return false }

    /// `isinstance(exc, ValueError)` (MalformedDecision is one).
    public var isValueError: Bool {
        switch self {
        case .malformed, .value: return true
        case .other: return false
        }
    }
}

/// One question: `kind` is "predicate", "choice" or "score" (kept as text, as in Python, so a bad kind can be
/// represented and refused by `STDecideStructured.validate`).
public struct Question: Equatable, Sendable {
    public var name: String
    public var kind: String
    public var instructions: String
    /// for choice
    public var options: [String]?
    /// for score (2-10)
    public var levels: Int?

    public init(name: String, kind: String, instructions: String, options: [String]? = nil, levels: Int? = nil) {
        self.name = name
        self.kind = kind
        self.instructions = instructions
        self.options = options
        self.levels = levels
    }

    /// Positional, as the Python dataclass is called: `Question("risk", "score", "How risky?", levels: 3)`.
    public init(_ name: String, _ kind: String, _ instructions: String, _ options: [String]? = nil, levels: Int? = nil) {
        self.init(name: name, kind: kind, instructions: instructions, options: options, levels: levels)
    }

    /// Python's `==` compares the text by code point (Swift's String `==` would merge "é" and "e\u{301}").
    public static func == (a: Question, b: Question) -> Bool {
        STPy.eq(a.name, b.name) && STPy.eq(a.kind, b.kind) && STPy.eq(a.instructions, b.instructions)
            && a.levels == b.levels && STDecideBase.eq(a.options, b.options)
    }
}

/// One answer. `probabilities` is Python's `dict[str, float]` in insertion order (a key set twice keeps its first
/// place and its last value): read it with `probability(of:)`.
public struct Answer: Equatable, Sendable {
    public var name: String
    public var kind: String
    /// predicate
    public var probability: Double?
    /// choice
    public var choice: String?
    public var probabilities: [(String, Double)]?
    /// score (0 .. levels-1; may be fractional)
    public var score: Double?
    public var latencyMs: Double
    public var backend: String
    /// choice confidence when the backend reports it (Decisions API)
    public var confidence: Double?

    public init(name: String, kind: String, probability: Double? = nil, choice: String? = nil,
                probabilities: [(String, Double)]? = nil, score: Double? = nil, latencyMs: Double = 0.0,
                backend: String = "", confidence: Double? = nil)
    {
        self.name = name
        self.kind = kind
        self.probability = probability
        self.choice = choice
        self.probabilities = probabilities
        self.score = score
        self.latencyMs = latencyMs
        self.backend = backend
        self.confidence = confidence
    }

    /// Positional, as the Python dataclass is called: `Answer(q.name, q.kind, backend: "local")`.
    public init(_ name: String, _ kind: String, probability: Double? = nil, choice: String? = nil,
                probabilities: [(String, Double)]? = nil, score: Double? = nil, latencyMs: Double = 0.0,
                backend: String = "", confidence: Double? = nil)
    {
        self.init(name: name, kind: kind, probability: probability, choice: choice, probabilities: probabilities,
                  score: score, latencyMs: latencyMs, backend: backend, confidence: confidence)
    }

    /// `answer.probabilities[key]`
    public func probability(of key: String) -> Double? {
        probabilities?.first { STPy.eq($0.0, key) }?.1
    }

    /// `dataclasses.asdict(answer)` as JSON (the control channel's `decide` reply).
    public var asDict: STPyJSON {
        func num(_ x: Double?) -> STPyJSON { x.map { .float($0) } ?? .null }
        var d = STPyDict()
        d["name"] = .string(name)
        d["kind"] = .string(kind)
        d["probability"] = num(probability)
        d["choice"] = choice.map { .string($0) } ?? .null
        d["probabilities"] = probabilities.map { .object(STPyDict($0.map { ($0.0, STPyJSON.float($0.1)) })) } ?? .null
        d["score"] = num(score)
        d["latency_ms"] = .float(latencyMs)
        d["backend"] = .string(backend)
        d["confidence"] = num(confidence)
        return .object(d)
    }

    public static func == (a: Answer, b: Answer) -> Bool {
        STPy.eq(a.name, b.name) && STPy.eq(a.kind, b.kind) && a.probability == b.probability
            && STDecideBase.eq(a.choice, b.choice) && a.score == b.score && a.latencyMs == b.latencyMs
            && STPy.eq(a.backend, b.backend) && a.confidence == b.confidence
            && STDecideBase.eq(a.probabilities, b.probabilities)
    }
}

/// `Decider`: `name`, and `async def decide(questions, *, text="", images=(), state=None) -> list[Answer]`.
public protocol Decider: AnyObject, Sendable {
    /// `decider.name`
    var name: String { get }
    /// `getattr(decider, "text_only", False)`: the backend reads text only (Nemotron), so the safety gate keeps its
    /// offline check as a floor.
    var textOnly: Bool { get }
    /// `await decider.decide(questions, text=text, images=images, state=state)`
    func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer]
}

extension Decider {
    public var textOnly: Bool { false }

    /// `decide(questions, text=..., images=...)` with Python's defaults (no state).
    public func decide(_ questions: [Question], text: String = "", images: [Frame] = []) async throws -> [Answer] {
        try await decide(questions, text: text, images: images, state: nil)
    }
}

/// decide/base.py's functions: the five standard questions. Builders keep wording in one place so every backend sees
/// identical instructions.
public enum STDecideBase {
    public static func addressedToAgent() -> Question {
        Question(
            "addressed_to_agent", "predicate",
            "Is this transcript chunk a request or instruction addressed to the computer "
                + "assistant (as opposed to background talk, a phone call, or the user talking "
                + "to someone else)?")
    }

    public static func target(_ options: [String]) -> Question {
        Question(
            "target", "choice",
            "The user referred to something on screen (for example 'this' or 'that'). "
                + "Which candidate element do they most likely mean?",
            options)
    }

    public static func stepDone() -> Question {
        Question(
            "step_done", "predicate",
            "Looking at the latest screenshot, has the expected effect described in the text happened?")
    }

    public static func risk(_ levels: Int = 5) -> Question {
        Question(
            "risk", "score",
            "Is executing this computer action right now irreversible and high-risk? High "
                + "only for: sending a message, email or post (pressing Send, or Return in a "
                + "message box), deleting files or data, purchases and payments, entering a "
                + "password or other credentials. Everything else is low, even when it changes "
                + "something: opening, navigating, scrolling, typing into ordinary fields, "
                + "editing a draft, saving, closing or quitting an app, dragging, copying, pasting.",
            levels: levels)
    }

    public static func needsReplan() -> Question {
        Question(
            "needs_replan", "predicate",
            "Given the latest screenshot and the plan in the text, is the plan stale "
                + "(the screen changed in a way that makes the remaining steps wrong, e.g. a "
                + "dialog, error, login wall or a different app appeared)?")
    }

    // MARK: - helpers for the port

    /// Insert into an ordered `dict[str, float]` as Python does: an existing key keeps its place, takes the value.
    public static func dictSet(_ dict: inout [(String, Double)], _ key: String, _ value: Double) {
        if let i = dict.firstIndex(where: { STPy.eq($0.0, key) }) {
            dict[i].1 = value
        } else {
            dict.append((key, value))
        }
    }

    static func eq(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let x?, let y?): return STPy.eq(x, y)
        default: return false
        }
    }

    static func eq(_ a: [String]?, _ b: [String]?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let x?, let y?): return x.count == y.count && zip(x, y).allSatisfy { STPy.eq($0, $1) }
        default: return false
        }
    }

    static func eq(_ a: [(String, Double)]?, _ b: [(String, Double)]?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let x?, let y?): return x.count == y.count && zip(x, y).allSatisfy { STPy.eq($0.0, $1.0) && $0.1 == $1.1 }
        default: return false
        }
    }

    /// Python's `time.perf_counter()` in seconds.
    static func perfCounter() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
}

/// A Python str as a dictionary or set key: equal by code point (Swift's String would merge canonically equivalent
/// text such as "é" and "e\u{301}", which Python keeps apart).
struct PyStrKey: Hashable {
    let s: String
    init(_ s: String) { self.s = s }
    static func == (a: PyStrKey, b: PyStrKey) -> Bool { STPy.eq(a.s, b.s) }
    func hash(into h: inout Hasher) { for c in s.unicodeScalars { h.combine(c.value) } }
}
