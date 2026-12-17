//! Port of src/starling/commands.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Line-command grammar, incremental parser and validation.
//!
//! One command per line; a line is executed as soon as its newline arrives.
//!
//! ```text
//!     move X Y            click X Y [left|right|middle] [xN]     double X Y
//!     drag X1 Y1 X2 Y2    scroll X Y DX DY                        type "text"
//!     press KEY[+KEY]     hold KEY | release KEY                  wait MS
//!     hold mouse [left|right|middle] | release mouse
//!     inspect X Y W H     say "short spoken reply"                done "summary"
//!     task add "..." | task activate ID | task done ID | note "..."
//!     point "Click the Apply button"   (hand one mouse step to the pointer lane)
//!     open "Safari" | open "Downloads"  (open or bring forward an app, or open a
//!                                        folder; the client resolves the name)
//!     copy X Y W H        (copy that part of the screenshot to the clipboard as
//!                          an image; the brain crops the frame, the client only
//!                          puts the picture on the clipboard)
//!     press #N | click #N  type #N "text"  focus #N   (act on element N of the
//!                                                      accessibility table)
//!     point X Y ["label"] | point #N ["label"]        (Guide: show, never act)
//!     circle X Y R    arrow X1 Y1 X2 Y2    highlight X Y W H    clear
//!     box, ellipse, line, stroke, step, label, card, text, pen, marker, erase,
//!     answer                                          (drawings and the answer
//!                                                      card on the overlay, see
//!                                                      draw.rs; an `ink ` prefix
//!                                                      is accepted)
//! ```
//!
//! Coordinates are screenshot pixels. Element lines are valid only when the parser has the element table the model
//! was shown (`elements`); the id must be in it. They carry no coordinates: the client acts on the element itself. The
//! parser is lenient with what models actually write: bullets, numbering, backticks, code fences, commas between
//! numbers, `click(10, 20)` and smart quotes are accepted. Prose lines that do not start with a verb are ignored (kept
//! in `LineParser.prose`).
//!
//! The grammar itself (parse_line, LineParser, the 0-1000 grid, quote and unquote) is Starling's own Rust port,
//! `starling_lines::commands`, re-exported here; it reads key names for an explicit host. This module adds what
//! commands.py has beyond it: the verb sets the brain decides with (MUTATING, GUIDE_VERBS, ...), the element helpers,
//! `describe_command`, `parse_line`, `LineParser` and `parse_all` reading key names as the brain's host does (Python's
//! `sys.platform`, [`crate::act::keys::windows_keys`]), `coordinate_space` and `model_space`. Fixtures:
//! tests/fixtures/commands.json and Starling's brain/lines/tests/fixtures/lines_cases.json.

use std::ops::{Deref, DerefMut};
use std::sync::OnceLock;

use starling_pycompat::re::PyRe;
use starling_pycompat::text::{lower, prefix, repr, strip};
use serde_json::Value;

pub use starling_lines::commands::{
    Bounds, Command, ELEMENT_VERBS, Elements, GRID, MAX_ELEMENT_ID, MAX_LABEL_CHARS, MAX_OPEN_CHARS, MAX_POINT_CHARS,
    MAX_TYPE_CHARS, MAX_WAIT_MS, MIN_COPY_PX, NAME_KEYS, NORM1000, POINTER, PIXELS, Parsed, RECT_VERBS, Rejected,
    STRING_VERBS, element_name, format_command, grid_len_to_px, grid_to_frame, grid_to_px, quote, unquote,
};
/// Murmur: the app's own verbs (`murmur "<request>"`); empty by default.
pub use starling_lines::commands::{MAX_APP_CHARS, app_verbs, is_app_verb, set_app_verbs};
/// `parse_line` for an explicit host: `windows_keys` reads key names as a Windows brain does.
pub use starling_lines::commands::parse_line as parse_line_as;
/// `LineParser` for an explicit host (the grammar's own type, which [`LineParser`] wraps).
pub use starling_lines::commands::LineParser as HostLineParser;

/// Every drawing verb (draw.py); the `ink ` prefix takes any of them.
pub const INK_VERBS: &[&str] = crate::draw::DRAW_VERBS;

/// Every verb a line may start with (`VERBS | INK_VERBS`).
pub const VERBS: &[&str] = &[
    "move", "click", "double", "drag", "scroll", "type", "press", "hold", "release", "wait", "inspect", "say", "done",
    "task", "note", "point", "focus", "open", "ink", "copy", // the drawing verbs:
    "box", "highlight", "circle", "ellipse", "line", "arrow", "stroke", "step", "label", "card", "text", "pen",
    "marker", "erase", "answer", "clear",
];

/// What models write for a verb (`VERB_ALIASES | draw.DRAW_ALIASES`).
pub const VERB_ALIASES: &[(&str, &str)] = &[
    ("doubleclick", "double"),
    ("double_click", "double"),
    ("dblclick", "double"),
    ("rightclick", "click"),
    ("right_click", "click"),
    ("mouse_move", "move"),
    ("hover", "move"),
    ("key", "press"),
    ("hotkey", "press"),
    ("keypress", "press"),
    ("sleep", "wait"),
    ("finish", "done"),
    ("write", "type"),
    ("rect", "box"),
    ("rectangle", "box"),
    ("oval", "ellipse"),
    ("polyline", "stroke"),
    ("highlighter", "marker"),
    ("badge", "step"),
    ("eraser", "erase"),
    ("callout", "card"),
];

/// Commands that change the outside world (used by safety and timing).
pub const MUTATING: &[&str] = &[
    "click", "double", "drag", "type", "press", "hold", "scroll", "open", "copy", "el_press", "el_type", "el_focus",
];

/// Mouse drawing in one turn, enforced by the brain where lines run (not only said in the prompt): at most this many
/// strokes (a `drag` line, or a `hold mouse` ... `release mouse` path), and at most this many `move` points while the
/// button is held. Past either, the rest of the turn is skipped (a release that lets go of a held button still runs)
/// and the model goes on next turn.
pub const MAX_STROKES_PER_TURN: usize = 6;
pub const MAX_STROKE_POINTS: usize = 40;

/// Guide mode shows, it never acts: `point X Y` (point_at), `point #N` (el_point), drawings and the answer card only
/// draw on the client's overlay (`{"point_at", "el_point"} | draw.ALL_DRAW_VERBS`).
pub const SHOW_VERBS: &[&str] = &[
    "point_at", "el_point", // draw.ALL_DRAW_VERBS:
    "box", "highlight", "circle", "ellipse", "line", "arrow", "stroke", "step", "label", "card", "text", "pen",
    "marker", "erase", "answer", "clear", "el_box", "el_highlight", "el_circle", "el_ellipse", "el_arrow", "el_step",
    "el_label", "el_card", "el_answer",
];

/// Element-id lines the client resolves in its table, acting or not
/// (`ELEMENT_VERBS | {"el_point"} | draw.ELEMENT_DRAW_VERBS`).
pub const ELEMENT_REF_VERBS: &[&str] = &[
    "el_press", "el_type", "el_focus", "el_point", "el_box", "el_highlight", "el_circle", "el_ellipse", "el_arrow",
    "el_step", "el_label", "el_card", "el_answer",
];

/// Lines with screenshot coordinates (grid conversion, stale checks).
pub const COORD_VERBS: &[&str] = &[
    "move", "click", "double", "drag", "scroll", "inspect", "point_at", "circle", "arrow", "highlight", "copy",
];

/// Everything Guide mode lets through. Anything else (including `open`) is refused in code (brain and client), so a
/// verb added later is refused until it is listed here (`{"say", "done", "note", "task", "wait", "inspect"} |
/// SHOW_VERBS`).
pub const GUIDE_VERBS: &[&str] = &[
    "say", "done", "note", "task", "wait", "inspect", // SHOW_VERBS:
    "point_at", "el_point", "box", "highlight", "circle", "ellipse", "line", "arrow", "stroke", "step", "label",
    "card", "text", "pen", "marker", "erase", "answer", "clear", "el_box", "el_highlight", "el_circle", "el_ellipse",
    "el_arrow", "el_step", "el_label", "el_card", "el_answer",
];

/// How a model writes X and Y. "pixels": screenshot pixels (the grammar's native space). "norm1000": a 0-1000 grid
/// over the screenshot, x then y, used by Gemini and Qwen3-VL. Lines in "norm1000" are validated on the grid, then
/// converted to the frame's pixels (the whole display or the app crop, whichever the frame is) and rewritten, so the
/// safety gate, the logs and the client only ever see pixels.
pub const COORDINATE_SPACES: [&str; 2] = [PIXELS, NORM1000];

/// `Command.summary()`: what commands.py's dataclass has beyond the grammar's struct.
pub trait CommandExt {
    /// The line, as the planner loop logs it.
    fn summary(&self) -> &str;
}

impl CommandExt for Command {
    fn summary(&self) -> &str {
        &self.raw
    }
}

/// Python truthiness of a JSON value (`bool(x)`).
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

/// `repr(x)` of a float as Python writes it: "1.0", "1e+16", "1e-05", "inf", "nan".
fn py_float(f: f64) -> String {
    if f.is_nan() {
        return "nan".into();
    }
    if f.is_infinite() {
        return if f > 0.0 { "inf".into() } else { "-inf".into() };
    }
    // Rust's Debug form is the shortest round-trip one, with an exponent from the same thresholds as Python's.
    let s = format!("{f:?}");
    match s.split_once('e') {
        Some((mant, exp)) => {
            let (sign, digits) = exp.strip_prefix('-').map_or(("+", exp), |d| ("-", d));
            format!("{mant}e{sign}{digits:0>2}")
        }
        None => s,
    }
}

/// `str(x)` of a JSON value, as Python prints the value json.loads gives.
fn py_str(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Bool(true) => "True".into(),
        Value::Bool(false) => "False".into(),
        Value::Null => "None".into(),
        Value::Number(n) => match n.as_i64() {
            Some(i) => i.to_string(),
            None => n.as_u64().map_or_else(|| py_float(n.as_f64().unwrap_or(f64::NAN)), |u| u.to_string()),
        },
        other => other.to_string(),
    }
}

/// AXButton -> button, AXTextField -> textfield.
pub fn element_role(el: &Value) -> String {
    let r = el.get("role").filter(|v| truthy(Some(v))).map(py_str).unwrap_or_default();
    let r = r.strip_prefix("AX").unwrap_or(&r);
    let r = lower(r);
    if r.is_empty() { "element".into() } else { r }
}

/// `button "Send"`; an unnamed element by its nearest named ancestor (`button in "Message actions"`). Untrusted app
/// text, name capped at 80.
pub fn element_describe(el: &Value) -> String {
    let name = element_name(el);
    if !name.is_empty() {
        return format!("{} {}", element_role(el), quote(prefix(&name, 80)));
    }
    if let Some(Value::String(ancestor)) = el.get("ancestor") {
        let a = strip(ancestor);
        if !a.is_empty() {
            return format!("{} in {}", element_role(el), quote(prefix(a, 80)));
        }
    }
    element_role(el)
}

/// Every name the element goes by, for the safety gate's name floor: all of title, label, placeholder, help and id
/// (an icon button titled "🗑" may have id "delete-button"), and the nearest named ancestor when the element has no
/// name of its own.
pub fn element_names(el: &Value) -> Vec<String> {
    let mut out: Vec<String> = NAME_KEYS
        .iter()
        .filter_map(|k| match el.get(*k) {
            Some(Value::String(v)) if !strip(v).is_empty() => Some(strip(v).to_string()),
            _ => None,
        })
        .collect();
    if out.is_empty()
        && let Some(Value::String(a)) = el.get("ancestor")
        && !strip(a).is_empty()
    {
        out.push(strip(a).to_string());
    }
    out
}

/// The title and text of the dialog, sheet or alert the element sits in (`Delete "Report 12"? This cannot be
/// undone.`), or "".
pub fn element_dialog(el: &Value) -> String {
    match el.get("dialog") {
        Some(Value::String(d)) => strip(d).to_string(),
        _ => String::new(),
    }
}

/// The element an element-id line stands for (`args["element"]`), or None for other commands.
pub fn command_element(cmd: &Command) -> Option<&Value> {
    if ELEMENT_REF_VERBS.contains(&cmd.verb.as_str()) {
        cmd.args.get("element")
    } else {
        None
    }
}

/// What an element id stands for: `button "Send"` (name capped at 80 characters), or "" for other commands. Role and
/// name come from the target app, so callers treat this as untrusted app text.
pub fn element_text(cmd: &Command) -> String {
    match command_element(cmd) {
        Some(el) if truthy(Some(el)) => element_describe(el),
        _ => String::new(),
    }
}

/// The line plus what an element id stands for, for the confirmation pill and logs: `press #12 (button "Send")`.
pub fn describe_command(cmd: &Command) -> String {
    let what = element_text(cmd);
    if what.is_empty() {
        cmd.raw.clone()
    } else {
        format!("{} ({what})", cmd.raw)
    }
}

/// Parse one line. Returns None for blank lines and prose.
///
/// `elements`: the element table the model was shown this turn (an [`crate::elements::ElementTable`]'s
/// [`as_elements`](crate::elements::ElementTable::as_elements), or a plain map with a null `table`). Without it,
/// element lines are rejected so the model falls back to coordinates. Key names are read as the brain's host reads
/// them ([`crate::act::keys::windows_keys`]).
pub fn parse_line(
    line: &str,
    width: Option<i64>,
    height: Option<i64>,
    index: i64,
    elements: Option<&Elements>,
) -> Option<Parsed> {
    parse_line_as(line, width, height, index, elements, crate::act::keys::windows_keys())
}

/// Feed streamed text; get complete, validated commands back immediately.
///
/// `width`/`height` are the frame's pixel size. With `space = "norm1000"` the model's numbers are read on a 0-1000
/// grid and converted to that size. The grammar's own parser ([`HostLineParser`]) with the brain's host; its fields
/// (`buffer`, `count`, `in_fence`, `prose`, `space`, `elements`) and `feed` / `flush` are reached through it.
#[derive(Debug, Clone)]
pub struct LineParser(pub HostLineParser);

impl LineParser {
    /// `LineParser(width=, height=, space=, elements=)`: Err(ValueError's message) for an unknown space, or for
    /// norm1000 without the frame's width and height (grid points that cannot be converted would reach the client as
    /// if they were pixels).
    pub fn new(
        width: Option<i64>,
        height: Option<i64>,
        space: &str,
        elements: Option<Elements>,
    ) -> Result<LineParser, String> {
        HostLineParser::new(width, height, space, elements, crate::act::keys::windows_keys()).map(LineParser)
    }

    /// [`LineParser::new`] for an explicit host.
    pub fn new_as(
        width: Option<i64>,
        height: Option<i64>,
        space: &str,
        elements: Option<Elements>,
        windows_keys: bool,
    ) -> Result<LineParser, String> {
        HostLineParser::new(width, height, space, elements, windows_keys).map(LineParser)
    }
}

impl Deref for LineParser {
    type Target = HostLineParser;

    fn deref(&self) -> &HostLineParser {
        &self.0
    }
}

impl DerefMut for LineParser {
    fn deref_mut(&mut self) -> &mut HostLineParser {
        &mut self.0
    }
}

/// Every command of `text`, as a LineParser fed it whole and flushed. Err: LineParser's refusal.
pub fn parse_all(
    text: &str,
    width: Option<i64>,
    height: Option<i64>,
    space: &str,
    elements: Option<Elements>,
) -> Result<Vec<Parsed>, String> {
    parse_all_as(text, width, height, space, elements, crate::act::keys::windows_keys())
}

/// [`parse_all`] for an explicit host.
pub fn parse_all_as(
    text: &str,
    width: Option<i64>,
    height: Option<i64>,
    space: &str,
    elements: Option<Elements>,
    windows_keys: bool,
) -> Result<Vec<Parsed>, String> {
    let mut p = LineParser::new_as(width, height, space, elements, windows_keys)?;
    let mut out = p.feed(text);
    out.extend(p.flush());
    Ok(out)
}

/// The space a planner writes coordinates in: `override_` (config) when it names a space, else the provider's own
/// `coordinate_space` (None: the provider has none, or it is not text), else pixels. Err: ValueError's message for an
/// override that is neither "auto" nor a space.
pub fn coordinate_space(provider_space: Option<&str>, override_: Option<&str>) -> Result<String, String> {
    if let Some(o) = override_.filter(|o| !o.is_empty() && *o != "auto") {
        if !COORDINATE_SPACES.contains(&o) {
            return Err(format!(
                "unknown coordinate space {}; use auto or one of ('pixels', 'norm1000')",
                repr(o)
            ));
        }
        return Ok(o.to_string());
    }
    Ok(match provider_space {
        Some(s) if COORDINATE_SPACES.contains(&s) => s.to_string(),
        _ => PIXELS.to_string(),
    })
}

/// Convention by model id, for adapters that serve many vendors' models.
pub fn model_space(model: &str) -> &'static str {
    static QWEN3_VL: OnceLock<PyRe> = OnceLock::new();
    let model = lower(model);
    // Qwen3-VL uses relative coordinates. Qwen2.5-VL uses pixels.
    let name = model.rsplit('/').next().unwrap_or(&model);
    if QWEN3_VL.get_or_init(|| PyRe::plain(r"qwen3-vl(?:$|[:-])")).match_(name).is_some() {
        return NORM1000;
    }
    if model.contains("gemini") { NORM1000 } else { PIXELS }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn floats_print_as_python_does() {
        for (f, want) in [
            (1.0, "1.0"),
            (1.5, "1.5"),
            (1e16, "1e+16"),
            (1.5e16, "1.5e+16"),
            (1e15, "1000000000000000.0"),
            (1e-5, "1e-05"),
            (0.0001, "0.0001"),
            (-2.5e-7, "-2.5e-07"),
            (1e100, "1e+100"),
        ] {
            assert_eq!(py_float(f), want);
        }
    }
}
