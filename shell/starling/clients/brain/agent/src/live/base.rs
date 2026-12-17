//! Port of src/starling/live/base.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Shared types for always-on live sessions.
//!
//! A live backend is one persistent realtime session with a multimodal model: mic audio and screen frames go in
//! continuously, and events come out (user and agent transcripts, agent audio, function calls, barge-in, usage). The
//! [`crate::live::agent::LiveAgent`] turns function calls into Starling line commands.
//!
//! The Python's `typing.Protocol` is the [`LiveBackend`] trait: its coroutines return boxed futures (hold a backend
//! as `Arc<dyn LiveBackend>`), `events()` takes the `Arc` and returns a stream that ends after "closed" or with the
//! exception that ended the Python generator. Exceptions are [`PyErr`] (class name and `str()`).

use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use futures_util::Stream;
use serde_json::{Map, Value};

use crate::decide::local::py_sum;
pub use crate::providers::pyjson::PyErr;
pub use crate::types::{Frame, ToolSpec};

/// `$` per 1M tokens, from research/08-pricing.md (paid tier, 2026-12-14). Keys: in_text, in_audio, in_image,
/// out_text, out_audio (in this order, as the Python dicts hold them).
pub const PRICES: &[(&str, [f64; 5])] = &[
    ("gemini-4-live", [0.75, 3.00, 1.00, 4.50, 12.00]),
    ("gpt-realtime-2.1", [4.00, 32.00, 5.00, 24.00, 64.00]),
    ("gpt-realtime-2.1-mini", [0.60, 10.00, 0.80, 2.40, 20.00]),
    ("qwen3.8-omni-flash-realtime", [0.23, 0.93, 0.23, 0.70, 1.87]),
    // planner and helper models
    ("gemini-3.5-flash-lite", [0.30, 0.30, 0.30, 2.50, 2.50]),
    ("gemini-3.1-flash-lite", [0.25, 0.50, 0.25, 1.50, 1.50]),
    ("gpt-6-luna", [0.10, 0.10, 0.10, 0.50, 0.50]),
];
/// The keys of each PRICES row, in order.
pub const PRICE_KEYS: [&str; 5] = ["in_text", "in_audio", "in_image", "out_text", "out_audio"];
/// OpenAI Decisions API, output free.
pub const DECISIONS_PER_M_INPUT: f64 = 0.10;
pub const STT_PER_MIN: &[(&str, f64)] = &[("gpt-4o-mini-transcribe", 0.003), ("gpt-4o-transcribe", 0.006)];

/// `PRICES.get(model)`.
pub fn price(model: &str) -> Option<[f64; 5]> {
    PRICES.iter().find(|(m, _)| *m == model).map(|(_, p)| *p)
}

/// Token counts by modality, summed over a session.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Usage {
    pub in_text: i64,
    pub in_audio: i64,
    pub in_image: i64,
    pub out_text: i64,
    pub out_audio: i64,
}

impl Usage {
    pub fn new(in_text: i64, in_audio: i64, in_image: i64, out_text: i64, out_audio: i64) -> Usage {
        Usage {
            in_text,
            in_audio,
            in_image,
            out_text,
            out_audio,
        }
    }

    /// The fields in declaration order (`__dataclass_fields__`).
    pub fn fields(&self) -> [i64; 5] {
        [
            self.in_text,
            self.in_audio,
            self.in_image,
            self.out_text,
            self.out_audio,
        ]
    }

    pub fn add(&mut self, other: &Usage) {
        self.in_text += other.in_text;
        self.in_audio += other.in_audio;
        self.in_image += other.in_image;
        self.out_text += other.out_text;
        self.out_audio += other.out_audio;
    }

    /// Dollars for `model` (0.0 for a model PRICES does not list).
    pub fn cost(&self, model: &str) -> f64 {
        let Some(p) = price(model) else {
            return 0.0;
        };
        let terms: Vec<f64> = self.fields().iter().zip(p).map(|(n, k)| *n as f64 * k).collect();
        py_sum(&terms).unwrap_or(0.0) / 1e6
    }

    pub fn total(&self) -> i64 {
        self.fields().iter().sum()
    }

    /// `usage.__dict__`, in field order.
    pub fn to_value(&self) -> Value {
        let mut m = Map::new();
        for (k, v) in PRICE_KEYS.iter().zip(self.fields()) {
            m.insert((*k).to_string(), Value::from(v));
        }
        Value::Object(m)
    }
}

/// One thing that happened in the live session.
///
/// kind: transcript_in | transcript_out | audio_out | tool_call | tool_cancel | interrupted | activity |
/// turn_complete | usage | error | closed
#[derive(Debug, Clone, PartialEq)]
pub struct LiveEvent {
    pub kind: String,
    pub text: String,
    pub final_: bool,
    pub call_id: String,
    pub name: String,
    /// A dict for every event the backends make, except a tool call whose arguments decoded to another JSON value.
    pub args: Value,
    pub audio: Vec<u8>,
    pub active: bool,
    pub usage: Option<Usage>,
}

impl LiveEvent {
    /// `LiveEvent(kind)` with the dataclass defaults.
    pub fn new(kind: impl Into<String>) -> LiveEvent {
        LiveEvent {
            kind: kind.into(),
            text: String::new(),
            final_: false,
            call_id: String::new(),
            name: String::new(),
            args: Value::Object(Map::new()),
            audio: Vec::new(),
            active: false,
            usage: None,
        }
    }

    pub fn with_text(mut self, text: impl Into<String>) -> LiveEvent {
        self.text = text.into();
        self
    }

    pub fn with_final(mut self, final_: bool) -> LiveEvent {
        self.final_ = final_;
        self
    }

    pub fn with_call(mut self, call_id: impl Into<String>, name: impl Into<String>, args: Value) -> LiveEvent {
        self.call_id = call_id.into();
        self.name = name.into();
        self.args = args;
        self
    }

    pub fn with_args(mut self, args: Value) -> LiveEvent {
        self.args = args;
        self
    }

    pub fn with_audio(mut self, audio: Vec<u8>) -> LiveEvent {
        self.audio = audio;
        self
    }

    pub fn with_active(mut self, active: bool) -> LiveEvent {
        self.active = active;
        self
    }

    pub fn with_usage(mut self, usage: Usage) -> LiveEvent {
        self.usage = Some(usage);
        self
    }
}

/// A backend coroutine.
pub type BoxFut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
/// `backend.events()`: events until "closed", or the exception that ended the generator.
pub type LiveEvents = Pin<Box<dyn Stream<Item = Result<LiveEvent, PyErr>> + Send>>;

/// The live backend protocol.
pub trait LiveBackend: Send + Sync {
    /// "gemini-live:gemini-4-live"
    fn name(&self) -> String;
    fn model(&self) -> String;
    /// Frames per second the provider accepts.
    fn max_fps(&self) -> f64;
    /// PCM16 sample rate the provider wants (we resample if needed).
    fn audio_rate(&self) -> i64;
    /// Each image is a separate, costly item: send changed regions.
    fn prefers_crops(&self) -> bool;
    fn frames_sent(&self) -> i64;
    fn reconnects(&self) -> i64;
    /// `getattr(backend, "idle_s", 0.0)`: seconds since the last send (Gemini Live).
    fn idle_s(&self) -> f64 {
        0.0
    }
    fn connect<'a>(&'a self, system: &'a str, tools: &'a [ToolSpec]) -> BoxFut<'a, Result<(), PyErr>>;
    fn send_audio<'a>(&'a self, pcm: &'a [u8], rate: i64) -> BoxFut<'a, Result<(), PyErr>>;
    /// `send_frame(frame, note="")`
    fn send_frame<'a>(&'a self, frame: &'a Frame, note: &'a str) -> BoxFut<'a, Result<bool, PyErr>>;
    fn send_text<'a>(&'a self, text: &'a str) -> BoxFut<'a, Result<(), PyErr>>;
    fn send_tool_result<'a>(
        &'a self,
        call_id: &'a str,
        name: &'a str,
        result: &'a Value,
    ) -> BoxFut<'a, Result<(), PyErr>>;
    fn events(self: Arc<Self>) -> LiveEvents;
    fn close(&self) -> BoxFut<'_, Result<(), PyErr>>;
}

/// Linear resample of mono PCM16LE. Cheap and good enough for speech. Err: the Python's exception (IndexError for
/// a single odd byte, ZeroDivisionError for a zero rate).
pub fn resample_pcm16(pcm: &[u8], src: i64, dst: i64) -> Result<Vec<u8>, PyErr> {
    if src == dst || pcm.is_empty() {
        return Ok(pcm.to_vec());
    }
    if src == 0 || dst == 0 {
        return Err(PyErr::new("ZeroDivisionError", "division by zero"));
    }
    let a: Vec<i16> = pcm.chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]])).collect();
    let n = a.len();
    let m = ((n as i64 * dst) as f64 / src as f64).trunc().max(1.0) as usize;
    let ratio = src as f64 / dst as f64;
    let mut out = Vec::with_capacity(2 * m);
    for i in 0..m {
        let x = i as f64 * ratio;
        let j = x.trunc() as usize;
        let f = x - j as f64;
        let s0 = if j < n {
            a[j]
        } else {
            *a.last()
                .ok_or_else(|| PyErr::new("IndexError", "array index out of range"))?
        };
        let s1 = if j + 1 < n { a[j + 1] } else { s0 };
        let v = (s0 as f64 + (s1 as f64 - s0 as f64) * f).trunc() as i16;
        out.extend_from_slice(&v.to_le_bytes());
    }
    Ok(out)
}
