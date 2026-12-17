//! Port of src/starling/act/executor.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Executor: runs validated commands as OS input (live) or records them (dry-run).
//!
//! The OS posting itself is the [`Backend`]'s: in Murmur the Swift and Rust clients post input, so a backend here
//! is whatever hands events on (the session's wire sink, a client channel) or [`DryRunBackend`], which records
//! them (act/quartz.py's `DryRunBackend`, ported here because it is pure and the brain's tests use it).
//!
//! Python raises the backend's exception out of `execute` after letting go of every held key and button; here that
//! is `Err(BackendError)`, with the same let-go first. A cancelled `execute` (the future dropped mid-way, Python's
//! `CancelledError`) lets go too.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use starling_lines::commands::{Command, ELEMENT_VERBS};
use serde_json::{Value, json};

use super::events::{HeldState, OSEvent, plan_events, release_all};
use super::mapping::Mapping;
use crate::clock::SessionClock;
use crate::safety::killswitch::KillSwitch;
use crate::types::Frame;

pub const INPUT_VERBS: &[&str] = &[
    "move", "click", "double", "drag", "scroll", "type", "press", "hold", "release", "wait",
];

#[derive(Debug, Clone, PartialEq)]
pub struct ExecResult {
    pub command: Command,
    pub events: Vec<OSEvent>,
    /// Session time the last OS event was posted.
    pub posted_t: Option<f64>,
    /// A remote client's own clock when it posted the input (its ack's `at`),
    /// comparable with frames' `captured`; None for local input.
    pub posted_client_t: Option<f64>,
    pub injected: bool,
    pub error: Option<String>,
    pub opened_app: Option<String>,
}

impl ExecResult {
    /// `ExecResult(cmd)`.
    pub fn new(command: Command) -> ExecResult {
        ExecResult {
            command,
            events: vec![],
            posted_t: None,
            posted_client_t: None,
            injected: false,
            error: None,
            opened_app: None,
        }
    }

    /// `ExecResult(cmd, error=error)`.
    pub fn with_error(command: Command, error: impl Into<String>) -> ExecResult {
        ExecResult {
            error: Some(error.into()),
            ..ExecResult::new(command)
        }
    }

    pub fn to_json(&self) -> Value {
        json!({
            "command": self.command.raw, "events": self.events.iter().map(OSEvent::to_json).collect::<Vec<_>>(),
            "posted_t": self.posted_t, "posted_client_t": self.posted_client_t, "injected": self.injected,
            "error": self.error, "opened_app": self.opened_app,
        })
    }
}

/// What a backend's `post` raised: the exception's text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackendError(pub String);

impl std::fmt::Display for BackendError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for BackendError {}

/// Where planned events go: `backend.post(event)`.
pub trait Backend: Send {
    fn name(&self) -> String {
        "backend".into()
    }

    fn post(&mut self, event: &OSEvent) -> Result<(), BackendError>;
}

/// Records events instead of posting them. Injects nothing. `posted` is shared, so a caller can keep a handle
/// ([`DryRunBackend::log`]) after handing the backend to an executor.
#[derive(Debug, Clone, Default)]
pub struct DryRunBackend {
    pub posted: Arc<Mutex<Vec<OSEvent>>>,
}

impl DryRunBackend {
    pub fn new() -> DryRunBackend {
        DryRunBackend::default()
    }

    /// The shared list of posted events.
    pub fn log(&self) -> Arc<Mutex<Vec<OSEvent>>> {
        self.posted.clone()
    }

    /// A copy of what was posted so far.
    pub fn posted(&self) -> Vec<OSEvent> {
        self.posted.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

impl Backend for DryRunBackend {
    fn name(&self) -> String {
        "dry-run".into()
    }

    fn post(&mut self, event: &OSEvent) -> Result<(), BackendError> {
        self.posted
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(event.clone());
        Ok(())
    }
}

/// `user_event_count`: how many input events the user made (the CLI stops a `type` line when it changes).
pub type UserEventCount = Arc<dyn Fn() -> i64 + Send + Sync>;

pub struct Executor {
    pub backend: Box<dyn Backend>,
    pub clock: Arc<SessionClock>,
    pub killswitch: Arc<KillSwitch>,
    pub live: bool,
    pub user_event_count: Option<UserEventCount>,
    pub held: HeldState,
    /// Where the last posted pointer event went, and where the held mouse
    /// button went down: release_all lets go there.
    pub pointer: Option<(f64, f64)>,
    pub pressed_at: Option<(f64, f64)>,
}

/// Lets go of everything when dropped armed: the backend raised, or the future was cancelled.
struct ReleaseOnDrop<'a> {
    ex: &'a mut Executor,
    armed: bool,
}

impl Drop for ReleaseOnDrop<'_> {
    fn drop(&mut self) {
        if self.armed {
            self.ex.release_all();
        }
    }
}

const STOPPED: &str = "stopped by kill switch";

async fn sleep_s(s: f64) {
    tokio::time::sleep(Duration::from_secs_f64(s.max(0.0))).await;
}

impl Executor {
    pub fn new(
        backend: Box<dyn Backend>,
        clock: Arc<SessionClock>,
        killswitch: Option<Arc<KillSwitch>>,
        live: bool,
    ) -> Executor {
        Executor {
            backend,
            clock,
            killswitch: killswitch.unwrap_or_default(),
            live,
            user_event_count: None,
            held: HeldState::default(),
            pointer: None,
            pressed_at: None,
        }
    }

    pub async fn execute(&mut self, cmd: &Command, frame: Option<&Frame>) -> Result<ExecResult, BackendError> {
        let mut res = ExecResult::new(cmd.clone());
        let verb = cmd.verb.as_str();
        if ELEMENT_VERBS.contains(&verb) {
            // Only a client that sent the element table can act on its ids.
            res.error = Some("element commands need a client with an element table".into());
            return Ok(res);
        }
        if verb == "open" && self.live {
            // Opening apps and folders is done by the Starling app client.
            res.error = Some(crate::brand::named("open needs the Starling app client"));
            return Ok(res);
        }
        if verb == "copy" && self.live {
            res.error = Some(crate::brand::named("copy needs the Starling app client"));
            return Ok(res);
        }
        if !INPUT_VERBS.contains(&verb) {
            res.posted_t = Some(self.clock.now());
            return Ok(res);
        }
        let mapping = frame.map(Mapping::for_frame);
        let mut planned_held = self.held.clone();
        match plan_events(cmd, mapping.as_ref(), &mut planned_held) {
            Ok(evs) => res.events = evs,
            Err(e) => {
                res.error = Some(e);
                return Ok(res);
            }
        }
        {
            let mut guard = ReleaseOnDrop { ex: self, armed: true };
            guard.ex.post_events(&mut res).await?;
            guard.armed = false;
        }
        if res.error.is_some() {
            self.release_all();
        }
        res.posted_t = Some(self.clock.now());
        res.injected = self.live && res.error.is_none();
        Ok(res)
    }

    async fn post_events(&mut self, res: &mut ExecResult) -> Result<(), BackendError> {
        let mut prev: Option<OSEvent> = None;
        let count = if self.live && res.command.verb == "type" {
            self.user_event_count.clone()
        } else {
            None
        };
        let before = count.as_ref().map_or(0, |c| c());
        let mut posted = 0;
        let events = res.events.clone();
        for (index, ev) in events.iter().enumerate().map(|(i, e)| (i + 1, e)) {
            if self.killswitch.stopped() {
                res.error = Some(STOPPED.into());
                break;
            }
            if ev.kind == "sleep" {
                sleep_s(ev.ms as f64 / 1000.0).await;
                continue;
            }
            if self.live && prev.as_ref().is_some_and(|p| p.kind == "mouse_move") && ev.kind == "mouse_down" {
                sleep_s(0.015).await; // let the target see hover before the press
            }
            if self.killswitch.stopped() {
                res.error = Some(STOPPED.into());
                break;
            }
            self.backend.post(ev)?;
            posted = index;
            if self.live && ev.kind == "unicode" {
                // Backends pace each chunk synchronously. Let queued stops run
                // before the next chunk or a following command such as Enter.
                tokio::task::yield_now().await;
                if self.killswitch.stopped() {
                    res.error = Some(STOPPED.into());
                    break;
                }
                if count.as_ref().is_some_and(|c| c() != before) {
                    res.error = Some("typing interrupted by user input".into());
                    break;
                }
            }
            let key = ev.key.clone().unwrap_or_default();
            if ev.kind == "key_down" && !self.held.keys.contains(&key) {
                self.held.keys.push(key);
            } else if ev.kind == "key_up" && self.held.keys.contains(&key) {
                let i = self.held.keys.iter().position(|k| *k == key).unwrap_or(0);
                self.held.keys.remove(i);
            } else if ev.kind == "mouse_down" {
                self.held.button = Some(ev.button.clone());
                // `hold mouse` goes down where the last move left the pointer.
                self.pressed_at = match (ev.x, ev.y) {
                    (Some(x), Some(y)) => Some((x, y)),
                    _ => self.pointer,
                };
            } else if ev.kind == "mouse_up" {
                self.held.button = None;
                self.pressed_at = None;
            }
            if let (Some(x), Some(y)) = (ev.x, ev.y) {
                self.pointer = Some((x, y));
            }
            prev = Some(ev.clone());
        }
        if self.live && res.error.is_some() {
            // The CLI reports these events as posted. Omit the unsent tail.
            res.events.truncate(posted);
        }
        Ok(())
    }

    /// Let go of every held key and button: Esc twice, a stop, a failed
    /// line, a lost screen or the end of a run. A held mouse button is
    /// dragged back to where it went down and let go there, since a button
    /// fires where it is released. Posts even after the kill switch: it only
    /// lets go. A `release all` line from the planner is planned like any
    /// line and lets go where the pointer is.
    pub fn release_all(&mut self) -> Vec<OSEvent> {
        let back = if self.held.has_button() { self.pressed_at } else { None };
        self.pressed_at = None;
        let mut evs = release_all(&mut self.held);
        if let Some((x, y)) = back {
            let first = evs.first().map(|e| e.button.clone()).unwrap_or_else(|| "left".into());
            let mut moved = vec![OSEvent::at("mouse_drag", x, y).with_button(&first)];
            moved.extend(evs.into_iter().map(|e| {
                if e.kind == "mouse_up" {
                    OSEvent::at("mouse_up", x, y).with_button(&e.button)
                } else {
                    e
                }
            }));
            evs = moved;
            self.pointer = back;
        }
        for ev in &evs {
            let _ = self.backend.post(ev);
        }
        evs
    }
}
