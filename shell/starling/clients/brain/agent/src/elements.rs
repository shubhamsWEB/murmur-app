//! Port of src/starling/elements.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Accessibility element tables from the client (`ax.elements`, PROTOCOL.md).
//!
//! The client reads the target app's accessibility tree into a numbered table (id, role, name, value, enabled, rect in
//! the frame's pixels) and pushes it when it changes. The planner gets it next to the screenshot and may act on an
//! element by id (`press #12`, `type #7 "Jev"`, `focus #3`) instead of guessing pixels. The client re-reads the element
//! before acting and refuses with `stale_target` when its role, name or frame changed since the table.
//!
//! Privacy: tables are accepted only from a client that limits capture and input to one target app; the client reads
//! only that app's process. Elements whose centre is outside the frame are dropped here as well, so nothing the
//! screenshot does not show reaches a model through the table.
//!
//! Python's `ElementTable` is a shared object: the store moves an unchanged table's `frame_seq` forward in place and
//! every holder sees it. Here the store hands out `Arc<ElementTable>` and `frame_seq` is atomic, so a holder sees the
//! same, and "is the same table" is `Arc::ptr_eq`. The elements keep the client's order (Python's dict does).
//! `asyncio.Event` waits are `tokio::sync::watch` notifications. Fixtures: tests/fixtures/elements.json.

use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use starling_pycompat::text::{is_printable, is_printable_char, prefix, round, squash};
use serde_json::{Map, Value};
use tokio::sync::watch;

use crate::commands::{Elements, element_name, element_role, quote};

/// What the prompt may carry; the client sends at most this many.
pub const MAX_ELEMENTS: usize = 150;
/// A table longer than this is refused outright.
pub const MAX_WIRE_ELEMENTS: usize = 300;
pub const MAX_TEXT: usize = 200;
pub const PROMPT_VALUE_CHARS: usize = 60;
/// help: the AX help text (tooltip); ancestor: the nearest named ancestor of an element without a name of its own;
/// dialog: the title and text of the dialog, sheet or alert around it. The safety gate reads all three.
pub const TEXT_KEYS: [&str; 8] = ["title", "label", "placeholder", "id", "value", "help", "ancestor", "dialog"];
/// layer: the open menu, popover, sheet or dialog an element sits in. The client lists those elements first; the
/// prompt marks them, so the model targets what is on top instead of a control behind it with the same name.
pub const LAYERS: [&str; 4] = ["menu", "popover", "sheet", "dialog"];
pub const ACTIONABLE: &[&str] = &[
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXMenuItem",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXDisclosureTriangle",
    "AXTab",
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
    "AXCell",
    "AXRow",
    "AXSlider",
    "AXIncrementor",
    "AXColorWell",
];

/// Format characters (`unicodedata.category(ch) == "Cf"`), from Python 3.13 (Unicode 15.1). Only non-printable
/// characters are looked up here, as in the Python.
const FORMAT_RANGES: &[(u32, u32)] = &[
    (0xAD, 0xAD),
    (0x600, 0x605),
    (0x61C, 0x61C),
    (0x6DD, 0x6DD),
    (0x70F, 0x70F),
    (0x890, 0x891),
    (0x8E2, 0x8E2),
    (0x180E, 0x180E),
    (0x200B, 0x200F),
    (0x202A, 0x202E),
    (0x2060, 0x2064),
    (0x2066, 0x206F),
    (0xFEFF, 0xFEFF),
    (0xFFF9, 0xFFFB),
    (0x110BD, 0x110BD),
    (0x110CD, 0x110CD),
    (0x13430, 0x1343F),
    (0x1BCA0, 0x1BCA3),
    (0x1D173, 0x1D17A),
    (0xE0001, 0xE0001),
    (0xE0020, 0xE007F),
];

fn is_format(c: char) -> bool {
    let cp = c as u32;
    FORMAT_RANGES.iter().any(|&(a, b)| a <= cp && cp <= b)
}

/// Printable characters kept, format characters dropped, any other one a space.
fn printable_chars(text: &str) -> String {
    text.chars()
        .filter_map(|ch| {
            if is_printable_char(ch) {
                Some(ch)
            } else if !is_format(ch) {
                Some(' ')
            } else {
                None
            }
        })
        .collect()
}

/// `_clean_text`: one line of printable text, capped; None when empty or not a string. Format characters (zero-width
/// space and joiners, soft hyphen, direction marks) are dropped rather than spaced, so "Se\u{200b}nd" reads as Send for
/// the safety gate instead of "Se nd".
pub fn clean_text(v: Option<&Value>) -> Option<String> {
    let Some(Value::String(v)) = v else {
        return None;
    };
    // Format characters are never printable. A printable label still needs its spaces collapsed before applying the
    // length cap.
    let cleaned;
    let v = if is_printable(v) {
        v.as_str()
    } else {
        cleaned = printable_chars(v);
        cleaned.as_str()
    };
    let out = prefix(&squash(v), MAX_TEXT).to_string();
    if out.is_empty() { None } else { Some(out) }
}

/// `_int`: a plain int (not a bool or a float) of 32 bits.
fn int32(v: Option<&Value>) -> Option<i64> {
    match v {
        Some(Value::Number(n)) => n.as_i64().filter(|i| (-(1i64 << 31)..(1i64 << 31)).contains(i)),
        _ => None,
    }
}

fn get_i64(el: &Value, k: &str) -> i64 {
    el.get(k).and_then(Value::as_i64).unwrap_or(0)
}

/// An `ax.elements` table: `table` is the client's id for it (element commands carry it back), `width` x `height` the
/// frame size the rects are in.
#[derive(Debug)]
pub struct ElementTable {
    pub table: String,
    frame_seq: AtomicI64,
    pub width: i64,
    pub height: i64,
    pub truncated: bool,
    /// When the table was made (`time.monotonic()`).
    pub t: f64,
    order: Vec<i64>,
    lookup: Elements,
}

impl ElementTable {
    /// `ElementTable(table, frame_seq, width, height, elements, truncated)`, the elements in the client's order (a
    /// number given twice keeps its first place and its last value, as a dict does).
    pub fn new(
        table: impl Into<String>,
        frame_seq: i64,
        width: i64,
        height: i64,
        elements: Vec<(i64, Value)>,
        truncated: bool,
    ) -> ElementTable {
        let table = table.into();
        let mut order = vec![];
        let mut lookup = Elements {
            table: Value::String(table.clone()),
            items: Default::default(),
        };
        for (n, el) in elements {
            if lookup.items.insert(n, el).is_none() {
                order.push(n);
            }
        }
        ElementTable {
            table,
            frame_seq: AtomicI64::new(frame_seq),
            width,
            height,
            truncated,
            t: crate::clock::monotonic(),
            order,
            lookup,
        }
    }

    /// The frame this table was read for (an `unchanged` update moves it forward).
    pub fn frame_seq(&self) -> i64 {
        self.frame_seq.load(Ordering::SeqCst)
    }

    pub fn set_frame_seq(&self, seq: i64) {
        self.frame_seq.store(seq, Ordering::SeqCst);
    }

    /// `table.get(n)`: element `n`, or None.
    pub fn get(&self, n: i64) -> Option<&Value> {
        self.lookup.items.get(&n)
    }

    /// `len(table)`.
    pub fn len(&self) -> usize {
        self.order.len()
    }

    pub fn is_empty(&self) -> bool {
        self.order.is_empty()
    }

    /// `n in table.elements`.
    pub fn contains(&self, n: i64) -> bool {
        self.lookup.items.contains_key(&n)
    }

    /// `table.elements.items()`, in the client's order.
    pub fn elements(&self) -> impl Iterator<Item = (i64, &Value)> + '_ {
        self.order.iter().map(|n| (*n, &self.lookup.items[n]))
    }

    /// `list(table.elements)`: the numbers, in the client's order.
    pub fn keys(&self) -> Vec<i64> {
        self.order.clone()
    }

    /// `table.elements.values()`, in the client's order.
    pub fn values(&self) -> impl Iterator<Item = &Value> + '_ {
        self.order.iter().map(|n| &self.lookup.items[n])
    }

    /// The table as the line parser reads it (`elements=` of parse_line and LineParser).
    pub fn as_elements(&self) -> &Elements {
        &self.lookup
    }

    pub fn fits(&self, width: i64, height: i64) -> bool {
        (self.width, self.height) == (width, height)
    }

    /// Compact prompt lines: `#2 button "Search" @734,144`.
    ///
    /// The point is the element's centre in the coordinate space the model writes (pixels or the 0-1000 grid), so it
    /// can match ids to the image.
    pub fn lines(&self, space: &str, limit: usize) -> Vec<String> {
        let mut out = vec![];
        for (n, el) in self.elements().take(limit) {
            let (mut cx, mut cy) = (
                get_i64(el, "x") + get_i64(el, "w").div_euclid(2),
                get_i64(el, "y") + get_i64(el, "h").div_euclid(2),
            );
            if space == "norm1000" {
                cx = round((cx * 1000) as f64 / self.width.max(1) as f64);
                cy = round((cy * 1000) as f64 / self.height.max(1) as f64);
            }
            let name = element_name(el);
            let mut line = format!("#{n} {}", element_role(el));
            if !name.is_empty() {
                line += &format!(" {}", quote(prefix(&name, PROMPT_VALUE_CHARS)));
            }
            if let Some(Value::String(value)) = el.get("value")
                && !value.is_empty()
                && *value != name
            {
                line += &format!(" = {}", quote(prefix(value, PROMPT_VALUE_CHARS)));
            }
            if el.get("enabled") == Some(&Value::Bool(false)) {
                line += " (disabled)";
            }
            if let Some(Value::String(layer)) = el.get("layer")
                && !layer.is_empty()
            {
                line += &format!(" (in open {layer})");
            }
            out.push(format!("{line} @{cx},{cy}"));
        }
        out
    }

    /// Names and values for a decision question ("App state ...").
    pub fn state_text(&self, limit: usize) -> String {
        let mut parts = vec![];
        for el in self.values().take(limit) {
            let name = element_name(el);
            let value = match el.get("value") {
                Some(Value::String(v)) if !v.is_empty() => Some(v.as_str()),
                _ => None,
            };
            if name.is_empty() && value.is_none() {
                continue;
            }
            let mut s = if name.is_empty() {
                element_role(el)
            } else {
                format!("{} {}", element_role(el), quote(prefix(&name, 40)))
            };
            if let Some(value) = value
                && value != name
            {
                s += &format!(" = {}", quote(prefix(value, PROMPT_VALUE_CHARS)));
            }
            parts.push(s);
        }
        parts.join("; ")
    }
}

impl Clone for ElementTable {
    fn clone(&self) -> ElementTable {
        ElementTable {
            table: self.table.clone(),
            frame_seq: AtomicI64::new(self.frame_seq()),
            width: self.width,
            height: self.height,
            truncated: self.truncated,
            t: self.t,
            order: self.order.clone(),
            lookup: self.lookup.clone(),
        }
    }
}

impl PartialEq for ElementTable {
    fn eq(&self, other: &ElementTable) -> bool {
        self.table == other.table
            && self.frame_seq() == other.frame_seq()
            && (self.width, self.height) == (other.width, other.height)
            && self.truncated == other.truncated
            && self.t == other.t
            && self.order == other.order
            && self.lookup == other.lookup
    }
}

impl From<&ElementTable> for Elements {
    fn from(t: &ElementTable) -> Elements {
        t.as_elements().clone()
    }
}

/// Validate an `ax.elements` payload. Err(ValueError's message) when malformed.
///
/// Keeps elements whose centre lies inside the frame and caps the table at MAX_ELEMENTS in the client's order
/// (actionable and enabled first).
pub fn parse_table(data: &Value) -> Result<ElementTable, String> {
    let (table, seq, frame, els) = (data.get("table"), data.get("frame_seq"), data.get("frame"), data.get("elements"));
    let table = match table {
        Some(Value::String(t)) if (1..=64).contains(&t.chars().count()) && is_printable(t) => t.clone(),
        _ => return Err("invalid element table id".into()),
    };
    let seq = match int32(seq) {
        Some(s) if s >= 0 => s,
        _ => return Err("invalid element table frame_seq".into()),
    };
    let (w, h) = match frame {
        Some(Value::Array(f)) if f.len() == 2 => match (int32(f.first()), int32(f.get(1))) {
            (Some(w), Some(h)) if w > 0 && h > 0 => (w, h),
            _ => return Err("invalid element table frame size".into()),
        },
        _ => return Err("invalid element table frame size".into()),
    };
    let els = match els {
        Some(Value::Array(e)) if e.len() <= MAX_WIRE_ELEMENTS => e,
        _ => return Err("invalid or oversized element list".into()),
    };
    let mut out: Vec<(i64, Value)> = vec![];
    let mut seen = std::collections::BTreeSet::new();
    for e in els {
        if !e.is_object() {
            return Err("invalid element".into());
        }
        let (n, role) = (int32(e.get("n")), clean_text(e.get("role")));
        let rect: Vec<Option<i64>> = ["x", "y", "w", "h"].iter().map(|k| int32(e.get(*k))).collect();
        let (Some(n), Some(role), [Some(x), Some(y), Some(ew), Some(eh)]) = (n, role, rect.as_slice()) else {
            return Err("invalid element".into());
        };
        if n < 1 || seen.contains(&n) {
            return Err("invalid element".into());
        }
        let (x, y, ew, eh) = (*x, *y, *ew, *eh);
        if ew <= 0 || eh <= 0 || !((0..w).contains(&(x + ew / 2)) && (0..h).contains(&(y + eh / 2))) {
            continue; // not on the frame: the model cannot see it, so it does not get it
        }
        let mut el = Map::new();
        el.insert("role".into(), Value::String(prefix(&role, 64).to_string()));
        el.insert("x".into(), x.into());
        el.insert("y".into(), y.into());
        el.insert("w".into(), ew.into());
        el.insert("h".into(), eh.into());
        for k in TEXT_KEYS {
            if let Some(v) = clean_text(e.get(k)) {
                el.insert(k.into(), Value::String(v));
            }
        }
        if e.get("enabled") == Some(&Value::Bool(false)) {
            el.insert("enabled".into(), Value::Bool(false));
        }
        if let Some(Value::String(layer)) = e.get("layer")
            && LAYERS.contains(&layer.as_str())
        {
            el.insert("layer".into(), Value::String(layer.clone()));
        }
        seen.insert(n);
        out.push((n, Value::Object(el)));
        if out.len() >= MAX_ELEMENTS {
            break;
        }
    }
    let capped = out.len() >= MAX_ELEMENTS && els.len() > out.len();
    let truncated = data.get("truncated") == Some(&Value::Bool(true)) || capped;
    Ok(ElementTable::new(table, seq, w, h, out, truncated))
}

/// Python's `==` between a JSON number (or bool) and an int.
fn py_eq_int(v: &Value, n: i64) -> bool {
    match v {
        Value::Bool(b) => i64::from(*b) == n,
        Value::Number(x) => match x.as_i64() {
            Some(i) => i == n,
            None => x.as_f64() == Some(n as f64),
        },
        _ => false,
    }
}

struct StoreState {
    latest: Option<Arc<ElementTable>>,
    received: u64,
}

/// The newest table from the client, and a way to wait for one that matches a frame (the client reads AX right after
/// it sends the frame). Shared by the session's reader and the planner: every method takes `&self`.
pub struct ElementStore {
    state: Mutex<StoreState>,
    /// Frame updates, including unchanged tables.
    changed: watch::Sender<u64>,
    /// Live lookups wait for new contents only.
    replaced: watch::Sender<u64>,
}

impl Default for ElementStore {
    fn default() -> ElementStore {
        ElementStore::new()
    }
}

impl std::fmt::Debug for ElementStore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let s = self.lock();
        f.debug_struct("ElementStore")
            .field("latest", &s.latest)
            .field("received", &s.received)
            .finish()
    }
}

impl ElementStore {
    pub fn new() -> ElementStore {
        ElementStore {
            state: Mutex::new(StoreState {
                latest: None,
                received: 0,
            }),
            changed: watch::Sender::new(0),
            replaced: watch::Sender::new(0),
        }
    }

    fn lock(&self) -> MutexGuard<'_, StoreState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// `store.latest`.
    pub fn latest(&self) -> Option<Arc<ElementTable>> {
        self.lock().latest.clone()
    }

    /// `store.received`: tables and unchanged updates taken.
    pub fn received(&self) -> u64 {
        self.lock().received
    }

    /// Take a new table (it is the latest one now). Returns it as the store holds it.
    pub fn put(&self, table: impl Into<Arc<ElementTable>>) -> Arc<ElementTable> {
        let table = table.into();
        {
            let mut s = self.lock();
            s.latest = Some(table.clone());
            s.received += 1;
        }
        self.changed.send_modify(|v| *v += 1);
        self.replaced.send_modify(|v| *v += 1);
        table
    }

    /// An `ax.elements` payload: a full table, or `unchanged: true` saying the table it names still holds for a newer
    /// frame. Err(ValueError's message) for a malformed full table.
    pub fn receive(&self, data: &Value) -> Result<(), String> {
        if data.get("unchanged") == Some(&Value::Bool(true)) {
            let moved = {
                let mut s = self.lock();
                let seq = int32(data.get("frame_seq"));
                match (&s.latest, seq) {
                    (Some(t), Some(seq))
                        if matches!(data.get("table"), Some(Value::String(id)) if *id == t.table)
                            && matches!(data.get("frame"), Some(Value::Array(f))
                                if f.len() == 2 && py_eq_int(&f[0], t.width) && py_eq_int(&f[1], t.height)) =>
                    {
                        t.frame_seq.fetch_max(seq, Ordering::SeqCst);
                        s.received += 1;
                        true
                    }
                    _ => false,
                }
            };
            if moved {
                self.changed.send_modify(|v| *v += 1);
            }
            return Ok(());
        }
        self.put(parse_table(data)?);
        Ok(())
    }

    pub fn clear(&self) {
        self.lock().latest = None;
    }

    /// The latest table when it is for a frame of this size.
    pub fn for_frame(&self, width: i64, height: i64) -> Option<Arc<ElementTable>> {
        self.lock().latest.clone().filter(|t| t.fits(width, height))
    }

    /// Wait for new contents: a table that is not `previous`. An `unchanged` update only advances frame_seq.
    pub async fn next_table(&self, previous: Option<&Arc<ElementTable>>) -> Arc<ElementTable> {
        loop {
            // Watch before looking, so a table put in between is not missed.
            let mut rx = self.replaced.subscribe();
            if let Some(t) = self.latest()
                && !previous.is_some_and(|p| Arc::ptr_eq(p, &t))
            {
                return t;
            }
            let _ = rx.changed().await;
        }
    }

    /// The newest table for this frame size, waiting (bounded by `timeout` seconds) for one read at or after frame
    /// `seq` when the newest is older. No wait before the first table ever arrives.
    pub async fn wait_for(&self, seq: i64, width: i64, height: i64, timeout: f64) -> Option<Arc<ElementTable>> {
        let start = tokio::time::Instant::now();
        loop {
            let mut rx = self.changed.subscribe();
            let (latest, received) = {
                let s = self.lock();
                (s.latest.clone(), s.received)
            };
            if latest.is_some_and(|t| t.frame_seq() >= seq) {
                break;
            }
            let left = timeout - start.elapsed().as_secs_f64();
            if left.is_nan() || left <= 0.0 || received == 0 {
                break;
            }
            let wait = std::time::Duration::try_from_secs_f64(left).unwrap_or(std::time::Duration::MAX);
            if tokio::time::timeout(wait, rx.changed()).await.is_err() {
                break;
            }
        }
        self.for_frame(width, height)
    }
}
