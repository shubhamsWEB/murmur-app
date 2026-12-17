// Port of starling/providers/fake.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Scripted provider for tests and offline demos: streams canned text in small chunks with optional delays, like a
// real model. `unreliable()` draws from Python's `random.Random(seed)` (the Mersenne Twister, seeded and read as
// CPython does), so a seed cuts and shuffles a reply here exactly as in the Python.

import Foundation

public enum STProvidersFake {
    public static let defaultScript = "open \"Safari\"\nwait 500\ndone \"opened Safari (scripted)\"\n"

    /// Keep the original demo target when it fits, otherwise use the screenshot center.
    public static func _demoScript(_ frame: Frame? = nil) -> String {
        var x = 640, y = 360
        if let f = frame, x >= f.width || y >= f.height {
            x = Int((Double(f.width) / 2).rounded(.down))
            y = Int((Double(f.height) / 2).rounded(.down))
        }
        return "say \"This is a dry run. I plan every click and key, and post nothing.\"\n"
            + "move \(x) \(y)\n"
            + "click \(x) \(y)\n"
            + "type \"hello from Starling\"\n"
            + "done \"dry run finished, nothing was sent to your apps\"\n"
    }

    public static let demoScript = _demoScript()
    public static let scripts: [String: String] = ["demo": demoScript]

    /// `text` cut into `Delta` chunks the way a bad transport hands them over: about one chunk in four delivered twice,
    /// neighbours swapped, a late copy of an early chunk, and with `restartAfter` the reply started over from the top
    /// (attempt 1) after that many chunks. Seeded, so a test sees the same order every run.
    public static func unreliable(_ text: String, chunk: Int, seed: Int, restartAfter: Int? = nil) -> [Delta] {
        var rng = PyRandom(seed: seed)
        let u = Array(text.unicodeScalars)
        let step = max(chunk, 1)
        var parts: [Delta] = []
        var i = 0
        while i < u.count {
            parts.append(Delta(String(String.UnicodeScalarView(u[i..<min(i + step, u.count)])), i))
            i += step
        }
        var out: [Delta] = []
        for p in parts {
            out.append(p)
            if rng.random() < 0.25 { out.append(p) }
        }
        var j = 0
        while j + 1 < out.count {
            if rng.random() < 0.5 { out.swapAt(j, j + 1) }
            j += 3
        }
        if parts.count > 2 {
            let early = parts[rng.randrange(parts.count / 2)]
            out.insert(early, at: out.count - 1)
        }
        if let n = restartAfter {
            let again = parts.map { Delta($0.text, $0.offset, 1) }
            let end = n < 0 ? max(out.count + n, 0) : min(n, out.count)
            out = Array(out[..<end]) + again
        }
        return out
    }

    /// `float(text)` as Python reads it; the ValueError's message when it cannot.
    static func pyFloat(_ text: String) throws -> Double {
        guard let v = STPy.float(text) else {
            throw STPyValueError("could not convert string to float: \(STPy.repr(text))")
        }
        return v
    }

    /// `fake:demo` plays the first-run dry run. Offline benchmarks can script replies without code:
    /// STARLING_FAKE_SCRIPT_FILE names a text file with one reply per turn, separated by a line `---` (the last reply
    /// repeats; read when the provider is created), STARLING_FAKE_TTFT_MS simulates the model's time to first token and
    /// STARLING_FAKE_CHUNK_MS the gap between streamed chunks. STARLING_FAKE_UNRELIABLE=<seed> delivers each reply with
    /// repeated, reordered and late chunks (`unreliable()`). Throws `STPyValueError` (Python's ValueError).
    public static func create(_ model: String, _ config: Config? = nil,
                              environment: [String: String]? = nil) throws -> FakeProvider
    {
        let env = environment ?? config?.environment() ?? ProcessInfo.processInfo.environment
        var raw = ""
        if let path = env["STARLING_FAKE_SCRIPT_FILE"], !path.isEmpty {
            let data: Data
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: path))
            } catch {
                let reason = (error as NSError).userInfo[NSUnderlyingErrorKey].map { ($0 as? NSError)?.code } ?? nil
                throw STPyValueError("STARLING_FAKE_SCRIPT_FILE: cannot read \(path) (\(strerror(reason, error)))")
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw STPyValueError("STARLING_FAKE_SCRIPT_FILE: \(path) is not UTF-8 text")
            }
            // Path.read_text reads with universal newlines.
            raw = STPy.replace(STPy.replace(text, "\r\n", "\n"), "\r", "\n")
        }
        let script: [String]? = STPy.strip(raw).isEmpty
            ? nil : STPy.split(raw, "\n---\n").map { STPy.strip($0, "\n") + "\n" }
        func ms(_ name: String) throws -> Double {
            guard let v = env[name], !v.isEmpty else { return 0 }
            return try pyFloat(v) / 1000
        }
        let delay = try ms("STARLING_FAKE_CHUNK_MS")
        let ttft = try ms("STARLING_FAKE_TTFT_MS")
        var seed: Int?
        if let s = env["STARLING_FAKE_UNRELIABLE"], !s.isEmpty {
            let t = STPy.strip(s)
            if !t.isEmpty, t.unicodeScalars.allSatisfy({ STPy.digitValue($0) != nil }) { seed = STPy.int(s) }
        }
        let p = FakeProvider(model, script: scripts[model].map { [$0] } ?? script)
        p.delayS = delay
        p.firstTokenS = ttft
        p.unreliableSeed = seed
        return p
    }

    /// The strerror text of a file error ("No such file or directory").
    static func strerror(_ code: Int?, _ error: Error) -> String {
        if let code, let c = Foundation.strerror(Int32(code)) { return String(cString: c) }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError { return "No such file or directory" }
        return ns.localizedDescription
    }
}

/// `random.Random(seed)`: CPython's Mersenne Twister, its integer seeding (`init_by_array` over the seed's 32-bit
/// words), `random()` and `randrange(n)`.
public struct PyRandom: Sendable {
    var mt = [UInt32](repeating: 0, count: 624)
    var index = 624

    public init(seed: Int) {
        var n = seed.magnitude
        var key: [UInt32] = []
        while n > 0 {
            key.append(UInt32(truncatingIfNeeded: n))
            n >>= 32
        }
        if key.isEmpty { key = [0] }
        initByArray(key)
    }

    mutating func initGenrand(_ s: UInt32) {
        mt[0] = s
        for i in 1..<624 {
            let prev = mt[i - 1]
            mt[i] = 1_812_433_253 &* (prev ^ (prev >> 30)) &+ UInt32(i)
        }
        index = 624
    }

    mutating func initByArray(_ key: [UInt32]) {
        initGenrand(19_650_218)
        var i = 1, j = 0
        var k = max(624, key.count)
        while k > 0 {
            let prev = mt[i - 1]
            mt[i] = (mt[i] ^ ((prev ^ (prev >> 30)) &* 1_664_525)) &+ key[j] &+ UInt32(j)
            i += 1
            j += 1
            if i >= 624 { mt[0] = mt[623]; i = 1 }
            if j >= key.count { j = 0 }
            k -= 1
        }
        k = 623
        while k > 0 {
            let prev = mt[i - 1]
            mt[i] = (mt[i] ^ ((prev ^ (prev >> 30)) &* 1_566_083_941)) &- UInt32(i)
            i += 1
            if i >= 624 { mt[0] = mt[623]; i = 1 }
            k -= 1
        }
        mt[0] = 0x8000_0000
    }

    mutating func genrand() -> UInt32 {
        if index >= 624 {
            for kk in 0..<624 {
                let y = (mt[kk] & 0x8000_0000) | (mt[(kk + 1) % 624] & 0x7FFF_FFFF)
                mt[kk] = mt[(kk + 397) % 624] ^ (y >> 1) ^ (y & 1 == 1 ? 0x9908_B0DF : 0)
            }
            index = 0
        }
        var y = mt[index]
        index += 1
        y ^= y >> 11
        y ^= (y << 7) & 0x9D2C_5680
        y ^= (y << 15) & 0xEFC6_0000
        y ^= y >> 18
        return y
    }

    /// `random()`: a float in [0, 1) from 53 random bits.
    public mutating func random() -> Double {
        let a = Double(genrand() >> 5), b = Double(genrand() >> 6)
        return (a * 67_108_864.0 + b) * (1.0 / 9_007_199_254_740_992.0)
    }

    /// `randrange(n)` for 0 < n < 2**32.
    public mutating func randrange(_ n: Int) -> Int {
        let k = UInt32(n).bitWidth - UInt32(n).leadingZeroBitCount
        func bits() -> Int { k == 0 ? 0 : Int(genrand() >> UInt32(32 - k)) }
        var r = bits()
        while r >= n { r = bits() }
        return r
    }
}

/// One `stream()` call as the fake saw it (`calls`).
public struct FakeCall: Equatable, Sendable {
    public var messages: [Message]
    public var images: Int
}

public final class FakeProvider: Provider, @unchecked Sendable {
    public let model: String
    public let name: String
    /// One reply per turn; the last one repeats.
    public var scripts: [String]
    public var chunk: Int
    public var delayS: Double
    /// Simulated prefill: request -> headers and first token.
    public var firstTokenS: Double
    /// Deliver the reply through `unreliable()`; with `restartAfter`, started over too.
    public var unreliableSeed: Int?
    public var restartAfter: Int?
    private let lock = NSLock()
    private var _calls: [FakeCall] = []
    public let timingCell = TimingCell()

    public init(_ model: String = "", script: [String]? = nil, chunk: Int = 7, delayS: Double = 0,
                firstTokenS: Double = 0, unreliableSeed: Int? = nil, restartAfter: Int? = nil)
    {
        self.model = model.isEmpty ? "scripted" : model
        self.name = "fake:\(self.model)"
        if let script, !script.isEmpty { self.scripts = script } else { self.scripts = [STProvidersFake.defaultScript] }
        self.chunk = chunk
        self.delayS = delayS
        self.firstTokenS = firstTokenS
        self.unreliableSeed = unreliableSeed
        self.restartAfter = restartAfter
    }

    /// One script for every turn (`script="..."`).
    public convenience init(_ model: String, script: String, chunk: Int = 7) {
        self.init(model, script: [script], chunk: chunk)
    }

    public var supportsImages: Bool { true }
    public var supportsAudioIn: Bool { false }
    public var timing: StreamTiming? { timingCell.timing }

    public var calls: [FakeCall] { lock.lock(); defer { lock.unlock() }; return _calls }

    /// `self.calls.append(call)`; the number of calls so far.
    private func record(_ call: FakeCall) -> Int {
        lock.lock()
        defer { lock.unlock() }
        _calls.append(call)
        return _calls.count
    }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            self.timingCell.reset()
            let nCalls = self.record(FakeCall(messages: messages, images: images.count))
            var text = self.scripts[min(nCalls - 1, self.scripts.count - 1)]
            if self.model == "demo" && text == STProvidersFake.demoScript && !images.isEmpty {
                // The size comes from the last image sent: the screenshot on the first turn, a zoom crop after an
                // inspect (so the fallback point is the crop's centre, not the screen's).
                text = STProvidersFake._demoScript(images.last)
            }
            if self.firstTokenS > 0, self.firstTokenS.isFinite { try await Task.sleep(nanoseconds: UInt64(self.firstTokenS * 1e9)) }
            self.timingCell.markHeaders()
            guard self.chunk != 0 else { throw PyException("ValueError", "range() arg 3 must not be zero") }
            var pieces: [StreamChunk]
            if let seed = self.unreliableSeed {
                pieces = STProvidersFake.unreliable(text, chunk: self.chunk, seed: seed + nCalls - 1,
                                                    restartAfter: self.restartAfter).map { .delta($0) }
            } else {
                let u = Array(text.unicodeScalars)
                pieces = []
                var i = 0
                while i < u.count {
                    pieces.append(.text(String(String.UnicodeScalarView(u[i..<min(i + self.chunk, u.count)]))))
                    i += self.chunk
                }
            }
            for piece in pieces {
                if self.delayS > 0, self.delayS.isFinite { try await Task.sleep(nanoseconds: UInt64(self.delayS * 1e9)) }
                self.timingCell.markToken()
                yield(piece)
            }
            self.timingCell.markDone()
        }
    }
}
