import Foundation

/// Finding what to cover on a screenshot, free of AppKit (so it's tested anywhere): where a text the model named
/// shows in a line read off the picture.
public enum CoverText {
    /// Kinds of thing, named in words, that cover every one of them on the picture.
    static let kinds: [(names: [String], pattern: String)] = [
        (["email addresses", "email address", "emails", "email ids", "email id", "e-mail addresses"],
         #"[A-Za-z0-9._%+\-]+\s?@\s?[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#),
        (["phone numbers", "phone number", "mobile numbers", "mobile number"],
         #"(?:\+\d{1,3}[\s\-]?)?(?:\(?\d{2,5}\)?[\s\-]?){2,4}\d{2,4}"#),
        (["amounts", "amount", "money", "prices", "price", "figures"],
         #"(?:₹|\$|€|£|Rs\.?|INR|USD|EUR)\s?\d[\d,]*(?:\.\d+)?(?:\s?(?:k|K|M|L|lakh|lakhs|crore|cr))?|\d[\d,]*(?:\.\d+)?\s?(?:rupees|dollars|euros|lakh|lakhs|crore)"#),
    ]

    /// Where `text` shows in `line`: every place, ignoring case and how the spaces fall (reading a picture puts them
    /// a little differently). For a kind ("email addresses"), every one of that kind in the line.
    public static func ranges(of text: String, in line: String) -> [Range<String.Index>] {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, !line.isEmpty else { return [] }
        if let kind = kinds.first(where: { $0.names.contains(wanted.lowercased()) }) {
            return matches(of: kind.pattern, in: line, caseless: false)
        }
        // The words in order, with any run of spaces (or none, around punctuation) between their characters' groups.
        let pieces = wanted.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !pieces.isEmpty else { return [] }
        // A number isn't part of a longer one ("98765" isn't in "1987654").
        let edges = (wanted.first!.isNumber ? #"(?<!\d)"# : "", wanted.last!.isNumber ? #"(?!\d)"# : "")
        let exact = matches(of: edges.0 + pieces.joined(separator: #"\s*"#) + edges.1, in: line, caseless: true)
        if !exact.isEmpty { return exact }
        // Read off a picture, the words don't always come back as written (15 Dec: "₹1,50,000 in API credits" was
        // asked for three ways and covered none of them). Letters and digits alone, ignoring symbols and spaces,
        // which reading gets wrong most.
        let loose = alike(wanted, in: line)
        if !loose.isEmpty { return loose }
        // A long phrase that wraps: this line is all of one piece of it.
        let lineCore = line.lowercased().filter { $0.isLetter || $0.isNumber }
        if lineCore.count >= 10, wanted.lowercased().filter({ $0.isLetter || $0.isNumber }).contains(lineCore),
           let first = line.firstIndex(where: { !$0.isWhitespace }), let last = line.lastIndex(where: { !$0.isWhitespace }) {
            return [first..<line.index(after: last)]
        }
        // Its amounts and long numbers, each as written there: the private part of a phrase is usually its figure.
        var found: [Range<String.Index>] = []
        let signed = wanted.first.map { "₹$€£¥".contains($0) } ?? false
        for number in numbers(in: wanted) { found += figure(number, in: line, signed: signed) }
        // A phrase that wraps onto the next line: each of its clauses of two words or more on its own.
        let clauses = wanted.split(whereSeparator: { ",;()/".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.split(separator: " ").count >= 2 }
        if clauses.count > 1 { for clause in clauses { found += alike(clause, in: line) } }
        return merged(found)
    }

    /// Where `text` shows in `line` comparing letters and digits only, in any case.
    static func alike(_ text: String, in line: String) -> [Range<String.Index>] {
        let want = text.lowercased().filter { $0.isLetter || $0.isNumber }
        guard want.count >= 4 else { return [] }
        var kept: [Character] = []
        var at: [String.Index] = []
        for index in line.indices where line[index].isLetter || line[index].isNumber {
            kept.append(Character(line[index].lowercased()))
            at.append(index)
        }
        let target = Array(want)
        guard kept.count >= target.count else { return [] }
        // A sign the text starts or ends with ("₹", "%") is part of it, however it was read.
        let signFirst = text.first.map { !$0.isLetter && !$0.isNumber && !$0.isWhitespace } ?? false
        let signLast = text.last.map { !$0.isLetter && !$0.isNumber && !$0.isWhitespace && $0 != ")" } ?? false
        var found: [Range<String.Index>] = []
        var start = 0
        while start + target.count <= kept.count {
            let end = start + target.count
            // A number isn't part of a longer one ("98765" isn't in "1987654").
            // (Except a currency sign read as a digit: "₹1,50,000" often comes back as "71,50,000" or "21,50,000".)
            let cutsNumber = (target.first!.isNumber && !signFirst && start > 0 && kept[start - 1].isNumber && at[start - 1] == line.index(before: at[start]))
                || (target.last!.isNumber && end < kept.count && kept[end].isNumber && at[end] == line.index(after: at[end - 1]))
            if !cutsNumber, Array(kept[start..<end]) == target {
                var lower = at[start]
                var upper = line.index(after: at[end - 1])
                if signFirst, lower > line.startIndex {
                    let before = line.index(before: lower)
                    if !line[before].isWhitespace, !line[before].isLetter { lower = before }
                }
                if signLast, upper < line.endIndex, !line[upper].isWhitespace, !line[upper].isLetter, !line[upper].isNumber {
                    upper = line.index(after: upper)
                }
                found.append(lower..<upper)
                start = end
            } else {
                start += 1
            }
        }
        return found
    }

    /// The numbers in `text` worth covering: three digits or more ("1,50,000", "25,000", "98765").
    static func numbers(in text: String) -> [String] {
        matches(of: #"\d[\d,.]*\d"#, in: text, caseless: false).map { String(text[$0]) }
            .filter { $0.filter(\.isNumber).count >= 3 }
    }

    /// Where a number shows in `line`, its separators as read there, and the currency sign just before it.
    /// `signed`: the amount was asked for with its currency sign, which a picture's reading may turn into a digit.
    static func figure(_ number: String, in line: String, signed: Bool = false) -> [Range<String.Index>] {
        let digits = number.filter(\.isNumber).map(String.init)
        let sign = signed ? #"(?<![\d,.])(?:\S\s?)?"# : #"(?<![\d])(?:[^\s\d]\s?)?"#
        let pattern = sign + digits.joined(separator: #"[,.\s]?"#) + #"(?![\d])"#
        return matches(of: pattern, in: line, caseless: false)
    }

    /// Overlapping ranges as one.
    static func merged(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = out.last, range.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                out.append(range)
            }
        }
        return out
    }

    private static func matches(of pattern: String, in line: String, caseless: Bool) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: caseless ? [.caseInsensitive] : []) else { return [] }
        return regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
            .compactMap { Range($0.range, in: line) }.filter { !$0.isEmpty }
    }

    /// The model's `hide` argument as a list: one per line, or separated by ";" or "|" (commas stay: "₹1,50,000").
    /// A lone sign or a single short word ("₹", "credits") isn't an item to cover: it blacks out every place the
    /// word is used and misses the figure next to it (16 Dec, 01:08).
    public static func list(_ said: String) -> [String] {
        said.split(whereSeparator: { $0 == "\n" || $0 == ";" || $0 == "|" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { item in
                let core = item.filter { $0.isLetter || $0.isNumber }
                guard core.count >= 3 else { return false }
                let kind = kinds.contains { $0.names.contains(item.lowercased()) }
                return kind || item.contains(where: \.isNumber) || item.contains(" ") || item.contains("@")
                    || item.contains(".") || item.first?.isUppercase == true
            }
    }

    /// The digits of an amount or number, for checking a covered picture: none of these may still show.
    public static func digits(of item: String) -> String? {
        let digits = item.filter(\.isNumber)
        return digits.count >= 4 ? digits : nil
    }
}
