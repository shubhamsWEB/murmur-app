// Port of src/starling/safety/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt), and the Python text rules the safety package reads with.
//
// `starling.safety` re-exports SafetyGate, Verdict, KillSwitch and terminal_confirm; in Swift they are this module's
// own (Safety/SafetyGate.swift: `SafetyGate`, `Verdict`, `STSafetyGate.terminalConfirm`; Safety/Killswitch.swift:
// `KillSwitch`). What this file adds is how Python reads text, which the gate and the routines depend on word for
// word:
//
// - `STSafety.PyRe`: Python's `re` (sre) for the gate's patterns: a backtracking matcher with Python's semantics
//   (leftmost match, alternatives in order, lazy and possessive repeats, atomic groups, fixed-width look-behind that
//   may look before the search start), Python's `\w`, `\s`, `\d`, `\b` (Unicode, Python's tables), Python's
//   IGNORECASE (`i` also matches İ and ı, `k` the Kelvin sign, `s` the long s; `[a-z]` all of them), `^`/`$` with
//   and without MULTILINE, VERBOSE. Python's `re` has no step limit; this one stops after `stepLimit` steps and says
//   so (`.gaveUp`), and the gate then fails closed, as starling_gate (Rust) does at its backtrack limit.
// - `STSafety.PyStr`: the character tables this needs, written by the Python Starling runs on
//   (docs/starling-port/recorders/gate_unicode.py), so the Mac's own Unicode version never changes a verdict: `re`'s
//   \w, \s and \d, and str.isalpha() with the script a letter's Unicode name starts with (the fast path's field
//   names). Categories, lower() and casefold() come from PyUnicode (Decide/PyUnicode.swift), isprintable() from STPy.
//
// Only what the gate's and the routines' patterns use is supported; anything else (backreferences, named groups,
// conditionals, inline flags, a cased non-ASCII letter under IGNORECASE, a repeat of something that can match
// nothing) stops at compile time, so a new pattern fails the tests instead of matching differently.

import Foundation

/// `starling.safety`.
public enum STSafety {}

// MARK: - Python's str and unicodedata

extension STSafety {
    public enum PyStr {
        /// Code-point ranges, with an ASCII bitmap in front.
        public struct Table: Sendable {
            let a0: UInt64
            let a1: UInt64
            let lo: [UInt32]
            let hi: [UInt32]
            let tags: [UInt8]

            init(_ ranges: [(UInt32, UInt32, UInt8)]) {
                var a0: UInt64 = 0, a1: UInt64 = 0
                var lo: [UInt32] = [], hi: [UInt32] = [], tags: [UInt8] = []
                for (a, b, t) in ranges {
                    if a < 128 {
                        for c in a...min(b, 127) {
                            if c < 64 { a0 |= 1 << UInt64(c) } else { a1 |= 1 << UInt64(c - 64) }
                        }
                    }
                    lo.append(a)
                    hi.append(b)
                    tags.append(t)
                }
                self.a0 = a0
                self.a1 = a1
                self.lo = lo
                self.hi = hi
                self.tags = tags
            }

            /// The index of the range holding `c`, or nil.
            func find(_ c: UInt32) -> Int? {
                var l = 0, h = lo.count
                while l < h {
                    let m = (l + h) >> 1
                    if hi[m] < c { l = m + 1 } else { h = m }
                }
                return l < lo.count && lo[l] <= c ? l : nil
            }

            public func contains(_ c: UInt32) -> Bool {
                if c < 64 { return (a0 >> UInt64(c)) & 1 == 1 }
                if c < 128 { return (a1 >> UInt64(c - 64)) & 1 == 1 }
                return find(c) != nil
            }

            public func tag(_ c: UInt32) -> UInt8? {
                find(c).map { tags[$0] }
            }

            var ranges: [(UInt32, UInt32)] { (0..<lo.count).map { (lo[$0], hi[$0]) } }
        }

        static func parseRanges(_ text: String) -> [(UInt32, UInt32, UInt8)] {
            text.split(separator: ",").map { item in
                var tag: UInt8 = 0
                var span = Substring(item)
                if let colon = item.firstIndex(of: ":") {
                    tag = UInt8(item[item.index(after: colon)...])!
                    span = item[..<colon]
                }
                let parts = span.split(separator: "-")
                let a = UInt32(parts[0], radix: 16)!
                let b = parts.count > 1 ? UInt32(parts[1], radix: 16)! : a
                return (a, b, tag)
            }
        }

        static func parseMap(_ text: String) -> [UInt32: [UInt32]] {
            var out: [UInt32: [UInt32]] = [:]
            for item in text.split(separator: ",") {
                let colon = item.firstIndex(of: ":")!
                let cp = UInt32(item[..<colon], radix: 16)!
                out[cp] = item[item.index(after: colon)...].split(separator: " ").map { UInt32($0, radix: 16)! }
            }
            return out
        }

        /// isalpha, tagged with the script (1-based index into `scripts`, 0 for another) its name starts with.
        public static let alpha = Table(parseRanges(alphaText))
        /// The scripts the alpha tags name (`_KNOWN_SCRIPTS` in safety/gate.py).
        public static let scripts = ["LATIN", "CYRILLIC", "ARABIC", "DEVANAGARI", "CJK", "HIRAGANA", "KATAKANA", "HANGUL"]
        /// `re`'s \w: isalnum() or "_".
        public static let word = Table(parseRanges(wordText))
        /// `re`'s \s and str.isspace().
        public static let space = Table(parseRanges(spaceText))
        /// Category Nd (`re`'s \d, str.isdecimal()).
        public static let digit = Table(parseRanges(digitText))

        public static func scalars(_ s: String) -> [UInt32] { s.unicodeScalars.map(\.value) }

        public static func string<C: Collection>(_ a: C) -> String where C.Element == UInt32 {
            var s = String.UnicodeScalarView()
            for c in a { if let u = Unicode.Scalar(c) { s.append(u) } }
            return String(s)
        }

        /// One character's str.isalpha().
        public static func isAlpha(_ c: UInt32) -> Bool { alpha.contains(c) }

        /// The `_KNOWN_SCRIPTS` entry `unicodedata.name(ch)` starts with, for a letter (isalpha): "" for a letter of
        /// another script, nil for a character that is not a letter.
        public static func script(_ c: UInt32) -> String? {
            guard let t = alpha.tag(c) else { return nil }
            return t == 0 ? "" : scripts[Int(t) - 1]
        }

        /// str.isalpha(): not empty, every character a letter.
        public static func isalpha(_ s: String) -> Bool {
            let a = scalars(s)
            return !a.isEmpty && a.allSatisfy(isAlpha)
        }
    }
}

// MARK: - Python's re

extension STSafety {
    /// A Python `re` pattern (see the top of this file for what is supported).
    public final class PyRe: @unchecked Sendable {
        public struct Flags: OptionSet, Sendable {
            public let rawValue: Int
            public init(rawValue: Int) { self.rawValue = rawValue }
            public static let ignoreCase = Flags(rawValue: 1)
            public static let multiline = Flags(rawValue: 2)
            public static let verbose = Flags(rawValue: 4)
            public static let dotall = Flags(rawValue: 8)
        }

        public enum Outcome: Equatable, Sendable {
            case match(Int, Int)
            case none
            /// More than `stepLimit` steps without an answer (Python would have gone on).
            case gaveUp
        }

        /// Steps per search before giving up (starling_gate's BACKTRACK_LIMIT; Python has none).
        public static let stepLimit = 50_000_000

        // A set of characters: an ASCII bitmap and sorted, disjoint ranges above it.
        struct CharSet {
            var a0: UInt64 = 0
            var a1: UInt64 = 0
            var lo: [UInt32] = []
            var hi: [UInt32] = []
            var negated = false

            init(_ ranges: [(UInt32, UInt32)], negated: Bool = false) {
                self.negated = negated
                for (a, b) in PyRe.merge(ranges) {
                    if a < 128 {
                        for c in a...min(b, 127) {
                            if c < 64 { a0 |= 1 << UInt64(c) } else { a1 |= 1 << UInt64(c - 64) }
                        }
                    }
                    if b >= 128 {
                        lo.append(max(a, 128))
                        hi.append(b)
                    }
                }
            }

            @inline(__always) func contains(_ c: UInt32) -> Bool {
                var r: Bool
                if c < 64 {
                    r = (a0 >> UInt64(c)) & 1 == 1
                } else if c < 128 {
                    r = (a1 >> UInt64(c - 64)) & 1 == 1
                } else {
                    var l = 0, h = lo.count
                    while l < h {
                        let m = (l + h) >> 1
                        if hi[m] < c { l = m + 1 } else { h = m }
                    }
                    r = l < lo.count && lo[l] <= c
                }
                return r != negated
            }
        }

        static func merge(_ ranges: [(UInt32, UInt32)]) -> [(UInt32, UInt32)] {
            let s = ranges.sorted { $0.0 < $1.0 }
            var out: [(UInt32, UInt32)] = []
            for (a, b) in s {
                if let last = out.last, a <= last.1 &+ 1 {
                    out[out.count - 1].1 = max(last.1, b)
                } else {
                    out.append((a, b))
                }
            }
            return out
        }

        static func complement(_ ranges: [(UInt32, UInt32)]) -> [(UInt32, UInt32)] {
            var out: [(UInt32, UInt32)] = []
            var next: UInt32 = 0
            for (a, b) in merge(ranges) {
                if a > next { out.append((next, a - 1)) }
                next = b + 1
            }
            if next <= 0x10FFFF { out.append((next, 0x10FFFF)) }
            return out
        }

        enum Quant { case greedy, lazy, possessive }

        enum At {
            case beginning, beginningLine, end, endLine, endString, boundary, notBoundary
        }

        indirect enum Node {
            case set(CharSet)
            case seq([Node])
            case alt([Node])
            case rep(Node, Int, Int, Quant)  // max Int.max: no upper bound
            case atomic(Node)
            case look(Node, ahead: Bool, negated: Bool)
            case at(At)
        }

        enum Inst {
            case set(Int)
            case split(Int, Int)
            case jmp(Int)
            case alt(Int)
            case at(At)
            case look(Int, ahead: Bool, negated: Bool, width: Int)
            case atomic(Int)
            case match
        }

        // The first characters a node can start with, and whether it can match nothing.
        struct First {
            var sets: [CharSet] = []
            var nullable = false

            func admits(_ c: UInt32?) -> Bool {
                guard let c else { return nullable }
                return nullable || sets.contains { $0.contains(c) }
            }
        }

        struct AltTable {
            var targets: [Int]
            var firsts: [First]
            var ascii: [[Int]]  // for each ASCII character, the targets that may start with it, in order
            var atEnd: [Int]

            func candidates(_ c: UInt32?) -> [Int] {
                guard let c else { return atEnd }
                if c < 128 { return ascii[Int(c)] }
                var out: [Int] = []
                for (i, f) in firsts.enumerated() where f.admits(c) { out.append(targets[i]) }
                return out
            }
        }

        let source: String
        private var sets: [CharSet] = []
        private var progs: [[Inst]] = []
        private var alts: [AltTable] = []
        private var first = First()
        private var asciiFirst: (UInt64, UInt64) = (0, 0)
        private var anchored = false

        public init(_ pattern: String, _ flags: Flags = []) {
            source = pattern
            var p = Parser(Array(pattern.unicodeScalars.map(\.value)), flags)
            let node = p.parseAll()
            first = PyRe.first(node)
            for c in 0..<128 where first.admits(UInt32(c)) {
                if c < 64 { asciiFirst.0 |= 1 << UInt64(c) } else { asciiFirst.1 |= 1 << UInt64(c - 64) }
            }
            anchored = PyRe.startsAnchored(node)
            progs.append([])
            var code: [Inst] = []
            compile(node, into: &code)
            code.append(.match)
            progs[0] = code
        }

        // MARK: compile

        private func newProgram(_ node: Node) -> Int {
            let idx = progs.count
            progs.append([])
            var code: [Inst] = []
            compile(node, into: &code)
            code.append(.match)
            progs[idx] = code
            return idx
        }

        private func compile(_ node: Node, into code: inout [Inst]) {
            switch node {
            case .set(let s):
                sets.append(s)
                code.append(.set(sets.count - 1))
            case .seq(let items):
                for n in items { compile(n, into: &code) }
            case .alt(let branches):
                if branches.count == 1 {
                    compile(branches[0], into: &code)
                    return
                }
                let k = alts.count
                alts.append(AltTable(targets: [], firsts: [], ascii: [], atEnd: []))
                code.append(.alt(k))
                var targets: [Int] = []
                var jumps: [Int] = []
                for b in branches {
                    targets.append(code.count)
                    compile(b, into: &code)
                    jumps.append(code.count)
                    code.append(.jmp(-1))
                }
                for j in jumps { code[j] = .jmp(code.count) }
                let firsts = branches.map(PyRe.first)
                var ascii: [[Int]] = []
                for c in 0..<128 {
                    ascii.append(targets.indices.filter { firsts[$0].admits(UInt32(c)) }.map { targets[$0] })
                }
                let atEnd = targets.indices.filter { firsts[$0].nullable }.map { targets[$0] }
                alts[k] = AltTable(targets: targets, firsts: firsts, ascii: ascii, atEnd: atEnd)
            case .rep(let body, let lo, let hi, let q):
                if q == .possessive {
                    compile(.atomic(.rep(body, lo, hi, .greedy)), into: &code)
                    return
                }
                precondition(!(PyRe.first(body).nullable && hi > 1), "PyRe: a repeat of something that can match nothing")
                for _ in 0..<lo { compile(body, into: &code) }
                if hi == Int.max {
                    let loop = code.count
                    code.append(.split(-1, -1))
                    compile(body, into: &code)
                    code.append(.jmp(loop))
                    let exit = code.count
                    code[loop] = q == .greedy ? .split(loop + 1, exit) : .split(exit, loop + 1)
                } else if hi > lo {
                    var splits: [Int] = []
                    for _ in lo..<hi {
                        splits.append(code.count)
                        code.append(.split(-1, -1))
                        compile(body, into: &code)
                    }
                    let end = code.count
                    for s in splits { code[s] = q == .greedy ? .split(s + 1, end) : .split(end, s + 1) }
                }
            case .atomic(let inner):
                code.append(.atomic(newProgram(inner)))
            case .look(let inner, let ahead, let negated):
                var width = 0
                if !ahead {
                    guard let w = PyRe.width(inner) else { preconditionFailure("PyRe: look-behind requires a fixed width") }
                    width = w
                }
                code.append(.look(newProgram(inner), ahead: ahead, negated: negated, width: width))
            case .at(let a):
                code.append(.at(a))
            }
        }

        static func first(_ node: Node) -> First {
            switch node {
            case .set(let s):
                return First(sets: [s], nullable: false)
            case .seq(let items):
                var f = First(sets: [], nullable: true)
                for n in items {
                    let g = first(n)
                    f.sets += g.sets
                    if !g.nullable {
                        f.nullable = false
                        return f
                    }
                }
                return f
            case .alt(let branches):
                var f = First(sets: [], nullable: false)
                for b in branches {
                    let g = first(b)
                    f.sets += g.sets
                    f.nullable = f.nullable || g.nullable
                }
                return f
            case .rep(let body, let lo, _, _):
                var f = first(body)
                if lo == 0 { f.nullable = true }
                return f
            case .atomic(let inner):
                return first(inner)
            case .look, .at:
                return First(sets: [], nullable: true)
            }
        }

        static func width(_ node: Node) -> Int? {
            switch node {
            case .set: return 1
            case .seq(let items):
                var w = 0
                for n in items {
                    guard let x = width(n) else { return nil }
                    w += x
                }
                return w
            case .alt(let branches):
                let ws = branches.map(width)
                guard let w = ws.first ?? 0, ws.allSatisfy({ $0 == w }) else { return nil }
                return w
            case .rep(let body, let lo, let hi, _):
                guard lo == hi, let w = width(body) else { return nil }
                return w * lo
            case .atomic(let inner): return width(inner)
            case .look, .at: return 0
            }
        }

        static func startsAnchored(_ node: Node) -> Bool {
            switch node {
            case .at(.beginning): return true
            case .seq(let items): return items.first.map(startsAnchored) ?? false
            case .alt(let branches): return !branches.isEmpty && branches.allSatisfy(startsAnchored)
            case .atomic(let inner): return startsAnchored(inner)
            default: return false
            }
        }

        // MARK: match

        final class Ctx {
            let text: [UInt32]
            let n: Int
            var steps = 0
            var gaveUp = false
            init(_ text: [UInt32]) {
                self.text = text
                n = text.count
            }
        }

        @inline(__always) private func isWord(_ ctx: Ctx, _ i: Int) -> Bool {
            i >= 0 && i < ctx.n && PyStr.word.contains(ctx.text[i])
        }

        private func check(_ a: At, _ pos: Int, _ ctx: Ctx) -> Bool {
            switch a {
            case .beginning: return pos == 0
            case .beginningLine: return pos == 0 || ctx.text[pos - 1] == 10
            case .end: return pos == ctx.n || (pos == ctx.n - 1 && ctx.text[pos] == 10)
            case .endLine: return pos == ctx.n || ctx.text[pos] == 10
            case .endString: return pos == ctx.n
            case .boundary:
                if ctx.n == 0 { return false }
                return isWord(ctx, pos - 1) != isWord(ctx, pos)
            case .notBoundary:
                if ctx.n == 0 { return false }
                return isWord(ctx, pos - 1) == isWord(ctx, pos)
            }
        }

        /// Runs program `p` at `start`: the end of the first match in Python's order, or -1.
        private func exec(_ p: Int, _ start: Int, _ ctx: Ctx) -> Int {
            let prog = progs[p]
            var stack: [Int] = []
            var pc = 0
            var pos = start
            while true {
                ctx.steps += 1
                if ctx.steps > PyRe.stepLimit {
                    ctx.gaveUp = true
                    return -1
                }
                var ok = true
                switch prog[pc] {
                case .set(let s):
                    if pos < ctx.n && sets[s].contains(ctx.text[pos]) {
                        pos += 1
                        pc += 1
                    } else {
                        ok = false
                    }
                case .split(let a, let b):
                    stack.append(b)
                    stack.append(pos)
                    pc = a
                case .jmp(let a):
                    pc = a
                case .alt(let k):
                    let cands = alts[k].candidates(pos < ctx.n ? ctx.text[pos] : nil)
                    if cands.isEmpty {
                        ok = false
                    } else {
                        var i = cands.count - 1
                        while i > 0 {
                            stack.append(cands[i])
                            stack.append(pos)
                            i -= 1
                        }
                        pc = cands[0]
                    }
                case .at(let a):
                    if check(a, pos, ctx) { pc += 1 } else { ok = false }
                case .look(let q, let ahead, let negated, let width):
                    let hit: Bool
                    if ahead {
                        hit = exec(q, pos, ctx) >= 0
                    } else {
                        hit = pos - width >= 0 && exec(q, pos - width, ctx) >= 0
                    }
                    if ctx.gaveUp { return -1 }
                    if hit != negated { pc += 1 } else { ok = false }
                case .atomic(let q):
                    let e = exec(q, pos, ctx)
                    if ctx.gaveUp { return -1 }
                    if e >= 0 {
                        pos = e
                        pc += 1
                    } else {
                        ok = false
                    }
                case .match:
                    return pos
                }
                if !ok {
                    guard let back = stack.popLast() else { return -1 }
                    pos = back
                    pc = stack.removeLast()
                }
            }
        }

        @inline(__always) private func mayStart(_ c: UInt32) -> Bool {
            if first.nullable { return true }
            if c < 64 { return (asciiFirst.0 >> UInt64(c)) & 1 == 1 }
            if c < 128 { return (asciiFirst.1 >> UInt64(c - 64)) & 1 == 1 }
            return first.admits(c)
        }

        private func search(_ ctx: Ctx, from: Int) -> Outcome {
            if from > ctx.n { return .none }
            let last = anchored ? min(from, 0) : ctx.n
            var start = from
            while start <= last {
                if start < ctx.n ? mayStart(ctx.text[start]) : first.nullable {
                    let e = exec(0, start, ctx)
                    if ctx.gaveUp { return .gaveUp }
                    if e >= 0 { return .match(start, e) }
                }
                start += 1
            }
            return .none
        }

        /// `pattern.search(text, pos)`, on code points.
        public func search(_ text: [UInt32], from: Int = 0) -> Outcome {
            search(Ctx(text), from: from)
        }

        public func search(_ text: String) -> Outcome { search(PyStr.scalars(text)) }

        /// Whether `search` finds a match; a search that gives up counts as a match (fails closed).
        public func found(_ text: String) -> Bool { search(text) != .none }

        public func found(_ text: [UInt32]) -> Bool { search(text) != .none }

        /// `pattern.finditer(text)` for a pattern that never matches the empty string: each match's span, then
        /// `.gaveUp` last when a search gave up.
        public func finditer(_ text: [UInt32]) -> [Outcome] {
            let ctx = Ctx(text)
            var out: [Outcome] = []
            var pos = 0
            while true {
                let r = search(ctx, from: pos)
                switch r {
                case .none: return out
                case .gaveUp:
                    out.append(.gaveUp)
                    return out
                case .match(let s, let e):
                    precondition(e > s, "PyRe.finditer: empty match")
                    out.append(r)
                    pos = e
                }
            }
        }

        /// `pattern.sub(repl, text)` for a pattern that never matches the empty string; `repl` gets the text and
        /// the match's span. A search that gives up leaves the rest of the text as it is, and `gaveUp` says so.
        public func sub(_ text: [UInt32], _ repl: ([UInt32], Int, Int) -> [UInt32]) -> (text: [UInt32], gaveUp: Bool) {
            let ctx = Ctx(text)
            var out: [UInt32] = []
            var pos = 0
            while true {
                switch search(ctx, from: pos) {
                case .none:
                    out += text[pos...]
                    return (out, false)
                case .gaveUp:
                    out += text[pos...]
                    return (out, true)
                case .match(let s, let e):
                    precondition(e > s, "PyRe.sub: empty match")
                    out += text[pos..<s]
                    out += repl(text, s, e)
                    pos = e
                }
            }
        }

        // MARK: parse (sre_parse)

        struct Parser {
            let p: [UInt32]
            var i = 0
            let flags: Flags

            init(_ p: [UInt32], _ flags: Flags) {
                self.p = p
                self.flags = flags
            }

            var ignoreCase: Bool { flags.contains(.ignoreCase) }

            func peek(_ k: Int = 0) -> UInt32? { i + k < p.count ? p[i + k] : nil }

            static func ch(_ s: Unicode.Scalar) -> UInt32 { s.value }

            mutating func parseAll() -> Node {
                let n = parseAlt()
                precondition(i == p.count, "PyRe: unbalanced parenthesis at \(i)")
                return n
            }

            mutating func parseAlt() -> Node {
                var branches = [parseSeq()]
                while peek() == 0x7C {  // |
                    i += 1
                    branches.append(parseSeq())
                }
                return branches.count == 1 ? branches[0] : .alt(branches)
            }

            static let verboseSpace: Set<UInt32> = [0x20, 0x09, 0x0A, 0x0D, 0x0B, 0x0C]

            mutating func parseSeq() -> Node {
                var items: [Node] = []
                while let c = peek(), c != 0x7C, c != 0x29 {  // | )
                    i += 1
                    if flags.contains(.verbose) {
                        if Parser.verboseSpace.contains(c) { continue }
                        if c == 0x23 {  // #
                            while let d = peek(), d != 0x0A { i += 1 }
                            continue
                        }
                    }
                    switch c {
                    case 0x5C:  // backslash
                        items.append(escape())
                    case 0x5B:  // [
                        items.append(.set(charClass()))
                    case 0x2A, 0x2B, 0x3F, 0x7B:  // * + ? {
                        var lo = 0, hi = Int.max
                        if c == 0x2B { lo = 1 } else if c == 0x3F { hi = 1 } else if c == 0x7B {
                            guard let r = braces() else {
                                items.append(literal(c))
                                continue
                            }
                            (lo, hi) = r
                        }
                        guard let last = items.popLast() else { preconditionFailure("PyRe: nothing to repeat") }
                        if case .rep = last { preconditionFailure("PyRe: multiple repeat") }
                        if case .at = last { preconditionFailure("PyRe: nothing to repeat") }
                        var q = Quant.greedy
                        if peek() == 0x3F {
                            i += 1
                            q = .lazy
                        } else if peek() == 0x2B {
                            i += 1
                            q = .possessive
                        }
                        items.append(.rep(last, lo, hi, q))
                    case 0x2E:  // .
                        let ranges: [(UInt32, UInt32)] = flags.contains(.dotall) ? [(0, 0x10FFFF)] : [(0, 9), (11, 0x10FFFF)]
                        items.append(.set(CharSet(ranges)))
                    case 0x5E:  // ^
                        items.append(.at(flags.contains(.multiline) ? .beginningLine : .beginning))
                    case 0x24:  // $
                        items.append(.at(flags.contains(.multiline) ? .endLine : .end))
                    case 0x28:  // (
                        items.append(group())
                    default:
                        items.append(literal(c))
                    }
                }
                return items.count == 1 ? items[0] : .seq(items)
            }

            /// `{m,n}` after `{`; nil (and the position kept) when it is a literal `{`.
            mutating func braces() -> (Int, Int)? {
                let here = i
                if peek() == 0x7D { return nil }
                var lo = "", hi = ""
                while let d = peek(), (0x30...0x39).contains(d) {
                    lo.unicodeScalars.append(Unicode.Scalar(d)!)
                    i += 1
                }
                if peek() == 0x2C {
                    i += 1
                    while let d = peek(), (0x30...0x39).contains(d) {
                        hi.unicodeScalars.append(Unicode.Scalar(d)!)
                        i += 1
                    }
                } else {
                    hi = lo
                }
                guard peek() == 0x7D else {
                    i = here
                    return nil
                }
                i += 1
                return (lo.isEmpty ? 0 : Int(lo)!, hi.isEmpty ? Int.max : Int(hi)!)
            }

            mutating func group() -> Node {
                var kind = ":"
                var capturing = true
                if peek() == 0x3F {  // ?
                    i += 1
                    capturing = false
                    guard let c = peek() else { preconditionFailure("PyRe: unexpected end of pattern") }
                    switch c {
                    case 0x3A: kind = ":"; i += 1
                    case 0x3D: kind = "="; i += 1
                    case 0x21: kind = "!"; i += 1
                    case 0x3E: kind = ">"; i += 1
                    case 0x23:  // (?#...)
                        while let d = peek(), d != 0x29 { i += 1 }
                        i += 1
                        return .seq([])
                    case 0x3C:
                        i += 1
                        if peek() == 0x3D { kind = "<=" } else if peek() == 0x21 { kind = "<!" } else {
                            preconditionFailure("PyRe: named groups are not supported")
                        }
                        i += 1
                    default:
                        preconditionFailure("PyRe: (?\(Unicode.Scalar(c).map(String.init) ?? "?") is not supported")
                    }
                }
                _ = capturing  // groups are not reported: the gate reads whole matches only
                let inner = parseAlt()
                precondition(peek() == 0x29, "PyRe: missing )")
                i += 1
                switch kind {
                case "=": return .look(inner, ahead: true, negated: false)
                case "!": return .look(inner, ahead: true, negated: true)
                case "<=": return .look(inner, ahead: false, negated: false)
                case "<!": return .look(inner, ahead: false, negated: true)
                case ">": return .atomic(inner)
                default: return inner
                }
            }

            /// A literal character, case-folded like Python under IGNORECASE.
            func literal(_ c: UInt32) -> Node {
                .set(CharSet(fold([(c, c)])))
            }

            /// Python's IGNORECASE for literal members: an ASCII letter matches both cases, `i` also İ and ı, `k`
            /// the Kelvin sign and `s` the long s (sre's lower() and its ignore-case fixes).
            func fold(_ ranges: [(UInt32, UInt32)]) -> [(UInt32, UInt32)] {
                guard ignoreCase else { return ranges }
                var out = ranges
                for (a, b) in ranges {
                    precondition(b < 128 || !PyRe.cased(a, b), "PyRe: a cased non-ASCII letter under IGNORECASE")
                    guard a < 128 else { continue }
                    for c in a...min(b, 127) {
                        var lowerC = c
                        if (0x41...0x5A).contains(c) { lowerC = c + 32; out.append((lowerC, lowerC)) }
                        if (0x61...0x7A).contains(c) { out.append((c - 32, c - 32)) }
                        switch lowerC {
                        case 0x69: out += [(0x130, 0x131)]
                        case 0x6B: out += [(0x212A, 0x212A)]
                        case 0x73: out += [(0x17F, 0x17F)]
                        default: break
                        }
                    }
                }
                return out
            }

            mutating func escapeCode() -> UInt32? {
                guard let c = peek() else { preconditionFailure("PyRe: pattern ends in a backslash") }
                i += 1
                switch c {
                case 0x61: return 7  // \a
                case 0x66: return 12  // \f
                case 0x6E: return 10  // \n
                case 0x72: return 13  // \r
                case 0x74: return 9  // \t
                case 0x76: return 11  // \v
                case 0x78: return hex(2)  // \x
                case 0x75: return hex(4)  // \u
                case 0x55: return hex(8)  // \U
                case 0x30:  // \0 and octal
                    var v: UInt32 = 0
                    var k = 0
                    while k < 2, let d = peek(), (0x30...0x37).contains(d) {
                        v = v * 8 + d - 0x30
                        i += 1
                        k += 1
                    }
                    return v
                default:
                    i -= 1
                    return nil
                }
            }

            mutating func hex(_ n: Int) -> UInt32 {
                var v: UInt32 = 0
                for _ in 0..<n {
                    guard let d = peek(), let x = UInt32(String(Unicode.Scalar(d)!), radix: 16) else {
                        preconditionFailure("PyRe: bad escape")
                    }
                    v = v * 16 + x
                    i += 1
                }
                return v
            }

            mutating func escape() -> Node {
                if let code = escapeCode() { return literal(code) }
                let c = peek()!
                i += 1
                switch c {
                case 0x77: return .set(CharSet(PyStr.word.ranges))  // \w
                case 0x57: return .set(CharSet(PyStr.word.ranges, negated: true))  // \W
                case 0x73: return .set(CharSet(PyStr.space.ranges))  // \s
                case 0x53: return .set(CharSet(PyStr.space.ranges, negated: true))  // \S
                case 0x64: return .set(CharSet(PyStr.digit.ranges))  // \d
                case 0x44: return .set(CharSet(PyStr.digit.ranges, negated: true))  // \D
                case 0x62: return .at(.boundary)  // \b
                case 0x42: return .at(.notBoundary)  // \B
                case 0x41: return .at(.beginning)  // \A
                case 0x5A: return .at(.endString)  // \Z
                default:
                    precondition(
                        !((0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c)),
                        "PyRe: escape \\\(Unicode.Scalar(c)!) is not supported")
                    return literal(c)
                }
            }

            /// One member inside `[...]`: a character, or a category (its ranges).
            enum Member {
                case char(UInt32)
                case category([(UInt32, UInt32)])
            }

            mutating func classMember(_ c: UInt32) -> Member {
                guard c == 0x5C else { return .char(c) }
                if peek() == 0x62 {  // \b in a class is backspace
                    i += 1
                    return .char(8)
                }
                if let code = escapeCode() { return .char(code) }
                let e = peek()!
                i += 1
                switch e {
                case 0x77: return .category(PyStr.word.ranges)
                case 0x57: return .category(PyRe.complement(PyStr.word.ranges))
                case 0x73: return .category(PyStr.space.ranges)
                case 0x53: return .category(PyRe.complement(PyStr.space.ranges))
                case 0x64: return .category(PyStr.digit.ranges)
                case 0x44: return .category(PyRe.complement(PyStr.digit.ranges))
                default:
                    precondition(
                        !((0x30...0x39).contains(e) || (0x41...0x5A).contains(e) || (0x61...0x7A).contains(e)),
                        "PyRe: escape \\\(Unicode.Scalar(e)!) in a class is not supported")
                    return .char(e)
                }
            }

            mutating func charClass() -> CharSet {
                var negated = false
                if peek() == 0x5E {
                    negated = true
                    i += 1
                }
                var literals: [(UInt32, UInt32)] = []
                var categories: [(UInt32, UInt32)] = []
                var any = false
                while true {
                    guard let c = peek() else { preconditionFailure("PyRe: unterminated character set") }
                    i += 1
                    if c == 0x5D && any { break }  // ]
                    any = true
                    let m1 = classMember(c)
                    if peek() == 0x2D {  // potential range
                        i += 1
                        guard let that = peek() else { preconditionFailure("PyRe: unterminated character set") }
                        i += 1
                        if that == 0x5D {
                            switch m1 {
                            case .char(let x): literals.append((x, x))
                            case .category(let r): categories += r
                            }
                            literals.append((0x2D, 0x2D))
                            break
                        }
                        let m2 = classMember(that)
                        guard case .char(let lo) = m1, case .char(let hi) = m2, lo <= hi else {
                            preconditionFailure("PyRe: bad character range")
                        }
                        literals.append((lo, hi))
                    } else {
                        switch m1 {
                        case .char(let x): literals.append((x, x))
                        case .category(let r): categories += r
                        }
                    }
                }
                return CharSet(fold(literals) + categories, negated: negated)
            }
        }

        /// Whether a range holds a cased letter (isupper or islower in Python's tables).
        static func cased(_ a: UInt32, _ b: UInt32) -> Bool {
            for c in a...b {
                if let u = Unicode.Scalar(c), STPy.isUpper(u) || STPy.isLower(u) { return true }
            }
            return false
        }
    }
}

// MARK: - Tables

extension STSafety.PyStr {
    // Generated by docs/starling-port/recorders/gate_unicode.py from Python 3.13.18 (unidata 15.1.0). Do not edit.
    static let alphaText: String = """
        41-5A:1,61-7A:1,AA:0,B5:0,BA:0,C0-D6:1,D8-F6:1,F8-2AF:1,2B0-2C1:0,2C6-2D1:0,2E0-2E4:0,2EC:0,2EE:0,370-374:0,37\
        6-377:0,37A-37D:0,37F:0,386:0,388-38A:0,38C:0,38E-3A1:0,3A3-3F5:0,3F7-3FF:0,400-481:2,48A-52F:2,531-556:0,559:\
        0,560-588:0,5D0-5EA:0,5EF-5F2:0,620-64A:3,66E-66F:3,671-6D3:3,6D5:3,6E5-6E6:3,6EE-6EF:3,6FA-6FC:3,6FF:3,710:0,\
        712-72F:0,74D-74F:0,750-77F:3,780-7A5:0,7B1:0,7CA-7EA:0,7F4-7F5:0,7FA:0,800-815:0,81A:0,824:0,828:0,840-858:0,\
        860-86A:0,870-887:3,889-88E:3,8A0-8C9:3,904-939:4,93D:4,950:4,958-961:4,971-97F:4,980:0,985-98C:0,98F-990:0,99\
        3-9A8:0,9AA-9B0:0,9B2:0,9B6-9B9:0,9BD:0,9CE:0,9DC-9DD:0,9DF-9E1:0,9F0-9F1:0,9FC:0,A05-A0A:0,A0F-A10:0,A13-A28:\
        0,A2A-A30:0,A32-A33:0,A35-A36:0,A38-A39:0,A59-A5C:0,A5E:0,A72-A74:0,A85-A8D:0,A8F-A91:0,A93-AA8:0,AAA-AB0:0,AB\
        2-AB3:0,AB5-AB9:0,ABD:0,AD0:0,AE0-AE1:0,AF9:0,B05-B0C:0,B0F-B10:0,B13-B28:0,B2A-B30:0,B32-B33:0,B35-B39:0,B3D:\
        0,B5C-B5D:0,B5F-B61:0,B71:0,B83:0,B85-B8A:0,B8E-B90:0,B92-B95:0,B99-B9A:0,B9C:0,B9E-B9F:0,BA3-BA4:0,BA8-BAA:0,\
        BAE-BB9:0,BD0:0,C05-C0C:0,C0E-C10:0,C12-C28:0,C2A-C39:0,C3D:0,C58-C5A:0,C5D:0,C60-C61:0,C80:0,C85-C8C:0,C8E-C9\
        0:0,C92-CA8:0,CAA-CB3:0,CB5-CB9:0,CBD:0,CDD-CDE:0,CE0-CE1:0,CF1-CF2:0,D04-D0C:0,D0E-D10:0,D12-D3A:0,D3D:0,D4E:\
        0,D54-D56:0,D5F-D61:0,D7A-D7F:0,D85-D96:0,D9A-DB1:0,DB3-DBB:0,DBD:0,DC0-DC6:0,E01-E30:0,E32-E33:0,E40-E46:0,E8\
        1-E82:0,E84:0,E86-E8A:0,E8C-EA3:0,EA5:0,EA7-EB0:0,EB2-EB3:0,EBD:0,EC0-EC4:0,EC6:0,EDC-EDF:0,F00:0,F40-F47:0,F4\
        9-F6C:0,F88-F8C:0,1000-102A:0,103F:0,1050-1055:0,105A-105D:0,1061:0,1065-1066:0,106E-1070:0,1075-1081:0,108E:0\
        ,10A0-10C5:0,10C7:0,10CD:0,10D0-10FA:0,10FC-10FF:0,1100-11FF:8,1200-1248:0,124A-124D:0,1250-1256:0,1258:0,125A\
        -125D:0,1260-1288:0,128A-128D:0,1290-12B0:0,12B2-12B5:0,12B8-12BE:0,12C0:0,12C2-12C5:0,12C8-12D6:0,12D8-1310:0\
        ,1312-1315:0,1318-135A:0,1380-138F:0,13A0-13F5:0,13F8-13FD:0,1401-166C:0,166F-167F:0,1681-169A:0,16A0-16EA:0,1\
        6F1-16F8:0,1700-1711:0,171F-1731:0,1740-1751:0,1760-176C:0,176E-1770:0,1780-17B3:0,17D7:0,17DC:0,1820-1878:0,1\
        880-1884:0,1887-18A8:0,18AA:0,18B0-18F5:0,1900-191E:0,1950-196D:0,1970-1974:0,1980-19AB:0,19B0-19C9:0,1A00-1A1\
        6:0,1A20-1A54:0,1AA7:0,1B05-1B33:0,1B45-1B4C:0,1B83-1BA0:0,1BAE-1BAF:0,1BBA-1BE5:0,1C00-1C23:0,1C4D-1C4F:0,1C5\
        A-1C7D:0,1C80-1C88:2,1C90-1CBA:0,1CBD-1CBF:0,1CE9-1CEC:0,1CEE-1CF3:0,1CF5-1CF6:0,1CFA:0,1D00-1D25:1,1D26-1D2A:\
        0,1D2B:2,1D2C-1D61:0,1D62-1D65:1,1D66-1D6A:0,1D6B-1D77:1,1D78:0,1D79-1D9A:1,1D9B-1DBF:0,1E00-1EFF:1,1F00-1F15:\
        0,1F18-1F1D:0,1F20-1F45:0,1F48-1F4D:0,1F50-1F57:0,1F59:0,1F5B:0,1F5D:0,1F5F-1F7D:0,1F80-1FB4:0,1FB6-1FBC:0,1FB\
        E:0,1FC2-1FC4:0,1FC6-1FCC:0,1FD0-1FD3:0,1FD6-1FDB:0,1FE0-1FEC:0,1FF2-1FF4:0,1FF6-1FFC:0,2071:0,207F:0,2090-209\
        C:1,2102:0,2107:0,210A-2113:0,2115:0,2119-211D:0,2124:0,2126:0,2128:0,212A-212D:0,212F-2139:0,213C-213F:0,2145\
        -2149:0,214E:0,2183:0,2184:1,2C00-2C5F:0,2C60-2C7C:1,2C7D:0,2C7E-2C7F:1,2C80-2CE4:0,2CEB-2CEE:0,2CF2-2CF3:0,2D\
        00-2D25:0,2D27:0,2D2D:0,2D30-2D67:0,2D6F:0,2D80-2D96:0,2DA0-2DA6:0,2DA8-2DAE:0,2DB0-2DB6:0,2DB8-2DBE:0,2DC0-2D\
        C6:0,2DC8-2DCE:0,2DD0-2DD6:0,2DD8-2DDE:0,2E2F:0,3005-3006:0,3031-3035:0,303B-303C:0,3041-3096:6,309D-309F:6,30\
        A1-30FA:7,30FC-30FF:7,3105-312F:0,3131-318E:8,31A0-31BF:0,31F0-31FF:7,3400-4DBF:5,4E00-9FFF:5,A000-A48C:0,A4D0\
        -A4FD:0,A500-A60C:0,A610-A61F:0,A62A-A62B:0,A640-A66E:2,A67F-A69B:2,A69C-A69D:0,A6A0-A6E5:0,A717-A71F:0,A722-A\
        76F:1,A770:0,A771-A787:1,A788:0,A78B-A7CA:1,A7D0-A7D1:1,A7D3:1,A7D5-A7D9:1,A7F2-A7F4:0,A7F5-A7F7:1,A7F8-A7F9:0\
        ,A7FA-A7FF:1,A800-A801:0,A803-A805:0,A807-A80A:0,A80C-A822:0,A840-A873:0,A882-A8B3:0,A8F2-A8F7:4,A8FB:4,A8FD-A\
        8FE:4,A90A-A925:0,A930-A946:0,A960-A97C:8,A984-A9B2:0,A9CF:0,A9E0-A9E4:0,A9E6-A9EF:0,A9FA-A9FE:0,AA00-AA28:0,A\
        A40-AA42:0,AA44-AA4B:0,AA60-AA76:0,AA7A:0,AA7E-AAAF:0,AAB1:0,AAB5-AAB6:0,AAB9-AABD:0,AAC0:0,AAC2:0,AADB-AADD:0\
        ,AAE0-AAEA:0,AAF2-AAF4:0,AB01-AB06:0,AB09-AB0E:0,AB11-AB16:0,AB20-AB26:0,AB28-AB2E:0,AB30-AB5A:1,AB5C-AB5F:0,A\
        B60-AB64:1,AB65:0,AB66-AB68:1,AB69:0,AB70-ABE2:0,AC00-D7A3:8,D7B0-D7C6:8,D7CB-D7FB:8,F900-FA6D:5,FA70-FAD9:5,F\
        B00-FB06:1,FB13-FB17:0,FB1D:0,FB1F-FB28:0,FB2A-FB36:0,FB38-FB3C:0,FB3E:0,FB40-FB41:0,FB43-FB44:0,FB46-FB4F:0,F\
        B50-FBB1:3,FBD3-FD3D:3,FD50-FD8F:3,FD92-FDC7:3,FDF0-FDFB:3,FE70-FE74:3,FE76-FEFC:3,FF21-FF3A:0,FF41-FF5A:0,FF6\
        6-FFBE:0,FFC2-FFC7:0,FFCA-FFCF:0,FFD2-FFD7:0,FFDA-FFDC:0,10000-1000B:0,1000D-10026:0,10028-1003A:0,1003C-1003D\
        :0,1003F-1004D:0,10050-1005D:0,10080-100FA:0,10280-1029C:0,102A0-102D0:0,10300-1031F:0,1032D-10340:0,10342-103\
        49:0,10350-10375:0,10380-1039D:0,103A0-103C3:0,103C8-103CF:0,10400-1049D:0,104B0-104D3:0,104D8-104FB:0,10500-1\
        0527:0,10530-10563:0,10570-1057A:0,1057C-1058A:0,1058C-10592:0,10594-10595:0,10597-105A1:0,105A3-105B1:0,105B3\
        -105B9:0,105BB-105BC:0,10600-10736:0,10740-10755:0,10760-10767:0,10780-10785:0,10787-107B0:0,107B2-107BA:0,108\
        00-10805:0,10808:0,1080A-10835:0,10837-10838:0,1083C:0,1083F-10855:0,10860-10876:0,10880-1089E:0,108E0-108F2:0\
        ,108F4-108F5:0,10900-10915:0,10920-10939:0,10980-109B7:0,109BE-109BF:0,10A00:0,10A10-10A13:0,10A15-10A17:0,10A\
        19-10A35:0,10A60-10A7C:0,10A80-10A9C:0,10AC0-10AC7:0,10AC9-10AE4:0,10B00-10B35:0,10B40-10B55:0,10B60-10B72:0,1\
        0B80-10B91:0,10C00-10C48:0,10C80-10CB2:0,10CC0-10CF2:0,10D00-10D23:0,10E80-10EA9:0,10EB0-10EB1:0,10F00-10F1C:0\
        ,10F27:0,10F30-10F45:0,10F70-10F81:0,10FB0-10FC4:0,10FE0-10FF6:0,11003-11037:0,11071-11072:0,11075:0,11083-110\
        AF:0,110D0-110E8:0,11103-11126:0,11144:0,11147:0,11150-11172:0,11176:0,11183-111B2:0,111C1-111C4:0,111DA:0,111\
        DC:0,11200-11211:0,11213-1122B:0,1123F-11240:0,11280-11286:0,11288:0,1128A-1128D:0,1128F-1129D:0,1129F-112A8:0\
        ,112B0-112DE:0,11305-1130C:0,1130F-11310:0,11313-11328:0,1132A-11330:0,11332-11333:0,11335-11339:0,1133D:0,113\
        50:0,1135D-11361:0,11400-11434:0,11447-1144A:0,1145F-11461:0,11480-114AF:0,114C4-114C5:0,114C7:0,11580-115AE:0\
        ,115D8-115DB:0,11600-1162F:0,11644:0,11680-116AA:0,116B8:0,11700-1171A:0,11740-11746:0,11800-1182B:0,118A0-118\
        DF:0,118FF-11906:0,11909:0,1190C-11913:0,11915-11916:0,11918-1192F:0,1193F:0,11941:0,119A0-119A7:0,119AA-119D0\
        :0,119E1:0,119E3:0,11A00:0,11A0B-11A32:0,11A3A:0,11A50:0,11A5C-11A89:0,11A9D:0,11AB0-11AF8:0,11C00-11C08:0,11C\
        0A-11C2E:0,11C40:0,11C72-11C8F:0,11D00-11D06:0,11D08-11D09:0,11D0B-11D30:0,11D46:0,11D60-11D65:0,11D67-11D68:0\
        ,11D6A-11D89:0,11D98:0,11EE0-11EF2:0,11F02:0,11F04-11F10:0,11F12-11F33:0,11FB0:0,12000-12399:0,12480-12543:0,1\
        2F90-12FF0:0,13000-1342F:0,13441-13446:0,14400-14646:0,16800-16A38:0,16A40-16A5E:0,16A70-16ABE:0,16AD0-16AED:0\
        ,16B00-16B2F:0,16B40-16B43:0,16B63-16B77:0,16B7D-16B8F:0,16E40-16E7F:0,16F00-16F4A:0,16F50:0,16F93-16F9F:0,16F\
        E0-16FE1:0,16FE3:0,17000-187F7:0,18800-18CD5:0,18D00-18D08:0,1AFF0-1AFF3:7,1AFF5-1AFFB:7,1AFFD-1AFFE:7,1B000:7\
        ,1B001:6,1B002-1B11E:0,1B11F:6,1B120-1B122:7,1B132:6,1B150-1B152:6,1B155:7,1B164-1B167:7,1B170-1B2FB:0,1BC00-1\
        BC6A:0,1BC70-1BC7C:0,1BC80-1BC88:0,1BC90-1BC99:0,1D400-1D454:0,1D456-1D49C:0,1D49E-1D49F:0,1D4A2:0,1D4A5-1D4A6\
        :0,1D4A9-1D4AC:0,1D4AE-1D4B9:0,1D4BB:0,1D4BD-1D4C3:0,1D4C5-1D505:0,1D507-1D50A:0,1D50D-1D514:0,1D516-1D51C:0,1\
        D51E-1D539:0,1D53B-1D53E:0,1D540-1D544:0,1D546:0,1D54A-1D550:0,1D552-1D6A5:0,1D6A8-1D6C0:0,1D6C2-1D6DA:0,1D6DC\
        -1D6FA:0,1D6FC-1D714:0,1D716-1D734:0,1D736-1D74E:0,1D750-1D76E:0,1D770-1D788:0,1D78A-1D7A8:0,1D7AA-1D7C2:0,1D7\
        C4-1D7CB:0,1DF00-1DF1E:1,1DF25-1DF2A:1,1E030-1E050:0,1E051-1E06A:2,1E06B-1E06D:0,1E100-1E12C:0,1E137-1E13D:0,1\
        E14E:0,1E290-1E2AD:0,1E2C0-1E2EB:0,1E4D0-1E4EB:0,1E7E0-1E7E6:0,1E7E8-1E7EB:0,1E7ED-1E7EE:0,1E7F0-1E7FE:0,1E800\
        -1E8C4:0,1E900-1E943:0,1E94B:0,1EE00-1EE03:3,1EE05-1EE1F:3,1EE21-1EE22:3,1EE24:3,1EE27:3,1EE29-1EE32:3,1EE34-1\
        EE37:3,1EE39:3,1EE3B:3,1EE42:3,1EE47:3,1EE49:3,1EE4B:3,1EE4D-1EE4F:3,1EE51-1EE52:3,1EE54:3,1EE57:3,1EE59:3,1EE\
        5B:3,1EE5D:3,1EE5F:3,1EE61-1EE62:3,1EE64:3,1EE67-1EE6A:3,1EE6C-1EE72:3,1EE74-1EE77:3,1EE79-1EE7C:3,1EE7E:3,1EE\
        80-1EE89:3,1EE8B-1EE9B:3,1EEA1-1EEA3:3,1EEA5-1EEA9:3,1EEAB-1EEBB:3,20000-2A6DF:5,2A700-2B739:5,2B740-2B81D:5,2\
        B820-2CEA1:5,2CEB0-2EBE0:5,2EBF0-2EE5D:5,2F800-2FA1D:5,30000-3134A:5,31350-323AF:5
        """
    static let wordText: String = """
        30-39,41-5A,5F,61-7A,AA,B2-B3,B5,B9-BA,BC-BE,C0-D6,D8-F6,F8-2C1,2C6-2D1,2E0-2E4,2EC,2EE,370-374,376-377,37A-37\
        D,37F,386,388-38A,38C,38E-3A1,3A3-3F5,3F7-481,48A-52F,531-556,559,560-588,5D0-5EA,5EF-5F2,620-64A,660-669,66E-\
        66F,671-6D3,6D5,6E5-6E6,6EE-6FC,6FF,710,712-72F,74D-7A5,7B1,7C0-7EA,7F4-7F5,7FA,800-815,81A,824,828,840-858,86\
        0-86A,870-887,889-88E,8A0-8C9,904-939,93D,950,958-961,966-96F,971-980,985-98C,98F-990,993-9A8,9AA-9B0,9B2,9B6-\
        9B9,9BD,9CE,9DC-9DD,9DF-9E1,9E6-9F1,9F4-9F9,9FC,A05-A0A,A0F-A10,A13-A28,A2A-A30,A32-A33,A35-A36,A38-A39,A59-A5\
        C,A5E,A66-A6F,A72-A74,A85-A8D,A8F-A91,A93-AA8,AAA-AB0,AB2-AB3,AB5-AB9,ABD,AD0,AE0-AE1,AE6-AEF,AF9,B05-B0C,B0F-\
        B10,B13-B28,B2A-B30,B32-B33,B35-B39,B3D,B5C-B5D,B5F-B61,B66-B6F,B71-B77,B83,B85-B8A,B8E-B90,B92-B95,B99-B9A,B9\
        C,B9E-B9F,BA3-BA4,BA8-BAA,BAE-BB9,BD0,BE6-BF2,C05-C0C,C0E-C10,C12-C28,C2A-C39,C3D,C58-C5A,C5D,C60-C61,C66-C6F,\
        C78-C7E,C80,C85-C8C,C8E-C90,C92-CA8,CAA-CB3,CB5-CB9,CBD,CDD-CDE,CE0-CE1,CE6-CEF,CF1-CF2,D04-D0C,D0E-D10,D12-D3\
        A,D3D,D4E,D54-D56,D58-D61,D66-D78,D7A-D7F,D85-D96,D9A-DB1,DB3-DBB,DBD,DC0-DC6,DE6-DEF,E01-E30,E32-E33,E40-E46,\
        E50-E59,E81-E82,E84,E86-E8A,E8C-EA3,EA5,EA7-EB0,EB2-EB3,EBD,EC0-EC4,EC6,ED0-ED9,EDC-EDF,F00,F20-F33,F40-F47,F4\
        9-F6C,F88-F8C,1000-102A,103F-1049,1050-1055,105A-105D,1061,1065-1066,106E-1070,1075-1081,108E,1090-1099,10A0-1\
        0C5,10C7,10CD,10D0-10FA,10FC-1248,124A-124D,1250-1256,1258,125A-125D,1260-1288,128A-128D,1290-12B0,12B2-12B5,1\
        2B8-12BE,12C0,12C2-12C5,12C8-12D6,12D8-1310,1312-1315,1318-135A,1369-137C,1380-138F,13A0-13F5,13F8-13FD,1401-1\
        66C,166F-167F,1681-169A,16A0-16EA,16EE-16F8,1700-1711,171F-1731,1740-1751,1760-176C,176E-1770,1780-17B3,17D7,1\
        7DC,17E0-17E9,17F0-17F9,1810-1819,1820-1878,1880-1884,1887-18A8,18AA,18B0-18F5,1900-191E,1946-196D,1970-1974,1\
        980-19AB,19B0-19C9,19D0-19DA,1A00-1A16,1A20-1A54,1A80-1A89,1A90-1A99,1AA7,1B05-1B33,1B45-1B4C,1B50-1B59,1B83-1\
        BA0,1BAE-1BE5,1C00-1C23,1C40-1C49,1C4D-1C7D,1C80-1C88,1C90-1CBA,1CBD-1CBF,1CE9-1CEC,1CEE-1CF3,1CF5-1CF6,1CFA,1\
        D00-1DBF,1E00-1F15,1F18-1F1D,1F20-1F45,1F48-1F4D,1F50-1F57,1F59,1F5B,1F5D,1F5F-1F7D,1F80-1FB4,1FB6-1FBC,1FBE,1\
        FC2-1FC4,1FC6-1FCC,1FD0-1FD3,1FD6-1FDB,1FE0-1FEC,1FF2-1FF4,1FF6-1FFC,2070-2071,2074-2079,207F-2089,2090-209C,2\
        102,2107,210A-2113,2115,2119-211D,2124,2126,2128,212A-212D,212F-2139,213C-213F,2145-2149,214E,2150-2189,2460-2\
        49B,24EA-24FF,2776-2793,2C00-2CE4,2CEB-2CEE,2CF2-2CF3,2CFD,2D00-2D25,2D27,2D2D,2D30-2D67,2D6F,2D80-2D96,2DA0-2\
        DA6,2DA8-2DAE,2DB0-2DB6,2DB8-2DBE,2DC0-2DC6,2DC8-2DCE,2DD0-2DD6,2DD8-2DDE,2E2F,3005-3007,3021-3029,3031-3035,3\
        038-303C,3041-3096,309D-309F,30A1-30FA,30FC-30FF,3105-312F,3131-318E,3192-3195,31A0-31BF,31F0-31FF,3220-3229,3\
        248-324F,3251-325F,3280-3289,32B1-32BF,3400-4DBF,4E00-A48C,A4D0-A4FD,A500-A60C,A610-A62B,A640-A66E,A67F-A69D,A\
        6A0-A6EF,A717-A71F,A722-A788,A78B-A7CA,A7D0-A7D1,A7D3,A7D5-A7D9,A7F2-A801,A803-A805,A807-A80A,A80C-A822,A830-A\
        835,A840-A873,A882-A8B3,A8D0-A8D9,A8F2-A8F7,A8FB,A8FD-A8FE,A900-A925,A930-A946,A960-A97C,A984-A9B2,A9CF-A9D9,A\
        9E0-A9E4,A9E6-A9FE,AA00-AA28,AA40-AA42,AA44-AA4B,AA50-AA59,AA60-AA76,AA7A,AA7E-AAAF,AAB1,AAB5-AAB6,AAB9-AABD,A\
        AC0,AAC2,AADB-AADD,AAE0-AAEA,AAF2-AAF4,AB01-AB06,AB09-AB0E,AB11-AB16,AB20-AB26,AB28-AB2E,AB30-AB5A,AB5C-AB69,A\
        B70-ABE2,ABF0-ABF9,AC00-D7A3,D7B0-D7C6,D7CB-D7FB,F900-FA6D,FA70-FAD9,FB00-FB06,FB13-FB17,FB1D,FB1F-FB28,FB2A-F\
        B36,FB38-FB3C,FB3E,FB40-FB41,FB43-FB44,FB46-FBB1,FBD3-FD3D,FD50-FD8F,FD92-FDC7,FDF0-FDFB,FE70-FE74,FE76-FEFC,F\
        F10-FF19,FF21-FF3A,FF41-FF5A,FF66-FFBE,FFC2-FFC7,FFCA-FFCF,FFD2-FFD7,FFDA-FFDC,10000-1000B,1000D-10026,10028-1\
        003A,1003C-1003D,1003F-1004D,10050-1005D,10080-100FA,10107-10133,10140-10178,1018A-1018B,10280-1029C,102A0-102\
        D0,102E1-102FB,10300-10323,1032D-1034A,10350-10375,10380-1039D,103A0-103C3,103C8-103CF,103D1-103D5,10400-1049D\
        ,104A0-104A9,104B0-104D3,104D8-104FB,10500-10527,10530-10563,10570-1057A,1057C-1058A,1058C-10592,10594-10595,1\
        0597-105A1,105A3-105B1,105B3-105B9,105BB-105BC,10600-10736,10740-10755,10760-10767,10780-10785,10787-107B0,107\
        B2-107BA,10800-10805,10808,1080A-10835,10837-10838,1083C,1083F-10855,10858-10876,10879-1089E,108A7-108AF,108E0\
        -108F2,108F4-108F5,108FB-1091B,10920-10939,10980-109B7,109BC-109CF,109D2-10A00,10A10-10A13,10A15-10A17,10A19-1\
        0A35,10A40-10A48,10A60-10A7E,10A80-10A9F,10AC0-10AC7,10AC9-10AE4,10AEB-10AEF,10B00-10B35,10B40-10B55,10B58-10B\
        72,10B78-10B91,10BA9-10BAF,10C00-10C48,10C80-10CB2,10CC0-10CF2,10CFA-10D23,10D30-10D39,10E60-10E7E,10E80-10EA9\
        ,10EB0-10EB1,10F00-10F27,10F30-10F45,10F51-10F54,10F70-10F81,10FB0-10FCB,10FE0-10FF6,11003-11037,11052-1106F,1\
        1071-11072,11075,11083-110AF,110D0-110E8,110F0-110F9,11103-11126,11136-1113F,11144,11147,11150-11172,11176,111\
        83-111B2,111C1-111C4,111D0-111DA,111DC,111E1-111F4,11200-11211,11213-1122B,1123F-11240,11280-11286,11288,1128A\
        -1128D,1128F-1129D,1129F-112A8,112B0-112DE,112F0-112F9,11305-1130C,1130F-11310,11313-11328,1132A-11330,11332-1\
        1333,11335-11339,1133D,11350,1135D-11361,11400-11434,11447-1144A,11450-11459,1145F-11461,11480-114AF,114C4-114\
        C5,114C7,114D0-114D9,11580-115AE,115D8-115DB,11600-1162F,11644,11650-11659,11680-116AA,116B8,116C0-116C9,11700\
        -1171A,11730-1173B,11740-11746,11800-1182B,118A0-118F2,118FF-11906,11909,1190C-11913,11915-11916,11918-1192F,1\
        193F,11941,11950-11959,119A0-119A7,119AA-119D0,119E1,119E3,11A00,11A0B-11A32,11A3A,11A50,11A5C-11A89,11A9D,11A\
        B0-11AF8,11C00-11C08,11C0A-11C2E,11C40,11C50-11C6C,11C72-11C8F,11D00-11D06,11D08-11D09,11D0B-11D30,11D46,11D50\
        -11D59,11D60-11D65,11D67-11D68,11D6A-11D89,11D98,11DA0-11DA9,11EE0-11EF2,11F02,11F04-11F10,11F12-11F33,11F50-1\
        1F59,11FB0,11FC0-11FD4,12000-12399,12400-1246E,12480-12543,12F90-12FF0,13000-1342F,13441-13446,14400-14646,168\
        00-16A38,16A40-16A5E,16A60-16A69,16A70-16ABE,16AC0-16AC9,16AD0-16AED,16B00-16B2F,16B40-16B43,16B50-16B59,16B5B\
        -16B61,16B63-16B77,16B7D-16B8F,16E40-16E96,16F00-16F4A,16F50,16F93-16F9F,16FE0-16FE1,16FE3,17000-187F7,18800-1\
        8CD5,18D00-18D08,1AFF0-1AFF3,1AFF5-1AFFB,1AFFD-1AFFE,1B000-1B122,1B132,1B150-1B152,1B155,1B164-1B167,1B170-1B2\
        FB,1BC00-1BC6A,1BC70-1BC7C,1BC80-1BC88,1BC90-1BC99,1D2C0-1D2D3,1D2E0-1D2F3,1D360-1D378,1D400-1D454,1D456-1D49C\
        ,1D49E-1D49F,1D4A2,1D4A5-1D4A6,1D4A9-1D4AC,1D4AE-1D4B9,1D4BB,1D4BD-1D4C3,1D4C5-1D505,1D507-1D50A,1D50D-1D514,1\
        D516-1D51C,1D51E-1D539,1D53B-1D53E,1D540-1D544,1D546,1D54A-1D550,1D552-1D6A5,1D6A8-1D6C0,1D6C2-1D6DA,1D6DC-1D6\
        FA,1D6FC-1D714,1D716-1D734,1D736-1D74E,1D750-1D76E,1D770-1D788,1D78A-1D7A8,1D7AA-1D7C2,1D7C4-1D7CB,1D7CE-1D7FF\
        ,1DF00-1DF1E,1DF25-1DF2A,1E030-1E06D,1E100-1E12C,1E137-1E13D,1E140-1E149,1E14E,1E290-1E2AD,1E2C0-1E2EB,1E2F0-1\
        E2F9,1E4D0-1E4EB,1E4F0-1E4F9,1E7E0-1E7E6,1E7E8-1E7EB,1E7ED-1E7EE,1E7F0-1E7FE,1E800-1E8C4,1E8C7-1E8CF,1E900-1E9\
        43,1E94B,1E950-1E959,1EC71-1ECAB,1ECAD-1ECAF,1ECB1-1ECB4,1ED01-1ED2D,1ED2F-1ED3D,1EE00-1EE03,1EE05-1EE1F,1EE21\
        -1EE22,1EE24,1EE27,1EE29-1EE32,1EE34-1EE37,1EE39,1EE3B,1EE42,1EE47,1EE49,1EE4B,1EE4D-1EE4F,1EE51-1EE52,1EE54,1\
        EE57,1EE59,1EE5B,1EE5D,1EE5F,1EE61-1EE62,1EE64,1EE67-1EE6A,1EE6C-1EE72,1EE74-1EE77,1EE79-1EE7C,1EE7E,1EE80-1EE\
        89,1EE8B-1EE9B,1EEA1-1EEA3,1EEA5-1EEA9,1EEAB-1EEBB,1F100-1F10C,1FBF0-1FBF9,20000-2A6DF,2A700-2B739,2B740-2B81D\
        ,2B820-2CEA1,2CEB0-2EBE0,2EBF0-2EE5D,2F800-2FA1D,30000-3134A,31350-323AF
        """
    static let spaceText: String = """
        9-D,1C-20,85,A0,1680,2000-200A,2028-2029,202F,205F,3000
        """
    static let digitText: String = """
        30-39,660-669,6F0-6F9,7C0-7C9,966-96F,9E6-9EF,A66-A6F,AE6-AEF,B66-B6F,BE6-BEF,C66-C6F,CE6-CEF,D66-D6F,DE6-DEF,\
        E50-E59,ED0-ED9,F20-F29,1040-1049,1090-1099,17E0-17E9,1810-1819,1946-194F,19D0-19D9,1A80-1A89,1A90-1A99,1B50-1\
        B59,1BB0-1BB9,1C40-1C49,1C50-1C59,A620-A629,A8D0-A8D9,A900-A909,A9D0-A9D9,A9F0-A9F9,AA50-AA59,ABF0-ABF9,FF10-F\
        F19,104A0-104A9,10D30-10D39,11066-1106F,110F0-110F9,11136-1113F,111D0-111D9,112F0-112F9,11450-11459,114D0-114D\
        9,11650-11659,116C0-116C9,11730-11739,118E0-118E9,11950-11959,11C50-11C59,11D50-11D59,11DA0-11DA9,11F50-11F59,\
        16A60-16A69,16AC0-16AC9,16B50-16B59,1D7CE-1D7FF,1E140-1E149,1E2F0-1E2F9,1E4F0-1E4F9,1E950-1E959,1FBF0-1FBF9
        """
}
