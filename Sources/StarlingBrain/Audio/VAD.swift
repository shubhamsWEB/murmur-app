// Port of starling/audio/vad.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// Energy VAD with adaptive noise floor and hangover.
//
// The utterance ends after `hangoverMs` of silence. A steady sound below the speech level (a fan or a hum close to the
// mic) is not silence to an energy gate, so on its own it would keep the utterance open until it stops or
// `maxUtteranceS`. Noise escape: once the sound after the speech has stayed at least `noiseEscapeDb` under its loudest
// part and within `noiseSteadyDb` of one level for `noiseEscapeMs`, the utterance ends anyway. Speech rises and falls
// by more than that from syllable to syllable, so it is never taken for that noise.
//
// PCM is 16-bit little-endian mono as `[UInt8]` (Python's bytes; its `array("h")` reads the host's order, and every
// host Murmur runs on is little-endian).

import Foundation

public enum STAudioVAD {
    /// Python's `max(a, b)`: `b` only when `b > a`.
    static func pyMax(_ a: Double, _ b: Double) -> Double { b > a ? b : a }
    /// Python's `min(a, b)`: `b` only when `b < a`.
    static func pyMin(_ a: Double, _ b: Double) -> Double { b < a ? b : a }

    static func bitLen(_ x: UInt64) -> Int { 64 - x.leadingZeroBitCount }

    /// Python's `a / b` for ints (`b > 0`): the quotient correctly rounded, also past 2**53 where converting each side
    /// to Double first would round twice.
    public static func intTrueDiv(_ a: UInt64, _ b: UInt64) -> Double {
        let limit: UInt64 = 1 << 53
        if a < limit && b < limit { return Double(a) / Double(b) }
        if a == 0 { return 0 }
        // Scale so the integer quotient has 55 to 57 bits, then round to 53 (half to even, remainder as sticky bit).
        let k = 56 + bitLen(b) - bitLen(a)
        var q: UInt64, r: UInt64
        if k >= 0 {
            let hi: UInt64 = k == 0 ? 0 : (k < 64 ? a >> UInt64(64 - k) : a << UInt64(k - 64))
            let lo: UInt64 = k < 64 ? a << UInt64(k) : 0
            (q, r) = b.dividingFullWidth((high: hi, low: lo))
        } else {
            let den = b << UInt64(-k)
            (q, r) = (a / den, a % den)
        }
        let d = bitLen(q) - 53
        var m = q, e = -k
        if d > 0 {
            m = q >> UInt64(d)
            let rest = q & ((1 << UInt64(d)) - 1), half: UInt64 = 1 << UInt64(d - 1)
            if rest > half || (rest == half && (r != 0 || m & 1 == 1)) { m += 1 }
            e = d - k
        }
        return Double(sign: .plus, exponent: e, significand: Double(m))
    }

    /// `rms_dbfs(pcm)`: the level of 16-bit PCM in dBFS; -120.0 for no samples or digital silence. A trailing odd byte
    /// is ignored.
    public static func rmsDbfs(_ pcm: ArraySlice<UInt8>) -> Double {
        let n = pcm.count / 2
        if n == 0 { return -120.0 }
        var sum: UInt64 = 0
        pcm.withUnsafeBufferPointer { p in
            var i = 0
            while i < n * 2 {
                let x = Int64(Int16(bitPattern: UInt16(p[i]) | UInt16(p[i + 1]) << 8))
                sum &+= UInt64(x * x)
                i += 2
            }
        }
        let acc = intTrueDiv(sum, UInt64(n))
        if acc <= 0 { return -120.0 }
        return 20 * log10(acc.squareRoot() / 32768.0)
    }

    public static func rmsDbfs(_ pcm: [UInt8]) -> Double { rmsDbfs(pcm[...]) }
}

/// `VADEvent`: `kind` is "start", "speech" (the whole utterance so far) or "end" (the final utterance); `t` is seconds
/// since the stream started.
public struct VADEvent: Equatable, Sendable {
    public var kind: String
    public var pcm: [UInt8]
    public var t: Double

    public init(_ kind: String, pcm: [UInt8] = [], t: Double = 0.0) {
        self.kind = kind
        self.pcm = pcm
        self.t = t
    }
}

/// `EnergyVAD`. Every field is public as in the Python dataclass (its `_x` state fields are `x` here).
public final class EnergyVAD: @unchecked Sendable {
    public var rate: Int
    /// Above the noise floor.
    public var marginDb: Double
    /// Absolute floor for speech.
    public var minDb: Double
    /// Speech needed to open.
    public var startMs: Int
    /// Silence needed to close.
    public var hangoverMs: Int
    /// Steady noise this long after speech closes too (0: off).
    public var noiseEscapeMs: Int
    /// At least this far below the loudest speech ...
    public var noiseEscapeDb: Double
    /// ... and within this range of levels the whole time.
    public var noiseSteadyDb: Double
    public var maxUtteranceS: Double
    public var noiseDb: Double
    public var voicedSamples = 0
    public var silentSamples = 0
    /// How long the sound has been steady and quiet.
    public var steadySamples = 0
    /// The range of levels in that run.
    public var steadyLo = 0.0
    public var steadyHi = 0.0
    /// Loudest chunk of this utterance.
    public var peakDb = -120.0
    public var active = false
    public var buf: [UInt8] = []
    public var pre: [[UInt8]] = []
    public var totalSamples = 0

    public init(rate: Int = 16000, marginDb: Double = 12.0, minDb: Double = -45.0, startMs: Int = 90,
                hangoverMs: Int = 500, noiseEscapeMs: Int = 750, noiseEscapeDb: Double = 10.0,
                noiseSteadyDb: Double = 6.0, maxUtteranceS: Double = 20.0, noiseDb: Double = -60.0)
    {
        self.rate = rate
        self.marginDb = marginDb
        self.minDb = minDb
        self.startMs = startMs
        self.hangoverMs = hangoverMs
        self.noiseEscapeMs = noiseEscapeMs
        self.noiseEscapeDb = noiseEscapeDb
        self.noiseSteadyDb = noiseSteadyDb
        self.maxUtteranceS = maxUtteranceS
        self.noiseDb = noiseDb
    }

    /// `_t`: seconds since the stream started.
    public var t: Double { Double(totalSamples) / Double(rate) }

    /// `feed(pcm, emit_speech=True)`: every sample is processed. Callers can skip the growing speech snapshot between
    /// partials.
    public func feed(_ pcm: [UInt8], emitSpeech: Bool = true) -> [VADEvent] {
        // Count PCM16 samples so fractional milliseconds survive across chunks.
        if pcm.isEmpty { return [] }
        let samples = pcm.count / 2
        totalSamples += samples
        let db = STAudioVAD.rmsDbfs(pcm)
        let voiced = db > STAudioVAD.pyMax(minDb, noiseDb + marginDb)
        if !voiced && !active {
            noiseDb = 0.95 * noiseDb + 0.05 * db
        }
        var out: [VADEvent] = []
        if !active {
            pre.append(pcm)
            if pre.count > 10 { pre.removeFirst(pre.count - 10) }
            voicedSamples = voiced ? voicedSamples + samples : 0
            peakDb = voiced ? STAudioVAD.pyMax(peakDb, db) : -120.0
            if voicedSamples * 1000 >= startMs * rate {
                active = true
                silentSamples = 0
                steadySamples = 0
                buf = pre.flatMap { $0 }
                out.append(VADEvent("start", t: t))
            }
            return out
        }
        buf.append(contentsOf: pcm)
        if voiced { peakDb = STAudioVAD.pyMax(peakDb, db) }
        silentSamples = voiced ? 0 : silentSamples + samples
        steady(db, voiced, samples)
        if emitSpeech { out.append(VADEvent("speech", pcm: buf, t: t)) }
        let escaped = noiseEscapeMs > 0 && steadySamples * 1000 >= noiseEscapeMs * rate
        if escaped {
            // That steady sound is the room now: the next request has to rise above it, and the noise alone opens
            // nothing.
            noiseDb = STAudioVAD.pyMax(noiseDb, steadyHi)
        }
        if silentSamples * 1000 >= hangoverMs * rate || escaped
            || Double(buf.count) / 2 / Double(rate) >= maxUtteranceS
        {
            out.append(VADEvent("end", pcm: buf, t: t))
            active = false
            voicedSamples = 0
            peakDb = -120.0
            buf = []
            pre = []
        }
        return out
    }

    /// `utterance()`: the open utterance so far (pre-roll included), or empty between utterances.
    public func utterance() -> [UInt8] { active ? buf : [] }

    /// `_steady`: track the run of quiet, steady sound (see the file comment). Silence neither extends nor breaks it:
    /// the hangover handles silence.
    func steady(_ db: Double, _ voiced: Bool, _ samples: Int) {
        if !voiced { return }
        if db > peakDb - noiseEscapeDb {
            steadySamples = 0 // speech-loud: not noise
            return
        }
        let lo = STAudioVAD.pyMin(steadyLo, db), hi = STAudioVAD.pyMax(steadyHi, db)
        if steadySamples != 0 && hi - lo <= noiseSteadyDb {
            steadyLo = lo
            steadyHi = hi
            steadySamples += samples
        } else { // the first quiet chunk, or the level moved: a new run starts here
            steadyLo = db
            steadyHi = db
            steadySamples = samples
        }
    }

    /// `flush()`: end an open utterance (the stream ended).
    public func flush() -> [VADEvent] {
        if active && !buf.isEmpty {
            active = false
            let pcm = buf
            buf = []
            return [VADEvent("end", pcm: pcm, t: t)]
        }
        return []
    }
}
