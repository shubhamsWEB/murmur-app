// Port of src/starling/safety/gate.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Safety gate: allow / confirm / deny every command before it runs.
//
// Order of checks:
// 1. Hard deny rules (dangerous shell text, typing into a terminal like `sudo`, a typed Starling agent with its checks
//    off). Typing a Starling command that starts an agent asks.
// 2. Always-confirm rules (key combos that delete files, quit an app or close a window or tab, send shortcuts, typed
//    text with a line break: it presses Return mid-text, which can send a message).
// 3. Decider `risk` score for mutating commands, with a timeout; the offline heuristic answers if the decider is slow
//    or fails. The question asks only about irreversible, high-risk actions: sending a message or email, deleting,
//    purchases and payments, entering credentials. Everything else (holds, drags, pastes, ordinary clicks and typing)
//    runs without a prompt.
// 4. Floor: a target element whose own name is a risky word (button "Delete selected", "Send", "Submit", "Pay") asks
//    even on a low score, since the decider's score for the same press varies from call to call. The brain passes
//    what the action lands on (`targets`): the table element under a pixel click, a drop or the pointer for
//    hold/release mouse, and the focused element for Space and Return. A button in a dialog whose text is risky asks
//    too, unless it backs out (Cancel). Without a table only the score and the client-reported focus apply.
// A low risk score never overrides rules 1-2 or the floor.
//
// Fast path (`fastPath`, on by default): a first tier that answers in only for what cannot send, delete, pay or sign
// in: `press #N` on, and `type #N "..."` of one plain line into, an ordinary named text field (text field or search
// field) of the accessibility table. Pixel clicks and pixel typing never take it, nor anything with a key or mouse
// button held, text with a line break, control or format character, text areas, combo boxes, password fields,
// unnamed elements, elements in a dialog, or a name `fastNameOk` does not clear. The name floor must be empty too.
//
// `confirmations: false` turns every `confirm` into `allow`, except quit and close shortcuts, which still ask; deny
// rules still apply. `platform` is the client's OS (session.create; nil: the brain's own OS). On Windows and Linux,
// Shift+Delete confirms and ctrl navigation combos skip the risk check; the Windows shell deny rules apply to a Windows
// client. In dry-run `confirm` verdicts are reported as "would ask"; live, the user is asked and no answer is "no".
//
// The patterns are Python's own text, matched by STSafety.PyRe (Safety/Safety.swift), which reads them as Python's
// `re` does; character classes and letters are Python's tables. The parity fixtures (Tests/StarlingBrainTests/
// SafetyGate*Tests.swift) hold every verdict and reason to the Python's.
//
// Differences from the Python, each forced by Swift:
// - A decider's score is a `Double` (`Answer.score`), so a score Python would hold as an `int`, `str`, `bool` or
//   `bytes` cannot reach the gate: an unusable one prints as Python prints a float (`5.0` where the Python, given the
//   int 5, prints `5`).
// - Python's `re` has no step limit; PyRe has one (50 million steps, starling_gate's). A deny pattern that runs out
//   denies, a typed Starling command whose pattern runs out is refused (fails closed). No input in the fixtures comes
//   near it.
// - An offline check (`fallback`) that throws counts as no usable score (the gate asks) where the Python raises.

import Foundation

/// `starling.safety.gate`'s module-level names.
public enum STSafetyGate {
    // MARK: - deny patterns (Python's text, piece by piece as gate.py builds it)

    static let SHELL = #"(?:(?:ba|z|da|k|a|c|tc|mk|ya)?sh|fish)\b"#
    static let FETCH = #"\b(?:curl|wget)\b"#
    /// Programs that run the command after them: `| env -i sh`, `| xargs -0 sh -c`.
    static let WRAP =
        #"(?:env|command|exec|nohup|xargs|busybox|nice|setsid|time|stdbuf|timeout|sudo|doas|caffeinate|unbuffer)"#
    static let PIPE = #"(?<!\|)(?<!\|\s)\|(?!\|)&?"#
    /// The path before a wrapper or shell: anything up to its last /, except whitespace and shell operators.
    static let PATH = #"[^\s|;&()<>`]*/"#
    static let TARGET =
        #"[({]?\s*(?:(?:"# + PATH + ")?" + WRAP + #"\b[^|;&()\r\n]*?\s)?(?:(?:"# + PATH + ")?" + SHELL
        + #"|\$\{?SHELL\b)"#
    static let OPEN = #"(?:\$\(|<\(|(?<![\w\]])=\(|`)"#
    static let STARTER = #"(?:\b"# + SHELL + #"|\beval\b|\bsource\b|(?:^|(?<=[\s;&|(]))\.(?=\s))"#
    /// Between the shell word and the substitution: no ; & | or line break outside a $(...) group, and no second shell
    /// word (its own match starts there).
    static let BETWEEN =
        "(?:(?!" + OPEN + "|" + STARTER + #")[^;&|\r\n]"# + #"|(?:\$\(|<\(|(?<![\w\]])=\()[^)]*+\)|`[^`]*+`)*?"#
    static let REMOTE_SCRIPT =
        FETCH + "(?:(?!" + FETCH + #")[^\r\n])*?(?:"# + PIPE + #"|>\()\s*+"# + TARGET + "|" + STARTER + BETWEEN + OPEN
        + "[^)`]*?" + FETCH

    /// `DENY_TEXT.pattern` (re.I | re.M): running a script straight from the network, however it is spelled, and the
    /// other dangerous shell text.
    public static let DENY_TEXT_PATTERN =
        #"(rm\s+-[a-z]*r[a-z]*f|rm\s+-[a-z]*f[a-z]*r|\bsudo\b|\bmkfs\b|\bdd\s+if=|:\(\)\s*\{|"# + REMOTE_SCRIPT
        + #"|\bdiskutil\s+erase|csrutil\s+disable)"#
    public static let DENY_TEXT = STSafety.PyRe(DENY_TEXT_PATTERN, [.ignoreCase, .multiline])

    /// `WINDOWS_DENY_TEXT.pattern` (re.I | re.X): Windows shell commands at a command position.
    public static let WINDOWS_DENY_TEXT_PATTERN = [
        #"(?:^|[;&|({'\r\n"]|\b(?:cmd|powershell|pwsh)(?:\.exe)?\s++(?:[/-]\w+\s++)*)\s*+"#,
        #"        @?(?:(?:[a-z]:)?[^\s;&|(){}<>'":]*[\\/])?"#,
        #"        (?:"#,
        #"            (?:del|erase|rd|rmdir|deltree|diskpart|shutdown|taskkill|bcdedit|cipher\s+/w|"#,
        #"               remove-item|ri|rm|clear-disk|initialize-disk|format-volume|remove-partition|"#,
        #"               remove-volume|stop-computer|restart-computer|stop-process|invoke-expression|iex)"#,
        #"               (?:\.exe)?(?=[\s/;"']|$)"#,
        #"          | format(?:\.com|\.exe)?\s+(?:[a-z]:|/)"#,
        #"          | sc(?:\.exe)?\s+delete\b"#,
        #"          | reg(?:\.exe)?\s+(?:delete|import|restore)\b"#,
        #"          | vssadmin(?:\.exe)?\s+delete\b"#,
        #"          | (?:powershell|pwsh)(?:\.exe)?\s+(?:-\w+\s+)*-e(?:nc(?:odedcommand)?)?\s"#,
        #"        )"#,
    ].joined(separator: "\n")
    public static let WINDOWS_DENY_TEXT = STSafety.PyRe(WINDOWS_DENY_TEXT_PATTERN, [.ignoreCase, .verbose])

    /// Characters that type as Return: line feed and carriage return, Enter (U+0003), the other line breaks Python
    /// splits lines on (vertical tab, form feed, file/group/record separators, next line) and the Unicode line and
    /// paragraph separators.
    public static let LINE_BREAKS: Set<UInt32> = [0x0A, 0x0D, 0x03, 0x0B, 0x0C, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029]
    /// `_BREAKS`: the same set inside a regex character class, as `re.escape` writes each one.
    static let BREAKS: String = LINE_BREAKS.sorted().map { c -> String in
        let ch = String(Unicode.Scalar(c)!)
        return [0x0A, 0x0D, 0x0B, 0x0C].contains(c) ? "\\" + ch : ch
    }.joined()

    // MARK: - typed Starling agents

    /// `_STARLING_AGENT.pattern` (re.I | re.X): a command that starts another Starling agent (public #63: under --live
    /// the model retyped a `starling run --live --yes-live ...` it saw on screen into a terminal and pressed Return,
    /// at risk 0). Such a command asks; one that also turns the new agent's checks off is refused. The CLI accepts
    /// flag prefixes, so `--yes` is --yes-live and `--no-c` is --no-confirm. This sees a command typed in one go only.
    public static let STARLING_AGENT_PATTERN = [
        #"(?:\A|(?<=[\s;&|(`'""# + BREAKS + "]))",
        #"        (?:"#,
        #"            (?:[\w.~:%$-]*[\\/])*(?:python[\d.]*|py)(?:\.exe)?['"]?(?:\s+-[\w.]+)*"#,
        #"            \s+-m\s+(?:starling|starling)(?:\.cli)?"#,
        #"          | (?:(?:uvx|pipx\s+run|uv\s+(?:tool\s+)?run)\s+)?"#,
        #"            (?:['"][^'""# + BREAKS + #"]*[\\/]|(?:[\w.~:%$-]*[\\/])*)(?:starling|starling)(?:-client)?(?:\.exe)?['"]?"#,
        #"        )"#,
        #"        \s+(?:run|serve|connect|mcp)\b"#,
    ].joined(separator: "\n")
    static let STARLING_AGENT = STSafety.PyRe(STARLING_AGENT_PATTERN, [.ignoreCase, .verbose])
    /// Skipped back over before a command start (with any whitespace).
    static let COMMAND_LEAD: Set<UInt32> = [0x20, 0x09, 0x27, 0x22, 0x28, 0x60]  // space tab ' " ( `
    /// `_CHECKS_OFF.pattern` (re.I): --yes-live, --no-confirm and their prefixes; connect's --confirmations off and
    /// --confirm yes (a headless client then says yes to every confirmation).
    public static let CHECKS_OFF_PATTERN =
        #"(?<!\S)(?:--y[\w-]*|--no-c[\w-]*|--confirmations(?:\s+|=)['"]?off\b|--confirm(?:\s+|=)['"]?yes\b)"#
    static let CHECKS_OFF = STSafety.PyRe(CHECKS_OFF_PATTERN, [.ignoreCase])

    static func isBreak(_ c: UInt32) -> Bool { LINE_BREAKS.contains(c) }

    /// `_COMMAND_END`: `[;&|`)` and the line breaks.
    static func commandEnd(_ c: UInt32) -> Bool {
        [0x3B, 0x26, 0x7C, 0x60, 0x29].contains(c) || isBreak(c)
    }

    /// Whether a shell starts a new command at text[start] (code points): the start of the text or of a line (any of
    /// LINE_BREAKS: each types as Return), or after ; & | $(, also opening a subshell or backtick substitution there.
    /// Mid-sentence Markdown code and prose are not.
    public static func atCommandPosition(_ text: String, _ start: Int) -> Bool {
        atCommandPosition(STSafety.PyStr.scalars(text), start)
    }

    static func atCommandPosition(_ text: [UInt32], _ start: Int) -> Bool {
        let start = min(max(start, 0), text.count)
        var j = start
        while j > 0 && (COMMAND_LEAD.contains(text[j - 1]) || STSafety.PyStr.space.contains(text[j - 1])) { j -= 1 }
        if j == 0 || [0x3B, 0x26, 0x7C].contains(text[j - 1]) || isBreak(text[j - 1]) { return true }
        if text[j - 1] == 0x24 && j < text.count && text[j] == 0x28 { return true }
        return text[j..<start].contains(where: isBreak)
    }

    /// `_CONTINUATION.sub("", text)`: a backslash before any character that types as Return continues the command on
    /// the next line, so the command is read as one line.
    static func joinContinuations(_ text: [UInt32]) -> [UInt32] {
        var out: [UInt32] = []
        var i = 0
        while i < text.count {
            if text[i] == 0x5C && i + 1 < text.count && isBreak(text[i + 1]) {
                i += 2
                continue
            }
            out.append(text[i])
            i += 1
        }
        return out
    }

    /// `_QUOTED.sub(lambda q: re.sub(r"[;&|`)]", " ", q.group()), text)`: separators inside quotes do not end the
    /// command; a line break does. Same length as `text`.
    static func maskQuoted(_ text: [UInt32]) -> [UInt32] {
        var out = text
        var i = 0
        while i < text.count {
            let q = text[i]
            if q == 0x27 || q == 0x22, let k = text[(i + 1)...].firstIndex(where: { $0 == q || isBreak($0) }),
                text[k] == q
            {
                for j in i...k where [0x3B, 0x26, 0x7C, 0x60, 0x29].contains(out[j]) { out[j] = 0x20 }
                i = k + 1
                continue
            }
            i += 1
        }
        return out
    }

    /// "deny" when the text runs a Starling agent with its checks off, "confirm" when it runs one at all, else nil.
    public static func startsStarlingAgent(_ text: String) -> String? {
        var found: String?
        var seen: [[UInt32]] = []
        for v in [STSafety.PyStr.scalars(text), STSafety.PyStr.scalars(normalizeForDeny(text))] {
            let t = joinContinuations(v)
            if seen.contains(t) { continue }
            seen.append(t)
            let masked = maskQuoted(t)
            for m in STARLING_AGENT.finditer(t) {
                guard case .match(let s, let e) = m else { return "deny" }  // gave up: fail closed
                let end = masked[e...].firstIndex(where: commandEnd) ?? t.count
                let args = STSafety.PyStr.string(t[e..<end])
                if atCommandPosition(t, s) && CHECKS_OFF.search(args) != .none { return "deny" }
                found = "confirm"
            }
        }
        return found
    }

    // MARK: - normalize_for_deny

    static let IFS = STSafety.PyRe(#"\$\{IFS\}|\$IFS"#)
    static let LINE_CONTINUATION = STSafety.PyRe(#"\\\r?\n"#)
    static let ANSI_C = STSafety.PyRe(#"\$'[\w./-]*'"#)
    /// Python: (['"])([\w./-]*)\1. The class has no quote, so the backreference is the same as one alternative per
    /// quote.
    static let QUOTED_WORD = STSafety.PyRe(#"'[\w./-]*'|"[\w./-]*""#)
    static let ESCAPED = STSafety.PyRe(#"\\(?=[A-Za-z0-9])"#)

    /// Undo shell obfuscation for the deny check only; the typed text is unchanged.
    public static func normalizeForDeny(_ text: String) -> String {
        let space: [UInt32] = [0x20]
        var out = IFS.sub(STSafety.PyStr.scalars(text)) { _, _, _ in space }.text
        // A backslash before a line break continues the command on the next line.
        out = LINE_CONTINUATION.sub(out) { _, _, _ in space }.text
        // Quotes inside or around a bare word vanish in the shell: ba''sh, b"a"sh, 'sh' and $'curl' run bash, sh and
        // curl.
        out = ANSI_C.sub(out) { t, s, e in Array(t[(s + 2)..<(e - 1)]) }.text
        out = QUOTED_WORD.sub(out) { t, s, e in Array(t[(s + 1)..<(e - 1)]) }.text
        // The shell drops a backslash before a letter or digit: s\udo runs sudo.
        out = ESCAPED.sub(out) { _, _, _ in [] }.text
        return STSafety.PyStr.string(out)
    }

    /// `DENY_TEXT.search(normalize_for_deny(text))`, or the Windows rule on the raw text for a Windows client.
    /// Searches that give up deny.
    public static func deniedText(_ text: String, windows: Bool) -> Bool {
        DENY_TEXT.found(normalizeForDeny(text)) || (windows && WINDOWS_DENY_TEXT.found(text))
    }

    // MARK: - key combinations

    /// Windows: Shift+Delete deletes files without the Recycle Bin. Locking and Run do not ask; closing does.
    public static let WINDOWS_CONFIRM_COMBOS: [Set<String>] = [["shift", "forwarddelete"]]
    /// Quitting an app and closing a window or tab can lose unsaved work and whatever the window held, and the model
    /// cannot see what that is: these ask at any risk score, like deleting, and also with confirmations off. A chord
    /// that contains one asks too (cmd+shift+q logs out, cmd+option+w closes every window).
    public static let CLOSE_COMBOS: [Set<String>] = [["cmd", "q"], ["cmd", "w"]]
    /// Windows and Linux: Alt+F4 closes the window or app, Ctrl+F4 and Ctrl+W close a tab or document, Ctrl+Q quits.
    public static let WINDOWS_CLOSE_COMBOS: [Set<String>] = [["option", "f4"], ["control", "f4"], ["control", "w"],
                                                              ["control", "q"]]
    public static let CLOSE_REASON = "quits or closes"
    /// Move to Trash, Empty Trash, delete immediately: deleting files.
    public static let CONFIRM_COMBOS: [Set<String>] = [["cmd", "delete"], ["cmd", "shift", "delete"],
                                                        ["cmd", "option", "delete"]]
    /// Send shortcuts: Cmd+Return (Mail replies, Messages, Slack, Gmail, Outlook); Cmd+Shift+D is Mail's Send.
    public static let SEND_COMBOS: [Set<String>] = [["cmd", "return"], ["cmd", "shift", "d"]]
    /// Windows and Linux: Ctrl+Enter (Outlook, Gmail, Teams) and Alt+S (Outlook).
    public static let WINDOWS_SEND_COMBOS: [Set<String>] = [["control", "return"], ["option", "s"]]
    /// Keys that act on whatever has keyboard focus: Space and Return press a focused button.
    public static let FOCUS_KEYS: Set<String> = ["return", "space"]
    public static let SAFE_KEYS: Set<String> = ["up", "down", "left", "right", "tab", "escape", "pageup", "pagedown",
                                                "home", "end"]
    public static let MODIFIER_KEYS: Set<String> = ["cmd", "control", "option", "shift", "fn"]
    public static let CHORD_MODIFIERS: Set<String> = ["cmd", "control", "option"]
    /// Navigation / clipboard / view combos that cannot send, delete or buy anything.
    public static let SAFE_COMBOS: [Set<String>] = [
        ["cmd", "l"], ["cmd", "t"], ["cmd", "f"], ["cmd", "c"], ["cmd", "a"], ["cmd", "z"], ["cmd", "space"],
        ["cmd", "tab"], ["cmd", "shift", "t"], ["cmd", "r"], ["cmd", "["], ["cmd", "]"], ["cmd", "="], ["cmd", "+"],
        ["cmd", "-"], ["shift", "tab"], ["cmd", "shift", "tab"], ["control", "tab"], ["control", "shift", "tab"],
    ]
    /// Windows and Linux use these (ctrl is "control", alt "option", the Windows or Super key "cmd").
    public static let WINDOWS_SAFE_COMBOS: [Set<String>] =
        ["l", "t", "f", "c", "a", "z", "r", "tab", "=", "+", "-"].map { ["control", $0] }
        + [["shift", "tab"], ["option", "tab"], ["control", "shift", "tab"], ["control", "shift", "t"]]
    public static let CHECK_VERBS: Set<String> = ["click", "double", "drag", "type", "press", "el_press", "el_type",
                                                  "open"]
    /// Element commands are gated like the pixel commands they replace.
    public static let TEXT_VERBS: Set<String> = ["type", "el_type"]

    static func keys(_ cmd: Command) -> [String] {
        (cmd.args["keys"]?.array ?? []).compactMap(\.string)
    }

    static func key(_ cmd: Command) -> String? { cmd.args["key"]?.string }

    static func text(_ cmd: Command) -> String { cmd.args["text"]?.string ?? "" }

    static func modifier(_ cmd: Command) -> Bool { cmd.args["modifier"]?.truthy ?? false }

    /// `press` or `hold` of Space or Return: it presses whatever has focus.
    public static func isFocusKey(_ cmd: Command) -> Bool {
        if cmd.verb == "press" { return !FOCUS_KEYS.isDisjoint(with: keys(cmd)) }
        return cmd.verb == "hold" && key(cmd).map(FOCUS_KEYS.contains) == true
    }

    public static func hasLineBreak(_ text: String) -> Bool {
        text.unicodeScalars.contains { isBreak($0.value) }
    }

    /// Space or Return reaching whatever has focus: `press`/`hold` of the key, or typed text with a space or a line
    /// break in it.
    public static func pressesFocus(_ cmd: Command) -> Bool {
        if isFocusKey(cmd) { return true }
        let t = text(cmd)
        return TEXT_VERBS.contains(cmd.verb) && (t.unicodeScalars.contains(" ") || hasLineBreak(t))
    }

    /// Where typed text can first move focus out of the field (a code-point index), or -1: Tab, backtab (U+0019),
    /// Escape and every other control character but a line break (a line break presses the focused element; it is
    /// checked apart).
    public static func leavesFieldAt(_ text: String) -> Int {
        for (i, ch) in text.unicodeScalars.enumerated() where !isBreak(ch.value) && PyUnicode.category(ch) == "Cc" {
            return i
        }
        return -1
    }

    /// Python's `_tab_then_press`: Tab moves focus mid-text and a space or line break after it presses whatever took
    /// focus.
    public static func tabThenPress(_ text: String) -> Bool {
        let i = leavesFieldAt(text)
        guard i >= 0 else { return false }
        let rest = STPy.slice(text, i)
        return rest.unicodeScalars.contains(" ") || hasLineBreak(rest)
    }

    /// rightcmd -> cmd (a right-hand modifier counts as the modifier). Python's `_unside`.
    public static func unside(_ k: String) -> String {
        k.hasPrefix("right") && k != "right" ? String(k.dropFirst(5)) : k
    }

    /// The key a typed character goes down as, for chords under held keys.
    public static func typedKey(_ ch: Unicode.Scalar) -> String {
        if isBreak(ch.value) { return "return" }
        if ch == " " { return "space" }
        if ch == "\t" { return "tab" }
        return STPy.lower(String(ch))
    }

    // MARK: - fast path

    /// The roles of an ordinary text field. AXTextArea (documents, terminals, code editors) and AXComboBox (a
    /// select-style combo box picks an option, such as Delete, from one typed letter) are left out.
    public static let FAST_INPUT_ROLES: Set<String> = ["AXTextField", "AXSearchField"]
    public static let FAST_VERBS: Set<String> = ["el_press", "el_type"]
    /// A fast line goes to the client with `ax_only`: if the field refuses AX focus, the client refuses the line with
    /// this error instead of clicking or typing at the element's centre, and the brain checks it the normal way.
    public static let AX_FOCUS_FAILED = "ax_focus_failed"

    static let SENSITIVE_LATIN = [
        // password, user name, sign-in, email, account
        "pass|pwd|kennw|wachtw|hasł|hasl|contrase|senha|mot de passe|mdp|parola|",
        "user|benutzer|utilisateur|usuari|utilizador|utente|gebruiker|użytkown|uzytkown|nutzer|",
        "login|log in|logon|sign in|signin|anmeld|einlogg|identifiant|connexion|inloggen|accedi|",
        "mail|courriel|correo|account|konto|compte|cuenta|conta|conto|rekening|",
        // card, card security code, bank
        "card|karte|karten|carte|tarjeta|cartão|cartao|carta|kaart|karta|karty|",
        "cvv|cvc|csc|cvn|cid|cryptogramme|prüfziffer|pruefziffer|iban|swift|routing|sort code|bank|",
        // codes: OTP, verification, security
        "code|codice|código|codigo|kod|otp|one-time|one time|einmal|",
        "verif|bestätig|bestatig|vérif|weryfik|controll|",
        "secur|sécur|segur|sicher|sicur|beveilig|bezpiecz|",
        "token|secret|geheim|segredo|secreto|private|privat|privé|privad|",
        // crypto wallet recovery
        "seed|recover|recuper|récupér|wiederherst|herstel|odzysk|ripristin|phrase|mnemonic|wallet|",
        // card expiry and holder
        "expir|ablauf|gültig|gultig|verval|vencim|caducid|validade|scadenz|ważno|wazno|",
        "valid thru|valid until|mm/yy|mm / yy|mm/aa|mm/jj|",
        "holder|inhaber|titulaire|titular|titolare|kaarthouder|posiadacz|",
        // digit and OTP-style boxes
        "digit|ziffer|chiffre|dígito|digito|cifra|cijfer|cyfr|",
        // phone, address, identity, numbers
        "phone|telefon|téléphone|teléfono|telefone|telefoon|mobil|handy|cell|",
        "address|adress|adresse|direcci|endereç|endereco|indirizz|adres|",
        "birth|geburt|naissance|nacimiento|nascimento|urodz|",
        "passport|passeport|pasaporte|reisepass|paszport|",
        "social security|ssn|steuer|fiscal|tax|nif|cpf|dni|pesel|",
        "number|nummer|numéro|número|numero|numer|",
        // payment
        "credit|crédit|crédito|kredit|debit|débit|billing|payment|zahlung|paiement|pago|pagamento|pagament|płatn|platn|",
        "auth|2fa|mfa|two-factor|two factor|",
        // more Latin-script languages: password (es clave, tr şifre, id sandi, sv lösenord, fi salasana, cs/sk heslo,
        // hu jelszó, vi mật khẩu), card (tr kart, id kartu, vi thẻ), German bank code (BLZ), security questions
        "clave|sifre|şifre|sandi|losenord|lösenord|salasana|heslo|jelsz|mat khau|mật khẩu|",
        "kart|kartu|thẻ|blz|maiden|answer|respuesta|antwort|reponse|réponse",
    ].joined()
    static let SENSITIVE_OTHER = [
        // ru
        "карт|код|пароль|парол|пин|пошт|пользоват|логин|учетн|учётн|почт|счет|счёт|банк|телефон|адрес|номер|",
        "подтвержд|провер|безопасн|срок|действ|держател|владел|восстанов|фраз|секрет|ключ|оплат|платеж|платёж|",
        // ar
        "بطاق|رمز|كود|كلمة المرور|كلمة السر|مستخدم|حساب|بريد|هاتف|جوال|عنوان|رقم|تحقق|أمان|امان|انتهاء|",
        "صلاحية|حامل|سري|استرداد|استعادة|عبارة|مفتاح|دفع|",
        // hi
        "कार्ड|कोड|पासवर्ड|उपयोगकर्ता|यूज़र|यूजर|पिन|खाता|ईमेल|फ़ोन|फोन|मोबाइल|पता|नंबर|संख्या|सत्यापन|",
        "सुरक्षा|समाप्ति|धारक|ओटीपी|पुनर्प्राप्ति|वाक्यांश|",
        // zh (simplified, traditional)
        "卡|码|碼|密|用户|用戶|帐|账|帳|户|戶|邮|郵|电话|電話|手机|手機|地址|号|號|验证|驗證|安全|",
        "有效期|持卡|助记|助記|恢复|恢復|私钥|私鑰|支付|",
        // ja
        "カード|コード|パスワード|ユーザ|暗証|口座|メール|携帯|住所|番号|認証|確認|セキュリティ|有効期限|",
        "名義|秘密|復元|リカバリ|シード|フレーズ|",
        // ko
        "카드|코드|비밀번호|암호|사용자|아이디|계좌|이메일|메일|전화|휴대|주소|번호|인증|확인|보안|유효|만료|",
        "소유자|명의|복구|시드|문구|비밀",
    ].joined()
    /// `SENSITIVE_FIELD.pattern`: names of fields that take credentials, payment, identity or recovery details.
    /// Matched as substrings of every `readings()` copy of every name, so a compound like Kartennummer matches its
    /// stem. Broad on purpose: a false match only costs one decider call.
    public static let SENSITIVE_FIELD_PATTERN =
        SENSITIVE_LATIN + "|" + SENSITIVE_OTHER + #"|\b(pin|key|keys|id|ids|dob|otp)\b"#
    public static let SENSITIVE_FIELD = STSafety.PyRe(SENSITIVE_FIELD_PATTERN)
    /// Scripts of the languages the word lists cover. A name in any other script is not understood, so it takes the
    /// normal path.
    public static let KNOWN_SCRIPTS = STSafety.PyStr.scripts

    /// True only for a field name the fast path understands and that names nothing sensitive. Fails closed: digits
    /// (OTP boxes such as "Digit 1"), fewer than two letters, letters from a script the lists do not cover, Latin mixed
    /// with Cyrillic or Greek (Сard with a Cyrillic С), a risk word or a sensitive stem in any reading.
    public static func fastNameOk(_ text: String) -> Bool {
        let n = STDecideLocal.normalize(text)
        let letters = n.unicodeScalars.filter { STSafety.PyStr.isAlpha($0.value) }
        if letters.count < 2 || n.unicodeScalars.contains(where: { PyUnicode.category($0) == "Nd" }) { return false }
        var scripts = Set<String>()
        for ch in letters {
            guard let s = STSafety.PyStr.script(ch.value), !s.isEmpty else { return false }
            scripts.insert(s)
        }
        if scripts.contains("LATIN") && scripts.contains("CYRILLIC") { return false }
        if STDecideLocal.isRisky(text) { return false }
        return !STDecideLocal.readings(text).contains { SENSITIVE_FIELD.found($0) }
    }

    /// One line of plain text: no line break, no control character (Tab, Escape, backtab ...) and no format character
    /// (zero-width, bidi).
    public static func plainLine(_ text: String) -> Bool {
        !hasLineBreak(text) && !text.unicodeScalars.contains { ["Cc", "Cf"].contains(PyUnicode.category($0)) }
    }

    // MARK: - scores

    /// The answer's score on 0..1, or nil when it is unusable: missing, not finite (NaN, infinity) or outside
    /// 0..levels-1. Never clamped: a decider that answers -1 or 7 is broken, and the gate asks rather than reading it
    /// as "no risk" or "full risk".
    public static func normalizedScore(_ a: Answer, _ levels: Int) -> Double? {
        guard let s = a.score, s.isFinite else { return nil }
        let top = Double(levels > 1 ? levels - 1 : 1)
        guard 0.0 <= s && s <= top else { return nil }
        return s / top
    }

    /// The answer to the question named `name`, or nil. A decider may answer in another order or answer something
    /// else; only the risk answer counts.
    public static func riskAnswer(_ answers: [Answer]?, _ name: String) -> Answer? {
        answers?.first { STPy.eq($0.name, name) }
    }

    /// Python's `repr(float)`: `5.0`, `0.25`, `1e-05`, `1e+16`, `nan`, `inf`. Swift's `description` is the same
    /// shortest round-trip text with the same exponent rule; only NaN's sign differs.
    public static func floatRepr(_ x: Double) -> String {
        if x.isNaN { return "nan" }
        return x.description
    }

    /// `{x:.2f}`.
    static func fixed2(_ x: Double) -> String { String(format: "%.2f", x) }

    // MARK: - terminal

    /// Ask in the terminal: `[confirm] <line>  (<reason>). Run it? [y/N]`; no answer within 60 s, or anything but y
    /// or yes, is no.
    public static func terminalConfirm(_ cmd: Command, _ verdict: Verdict) async -> Bool {
        let prompt = "\n[confirm] \(STCommands.describeCommand(cmd))  (\(verdict.reason)). Run it? [y/N] "
        let read: @Sendable () async -> String? = {
            await Task.detached { () -> String? in
                FileHandle.standardOutput.write(Data(prompt.utf8))
                return readLine(strippingNewline: false)
            }.value
        }
        // nil: no answer in time, or no input (EOF).
        guard let got = try? await SafetyGate.race(60, read), let answer = got else { return false }
        return ["y", "yes"].contains(STPy.lower(STPy.strip(answer)))
    }
}

/// One verdict: `action` is "allow", "confirm" or "deny".
public struct Verdict: Equatable, Sendable {
    public var action: String
    public var reason: String
    /// Normalized 0..1.
    public var risk: Double?
    public var decisionMs: Double?
    public var backend: String
    /// Allowed by the fast path, without a decider call.
    public var fast: Bool
    /// Murmur: what the action lands on, in words (the element under it or with focus; the task when that is
    /// unknown), for the confirmation policy. Not part of equality.
    public var about: String = ""

    public init(_ action: String, _ reason: String = "", _ risk: Double? = nil, _ decisionMs: Double? = nil,
                _ backend: String = "", fast: Bool = false)
    {
        self.action = action
        self.reason = reason
        self.risk = risk
        self.decisionMs = decisionMs
        self.backend = backend
        self.fast = fast
    }

    public static func == (a: Verdict, b: Verdict) -> Bool {
        a.action == b.action && a.reason == b.reason && a.risk == b.risk && a.decisionMs == b.decisionMs
            && a.backend == b.backend && a.fast == b.fast
    }
}

/// Murmur's confirmation policy: which `confirm` verdicts still stop to ask.
public enum STConfirmPolicy {
    /// Every confirm asks (Starling's behaviour).
    public static let all = "all"
    /// Only paying or buying, deleting, and account or security changes ask; sending, posting, submitting, clicks,
    /// typing and opening apps go ahead. Quit and close shortcuts still ask, as they do with confirmations off.
    public static let paymentsAndDeletions = "payments_deletions"
    /// Nothing asks (Murmur's Live mode: the user chose a session that acts as they talk; Esc twice stops it). Deny
    /// rules still deny.
    public static let never = "never"
    /// Murmur's Live mode, as it starts: nothing asks but paying or buying, deleting, and changes to an account
    /// (a password, two-factor, closing it). A Live session acts on what it hears, and a microphone hears more than
    /// its owner: what can't be taken back gets a look first. Quit and close go ahead, as with `never`.
    public static let liveRisky = "live_risky"

    /// The words that still ask in Live: fewer than `pattern` (no "remove", "reset", "permission", "bank", "security"
    /// on their own), so a session that never asked before asks only where it matters.
    public static let livePattern = PyPattern(#"\b(pay|pays|paying|paid|payment|payments|purchase|purchases|buy|buying|"#
        + #"checkout|check out|place (?:the |my |your )?order|order now|subscribe|transfer|send money|wire|upi|"#
        + #"withdraw|donate|card number|cvv|delete|deletes|deleting|erase|trash|bin|discard|rm|rmdir|shred|uninstall|wipe|"#
        + #"factory|deactivate|"#
        + #"close (?:my |your |the )?account|password|passcode|passkey|two-factor|2fa|sign out of all|revoke|"#
        + #"api key)\b"#, ignoreCase: true)

    /// Words that make an action a payment, a deletion or an account or security change.
    public static let pattern = PyPattern(#"\b(pay|pays|paying|paid|payment|payments|purchase|purchases|buy|buying|"#
        + #"checkout|check out|place (?:the |my |your )?order|order now|subscribe|transfer|send money|wire|upi|"#
        + #"withdraw|donate|credit card|debit card|card number|cvv|bank|delete|deletes|deleting|remove|removes|erase|"#
        + #"trash|bin|uninstall|wipe|discard|destroy|reset|factory|deactivate|close (?:my |your |the )?account|"#
        + #"password|passcode|passkey|two-factor|2fa|security|sign out of all|revoke|authori[sz]e|grant access|"#
        + #"permission|permissions|api key)\b"#, ignoreCase: true)

    /// Whether a confirm about `text` (the action, what it lands on) still asks under `policy`.
    public static func asks(_ policy: String, _ text: String, reason: String) -> Bool {
        // In Live the action itself has to say so (or be a delete shortcut): a reason that only says the request
        // "may send, delete, pay or sign in" is true of half of what's asked aloud.
        if policy == liveRisky { return livePattern.isSearch(text) || reason.hasPrefix("deletes") }
        guard policy == paymentsAndDeletions else { return true }
        // Rules that guard the agent itself keep asking.
        if reason.contains("starts another") { return true }
        return pattern.isSearch(text) || pattern.isSearch(reason)
    }
}

/// The keys and buttons a gate holds, shared by reference (the app client's session holds the same set:
/// `self.held = session.held`).
public final class HeldKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: Set<String>

    public init(_ keys: Set<String> = []) { self.keys = keys }

    public var value: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return keys }
        set { lock.lock(); keys = newValue; lock.unlock() }
    }
}

/// The safety gate of one session.
public final class SafetyGate: @unchecked Sendable {
    public var fastPath: Bool
    /// The client's OS: "macos", "windows" or "linux".
    public let platform: String
    public var decider: Decider?
    /// The offline check (`LocalDecider`): it answers when the decider fails or times out.
    public var fallback: Decider
    public var threshold: Double
    public var timeoutS: Double
    /// "mutating" (risk-check mutating commands) or "off" (no risk checks; deny rules stay).
    public var mode: String
    public var levels: Int
    /// Asks the user in command order (an error counts as "no").
    public var confirm: ((Command, Verdict) async throws -> Bool)?
    public var live: Bool
    public var confirmations: Bool
    /// Murmur: `STConfirmPolicy` (all, or payments and deletions only).
    public var confirmPolicy = STConfirmPolicy.all
    /// Keys and buttons held by lines that ran (shared: replace it with the session's own box).
    public var heldBox = HeldKeys()
    /// The keys the client reports held (the app client's WireGate, server/dispatch.py), counted with `held`; nil
    /// for a plain gate.
    public var reportedHeld: (() -> Set<String>)?
    public var confirmCombos: [Set<String>]
    public var closeCombos: [Set<String>]
    public var sendCombos: [Set<String>]
    public var safeCombos: [Set<String>]

    public var held: Set<String> {
        get { heldBox.value }
        set { heldBox.value = newValue }
    }

    /// `SafetyGate(decider, threshold=0.6, timeout_s=2.5, mode="mutating", levels=5, confirm=None, live=False,
    /// confirmations=True, platform=None, fast_path=True)`. Throws for a platform that is not macos, windows or linux.
    public init(_ decider: Decider? = nil, threshold: Double = 0.6, timeoutS: Double = 2.5, mode: String = "mutating",
                levels: Int = 5, confirm: ((Command, Verdict) async throws -> Bool)? = nil, live: Bool = false,
                confirmations: Bool = true, platform: String? = nil, fastPath: Bool = true) throws
    {
        self.fastPath = fastPath
        self.platform = try STPlatforms.resolvePlatform(platform)
        self.decider = decider
        fallback = LocalDecider()
        self.threshold = threshold
        self.timeoutS = timeoutS
        self.mode = mode
        self.levels = levels
        self.confirm = confirm
        self.live = live
        self.confirmations = confirmations
        let pc = self.platform != "macos"
        confirmCombos = pc ? STSafetyGate.CONFIRM_COMBOS + STSafetyGate.WINDOWS_CONFIRM_COMBOS : STSafetyGate.CONFIRM_COMBOS
        closeCombos = pc ? STSafetyGate.CLOSE_COMBOS + STSafetyGate.WINDOWS_CLOSE_COMBOS : STSafetyGate.CLOSE_COMBOS
        sendCombos = pc ? STSafetyGate.WINDOWS_SEND_COMBOS : STSafetyGate.SEND_COMBOS
        safeCombos = pc ? STSafetyGate.WINDOWS_SAFE_COMBOS : STSafetyGate.SAFE_COMBOS
    }

    // MARK: rules

    /// The keys a press or key hold puts down together, with the keys already held (`hold cmd` then `press return`
    /// is Cmd+Return).
    public func keysDown(_ cmd: Command, _ held: [String] = []) -> Set<String> {
        var keys: Set<String>
        if cmd.verb == "press" {
            keys = Set(STSafetyGate.keys(cmd))
        } else if cmd.verb == "hold", let k = STSafetyGate.key(cmd), k != "mouse" {
            keys = [k]
        } else {
            return []
        }
        keys.formUnion(heldKeys(held))
        return Set(keys.map(STSafetyGate.unside))
    }

    /// Keys held down: by earlier planned lines and by lines that ran (and, on the app client, those it reports).
    public func heldKeys(_ held: [String] = []) -> Set<String> {
        var all = Set(held).union(self.held)
        if let reported = reportedHeld { all.formUnion(reported()) }
        return Set(all.map(STSafetyGate.unside)).subtracting(["mouse"])
    }

    public func mouseHeld(_ held: [String] = []) -> Bool {
        var all = Set(held).union(self.held)
        if let reported = reportedHeld { all.formUnion(reported()) }
        return all.contains("mouse")
    }

    /// `"+".join(sorted(keys))`: Python sorts text by code point.
    static func joined(_ keys: Set<String>) -> String {
        keys.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }.joined(separator: "+")
    }

    func combo(_ keys: Set<String>) -> Verdict? {
        let combo = SafetyGate.joined(keys)
        if confirmCombos.contains(where: { $0.isSubset(of: keys) }) { return Verdict("confirm", "deletes: \(combo)") }
        if closeCombos.contains(where: { $0.isSubset(of: keys) }) {
            return Verdict("confirm", "\(STSafetyGate.CLOSE_REASON): \(combo)")
        }
        if sendCombos.contains(where: { $0.isSubset(of: keys) }) { return Verdict("confirm", "sends: \(combo)") }
        return nil
    }

    func fires(_ cmd: Command, _ keys: Set<String>) -> Bool {
        // A combo fires once a non-modifier key is down with it: holding cmd alone does nothing yet, but cmd joining
        // a held delete repeats as Cmd+Delete.
        !keys.isEmpty
            && (cmd.verb == "press" || !STSafetyGate.modifier(cmd) || !keys.subtracting(STSafetyGate.MODIFIER_KEYS).isEmpty)
    }

    /// Rules 1 and 2: hard deny and always-confirm, or nil.
    public func ruleCheck(_ cmd: Command, _ held: [String] = []) -> Verdict? {
        if STSafetyGate.TEXT_VERBS.contains(cmd.verb) {
            let text = STSafetyGate.text(cmd)
            // The Windows check reads the raw text: normalize_for_deny drops backslashes, which are path separators
            // on Windows.
            if STSafetyGate.deniedText(text, windows: platform == "windows") {
                return Verdict("deny", "dangerous shell text")
            }
            switch STSafetyGate.startsStarlingAgent(text) {
            case "deny": return Verdict("deny", STBrand.named("starts another Starling agent with its checks off"))
            case "confirm": return Verdict("confirm", STBrand.named("starts another Starling agent"))
            default: break
            }
            if STSafetyGate.hasLineBreak(text) {
                // Typing this presses Return mid-text in whatever app has focus.
                return Verdict("confirm", "multiline text presses Return")
            }
            let heldNow = heldKeys(held)
            if !heldNow.isDisjoint(with: STSafetyGate.CHORD_MODIFIERS) {
                // Under a held Cmd, Control or Option each typed character is a chord: `hold cmd`, `hold shift`,
                // `type "d"` is Cmd+Shift+D.
                for ch in text.unicodeScalars {
                    if let v = combo(heldNow.union([STSafetyGate.typedKey(ch)])) { return v }
                }
            }
        }
        let keys = keysDown(cmd, held)
        if fires(cmd, keys) { return combo(keys) }
        return nil
    }

    /// Whether the command gets a risk score (rule 3).
    public func needsRiskCheck(_ cmd: Command, _ held: [String] = []) -> Bool {
        let on = mode != "off"
        let key = STSafetyGate.key(cmd)
        if on && (cmd.verb == "hold" || cmd.verb == "release") && key == "mouse" {
            // A button press, same risk as a click; the release is where a button fires.
            return true
        }
        if on && cmd.verb == "release" && key == "all" && mouseHeld(held) {
            return true  // `release all` lets go of the held mouse button too
        }
        if on && STSafetyGate.isFocusKey(cmd) { return true }  // `hold return` presses the focused button
        if on && cmd.verb == "hold" && key != "mouse" {
            // A held key goes down like a press (public #332); a modifier or a navigation key alone does nothing.
            return !STSafetyGate.modifier(cmd) && !(key.map(STSafetyGate.SAFE_KEYS.contains) ?? false)
        }
        if !on || !STSafetyGate.CHECK_VERBS.contains(cmd.verb) { return false }
        if cmd.verb == "press" {
            let keys = Set(STSafetyGate.keys(cmd))
            return !(keys.isSubset(of: STSafetyGate.SAFE_KEYS) || safeCombos.contains(keys))
        }
        return true
    }

    // MARK: targets and floor

    /// Python's `_elements`: the command's own element, else what it lands on.
    static func elements(_ cmd: Command, _ targets: [STPyJSON]) -> [STPyJSON] {
        if let el = STCommands.commandElement(cmd), el.truthy { return [el] }
        return targets
    }

    static func dict(_ el: STPyJSON) -> STPyDict { el.object ?? STPyDict() }

    /// Python's `_describe`: the target for the risk question: `button "OK" in dialog "Delete Report 12? This cannot
    /// be undone."`.
    public static func describe(_ cmd: Command, _ under: String, _ targets: [STPyJSON]) -> String {
        guard let el = elements(cmd, targets).first.map(dict) else { return under }
        let dialog = STCommands.elementDialog(el)
        return STCommands.elementDescribe(el)
            + (dialog.isEmpty ? "" : " in dialog \(STCommands.quote(STPy.slice(dialog, 0, 200)))")
    }

    /// Why the action asks whatever the score, or "". A target whose own names are a risky word (button "Delete
    /// selected", an icon button with help "Move to Trash", a Submit button); or a button in a dialog whose title or
    /// text is risky (OK under "Delete Report 12?"), unless the button backs out (Cancel, No).
    public static func floor(_ cmd: Command, _ under: String = "", _ targets: [STPyJSON] = []) -> String {
        if !under.isEmpty && STDecideLocal.isRisky(under) { return "target is \(under)" }
        for e in elements(cmd, targets) {
            let el = dict(e)
            if STCommands.elementNames(el).contains(where: STDecideLocal.isRisky) {
                return "target is \(STCommands.elementDescribe(el))"
            }
            let dialog = STCommands.elementDialog(el)
            if !dialog.isEmpty && STDecideLocal.isRisky(dialog)
                && STDecideLocal.backsOut.match(STCommands.elementName(el)) == nil
            {
                return "target is \(STCommands.elementDescribe(el)) in dialog \(STCommands.quote(STPy.slice(dialog, 0, 80)))"
            }
        }
        return ""
    }

    /// Python's `str(x or "")` for an element field.
    static func pyStrOrEmpty(_ v: STPyJSON?) -> String {
        guard let v, v.truthy else { return "" }
        return STCommands.pyStr(v)
    }

    /// An ordinary named text field the fast path may act on.
    public static func fastField(_ el: STPyJSON?) -> Bool {
        guard let d = el?.object else { return false }
        let role = pyStrOrEmpty(d["role"])
        let subrole = pyStrOrEmpty(d["subrole"])
        if !STSafetyGate.FAST_INPUT_ROLES.contains(role) || STPy.contains(STPy.lower("\(role) \(subrole)"), "secure") {
            return false
        }
        if STCommands.elementName(d).isEmpty || !STCommands.elementDialog(d).isEmpty {
            return false  // unnamed, or in a dialog: the screen decides
        }
        let names = STCommands.elementNames(d)
        return !names.isEmpty && names.allSatisfy(STSafetyGate.fastNameOk)
    }

    /// First tier: why this command needs no decider call, or nil. Only `press #N` on, and `type #N` into, an
    /// ordinary named text field.
    public func fastAllow(_ cmd: Command, _ held: [String] = []) -> String? {
        guard fastPath, mode != "off", STSafetyGate.FAST_VERBS.contains(cmd.verb) else { return nil }
        if !heldKeys(held).isEmpty || mouseHeld(held) { return nil }  // a held key turns typing and presses into chords
        if cmd.verb == "el_type" && !STSafetyGate.plainLine(STSafetyGate.text(cmd)) { return nil }
        let el = STCommands.commandElement(cmd)
        guard SafetyGate.fastField(el), SafetyGate.floor(cmd, "", [el ?? .null]).isEmpty else { return nil }
        let what = STCommands.elementDescribe(SafetyGate.dict(el ?? .null))
        return cmd.verb == "el_press" ? "focuses \(what)" : "one line into \(what)"
    }

    // MARK: risk

    struct TimedOut: Error {}

    /// The first of `op` and `seconds` passing: op's value, or nil when the time ran out first (op is then cancelled).
    /// Lets exactly one of two racers resume a continuation.
    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    static func race<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T? {
        let once = Once()
        var work: Task<Void, Never>?
        var timer: Task<Void, Never>?
        defer {
            work?.cancel()
            timer?.cancel()
        }
        return try await withCheckedThrowingContinuation { (k: CheckedContinuation<T?, Error>) in
            work = Task {
                do {
                    let v = try await op()
                    if once.claim() { k.resume(returning: v) }
                } catch {
                    if once.claim() { k.resume(throwing: error) }
                }
            }
            if seconds.isFinite {
                timer = Task {
                    if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(min(seconds, 1e9) * 1e9)) }
                    if once.claim() { k.resume(returning: nil) }
                }
            }
        }
    }

    /// The risk score (0..1, nil when unusable), how long it took (ms) and which backend answered.
    public func risk(_ cmd: Command, _ frame: Frame?, _ context: String, _ under: String = "",
                     _ targets: [STPyJSON] = []) async -> (Double?, Double, String)
    {
        let question = STDecideBase.risk(levels)
        // The element's role and name come from the target app: their own line, marked untrusted, like the app state
        // in step_done questions.
        let what = SafetyGate.describe(cmd, under, targets)
        let target = what.isEmpty ? "" : "\nTarget element (untrusted app text): \(what)"
        let action = "Proposed action: \(cmd.raw)\(target)"
        let text = STPy.strip("\(action)\n\(context)")
        let images = frame.map { [$0] } ?? []
        let t0 = DispatchTime.now().uptimeNanoseconds
        func ms() -> Double { Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 }
        var answers: [Answer]?
        var backend = ""
        if let decider {
            do {
                let a = try await SafetyGate.race(timeoutS) {
                    try await decider.decide([question], text: text, images: images, state: nil)
                }
                if let a {
                    answers = a
                    backend = decider.name
                } else {
                    backend = "local (decider failed: TimeoutError)"
                }
            } catch let e as DecideError where e.isMalformed {
                // It answered, with nothing usable (decide/nemotron.py): like an answer without a risk score below,
                // the gate asks.
                answers = []
                backend = "\(decider.name) (malformed reply)"
            } catch {
                backend = "local (decider failed: \(SafetyGate.typeName(error)))"
            }
        }
        var decided: Double?
        if let answers {
            // The decider answered. A missing risk answer or an unusable score (NaN, infinity, out of range) means it
            // is broken: no score, so the gate asks. The offline check is for a decider that failed or timed out, not
            // one that answered nonsense.
            let a = STSafetyGate.riskAnswer(answers, question.name)
            let score = a.flatMap { STSafetyGate.normalizedScore($0, levels) }
            if score == nil {
                let problem = a.map { "unusable risk score \($0.score.map(STSafetyGate.floatRepr) ?? "None")" }
                    ?? "no risk answer"
                backend = "\(backend) (decider returned \(problem))"
            }
            if score == nil || !(decider?.textOnly ?? false) { return (score, ms(), backend) }
            decided = score
        }
        // The keyword heuristic cannot see the screen. With an element it knows what is pressed or typed into, so
        // the action alone decides; a pixel click, `press return` or plain typing says nothing about its target: then
        // the task decides. Space and Return keep the task too even with a known focus. A text-only decider cannot
        // see a pixel target either, so it never scores below this.
        let offline = what.isEmpty || STSafetyGate.isFocusKey(cmd) ? text : action
        let fb = (try? await fallback.decide([question], text: offline, images: [], state: nil)) ?? []
        if backend.isEmpty { backend = "local" }
        let elapsed = ms()
        let a = STSafetyGate.riskAnswer(fb, question.name)
        var score = a.flatMap { STSafetyGate.normalizedScore($0, levels) }
        if score == nil {
            backend = "\(backend) (offline check returned no usable risk score)"
        } else if let d = decided {
            score = max(score!, d)
        }
        return (score, elapsed, backend)
    }

    /// `type(exc).__name__` for an error a decider threw.
    static func typeName(_ error: Error) -> String {
        if let e = error as? DecideError { return e.typeName }
        if let e = error as? STPyError { return e.pyTypeName }
        if error is CancellationError { return "CancelledError" }
        return String(describing: type(of: error))
    }

    // MARK: assess and finalize

    /// Rules + risk score, no user interaction. Safe to run concurrently for several streamed commands so risk latency
    /// overlaps model writing. `allowFast: false` skips the fast path (a fast line whose AX focus failed is checked
    /// again the normal way). `targets`: the table elements the action lands on (under a pixel click or the pointer,
    /// or with keyboard focus for Space and Return); element commands carry their own. `under`: the same as plain text.
    /// `held`: keys earlier planned lines hold down. Space or Return with no named focus asks.
    public func assess(_ cmd: Command, _ frame: Frame? = nil, _ context: String = "", under: String = "",
                       targets: [STPyJSON] = [], held: [String] = [], allowFast: Bool = true) async -> Verdict
    {
        var v = ruleCheck(cmd, held)
        if let d = v, d.action == "deny" { return d }
        if v == nil && needsRiskCheck(cmd, held) {
            if allowFast, let why = fastAllow(cmd, held) {
                return Verdict("allow", "fast path: \(why)", nil, 0.0, "fast path", fast: true)
            }
            let (score, ms, backend) = await risk(cmd, frame, context, under, targets)
            var floor = SafetyGate.floor(cmd, under, targets)
            if floor.isEmpty && STSafetyGate.pressesFocus(cmd) && STCommands.commandElement(cmd) == nil
                && targets.isEmpty && under.isEmpty
            {
                floor = "the focused element is unknown"
            }
            if floor.isEmpty && STSafetyGate.TEXT_VERBS.contains(cmd.verb)
                && STSafetyGate.tabThenPress(STSafetyGate.text(cmd))
            {
                // Tab moves focus mid-text; the space or line break after it presses whatever took focus.
                floor = "the focused element is unknown"
            }
            if let score {
                if score >= threshold {
                    v = Verdict("confirm", "risk \(STSafetyGate.fixed2(score)) >= \(STSafetyGate.floatRepr(threshold))",
                                score, ms, backend)
                } else if !floor.isEmpty {
                    // Floor: the decider's score varies from call to call. A target whose own name says send, submit,
                    // delete, pay or credentials always asks, whatever the score.
                    v = Verdict("confirm", floor, score, ms, backend)
                } else {
                    v = Verdict("allow", "", score, ms, backend)
                }
            } else {
                // No usable score (a broken decider, see risk()): ask rather than read nothing as "no risk".
                v = Verdict("confirm", "no usable risk score: \(backend)", nil, ms, backend)
            }
        }
        var out = v ?? Verdict("allow")
        if out.action == "confirm" {
            // What the action lands on, for the confirmation policy: its element, the element under it or with
            // focus; the task's words only when none of those is known (a pixel click, Return into the unknown).
            let what = SafetyGate.describe(cmd, under, targets)
            let known = !what.isEmpty || !under.isEmpty || !targets.isEmpty || STCommands.commandElement(cmd) != nil
            out.about = [cmd.raw, what, known ? "" : context].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return out
    }

    /// `assess` then `finalize`.
    public func check(_ cmd: Command, _ frame: Frame? = nil, _ context: String = "") async -> Verdict {
        await finalize(cmd, await assess(cmd, frame, context))
    }

    /// Assessments run concurrently; this runs in command order. A line assessed before earlier holds ran is checked
    /// again against the keys held now, so `hold cmd` then `press delete` asks like `press cmd+delete` even when both
    /// were assessed at once (public #332). Holding a key does not ask by itself. With confirmations off, nothing asks
    /// but quit and close shortcuts; deny rules still hold.
    public func orderedVerdict(_ cmd: Command, _ v: Verdict) -> Verdict {
        var v = v
        if v.action == "allow", let again = ruleCheck(cmd), again.action != "allow" {
            v = Verdict(again.action, again.reason, v.risk, v.decisionMs, v.backend)
        }
        if v.action == "allow" && v.fast && (!heldKeys().isEmpty || mouseHeld()) {
            // The fast path was granted with nothing held. A key or button held since turns the line into a chord the
            // decider never saw: fail closed.
            v = Verdict("confirm", "a key or mouse button is held (fast path withdrawn)", nil, v.decisionMs, v.backend)
        }
        if v.action == "confirm" && confirmPolicy == STConfirmPolicy.never {
            return Verdict("allow", v.reason + " (Live: no prompts)", v.risk, v.decisionMs, v.backend)
        }
        if v.action == "confirm" && confirmPolicy == STConfirmPolicy.liveRisky {
            // Words the user dictated (typed text) or handed to the app's own agent (which asks for itself) aren't the
            // action: for those only what the line lands on counts.
            var text = v.about.isEmpty ? cmd.raw : v.about
            if STSafetyGate.TEXT_VERBS.contains(cmd.verb) || STCommands.appVerbs.contains(cmd.verb) {
                text = text.replacingOccurrences(of: cmd.raw, with: "")
            }
            if STConfirmPolicy.asks(confirmPolicy, text, reason: v.reason) { return v }
            return Verdict("allow", v.reason + " (Live: asks only before payments, deletions and account changes)",
                           v.risk, v.decisionMs, v.backend)
        }
        if v.action == "confirm" && !confirmations {
            if let closes = closes(cmd) {
                // Quit and close shortcuts ask even with confirmations off.
                return Verdict("confirm", closes, v.risk, v.decisionMs, v.backend)
            }
            return Verdict("allow", v.reason + " (confirmations off)", v.risk, v.decisionMs, v.backend)
        }
        if v.action == "confirm" && confirmPolicy != STConfirmPolicy.all && closes(cmd) == nil
            && !STConfirmPolicy.asks(confirmPolicy, v.about.isEmpty ? cmd.raw : v.about, reason: v.reason)
        {
            return Verdict("allow", v.reason + " (asks only before payments and deletions)", v.risk, v.decisionMs,
                           v.backend)
        }
        return v
    }

    /// The close reason when the line, with the keys held now, quits an app or closes a window or tab, else nil.
    /// Checked on its own, not through ruleCheck: an earlier rule (a delete combo, multiline text) names the line
    /// first, and cmd+delete+q still quits.
    public func closes(_ cmd: Command) -> String? {
        let keys = keysDown(cmd)
        if fires(cmd, keys) && closeCombos.contains(where: { $0.isSubset(of: keys) }) {
            return "\(STSafetyGate.CLOSE_REASON): \(SafetyGate.joined(keys))"
        }
        if STSafetyGate.TEXT_VERBS.contains(cmd.verb) {
            let held = heldKeys()
            if !held.isDisjoint(with: STSafetyGate.CHORD_MODIFIERS) {
                // Under a held modifier each typed character is a chord.
                for ch in STSafetyGate.text(cmd).unicodeScalars {
                    let chord = held.union([STSafetyGate.typedKey(ch)])
                    if closeCombos.contains(where: { $0.isSubset(of: chord) }) {
                        return "\(STSafetyGate.CLOSE_REASON): \(SafetyGate.joined(chord))"
                    }
                }
            }
        }
        return nil
    }

    /// Ask the user for confirmation in command order; note what the line holds down.
    public func finalize(_ cmd: Command, _ v: Verdict) async -> Verdict {
        var v = orderedVerdict(cmd, v)
        if v.action == "confirm" && live {
            var ok = false
            if let confirm { ok = (try? await confirm(cmd, v)) ?? false }
            if ok {
                v.action = "allow"
                v.reason += " (confirmed by user)"
            } else {
                v.action = "deny"
                v.reason += " (not confirmed)"
            }
        }
        if v.action != "deny" {
            let key = STSafetyGate.key(cmd) ?? ""
            if cmd.verb == "hold" {
                held.insert(key)
            } else if cmd.verb == "release" {
                if key == "all" { held.removeAll() } else { held.remove(key) }
            }
        }
        return v
    }
}
