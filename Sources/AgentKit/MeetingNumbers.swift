import Foundation

/// Numbers said in a meeting, written as people write them, in Hindi and English and with nothing to set: digits read
/// out ("छह डबल सात नौ" → "6779", "nine eight double four" → "9844"), amounts ("ढाई लाख" → "2,50,000", "पच्चीस" → "25",
/// "दस प्रतिशत" → "10%"), times ("साढ़े तीन बजे" → "3:30 बजे"), then English as dictation writes it (`SpokenNumbers`).
///
/// Left as words: one small number in a sentence ("एक आदमी", "two kids"), and pairs that are a guess ("दो तीन लोग"). "do",
/// "so" and "bees" are English words too, so Hindi in English letters needs more than one of them to count.
public enum MeetingNumbers {
    public static func write(_ text: String) -> String {
        var words = split(asciiDigits(text))
        readOut(&words, hindi)
        readOut(&words, english)
        readOut(&words, roman)
        amounts(&words)
        let joined = words.filter { !$0.gone }.map { $0.space + $0.text }.joined()
        return SpokenNumbers.digits(joined)
    }

    // MARK: Words

    private struct Word {
        var space: String
        var text: String
        var gone = false
        let bare: String

        init(space: String, text: String) {
            self.space = space
            self.text = text
            bare = MeetingNumbers.bare(text)
        }

        /// What follows the word itself: a comma, a full stop, "।".
        var tail: String { String(text.reversed().prefix { !$0.isLetter && !$0.isNumber && $0 != "%" }.reversed()) }
        var head: String { String(text.prefix { !$0.isLetter && !$0.isNumber }) }
        var ends: Bool { !tail.isEmpty }
        var endsSentence: Bool { tail.contains { ".।?!".contains($0) } }
    }

    private static let edges = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespaces)

    /// A word as compared: lower case, no punctuation round it, and one spelling for "ज़"/"ज" and "ँ"/"ं".
    private static func bare(_ text: String) -> String {
        let folded = text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars.filter { $0.value != 0x093C }
            .map { $0.value == 0x0901 ? Unicode.Scalar(0x0902)! : $0 }
        return String(String.UnicodeScalarView(folded)).trimmingCharacters(in: edges)
    }

    private static func split(_ text: String) -> [Word] {
        var words: [Word] = []
        var space = "", word = ""
        for ch in text {
            if ch.isWhitespace {
                if !word.isEmpty { words.append(Word(space: space, text: word)); space = ""; word = "" }
                space.append(ch)
            } else {
                word.append(ch)
            }
        }
        if !word.isEmpty { words.append(Word(space: space, text: word)) }
        return words
    }

    /// "७९७" → "797", in any Indian script.
    private static func asciiDigits(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { !$0.isASCII && $0.properties.generalCategory == .decimalNumber }) else { return text }
        return String(text.map { ch in
            guard let value = ch.wholeNumberValue, !ch.isASCII, ch.unicodeScalars.first?.properties.generalCategory == .decimalNumber
            else { return ch }
            return Character(String(value))
        })
    }

    // MARK: Digits read out

    private static let repeats: [String: Int] = ["double": 2, "triple": 3, "डबल": 2, "ट्रिपल": 3]
    private static let english: [String: Int] = ["zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
                                                  "seven": 7, "eight": 8, "nine": 9]
    private static let roman: [String: Int] = [
        "zero": 0, "shunya": 0, "ek": 1, "do": 2, "teen": 3, "char": 4, "chaar": 4, "paanch": 5, "panch": 5, "che": 6,
        "chhe": 6, "chhah": 6, "saat": 7, "aath": 8, "nau": 9,
    ]
    /// Hindi, and English said in a Hindi sentence ("ज़ीरो सिक्स एट").
    private static let hindi: [String: Int] = folded([
        "शून्य": 0, "ज़ीरो": 0, "एक": 1, "दो": 2, "तीन": 3, "चार": 4, "पांच": 5, "पाँच": 5, "छह": 6, "छः": 6, "छ": 6,
        "छे": 6, "सात": 7, "आठ": 8, "नौ": 9, "वन": 1, "टू": 2, "थ्री": 3, "फोर": 4, "फाइव": 5, "सिक्स": 6, "सेवन": 7,
        "एट": 8, "नाइन": 9,
    ])

    private static func folded(_ table: [String: Int]) -> [String: Int] {
        Dictionary(table.map { (bare($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    /// A stretch of single digits: three or more, or a "double", or the whole of what was said. Written together, as
    /// a phone number or code is; a list with a pause after each ("एक, एक, तीन") stays a list.
    private static func readOut(_ words: inout [Word], _ digits: [String: Int]) {
        func one(_ w: Word) -> Bool { digits[w.bare] != nil || (w.bare.count == 1 && w.bare.first!.isASCII && w.bare.first!.isNumber) }
        var i = 0
        while i < words.count {
            var groups: [(range: Range<Int>, digits: String)] = []
            var j = i, start = i, made = "", spoken = 0, repeated = false
            while j < words.count, !words[j].gone {
                let word = words[j]
                if let times = repeats[word.bare], j + 1 < words.count, one(words[j + 1]), !word.ends {
                    let next = words[j + 1]
                    made += String(repeating: String(digits[next.bare] ?? Int(next.bare)!), count: times)
                    repeated = true
                    spoken += 1
                    j += 2
                } else if one(word) {
                    if digits[word.bare] != nil { spoken += 1 }
                    made += String(digits[word.bare] ?? Int(word.bare)!)
                    j += 1
                } else {
                    break
                }
                if words[j - 1].ends {
                    groups.append((start..<j, made))
                    start = j
                    made = ""
                    if words[j - 1].endsSentence { break }
                }
            }
            if !made.isEmpty { groups.append((start..<j, made)) }
            guard j > i else { i += 1; continue }
            let count = groups.reduce(0) { $0 + $1.digits.count }
            // Part of a bigger number ("twenty one", "दो लाख"): not digits read out.
            let before = i > 0 && !words[i - 1].ends ? words[i - 1].bare : ""
            let after = j < words.count && !words[j - 1].ends ? words[j].bare : ""
            let bigger = SpokenNumbers.tens[before] != nil || SpokenNumbers.scales[before] != nil || SpokenNumbers.scales[after] != nil
                || scales[before] != nil || scales[after] != nil || after == "point" || before == "point"
            let whole = i == 0 && j == words.count
            guard spoken > 0, !bigger, count >= 3 || repeated || (whole && count >= 1) else { i = j; continue }
            if groups.allSatisfy({ $0.digits.count == 1 }) || groups.count == 1 {
                for group in groups { put(group.digits, over: group.range, in: &words) }
            } else {
                put(groups.map(\.digits).joined(), over: i..<j, in: &words)
            }
            i = j
        }
    }

    private static func put(_ text: String, over range: Range<Int>, in words: inout [Word]) {
        let tail = words[range.upperBound - 1].tail
        words[range.lowerBound].text = words[range.lowerBound].head + text + tail
        for k in range.dropFirst() { words[k].gone = true }
    }

    // MARK: Amounts in Hindi

    private static let scales: [String: Double] = {
        let table: [String: Double] = ["सौ": 100, "हज़ार": 1e3, "लाख": 1e5, "करोड़": 1e7, "अरब": 1e9, "sau": 100, "hazaar": 1e3,
                                       "hazar": 1e3, "hajar": 1e3, "lakh": 1e5, "karod": 1e7, "crore": 1e7]
        return Dictionary(table.map { (bare($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    }()

    /// 10 to 99, each a word of its own in Hindi; several are spelled more than one way.
    private static let counted: [String: Int] = {
        let rows: [(Int, String)] = [
            (10, "दस"), (11, "ग्यारह"), (12, "बारह"), (13, "तेरह"), (14, "चौदह"), (15, "पंद्रह पन्द्रह"), (16, "सोलह"), (17, "सत्रह"),
            (18, "अठारह अट्ठारह"), (19, "उन्नीस"), (20, "बीस"), (21, "इक्कीस"), (22, "बाईस बाइस"), (23, "तेईस तेइस"), (24, "चौबीस"),
            (25, "पच्चीस"), (26, "छब्बीस"), (27, "सत्ताईस सत्ताइस"), (28, "अट्ठाईस अट्ठाइस अठ्ठाईस"), (29, "उनतीस उन्तीस"), (30, "तीस"),
            (31, "इकतीस इकत्तीस"), (32, "बत्तीस"), (33, "तैंतीस तेतीस"), (34, "चौंतीस"), (35, "पैंतीस"), (36, "छत्तीस"), (37, "सैंतीस"),
            (38, "अड़तीस"), (39, "उनतालीस उनचालीस"), (40, "चालीस"), (41, "इकतालीस"), (42, "बयालीस"), (43, "तैंतालीस"), (44, "चवालीस चौवालीस"),
            (45, "पैंतालीस"), (46, "छियालीस"), (47, "सैंतालीस"), (48, "अड़तालीस"), (49, "उनचास"), (50, "पचास"), (51, "इक्यावन"),
            (52, "बावन"), (53, "तिरपन तिरेपन"), (54, "चौवन"), (55, "पचपन"), (56, "छप्पन"), (57, "सत्तावन"), (58, "अट्ठावन अठावन"),
            (59, "उनसठ"), (60, "साठ"), (61, "इकसठ"), (62, "बासठ"), (63, "तिरसठ तिरेसठ"), (64, "चौंसठ"), (65, "पैंसठ"), (66, "छियासठ"),
            (67, "सड़सठ"), (68, "अड़सठ"), (69, "उनहत्तर"), (70, "सत्तर"), (71, "इकहत्तर"), (72, "बहत्तर"), (73, "तिहत्तर"), (74, "चौहत्तर"),
            (75, "पचहत्तर"), (76, "छिहत्तर"), (77, "सतहत्तर"), (78, "अठहत्तर"), (79, "उनासी उन्यासी"), (80, "अस्सी"), (81, "इक्यासी"),
            (82, "बयासी"), (83, "तिरासी"), (84, "चौरासी"), (85, "पचासी"), (86, "छियासी"), (87, "सत्तासी"), (88, "अट्ठासी अठासी"),
            (89, "नवासी"), (90, "नब्बे"), (91, "इक्यानवे इक्यानबे"), (92, "बानवे बानबे"), (93, "तिरानवे तिरानबे"), (94, "चौरानवे चौरानबे"),
            (95, "पचानवे पचानबे पंचानवे"), (96, "छियानवे छियानबे"), (97, "सत्तानवे सत्तानबे"), (98, "अट्ठानवे अट्ठानबे अठानवे"),
            (99, "निन्यानवे निन्यानबे"),
            (11, "gyarah"), (12, "barah"), (13, "terah"), (14, "chaudah"), (15, "pandrah"), (16, "solah"), (25, "pachees pacchis"),
            (40, "chalis chaalis"), (50, "pachas pachaas"), (70, "sattar"), (90, "nabbe"),
        ]
        var table: [String: Int] = [:]
        for (value, spellings) in rows { for word in spellings.split(separator: " ") { table[bare(String(word))] = value } }
        return table
    }()
    /// In English letters these are English words too ("bees", "tees"): numbers only before "hazaar", "lakh"…
    private static let onlyBeforeScale: [String: Int] = ["das": 10, "bees": 20, "tees": 30, "saath": 60, "assi": 80]

    private static let half: [String: Double] = Dictionary(["डेढ़": 1.5, "ढाई": 2.5, "dedh": 1.5, "dhai": 2.5]
        .map { (bare($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    private static let quarter: [String: Double] = Dictionary(["सवा": 0.25, "साढ़े": 0.5, "पौने": -0.25, "saadhe": 0.5, "sadhe": 0.5]
        .map { (bare($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })

    private static let hour: Set<String> = ["बजे", "baje"]
    private static let percent: Set<String> = Set(["प्रतिशत", "परसेंट", "फीसदी", "फ़ीसदी", "percent", "pratishat"].map(bare))
    /// After one small number, these say it's a figure ("पांच रुपये", "दो किलो").
    private static let measures: Set<String> = Set(["रुपये", "रुपए", "रूपये", "रुपया", "रुपयों", "किलो", "मिनट", "घंटे", "घंटा",
                                                    "परसेंट", "किलोमीटर", "rupaye", "rupees", "baje"].map(bare)).union(hour).union(percent)

    private static func amounts(_ words: inout [Word]) {
        var i = 0
        while i < words.count {
            guard !words[i].gone, let read = amount(words, from: i) else { i += 1; continue }
            let next = read.end < words.count && !words[read.end - 1].ends ? words[read.end].bare : ""
            let previous = i > 0 ? words[i - 1].bare : ""
            let small = read.end - i == 1 && read.value < 10 && read.value == read.value.rounded()
            if small, !measures.contains(next), !["नंबर", "नम्बर", "number"].map(bare).contains(previous) { i = read.end; continue }
            var end = read.end
            var written = plain(read.value)
            if hour.contains(next), read.value < 13, read.value != read.value.rounded() {
                written = "\(Int(read.value)):" + String(format: "%02d", Int(((read.value - read.value.rounded(.down)) * 60).rounded()))
            } else if percent.contains(next) {
                written += "%"
                end += 1
            }
            put(written, over: i..<end, in: &words)
            i = end
        }
    }

    /// The Hindi number that begins at `start` ("दो लाख पचास हज़ार"), and where it ends; nil when none does.
    private static func amount(_ words: [Word], from start: Int) -> (value: Double, end: Int)? {
        func small(_ index: Int) -> Double? {
            guard index < words.count, !words[index].gone else { return nil }
            let word = words[index].bare
            let scaled = index + 1 < words.count && !words[index].ends && scales[words[index + 1].bare] != nil
            if let value = counted[word] ?? hindi[word] { return Double(value) }
            if scaled, let value = roman[word] ?? onlyBeforeScale[word] { return Double(value) }
            if scaled || index > start, let value = Double(word), value < 1000 { return value }
            return nil
        }
        var total = 0.0, end = start, last = Double.infinity, any = false, hindiWord = false
        while end < words.count, !words[end].gone {
            var part: Double, after: Int
            let word = words[end].bare
            if let value = half[word] {
                (part, after) = (value, end + 1)
            } else if let extra = quarter[word], !words[end].ends, end + 1 < words.count {
                if let value = small(end + 1) ?? (hindi[words[end + 1].bare] ?? roman[words[end + 1].bare]).map(Double.init) {
                    (part, after) = (value + extra, end + 2)
                } else if scales[words[end + 1].bare] != nil {
                    (part, after) = (1 + extra, end + 1)     // "सवा लाख"
                } else {
                    break
                }
            } else if let value = small(end) {
                (part, after) = (value, end + 1)
            } else {
                break
            }
            // Its scales: "पचास हज़ार", "दो सौ", and "दो सौ करोड़".
            var scale = 1.0
            while after < words.count, !words[after - 1].ends, !words[after].gone, let by = scales[words[after].bare],
                  scale == 1 || by > scale {
                scale *= by
                after += 1
            }
            // Each part is smaller than the one before ("two lakh fifty thousand"); "दो तीन" is two numbers.
            guard scale < last, !(any && last == 1) else { return any ? (total, end) : nil }
            if Double(word) == nil { hindiWord = true }
            total += part * scale
            last = scale
            any = true
            end = after
            if words[end - 1].ends || scale == 1 { break }
        }
        // "दो तीन लोग": a guess, left as said.
        if any, end - start == 1, total < 10, end < words.count, !words[end - 1].ends, small(end) != nil { return nil }
        return any && (hindiWord || end - start > 1) ? (total, end) : nil
    }

    /// "2,50,000", "1.5", "25": from ten thousand up, grouped as in India.
    private static func plain(_ value: Double) -> String {
        guard abs(value - value.rounded()) < 1e-6 else {
            return String(format: "%.2f", value).replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
        }
        let digits = String(Int(value.rounded()))
        guard digits.count >= 5 else { return digits }
        var out = String(digits.suffix(3)), rest = digits.dropLast(3)
        while !rest.isEmpty {
            out = rest.suffix(2) + "," + out
            rest = rest.dropLast(min(2, rest.count))
        }
        return out
    }
}
