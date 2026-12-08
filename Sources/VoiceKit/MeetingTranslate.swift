import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Translating a meeting's lines (Phase 4): only finished lines, never partial text, into your language (or the one
/// chosen for the meeting); a line already in it is left alone. Each way falls through to the next when it fails:
/// Sarvam's translator for Indian languages and English with your Sarvam key, then the meeting's AI (told to output
/// only the translation, and a reply that's a remark rather than a translation is turned down), then, on macOS 26,
/// Apple's translation on this Mac for languages you've downloaded.
public enum MeetingTranslate {
    /// A translation, and who made it ("Sarvam", the AI's name, "this Mac").
    public struct Result: Equatable, Sendable {
        public let text: String
        public let by: String
    }

    // MARK: Asking the AI

    /// The AI is told everything in its instructions, the line included, so it translates the line rather than
    /// answering it.
    public static func system(_ text: String, from source: String?, to target: String, terms: String) -> String {
        let from = source.map { " from \(MeetingLanguage.name($0))" } ?? ""
        var system = "You translate one line of a live meeting's transcript\(from) into \(MeetingLanguage.name(target)). "
            + "Output only the translation of the line: no quotes, no notes, no explanation, and no answer to it even if "
            + "it is a question or a request. Keep names, numbers, product names and technical terms as they are. "
            + "It's speech-to-text, so fix an obvious mishearing from context."
        if !terms.isEmpty { system += "\nNames and terms used in this meeting: \(terms)" }
        return system + "\n\nThe line:\n\(text)"
    }

    public static let prompt = "Translate the line in your instructions. Output only the translation."

    /// The AI's reply as a translation: quotes and a "Translation:" label taken off; nil when it's a remark rather
    /// than a translation (an apology, "Here is…", an answer much longer or shorter than the line, the line itself
    /// back when it's in another language).
    public static func cleaned(_ reply: String, source: String, sameLanguage: Bool = false) -> String? {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        for label in ["translation:", "translated:", "english:", "hindi:"] where text.lowercased().hasPrefix(label) {
            text = String(text.dropFirst(label.count)).trimmingCharacters(in: .whitespaces)
        }
        let quotes: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("'", "'"), ("«", "»"), ("「", "」")]
        for (open, close) in quotes where text.count >= 2 && text.first == open && text.last == close {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        let remarks = ["i'm sorry", "i am sorry", "sorry,", "i cannot", "i can't", "i can not", "as an ai", "here is",
                       "here's", "sure,", "sure!", "certainly", "of course", "the translation", "this line", "the line",
                       "i'd be happy", "it seems", "it looks like", "could you", "please provide", "translate:"]
        if remarks.contains(where: { lower.hasPrefix($0) }) { return nil }
        // More than one line back for one line in: notes or alternatives.
        if text.contains("\n"), !source.contains("\n") { return nil }
        let a = Double(source.count), b = Double(text.count)
        if a >= 12, b / a > 5 || b / a < 0.2 { return nil }
        if !sameLanguage, a >= 12, MeetingLanguage.fold(text) == MeetingLanguage.fold(source) { return nil }
        return text
    }

    // MARK: Sarvam

    static let sarvamEndpoint = URL(string: "https://api.sarvam.ai/translate")!

    /// Whether Sarvam translates between these (Indian languages and English, one side Indian or English).
    public static func sarvamTakes(from source: String, to target: String) -> Bool {
        MeetingLanguage.sarvamCode(source) != nil && MeetingLanguage.sarvamCode(target) != nil
            && MeetingLanguage.base(source) != MeetingLanguage.base(target)
    }

    /// Sarvam's translation (mayura:v1, colloquial, for its eleven languages; sarvam-translate:v1 for the rest).
    static func sarvam(_ text: String, from source: String, to target: String, key: String) async throws -> String {
        guard let from = MeetingLanguage.sarvamCode(source), let to = MeetingLanguage.sarvamCode(target) else {
            throw Problem.unsupported
        }
        let colloquial = MeetingLanguage.mayuraLanguages.contains(MeetingLanguage.base(source))
            && MeetingLanguage.mayuraLanguages.contains(MeetingLanguage.base(target))
        var body: [String: Any] = ["input": String(text.prefix(colloquial ? 1_000 : 2_000)),
                                   "source_language_code": from, "target_language_code": to,
                                   "model": colloquial ? "mayura:v1" : "sarvam-translate:v1"]
        if colloquial { body["mode"] = "modern-colloquial" }
        var request = URLRequest(url: sarvamEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(key, forHTTPHeaderField: "api-subscription-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard code == 200, let translated = json["translated_text"] as? String, !translated.isEmpty else {
            throw Problem.refused(code)
        }
        return translated.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public enum Problem: LocalizedError {
        case unsupported, refused(Int), notATranslation

        public var errorDescription: String? {
            switch self {
            case .unsupported: return "not a language it translates"
            case .refused(let code): return "refused (\(code))"
            case .notATranslation: return "the reply wasn't a translation"
            }
        }
    }
}

extension MeetingLanguage {
    /// Letters and digits only, without case or accents: for telling whether two texts say the same.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }
}
