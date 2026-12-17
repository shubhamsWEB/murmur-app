//! Port of src/starling/act/events.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Command -> list of OS input events. Pure, so dry-run and tests see exactly
//! what live mode would post.

use starling_lines::commands::Command;
use starling_pycompat::text::{len, prefix, repr, round};
use serde_json::{Map, Value, json};

use super::keys::{flags_for, is_modifier, key_code};
use super::mapping::Mapping;

#[derive(Debug, Clone, PartialEq)]
pub struct OSEvent {
    /// mouse_move | mouse_down | mouse_up | mouse_drag | key_down | key_up | scroll | unicode | sleep
    pub kind: String,
    pub x: Option<f64>,
    pub y: Option<f64>,
    pub button: String,
    pub click_state: i64,
    pub keycode: Option<i64>,
    pub key: Option<String>,
    pub flags: u64,
    pub text: Option<String>,
    pub dx: i64,
    pub dy: i64,
    pub ms: i64,
}

impl OSEvent {
    /// `OSEvent(kind)` with the dataclass defaults.
    pub fn new(kind: &str) -> OSEvent {
        OSEvent {
            kind: kind.to_string(),
            x: None,
            y: None,
            button: "left".into(),
            click_state: 1,
            keycode: None,
            key: None,
            flags: 0,
            text: None,
            dx: 0,
            dy: 0,
            ms: 0,
        }
    }

    /// `OSEvent(kind, x, y)`.
    pub fn at(kind: &str, x: f64, y: f64) -> OSEvent {
        OSEvent {
            x: Some(x),
            y: Some(y),
            ..OSEvent::new(kind)
        }
    }

    /// `OSEvent(kind, keycode=KEY_CODES[key], key=key, flags=flags)`.
    pub fn key_event(kind: &str, key: &str, flags: u64) -> Result<OSEvent, String> {
        Ok(OSEvent {
            keycode: Some(key_code(key).ok_or_else(|| repr(key))?),
            key: Some(key.to_string()),
            flags,
            ..OSEvent::new(kind)
        })
    }

    /// `OSEvent("sleep", ms=ms)`.
    pub fn sleep(ms: i64) -> OSEvent {
        OSEvent {
            ms,
            ..OSEvent::new("sleep")
        }
    }

    pub fn with_button(mut self, button: &str) -> OSEvent {
        self.button = button.to_string();
        self
    }

    pub fn with_flags(mut self, flags: u64) -> OSEvent {
        self.flags = flags;
        self
    }

    pub fn with_click_state(mut self, n: i64) -> OSEvent {
        self.click_state = n;
        self
    }

    pub fn describe(&self) -> String {
        let k = self.kind.as_str();
        let fl = if self.flags != 0 {
            format!(" flags=0x{:x}", self.flags)
        } else {
            String::new()
        };
        if ["mouse_move", "mouse_down", "mouse_up", "mouse_drag"].contains(&k) {
            let extra = if k != "mouse_move" {
                format!(" {}", self.button)
            } else {
                String::new()
            };
            let cs = if (k == "mouse_down" || k == "mouse_up") && self.click_state > 1 {
                format!(" n={}", self.click_state)
            } else {
                String::new()
            };
            let place = match (self.x, self.y) {
                (Some(x), Some(y)) => format!("{x:.1},{y:.1}"),
                _ => "cursor".into(),
            };
            return format!("{k}({place}){extra}{cs}{fl}");
        }
        if k == "key_down" || k == "key_up" {
            let key = self.key.as_deref().unwrap_or("None");
            return format!("{k}({key}=0x{:02x}){fl}", self.keycode.unwrap_or(0));
        }
        if k == "scroll" {
            return format!(
                "scroll({:.1},{:.1} dx={} dy={})",
                self.x.unwrap_or(f64::NAN),
                self.y.unwrap_or(f64::NAN),
                self.dx,
                self.dy
            );
        }
        if k == "unicode" {
            let t = self.text.as_deref().unwrap_or("");
            let more = if len(t) > 40 { "..." } else { "" };
            return format!("unicode({}{more})", repr(prefix(t, 40)));
        }
        if k == "sleep" {
            return format!("sleep({}ms)", self.ms);
        }
        k.to_string()
    }

    /// `dataclasses.asdict(event)`.
    pub fn to_json(&self) -> Value {
        json!({
            "kind": self.kind, "x": self.x, "y": self.y, "button": self.button, "click_state": self.click_state,
            "keycode": self.keycode, "key": self.key, "flags": self.flags, "text": self.text, "dx": self.dx,
            "dy": self.dy, "ms": self.ms,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct HeldState {
    /// In press order.
    pub keys: Vec<String>,
    pub button: Option<String>,
}

impl HeldState {
    pub fn new() -> HeldState {
        HeldState::default()
    }

    pub fn modifiers(&self) -> Vec<String> {
        self.keys.iter().filter(|k| is_modifier(k)).cloned().collect()
    }

    pub fn flags(&self) -> u64 {
        flags_for(&self.modifiers())
    }

    pub fn describe(&self) -> String {
        let mut parts = self.keys.clone();
        if let Some(b) = self.button.as_deref().filter(|b| !b.is_empty()) {
            parts.push(format!("mouse:{b}"));
        }
        if parts.is_empty() {
            "none".into()
        } else {
            parts.join(", ")
        }
    }

    /// `if held.button:` (an empty name counts as no button, as in Python).
    pub fn has_button(&self) -> bool {
        self.button.as_deref().is_some_and(|b| !b.is_empty())
    }
}

/// Pixels per scroll "line" in the screenshot space the model sees.
pub const SCROLL_PX_PER_LINE: i64 = 40;
/// CGEventKeyboardSetUnicodeString handles up to 20 UTF-16 units.
pub const TYPE_CHUNK: usize = 20;

/// `a[k]`: Python's KeyError text when it is missing.
fn arg<'a>(a: &'a Map<String, Value>, k: &str) -> Result<&'a Value, String> {
    a.get(k).ok_or_else(|| repr(k))
}

fn num(a: &Map<String, Value>, k: &str) -> Result<f64, String> {
    arg(a, k)?.as_f64().ok_or_else(|| format!("{k} is not a number"))
}

fn text<'a>(a: &'a Map<String, Value>, k: &str) -> Result<&'a str, String> {
    arg(a, k)?.as_str().ok_or_else(|| format!("{k} is not a string"))
}

fn truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64().is_some_and(|f| f != 0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

/// `-round(d / SCROLL_PX_PER_LINE) if d else 0`, then at least one line for a nonzero delta.
fn scroll_lines(d: f64) -> i64 {
    if d == 0.0 {
        return 0;
    }
    let lines = -round(d / SCROLL_PX_PER_LINE as f64);
    if lines == 0 {
        if d > 0.0 { -1 } else { 1 }
    } else {
        lines
    }
}

/// Translate one command. Mutates `held` for hold/release. Errors are the Python exception's text
/// (`str(exc)`): "pointer command without a frame mapping", a missing argument's `KeyError`.
pub fn plan_events(cmd: &Command, mapping: Option<&Mapping>, held: &mut HeldState) -> Result<Vec<OSEvent>, String> {
    let a = &cmd.args;
    let f = held.flags();
    let v = cmd.verb.as_str();
    let pointer = ["move", "click", "double", "scroll", "drag"].contains(&v);
    let m = match mapping {
        Some(m) => Some(m),
        None if pointer => return Err("pointer command without a frame mapping".into()),
        None => None,
    };
    let global = |xk: &str, yk: &str| -> Result<(f64, f64), String> {
        let m = m.ok_or("pointer command without a frame mapping")?;
        m.try_to_global(num(a, xk)?, num(a, yk)?)
    };

    if v == "move" {
        let (x, y) = global("x", "y")?;
        if let Some(b) = held.button.clone().filter(|b| !b.is_empty()) {
            // moving with a held button is a drag
            return Ok(vec![OSEvent::at("mouse_drag", x, y).with_button(&b).with_flags(f)]);
        }
        return Ok(vec![OSEvent::at("mouse_move", x, y).with_flags(f)]);
    }

    if v == "click" || v == "double" {
        let (x, y) = global("x", "y")?;
        let button = match a.get("button") {
            Some(b) => b.as_str().ok_or("button is not a string")?.to_string(),
            None => "left".into(),
        };
        let count = if v == "double" {
            2
        } else {
            match a.get("count") {
                Some(c) => c.as_i64().ok_or("count is not an integer")?,
                None => 1,
            }
        };
        let mut evs = vec![OSEvent::at("mouse_move", x, y).with_flags(f)];
        for n in 1..=count {
            evs.push(
                OSEvent::at("mouse_down", x, y)
                    .with_button(&button)
                    .with_click_state(n)
                    .with_flags(f),
            );
            evs.push(
                OSEvent::at("mouse_up", x, y)
                    .with_button(&button)
                    .with_click_state(n)
                    .with_flags(f),
            );
        }
        return Ok(evs);
    }

    if v == "drag" {
        let (x1, y1) = global("x1", "y1")?;
        let (x2, y2) = global("x2", "y2")?;
        let mut evs = vec![
            OSEvent::at("mouse_move", x1, y1).with_flags(f),
            OSEvent::at("mouse_down", x1, y1).with_flags(f),
            OSEvent::sleep(50),
        ];
        let steps = 8;
        for i in 1..=steps {
            let (i, s) = (i as f64, steps as f64);
            evs.push(OSEvent::at("mouse_drag", x1 + (x2 - x1) * i / s, y1 + (y2 - y1) * i / s).with_flags(f));
            evs.push(OSEvent::sleep(12));
        }
        evs.push(OSEvent::at("mouse_up", x2, y2).with_flags(f));
        return Ok(evs);
    }

    if v == "scroll" {
        let (x, y) = global("x", "y")?;
        // Model gives pixel deltas in screenshot space (positive dy = content moves
        // down the page, i.e. scroll down). CGEvent line units: negative = down.
        let dy = if truthy(arg(a, "dy")?) { num(a, "dy")? } else { 0.0 };
        let dx = if truthy(arg(a, "dx")?) { num(a, "dx")? } else { 0.0 };
        let mut sc = OSEvent::at("scroll", x, y).with_flags(f);
        sc.dx = scroll_lines(dx);
        sc.dy = scroll_lines(dy);
        return Ok(vec![OSEvent::at("mouse_move", x, y).with_flags(f), sc]);
    }

    if v == "type" {
        let t = text(a, "text")?;
        let chars: Vec<char> = t.chars().collect();
        return Ok(chars
            .chunks(TYPE_CHUNK)
            .map(|c| OSEvent {
                text: Some(c.iter().collect()),
                flags: f,
                ..OSEvent::new("unicode")
            })
            .collect());
    }

    if v == "press" {
        let keys: Vec<String> = arg(a, "keys")?
            .as_array()
            .ok_or("keys is not a list")?
            .iter()
            .map(|k| k.as_str().unwrap_or_default().to_string())
            .collect();
        let mods: Vec<&String> = keys.iter().filter(|k| is_modifier(k)).collect();
        let mains: Vec<&String> = keys.iter().filter(|k| !is_modifier(k)).collect();
        let flags = f | flags_for(&mods);
        let mut evs = vec![];
        let mut acc = f;
        for m in &mods {
            acc |= flags_for(&[m]);
            evs.push(OSEvent::key_event("key_down", m, acc)?);
        }
        for k in &mains {
            evs.push(OSEvent::key_event("key_down", k, flags)?);
            evs.push(OSEvent::key_event("key_up", k, flags)?);
        }
        for m in mods.iter().rev() {
            acc &= !flags_for(&[m]) | f;
            evs.push(OSEvent::key_event("key_up", m, acc)?);
        }
        return Ok(evs);
    }

    if v == "hold" && text(a, "key")? == "mouse" {
        if held.has_button() {
            return Ok(vec![]);
        }
        let button = match a.get("button") {
            Some(b) => b.as_str().unwrap_or_default().to_string(),
            None => "left".into(),
        };
        held.button = Some(button.clone());
        return Ok(vec![OSEvent::new("mouse_down").with_button(&button).with_flags(f)]);
    }

    if v == "release" && text(a, "key")? == "mouse" {
        if !held.has_button() {
            return Ok(vec![]);
        }
        let button = held.button.take().unwrap_or_default();
        return Ok(vec![OSEvent::new("mouse_up").with_button(&button).with_flags(f)]);
    }

    if v == "hold" {
        let k = text(a, "key")?.to_string();
        if held.keys.contains(&k) {
            return Ok(vec![]);
        }
        held.keys.push(k.clone());
        return Ok(vec![OSEvent::key_event("key_down", &k, held.flags())?]);
    }

    if v == "release" {
        let k = text(a, "key")?.to_string();
        if k == "all" {
            return Ok(release_all(held));
        }
        let Some(i) = held.keys.iter().position(|h| *h == k) else {
            return Ok(vec![]);
        };
        held.keys.remove(i);
        return Ok(vec![OSEvent::key_event("key_up", &k, held.flags())?]);
    }

    if v == "wait" {
        let ms = arg(a, "ms")?.as_i64().ok_or("ms is not an integer")?;
        return Ok(vec![OSEvent::sleep(ms)]);
    }

    Ok(vec![]) // say, done, note, task, inspect: no OS input
}

pub fn release_all(held: &mut HeldState) -> Vec<OSEvent> {
    let mut evs = vec![];
    if held.has_button() {
        let button = held.button.take().unwrap_or_default();
        evs.push(OSEvent::new("mouse_up").with_button(&button));
    }
    while let Some(k) = held.keys.pop() {
        let flags = held.flags();
        evs.push(OSEvent {
            keycode: key_code(&k),
            key: Some(k),
            flags,
            ..OSEvent::new("key_up")
        });
    }
    evs
}
