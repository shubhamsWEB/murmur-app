// Port of src/starling/decide/fake.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Scripted decider for tests: answers come from a dict, calls are recorded.

import Foundation

/// One recorded call: `{"questions": [names], "text": text, "images": len(images)}`.
public struct FakeDecideCall: Equatable, Sendable {
    public var questions: [String]
    public var text: String
    public var images: Int
}

public final class FakeDecider: Decider, @unchecked Sendable {
    public let name = "fake"
    /// name -> probability (predicate) | choice str (choice) | score float (score)
    public var answers: STPyDict
    public var delayS: Double
    private let lock = NSLock()
    private var recorded: [FakeDecideCall] = []

    public init(_ answers: STPyDict = STPyDict(), delayS: Double = 0.0) {
        self.answers = answers
        self.delayS = delayS
    }

    /// `decider.calls`, as recorded so far.
    public var calls: [FakeDecideCall] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private func record(_ call: FakeDecideCall) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(call)
    }

    /// Python's `float(v)` of a scripted answer: a number, a bool, or text `float()` reads.
    static func pyFloat(_ v: STPyJSON) throws -> Double {
        switch v {
        case .bool(let b): return b ? 1 : 0
        case .int(let i): return Double(i)
        case .float(let f): return f
        case .string(let s):
            guard let f = STPy.float(s) else {
                throw DecideError.valueError("could not convert string to float: \(STPy.repr(s))")
            }
            return f
        default:
            let t = STProvidersPyjson.from(v).typeName
            throw DecideError.other(typeName: "TypeError",
                                    message: "float() argument must be a string or a real number, not '\(t)'")
        }
    }

    public func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws
        -> [Answer]
    {
        record(FakeDecideCall(questions: questions.map(\.name), text: text, images: images.count))
        if delayS != 0 {
            // asyncio.sleep: a negative or NaN delay returns at once.
            let s = delayS.isFinite && delayS > 0 ? delayS : 0
            try await Task.sleep(nanoseconds: UInt64(s * 1e9))
        }
        var out: [Answer] = []
        for q in questions {
            // `v is None`: a missing key or a JSON null. (A plain `nil` here would read as STPyJSON's null literal.)
            var v: STPyJSON? = answers[q.name]
            if case .null? = v { v = Optional.none }
            var a = Answer(q.name, q.kind, backend: name)
            if q.kind == "predicate" {
                a.probability = try v.map(Self.pyFloat) ?? 0.5
            } else if q.kind == "choice" {
                // A scripted choice is used as it is; one that is not text reads as its str().
                if let v { a.choice = v.string ?? STProvidersPyjson.from(v).pyStr } else { a.choice = q.options?.first }
            } else {
                a.score = try v.map(Self.pyFloat) ?? 0.0
            }
            out.append(a)
        }
        return out
    }
}

/// decide/fake.py's `create`.
public enum STDecideFake {
    /// `create(spec_rest, config)`: offline benchmarks can set STARLING_FAKE_ANSWERS (JSON, question name -> answer)
    /// and STARLING_FAKE_DECIDE_MS (simulated latency).
    public static func create(_ specRest: String, _ config: Config) throws -> FakeDecider {
        try create(environment: config.environment())
    }

    public static func create(environment: [String: String]) throws -> FakeDecider {
        let raw = environment["STARLING_FAKE_ANSWERS"].flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
        let answers: STPyJSON
        do {
            answers = STProvidersPyjson.toPyJSON(try STProvidersPyjson.loads(raw))
        } catch {
            throw STDecideStructured.pyError(error)
        }
        var ms = 0.0
        if let s = environment["STARLING_FAKE_DECIDE_MS"], !s.isEmpty { ms = try FakeDecider.pyFloat(.string(s)) }
        return FakeDecider(answers.object ?? STPyDict(), delayS: ms / 1000)
    }
}
