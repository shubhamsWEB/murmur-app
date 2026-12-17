//! Port of src/starling/instant.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Instant commands: a small English grammar matched before any model call.
//!
//! ```text
//!     open <app or folder>       -> open "<name>"
//!     scroll up|down [N]         -> scroll X Y 0 DY   (N notches of 3 lines, default 3)
//!     scroll down a [full] page | page down | scroll up 2 pages | half a page
//!                                -> scroll X Y 0 DY   (a page is 85% of the frame height)
//!     next tab | previous tab    -> press control+tab | press control+shift+tab
//!     zoom in | zoom out         -> press cmd+= | press cmd+-   (ctrl on Windows and Linux)
//!     find | open the find bar | go back | go forward | reload | new tab | undo
//!     (and Spanish: buscar en esta página, atrás, adelante, recargar, nueva pestaña, deshacer)
//!                                -> press cmd+f | cmd+[ | cmd+] | cmd+r | cmd+t | cmd+z
//!                                   (ctrl+f, alt+left, alt+right, ctrl+r, ctrl+t, ctrl+z off macOS)
//!                                   all but undo only in a known browser (is_browser)
//!     press <key chord>          -> press <chord>
//!     click | double click | right click   -> at the pointer
//!     type <text>                -> type "<text>"
//!     again | a little more      -> within 15 s of a scroll: the same scroll
//!                                   (a little more: half of it)
//!     another page | one more page -> the same scroll again within 15 s, else one page down
//! ```
//!
//! A match becomes ordinary command lines. The session runs them through the safety gate and its mode (dry-run,
//! background, drive) exactly like lines a model wrote. Anything else, including a phrase that only looks like one of
//! these ("open the settings and turn on dark mode", "type a reply to Anna"), returns None and goes to the model as
//! before. No model, network or key is needed for a match.
//!
//! Every pattern is the Python one, read with Python's `re` rules (`starling_pycompat`): its whitespace, word
//! characters, digits of every script, IGNORECASE's `İ`, `ı`, `ſ` and Kelvin sign. Python's one named-group pattern
//! (the shortcut phrases) is tried one alternative at a time, in order, which is what its `lastgroup` reports. Fixtures:
//! tests/fixtures/instant.json.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::OnceLock;

use starling_pycompat::pattern::Flags;
use starling_pycompat::re::{PyRe, group};
use starling_pycompat::text::{digit_value, is_printable, is_space, len, lower, repr, round, rstrip, split, strip};
use serde_json::Value;

use crate::commands::{MAX_TYPE_CHARS, quote};
use crate::open_links::{instant_link, link_error};
use crate::types::Frame;

pub const REPEAT_WINDOW_S: f64 = 15.0;
/// One scroll notch: 3 lines of 40 px in screenshot space.
pub const NOTCH_PX: i64 = 120;
pub const DEFAULT_NOTCHES: i64 = 3;
pub const MAX_NOTCHES: i64 = 30;
pub const MAX_OPEN_CHARS: usize = 60;
/// A page: this much of the frame height, so a little context stays.
pub const PAGE_FRACTION: f64 = 0.85;
pub const MAX_PAGES: i64 = 10;
/// commands.MAX_OPEN_CHARS: the longest address `open` takes.
pub const MAX_LINK_CHARS: usize = crate::commands::MAX_OPEN_CHARS;

/// Common app shortcuts, English and Spanish, by exact phrasing only: anything longer ("find Jev on this page", "go
/// back to the inbox") goes to the model. Each is one key chord, so nothing is typed and no text field is involved.
pub const SHORTCUT_PHRASES: [(&str, &str); 6] = [
    (
        "find",
        concat!(
            r"find|find\s+(?:on|in)\s+(?:this\s+|the\s+)?page|(?:open|show)\s+(?:the\s+)?find(?:\s+bar)?",
            r"|search\s+(?:on\s+)?(?:this|the)\s+page",
            r"|abr[ea]\s+(?:la\s+)?barra\s+de\s+b[uú]squeda|buscar\s+en\s+(?:la|esta)\s+p[aá]gina"
        ),
    ),
    (
        "back",
        r"(?:go\s+)?back|go\s+back\s+a\s+page|(?:ir\s+)?atr[aá]s|vuelve\s+atr[aá]s|volver(?:\s+atr[aá]s)?|regresar",
    ),
    // a bare "forward" could mean an email
    ("forward", r"go\s+forward|(?:ir\s+)?adelante|avanzar"),
    (
        "reload",
        concat!(
            r"(?:reload|refresh)(?:\s+(?:the|this)\s+page)?",
            r"|(?:recarga|recargar|actualiza|actualizar)(?:\s+(?:la|esta)\s+p[aá]gina)?"
        ),
    ),
    ("new_tab", r"(?:open\s+)?(?:a\s+)?new\s+tab|(?:abr[ea]\s+)?(?:una\s+)?nueva\s+pesta[nñ]a"),
    ("undo", r"undo(?:\s+(?:that|it|this))?|deshac(?:er|e)(?:\s+eso)?"),
];

/// These keys mean something else outside a browser: cmd+r is Run in Xcode and Reply in Mail, cmd+[ outdents in code
/// editors, cmd+t opens the Fonts panel in Mail, cmd+f finds in the source, not on a page. They run locally only when
/// the app input goes to is a known browser; anywhere else (or when the brain does not know the app) the phrase goes
/// to the model. Undo is global.
pub const BROWSER_ONLY: [&str; 5] = ["find", "back", "forward", "reload", "new_tab"];

/// Browser app names as the clients report them (macOS localizedName, the Windows and Linux target's name),
/// lowercased, without ".exe".
pub const BROWSER_NAMES: [&str; 22] = [
    "chrome",
    "msedge",
    "edge",
    "arc",
    "orion",
    "zen",
    "zen browser",
    "duckduckgo",
    "librewolf",
    "waterfox",
    "floorp",
    "vivaldi",
    "sigmaos",
    "dia",
    "comet",
    "thorium",
    "yandex",
    "whale",
    "naver whale",
    "epiphany",
    "gnome web",
    "konqueror",
];

struct Res {
    tasky: PyRe,
    article: PyRe,
    open_name: PyRe,
    polite: PyRe,
    please_suffix: PyRe,
    scroll: PyRe,
    page_scroll: PyRe,
    page_key: PyRe,
    another_page: PyRe,
    tab: PyRe,
    zoom: PyRe,
    click: PyRe,
    shortcuts: Vec<(&'static str, PyRe)>,
    browser_family: PyRe,
    repeat: PyRe,
    open_request: PyRe,
    the_my: PyRe,
    app_suffix: PyRe,
    folder_suffix: PyRe,
    the_prefix: PyRe,
    key_suffix: PyRe,
    exe: PyRe,
}

fn res() -> &'static Res {
    static R: OnceLock<Res> = OnceLock::new();
    R.get_or_init(|| {
        let i = Flags {
            ignore_case: true,
            ..Flags::default()
        };
        let re_i = |p: &str| PyRe::new(p, i);
        Res {
            // Words that make a phrase a task for the model rather than an instant command.
            tasky: re_i(
                r"\b(and|then|in|into|on|onto|to|with|for|from|at|about|after|before|until|so|that|which|if)\b|[,;:!?]",
            ),
            article: re_i(r"^(a|an|the|my|some|this|that|new)\b"),
            open_name: PyRe::plain(r"^[\w .'&+~/-]+$"),
            polite: re_i(r"^(?:please\s+|hey\s+starling[,\s]+|starling[,\s]+|can you\s+|could you\s+)+"),
            // For trailing words (also app, folder and key below), match only the last separator and strip the
            // rest. On a miss, \s+ retries at every space in a run.
            please_suffix: re_i(r"\splease[.!]*$"),
            scroll: re_i(concat!(
                r"^scroll\s+(up|down)(?:\s+(?:by\s+)?(\d{1,3})(?:\s+(?:times|notches|steps|lines))?",
                r"|\s+(a\s+(?:little\s+)?bit|a\s+little|a\s+lot|more))?$"
            )),
            page_scroll: re_i(concat!(
                r"^(?:scroll|go|move)\s+(up|down)\s+(?:by\s+)?",
                r"(?:(half)\s+(?:a\s+|of\s+a\s+)?|(a|one|two|three|four|five|\d{1,2})\s+(?:full\s+|whole\s+|entire\s+)?)",
                r"(?:page|screen)s?$"
            )),
            page_key: re_i(r"^page\s+(up|down)$"),
            another_page: re_i(r"^(?:another|one\s+more|next)\s+(?:full\s+)?(?:page|screen)$|^another(?:\s+one)?$"),
            tab: re_i(r"^(?:(?:go|switch)\s+to\s+)?(?:the\s+)?(next|previous|prev)\s+tab$"),
            zoom: re_i(r"^zoom\s+(in|out)$"),
            click: re_i(r"^(?:(double|right)[\s-]+)?click(?:\s+(?:here|there|it|that))?$"),
            shortcuts: SHORTCUT_PHRASES.iter().map(|(name, rx)| (*name, re_i(&format!("^(?:{rx})$")))).collect(),
            // Families with channels and editions: "Google Chrome Canary", "Firefox Developer Edition", "Safari
            // Technology Preview", "Microsoft Edge Beta".
            browser_family: PyRe::plain(concat!(
                r"^(?:google\s+chrome|chromium|microsoft\s+edge|mozilla\s+firefox|firefox|safari|brave(?:\s+browser)?|opera)",
                r"(?:\s.*)?$"
            )),
            repeat: re_i(concat!(
                r"^(?:(again|once\s+more|one\s+more\s+time|keep\s+going|keep\s+scrolling|scroll\s+more|more)",
                r"|((?:a\s+)?(?:little|tiny|bit|wee)(?:\s+bit)?\s+more))$"
            )),
            open_request: re_i(r"open\s+(.+)"),
            the_my: re_i(r"^(the|my)\s+"),
            app_suffix: re_i(r"\s(app|application)$"),
            folder_suffix: re_i(r"\sfolder$"),
            the_prefix: re_i(r"^(the\s+)"),
            key_suffix: re_i(r"\s(key|keys)$"),
            exe: PyRe::plain(r"\.exe$"),
        }
    })
}

/// True when `app` (a reported or target app name) is a known web browser.
pub fn is_browser(app: Option<&str>) -> bool {
    let Some(app) = app else {
        return false;
    };
    let low = lower(strip(app));
    let without = res().exe.sub(&low, 0, |_| String::new());
    let name = strip(&without);
    BROWSER_NAMES.contains(&name) || res().browser_family.match_(name).is_some()
}

fn shortcut_keys(name: &str, mac: bool) -> Vec<String> {
    let keys: [&str; 2] = match name {
        "back" => {
            if mac {
                ["cmd", "["]
            } else {
                ["alt", "left"]
            }
        }
        "forward" => {
            if mac {
                ["cmd", "]"]
            } else {
                ["alt", "right"]
            }
        }
        _ => {
            let key = match name {
                "find" => "f",
                "reload" => "r",
                "new_tab" => "t",
                _ => "z",
            };
            [if mac { "cmd" } else { "control" }, key]
        }
    };
    keys.iter().map(|k| k.to_string()).collect()
}

/// A matched command that cannot run here; the message is for the user.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InstantError(pub String);

impl fmt::Display for InstantError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for InstantError {}

/// What an instant phrase asks for. `kind`: open | scroll | press | click | type | repeat.
#[derive(Debug, Clone, PartialEq)]
pub struct Intent {
    pub kind: String,
    /// open: the name; type: the text.
    pub text: String,
    pub keys: Vec<String>,
    pub dx: i64,
    pub dy: i64,
    pub button: String,
    pub count: i64,
    /// repeat: 1 = again, 0.5 = a little more.
    pub scale: f64,
    /// scroll: signed pages (down > 0); plan() turns it into pixels of the frame.
    pub pages: f64,
}

impl Intent {
    /// `Intent(kind)` with the dataclass defaults.
    pub fn new(kind: &str) -> Intent {
        Intent {
            kind: kind.into(),
            text: String::new(),
            keys: vec![],
            dx: 0,
            dy: 0,
            button: "left".into(),
            count: 1,
            scale: 1.0,
            pages: 0.0,
        }
    }

    fn text(mut self, text: &str) -> Intent {
        self.text = text.into();
        self
    }

    fn keys<S: AsRef<str>>(mut self, keys: &[S]) -> Intent {
        self.keys = keys.iter().map(|k| k.as_ref().to_string()).collect();
        self
    }

    fn pages(mut self, pages: f64) -> Intent {
        self.pages = pages;
        self
    }
}

/// `_quoted`: the text between matching quotes (straight, or curly “...” / “...“), else None.
fn quoted(s: &str) -> Option<String> {
    let c: Vec<char> = strip(s).chars().collect();
    if c.len() >= 2 && c[0] == c[c.len() - 1] && matches!(c[0], '"' | '\'' | '“') {
        return Some(c[1..c.len() - 1].iter().collect());
    }
    if c.len() >= 2 && c[0] == '“' && c[c.len() - 1] == '”' {
        return Some(c[1..c.len() - 1].iter().collect());
    }
    None
}

/// `int(s)` of text a `\d{1,3}` group matched (digits of any script).
fn int_digits(s: &str) -> i64 {
    s.chars().fold(0, |v, c| v * 10 + i64::from(digit_value(c).unwrap_or(0)))
}

/// The instant command `text` asks for, or None (send it to the model).
///
/// `last_scroll` is (time, dx, dy) of the last scroll that ran in this session; "again" and "a little more" match
/// only within 15 s of it. `platform` (session.create; None: the brain's own OS): zoom uses ctrl off macOS. `app` is
/// the app input goes to (the target app, else the frontmost app the client reports; None: unknown). Find, back,
/// forward, reload and new tab match only when it is a known browser (BROWSER_ONLY). Key names are read as the brain's
/// host reads them. Err: ValueError's message, for an unknown platform when a rule needs it, or a page count `int()`
/// cannot read ("fıve" matches "five" under IGNORECASE, as in the Python).
pub fn r#match(
    text: &str,
    last_scroll: Option<(f64, i64, i64)>,
    now: Option<f64>,
    platform: Option<&str>,
    app: Option<&str>,
) -> Result<Option<Intent>, String> {
    let r = res();
    if strip(text).contains('\n') || len(text) > MAX_TYPE_CHARS + 16 {
        return Ok(None);
    }
    // Do this before stripping sentence punctuation: a final dot or ! may belong to the address. Keep multi-part
    // requests on the planner path.
    let mut request = r.polite.sub(strip(text), 0, |_| String::new());
    if let Some(please) = r.please_suffix.search(&request) {
        let start = please.get(0).map_or(request.len(), |m| m.start());
        let head = rstrip(&request[..start]);
        request = head.strip_suffix(',').unwrap_or(head).to_string();
    }
    if let Some(m) = r.open_request.fullmatch(&request) {
        let rest = group(&m, 1);
        let q = quoted(rest);
        if q.is_some() || !rest.chars().any(is_space) {
            let name = match &q {
                Some(q) if !q.is_empty() => q.as_str(),
                _ => rest,
            };
            if let Some(link) = instant_link(name) {
                return Ok(Some(Intent::new("open").text(&link)));
            }
        }
    }
    let replaced = request.replace('’', "'");
    let s = strip(replaced.trim_end_matches([' ', '.', '!'])).to_string();
    if s.is_empty() {
        return Ok(None);
    }
    let low = lower(&s);
    // Split the verb on any whitespace run, not just a literal space: pasted or dictated text may carry a tab or
    // nonbreaking space after the verb ("press\tcmd+t"), which must not send the command to the model (#422).
    // (`^(\S+)(?:\s+(.*))?$` with re.S on a stripped, non-empty string.)
    let (verb, rest) = match s.char_indices().find(|(_, c)| is_space(*c)) {
        Some((i, _)) => (lower(&s[..i]), strip(&s[i..]).to_string()),
        None => (lower(&s), String::new()),
    };

    // Quoted words are text to act on, never a shortcut ("search 'undo'").
    if !s.chars().any(|c| "\"'“”‘«»".contains(c)) {
        let phrase = strip(low.trim_start_matches(['¡', '¿']));
        if let Some((name, _)) = r.shortcuts.iter().find(|(_, re)| re.match_(phrase).is_some()) {
            if BROWSER_ONLY.contains(name) && !is_browser(app) {
                // Not here, and not as anything else either: "open the find bar" must not become `open "find bar"`.
                return Ok(None);
            }
            let mac = crate::platforms::resolve_platform(platform)? == "macos";
            return Ok(Some(Intent::new("press").keys(&shortcut_keys(name, mac))));
        }
    }

    if verb == "type" && !rest.is_empty() {
        let body = match quoted(&rest) {
            Some(q) => q,
            None => {
                // Unquoted: literal text only when it does not read like a task ("type a reply to Anna" goes to the
                // model; quote it to type it).
                if r.article.match_(&rest).is_some() || r.tasky.is_search(&rest) {
                    return Ok(None);
                }
                rest.clone()
            }
        };
        if body.is_empty() || len(&body) > MAX_TYPE_CHARS || body.contains('\n') || !is_printable(&body) {
            return Ok(None);
        }
        return Ok(Some(Intent::new("type").text(&body)));
    }

    if verb == "open" && !rest.is_empty() {
        let name = r.the_my.sub(&rest, 0, |_| String::new());
        let name = strip(&name).to_string();
        let name = r.app_suffix.sub(&name, 0, |_| String::new());
        let name = strip(&name).to_string();
        let name = r.folder_suffix.sub(&name, 0, |_| String::new());
        let name = strip(&name).to_string();
        if name.is_empty()
            || len(&name) > MAX_OPEN_CHARS
            || split(&name).len() > 4
            || r.open_name.match_(&name).is_none()
            || r.article.match_(&name).is_some()
            || r.tasky.is_search(&name)
            || ["tab", "window", "it", "this", "that", "up", "a new tab", "new tab"].contains(&lower(&name).as_str())
        {
            return Ok(None);
        }
        return Ok(Some(Intent::new("open").text(&name)));
    }

    if let Some(m) = r.scroll.match_(&low) {
        let sign = if group(&m, 1) == "down" { 1 } else { -1 };
        let mut notches = DEFAULT_NOTCHES;
        if m.get(2).is_some() {
            notches = int_digits(group(&m, 2));
            if !(1..=MAX_NOTCHES).contains(&notches) {
                return Ok(None);
            }
        } else if m.get(3).is_some() {
            let word = group(&m, 3);
            notches = if word.contains("lot") {
                8
            } else if word == "more" {
                DEFAULT_NOTCHES
            } else {
                1
            };
        }
        let mut it = Intent::new("scroll");
        it.dy = sign * notches * NOTCH_PX;
        return Ok(Some(it));
    }

    if let Some(m) = r.page_scroll.match_(&low) {
        let sign = if group(&m, 1) == "down" { 1.0 } else { -1.0 };
        if m.get(2).is_some() {
            return Ok(Some(Intent::new("scroll").pages(sign * 0.5)));
        }
        let word = group(&m, 3);
        let n = match word {
            "a" | "one" | "1" => 1,
            "two" => 2,
            "three" => 3,
            "four" => 4,
            "five" => 5,
            _ if !word.is_empty() && word.chars().all(|c| digit_value(c).is_some()) => int_digits(word),
            _ => return Err(format!("invalid literal for int() with base 10: {}", repr(word))),
        };
        if !(1..=MAX_PAGES).contains(&n) {
            return Ok(None);
        }
        return Ok(Some(Intent::new("scroll").pages(sign * n as f64)));
    }

    if let Some(m) = r.page_key.match_(&low) {
        return Ok(Some(Intent::new("scroll").pages(if group(&m, 1) == "down" { 1.0 } else { -1.0 })));
    }

    if r.another_page.match_(&low).is_some() {
        if let (Some((t, dx, dy)), Some(now)) = (last_scroll, now)
            && (0.0..=REPEAT_WINDOW_S).contains(&(now - t))
            && (dx != 0 || dy != 0)
        {
            let mut it = Intent::new("repeat");
            (it.dx, it.dy) = (dx, dy);
            return Ok(Some(it));
        }
        if low.starts_with("another") && !low.contains("page") && !low.contains("screen") {
            return Ok(None); // a bare "another" means nothing without a scroll just before
        }
        return Ok(Some(Intent::new("scroll").pages(1.0)));
    }

    if let Some(m) = r.tab.match_(&low) {
        let keys: &[&str] = if group(&m, 1) == "next" {
            &["control", "tab"]
        } else {
            &["control", "shift", "tab"]
        };
        return Ok(Some(Intent::new("press").keys(keys)));
    }

    if let Some(m) = r.zoom.match_(&low) {
        // ctrl on Windows and Linux
        let shortcut = if crate::platforms::resolve_platform(platform)? == "macos" {
            "cmd"
        } else {
            "control"
        };
        let key = if group(&m, 1) == "in" { "=" } else { "-" };
        return Ok(Some(Intent::new("press").keys(&[shortcut, key])));
    }

    if verb == "press" && !rest.is_empty() {
        let chord = r.the_prefix.sub(&rest, 0, |_| String::new());
        let chord = r.key_suffix.sub(&chord, 0, |_| String::new());
        let chord = strip(&chord).replace('+', " ");
        let words = split(&chord);
        if words.is_empty() || words.len() > 5 {
            return Ok(None);
        }
        return Ok(crate::act::keys::parse_combo(&words.join("+")).map(|keys| Intent::new("press").keys(&keys)));
    }

    if let Some(m) = r.click.match_(&low) {
        let mut it = Intent::new("click");
        match group(&m, 1) {
            "double" => it.count = 2,
            "right" => it.button = "right".into(),
            _ => {}
        }
        return Ok(Some(it));
    }

    if let Some(m) = r.repeat.match_(&low)
        && let (Some((t, dx, dy)), Some(now)) = (last_scroll, now)
        && (0.0..=REPEAT_WINDOW_S).contains(&(now - t))
        && (dx != 0 || dy != 0)
    {
        let mut it = Intent::new("repeat");
        (it.dx, it.dy) = (dx, dy);
        it.scale = if m.get(2).is_some() { 0.5 } else { 1.0 };
        return Ok(Some(it));
    }
    Ok(None)
}

/// Python's `math.copysign(m, s)` as an int, `m` >= 0.
fn copysign(m: i64, s: f64) -> i64 {
    if s.is_sign_negative() { -m } else { m }
}

/// `_scaled`: `v` times `k`, at least one 40 px line, same direction.
pub fn scaled(v: i64, k: f64) -> i64 {
    if v == 0 {
        return 0;
    }
    copysign(40.max(round(v.unsigned_abs() as f64 * k)), v as f64)
}

/// Command lines for `intent` on a frame of `width` x `height` pixels.
///
/// `pointer` is the user's pointer in that frame's pixels, or None when it is unknown or outside the frame. Scrolls
/// land at the pointer when known (the pointer then does not jump), else at the frame centre. A click needs the
/// pointer.
pub fn plan(intent: &Intent, width: i64, height: i64, pointer: Option<(i64, i64)>) -> Result<Vec<String>, InstantError> {
    if width <= 0 || height <= 0 {
        return Err(InstantError("no screen frame yet".into()));
    }
    let pointer = pointer.filter(|(px, py)| (0..width).contains(px) && (0..height).contains(py));
    let (x, y) = pointer.unwrap_or((width.div_euclid(2), height.div_euclid(2)));
    match intent.kind.as_str() {
        "scroll" => {
            let mut dy = intent.dy;
            if intent.pages != 0.0 {
                dy = copysign(
                    NOTCH_PX.max(round(intent.pages.abs() * height as f64 * PAGE_FRACTION)),
                    intent.pages,
                );
            }
            Ok(vec![format!("scroll {x} {y} {} {dy}", intent.dx)])
        }
        "repeat" => Ok(vec![format!(
            "scroll {x} {y} {} {}",
            scaled(intent.dx, intent.scale),
            scaled(intent.dy, intent.scale)
        )]),
        "press" => Ok(vec![format!("press {}", intent.keys.join("+"))]),
        "type" => Ok(vec![format!("type {}", quote(&intent.text))]),
        "open" => {
            if let Some(error) = link_error(&intent.text) {
                return Err(InstantError(error.to_string()));
            }
            if len(&intent.text) > MAX_LINK_CHARS {
                return Err(InstantError(format!(
                    "open address exceeds {MAX_LINK_CHARS} characters"
                )));
            }
            Ok(vec![format!("open {}", quote(&intent.text))])
        }
        "click" => {
            if pointer.is_none() {
                return Err(InstantError(crate::brand::named(
                    "Point at what to click, then hold the talk keys and say “click”: \
                     the pointer is not over the screen Starling sees.",
                )));
            }
            if intent.count == 2 {
                return Ok(vec![format!("double {x} {y}")]);
            }
            let right = if intent.button == "right" { " right" } else { "" };
            Ok(vec![format!("click {x} {y}{right}")])
        }
        k => Err(InstantError(format!("unknown instant command {}", repr(k)))),
    }
}

/// `float(x)` of a JSON value: numbers and bools as Python reads them, text by Python's float() rules; None where
/// Python raises.
fn py_float(v: &Value) -> Option<f64> {
    match v {
        Value::Bool(b) => Some(f64::from(u8::from(*b))),
        Value::Number(n) => n.as_f64(),
        Value::String(s) => float_text(s),
        _ => None,
    }
}

/// Python's `float(text)`: surrounding whitespace, a sign, digits of any script with single underscores between
/// them, a point, an exponent, "inf", "infinity" and "nan" in any case.
fn float_text(s: &str) -> Option<f64> {
    let s = strip(s);
    let ascii: String = s
        .chars()
        .map(|c| match digit_value(c) {
            Some(d) if !c.is_ascii() => char::from(b'0' + d as u8),
            _ => c,
        })
        .collect();
    if !ascii.is_ascii() {
        return None;
    }
    let (sign, body) = match ascii.as_bytes().first() {
        Some(b'-') => (-1.0, &ascii[1..]),
        Some(b'+') => (1.0, &ascii[1..]),
        _ => (1.0, ascii.as_str()),
    };
    let low = body.to_ascii_lowercase();
    if low == "inf" || low == "infinity" {
        return Some(sign * f64::INFINITY);
    }
    if low == "nan" {
        return Some(f64::NAN);
    }
    // digitpart ("." digitpart?)? exponent? | "." digitpart exponent?, digitpart: digit ("_"? digit)*
    let b = low.as_bytes();
    let mut i = 0;
    let mut clean = String::new();
    let digits = |i: &mut usize, clean: &mut String| -> Option<usize> {
        let start = *i;
        while *i < b.len() {
            if b[*i].is_ascii_digit() {
                clean.push(b[*i] as char);
                *i += 1;
            } else if b[*i] == b'_' && *i > start && b[*i - 1].is_ascii_digit() && b.get(*i + 1).is_some_and(u8::is_ascii_digit) {
                *i += 1;
            } else {
                break;
            }
        }
        Some(*i - start)
    };
    let int_part = digits(&mut i, &mut clean)?;
    let mut frac = 0;
    if b.get(i) == Some(&b'.') {
        clean.push('.');
        i += 1;
        frac = digits(&mut i, &mut clean)?;
    }
    if int_part == 0 && frac == 0 {
        return None;
    }
    if b.get(i) == Some(&b'e') {
        clean.push('e');
        i += 1;
        if let Some(&c @ (b'+' | b'-')) = b.get(i) {
            clean.push(c as char);
            i += 1;
        }
        if digits(&mut i, &mut clean)? == 0 {
            return None;
        }
    }
    if i != b.len() {
        return None;
    }
    clean.parse::<f64>().ok().map(|v| sign * v)
}

/// `d["origin"][i]`: a list's item, or a str's character (as Python indexes either).
fn index(v: Option<&Value>, i: usize) -> Option<Value> {
    match v? {
        Value::Array(a) => a.get(i).cloned(),
        Value::String(s) => s.chars().nth(i).map(|c| Value::String(c.to_string())),
        _ => None,
    }
}

/// `displays.get(key)` with Python's dict lookup: an int, a bool (True is 1) or a float equal to an int finds it.
fn display<'a>(displays: &'a BTreeMap<i64, Value>, key: Option<&Value>) -> Option<&'a Value> {
    let key = match key? {
        Value::Bool(b) => i64::from(*b),
        Value::Number(n) => match n.as_i64() {
            Some(i) => i,
            None => {
                let f = n.as_f64()?;
                if f.fract() != 0.0 || !f.is_finite() {
                    return None;
                }
                f as i64
            }
        },
        _ => return None,
    };
    displays.get(&key)
}

/// Global Quartz point -> pixels of `frame`, or None when outside it.
///
/// A cropped frame (target-app capture) carries `region` [x, y, w, h] in global points; a whole-display frame maps
/// through its display's origin and size from `session.create` (`displays`: display id -> its session.create entry).
pub fn pointer_in_frame(gx: f64, gy: f64, frame: &Frame, displays: &BTreeMap<i64, Value>) -> Option<(i64, i64)> {
    if !(gx.is_finite() && gy.is_finite()) {
        return None;
    }
    let meta = frame.meta.snapshot();
    let number = |v: &Value| match v {
        Value::Number(n) => n.as_f64(),
        Value::Bool(b) => Some(f64::from(u8::from(*b))),
        _ => None,
    };
    let (ox, oy, w_pt, h_pt) = match meta.get("region") {
        Some(Value::Array(r)) if r.len() == 4 && r.iter().all(|v| number(v).is_some()) => {
            let v: Vec<f64> = r.iter().filter_map(number).collect();
            (v[0], v[1], v[2], v[3])
        }
        _ => {
            let d = display(displays, meta.get("display"))?;
            if !truthy(d) {
                return None;
            }
            let origin = d.get("origin");
            (
                py_float(&index(origin, 0)?)?,
                py_float(&index(origin, 1)?)?,
                py_float(d.get("width_pt")?)?,
                py_float(d.get("height_pt")?)?,
            )
        }
    };
    if !(w_pt > 0.0 && h_pt > 0.0) {
        return None;
    }
    let (lx, ly) = (gx - ox, gy - oy);
    if !(0.0 <= lx && lx < w_pt && 0.0 <= ly && ly < h_pt) {
        return None;
    }
    Some((
        (lx * frame.width as f64 / w_pt) as i64,
        (ly * frame.height as f64 / h_pt) as i64,
    ))
}

/// Python truthiness of a display entry (`if not d`).
fn truthy(v: &Value) -> bool {
    match v {
        Value::Null | Value::Bool(false) => false,
        Value::Object(o) => !o.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::String(s) => !s.is_empty(),
        Value::Number(n) => n.as_f64() != Some(0.0),
        Value::Bool(true) => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn float_text_reads_as_python() {
        for (s, want) in [
            ("1e2", Some(100.0)),
            (" 4_8 ", Some(48.0)),
            ("48.", Some(48.0)),
            (".5", Some(0.5)),
            ("-0", Some(-0.0)),
            ("٦٤", Some(64.0)),
            ("Infinity", Some(f64::INFINITY)),
            ("-inf", Some(f64::NEG_INFINITY)),
            ("x", None),
            ("1__0", None),
            ("_1", None),
            ("1_", None),
            (".", None),
            ("1e", None),
            ("", None),
            ("1.5e-3", Some(0.0015)),
        ] {
            assert_eq!(float_text(s), want, "{s:?}");
        }
        assert!(float_text("nan").unwrap().is_nan());
    }
}
