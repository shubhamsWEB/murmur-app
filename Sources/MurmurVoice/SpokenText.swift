// What Murmur says aloud of an answer, and in which language. An answer is written to be read: links, lists, bold and
// tables. All of it is said, as a person would read it out.

import Foundation

public enum SpokenText {
    /// Some five minutes: only an answer longer than this isn't said to its end. (It can be stopped at any time.)
    public static let longest = 4_500

    public struct Line: Equatable, Sendable {
        /// The words to say, without anything that's only for the eye.
        public let text: String
        /// "en", or an Indian language's code: "hi" also for Hindi in English letters.
        public let language: String
        /// More is on the screen than is said.
        public let shortened: Bool
    }

    /// The answer as it's said, or nil when there's nothing to say (only code or a picture).
    public static func line(for answer: String) -> Line? {
        let sentences = plain(answer)
        guard let first = sentences.first else { return nil }
        var said = first, taken = 1
        while taken < sentences.count, said.count + 1 + sentences[taken].count <= longest {
            said += " " + sentences[taken]
            taken += 1
        }
        var shortened = taken < sentences.count
        // One endless sentence: as far as a comma, or a word, before the limit.
        if said.count > longest {
            let cut = said.prefix(longest)
            let end = cut.lastIndex(where: { ",;:—".contains($0) }).flatMap { cut.distance(from: cut.startIndex, to: $0) > longest / 2 ? $0 : nil }
                ?? cut.lastIndex(of: " ") ?? cut.endIndex
            said = cut[..<end].trimmingCharacters(in: .whitespaces) + "."
            shortened = true
        }
        guard said.contains(where: \.isLetter) || said.contains(where: \.isNumber) else { return nil }
        // A question at the end is what the user has to answer: said even when what's before it is cut.
        if shortened, let question = sentences.last, question.hasSuffix("?"), question.count <= 160, !said.hasSuffix(question) { said += " " + question }
        return Line(text: said, language: language(of: said), shortened: shortened)
    }

    /// `text` in parts of whole sentences, each at most `most` characters: a voice service takes only so much at once.
    public static func parts(_ text: String, most: Int = 2_400) -> [String] {
        var out: [String] = []
        for sentence in sentences(text) {
            var rest = Substring(sentence)
            while rest.count > most {
                let cut = rest.prefix(most), end = cut.lastIndex(of: " ") ?? cut.endIndex
                out.append(String(cut[..<end]))
                rest = rest[end...].drop { $0 == " " }
            }
            if let last = out.last, last.count + 1 + rest.count <= most { out[out.count - 1] = last + " " + rest } else if !rest.isEmpty { out.append(String(rest)) }
        }
        return out
    }

    /// What was written on screen and what the task ended with, as one answer: neither twice.
    public static func together(_ written: String, _ ending: String) -> String {
        let a = plain(written).joined(separator: " ").lowercased(), b = plain(ending).joined(separator: " ").lowercased()
        if a.isEmpty || b.contains(a) { return ending }
        return b.isEmpty || a.contains(b) ? written : written + "\n" + ending
    }

    /// A table's rows as sentences: "Pixel 9: Price ₹64,999, Battery 4,700 mAh."
    static func tablesRead(_ text: String) -> String {
        var out: [String] = [], rows: [[String]] = []
        func read() {
            defer { rows = [] }
            func isRule(_ row: [String]) -> Bool { row.allSatisfy { !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } } }
            let headed = rows.count > 1 && isRule(rows[1]), head = headed ? rows[0] : []
            for row in rows.dropFirst(headed ? 2 : 0) where !isRule(row) {
                let named = row.enumerated().filter { !$0.element.isEmpty }
                guard let first = named.first else { continue }
                // Two columns need no names for them: "Monday: 24 degrees."
                let rest = named.dropFirst().map { i, cell in row.count > 2 && i < head.count && !head[i].isEmpty ? head[i] + " " + cell : cell }
                out.append(rest.isEmpty ? first.element : first.element + ": " + rest.joined(separator: ", "))
            }
        }
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|"), t.count > 1 {
                rows.append(t.dropFirst().split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) })
                if t.hasSuffix("|") { rows[rows.count - 1].removeLast() }
            } else {
                read()
                out.append(line)
            }
        }
        read()
        return out.joined(separator: "\n")
    }

    /// The answer's sentences without Markdown, code, pictures and web addresses.
    static func plain(_ answer: String) -> [String] {
        var t = answer.replacingOccurrences(of: "\r\n", with: "\n")
        for (sign, name) in keys where t.contains(sign) { t = t.replacingOccurrences(of: String(sign), with: " \(name) ") }
        t = code.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "\n")
        t = tablesRead(t)
        for (pattern, with) in marks { t = pattern.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: with) }
        t = String(String.UnicodeScalarView(t.unicodeScalars.filter { !isPicture($0) }))
        var out: [String] = []
        for raw in t.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #" (?=[.,!?;:](?:\s|$))"#, with: "", options: .regularExpression)
            guard line.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            // A line of a list or a heading ends there, also without a full stop.
            let ended = ".!?…।:;,".contains(line.last!) ? line : line + "."
            out += Self.sentences(ended.hasSuffix(":") || ended.hasSuffix(";") ? ended.dropLast() + "." : ended)
        }
        return out
    }

    /// Keys as they're drawn, by name: "⇧⌘Space" → "Shift Command Space".
    private static let keys: [(Character, String)] = [("⌘", "Command"), ("⇧", "Shift"), ("⌥", "Option"), ("⌃", "Control"), ("↩", "Return"), ("⎋", "Escape")]
    private static let code = try! NSRegularExpression(pattern: #"(?s)```.*?(?:```|$)"#)
    private static let marks: [(NSRegularExpression, String)] = [
        (#"!\[[^\]]*\]\([^)]*\)"#, ""),                        // a picture
        (#"\[([^\]]+)\]\((?:https?:|mailto:)[^)]*\)"#, "$1"),  // a link: its words
        (#"\bhttps?://(?:www\.)?([^\s/)\]>,]+)[^\s)\]>,]*"#, "$1"),  // an address: whose it is
        (#"(?m)^\s*(?:#{1,6}|>|[-*+•]|\d{1,2}[.)])\s+"#, ""),  // a heading, a quote, a list
        (#"(?m)^\s*\[[ xX]\]\s*"#, ""),
        (#"(\*\*|__|~~|`)(.+?)\1"#, "$2"),
        (#"(?<![\w*])\*(\S(?:.*?\S)?)\*(?![\w*])"#, "$1"),
        (#"(?m)^\s*(?:[-*_]\s*){3,}$"#, ""),
        (#"<[^<>\n]{1,80}>"#, ""),
        (#"\bEsc\b"#, "Escape"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    private static func isPicture(_ c: Unicode.Scalar) -> Bool {
        c.properties.isEmojiPresentation || (0x1F000...0x1FAFF).contains(c.value) || (0x2600...0x27BF).contains(c.value) || c.value == 0xFE0F
    }

    static func sentences(_ text: String) -> [String] {
        var out: [String] = [], start = text.startIndex, i = text.startIndex
        while i < text.endIndex {
            let after = text.index(after: i)
            if ".!?…।".contains(text[i]), after < text.endIndex, text[after].isWhitespace {
                let word = text[start..<i].split(separator: " ").last.map { $0.lowercased() } ?? ""
                let short = ["dr", "mr", "mrs", "ms", "st", "vs", "e.g", "i.e", "no", "rs", "approx", "prof", "pvt"].contains(word) || (text[i] == "." && word.count == 1)
                    || (text[i] == "." && text[after...].first { !$0.isWhitespace }?.isLowercase == true)  // "at 4 p.m. today"
                if !short {
                    out.append(text[start...i].trimmingCharacters(in: .whitespaces))
                    start = after
                }
            }
            i = after
        }
        let rest = text[start...].trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { out.append(rest) }
        return out
    }

    // MARK: Language

    /// The language of a text by its letters; Hindi in English letters ("kya main bhej doon?") by its words.
    public static func language(of text: String) -> String {
        var counts: [String: Int] = [:], latin = 0
        for c in text.unicodeScalars {
            if let script = scripts.first(where: { $0.0.contains(c.value) }) { counts[script.1, default: 0] += 1 }
            else if c.isASCII, c.properties.isAlphabetic { latin += 1 }
        }
        // A few words in an Indian script make it that language: the English voice can't say them at all.
        if let most = counts.max(by: { $0.value < $1.value }), most.value >= 3 || most.value > latin { return most.key }
        return isHinglish(text) ? "hi" : "en"
    }

    private static let scripts: [(ClosedRange<UInt32>, String)] = [
        (0x0900...0x097F, "hi"), (0x0980...0x09FF, "bn"), (0x0A00...0x0A7F, "pa"), (0x0A80...0x0AFF, "gu"), (0x0B00...0x0B7F, "od"),
        (0x0B80...0x0BFF, "ta"), (0x0C00...0x0C7F, "te"), (0x0C80...0x0CFF, "kn"), (0x0D00...0x0D7F, "ml"),
    ]

    static func isHinglish(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard !words.isEmpty else { return false }
        let sure = words.filter { hindi.contains($0) }, maybe = words.filter { alsoEnglish.contains($0) }
        // "Bahut" in an English sentence is one word; Hindi has little words everywhere.
        return Set(sure).count >= 2 && Double(sure.count + maybe.count) >= 0.2 * Double(words.count) || sure.count == 1 && Double(sure.count + maybe.count) >= 0.5 * Double(words.count)
    }

    private static let hindi: Set<String> = Set("""
        hai hain hoon hun nahi nahin kya kyun kyu kyon kaise kaisa kaisi kahan kab kaun kitna kitne kitni aap aapka aapki aapke aapko aapne mera meri mere mujhe maine hum humein \
        hamara hamari hamare tum tumhara tumhari tumhe unka unki uska uski uske usko isko iska iski yeh ye woh wo raha rahi rahe tha thi kar karo karna karke karein kariye karta karti kiya kijiye \
        diya diye dijiye gaya gayi gaye liya liye lijiye hua hui hue hoga hogi honge sakta sakti sakte chahiye bhi abhi phir fir aur lekin magar kyunki agar toh bahut thoda zyada jaldi kuch koi \
        sab sabhi apna apni apne bhej bheja bhejna bheju dekh dekho dekha dikha batao bata bataiye bolo bol suno ruko chalo theek thik accha acha achha haan ji baje kal aaj parso naya nayi purana mein \
        pe par ko ka ki ke se ne wala wali wale khol kholo band chalu badhun doon dun lagta matlab samajh pehle baad saath andar bahar upar neeche yahan wahan
        """.split { $0.isWhitespace }.map(String.init)).subtracting(alsoEnglish)
    /// Hindi words that are English ones too: they count only beside sure ones.
    private static let alsoEnglish: Set<String> = ["main", "to", "ho", "do", "me", "par", "pe", "ne", "se", "ka", "ki", "ke", "ko", "ye", "wo", "fir", "hue", "hum", "band", "bat", "ji", "sab", "tum", "kab", "dun", "bol", "bata", "the", "hi", "are", "din", "log", "so"]
}
