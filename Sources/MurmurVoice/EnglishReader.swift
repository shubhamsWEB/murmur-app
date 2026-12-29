// English text to the sounds the voice knows: a dictionary, rules for what isn't in it, and a small network that guesses
// the rest (names). After text.rs and reader.rs of SVARANVA-1 (Abhitodan), which follow misaki (hexgrad); both
// Apache-2.0, see scripts/licenses/voice. A grammar tagger would say how "record" is used; here the word before it does.

import Foundation

final class EnglishReader {
    private static let vowels = Set("AIOQWYaiuæɑɒɔəɛɜɪʊʌᵻ"), consonants = Set("bdfhjklmnpstvwzðŋɡɹɾʃʒʤʧθ")
    private static let pauses = Set(";:,.!?—…"), silent = Set("',-._/:")
    /// In capitals these are letters, although the dictionary also has a word for them.
    private static let letters = " AA COO ER ETA GI ID "
    private static let titles = " Mr. Mrs. Ms. Dr. St. Jr. Sr. Prof. Gen. Rep. Sen. Gov. Lt. Col. Capt. Sgt. Mt. Ft. Rev. vs. Jan. Feb. Aug. Sept. Oct. Nov. Dec. Inc. Ltd. Co. Corp. Bros. "
    private static let clipped = " 't 'm 'll 's 're 've 'd 'em 'til 'tis 'twas "
    private static let beforeVerb = " to will would can could should may might must shall do does did not don't doesn't didn't can't couldn't won't wouldn't let's please "
    private static let subjects = [" i you we they ", " he she it who which that there "]
    private static let beforeNoun = " the a an this that these those my your his its our their of in on for with from at no some any each every another first second last new "
    private static let beforeParticiple = " have has had having was were been be is are being i've you've we've they've "
    private static let beforeThatOne = " of in on for with from at by to after before than like about do did does "
    private static let starts = " the a an this that these those it he she they we you i his her its their our my in on at for from with as by of to but and or so if when while although though however after before since then there most some many no not "
    private static let numbered = " war part act chapter volume phase type title class elizabeth charles james george henry "

    /// Names Murmur says often that no dictionary of American English has.
    private static let ours = [
        "sarvam": "sˈɑɹvəm", "bulbul": "bˈʊlbʊl", "copico": "kˈOpɪkO", "koramangala": "kˌɔɹəmˈʌŋɡələ", "indiranagar": "ˌɪndɪɹənˈʌɡəɹ",
        "bengaluru": "bˈɛŋɡəlˌuɹu", "shubham": "ʃˈʊbəm", "priya": "pɹˈijɑ", "zomato": "zəmˈɑTO", "swiggy": "swˈɪɡi", "aadhaar": "ˈɑdhɑɹ",
        "rupay": "ɹˈupˌA", "paytm": "pˈAtˌiˌɛm", "razorpay": "ɹˈAzəɹpˌA", "crore": "kɹˈɔɹ", "crores": "kɹˈɔɹz", "lakh": "lˈæk", "lakhs": "lˈæks",
    ]

    /// What follows a word decides how "the", "to" and "a" sound.
    private enum Next { case pause, vowel, consonant }

    private struct Token {
        var text: String
        var sounds: String?  // known already: a mark, or a pronunciation that was given
        var space = false
    }

    private let dictionary: WordList, more: WordList
    private let guess: Network, alphabet: [Character: Int], sounds: [Character], plain: [Character: String]
    private var guessed: [String: String] = [:]

    /// The files as they come: two lists of words (unpacked), the guessing network and its letters.
    init(english: Data, more: Data, guess: Data, letters: Data) throws {
        dictionary = WordList(english)
        self.more = WordList(more)
        self.guess = try Network(guess)
        guard let table = try JSONSerialization.jsonObject(with: letters) as? [String: Any],
              let alphabet = table["letters"] as? String, let sounds = table["sounds"] as? String else { throw SpeakingError.file("guess.json") }
        self.alphabet = Dictionary(zip(alphabet, 1...).map { ($0, $1) }.dropFirst(), uniquingKeysWith: { a, _ in a })
        self.sounds = Array(sounds)
        plain = Dictionary((table["plain"] as? [String: String] ?? [:]).compactMap { k, v in k.first.map { ($0, v) } }, uniquingKeysWith: { a, _ in a })
    }

    /// The sounds of a text whose numbers and signs are words already. What can't be read (another script, a stray
    /// sign) is left out: a sentence with a hole in it is better than silence.
    func read(_ text: String) -> String {
        var tokens = self.tokens(Array(text))
        var next = Next.pause
        for i in tokens.indices.reversed() {
            if tokens[i].sounds == nil {
                let before = i > 0 && tokens[i - 1].space ? tokens[i - 1].text : ""
                tokens[i].sounds = word(tokens[i].text, before, i + 1 < tokens.count ? tokens[i + 1].text : "", next) ?? ""
            }
            if let sound = tokens[i].sounds.flatMap(Self.firstSound) { next = sound }
        }
        let said = tokens.map { ($0.sounds ?? "") + ($0.space ? " " : "") }.joined()
        return said.replacingOccurrences(of: "ɾ", with: "T").replacingOccurrences(of: "ʔ", with: "t")
            .replacingOccurrences(of: " +", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Words and marks

    private func tokens(_ text: [Character]) -> [Token] {
        let c = text.map { $0 == "‘" || $0 == "’" ? "'" : $0 }
        var found: [Token] = [], i = 0
        func blank(_ i: Int) -> Bool { i >= c.count || c[i].isWhitespace }
        while i < c.count {
            if blank(i) {
                if !found.isEmpty { found[found.count - 1].space = true }
                i += 1
            } else if let (word, sounds, length) = Self.link(c, i) {
                found.append(Token(text: word, sounds: sounds))
                i += length
            } else if let mark = mark(c, i, i) {
                found.append(Token(text: "", sounds: mark))
                i += 1
            } else {
                let start = i
                while !blank(i), i == start || (mark(c, start, i) == nil && Self.link(c, i) == nil) { i += 1 }
                found.append(Token(text: String(c[start..<i]), sounds: nil))
            }
        }
        return found
    }

    /// The sound of a mark, or nil when the character belongs to the word that began at `start`.
    private func mark(_ c: [Character], _ start: Int, _ i: Int) -> String? {
        func at(_ i: Int) -> Character? { c.indices.contains(i) ? c[i] : nil }
        func blank(_ i: Int) -> Bool { at(i)?.isWhitespace ?? true }
        func digit(_ i: Int) -> Bool { at(i).map(Self.isDigit) ?? false }
        func wordy(_ i: Int) -> Bool { at(i).map { $0.isLetter || $0.isNumber } ?? false }
        let opens = i == 0 || c[i - 1].isWhitespace || "([{\"“—".contains(c[i - 1])
        switch c[i] {
        case ";", "!", "?", "—", "…", "“", "”": return String(c[i])
        case "–": return "—"
        case "\"":
            // The number of marks before it tells which one it is in ` " this " , `.
            let second = !wordy(i + 1) && c[..<i].filter { $0 == "\"" }.count % 2 == 1
            return opens && !second ? "“" : "”"
        case "(", "[", "{": return "("
        case ")", "]", "}": return ")"
        case ",", ":": return i > start && digit(i - 1) && digit(i + 1) ? nil : String(c[i])
        case "-":
            if i > 0, c[i - 1] == "-" { return "" }
            return opens && blank(i + 1) || at(i + 1) == "-" ? "—" : nil
        case "'":
            guard opens || !wordy(i + 1) else { return nil }
            return Self.clipped.contains(" \(String(c[i...].prefix { $0.isLetter || $0 == "'" })) ") ? nil : ""
        case ".":
            if c[(i + 1)...].prefix(while: { !$0.isWhitespace }).contains(where: { $0.isLetter || $0.isNumber }) { return nil }
            let word = String(c[start...i])
            let short = Self.titles.contains(" \(word) ") && find(word, reliable: true) != nil || Self.initials(word) || Self.firstName(word, c[(i + 1)...])
            return short && i > start ? nil : "."
        default: return nil
        }
    }

    // MARK: One word

    /// A word that isn't in the dictionary as a whole is read in parts, the longest known end first.
    private func word(_ word: String, _ before: String, _ after: String, _ following: Next) -> String? {
        let parts = Self.split(word)
        var said = [String?](repeating: nil, count: parts.count), next = following, left = 0, right = parts.count
        while left < right {
            if let known = knownWord(parts[left..<right].joined(), before, after, next) {
                next = Self.firstSound(known) ?? next
                for i in left..<right { said[i] = "" }
                said[left] = known
                (right, left) = (left, 0)
            } else if left + 1 < right {
                left += 1
            } else {
                right -= 1
                left = 0
                let part = parts[right]
                if part.allSatisfy({ Self.silent.contains($0) }) {
                    said[right] = ""
                } else if part.first?.isLetter == true {
                    let owner = part.hasSuffix("'s") ? String(part.dropLast(2)) : nil
                    said[right] = unknown(owner ?? part).map { owner == nil ? $0 : Self.addS($0) }
                    if let sound = said[right].flatMap({ $0 }).flatMap(Self.firstSound) { next = sound }
                }
            }
        }
        var whole = said.map { $0 ?? "" }
        let kinds = Set(word.filter { !Self.silent.contains($0) }.map { $0.isLetter ? 0 : Self.isDigit($0) ? 1 : 2 })
        if kinds.count > 1 || word.contains("/") || word.contains(":") { return whole.filter { !$0.isEmpty }.joined(separator: " ") }
        // A word made of words has one main stress.
        var voiced = whole.indices.filter { !whole[$0].isEmpty }.map { i in
            (main: whole[i].contains("ˈ"), weight: whole[i].reduce(0) { $0 + ("AIOQWYʤʧ".contains($1) ? 2 : 1) }, place: i)
        }
        var weaker: [Int] = []
        if voiced.count == 2, parts[voiced[0].place].count == 1 {
            weaker = [voiced[1].place]
        } else if voiced.count >= 2, voiced.filter(\.main).count > (voiced.count + 1) / 2 {
            voiced.sort { ($0.main ? 1 : 0, $0.weight, $0.place) < ($1.main ? 1 : 0, $1.weight, $1.place) }
            weaker = voiced[..<(voiced.count / 2)].map(\.place)
        }
        for i in weaker { whole[i] = Self.stress(whole[i], -0.5) }
        return whole.joined()
    }

    private func knownWord(_ word: String, _ before: String, _ after: String, _ next: Next) -> String? {
        let force: Float? = word == word.lowercased() ? nil : word == word.uppercased() ? 2 : 0.5
        return special(word, before, after, next) ?? regular(word, force, before, next)
    }

    private func special(_ word: String, _ before: String, _ after: String, _ next: Next) -> String? {
        switch word {
        case "a": return "ɐ"
        case "A" where before.first?.isUppercase != true && next != .pause: return "ɐ"  // but "Vitamin A"
        case "am" where next != .pause: return "ɐm"
        case "an", "An", "AN": return "ɐn"
        case "I" where !Self.follows(before, Self.numbered): return "ˌI"
        case "to" where next != .pause, "To" where next != .pause, "TO" where next != .pause: return next == .vowel ? "tʊ" : "tə"
        case "in", "In", "IN": return next == .pause ? "ˈɪn" : "ɪn"
        case "the", "The", "THE": return next == .vowel ? "ði" : "ðə"
        case "vs", "vs.": return lookup("versus", nil, before, next)
        case "used", "Used", "USED": return after == "to" && Self.subjects.contains { Self.follows(before, $0) } ? "jˈust" : "jˈuzd"
        case "That": return "ðˈæt"
        case "that" where Self.follows(before, Self.beforeThatOne): return "ðˈæt"
        case "US", "IT": return spell(word)
        case "WHO" where before == "the": return spell(word)
        default: return Self.initials(word) ? spell(word) : nil
        }
    }

    private func regular(_ word: String, _ force: Float?, _ before: String, _ next: Next) -> String? {
        let lower = word.lowercased(), upper = word == word.uppercased(), tail = String(word.dropFirst())
        let plain = word.count > 1 && word != lower && word.allSatisfy { $0.isLetter || $0 == "'" } && find(word, reliable: true) == nil && find(word, reliable: false) == nil
            && (upper && word.count > 7 || tail == tail.lowercased())
        let word = plain && (known(lower) || ending(lower, force, before, next) != nil) ? lower : word
        if known(word) { return lookup(word, force, before, next) }
        if word.hasSuffix("s'"), known(word.dropLast(2) + "'s") { return lookup(word.dropLast(2) + "'s", force, before, next) }
        if word.hasSuffix("'"), known(String(word.dropLast())) { return lookup(String(word.dropLast()), force, before, next) }
        return ending(word, force, before, next)
    }

    /// Words that aren't in the dictionary, but would be without -s, -ed or -ing.
    private func ending(_ word: String, _ force: Float?, _ before: String, _ next: Next) -> String? {
        let n = word.count
        func cut(_ end: String, _ fits: (String) -> Bool = { _ in true }, _ add: String = "") -> String? {
            guard word.hasSuffix(end) else { return nil }
            let stem = String(word.dropLast(end.count))
            return fits(stem) && known(stem + add) ? stem + add : nil
        }
        if n > 2, word.hasSuffix("s"), let stem = cut("s", { !$0.hasSuffix("s") }) ?? cut("'s") ?? cut("es", { n > 4 && !$0.hasSuffix("i") }) ?? cut("ies", { _ in n > 4 }, "y") {
            return lookup(stem, force, before, next).map(Self.addS)
        }
        if n > 3, word.hasSuffix("d"), let stem = cut("d", { !$0.hasSuffix("d") }) ?? cut("ed", { n > 4 && !$0.hasSuffix("e") }) {
            return lookup(stem, force, before, next).map(Self.addEd)
        }
        guard n > 4, word.hasSuffix("ing") else { return nil }
        let root = String(word.dropLast(3)), end = Array(root.suffix(2))
        let doubled = n > 5 && end.count == 2 && (end[0] == end[1] && "bcdgklmnprstvxz".contains(end[1]) || end[1] == "k" && end[0] == "c")
        let stem = (n > 5 && known(root) ? root : nil) ?? (known(root + "e") ? root + "e" : nil) ?? (doubled && known(String(root.dropLast())) ? String(root.dropLast()) : nil)
        return stem.flatMap { lookup($0, force ?? 0.5, before, next) }.map(Self.addIng)
    }

    /// A word that's in no dictionary: Murmur's own names, the longer list of names, two words in one, or a guess.
    private func unknown(_ word: String) -> String? {
        let lower = word.lowercased()
        if let said = Self.ours[lower] ?? more.line(lower) { return said }
        if let both = Self.twoWords(word) { return both.map { read($0) }.joined() }
        if let said = guessed[word] { return said }
        guard let said = try? sound(word) else { return nil }
        if guessed.count > 2_000 { guessed = [:] }
        guessed[word] = said
        return said
    }

    private func sound(_ word: String) throws -> String? {
        var ids: [Int] = []
        for letter in word.lowercased() {
            for p in plain[letter] ?? String(letter) {
                if let id = alphabet[p] { ids.append(id) } else if p.isLetter { return nil }  // another script
            }
        }
        guard !ids.isEmpty else { return nil }
        if word.first?.isUppercase == true { ids.insert(1, at: 0) }
        let places = try guess.run(["letters": Tensor([1, ids.count], ids)], ["places"])["places"]?.whole ?? []
        var said = "", last = 0
        for place in places {
            if place != 0, place != last { said.append(sounds[place - 1]) }
            last = place
        }
        return said.isEmpty ? nil : said
    }

    // MARK: The dictionary

    /// "word" also stands for "Word", and the other way round. `~` marks the less reliable half.
    private func find(_ word: String, reliable: Bool) -> String? {
        guard let first = word.first else { return nil }
        let rest = word.dropFirst()
        var forms = [word]
        if !rest.isEmpty, rest == Substring(rest.lowercased()) { forms.append(first.isLowercase ? first.uppercased() + rest : word.lowercased()) }
        for form in forms {
            guard let line = dictionary.line(form) else { continue }
            if reliable != line.hasPrefix("~") { return reliable ? line : String(line.dropFirst()) }
        }
        return nil
    }

    private func known(_ word: String) -> Bool {
        if find(word, reliable: true) != nil || find(word, reliable: false) != nil { return true }
        let rest = word.dropFirst()
        return !word.isEmpty && word.allSatisfy { $0.isASCII && $0.isLetter } && rest == Substring(rest.uppercased())
    }

    private func lookup(_ given: String, _ force: Float?, _ before: String, _ next: Next) -> String? {
        let capitals = given == given.uppercased() && find(given, reliable: true) == nil
        let word = capitals ? given.lowercased() : given
        if !Self.letters.contains(" \(word) "), let entry = find(word, reliable: true) ?? (capitals ? nil : find(word, reliable: false)),
           let said = Self.variant(entry, before, next) { return Self.stress(said, force) }
        return spell(word)
    }

    /// Letter by letter, with the stress on the last one.
    private func spell(_ word: String) -> String? {
        var all = ""
        for letter in word where letter.isLetter {
            guard let said = dictionary.line(letter.uppercased()) else { return nil }
            all += said
        }
        var said = Self.stress(all, 0)
        if let last = said.lastIndex(of: "ˌ") { said.replaceSubrange(last...last, with: "ˈ") }
        return said
    }

    // MARK: Rules

    static func isDigit(_ c: Character) -> Bool { c >= "0" && c <= "9" }

    /// `[word](/sounds/)`: the word, its sounds, and how many characters that takes.
    private static func link(_ c: [Character], _ i: Int) -> (String, String, Int)? {
        guard c[i] == "[", let middle = c[i...].firstIndex(of: "]"), middle + 2 < c.count, c[middle + 1] == "(", c[middle + 2] == "/",
              let end = c[(middle + 3)...].firstIndex(of: "/"), end + 1 < c.count, c[end + 1] == ")" else { return nil }
        return (String(c[(i + 1)..<middle]), String(c[(middle + 3)..<end]), end + 2 - i)
    }

    /// "U.S." and "e.g.", but not "end."
    private static func initials(_ word: String) -> Bool {
        word.trimmingCharacters(in: ["."]).contains(".") && word.allSatisfy { $0 == "." || $0.isLetter } && word.split(separator: ".").allSatisfy { $0.count < 3 }
    }

    /// "J." in "J. Smith", but not in "This is plan J. It is good."
    private static func firstName(_ word: String, _ after: ArraySlice<Character>) -> Bool {
        let next = String(after.drop { !$0.isLetter && !$0.isNumber }.prefix { $0.isLetter || $0 == "'" })
        return word.count == 2 && word.first?.isUppercase == true && !next.isEmpty && (next.first?.isLowercase == true || !follows(next, starts))
    }

    /// Runs of letters, digits, and single signs. "YouTube" is two words.
    private static func split(_ word: String) -> [String] {
        let c = Array(word)
        var parts: [String] = [], i = 0
        while i < c.count {
            let start = i
            i += 1
            if c[start].isLetter {
                while i < c.count, c[i].isLetter && !(c[i].isUppercase && c[i - 1].isLowercase) || c[i] == "'" && i + 1 < c.count && c[i + 1].isLetter { i += 1 }
            } else {
                while "-_'".contains(c[start]), i < c.count, c[i] == c[start] { i += 1 }
            }
            parts.append(String(c[start..<i]))
        }
        return parts
    }

    /// TogiNet, but not McDonald: the parts have three letters or more.
    private static func twoWords(_ word: String) -> [String]? {
        var parts: [String] = []
        for c in word {
            guard c.isASCII, c.isLetter else { return nil }
            if c.isUppercase { parts.append(String(c)) } else if parts.isEmpty { return nil } else { parts[parts.count - 1].append(c) }
        }
        return parts.count > 1 && parts.allSatisfy { $0.count > 2 } ? parts : nil
    }

    private static func follows(_ before: String, _ words: String) -> Bool { !before.isEmpty && words.contains(" \(before.lowercased()) ") }

    private static func firstSound(_ sounds: String) -> Next? {
        for c in sounds {
            if pauses.contains(c) { return .pause }
            if vowels.contains(c) { return .vowel }
            if consonants.contains(c) { return .consonant }
        }
        return nil
    }

    /// Which of several pronunciations fits after the word `before`.
    private static func variant(_ entry: String, _ before: String, _ next: Next) -> String? {
        guard entry.contains("=") else { return entry }
        var forms: [Substring: Substring] = [:]
        for form in entry.split(separator: "|") {
            if let cut = form.firstIndex(of: "=") { forms[form[..<cut]] = form[form.index(after: cut)...] }
        }
        let tags: [Substring] = next == .pause && forms["None"] != nil ? ["None"]
            : follows(before, beforeVerb) ? ["VERB"]
            : follows(before, beforeNoun) ? ["NOUN"]
            : follows(before, beforeParticiple) ? ["VBN"]
            : follows(before, subjects[0]) ? ["VBP", "VERB"]
            : follows(before, subjects[1]) ? ["VBD", "VERB"] : []
        let said = tags.lazy.compactMap { forms[$0] }.first ?? forms["DEFAULT"] ?? ""
        return said.isEmpty ? nil : String(said)
    }

    /// Strengthens or weakens the stress of a word: misaki's rules, by the same numbers.
    private static func stress(_ sounds: String, _ force: Float?) -> String {
        guard let force else { return sounds }
        let main = sounds.contains("ˈ"), side = sounds.contains("ˌ")
        if force < -1 { return sounds.filter { $0 != "ˈ" && $0 != "ˌ" } }
        if force == -1 || force <= 0 && main { return String(sounds.filter { $0 != "ˌ" }.map { $0 == "ˈ" ? "ˌ" : $0 }) }
        if !main, !side, force >= 0 {
            guard let vowel = sounds.firstIndex(where: { vowels.contains($0) }) else { return sounds }
            return sounds[..<vowel] + (force > 1 ? "ˈ" : "ˌ") + sounds[vowel...]
        }
        return !main && force >= 1 ? String(sounds.map { $0 == "ˌ" ? "ˈ" : $0 }) : sounds
    }

    private static func addS(_ stem: String) -> String {
        guard let end = stem.last else { return stem }
        return stem + ("ptkfθ".contains(end) ? "s" : "szʃʒʧʤ".contains(end) ? "ᵻz" : "z")
    }

    /// A t between a vowel and an ending becomes a tap.
    private static func tapped(_ stem: String) -> String? {
        guard stem.last == "t", let before = stem.dropLast().last, "AIOWYiuæɑəɛɪɹʊʌ".contains(before) else { return nil }
        return stem.dropLast() + "ɾ"
    }

    private static func addEd(_ stem: String) -> String {
        switch stem.last {
        case .some(let c) where "pkfθʃsʧ".contains(c): return stem + "t"
        case "d": return stem + "ᵻd"
        case "t": return (tapped(stem) ?? stem) + "ᵻd"
        default: return stem + "d"
        }
    }

    private static func addIng(_ stem: String) -> String { (tapped(stem) ?? stem) + "ɪŋ" }
}

/// A long list of words and how they sound, one a line in order, looked up without taking it apart (it has 200,000).
struct WordList {
    private let bytes: [UInt8], lines: [Int]

    init(_ data: Data) {
        bytes = [UInt8](data)
        var found: [Int] = data.isEmpty ? [] : [0]
        for (i, b) in bytes.enumerated() where b == 0x0A && i + 1 < bytes.count { found.append(i + 1) }
        lines = found
    }

    var count: Int { lines.count }

    func line(_ word: String) -> String? {
        let key = Array(word.utf8)
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2, start = lines[middle]
            var i = 0, order = 0
            while true {
                let there = start + i < bytes.count ? bytes[start + i] : 0x0A
                let ends = there == 0x09 || there == 0x0A
                if i == key.count { order = ends ? 0 : 1; break }
                if ends { order = -1; break }
                if there != key[i] { order = there < key[i] ? -1 : 1; break }
                i += 1
            }
            if order == 0 {
                let from = min(start + i + 1, bytes.count)
                let to = bytes[from...].firstIndex(of: 0x0A) ?? bytes.count
                return String(decoding: bytes[from..<to], as: UTF8.self)
            }
            if order < 0 { low = middle + 1 } else { high = middle }
        }
        return nil
    }
}
