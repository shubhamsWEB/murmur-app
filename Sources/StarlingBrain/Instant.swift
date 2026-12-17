// Port of starling/instant.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): instant commands, a small English grammar matched before any model call.
//
//     open <app or folder>       -> open "<name>"
//     scroll up|down [N]         -> scroll X Y 0 DY   (N notches of 3 lines, default 3)
//     scroll down a [full] page | page down | scroll up 2 pages | half a page
//                                -> scroll X Y 0 DY   (a page is 85% of the frame height)
//     next tab | previous tab    -> press control+tab | press control+shift+tab
//     zoom in | zoom out         -> press cmd+= | press cmd+-   (ctrl on Windows and Linux)
//     find | open the find bar | go back | go forward | reload | new tab | undo
//     (and Spanish: buscar en esta página, atrás, adelante, recargar, nueva pestaña, deshacer)
//                                -> press cmd+f | cmd+[ | cmd+] | cmd+r | cmd+t | cmd+z
//                                   (ctrl+f, alt+left, alt+right, ctrl+r, ctrl+t, ctrl+z off macOS)
//                                   all but undo only in a known browser (isBrowser)
//     press <key chord>          -> press <chord>
//     click | double click | right click   -> at the pointer
//     type <text>                -> type "<text>"
//     again | a little more      -> within 15 s of a scroll: the same scroll
//                                   (a little more: half of it)
//     another page | one more page -> the same scroll again within 15 s, else one page down
//
// A match becomes ordinary command lines. The session runs them through the safety gate and its mode (dry-run,
// background, drive) exactly like lines a model wrote. Anything else, including a phrase that only looks like one of
// these ("open the settings and turn on dark mode", "type a reply to Anna"), returns nil and goes to the model as
// before. No model, network or key is needed for a match.
//
// Every pattern is the Python one, read as Python's `re` reads it (PyPattern: its whitespace, word characters, digits
// of every script, and IGNORECASE's own folding, where `ı` matches `i` and `ſ` matches `s` but `ß` never matches
// "ss"). The one named-group pattern (the shortcut phrases) is tried one alternative at a time, in order, which is what
// its `lastgroup` reports. Fixtures: shell/starling/clients/brain/agent/tests/fixtures/instant.json.

import Foundation
import StarlingCore

/// A matched command that cannot run here; the message is for the user.
public struct InstantError: Error, Equatable, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// What an instant phrase asks for (the Python's frozen dataclass).
public struct Intent: Equatable, Sendable {
    /// open | scroll | press | click | type | repeat
    public var kind: String
    /// open: the name; type: the text
    public var text: String
    public var keys: [String]
    public var dx: Int
    public var dy: Int
    public var button: String
    public var count: Int
    /// repeat: 1 = again, 0.5 = a little more
    public var scale: Double
    /// scroll: signed pages (down > 0); plan() turns it into pixels of the frame
    public var pages: Double

    public init(_ kind: String, text: String = "", keys: [String] = [], dx: Int = 0, dy: Int = 0,
                button: String = "left", count: Int = 1, scale: Double = 1.0, pages: Double = 0.0)
    {
        self.kind = kind
        self.text = text
        self.keys = keys
        self.dx = dx
        self.dy = dy
        self.button = button
        self.count = count
        self.scale = scale
        self.pages = pages
    }
}

/// instant.py's module-level names.
public enum STInstant {
    public static let REPEAT_WINDOW_S = 15.0
    /// one scroll notch: 3 lines of 40 px in screenshot space
    public static let NOTCH_PX = 120
    public static let DEFAULT_NOTCHES = 3
    public static let MAX_NOTCHES = 30
    public static let MAX_OPEN_CHARS = 60
    /// a page: this much of the frame height, so a little context stays
    public static let PAGE_FRACTION = 0.85
    public static let MAX_PAGES = 10
    /// commands.MAX_OPEN_CHARS: the longest address `open` takes
    public static let MAX_LINK_CHARS = STCommands.MAX_OPEN_CHARS

    /// Words that make a phrase a task for the model rather than an instant command.
    static let reTasky = PyPattern(
        #"\b(and|then|in|into|on|onto|to|with|for|from|at|about|after|before|until|so|that|which|if)\b|[,;:!?]"#,
        ignoreCase: true)
    static let reArticle = PyPattern(#"^(a|an|the|my|some|this|that|new)\b"#, ignoreCase: true)
    static let reOpenName = PyPattern(#"^[\w .'&+~/-]+$"#)
    static let rePolite = PyPattern(
        #"^(?:please\s+|hey\s+starling[,\s]+|starling[,\s]+|can you\s+|could you\s+)+"#, ignoreCase: true)
    // For trailing words (also app, folder and key below), match only the last separator and strip the rest. On a
    // miss, \s+ retries at every space in a run.
    static let rePleaseSuffix = PyPattern(#"\splease[.!]*$"#, ignoreCase: true)
    static let reScroll = PyPattern(
        #"^scroll\s+(up|down)(?:\s+(?:by\s+)?(\d{1,3})(?:\s+(?:times|notches|steps|lines))?"#
            + #"|\s+(a\s+(?:little\s+)?bit|a\s+little|a\s+lot|more))?$"#,
        ignoreCase: true)
    static let NUM: [String: Int] = ["a": 1, "one": 1, "1": 1, "two": 2, "three": 3, "four": 4, "five": 5]
    static let rePageScroll = PyPattern(
        #"^(?:scroll|go|move)\s+(up|down)\s+(?:by\s+)?"#
            + #"(?:(half)\s+(?:a\s+|of\s+a\s+)?|(a|one|two|three|four|five|\d{1,2})\s+(?:full\s+|whole\s+|entire\s+)?)"#
            + #"(?:page|screen)s?$"#,
        ignoreCase: true)
    static let rePageKey = PyPattern(#"^page\s+(up|down)$"#, ignoreCase: true)
    static let reAnotherPage = PyPattern(
        #"^(?:another|one\s+more|next)\s+(?:full\s+)?(?:page|screen)$|^another(?:\s+one)?$"#, ignoreCase: true)
    static let reTab = PyPattern(#"^(?:(?:go|switch)\s+to\s+)?(?:the\s+)?(next|previous|prev)\s+tab$"#, ignoreCase: true)
    static let reZoom = PyPattern(#"^zoom\s+(in|out)$"#, ignoreCase: true)
    static let reClick = PyPattern(#"^(?:(double|right)[\s-]+)?click(?:\s+(?:here|there|it|that))?$"#, ignoreCase: true)
    /// Common app shortcuts, English and Spanish, by exact phrasing only: anything longer ("find Jev on this page",
    /// "go back to the inbox") goes to the model. Each is one key chord, so nothing is typed and no text field is
    /// involved.
    public static let SHORTCUT_PHRASES: [(String, String)] = [
        ("find",
         #"find|find\s+(?:on|in)\s+(?:this\s+|the\s+)?page|(?:open|show)\s+(?:the\s+)?find(?:\s+bar)?"#
             + #"|search\s+(?:on\s+)?(?:this|the)\s+page"#
             + #"|abr[ea]\s+(?:la\s+)?barra\s+de\s+b[uú]squeda|buscar\s+en\s+(?:la|esta)\s+p[aá]gina"#),
        ("back", #"(?:go\s+)?back|go\s+back\s+a\s+page|(?:ir\s+)?atr[aá]s|vuelve\s+atr[aá]s|volver(?:\s+atr[aá]s)?|regresar"#),
        ("forward", #"go\s+forward|(?:ir\s+)?adelante|avanzar"#),  // a bare "forward" could mean an email
        ("reload",
         #"(?:reload|refresh)(?:\s+(?:the|this)\s+page)?"#
             + #"|(?:recarga|recargar|actualiza|actualizar)(?:\s+(?:la|esta)\s+p[aá]gina)?"#),
        ("new_tab", #"(?:open\s+)?(?:a\s+)?new\s+tab|(?:abr[ea]\s+)?(?:una\s+)?nueva\s+pesta[nñ]a"#),
        ("undo", #"undo(?:\s+(?:that|it|this))?|deshac(?:er|e)(?:\s+eso)?"#),
    ]
    /// `_SHORTCUT`'s alternatives one by one: `^(?:<phrase>)$`.
    static let reShortcuts: [(String, PyPattern)] = SHORTCUT_PHRASES.map { ($0.0, PyPattern("^(?:" + $0.1 + ")$", ignoreCase: true)) }
    /// These keys mean something else outside a browser: cmd+r is Run in Xcode and Reply in Mail, cmd+[ outdents in
    /// code editors, cmd+t opens the Fonts panel in Mail, cmd+f finds in the source, not on a page. They run locally
    /// only when the app input goes to is a known browser; anywhere else (or when the brain does not know the app) the
    /// phrase goes to the model. Undo is global.
    public static let BROWSER_ONLY: Set<String> = ["find", "back", "forward", "reload", "new_tab"]
    /// Browser app names as the clients report them (macOS localizedName, the Windows and Linux target's name),
    /// lowercased, without ".exe".
    public static let BROWSER_NAMES: Set<String> = [
        "chrome", "msedge", "edge", "arc", "orion", "zen", "zen browser", "duckduckgo", "librewolf", "waterfox",
        "floorp", "vivaldi", "sigmaos", "dia", "comet", "thorium", "yandex", "whale", "naver whale", "epiphany",
        "gnome web", "konqueror",
    ]
    /// Families with channels and editions: "Google Chrome Canary", "Firefox Developer Edition", "Safari Technology
    /// Preview", "Microsoft Edge Beta".
    static let reBrowserFamily = PyPattern(
        #"^(?:google\s+chrome|chromium|microsoft\s+edge|mozilla\s+firefox|firefox|safari|brave(?:\s+browser)?|opera)"#
            + #"(?:\s.*)?$"#)
    static let reExe = PyPattern(#"\.exe$"#)
    static let reRepeat = PyPattern(
        #"^(?:(again|once\s+more|one\s+more\s+time|keep\s+going|keep\s+scrolling|scroll\s+more|more)"#
            + #"|((?:a\s+)?(?:little|tiny|bit|wee)(?:\s+bit)?\s+more))$"#,
        ignoreCase: true)
    static let reOpenRequest = PyPattern(#"open\s+(.+)"#, ignoreCase: true)
    static let reTheMy = PyPattern(#"^(the|my)\s+"#, ignoreCase: true)
    static let reAppSuffix = PyPattern(#"\s(app|application)$"#, ignoreCase: true)
    static let reFolderSuffix = PyPattern(#"\sfolder$"#, ignoreCase: true)
    static let reThePrefix = PyPattern(#"^(the\s+)"#, ignoreCase: true)
    static let reKeySuffix = PyPattern(#"\s(key|keys)$"#, ignoreCase: true)

    /// True when `app` (a reported or target app name) is a known web browser.
    public static func isBrowser(_ app: String?) -> Bool {
        guard let app else { return false }
        let name = STPy.strip(reExe.re.sub(STPy.lower(STPy.strip(app))) { _ in "" })
        return BROWSER_NAMES.contains(name) || reBrowserFamily.match(name) != nil
    }

    static func shortcutKeys(_ name: String, _ platform: String?) throws -> [String] {
        let mac = try STPlatforms.resolvePlatform(platform) == "macos"
        if name == "back" { return mac ? ["cmd", "["] : ["alt", "left"] }
        if name == "forward" { return mac ? ["cmd", "]"] : ["alt", "right"] }
        let key = ["find": "f", "reload": "r", "new_tab": "t", "undo": "z"][name]!
        return [mac ? "cmd" : "control", key]
    }

    /// `_quoted`: the text between matching quotes (straight, or curly “...” / “...“), else nil.
    static func quoted(_ text: String) -> String? {
        let s = Array(STPy.strip(text).unicodeScalars)
        if s.count >= 2, s[0] == s[s.count - 1], s[0] == "\"" || s[0] == "'" || s[0] == "“" {
            return STPy.string(s[1..<(s.count - 1)])
        }
        if s.count >= 2, s[0] == "“", s[s.count - 1] == "”" { return STPy.string(s[1..<(s.count - 1)]) }
        return nil
    }

    /// The instant command `text` asks for, or nil (send it to the model).
    ///
    /// `lastScroll` is (time, dx, dy) of the last scroll that ran in this session; "again" and "a little more" match
    /// only within 15 s of it. `platform` (session.create; nil: the brain's own OS): zoom uses ctrl off macOS. `app` is
    /// the app input goes to (the target app, else the frontmost app the client reports; nil: unknown). Find, back,
    /// forward, reload and new tab match only when it is a known browser (BROWSER_ONLY). Throws ValueError for an
    /// unknown platform when a rule needs it, or for a page count `int()` cannot read ("fıve" matches "five" under
    /// IGNORECASE, as in the Python).
    public static func match(_ text: String, lastScroll: (Double, Int, Int)? = nil, now: Double? = nil,
                             platform: String? = nil, app: String? = nil) throws -> Intent?
    {
        if STPy.contains(STPy.strip(text), "\n") || STPy.len(text) > STCommands.MAX_TYPE_CHARS + 16 { return nil }
        // Do this before stripping sentence punctuation: a final dot or ! may belong to the address. Keep multi-part
        // requests on the planner path.
        var request = rePolite.re.sub(STPy.strip(text)) { _ in "" }
        if let please = rePleaseSuffix.search(request) {
            request = STPy.removeSuffix(STPy.rstrip(STPy.slice(request, 0, please.start)), ",")
        }
        if let m = reOpenRequest.fullmatch(request) {
            let rest = m.group(1) ?? ""
            let q = quoted(rest)
            if q != nil || !rest.unicodeScalars.contains(where: STPy.isSpace) {
                if let link = STOpenLinks.instantLink((q?.isEmpty ?? true) ? rest : q!) {
                    return Intent("open", text: link)
                }
            }
        }
        let s = STPy.strip(STPy.rstrip(STPy.replace(request, "’", "'"), " .!"))
        if s.isEmpty { return nil }
        let low = STPy.lower(s)
        // Split the verb on any whitespace run, not just a literal space: pasted or dictated text may carry a tab or
        // nonbreaking space after the verb ("press\tcmd+t"), which must not send the command to the model (#422).
        // (`^(\S+)(?:\s+(.*))?$` with re.S on a stripped, non-empty string.)
        let u = Array(s.unicodeScalars)
        let cut = u.firstIndex(where: STPy.isSpace) ?? u.count
        let verb = STPy.lower(STPy.string(u[0..<cut]))
        let rest = STPy.strip(STPy.string(u[cut...]))

        // Quoted words are text to act on, never a shortcut ("search 'undo'").
        if !s.unicodeScalars.contains(where: { "\"'“”‘«»".unicodeScalars.contains($0) }) {
            let phrase = STPy.strip(STPy.lstrip(low, "¡¿"))
            if let hit = reShortcuts.first(where: { $0.1.match(phrase) != nil }) {
                let name = hit.0
                if BROWSER_ONLY.contains(name), !isBrowser(app) {
                    // Not here, and not as anything else either: "open the find bar" must not become `open "find bar"`.
                    return nil
                }
                return Intent("press", keys: try shortcutKeys(name, platform))
            }
        }

        if verb == "type", !rest.isEmpty {
            let body: String
            if let q = quoted(rest) {
                body = q
            } else {
                // Unquoted: literal text only when it does not read like a task ("type a reply to Anna" goes to the
                // model; quote it to type it).
                body = rest
                if reArticle.match(body) != nil || reTasky.search(body) != nil { return nil }
            }
            if body.isEmpty || STPy.len(body) > STCommands.MAX_TYPE_CHARS || STPy.contains(body, "\n")
                || !STPy.isPrintable(body)
            {
                return nil
            }
            return Intent("type", text: body)
        }

        if verb == "open", !rest.isEmpty {
            var name = STPy.strip(reTheMy.re.sub(rest) { _ in "" })
            name = STPy.strip(reAppSuffix.re.sub(name) { _ in "" })
            name = STPy.strip(reFolderSuffix.re.sub(name) { _ in "" })
            if name.isEmpty || STPy.len(name) > MAX_OPEN_CHARS || STPy.split(name).count > 4
                || reOpenName.match(name) == nil || reArticle.match(name) != nil || reTasky.search(name) != nil
                || ["tab", "window", "it", "this", "that", "up", "a new tab", "new tab"].contains(STPy.lower(name))
            {
                return nil
            }
            // Murmur: "open 4 new chrome windows" is windows to make, not an app called that (17 Dec: it stopped with
            // "no app or folder by that name" instead of going to the model).
            if STPy.lower(name).range(of: #"^(?:\d+|two|three|four|five|six|seven|eight|nine)\s+(?:new\s+)?\S+(?:\s+\S+)?\s+(?:windows|tabs)$"#,
                                      options: .regularExpression) != nil
            {
                return nil
            }
            return Intent("open", text: name)
        }

        if let m = reScroll.match(low) {
            let sign = m.group(1) == "down" ? 1 : -1
            var notches = DEFAULT_NOTCHES
            if let n = m.group(2), !n.isEmpty {
                notches = STPy.int(n) ?? 0
                if !(1...MAX_NOTCHES).contains(notches) { return nil }
            } else if let word = m.group(3), !word.isEmpty {
                notches = STPy.contains(word, "lot") ? 8 : word == "more" ? DEFAULT_NOTCHES : 1
            }
            return Intent("scroll", dy: sign * notches * NOTCH_PX)
        }

        if let m = rePageScroll.match(low) {
            let sign = m.group(1) == "down" ? 1.0 : -1.0
            if let half = m.group(2), !half.isEmpty { return Intent("scroll", pages: sign * 0.5) }
            let word = m.group(3) ?? ""
            guard let n = NUM[word] ?? STPy.int(word) else {
                throw STPyValueError("invalid literal for int() with base 10: \(STPy.repr(word))")
            }
            if !(1...MAX_PAGES).contains(n) { return nil }
            return Intent("scroll", pages: sign * Double(n))
        }

        if let m = rePageKey.match(low) {
            return Intent("scroll", pages: m.group(1) == "down" ? 1.0 : -1.0)
        }

        if reAnotherPage.match(low) != nil {
            if case let (t, dx, dy)? = lastScroll, let now, 0 <= now - t, now - t <= REPEAT_WINDOW_S, dx != 0 || dy != 0 {
                return Intent("repeat", dx: dx, dy: dy)
            }
            if STPy.startsWith(low, "another"), !STPy.contains(low, "page"), !STPy.contains(low, "screen") {
                return nil  // a bare "another" means nothing without a scroll just before
            }
            return Intent("scroll", pages: 1.0)
        }

        if let m = reTab.match(low) {
            return Intent("press", keys: m.group(1) == "next" ? ["control", "tab"] : ["control", "shift", "tab"])
        }

        if let m = reZoom.match(low) {
            // ctrl on Windows and Linux
            let shortcut = try STPlatforms.resolvePlatform(platform) == "macos" ? "cmd" : "control"
            return Intent("press", keys: m.group(1) == "in" ? [shortcut, "="] : [shortcut, "-"])
        }

        if verb == "press", !rest.isEmpty {
            var chord = reThePrefix.re.sub(rest) { _ in "" }
            chord = STPy.strip(reKeySuffix.re.sub(chord) { _ in "" })
            let words = STPy.split(STPy.replace(chord, "+", " "))
            if words.isEmpty || words.count > 5 { return nil }
            guard let keys = STActKeys.parseCombo(words.joined(separator: "+")) else { return nil }
            return Intent("press", keys: keys)
        }

        if let m = reClick.match(low) {
            switch m.group(1) {
            case "double"?: return Intent("click", count: 2)
            case "right"?: return Intent("click", button: "right")
            default: return Intent("click")
            }
        }

        if let m = reRepeat.match(low), case let (t, dx, dy)? = lastScroll, let now {
            if 0 <= now - t, now - t <= REPEAT_WINDOW_S, dx != 0 || dy != 0 {
                return Intent("repeat", dx: dx, dy: dy, scale: m.group(2) != nil ? 0.5 : 1.0)
            }
        }
        return nil
    }

    /// `math.copysign(m, s)` as an int, `m` >= 0.
    static func copysign(_ m: Int, _ s: Double) -> Int { s.sign == .minus ? -m : m }

    /// `_scaled`: `v` times `k`, at least one 40 px line, same direction.
    public static func scaled(_ v: Int, _ k: Double) -> Int {
        if v == 0 { return 0 }
        return copysign(max(40, Int(STPy.round(Double(v.magnitude) * k))), Double(v))
    }

    /// Command lines for `intent` on a frame of `width` x `height` pixels.
    ///
    /// `pointer` is the user's pointer in that frame's pixels, or nil when it is unknown or outside the frame. Scrolls
    /// land at the pointer when known (the pointer then does not jump), else at the frame centre. A click needs the
    /// pointer.
    public static func plan(_ intent: Intent, _ width: Int, _ height: Int, _ pointer: (Int, Int)? = nil) throws -> [String] {
        if width <= 0 || height <= 0 { throw InstantError("no screen frame yet") }
        var pointer = pointer
        if let p = pointer, !(0 <= p.0 && p.0 < width && 0 <= p.1 && p.1 < height) { pointer = nil }
        let (x, y) = pointer ?? (width / 2, height / 2)
        switch intent.kind {
        case "scroll":
            var dy = intent.dy
            if intent.pages != 0 {
                dy = copysign(max(NOTCH_PX, Int(STPy.round(abs(intent.pages) * Double(height) * PAGE_FRACTION))),
                              intent.pages)
            }
            return ["scroll \(x) \(y) \(intent.dx) \(dy)"]
        case "repeat":
            return ["scroll \(x) \(y) \(scaled(intent.dx, intent.scale)) \(scaled(intent.dy, intent.scale))"]
        case "press":
            return ["press " + intent.keys.joined(separator: "+")]
        case "type":
            return ["type " + STCommands.quote(intent.text)]
        case "open":
            if let error = STOpenLinks.linkError(intent.text) { throw InstantError(error) }
            if STPy.len(intent.text) > MAX_LINK_CHARS {
                throw InstantError("open address exceeds \(MAX_LINK_CHARS) characters")
            }
            return ["open " + STCommands.quote(intent.text)]
        case "click":
            if pointer == nil {
                throw InstantError(STBrand.named(
                    "Point at what to click, then hold the talk keys and say “click”: "
                        + "the pointer is not over the screen Starling sees."))
            }
            if intent.count == 2 { return ["double \(x) \(y)"] }
            return ["click \(x) \(y)" + (intent.button == "right" ? " right" : "")]
        default:
            throw InstantError("unknown instant command \(STPy.repr(intent.kind))")
        }
    }

    /// `float(x)` of a JSON value; nil where Python raises.
    static func pyFloat(_ v: STPyJSON?) -> Double? {
        switch v {
        case .int(let i)?: return Double(i)
        case .float(let f)?: return f
        case .bool(let b)?: return b ? 1 : 0
        case .string(let s)?: return STPy.float(s)
        default: return nil
        }
    }

    /// `d["origin"][i]`: a list's item, or a str's character.
    static func index(_ v: STPyJSON?, _ i: Int) -> STPyJSON? {
        switch v {
        case .array(let a)?: return i < a.count ? a[i] : nil
        case .string(let s)?: return i < STPy.len(s) ? .string(STPy.slice(s, i, i + 1)) : nil
        default: return nil
        }
    }

    /// `displays.get(key)` with Python's dict lookup: an int, a bool (True is 1) or a float equal to an int finds it.
    static func display(_ displays: [Int: STPyJSON], _ key: STPyJSON?) -> STPyJSON? {
        switch key {
        case .int(let i)?: return displays[i]
        case .bool(let b)?: return displays[b ? 1 : 0]
        case .float(let f)?: return f.isFinite && f.rounded() == f && abs(f) < 9.2e18 ? displays[Int(f)] : nil
        default: return nil
        }
    }

    /// Global Quartz point -> pixels of `frame`, or nil when outside it.
    ///
    /// A cropped frame (target-app capture) carries `region` [x, y, w, h] in global points; a whole-display frame maps
    /// through its display's origin and size from `session.create` (`displays`: display id -> its entry).
    public static func pointerInFrame(_ gx: Double, _ gy: Double, _ frame: Frame, _ displays: [Int: STPyJSON]) -> (Int, Int)? {
        guard gx.isFinite, gy.isFinite else { return nil }
        func number(_ v: STPyJSON) -> Double? {
            switch v {
            case .int(let i): return Double(i)
            case .float(let f): return f
            case .bool(let b): return b ? 1 : 0
            default: return nil
            }
        }
        let ox, oy, wPt, hPt: Double
        if let region = frame.meta["region"]?.array, region.count == 4, region.allSatisfy({ number($0) != nil }) {
            (ox, oy, wPt, hPt) = (number(region[0])!, number(region[1])!, number(region[2])!, number(region[3])!)
        } else {
            guard let d = display(displays, frame.meta["display"]), d.truthy else { return nil }
            let origin = d["origin"]
            guard let x = pyFloat(index(origin, 0)), let y = pyFloat(index(origin, 1)), let w = pyFloat(d["width_pt"]),
                  let h = pyFloat(d["height_pt"])
            else {
                return nil
            }
            (ox, oy, wPt, hPt) = (x, y, w, h)
        }
        guard wPt > 0, hPt > 0 else { return nil }
        let (lx, ly) = (gx - ox, gy - oy)
        guard 0 <= lx, lx < wPt, 0 <= ly, ly < hPt else { return nil }
        return (Int(lx * Double(frame.width) / wPt), Int(ly * Double(frame.height) / hPt))
    }
}
