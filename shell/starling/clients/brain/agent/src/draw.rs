//! Port of src/starling/draw.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Draw lines: shapes, ink and the answer card on the client's overlay.
//!
//! One line per drawing, in the same stream as click and type (docs/draw.md):
//!
//! ```text
//!     box X Y W H ["label"]        box #N ["label"]          (highlight = box)
//!     circle X Y R ["label"]       circle #N ["label"]
//!     ellipse X Y W H ["label"]    ellipse #N ["label"]
//!     line X1 Y1 X2 Y2             arrow X1 Y1 X2 Y2 ["label"]   arrow #N ["label"]
//!     stroke X1 Y1 X2 Y2 ...       (a smoothed freehand path, 2-48 points)
//!     step K X Y ["label"]         step K #N ["label"]       (numbered badge 1-99)
//!     label X Y "text"             label #N "text"           (a short tag)
//!     card X Y "text"              card #N "text"            (a glass card, \n for lines)
//!     text X Y "text"              (plain text with a halo)
//!     pen X Y DX DY [DX DY ...]    marker X Y DX DY [...]    (ink drawn at a pace:
//!                                   pen is a thin line, marker a wide highlighter;
//!                                   X Y is the start, then relative moves)
//!     erase @id | erase X Y W H    clear
//!     answer "markdown"            answer #N "..." | answer X Y "..."   (the written
//!                                   answer card: headings, lists, code, \n for lines)
//! ```
//!
//! Options after the geometry and text, in any order: `@id` (or `id=name`) names a drawing so a later line with the
//! same id replaces it and `erase @id` removes it; `color=red` or `color=#RRGGBB[AA]` (a bare colour name works too);
//! `keep` (stays until erased or cleared instead of fading after a few seconds); `icon=star.fill` (an SF Symbol on
//! labels, cards and steps); `width=N` (1-24 pt, lines and ink); `speed=N|slow|normal|fast` (ink pace in points per
//! second); `straight` (an arrow without its curve).
//!
//! Coordinates are screenshot pixels like every other line (or the 0-1000 grid, converted by `to_frame`). Every point
//! must be inside the screenshot. `#N` is an element of the turn's accessibility table: the client draws on the
//! element's frame, read again when it draws, and the drawing follows it.
//!
//! The parser half (parse, tokens, format_line, to_frame, asks_for_secret, strip_links) is Starling's own Rust port,
//! `starling_lines::draw`, re-exported here. This module adds what draw.py has beyond it: the verb sets, `Bad`,
//! `is_legacy`, `text_of`, the brain's `DrawBudget` and the `draw.event` feedback lines. Fixtures:
//! tests/fixtures/draw.json and Starling's brain/lines/tests/fixtures/lines_cases.json.

use std::collections::BTreeSet;

use serde_json::Value;

use crate::commands::Command;

pub use starling_lines::commands::unquote;
pub use starling_lines::draw::{
    COLORS, DRAW_ALIASES, ELEMENT_SHAPES, MAX_ANSWER, MAX_CARD, MAX_INK_MOVES, MAX_LABEL, MAX_SPEED, MAX_STEP,
    MAX_STROKE_POINTS, MAX_TEXT, MAX_WIDTH, MIN_ALPHA, MIN_SPEED, REFUSED_ICONS, SHAPES, alias, asks_for_secret,
    base_verb, format_line, is_any_draw_verb, is_draw_verb, parse, strip_links, to_frame, tokens,
};

/// The verbs the model writes (`set(SHAPES) | {"clear"}`). `highlight` stays its own verb (an older client draws it);
/// `box` is the same shape.
pub const DRAW_VERBS: &[&str] = &[
    "box", "highlight", "circle", "ellipse", "line", "arrow", "stroke", "step", "label", "card", "text", "pen",
    "marker", "erase", "answer", "clear",
];

/// Shapes drawn on an element of the turn's table (`{f"el_{s}" for s in ELEMENT_SHAPES}`).
pub const ELEMENT_DRAW_VERBS: &[&str] = &[
    "el_box", "el_highlight", "el_circle", "el_ellipse", "el_arrow", "el_step", "el_label", "el_card", "el_answer",
];

/// `DRAW_VERBS | ELEMENT_DRAW_VERBS`.
pub const ALL_DRAW_VERBS: &[&str] = &[
    "box", "highlight", "circle", "ellipse", "line", "arrow", "stroke", "step", "label", "card", "text", "pen",
    "marker", "erase", "answer", "clear", "el_box", "el_highlight", "el_circle", "el_ellipse", "el_arrow", "el_step",
    "el_label", "el_card", "el_answer",
];

/// What every client has drawn since v1: these, with no option, label or element, go to clients without the `draw`
/// capability too.
pub const LEGACY_KEYS: &[(&str, &[&str])] = &[
    ("circle", &["x", "y", "r"]),
    ("arrow", &["x1", "y1", "x2", "y2"]),
    ("highlight", &["x", "y", "w", "h"]),
    ("clear", &[]),
];

pub const SPEED_PRESETS: &[(&str, i64)] = &[("slow", 300), ("normal", 700), ("fast", 1600)];
pub const LABELED: &[&str] = &["box", "highlight", "circle", "ellipse", "arrow", "step"];
pub const NEEDS_TEXT: &[&str] = &["label", "card", "text", "answer"];
pub const WIDTHS: &[&str] = &["line", "arrow", "stroke", "pen", "marker", "box", "highlight", "circle", "ellipse"];
pub const ICONS: &[&str] = &["label", "card", "step", "answer"];
pub const PACED: &[&str] = &["stroke", "pen", "marker"];

/// A draw line that cannot be drawn, and why (draw.py's `Bad`). [`tokens`] gives it as its `Err`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Bad {
    pub reason: String,
}

/// True for the four v1 ink lines with nothing new on them: every client draws these.
pub fn is_legacy(cmd: &Command) -> bool {
    match LEGACY_KEYS.iter().find(|(v, _)| *v == cmd.verb) {
        Some((_, keys)) => cmd.args.keys().all(|k| keys.contains(&k.as_str())),
        None => false,
    }
}

fn nonempty_str(v: Option<&Value>) -> Option<&str> {
    match v {
        Some(Value::String(s)) if !s.is_empty() => Some(s),
        _ => None,
    }
}

/// The words a draw line shows (labels, cards, answers), for history and logs.
pub fn text_of(cmd: &Command) -> String {
    nonempty_str(cmd.args.get("text"))
        .or_else(|| nonempty_str(cmd.args.get("label")))
        .unwrap_or("")
        .to_string()
}

// ------------------------------------------------------------------ limits

fn truthy(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) | Some(Value::Bool(false)) => false,
        Some(Value::Bool(true)) => true,
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Number(n)) => n.as_f64() != Some(0.0),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::Object(o)) => !o.is_empty(),
    }
}

/// What the brain lets a model draw, before any line reaches the client.
///
/// - `per_turn` draw lines in one model turn,
/// - `per_window` in any `window_s` seconds (a stuck model cannot flood),
/// - `max_kept` kept drawings at once (`clear` and `erase` free them).
///
/// The client keeps its own limits too (shapes on screen, secure fields).
#[derive(Debug, Clone, PartialEq)]
pub struct DrawBudget {
    pub per_turn: usize,
    pub per_window: usize,
    pub window_s: f64,
    pub max_kept: usize,
    pub answers_per_turn: usize,
    pub times: Vec<f64>,
    pub turn_count: usize,
    pub turn_answers: usize,
    pub kept: BTreeSet<String>,
    pub kept_anonymous: usize,
}

impl Default for DrawBudget {
    fn default() -> DrawBudget {
        DrawBudget {
            per_turn: 12,
            per_window: 24,
            window_s: 10.0,
            max_kept: 8,
            answers_per_turn: 2,
            times: vec![],
            turn_count: 0,
            turn_answers: 0,
            kept: BTreeSet::new(),
            kept_anonymous: 0,
        }
    }
}

impl DrawBudget {
    pub fn new_turn(&mut self) {
        self.turn_count = 0;
        self.turn_answers = 0;
    }

    /// None when the line may go out (and it is counted), else why not.
    pub fn check(&mut self, cmd: &Command, now: f64) -> Option<String> {
        let verb = base_verb(&cmd.verb);
        if verb == "clear" {
            self.kept.clear();
            self.kept_anonymous = 0;
            return None;
        }
        if verb == "erase" {
            if let Some(Value::String(id)) = cmd.args.get("id") {
                self.kept.remove(id);
            }
            return None;
        }
        let window = self.window_s;
        self.times.retain(|t| now - t < window);
        if self.turn_count >= self.per_turn {
            return Some(format!(
                "too many drawings this turn (at most {}); clear or erase first",
                self.per_turn
            ));
        }
        if self.times.len() >= self.per_window {
            return Some(format!(
                "drawing too fast (at most {} in {:.0} s)",
                self.per_window, self.window_s
            ));
        }
        if verb == "answer" && self.turn_answers >= self.answers_per_turn {
            return Some(format!("at most {} answer cards per turn", self.answers_per_turn));
        }
        if truthy(cmd.args.get("keep")) {
            let name = match cmd.args.get("id") {
                Some(Value::String(s)) => Some(s.clone()),
                _ => None,
            };
            let named_kept = name.as_ref().is_some_and(|n| self.kept.contains(n));
            if !named_kept && self.kept.len() + self.kept_anonymous >= self.max_kept {
                return Some(format!("at most {} kept drawings; erase or clear first", self.max_kept));
            }
            match name {
                Some(n) if !n.is_empty() => {
                    self.kept.insert(n);
                }
                _ => self.kept_anonymous += 1,
            }
        } else if let Some(Value::String(id)) = cmd.args.get("id")
            && !id.is_empty()
        {
            self.kept.remove(id); // redrawn without keep: it fades now
        }
        self.turn_count += 1;
        self.turn_answers += usize::from(verb == "answer");
        self.times.push(now);
        None
    }

    /// The user wiped the drawings (Esc, menu): nothing is kept any more.
    pub fn cleared(&mut self) {
        self.kept.clear();
        self.kept_anonymous = 0;
    }

    /// A kept line counted by `check` never stayed on screen (the gate or the client refused it): its kept slot is
    /// free again.
    pub fn release(&mut self, cmd: &Command) {
        if !truthy(cmd.args.get("keep")) || ["clear", "erase"].contains(&base_verb(&cmd.verb)) {
            return;
        }
        match cmd.args.get("id") {
            Some(Value::String(id)) if !id.is_empty() => {
                self.kept.remove(id);
            }
            _ => {
                if self.kept_anonymous > 0 {
                    self.kept_anonymous -= 1;
                }
            }
        }
    }

    /// The user dismissed drawings (click, menu): named ones free their kept slot; an unnamed one frees one unnamed
    /// slot.
    pub fn dismissed<S: AsRef<str>>(&mut self, ids: &[S]) {
        if !ids.is_empty() {
            for id in ids {
                self.kept.remove(id.as_ref());
            }
        } else if self.kept_anonymous > 0 {
            self.kept_anonymous -= 1;
        }
    }
}

/// What the client reports back (`draw.event`), as feedback lines for the model.
pub const EVENT_KINDS: [&str; 5] = ["cleared", "dismissed", "moved", "paused", "resumed"];

/// One planner feedback line for a `draw.event` from the client (`by`: "user" when the Python leaves it out).
pub fn feedback_line<S: AsRef<str>>(kind: &str, ids: Option<&[S]>, by: &str) -> String {
    let names: Vec<String> = ids.unwrap_or(&[]).iter().map(|i| format!("@{}", i.as_ref())).collect();
    let names = if names.is_empty() {
        "a drawing".to_string()
    } else {
        names.join(", ")
    };
    match kind {
        "cleared" => {
            if by == "user" {
                "The user cleared your drawings. Do not draw them again unless asked.".into()
            } else {
                "Your drawings were cleared.".into()
            }
        }
        "dismissed" => {
            if by == "client" {
                format!("The client removed {names}.")
            } else {
                format!("The user dismissed {names}. Do not draw it again unless asked.")
            }
        }
        "moved" => format!("{names} moved with its window or element: the screen changed, look again before clicking."),
        "paused" => {
            "The user paused drawing: draw lines are not shown until they turn it back on. Answer with say.".into()
        }
        "resumed" => "Drawing is back on.".into(),
        _ => format!("drawing event {kind}"),
    }
}
