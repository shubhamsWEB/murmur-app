// Port of starling/live/base.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): shared types for always-on live sessions.
//
// A live backend is one persistent realtime session with a multimodal model: mic audio and screen frames go in
// continuously, and events come out (user and agent transcripts, agent audio, function calls, barge-in, usage). The
// `LiveAgent` (LiveAgent.swift) turns function calls into Starling line commands.
//
// The Python's `typing.Protocol` is the `LiveBackend` protocol; exceptions are `PyException` (class name and `str()`),
// JSON is `PyValue` (Python's values, dicts in order).

import Foundation
import StarlingCore

/// Module-level names of starling/live/base.py.
public enum STLiveBase {
    /// `$` per 1M tokens, from research/08-pricing.md (paid tier, 2026-12-14), in `priceKeys` order.
    public static let prices: [(String, [Double])] = [
        ("gemini-4-live", [0.75, 3.00, 1.00, 4.50, 12.00]),
        ("gpt-realtime-2.1", [4.00, 32.00, 5.00, 24.00, 64.00]),
        ("gpt-realtime-2.1-mini", [0.60, 10.00, 0.80, 2.40, 20.00]),
        ("qwen3.8-omni-flash-realtime", [0.23, 0.93, 0.23, 0.70, 1.87]),
        // planner and helper models
        ("gemini-3.5-flash-lite", [0.30, 0.30, 0.30, 2.50, 2.50]),
        ("gemini-3.1-flash-lite", [0.25, 0.50, 0.25, 1.50, 1.50]),
        ("gpt-6-luna", [0.10, 0.10, 0.10, 0.50, 0.50]),
    ]
    public static let priceKeys = ["in_text", "in_audio", "in_image", "out_text", "out_audio"]
    /// OpenAI Decisions API, output free.
    public static let decisionsPerMInput = 0.10
    public static let sttPerMin: [(String, Double)] = [("gpt-4o-mini-transcribe", 0.003), ("gpt-4o-transcribe", 0.006)]

    /// `PRICES.get(model)`
    public static func price(_ model: String) -> [Double]? { prices.first { $0.0 == model }?.1 }

    /// Linear resample of mono PCM16LE. Cheap and good enough for speech. Throws the Python's exception (IndexError for
    /// a single odd byte, ZeroDivisionError for a zero rate).
    public static func resamplePcm16(_ pcm: [UInt8], _ src: Int, _ dst: Int) throws -> [UInt8] {
        if src == dst || pcm.isEmpty { return pcm }
        if src == 0 || dst == 0 { throw PyException("ZeroDivisionError", "division by zero") }
        let n = pcm.count / 2
        var a = [Int16](repeating: 0, count: n)
        for i in 0..<n { a[i] = Int16(bitPattern: UInt16(pcm[2 * i]) | UInt16(pcm[2 * i + 1]) << 8) }
        let m = max(1, Int((Double(n * dst) / Double(src)).rounded(.towardZero)))
        let ratio = Double(src) / Double(dst)
        var out = [UInt8]()
        out.reserveCapacity(2 * m)
        for i in 0..<m {
            let x = Double(i) * ratio
            let j = Int(x.rounded(.towardZero))
            let f = x - Double(j)
            let s0: Int16
            if j < n {
                s0 = a[j]
            } else {
                guard let last = a.last else { throw PyException("IndexError", "array index out of range") }
                s0 = last
            }
            let s1 = j + 1 < n ? a[j + 1] : s0
            let v = Int16((Double(s0) + (Double(s1) - Double(s0)) * f).rounded(.towardZero))
            let u = UInt16(bitPattern: v)
            out.append(UInt8(u & 0xff))
            out.append(UInt8(u >> 8))
        }
        return out
    }
}

/// Token counts by modality, summed over a session.
public struct Usage: Equatable, Sendable {
    public var inText = 0
    public var inAudio = 0
    public var inImage = 0
    public var outText = 0
    public var outAudio = 0

    public init(_ inText: Int = 0, _ inAudio: Int = 0, _ inImage: Int = 0, _ outText: Int = 0, _ outAudio: Int = 0) {
        self.inText = inText
        self.inAudio = inAudio
        self.inImage = inImage
        self.outText = outText
        self.outAudio = outAudio
    }

    /// The fields in declaration order.
    public var fields: [Int] { [inText, inAudio, inImage, outText, outAudio] }

    public mutating func add(_ other: Usage) {
        inText += other.inText
        inAudio += other.inAudio
        inImage += other.inImage
        outText += other.outText
        outAudio += other.outAudio
    }

    /// Dollars for `model` (0.0 for a model PRICES does not list).
    public func cost(_ model: String) -> Double {
        guard let p = STLiveBase.price(model) else { return 0.0 }
        let terms = zip(fields, p).map { Double($0) * $1 }
        return (STDecideLocal.pySum(terms) ?? 0) / 1e6
    }

    public func total() -> Int { fields.reduce(0, +) }

    /// `usage.__dict__`
    public var asDict: PyValue {
        .dict(PyValueDict(zip(STLiveBase.priceKeys, fields).map { ($0, PyValue.int($1)) }))
    }
}

/// One thing that happened in the live session.
///
/// kind: transcript_in | transcript_out | audio_out | tool_call | tool_cancel | interrupted | activity | turn_complete |
/// usage | error | closed
public struct LiveEvent: Equatable, Sendable {
    public var kind: String
    public var text: String
    public var `final`: Bool
    public var callId: String
    public var name: String
    /// A dict for every event the backends make, except a tool call whose arguments decoded to another JSON value.
    public var args: PyValue
    public var audio: [UInt8]
    public var active: Bool
    public var usage: Usage?

    public init(_ kind: String, text: String = "", final: Bool = false, callId: String = "", name: String = "",
                args: PyValue = .dict(PyValueDict()), audio: [UInt8] = [], active: Bool = false, usage: Usage? = nil)
    {
        self.kind = kind
        self.text = text
        self.final = final
        self.callId = callId
        self.name = name
        self.args = args
        self.audio = audio
        self.active = active
        self.usage = usage
    }
}

/// The live backend protocol.
public protocol LiveBackend: AnyObject, Sendable {
    /// "gemini-live:gemini-4-live"
    var name: String { get }
    var model: String { get }
    /// frames per second the provider accepts
    var maxFps: Double { get }
    /// PCM16 sample rate the provider wants (we resample if needed)
    var audioRate: Int { get }
    /// each image is a separate, costly item: send changed regions
    var prefersCrops: Bool { get }
    var framesSent: Int { get }
    var reconnects: Int { get }
    /// `getattr(backend, "idle_s", 0.0)`
    var idleS: Double { get }
    func connect(_ system: String, _ tools: [ToolSpec]) async throws
    func sendAudio(_ pcm: [UInt8], _ rate: Int) async throws
    func sendFrame(_ frame: Frame, _ note: String) async throws -> Bool
    func sendText(_ text: String) async throws
    func sendToolResult(_ callId: String, _ name: String, _ result: PyValue) async throws
    /// Events until "closed", or the exception that ended the generator.
    func events() -> AsyncThrowingStream<LiveEvent, Error>
    func close() async throws
}

extension LiveBackend {
    public var idleS: Double { 0.0 }
}

// MARK: - async helpers (asyncio.timeout and task cancellation, as the Python uses them)

/// A value handed over once, from whichever side gets there first.
final class STLiveOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Never>?
    private var value: T?
    private var done = false

    func wait() async -> T {
        await withCheckedContinuation { c in
            lock.lock()
            if let v = value {
                lock.unlock()
                c.resume(returning: v)
            } else {
                cont = c
                lock.unlock()
            }
        }
    }

    func resume(_ v: T) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        if let c = cont {
            cont = nil
            lock.unlock()
            c.resume(returning: v)
        } else {
            value = v
            lock.unlock()
        }
    }
}

enum STLiveAsync {
    /// The operation's result, or nil when `timeout` seconds pass first or the calling task is cancelled (the
    /// operation is then cancelled too). Never waits for an operation that ignores cancellation.
    static func race<T: Sendable>(timeout: Double?, _ op: @escaping @Sendable () async -> T) async -> T? {
        let once = STLiveOnce<T?>()
        let work = Task { once.resume(await op()) }
        let timer: Task<Void, Never>? = timeout.map { t in
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, t) * 1e9))
                if !Task.isCancelled { once.resume(nil) }
            }
        }
        let r = await withTaskCancellationHandler {
            await once.wait()
        } onCancel: {
            once.resume(nil)
        }
        timer?.cancel()
        if r == nil { work.cancel() }
        return r
    }

    static func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))
    }
}
