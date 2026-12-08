import AVFoundation
import Foundation

/// One side of a meeting's sound, written into its folder as it's heard (`call.m4a`, `you.m4a`): AAC, 16 kHz mono,
/// 32 kbit/s (about 14 MB an hour), on the meeting's clock. A line's time in the record is where its words are in the
/// file: silence is written for any stretch nothing came in (the call quiet, your microphone muted), so the file
/// never runs behind the meeting.
final class MeetingTrack: @unchecked Sendable {
    static let rate: Double = 16_000
    /// A gap longer than this between what's written and where the clock says the sound belongs is filled with silence.
    static let gapToFill: Double = 0.2

    let url: URL
    private let start: Date
    private let queue = DispatchQueue(label: "murmur.meeting.track", qos: .utility)
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var converterRate: Double = 0
    /// Samples written so far, at 16 kHz.
    private var written: Int64 = 0
    private var failed = false

    /// A new file at `url`; nil when it can't be made (the folder can't be written, no AAC encoder).
    init?(url: URL, start: Date) {
        self.url = url
        self.start = start
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.rate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            return nil
        }
    }

    /// Sound as it arrives (any rate, mono), on the audio thread: copied and written on a queue of its own. `now`: when
    /// its last sample was heard.
    func add(_ samples: [Float], rate: Double, now: Date = Date()) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            guard let converted = resample(samples, from: rate) else { return }
            let end = now.timeIntervalSince(start) * Self.rate
            write(converted, at: Int64(max(0, end - Double(converted.count))))
        }
    }

    /// 16 kHz sound that belongs `seconds` into the meeting (a scripted meeting, an imported recording): silence up to
    /// there first.
    func place(_ samples: [Float], at seconds: Double) {
        queue.async { [self] in write(samples, at: Int64(max(0, seconds * Self.rate))) }
    }

    /// Writes what's still queued and closes the file (its index is written then: until this, it can't be played).
    /// Returns its length in seconds.
    @discardableResult
    func finish() -> Double {
        queue.sync {
            file = nil
            converter = nil
            return Double(written) / Self.rate
        }
    }

    // MARK: On the queue

    private func write(_ samples: [Float], at position: Int64) {
        guard let file, !failed else { return }
        // Behind the clock: silence first. Ahead of it (a buffer that came early, the clocks drifting a little):
        // written straight after what's there, which is at most a few milliseconds off.
        let gap = position - written
        if Double(gap) > Self.gapToFill * Self.rate {
            append([Float](repeating: 0, count: Int(gap)), to: file)
        }
        append(samples, to: file)
    }

    private func append(_ samples: [Float], to file: AVAudioFile) {
        let format = file.processingFormat
        var offset = 0
        while offset < samples.count {
            let count = min(16_384, samples.count - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channel = buffer.floatChannelData?[0] else { return }
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + offset, count: count) }
            buffer.frameLength = AVAudioFrameCount(count)
            do {
                try file.write(from: buffer)
            } catch {
                failed = true
                return
            }
            written += Int64(count)
            offset += count
        }
    }

    /// To 16 kHz, keeping the converter between buffers so the joins are seamless.
    private func resample(_ samples: [Float], from rate: Double) -> [Float]? {
        if rate == Self.rate { return samples }
        if converter == nil || converterRate != rate {
            guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
                  let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.rate, channels: 1, interleaved: false)
            else { return nil }
            converter = AVAudioConverter(from: input, to: output)
            converterRate = rate
        }
        guard let converter,
              let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                            frameCapacity: AVAudioFrameCount(Double(samples.count) * Self.rate / rate) + 64),
              let channel = input.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        input.frameLength = AVAudioFrameCount(samples.count)
        var given = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, let out = output.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: out, count: Int(output.frameLength)))
    }
}

/// Reading sound out of a meeting's files, or out of any recording or video you import: mono, 16 kHz.
enum MeetingMedia {
    enum Problem: LocalizedError {
        case noSound, unreadable(String)

        var errorDescription: String? {
            switch self {
            case .noSound: return "There's no sound in that file."
            case .unreadable(let why): return "Murmur couldn't read that file: \(why)"
            }
        }
    }

    /// All of a file's sound (audio or video: MP3, M4A, WAV, MP4, MOV…), mixed to mono at 16 kHz.
    static func read(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw Problem.noSound }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw Problem.unreadable(error.localizedDescription) }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: MeetingTrack.rate,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
                                       AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
                                       AVLinearPCMIsBigEndianKey: false]
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Problem.unreadable("its sound can't be decoded") }
        reader.add(output)
        guard reader.startReading() else {
            throw Problem.unreadable(reader.error?.localizedDescription ?? "it couldn't be opened")
        }
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            chunk.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            samples += chunk
        }
        if reader.status == .failed { throw Problem.unreadable(reader.error?.localizedDescription ?? "decoding stopped") }
        guard !samples.isEmpty else { throw Problem.noSound }
        return samples
    }

    /// The part of `samples` (16 kHz) from `from` to `to` seconds, kept inside it.
    static func slice(_ samples: [Float], from: Double, to: Double) -> [Float] {
        let a = max(0, min(samples.count, Int(from * MeetingTrack.rate)))
        let b = max(a, min(samples.count, Int(to * MeetingTrack.rate)))
        return Array(samples[a..<b])
    }
}
