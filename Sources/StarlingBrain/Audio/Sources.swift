// Port of starling/audio/sources.py (Starling @ e369e3e, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// Audio sources yielding mono PCM16 chunks: WAV files (real-time paced or fast) and the live microphone.
//
// `readWav` reads WAV files as Python's `wave` module does (its chunk reader, alignment, errors and their texts); the
// microphone is the app's: Murmur gives it through `Microphone`.

import Foundation

/// What reading or writing a WAV file raised, as Python names it: `OSError` (and subclasses such as
/// `FileNotFoundError`), `ValueError`, `wave.Error` ("Error"), `EOFError`, `RuntimeError`, `struct.error` ("error").
public struct WavError: Error, STPyError, Equatable, CustomStringConvertible, Sendable {
    public var typeName: String
    public var message: String
    public var filename: String?

    public init(_ typeName: String, _ message: String, filename: String? = nil) {
        self.typeName = typeName
        self.message = message
        self.filename = filename
    }

    public var pyTypeName: String { typeName }
    public var pyMessage: String { message }
    public var description: String { message }

    static func os(_ errno: Int32, _ filename: String) -> WavError {
        let name: String
        switch errno {
        case ENOENT: name = "FileNotFoundError"
        case EACCES, EPERM: name = "PermissionError"
        case EISDIR: name = "IsADirectoryError"
        default: name = "OSError"
        }
        return WavError(name, "[Errno \(errno)] \(String(cString: strerror(errno))): \(STPy.repr(filename))",
                        filename: filename)
    }

    /// The OSError with another file name (Python: `exc.filename = ...` changes what `str(exc)` shows).
    func withFilename(_ name: String) -> WavError {
        guard let old = filename, let r = message.range(of: STPy.repr(old), options: .backwards) else { return self }
        var e = self
        e.message = String(message[..<r.lowerBound]) + STPy.repr(name)
        e.filename = name
        return e
    }
}

/// `CHUNK_MS` and the module's functions.
public enum STAudioSources {
    public static let chunkMs = 30

    /// The file as `wave`'s reader sees it.
    struct File {
        let data: [UInt8]
        var pos = 0
        mutating func read(_ n: Int) -> ArraySlice<UInt8> {
            let start = min(pos, data.count), end = min(data.count, start + max(0, n))
            if end > start { pos = end }
            return data[start..<end]
        }
    }

    /// `wave._Chunk`.
    struct Chunk {
        var name: [UInt8]
        var size: UInt64
        var sizeRead: UInt64 = 0
        var offset = 0
    }

    static func u32(_ b: ArraySlice<UInt8>) -> UInt64 {
        let a = Array(b)
        return UInt64(a[0]) | UInt64(a[1]) << 8 | UInt64(a[2]) << 16 | UInt64(a[3]) << 24
    }

    static func u16(_ b: ArraySlice<UInt8>, _ i: Int) -> UInt64 {
        let a = Array(b)
        return UInt64(a[i]) | UInt64(a[i + 1]) << 8
    }

    static func chunkRead(_ c: inout Chunk, _ f: inout File, _ size: UInt64) -> [UInt8] {
        if c.sizeRead >= c.size { return [] }
        let n = min(size, c.size - c.sizeRead)
        let data = Array(f.read(Int(n)))
        c.sizeRead += UInt64(data.count)
        if c.sizeRead == c.size && c.size & 1 == 1 { c.sizeRead += UInt64(f.read(1).count) }
        return data
    }

    static func innerRead(_ c: inout Chunk, _ riff: inout Chunk, _ f: inout File, _ size: UInt64) -> [UInt8] {
        if c.sizeRead >= c.size { return [] }
        let n = min(size, c.size - c.sizeRead)
        let data = chunkRead(&riff, &f, n)
        c.sizeRead += UInt64(data.count)
        if c.sizeRead == c.size && c.size & 1 == 1 { c.sizeRead += UInt64(chunkRead(&riff, &f, 1).count) }
        return data
    }

    static let pcmGuid: [UInt8] = [0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38,
                                   0x9B, 0x71]

    /// `uuid.UUID(bytes_le=b)` as text.
    static func uuidLE(_ b: [UInt8]) -> String {
        let x = [b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + Array(b[8..<16])
        let h = x.map { String(format: "%02x", $0) }.joined()
        let c = Array(h)
        return [String(c[0..<8]), String(c[8..<12]), String(c[12..<16]), String(c[16..<20]), String(c[20...])]
            .joined(separator: "-")
    }

    /// `read_wav` on the file's bytes: (mono PCM16LE, rate).
    public static func readWav(bytes: [UInt8]) throws -> ([UInt8], Int) {
        let eof = WavError("EOFError", "")
        var f = File(data: bytes)
        let n = Array(f.read(4))
        let s = f.read(4)
        if n.count < 4 || s.count < 4 { throw eof }
        var riff = Chunk(name: n, size: u32(s), offset: f.pos)
        if riff.name != Array("RIFF".utf8) { throw WavError("Error", "file does not start with RIFF id") }
        if chunkRead(&riff, &f, 4) != Array("WAVE".utf8) { throw WavError("Error", "not a WAVE file") }
        var fmt: (ch: UInt64, rate: UInt64, width: UInt64)?
        var data: Chunk?
        while true {
            let name = chunkRead(&riff, &f, 4)
            if name.count < 4 { break }
            let sz = chunkRead(&riff, &f, 4)
            if sz.count < 4 { break }
            var c = Chunk(name: name, size: u32(sz[...]))
            if name == Array("fmt ".utf8) {
                let b = innerRead(&c, &riff, &f, 14)
                if b.count < 14 { throw eof }
                let tag = u16(b[...], 0), ch = u16(b[...], 2), rate = u32(b[4..<8])
                if tag != 1 && tag != 0xFFFE { throw WavError("Error", "unknown format: \(tag)") }
                let w = innerRead(&c, &riff, &f, 2)
                if w.count < 2 { throw eof }
                let bits = u16(w[...], 0)
                if tag == 0xFFFE {
                    if innerRead(&c, &riff, &f, 8).count < 8 { throw eof }
                    let sub = innerRead(&c, &riff, &f, 16)
                    if sub.count < 16 { throw eof }
                    if sub != pcmGuid { throw WavError("Error", "unknown extended format: \(uuidLE(sub))") }
                }
                let width = (bits + 7) / 8
                if width == 0 { throw WavError("Error", "bad sample width") }
                if ch == 0 { throw WavError("Error", "bad # of channels") }
                fmt = (ch, rate, width)
            } else if name == Array("data".utf8) {
                if fmt == nil { throw WavError("Error", "data chunk before fmt chunk") }
                data = c
                break
            }
            // c.skip(): riff.seek(rest, 1), refused (RuntimeError) outside the RIFF chunk.
            var rest = c.size - c.sizeRead
            if c.size & 1 == 1 { rest += 1 }
            let pos = rest + riff.sizeRead
            if pos > riff.size { throw WavError("RuntimeError", "") }
            f.pos = riff.offset + Int(pos)
            riff.sizeRead = pos
        }
        guard let fmt, var data else { throw WavError("Error", "fmt chunk and/or data chunk missing") }
        let framesize = fmt.ch * fmt.width
        let frames = data.size / framesize
        if fmt.width != 2 { throw WavError("ValueError", "only 16-bit PCM WAV is supported") }
        let pcm = frames == 0 ? [] : innerRead(&data, &riff, &f, frames * framesize)
        if UInt64(pcm.count) != frames * fmt.ch * 2 {
            throw WavError("ValueError", "truncated PCM WAV: audio ends before the declared frame count")
        }
        // getnframes() rounds down. A further read stays inside the WAV data chunk.
        if !innerRead(&data, &riff, &f, framesize).isEmpty {
            throw WavError("ValueError", "truncated PCM WAV: incomplete final frame")
        }
        let rate = Int(fmt.rate)
        if fmt.ch == 1 { return (pcm, rate) }
        let ch = Int(fmt.ch)
        var mono: [UInt8] = []
        mono.reserveCapacity(pcm.count / ch)
        var i = 0
        while i < pcm.count {
            var sum = 0
            for k in 0..<ch {
                let j = i + 2 * k
                sum += Int(Int16(bitPattern: UInt16(pcm[j]) | UInt16(pcm[j + 1]) << 8))
            }
            let v = Int16(Int((Double(sum) / Double(ch)).rounded(.down)))
            let u = UInt16(bitPattern: v)
            mono.append(UInt8(u & 0xFF))
            mono.append(UInt8(u >> 8))
            i += 2 * ch
        }
        return (mono, rate)
    }

    /// `read_wav(path)`.
    public static func readWav(_ path: String) throws -> ([UInt8], Int) {
        guard let d = FileManager.default.contents(atPath: path) else {
            var st = stat()
            let errno_ = stat(path, &st) == 0 ? (FileManager.default.isReadableFile(atPath: path) ? EISDIR : EACCES)
                : errno
            throw WavError.os(errno_, path)
        }
        return try readWav(bytes: [UInt8](d))
    }

    /// The bytes `write_wav` writes (Python's `wave` writer: a 44-byte header, then the samples).
    public static func wavBytes(_ pcm: [UInt8], _ rate: Int) throws -> [UInt8] {
        if rate <= 0 { throw WavError("ValueError", "WAV sample rate must be positive") }
        if pcm.count % 2 != 0 { throw WavError("ValueError", "PCM16 audio must contain whole samples") }
        let tooBig = WavError("error", "'L' format requires 0 <= number <= 4294967295")
        let limit = Int(UInt32.max)
        if rate > limit || rate * 2 > limit || pcm.count > limit || pcm.count + 36 > limit { throw tooBig }
        func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        return Array("RIFF".utf8) + le32(pcm.count + 36) + Array("WAVEfmt ".utf8) + le32(16) + le16(1) + le16(1)
            + le32(rate) + le32(rate * 2) + le16(2) + le16(16) + Array("data".utf8) + le32(pcm.count) + pcm
    }

    /// `write_wav(path, pcm, rate)`.
    public static func writeWav(_ path: String, _ pcm: [UInt8], _ rate: Int) throws {
        let b = try wavBytes(pcm, rate)
        if !FileManager.default.createFile(atPath: path, contents: Data(b)) { throw WavError.os(errno, path) }
    }

    /// Python's `int(a * b / c)` (correctly rounded, then truncated toward zero) for non-negative a, b and positive c.
    static func ratio(_ a: Int, _ b: Int, _ c: Int) -> Double {
        let (hi, lo) = a.multipliedFullWidth(by: b)
        if hi == 0 && lo < UInt(1 << 53) { return Double(lo) / Double(c) }
        if hi == 0 { return STAudioVAD.intTrueDiv(UInt64(lo), UInt64(c)) }
        return Double(a) * Double(b) / Double(c) // beyond 2**64: far past any recording
    }

    /// `resample(pcm, src, dst)`: linear resampling of mono PCM16, good enough for speech (positive rates).
    public static func resample(_ pcm: [UInt8], _ src: Int, _ dst: Int) -> [UInt8] {
        if src == dst { return pcm }
        precondition(src > 0 && dst > 0, "resample needs positive rates")
        var s: [Int] = []
        s.reserveCapacity(pcm.count / 2)
        var k = 0
        while k + 1 < pcm.count {
            s.append(Int(Int16(bitPattern: UInt16(pcm[k]) | UInt16(pcm[k + 1]) << 8)))
            k += 2
        }
        let n = max(0, Int(ratio(s.count, dst, src).rounded(.towardZero)))
        func bytes(_ v: [Int]) -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(v.count * 2)
            for x in v {
                let u = UInt16(bitPattern: Int16(x))
                out.append(UInt8(u & 0xFF))
                out.append(UInt8(u >> 8))
            }
            return out
        }
        if src > dst && src % dst == 0 {
            // Every output lands on an input sample. Keep the same floor length.
            let step = src / dst
            return bytes(Array(stride(from: 0, to: min(n * step, s.count), by: step).map { s[$0] }))
        }
        var out = [Int](repeating: 0, count: n)
        if 2 * src == 3 * dst {
            // 24 kHz to 16 kHz: each triple yields its first sample and the midpoint of the other two. A trailing pair
            // contributes only its first sample.
            if !s.isEmpty {
                for (j, i) in stride(from: 0, to: s.count - 1, by: 3).enumerated() { out[2 * j] = s[i] }
            }
            var i = 1, a = 1
            while i < n && a + 1 < s.count {
                out[i] = Int((Double(s[a] + s[a + 1]) / 2).rounded(.towardZero)) // toward zero, negative halves too
                i += 2
                a += 3
            }
            return bytes(out)
        }
        for i in 0..<n {
            let pos = ratio(i, src, dst)
            let j = Int(pos.rounded(.towardZero))
            let frac = pos - Double(j)
            let a = j < s.count ? s[j] : 0
            let b = j + 1 < s.count ? s[j + 1] : a
            out[i] = Int((Double(a) + Double(b - a) * frac).rounded(.towardZero))
        }
        return bytes(out)
    }

    /// The path `wavChunks` opens: `~/` (or `~` and the OS separator) is the home folder; `./~/` stays literal.
    public static func voiceFilePath(_ path: String, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> String
    {
        STPy.startsWith(path, "~/") ? STConfig.expandUser(path, environment: environment) : path
    }

    /// `wav_chunks(path, realtime, chunk_ms)`: the file's PCM in `chunkMs` pieces, paced in real time or not. An error
    /// keeps the user's spelling of the path.
    public static func wavChunks(_ path: String, realtime: Bool = true, chunkMs: Int = chunkMs,
                                 environment: [String: String] = ProcessInfo.processInfo.environment)
        -> AsyncThrowingStream<([UInt8], Int), Error>
    {
        let source = voiceFilePath(path, environment: environment)
        return AsyncThrowingStream { c in
            let task = Task {
                do {
                    let (pcm, rate): ([UInt8], Int)
                    do {
                        (pcm, rate) = try readWav(source)
                    } catch let e as WavError where e.filename == source {
                        throw e.withFilename(path)
                    }
                    let step = rate * chunkMs / 1000 * 2
                    if step <= 0 { throw WavError("ValueError", "range() arg 3 must not be zero") }
                    var i = 0
                    while i < pcm.count {
                        if realtime { try await Task.sleep(nanoseconds: UInt64(chunkMs) * 1_000_000) }
                        c.yield((Array(pcm[i..<min(pcm.count, i + step)]), rate))
                        i += step
                    }
                    c.finish()
                } catch {
                    c.finish(throwing: error)
                }
            }
            c.onTermination = { _ in task.cancel() }
        }
    }

    /// `mic_chunks(rate, chunk_ms)`: the microphone's blocks, as they arrive. Throws (Python's RuntimeError) when it
    /// cannot start.
    public static func micChunks(_ mic: any Microphone, rate: Int = 16000, chunkMs: Int = chunkMs) throws
        -> AsyncStream<([UInt8], Int)>
    {
        let (stream, cont) = AsyncStream<([UInt8], Int)>.makeStream()
        let handle = try mic.start(rate: rate, blocksize: rate * chunkMs / 1000) { block in cont.yield((block, rate)) }
        cont.onTermination = { _ in handle.stop() }
        return stream
    }
}

/// The live microphone, given by the app: `start` delivers PCM16 mono blocks of `blocksize` samples at `rate` to
/// `sink` (from any thread) until `stop()`. Python opens a sounddevice input stream here.
public protocol Microphone: AnyObject, Sendable {
    func start(rate: Int, blocksize: Int, sink: @escaping @Sendable ([UInt8]) -> Void) throws -> any MicrophoneStream
}

public protocol MicrophoneStream: Sendable {
    func stop()
}
