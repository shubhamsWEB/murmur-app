import AgentKit
import AppKit
import AVFoundation
import Carbon.HIToolbox
import FluidAudio
import Foundation

/// Speaking translated into the call (Phase 5): hold the talk key and speak; about two seconds after you let go the
/// call hears your sentence in their language. Your press is recorded from the real microphone (never the default,
/// which is BlackHole while this is on), transcribed, translated into the language they were last heard speaking,
/// spoken by a voice for that language and played into BlackHole, which the meeting app listens to as its microphone.
/// Text that wasn't translated is never spoken, and a press made while they were talking is dropped.
@MainActor
final class MeetingInterpreter {
    /// The talk key: right ⌥ on its own, or ⌃⌥Space.
    enum Key: String, CaseIterable, Sendable {
        case rightOption, controlOptionSpace

        var display: String { self == .rightOption ? "Right ⌥" : "⌃⌥Space" }
    }

    static let keyKey = "interpreter.key"
    static var key: Key {
        get { Key(rawValue: UserDefaults.standard.string(forKey: keyKey) ?? "") ?? .rightOption }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: keyKey) }
    }

    private var monitors: [Any] = []
    private var carbon: MeetingHotkey?
    private var holding = false
    private var cancelled = false
    private let pressed: () -> Void
    private let released: (_ cancelled: Bool) -> Void

    init(pressed: @escaping () -> Void, released: @escaping (_ cancelled: Bool) -> Void) {
        self.pressed = pressed
        self.released = released
    }

    /// Watches the talk key (right ⌥ needs the Accessibility permission dictation already has).
    func start() {
        stop()
        switch Self.key {
        case .rightOption:
            let flags: (NSEvent) -> Void = { [weak self] event in MainActor.assumeIsolated { self?.flags(event) } }
            let keys: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.otherKey() } }
            if let monitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(monitor) }
            if let monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keys) { monitors.append(monitor) }
            if let monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) {
                monitors.append(monitor)
            }
        case .controlOptionSpace:
            carbon = MeetingHotkey(.talk, action: { [weak self] in self?.down() }, release: { [weak self] in self?.up() })
        }
    }

    func stop() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        carbon?.invalidate()
        carbon = nil
        if holding { up() }
    }

    private func flags(_ event: NSEvent) {
        guard event.keyCode == UInt16(kVK_RightOption) else {
            // Another modifier while holding (⌥ with a letter types accents; ⌥⇧… is a shortcut): not a press.
            if holding { cancelled = true }
            return
        }
        if event.modifierFlags.contains(.option) { down() } else { up() }
    }

    private func otherKey() {
        if holding { cancelled = true }
    }

    private func down() {
        guard !holding else { return }
        holding = true
        cancelled = false
        pressed()
    }

    private func up() {
        guard holding else { return }
        holding = false
        released(cancelled)
    }
}

/// Your press, as the microphone hears it: the meeting's own microphone stream, kept while the key is held (no second
/// microphone to start, so the first word isn't lost). Filled on the audio thread.
final class PressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var recording = false
    private(set) var rate: Double = 48_000

    func begin(rate: Double) {
        lock.withLock {
            samples = []
            self.rate = rate
            recording = true
        }
    }

    func add(_ more: [Float]) {
        lock.withLock { if recording { samples += more } }
    }

    /// What was said, at 16 kHz.
    func end() -> [Float] {
        let (raw, rate) = lock.withLock { () -> ([Float], Double) in
            recording = false
            return (samples, self.rate)
        }
        guard rate != 16_000 else { return raw }
        return (try? AudioConverter().resample(raw, from: rate)) ?? []
    }
}

/// The voices that say a translation.
enum InterpreterVoice {
    enum Problem: LocalizedError {
        case noVoice(String), refused(String)

        var errorDescription: String? {
            switch self {
            case .noVoice(let language): return "No voice on this Mac speaks \(language). Add one in System Settings › Accessibility › Spoken Content."
            case .refused(let why): return why
            }
        }
    }

    /// An OpenAI-compatible speech endpoint you set up (its address, model and voice), with your OpenAI key.
    static var openaiCompatible: (url: URL, model: String, voice: String)? {
        guard let base = UserDefaults.standard.string(forKey: "interpreter.voiceURL"), !base.isEmpty,
              let url = URL(string: base.hasSuffix("/audio/speech") ? base : base + "/audio/speech") else { return nil }
        return (url, UserDefaults.standard.string(forKey: "interpreter.voiceModel") ?? "gpt-4o-mini-tts",
                UserDefaults.standard.string(forKey: "interpreter.voiceName") ?? "alloy")
    }

    /// The voice remembered for a language (a Sarvam speaker, or a Mac voice's identifier).
    static func remembered(_ language: String) -> String? {
        UserDefaults.standard.string(forKey: "interpreter.voice." + MeetingLanguage.base(language))
    }

    /// `text` spoken in `language`, as 16 kHz samples, and which voice said it.
    static func speak(_ text: String, language: String) async throws -> (samples: [Float], by: String) {
        let key = Keychain.get(SarvamTranscriber.keyAccount) ?? ""
        let openai = Keychain.get("openai") ?? ""
        let choice = InterpreterPlan.voice(for: language, sarvamKey: !key.isEmpty,
                                           openaiCompatible: openaiCompatible != nil && !openai.isEmpty)
        if choice == .sarvam {
            do { return (try await sarvam(text, language: language, key: key), "Sarvam") } catch {}
        }
        if choice != .mac, let endpoint = openaiCompatible, !openai.isEmpty {
            do { return (try await openAI(text, endpoint: endpoint, key: openai), "OpenAI-compatible") } catch {}
        }
        return (try await mac(text, language: language), "this Mac")
    }

    static func sarvam(_ text: String, language: String, key: String) async throws -> [Float] {
        var request = URLRequest(url: URL(string: "https://api.sarvam.ai/text-to-speech")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(key, forHTTPHeaderField: "api-subscription-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: InterpreterPlan.sarvamBody(text, language: language,
                                                                                               speaker: remembered(language)))
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard code == 200, let audio = (json["audios"] as? [String])?.first, let wav = Data(base64Encoded: audio) else {
            throw Problem.refused("Sarvam's voice answered \(code)")
        }
        return try samples(wav: wav)
    }

    static func openAI(_ text: String, endpoint: (url: URL, model: String, voice: String), key: String) async throws -> [Float] {
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": endpoint.model, "voice": endpoint.voice,
                                                                       "input": text, "response_format": "wav"])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Problem.refused("The speech service answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return try samples(wav: data)
    }

    /// A WAV (or any file AVFoundation reads) as 16 kHz samples.
    static func samples(wav: Data) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-voice-\(UUID().uuidString).wav")
        try wav.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let samples = AudioFile16k.read(url) else { throw Problem.refused("the voice's audio couldn't be read") }
        return samples
    }

    /// The Mac's best installed voice for the language (premium, then enhanced), or the one remembered for it.
    @MainActor
    static func mac(_ text: String, language: String) async throws -> [Float] {
        let base = MeetingLanguage.base(language)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { MeetingLanguage.base($0.language) == base }
        let voice = remembered(language).flatMap { id in voices.first { $0.identifier == id } }
            ?? voices.max { $0.quality.rawValue < $1.quality.rawValue }
        guard let voice else { throw Problem.noVoice(MeetingLanguage.name(language)) }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        let synthesizer = AVSpeechSynthesizer()
        let spoken = Spoken()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                    if spoken.finish() { continuation.resume() }
                    return
                }
                spoken.add(pcm)
            }
        }
        withExtendedLifetime(synthesizer) {}
        let (parts, rate) = spoken.result
        guard !parts.isEmpty else { throw Problem.noVoice(MeetingLanguage.name(language)) }
        return rate == 16_000 ? parts : ((try? AudioConverter().resample(parts, from: rate)) ?? [])
    }
}

/// The Mac voice's sound as it comes, a buffer at a time (on the synthesizer's own queue).
private final class Spoken: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [Float] = []
    private var rate = 22_050.0
    private var finished = false

    func add(_ pcm: AVAudioPCMBuffer) {
        let count = Int(pcm.frameLength)
        var more: [Float] = []
        if let floats = pcm.floatChannelData?[0] {
            more = Array(UnsafeBufferPointer(start: floats, count: count))
        } else if let ints = pcm.int16ChannelData?[0] {
            more = UnsafeBufferPointer(start: ints, count: count).map { Float($0) / 32_768 }
        }
        lock.withLock {
            rate = pcm.format.sampleRate
            parts += more
        }
    }

    /// True the first time only.
    func finish() -> Bool {
        lock.withLock {
            defer { finished = true }
            return !finished
        }
    }

    var result: ([Float], Double) { lock.withLock { (parts, rate) } }
}
