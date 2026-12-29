// Numbers, money, dates, times and signs as the words a person says. Indian and Western forms: ₹1,50,000 is "one lakh
// fifty thousand rupees". Whatever no rule knows is still read, digit by digit at worst: a number is never dropped.

import Foundation

public enum SpokenNumbers {
    public static func words(_ text: String) -> String {
        guard text.range(of: #"[^A-Za-z\s,;:!?'’"“”().…—-]|\b[A-Za-z]{1,6}\."#, options: .regularExpression) != nil else { return text }
        var t = text.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "−", with: "-")
        for (pattern, change) in rules { t = replace(t, pattern, change) }
        return t.replacingOccurrences(of: am, with: "[AM](/ˌAˈɛm/)").replacingOccurrences(of: pm, with: "[PM](/pˌiˈɛm/)").replacingOccurrences(of: a, with: "[A](/ˈA/)")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([.,;:!?…])"#, with: "$1", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    typealias Groups = [String]
    /// Stand for AM, PM and the letter A until the end, then given as sounds: "AM" and "A" are also words.
    private static let am = "\u{E000}", pm = "\u{E001}", a = "\u{E002}"
    private static let month = "(Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|June?|July?|Aug(?:ust)?|Sept?(?:ember)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)"
    private static let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    private static let days = ["Mon": "Monday", "Tue": "Tuesday", "Tues": "Tuesday", "Wed": "Wednesday", "Thu": "Thursday", "Thur": "Thursday", "Thurs": "Thursday", "Fri": "Friday", "Sat": "Saturday", "Sun": "Sunday"]
    private static let money: [String: (String, String, String, String)] = [
        "₹": ("rupee", "rupees", "paisa", "paise"), "Rs": ("rupee", "rupees", "paisa", "paise"), "INR": ("rupee", "rupees", "paisa", "paise"),
        "$": ("dollar", "dollars", "cent", "cents"), "USD": ("dollar", "dollars", "cent", "cents"),
        "€": ("euro", "euros", "cent", "cents"), "EUR": ("euro", "euros", "cent", "cents"),
        "£": ("pound", "pounds", "penny", "pence"), "GBP": ("pound", "pounds", "penny", "pence"), "¥": ("yen", "yen", "sen", "sen"),
    ]
    private static let sizes = ["k": "thousand", "K": "thousand", "M": "million", "mn": "million", "m": "million", "B": "billion", "bn": "billion", "T": "trillion", "L": "lakh",
                                "lakh": "lakh", "lakhs": "lakh", "lac": "lakh", "lacs": "lakh", "Cr": "crore", "cr": "crore", "crore": "crore", "crores": "crore",
                                "thousand": "thousand", "million": "million", "billion": "billion", "trillion": "trillion"]
    private static let units: [String: (String, String)] = [
        "km": ("kilometer", "kilometers"), "m": ("meter", "meters"), "cm": ("centimeter", "centimeters"), "mm": ("millimeter", "millimeters"), "mi": ("mile", "miles"),
        "ft": ("foot", "feet"), "kg": ("kilogram", "kilograms"), "g": ("gram", "grams"), "mg": ("milligram", "milligrams"), "lb": ("pound", "pounds"), "lbs": ("pound", "pounds"),
        "l": ("liter", "liters"), "L": ("liter", "liters"), "ml": ("milliliter", "milliliters"), "KB": ("kilobyte", "kilobytes"), "MB": ("megabyte", "megabytes"), "GB": ("gigabyte", "gigabytes"),
        "TB": ("terabyte", "terabytes"), "kB": ("kilobyte", "kilobytes"), "ms": ("millisecond", "milliseconds"), "s": ("second", "seconds"), "sec": ("second", "seconds"), "secs": ("second", "seconds"),
        "min": ("minute", "minutes"), "mins": ("minute", "minutes"), "h": ("hour", "hours"), "hr": ("hour", "hours"), "hrs": ("hour", "hours"), "px": ("pixel", "pixels"),
        "Hz": ("hertz", "hertz"), "kHz": ("kilohertz", "kilohertz"), "GHz": ("gigahertz", "gigahertz"), "W": ("watt", "watts"), "kW": ("kilowatt", "kilowatts"), "kWh": ("kilowatt hour", "kilowatt hours"),
        "mAh": ("milliamp hour", "milliamp hours"), "V": ("volt", "volts"), "Mbps": ("megabits per second", "megabits per second"), "Gbps": ("gigabits per second", "gigabits per second"),
        "km/h": ("kilometer per hour", "kilometers per hour"), "kmph": ("kilometer per hour", "kilometers per hour"), "mph": ("mile per hour", "miles per hour"),
        "sqft": ("square foot", "square feet"), "sq ft": ("square foot", "square feet"), "°C": ("degree celsius", "degrees celsius"), "°F": ("degree fahrenheit", "degrees fahrenheit"), "°": ("degree", "degrees"),
    ]
    private static let per = ["mo": "month", "yr": "year", "wk": "week", "hr": "hour", "h": "hour", "min": "minute", "sec": "second", "s": "second"]
    private static let short = ["e.g.": "for example", "i.e.": "that is", "etc.": "et cetera", "approx.": "approximately", "vs.": "versus", "w/o": "without", "w/": "with", "No.": "number", "no.": "number", "Nos.": "numbers", "Fig.": "figure", "Pvt.": "Private", "govt.": "government", "Govt.": "Government"]
    private static let files = "swift|py|js|ts|tsx|jsx|json|html|css|md|txt|pdf|csv|docx?|xlsx?|pptx?|png|jpe?g|gif|svg|webp|mp[34]|wav|zip|dmg|exe|app|sh|yml|yaml|toml|rs|go|java|kt|rb|php|sql|log|xml|dll"
    private static let amount = #"\d(?:[\d,]*\d)?(?:\.\d+)?"#
    /// Said as letters: file endings and web endings nobody reads as a word.
    private static let spelledEndings: Set<String> = ["py", "js", "ts", "tsx", "jsx", "html", "css", "md", "pdf", "csv", "png", "svg", "mp3", "mp4", "dmg", "exe", "sh", "yml", "rs", "php", "sql", "xml", "dll", "io", "ai", "in", "co", "uk", "us", "gg", "tv", "xls", "xlsx", "ppt", "pptx", "docx"]

    private static let rules: [(NSRegularExpression, (Groups) -> String)] = [
        rule(#"(?<![\w.])(?:e\.g\.|i\.e\.|etc\.|approx\.|vs\.|w/o|w/|Nos?\.(?=\s*\d)|no\.(?=\s*\d)|Fig\.(?=\s*\d)|Pvt\.|[Gg]ovt\.)"#) { m in (short[m[0]] ?? m[0]) + (m[0] == "etc." ? "." : "") },
        // 2026-12-29, with or without a time behind it.
        rule(#"(?<![\d.-])((?:19|20)\d\d)-(\d{1,2})-(\d{1,2})(?:T(?=\d))?(?![\d-])"#) { m in date(m[3], m[2], m[1]).map { $0 + " " } ?? m[0] },
        // 29/12/2026, the day first unless it can't be.
        rule(#"(?<![\d/.-])(\d{1,2})[/.-](\d{1,2})[/.-]((?:19|20)?\d\d)(?![\d/-]|\.\d)"#) { m in
            let y = m[3].count == 2 ? "20" + m[3] : m[3]
            return date(m[1], m[2], y) ?? date(m[2], m[1], y) ?? m[0]
        },
        rule(#"\b(\d{1,2})(?:st|nd|rd|th)?(?: of)? "# + month + #"\b(?:\.(?=,? \d))?(?:,? ((?:19|20)\d\d)\b)?"#) { m in date(m[1], m[2], m[3]) ?? m[0] },
        rule(#"\b"# + month + #"\.? (\d{1,2})(?:st|nd|rd|th)?\b(?!:|%|[.,]\d)(?:,? ((?:19|20)\d\d)\b)?"#) { m in date(m[2], m[1], m[3]) ?? m[0] },
        rule(#"\b(Mon|Tues?|Wed|Thu(?:rs?)?|Fri|Sat|Sun)\b\.?(?=,|\s+(?:the|at|to|and|\d)\b| [A-Z][a-z]+ the)"#) { m in days[m[1]] ?? m[0] },
        // 4:30 PM, 16:45, 7pm.
        rule(#"(?<![\d:.])(\d{1,2}):(\d\d)(?::\d\d(?:\.\d+)?)?(?:\s*([AaPp])\.?[Mm]\b(?:\.(?=\s+[a-z]))?)?(?![\d:])"#) { m in time(m[1], m[2], m[3]) ?? m[0] },
        rule(#"(?<![\d:.,])(\d{1,2})\s*([AaPp])\.?[Mm]\b(?:\.(?=\s+[a-z]))?"#) { m in time(m[1], "", m[2]) ?? m[0] },
        // ₹1,50,000, $4.50, ₹2.5 Cr, $5 million, Rs. 200/month.
        rule(#"(-?)(₹|\$|€|£|¥|\bRs\b\.?|\bINR\b|\bUSD\b|\bEUR\b|\bGBP\b)\s?("# + amount + #")(?:\s?(k|K|mn|M|m|bn|B|T|L|lakhs?|lacs?|Cr|cr|crores?|thousand|million|billion|trillion)\b)?(?:/-)?"#) { m in
            guard let unit = money[m[2].trimmingCharacters(in: ["."])] else { return m[0] }
            let minus = m[1].isEmpty ? "" : "minus "
            if let size = sizes[m[4]] { return "\(minus)\(number(m[3])) \(size) \(unit.1)" }
            let parts = m[3].split(separator: ".").map(String.init), whole = parts[0].filter(\.isNumber)
            let indian = unit.0 == "rupee" || lakhs(parts[0])
            let large = "\(count(whole, indian)) \(Int(whole) == 1 ? unit.0 : unit.1)"
            guard parts.count == 2, let small = Int(parts[1].padding(toLength: 2, withPad: "0", startingAt: 0)), small > 0 else { return minus + large }
            if parts[1].count > 2 { return "\(minus)\(number(m[3])) \(unit.1)" }
            let rest = "\(count(String(small))) \(small == 1 ? unit.2 : unit.3)"
            return minus + (Int(whole) == 0 ? rest : "\(large) and \(rest)")
        },
        // A phone number, a card's last digits, an address on the network, a version.
        rule(#"(?<![\w.])\+(\d{1,3})[\s-]?((?:\(?\d{2,5}\)?[\s-]?){2,4})(?!\w)"#) { m in "plus \(digits(m[1])), \(digits(m[2])) " },
        rule(#"(?<![\w,.])(\d{5}) (\d{5})(?![\w,])"#) { m in "\(digits(m[1])), \(digits(m[2]))" },
        rule(#"(?i)\b(ending(?: in| with)?|code|OTP|PIN|pincode|extension)( is|:)? (\d{3,8})\b"#) { m in "\(m[1])\(m[2] == ":" ? "" : m[2]) \(digits(m[3]))" },
        rule(#"\b[vV](?:ersion )?(?=\d+\.\d)"#) { _ in "version " },
        rule(#"(?<![\w.,])(\d+)((?:\.\d+){2,})(?!\w)"#) { m in ([m[1]] + m[2].split(separator: ".").map(String.init)).map { count($0) }.joined(separator: " point ") },
        rule(#"\b([45])0(\d)(?= (?:error|page|status|response|Not Found))"#) { m in "\(digits(m[1])) oh \(digits(m[2]))" },
        // DictationController.swift, usemurmur.org
        rule(#"\b[A-Z][a-z]+(?:[A-Z][a-z]+)+(?=\.(?:"# + files + #")\b)"#) { m in m[0].reduce("") { $0 + ($1.isUppercase && !$0.isEmpty ? " " : "") + String($1) } },
        rule(#"(?<=[A-Za-z0-9_-])\.("# + files + #")\b(?![.]\w)"#) { m in " dot \(ending(m[1]))" },
        rule(#"(?<=[A-Za-z0-9]{2})\.([a-z]{2,10})\b"#) { m in " dot \(ending(m[1]))" },
        // Ranges, then what's measured.
        rule(#"(?<![\w.])((?:1[5-9]|20)\d)0s\b"#) { m in decade(m[1] + "0") },
        rule(#"(?<![\w.,-])("# + amount + #")\s?[-–]\s?(?="# + amount + #"(?:\s?(?:%|[A-Za-z°]+))?(?![\w-]))"#) { m in "\(m[1]) to " },
        rule(#"(-?)(?<![\w.])("# + amount + #")\s?%"#) { m in "\(m[1].isEmpty ? "" : "minus ")\(number(m[2])) percent" },
        rule(#"(?<![\w.])(-?)("# + amount + #")\s?(k|K|M|mn|bn|B|Cr|cr|lakhs?|crores?)\b(?!/)"#) { m in "\(m[1].isEmpty ? "" : "minus ")\(number(m[2])) \(sizes[m[3]] ?? m[3])" },
        rule(#"(?<![\w.])(-?)("# + amount + #")\s?(km/h|kmph|mph|kWh|mAh|Mbps|Gbps|kHz|GHz|Hz|sq ft|sqft|°C|°F|°|km|cm|mm|mi|ft|kg|mg|lbs?|ml|KB|kB|MB|GB|TB|ms|secs?|mins?|hrs?|px|kW|W|V|(?<=\d)[mglLsh])(?![\w°])"#) { m in
            guard let unit = units[m[3]] else { return m[0] }
            return "\(m[1].isEmpty ? "" : "minus ")\(number(m[2])) \(m[2] == "1" ? unit.0 : unit.1) "
        },
        rule(#"(?<=[a-z0-9])\s?/\s?(month|mo|year|yr|week|wk|day|night|hour|hr|h|minute|min|second|sec|s|person|user|seat|unit|kg)\b"#) { m in " per \(per[m[1]] ?? m[1])" },
        rule(#"(?<![\w.])(\d{1,5})\s?[x×]\s?(\d{1,5})(?!\w)"#) { m in "\(count(m[1])) by \(count(m[2]))" },
        rule(#"(?<![\w.])("# + amount + #")\s?[x×](?!\w)"#) { m in "\(number(m[1])) times" },
        rule(#"(?<![\w./])(\d{1,3})/(\d{1,3})(?![\w/])"#) { m in fraction(m[1], m[2]) },
        rule(#"#\s?(?=\d)"#) { _ in "number " },
        rule(#"(?<![\w.])(\d(?:[\d,]*\d)?)(st|nd|rd|th)\b"#) { m in ordinal(Int(m[1].filter(\.isNumber)) ?? 0) },
        rule(#"(?<![\w.,-])((?:19|20)\d\d)(?![\w-]|[.,]\d)"#) { m in year(Int(m[1])!) },
        rule(#"(?:(?<=^)|(?<=[\s(]))-(?=\d)"#) { _ in "minus " },
        // Any number left, also inside a word (A4, GPT-6). The A is a letter there, not the word.
        rule(#"\bA(?=-?\d)|(?<=\d)A\b"#) { _ in " \(a) " },
        rule(amount) { m in " \(number(m[0])) " },
        // Signs.
        rule(#"\s*(?:->|→|⇒|=>)\s*"#) { _ in " to " },
        rule(#"[&+=@%~<>×÷°$€£₹]"#) { m in " \(signs[m[0]] ?? "") " },
        rule(#"(?<=\w)/(?=\w)"#) { _ in " slash " },
        rule(#"(?<=[^\W\d_])_(?=[^\W\d_])"#) { _ in " " },
        rule(#"[*_^\\|#/\[\]{}`•·]"#) { _ in " " },
        rule(#"\p{Nd}"#) { m in m[0].first?.wholeNumberValue.map { ones[$0] + " " } ?? "" },
    ]
    private static let signs = ["&": "and", "+": "plus", "=": "equals", "@": "at", "%": "percent", "~": "about", "<": "less than", ">": "greater than", "×": "times", "÷": "divided by",
                                "°": "degrees", "$": "dollars", "€": "euros", "£": "pounds", "₹": "rupees"]

    // MARK: Words

    static let ones = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"]
    static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

    static func cardinal(_ n: Int, _ indian: Bool = false) -> String {
        if n < 20 { return ones[max(0, n)] }
        if n < 100 { return tens[n / 10] + (n % 10 == 0 ? "" : " " + ones[n % 10]) }
        let steps: [(Int, String)] = indian ? [(10_000_000, "crore"), (100_000, "lakh"), (1_000, "thousand"), (100, "hundred")]
            : [(1_000_000_000_000, "trillion"), (1_000_000_000, "billion"), (1_000_000, "million"), (1_000, "thousand"), (100, "hundred")]
        for (size, name) in steps where n >= size {
            return cardinal(n / size, indian) + " " + name + (n % size == 0 ? "" : " " + cardinal(n % size, indian))
        }
        return ""
    }

    static func digits(_ text: String) -> String { text.compactMap { $0.wholeNumberValue.map { ones[$0] } }.joined(separator: " ") }

    /// A whole number, or its digits one by one when it's a code: a zero in front, or longer than anyone counts.
    static func count(_ n: String, _ indian: Bool = false) -> String {
        if n.isEmpty { return "zero" }
        if n.count > 1 && n.hasPrefix("0") || n.count > 12 { return digits(n) }
        return cardinal(Int(n) ?? 0, indian)
    }

    /// 1,50,000: commas after every two digits but the last three.
    static func lakhs(_ n: String) -> Bool { n.range(of: #"^\d{1,2}(?:,\d\d)+,\d{3}$"#, options: .regularExpression) != nil }

    /// "1,284.50" and "007".
    static func number(_ n: String) -> String {
        let parts = n.split(separator: ".", maxSplits: 1).map(String.init)
        let whole = parts.first ?? "0", plain = whole.filter { $0 != "," }
        // Nine digits or more without a comma is a number to dial or an ID.
        let said = !whole.contains(",") && plain.count > 8 ? digits(plain) : count(plain, lakhs(whole))
        return parts.count == 2 ? "\(said) point \(digits(parts[1]))" : said
    }

    static func ordinal(_ n: Int) -> String {
        var words = cardinal(n).split(separator: " ").map(String.init)
        let last = words.removeLast()
        let odd = ["one": "first", "two": "second", "three": "third", "five": "fifth", "eight": "eighth", "nine": "ninth", "twelve": "twelfth"]
        return (words + [odd[last] ?? (last.hasSuffix("y") ? last.dropLast() + "ieth" : last + "th")]).joined(separator: " ")
    }

    static func year(_ n: Int) -> String {
        let (high, low) = (n / 100, n % 100)
        if high == 20, low < 10 { return cardinal(n) }
        return cardinal(high) + (low == 0 ? " hundred" : low < 10 ? " oh " + ones[low] : " " + cardinal(low))
    }

    private static func decade(_ n: String) -> String {
        let said = year(Int(n) ?? 0)
        return said.hasSuffix("y") ? said.dropLast() + "ies" : said + "s"
    }

    private static func date(_ day: String, _ month: String, _ year: String) -> String? {
        guard let d = Int(day), (1...31).contains(d) else { return nil }
        let name = Int(month).map { (1...12).contains($0) ? months[$0 - 1] : nil } ?? months.first { $0.lowercased().hasPrefix(month.lowercased().prefix(3)) }
        guard let name else { return nil }
        return "\(name) \(ordinal(d))" + (Int(year).map { ", " + self.year($0) } ?? "")
    }

    private static func time(_ hour: String, _ minute: String, _ half: String) -> String? {
        guard let h = Int(hour), h < 25, half.isEmpty || (1...12).contains(h) else { return nil }
        let m = Int(minute) ?? 0
        guard m < 60 else { return nil }
        let mark = half.isEmpty ? "" : half.lowercased() == "a" ? " \(am)" : " \(pm)"
        if m == 0 { return cardinal(h) + (half.isEmpty ? (1...12).contains(h) ? " o'clock" : " hundred hours" : mark) }
        return cardinal(h) + (m < 10 ? " oh " + ones[m] : " " + cardinal(m)) + mark
    }

    private static func fraction(_ top: String, _ bottom: String) -> String {
        switch (top, bottom) {
        case ("1", "2"): return "one half"
        case ("1", "4"): return "one quarter"
        case ("3", "4"): return "three quarters"
        case ("1", "3"): return "one third"
        case ("2", "3"): return "two thirds"
        case ("24", "7"): return "twenty four seven"
        default: return "\(count(top)) out of \(count(bottom))"
        }
    }

    private static func ending(_ e: String) -> String {
        spelledEndings.contains(e) ? e.map { $0.isNumber ? " \($0) " : $0.uppercased() }.joined(separator: " ") : e
    }

    // MARK: Patterns

    private static func rule(_ pattern: String, _ change: @escaping (Groups) -> String) -> (NSRegularExpression, (Groups) -> String) {
        (try! NSRegularExpression(pattern: pattern), change)
    }

    private static func replace(_ text: String, _ pattern: NSRegularExpression, _ change: (Groups) -> String) -> String {
        let whole = text as NSString
        let found = pattern.matches(in: text, range: NSRange(location: 0, length: whole.length))
        guard !found.isEmpty else { return text }
        var out = "", last = 0
        for match in found {
            out += whole.substring(with: NSRange(location: last, length: match.range.location - last))
            let groups = (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : whole.substring(with: match.range(at: $0)) }
            out += change(groups)
            last = match.range.location + match.range.length
        }
        return out + whole.substring(from: last)
    }
}
