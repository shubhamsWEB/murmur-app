// A Python `re` pattern on NSRegularExpression, for the port of src/starling/decide/local.py (Starling @ e369e3e, MIT,
// Copyright (c) 2026 Starling contributors; scripts/licenses/screen-agent-LICENSE.txt). The Swift counterpart of what
// `starling_pycompat::pattern` does for the Rust port: the pattern text stays Python's and is translated so ICU matches
// what Python's `re` (3.13, Unicode 15.1) matches:
//
// - `\w`, `\s`, `\d` become Python's own classes (str.isalnum or "_", str.isspace, str.isdecimal), written out from
//   PyUnicodeTables; `\b` becomes look-around on Python's `\w` (ICU's `\w` and `\b` read marks and other properties).
// - IGNORECASE is not ICU's (which folds fully: ICU's "ss" matches "ß"); each cased letter becomes the class of what
//   Python's sre matches for it: every x whose simple lowercase (_sre.unicode_tolower) is the letter's, or one of
//   re._casefix's extra cases (i and ı, s and ſ, Greek symbol forms, Cyrillic rounded letters...).
// - `.` is `[^\n]` (ICU's stops at every line break), `$` without MULTILINE also matches before a final "\n" and `\Z`
//   is the end of the text, as in Python.
//
// Anything else Python-only (backreferences, named groups, `\W`, `\S`, `\D`, `\B`, inline flags, possessive and atomic
// groups) stops with a fatalError on first use, which every test hits: a new construct fails the tests, never silently.
// Matching goes through StarlingBrain's STPyRe (spans as code point offsets).

import Foundation

public final class PyPattern: @unchecked Sendable {
    /// The Python pattern text.
    public let pattern: String
    public let ignoreCase: Bool
    /// The ICU pattern it became.
    public let icu: String
    let re: STPyRe

    public init(_ pattern: String, ignoreCase: Bool = false) {
        self.pattern = pattern
        self.ignoreCase = ignoreCase
        icu = PyPattern.translate(pattern, ignoreCase: ignoreCase)
        re = STPyRe(icu)
    }

    /// `pattern.search(s)`
    public func search(_ s: String) -> STPyMatch? { re.search(s) }
    /// `bool(pattern.search(s))`
    public func isSearch(_ s: String) -> Bool { re.search(s) != nil }
    /// `pattern.match(s)`: anchored at the start.
    public func match(_ s: String) -> STPyMatch? { re.match(s) }
    /// `pattern.fullmatch(s)`
    public func fullmatch(_ s: String) -> STPyMatch? { re.fullmatch(s) }
    /// `pattern.sub(repl, s)` with a plain replacement text (no group references).
    public func sub(_ repl: String, _ s: String) -> String { re.sub(s) { _ in repl } }

    // MARK: - translation

    static let toLower: [UInt32: UInt32] = PyUnicode.seqMap(PyUnicodeTables.toLower).mapValues { $0[0] }
    static let fromLower: [UInt32: [UInt32]] = {
        var d: [UInt32: [UInt32]] = [:]
        for (x, t) in toLower { d[t, default: []].append(x) }
        return d.mapValues { $0.sorted() }
    }()
    static let isCasedRanges = PyUnicode.ranges(PyUnicodeTables.isCased)
    static let extraCases = PyUnicode.seqMap(PyUnicodeTables.extraCases)

    static func lower(_ cp: UInt32) -> UInt32 { toLower[cp] ?? cp }

    /// Every x with `lower(x) == t`.
    static func preimage(_ t: UInt32) -> [UInt32] { (lower(t) == t ? [t] : []) + (fromLower[t] ?? []) }

    /// What a literal `cp` matches under re.IGNORECASE (itself when it is not cased).
    public static func caseClass(_ cp: UInt32) -> [UInt32] {
        guard PyUnicode.inRanges(isCasedRanges, cp) else { return [cp] }
        let lo = lower(cp)
        var out = Set(preimage(lo))
        for f in extraCases[lo] ?? [] { out.formUnion(preimage(f)) }
        return out.sorted()
    }

    static func esc(_ cp: UInt32) -> String { "\\x{" + String(cp, radix: 16) + "}" }

    static func classBody(_ rangesTable: [UInt32]) -> String {
        var out = ""
        var i = 0
        while i < rangesTable.count {
            let (a, b) = (rangesTable[i], rangesTable[i + 1])
            out += esc(a)
            if a != b {
                out += "-"
                out += esc(b)
            }
            i += 2
        }
        return out
    }

    static let wordBody = classBody(PyUnicode.wordRanges)
    static let spaceBody = classBody(PyUnicode.spaceRanges)
    static let digitBody = classBody(PyUnicode.digitRanges)
    /// Python's `\w`, `\s`, `\d` and `\b` in ICU.
    public static let w = "[" + wordBody + "]"
    public static let s = "[" + spaceBody + "]"
    public static let d = "[" + digitBody + "]"
    public static let b = "(?:(?<=\(w))(?!\(w))|(?<!\(w))(?=\(w)))"

    static func literal(_ cp: UInt32, _ ignoreCase: Bool) -> String {
        if ignoreCase {
            let cls = caseClass(cp)
            if cls.count > 1 { return "[" + cls.map(esc).joined() + "]" }
        }
        if let c = Unicode.Scalar(cp), c.properties.isASCIIHexDigit || (c.value < 0x80 && c.properties.isAlphabetic) {
            return String(c)
        }
        return esc(cp)
    }

    /// The pattern in ICU syntax.
    public static func translate(_ src: String, ignoreCase: Bool, multiline: Bool = false) -> String {
        let p = Array(src.unicodeScalars).map(\.value)
        var out = ""
        var i = 0
        func at(_ k: Int) -> UInt32? { k < p.count ? p[k] : nil }
        while i < p.count {
            let c = p[i]
            switch c {
            case 0x5C:  // backslash
                guard let n = at(i + 1) else { fatalError("pattern ends in a backslash: \(src)") }
                switch Unicode.Scalar(n)! {
                case "w": out += w
                case "s": out += s
                case "d": out += d
                case "b": out += b
                case "A": out += "\\A"
                case "Z": out += "\\z"
                case "n": out += literal(0x0A, ignoreCase)
                case "t": out += literal(0x09, ignoreCase)
                case "r": out += literal(0x0D, ignoreCase)
                case "f": out += literal(0x0C, ignoreCase)
                case "v": out += literal(0x0B, ignoreCase)
                case "a": out += literal(0x07, ignoreCase)
                default:
                    let sc = Unicode.Scalar(n)!
                    if sc.properties.isAlphabetic || sc.properties.numericType != nil {
                        fatalError("PyPattern does not translate \\\(sc) yet: \(src)")
                    }
                    out += literal(n, ignoreCase)
                }
                i += 2
            case 0x5B:  // [
                let (cls, next) = translateClass(p, i, ignoreCase, src)
                out += cls
                i = next
            case 0x28:  // (
                if at(i + 1) == 0x3F {  // (?
                    switch (at(i + 2), at(i + 3)) {
                    case (0x3A, _), (0x3D, _), (0x21, _):  // (?: (?= (?!
                        out += "(?" + String(Unicode.Scalar(p[i + 2])!)
                        i += 3
                    case (0x3C, 0x3D), (0x3C, 0x21):  // (?<= (?<!
                        out += "(?<" + String(Unicode.Scalar(p[i + 3])!)
                        i += 4
                    default:
                        fatalError("PyPattern does not translate this group: \(src)")
                    }
                } else {
                    out += "("
                    i += 1
                }
            case 0x2E:  // .
                out += "[^\\n]"
                i += 1
            case 0x24:  // $
                out += multiline ? "(?m:$)" : "(?=\\n?\\z)"
                i += 1
            case 0x5E:  // ^
                out += multiline ? "(?m:^)" : "^"
                i += 1
            case 0x7C, 0x29, 0x3F, 0x2A, 0x2B:  // | ) ? * +
                if c != 0x7C, c != 0x29, at(i + 1) == 0x2B { fatalError("possessive quantifier: \(src)") }
                out += String(Unicode.Scalar(c)!)
                i += 1
            case 0x7B:  // { : a repeat count when it reads as one, else a literal brace (as in Python)
                var k = i + 1
                while let x = at(k), (x >= 0x30 && x <= 0x39) || x == 0x2C { k += 1 }
                if at(k) == 0x7D, k > i + 1 {
                    out += String(String.UnicodeScalarView(p[i...k].map { Unicode.Scalar($0)! }))
                    i = k + 1
                } else {
                    out += esc(c)
                    i += 1
                }
            default:
                out += literal(c, ignoreCase)
                i += 1
            }
        }
        return out
    }

    /// One `[...]` starting at `start`: its ICU class and the index after it.
    static func translateClass(_ p: [UInt32], _ start: Int, _ ignoreCase: Bool, _ src: String) -> (String, Int) {
        var j = start + 1
        var negated = false
        if j < p.count, p[j] == 0x5E { negated = true; j += 1 }
        var members: [UInt32] = []  // single code points
        var bodies: [String] = []  // \w \s \d
        var first = true
        func item(_ k: Int) -> (UInt32?, String?, Int) {  // a code point or a class body, and the next index
            if p[k] == 0x5C {
                guard k + 1 < p.count else { fatalError("class ends in a backslash: \(src)") }
                let n = Unicode.Scalar(p[k + 1])!
                switch n {
                case "w": return (nil, wordBody, k + 2)
                case "s": return (nil, spaceBody, k + 2)
                case "d": return (nil, digitBody, k + 2)
                case "n": return (0x0A, nil, k + 2)
                case "t": return (0x09, nil, k + 2)
                case "r": return (0x0D, nil, k + 2)
                case "f": return (0x0C, nil, k + 2)
                case "v": return (0x0B, nil, k + 2)
                default:
                    if n.properties.isAlphabetic || n.properties.numericType != nil {
                        fatalError("PyPattern does not translate \\\(n) in a class yet: \(src)")
                    }
                    return (n.value, nil, k + 2)
                }
            }
            return (p[k], nil, k + 1)
        }
        while j < p.count, p[j] != 0x5D || first {
            first = false
            let (cp, body, next) = item(j)
            if let body {
                bodies.append(body)
                j = next
                continue
            }
            // a range a-b (a "-" before "]" is literal)
            if next + 1 < p.count, p[next] == 0x2D, p[next + 1] != 0x5D {
                let (hi, hiBody, after) = item(next + 1)
                guard let lo = cp, let hi, hiBody == nil, lo <= hi else { fatalError("bad range in class: \(src)") }
                for x in lo...hi { members.append(x) }
                j = after
                continue
            }
            members.append(cp!)
            j = next
        }
        guard j < p.count else { fatalError("unterminated class: \(src)") }
        var cps = Set<UInt32>()
        for m in members {
            if ignoreCase { cps.formUnion(caseClass(m)) } else { cps.insert(m) }
        }
        let body = cps.sorted().map(esc).joined() + bodies.joined()
        return ("[" + (negated ? "^" : "") + body + "]", j + 1)
    }
}
