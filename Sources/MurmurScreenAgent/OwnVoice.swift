// Live speaks its answers, and its microphone is open while it does. Through speakers it hears itself: this tells what
// was Murmur's own voice from what you said over it. Portable, and tested as such.

import Foundation

public struct OwnVoice: Sendable {
    private struct Span {
        var words: Set<String>
        /// The words in order, with a space around each; and how each part of a sentence begins.
        var text: String
        var openings: Set<String>
        var from: Double
        var to: Double?
        var aloud: Bool
    }

    /// Seconds after the last sound that still belong to it: the room, and the way through the speakers.
    static let echo = 0.5
    private var spans: [Span] = []

    public init() {}

    /// Murmur is talking now, where the microphone hears it.
    public var speaking: Bool { spans.last.map { $0.to == nil && $0.aloud } ?? false }

    /// Murmur starts to say `text`, `at` seconds into what the microphone has recorded. `aloud`: through speakers. On
    /// headphones the microphone shouldn't hear it, so only its own words count as its own; a Bluetooth speaker is
    /// taken for headphones, and it does hear that.
    public mutating func began(_ text: String, at: Double, aloud: Bool = true) {
        ended(at: at)
        let words = Self.words(text)
        let openings = text.split { ".!?…।,;:—\n".contains($0) }.compactMap { Self.words(String($0)).first }
        spans.append(Span(words: Set(words), text: " " + words.joined(separator: " ") + " ", openings: Set(openings),
                          from: at, to: nil, aloud: aloud))
        if spans.count > 6 { spans.removeFirst() }
    }

    public mutating func ended(at: Double) {
        if let last = spans.indices.last, spans[last].to == nil { spans[last].to = max(at, spans[last].from) }
    }

    /// A new connection counts from zero again, `seconds` into the old one.
    public mutating func clockRestarted(after seconds: Double) {
        for i in spans.indices {
            spans[i].from -= seconds
            spans[i].to = spans[i].to.map { $0 - seconds }
        }
    }

    /// Whether a sentence heard from `from` to `to` has Murmur's own voice in it. Nil: the times aren't known, and
    /// only a sentence that ends while Murmur talks, or right after, can be judged.
    public func covers(from: Double?, to: Double) -> Bool {
        let from = from ?? to - 1
        return spans.contains { $0.aloud && from < ($0.to ?? .infinity) + Self.echo && to > $0.from }
    }

    /// Whether Murmur's voice was in the user's ears only, as far as is known, and yet that's what was heard.
    public func leaked(_ heard: String, from: Double?, to: Double) -> Bool {
        let from = from ?? to - 1
        return Self.words(heard).count >= 3 && isEcho(heard)
            && spans.contains { !$0.aloud && from < ($0.to ?? .infinity) + 1 && to > $0.from }
    }

    /// Whether what was heard is what Murmur was saying: most of its words are in it, and in that order (a long answer
    /// has most little words somewhere). (Speech heard in another
    /// alphabet doesn't match; whoever takes a sentence for the user's goes by the voice as well.)
    public func isEcho(_ heard: String) -> Bool {
        let words = Self.words(heard)
        guard !words.isEmpty, !spans.isEmpty else { return false }
        return spans.suffix(3).contains { span in
            guard words.count > 3 else { return span.text.contains(" " + words.joined(separator: " ") + " ") }
            let pairs = zip(words, words.dropFirst()).filter { span.text.contains(" \($0) \($1) ") }.count
            return Double(words.filter(span.words.contains).count) >= 0.6 * Double(words.count) && Double(pairs) >= 0.4 * Double(words.count - 1)
        }
    }

    /// Whether someone said over Murmur's voice that it should be quiet: "stop", "ruko", "bas", or its name, which it
    /// wasn't saying itself.
    public func asksForQuiet(_ heard: String) -> Bool {
        let words = Self.words(heard), asked = words.filter(Self.quiet.contains)
        guard let own = spans.last, !asked.isEmpty else { return !asked.isEmpty }
        if asked.contains(where: { !own.words.contains($0) }) { return true }
        // The answer has the word too: alone, it's yours, unless a part of the answer begins with it.
        return asked.count == words.count && !own.openings.contains(words[0])
    }

    private static let quiet: Set<String> = ["stop", "ruko", "ruk", "bas", "chup", "quiet", "enough", "wait", "murmur", "shh",
                                             "रुको", "रुक", "रुकिए", "बस", "चुप", "स्टॉप", "स्टाप", "वेट", "मरमर", "मर्मर"]

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber || $0.unicodeScalars.contains { $0.properties.generalCategory == .nonspacingMark || $0.properties.generalCategory == .spacingMark }) }
            .map(String.init)
    }
}
