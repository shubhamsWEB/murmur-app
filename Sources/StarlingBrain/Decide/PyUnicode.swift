// Python's unicodedata.normalize, str.casefold, str.lower and unicodedata.category (Python 3.13, Unicode 15.1), for the
// port of src/starling/decide/local.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt). The offline decider reads text the way Python does: NFKC, then casefold, then
// (for one of its readings) NFD without combining marks and NFC again. Foundation's normalization reads the Unicode of
// the OS and has no casefold, so the tables are generated from the brain's Python (PyUnicodeTables.swift, by
// docs/starling-port/recorders/decide_unicode.py, which checks them against unicodedata on every code point) and the
// algorithm is the one CPython's unicodedata runs. Strings are handled by code point, never by Character.

import Foundation

public enum PyUnicode {
    public static let unidata = PyUnicodeTables.unidata

    // MARK: - parsed tables

    static func hex(_ s: Substring) -> UInt32 { UInt32(s, radix: 16)! }

    /// "a-b:v,..." as (first, last, value)
    static func valuedRanges(_ text: String) -> [(UInt32, UInt32, String)] {
        text.split(separator: ",").map { item in
            let kv = item.split(separator: ":", maxSplits: 1)
            let ab = kv[0].split(separator: "-")
            return (hex(ab[0]), hex(ab[ab.count - 1]), String(kv[1]))
        }
    }

    /// "a-b,..." as [first, last, first, last, ...]
    static func ranges(_ text: String) -> [UInt32] {
        text.split(separator: ",").flatMap { item -> [UInt32] in
            let ab = item.split(separator: "-")
            return [hex(ab[0]), hex(ab[ab.count - 1])]
        }
    }

    /// "k:v1 v2,..." as k -> [v...]
    static func seqMap(_ text: String) -> [UInt32: [UInt32]] {
        var d: [UInt32: [UInt32]] = [:]
        for item in text.split(separator: ",") {
            let kv = item.split(separator: ":", maxSplits: 1)
            d[hex(kv[0])] = kv[1].split(separator: " ").map(hex)
        }
        return d
    }

    static func inRanges(_ t: [UInt32], _ v: UInt32) -> Bool {
        var lo = 0, hi = t.count / 2 - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if v < t[2 * mid] { hi = mid - 1 } else if v > t[2 * mid + 1] { lo = mid + 1 } else { return true }
        }
        return false
    }

    static let cccTable: [(UInt32, UInt32, UInt8)] = valuedRanges(PyUnicodeTables.ccc).map { ($0.0, $0.1, UInt8($0.2)!) }
    static let nfdTable = seqMap(PyUnicodeTables.nfd)
    static let nfkdTable = seqMap(PyUnicodeTables.nfkd)
    static let composeTable: [UInt64: UInt32] = {
        var d: [UInt64: UInt32] = [:]
        for item in PyUnicodeTables.compose.split(separator: ",") {
            let kv = item.split(separator: ":")
            let ab = kv[0].split(separator: " ")
            d[UInt64(hex(ab[0])) << 32 | UInt64(hex(ab[1]))] = hex(kv[1])
        }
        return d
    }()
    static let casefoldTable = seqMap(PyUnicodeTables.casefold)
    static let lowerTable = seqMap(PyUnicodeTables.lower)
    static let casedNotIgnorable = ranges(PyUnicodeTables.casedNotIgnorable)
    static let caseIgnorable = ranges(PyUnicodeTables.caseIgnorable)
    static let categoryTable = valuedRanges(PyUnicodeTables.category)
    static let wordRanges = ranges(PyUnicodeTables.word)
    static let spaceRanges = ranges(PyUnicodeTables.space)
    static let digitRanges = ranges(PyUnicodeTables.digit)

    // MARK: - normalization

    static let sBase: UInt32 = 0xAC00, lBase: UInt32 = 0x1100, vBase: UInt32 = 0x1161, tBase: UInt32 = 0x11A7
    static let lCount: UInt32 = 19, vCount: UInt32 = 21, tCount: UInt32 = 28
    static let nCount = vCount * tCount
    static let sCount = lCount * nCount

    static func isHangul(_ cp: UInt32) -> Bool { cp >= sBase && cp < sBase + sCount }

    /// `unicodedata.combining(c)`: the canonical combining class.
    public static func combining(_ c: Unicode.Scalar) -> Int { Int(ccc(c.value)) }

    static func ccc(_ cp: UInt32) -> UInt8 {
        let t = cccTable
        var lo = 0, hi = t.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if cp < t[mid].0 { hi = mid - 1 } else if cp > t[mid].1 { lo = mid + 1 } else { return t[mid].2 }
        }
        return 0
    }

    static func decompose(_ text: String, compat: Bool) -> [UInt32] {
        var out: [UInt32] = []
        out.reserveCapacity(text.unicodeScalars.count)
        for c in text.unicodeScalars {
            let cp = c.value
            if isHangul(cp) {
                let s = cp - sBase
                out.append(lBase + s / nCount)
                out.append(vBase + (s % nCount) / tCount)
                if s % tCount != 0 { out.append(tBase + s % tCount) }
            } else if compat, let d = nfkdTable[cp] {
                out.append(contentsOf: d)
            } else if let d = nfdTable[cp] {
                out.append(contentsOf: d)
            } else {
                out.append(cp)
            }
        }
        // Canonical order: each run of non-starters sorted by class, stably.
        var i = 0
        while i < out.count {
            if ccc(out[i]) == 0 { i += 1; continue }
            var j = i
            while j < out.count, ccc(out[j]) != 0 { j += 1 }
            let run = out[i..<j].enumerated().sorted { a, b in
                let (x, y) = (ccc(a.element), ccc(b.element))
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
            out.replaceSubrange(i..<j, with: run)
            i = j
        }
        return out
    }

    static func composePair(_ a: UInt32, _ b: UInt32) -> UInt32? {
        if a >= lBase, a < lBase + lCount, b >= vBase, b < vBase + vCount {
            return sBase + ((a - lBase) * vCount + (b - vBase)) * tCount
        }
        if isHangul(a), (a - sBase) % tCount == 0, b > tBase, b < tBase + tCount {
            return a + (b - tBase)
        }
        return composeTable[UInt64(a) << 32 | UInt64(b)]
    }

    static func compose(_ cps: [UInt32]) -> [UInt32] {
        var out: [UInt32] = []
        out.reserveCapacity(cps.count)
        var starter: Int? = nil
        var last = -1  // class of the last character kept after the starter; -1: none
        for cp in cps {
            let c = Int(ccc(cp))
            if let s = starter, last == -1 || (last != 0 && last < c), let comp = composePair(out[s], cp) {
                out[s] = comp
                continue
            }
            if c == 0 {
                starter = out.count
                last = -1
            } else {
                last = c
            }
            out.append(cp)
        }
        return out
    }

    static func string(_ cps: [UInt32]) -> String {
        var v = String.UnicodeScalarView()
        for cp in cps { v.append(Unicode.Scalar(cp)!) }
        return String(v)
    }

    /// `unicodedata.normalize("NFD", text)`
    public static func nfd(_ text: String) -> String { string(decompose(text, compat: false)) }
    /// `unicodedata.normalize("NFKD", text)`
    public static func nfkd(_ text: String) -> String { string(decompose(text, compat: true)) }
    /// `unicodedata.normalize("NFC", text)`
    public static func nfc(_ text: String) -> String { string(compose(decompose(text, compat: false))) }
    /// `unicodedata.normalize("NFKC", text)`
    public static func nfkc(_ text: String) -> String { string(compose(decompose(text, compat: true))) }

    // MARK: - case

    /// `text.casefold()`: full case folding, one code point at a time.
    public static func casefold(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for c in text.unicodeScalars {
            if let f = casefoldTable[c.value] {
                for cp in f { out.append(Unicode.Scalar(cp)!) }
            } else {
                out.append(c)
            }
        }
        return String(out)
    }

    /// `text.lower()`: full lowercase mapping, with CPython's final-sigma rule for U+03A3.
    public static func lower(_ text: String) -> String {
        let u = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        for (i, c) in u.enumerated() {
            if c.value == 0x3A3 {
                out.append(Unicode.Scalar(finalSigma(u, i) ? 0x3C2 : 0x3C3)!)
            } else if let m = lowerTable[c.value] {
                for cp in m { out.append(Unicode.Scalar(cp)!) }
            } else {
                out.append(c)
            }
        }
        return String(out)
    }

    /// CPython's handle_capital_sigma: \p{cased}\p{case-ignorable}*Σ!(\p{case-ignorable}*\p{cased}).
    static func finalSigma(_ u: [Unicode.Scalar], _ i: Int) -> Bool {
        var j = i - 1
        while j >= 0, inRanges(caseIgnorable, u[j].value) { j -= 1 }
        var final = j >= 0 && inRanges(casedNotIgnorable, u[j].value)
        if final, i + 1 < u.count {
            j = i + 1
            while j < u.count, inRanges(caseIgnorable, u[j].value) { j += 1 }
            final = j == u.count || !inRanges(casedNotIgnorable, u[j].value)
        }
        return final
    }

    // MARK: - character classes

    /// `unicodedata.category(c)`: two letters, "Cn" for an unassigned code point.
    public static func category(_ c: Unicode.Scalar) -> String {
        let cp = c.value
        let t = categoryTable
        var lo = 0, hi = t.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if cp < t[mid].0 { hi = mid - 1 } else if cp > t[mid].1 { lo = mid + 1 } else { return t[mid].2 }
        }
        return "Cn"
    }

    /// Python re's `\w`: `c.isalnum() or c == "_"`.
    public static func isWord(_ c: Unicode.Scalar) -> Bool { inRanges(wordRanges, c.value) }
    /// Python re's `\s`: `c.isspace()`.
    public static func isSpace(_ c: Unicode.Scalar) -> Bool { inRanges(spaceRanges, c.value) }
    /// Python re's `\d`: `c.isdecimal()`.
    public static func isDigit(_ c: Unicode.Scalar) -> Bool { inRanges(digitRanges, c.value) }

    /// `re.findall(r"\w+", text)`
    public static func words(_ text: String) -> [String] {
        var out: [String] = []
        var cur = String.UnicodeScalarView()
        for c in text.unicodeScalars {
            if isWord(c) {
                cur.append(c)
            } else if !cur.isEmpty {
                out.append(String(cur))
                cur = String.UnicodeScalarView()
            }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }
}
