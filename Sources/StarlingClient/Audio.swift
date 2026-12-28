import AudioToolbox
import AVFoundation
import Combine
import Foundation
import MurmurObjC

/// Converts any PCM buffer to 24 kHz mono 16-bit little-endian samples.
public final class PCMConverter {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    let converter: AVAudioConverter

    /// `firstChannelOnly`: voice processing's voice is its first channel (it can report more, empty or unprocessed).
    public init?(from input: AVAudioFormat, firstChannelOnly: Bool = false) {
        guard let c = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        // A discrete microphone layout has no speaker positions for a mono
        // downmix. Core Audio may return full buffers of zeros in that case.
        // Take the first input channel, leaving standard layouts unchanged.
        if input.channelCount > 1,
           firstChannelOnly
            || input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount) {
            c.channelMap = [0]
        }
        converter = c
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, let p = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}

/// Collects samples and emits fixed-size chunks (default 40 ms at 24 kHz).
public struct PCMChunker {
    public let samplesPerChunk: Int
    var pending: [Int16] = []

    public init(chunkMs: Int = 40, sampleRate: Int = 24_000) {
        precondition((20...40).contains(chunkMs), "chunks are 20-40 ms")
        samplesPerChunk = sampleRate * chunkMs / 1000
    }

    /// Little-endian PCM16 chunks ready to send.
    public mutating func push(_ samples: [Int16]) -> [Data] {
        pending += samples
        var out: [Data] = []
        while pending.count >= samplesPerChunk {
            let chunk = pending.prefix(samplesPerChunk)
            pending.removeFirst(samplesPerChunk)
            out.append(Self.littleEndian(Array(chunk)))
        }
        return out
    }

    public mutating func flush() -> Data? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        return Self.littleEndian(pending)
    }

    public static func littleEndian(_ s: [Int16]) -> Data {
        var d = Data(capacity: s.count * 2)
        for v in s {
            let u = UInt16(bitPattern: v)
            d.append(UInt8(u & 0xFF))
            d.append(UInt8(u >> 8))
        }
        return d
    }
}

/// RMS level in 0...1 (dBFS -50...0 mapped linearly), drives the listening rings.
public enum AudioLevel {
    public static func rms(_ s: [Int16]) -> Double {
        guard !s.isEmpty else { return 0 }
        var sum = 0.0
        for v in s { let f = Double(v) / 32768; sum += f * f }
        return (sum / Double(s.count)).squareRoot()
    }

    public static func level(_ s: [Int16]) -> Double {
        let r = rms(s)
        guard r > 0 else { return 0 }
        let db = 20 * log10(r)
        return min(1, max(0, (db + 50) / 50))
    }
}

/// Request access without opening an audio stream.
@MainActor
public final class MicrophonePermission: ObservableObject {
    @Published public private(set) var status: AVAuthorizationStatus
    @Published public private(set) var requesting = false
    private let readStatus: () -> AVAuthorizationStatus
    private let request: () async -> Bool

    public convenience init() {
        self.init(readStatus: { MicStreamer.permission },
                  request: { await AVCaptureDevice.requestAccess(for: .audio) })
    }

    init(readStatus: @escaping () -> AVAuthorizationStatus, request: @escaping () async -> Bool) {
        self.readStatus = readStatus
        self.request = request
        status = readStatus()
    }

    public func refresh() {
        let current = readStatus()
        if current != status { status = current }
    }

    public func resolve(openSettings: () -> Void) async {
        guard !requesting else { return }
        refresh()
        guard status == .notDetermined else {
            openSettings()
            return
        }
        requesting = true
        defer { requesting = false }
        _ = await request()
        refresh()
    }
}

/// Microphone -> 24 kHz mono PCM16 chunks. Starting it opens the mic (and may
/// prompt for permission); nothing starts it until the user holds the talk key.
public final class MicStreamer {
    var engine = AVAudioEngine()
    var converter: PCMConverter?
    var chunker = PCMChunker()
    public var onChunk: ((Data) -> Void)?
    public var onLevel: ((Double) -> Void)?
    public private(set) var running = false
    /// Core Audio device to open; nil = the system default input.
    public var deviceID: UInt32?
    /// Murmur: take the Mac's own sound out of the microphone (macOS's voice processing, as calls use), for Live while
    /// a film or a video plays. Set before `start`, or change it with `restart`.
    public var echoCancelling = false
    /// Whether that's on now: it can fail for a microphone, and then the plain microphone is used.
    public private(set) var cancelsEcho = false
    /// Why it didn't start, for the log.
    public private(set) var echoProblem: String?
    /// Buffers the microphone has delivered since it last started: whether sound is really arriving.
    public private(set) var buffers = 0
    private var firstChannelOnly = false

    /// The Mac's microphone now, for the log.
    public var inputName: String { AVCaptureDevice.default(for: .audio)?.localizedName ?? "no microphone" }

    public init() {}

    public static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    public func start() throws {
        guard !running else { return }
        echoProblem = nil
        if echoCancelling {
            do {
                try begin(voiceProcessing: true)
                return
            } catch {
                // This microphone can't do it: a fresh engine, and the plain microphone.
                echoProblem = error.localizedDescription
                engine = AVAudioEngine()
            }
        }
        try begin(voiceProcessing: false)
    }

    private func begin(voiceProcessing: Bool) throws {
        let input = engine.inputNode
        if var id = deviceID, let unit = input.audioUnit {
            // A device that vanished since Settings listed it: keep the default.
            _ = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                     &id, UInt32(MemoryLayout<UInt32>.size))
        }
        if voiceProcessing {
            // AVAudioEngine raises Objective-C exceptions for a device it can't process: caught, so they can't quit the app.
            var failure: Error?
            let exception = MurmurCatchException {
                do { try input.setVoiceProcessingEnabled(true) } catch { failure = error }
            }
            if let failure { throw failure }
            if let exception { throw MicError.engine(exception.reason ?? "voice processing didn't start") }
            input.isVoiceProcessingAGCEnabled = true
            // What's playing is turned down as little as macOS allows.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { throw MicError.engine("the microphone gave no format") }
        firstChannelOnly = voiceProcessing
        converter = PCMConverter(from: fmt, firstChannelOnly: voiceProcessing)
        let tapProblem = MurmurCatchException {
            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in self?.handle(buf) }
        }
        if let tapProblem { throw MicError.engine(tapProblem.reason ?? tapProblem.name.rawValue) }
        var startError: Error?
        let exception = MurmurCatchException { [engine] in
            do { try engine.start() } catch { startError = error }
        }
        if exception != nil || startError != nil {
            // Left in place, this tap makes the next start install a second
            // one on bus 0, and AVAudioEngine raises an uncaught exception.
            _ = MurmurCatchException { input.removeTap(onBus: 0) }
            throw startError ?? MicError.engine(exception?.reason ?? "the audio engine didn't start")
        }
        buffers = 0
        running = true
        cancelsEcho = voiceProcessing
    }

    public func stop() {
        guard running else { return }
        halt()
        if let tail = chunker.flush() { onChunk?(tail) }
    }

    private func halt() {
        _ = MurmurCatchException { [engine] in
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        running = false
        cancelsEcho = false
    }

    /// Murmur: starts the microphone again with echo cancelling on or off (a fresh engine: voice processing can't be
    /// switched on a running one). Under a second of sound is lost. False when the microphone didn't come back.
    @discardableResult
    public func restart(echoCancelling on: Bool) -> Bool {
        if running { halt() }
        engine = AVAudioEngine()
        converter = nil
        chunker = PCMChunker()
        echoCancelling = on
        do {
            try start()
            return true
        } catch {
            echoProblem = error.localizedDescription
            return false
        }
    }

    /// Public so tests can feed generated buffers without a microphone.
    public func handle(_ buf: AVAudioPCMBuffer) {
        if converter == nil { converter = PCMConverter(from: buf.format, firstChannelOnly: firstChannelOnly) }
        guard let samples = converter?.convert(buf), !samples.isEmpty else { return }
        buffers &+= 1
        onLevel?(AudioLevel.level(samples))
        for c in chunker.push(samples) { onChunk?(c) }
    }
}

/// Why the microphone didn't start.
public enum MicError: LocalizedError {
    case engine(String)

    public var errorDescription: String? {
        switch self {
        case .engine(let why): return why
        }
    }
}
