import Foundation

/// The parts of speaking translated into the call (Phase 5) that are plain decisions: which voice says a language,
/// what's sent to Sarvam's voice, and how the sound test judges what the call received.
public enum InterpreterPlan {
    /// Who speaks the translation: Sarvam's voices for Indian languages and Indian English (with your Sarvam key), an
    /// OpenAI-compatible voice when you set one up, else the Mac's best installed voice for the language.
    public enum Voice: String, Sendable, Equatable {
        case sarvam, openaiCompatible, mac
    }

    public static func voice(for language: String, sarvamKey: Bool, openaiCompatible: Bool) -> Voice {
        let language = MeetingLanguage.base(language)
        if sarvamKey, MeetingLanguage.mayuraLanguages.contains(language) { return .sarvam }
        if openaiCompatible { return .openaiCompatible }
        return .mac
    }

    /// Sarvam's text-to-speech request (Bulbul): the text in the language's Indian form, at 16 kHz WAV.
    public static func sarvamBody(_ text: String, language: String, speaker: String?) -> [String: Any] {
        let code = MeetingLanguage.sarvamCode(language) ?? "en-IN"
        var body: [String: Any] = ["text": String(text.prefix(2_500)), "target_language_code": code, "language_code": code,
                                   "speech_sample_rate": 16_000, "pace": 1.05]
        if let speaker, !speaker.isEmpty { body["speaker"] = speaker }
        return body
    }

    // MARK: The sound test

    /// Where sound starts in a recording (10 ms frames louder than −45 dBFS), in samples; nil for silence.
    public static func firstSound(_ samples: [Float], rate: Double = 16_000) -> Int? {
        let frame = max(1, Int(rate / 100))
        var at = 0
        while at + frame <= samples.count {
            var sum: Float = 0
            for i in at..<(at + frame) { sum += samples[i] * samples[i] }
            if (sum / Float(frame)).squareRoot() > 0.0056 { return at }
            at += frame
        }
        return nil
    }

    /// Whether a recording clips: more than 0.1 % of its samples at full scale.
    public static func clips(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        return Double(samples.filter { abs($0) >= 0.99 }.count) / Double(samples.count) > 0.001
    }

    /// How much of what was sent the call heard, word for word in order, 0…1.
    public static func heard(_ heard: String, sent: String) -> Double {
        func words(_ text: String) -> [String] {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let a = words(heard), b = words(sent)
        guard !b.isEmpty else { return 0 }
        var row = [Int](repeating: 0, count: b.count + 1)
        for word in a {
            var diagonal = 0
            for (j, other) in b.enumerated() {
                let above = row[j + 1]
                row[j + 1] = word == other ? diagonal + 1 : max(row[j + 1], row[j])
                diagonal = above
            }
        }
        return Double(row[b.count]) / Double(b.count)
    }

    /// The sound test's verdict, in a sentence.
    public static func verdict(heardShare: Double, delay: Double?, clipped: Bool) -> String {
        guard let delay else { return "The call heard nothing: check that the meeting app's microphone is BlackHole 2ch." }
        var parts = [String(format: "The call heard %.0f%% of it, starting %.1f s after you let go", heardShare * 100, delay)]
        if clipped { parts.append("it was too loud and distorted") }
        if heardShare < 0.6 { parts.append("much of it was lost or unclear") }
        return parts.joined(separator: "; ") + "."
    }
}
