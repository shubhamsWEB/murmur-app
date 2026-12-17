// JSON as Python reads it, for the model adapters (starling/providers/, Starling @ e369e3e, MIT, Copyright (c) 2026
// Starling contributors; scripts/licenses/screen-agent-LICENSE.txt). Not a Python module of its own: the adapters lean
// on `json.loads`, on `str()` of what it returns and on how Python's dicts, lists and errors behave, and this is that,
// so a server's reply is read here as the Python reads it. Rust has the same in providers/pyjson.rs.
//
// - `STProvidersPyjson.loads` is `json.loads(text)` (CPython 3.13's scanner, iterative): ints and floats kept apart,
//   an int beyond Int64 kept as its digits, `NaN` and `Infinity` accepted, a repeated key keeps its first place and its
//   last value, and the error is Python's message and position. A lone surrogate from a `\ud800` escape reads as
//   U+FFFD (Swift strings cannot hold one).
// - `PyValue.pyStr` / `pyRepr` are Python's `str()` and `repr()`; `STProvidersPyjson.floatRepr` is `repr(float)`.
// - `PyException` is a Python exception raised while reading a malformed event ("'str' object has no attribute
//   'get'"), so the adapters fail as the Python fails.
// - `STProvidersPyjson.dumps` is `json.dumps(v, ensure_ascii=False, separators=(",", ":"))`: what httpx sends.

import Foundation

/// A value as `json.loads` gives it.
public indirect enum PyValue: Equatable, Sendable {
    case none
    case bool(Bool)
    case int(Int)
    /// An int beyond Int64, as its decimal digits (Python's ints have no limit).
    case bigInt(String)
    case float(Double)
    case str(String)
    case list([PyValue])
    case dict(PyValueDict)

    /// `type(v).__name__`
    public var typeName: String {
        switch self {
        case .none: return "NoneType"
        case .bool: return "bool"
        case .int, .bigInt: return "int"
        case .float: return "float"
        case .str: return "str"
        case .list: return "list"
        case .dict: return "dict"
        }
    }

    /// `bool(v)`
    public var truthy: Bool {
        switch self {
        case .none: return false
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .bigInt: return true
        case .float(let f): return f != 0
        case .str(let s): return !s.isEmpty
        case .list(let l): return !l.isEmpty
        case .dict(let d): return !d.isEmpty
        }
    }

    public var string: String? { if case .str(let s) = self { return s }; return nil }
    public var dict: PyValueDict? { if case .dict(let d) = self { return d }; return nil }

    /// `v.get(key)` on a dict; AttributeError on anything else.
    public func get(_ key: String) throws -> PyValue? {
        guard case .dict(let d) = self else { throw PyException.noAttribute(self, "get") }
        return d[key]
    }

    /// `key in v` for a dict.
    public func has(_ key: String) -> Bool {
        if case .dict(let d) = self { return d[key] != nil }
        return false
    }

    /// What a `for` loop over `v` sees: a dict's keys, a str's characters; TypeError for anything else.
    public func iter() throws -> [PyValue] {
        switch self {
        case .list(let l): return l
        case .dict(let d): return d.keys.map { .str($0) }
        case .str(let s): return s.unicodeScalars.map { .str(String($0)) }
        default: throw PyException("TypeError", "'\(typeName)' object is not iterable")
        }
    }

    /// `v or default`
    public func or(_ fallback: PyValue) -> PyValue { truthy ? self : fallback }

    /// `str(v)`
    public var pyStr: String {
        if case .str(let s) = self { return s }
        return pyRepr
    }

    /// `repr(v)`
    public var pyRepr: String {
        var out = ""
        write(&out)
        return out
    }

    private func write(_ out: inout String) {
        switch self {
        case .none: out += "None"
        case .bool(let b): out += b ? "True" : "False"
        case .int(let i): out += String(i)
        case .bigInt(let s): out += s
        case .float(let f): out += STProvidersPyjson.floatRepr(f)
        case .str(let s): out += STPy.repr(s)
        case .list(let l):
            out += "["
            for (i, x) in l.enumerated() {
                if i > 0 { out += ", " }
                x.write(&out)
            }
            out += "]"
        case .dict(let d):
            out += "{"
            for (i, (k, x)) in d.items.enumerated() {
                if i > 0 { out += ", " }
                out += STPy.repr(k) + ": "
                x.write(&out)
            }
            out += "}"
        }
    }
}

/// `x or default` for an optional value (a missing key reads as None).
public func pyOr(_ v: PyValue?, _ fallback: PyValue) -> PyValue {
    if let v, v.truthy { return v }
    return fallback
}

/// A dict of str keys in insertion order; setting a key that is there keeps its place.
public struct PyValueDict: Equatable, Sendable {
    public private(set) var items: [(String, PyValue)] = []

    public init() {}
    public init(_ items: [(String, PyValue)]) { for (k, v) in items { self[k] = v } }

    public var keys: [String] { items.map(\.0) }
    public var count: Int { items.count }
    public var isEmpty: Bool { items.isEmpty }

    public subscript(key: String) -> PyValue? {
        get { items.first { STPy.eq($0.0, key) }?.1 }
        set {
            if let i = items.firstIndex(where: { STPy.eq($0.0, key) }) {
                if let newValue { items[i].1 = newValue } else { items.remove(at: i) }
            } else if let newValue {
                items.append((key, newValue))
            }
        }
    }

    public static func == (a: PyValueDict, b: PyValueDict) -> Bool {
        a.items.count == b.items.count && a.items.allSatisfy { k, v in b[k] == v }
    }
}

extension PyValueDict: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, PyValue)...) { self.init(elements) }
}

/// A Python exception: its class name and `str()`.
public struct PyException: Error, STPyError, Equatable, CustomStringConvertible, Sendable {
    public var typeName: String
    public var message: String

    public init(_ typeName: String, _ message: String) {
        self.typeName = typeName
        self.message = message
    }

    /// `'str' object has no attribute 'get'`
    public static func noAttribute(_ v: PyValue, _ attr: String) -> PyException {
        PyException("AttributeError", "'\(v.typeName)' object has no attribute '\(attr)'")
    }

    public var pyTypeName: String { typeName }
    public var pyMessage: String { message }
    public var description: String { message }
}

/// `json.JSONDecodeError` (or the RecursionError of a reply nested too deep).
public struct PyJSONDecodeError: Error, STPyError, Equatable, CustomStringConvertible, Sendable {
    public var msg: String
    /// In code points, as Python counts.
    public var pos: Int
    public var lineno: Int
    public var colno: Int
    public var recursion: Bool

    public var pyTypeName: String { recursion ? "RecursionError" : "JSONDecodeError" }
    public var pyMessage: String { description }
    public var description: String { recursion ? msg : "\(msg): line \(lineno) column \(colno) (char \(pos))" }
}

public enum STProvidersPyjson {
    /// Python's nesting limit for `json.loads` (3.13, from a shallow stack).
    public static let maxDepth = 9998

    /// `repr(x)` of a float: the shortest digits that read back as `x`, written out in full from 1e-4 up to 1e16 and
    /// as an exponent of at least two digits beyond ("1e-05", "1e+16").
    public static func floatRepr(_ x: Double) -> String {
        if x.isNaN { return "nan" }
        if x.isInfinite { return x > 0 ? "inf" : "-inf" }
        if x == 0 { return x.sign == .minus ? "-0.0" : "0.0" }
        // Swift's description has the shortest round-trip digits; take them and the exponent from it.
        var d = x.description
        var neg = false
        if d.hasPrefix("-") { neg = true; d.removeFirst() }
        var exp = 0
        if let e = d.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            exp = Int(d[d.index(after: e)...]) ?? 0
            d = String(d[..<e])
        }
        var intPart = d, frac = ""
        if let dot = d.firstIndex(of: ".") {
            intPart = String(d[..<dot])
            frac = String(d[d.index(after: dot)...])
        }
        var digits = intPart + frac
        var point = intPart.count + exp  // decimal point position within `digits`
        while digits.hasPrefix("0") && digits.count > 1 { digits.removeFirst(); point -= 1 }
        while digits.hasSuffix("0") && digits.count > 1 { digits.removeLast() }
        let e10 = point - 1
        var out = neg ? "-" : ""
        if e10 >= -4 && e10 < 16 {
            if point <= 0 {
                out += "0." + String(repeating: "0", count: -point) + digits
            } else if digits.count <= point {
                out += digits + String(repeating: "0", count: point - digits.count) + ".0"
            } else {
                let i = digits.index(digits.startIndex, offsetBy: point)
                out += digits[..<i] + "." + digits[i...]
            }
        } else {
            out += String(digits.prefix(1))
            if digits.count > 1 { out += "." + digits.dropFirst() }
            out += "e" + (e10 < 0 ? "-" : "+") + (abs(e10) < 10 ? "0" : "") + String(abs(e10))
        }
        return out
    }

    /// `int(v)` for what a reply can hold.
    public static func int(_ v: PyValue) throws -> Int {
        switch v {
        case .int(let i): return i
        case .bigInt(let s): return s.hasPrefix("-") ? Int.min : Int.max
        case .bool(let b): return b ? 1 : 0
        case .float(let f) where f.isNaN: throw PyException("ValueError", "cannot convert float NaN to integer")
        case .float(let f) where f.isInfinite:
            throw PyException("OverflowError", "cannot convert float infinity to integer")
        case .float(let f): return f >= 9.2e18 ? Int.max : f <= -9.2e18 ? Int.min : Int(f.rounded(.towardZero))
        case .str(let s):
            guard let p = STPy.parseInt(s) else {
                throw PyException("ValueError", "invalid literal for int() with base 10: \(STPy.repr(s))")
            }
            return p.value
        default:
            throw PyException("TypeError",
                              "int() argument must be a string, a bytes-like object or a real number, not '\(v.typeName)'")
        }
    }

    // MARK: loads

    /// `json.loads(text)` for a str.
    public static func loads(_ text: String) throws -> PyValue {
        let s = Array(text.unicodeScalars)
        if s.first == "\u{FEFF}" { throw err(s, "Unexpected UTF-8 BOM (decode using utf-8-sig)", 0) }
        var r = Reader(s: s)
        let (v, end0) = try r.scan(skipWS(s, 0))
        let end = skipWS(s, end0)
        if end != s.count { throw err(s, "Extra data", end) }
        return v
    }

    /// `json.loads(body)` for bytes as httpx's `response.json()` passes them: UTF-8, a BOM allowed (a bad byte reads
    /// as U+FFFD here, where Python raises UnicodeDecodeError).
    public static func loads(bytes: Data) throws -> PyValue {
        var b = [UInt8](bytes)
        if b.starts(with: [0xEF, 0xBB, 0xBF]) { b.removeFirst(3) }
        return try loads(STProvidersHTTP.decodeUTF8(b))
    }

    static func err(_ s: [Unicode.Scalar], _ msg: String, _ pos: Int) -> PyJSONDecodeError {
        let before = s[..<min(pos, s.count)]
        let lineno = before.filter { $0 == "\n" }.count + 1
        let colno = before.lastIndex(of: "\n").map { pos - $0 } ?? pos + 1
        return PyJSONDecodeError(msg: msg, pos: pos, lineno: lineno, colno: colno, recursion: false)
    }

    static func skipWS(_ s: [Unicode.Scalar], _ i: Int) -> Int {
        var i = i
        while i < s.count, s[i] == " " || s[i] == "\t" || s[i] == "\n" || s[i] == "\r" { i += 1 }
        return i
    }

    private enum Container {
        case list([PyValue])
        case dict(PyValueDict, String)
    }

    private enum Found {
        case value(PyValue, Int)
        case open(Container, Int)
    }

    private struct Reader {
        let s: [Unicode.Scalar]

        func at(_ i: Int) -> Unicode.Scalar? { i < s.count ? s[i] : nil }

        func word(_ i: Int, _ w: String) -> Bool {
            let u = Array(w.unicodeScalars)
            return i + u.count <= s.count && Array(s[i..<(i + u.count)]) == u
        }

        mutating func scan(_ idx: Int) throws -> (PyValue, Int) {
            var stack: [Container] = []
            var found = try valueAt(idx)
            while true {
                var value: PyValue
                var i: Int
                switch found {
                case .value(let v, let j):
                    value = v
                    i = j
                case .open(let frame, let j):
                    if stack.count + 1 > maxDepth {
                        let what: String
                        if case .list = frame { what = "array" } else { what = "object" }
                        throw PyJSONDecodeError(
                            msg: "maximum recursion depth exceeded while decoding a JSON \(what) from a unicode string",
                            pos: j, lineno: 0, colno: 0, recursion: true)
                    }
                    switch frame {
                    case .list(let items):
                        let k = skipWS(s, j)
                        if at(k) == "]" {
                            value = .list(items)
                            i = k + 1
                        } else {
                            stack.append(.list(items))
                            found = try valueAt(k)
                            continue
                        }
                    case .dict(let d, _):
                        let k = skipWS(s, j)
                        if at(k) == "}" {
                            value = .dict(d)
                            i = k + 1
                        } else {
                            let (key, after) = try keyAt(k)
                            stack.append(.dict(d, key))
                            found = try valueAt(after)
                            continue
                        }
                    }
                }
                // A complete value: hand it to its container.
                var next: Found?
                while next == nil {
                    guard let top = stack.popLast() else { return (value, i) }
                    switch top {
                    case .list(var items):
                        items.append(value)
                        let j = skipWS(s, i)
                        if at(j) == "]" {
                            value = .list(items)
                            i = j + 1
                        } else if at(j) == "," {
                            let k = skipWS(s, j + 1)
                            if at(k) == "]" { throw err(s, "Illegal trailing comma before end of array", j) }
                            stack.append(.list(items))
                            next = try valueAt(k)
                        } else {
                            throw err(s, "Expecting ',' delimiter", j)
                        }
                    case .dict(var d, let key):
                        d[key] = value
                        let j = skipWS(s, i)
                        if at(j) == "}" {
                            value = .dict(d)
                            i = j + 1
                        } else if at(j) == "," {
                            let k = skipWS(s, j + 1)
                            if at(k) == "}" { throw err(s, "Illegal trailing comma before end of object", j) }
                            let (key2, after) = try keyAt(k)
                            stack.append(.dict(d, key2))
                            next = try valueAt(after)
                        } else {
                            throw err(s, "Expecting ',' delimiter", j)
                        }
                    }
                }
                found = next!
            }
        }

        func keyAt(_ j: Int) throws -> (String, Int) {
            guard at(j) == "\"" else { throw err(s, "Expecting property name enclosed in double quotes", j) }
            let (key, after) = try string(j + 1)
            let k = skipWS(s, after)
            guard at(k) == ":" else { throw err(s, "Expecting ':' delimiter", k) }
            return (key, skipWS(s, k + 1))
        }

        func valueAt(_ idx: Int) throws -> Found {
            guard let c = at(idx) else { throw err(s, "Expecting value", idx) }
            switch c {
            case "\"":
                let (str, end) = try string(idx + 1)
                return .value(.str(str), end)
            case "{": return .open(.dict(PyValueDict(), ""), skipWS(s, idx + 1))
            case "[": return .open(.list([]), idx + 1)
            case "n" where word(idx, "null"): return .value(.none, idx + 4)
            case "t" where word(idx, "true"): return .value(.bool(true), idx + 4)
            case "f" where word(idx, "false"): return .value(.bool(false), idx + 5)
            case "N" where word(idx, "NaN"): return .value(.float(.nan), idx + 3)
            case "I" where word(idx, "Infinity"): return .value(.float(.infinity), idx + 8)
            case "-" where word(idx, "-Infinity"): return .value(.float(-.infinity), idx + 9)
            default: return try number(idx)
            }
        }

        func digit(_ i: Int) -> Bool { i < s.count && s[i].value >= 0x30 && s[i].value <= 0x39 }

        func number(_ start: Int) throws -> Found {
            var idx = start
            if s[idx] == "-" {
                idx += 1
                if idx >= s.count { throw err(s, "Expecting value", start) }
            }
            if s[idx].value >= 0x31 && s[idx].value <= 0x39 {
                idx += 1
                while digit(idx) { idx += 1 }
            } else if s[idx] == "0" {
                idx += 1
            } else {
                throw err(s, "Expecting value", start)
            }
            var isFloat = false
            if idx + 1 < s.count && s[idx] == "." && digit(idx + 1) {
                isFloat = true
                idx += 2
                while digit(idx) { idx += 1 }
            }
            if idx + 1 < s.count && (s[idx] == "e" || s[idx] == "E") {
                let eStart = idx
                idx += 1
                if idx + 1 < s.count && (s[idx] == "-" || s[idx] == "+") { idx += 1 }
                while digit(idx) { idx += 1 }
                if digit(idx - 1) { isFloat = true } else { idx = eStart }
            }
            var text = String.UnicodeScalarView()
            text.append(contentsOf: s[start..<idx])
            let t = String(text)
            if isFloat { return .value(.float(Double(t) ?? .nan), idx) }
            if let i = Int(t) { return .value(.int(i), idx) }
            return .value(.bigInt(t), idx)
        }

        func hex4(_ from: Int) -> UInt32? {
            var v: UInt32 = 0
            for i in from..<(from + 4) {
                guard let d = Int(String(s[i]), radix: 16) else { return nil }
                v = v * 16 + UInt32(d)
            }
            return v
        }

        /// `scanstring`: the string whose opening quote is at `end - 1`.
        func string(_ start: Int) throws -> (String, Int) {
            let begin = start - 1
            var out = String.UnicodeScalarView()
            var end = start
            while true {
                var next = end
                var c: Unicode.Scalar = "\0"
                while next < s.count {
                    c = s[next]
                    if c == "\"" || c == "\\" { break }
                    if c.value <= 0x1F { throw err(s, "Invalid control character at", next) }
                    next += 1
                }
                if next >= s.count || (c != "\"" && c != "\\") { throw err(s, "Unterminated string starting at", begin) }
                out.append(contentsOf: s[end..<next])
                next += 1
                if c == "\"" { return (String(out), next) }
                if next == s.count { throw err(s, "Unterminated string starting at", begin) }
                let esc = s[next]
                if esc != "u" {
                    end = next + 1
                    switch esc {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "/": out.append("/")
                    case "b": out.append("\u{08}")
                    case "f": out.append("\u{0C}")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    default: throw err(s, "Invalid \\escape", end - 2)
                    }
                    continue
                }
                next += 1
                end = next + 4
                // Fewer than four characters left: CPython 3.13 reads `"A` as unterminated, `"\u004` as bad.
                if end > s.count { throw err(s, "Invalid \\uXXXX escape", next - 1) }
                guard var cp = hex4(next) else { throw err(s, "Invalid \\uXXXX escape", end - 5) }
                if (0xD800...0xDBFF).contains(cp) && end + 6 < s.count && s[end] == "\\" && s[end + 1] == "u" {
                    guard let c2 = hex4(end + 2) else { throw err(s, "Invalid \\uXXXX escape", end + 1) }
                    if (0xDC00...0xDFFF).contains(c2) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (c2 - 0xDC00)
                        end += 6
                    }
                }
                out.append(Unicode.Scalar(cp) ?? "\u{FFFD}")
            }
        }
    }

    // MARK: dumps

    /// `json.dumps(v, ensure_ascii=False, separators=(",", ":"))`: the body httpx sends for `json=v`.
    public static func dumps(_ v: PyValue) -> String {
        var out = ""
        dump(v, &out)
        return out
    }

    static func dump(_ v: PyValue, _ out: inout String) {
        switch v {
        case .none: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .bigInt(let s): out += s
        case .float(let f):
            if f.isNaN { out += "NaN" } else if f.isInfinite { out += f < 0 ? "-Infinity" : "Infinity" } else {
                out += floatRepr(f)
            }
        case .str(let s): out += STPy.jsonString(s, ensureAscii: false)
        case .list(let l):
            out += "["
            for (i, x) in l.enumerated() {
                if i > 0 { out += "," }
                dump(x, &out)
            }
            out += "]"
        case .dict(let d):
            out += "{"
            for (i, (k, x)) in d.items.enumerated() {
                if i > 0 { out += "," }
                out += STPy.jsonString(k, ensureAscii: false) + ":"
                dump(x, &out)
            }
            out += "}"
        }
    }

    // MARK: conversions

    /// From the brain's `STPyJSON` (a ToolSpec's schema, a frame's meta).
    public static func from(_ v: STPyJSON) -> PyValue {
        switch v {
        case .null: return .none
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .float(let f): return .float(f)
        case .string(let s): return .str(s)
        case .array(let a): return .list(a.map(from))
        case .object(let o): return .dict(PyValueDict(o.items.map { ($0.0, from($0.1)) }))
        }
    }

    /// To the brain's `STPyJSON` (an int beyond Int64 becomes the closest float).
    public static func toPyJSON(_ v: PyValue) -> STPyJSON {
        switch v {
        case .none: return .null
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .bigInt(let s): return .float(Double(s) ?? .nan)
        case .float(let f): return .float(f)
        case .str(let s): return .string(s)
        case .list(let l): return .array(l.map(toPyJSON))
        case .dict(let d): return .object(STPyDict(d.items.map { ($0.0, toPyJSON($0.1)) }))
        }
    }
}

extension PyValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral
{
    public init(stringLiteral value: String) { self = .str(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .float(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: PyValue...) { self = .list(elements) }
    public init(dictionaryLiteral elements: (String, PyValue)...) { self = .dict(PyValueDict(elements)) }
    public init(nilLiteral: ()) { self = .none }
}
