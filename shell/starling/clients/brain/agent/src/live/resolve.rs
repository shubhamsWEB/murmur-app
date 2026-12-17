//! Port of src/starling/live/resolve.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Resolve a spoken target ("the search field", "the second result") to a point.
//!
//! Order, cheapest first:
//! 1. the accessibility tree from the client (zero model cost, a few ms);
//! 2. a grounding model on the newest frame (configurable: Gemini computer use, any vision model through a provider
//!    spec, or a local MLX/LM Studio server through `openai-compatible:` / `lmstudio:`).
//!
//! The live model never sends raw coordinates it is unsure of: it names the target and this module finds it.
//!
//! AX candidates are the client's JSON objects (`serde_json::Value`); numbers are read as Python reads them (an int, a
//! float or a bool), and a field of another type fails with the TypeError the Python raises. A `role` is compared as
//! text: the clients always send it as a string.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::StreamExt;
use serde_json::{Map, Value, json};

use super::base::{BoxFut, Frame, PyErr};
use crate::clock::round_to;
use crate::commands::{Command, GRID, NORM1000, POINTER, Parsed, coordinate_space, grid_to_frame, parse_line};
use crate::decide::base::{Decider, Question};
use crate::elements::ElementStore;
use crate::providers::base::{Message, Provider};
use crate::providers::pyjson::{Py, from_value, py_repr, py_str};
use starling_pycompat::text::{lower, prefix, repr, strip};

pub const TEXT_ROLES: &[&str] = &["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"];
pub const BUTTON_ROLES: &[&str] = &[
    "AXButton",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXCheckBox",
    "AXRadioButton",
    "AXTab",
    "AXMenuItem",
];
/// ROLE_WORDS: a word in the target and the roles it asks for.
pub const ROLE_WORDS: &[(&str, &[&str])] = &[
    ("field", TEXT_ROLES),
    ("box", TEXT_ROLES),
    ("input", TEXT_ROLES),
    ("textbox", TEXT_ROLES),
    ("searchbox", TEXT_ROLES),
    ("bar", TEXT_ROLES),
    ("button", BUTTON_ROLES),
    ("link", &["AXLink"]),
    ("checkbox", &["AXCheckBox"]),
    ("tab", &["AXTab", "AXRadioButton"]),
    (
        "menu",
        &["AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXMenuBarItem"],
    ),
];
pub const ORDINALS: &[(&str, i64)] = &[
    ("first", 1),
    ("1st", 1),
    ("second", 2),
    ("2nd", 2),
    ("third", 3),
    ("3rd", 3),
    ("fourth", 4),
    ("4th", 4),
    ("fifth", 5),
    ("5th", 5),
    ("sixth", 6),
    ("6th", 6),
    ("seventh", 7),
    ("eighth", 8),
    ("ninth", 9),
    ("tenth", 10),
    ("last", -1),
];
pub const STOP: &[&str] = &[
    "the", "a", "an", "on", "in", "of", "to", "at", "for", "please", "that", "this", "it", "one", "item", "element",
    "named", "called", "labeled", "with", "list", "page", "screen", "window", "click", "open", "press", "tap",
];
/// TEXT_ROLES | BUTTON_ROLES | the other roles worth pointing at.
pub const INTERACTIVE: &[&str] = &[
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
    "AXButton",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXCheckBox",
    "AXRadioButton",
    "AXTab",
    "AXMenuItem",
    "AXCell",
    "AXRow",
    "AXMenuBarItem",
    "AXDisclosureTriangle",
    "AXImage",
    "AXStaticText",
];
pub const AX_POLL_S: f64 = 0.25;

fn ordinal(w: &str) -> Option<i64> {
    ORDINALS.iter().find(|(k, _)| *k == w).map(|(_, v)| *v)
}

fn role_words(w: &str) -> Option<&'static [&'static str]> {
    ROLE_WORDS.iter().find(|(k, _)| *k == w).map(|(_, v)| *v)
}

/// `re.findall(r"[a-z0-9]+", text.lower())`, a plural "s" dropped from words over three letters (not "ss").
pub fn words(text: &str) -> Vec<String> {
    let low = lower(text);
    let mut out = Vec::new();
    let mut cur = String::new();
    for c in low.chars().chain(std::iter::once(' ')) {
        if c.is_ascii_lowercase() || c.is_ascii_digit() {
            cur.push(c);
        } else if !cur.is_empty() {
            let w = std::mem::take(&mut cur);
            if w.len() > 3 && w.ends_with('s') && !w.ends_with("ss") {
                out.push(w[..w.len() - 1].to_string());
            } else {
                out.push(w);
            }
        }
    }
    out
}

/// A resolved target.
#[derive(Debug, Clone, PartialEq)]
pub struct Found {
    pub x: i64,
    pub y: i64,
    pub label: String,
    /// "ax" | "ax+choice" | "grounder:<name>"
    pub via: String,
    pub ms: f64,
    pub score: f64,
    pub role: String,
}

impl Found {
    pub fn new(x: i64, y: i64, label: impl Into<String>, via: impl Into<String>, ms: f64) -> Found {
        Found {
            x,
            y,
            label: label.into(),
            via: via.into(),
            ms,
            score: 1.0,
            role: String::new(),
        }
    }

    pub fn as_dict(&self) -> Value {
        json!({"x": self.x, "y": self.y, "label": self.label, "via": self.via, "ms": round_to(self.ms, 1)})
    }
}

// ------------------------------------------------------------------------------------------- Python's value rules

/// `type(v).__name__` of a JSON value.
pub(crate) fn type_name(v: &Value) -> &'static str {
    from_value(v).type_name()
}

/// `bool(v)` (a missing key is None).
pub(crate) fn truthy(v: Option<&Value>) -> bool {
    v.is_some_and(|v| from_value(v).truthy())
}

/// `str(v)`
pub(crate) fn value_str(v: &Value) -> String {
    py_str(&from_value(v))
}

/// A number as Python compares it (bool is an int); None for any other type.
pub(crate) fn number(v: &Value) -> Option<f64> {
    match v {
        Value::Number(n) => n.as_f64(),
        Value::Bool(b) => Some(*b as i64 as f64),
        _ => None,
    }
}

fn get_num(c: &Value, key: &str, default: f64) -> Result<f64, &'static str> {
    match c.get(key) {
        None => Ok(default),
        Some(v) => number(v).ok_or_else(|| type_name(v)),
    }
}

fn role_of(c: &Value) -> String {
    c.get("role").map(value_str).unwrap_or_default()
}

/// The words of an AX candidate (title, label, placeholder, id, value).
pub fn candidate_text(c: &Value) -> String {
    ["title", "label", "placeholder", "id", "value"]
        .iter()
        .map(|k| match c.get(*k) {
            Some(v) if truthy(Some(v)) => value_str(v),
            _ => String::new(),
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// "AXButton 'Search'"
pub fn describe(c: &Value) -> String {
    let name = ["title", "label", "placeholder", "id"]
        .iter()
        .find_map(|k| c.get(*k).filter(|v| truthy(Some(v))).map(value_str))
        .unwrap_or_default();
    strip(&format!("{} '{}'", role_of(c), name)).to_string()
}

/// How well `c` matches the target's content words and roles (0..1).
pub fn score_candidate(target_words: &[String], roles: Option<&[&str]>, c: &Value) -> Result<f64, PyErr> {
    let cw: Vec<String> = {
        let mut v = words(&candidate_text(c));
        v.sort();
        v.dedup();
        v
    };
    let mut s = if target_words.is_empty() {
        if roles.is_some_and(|r| !r.is_empty()) { 0.6 } else { 0.0 }
    } else {
        let hit = target_words
            .iter()
            .filter(|w| {
                cw.contains(w)
                    || cw
                        .iter()
                        .any(|x| x.len() > 2 && (x.starts_with(w.as_str()) || w.starts_with(x.as_str())))
            })
            .count();
        hit as f64 / target_words.len() as f64
    };
    let role = role_of(c);
    if let Some(roles) = roles.filter(|r| !r.is_empty()) {
        s = if roles.contains(&role.as_str()) {
            s + 0.3
        } else {
            s * 0.5
        };
    }
    if role == "AXStaticText" {
        s *= 0.8;
    } else if !INTERACTIVE.contains(&role.as_str()) {
        s *= 0.6;
    }
    let le0 = |key: &str| -> Result<bool, PyErr> {
        get_num(c, key, 1.0).map(|v| v <= 0.0).map_err(|t| {
            PyErr::new(
                "TypeError",
                format!("'<=' not supported between instances of '{t}' and 'int'"),
            )
        })
    };
    if le0("w")? || le0("h")? {
        s = 0.0;
    }
    Ok(s.min(1.0))
}

/// `round(c.get("y", 0) / 8), c.get("x", 0)`: reading order.
fn reading_key(c: &Value) -> Result<(i64, f64), PyErr> {
    let y = get_num(c, "y", 0.0).map_err(|t| {
        PyErr::new(
            "TypeError",
            format!("unsupported operand type(s) for /: '{t}' and 'int'"),
        )
    })?;
    let x = get_num(c, "x", 0.0).map_err(|t| {
        PyErr::new(
            "TypeError",
            format!("'<' not supported between instances of '{t}' and 'int'"),
        )
    })?;
    Ok(((y / 8.0).round_ties_even() as i64, x))
}

/// The roles a target's words ask for, as `set().union(...)` (None when no word names a role).
fn roles_of(toks: &[String]) -> Option<Vec<&'static str>> {
    let mut roles: Option<Vec<&'static str>> = None;
    for t in toks {
        if let Some(r) = role_words(t) {
            let set = roles.get_or_insert_with(Vec::new);
            for x in r {
                if !set.contains(x) {
                    set.push(x);
                }
            }
        }
    }
    roles
}

/// Best AX candidate for a description, with ordinals ("second result"): its index in `candidates` and its score.
/// Python's default threshold is 0.5.
pub fn match_ax(target: &str, candidates: &[Value], threshold: f64) -> Result<Option<(usize, f64)>, PyErr> {
    let toks = words(target);
    let ord = toks.iter().find_map(|t| ordinal(t));
    let roles = roles_of(&toks);
    let content: Vec<String> = toks
        .iter()
        .filter(|t| !STOP.contains(&t.as_str()) && ordinal(t).is_none() && role_words(t).is_none())
        .cloned()
        .collect();
    let mut scored: Vec<(f64, usize)> = Vec::new();
    for (i, c) in candidates.iter().enumerate() {
        let s = score_candidate(&content, roles.as_deref(), c)?;
        if s > 0.0 {
            scored.push((s, i));
        }
    }
    if scored.is_empty() {
        return Ok(None);
    }
    let best = scored.iter().map(|(s, _)| *s).fold(f64::NEG_INFINITY, f64::max);
    if best < threshold {
        return Ok(None);
    }
    let Some(ord) = ord else {
        // Equal matches: what sits in an open menu, popover, sheet or dialog wins (it is on top; the one behind may
        // be covered), then the higher.
        let mut keys = Vec::with_capacity(scored.len());
        for (s, i) in &scored {
            let c = &candidates[*i];
            let y = get_num(c, "y", 0.0)
                .map_err(|t| PyErr::new("TypeError", format!("bad operand type for unary -: '{t}'")))?;
            keys.push((*s, truthy(c.get("layer")), -y, *i));
        }
        let mut top = keys[0];
        for k in &keys[1..] {
            let greater = k.0 > top.0 || (k.0 == top.0 && ((k.1 && !top.1) || (k.1 == top.1 && k.2 > top.2)));
            if greater {
                top = *k;
            }
        }
        return Ok(Some((top.3, top.0)));
    };
    // Ordinals: among good matches, keep the most common role (rows of results rather than the heading that also
    // says "results"), then count in reading order.
    let group: Vec<(f64, usize)> = scored.iter().copied().filter(|(s, _)| *s >= best - 0.15).collect();
    let mut counts: Vec<(String, usize)> = Vec::new();
    for (_, i) in &group {
        let r = role_of(&candidates[*i]);
        match counts.iter_mut().find(|(k, _)| *k == r) {
            Some(slot) => slot.1 += 1,
            None => counts.push((r, 1)),
        }
    }
    let rank = |r: &str, n: usize| (n, INTERACTIVE.contains(&r) && r != "AXStaticText");
    let mut role = counts[0].0.clone();
    let mut role_rank = rank(&counts[0].0, counts[0].1);
    for (r, n) in &counts[1..] {
        if rank(r, *n) > role_rank {
            role_rank = rank(r, *n);
            role = r.clone();
        }
    }
    let mut members: Vec<((i64, f64), usize)> = Vec::new();
    for (_, i) in &group {
        if role_of(&candidates[*i]) == role {
            members.push((reading_key(&candidates[*i])?, *i));
        }
    }
    members.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
    if members.is_empty() {
        return Ok(None);
    }
    let i = if ord == -1 { members.len() as i64 - 1 } else { ord - 1 };
    if i < 0 || i as usize >= members.len() {
        return Ok(None);
    }
    Ok(Some((members[i as usize].1, best)))
}

// ------------------------------------------------------------------------------------------------------ grounders

/// A pixel grounder: `name` and `locate(target, frame)` (the Python duck-types it).
pub trait Grounder: Send + Sync {
    fn name(&self) -> String;
    fn locate<'a>(&'a self, target: &'a str, frame: &'a Frame) -> BoxFut<'a, Result<Option<(i64, i64)>, PyErr>>;
}

/// Python's `str.splitlines()`.
pub fn splitlines(text: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut start = 0;
    let mut it = text.char_indices().peekable();
    while let Some((i, c)) = it.next() {
        let br = matches!(
            c,
            '\n' | '\r' | '\x0b' | '\x0c' | '\x1c' | '\x1d' | '\x1e' | '\u{85}' | '\u{2028}' | '\u{2029}'
        );
        if br {
            out.push(&text[start..i]);
            let mut end = i + c.len_utf8();
            if c == '\r'
                && let Some((_, '\n')) = it.peek()
            {
                it.next();
                end += 1;
            }
            start = end;
        }
    }
    if start < text.len() {
        out.push(&text[start..]);
    }
    out
}

/// Ask a vision model for one `click X Y` line on the newest frame.
///
/// Works with `gemini-computer-use:<model>` (native computer-use actions on a 0-999 grid, mapped back to frame pixels
/// by the adapter), any provider that takes images, and local servers (MLX via `mlx_vlm.server` or LM Studio) through
/// `openai-compatible:` / `lmstudio:` specs.
pub struct ProviderGrounder {
    pub spec: String,
    pub provider: Arc<dyn Provider>,
    pub name: String,
    counts: Mutex<(i64, i64, i64)>,
}

impl ProviderGrounder {
    /// `ProviderGrounder(spec, config)`: Err is the registry's ValueError.
    pub fn new(spec: &str, config: &crate::config::Config) -> Result<ProviderGrounder, String> {
        let provider = crate::providers::get_provider(spec, Some(config))?;
        Ok(ProviderGrounder::with_provider(spec, provider))
    }

    /// A grounder over a provider already built.
    pub fn with_provider(spec: &str, provider: Arc<dyn Provider>) -> ProviderGrounder {
        ProviderGrounder {
            spec: spec.to_string(),
            provider,
            name: spec.to_string(),
            counts: Mutex::new((0, 0, 0)),
        }
    }

    pub fn calls(&self) -> i64 {
        self.counts.lock().unwrap_or_else(|e| e.into_inner()).0
    }

    pub fn input_tokens(&self) -> i64 {
        self.counts.lock().unwrap_or_else(|e| e.into_inner()).1
    }

    pub fn output_tokens(&self) -> i64 {
        self.counts.lock().unwrap_or_else(|e| e.into_inner()).2
    }

    /// The system and user messages `locate` sends.
    pub fn messages(&self, target: &str, frame: &Frame) -> (bool, Vec<Message>) {
        let space = coordinate_space(self.provider.coordinate_space().as_deref(), None).unwrap_or_default();
        let grid = space == NORM1000; // e.g. Gemini models point on a 0-1000 grid
        let units = if grid {
            format!("on a 0-{GRID} grid (0 0 top-left, {GRID} {GRID} bottom-right)")
        } else {
            format!(
                "in screenshot pixels (the screenshot is {}x{})",
                frame.width, frame.height
            )
        };
        let prompt = format!(
            "Click the center of: {target}.\nReply with exactly one line `click X Y` {units}, or `say \"not found\"` if it is not visible."
        );
        (
            grid,
            vec![
                Message::system("You are a GUI grounding model. Output one command line only."),
                Message::user(prompt),
            ],
        )
    }

    /// The point in frame pixels, or None. Err: the provider's error.
    pub async fn locate_point(&self, target: &str, frame: &Frame) -> Result<Option<(i64, i64)>, PyErr> {
        let (grid, msgs) = self.messages(target, frame);
        let mut text = String::new();
        self.counts.lock().unwrap_or_else(|e| e.into_inner()).0 += 1;
        {
            let images = [frame.clone()];
            let mut stream = self.provider.stream(&msgs, &images, &[], 200);
            while let Some(chunk) = stream.next().await {
                let chunk = chunk.map_err(|e| PyErr::new(e.type_name(), e.message()))?;
                text.push_str(chunk.text());
            }
        }
        if let Some(t) = self.provider.timing() {
            let mut c = self.counts.lock().unwrap_or_else(|e| e.into_inner());
            c.1 += t.input_tokens.unwrap_or(0);
            c.2 += t.output_tokens.unwrap_or(0);
        }
        for line in splitlines(&text) {
            let p = if grid {
                match parse_line(line, Some(GRID + 1), Some(GRID + 1), 0, None) {
                    Some(Parsed::Command(c)) => Some(grid_to_frame(c, frame.width, frame.height)),
                    other => other,
                }
            } else {
                parse_line(line, Some(frame.width), Some(frame.height), 0, None)
            };
            if let Some(Parsed::Command(Command { verb, args, .. })) = p
                && POINTER.contains(&verb.as_str())
                && args.contains_key("x")
            {
                let n = |k: &str| args.get(k).and_then(number).map_or(0, |v| v.trunc() as i64);
                return Ok(Some((n("x"), n("y"))));
            }
        }
        Ok(None)
    }
}

impl Grounder for ProviderGrounder {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn locate<'a>(&'a self, target: &'a str, frame: &'a Frame) -> BoxFut<'a, Result<Option<(i64, i64)>, PyErr>> {
        Box::pin(self.locate_point(target, frame))
    }
}

// -------------------------------------------------------------------------------------------------------- Resolver

/// `ax_query()`: the client's actionable elements, or None when it cannot answer AX queries.
pub type AxQuery = Arc<dyn Fn() -> BoxFut<'static, Option<Vec<Value>>> + Send + Sync>;
/// `frame()`: the newest frame.
pub type FrameSource = Arc<dyn Fn() -> Option<Frame> + Send + Sync>;

/// What the agent asks of a resolver (the Python duck-types it): `find(target, wait_s=1.5)` and `stats`.
pub trait TargetFinder: Send + Sync {
    fn find<'a>(&'a self, target: &'a str, wait_s: f64) -> BoxFut<'a, Result<Option<Found>, PyErr>>;
    /// `dict(resolver.stats)`
    fn stats(&self) -> Value;
}

/// Hits per tier.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Stats {
    pub ax: i64,
    pub ax_choice: i64,
    pub grounder: i64,
    pub miss: i64,
}

impl Stats {
    pub fn to_value(&self) -> Value {
        json!({"ax": self.ax, "ax_choice": self.ax_choice, "grounder": self.grounder, "miss": self.miss})
    }
}

/// Tiers: AX fuzzy match (free, ms) -> a choice question over the numbered AX table (Decisions API, text only) ->
/// pixel grounder on the frame.
pub struct Resolver {
    pub ax_query: Option<AxQuery>,
    pub elements: Option<Arc<ElementStore>>,
    pub grounder: Option<Arc<dyn Grounder>>,
    pub frame: FrameSource,
    /// A Decider; None disables the choice tier.
    pub chooser: Option<Arc<dyn Decider>>,
    pub max_choices: usize,
    /// AX_POLL_S (the Python tests patch the module constant).
    pub ax_poll_s: f64,
    stats: Mutex<Stats>,
}

impl Resolver {
    pub fn new(
        ax_query: Option<AxQuery>,
        grounder: Option<Arc<dyn Grounder>>,
        frame: FrameSource,
        chooser: Option<Arc<dyn Decider>>,
        elements: Option<Arc<ElementStore>>,
    ) -> Resolver {
        Resolver {
            ax_query,
            elements,
            grounder,
            frame,
            chooser,
            max_choices: 40,
            ax_poll_s: AX_POLL_S,
            stats: Mutex::new(Stats::default()),
        }
    }

    pub fn stats_snapshot(&self) -> Stats {
        *self.stats.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn bump(&self, f: impl FnOnce(&mut Stats)) {
        f(&mut self.stats.lock().unwrap_or_else(|e| e.into_inner()));
    }

    fn found(c: &Value, via: &str, t0: tokio::time::Instant, score: f64) -> Result<Found, PyErr> {
        let key = |k: &str| -> Result<&Value, PyErr> { c.get(k).ok_or_else(|| PyErr::new("KeyError", repr(k))) };
        let (x, w, y, h) = (key("x")?, key("w")?, key("y")?, key("h")?);
        let centre = |a: &Value, b: &Value| -> Result<i64, PyErr> {
            let b = number(b).ok_or_else(|| {
                PyErr::new(
                    "TypeError",
                    format!("unsupported operand type(s) for /: '{}' and 'int'", type_name(b)),
                )
            })?;
            let a = number(a).ok_or_else(|| {
                PyErr::new(
                    "TypeError",
                    format!("unsupported operand type(s) for +: '{}' and 'float'", type_name(a)),
                )
            })?;
            Ok((a + b / 2.0).trunc() as i64)
        };
        Ok(Found {
            x: centre(x, w)?,
            y: centre(y, h)?,
            label: describe(c),
            via: via.to_string(),
            ms: t0.elapsed().as_secs_f64() * 1000.0,
            score,
            role: role_of(c),
        })
    }

    /// The numbered options of the choice question (reading order), and the candidates they name.
    pub fn choice_options(&self, cands: &[Value]) -> Result<(Vec<String>, Vec<Value>), PyErr> {
        let mut usable = Vec::new();
        for c in cands {
            let gt0 = |k: &str| -> Result<bool, PyErr> {
                get_num(c, k, 0.0).map(|v| v > 0.0).map_err(|t| {
                    PyErr::new(
                        "TypeError",
                        format!("'>' not supported between instances of '{t}' and 'int'"),
                    )
                })
            };
            if gt0("w")? && gt0("h")? {
                usable.push(c.clone());
            }
        }
        usable.truncate(self.max_choices);
        // Reading order, numbered, so "second" and "below X" are answerable.
        let mut keyed = Vec::with_capacity(usable.len());
        for c in usable {
            keyed.push((reading_key(&c)?, c));
        }
        keyed.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
        let usable: Vec<Value> = keyed.into_iter().map(|(_, c)| c).collect();
        let mut options = Vec::with_capacity(usable.len() + 1);
        for (i, c) in usable.iter().enumerate() {
            let mut o = format!("{}. {}", i + 1, describe(c));
            if let Some(v) = c.get("value").filter(|v| truthy(Some(v))) {
                o.push_str(" = ");
                o.push_str(&value_head_repr(v)?);
            }
            options.push(o);
        }
        options.push("none of these".to_string());
        Ok((options, usable))
    }

    async fn choose(&self, target: &str, cands: &[Value]) -> Result<Option<Value>, PyErr> {
        let (options, usable) = self.choice_options(cands)?;
        if usable.is_empty() {
            return Ok(None);
        }
        let q = Question::new(
            "target",
            "choice",
            format!(
                "Elements of the app on screen, in reading order (top to bottom). Which one does the user mean by: {}?",
                repr(target)
            ),
        )
        .with_options(options.clone());
        let Some(chooser) = self.chooser.as_ref() else {
            return Ok(None);
        };
        let qs = [q];
        let answers = match tokio::time::timeout(Duration::from_secs(6), chooser.decide(&qs, "", &[], None)).await {
            Ok(Ok(a)) => a,
            _ => return Ok(None),
        };
        let Some(a) = answers.first() else {
            return Ok(None);
        };
        let Some(choice) = a.choice.as_deref().filter(|c| !c.is_empty() && *c != "none of these") else {
            return Ok(None);
        };
        let default = a.confidence.unwrap_or(1.0);
        let p = a
            .probabilities
            .as_ref()
            .and_then(|ps| ps.iter().find(|(k, _)| k == choice).map(|(_, v)| *v))
            .unwrap_or(default);
        if p < 0.4 {
            return Ok(None);
        }
        Ok(options
            .iter()
            .position(|o| o == choice)
            .and_then(|i| usable.get(i).cloned()))
    }

    /// A matching push wakes a fresh AX query; never act on the pushed coordinates.
    async fn wait_for_retry(
        &self,
        target: &str,
        previous: Option<Arc<crate::elements::ElementTable>>,
        delay: f64,
    ) -> Result<(), PyErr> {
        let Some(store) = self.elements.as_ref() else {
            tokio::time::sleep(Duration::from_secs_f64(delay.max(0.0))).await;
            return Ok(());
        };
        let wait = async {
            let mut previous = previous;
            loop {
                let table = store.next_table(previous.as_ref()).await;
                let values: Vec<Value> = table.values().cloned().collect();
                if match_ax(target, &values, 0.5)?.is_some() {
                    return Ok(());
                }
                previous = Some(table);
            }
        };
        // The table can be truncated or the client may not push one.
        match tokio::time::timeout(Duration::from_secs_f64(delay.max(0.0)), wait).await {
            Ok(r) => r,
            Err(_) => Ok(()),
        }
    }

    /// AX first (retrying briefly: the element may be about to appear), then the grounder. Python's `wait_s` default
    /// is 1.5.
    pub async fn find_target(&self, target: &str, wait_s: f64) -> Result<Option<Found>, PyErr> {
        let t0 = tokio::time::Instant::now();
        let deadline = t0 + Duration::from_secs_f64(wait_s.max(0.0));
        let mut cands: Option<Vec<Value>> = None;
        if let Some(query) = self.ax_query.as_ref() {
            loop {
                // A table can arrive while the client is answering ax.query.
                let previous = self.elements.as_ref().and_then(|e| e.latest());
                cands = query().await;
                let Some(cs) = cands.as_ref() else {
                    break; // client cannot answer AX queries
                };
                if let Some((i, s)) = match_ax(target, cs, 0.5)? {
                    self.bump(|st| st.ax += 1);
                    return Self::found(&cs[i], "ax", t0, s).map(Some);
                }
                let now = tokio::time::Instant::now();
                let remaining = if now >= deadline {
                    0.0
                } else {
                    (deadline - now).as_secs_f64()
                };
                let elapsed_past = wait_s <= 0.0 || now >= deadline;
                if elapsed_past || remaining <= 0.0 {
                    break;
                }
                self.wait_for_retry(target, previous, self.ax_poll_s.min(remaining))
                    .await?;
            }
        }
        if let Some(cs) = cands.as_ref().filter(|c| !c.is_empty())
            && self.chooser.is_some()
            && let Some(c) = self.choose(target, cs).await?
        {
            self.bump(|st| st.ax_choice += 1);
            return Self::found(&c, "ax+choice", t0, 0.8).map(Some);
        }
        let frame = (self.frame)();
        if let (Some(g), Some(frame)) = (self.grounder.as_ref(), frame) {
            let pt = match tokio::time::timeout(Duration::from_secs(15), g.locate(target, &frame)).await {
                Ok(Ok(pt)) => pt,
                _ => None,
            };
            if let Some((x, y)) = pt {
                self.bump(|st| st.grounder += 1);
                let mut f = Found::new(
                    x,
                    y,
                    target,
                    format!("grounder:{}", g.name()),
                    t0.elapsed().as_secs_f64() * 1000.0,
                );
                f.score = 0.7;
                return Ok(Some(f));
            }
        }
        self.bump(|st| st.miss += 1);
        Ok(None)
    }
}

/// `repr(c['value'][:40])`
fn value_head_repr(v: &Value) -> Result<String, PyErr> {
    match from_value(v) {
        Py::Str(s) => Ok(repr(prefix(&s, 40))),
        Py::List(l) => Ok(py_repr(&Py::List(l.into_iter().take(40).collect()))),
        Py::Dict(_) => Err(PyErr::new("KeyError", "slice(None, 40, None)")),
        other => Err(PyErr::new(
            "TypeError",
            format!("'{}' object is not subscriptable", other.type_name()),
        )),
    }
}

impl TargetFinder for Resolver {
    fn find<'a>(&'a self, target: &'a str, wait_s: f64) -> BoxFut<'a, Result<Option<Found>, PyErr>> {
        Box::pin(self.find_target(target, wait_s))
    }

    fn stats(&self) -> Value {
        self.stats_snapshot().to_value()
    }
}

/// A JSON object of Python's `Found` fields, for traces and tests.
pub fn found_value(f: &Found) -> Value {
    let mut m = Map::new();
    m.insert("x".into(), f.x.into());
    m.insert("y".into(), f.y.into());
    m.insert("label".into(), f.label.clone().into());
    m.insert("via".into(), f.via.clone().into());
    m.insert("score".into(), json!(f.score));
    m.insert("role".into(), f.role.clone().into());
    Value::Object(m)
}
