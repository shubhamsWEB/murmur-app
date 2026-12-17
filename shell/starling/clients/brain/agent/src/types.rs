//! Port of src/starling/types.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Shared value types used across providers, deciders, capture and the brain.
//! Kept dependency-free (serde_json and base64 only) so every module can use it.
//!
//! Python's dataclasses are shared objects: a `Frame` pushed into the ring is the same object the reader gets, and
//! the session updates its `meta` in place when the client's metadata arrives after the pixels. [`FrameMeta`] keeps
//! that: clones of a `Frame` share one meta table (as `dataclasses.replace` shares the dict), and the pixels are an
//! `Arc<[u8]>`, so a clone is cheap.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use base64::Engine;
use serde_json::{Map, Value, json};

/// One chat message. `content` is plain text; images travel separately.
/// `role` is "system", "user" or "assistant" (a `Literal` in the Python).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Message {
    pub role: String,
    pub content: String,
}

impl Message {
    pub fn new(role: &str, content: impl Into<String>) -> Message {
        Message {
            role: role.to_string(),
            content: content.into(),
        }
    }

    pub fn system(content: impl Into<String>) -> Message {
        Message::new("system", content)
    }

    pub fn user(content: impl Into<String>) -> Message {
        Message::new("user", content)
    }

    pub fn assistant(content: impl Into<String>) -> Message {
        Message::new("assistant", content)
    }

    /// `dataclasses.asdict(message)`.
    pub fn to_json(&self) -> Value {
        json!({"role": self.role, "content": self.content})
    }
}

/// Where a captured display sits in global screen space.
///
/// The main display starts at (0, 0) and Y grows downward. Geometry is in
/// Quartz points on macOS and physical pixels on Windows (scale 1).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DisplayGeometry {
    pub display_id: i64,
    pub x: f64,
    pub y: f64,
    pub width_pt: f64,
    pub height_pt: f64,
    /// Backing pixels per point (Retina = 2).
    pub scale: f64,
    pub is_main: bool,
}

impl DisplayGeometry {
    /// `DisplayGeometry(display_id, x, y, width_pt, height_pt)`: scale 2.0, main display.
    pub fn new(display_id: i64, x: f64, y: f64, width_pt: f64, height_pt: f64) -> DisplayGeometry {
        DisplayGeometry {
            display_id,
            x,
            y,
            width_pt,
            height_pt,
            scale: 2.0,
            is_main: true,
        }
    }

    pub fn with_scale(mut self, scale: f64) -> DisplayGeometry {
        self.scale = scale;
        self
    }

    pub fn with_main(mut self, is_main: bool) -> DisplayGeometry {
        self.is_main = is_main;
        self
    }

    /// `dataclasses.asdict(display)`.
    pub fn to_json(&self) -> Value {
        json!({
            "display_id": self.display_id, "x": self.x, "y": self.y, "width_pt": self.width_pt,
            "height_pt": self.height_pt, "scale": self.scale, "is_main": self.is_main,
        })
    }
}

/// A frame's `meta` dict, shared by every clone of the frame (Python shares the dict object). Lock it with
/// [`FrameMeta::lock`] for several reads or writes at once.
#[derive(Clone, Default)]
pub struct FrameMeta(Arc<Mutex<Map<String, Value>>>);

impl FrameMeta {
    pub fn new(map: Map<String, Value>) -> FrameMeta {
        FrameMeta(Arc::new(Mutex::new(map)))
    }

    /// From a JSON object (anything else gives an empty table).
    pub fn from_value(v: Value) -> FrameMeta {
        match v {
            Value::Object(m) => FrameMeta::new(m),
            _ => FrameMeta::default(),
        }
    }

    pub fn lock(&self) -> MutexGuard<'_, Map<String, Value>> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// `meta.get(key)` (a copy of the value).
    pub fn get(&self, key: &str) -> Option<Value> {
        self.lock().get(key).cloned()
    }

    pub fn contains_key(&self, key: &str) -> bool {
        self.lock().contains_key(key)
    }

    /// `meta[key] = value`.
    pub fn insert(&self, key: impl Into<String>, value: Value) {
        self.lock().insert(key.into(), value);
    }

    pub fn remove(&self, key: &str) -> Option<Value> {
        self.lock().remove(key)
    }

    /// `meta.update(other)`.
    pub fn update(&self, other: Map<String, Value>) {
        let mut m = self.lock();
        for (k, v) in other {
            m.insert(k, v);
        }
    }

    /// A copy of the table as it is now.
    pub fn snapshot(&self) -> Map<String, Value> {
        self.lock().clone()
    }

    /// A new, unshared table with the same contents (`dict(meta)`).
    pub fn deep_copy(&self) -> FrameMeta {
        FrameMeta::new(self.snapshot())
    }

    /// True when both handles are the same table.
    pub fn same(&self, other: &FrameMeta) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

impl fmt::Debug for FrameMeta {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(&*self.lock(), f)
    }
}

impl PartialEq for FrameMeta {
    fn eq(&self, other: &FrameMeta) -> bool {
        self.same(other) || *self.lock() == *other.lock()
    }
}

impl From<Map<String, Value>> for FrameMeta {
    fn from(m: Map<String, Value>) -> FrameMeta {
        FrameMeta::new(m)
    }
}

/// One captured, downscaled, JPEG-encoded screen frame.
#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    pub jpeg: Arc<[u8]>,
    /// Screenshot pixel space the model sees (<= 1280 long edge).
    pub width: i64,
    pub height: i64,
    /// Session clock seconds at capture.
    pub t: f64,
    pub seq: i64,
    pub display: Option<DisplayGeometry>,
    /// Passed the change gate.
    pub changed: bool,
    /// Change score vs previous kept frame (0..255).
    pub diff: f64,
    /// e.g. "screen 1 of 2 (cursor here)".
    pub label: String,
    pub meta: FrameMeta,
}

impl Frame {
    /// `Frame(jpeg, width, height, t)` with the dataclass defaults: seq 0, no display, changed, diff 0, no label,
    /// an empty meta table.
    pub fn new(jpeg: impl Into<Arc<[u8]>>, width: i64, height: i64, t: f64) -> Frame {
        Frame {
            jpeg: jpeg.into(),
            width,
            height,
            t,
            seq: 0,
            display: None,
            changed: true,
            diff: 0.0,
            label: String::new(),
            meta: FrameMeta::default(),
        }
    }

    pub fn with_seq(mut self, seq: i64) -> Frame {
        self.seq = seq;
        self
    }

    pub fn with_display(mut self, display: DisplayGeometry) -> Frame {
        self.display = Some(display);
        self
    }

    pub fn with_changed(mut self, changed: bool) -> Frame {
        self.changed = changed;
        self
    }

    pub fn with_diff(mut self, diff: f64) -> Frame {
        self.diff = diff;
        self
    }

    pub fn with_label(mut self, label: impl Into<String>) -> Frame {
        self.label = label.into();
        self
    }

    pub fn with_meta(mut self, meta: Map<String, Value>) -> Frame {
        self.meta = FrameMeta::new(meta);
        self
    }

    pub fn mime(&self) -> &'static str {
        "image/jpeg"
    }

    pub fn b64(&self) -> String {
        base64::engine::general_purpose::STANDARD.encode(&self.jpeg)
    }

    pub fn data_url(&self) -> String {
        format!("data:image/jpeg;base64,{}", self.b64())
    }
}

/// Optional function/tool description. The MVP drives models with the
/// line-command grammar, so most adapters ignore tools.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolSpec {
    pub name: String,
    pub description: String,
    /// A JSON schema object (`{}` by default).
    pub parameters: Value,
}

impl ToolSpec {
    pub fn new(name: impl Into<String>, description: impl Into<String>) -> ToolSpec {
        ToolSpec {
            name: name.into(),
            description: description.into(),
            parameters: Value::Object(Map::new()),
        }
    }

    pub fn with_parameters(mut self, parameters: Value) -> ToolSpec {
        self.parameters = parameters;
        self
    }

    /// `dataclasses.asdict(tool)`.
    pub fn to_json(&self) -> Value {
        json!({"name": self.name, "description": self.description, "parameters": self.parameters})
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_defaults_and_encoding() {
        let f = Frame::new(b"\xff\xd8hi".to_vec(), 10, 20, 1.5);
        assert_eq!((f.seq, f.changed, f.diff, f.label.as_str()), (0, true, 0.0, ""));
        assert_eq!(f.mime(), "image/jpeg");
        assert_eq!(f.b64(), "/9hoaQ==");
        assert_eq!(f.data_url(), "data:image/jpeg;base64,/9hoaQ==");
        assert!(f.meta.snapshot().is_empty());
    }

    #[test]
    fn clones_share_meta_like_python_objects() {
        let f = Frame::new(Vec::new(), 1, 1, 0.0);
        let g = f.clone();
        g.meta.insert("captured", json!(1.25));
        assert_eq!(f.meta.get("captured"), Some(json!(1.25)));
        let h = Frame {
            meta: f.meta.deep_copy(),
            ..f.clone()
        };
        h.meta.insert("x", json!(1));
        assert!(!f.meta.contains_key("x"));
    }

    #[test]
    fn display_defaults() {
        let d = DisplayGeometry::new(7, 100.0, 50.0, 1000.0, 500.0);
        assert_eq!((d.scale, d.is_main), (2.0, true));
        assert_eq!(d.with_scale(1.0).scale, 1.0);
    }
}
