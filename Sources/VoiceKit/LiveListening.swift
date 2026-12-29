// Live's ears, the Mac's side: whose voice a sentence is in, what the Mac itself is playing, and listening to that
// sound when a task asks for it ("listen to this voice note and reply"). The rules for what Live acts on are
// `ListenGate`'s (MurmurScreenAgent, tested on Linux); this file gives them what only the Mac knows.

import AgentKit
import AVFoundation
import CoreAudio
import Foundation
import MurmurScreenAgent

/// The voices Live obeys: yours, learned as you dictate (a voiceprint from FluidAudio's model on this Mac, the same
/// one meeting notes tell speakers apart with), and anyone you add. Only the prints are kept
/// (Application Support/Murmur/live-voices.json, readable by you alone); the sound never is, and nothing leaves the Mac.
@MainActor
public final class LiveVoices: ObservableObject {
    public static let shared = LiveVoices()

    @Published public private(set) var known: KnownVoices
    private let url: URL
    private let model = MeetingVoices()
    private var modelReady = false
    private var preparing = false
    public var log: (String) -> Void = { _ in }

    public init(folder: URL? = nil) {
        let base = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Murmur", isDirectory: true)
        url = base.appendingPathComponent("live-voices.json")
        known = KnownVoices.load(url)
    }

    /// `defaults write com.copico.Murmur liveVoiceSame 0.5` (a voice at or above this is that voice) and
    /// `liveVoiceDifferent 0.2` (below this, plainly someone else): for tuning against the scores in the log.
    private static func number(_ key: String, _ standard: Float) -> Float {
        let saved = UserDefaults.standard.float(forKey: key)
        return saved > 0 && saved < 1 ? saved : standard
    }

    /// Loads the voice model in the background (about 30 MB, downloaded the first time).
    public func prepare() {
        guard !modelReady, !preparing else { return }
        preparing = true
        Task {
            do {
                try await model.prepare()
                modelReady = true
            } catch {
                log("live: the voice model didn't load (\(error.localizedDescription)); voices aren't told apart")
            }
            preparing = false
        }
    }

    /// Whose voice a stretch of Live's sound is. Unsure while the model loads, with nobody known, or when too little
    /// was said: never a guess.
    public func match(_ samples: [Float], speech: Double) async -> (who: VoiceMatch, alike: Float?) {
        guard !known.voices.isEmpty else { return (.unsure, nil) }
        guard modelReady else {
            prepare()
            return (.unsure, nil)
        }
        guard let print = await model.print(samples) else { return (.unsure, nil) }
        let found = known.match(print, seconds: speech, same: Self.number("liveVoiceSame", KnownVoices.same),
                                different: Self.number("liveVoiceDifferent", KnownVoices.different))
        // A sure match teaches the voice how it sounds on Live's microphone too (dictation's goes another way in).
        if found.who == .owner, (found.alike ?? 0) >= 0.62, speech >= 1.5,
           known.learn("You", isOwner: true, print: print, seconds: speech) {
            known.save(url)
        }
        return found
    }

    /// A dictation you spoke with the key held: your voice, for certain. Learned in the background.
    public func learnOwner(_ samples: [Float]) {
        let speech = HeardAudio.speechSeconds(samples)
        guard speech >= 2 else { return }
        Task {
            guard await learn("You", isOwner: true, samples: samples, speech: speech) else { return }
            if let owner = known.owner, owner.count <= KnownVoices.enoughCount {
                log("live: learned a little more of your voice (\(owner.count) of \(KnownVoices.enoughCount))")
            }
        }
    }

    /// Adds a few seconds of someone's voice (16 kHz). False when no voiceprint came of it (too short, too quiet, or
    /// the model isn't here).
    @discardableResult
    public func learn(_ name: String, isOwner: Bool, samples: [Float], speech: Double? = nil) async -> Bool {
        do { try await model.prepare() } catch { return false }
        modelReady = true
        guard let print = await model.print(samples) else { return false }
        let seconds = speech ?? HeardAudio.speechSeconds(samples)
        guard known.learn(name, isOwner: isOwner, print: print, seconds: seconds) else { return false }
        known.save(url)
        return true
    }

    public func forget(_ name: String) {
        known.forget(name)
        known.save(url)
    }

    /// Every voice, yours too: Live goes by wording alone until it learns again.
    public func forgetAll() {
        known = KnownVoices()
        try? FileManager.default.removeItem(at: url)
    }

    /// One line for Settings.
    public var summary: String {
        var parts: [String] = []
        if let owner = known.owner {
            parts.append(known.ownerIsKnown ? "Knows your voice"
                         : "Learning your voice (\(min(owner.count, KnownVoices.enoughCount)) of \(KnownVoices.enoughCount))")
        } else {
            parts.append("Hasn't learned your voice yet")
        }
        let others = known.others.map(\.name)
        if !others.isEmpty { parts.append("also obeys " + ListFormatter.localizedString(byJoining: others)) }
        return parts.joined(separator: " · ")
    }
}

/// What the Mac is playing now, and through what: for taking it out of Live's microphone, and for doubting a
/// sentence heard while a film plays.
@MainActor
enum MacSound {
    static func now() -> EchoGuard.Sound {
        guard #available(macOS 14.2, *), MicUsers.otherAppPlaying() else { return EchoGuard.Sound(playing: false) }
        let out = output()
        let micIsBluetooth = AudioDevices.defaultInput()?.isBluetooth ?? false
        return EchoGuard.Sound(playing: true, audible: !out.headphones, cancellable: !out.bluetooth && !micIsBluetooth)
    }

    /// Whether what Murmur itself plays reaches the microphone.
    static var throughSpeakers: Bool { !output().headphones }

    /// The device the Mac's sound goes to: headphones (the microphone doesn't hear them), Bluetooth (taken for
    /// headphones, which it nearly always is; voice processing isn't used with it).
    private static func output() -> (headphones: Bool, bluetooth: Bool) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != 0 else { return (false, false) }
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport)
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            return (true, true)
        }
        // The headphone jack: its own device on newer Macs ("External Headphones"), a data source on older ones.
        var source: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
                                             mScope: kAudioDevicePropertyScopeOutput,
                                             mElement: kAudioObjectPropertyElementMain)
        let hasSource = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &source) == noErr
        let name = (AudioDevices.string(id, kAudioObjectPropertyName) ?? "").lowercased()
        let byName = ["headphone", "headset", "earphone", "earbud", "airpods"].contains { name.contains($0) }
        return ((hasSource && source == 0x6864_706E /* 'hdpn' */) || byName, false)
    }
}

extension DictationController {
    /// Whether a sentence Live heard was said to Murmur: one quick choice from the model Live's commands run on
    /// (Murmur Cloud: its fast model), with the sentence and what's going on around it. Nil when it didn't answer.
    /// What goes out is what a command would send anyway: the sentence, the task in hand, the front app's name.
    func judgeHeard(_ heard: Heard, _ scene: ListenScene, router: Router) async -> Bool? {
        let asked = Date()
        let user = ListenGate.judgeUser(heard, scene)
        func read(_ answer: String?) -> Bool? {
            let said = (answer ?? "").lowercased()
            if said.contains("murmur") { return true }
            if said.contains("other") { return false }
            return nil
        }
        if let answer = read(await router.choose(system: ListenGate.judgeSystem, user: user, field: "said_to",
                                                 options: ListenGate.judgeOptions, timeout: 2.2)) {
            return answer
        }
        // A model that won't be made to pick (no forced choice on it) says no at once: asked in plain words instead.
        guard Date().timeIntervalSince(asked) < 1 else { return nil }
        let reply = try? await router.chat(system: ListenGate.judgeSystem + "\nAnswer with one word: murmur or other.",
                                           turns: [.user(user)], tools: [])
        return read(reply?.text.split(separator: "\n").last.map(String.init))
    }
}

/// Listening to what the Mac plays, for a task ("listen to this voice note and reply"): everything playing but
/// Murmur's own sound, through the same tap meeting notes use (macOS 14.2 and later, and the "System Audio Recording
/// Only" permission), turned into text by the dictation engine. It's kept only until it's text.
@available(macOS 14.2, *)
final class MacEar: @unchecked Sendable {
    private let lock = NSLock()
    private let tap = CallAudio()
    private var samples: [Float] = []
    private var rate = 48_000.0
    /// Where in `samples` sound was first and last heard (above a whisper), when it last was, and the loudest it got.
    private var firstLoud: Int?
    private var lastLoud = 0
    private var lastLoudAt: Date?
    private var loudest: Float = 0
    /// No more than this is kept (seconds): a tap left on can't fill the memory.
    static let longest = 300.0

    func start() throws {
        try tap.start { rate in
            self.lock.lock()
            self.rate = rate
            self.lock.unlock()
            return { [weak self] buffer in self?.take(buffer) }
        }
    }

    private func take(_ buffer: [Float]) {
        var peak: Float = 0
        for value in buffer { peak = max(peak, abs(value)) }
        lock.lock()
        defer { lock.unlock() }
        guard Double(samples.count) / rate < Self.longest else { return }
        let at = samples.count
        samples += buffer
        loudest = max(loudest, peak)
        if peak > 0.004 {
            if firstLoud == nil { firstLoud = at }
            lastLoud = samples.count
            lastLoudAt = Date()
        }
    }

    /// Whether something has played, and how long it's been quiet since (seconds).
    var state: (heard: Bool, quietFor: Double, loudest: Float, seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (firstLoud != nil, lastLoudAt.map { Date().timeIntervalSince($0) } ?? 0, loudest, Double(samples.count) / rate)
    }

    /// Ends the listening: what played, at 16 kHz, from the first sound to the last (half a second either side).
    func stop() -> [Float] {
        tap.stop()
        lock.lock()
        let all = samples, rate = self.rate, first = firstLoud, last = lastLoud
        samples = []
        firstLoud = nil
        lock.unlock()
        guard let first else { return [] }
        let from = max(0, first - Int(0.5 * rate)), to = min(all.count, last + Int(0.5 * rate))
        guard to > from else { return [] }
        return Self.to16k(Array(all[from..<to]), from: rate)
    }

    static func to16k(_ samples: [Float], from rate: Double) -> [Float] {
        if rate == 16_000 || samples.isEmpty { return samples }
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: target,
                                            frameCapacity: AVAudioFrameCount(Double(samples.count) * 16_000 / rate) + 1024),
              let channel = input.floatChannelData?[0] else { return [] }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        input.frameLength = AVAudioFrameCount(samples.count)
        var given = false
        var problem: NSError?
        converter.convert(to: output, error: &problem) { _, status in
            if given {
                status.pointee = .endOfStream
                return nil
            }
            given = true
            status.pointee = .haveData
            return input
        }
        guard problem == nil, let data = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
    }

    /// A long recording in pieces a speech model takes (25 seconds at most), each cut where it's quietest near the end.
    static func pieces(_ samples: [Float], longest: Double = 25) -> [[Float]] {
        let most = Int(longest * 16_000), look = 5 * 16_000, frame = 3200
        var out: [[Float]] = []
        var from = 0
        while samples.count - from > most {
            var best = from + most, quietest = Float.greatestFiniteMagnitude
            var at = from + most - look
            while at + frame <= from + most {
                var sum: Float = 0
                for i in at..<(at + frame) { sum += samples[i] * samples[i] }
                if sum < quietest { quietest = sum; best = at + frame / 2 }
                at += frame
            }
            out.append(Array(samples[from..<best]))
            from = best
        }
        if samples.count - from > 1600 { out.append(Array(samples[from...])) }
        return out
    }
}
