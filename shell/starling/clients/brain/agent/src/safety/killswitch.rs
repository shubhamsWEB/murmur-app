//! Port of src/starling/safety/killswitch.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Kill switch: Esc twice within 1 s stops everything. Pure logic + flag.
//! Shared between threads and tasks like the Python object (`Arc<KillSwitch>`): every method takes `&self`.

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(Debug)]
pub struct KillSwitch {
    pub window_s: f64,
    last_esc: Mutex<Option<f64>>,
    stopped: AtomicBool,
    reason: Mutex<Option<String>>,
}

impl Default for KillSwitch {
    fn default() -> Self {
        KillSwitch::new(1.0)
    }
}

impl KillSwitch {
    pub fn new(window_s: f64) -> KillSwitch {
        KillSwitch {
            window_s,
            last_esc: Mutex::new(None),
            stopped: AtomicBool::new(false),
            reason: Mutex::new(None),
        }
    }

    /// Feed an Esc key-down at time t (seconds). True if this triggers the stop.
    pub fn on_escape(&self, t: f64) -> bool {
        let mut last = self.last_esc.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(prev) = *last
            && 0.0 <= t - prev
            && t - prev <= self.window_s
        {
            self.trigger("Esc pressed twice");
            *last = None;
            return true;
        }
        *last = Some(t);
        false
    }

    pub fn trigger(&self, reason: &str) {
        let mut r = self.reason.lock().unwrap_or_else(|e| e.into_inner());
        if !self.stopped.load(Ordering::SeqCst) {
            *r = Some(reason.to_string());
            self.stopped.store(true, Ordering::SeqCst);
        }
    }

    pub fn stopped(&self) -> bool {
        self.stopped.load(Ordering::SeqCst)
    }

    pub fn reason(&self) -> Option<String> {
        self.reason.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn esc_twice_within_the_window() {
        let ks = KillSwitch::default();
        assert!(!ks.on_escape(1.0));
        assert!(!ks.on_escape(2.5));
        assert!(ks.on_escape(3.2));
        assert!(ks.stopped());
        assert_eq!(ks.reason().as_deref(), Some("Esc pressed twice"));
        ks.trigger("later");
        assert_eq!(ks.reason().as_deref(), Some("Esc pressed twice"));
    }
}
