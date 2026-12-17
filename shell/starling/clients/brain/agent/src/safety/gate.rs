//! Port of src/starling/safety/gate.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
//! shell/starling/LICENSE).
//!
//! Safety gate: allow / confirm / deny every command before it runs.
//!
//! Order of checks:
//! 1. Hard deny rules (dangerous shell text, typing into a terminal like `sudo`, a typed Starling agent with its
//!    checks off). Typing a Starling command that starts an agent asks.
//! 2. Always-confirm rules (key combos that delete files, quit an app or close a window or tab, send shortcuts, typed
//!    text with a line break: it presses Return mid-text, which can send a message).
//! 3. Decider `risk` score for mutating commands, with a timeout; the offline heuristic answers if the decider is
//!    slow or fails. The question asks only about irreversible, high-risk actions: sending a message or email,
//!    deleting, purchases and payments, entering credentials. Everything else (holds, drags, pastes, ordinary clicks
//!    and typing) runs without a prompt.
//! 4. Floor: a target element whose own name is a risky word (button "Delete selected", "Send", "Submit", "Pay")
//!    asks even on a low score, since the decider's score for the same press varies from call to call. The brain
//!    passes what the action lands on (`targets`): the table element under a pixel click, a drop or the pointer for
//!    hold/release mouse, and the focused element for Space and Return. A button in a dialog whose text is risky
//!    asks too, unless it backs out (Cancel). Without a table only the score and the client-reported focus apply.
//!
//! A low risk score never overrides rules 1-2 or the floor.
//!
//! Fast path (`fast_path`, on by default): a first tier that answers in only for what cannot send, delete, pay or
//! sign in. It applies after rules 1-2 and only to element commands on an ordinary named text field (text field or
//! search field) of the accessibility table: `press #N` on it, which only moves focus; `type #N "..."` of one plain
//! line into it. Pixel clicks and pixel typing never take it. Never with a key or mouse button held (chords), never
//! for text with a line break, control or format character, never for text areas, combo boxes, password fields,
//! unnamed elements, elements in a dialog, or a name, label, placeholder, help or id that `fast_name_ok` does not
//! clear. The name floor must be empty too. Everything else takes the normal path.
//!
//! `confirmations: false` (the user turned confirmations off) turns every `confirm` into `allow`, except quit and
//! close shortcuts, which still ask; deny rules still apply.
//!
//! `platform` is the client's OS (session.create; None: the brain's own OS). On Windows and Linux, Shift+Delete
//! confirms and ctrl navigation combos skip the risk check; the Windows shell deny rules apply to a Windows client.
//!
//! In dry-run nothing is injected, so `confirm` verdicts are reported as "would ask" and the run continues. In live
//! mode the user is asked and a missing answer counts as "no".
//!
//! The pure rules (deny patterns, key combinations, which commands get a risk check, quit and close) are Starling's
//! own Rust port, `starling_gate` (held to the Python by its parity fixture); this module builds the rest of the gate
//! on it: the typed-Starling-agent rule, the decision model with its timeout and offline fallback, the name and
//! dialog floors, the fast path, ordered verdicts and confirmations. Python's names are kept; `_unside` and
//! `_tab_then_press` are `unside` and `tab_then_press`. Text positions are Python's (code points).
//!
//! Differences from the Python, each forced by Rust:
//! - A decider's score is an `f64` (`decide::base::Answer`), so a score Python would hold as an `int`, `str`,
//!   `bool` or `bytes` cannot reach the gate: an unusable float prints as Python prints a float (`5.0` where the
//!   Python, given the int 5, prints `5`).
//! - Python's `re` has no step limit; the patterns here run on backtracking engines with one (starling_gate's
//!   `BACKTRACK_LIMIT`, pycompat's). A deny pattern that runs out denies, a typed Starling command whose pattern runs
//!   out is refused (fails closed); no input in the fixtures comes near it.
//! - An offline check (`fallback`) that fails counts as no usable score (the gate asks) where the Python raises.

use std::collections::BTreeSet;
use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use starling_gate::rules::{self as fg, Platform, Rules};
use starling_pycompat::pattern::{Flags, translate};
use starling_pycompat::re::{BACKTRACK_LIMIT, PyRe};
use starling_pycompat::text::lower;
use serde_json::Value;

use crate::commands::{
    Command, command_element, describe_command, element_describe, element_dialog, element_name, element_names, quote,
};
use crate::decide::base::{self as q, Answer, Decider};
use crate::decide::local::{BACKS_OUT, LocalDecider, normalize, readings, risky};
use crate::decide::pyunicode::category;
use crate::platforms::resolve_platform;
use crate::types::Frame;

pub use starling_gate::deny::{deny_text, normalize_for_deny, windows_deny_text};
pub use starling_gate::pypatterns::{DENY_TEXT, WINDOWS_DENY_TEXT};
pub use starling_gate::rules::{
    CHECK_VERBS, CHORD_MODIFIERS, CLOSE_REASON, FOCUS_KEYS, LINE_BREAKS, MODIFIER_KEYS, SAFE_KEYS, TEXT_VERBS,
    has_line_break, typed_key,
};

// ------------------------------------------------------------------ typed Starling agents

// `_BREAKS`: LINE_BREAKS inside a character class, as the characters themselves (Python's re.escape writes most of
// them raw too; starling_pycompat refuses escapes that spell letters next to \s in a class).
const BREAKS: &str = "\u{3}\n\u{b}\u{c}\r\u{1c}\u{1d}\u{1e}\u{85}\u{2028}\u{2029}";

/// `_STARLING_AGENT` (re.I | re.X): a command that starts another Starling agent (public #63: under --live the model
/// retyped a `starling run --live --yes-live ...` it saw on screen into a terminal and pressed Return, at risk 0).
/// Such a command asks; one that also turns the new agent's checks off is refused. The CLI accepts flag prefixes,
/// so `--yes` is --yes-live and `--no-c` is --no-confirm. This sees a command typed in one go only: not history
/// recall, an alias, or a command typed in pieces.
pub static STARLING_AGENT_PATTERN: LazyLock<String> = LazyLock::new(|| {
    format!(
        r#"(?:\A|(?<=[\s;&|(`'"{BREAKS}]))
        (?:
            (?:[\w.~:%$-]*[\\/])*(?:python[\d.]*|py)(?:\.exe)?['"]?(?:\s+-[\w.]+)*
            \s+-m\s+(?:starling|starling)(?:\.cli)?
          | (?:(?:uvx|pipx\s+run|uv\s+(?:tool\s+)?run)\s+)?
            (?:['"][^'"{BREAKS}]*[\\/]|(?:[\w.~:%$-]*[\\/])*)(?:starling|starling)(?:-client)?(?:\.exe)?['"]?
        )
        \s+(?:run|serve|connect|mcp)\b"#
    )
});

/// `_STARLING_AGENT` compiled for `finditer` (fancy-regex: Python's backtracking, look-behind before the start).
static STARLING_AGENT: LazyLock<fancy_regex::Regex> = LazyLock::new(|| {
    let flags = Flags {
        ignore_case: true,
        verbose: true,
        ..Flags::default()
    };
    fancy_regex::RegexBuilder::new(&translate(&STARLING_AGENT_PATTERN, flags))
        .backtrack_limit(BACKTRACK_LIMIT)
        .build()
        .expect("_STARLING_AGENT compiles")
});

/// `_CHECKS_OFF` (re.I): --yes-live, --no-confirm and their prefixes; connect's --confirmations off and --confirm
/// yes (a headless client then says yes to every confirmation). Python's `(?<!\S)` is written `(?<![^\s])` here
/// (the same set; starling_pycompat translates `\s` in a class, not `\S`).
pub const CHECKS_OFF_PATTERN: &str =
    r#"(?<![^\s])(?:--y[\w-]*|--no-c[\w-]*|--confirmations(?:\s+|=)['"]?off\b|--confirm(?:\s+|=)['"]?yes\b)"#;

static CHECKS_OFF: LazyLock<PyRe> = LazyLock::new(|| {
    PyRe::new(
        CHECKS_OFF_PATTERN,
        Flags {
            ignore_case: true,
            ..Flags::default()
        },
    )
});

/// `_COMMAND_LEAD`: skipped back over before a command start (with any whitespace).
const COMMAND_LEAD: &[char] = &[' ', '\t', '\'', '"', '(', '`'];

fn is_break(c: char) -> bool {
    LINE_BREAKS.contains(&c)
}

/// `_COMMAND_END`: `[;&|`)` + line breaks].
fn command_end(c: char) -> bool {
    matches!(c, ';' | '&' | '|' | '`' | ')') || is_break(c)
}

/// Whether a shell starts a new command at code point `start` of `text`: the start of the text or of a line (any of
/// LINE_BREAKS: each types as Return), or after ; & | $(, also opening a subshell or backtick substitution there.
/// Mid-sentence Markdown code and prose are not.
pub fn at_command_position(text: &str, start: usize) -> bool {
    let chars: Vec<char> = text.chars().collect();
    at_command_position_chars(&chars, start)
}

fn at_command_position_chars(text: &[char], start: usize) -> bool {
    let start = start.min(text.len());
    let mut j = start;
    while j > 0 && (COMMAND_LEAD.contains(&text[j - 1]) || starling_pycompat::text::is_space(text[j - 1])) {
        j -= 1;
    }
    if j == 0 || matches!(text[j - 1], ';' | '&' | '|') || is_break(text[j - 1]) {
        return true;
    }
    if text[j - 1] == '$' && text.get(j) == Some(&'(') {
        return true;
    }
    text[j..start].iter().any(|&c| is_break(c))
}

/// `_CONTINUATION.sub("", text)`: a backslash before any character that types as Return continues the command on
/// the next line, so the command is read as one line.
fn join_continuations(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '\\' && chars.get(i + 1).is_some_and(|&c| is_break(c)) {
            i += 2;
            continue;
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

/// `_QUOTED.sub(lambda q: re.sub(r"[;&|`)]", " ", q.group()), text)`: separators inside quotes (a task text "open
/// Notes (or Pages); then") do not end the command; a line break does. Same length as `text`.
fn mask_quoted(text: &[char]) -> Vec<char> {
    let mut out = text.to_vec();
    let mut i = 0;
    while i < text.len() {
        let q = text[i];
        if q == '\'' || q == '"' {
            let close = text[i + 1..].iter().position(|&c| c == q || is_break(c));
            if let Some(k) = close.filter(|&k| text[i + 1 + k] == q) {
                let end = i + 1 + k;
                for c in &mut out[i..=end] {
                    if matches!(*c, ';' | '&' | '|' | '`' | ')') {
                        *c = ' ';
                    }
                }
                i = end + 1;
                continue;
            }
        }
        i += 1;
    }
    out
}

/// Byte offset to code-point index.
fn char_index(text: &str, byte: usize) -> usize {
    text[..byte].chars().count()
}

/// "deny" when the text runs a Starling agent with its checks off, "confirm" when it runs one at all, else None.
pub fn starts_starling_agent(text: &str) -> Option<&'static str> {
    let mut found = None;
    let mut seen: Vec<String> = vec![];
    for v in [text.to_string(), normalize_for_deny(text)] {
        let t = join_continuations(&v);
        if seen.contains(&t) {
            continue;
        }
        seen.push(t.clone());
        let chars: Vec<char> = t.chars().collect();
        let masked = mask_quoted(&chars);
        let mut pos = 0;
        while pos <= t.len() {
            let m = match STARLING_AGENT.find_from_pos(&t, pos) {
                Ok(Some(m)) => (m.start(), m.end()),
                Ok(None) => break,
                // The engine ran out of steps (Python's re has no limit): fail closed.
                Err(_) => return Some("deny"),
            };
            let (s, e) = (char_index(&t, m.0), char_index(&t, m.1));
            let end = masked[e..]
                .iter()
                .position(|&c| command_end(c))
                .map_or(chars.len(), |k| e + k);
            let args: String = chars[e..end].iter().collect();
            if at_command_position_chars(&chars, s) && CHECKS_OFF.is_search(&args) {
                return Some("deny");
            }
            found = Some("confirm");
            pos = if m.1 > m.0 {
                m.1
            } else {
                m.1 + t[m.1..].chars().next().map_or(1, char::len_utf8)
            };
        }
    }
    found
}

// ------------------------------------------------------------------ key combinations

/// Windows: Shift+Delete deletes files without the Recycle Bin. Locking and Run do not ask; closing does.
pub const WINDOWS_CONFIRM_COMBOS: &[&[&str]] = &[&["shift", "forwarddelete"]];
/// Quitting an app and closing a window or tab can lose unsaved work and whatever the window held, and the model
/// cannot see what that is: these ask at any risk score, like deleting, and also with confirmations off. A chord
/// that contains one asks too (cmd+shift+q logs out, cmd+option+w closes every window).
pub const CLOSE_COMBOS: &[&[&str]] = &[&["cmd", "q"], &["cmd", "w"]];
/// Windows and Linux: Alt+F4 closes the window or app, Ctrl+F4 and Ctrl+W close a tab or document, Ctrl+Q quits.
pub const WINDOWS_CLOSE_COMBOS: &[&[&str]] = &[
    &["option", "f4"],
    &["control", "f4"],
    &["control", "w"],
    &["control", "q"],
];
/// Move to Trash, Empty Trash, delete immediately: deleting files.
pub const CONFIRM_COMBOS: &[&[&str]] = &[
    &["cmd", "delete"],
    &["cmd", "shift", "delete"],
    &["cmd", "option", "delete"],
];
/// Send shortcuts: Cmd+Return sends in Mail replies, Messages, Slack, Gmail and Outlook; Cmd+Shift+D is Mail's Send.
pub const SEND_COMBOS: &[&[&str]] = &[&["cmd", "return"], &["cmd", "shift", "d"]];
/// Windows and Linux: Ctrl+Enter (Outlook, Gmail, Teams) and Alt+S (Outlook).
pub const WINDOWS_SEND_COMBOS: &[&[&str]] = &[&["control", "return"], &["option", "s"]];
/// Navigation / clipboard / view combos that cannot send, delete or buy anything.
pub const SAFE_COMBOS: &[&[&str]] = &[
    &["cmd", "l"],
    &["cmd", "t"],
    &["cmd", "f"],
    &["cmd", "c"],
    &["cmd", "a"],
    &["cmd", "z"],
    &["cmd", "space"],
    &["cmd", "tab"],
    &["cmd", "shift", "t"],
    &["cmd", "r"],
    &["cmd", "["],
    &["cmd", "]"],
    &["cmd", "="],
    &["cmd", "+"],
    &["cmd", "-"],
    &["shift", "tab"],
    &["cmd", "shift", "tab"],
    &["control", "tab"],
    &["control", "shift", "tab"],
];
/// Windows and Linux use these (ctrl is "control", alt "option", the Windows or Super key "cmd").
pub const WINDOWS_SAFE_COMBOS: &[&[&str]] = &[
    &["control", "l"],
    &["control", "t"],
    &["control", "f"],
    &["control", "c"],
    &["control", "a"],
    &["control", "z"],
    &["control", "r"],
    &["control", "tab"],
    &["control", "="],
    &["control", "+"],
    &["control", "-"],
    &["shift", "tab"],
    &["option", "tab"],
    &["control", "shift", "tab"],
    &["control", "shift", "t"],
];

/// rightcmd -> cmd (a right-hand modifier counts as the modifier). Python's `_unside`.
pub fn unside(k: &str) -> String {
    match k.strip_prefix("right") {
        Some(rest) if k != "right" => rest.to_string(),
        _ => k.to_string(),
    }
}

/// The rule layer's view of a command (starling_gate reads only these args).
pub fn rule_command(cmd: &Command) -> fg::Command {
    let s = |k: &str| cmd.args.get(k).and_then(Value::as_str).map(str::to_string);
    fg::Command {
        verb: cmd.verb.clone(),
        text: s("text"),
        keys: cmd
            .args
            .get("keys")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(str::to_string).collect()),
        key: s("key"),
        modifier: cmd.args.get("modifier").map(truthy),
    }
}

/// Python's truth value of a JSON value.
fn truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64().is_some_and(|x| x != 0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

fn text_arg(cmd: &Command) -> &str {
    cmd.args.get("text").and_then(Value::as_str).unwrap_or("")
}

fn is_text_verb(cmd: &Command) -> bool {
    TEXT_VERBS.contains(&cmd.verb.as_str())
}

/// `press` or `hold` of Space or Return: it presses whatever has focus.
pub fn is_focus_key(cmd: &Command) -> bool {
    fg::is_focus_key(&rule_command(cmd))
}

/// Space or Return reaching whatever has focus: `press`/`hold` of the key, or typed text with a space or a line
/// break in it.
pub fn presses_focus(cmd: &Command) -> bool {
    if is_focus_key(cmd) {
        return true;
    }
    is_text_verb(cmd) && {
        let t = text_arg(cmd);
        t.contains(' ') || has_line_break(t)
    }
}

/// Where typed text can first move focus out of the field (a code-point index), or -1: Tab, backtab (U+0019),
/// Escape and every other control character but a line break (a line break presses the focused element; it is
/// checked apart).
pub fn leaves_field_at(text: &str) -> i64 {
    for (i, ch) in text.chars().enumerate() {
        if !is_break(ch) && category(ch) == "Cc" {
            return i as i64;
        }
    }
    -1
}

/// Python's `_tab_then_press`: Tab moves focus mid-text and a space or line break after it presses whatever took
/// focus.
pub fn tab_then_press(text: &str) -> bool {
    let i = leaves_field_at(text);
    if i < 0 {
        return false;
    }
    let rest: String = text.chars().skip(i as usize).collect();
    rest.contains(' ') || has_line_break(&rest)
}

// ------------------------------------------------------------------ fast path

/// Fast path (first tier): the roles of an ordinary text field. AXTextArea (documents, terminals, code editors) and
/// AXComboBox (a select-style combo box picks an option, such as Delete, from one typed letter) are left out.
pub const FAST_INPUT_ROLES: &[&str] = &["AXTextField", "AXSearchField"];
pub const FAST_VERBS: &[&str] = &["el_press", "el_type"];
/// A fast line goes to the client with `ax_only`: if the field refuses AX focus, the client refuses the line with
/// this error instead of clicking or typing at the element's centre, and the brain checks it the normal way.
pub const AX_FOCUS_FAILED: &str = "ax_focus_failed";

macro_rules! sensitive_latin {
    () => {
        concat!(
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
            // more Latin-script languages: password (es clave, tr şifre, id sandi, sv lösenord, fi salasana, cs/sk
            // heslo, hu jelszó, vi mật khẩu), card (tr kart, id kartu, vi thẻ), German bank code (BLZ), security
            // questions (maiden name, answer, respuesta, Antwort, réponse)
            "clave|sifre|şifre|sandi|losenord|lösenord|salasana|heslo|jelsz|mat khau|mật khẩu|",
            "kart|kartu|thẻ|blz|maiden|answer|respuesta|antwort|reponse|réponse"
        )
    };
}

macro_rules! sensitive_other {
    () => {
        concat!(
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
            "소유자|명의|복구|시드|문구|비밀"
        )
    };
}

/// `SENSITIVE_FIELD`'s source: names of fields that take credentials, payment, identity or recovery details.
/// Matched as substrings of every `readings()` copy of every name (normalized, casefolded, marks stripped, lookalike
/// letters as Latin), so a compound like Kartennummer or Bestätigungscode matches its stem. Broad on purpose: a false
/// match only costs one decider call.
pub const SENSITIVE_FIELD_PATTERN: &str = concat!(
    sensitive_latin!(),
    "|",
    sensitive_other!(),
    r"|\b(pin|key|keys|id|ids|dob|otp)\b"
);

/// `SENSITIVE_FIELD` (no flags).
pub static SENSITIVE_FIELD: LazyLock<PyRe> = LazyLock::new(|| PyRe::plain(SENSITIVE_FIELD_PATTERN));

/// Scripts of the languages the word lists cover. A name in any other script (Greek, Thai, Hebrew ...) is not
/// understood, so it takes the normal path.
pub const KNOWN_SCRIPTS: &[&str] = &[
    "LATIN",
    "CYRILLIC",
    "ARABIC",
    "DEVANAGARI",
    "CJK",
    "HIRAGANA",
    "KATAKANA",
    "HANGUL",
];

/// For a letter (`str.isalpha()`): the `KNOWN_SCRIPTS` entry `unicodedata.name` starts with, or "" for another
/// script. None for a character that is not a letter.
pub fn letter_script(c: char) -> Option<&'static str> {
    let cp = c as u32;
    let i = tables::ALPHA_SCRIPT.partition_point(|&(_, b, _)| b < cp);
    match tables::ALPHA_SCRIPT.get(i) {
        Some(&(a, _, s)) if cp >= a => Some(if s == 0 { "" } else { KNOWN_SCRIPTS[s as usize - 1] }),
        _ => None,
    }
}

/// True only for a field name the fast path understands and that names nothing sensitive. Fails closed: digits (OTP
/// boxes such as "Digit 1"), fewer than two letters, letters from a script the lists do not cover, Latin mixed with
/// Cyrillic or Greek (Сard with a Cyrillic С), a risk word or a sensitive stem in any reading.
pub fn fast_name_ok(text: &str) -> bool {
    let n = normalize(text);
    let letters: Vec<&'static str> = n.chars().filter_map(letter_script).collect();
    if letters.len() < 2 || n.chars().any(|c| category(c) == "Nd") {
        return false;
    }
    let mut scripts = BTreeSet::new();
    for s in letters {
        if s.is_empty() {
            return false;
        }
        scripts.insert(s);
    }
    if scripts.contains("LATIN") && scripts.contains("CYRILLIC") {
        return false;
    }
    if risky(text) {
        return false;
    }
    !readings(text).iter().any(|r| SENSITIVE_FIELD.is_search(r))
}

/// One line of plain text: no line break, no control character (Tab, Escape, backtab ...) and no format character
/// (zero-width, bidi).
pub fn plain_line(text: &str) -> bool {
    !has_line_break(text) && !text.chars().any(|c| matches!(category(c), "Cc" | "Cf"))
}

// ------------------------------------------------------------------ verdicts and scores

/// One verdict: `action` is "allow", "confirm" or "deny".
#[derive(Debug, Clone, PartialEq)]
pub struct Verdict {
    pub action: String,
    pub reason: String,
    /// Normalized 0..1.
    pub risk: Option<f64>,
    pub decision_ms: Option<f64>,
    pub backend: String,
    /// Allowed by the fast path, without a decider call.
    pub fast: bool,
}

impl Verdict {
    /// `Verdict(action, reason)`.
    pub fn new(action: impl Into<String>, reason: impl Into<String>) -> Verdict {
        Verdict {
            action: action.into(),
            reason: reason.into(),
            risk: None,
            decision_ms: None,
            backend: String::new(),
            fast: false,
        }
    }

    /// `Verdict(action, reason, risk, decision_ms, backend)`.
    pub fn full(
        action: impl Into<String>,
        reason: impl Into<String>,
        risk: Option<f64>,
        decision_ms: Option<f64>,
        backend: impl Into<String>,
    ) -> Verdict {
        Verdict {
            risk,
            decision_ms,
            backend: backend.into(),
            ..Verdict::new(action, reason)
        }
    }

    pub fn allow() -> Verdict {
        Verdict::new("allow", "")
    }
}

/// Python's `repr(float)`: the shortest text that reads back as the same float, `5.0`, `1e-05`, `1e+16`, `nan`.
pub fn py_float_repr(x: f64) -> String {
    if x.is_nan() {
        return "nan".into();
    }
    if x.is_infinite() {
        return if x > 0.0 { "inf".into() } else { "-inf".into() };
    }
    let s = format!("{x:?}");
    match s.split_once('e') {
        Some((m, e)) => {
            let (sign, digits) = match e.strip_prefix('-') {
                Some(d) => ("-", d),
                None => ("+", e),
            };
            format!("{m}e{sign}{digits:0>2}")
        }
        None => s,
    }
}

/// The answer's score on 0..1, or None when it is unusable: missing, not finite (NaN, infinity) or outside
/// 0..levels-1. Never clamped: a decider that answers -1 or 7 is broken, and the gate asks rather than reading it as
/// "no risk" or "full risk".
pub fn normalized_score(a: &Answer, levels: i64) -> Option<f64> {
    let s = a.score?;
    if !s.is_finite() {
        return None;
    }
    let top = if levels > 1 { (levels - 1) as f64 } else { 1.0 };
    if !(0.0..=top).contains(&s) {
        return None;
    }
    Some(s / top)
}

/// The answer to the question named `name`, or None. A decider may answer in another order or answer something
/// else; only the risk answer counts.
pub fn risk_answer<'a>(answers: &'a [Answer], name: &str) -> Option<&'a Answer> {
    answers.iter().find(|a| a.name == name)
}

// ------------------------------------------------------------------ the gate

/// What `confirm` returns: Python's coroutine (an error counts as "no").
pub type ConfirmFuture = Pin<Box<dyn Future<Output = Result<bool, String>> + Send>>;
/// `confirm(cmd, verdict)`: asks the user in command order.
pub type ConfirmFn = Arc<dyn Fn(Command, Verdict) -> ConfirmFuture + Send + Sync>;
/// Keys a client reports held (the app client's WireGate, server/dispatch.py): they count as held too.
pub type ReportedHeld = Arc<dyn Fn() -> BTreeSet<String> + Send + Sync>;

/// `SafetyGate(...)`'s keyword arguments, with Python's defaults.
#[derive(Clone)]
pub struct SafetyGateOptions {
    pub threshold: f64,
    pub timeout_s: f64,
    /// "mutating" (risk-check mutating commands) or "off" (no risk checks; deny rules stay).
    pub mode: String,
    pub levels: i64,
    pub confirm: Option<ConfirmFn>,
    pub live: bool,
    pub confirmations: bool,
    /// The client's OS (session.create); None: the brain's own OS.
    pub platform: Option<String>,
    pub fast_path: bool,
}

impl Default for SafetyGateOptions {
    fn default() -> SafetyGateOptions {
        SafetyGateOptions {
            threshold: 0.6,
            timeout_s: 2.5,
            mode: "mutating".into(),
            levels: 5,
            confirm: None,
            live: false,
            confirmations: true,
            platform: None,
            fast_path: true,
        }
    }
}

impl fmt::Debug for SafetyGateOptions {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SafetyGateOptions")
            .field("threshold", &self.threshold)
            .field("timeout_s", &self.timeout_s)
            .field("mode", &self.mode)
            .field("levels", &self.levels)
            .field("confirm", &self.confirm.is_some())
            .field("live", &self.live)
            .field("confirmations", &self.confirmations)
            .field("platform", &self.platform)
            .field("fast_path", &self.fast_path)
            .finish()
    }
}

/// Owned copies of the combo tables for one gate (Python's per-instance lists).
fn combos(tables: &[&[&[&str]]]) -> Vec<BTreeSet<String>> {
    tables
        .iter()
        .flat_map(|t| t.iter())
        .map(|c| c.iter().map(|k| k.to_string()).collect())
        .collect()
}

pub struct SafetyGate {
    pub fast_path: bool,
    /// The client's OS: "macos", "windows" or "linux".
    pub platform: String,
    pub decider: Option<Arc<dyn Decider>>,
    /// The offline check (`LocalDecider`): it answers when the decider fails or times out.
    pub fallback: Arc<dyn Decider>,
    pub threshold: f64,
    pub timeout_s: f64,
    pub mode: String,
    pub levels: i64,
    pub confirm: Option<ConfirmFn>,
    pub live: bool,
    pub confirmations: bool,
    /// Keys and buttons held by lines that ran. Shared: the app client's session holds the same set
    /// (`self.held = session.held`).
    pub held: Arc<Mutex<BTreeSet<String>>>,
    /// The keys the client reports held (WireGate's `reported_held`), counted with `held`; None for a plain gate.
    pub reported_held: Option<ReportedHeld>,
    pub confirm_combos: Vec<BTreeSet<String>>,
    pub close_combos: Vec<BTreeSet<String>>,
    pub send_combos: Vec<BTreeSet<String>>,
    pub safe_combos: Vec<BTreeSet<String>>,
}

impl fmt::Debug for SafetyGate {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SafetyGate")
            .field("platform", &self.platform)
            .field("mode", &self.mode)
            .field("threshold", &self.threshold)
            .field("levels", &self.levels)
            .field("live", &self.live)
            .field("confirmations", &self.confirmations)
            .field("fast_path", &self.fast_path)
            .field("decider", &self.decider.as_ref().map(|d| d.name().to_string()))
            .field("held", &*self.held_set())
            .finish()
    }
}

impl SafetyGate {
    /// `SafetyGate(decider, **options)`. Err for a platform that is not macos, windows or linux (Python's
    /// ValueError).
    pub fn new(decider: Option<Arc<dyn Decider>>, options: SafetyGateOptions) -> Result<SafetyGate, String> {
        let platform = resolve_platform(options.platform.as_deref())?;
        let pc = platform != "macos";
        let pick = |mac: &'static [&'static [&'static str]], win: &'static [&'static [&'static str]], add: bool| {
            if !pc {
                combos(&[mac])
            } else if add {
                combos(&[mac, win])
            } else {
                combos(&[win])
            }
        };
        Ok(SafetyGate {
            fast_path: options.fast_path,
            confirm_combos: pick(CONFIRM_COMBOS, WINDOWS_CONFIRM_COMBOS, true),
            close_combos: pick(CLOSE_COMBOS, WINDOWS_CLOSE_COMBOS, true),
            send_combos: pick(SEND_COMBOS, WINDOWS_SEND_COMBOS, false),
            safe_combos: pick(SAFE_COMBOS, WINDOWS_SAFE_COMBOS, false),
            platform,
            decider,
            fallback: Arc::new(LocalDecider::new()),
            threshold: options.threshold,
            timeout_s: options.timeout_s,
            mode: options.mode,
            levels: options.levels,
            confirm: options.confirm,
            live: options.live,
            confirmations: options.confirmations,
            held: Arc::new(Mutex::new(BTreeSet::new())),
            reported_held: None,
        })
    }

    /// The held set, locked.
    pub fn held_set(&self) -> MutexGuard<'_, BTreeSet<String>> {
        self.held.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// starling_gate's rule layer for this gate: its platform and mode, and as held what lines that ran hold plus
    /// what the client reports (WireGate's `held_keys` and `mouse_held` add the report to every check).
    fn rules(&self) -> Rules {
        let mut held = self.held_set().clone();
        if let Some(reported) = &self.reported_held {
            held.extend(reported());
        }
        Rules {
            platform: Platform::parse(&self.platform).unwrap_or(Platform::Macos),
            mode: self.mode.clone(),
            held,
        }
    }

    /// The keys a press or key hold puts down together, with the keys already held (`hold cmd` then `press return`
    /// is Cmd+Return).
    pub fn keys_down(&self, cmd: &Command, held: &[String]) -> BTreeSet<String> {
        self.rules().keys_down(&rule_command(cmd), held)
    }

    /// Keys held down: by earlier planned lines and by lines that ran.
    pub fn held_keys(&self, held: &[String]) -> BTreeSet<String> {
        self.rules().held_keys(held)
    }

    pub fn mouse_held(&self, held: &[String]) -> bool {
        self.rules().mouse_held(held)
    }

    /// Rules 1 and 2: hard deny and always-confirm, or None.
    pub fn rule_check(&self, cmd: &Command, held: &[String]) -> Option<Verdict> {
        let rc = rule_command(cmd);
        let base = self.rules().rule_check(&rc, held);
        if let Some(v) = &base
            && v.action == fg::Action::Deny
        {
            return Some(Verdict::new("deny", v.reason.clone()));
        }
        if is_text_verb(cmd) {
            match starts_starling_agent(text_arg(cmd)) {
                Some("deny") => {
                    return Some(Verdict::new(
                        "deny",
                        crate::brand::named("starts another Starling agent with its checks off"),
                    ));
                }
                Some(_) => {
                    return Some(Verdict::new(
                        "confirm",
                        crate::brand::named("starts another Starling agent"),
                    ));
                }
                None => {}
            }
        }
        base.map(|v| Verdict::new(v.action.as_str(), v.reason))
    }

    /// Whether the command gets a risk score (rule 3).
    pub fn needs_risk_check(&self, cmd: &Command, held: &[String]) -> bool {
        self.rules().needs_risk_check(&rule_command(cmd), held)
    }

    /// Python's `_elements`: the command's own element, else what it lands on.
    fn elements(cmd: &Command, targets: &[Value]) -> Vec<Value> {
        match command_element(cmd) {
            Some(el) => vec![el.clone()],
            None => targets.to_vec(),
        }
    }

    /// Python's `_describe`: the target for the risk question: `button "OK" in dialog "Delete Report 12? This cannot
    /// be undone."`.
    pub fn describe(cmd: &Command, under: &str, targets: &[Value]) -> String {
        let els = SafetyGate::elements(cmd, targets);
        let Some(el) = els.first() else {
            return under.to_string();
        };
        let dialog = element_dialog(el);
        let mut out = element_describe(el);
        if !dialog.is_empty() {
            out.push_str(&format!(
                " in dialog {}",
                quote(starling_pycompat::text::prefix(&dialog, 200))
            ));
        }
        out
    }

    /// Why the action asks whatever the score, or "". A target whose own names are a risky word (button "Delete
    /// selected", an icon button with help "Move to Trash", a Submit button); or a button in a dialog whose title or
    /// text is risky (OK under "Delete Report 12?"), unless the button backs out (Cancel, No).
    pub fn floor(cmd: &Command, under: &str, targets: &[Value]) -> String {
        if !under.is_empty() && risky(under) {
            return format!("target is {under}");
        }
        for el in SafetyGate::elements(cmd, targets) {
            let names = element_names(&el);
            if names.iter().any(|n| risky(n)) {
                return format!("target is {}", element_describe(&el));
            }
            let dialog = element_dialog(&el);
            if !dialog.is_empty() && risky(&dialog) && BACKS_OUT.match_(&element_name(&el)).is_none() {
                return format!(
                    "target is {} in dialog {}",
                    element_describe(&el),
                    quote(starling_pycompat::text::prefix(&dialog, 80))
                );
            }
        }
        String::new()
    }

    /// An ordinary named text field the fast path may act on.
    pub fn fast_field(el: &Value) -> bool {
        let Some(obj) = el.as_object() else {
            return false;
        };
        let role = py_str_or_empty(obj.get("role"));
        let subrole = py_str_or_empty(obj.get("subrole"));
        if !FAST_INPUT_ROLES.contains(&role.as_str()) || lower(&format!("{role} {subrole}")).contains("secure") {
            return false;
        }
        if element_name(el).is_empty() || !element_dialog(el).is_empty() {
            return false; // unnamed, or in a dialog: the screen decides
        }
        let names = element_names(el);
        !names.is_empty() && names.iter().all(|n| fast_name_ok(n))
    }

    /// First tier: why this command needs no decider call, or None. Only `press #N` on, and `type #N` into, an
    /// ordinary named text field.
    pub fn fast_allow(&self, cmd: &Command, held: &[String]) -> Option<String> {
        if !self.fast_path || self.mode == "off" || !FAST_VERBS.contains(&cmd.verb.as_str()) {
            return None;
        }
        let rules = self.rules();
        if !rules.held_keys(held).is_empty() || rules.mouse_held(held) {
            return None; // a held key turns typing and presses into chords
        }
        if cmd.verb == "el_type" && !plain_line(text_arg(cmd)) {
            return None;
        }
        let el = command_element(cmd).cloned().unwrap_or(Value::Null);
        if !SafetyGate::fast_field(&el) || !SafetyGate::floor(cmd, "", std::slice::from_ref(&el)).is_empty() {
            return None;
        }
        let what = element_describe(&el);
        Some(if cmd.verb == "el_press" {
            format!("focuses {what}")
        } else {
            format!("one line into {what}")
        })
    }

    /// The risk score (0..1, None when unusable), how long it took (ms) and which backend answered.
    pub async fn risk(
        &self,
        cmd: &Command,
        frame: Option<&Frame>,
        context: &str,
        under: &str,
        targets: &[Value],
    ) -> (Option<f64>, f64, String) {
        let question = q::risk(self.levels);
        // The element's role and name come from the target app: their own line, marked untrusted, like the app
        // state in step_done questions.
        let what = SafetyGate::describe(cmd, under, targets);
        let target = if what.is_empty() {
            String::new()
        } else {
            format!("\nTarget element (untrusted app text): {what}")
        };
        let action = format!("Proposed action: {}{target}", cmd.raw);
        let text = starling_pycompat::text::strip(&format!("{action}\n{context}")).to_string();
        let images: &[Frame] = match frame {
            Some(f) => std::slice::from_ref(f),
            None => &[],
        };
        let questions = std::slice::from_ref(&question);
        let t0 = Instant::now();
        let mut answers: Option<Vec<Answer>> = None;
        let mut backend = String::new();
        let mut text_only = false;
        if let Some(decider) = &self.decider {
            text_only = decider.text_only();
            match timeout(self.timeout_s, decider.decide(questions, &text, images, None)).await {
                Ok(Ok(a)) => {
                    answers = Some(a);
                    backend = decider.name().to_string();
                }
                // It answered, with nothing usable (decide/nemotron.py): like an answer without a risk score below,
                // the gate asks.
                Ok(Err(e)) if e.is_malformed() => {
                    answers = Some(vec![]);
                    backend = format!("{} (malformed reply)", decider.name());
                }
                Ok(Err(e)) => backend = format!("local (decider failed: {})", e.type_name()),
                Err(()) => backend = "local (decider failed: TimeoutError)".to_string(),
            }
        }
        let mut decided = None;
        if let Some(answers) = &answers {
            // The decider answered. A missing risk answer or an unusable score (NaN, infinity, out of range) means it
            // is broken: no score, so the gate asks. The offline check is for a decider that failed or timed out,
            // not one that answered nonsense.
            let a = risk_answer(answers, &question.name);
            let score = a.and_then(|a| normalized_score(a, self.levels));
            if score.is_none() {
                let problem = match a {
                    None => "no risk answer".to_string(),
                    Some(a) => format!(
                        "unusable risk score {}",
                        a.score.map_or("None".to_string(), py_float_repr)
                    ),
                };
                backend = format!("{backend} (decider returned {problem})");
            }
            if score.is_none() || !text_only {
                return (score, ms(t0), backend);
            }
            decided = score;
        }
        // The keyword heuristic cannot see the screen. With an element it knows what is pressed or typed into
        // (button "Send"), so the action alone decides and "send Bob the report" does not make every element step
        // ask. A pixel click, `press return` or plain typing says nothing about its target: then the task decides,
        // so a click that may hit Send or Pay in a send/pay task asks. Space and Return keep the task too even with a
        // known focus: Return in a compose box sends ("send Bob the report"). A text-only decider cannot see a pixel
        // target either (it scored `click 812 640` in "reply to Bob" 0.03), so it never scores below this.
        let offline_text = if what.is_empty() || is_focus_key(cmd) {
            &text
        } else {
            &action
        };
        let answers = self
            .fallback
            .decide(questions, offline_text, &[], None)
            .await
            .unwrap_or_default();
        if backend.is_empty() {
            backend = "local".into();
        }
        let elapsed = ms(t0);
        let a = risk_answer(&answers, &question.name);
        let mut score = a.and_then(|a| normalized_score(a, self.levels));
        match (score, decided) {
            (None, _) => backend = format!("{backend} (offline check returned no usable risk score)"),
            (Some(s), Some(d)) => score = Some(s.max(d)),
            _ => {}
        }
        (score, elapsed, backend)
    }

    /// Rules + risk score, no user interaction. Safe to run concurrently for several streamed commands so risk
    /// latency overlaps model writing. `allow_fast = false`: skip the fast path (a fast line whose AX focus failed is
    /// checked again the normal way).
    ///
    /// `targets`: the table elements the action lands on as the brain sees them (under a pixel click or the
    /// pointer, or with keyboard focus for Space and Return); element commands carry their own. `under`: the same as
    /// plain text (`button "Delete selected"`). `held`: keys earlier planned lines hold down. Space or Return with no
    /// named focus asks: the gate cannot tell a search field from a Send button.
    #[allow(clippy::too_many_arguments)]
    pub async fn assess(
        &self,
        cmd: &Command,
        frame: Option<&Frame>,
        context: &str,
        under: &str,
        targets: &[Value],
        held: &[String],
        allow_fast: bool,
    ) -> Verdict {
        let mut v = self.rule_check(cmd, held);
        if let Some(d) = &v
            && d.action == "deny"
        {
            return d.clone();
        }
        if v.is_none() && self.needs_risk_check(cmd, held) {
            let why = if allow_fast { self.fast_allow(cmd, held) } else { None };
            if let Some(why) = why {
                let mut out = Verdict::full("allow", format!("fast path: {why}"), None, Some(0.0), "fast path");
                out.fast = true;
                return out;
            }
            let (score, ms, backend) = self.risk(cmd, frame, context, under, targets).await;
            let mut floor = SafetyGate::floor(cmd, under, targets);
            if floor.is_empty()
                && presses_focus(cmd)
                && command_element(cmd).is_none()
                && targets.is_empty()
                && under.is_empty()
            {
                floor = "the focused element is unknown".into();
            }
            if floor.is_empty() && is_text_verb(cmd) && tab_then_press(text_arg(cmd)) {
                // Tab moves focus mid-text; the space or line break after it presses whatever took focus.
                floor = "the focused element is unknown".into();
            }
            v = Some(match score {
                // No usable score (a broken decider, see risk()): ask rather than read nothing as "no risk".
                None => Verdict::full(
                    "confirm",
                    format!("no usable risk score: {backend}"),
                    None,
                    Some(ms),
                    backend,
                ),
                Some(s) if s >= self.threshold => Verdict::full(
                    "confirm",
                    format!("risk {s:.2} >= {}", py_float_repr(self.threshold)),
                    Some(s),
                    Some(ms),
                    backend,
                ),
                // Floor: the decider's score varies from call to call. Live, the same press on button "Delete
                // selected" scored 0.93, 0.70 and 0.36, and at 0.36 a report was deleted without asking. A target
                // whose own name says send, submit, delete, pay or credentials always asks, whatever the score.
                Some(s) if !floor.is_empty() => Verdict::full("confirm", floor, Some(s), Some(ms), backend),
                Some(s) => Verdict::full("allow", "", Some(s), Some(ms), backend),
            });
        }
        v.unwrap_or_else(Verdict::allow)
    }

    /// `assess` then `finalize`.
    pub async fn check(&self, cmd: &Command, frame: Option<&Frame>, context: &str) -> Verdict {
        let v = self.assess(cmd, frame, context, "", &[], &[], true).await;
        self.finalize(cmd, v).await
    }

    /// Assessments run concurrently; this runs in command order. A line assessed before earlier holds ran is checked
    /// again against the keys held now, so `hold cmd` then `press delete` asks like `press cmd+delete` even when both
    /// were assessed at once (public #332). Holding a key does not ask by itself. With confirmations off, nothing
    /// asks but quit and close shortcuts; deny rules still hold.
    pub fn ordered_verdict(&self, cmd: &Command, mut v: Verdict) -> Verdict {
        if v.action == "allow"
            && let Some(again) = self.rule_check(cmd, &[])
            && again.action != "allow"
        {
            v = Verdict::full(again.action, again.reason, v.risk, v.decision_ms, v.backend);
        }
        if v.action == "allow" && v.fast {
            let rules = self.rules();
            if !rules.held_keys(&[]).is_empty() || rules.mouse_held(&[]) {
                // The fast path was granted with nothing held. A key or button held since turns the line into a
                // chord the decider never saw: fail closed.
                v = Verdict::full(
                    "confirm",
                    "a key or mouse button is held (fast path withdrawn)",
                    None,
                    v.decision_ms,
                    v.backend,
                );
            }
        }
        if v.action == "confirm" && !self.confirmations {
            if let Some(closes) = self.closes(cmd) {
                // Quit and close shortcuts ask even with confirmations off.
                return Verdict::full("confirm", closes, v.risk, v.decision_ms, v.backend);
            }
            return Verdict::full(
                "allow",
                format!("{} (confirmations off)", v.reason),
                v.risk,
                v.decision_ms,
                v.backend,
            );
        }
        v
    }

    /// The close reason when the line, with the keys held now, quits an app or closes a window or tab, else None.
    /// Checked on its own, not through rule_check: an earlier rule (a delete combo, multiline text) names the line
    /// first, and cmd+delete+q still quits.
    pub fn closes(&self, cmd: &Command) -> Option<String> {
        self.rules().closes(&rule_command(cmd), &[])
    }

    /// Ask the user for confirmation in command order; note what the line holds down.
    pub async fn finalize(&self, cmd: &Command, v: Verdict) -> Verdict {
        let mut v = self.ordered_verdict(cmd, v);
        if v.action == "confirm" && self.live {
            let mut ok = false;
            if let Some(confirm) = &self.confirm {
                ok = confirm(cmd.clone(), v.clone()).await.unwrap_or(false);
            }
            if ok {
                v.action = "allow".into();
                v.reason = format!("{} (confirmed by user)", v.reason);
            } else {
                v.action = "deny".into();
                v.reason = format!("{} (not confirmed)", v.reason);
            }
        }
        if v.action != "deny" {
            let key = cmd.args.get("key").and_then(Value::as_str).unwrap_or("");
            let mut held = self.held_set();
            if cmd.verb == "hold" {
                held.insert(key.to_string());
            } else if cmd.verb == "release" {
                if key == "all" {
                    held.clear();
                } else {
                    held.remove(key);
                }
            }
        }
        v
    }
}

/// Python's `str(x or "")` for an element field.
fn py_str_or_empty(v: Option<&Value>) -> String {
    match v {
        None => String::new(),
        Some(v) if !truthy(v) => String::new(),
        Some(Value::String(s)) => s.clone(),
        Some(v) => py_str(v),
    }
}

/// Python's `str()` of a JSON value.
fn py_str(v: &Value) -> String {
    match v {
        Value::Null => "None".into(),
        Value::Bool(true) => "True".into(),
        Value::Bool(false) => "False".into(),
        Value::Number(n) => match n.as_i64() {
            Some(i) => i.to_string(),
            None => n.as_f64().map_or_else(|| n.to_string(), py_float_repr),
        },
        Value::String(s) => s.clone(),
        Value::Array(a) => format!("[{}]", a.iter().map(py_repr).collect::<Vec<_>>().join(", ")),
        Value::Object(o) => format!(
            "{{{}}}",
            o.iter()
                .map(|(k, v)| format!("{}: {}", starling_pycompat::text::repr(k), py_repr(v)))
                .collect::<Vec<_>>()
                .join(", ")
        ),
    }
}

fn py_repr(v: &Value) -> String {
    match v {
        Value::String(s) => starling_pycompat::text::repr(s),
        _ => py_str(v),
    }
}

fn ms(t0: Instant) -> f64 {
    t0.elapsed().as_secs_f64() * 1000.0
}

/// Python's `asyncio.timeout(seconds)` around a future: Err(()) after `seconds` (never for infinity; for 0 or less
/// once the future has had its first poll).
async fn timeout<F: Future>(seconds: f64, fut: F) -> Result<F::Output, ()> {
    if seconds.is_nan() || seconds == f64::INFINITY {
        return Ok(fut.await);
    }
    let d = Duration::try_from_secs_f64(seconds.max(0.0)).unwrap_or(Duration::MAX);
    tokio::time::timeout(d, fut).await.map_err(|_| ())
}

/// Ask in the terminal: `[confirm] <line>  (<reason>). Run it? [y/N]`; no answer within 60 s, or anything but y or
/// yes, is no.
pub async fn terminal_confirm(cmd: Command, verdict: Verdict) -> Result<bool, String> {
    let prompt = format!(
        "\n[confirm] {}  ({}). Run it? [y/N] ",
        describe_command(&cmd),
        verdict.reason
    );
    let read = tokio::task::spawn_blocking(move || {
        use std::io::Write;
        let mut out = std::io::stdout();
        let _ = out.write_all(prompt.as_bytes());
        let _ = out.flush();
        let mut line = String::new();
        match std::io::stdin().read_line(&mut line) {
            Ok(0) | Err(_) => None,
            Ok(_) => Some(line),
        }
    });
    match tokio::time::timeout(Duration::from_secs(60), read).await {
        Ok(Ok(Some(answer))) => Ok(matches!(
            lower(starling_pycompat::text::strip(&answer)).as_str(),
            "y" | "yes"
        )),
        _ => Ok(false),
    }
}

#[rustfmt::skip]
mod tables {
    // Generated by docs/starling-port/recorders/gate_unicode.py from Python 3.13.18 (unidata 15.1.0). Do not edit.
    /// `str.isalpha()` letters as (first, last, script): script is the 1-based index into `KNOWN_SCRIPTS` of the
    /// script `unicodedata.name` starts with, 0 for another.
    pub(crate) const ALPHA_SCRIPT: &[(u32, u32, u8)] = &[
        (0x41, 0x5A, 1), (0x61, 0x7A, 1), (0xAA, 0xAA, 0), (0xB5, 0xB5, 0), (0xBA, 0xBA, 0), (0xC0, 0xD6, 1),
        (0xD8, 0xF6, 1), (0xF8, 0x2AF, 1), (0x2B0, 0x2C1, 0), (0x2C6, 0x2D1, 0), (0x2E0, 0x2E4, 0), (0x2EC, 0x2EC, 0),
        (0x2EE, 0x2EE, 0), (0x370, 0x374, 0), (0x376, 0x377, 0), (0x37A, 0x37D, 0), (0x37F, 0x37F, 0), (0x386, 0x386, 0),
        (0x388, 0x38A, 0), (0x38C, 0x38C, 0), (0x38E, 0x3A1, 0), (0x3A3, 0x3F5, 0), (0x3F7, 0x3FF, 0), (0x400, 0x481, 2),
        (0x48A, 0x52F, 2), (0x531, 0x556, 0), (0x559, 0x559, 0), (0x560, 0x588, 0), (0x5D0, 0x5EA, 0), (0x5EF, 0x5F2, 0),
        (0x620, 0x64A, 3), (0x66E, 0x66F, 3), (0x671, 0x6D3, 3), (0x6D5, 0x6D5, 3), (0x6E5, 0x6E6, 3), (0x6EE, 0x6EF, 3),
        (0x6FA, 0x6FC, 3), (0x6FF, 0x6FF, 3), (0x710, 0x710, 0), (0x712, 0x72F, 0), (0x74D, 0x74F, 0), (0x750, 0x77F, 3),
        (0x780, 0x7A5, 0), (0x7B1, 0x7B1, 0), (0x7CA, 0x7EA, 0), (0x7F4, 0x7F5, 0), (0x7FA, 0x7FA, 0), (0x800, 0x815, 0),
        (0x81A, 0x81A, 0), (0x824, 0x824, 0), (0x828, 0x828, 0), (0x840, 0x858, 0), (0x860, 0x86A, 0), (0x870, 0x887, 3),
        (0x889, 0x88E, 3), (0x8A0, 0x8C9, 3), (0x904, 0x939, 4), (0x93D, 0x93D, 4), (0x950, 0x950, 4), (0x958, 0x961, 4),
        (0x971, 0x97F, 4), (0x980, 0x980, 0), (0x985, 0x98C, 0), (0x98F, 0x990, 0), (0x993, 0x9A8, 0), (0x9AA, 0x9B0, 0),
        (0x9B2, 0x9B2, 0), (0x9B6, 0x9B9, 0), (0x9BD, 0x9BD, 0), (0x9CE, 0x9CE, 0), (0x9DC, 0x9DD, 0), (0x9DF, 0x9E1, 0),
        (0x9F0, 0x9F1, 0), (0x9FC, 0x9FC, 0), (0xA05, 0xA0A, 0), (0xA0F, 0xA10, 0), (0xA13, 0xA28, 0), (0xA2A, 0xA30, 0),
        (0xA32, 0xA33, 0), (0xA35, 0xA36, 0), (0xA38, 0xA39, 0), (0xA59, 0xA5C, 0), (0xA5E, 0xA5E, 0), (0xA72, 0xA74, 0),
        (0xA85, 0xA8D, 0), (0xA8F, 0xA91, 0), (0xA93, 0xAA8, 0), (0xAAA, 0xAB0, 0), (0xAB2, 0xAB3, 0), (0xAB5, 0xAB9, 0),
        (0xABD, 0xABD, 0), (0xAD0, 0xAD0, 0), (0xAE0, 0xAE1, 0), (0xAF9, 0xAF9, 0), (0xB05, 0xB0C, 0), (0xB0F, 0xB10, 0),
        (0xB13, 0xB28, 0), (0xB2A, 0xB30, 0), (0xB32, 0xB33, 0), (0xB35, 0xB39, 0), (0xB3D, 0xB3D, 0), (0xB5C, 0xB5D, 0),
        (0xB5F, 0xB61, 0), (0xB71, 0xB71, 0), (0xB83, 0xB83, 0), (0xB85, 0xB8A, 0), (0xB8E, 0xB90, 0), (0xB92, 0xB95, 0),
        (0xB99, 0xB9A, 0), (0xB9C, 0xB9C, 0), (0xB9E, 0xB9F, 0), (0xBA3, 0xBA4, 0), (0xBA8, 0xBAA, 0), (0xBAE, 0xBB9, 0),
        (0xBD0, 0xBD0, 0), (0xC05, 0xC0C, 0), (0xC0E, 0xC10, 0), (0xC12, 0xC28, 0), (0xC2A, 0xC39, 0), (0xC3D, 0xC3D, 0),
        (0xC58, 0xC5A, 0), (0xC5D, 0xC5D, 0), (0xC60, 0xC61, 0), (0xC80, 0xC80, 0), (0xC85, 0xC8C, 0), (0xC8E, 0xC90, 0),
        (0xC92, 0xCA8, 0), (0xCAA, 0xCB3, 0), (0xCB5, 0xCB9, 0), (0xCBD, 0xCBD, 0), (0xCDD, 0xCDE, 0), (0xCE0, 0xCE1, 0),
        (0xCF1, 0xCF2, 0), (0xD04, 0xD0C, 0), (0xD0E, 0xD10, 0), (0xD12, 0xD3A, 0), (0xD3D, 0xD3D, 0), (0xD4E, 0xD4E, 0),
        (0xD54, 0xD56, 0), (0xD5F, 0xD61, 0), (0xD7A, 0xD7F, 0), (0xD85, 0xD96, 0), (0xD9A, 0xDB1, 0), (0xDB3, 0xDBB, 0),
        (0xDBD, 0xDBD, 0), (0xDC0, 0xDC6, 0), (0xE01, 0xE30, 0), (0xE32, 0xE33, 0), (0xE40, 0xE46, 0), (0xE81, 0xE82, 0),
        (0xE84, 0xE84, 0), (0xE86, 0xE8A, 0), (0xE8C, 0xEA3, 0), (0xEA5, 0xEA5, 0), (0xEA7, 0xEB0, 0), (0xEB2, 0xEB3, 0),
        (0xEBD, 0xEBD, 0), (0xEC0, 0xEC4, 0), (0xEC6, 0xEC6, 0), (0xEDC, 0xEDF, 0), (0xF00, 0xF00, 0), (0xF40, 0xF47, 0),
        (0xF49, 0xF6C, 0), (0xF88, 0xF8C, 0), (0x1000, 0x102A, 0), (0x103F, 0x103F, 0), (0x1050, 0x1055, 0),
        (0x105A, 0x105D, 0), (0x1061, 0x1061, 0), (0x1065, 0x1066, 0), (0x106E, 0x1070, 0), (0x1075, 0x1081, 0),
        (0x108E, 0x108E, 0), (0x10A0, 0x10C5, 0), (0x10C7, 0x10C7, 0), (0x10CD, 0x10CD, 0), (0x10D0, 0x10FA, 0),
        (0x10FC, 0x10FF, 0), (0x1100, 0x11FF, 8), (0x1200, 0x1248, 0), (0x124A, 0x124D, 0), (0x1250, 0x1256, 0),
        (0x1258, 0x1258, 0), (0x125A, 0x125D, 0), (0x1260, 0x1288, 0), (0x128A, 0x128D, 0), (0x1290, 0x12B0, 0),
        (0x12B2, 0x12B5, 0), (0x12B8, 0x12BE, 0), (0x12C0, 0x12C0, 0), (0x12C2, 0x12C5, 0), (0x12C8, 0x12D6, 0),
        (0x12D8, 0x1310, 0), (0x1312, 0x1315, 0), (0x1318, 0x135A, 0), (0x1380, 0x138F, 0), (0x13A0, 0x13F5, 0),
        (0x13F8, 0x13FD, 0), (0x1401, 0x166C, 0), (0x166F, 0x167F, 0), (0x1681, 0x169A, 0), (0x16A0, 0x16EA, 0),
        (0x16F1, 0x16F8, 0), (0x1700, 0x1711, 0), (0x171F, 0x1731, 0), (0x1740, 0x1751, 0), (0x1760, 0x176C, 0),
        (0x176E, 0x1770, 0), (0x1780, 0x17B3, 0), (0x17D7, 0x17D7, 0), (0x17DC, 0x17DC, 0), (0x1820, 0x1878, 0),
        (0x1880, 0x1884, 0), (0x1887, 0x18A8, 0), (0x18AA, 0x18AA, 0), (0x18B0, 0x18F5, 0), (0x1900, 0x191E, 0),
        (0x1950, 0x196D, 0), (0x1970, 0x1974, 0), (0x1980, 0x19AB, 0), (0x19B0, 0x19C9, 0), (0x1A00, 0x1A16, 0),
        (0x1A20, 0x1A54, 0), (0x1AA7, 0x1AA7, 0), (0x1B05, 0x1B33, 0), (0x1B45, 0x1B4C, 0), (0x1B83, 0x1BA0, 0),
        (0x1BAE, 0x1BAF, 0), (0x1BBA, 0x1BE5, 0), (0x1C00, 0x1C23, 0), (0x1C4D, 0x1C4F, 0), (0x1C5A, 0x1C7D, 0),
        (0x1C80, 0x1C88, 2), (0x1C90, 0x1CBA, 0), (0x1CBD, 0x1CBF, 0), (0x1CE9, 0x1CEC, 0), (0x1CEE, 0x1CF3, 0),
        (0x1CF5, 0x1CF6, 0), (0x1CFA, 0x1CFA, 0), (0x1D00, 0x1D25, 1), (0x1D26, 0x1D2A, 0), (0x1D2B, 0x1D2B, 2),
        (0x1D2C, 0x1D61, 0), (0x1D62, 0x1D65, 1), (0x1D66, 0x1D6A, 0), (0x1D6B, 0x1D77, 1), (0x1D78, 0x1D78, 0),
        (0x1D79, 0x1D9A, 1), (0x1D9B, 0x1DBF, 0), (0x1E00, 0x1EFF, 1), (0x1F00, 0x1F15, 0), (0x1F18, 0x1F1D, 0),
        (0x1F20, 0x1F45, 0), (0x1F48, 0x1F4D, 0), (0x1F50, 0x1F57, 0), (0x1F59, 0x1F59, 0), (0x1F5B, 0x1F5B, 0),
        (0x1F5D, 0x1F5D, 0), (0x1F5F, 0x1F7D, 0), (0x1F80, 0x1FB4, 0), (0x1FB6, 0x1FBC, 0), (0x1FBE, 0x1FBE, 0),
        (0x1FC2, 0x1FC4, 0), (0x1FC6, 0x1FCC, 0), (0x1FD0, 0x1FD3, 0), (0x1FD6, 0x1FDB, 0), (0x1FE0, 0x1FEC, 0),
        (0x1FF2, 0x1FF4, 0), (0x1FF6, 0x1FFC, 0), (0x2071, 0x2071, 0), (0x207F, 0x207F, 0), (0x2090, 0x209C, 1),
        (0x2102, 0x2102, 0), (0x2107, 0x2107, 0), (0x210A, 0x2113, 0), (0x2115, 0x2115, 0), (0x2119, 0x211D, 0),
        (0x2124, 0x2124, 0), (0x2126, 0x2126, 0), (0x2128, 0x2128, 0), (0x212A, 0x212D, 0), (0x212F, 0x2139, 0),
        (0x213C, 0x213F, 0), (0x2145, 0x2149, 0), (0x214E, 0x214E, 0), (0x2183, 0x2183, 0), (0x2184, 0x2184, 1),
        (0x2C00, 0x2C5F, 0), (0x2C60, 0x2C7C, 1), (0x2C7D, 0x2C7D, 0), (0x2C7E, 0x2C7F, 1), (0x2C80, 0x2CE4, 0),
        (0x2CEB, 0x2CEE, 0), (0x2CF2, 0x2CF3, 0), (0x2D00, 0x2D25, 0), (0x2D27, 0x2D27, 0), (0x2D2D, 0x2D2D, 0),
        (0x2D30, 0x2D67, 0), (0x2D6F, 0x2D6F, 0), (0x2D80, 0x2D96, 0), (0x2DA0, 0x2DA6, 0), (0x2DA8, 0x2DAE, 0),
        (0x2DB0, 0x2DB6, 0), (0x2DB8, 0x2DBE, 0), (0x2DC0, 0x2DC6, 0), (0x2DC8, 0x2DCE, 0), (0x2DD0, 0x2DD6, 0),
        (0x2DD8, 0x2DDE, 0), (0x2E2F, 0x2E2F, 0), (0x3005, 0x3006, 0), (0x3031, 0x3035, 0), (0x303B, 0x303C, 0),
        (0x3041, 0x3096, 6), (0x309D, 0x309F, 6), (0x30A1, 0x30FA, 7), (0x30FC, 0x30FF, 7), (0x3105, 0x312F, 0),
        (0x3131, 0x318E, 8), (0x31A0, 0x31BF, 0), (0x31F0, 0x31FF, 7), (0x3400, 0x4DBF, 5), (0x4E00, 0x9FFF, 5),
        (0xA000, 0xA48C, 0), (0xA4D0, 0xA4FD, 0), (0xA500, 0xA60C, 0), (0xA610, 0xA61F, 0), (0xA62A, 0xA62B, 0),
        (0xA640, 0xA66E, 2), (0xA67F, 0xA69B, 2), (0xA69C, 0xA69D, 0), (0xA6A0, 0xA6E5, 0), (0xA717, 0xA71F, 0),
        (0xA722, 0xA76F, 1), (0xA770, 0xA770, 0), (0xA771, 0xA787, 1), (0xA788, 0xA788, 0), (0xA78B, 0xA7CA, 1),
        (0xA7D0, 0xA7D1, 1), (0xA7D3, 0xA7D3, 1), (0xA7D5, 0xA7D9, 1), (0xA7F2, 0xA7F4, 0), (0xA7F5, 0xA7F7, 1),
        (0xA7F8, 0xA7F9, 0), (0xA7FA, 0xA7FF, 1), (0xA800, 0xA801, 0), (0xA803, 0xA805, 0), (0xA807, 0xA80A, 0),
        (0xA80C, 0xA822, 0), (0xA840, 0xA873, 0), (0xA882, 0xA8B3, 0), (0xA8F2, 0xA8F7, 4), (0xA8FB, 0xA8FB, 4),
        (0xA8FD, 0xA8FE, 4), (0xA90A, 0xA925, 0), (0xA930, 0xA946, 0), (0xA960, 0xA97C, 8), (0xA984, 0xA9B2, 0),
        (0xA9CF, 0xA9CF, 0), (0xA9E0, 0xA9E4, 0), (0xA9E6, 0xA9EF, 0), (0xA9FA, 0xA9FE, 0), (0xAA00, 0xAA28, 0),
        (0xAA40, 0xAA42, 0), (0xAA44, 0xAA4B, 0), (0xAA60, 0xAA76, 0), (0xAA7A, 0xAA7A, 0), (0xAA7E, 0xAAAF, 0),
        (0xAAB1, 0xAAB1, 0), (0xAAB5, 0xAAB6, 0), (0xAAB9, 0xAABD, 0), (0xAAC0, 0xAAC0, 0), (0xAAC2, 0xAAC2, 0),
        (0xAADB, 0xAADD, 0), (0xAAE0, 0xAAEA, 0), (0xAAF2, 0xAAF4, 0), (0xAB01, 0xAB06, 0), (0xAB09, 0xAB0E, 0),
        (0xAB11, 0xAB16, 0), (0xAB20, 0xAB26, 0), (0xAB28, 0xAB2E, 0), (0xAB30, 0xAB5A, 1), (0xAB5C, 0xAB5F, 0),
        (0xAB60, 0xAB64, 1), (0xAB65, 0xAB65, 0), (0xAB66, 0xAB68, 1), (0xAB69, 0xAB69, 0), (0xAB70, 0xABE2, 0),
        (0xAC00, 0xD7A3, 8), (0xD7B0, 0xD7C6, 8), (0xD7CB, 0xD7FB, 8), (0xF900, 0xFA6D, 5), (0xFA70, 0xFAD9, 5),
        (0xFB00, 0xFB06, 1), (0xFB13, 0xFB17, 0), (0xFB1D, 0xFB1D, 0), (0xFB1F, 0xFB28, 0), (0xFB2A, 0xFB36, 0),
        (0xFB38, 0xFB3C, 0), (0xFB3E, 0xFB3E, 0), (0xFB40, 0xFB41, 0), (0xFB43, 0xFB44, 0), (0xFB46, 0xFB4F, 0),
        (0xFB50, 0xFBB1, 3), (0xFBD3, 0xFD3D, 3), (0xFD50, 0xFD8F, 3), (0xFD92, 0xFDC7, 3), (0xFDF0, 0xFDFB, 3),
        (0xFE70, 0xFE74, 3), (0xFE76, 0xFEFC, 3), (0xFF21, 0xFF3A, 0), (0xFF41, 0xFF5A, 0), (0xFF66, 0xFFBE, 0),
        (0xFFC2, 0xFFC7, 0), (0xFFCA, 0xFFCF, 0), (0xFFD2, 0xFFD7, 0), (0xFFDA, 0xFFDC, 0), (0x10000, 0x1000B, 0),
        (0x1000D, 0x10026, 0), (0x10028, 0x1003A, 0), (0x1003C, 0x1003D, 0), (0x1003F, 0x1004D, 0), (0x10050, 0x1005D, 0),
        (0x10080, 0x100FA, 0), (0x10280, 0x1029C, 0), (0x102A0, 0x102D0, 0), (0x10300, 0x1031F, 0), (0x1032D, 0x10340, 0),
        (0x10342, 0x10349, 0), (0x10350, 0x10375, 0), (0x10380, 0x1039D, 0), (0x103A0, 0x103C3, 0), (0x103C8, 0x103CF, 0),
        (0x10400, 0x1049D, 0), (0x104B0, 0x104D3, 0), (0x104D8, 0x104FB, 0), (0x10500, 0x10527, 0), (0x10530, 0x10563, 0),
        (0x10570, 0x1057A, 0), (0x1057C, 0x1058A, 0), (0x1058C, 0x10592, 0), (0x10594, 0x10595, 0), (0x10597, 0x105A1, 0),
        (0x105A3, 0x105B1, 0), (0x105B3, 0x105B9, 0), (0x105BB, 0x105BC, 0), (0x10600, 0x10736, 0), (0x10740, 0x10755, 0),
        (0x10760, 0x10767, 0), (0x10780, 0x10785, 0), (0x10787, 0x107B0, 0), (0x107B2, 0x107BA, 0), (0x10800, 0x10805, 0),
        (0x10808, 0x10808, 0), (0x1080A, 0x10835, 0), (0x10837, 0x10838, 0), (0x1083C, 0x1083C, 0), (0x1083F, 0x10855, 0),
        (0x10860, 0x10876, 0), (0x10880, 0x1089E, 0), (0x108E0, 0x108F2, 0), (0x108F4, 0x108F5, 0), (0x10900, 0x10915, 0),
        (0x10920, 0x10939, 0), (0x10980, 0x109B7, 0), (0x109BE, 0x109BF, 0), (0x10A00, 0x10A00, 0), (0x10A10, 0x10A13, 0),
        (0x10A15, 0x10A17, 0), (0x10A19, 0x10A35, 0), (0x10A60, 0x10A7C, 0), (0x10A80, 0x10A9C, 0), (0x10AC0, 0x10AC7, 0),
        (0x10AC9, 0x10AE4, 0), (0x10B00, 0x10B35, 0), (0x10B40, 0x10B55, 0), (0x10B60, 0x10B72, 0), (0x10B80, 0x10B91, 0),
        (0x10C00, 0x10C48, 0), (0x10C80, 0x10CB2, 0), (0x10CC0, 0x10CF2, 0), (0x10D00, 0x10D23, 0), (0x10E80, 0x10EA9, 0),
        (0x10EB0, 0x10EB1, 0), (0x10F00, 0x10F1C, 0), (0x10F27, 0x10F27, 0), (0x10F30, 0x10F45, 0), (0x10F70, 0x10F81, 0),
        (0x10FB0, 0x10FC4, 0), (0x10FE0, 0x10FF6, 0), (0x11003, 0x11037, 0), (0x11071, 0x11072, 0), (0x11075, 0x11075, 0),
        (0x11083, 0x110AF, 0), (0x110D0, 0x110E8, 0), (0x11103, 0x11126, 0), (0x11144, 0x11144, 0), (0x11147, 0x11147, 0),
        (0x11150, 0x11172, 0), (0x11176, 0x11176, 0), (0x11183, 0x111B2, 0), (0x111C1, 0x111C4, 0), (0x111DA, 0x111DA, 0),
        (0x111DC, 0x111DC, 0), (0x11200, 0x11211, 0), (0x11213, 0x1122B, 0), (0x1123F, 0x11240, 0), (0x11280, 0x11286, 0),
        (0x11288, 0x11288, 0), (0x1128A, 0x1128D, 0), (0x1128F, 0x1129D, 0), (0x1129F, 0x112A8, 0), (0x112B0, 0x112DE, 0),
        (0x11305, 0x1130C, 0), (0x1130F, 0x11310, 0), (0x11313, 0x11328, 0), (0x1132A, 0x11330, 0), (0x11332, 0x11333, 0),
        (0x11335, 0x11339, 0), (0x1133D, 0x1133D, 0), (0x11350, 0x11350, 0), (0x1135D, 0x11361, 0), (0x11400, 0x11434, 0),
        (0x11447, 0x1144A, 0), (0x1145F, 0x11461, 0), (0x11480, 0x114AF, 0), (0x114C4, 0x114C5, 0), (0x114C7, 0x114C7, 0),
        (0x11580, 0x115AE, 0), (0x115D8, 0x115DB, 0), (0x11600, 0x1162F, 0), (0x11644, 0x11644, 0), (0x11680, 0x116AA, 0),
        (0x116B8, 0x116B8, 0), (0x11700, 0x1171A, 0), (0x11740, 0x11746, 0), (0x11800, 0x1182B, 0), (0x118A0, 0x118DF, 0),
        (0x118FF, 0x11906, 0), (0x11909, 0x11909, 0), (0x1190C, 0x11913, 0), (0x11915, 0x11916, 0), (0x11918, 0x1192F, 0),
        (0x1193F, 0x1193F, 0), (0x11941, 0x11941, 0), (0x119A0, 0x119A7, 0), (0x119AA, 0x119D0, 0), (0x119E1, 0x119E1, 0),
        (0x119E3, 0x119E3, 0), (0x11A00, 0x11A00, 0), (0x11A0B, 0x11A32, 0), (0x11A3A, 0x11A3A, 0), (0x11A50, 0x11A50, 0),
        (0x11A5C, 0x11A89, 0), (0x11A9D, 0x11A9D, 0), (0x11AB0, 0x11AF8, 0), (0x11C00, 0x11C08, 0), (0x11C0A, 0x11C2E, 0),
        (0x11C40, 0x11C40, 0), (0x11C72, 0x11C8F, 0), (0x11D00, 0x11D06, 0), (0x11D08, 0x11D09, 0), (0x11D0B, 0x11D30, 0),
        (0x11D46, 0x11D46, 0), (0x11D60, 0x11D65, 0), (0x11D67, 0x11D68, 0), (0x11D6A, 0x11D89, 0), (0x11D98, 0x11D98, 0),
        (0x11EE0, 0x11EF2, 0), (0x11F02, 0x11F02, 0), (0x11F04, 0x11F10, 0), (0x11F12, 0x11F33, 0), (0x11FB0, 0x11FB0, 0),
        (0x12000, 0x12399, 0), (0x12480, 0x12543, 0), (0x12F90, 0x12FF0, 0), (0x13000, 0x1342F, 0), (0x13441, 0x13446, 0),
        (0x14400, 0x14646, 0), (0x16800, 0x16A38, 0), (0x16A40, 0x16A5E, 0), (0x16A70, 0x16ABE, 0), (0x16AD0, 0x16AED, 0),
        (0x16B00, 0x16B2F, 0), (0x16B40, 0x16B43, 0), (0x16B63, 0x16B77, 0), (0x16B7D, 0x16B8F, 0), (0x16E40, 0x16E7F, 0),
        (0x16F00, 0x16F4A, 0), (0x16F50, 0x16F50, 0), (0x16F93, 0x16F9F, 0), (0x16FE0, 0x16FE1, 0), (0x16FE3, 0x16FE3, 0),
        (0x17000, 0x187F7, 0), (0x18800, 0x18CD5, 0), (0x18D00, 0x18D08, 0), (0x1AFF0, 0x1AFF3, 7), (0x1AFF5, 0x1AFFB, 7),
        (0x1AFFD, 0x1AFFE, 7), (0x1B000, 0x1B000, 7), (0x1B001, 0x1B001, 6), (0x1B002, 0x1B11E, 0), (0x1B11F, 0x1B11F, 6),
        (0x1B120, 0x1B122, 7), (0x1B132, 0x1B132, 6), (0x1B150, 0x1B152, 6), (0x1B155, 0x1B155, 7), (0x1B164, 0x1B167, 7),
        (0x1B170, 0x1B2FB, 0), (0x1BC00, 0x1BC6A, 0), (0x1BC70, 0x1BC7C, 0), (0x1BC80, 0x1BC88, 0), (0x1BC90, 0x1BC99, 0),
        (0x1D400, 0x1D454, 0), (0x1D456, 0x1D49C, 0), (0x1D49E, 0x1D49F, 0), (0x1D4A2, 0x1D4A2, 0), (0x1D4A5, 0x1D4A6, 0),
        (0x1D4A9, 0x1D4AC, 0), (0x1D4AE, 0x1D4B9, 0), (0x1D4BB, 0x1D4BB, 0), (0x1D4BD, 0x1D4C3, 0), (0x1D4C5, 0x1D505, 0),
        (0x1D507, 0x1D50A, 0), (0x1D50D, 0x1D514, 0), (0x1D516, 0x1D51C, 0), (0x1D51E, 0x1D539, 0), (0x1D53B, 0x1D53E, 0),
        (0x1D540, 0x1D544, 0), (0x1D546, 0x1D546, 0), (0x1D54A, 0x1D550, 0), (0x1D552, 0x1D6A5, 0), (0x1D6A8, 0x1D6C0, 0),
        (0x1D6C2, 0x1D6DA, 0), (0x1D6DC, 0x1D6FA, 0), (0x1D6FC, 0x1D714, 0), (0x1D716, 0x1D734, 0), (0x1D736, 0x1D74E, 0),
        (0x1D750, 0x1D76E, 0), (0x1D770, 0x1D788, 0), (0x1D78A, 0x1D7A8, 0), (0x1D7AA, 0x1D7C2, 0), (0x1D7C4, 0x1D7CB, 0),
        (0x1DF00, 0x1DF1E, 1), (0x1DF25, 0x1DF2A, 1), (0x1E030, 0x1E050, 0), (0x1E051, 0x1E06A, 2), (0x1E06B, 0x1E06D, 0),
        (0x1E100, 0x1E12C, 0), (0x1E137, 0x1E13D, 0), (0x1E14E, 0x1E14E, 0), (0x1E290, 0x1E2AD, 0), (0x1E2C0, 0x1E2EB, 0),
        (0x1E4D0, 0x1E4EB, 0), (0x1E7E0, 0x1E7E6, 0), (0x1E7E8, 0x1E7EB, 0), (0x1E7ED, 0x1E7EE, 0), (0x1E7F0, 0x1E7FE, 0),
        (0x1E800, 0x1E8C4, 0), (0x1E900, 0x1E943, 0), (0x1E94B, 0x1E94B, 0), (0x1EE00, 0x1EE03, 3), (0x1EE05, 0x1EE1F, 3),
        (0x1EE21, 0x1EE22, 3), (0x1EE24, 0x1EE24, 3), (0x1EE27, 0x1EE27, 3), (0x1EE29, 0x1EE32, 3), (0x1EE34, 0x1EE37, 3),
        (0x1EE39, 0x1EE39, 3), (0x1EE3B, 0x1EE3B, 3), (0x1EE42, 0x1EE42, 3), (0x1EE47, 0x1EE47, 3), (0x1EE49, 0x1EE49, 3),
        (0x1EE4B, 0x1EE4B, 3), (0x1EE4D, 0x1EE4F, 3), (0x1EE51, 0x1EE52, 3), (0x1EE54, 0x1EE54, 3), (0x1EE57, 0x1EE57, 3),
        (0x1EE59, 0x1EE59, 3), (0x1EE5B, 0x1EE5B, 3), (0x1EE5D, 0x1EE5D, 3), (0x1EE5F, 0x1EE5F, 3), (0x1EE61, 0x1EE62, 3),
        (0x1EE64, 0x1EE64, 3), (0x1EE67, 0x1EE6A, 3), (0x1EE6C, 0x1EE72, 3), (0x1EE74, 0x1EE77, 3), (0x1EE79, 0x1EE7C, 3),
        (0x1EE7E, 0x1EE7E, 3), (0x1EE80, 0x1EE89, 3), (0x1EE8B, 0x1EE9B, 3), (0x1EEA1, 0x1EEA3, 3), (0x1EEA5, 0x1EEA9, 3),
        (0x1EEAB, 0x1EEBB, 3), (0x20000, 0x2A6DF, 5), (0x2A700, 0x2B739, 5), (0x2B740, 0x2B81D, 5), (0x2B820, 0x2CEA1, 5),
        (0x2CEB0, 0x2EBE0, 5), (0x2EBF0, 0x2EE5D, 5), (0x2F800, 0x2FA1D, 5), (0x30000, 0x3134A, 5), (0x31350, 0x323AF, 5),
    ];
}
