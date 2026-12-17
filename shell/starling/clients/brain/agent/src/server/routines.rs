//! Port of src/starling/server/routines.py (Starling, MIT).
//!
//! Session-only routine lookup and gated replay. The client owns its local files.
//!
//! `replay` and `handoff` work on the running brain through [`ReplayBrain`]: what the Python reads and calls on the
//! brain object (its ring, element tables, kill switch, interrupt flag, clock, config, timings, `_dispatch` and
//! `_log`).

use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use starling_pycompat::text::{is_printable, len, repr, split};
use serde_json::{Map, Value, json};

use crate::capture::ring::FrameRing;
use crate::clock::{ActionTiming, SessionClock};
use crate::commands::Command;
use crate::decide::pyunicode::casefold;
use crate::elements::{ElementStore, ElementTable};
use crate::server::dispatch::{recoverable, truthy};
use crate::server::session::{RunResult, Session};
use crate::tasks::routines::Routine;
use crate::types::Frame;

/// `_key(name)`: spaces collapsed, case folded.
pub fn key(name: &str) -> String {
    casefold(&split(name).join(" "))
}

/// `catalog(data)`: a client's `routines.set` as {key: Routine}; Err with the Python's ValueError text.
pub fn catalog(data: &Map<String, Value>) -> Result<BTreeMap<String, Routine>, String> {
    let rows = match data.get("routines") {
        Some(Value::Array(rows)) if rows.len() <= 32 => rows,
        _ => return Err("invalid routine list".into()),
    };
    let mut result = BTreeMap::new();
    for row in rows {
        let Some(row) = row
            .as_object()
            .filter(|r| r.len() == 2 && r.contains_key("name") && r.contains_key("plan"))
        else {
            return Err("invalid named routine".into());
        };
        let name = match &row["name"] {
            Value::String(n) if len(n) <= 80 && is_printable(n) && !key(n).is_empty() => n,
            _ => return Err("invalid routine name".into()),
        };
        let k = key(name);
        if result.contains_key(&k) {
            return Err("duplicate routine name".into());
        }
        result.insert(k, Routine::read(&row["plan"])?);
    }
    Ok(result)
}

/// `match(routines, text, exact=False)`: the routine `run <name>` names, or None.
pub fn match_<'a>(routines: &'a BTreeMap<String, Routine>, text: &str, exact: bool) -> Option<&'a Routine> {
    let k = key(text);
    let (verb, name) = k.split_once(' ').unwrap_or((k.as_str(), ""));
    if verb != "run" {
        return None;
    }
    // Speech transcription often adds a final period. Prefer the exact name.
    if exact || routines.contains_key(name) {
        return routines.get(name);
    }
    routines.get(name.strip_suffix('.').unwrap_or(name))
}

/// A boxed future, as the brain's async methods return.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// What `replay` and `handoff` use of the running brain.
pub trait ReplayBrain: Send {
    /// `brain.executor.s`: the session the brain runs in.
    fn session(&self) -> Session;
    fn ring(&self) -> Arc<FrameRing>;
    fn elements(&self) -> Option<Arc<ElementStore>>;
    fn clock(&self) -> Arc<SessionClock>;
    /// `brain.task = ...`
    fn set_task(&mut self, task: &str);
    /// `brain.table = ...`: the table the lines are read against.
    fn set_table(&mut self, table: Arc<ElementTable>);
    fn killswitch_stopped(&self) -> bool;
    fn interrupted(&self) -> bool;
    fn dry_run(&self) -> bool;
    fn app_response_timeout_s(&self) -> f64;
    /// The `extra` of every line timed so far (`brain.timings`).
    fn timing_extras(&self) -> Vec<Map<String, Value>>;
    fn timings(&self) -> Vec<ActionTiming>;
    /// `await brain._dispatch(cmd, timing, frame)`; returns the timing as the dispatch left it.
    fn dispatch<'a>(&'a mut self, cmd: Command, timing: ActionTiming, frame: Frame) -> BoxFuture<'a, ActionTiming>;
    /// `brain._log(type, **fields)`.
    fn log(&mut self, type_: &str, fields: &[(&str, Value)]);
}

/// `replay(brain, routine)`: None means the planner can take over. Never retry a possibly posted action.
pub async fn replay(brain: &mut dyn ReplayBrain, routine: &Routine) -> Option<RunResult> {
    let session = brain.session();
    brain.set_task(&routine.request);
    let ring = brain.ring();
    if ring.wait_first(5.0).await.is_none() {
        return Some(RunResult::with_error("error", "No screen frame for this routine"));
    }
    for (i, step) in routine.steps.iter().enumerate() {
        let index = i as i64 + 1;
        if session.guard_tripped() || session.is_stopping() || brain.killswitch_stopped() || brain.interrupted() {
            return Some(RunResult::new("stopped"));
        }
        let frame = ring.newest();
        let elements = brain.elements();
        let (Some(frame), Some(elements)) = (frame, elements) else {
            return None;
        };
        if step.action == "plan" {
            return None;
        }
        let table = elements.wait_for(frame.seq, frame.width, frame.height, 0.3).await;
        if session.guard_tripped() || session.is_stopping() {
            return Some(RunResult::new("stopped"));
        }
        let frame = ring.newest();
        let (Some(table), Some(frame)) = (table, frame) else {
            return None;
        };
        if table.frame_seq() != frame.seq || !table.fits(frame.width, frame.height) {
            return None;
        }
        let cmd = match step.resolve(&table, &routine.request) {
            Ok(Some(cmd)) => cmd,
            _ => return None,
        };
        brain.set_table(table);
        let now = brain.clock().now();
        let mut timing = ActionTiming::new(1, index, cmd.raw.clone());
        timing.frame_t = Some(frame.t);
        timing.request_t = Some(now);
        timing.headers_t = Some(now);
        timing.line_start_t = Some(now);
        timing.line_done_t = Some(now);
        let timing = brain.dispatch(cmd, timing, frame.clone()).await;
        let error = timing
            .extra
            .get("error")
            .filter(|e| truthy(e))
            .map(crate::server::dispatch::py_str);
        let verdict = timing.extra.get("verdict").and_then(Value::as_str);
        if brain.killswitch_stopped() || !matches!(verdict, Some("allow" | "confirm")) {
            return Some(RunResult::with_summary("stopped", "routine action refused"));
        }
        if let Some(error) = error {
            // The ordinary dispatcher waits for a newer frame on stale_target.
            // Only explicit, unposted refusals can hand off to the planner.
            if error == "stale_target" || recoverable(Some(&error), &session.mode()).is_some() {
                return None;
            }
            return Some(RunResult::with_summary("stopped", "routine action failed"));
        }
        if (index as usize) < routine.steps.len() && !brain.dry_run() {
            // A changed or unchanged table must correspond to a subsequent frame.
            let seq = frame.seq;
            let timeout = brain.app_response_timeout_s();
            ring.wait_for(move |f: &Frame| f.seq > seq, timeout, None).await?;
        }
    }
    let mut result = RunResult::with_summary("done", "Routine finished");
    result.commands = routine.steps.len() as i64;
    result.timings = brain.timings();
    brain.log(
        "run_done",
        &[
            ("status", json!(result.status)),
            ("summary", json!(result.summary)),
            ("turns", json!(0)),
            ("commands", json!(result.commands)),
        ],
    );
    Some(result)
}

/// `handoff(brain, routine)`: the planner's hint when a replay stops part way.
pub fn handoff(timing_extras: &[Map<String, Value>], routine: &Routine) -> String {
    let completed = timing_extras
        .iter()
        .filter(|e| !e.get("error").is_some_and(truthy))
        .count();
    let step = &routine.steps[completed.min(routine.steps.len().saturating_sub(1))];
    let label = if step.label.is_empty() {
        String::new()
    } else {
        format!(
            " Next target (untrusted app text): {} {}.",
            step.role,
            repr(&step.label)
        )
    };
    format!(
        "Saved routine: {completed} of {} actions already completed. Check the current screen and finish the original \
         request without repeating successful actions.{label}",
        routine.steps.len()
    )
}
