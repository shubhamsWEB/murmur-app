// Port of starling/commands.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): line-command grammar, incremental parser and validation.
//
// One command per line; a line is executed as soon as its newline arrives.
//
//     move X Y            click X Y [left|right|middle] [xN]     double X Y
//     drag X1 Y1 X2 Y2    scroll X Y DX DY                        type "text"
//     press KEY[+KEY]     hold KEY | release KEY                  wait MS
//     hold mouse [left|right|middle] | release mouse
//     inspect X Y W H     say "short spoken reply"                done "summary"
//     task add "..." | task activate ID | task done ID | note "..."
//     point "Click the Apply button"   (hand one mouse step to the pointer lane)
//     open "Safari" | open "Downloads"  (open or bring forward an app, or open a
//                                        folder; the client resolves the name)
//     copy X Y W H        (copy that part of the screenshot to the clipboard as
//                          an image; the brain crops the frame, the client only
//                          puts the picture on the clipboard)
//     press #N | click #N  type #N "text"  focus #N   (act on element N of the
//                                                      accessibility table)
//     point X Y ["label"] | point #N ["label"]        (Guide: show, never act)
//     circle X Y R    arrow X1 Y1 X2 Y2    highlight X Y W H    clear
//     box, ellipse, line, stroke, step, label, card, text, pen, marker, erase,
//     answer                                          (drawings and the answer
//                                                      card on the overlay, see
//                                                      Draw.swift; an `ink `
//                                                      prefix is accepted)
//
// Coordinates are screenshot pixels. Element lines are valid only when the parser has the element table the model was
// shown (`elements:`); the id must be in it. They carry no coordinates: the client acts on the element itself. The
// parser is lenient with what models actually write: bullets, numbering, backticks, code fences, commas between
// numbers, `click(10, 20)` and smart quotes are accepted. Prose lines that do not start with a verb are ignored (kept
// in `LineParser.prose`).
//
// StarlingCore's `CommandParser` is the Mac client's reader of the lines the brain sends (an enum per verb, its own
// wording for refusals, no element tables, no grid): it is not this module, so the brain has its own, line for line
// the Python, with the Python's `Command` (verb, args dict, raw, index, source). Inside StarlingBrain `Command` and
// `LineParser` mean these; StarlingCore's are `StarlingCore.Command` and `StarlingCore.LineParser`. Patterns read text
// as Python's `re` does (PyPattern: Python's \s, \w, \d, \b, `.` and `$`). Fixtures:
// shell/starling/clients/brain/agent/tests/fixtures/commands.json and Starling's
// shell/starling/clients/brain/lines/tests/fixtures/lines_cases.json (Tests/StarlingBrainTests/CommandsTests.swift).

import Foundation
import StarlingCore

/// One parsed line (the Python dataclass). `args` is the Python dict, in insertion order.
public struct Command: Equatable, Sendable {
    public var verb: String
    public var args: STPyDict
    public var raw: String
    public var index: Int
    /// The line as the model wrote it, when `raw` was rewritten (coordinates converted from the model's grid). Shown
    /// back to that model.
    public var source: String?

    public init(_ verb: String, _ args: STPyDict, _ raw: String, _ index: Int = 0, source: String? = nil) {
        self.verb = verb
        self.args = args
        self.raw = raw
        self.index = index
        self.source = source
    }

    public func summary() -> String { raw }

    /// `as_written`
    public var asWritten: String { source ?? raw }

    /// `args[key]` as an int (0 when missing or not an int).
    public func int(_ key: String) -> Int { args[key]?.int ?? 0 }

    /// `args[key]` as text, when it is a str.
    public func str(_ key: String) -> String? { args[key]?.string }
}

/// A line that names a verb but cannot run, and why.
public struct Rejected: Equatable, Sendable {
    public var raw: String
    public var reason: String
    public var index: Int

    public init(raw: String, reason: String, index: Int = 0) {
        self.raw = raw
        self.reason = reason
        self.index = index
    }
}

/// `Parsed = Union[Command, Rejected]`
public enum Parsed: Equatable, Sendable {
    case command(Command)
    case rejected(Rejected)

    public var command: Command? { if case .command(let c) = self { return c }; return nil }
    public var rejected: Rejected? { if case .rejected(let r) = self { return r }; return nil }
    public var raw: String {
        switch self {
        case .command(let c): return c.raw
        case .rejected(let r): return r.raw
        }
    }
    public var index: Int {
        switch self {
        case .command(let c): return c.index
        case .rejected(let r): return r.index
        }
    }

    /// The shape of Starling's line fixtures: `{"verb", "args", "raw", "index", "source"}` or
    /// `{"rejected": true, "raw", "reason", "index"}`.
    public var json: STPyJSON {
        switch self {
        case .command(let c):
            return .object(STPyDict([("verb", .string(c.verb)), ("args", .object(c.args)), ("raw", .string(c.raw)),
                                     ("index", .int(c.index)), ("source", c.source.map(STPyJSON.string) ?? .null)]))
        case .rejected(let r):
            return .object(STPyDict([("rejected", .bool(true)), ("raw", .string(r.raw)), ("reason", .string(r.reason)),
                                     ("index", .int(r.index))]))
        }
    }
}

/// The element table the model was shown this turn, as the parser reads it: anything with `.get(n) -> dict`, and
/// optionally `.table` (its id). ElementTable is one; `ElementMap` is a plain dict (no id).
public protocol CommandElements {
    /// `elements.get(n)`: element n (a dict), or nil.
    func element(_ n: Int) -> STPyJSON?
    /// `getattr(elements, "table", None)`
    var tableID: STPyJSON { get }
}

/// A plain dict of elements by number (Python's `{n: {...}}`): no table id.
public struct ElementMap: CommandElements {
    public var items: [Int: STPyJSON]
    public var tableID: STPyJSON

    public init(_ items: [Int: STPyJSON], table: STPyJSON = .null) {
        self.items = items
        self.tableID = table
    }

    public func element(_ n: Int) -> STPyJSON? { items[n] }
}

/// commands.py's module-level names.
public enum STCommands {
    /// Every drawing verb (draw.py); the `ink ` prefix takes any of them.
    public static let INK_VERBS: Set<String> = STDraw.DRAW_VERBS
    public static let VERBS: Set<String> = Set([
        "move", "click", "double", "drag", "scroll", "type", "press", "hold", "release", "wait", "inspect", "say",
        "done", "task", "note", "point", "focus", "open", "ink", "copy",
    ]).union(INK_VERBS)
    public static let VERB_ALIASES: [String: String] = [
        "doubleclick": "double", "double_click": "double", "dblclick": "double", "rightclick": "click",
        "right_click": "click", "mouse_move": "move", "hover": "move", "key": "press", "hotkey": "press",
        "keypress": "press", "sleep": "wait", "finish": "done", "write": "type",
    ].merging(STDraw.DRAW_ALIASES) { a, _ in a }
    /// Element commands (internal verbs; the wire line is `press #N`, `type #N "..."`, `focus #N`). They act on an
    /// accessibility element by its id in the table.
    public static let ELEMENT_VERBS: Set<String> = ["el_press", "el_type", "el_focus"]
    /// Commands that change the outside world (used by safety and timing).
    public static let MUTATING: Set<String> = Set(["click", "double", "drag", "type", "press", "hold", "scroll", "open",
                                                   "copy"]).union(ELEMENT_VERBS)
    public static let POINTER: Set<String> = ["move", "click", "double", "drag", "scroll", "inspect"]
    /// Mouse drawing in one turn, enforced by the brain where lines run (not only said in the prompt): at most this
    /// many strokes (a `drag` line, or a `hold mouse` ... `release mouse` path), and at most this many `move` points
    /// while the button is held. Past either, the rest of the turn is skipped (a release that lets go of a held button
    /// still runs) and the model goes on next turn.
    public static let MAX_STROKES_PER_TURN = 6
    public static let MAX_STROKE_POINTS = 40
    /// Rectangles of the screenshot: X Y W H.
    public static let RECT_VERBS: Set<String> = ["inspect", "highlight", "copy"]
    /// Guide mode shows, it never acts: `point X Y` (point_at), `point #N` (el_point), drawings and the answer card
    /// only draw on the client's overlay.
    public static let SHOW_VERBS: Set<String> = Set(["point_at", "el_point"]).union(STDraw.ALL_DRAW_VERBS)
    /// Element-id lines the client resolves in its table (acting or not).
    public static let ELEMENT_REF_VERBS: Set<String> = ELEMENT_VERBS.union(["el_point"]).union(STDraw.ELEMENT_DRAW_VERBS)
    /// Lines with screenshot coordinates (grid conversion, stale checks).
    public static let COORD_VERBS: Set<String> = POINTER.union(["point_at", "circle", "arrow", "highlight", "copy"])
    /// Everything Guide mode lets through. Anything else (including `open`) is refused in code (brain and client), so
    /// a verb added later is refused until it is listed here.
    public static let GUIDE_VERBS: Set<String> = Set(["say", "done", "note", "task", "wait", "inspect"]).union(SHOW_VERBS)
    public static let STRING_VERBS: Set<String> = ["type", "say", "done", "note", "point", "open"]

    // Murmur: verbs the embedding app adds, each taking one quoted string like `say` (Murmur's `murmur "<request>"`,
    // which hands a request to Murmur's own agent). Empty unless the app registers some, so by default the grammar is
    // Starling's. A brain runs these lines through its `appLines`.
    private static let appVerbLock = NSLock()
    nonisolated(unsafe) private static var _appVerbs: Set<String> = []
    public static var appVerbs: Set<String> {
        get { appVerbLock.lock(); defer { appVerbLock.unlock() }; return _appVerbs }
        set { appVerbLock.lock(); _appVerbs = newValue; appVerbLock.unlock() }
    }
    /// The most an app line carries.
    public static let MAX_APP_CHARS = 1_000
    public static let MAX_WAIT_MS = 10_000
    /// copy X Y W H: smaller than this is a slip, not a picture
    public static let MIN_COPY_PX = 8
    public static let MAX_TYPE_CHARS = 2_000
    public static let MAX_POINT_CHARS = 200
    public static let MAX_OPEN_CHARS = 200
    public static let MAX_LABEL_CHARS = 120
    public static let MAX_ELEMENT_ID = 100_000
    public static let NAME_KEYS = ["title", "label", "placeholder", "help", "id"]

    // MARK: - patterns

    static let NUM = #"-?\d+(?:\.\d+)?"#
    static let reElement = PyPattern(#"#(\d{1,6})\b((?:.|\n)*)$"#)  // re.S
    static let rePrefix = PyPattern(#"^\s*(?:[-*•>]+\s*|\d+[.)]\s+|`+)?"#)
    static let reCall = PyPattern(#"^([A-Za-z_]+)\((.*)\)\s*;?$"#)
    static let reVerb = PyPattern(#"([A-Za-z_]+)\b(.*)$"#)
    static let reNum = PyPattern(NUM)
    static let rePoint = PyPattern("(\(NUM))[\\s,]+(\(NUM))((?:.|\\n)*)$")  // re.S
    static let reSep = PyPattern(#"[\s,]+"#)
    static let reClickCount = PyPattern("x[1-3]")
    static let reTaskID = PyPattern("[0-9]{1,18}")
    static let reFenceTag = PyPattern("[A-Za-z0-9_-]+")
    static let reQwen3 = PyPattern("qwen3-vl(?:$|[:-])")

    /// `s.strip()`, without copying a string that has nothing to strip (the parser strips every line several times).
    @inline(__always) static func strip(_ s: String) -> String {
        if let f = s.unicodeScalars.first, let l = s.unicodeScalars.last, !STPy.isSpace(f), !STPy.isSpace(l) { return s }
        return STPy.strip(s)
    }

    // MARK: - quoting

    /// Double-quoted, with the escapes `unquote` (and the Swift parser) read.
    public static func quote(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.append("\"")
        for c in text.unicodeScalars {
            switch c {
            case "\\": out.append(contentsOf: "\\\\".unicodeScalars)
            case "\"": out.append(contentsOf: "\\\"".unicodeScalars)
            case "\n": out.append(contentsOf: "\\n".unicodeScalars)
            case "\t": out.append(contentsOf: "\\t".unicodeScalars)
            default: out.append(c)
            }
        }
        out.append("\"")
        return String(out)
    }

    /// `_unquote`: strip, then drop matching quotes and read the escapes.
    public static func unquote(_ text: String) -> String {
        let s = Array(STCommands.strip(text).unicodeScalars)
        guard s.count >= 2, s[0] == s[s.count - 1], s[0] == "\"" || s[0] == "'" else { return STCommands.strip(text) }
        let inner = s[1..<(s.count - 1)].map { $0 }
        var out = String.UnicodeScalarView()
        var i = 0
        while i < inner.count {
            let ch = inner[i]
            if ch == "\\", i + 1 < inner.count {
                switch inner[i + 1] {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "\"": out.append("\"")
                case "'": out.append("'")
                case "\\": out.append("\\")
                default:
                    out.append("\\")
                    out.append(inner[i + 1])
                }
                i += 2
                continue
            }
            out.append(ch)
            i += 1
        }
        return String(out)
    }

    /// `_unterminated_quote`: True when `text` opens a quote that never closes (a cut-off line).
    public static func unterminatedQuote(_ text: String) -> Bool {
        let s = Array(STCommands.strip(text).unicodeScalars)
        guard let q = s.first, q == "\"" || q == "'" else { return false }
        var i = 1
        while i < s.count {
            if s[i] == "\\" {
                i += 2
                continue
            }
            if s[i] == q { return false }
            i += 1
        }
        return true
    }

    /// A string of at least two code points whose first is a quote and last the same quote.
    static func isQuoted(_ s: String) -> Bool {
        let u = Array(s.unicodeScalars)
        return u.count >= 2 && (u[0] == "\"" || u[0] == "'") && u[u.count - 1] == u[0]
    }

    // MARK: - elements

    /// `str(x)` of a JSON value, as Python prints what json.loads gives.
    static func pyStr(_ v: STPyJSON) -> String {
        switch v {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .float(let f): return STPy.repr(f)
        case .bool(let b): return b ? "True" : "False"
        case .null: return "None"
        default: return STPy.jsonDumps(v, ensureAscii: false)
        }
    }

    /// The element's visible name: title, label, placeholder, help (tooltip), then id.
    public static func elementName(_ el: STPyDict) -> String {
        for k in NAME_KEYS {
            if let v = el[k]?.string, !STCommands.strip(v).isEmpty { return STCommands.strip(v) }
        }
        return ""
    }

    /// AXButton -> button, AXTextField -> textfield.
    public static func elementRole(_ el: STPyDict) -> String {
        let r = el["role"].flatMap { $0.truthy ? pyStr($0) : nil } ?? ""
        let low = STPy.lower(STPy.startsWith(r, "AX") ? STPy.slice(r, 2) : r)
        return low.isEmpty ? "element" : low
    }

    /// `button "Send"`; an unnamed element by its nearest named ancestor (`button in "Message actions"`). Untrusted
    /// app text, name capped at 80.
    public static func elementDescribe(_ el: STPyDict) -> String {
        let name = elementName(el)
        if !name.isEmpty { return "\(elementRole(el)) \(quote(STPy.slice(name, 0, 80)))" }
        if let a = el["ancestor"]?.string, !STCommands.strip(a).isEmpty {
            return "\(elementRole(el)) in \(quote(STPy.slice(STCommands.strip(a), 0, 80)))"
        }
        return elementRole(el)
    }

    /// Every name the element goes by, for the safety gate's name floor: all of title, label, placeholder, help and id
    /// (an icon button titled "🗑" may have id "delete-button"), and the nearest named ancestor when the element has no
    /// name of its own.
    public static func elementNames(_ el: STPyDict) -> [String] {
        var out = NAME_KEYS.compactMap { k -> String? in
            guard let v = el[k]?.string, !STCommands.strip(v).isEmpty else { return nil }
            return STCommands.strip(v)
        }
        if out.isEmpty, let a = el["ancestor"]?.string, !STCommands.strip(a).isEmpty { out.append(STCommands.strip(a)) }
        return out
    }

    /// The title and text of the dialog, sheet or alert the element sits in (`Delete "Report 12"? This cannot be
    /// undone.`), or "".
    public static func elementDialog(_ el: STPyDict) -> String {
        el["dialog"]?.string.map(STPy.strip) ?? ""
    }

    /// The element an element-id line stands for, or nil for other commands.
    public static func commandElement(_ cmd: Command) -> STPyJSON? {
        ELEMENT_REF_VERBS.contains(cmd.verb) ? cmd.args["element"] : nil
    }

    /// What an element id stands for: `button "Send"` (name capped at 80 characters), or "" for other commands. Role
    /// and name come from the target app, so callers treat this as untrusted app text.
    public static func elementText(_ cmd: Command) -> String {
        guard let el = commandElement(cmd), el.truthy, let d = el.object else { return "" }
        return elementDescribe(d)
    }

    /// The line plus what an element id stands for, for the confirmation pill and logs: `press #12 (button "Send")`.
    public static func describeCommand(_ cmd: Command) -> String {
        let what = elementText(cmd)
        return what.isEmpty ? cmd.raw : "\(cmd.raw) (\(what))"
    }

    // MARK: - parsing

    static let smartQuotes: Set<Unicode.Scalar> = ["“", "”", "„", "‘", "’"]

    static func clean(_ line: String) -> String {
        var translated = line
        if line.unicodeScalars.contains(where: smartQuotes.contains) {
            var u = String.UnicodeScalarView()
            for c in line.unicodeScalars {
                switch c {
                case "“", "”", "„": u.append("\"")
                case "‘", "’": u.append("'")
                default: u.append(c)
                }
            }
            translated = String(u)
        }
        var s = STCommands.strip(translated)
        s = rePrefix.re.sub(s, count: 1) { _ in "" }
        s = STCommands.strip(STPy.rstrip(s, "`"))
        // click(10, 20) / click 10,20 -> click 10 20
        return reCall.re.sub(s) { m in (m.group(1) ?? "") + " " + (m.group(2) ?? "") }
    }

    /// `_nums`: the first `n` tokens as ints (float() then round()), each a number within 32 bits, or nil.
    static func nums(_ tokens: [String], _ n: Int) -> [Int]? {
        guard tokens.count >= n else { return nil }
        var out: [Int] = []
        for t in tokens.prefix(n) {
            guard reNum.fullmatch(t) != nil, let value = t.utf8.allSatisfy({ $0 < 0x80 }) ? Double(t) : STPy.float(t),
                  value >= -2147483648.0, value <= 2147483647.0 else { return nil }
            out.append(Int(STPy.round(value)))
        }
        return out
    }

    /// `_label`: an optional quoted label after a point: "" when absent, nil when the tail is not one short quoted
    /// string.
    static func label(_ raw: String) -> String? {
        var tail = STCommands.strip(raw)
        if STPy.startsWith(tail, ":") { tail = STCommands.strip(STPy.slice(tail, 1)) }
        if tail.isEmpty { return "" }
        guard isQuoted(tail) else { return nil }
        let text = STPy.split(unquote(tail)).joined(separator: " ")
        if STPy.len(text) > MAX_LABEL_CHARS || !STPy.isPrintable(text) { return nil }
        return text
    }

    static func firstUpper(_ word: String) -> Bool {
        guard let c = word.unicodeScalars.first else { return false }
        return c.value >= 0x41 && c.value <= 0x5A
    }

    /// `press #N`, `click #N`, `type #N "text"`, `focus #N`, `point #N "label"`.
    static func elementLine(_ verb: String, _ verbRaw: String, _ verbWord: String, _ rest: String, _ raw: String,
                            _ index: Int, _ elements: CommandElements?) -> Parsed?
    {
        func bad(_ reason: String) -> Parsed { .rejected(Rejected(raw: raw, reason: reason, index: index)) }
        guard let m = reElement.match(rest) else {
            return firstUpper(verbWord) ? nil : bad("\(verb) needs #N (an element id from the table)")
        }
        let n = STPy.int(m.group(1) ?? "") ?? 0
        var tail = STCommands.strip(m.group(2) ?? "")
        guard 1 <= n, n <= MAX_ELEMENT_ID else { return bad("no element #\(n) in the table") }
        var text: String?
        var pointLabel: String?
        let kind: String
        if verb == "point" {
            guard let l = label(tail) else { return bad("point #N takes an optional quoted label: point #N \"label\"") }
            pointLabel = l
            kind = "el_point"
        } else if verb == "press" || verb == "click" {
            if verbRaw == "rightclick" || verbRaw == "right_click" || !tail.isEmpty {
                return bad("press #N takes no options; use coordinates for right or multiple clicks")
            }
            kind = "el_press"
        } else if verb == "focus" {
            if !tail.isEmpty { return bad("focus #N takes no options") }
            kind = "el_focus"
        } else {
            if STPy.startsWith(tail, ":") { tail = STCommands.strip(STPy.slice(tail, 1)) }
            guard isQuoted(tail) else { return bad("type #N needs quoted text: type #N \"text\"") }
            let t = unquote(tail)
            if t.isEmpty { return bad("type needs text") }
            if STPy.len(t) > MAX_TYPE_CHARS { return bad("type text longer than \(MAX_TYPE_CHARS) chars") }
            text = t
            kind = "el_type"
        }
        guard let elements else { return bad("no element table this turn; use coordinates") }
        guard let el = elements.element(n), let dict = el.object else { return bad("no element #\(n) in the table") }
        if kind != "el_focus", kind != "el_point", case .bool(false)? = dict["enabled"] {
            return bad("element #\(n) is disabled")
        }
        var args = STPyDict([("el", .int(n)), ("element", el), ("table", elements.tableID)])
        let line: String
        if kind == "el_point" {
            let l = pointLabel ?? ""
            args["label"] = .string(l.isEmpty ? STPy.slice(elementName(dict), 0, MAX_LABEL_CHARS) : l)
            line = "point #\(n)" + (l.isEmpty ? "" : " \(quote(l))")
        } else if let text {
            args["text"] = .string(text)
            line = "type #\(n) \(quote(text))"
        } else {
            line = "\(kind == "el_focus" ? "focus" : "press") #\(n)"
        }
        return .command(Command(kind, args, line, index, source: STPy.eq(raw, line) ? nil : raw))
    }

    /// Parse one line. Returns nil for blank lines and prose.
    ///
    /// `elements`: the element table the model was shown this turn (anything with `.get(n) -> dict`, optionally
    /// `.table` for its id). Without it, element lines are rejected so the model falls back to coordinates.
    public static func parseLine(_ line: String, width: Int? = nil, height: Int? = nil, index: Int = 0,
                                 elements: CommandElements? = nil) -> Parsed?
    {
        let s = clean(line)
        if s.isEmpty || STPy.startsWith(s, "#") || STPy.startsWith(s, "//") { return nil }
        guard let m = reVerb.match(s) else { return nil }
        let verbWord = m.group(1) ?? ""
        var verb = STPy.lower(verbWord)
        var rest = STCommands.strip(m.group(2) ?? "")
        let verbRaw = verb
        verb = VERB_ALIASES[verb] ?? verb
        let appVerb = !VERBS.contains(verb) && appVerbs.contains(verb)
        guard VERBS.contains(verb) || appVerb else { return nil }
        // A capitalised prose sentence like "Move the mouse to..." has no numbers; treat verb lines that clearly
        // aren't commands as prose, not errors.
        let raw = s

        func bad(_ reason: String) -> Parsed { .rejected(Rejected(raw: raw, reason: reason, index: index)) }
        func ok(_ verb: String, _ args: STPyDict) -> Parsed { .command(Command(verb, args, raw, index)) }
        func inBounds(_ x: Int, _ y: Int) -> Bool {
            guard let width, let height else { return x >= 0 && y >= 0 }
            return 0 <= x && x < width && 0 <= y && y < height
        }

        if verb == "ink" {
            let sub = reVerb.match(rest)
            let subVerb = sub.map { m -> String in
                let w = STPy.lower(m.group(1) ?? "")
                return STDraw.DRAW_ALIASES[w] ?? w
            } ?? ""
            guard INK_VERBS.contains(subVerb), let sub else {
                return firstUpper(verbWord) ? nil : bad("ink needs a shape: box, circle, arrow, line, pen, clear...")
            }
            verb = subVerb
            rest = STCommands.strip(sub.group(2) ?? "")
        }

        if verb == "focus" || (["press", "click", "type", "point"].contains(verb) && STPy.startsWith(rest, "#")) {
            return elementLine(verb, verbRaw, verbWord, rest, raw, index, elements)
        }

        if verb == "point", reNum.match(rest) != nil {
            // Guide mode: show a place (the pointer overlay flies there with a label).
            let pm = rePoint.match(rest)
            guard let pm, let xy = nums([pm.group(1) ?? "", pm.group(2) ?? ""], 2) else {
                return bad("point needs X Y: point X Y \"label\"")
            }
            if !inBounds(xy[0], xy[1]) { return bad("point \(xy[0]),\(xy[1]) outside screenshot") }
            guard let l = label(pm.group(3) ?? "") else {
                return bad("point X Y takes an optional quoted label: point X Y \"label\"")
            }
            return ok("point_at", STPyDict([("x", .int(xy[0])), ("y", .int(xy[1])), ("label", .string(l))]))
        }

        if INK_VERBS.contains(verb) {
            return STDraw.parse(verb, verbWord, rest, raw, index, inBounds, (width, height), elements)
        }

        if STRING_VERBS.contains(verb) || appVerb {
            if !isQuoted(rest), firstUpper(verbWord) { return nil }  // "Type the query into..." is prose, not a command
            if STPy.startsWith(rest, ":") { rest = STCommands.strip(STPy.slice(rest, 1)) }
            if unterminatedQuote(rest) { return bad("unterminated quoted string") }
            let text = unquote(rest)
            if appVerb, !(!STCommands.strip(text).isEmpty && STPy.len(text) <= MAX_APP_CHARS) {
                return bad("\(verb) needs one request in quotes (1-\(MAX_APP_CHARS) chars)")
            }
            if verb == "type", text.isEmpty { return bad("type needs text") }
            if verb == "type", STPy.len(text) > MAX_TYPE_CHARS { return bad("type text longer than \(MAX_TYPE_CHARS) chars") }
            if verb == "point",
               !(!STCommands.strip(text).isEmpty && STPy.len(text) <= MAX_POINT_CHARS && STPy.isPrintable(text))
            {
                return bad("point needs one short instruction (1-\(MAX_POINT_CHARS) printable chars)")
            }
            if verb == "open" {
                if !(!STCommands.strip(text).isEmpty && STPy.len(text) <= MAX_OPEN_CHARS && STPy.isPrintable(text)) {
                    return bad("open needs an app, folder or link (1-\(MAX_OPEN_CHARS) printable chars)")
                }
                if let error = STOpenLinks.linkError(text) { return bad(error) }
            }
            return ok(verb, STPyDict([("text", .string(text))]))
        }

        let tokens = reSep.re.split(rest).filter { !$0.isEmpty }
        let firstIsNum = tokens.first.map { reNum.match($0) != nil } ?? false

        switch verb {
        case "move", "double":
            guard let xy = nums(tokens, 2) else { return firstIsNum ? bad("\(verb) needs X Y") : nil }
            if !inBounds(xy[0], xy[1]) { return bad("point \(xy[0]),\(xy[1]) outside screenshot") }
            return ok(verb, STPyDict([("x", .int(xy[0])), ("y", .int(xy[1]))]))
        case "click":
            guard let xy = nums(tokens, 2) else { return firstIsNum ? bad("click needs X Y") : nil }
            if !inBounds(xy[0], xy[1]) { return bad("point \(xy[0]),\(xy[1]) outside screenshot") }
            var button = verbRaw == "rightclick" || verbRaw == "right_click" ? "right" : "left"
            var count = 1
            for t in tokens.dropFirst(2) {
                let tl = STPy.lower(t)
                if ["left", "right", "middle"].contains(tl) {
                    button = tl
                } else if reClickCount.fullmatch(tl) != nil {
                    count = STPy.int(STPy.slice(tl, 1)) ?? 0
                } else {
                    return bad("unknown click option \(STPy.repr(t))")
                }
            }
            if !(1...3).contains(count) { return bad("click count must be 1-3") }
            return ok("click", STPyDict([("x", .int(xy[0])), ("y", .int(xy[1])), ("button", .string(button)),
                                         ("count", .int(count))]))
        case "drag":
            guard let v = nums(tokens, 4) else { return bad("drag needs X1 Y1 X2 Y2") }
            if !(inBounds(v[0], v[1]) && inBounds(v[2], v[3])) { return bad("drag point outside screenshot") }
            return ok("drag", STPyDict([("x1", .int(v[0])), ("y1", .int(v[1])), ("x2", .int(v[2])), ("y2", .int(v[3]))]))
        case "scroll":
            guard let v = nums(tokens, 4) else { return bad("scroll needs X Y DX DY") }
            if !inBounds(v[0], v[1]) { return bad("scroll point outside screenshot") }
            return ok("scroll", STPyDict([("x", .int(v[0])), ("y", .int(v[1])), ("dx", .int(v[2])), ("dy", .int(v[3]))]))
        case "inspect":
            guard let v = nums(tokens, 4) else { return bad("inspect needs X Y W H") }
            if v[2] <= 0 || v[3] <= 0 { return bad("inspect needs positive W H") }
            return ok("inspect", STPyDict([("x", .int(v[0])), ("y", .int(v[1])), ("w", .int(v[2])), ("h", .int(v[3]))]))
        case "copy":
            guard let v = nums(tokens, 4) else { return bad("copy needs X Y W H") }
            if v[2] < MIN_COPY_PX || v[3] < MIN_COPY_PX { return bad("copy needs W and H of at least \(MIN_COPY_PX)") }
            if !inBounds(v[0], v[1]) { return bad("copy region starts outside screenshot") }
            return ok("copy", STPyDict([("x", .int(v[0])), ("y", .int(v[1])), ("w", .int(v[2])), ("h", .int(v[3]))]))
        case "press":
            guard let first = tokens.first else { return bad("press needs KEY[+KEY]") }
            let combo = STPy.contains(rest, "+") ? STActKeys.parseCombo(STPy.replace(rest, " ", ""))
                : STActKeys.parseCombo(first)
            guard let combo else { return bad("unknown key in \(STPy.repr(rest))") }
            return ok("press", STPyDict([("keys", .array(combo.map(STPyJSON.string)))]))
        case "hold", "release":
            guard let first = tokens.first else { return bad("\(verb) needs KEY") }
            if STPy.lower(first) == "mouse" {
                // hold mouse [left|right|middle] / release mouse: press or release a button at the current pointer
                // (pair with move for drags).
                let button = tokens.count > 1 ? STPy.lower(tokens[1]) : "left"
                if !["left", "right", "middle"].contains(button) {
                    return bad("unknown mouse button \(STPy.repr(tokens[1]))")
                }
                return ok(verb, STPyDict([("key", "mouse"), ("button", .string(button)), ("modifier", false)]))
            }
            guard let key = STActKeys.normalizeKey(first) else {
                if verb == "release", STPy.lower(first) == "all" { return ok("release", STPyDict([("key", "all")])) }
                return bad("unknown key \(STPy.repr(first))")
            }
            return ok(verb, STPyDict([("key", .string(key)), ("modifier", .bool(STActKeys.modifiers.contains(key)))]))
        case "wait":
            guard let v = nums(tokens, 1) else { return bad("wait needs MS") }
            if !(0...MAX_WAIT_MS).contains(v[0]) { return bad("wait must be 0-\(MAX_WAIT_MS) ms") }
            return ok("wait", STPyDict([("ms", .int(v[0]))]))
        case "task":
            let (head, _, tail) = STPy.partition(rest, " ")
            let sub = STPy.lower(head)
            if sub == "add" {
                if unterminatedQuote(tail) { return bad("unterminated quoted string") }
                let text = unquote(tail)
                if text.isEmpty { return bad("task add needs text") }
                return ok("task", STPyDict([("op", "add"), ("text", .string(text))]))
            }
            if sub == "activate" || sub == "done" {
                let tid = STPy.strip(STCommands.strip(tail), "\"")
                guard reTaskID.fullmatch(tid) != nil, let id = Int(tid) else { return bad("task \(sub) needs a numeric ID") }
                return ok("task", STPyDict([("op", .string(sub)), ("id", .int(id))]))
            }
            return bad("task needs add|activate|done")
        default:
            return nil
        }
    }

    // MARK: - coordinates

    // How a model writes X and Y. "pixels": screenshot pixels (the grammar's native space). "norm1000": a 0-1000 grid
    // over the screenshot, x then y, used by Gemini and Qwen3-VL. Lines in "norm1000" are validated on the grid, then
    // converted to the frame's pixels (the whole display or the app crop, whichever the frame is) and rewritten, so the
    // safety gate, the logs and the client only ever see pixels.
    public static let PIXELS = "pixels"
    public static let NORM1000 = "norm1000"
    public static let COORDINATE_SPACES = [PIXELS, NORM1000]
    public static let GRID = 1000

    /// 0-1000 grid -> [0, size - 1] pixels (same rule as Gemini computer use).
    public static func gridToPx(_ value: Int, _ size: Int) -> Int {
        let v = max(0, min(GRID - 1, value))
        return max(0, min(size - 1, Int(Double(v) / Double(GRID) * Double(size))))
    }

    /// A width or height on the grid -> pixels, at least 1.
    public static func gridLenToPx(_ value: Int, _ size: Int) -> Int {
        max(1, Int(STPy.round(Double(max(0, min(GRID, value))) / Double(GRID) * Double(size))))
    }

    /// Canonical line for a pointer command (used after a coordinate change).
    public static func formatCommand(_ cmd: Command) -> String {
        if STDraw.ALL_DRAW_VERBS.contains(cmd.verb) { return STDraw.formatLine(cmd) }
        let a = { (k: String) in cmd.int(k) }
        switch cmd.verb {
        case "move", "double": return "\(cmd.verb) \(a("x")) \(a("y"))"
        case "click":
            let count = a("count")
            let tail = " \(cmd.str("button") ?? "")" + (count > 1 ? " x\(count)" : "")
            return "click \(a("x")) \(a("y"))\(tail)"
        case "drag": return "drag \(a("x1")) \(a("y1")) \(a("x2")) \(a("y2"))"
        case "scroll": return "scroll \(a("x")) \(a("y")) \(a("dx")) \(a("dy"))"
        case _ where RECT_VERBS.contains(cmd.verb): return "\(cmd.verb) \(a("x")) \(a("y")) \(a("w")) \(a("h"))"
        case "point_at":
            let l = cmd.args["label"]
            return "point \(a("x")) \(a("y"))" + ((l?.truthy ?? false) ? " \(quote(l?.string ?? ""))" : "")
        case "circle": return "circle \(a("x")) \(a("y")) \(a("r"))"
        case "arrow": return "arrow \(a("x1")) \(a("y1")) \(a("x2")) \(a("y2"))"
        default: return cmd.raw
        }
    }

    /// Convert a command written on the 0-1000 grid to frame pixels.
    ///
    /// Points, inspect and highlight sizes are scaled; a circle's radius is scaled by the mean of the frame's width and
    /// height (the grid stretches the two axes differently). Scroll amounts (DX DY) stay as they are, since the
    /// grammar defines them as an amount to scroll, not a place.
    public static func gridToFrame(_ cmd: Command, _ width: Int, _ height: Int) -> Parsed {
        if STDraw.ALL_DRAW_VERBS.contains(cmd.verb) { return STDraw.toFrame(cmd, width, height) }
        if !COORD_VERBS.contains(cmd.verb) { return .command(cmd) }
        var a = cmd.args
        for (kx, ky) in [("x", "y"), ("x1", "y1"), ("x2", "y2")] where a[kx] != nil {
            let (x, y) = (a[kx]?.int ?? 0, a[ky]?.int ?? 0)
            a[kx] = .int(gridToPx(x, width))
            a[ky] = .int(gridToPx(y, height))
        }
        if RECT_VERBS.contains(cmd.verb) {
            a["w"] = .int(gridLenToPx(a["w"]?.int ?? 0, width))
            a["h"] = .int(gridLenToPx(a["h"]?.int ?? 0, height))
        }
        if cmd.verb == "circle" {
            a["r"] = .int(gridLenToPx(a["r"]?.int ?? 0, Int(STPy.round(Double(width + height) / 2))))
        }
        var out = Command(cmd.verb, a, cmd.raw, cmd.index, source: cmd.raw)
        out.raw = formatCommand(out)
        return .command(out)
    }

    /// Every command of `text`, as a LineParser fed it whole and flushed. Throws LineParser's ValueError.
    public static func parseAll(_ text: String, width: Int? = nil, height: Int? = nil, space: String = PIXELS,
                                elements: CommandElements? = nil) throws -> [Parsed]
    {
        var p = try LineParser(width: width, height: height, space: space, elements: elements)
        return p.feed(text) + p.flush()
    }

    /// The space a planner writes coordinates in: `override` (config) when it names a space, else the provider's own
    /// `coordinate_space` (nil: it has none, or it is not text), else pixels.
    public static func coordinateSpace(_ providerSpace: String?, _ override: String? = nil) throws -> String {
        if let override, !override.isEmpty, override != "auto" {
            if !COORDINATE_SPACES.contains(override) {
                throw STPyValueError("unknown coordinate space \(STPy.repr(override)); use auto or one of ('pixels', 'norm1000')")
            }
            return override
        }
        if let s = providerSpace, COORDINATE_SPACES.contains(s) { return s }
        return PIXELS
    }

    /// Convention by model id, for adapters that serve many vendors' models.
    public static func modelSpace(_ model: String) -> String {
        let model = STPy.lower(model)
        // Qwen3-VL uses relative coordinates. Qwen2.5-VL uses pixels.
        let name = STPy.rpartition(model, "/").2
        if reQwen3.match(name) != nil { return NORM1000 }
        return STPy.contains(model, "gemini") ? NORM1000 : PIXELS
    }
}

/// Feed streamed text; get complete, validated commands back immediately.
///
/// `width`/`height` are the frame's pixel size. With `space: "norm1000"` the model's numbers are read on a 0-1000 grid
/// and converted to that size.
public struct LineParser {
    public var width: Int?
    public var height: Int?
    public var buffer = ""
    public var count = 0
    public var inFence = false
    public var prose: [String] = []
    public var space: String
    /// The element table shown to the model this turn.
    public var elements: CommandElements?

    /// Throws ValueError for an unknown space, or for norm1000 without the frame's width and height (grid points that
    /// cannot be converted would reach the client as if they were pixels).
    public init(width: Int? = nil, height: Int? = nil, space: String = STCommands.PIXELS,
                elements: CommandElements? = nil) throws
    {
        self.width = width
        self.height = height
        self.space = space
        self.elements = elements
        if !STCommands.COORDINATE_SPACES.contains(space) {
            throw STPyValueError("unknown coordinate space \(STPy.repr(space)); use one of ('pixels', 'norm1000')")
        }
        if space == STCommands.NORM1000, !((width ?? 0) > 0 && (height ?? 0) > 0) {
            let show = { (v: Int?) in v.map(String.init) ?? "None" }
            throw STPyValueError("norm1000 needs the frame width and height, got \(show(width))x\(show(height))")
        }
    }

    public mutating func feed(_ chunk: String) -> [Parsed] {
        buffer += chunk
        var out: [Parsed] = []
        while let nl = buffer.unicodeScalars.firstIndex(of: "\n") {
            let u = buffer.unicodeScalars
            let line = String(String.UnicodeScalarView(u[..<nl]))
            buffer = String(String.UnicodeScalarView(u[u.index(after: nl)...]))
            out += handle(line)
        }
        return out
    }

    public mutating func flush() -> [Parsed] {
        let line = buffer
        buffer = ""
        return STCommands.strip(line).isEmpty ? [] : handle(line)
    }

    mutating func handle(_ rawLine: String) -> [Parsed] {
        var line = rawLine
        let stripped = STCommands.strip(rawLine)
        if STPy.startsWith(stripped, "```") {
            inFence.toggle()
            let rest = STCommands.strip(STPy.lstrip(stripped, "`"))
            // ```text  -> language tag, ignore; ```click 1 2``` -> command
            if rest.isEmpty || (STCommands.reFenceTag.fullmatch(rest) != nil
                && !STCommands.VERBS.contains(STPy.lower(rest)))
            {
                return []
            }
            line = rest
        }
        var p: Parsed?
        if space == STCommands.NORM1000 {
            // Validate on the grid (0..1000 inclusive), then convert.
            p = STCommands.parseLine(line, width: STCommands.GRID + 1, height: STCommands.GRID + 1, index: count,
                                     elements: elements)
            if case .command(let c) = p { p = STCommands.gridToFrame(c, width ?? 0, height ?? 0) }
        } else {
            p = STCommands.parseLine(line, width: width, height: height, index: count, elements: elements)
        }
        guard let p else {
            if !stripped.isEmpty { prose.append(stripped) }
            return []
        }
        count += 1
        return [p]
    }
}
