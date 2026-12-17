// Port of starling/draw.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): draw lines, shapes, ink and the answer card on the client's overlay.
//
// One line per drawing, in the same stream as click and type (docs/draw.md):
//
//     box X Y W H ["label"]        box #N ["label"]          (highlight = box)
//     circle X Y R ["label"]       circle #N ["label"]
//     ellipse X Y W H ["label"]    ellipse #N ["label"]
//     line X1 Y1 X2 Y2             arrow X1 Y1 X2 Y2 ["label"]   arrow #N ["label"]
//     stroke X1 Y1 X2 Y2 ...       (a smoothed freehand path, 2-48 points)
//     step K X Y ["label"]         step K #N ["label"]       (numbered badge 1-99)
//     label X Y "text"             label #N "text"           (a short tag)
//     card X Y "text"              card #N "text"            (a glass card, \n for lines)
//     text X Y "text"              (plain text with a halo)
//     pen X Y DX DY [DX DY ...]    marker X Y DX DY [...]    (ink drawn at a pace:
//                                   pen is a thin line, marker a wide highlighter;
//                                   X Y is the start, then relative moves)
//     erase @id | erase X Y W H    clear
//     answer "markdown"            answer #N "..." | answer X Y "..."   (the written
//                                   answer card: headings, lists, code, \n for lines)
//
// Options after the geometry and text, in any order: `@id` (or `id=name`) names a drawing so a later line with the
// same id replaces it and `erase @id` removes it; `color=red` or `color=#RRGGBB[AA]` (a bare colour name works too);
// `keep` (stays until erased or cleared instead of fading after a few seconds); `icon=star.fill` (an SF Symbol on
// labels, cards and steps); `width=N` (1-24 pt, lines and ink); `speed=N|slow|normal|fast` (ink pace in points per
// second); `straight` (an arrow without its curve).
//
// Coordinates are screenshot pixels like every other line (or the 0-1000 grid, converted by `toFrame`). Every point
// must be inside the screenshot. `#N` is an element of the turn's accessibility table: the client draws on the
// element's frame, read again when it draws, and the drawing follows it.
//
// StarlingCore's DrawParser is the Mac client's reader of the canonical lines (into its DrawSpec); this is the brain's
// parser, line for line the Python, with the DrawBudget and the feedback lines. Fixtures:
// shell/starling/clients/brain/agent/tests/fixtures/draw.json and Starling's lines_cases.json.

import Foundation
import StarlingCore

/// A draw line that cannot be drawn, and why.
public struct Bad: Equatable, Sendable, Error {
    public var reason: String
    public init(_ reason: String) { self.reason = reason }
}

/// draw.py's module-level names.
public enum STDraw {
    /// Verbs the model writes. `highlight` stays its own verb (an older client draws it); `box` is the same shape.
    public static let SHAPES = [
        "box", "highlight", "circle", "ellipse", "line", "arrow", "stroke", "step", "label", "card", "text", "pen",
        "marker", "erase", "answer",
    ]
    public static let DRAW_VERBS: Set<String> = Set(SHAPES).union(["clear"])
    public static let DRAW_ALIASES: [String: String] = [
        "rect": "box", "rectangle": "box", "oval": "ellipse", "polyline": "stroke", "highlighter": "marker",
        "badge": "step", "eraser": "erase", "callout": "card",
    ]
    /// Shapes that also take `#N` (an element of the turn's table) instead of a place.
    public static let ELEMENT_SHAPES: Set<String> = [
        "box", "highlight", "circle", "ellipse", "arrow", "step", "label", "card", "answer",
    ]
    public static let ELEMENT_DRAW_VERBS: Set<String> = Set(ELEMENT_SHAPES.map { "el_" + $0 })
    public static let ALL_DRAW_VERBS: Set<String> = DRAW_VERBS.union(ELEMENT_DRAW_VERBS)
    /// What every client has drawn since v1: these, with no option, label or element, go to clients without the
    /// `draw` capability too.
    public static let LEGACY_KEYS: [String: Set<String>] = [
        "circle": ["x", "y", "r"], "arrow": ["x1", "y1", "x2", "y2"], "highlight": ["x", "y", "w", "h"], "clear": [],
    ]

    public static let MAX_LABEL = 120
    public static let MAX_TEXT = 120
    public static let MAX_CARD = 600
    public static let MAX_ANSWER = 4000
    public static let MAX_STROKE_POINTS = 48
    public static let MAX_INK_MOVES = 64
    public static let MAX_STEP = 99
    public static let MAX_WIDTH = 24
    public static let SPEED_PRESETS: [String: Int] = ["slow": 300, "normal": 700, "fast": 1600]
    public static let MIN_SPEED = 50
    public static let MAX_SPEED = 4000
    public static let COLORS = [
        "red", "orange", "yellow", "green", "mint", "teal", "cyan", "blue", "indigo", "purple", "pink", "brown", "gray",
        "white", "black",
    ]
    /// Icons a drawing may not wear: they would pass a mark off as the system's.
    public static let REFUSED_ICONS = ["apple.logo", "applelogo"]
    /// A colour's alpha (#RRGGBBAA) is at least this: no near-invisible marks.
    public static let MIN_ALPHA = 0x40
    public static let LABELED: Set<String> = ["box", "highlight", "circle", "ellipse", "arrow", "step"]
    public static let NEEDS_TEXT: Set<String> = ["label", "card", "text", "answer"]
    public static let WIDTHS: Set<String> = ["line", "arrow", "stroke", "pen", "marker", "box", "highlight", "circle",
                                             "ellipse"]
    public static let ICONS: Set<String> = ["label", "card", "step", "answer"]
    public static let PACED: Set<String> = ["stroke", "pen", "marker"]

    static let reID = PyPattern("[A-Za-z0-9_-]{1,24}")
    static let reHex = PyPattern("#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})")
    static let reIcon = PyPattern("[a-z0-9.]{1,48}")
    /// Text that asks the user for a credential: Starling never asks on screen (a drawing that did could pass for a
    /// system prompt). Mirror: DrawParser.asksForSecret.
    static let reAsksSecret = PyPattern(
        #"\b(?:enter|type|give|send|share|tell|provide|paste|input|write|re-?enter|confirm|submit|say|read out|"#
            + #"what(?:'s| is))\b[^.\n]{0,30}?\b(?:password|passcode|passphrase|pin|"#
            + #"(?:verification|security|one[- ]time|2fa|login|sms|authentication) code)s?\b"#,
        ignoreCase: true)
    /// Markdown links in card and answer text become their plain text: nothing on the overlay opens a page in one
    /// click (mirror: AnswerCard.attributed).
    static let reMdLink = PyPattern(#"\[([^\]\n]*)\]\(([^)\n]*)\)"#)
    static let reAutolink = PyPattern(#"<([a-zA-Z][a-zA-Z0-9+.-]*:[^>\s]*)>"#)
    static let reNum = PyPattern(#"-?\d+(?:\.\d+)?"#)
    static let reElem = PyPattern(#"#(\d{1,6})"#)
    static let numCount: [String: Int] = [
        "box": 4, "highlight": 4, "ellipse": 4, "circle": 3, "line": 4, "arrow": 4, "label": 2, "card": 2, "text": 2,
    ]
    static let needs: [String: String] = [
        "box": "box needs X Y W H or #N",
        "highlight": "highlight needs X Y W H",
        "ellipse": "ellipse needs X Y W H or #N",
        "circle": "circle needs X Y R",
        "line": "line needs X1 Y1 X2 Y2",
        "arrow": "arrow needs X1 Y1 X2 Y2",
        "label": "label needs X Y \"text\" or #N \"text\"",
        "card": "card needs X Y \"text\" or #N \"text\"",
        "text": "text needs X Y \"text\"",
        "stroke": "stroke needs 2-48 points: X1 Y1 X2 Y2 ...",
        "pen": "pen needs X Y then moves DX DY",
        "marker": "marker needs X Y then moves DX DY",
        "step": "step needs K X Y or K #N",
        "erase": "erase needs @id or X Y W H",
        "answer": "answer needs \"text\" (answer \"...\", answer #N \"...\", answer X Y \"...\")",
    ]

    public static func asksForSecret(_ text: String) -> Bool { reAsksSecret.search(text) != nil }

    public static func stripLinks(_ text: String) -> String {
        let s = reMdLink.re.sub(text) { $0.group(1) ?? "" }
        return reAutolink.re.sub(s) { $0.group(1) ?? "" }
    }

    public static func unquote(_ text: String) -> String { STCommands.unquote(text) }

    /// Split on spaces and commas outside quotes. A quote that never closes is an error.
    /// (`_SEP` = `[\s,]*`, `_TOKEN` = `"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|[^\s,"']+`, read by hand.)
    public static func tokens(_ rest: String) -> Result<[String], Bad> {
        let c = Array(rest.unicodeScalars)
        var out: [String] = []
        var i = 0
        while true {
            while i < c.count, STPy.isSpace(c[i]) || c[i] == "," { i += 1 }
            if i >= c.count { return .success(out) }
            let start = i
            let q = c[i]
            if q == "\"" || q == "'" {
                i += 1
                scan: while true {
                    guard i < c.count else { return .failure(Bad("unterminated quoted string")) }
                    switch c[i] {
                    case q:
                        i += 1
                        break scan
                    case "\\":
                        // `\\.`: a backslash and any character but a line feed
                        guard i + 1 < c.count, c[i + 1] != "\n" else { return .failure(Bad("unterminated quoted string")) }
                        i += 2
                    default:
                        i += 1
                    }
                }
            } else {
                while i < c.count, !(STPy.isSpace(c[i]) || c[i] == "," || c[i] == "\"" || c[i] == "'") { i += 1 }
            }
            out.append(STPy.string(c[start..<i]))
        }
    }

    static func quoted(_ t: String) -> Bool { STCommands.isQuoted(t) }

    /// `_number`: a number token as an int (float() then round()) within 32 bits, or nil.
    static func number(_ t: String) -> Int? {
        guard reNum.fullmatch(t) != nil, let v = t.utf8.allSatisfy({ $0 < 0x80 }) ? Double(t) : STPy.float(t),
              v >= -2147483648.0, v <= 2147483647.0 else { return nil }
        return Int(STPy.round(v))
    }

    static func text(_ raw: String, _ verb: String) -> Result<String, Bad> {
        var text = unquote(raw)
        if verb == "card" || verb == "answer" {
            let limit = verb == "card" ? MAX_CARD : MAX_ANSWER
            text = STPy.strip(text)
            if text.isEmpty { return .failure(Bad("\(verb) needs text")) }
            if STPy.len(text) > limit { return .failure(Bad("\(verb) text longer than \(limit) chars")) }
            if text.unicodeScalars.contains(where: { !(STPy.isPrintable($0) || $0 == "\n" || $0 == "\t") }) {
                return .failure(Bad("\(verb) text has control characters"))
            }
            text = stripLinks(text)
        } else {
            text = STPy.split(text).joined(separator: " ")
            let limit = verb == "text" ? MAX_TEXT : MAX_LABEL
            if NEEDS_TEXT.contains(verb), text.isEmpty { return .failure(Bad("\(verb) needs text")) }
            if STPy.len(text) > limit || !STPy.isPrintable(text) {
                return .failure(Bad("\(verb) text must be 1-\(limit) printable chars on one line"))
            }
        }
        if asksForSecret(text) {
            return .failure(Bad(STBrand.named("\(verb) text asks for a password or code: Starling never asks for one on screen")))
        }
        return .success(text)
    }

    static func options(_ verb: String, _ opts: ArraySlice<String>) -> Result<STPyDict, Bad> {
        var out = STPyDict()
        for o in opts {
            let (k, eqSign, value) = STPy.partition(o, "=")
            let eq = !eqSign.isEmpty
            let key = STPy.lower(k)
            if STPy.startsWith(o, "@") || (key == "id" && eq) {
                let name = STPy.startsWith(o, "@") ? STPy.slice(o, 1) : value
                if reID.fullmatch(name) == nil {
                    return .failure(Bad("bad id \(STPy.repr(o)): 1-24 letters, digits, - or _"))
                }
                out["id"] = .string(name)
            } else if key == "keep", !eq {
                out["keep"] = .bool(true)
            } else if key == "straight", !eq, verb == "arrow" {
                out["straight"] = .bool(true)
            } else if ((key == "color" || key == "colour") && eq) || (!eq && COLORS.contains(key)) {
                let c = eq ? value : key
                if COLORS.contains(STPy.lower(c)) {
                    out["color"] = .string(STPy.lower(c))
                } else if reHex.fullmatch(c) != nil {
                    if STPy.len(c) == 9, (Int(STPy.slice(c, 7), radix: 16) ?? 0) < MIN_ALPHA {
                        return .failure(Bad("color \(STPy.repr(c)) is nearly invisible: alpha at least \(STPy.hex(MIN_ALPHA, width: 2))"))
                    }
                    out["color"] = .string(STPy.lower(c))
                } else {
                    return .failure(Bad(
                        "unknown color \(STPy.repr(c)): use a name (\(COLORS.prefix(6).joined(separator: ", "))...) or #RRGGBB"))
                }
            } else if key == "icon", eq, ICONS.contains(verb) {
                if reIcon.fullmatch(value) == nil {
                    return .failure(Bad("bad icon \(STPy.repr(value)): an SF Symbol name like star.fill"))
                }
                if REFUSED_ICONS.contains(value) {
                    return .failure(Bad("icon \(STPy.repr(value)) is not allowed: a drawing never wears the system's marks"))
                }
                out["icon"] = .string(value)
            } else if key == "width", eq, WIDTHS.contains(verb) {
                guard let w = number(value), 1 <= w, w <= MAX_WIDTH else {
                    return .failure(Bad("width must be 1-\(MAX_WIDTH)"))
                }
                out["width"] = .int(w)
            } else if key == "speed", eq, PACED.contains(verb) {
                guard let s = SPEED_PRESETS[STPy.lower(value)] ?? number(value), MIN_SPEED <= s, s <= MAX_SPEED else {
                    return .failure(Bad("speed must be slow, normal, fast or \(MIN_SPEED)-\(MAX_SPEED)"))
                }
                out["speed"] = .int(s)
            } else {
                return .failure(Bad("unknown \(verb) option \(STPy.repr(o))"))
            }
        }
        return .success(out)
    }

    /// One draw line, or nil for prose ("Label the field", "Step 1: open it").
    ///
    /// `inBounds(x, y)`: the point is inside the screenshot. `size`: (width, height) or (nil, nil). Returns a Command,
    /// a Rejected or nil.
    public static func parse(_ verb: String, _ verbWord: String, _ rest: String, _ raw: String, _ index: Int,
                             _ inBounds: (Int, Int) -> Bool, _ size: (Int?, Int?), _ elements: CommandElements?) -> Parsed?
    {
        let proseOK = STCommands.firstUpper(verbWord)
        func bad(_ reason: String) -> Parsed? {
            proseOK ? nil : .rejected(Rejected(raw: raw, reason: reason, index: index))
        }
        if verb == "clear" {
            return rest.isEmpty ? .command(Command("clear", STPyDict(), "clear", index, source: raw != "clear" ? raw : nil))
                : nil
        }
        var toks: [String]
        switch tokens(rest) {
        case .failure(let b): return bad(b.reason)
        case .success(let t): toks = t
        }
        if verb == "answer", let t0 = toks.first, STPy.startsWith(t0, ":") {
            toks[0] = STPy.slice(t0, 1)
            if toks[0].isEmpty { toks.removeFirst() }
        }
        let first = toks.first ?? ""
        var starts = !first.isEmpty && (number(first) != nil || reElem.fullmatch(first) != nil || quoted(first)
            || (verb == "erase" && STPy.startsWith(first, "@")))
        if verb == "answer", !toks.isEmpty, !starts, !proseOK {
            // `answer The menu is at the top` (lowercase verb): the rest is the text.
            let body = STPy.replace(STPy.strip(STPy.lstrip(rest, ":")), "\"", "\\\"")
            toks = ["\"" + body + "\""]
            starts = true
        }
        if !starts { return nil }
        var args = STPyDict()
        var i = 0
        var element: Int?
        var nums: [Int] = []
        if verb == "step" {
            guard let k = number(first) else { return bad(needs["step"]!) }
            if !(1...MAX_STEP).contains(k) { return bad("step number must be 1-\(MAX_STEP)") }
            args["n"] = .int(k)
            i = 1
        }
        if i < toks.count, let m = reElem.fullmatch(toks[i]) {
            if !ELEMENT_SHAPES.contains(verb) { return bad("\(verb) takes coordinates, not #N") }
            element = STPy.int(m.group(1) ?? "")
            i += 1
        } else {
            while i < toks.count, let v = number(toks[i]) {
                nums.append(v)
                i += 1
            }
        }
        var txt: String?
        if i < toks.count, quoted(toks[i]) {
            switch text(toks[i], verb) {
            case .failure(let b): return bad(b.reason)
            case .success(let t): txt = t
            }
            if !LABELED.union(NEEDS_TEXT).contains(verb) { return bad("\(verb) takes no text") }
            i += 1
        }
        let opts: STPyDict
        switch options(verb, toks[min(i, toks.count)...]) {
        case .failure(let b): return bad(b.reason)
        case .success(let o): opts = o
        }
        if NEEDS_TEXT.contains(verb), txt == nil { return bad(needs[verb]!) }
        let (w, h) = size
        let kind: String
        if let element {
            guard let elements else { return bad("no element table this turn; use coordinates") }
            guard let el = elements.element(element), el.object != nil else {
                return bad("no element #\(element) in the table")
            }
            args["el"] = .int(element)
            args["element"] = el
            args["table"] = elements.tableID
            kind = "el_" + verb
        } else {
            kind = verb
            let n = nums.count
            if let c = numCount[verb] {
                if n != c { return bad(needs[verb]!) }
            } else if verb == "step" {
                if n != 2 { return bad(needs["step"]!) }
            } else if verb == "stroke" {
                if n % 2 != 0 || !(4...(2 * MAX_STROKE_POINTS)).contains(n) { return bad(needs["stroke"]!) }
            } else if verb == "pen" || verb == "marker" {
                if n % 2 != 0 || !(4...(2 + 2 * MAX_INK_MOVES)).contains(n) {
                    return bad("\(verb) needs X Y then 1-\(MAX_INK_MOVES) moves DX DY")
                }
            } else if verb == "erase" {
                if n == 0 && opts["id"] != nil && opts.count == 1 {
                } else if n != 4 || opts.count != 0 {
                    return bad(needs["erase"]!)
                }
            } else if verb == "answer" {
                if n != 0 && n != 2 { return bad(needs["answer"]!) }
            }
            if ["box", "highlight", "ellipse"].contains(verb) || (verb == "erase" && n == 4) {
                let (x, y, bw, bh) = (nums[0], nums[1], nums[2], nums[3])
                if !inBounds(x, y) { return bad("\(verb) corner \(x),\(y) outside screenshot") }
                if bw <= 0 || bh <= 0 { return bad("\(verb) needs positive W H") }
                if let w, let h, x + bw > w || y + bh > h {
                    return bad("\(verb) \(x),\(y) \(bw)x\(bh) runs outside screenshot")
                }
                args["x"] = .int(x); args["y"] = .int(y); args["w"] = .int(bw); args["h"] = .int(bh)
            } else if verb == "circle" {
                let (x, y, r) = (nums[0], nums[1], nums[2])
                if !inBounds(x, y) { return bad("circle centre \(x),\(y) outside screenshot") }
                if r <= 0 { return bad("circle needs a positive R") }
                if let w, let h, r > max(w, h) { return bad("circle R larger than the screenshot") }
                args["x"] = .int(x); args["y"] = .int(y); args["r"] = .int(r)
            } else if verb == "line" || verb == "arrow" {
                let (x1, y1, x2, y2) = (nums[0], nums[1], nums[2], nums[3])
                if !(inBounds(x1, y1) && inBounds(x2, y2)) { return bad("\(verb) point outside screenshot") }
                if (x1, y1) == (x2, y2) { return bad("\(verb) needs two different points") }
                args["x1"] = .int(x1); args["y1"] = .int(y1); args["x2"] = .int(x2); args["y2"] = .int(y2)
            } else if verb == "stroke" {
                let pts = stride(from: 0, to: n, by: 2).map { (nums[$0], nums[$0 + 1]) }
                if !pts.allSatisfy({ inBounds($0.0, $0.1) }) { return bad("stroke point outside screenshot") }
                args["pts"] = .array(pts.map { .array([.int($0.0), .int($0.1)]) })
            } else if verb == "pen" || verb == "marker" {
                let (x, y) = (nums[0], nums[1])
                let moves = stride(from: 2, to: n, by: 2).map { (nums[$0], nums[$0 + 1]) }
                var (cx, cy) = (x, y)
                if !inBounds(cx, cy) { return bad("\(verb) start \(x),\(y) outside screenshot") }
                for (dx, dy) in moves {
                    cx += dx
                    cy += dy
                    if !inBounds(cx, cy) { return bad("\(verb) runs outside screenshot at \(cx),\(cy)") }
                }
                args["x"] = .int(x); args["y"] = .int(y)
                args["moves"] = .array(moves.map { .array([.int($0.0), .int($0.1)]) })
            } else if n == 2 {  // step, label, card, text, answer at a place
                let (x, y) = (nums[0], nums[1])
                if !inBounds(x, y) { return bad("\(verb) \(x),\(y) outside screenshot") }
                args["x"] = .int(x); args["y"] = .int(y)
            }
        }
        if let txt { args[NEEDS_TEXT.contains(verb) ? "text" : "label"] = .string(txt) }
        for (k, v) in opts { args[k] = v }
        var cmd = Command(kind, args, raw, index)
        cmd.raw = formatLine(cmd)
        if !STPy.eq(cmd.raw, raw) { cmd.source = raw }
        return .command(cmd)
    }

    public static func baseVerb(_ verb: String) -> String {
        ELEMENT_DRAW_VERBS.contains(verb) ? STPy.slice(verb, 3) : verb
    }

    /// Canonical text of a draw line (what the client parses).
    public static func formatLine(_ cmd: Command) -> String {
        let a = cmd.args
        let verb = baseVerb(cmd.verb)
        func s(_ k: String) -> String { a[k].map(STCommands.pyStr) ?? "" }
        var parts = [verb]
        if verb == "step" { parts.append(s("n")) }
        if a["el"] != nil {
            parts.append("#" + s("el"))
        } else if ["box", "highlight", "ellipse", "erase"].contains(verb), a["w"] != nil {
            parts += ["x", "y", "w", "h"].map(s)
        } else if verb == "circle" {
            parts += ["x", "y", "r"].map(s)
        } else if verb == "line" || verb == "arrow" {
            parts += ["x1", "y1", "x2", "y2"].map(s)
        } else if verb == "stroke" {
            for p in a["pts"]?.array ?? [] { parts += (p.array ?? []).map(STCommands.pyStr) }
        } else if verb == "pen" || verb == "marker" {
            parts += [s("x"), s("y")]
            for m in a["moves"]?.array ?? [] { parts += (m.array ?? []).map(STCommands.pyStr) }
        } else if a["x"] != nil {
            parts += [s("x"), s("y")]
        }
        for key in ["label", "text"] where a[key]?.truthy ?? false { parts.append(STCommands.quote(s(key))) }
        if a["id"] != nil { parts.append("@" + s("id")) }
        for key in ["color", "icon", "width", "speed"] where a[key] != nil { parts.append("\(key)=\(s(key))") }
        if a["straight"]?.truthy ?? false { parts.append("straight") }
        if a["keep"]?.truthy ?? false { parts.append("keep") }
        return parts.joined(separator: " ")
    }

    /// A draw line written on the 0-1000 grid, in frame pixels. Places are scaled like clicks, sizes like inspect and a
    /// radius by the mean side. Reject lines whose endpoints, or ink whose whole path, collapse to a single pixel.
    public static func toFrame(_ cmd: Command, _ width: Int, _ height: Int) -> Parsed {
        guard DRAW_VERBS.contains(cmd.verb) else { return .command(cmd) }  // element shapes carry no coordinates
        var a = cmd.args
        func int(_ k: String) -> Int { a[k]?.int ?? 0 }
        for (kx, ky) in [("x", "y"), ("x1", "y1"), ("x2", "y2")] where a[kx] != nil {
            let (x, y) = (int(kx), int(ky))
            a[kx] = .int(STCommands.gridToPx(x, width))
            a[ky] = .int(STCommands.gridToPx(y, height))
        }
        if cmd.verb == "line" || cmd.verb == "arrow", (int("x1"), int("y1")) == (int("x2"), int("y2")) {
            return .rejected(Rejected(raw: cmd.asWritten, reason: "\(cmd.verb) needs two different points in pixels",
                                      index: cmd.index))
        }
        if a["w"] != nil {
            // The grid includes 1000. A rounded extent can reach past the last pixel.
            a["w"] = .int(min(STCommands.gridLenToPx(int("w"), width), width - int("x")))
            a["h"] = .int(min(STCommands.gridLenToPx(int("h"), height), height - int("y")))
        }
        if a["r"] != nil {
            a["r"] = .int(STCommands.gridLenToPx(int("r"), Int(STPy.round(Double(width + height) / 2))))
        }
        if let pts = a["pts"]?.array {
            a["pts"] = .array(pts.map { p in
                let xy = p.array ?? []
                return .array([.int(STCommands.gridToPx(xy.first?.int ?? 0, width)),
                               .int(STCommands.gridToPx(xy.count > 1 ? xy[1].int ?? 0 : 0, height))])
            })
        }
        if let moves = a["moves"]?.array {
            // Scale each endpoint before taking differences. Rounding individual steps loses small moves and lets the
            // path drift outside the frame.
            var (gx, gy) = (cmd.int("x"), cmd.int("y"))
            var (x, y) = (int("x"), int("y"))
            var out: [(Int, Int)] = []
            for m in moves {
                let d = m.array ?? []
                gx += d.first?.int ?? 0
                gy += d.count > 1 ? d[1].int ?? 0 : 0
                let (nx, ny) = (STCommands.gridToPx(gx, width), STCommands.gridToPx(gy, height))
                out.append((nx - x, ny - y))
                (x, y) = (nx, ny)
            }
            if !out.contains(where: { $0.0 != 0 || $0.1 != 0 }) {
                // A tiny frame (1x1, say) or tiny moves: the stroke would be a dot.
                return .rejected(Rejected(raw: cmd.asWritten, reason: "\(cmd.verb) needs a path longer than one pixel",
                                          index: cmd.index))
            }
            a["moves"] = .array(out.map { .array([.int($0.0), .int($0.1)]) })
        }
        var out = Command(cmd.verb, a, cmd.raw, cmd.index, source: cmd.source ?? cmd.raw)
        out.raw = formatLine(out)
        return .command(out)
    }

    /// True for the four v1 ink lines with nothing new on them: every client draws these.
    public static func isLegacy(_ cmd: Command) -> Bool {
        guard let keys = LEGACY_KEYS[cmd.verb] else { return false }
        return cmd.args.keys.allSatisfy { keys.contains($0) }
    }

    /// The words a draw line shows (labels, cards, answers), for history and logs.
    public static func textOf(_ cmd: Command) -> String {
        for key in ["text", "label"] {
            if let v = cmd.args[key], v.truthy { return STCommands.pyStr(v) }
        }
        return ""
    }

    /// What the client reports back (`draw.event`), as feedback lines for the model.
    public static let EVENT_KINDS = ["cleared", "dismissed", "moved", "paused", "resumed"]

    /// One planner feedback line for a `draw.event` from the client.
    public static func feedbackLine(_ kind: String, _ ids: [String]? = nil, _ by: String = "user") -> String {
        let named = (ids ?? []).map { "@" + $0 }.joined(separator: ", ")
        let names = named.isEmpty ? "a drawing" : named
        switch kind {
        case "cleared":
            return by == "user" ? "The user cleared your drawings. Do not draw them again unless asked."
                : "Your drawings were cleared."
        case "dismissed":
            if by == "client" { return "The client removed \(names)." }
            return "The user dismissed \(names). Do not draw it again unless asked."
        case "moved":
            return "\(names) moved with its window or element: the screen changed, look again before clicking."
        case "paused":
            return "The user paused drawing: draw lines are not shown until they turn it back on. Answer with say."
        case "resumed":
            return "Drawing is back on."
        default:
            return "drawing event \(kind)"
        }
    }
}

// MARK: - limits

/// What the brain lets a model draw, before any line reaches the client.
///
/// - `perTurn` draw lines in one model turn,
/// - `perWindow` in any `windowS` seconds (a stuck model cannot flood),
/// - `maxKept` kept drawings at once (`clear` and `erase` free them).
///
/// The client keeps its own limits too (shapes on screen, secure fields). A class, as the planner and the session share
/// one (the Python dataclass is a shared object).
public final class DrawBudget: @unchecked Sendable {
    public var perTurn: Int
    public var perWindow: Int
    public var windowS: Double
    public var maxKept: Int
    public var answersPerTurn: Int
    public var times: [Double] = []
    public var turnCount = 0
    public var turnAnswers = 0
    public var kept: Set<String> = []
    public var keptAnonymous = 0

    public init(perTurn: Int = 12, perWindow: Int = 24, windowS: Double = 10.0, maxKept: Int = 8,
                answersPerTurn: Int = 2)
    {
        self.perTurn = perTurn
        self.perWindow = perWindow
        self.windowS = windowS
        self.maxKept = maxKept
        self.answersPerTurn = answersPerTurn
    }

    public func newTurn() {
        turnCount = 0
        turnAnswers = 0
    }

    /// nil when the line may go out (and it is counted), else why not.
    public func check(_ cmd: Command, _ now: Double) -> String? {
        let verb = STDraw.baseVerb(cmd.verb)
        if verb == "clear" {
            kept.removeAll()
            keptAnonymous = 0
            return nil
        }
        if verb == "erase" {
            if let id = cmd.args["id"]?.string { kept.remove(id) }
            return nil
        }
        times = times.filter { now - $0 < windowS }
        if turnCount >= perTurn { return "too many drawings this turn (at most \(perTurn)); clear or erase first" }
        if times.count >= perWindow { return "drawing too fast (at most \(perWindow) in \(STPy.formatFixed(windowS, 0)) s)" }
        if verb == "answer", turnAnswers >= answersPerTurn { return "at most \(answersPerTurn) answer cards per turn" }
        if cmd.args["keep"]?.truthy ?? false {
            let name = cmd.args["id"]?.string
            if !(name.map { kept.contains($0) } ?? false), kept.count + keptAnonymous >= maxKept {
                return "at most \(maxKept) kept drawings; erase or clear first"
            }
            if let name, !name.isEmpty {
                kept.insert(name)
            } else {
                keptAnonymous += 1
            }
        } else if let id = cmd.args["id"]?.string, !id.isEmpty {
            kept.remove(id)  // redrawn without keep: it fades now
        }
        turnCount += 1
        turnAnswers += verb == "answer" ? 1 : 0
        times.append(now)
        return nil
    }

    /// The user wiped the drawings (Esc, menu): nothing is kept any more.
    public func cleared() {
        kept.removeAll()
        keptAnonymous = 0
    }

    /// A kept line counted by `check` never stayed on screen (the gate or the client refused it): its kept slot is
    /// free again.
    public func release(_ cmd: Command) {
        if !(cmd.args["keep"]?.truthy ?? false) || ["clear", "erase"].contains(STDraw.baseVerb(cmd.verb)) { return }
        if let id = cmd.args["id"]?.string, !id.isEmpty {
            kept.remove(id)
        } else if keptAnonymous > 0 {
            keptAnonymous -= 1
        }
    }

    /// The user dismissed drawings (click, menu): named ones free their kept slot; an unnamed one frees one unnamed
    /// slot.
    public func dismissed(_ ids: [String]) {
        if !ids.isEmpty {
            kept.subtract(ids)
        } else if keptAnonymous > 0 {
            keptAnonymous -= 1
        }
    }
}
