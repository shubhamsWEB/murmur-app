// Shared helpers for the safety gate's and the routines' tests (ports of Starling's src/starling/safety/gate.py and
// tasks/routines.py, MIT): fixtures, commands and gates from their JSON, and scripted deciders.

import Foundation
import XCTest
@testable import StarlingBrain

enum GateFixtures {
    static func directory(_ sub: String = "shell/starling/clients/brain/agent/tests/fixtures") throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent(sub)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    static var cache: [String: STPyJSON] = [:]
    static let lock = NSLock()

    /// A fixture, read with Python's JSON rules (key order and int/float kept); `sub` is its folder in Murmur.
    static func load(_ name: String, in sub: String = "shell/starling/clients/brain/agent/tests/fixtures") throws
        -> STPyJSON
    {
        lock.lock()
        defer { lock.unlock() }
        if let v = cache[name] { return v }
        let data = try Data(contentsOf: try directory(sub).appendingPathComponent(name))
        let v = try STPy.jsonLoads(String(decoding: data, as: UTF8.self))
        cache[name] = v
        return v
    }

    static func strings(_ v: STPyJSON?) -> [String] { (v?.array ?? []).compactMap(\.string) }

    static func command(_ v: STPyJSON) -> Command {
        Command(v["verb"]!.string!, v["args"]?.object ?? STPyDict(), v["raw"]!.string!, 0, source: v["source"]?.string)
    }

    static func cmd(_ verb: String, _ args: STPyDict, _ raw: String) -> Command { Command(verb, args, raw) }

    /// A score as the recorders wrote it: .some(nil) for null, a number for an int or float, nil for a type a Double
    /// cannot hold (str, bool, bytes).
    static func score(_ v: STPyJSON?) -> Double?? {
        guard let v, v != .null else { return .some(nil) }
        if let i = v["int"]?.int { return .some(Double(i)) }
        if let f = v["float"] {
            switch f {
            case .string("nan"): return .some(.nan)
            case .string("inf"): return .some(.infinity)
            case .string("-inf"): return .some(-.infinity)
            default: return .some(Double(v["repr"]!.string!)!)
            }
        }
        return nil
    }

    static func answers(_ v: STPyJSON?) -> [Answer]? {
        var out: [Answer] = []
        for a in v?.array ?? [] {
            var ans = Answer(name: a["name"]?.string ?? "", kind: a["kind"]?.string ?? "score")
            guard let s = score(a["score"]) else { return nil }
            ans.score = s
            out.append(ans)
        }
        return out
    }

    /// The expected text with an int score's repr read as Python prints the float the port holds.
    static func floatReprs(_ text: String, _ calls: [STPyJSON]) -> String {
        var out = text
        for c in calls {
            for a in c["answers"]?.array ?? [] {
                guard let s = a["score"], let i = s["int"]?.int, let r = s["repr"]?.string else { continue }
                out = out.replacingOccurrences(
                    of: "unusable risk score \(r))", with: "unusable risk score \(STSafetyGate.floatRepr(Double(i))))")
            }
        }
        return out
    }

    /// A gate with the recorded settings (missing ones at Python's defaults) and held keys.
    static func gate(_ state: STPyJSON, _ decider: Decider? = nil,
                     confirm: ((Command, Verdict) async throws -> Bool)? = nil) -> SafetyGate
    {
        let g = try! SafetyGate(
            decider, threshold: state["threshold"]?.number ?? 0.6, timeoutS: state["timeout_s"]?.number ?? 2.5,
            mode: state["mode"]?.string ?? "mutating", levels: state["levels"]?.int ?? 5, confirm: confirm,
            live: state["live"]?.bool ?? false, confirmations: state["confirmations"]?.bool ?? true,
            platform: state["platform"]!.string!, fastPath: state["fast_path"]?.bool ?? true)
        g.held = Set(strings(state["held"]))
        if let reported = state["reported"]?.array {
            let keys = Set(reported.compactMap(\.string))
            g.reportedHeld = { keys }
        }
        return g
    }

    static func confirmFn(_ kind: String?) -> ((Command, Verdict) async throws -> Bool)? {
        switch kind {
        case nil: return nil
        case "yes": return { _, _ in true }
        case "no": return { _, _ in false }
        default: return { _, _ in throw DecideError.other(typeName: "RuntimeError", message: "confirm failed") }
        }
    }

    static func verdict(_ v: STPyJSON) -> Verdict {
        var risk: Double?
        switch v["risk"] {
        case .some(.object(let o)): risk = o["float"]?.string == "nan" ? .nan : (o["float"]?.string == "inf" ? .infinity : -.infinity)
        case .some(let r) where r != .null: risk = r.number
        default: risk = nil
        }
        return Verdict(v["action"]!.string!, v["reason"]!.string!, risk, nil, v["backend"]!.string!,
                       fast: v["fast"]!.bool!)
    }

    static func sameFloat(_ a: Double?, _ b: Double?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let x?, let y?): return x == y || (x.isNaN && y.isNaN)
        default: return false
        }
    }

    /// Differences between a verdict and the recorded one (decisionMs is a time: not compared).
    static func verdictDiff(_ got: Verdict, _ want: STPyJSON) -> String? {
        let w = verdict(want)
        if STPy.eq(got.action, w.action) && STPy.eq(got.reason, w.reason) && sameFloat(got.risk, w.risk)
            && STPy.eq(got.backend, w.backend) && got.fast == w.fast
        {
            return nil
        }
        return "got (\(got.action), \(STPy.repr(got.reason)), \(String(describing: got.risk)), \(STPy.repr(got.backend)), fast \(got.fast)) want (\(w.action), \(STPy.repr(w.reason)), \(String(describing: w.risk)), \(STPy.repr(w.backend)), fast \(w.fast))"
    }

    static func frame() -> Frame { Frame(jpeg: Data([0, 0, 0, 0]), width: 128, height: 96, t: 0) }

    static func report(_ what: String, _ n: Int, _ diffs: [String], file: StaticString = #filePath, line: UInt = #line) {
        print("\(what): \(n) cases, \(diffs.count) differences")
        XCTAssert(diffs.isEmpty, "\(what): \(diffs.count) differences:\n" + diffs.prefix(60).joined(separator: "\n"),
                  file: file, line: line)
    }

    /// Runs an async body to completion from a synchronous test (the gate's calls are async).
    static func run<T>(_ body: @escaping () async -> T) -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await body()
            done.signal()
        }
        done.wait()
        return box.value!
    }

    final class ResultBox<T>: @unchecked Sendable { var value: T? }
}

/// The behaviour a scripted decider was recorded with.
enum Behaviour: Sendable {
    case answers([Answer])
    case raises(String)
    case timeout
}

/// A decider that answers from a script and notes the text of each question.
final class ScriptDecider: Decider, @unchecked Sendable {
    let name: String
    let textOnly: Bool
    let behaviour: Behaviour
    private let lock = NSLock()
    private var asked: [String] = []

    init(_ name: String = "script", _ behaviour: Behaviour, textOnly: Bool = false) {
        self.name = name
        self.behaviour = behaviour
        self.textOnly = textOnly
    }

    static func score(_ s: Double, name: String = "fake") -> ScriptDecider {
        ScriptDecider(name, .answers([Answer(name: "risk", kind: "score", score: s)]))
    }

    var calls: Int { lock.withLock { asked.count } }
    var texts: [String] { lock.withLock { asked } }

    func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer] {
        lock.withLock { asked.append(text) }
        switch behaviour {
        case .answers(let a): return a
        case .raises(let name) where name == "MalformedDecision": throw DecideError.malformed("bad reply")
        case .raises(let name): throw DecideError.other(typeName: name, message: "down")
        case .timeout:
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
            return []
        }
    }
}

/// The offline check, noting the text it read.
final class LocalSpy: Decider, @unchecked Sendable {
    let name = "local"
    private let lock = NSLock()
    private var read: [String] = []
    var texts: [String] { lock.withLock { read } }

    func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer] {
        lock.withLock { read.append(text) }
        return LocalDecider().answer(questions, text: text)
    }
}
