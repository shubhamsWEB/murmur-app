//! Port of src/starling/clock.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Monotonic session clock and the six per-action clocks.
//!
//! The six clocks for one action (all milliseconds):
//!
//! ```text
//!   observation   frame captured -> request sent (age of the newest frame the
//!                 model sees, includes encode time)
//!   transport     request sent -> response headers received
//!   inference     response headers -> first token of this command's line
//!                 (for the first command of a turn this is time to first token)
//!   dispatch      line complete -> OS event posted (or mapped, in dry-run);
//!                 includes the safety gate and any risk decision
//!   app_response  event posted -> first changed frame after it (screen reacted)
//!   feedback      that changed frame -> next planner request that includes it
//! ```
//!
//! `line_ms` (first token of the line -> newline) is also recorded because it
//! shows how long the model took to write the command itself.
//!
//! `time.monotonic()` is [`monotonic`]: seconds on tokio's clock (the real monotonic clock, or a paused test clock
//! when a test pauses time), from a fixed point in this process.

use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value, json};

pub const CLOCKS: [&str; 6] = [
    "observation",
    "transport",
    "inference",
    "dispatch",
    "app_response",
    "feedback",
];

/// `time.monotonic()`: seconds since a fixed point in this process.
pub fn monotonic() -> f64 {
    static EPOCH: OnceLock<tokio::time::Instant> = OnceLock::new();
    let epoch = *EPOCH.get_or_init(tokio::time::Instant::now);
    // Start well above zero, as time.monotonic() does, so `t - 1.0` stays a past reading.
    1000.0
        + tokio::time::Instant::now()
            .saturating_duration_since(epoch)
            .as_secs_f64()
}

/// `time.time()`: seconds since the Unix epoch.
pub fn wall_now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0.0, |d| d.as_secs_f64())
}

/// `round(x, ndigits)` for ndigits >= 0: the decimal nearest to the exact binary value, halves to even, as Python
/// rounds (`round(2.675, 2) == 2.67`, `round(0.125, 2) == 0.12`). NaN and infinities stay as they are.
pub fn round_to(x: f64, ndigits: u32) -> f64 {
    if !x.is_finite() || ndigits > 323 {
        return x;
    }
    format!("{x:.prec$}", prec = ndigits as usize).parse().unwrap_or(x)
}

/// Seconds since session start on the monotonic clock.
#[derive(Debug)]
pub struct SessionClock {
    t0_mono: AtomicU64,
    pub t0_wall: f64,
}

impl Default for SessionClock {
    fn default() -> Self {
        SessionClock::new()
    }
}

impl Clone for SessionClock {
    fn clone(&self) -> Self {
        SessionClock {
            t0_mono: AtomicU64::new(self.t0_mono.load(Ordering::Relaxed)),
            t0_wall: self.t0_wall,
        }
    }
}

impl SessionClock {
    pub fn new() -> SessionClock {
        SessionClock {
            t0_mono: AtomicU64::new(monotonic().to_bits()),
            t0_wall: wall_now(),
        }
    }

    /// `clock.t0_mono`: the [`monotonic`] reading at session start.
    pub fn t0_mono(&self) -> f64 {
        f64::from_bits(self.t0_mono.load(Ordering::Relaxed))
    }

    /// `clock.t0_mono = value` (tests move the session start).
    pub fn set_t0_mono(&self, value: f64) {
        self.t0_mono.store(value.to_bits(), Ordering::Relaxed);
    }

    pub fn now(&self) -> f64 {
        monotonic() - self.t0_mono()
    }

    pub fn from_mono(&self, mono: f64) -> f64 {
        mono - self.t0_mono()
    }

    pub fn wall(&self, t: f64) -> f64 {
        self.t0_wall + t
    }
}

pub fn ms(a: Option<f64>, b: Option<f64>) -> Option<f64> {
    match (a, b) {
        (Some(a), Some(b)) => Some(round_to((b - a) * 1000.0, 1)),
        _ => None,
    }
}

/// `ActionTiming.clocks()`: the derived milliseconds, in the Python dict's order.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Clocks {
    pub observation: Option<f64>,
    pub transport: Option<f64>,
    pub inference: Option<f64>,
    pub dispatch: Option<f64>,
    pub app_response: Option<f64>,
    pub feedback: Option<f64>,
    pub line: Option<f64>,
    pub total: Option<f64>,
}

impl Clocks {
    pub const NAMES: [&'static str; 8] = [
        "observation",
        "transport",
        "inference",
        "dispatch",
        "app_response",
        "feedback",
        "line",
        "total",
    ];

    /// `clocks[name]` (None for a name that is not a clock).
    pub fn get(&self, name: &str) -> Option<f64> {
        match name {
            "observation" => self.observation,
            "transport" => self.transport,
            "inference" => self.inference,
            "dispatch" => self.dispatch,
            "app_response" => self.app_response,
            "feedback" => self.feedback,
            "line" => self.line,
            "total" => self.total,
            _ => None,
        }
    }

    pub fn items(&self) -> Vec<(&'static str, Option<f64>)> {
        Self::NAMES.iter().map(|n| (*n, self.get(n))).collect()
    }

    pub fn to_json(&self) -> Value {
        Value::Object(
            self.items()
                .into_iter()
                .map(|(k, v)| (k.to_string(), json!(v)))
                .collect(),
        )
    }
}

/// Session-clock marks (seconds) for one command. Derived ms via clocks().
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ActionTiming {
    pub turn: i64,
    pub index: i64,
    pub command: String,
    pub frame_t: Option<f64>,
    pub request_t: Option<f64>,
    pub headers_t: Option<f64>,
    pub line_start_t: Option<f64>,
    pub line_done_t: Option<f64>,
    pub dispatched_t: Option<f64>,
    pub app_response_t: Option<f64>,
    pub feedback_t: Option<f64>,
    pub extra: Map<String, Value>,
}

impl ActionTiming {
    pub fn new(turn: i64, index: i64, command: impl Into<String>) -> ActionTiming {
        ActionTiming {
            turn,
            index,
            command: command.into(),
            ..ActionTiming::default()
        }
    }

    pub fn clocks(&self) -> Clocks {
        let headers = if self.headers_t.is_some() {
            self.headers_t
        } else {
            self.request_t
        };
        Clocks {
            observation: ms(self.frame_t, self.request_t),
            transport: ms(self.request_t, self.headers_t),
            inference: ms(headers, self.line_start_t),
            dispatch: ms(self.line_done_t, self.dispatched_t),
            app_response: ms(self.dispatched_t, self.app_response_t),
            feedback: ms(self.app_response_t, self.feedback_t),
            line: ms(self.line_start_t, self.line_done_t),
            total: ms(self.frame_t, self.dispatched_t),
        }
    }

    pub fn format(&self) -> String {
        let c = self.clocks();
        let f = |name: &str, short: &str| match c.get(name) {
            None => format!("{short}=-"),
            Some(v) => format!("{short}={v:.0}"),
        };
        [
            f("observation", "obs"),
            f("transport", "net"),
            f("inference", "inf"),
            f("line", "line"),
            f("dispatch", "disp"),
            f("app_response", "app"),
            f("feedback", "fb"),
            f("total", "total"),
        ]
        .join(" ")
            + " ms"
    }

    /// `asdict(self)` plus `clocks`.
    pub fn to_dict(&self) -> Value {
        json!({
            "turn": self.turn,
            "index": self.index,
            "command": self.command,
            "frame_t": self.frame_t,
            "request_t": self.request_t,
            "headers_t": self.headers_t,
            "line_start_t": self.line_start_t,
            "line_done_t": self.line_done_t,
            "dispatched_t": self.dispatched_t,
            "app_response_t": self.app_response_t,
            "feedback_t": self.feedback_t,
            "extra": Value::Object(self.extra.clone()),
            "clocks": self.clocks().to_json(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rounds_like_python() {
        assert_eq!(round_to(2.675, 2), 2.67);
        assert_eq!(round_to(0.125, 2), 0.12);
        assert_eq!(round_to(0.375, 2), 0.38);
        assert_eq!(round_to(1.45, 1), 1.4);
        assert!(round_to(-0.04, 1).is_sign_negative());
        assert!(round_to(f64::NAN, 1).is_nan());
    }

    #[test]
    fn session_clock_moves_forward() {
        let c = SessionClock::new();
        let a = c.now();
        assert!(a >= 0.0);
        c.set_t0_mono(c.t0_mono() - 0.05);
        assert!(c.now() >= a + 0.05);
        assert_eq!(c.from_mono(c.t0_mono() + 2.0), 2.0);
        assert_eq!(c.wall(1.0), c.t0_wall + 1.0);
    }
}
