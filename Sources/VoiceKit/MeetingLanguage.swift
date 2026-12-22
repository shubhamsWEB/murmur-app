import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// Which language each side of a meeting speaks (Phase 4). Each side keeps its own: they may speak Hindi while you
/// speak English. A line's language comes from Sarvam when Sarvam transcribed it (its reply says), otherwise from its
/// text: its script (Devanagari, Tamil, Hangul…) and, for scripts several languages share, Apple's language
/// recogniser. Three lines in a row that agree settle a side's language; once settled, two lines in a row in another
/// language switch it. A line too short to tell (under three words) doesn't count either way.
public enum MeetingLanguage {
    // MARK: Codes and names

    /// "hi-IN" → "hi", "en_US" → "en", "od" → "or" (Sarvam writes Odia "od").
    public static func base(_ code: String) -> String {
        let first = code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return first == "od" ? "or" : first
    }

    /// The language's name in English ("hi" → "Hindi").
    public static func name(_ code: String) -> String {
        let code = base(code)
        if let known = names[code] { return known }
        return Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    /// The ones Murmur names without asking the system (and offers as a meeting's languages).
    public static let names: [String: String] = [
        "en": "English", "hi": "Hindi", "bn": "Bengali", "ta": "Tamil", "te": "Telugu", "kn": "Kannada",
        "ml": "Malayalam", "mr": "Marathi", "gu": "Gujarati", "pa": "Punjabi", "or": "Odia", "ur": "Urdu",
        "as": "Assamese", "ne": "Nepali", "es": "Spanish", "fr": "French", "de": "German", "it": "Italian",
        "pt": "Portuguese", "nl": "Dutch", "pl": "Polish", "ru": "Russian", "uk": "Ukrainian", "sv": "Swedish",
        "da": "Danish", "fi": "Finnish", "no": "Norwegian", "cs": "Czech", "sk": "Slovak", "hu": "Hungarian",
        "ro": "Romanian", "bg": "Bulgarian", "hr": "Croatian", "sl": "Slovenian", "el": "Greek", "et": "Estonian",
        "lv": "Latvian", "lt": "Lithuanian", "mt": "Maltese", "tr": "Turkish", "ar": "Arabic", "he": "Hebrew",
        "fa": "Persian", "zh": "Chinese", "ja": "Japanese", "ko": "Korean", "th": "Thai", "vi": "Vietnamese",
        "id": "Indonesian", "ms": "Malay",
    ]

    /// The languages offered for translating into and for the notes, in the pickers.
    public static let offered = ["en", "hi", "bn", "ta", "te", "kn", "ml", "mr", "gu", "pa", "or", "ur", "es", "fr", "de",
                                 "it", "pt", "nl", "pl", "ru", "uk", "tr", "ar", "zh", "ja", "ko", "id", "vi"]

    /// Sarvam's code for a language ("hi" → "hi-IN", "or" → "od-IN"); nil for one Sarvam doesn't take.
    public static func sarvamCode(_ code: String) -> String? {
        let code = base(code)
        guard sarvamLanguages.contains(code) else { return nil }
        return (code == "or" ? "od" : code) + "-IN"
    }

    /// What Sarvam transcribes and translates (Saaras; sarvam-translate:v1).
    public static let sarvamLanguages: Set<String> = ["en", "hi", "bn", "ta", "te", "kn", "ml", "mr", "gu", "pa", "or",
                                                      "as", "ur", "ne", "sa", "sd", "ks", "kok", "mai", "mni", "brx",
                                                      "doi", "sat"]
    /// Of those, what mayura:v1 (Sarvam's colloquial translator) takes.
    public static let mayuraLanguages: Set<String> = ["en", "hi", "bn", "ta", "te", "kn", "ml", "mr", "gu", "pa", "or"]
    /// What Parakeet's "other languages" model transcribes.
    public static let europeanLanguages: Set<String> = ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el",
                                                        "hu", "it", "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es",
                                                        "sv", "ru", "uk"]

    // MARK: A line's language

    public enum Script: String, Sendable {
        case latin, devanagari, bengali, gurmukhi, gujarati, oriya, tamil, telugu, kannada, malayalam, arabic, hebrew,
             cyrillic, greek, han, kana, hangul, thai
    }

    /// The script most of a text's letters are in (nil: no letters).
    public static func script(_ text: String) -> Script? {
        var counts: [Script: Int] = [:]
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            if let script = script(of: scalar.value) { counts[script, default: 0] += 1 }
        }
        // Kana with Han is Japanese.
        if let kana = counts[.kana], kana > 0, let han = counts[.han] { counts[.kana] = kana + han; counts[.han] = 0 }
        return counts.filter { $0.value > 0 }.max { $0.value < $1.value || ($0.value == $1.value && $0.key.rawValue > $1.key.rawValue) }?.key
    }

    static func script(of value: UInt32) -> Script? {
        switch value {
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF: return .latin
        case 0x0900...0x097F, 0xA8E0...0xA8FF: return .devanagari
        case 0x0980...0x09FF: return .bengali
        case 0x0A00...0x0A7F: return .gurmukhi
        case 0x0A80...0x0AFF: return .gujarati
        case 0x0B00...0x0B7F: return .oriya
        case 0x0B80...0x0BFF: return .tamil
        case 0x0C00...0x0C7F: return .telugu
        case 0x0C80...0x0CFF: return .kannada
        case 0x0D00...0x0D7F: return .malayalam
        case 0x0600...0x06FF, 0x0750...0x077F, 0xFB50...0xFDFF, 0xFE70...0xFEFF: return .arabic
        case 0x0590...0x05FF: return .hebrew
        case 0x0400...0x04FF: return .cyrillic
        case 0x0370...0x03FF: return .greek
        case 0x4E00...0x9FFF, 0x3400...0x4DBF: return .han
        case 0x3040...0x30FF: return .kana
        case 0xAC00...0xD7AF, 0x1100...0x11FF: return .hangul
        case 0x0E00...0x0E7F: return .thai
        default: return nil
        }
    }

    /// A script only one language here is written in, or the one it most likely is.
    static func language(of script: Script) -> String? {
        switch script {
        case .devanagari: return "hi"
        case .bengali: return "bn"
        case .gurmukhi: return "pa"
        case .gujarati: return "gu"
        case .oriya: return "or"
        case .tamil: return "ta"
        case .telugu: return "te"
        case .kannada: return "kn"
        case .malayalam: return "ml"
        case .hebrew: return "he"
        case .greek: return "el"
        case .han: return "zh"
        case .kana: return "ja"
        case .hangul: return "ko"
        case .thai: return "th"
        case .latin, .arabic, .cyrillic: return nil
        }
    }

    /// Words in a line, as far as telling its language goes (a script without spaces counts its letters, by twos).
    static func wordCount(_ text: String) -> Int {
        switch script(text) {
        case .han, .kana, .thai: return text.unicodeScalars.filter { $0.properties.isAlphabetic }.count / 2
        default: return text.split(whereSeparator: { $0.isWhitespace }).count
        }
    }

    /// A line's language from its text: by its script, else by Apple's recogniser for a script several languages share
    /// (Latin, Arabic, Cyrillic, and Devanagari, which is Marathi and Nepali too). nil when it's too short to tell or
    /// the recogniser isn't sure. `hint`: the language that side was speaking, which a close call goes to.
    public static func detect(_ text: String, hint: String? = nil) -> String? {
        guard wordCount(text) >= 3, let script = script(text) else { return nil }
        let byScript = language(of: script)
        if let byScript, script != .devanagari { return byScript }
        #if canImport(NaturalLanguage)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let guesses = recognizer.languageHypotheses(withMaximum: 3)
        guard let best = guesses.max(by: { $0.value < $1.value }) else { return byScript }
        let code = base(best.key.rawValue)
        if let hint, let hinted = guesses.first(where: { base($0.key.rawValue) == base(hint) }), best.value - hinted.value < 0.15 {
            return base(hint)
        }
        // Devanagari the recogniser can't place is Hindi; another script's guess must be sure.
        if script == .devanagari { return ["hi", "mr", "ne"].contains(code) ? code : "hi" }
        return best.value >= 0.6 ? code : nil
        #else
        return byScript
        #endif
    }

    /// Whether a line can be English, however short: false for one that's plainly another language, or no language at
    /// all (what an English-only model writes when it's given Hindi).
    public static func maybeEnglish(_ text: String) -> Bool {
        guard script(text) == .latin else { return script(text) == nil }
        #if canImport(NaturalLanguage)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return (recognizer.languageHypotheses(withMaximum: 4)[.english] ?? 0) >= 0.3
        #else
        return true
        #endif
    }

    /// Whether a line of a side that speaks `settled` was probably misheard as some other language: Latin letters that
    /// aren't English, from someone speaking Hindi ("Deck naar tick betrachtet toe"). `others`: what else is spoken on
    /// this call.
    public static func strayed(_ text: String, settled: String, others: [String] = []) -> Bool {
        let settled = base(settled)
        guard sarvamLanguages.contains(settled), settled != "en", script(text) == .latin else { return false }
        if let found = detect(text), others.map(base).contains(found) { return false }
        return !maybeEnglish(text)
    }

    // MARK: A side's language

    /// Settles and switches a side's language from its lines' languages, one line at a time.
    public struct Tracker: Sendable, Equatable {
        public private(set) var settled: String?
        private var recent: [String] = []

        public init(settled: String? = nil) {
            self.settled = settled.map(MeetingLanguage.base)
        }

        public enum Change: Equatable, Sendable {
            case settled(String)
            case switched(from: String, to: String)
        }

        /// A line's language (nil: couldn't tell, which changes nothing). Returns what changed.
        public mutating func observe(_ language: String?) -> Change? {
            guard let language = language.map(MeetingLanguage.base), !language.isEmpty else { return nil }
            guard let settled else {
                recent.append(language)
                if recent.count > 3 { recent.removeFirst() }
                guard recent.count == 3, Set(recent).count == 1 else { return nil }
                self.settled = language
                recent = []
                return .settled(language)
            }
            guard language != settled else {
                recent = []
                return nil
            }
            recent.append(language)
            if recent.count > 2 { recent.removeFirst() }
            guard recent.count == 2, recent[0] == recent[1] else { return nil }
            self.settled = language
            recent = []
            return .switched(from: settled, to: language)
        }
    }

    // MARK: Who transcribes it

    /// Who can transcribe a meeting side: this Mac's models (Parakeet English, Parakeet "other languages", Whisper
    /// Hinglish), or a cloud with a key.
    public enum Engine: String, Hashable, Sendable {
        case english, otherLanguages, hinglish, sarvam, openai

        public var display: String {
            switch self {
            case .english: return "English on this Mac"
            case .otherLanguages: return "other languages on this Mac"
            case .hinglish: return "Hinglish on this Mac"
            case .sarvam: return "Sarvam"
            case .openai: return "OpenAI"
            }
        }

        /// Whether it writes down `language` (a base code).
        public func handles(_ language: String) -> Bool {
            switch self {
            case .english: return language == "en"
            case .otherLanguages: return MeetingLanguage.europeanLanguages.contains(language)
            case .hinglish: return language == "hi" || language == "en"
            case .sarvam: return MeetingLanguage.sarvamLanguages.contains(language)
            case .openai: return true
            }
        }
    }

    /// What's on hand to switch to.
    public struct Available: Sendable, Equatable {
        public var sarvam: Bool
        public var openai: Bool
        public var multilingual: Bool
        public var hinglish: Bool

        public init(sarvam: Bool, openai: Bool, multilingual: Bool, hinglish: Bool) {
            self.sarvam = sarvam
            self.openai = openai
            self.multilingual = multilingual
            self.hinglish = hinglish
        }
    }

    /// Who should transcribe a side that speaks `language` now that `current` is: nil when `current` handles it, or
    /// nothing on hand does. Indian languages go to Sarvam, else Hinglish on this Mac for Hindi; European ones to the
    /// "other languages" model on this Mac; anything else, or with none of those, to OpenAI.
    public static func engine(for language: String, current: Engine, available: Available) -> Engine? {
        let language = base(language)
        guard !current.handles(language) else { return nil }
        if sarvamLanguages.contains(language), language != "en" {
            if available.sarvam { return .sarvam }
            if language == "hi", available.hinglish { return .hinglish }
        }
        if europeanLanguages.contains(language), available.multilingual { return .otherLanguages }
        if language == "en" {
            // English after another language: the model that has it.
            if available.multilingual { return .otherLanguages }
            if available.sarvam { return .sarvam }
        }
        return available.openai ? .openai : nil
    }
}
