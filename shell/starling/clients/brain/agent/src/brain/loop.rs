//! Port of src/starling/brain/loop.py (Starling @ e369e3e, MIT): the planner loop.
//!
//! Per turn: take the newest frame, build context, stream the model, parse each complete line and push it onto a
//! dispatch queue while the model keeps writing. A single dispatcher task runs safety -> executor in order. After the
//! stream ends, wait for the screen to react, then start the next turn with the newest frame, held modifiers and
//! confirmed commands.
//!
//! Rust shape. The brain is shared as `Arc<Brain>`: its dispatcher, the safety assessments of streamed lines, the
//! app-response watchers, the stale-plan watch and the overlapped `step_done` are tokio tasks, as they are asyncio
//! tasks in the Python. Its state sits behind one mutex that is never held across an await, so every stretch of code
//! between two awaits runs as one step, as on Python's single event loop. Cancelling an asyncio task is aborting a
//! tokio task here (it stops at its next await; guards abort its children). A whole run is cancelled with
//! [`Brain::cancel`] (a user stop, a closed session): the run lets go of held input first, as the Python's does after
//! its CancelledError. What the Python's subclass (server/dispatch.py's SessionBrain) overrides goes through
//! [`BrainHooks`]; the gate, the executor and the frame source are traits, so the app's wire gate and sink plug in.

use std::collections::{BTreeSet, HashMap};
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use starling_pycompat::pattern::Flags;
use starling_pycompat::re::PyRe;
use starling_pycompat::text;
use futures_util::StreamExt;
use serde_json::{Map, Value, json};
use tokio::sync::{Notify, mpsc};
use tokio::task::JoinHandle;

use crate::act::events::{HeldState, OSEvent};
use crate::act::executor::{ExecResult, Executor};
use crate::act::mapping::Mapping;
use crate::app_notes::AppNotes;
use crate::brain::prompt::{ContextArgs, PromptOptions, build_context, system_prompt};
use crate::brain::stream_guard::StreamGuard;
use crate::capture::ring::FrameRing;
use crate::clock::{ActionTiming, SessionClock, monotonic, round_to};
use crate::commands::{
    Command, GUIDE_VERBS, LineParser, MAX_LABEL_CHARS, MAX_STROKE_POINTS, MAX_STROKES_PER_TURN, MUTATING, NORM1000,
    Parsed, coordinate_space, element_describe, element_name, parse_line, quote,
};
use crate::decide::base::{self as dq, Answer, Decider, Question};
use crate::draw::{self, DrawBudget};
use crate::elements::{ElementStore, ElementTable, MAX_ELEMENTS};
use crate::platforms::resolve_platform;
use crate::providers::base::Provider;
use crate::redact::error_text;
use crate::safety::gate::{AX_FOCUS_FAILED, SafetyGate, Verdict, leaves_field_at};
use crate::safety::killswitch::KillSwitch;
use crate::tasks::TaskStore;
use crate::telemetry::Telemetry;
use crate::types::{Frame, Message};

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

const FOCUS_KEYS: &[&str] = &["return", "space"];
const MODIFIER_KEYS: &[&str] = &["cmd", "control", "option", "shift", "fn"];

/// DEICTIC: "this", "that", ... in what the user said.
pub static DEICTIC: std::sync::LazyLock<PyRe> = std::sync::LazyLock::new(|| {
    PyRe::new(
        r"\b(this|that|these|those|here|there|it)\b",
        Flags {
            ignore_case: true,
            ..Flags::default()
        },
    )
});
/// How long a run or batch that ends on an error, a cancel or a closed connection waits for the move back and
/// release that let go of the mouse.
pub const LET_GO_TIMEOUT_S: f64 = 3.0;
/// The CLI input monitor's interrupt for a key the user pressed. While a terminal confirmation is open it is the
/// user's answer, not a takeover.
pub const ANSWER_KEY: &str = "user key_down";
/// For this long after a terminal prompt closes, a Return (or keypad Enter) is still its answer.
pub const ANSWER_GRACE_S: f64 = 0.1;
/// The sink saw a stop after its last await before posting the line: the line was never sent.
pub const STOPPED_BEFORE_SEND: &str = "stopped_before_send";
/// Roles that keep keyboard focus once clicked or pressed. "field" and "combobox": the Rust clients' roles.
pub const TEXT_ROLES: &[&str] = &[
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
    "field",
    "combobox",
];

/// RETURN_KEYCODES: the Return keys the input monitor reports on the brain's own OS (VK_RETURN on Windows; Return
/// and keypad Enter on a Mac).
pub fn return_keycodes() -> &'static [i64] {
    if crate::platforms::sys_platform() == "win32" {
        &[0x0D]
    } else {
        &[36, 76]
    }
}

fn has(list: &[&str], s: &str) -> bool {
    list.contains(&s)
}

fn arg_str<'a>(cmd: &'a Command, k: &str) -> Option<&'a str> {
    cmd.args.get(k).and_then(Value::as_str)
}

fn arg_i64(cmd: &Command, k: &str) -> i64 {
    cmd.args
        .get(k)
        .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)))
        .unwrap_or(0)
}

fn keys_of(cmd: &Command) -> Vec<String> {
    cmd.args
        .get("keys")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|k| k.as_str().map(String::from)).collect())
        .unwrap_or_default()
}

/// A line after which keyboard focus may be somewhere else: the client's last focus report no longer counts until a
/// newer one arrives.
pub fn moves_focus(cmd: &Command) -> bool {
    let v = cmd.verb.as_str();
    if matches!(
        v,
        "el_focus" | "el_type" | "el_press" | "click" | "double" | "drag" | "open" | "type"
    ) {
        return true;
    }
    if v == "hold" || v == "release" {
        // Any key but a lone modifier: arrows, Escape, letters with a held Cmd all may move focus.
        let key = arg_str(cmd, "key");
        return key == Some("all") || key.is_none_or(|k| !has(MODIFIER_KEYS, k));
    }
    // Every press but plain modifiers.
    v == "press" && !keys_of(cmd).iter().all(|k| has(MODIFIER_KEYS, k))
}

/// Shortcuts the system handles, not the app in front, per platform (parsed key names: win and super are `cmd`, alt
/// is `option`, ctrl is `control`).
pub fn global_combos(platform: &str) -> Vec<BTreeSet<&'static str>> {
    let sets: &[&[&'static str]] = match platform {
        "windows" => &[
            &["cmd"],
            &["cmd", "s"],
            &["cmd", "r"],
            &["cmd", "tab"],
            &["control", "escape"],
            &["option", "tab"],
            &["option", "shift", "tab"],
        ],
        "linux" => &[
            &["cmd"],
            &["cmd", "space"],
            &["cmd", "tab"],
            &["option", "tab"],
            &["option", "shift", "tab"],
            &["option", "f2"],
        ],
        _ => &[
            &["cmd", "space"],
            &["cmd", "option", "space"],
            &["cmd", "tab"],
            &["cmd", "shift", "tab"],
        ],
    };
    sets.iter().map(|s| s.iter().copied().collect()).collect()
}

/// True for a `press` of a system-wide shortcut on this platform (cmd+space on macOS, win or alt+tab on Windows).
/// Err: an unknown platform (Python's ValueError).
pub fn global_shortcut(cmd: &Command, platform: Option<&str>) -> Result<bool, String> {
    if cmd.verb != "press" {
        return Ok(false);
    }
    let keys: BTreeSet<String> = keys_of(cmd)
        .into_iter()
        .map(|k| {
            if k.starts_with("right") && k != "right" {
                k["right".len()..].to_string()
            } else {
                k
            }
        })
        .collect();
    let platform = resolve_platform(platform)?;
    Ok(global_combos(&platform)
        .iter()
        .any(|c| c.len() == keys.len() && c.iter().all(|k| keys.contains(*k))))
}

/// Is `front` (the frontmost app's name) what `open "opened"` asked for? Loose: "Chrome" matches "Google Chrome"; a
/// folder opens in Finder.
pub fn same_app(opened: &str, front: &str) -> bool {
    let norm = |s: &str| {
        let l = text::lower(text::strip(s));
        text::strip(l.strip_suffix(".app").unwrap_or(&l)).to_string()
    };
    let (a, b) = (norm(opened), norm(front));
    !a.is_empty() && !b.is_empty() && (b.contains(&a) || a.contains(&b) || b == "finder")
}

// ------------------------------------------------------------------------------------------------------ config

/// `BrainConfig`, with the Python's defaults.
#[derive(Debug, Clone)]
pub struct BrainConfig {
    pub max_turns: i64,
    pub max_seconds: f64,
    pub max_tokens: i64,
    pub frames_per_turn: i64,
    pub app_response_timeout_s: f64,
    pub dry_run: bool,
    pub verify_done: bool,
    /// step_done below this: keep going, or report unverified.
    pub done_threshold: f64,
    /// After a turn that acted but did not say done, ask step_done about the whole task while the next planner turn
    /// starts; at or above this the task ends verified and that turn's commands never run. None disables it.
    pub early_done_threshold: Option<f64>,
    /// Default (None): on in live mode only.
    pub replan_check: Option<bool>,
    /// Changes smaller than this share of the frame never trigger needs_replan.
    pub replan_min_area: f64,
    pub show_events: bool,
    /// "auto" (the provider's convention), "pixels" or "norm1000".
    pub coordinate_space: String,
    /// The user's spoken language (ISO 639-1, "" = not set).
    pub language: String,
    /// Guide mode: the teaching prompt; every line outside GUIDE_VERBS is refused here.
    pub guide: bool,
    /// The client's OS: macos, windows or linux; None: the brain's own.
    pub platform: Option<String>,
    /// The client draws every shape, the answer card and ink (capability `draw`).
    pub draw: bool,
    /// The model sees its own drawings in the screenshots.
    pub draw_visible: bool,
    /// The app client runs the lines: it can `open "Name"`.
    pub app_client: bool,
    /// Background mode: global shortcuts are refused here, and the rest of that turn is skipped.
    pub background: bool,
}

impl Default for BrainConfig {
    fn default() -> BrainConfig {
        BrainConfig {
            max_turns: 6,
            max_seconds: 120.0,
            max_tokens: 600,
            frames_per_turn: 1,
            app_response_timeout_s: 1.5,
            dry_run: true,
            verify_done: true,
            done_threshold: 0.5,
            early_done_threshold: Some(0.8),
            replan_check: None,
            replan_min_area: 0.02,
            show_events: true,
            coordinate_space: "auto".into(),
            language: String::new(),
            guide: false,
            platform: None,
            draw: true,
            draw_visible: false,
            app_client: false,
            background: false,
        }
    }
}

/// One action's timing, shared: the loop fills marks in as they happen (an app-response watcher later), on the same
/// object it logged and returned.
pub type Timing = Arc<Mutex<ActionTiming>>;

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn new_timing(t: ActionTiming) -> Timing {
    Arc::new(Mutex::new(t))
}

#[allow(clippy::too_many_arguments)]
fn timing_at(
    turn: i64,
    index: i64,
    command: impl Into<String>,
    frame_t: f64,
    request_t: f64,
    headers_t: Option<f64>,
    line_start_t: f64,
    line_done_t: f64,
) -> ActionTiming {
    let mut t = ActionTiming::new(turn, index, command);
    t.frame_t = Some(frame_t);
    t.request_t = Some(request_t);
    t.headers_t = headers_t;
    t.line_start_t = Some(line_start_t);
    t.line_done_t = Some(line_done_t);
    t
}

/// `RunResult`.
#[derive(Debug, Clone, Default)]
pub struct RunResult {
    /// done | asked | unverified | max_turns | timeout | stopped | stuck | error
    pub status: String,
    pub summary: String,
    pub turns: i64,
    pub commands: i64,
    pub timings: Vec<Timing>,
    pub error: Option<String>,
    /// step_done probability when the model said done.
    pub verified_p: Option<f64>,
    /// status "error": the provider's name when the model call itself failed; "" for any other failure.
    pub failed_model: String,
}

impl RunResult {
    pub fn new(status: &str) -> RunResult {
        RunResult {
            status: status.into(),
            ..RunResult::default()
        }
    }

    /// The timings' values now.
    pub fn timing_values(&self) -> Vec<ActionTiming> {
        self.timings.iter().map(|t| lock(t).clone()).collect()
    }
}

/// An exception that ends a turn or a run: Python's class name and `str(exc)` (and the request host, for a network
/// error), shown through `redact::error_text`.
#[derive(Debug, Clone, PartialEq)]
pub struct BrainError {
    pub type_name: String,
    pub message: String,
    pub host: Option<String>,
}

impl BrainError {
    pub fn new(type_name: &str, message: impl Into<String>) -> BrainError {
        BrainError {
            type_name: type_name.into(),
            message: message.into(),
            host: None,
        }
    }

    /// asyncio's CancelledError.
    pub fn cancelled() -> BrainError {
        BrainError::new("CancelledError", "")
    }

    pub fn is_cancelled(&self) -> bool {
        self.type_name == "CancelledError"
    }

    /// `error_text(exc, limit)`.
    pub fn text(&self, limit: usize) -> String {
        error_text(&self.type_name, &self.message, self.host.as_deref(), limit)
    }
}

impl std::fmt::Display for BrainError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.type_name, self.message)
    }
}

impl std::error::Error for BrainError {}

/// `Printer`: "[  1.234] message" lines on the session clock.
pub type Printer = Arc<dyn Fn(&str) + Send + Sync>;

/// `Printer(clock)`: to standard output.
pub fn printer(clock: Arc<SessionClock>) -> Printer {
    Arc::new(move |msg: &str| println!("[{:7.3}] {msg}", clock.now()))
}

fn mono_to_session(clock: &SessionClock, mono: Option<f64>) -> Option<f64> {
    mono.map(|m| clock.from_mono(m))
}

// --------------------------------------------------------------------------------------------- what it drives

/// `FrameSource`: where frames come from (capture.ring.FrameRing).
pub trait FrameSource: Send + Sync {
    fn latest(&self, n: i64) -> Vec<Frame>;
    fn newest(&self) -> Option<Frame>;
    fn wait_first(&self, timeout: f64) -> BoxFuture<'_, Option<Frame>>;
    fn wait_change_after(&self, t: f64, timeout: f64, client_t: Option<f64>) -> BoxFuture<'_, Option<Frame>>;
    /// `getattr(ring, "changes", None)`
    fn changes(&self) -> Option<i64> {
        None
    }
    /// `getattr(ring, "seq", None)`
    fn seq(&self) -> Option<i64> {
        None
    }
}

impl FrameSource for FrameRing {
    fn latest(&self, n: i64) -> Vec<Frame> {
        FrameRing::latest(self, n)
    }
    fn newest(&self) -> Option<Frame> {
        FrameRing::newest(self)
    }
    fn wait_first(&self, timeout: f64) -> BoxFuture<'_, Option<Frame>> {
        Box::pin(FrameRing::wait_first(self, timeout))
    }
    fn wait_change_after(&self, t: f64, timeout: f64, client_t: Option<f64>) -> BoxFuture<'_, Option<Frame>> {
        Box::pin(FrameRing::wait_change_after(self, t, timeout, client_t))
    }
    fn changes(&self) -> Option<i64> {
        Some(FrameRing::changes(self))
    }
    fn seq(&self) -> Option<i64> {
        Some(FrameRing::seq(self))
    }
}

/// `CommandSink`: where lines run (act.executor.Executor, or the app's wire sink).
pub trait CommandSink: Send + Sync {
    fn execute<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
    ) -> BoxFuture<'a, Result<ExecResult, BrainError>>;
    /// Let go of every held key and button.
    fn release_all(&self) -> Vec<OSEvent>;
    /// `executor.held` now.
    fn held(&self) -> HeldState;
}

/// The brain's own executor as a sink (the terminal runner's, and the tests').
pub struct LocalSink {
    pub executor: tokio::sync::Mutex<Executor>,
}

impl LocalSink {
    pub fn new(executor: Executor) -> LocalSink {
        LocalSink {
            executor: tokio::sync::Mutex::new(executor),
        }
    }
}

impl CommandSink for LocalSink {
    fn execute<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
    ) -> BoxFuture<'a, Result<ExecResult, BrainError>> {
        Box::pin(async move {
            let mut ex = self.executor.lock().await;
            ex.execute(cmd, frame)
                .await
                .map_err(|e| BrainError::new("BackendError", e.0))
        })
    }

    fn release_all(&self) -> Vec<OSEvent> {
        // A line still running holds the executor; its cancelled future lets go when it is dropped.
        match self.executor.try_lock() {
            Ok(mut ex) => ex.release_all(),
            Err(_) => vec![],
        }
    }

    fn held(&self) -> HeldState {
        self.executor.try_lock().map(|ex| ex.held.clone()).unwrap_or_default()
    }
}

/// Called around a terminal confirmation (the CLI's answer window, `Brain._finalize`).
pub type AnswerHook = Arc<dyn Fn(bool) + Send + Sync>;

/// What the loop needs of the safety gate (safety.gate.SafetyGate; the app's WireGate).
pub trait BrainGate: Send + Sync {
    #[allow(clippy::too_many_arguments)]
    fn assess<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
        context: &'a str,
        under: &'a str,
        targets: &'a [Value],
        held: &'a [String],
        allow_fast: bool,
    ) -> BoxFuture<'a, Verdict>;
    fn finalize<'a>(&'a self, cmd: &'a Command, v: Verdict) -> BoxFuture<'a, Verdict>;
    /// `finalize` with the user's terminal answer marked: `answering(true)` before the confirm callback runs,
    /// `answering(false)` after. A gate without a confirm callback, or the app's, finalizes as usual.
    fn finalize_answering<'a>(&'a self, cmd: &'a Command, v: Verdict, answering: AnswerHook) -> BoxFuture<'a, Verdict> {
        let _ = answering;
        self.finalize(cmd, v)
    }
    /// `gate.confirm is not None`
    fn has_confirm(&self) -> bool;
    /// `gate.held`
    fn held(&self) -> BTreeSet<String>;
    fn set_held(&self, held: BTreeSet<String>);
    /// `gate.mouse_held()`
    fn mouse_held(&self) -> bool;
    /// Murmur: the risk question about an app line's request (`murmur "..."`), as (score, ms, backend, threshold), or
    /// None for a gate that asks no decider. The gate's screen checks know only Starling's verbs.
    fn app_line_risk<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
        context: &'a str,
    ) -> BoxFuture<'a, AppLineRisk> {
        let _ = (cmd, frame, context);
        Box::pin(async { None })
    }
    /// Murmur: the gate's hard rules on an app line's request, read as text the agent would type (dangerous shell
    /// text, another agent with its checks off, a line break): a deny or a confirm, or None. A gate without rules
    /// answers None.
    fn app_line_rules(&self, text: &str) -> Option<Verdict> {
        let _ = text;
        None
    }
}

/// The request of an app line as the line the gate's text rules read: `type "<request>"`.
pub fn as_typed(text: &str) -> Command {
    let mut args = Map::new();
    args.insert("text".into(), json!(text));
    Command::new(
        "type",
        args,
        &format!("type {}", starling_lines::commands::quote(text)),
        0,
    )
}

/// Murmur: an app line's risk answer: (score, ms, backend, threshold), or None for a gate that asks no decider.
pub type AppLineRisk = Option<(Option<f64>, f64, String, f64)>;

/// Murmur: lines the embedding app carries out itself. Murmur's `murmur "<request>"` hands one request to Murmur's
/// own agent (files, meetings, memory, quick commands, system actions, browser tools, messages, coding helpers) and
/// reads its answer back. Each verb takes one quoted string; the app registers its verbs with
/// `starling_lines::commands::set_app_verbs` so the grammar takes them. A brain without app lines (the default) has
/// Starling's grammar and prompt.
pub trait AppLines: Send + Sync {
    fn verbs(&self) -> Vec<String>;
    /// The prompt addition: a short, clearly marked section the planner gets with its hints.
    fn hint(&self) -> String;
    /// Carry out `text`: what was done or found (Ok), or why not (Err). `should_stop` turns true on a stop.
    fn run<'a>(
        &'a self,
        verb: &'a str,
        text: &'a str,
        should_stop: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> BoxFuture<'a, Result<String, String>>;
}

impl BrainGate for SafetyGate {
    fn app_line_rules(&self, text: &str) -> Option<Verdict> {
        self.rule_check(&as_typed(text), &[])
    }

    fn app_line_risk<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
        context: &'a str,
    ) -> BoxFuture<'a, AppLineRisk> {
        Box::pin(async move {
            let (score, ms, backend) = self.risk(cmd, frame, context, "", &[]).await;
            Some((score, ms, backend, self.threshold))
        })
    }

    fn assess<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
        context: &'a str,
        under: &'a str,
        targets: &'a [Value],
        held: &'a [String],
        allow_fast: bool,
    ) -> BoxFuture<'a, Verdict> {
        Box::pin(SafetyGate::assess(
            self, cmd, frame, context, under, targets, held, allow_fast,
        ))
    }

    fn finalize<'a>(&'a self, cmd: &'a Command, v: Verdict) -> BoxFuture<'a, Verdict> {
        Box::pin(SafetyGate::finalize(self, cmd, v))
    }

    fn finalize_answering<'a>(&'a self, cmd: &'a Command, v: Verdict, answering: AnswerHook) -> BoxFuture<'a, Verdict> {
        Box::pin(async move {
            // SafetyGate.finalize, with the confirm callback wrapped as the Python's Brain._finalize wraps it.
            let mut v = self.ordered_verdict(cmd, v);
            if v.action == "confirm" && self.live {
                let mut ok = false;
                if let Some(confirm) = &self.confirm {
                    answering(true);
                    ok = confirm(cmd.clone(), v.clone()).await.unwrap_or(false);
                    answering(false);
                }
                if ok {
                    v.action = "allow".into();
                    v.reason = format!("{} (confirmed by user)", v.reason);
                } else {
                    v.action = "deny".into();
                    v.reason = format!("{} (not confirmed)", v.reason);
                }
            }
            if v.action != "deny" {
                let key = cmd.args.get("key").and_then(Value::as_str).unwrap_or("").to_string();
                let mut held = self.held_set();
                if cmd.verb == "hold" {
                    held.insert(key);
                } else if cmd.verb == "release" {
                    if key == "all" {
                        held.clear();
                    } else {
                        held.remove(&key);
                    }
                }
            }
            v
        })
    }

    fn has_confirm(&self) -> bool {
        self.confirm.is_some()
    }

    fn held(&self) -> BTreeSet<String> {
        self.held_set().clone()
    }

    fn set_held(&self, held: BTreeSet<String>) {
        *self.held_set() = held;
    }

    fn mouse_held(&self) -> bool {
        SafetyGate::mouse_held(self, &[])
    }
}

/// act/ax.py's `AXElement`: what the accessibility chain under a point reports.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct AXElement {
    pub role: String,
    pub title: String,
    pub description: String,
    pub value: String,
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl AXElement {
    pub fn new(role: &str, title: &str) -> AXElement {
        AXElement {
            role: role.into(),
            title: title.into(),
            ..AXElement::default()
        }
    }

    /// `label()`: `button 'Save'`.
    pub fn label(&self) -> String {
        let name = [&self.title, &self.description, &self.value]
            .into_iter()
            .find(|s| !s.is_empty())
            .cloned()
            .unwrap_or_default();
        let name = text::prefix(&name.replace('\n', " "), 60).to_string();
        let role = self.role.strip_prefix("AX").unwrap_or(&self.role);
        let role = if role.is_empty() { "element" } else { role };
        text::strip(&format!("{role} {}", text::repr(&name))).to_string()
    }
}

/// point/dexter.py's `PointResult`: how one `point "..."` instruction ended.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct PointResult {
    /// done | pressed (dry-run) | impossible | timeout | stopped | error
    pub status: String,
    pub detail: String,
    pub steps: i64,
    pub step_ms: Vec<f64>,
    pub inference_ms: Vec<f64>,
    pub lines: Vec<String>,
    pub setup_ms: f64,
    pub first_press_ms: Option<f64>,
}

impl PointResult {
    pub fn summary(&self) -> String {
        let mut s = format!("pointer {}", self.status);
        if !self.detail.is_empty() {
            s += &format!(" ({})", self.detail);
        }
        let sorted = |v: &[f64]| {
            let mut o = v.to_vec();
            o.sort_by(|a, b| a.total_cmp(b));
            o
        };
        if !self.step_ms.is_empty() {
            let o = sorted(&self.step_ms);
            s += &format!(
                ", {} steps, step median {:.0} ms, max {:.0} ms",
                self.steps,
                o[o.len() / 2],
                o[o.len() - 1]
            );
        }
        if !self.inference_ms.is_empty() {
            let o = sorted(&self.inference_ms);
            s += &format!(", inference median {:.0} ms", o[o.len() / 2]);
        }
        s += &format!(", setup {:.0} ms", self.setup_ms);
        if let Some(f) = self.first_press_ms {
            s += &format!(", first press {f:.0} ms");
        }
        s
    }
}

/// What the pointer lane calls for each line it wants run: true when it ran.
pub type PointDispatch = Arc<dyn Fn(String) -> BoxFuture<'static, Result<bool, BrainError>> + Send + Sync>;

/// The pointer lane for `point "..."` lines (point/dexter.py).
pub trait BrainPointer: Send + Sync {
    fn name(&self) -> String;
    fn point<'a>(
        &'a self,
        instruction: &'a str,
        frames: Arc<dyn FrameSource>,
        dispatch: PointDispatch,
        should_stop: Arc<dyn Fn() -> bool + Send + Sync>,
        stop_after_press: bool,
    ) -> BoxFuture<'a, Result<PointResult, BrainError>>;
}

pub type CursorFn = Arc<dyn Fn() -> Result<(f64, f64), String> + Send + Sync>;
pub type AxChainFn = Arc<dyn Fn(f64, f64) -> Result<Vec<AXElement>, String> + Send + Sync>;
pub type UserIdleFn = Arc<dyn Fn() -> f64 + Send + Sync>;

/// What server/dispatch.py's SessionBrain overrides. Every method has the plain Brain's behaviour by default.
pub trait BrainHooks: Send + Sync {
    /// `stops_on_refused_line`: a mutating line that is denied, declined or fails stops the run (the app's brain
    /// stops or recovers on each line in its own dispatch).
    fn stops_on_refused_line(&self) -> bool {
        true
    }
    /// `client_focus()`: the element with keyboard focus as the client last reported it.
    fn client_focus(&self, _brain: &Brain) -> Option<Value> {
        None
    }
    /// `frontmost_app()`: the frontmost app's name, when the client reports it.
    fn frontmost_app(&self, _brain: &Brain) -> Option<String> {
        None
    }
    /// `notes_app()`: the app whose notes this turn may see.
    fn notes_app(&self, brain: &Brain) -> Option<String> {
        self.frontmost_app(brain)
    }
    /// After the loop's own `_note_focus_moved` (which set `focus_moved_t`).
    fn note_focus_moved(&self, _brain: &Brain) {}
    /// `_dispatch`: gate and run one line. The default is the loop's own ([`Brain::base_dispatch`]).
    fn dispatch(
        &self,
        brain: Arc<Brain>,
        cmd: Command,
        timing: Timing,
        frame: Frame,
        assessment: Option<Assessment>,
        plan: Option<Plan>,
    ) -> BoxFuture<'static, Result<(), BrainError>> {
        brain.base_dispatch(cmd, timing, frame, assessment, plan)
    }
    /// Runs after each turn (`SessionBrain._turn`'s `report_updates`).
    fn after_turn(&self, _brain: Arc<Brain>) -> BoxFuture<'static, ()> {
        Box::pin(async {})
    }
    /// Runs after a run (`SessionBrain.run`'s `report_updates`).
    fn after_run(&self, _brain: Arc<Brain>) -> BoxFuture<'static, ()> {
        Box::pin(async {})
    }
    /// `_release_after_stalled_move`: send `release mouse` without waiting for it to run. Commands run in this process
    /// here, so a move back cannot stall: nothing to do.
    fn release_after_stalled_move(&self, _brain: Arc<Brain>) -> BoxFuture<'static, ()> {
        Box::pin(async {})
    }
}

/// The plain Brain's behaviour.
pub struct NoHooks;
impl BrainHooks for NoHooks {}

/// asyncio.Event.
#[derive(Default)]
pub struct Event {
    flag: AtomicBool,
    notify: Notify,
}

impl Event {
    pub fn new() -> Event {
        Event::default()
    }
    pub fn set(&self) {
        self.flag.store(true, Ordering::SeqCst);
        self.notify.notify_waiters();
    }
    pub fn clear(&self) {
        self.flag.store(false, Ordering::SeqCst);
    }
    pub fn is_set(&self) -> bool {
        self.flag.load(Ordering::SeqCst)
    }
    pub async fn wait(&self) {
        loop {
            let n = self.notify.notified();
            tokio::pin!(n);
            n.as_mut().enable();
            if self.is_set() {
                return;
            }
            n.await;
        }
    }
}

/// `gate.assess(...)` running as its own task (a streamed line's assessment).
pub struct Assessment(JoinHandle<Verdict>);

impl Assessment {
    pub fn cancel(&self) {
        self.0.abort();
    }
    async fn value(self) -> Result<Verdict, BrainError> {
        self.0.await.map_err(|_| BrainError::cancelled())
    }
}

/// `_plan(cmd)`: what the gate needs about where a line lands (`targets`, `held`), and the line's planning number
/// (the Python's `id(cmd)` for the hold points).
#[derive(Debug, Clone, PartialEq)]
pub struct Plan {
    pub targets: Vec<Value>,
    pub held: Vec<String>,
    pub key: u64,
}

/// Aborts tasks when dropped: a cancelled turn's children (asyncio cancels and gathers them).
struct AbortOnDrop(Vec<tokio::task::AbortHandle>);
impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        for h in &self.0 {
            h.abort();
        }
    }
}

// ----------------------------------------------------------------------------------------------- state

/// The brain's mutable state (fields as the Python's attributes).
pub struct BrainState {
    pub provider: Arc<dyn Provider>,
    pub decider: Option<Arc<dyn Decider>>,
    pub cursor: Option<CursorFn>,
    pub ax_chain: Option<AxChainFn>,
    pub user_idle: Option<UserIdleFn>,
    pub pointer: Option<Arc<dyn BrainPointer>>,
    /// Murmur: the app's own lines (see [`AppLines`]); None in Starling.
    pub app_lines: Option<Arc<dyn AppLines>>,
    pub elements: Option<Arc<ElementStore>>,
    pub app_notes: Option<Arc<AppNotes>>,
    /// The table shown to the model this turn.
    pub table: Option<Arc<ElementTable>>,
    pub pointer_at: Option<(i64, i64)>,
    pub focus: Option<Value>,
    pub client_stale: bool,
    pub planned_held: BTreeSet<String>,
    pub hold_points: HashMap<u64, Option<(i64, i64)>>,
    pub held_at: Option<(i64, i64)>,
    pub focus_moved_t: f64,
    pub releasing: bool,
    pub moving_back: bool,
    pub space: String,
    pub cfg: BrainConfig,
    pub task: Option<String>,
    pub note_task_id: Option<i64>,
    pub confirmed: Vec<String>,
    pub feedback: Vec<String>,
    pub transcript: Vec<String>,
    pub hints: Vec<String>,
    /// Hints that go to the model but stay out of run logs (the user's memory).
    pub private_hints: Vec<String>,
    pub timings: Vec<Timing>,
    pub extra_images: Vec<Frame>,
    pub answering: bool,
    pub asked_t: f64,
    pub answered_t: f64,
    pub takeovers: i64,
    pub task_from_partial: bool,
    pub done_summary: Option<String>,
    pub last_dispatch_t: Option<f64>,
    pub last_dispatch_client_t: Option<f64>,
    pub last_posted_client_t: Option<f64>,
    pub last_mutating_cmd: Option<Command>,
    pub changes_at_mutation: Option<i64>,
    pub seq_at_mutation: Option<i64>,
    pub watchers: Vec<JoinHandle<()>>,
    pub hold: Option<Arc<Event>>,
    pub turn_mutated: bool,
    pub model_failed: bool,
    pub last_point: Option<PointResult>,
    pub inspected: bool,
    pub showed: bool,
    pub refused_turn: bool,
    pub turn_strokes: usize,
    pub stroke_points: usize,
    pub stroke_capped: bool,
    pub opened: Option<String>,
    pub said: Vec<String>,
    pub turn_verbs: BTreeSet<String>,
    pub draw_budget: DrawBudget,
    pub turn_actions: Vec<String>,
    pub prev_actions: Vec<String>,
    pub repeat_streak: i64,
    pub replans_skipped: i64,
    pub changing_areas: Vec<[f64; 4]>,
    pub repeat_blocked: Vec<String>,
}

/// `Brain(...)`'s keywords.
pub struct BrainParts {
    pub provider: Arc<dyn Provider>,
    pub decider: Option<Arc<dyn Decider>>,
    pub ring: Arc<dyn FrameSource>,
    pub executor: Arc<dyn CommandSink>,
    pub gate: Arc<dyn BrainGate>,
    pub clock: Arc<SessionClock>,
    pub telemetry: Option<Arc<Telemetry>>,
    pub tasks: Option<Arc<TaskStore>>,
    pub killswitch: Arc<KillSwitch>,
    pub config: Option<BrainConfig>,
    pub printer: Option<Printer>,
    pub cursor: Option<CursorFn>,
    pub ax_chain: Option<AxChainFn>,
    pub user_idle: Option<UserIdleFn>,
    pub pointer: Option<Arc<dyn BrainPointer>>,
    /// Murmur: the app's own lines (see [`AppLines`]).
    pub app_lines: Option<Arc<dyn AppLines>>,
    pub elements: Option<Arc<ElementStore>>,
    pub app_notes: Option<Arc<AppNotes>>,
    pub hooks: Option<Arc<dyn BrainHooks>>,
}

impl BrainParts {
    /// The required parts; everything else as the Python's defaults.
    pub fn new(
        provider: Arc<dyn Provider>,
        decider: Option<Arc<dyn Decider>>,
        ring: Arc<dyn FrameSource>,
        executor: Arc<dyn CommandSink>,
        gate: Arc<dyn BrainGate>,
        clock: Arc<SessionClock>,
        killswitch: Arc<KillSwitch>,
    ) -> BrainParts {
        BrainParts {
            provider,
            decider,
            ring,
            executor,
            gate,
            clock,
            telemetry: None,
            tasks: None,
            killswitch,
            config: None,
            printer: None,
            cursor: None,
            ax_chain: None,
            user_idle: None,
            pointer: None,
            app_lines: None,
            elements: None,
            app_notes: None,
            hooks: None,
        }
    }
}

pub struct Brain {
    pub ring: Arc<dyn FrameSource>,
    pub executor: Arc<dyn CommandSink>,
    pub gate: Arc<dyn BrainGate>,
    pub clock: Arc<SessionClock>,
    pub telemetry: Option<Arc<Telemetry>>,
    pub tasks: Arc<TaskStore>,
    pub killswitch: Arc<KillSwitch>,
    pub print: Mutex<Printer>,
    pub hooks: Arc<dyn BrainHooks>,
    pub interrupted: Event,
    cancelled: Event,
    keys: AtomicU64,
    st: Mutex<BrainState>,
}

/// The question names of a decision, for logs and prints.
fn names(questions: &[Question]) -> Vec<String> {
    questions.iter().map(|q| q.name.clone()).collect()
}

fn answer_dict(a: &Answer) -> Value {
    let mut out = Map::new();
    if let Value::Object(m) = a.to_value() {
        for (k, v) in m {
            if !v.is_null() {
                out.insert(k, v);
            }
        }
    }
    Value::Object(out)
}

fn num(v: &Value) -> Option<f64> {
    if v.is_boolean() { None } else { v.as_f64() }
}

impl Brain {
    /// `Brain(provider=..., ...)`. Err: an unknown coordinate space in the config (Python's ValueError).
    pub fn new(p: BrainParts) -> Result<Arc<Brain>, String> {
        let cfg = p.config.unwrap_or_default();
        let space = coordinate_space(p.provider.coordinate_space().as_deref(), Some(&cfg.coordinate_space))?;
        let clock = p.clock.clone();
        let st = BrainState {
            provider: p.provider,
            decider: p.decider,
            cursor: p.cursor,
            ax_chain: p.ax_chain,
            user_idle: p.user_idle,
            pointer: p.pointer,
            app_lines: p.app_lines,
            elements: p.elements,
            app_notes: p.app_notes,
            table: None,
            pointer_at: None,
            focus: None,
            client_stale: false,
            planned_held: BTreeSet::new(),
            hold_points: HashMap::new(),
            held_at: None,
            focus_moved_t: 0.0,
            releasing: false,
            moving_back: false,
            space,
            cfg,
            task: None,
            note_task_id: None,
            confirmed: vec![],
            feedback: vec![],
            transcript: vec![],
            hints: vec![],
            private_hints: vec![],
            timings: vec![],
            extra_images: vec![],
            answering: false,
            asked_t: f64::INFINITY,
            answered_t: f64::NEG_INFINITY,
            takeovers: 0,
            task_from_partial: false,
            done_summary: None,
            last_dispatch_t: None,
            last_dispatch_client_t: None,
            last_posted_client_t: None,
            last_mutating_cmd: None,
            changes_at_mutation: None,
            seq_at_mutation: None,
            watchers: vec![],
            hold: None,
            turn_mutated: false,
            model_failed: false,
            last_point: None,
            inspected: false,
            showed: false,
            refused_turn: false,
            turn_strokes: 0,
            stroke_points: 0,
            stroke_capped: false,
            opened: None,
            said: vec![],
            turn_verbs: BTreeSet::new(),
            draw_budget: DrawBudget::default(),
            turn_actions: vec![],
            prev_actions: vec![],
            repeat_streak: 0,
            replans_skipped: 0,
            changing_areas: vec![],
            repeat_blocked: vec![],
        };
        Ok(Arc::new(Brain {
            ring: p.ring,
            executor: p.executor,
            gate: p.gate,
            telemetry: p.telemetry,
            tasks: p.tasks.unwrap_or_else(|| Arc::new(TaskStore::new())),
            killswitch: p.killswitch,
            print: Mutex::new(p.printer.unwrap_or_else(|| printer(clock.clone()))),
            clock,
            hooks: p.hooks.unwrap_or_else(|| Arc::new(NoHooks)),
            interrupted: Event::new(),
            cancelled: Event::new(),
            keys: AtomicU64::new(0),
            st: Mutex::new(st),
        }))
    }

    /// The brain's state (never hold it across an await).
    pub fn state(&self) -> MutexGuard<'_, BrainState> {
        lock(&self.st)
    }

    fn say(&self, msg: &str) {
        let p = lock(&self.print).clone();
        p(msg);
    }

    /// Replace the printer (`brain.print = ...`).
    pub fn set_printer(&self, p: Printer) {
        *lock(&self.print) = p;
    }

    // ------------------------------------------------------------------ utils

    fn log(&self, type_: &str, fields: &[(&str, Value)]) {
        if let Some(t) = &self.telemetry {
            t.event(type_, fields);
        }
    }

    /// Was a key pressed at `at` (time.monotonic, on the monitor's thread) part of the answer to a terminal
    /// confirmation? Judged by when the key was pressed, never by when the loop got to it.
    fn answers_prompt(st: &BrainState, keycode: Option<i64>, at: f64) -> bool {
        if at < st.asked_t {
            // Pressed before the last prompt opened: a takeover.
            return false;
        }
        if st.answering {
            return true;
        }
        at < st.answered_t
            || (keycode.is_some_and(|k| return_keycodes().contains(&k)) && at - st.answered_t < ANSWER_GRACE_S)
    }

    /// Called from the input monitor when the user takes over. `at`: time.monotonic when the key was pressed (None:
    /// now). Safe from any thread.
    pub fn interrupt(&self, reason: &str, keycode: Option<i64>, at: Option<f64>) {
        {
            let mut st = self.state();
            if reason == ANSWER_KEY && Brain::answers_prompt(&st, keycode, at.unwrap_or_else(monotonic)) {
                // The user is typing the answer to a terminal confirmation, or its Return arrived late: not a
                // takeover. The kill switch (Esc twice) and a mouse takeover still stop the line.
                drop(st);
                self.log("interrupt_ignored", &[("reason", json!(reason))]);
                return;
            }
            if reason.starts_with("user") {
                st.takeovers += 1;
            }
        }
        self.interrupted.set();
        self.log("interrupt", &[("reason", json!(reason))]);
    }

    /// User takeovers that were not ignored (the CLI stops a type line when this changes while it types).
    pub fn takeovers(&self) -> i64 {
        self.state().takeovers
    }

    /// Final transcript. If the task started from a partial, upgrade it.
    pub fn add_utterance(&self, text_: &str) {
        let mut st = self.state();
        st.transcript.push(text_.to_string());
        if st.task_from_partial && st.task.as_deref().is_some_and(|t| !t.is_empty()) {
            st.task_from_partial = false;
            let task = st.task.clone().unwrap_or_default();
            if text::strip(text_) != text::strip(&task) {
                st.feedback.push(format!(
                    "The user finished speaking; full request: {}",
                    text::repr(text_)
                ));
                st.task = Some(text_.to_string());
            }
        }
    }

    fn task(&self) -> String {
        self.state().task.clone().unwrap_or_default()
    }

    fn cursor_px(&self, frame: &Frame) -> Option<(i64, i64)> {
        let cursor = self.state().cursor.clone()?;
        frame.display.as_ref()?;
        let (gx, gy) = cursor().ok()?;
        Mapping::for_frame(frame).to_shot(gx, gy)
    }

    async fn decide(&self, questions: Vec<Question>, text_: String, images: Vec<Frame>) -> Option<Vec<Answer>> {
        let decider = self.state().decider.clone()?;
        let t0 = std::time::Instant::now();
        let r = tokio::time::timeout(
            Duration::from_secs_f64(8.0),
            decider.decide(&questions, &text_, &images, None),
        )
        .await;
        let answers = match r {
            Ok(Ok(a)) => a,
            Ok(Err(e)) => {
                self.decide_failed(&questions, e.type_name(), e.message());
                return None;
            }
            Err(_) => {
                self.decide_failed(&questions, "TimeoutError", "");
                return None;
            }
        };
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        self.log(
            "decision",
            &[
                ("backend", json!(decider.name())),
                ("ms", json!(round_to(ms, 1))),
                ("answers", Value::Array(answers.iter().map(answer_dict).collect())),
            ],
        );
        Some(answers)
    }

    fn decide_failed(&self, questions: &[Question], type_name: &str, message: &str) {
        self.say(&format!(
            "decide {} failed: {type_name}: {}",
            names(questions).join(","),
            text::prefix(message, 120)
        ));
        self.log(
            "decision_error",
            &[
                ("questions", json!(names(questions))),
                ("error", json!(text::prefix(message, 300))),
            ],
        );
    }

    // --------------------------------------------------------------- grounding

    /// Resolve 'this/that' to an AX element near the cursor via `target`.
    pub async fn ground_target(&self, utterance: &str, frame: &Frame) {
        let (ax, cursor, space) = {
            let st = self.state();
            (st.ax_chain.clone(), st.cursor.clone(), st.space.clone())
        };
        let (Some(ax), Some(cursor)) = (ax, cursor) else { return };
        if !DEICTIC.is_search(utterance) || frame.display.is_none() {
            return;
        }
        let Ok((gx, gy)) = cursor() else { return };
        let Ok(chain) = ax(gx, gy) else { return };
        let mut labels: Vec<(String, AXElement)> = vec![];
        for el in chain {
            let l = el.label();
            if !labels.iter().any(|(x, _)| *x == l) {
                labels.push((l, el));
            }
        }
        if labels.len() < 2 {
            if let Some((l, _)) = labels.first() {
                self.state().hints.push(format!("Element under the cursor: {l}"));
            }
            return;
        }
        let q = dq::target(labels.iter().map(|(l, _)| l.clone()));
        let Some(answers) = self
            .decide(vec![q], format!("User said: {utterance}"), vec![frame.clone()])
            .await
        else {
            return;
        };
        let Some(choice) = answers.first().and_then(|a| a.choice.clone()) else {
            return;
        };
        // dict(labels)[choice]: the last element with that label (a KeyError for an unknown one ends grounding).
        let Some(el) = labels.iter().rev().find(|(l, _)| *l == choice).map(|(_, e)| e.clone()) else {
            return;
        };
        let m = Mapping::for_frame(frame);
        let mut center = if el.w != 0.0 {
            m.to_shot(el.x + el.w / 2.0, el.y + el.h / 2.0)
        } else {
            None
        };
        if let Some((cx, cy)) = center
            && space == NORM1000
        {
            center = Some((
                text::round(cx as f64 * 1000.0 / frame.width as f64),
                text::round(cy as f64 * 1000.0 / frame.height as f64),
            ));
        }
        let where_ = center.map(|(x, y)| format!(" at {x} {y}")).unwrap_or_default();
        self.state()
            .hints
            .push(format!("User most likely means: {choice}{where_}"));
        self.say(&format!("target -> {choice}{where_}"));
    }

    // ---------------------------------------------------------------- dispatch

    /// Guide mode never acts: true for every line it does not allow. Background mode: true for global shortcuts and
    /// the rest of their turn, but never for the move back and release that let go of the mouse.
    pub fn refuses(&self, cmd: &Command) -> Result<bool, BrainError> {
        let st = self.state();
        if st.cfg.background && !st.releasing {
            let global =
                global_shortcut(cmd, st.cfg.platform.as_deref()).map_err(|e| BrainError::new("ValueError", e))?;
            if st.refused_turn || global {
                return Ok(true);
            }
        }
        Ok(st.cfg.guide && !has(GUIDE_VERBS, &cmd.verb))
    }

    /// A line that did not run (refused, skipped, denied or failed) was planned at stream time as if it would: drop
    /// the focus it planned.
    pub fn not_run(&self, cmd: &Command) {
        if moves_focus(cmd) {
            self.state().focus = None;
        }
    }

    fn finish_timing(&self, timing: &Timing) {
        self.state().timings.push(timing.clone());
    }

    fn set_extra(timing: &Timing, k: &str, v: Value) {
        lock(timing).extra.insert(k.into(), v);
    }

    fn extra(timing: &Timing, k: &str) -> Option<Value> {
        lock(timing).extra.get(k).cloned()
    }

    fn refuse(&self, cmd: &Command, timing: &Timing, assessment: Option<&Assessment>) {
        self.not_run(cmd);
        if let Some(a) = assessment {
            a.cancel();
        }
        {
            let mut t = lock(timing);
            t.dispatched_t = Some(self.clock.now());
            t.extra.insert("verdict".into(), json!("deny"));
        }
        let guide = self.state().cfg.guide;
        if !guide {
            let mut st = self.state();
            // Background: never a `done` from a turn whose plan could not run.
            if st.refused_turn {
                st.confirmed
                    .push(format!("{} (skipped: an earlier line was refused)", cmd.as_written()));
                drop(st);
            } else {
                st.refused_turn = true;
                st.confirmed
                    .push(format!("{} (refused: background mode)", cmd.as_written()));
                let can_open =
                    st.cfg.app_client && resolve_platform(st.cfg.platform.as_deref()).is_ok_and(|p| p == "macos");
                let how = if can_open {
                    "To launch or switch to an app write open \"App Name\"."
                } else {
                    "Work inside the app you are given, or click inside one of its windows."
                };
                st.feedback.push(format!(
                    "{} refused: in Background mode keys reach only the app in front, so system shortcuts (app \
                     search, the app switcher) do nothing. {how} The rest of that turn was skipped.",
                    cmd.as_written()
                ));
                drop(st);
                self.say(&format!("  REFUSED {}: background mode", cmd.raw));
                self.log("background_refused", &[("line", json!(cmd.raw))]);
            }
            self.finish_timing(timing);
            return;
        }
        {
            let mut st = self.state();
            st.confirmed
                .push(format!("{} (refused: guide mode never acts)", cmd.as_written()));
            st.feedback.push(format!(
                "{} refused: Guide mode never acts. Show it with point, circle or arrow and let the user do it.",
                cmd.as_written()
            ));
        }
        self.say(&format!("  REFUSED {}: guide mode", cmd.raw));
        self.log("guide_refused", &[("line", json!(cmd.raw))]);
        self.finish_timing(timing);
    }

    /// Check a draw line once (capability and limits). True: refused here, with feedback for the model; the run goes
    /// on (a drawing is not an action).
    pub fn refuses_draw(&self, cmd: &Command, timing: &Timing, assessment: Option<&Assessment>) -> bool {
        if !has(draw::ALL_DRAW_VERBS, &cmd.verb) {
            return false;
        }
        Brain::set_extra(timing, "draw_checked", json!(true));
        let Some(why) = self.draw_refusal(cmd) else {
            return false;
        };
        if let Some(a) = assessment {
            a.cancel();
        }
        {
            let mut t = lock(timing);
            t.dispatched_t = Some(self.clock.now());
            t.extra.insert("verdict".into(), json!("deny"));
            t.extra.insert("soft".into(), json!(true));
        }
        {
            let mut st = self.state();
            st.confirmed.push(format!("{} (not drawn: {why})", cmd.as_written()));
            st.feedback.push(format!("{} not drawn: {why}", cmd.as_written()));
        }
        self.say(&format!("  NOT DRAWN {}: {why}", cmd.raw));
        self.log("draw_refused", &[("line", json!(cmd.raw)), ("reason", json!(why))]);
        self.finish_timing(timing);
        true
    }

    /// Count a line against this turn's mouse-drawing limits, once, in command order. True: it went past a limit, or
    /// an earlier line did, so it is skipped. Not a denial: the run goes on.
    pub fn skips_past_stroke_limit(
        &self,
        cmd: &Command,
        timing: &Timing,
        assessment: Option<&Assessment>,
        key: Option<u64>,
    ) -> bool {
        Brain::set_extra(timing, "stroke_checked", json!(true));
        let Some(why) = self.stroke_limit(cmd) else {
            return false;
        };
        let first = {
            let mut st = self.state();
            let first = !st.stroke_capped;
            st.stroke_capped = true;
            first
        };
        self.not_run(cmd);
        if let Some(a) = assessment {
            a.cancel();
        }
        if cmd.verb == "hold" && arg_str(cmd, "key") == Some("mouse") {
            let mut st = self.state();
            if let Some(k) = key {
                st.hold_points.remove(&k);
            }
            st.planned_held.remove("mouse"); // the button never goes down
        }
        {
            let mut t = lock(timing);
            t.dispatched_t = Some(self.clock.now());
            t.extra.insert("verdict".into(), json!("deny"));
            t.extra.insert("soft".into(), json!(true));
            t.extra.insert("stroke_limit".into(), json!(true));
        }
        self.state()
            .confirmed
            .push(format!("{} (skipped: {why})", cmd.as_written()));
        if first {
            self.state().feedback.push(format!(
                "{} and the rest of that turn were skipped: {why}. One turn draws at most {MAX_STROKES_PER_TURN} \
                 strokes and {MAX_STROKE_POINTS} move points in one stroke; look at the new screenshot and draw the \
                 rest now.",
                cmd.as_written()
            ));
            self.say(&format!("  SKIPPED {}: {why}", cmd.raw));
            self.log("stroke_limit", &[("line", json!(cmd.raw)), ("reason", json!(why))]);
        }
        self.finish_timing(timing);
        true
    }

    fn stroke_limit(&self, cmd: &Command) -> Option<String> {
        let gate_mouse = self.gate.mouse_held();
        let mut st = self.state();
        let held = st.held_at.is_some() || gate_mouse;
        let key = arg_str(cmd, "key");
        if st.stroke_capped {
            if cmd.verb == "release" && (key != Some("mouse") || held) {
                return None;
            }
            return Some("an earlier line went past the drawing limit".into());
        }
        if cmd.verb == "drag" || (cmd.verb == "hold" && key == Some("mouse")) {
            if st.turn_strokes >= MAX_STROKES_PER_TURN {
                return Some(format!("more than {MAX_STROKES_PER_TURN} strokes in one turn"));
            }
            st.turn_strokes += 1;
            if cmd.verb == "hold" {
                st.stroke_points = 0;
            }
        } else if cmd.verb == "move" && held {
            if st.stroke_points >= MAX_STROKE_POINTS {
                return Some(format!("more than {MAX_STROKE_POINTS} move points in one stroke"));
            }
            st.stroke_points += 1;
        }
        None
    }

    fn draw_refusal(&self, cmd: &Command) -> Option<String> {
        let mut st = self.state();
        if !st.cfg.draw && !draw::is_legacy(cmd) {
            return Some(
                "this client cannot draw that; use say, point, or plain circle, arrow and highlight lines without \
                 labels, ids or options"
                    .into(),
            );
        }
        let now = self.clock.now();
        st.draw_budget.check(cmd, now)
    }

    /// The client reported something about the drawings (`draw.event`).
    pub fn draw_event(&self, kind: &str, ids: Option<&[String]>, by: &str) {
        let mut st = self.state();
        if kind == "cleared" {
            st.draw_budget.cleared();
        } else if kind == "dismissed" {
            st.draw_budget.dismissed(ids.unwrap_or(&[]));
        }
        let line = draw::feedback_line(kind, ids, by);
        // The same news twice tells the model nothing new: keep the first copy.
        if !st.feedback.contains(&line) {
            st.feedback.push(line);
        }
    }

    /// The smallest element of this turn's table under a point, or None.
    pub fn hit(&self, x: f64, y: f64) -> Option<Value> {
        let table = self.state().table.clone()?;
        let f = |el: &Value, k: &str| el.get(k).and_then(num).unwrap_or(0.0);
        table
            .elements()
            .filter(|(_, el)| {
                f(el, "x") <= x && x < f(el, "x") + f(el, "w") && f(el, "y") <= y && y < f(el, "y") + f(el, "h")
            })
            .map(|(n, el)| (f(el, "w") * f(el, "h"), n, el.clone()))
            .min_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)))
            .map(|h| h.2)
    }

    /// For a pixel click, the smallest element of this turn's table under the point; "" otherwise.
    pub fn under(&self, cmd: &Command) -> String {
        if !matches!(cmd.verb.as_str(), "click" | "double") || !cmd.args.contains_key("x") {
            return String::new();
        }
        self.hit(arg_i64(cmd, "x") as f64, arg_i64(cmd, "y") as f64)
            .map(|el| element_describe(&el))
            .unwrap_or_default()
    }

    fn note_focus_moved(&self) {
        self.state().focus_moved_t = monotonic();
        self.hooks.note_focus_moved(self);
    }

    /// What Space or Return would press: the brain's planned focus and, unless a line planned since may have moved
    /// focus, the client's report.
    fn focused(&self) -> Vec<Value> {
        let (mut out, stale) = {
            let st = self.state();
            (st.focus.clone().into_iter().collect::<Vec<_>>(), st.client_stale)
        };
        if !stale && let Some(f) = self.hooks.client_focus(self).filter(Brain::truthy) {
            out.push(f);
        }
        out
    }

    fn truthy(v: &Value) -> bool {
        match v {
            Value::Null => false,
            Value::Bool(b) => *b,
            Value::Number(n) => n.as_f64() != Some(0.0),
            Value::String(s) => !s.is_empty(),
            Value::Array(a) => !a.is_empty(),
            Value::Object(o) => !o.is_empty(),
        }
    }

    /// What the safety gate needs about where a line lands, as `gate.assess` keywords. Call once per command in
    /// command order: it also advances the planned pointer, keyboard focus and held keys.
    pub fn plan(&self, cmd: &Command) -> Plan {
        let key_n = self.keys.fetch_add(1, Ordering::SeqCst) + 1;
        let v = cmd.verb.as_str();
        let key = arg_str(cmd, "key");
        let held: Vec<String> = self.state().planned_held.iter().cloned().collect();
        let keys = keys_of(cmd);
        let focus_key = (v == "press" && keys.iter().any(|k| has(FOCUS_KEYS, k)))
            || (v == "hold" && key.is_some_and(|k| has(FOCUS_KEYS, k)));
        let mut out: Vec<Option<Value>> = vec![];
        let (pointer_at, planned_mouse) = {
            let st = self.state();
            (st.pointer_at, st.planned_held.contains("mouse"))
        };
        if matches!(v, "click" | "double") && cmd.args.contains_key("x") {
            out.push(self.hit(arg_i64(cmd, "x") as f64, arg_i64(cmd, "y") as f64));
        } else if v == "drag" {
            out.push(self.hit(arg_i64(cmd, "x2") as f64, arg_i64(cmd, "y2") as f64));
        } else if (v == "hold" || v == "release")
            && (key == Some("mouse") || (key == Some("all") && planned_mouse))
            && let Some((px, py)) = pointer_at
        {
            out.push(self.hit(px as f64, py as f64));
        } else if focus_key || (v == "type" && arg_str(cmd, "text").is_some_and(|t| t.contains([' ', '\n', '\r']))) {
            out.extend(self.focused().into_iter().map(Some));
        }
        let targets: Vec<Value> = out.into_iter().flatten().filter(Brain::truthy).collect();
        let mut st = self.state();
        // Planned state after this line.
        if matches!(v, "move" | "click" | "double" | "scroll") && cmd.args.contains_key("x") {
            st.pointer_at = Some((arg_i64(cmd, "x"), arg_i64(cmd, "y")));
        } else if v == "drag" {
            st.pointer_at = Some((arg_i64(cmd, "x2"), arg_i64(cmd, "y2")));
        }
        if v == "hold" && key == Some("mouse") {
            let at = st.pointer_at;
            st.hold_points.insert(key_n, at);
            st.planned_held.insert("mouse".into());
        } else if v == "hold" {
            st.planned_held.insert(key.unwrap_or("").to_string());
        } else if v == "release" && key == Some("all") {
            st.planned_held.clear();
        } else if v == "release" {
            st.planned_held.remove(key.unwrap_or(""));
        }
        if moves_focus(cmd) {
            st.client_stale = true;
            if (v == "el_type" || v == "type") && leaves_field_at(arg_str(cmd, "text").unwrap_or("")) >= 0 {
                // A typed Tab, backtab or Escape can move focus to a control the brain cannot name.
                st.focus = None;
            } else if v == "el_focus" || v == "el_type" {
                st.focus = cmd.args.get("element").cloned().filter(|e| !e.is_null());
            } else if v == "type" {
                // typing stays in the focused element
            } else if matches!(v, "el_press" | "click" | "double") || focus_key {
                // A text field keeps focus once clicked; a button may open a dialog whose default button takes it.
                let el = if v == "el_press" {
                    cmd.args.get("element").cloned()
                } else {
                    targets.first().cloned()
                };
                st.focus = el.filter(|e| {
                    Brain::truthy(e)
                        && e.get("role")
                            .and_then(Value::as_str)
                            .is_some_and(|r| has(TEXT_ROLES, r))
                });
            } else {
                st.focus = None;
            }
        }
        Plan {
            targets,
            held,
            key: key_n,
        }
    }

    /// A run is ending with the mouse button still down: move back to where the button went down and let go there
    /// first, even after a stop. Best effort.
    pub async fn let_go_before_exit(self: &Arc<Self>, why: &str) -> Result<(), BrainError> {
        if self.state().held_at.is_none() {
            return Ok(());
        }
        let Some(frame) = self.ring.newest() else { return Ok(()) };
        let Some(Parsed::Command(release)) = parse_line("release mouse", None, None, 0, None) else {
            return Ok(());
        };
        let now = self.clock.now();
        let timing = timing_at(
            0,
            0,
            format!("release mouse  [{why}]"),
            frame.t,
            now,
            Some(now),
            now,
            now,
        );
        self.state().releasing = true;
        let r = self.release_where_pressed(release, new_timing(timing), frame).await;
        self.state().releasing = false;
        r
    }

    /// `let_go_before_exit` within LET_GO_TIMEOUT_S, for a run or a batch that is ending on an error, a cancel or a
    /// closed connection. When the move back stalls, the release still goes out after it.
    pub async fn let_go_bounded(self: &Arc<Self>, why: &str) {
        let _ = tokio::time::timeout(Duration::from_secs_f64(LET_GO_TIMEOUT_S), self.let_go_before_exit(why)).await;
        self.state().releasing = false;
        let stalled = std::mem::replace(&mut self.state().moving_back, false);
        if stalled {
            let _ = tokio::time::timeout(
                Duration::from_secs(1),
                self.hooks.release_after_stalled_move(self.clone()),
            )
            .await;
        }
    }

    /// A refused `release mouse` still leaves the button down: move back to where the button went down and let go
    /// there, only once the move ran. Both lines skip the gate: they undo a press the gate allowed.
    fn release_where_pressed(
        self: &Arc<Self>,
        release: Command,
        timing: Timing,
        frame: Frame,
    ) -> BoxFuture<'static, Result<(), BrainError>> {
        let this = self.clone();
        Box::pin(async move {
            let at = this.state().held_at.take();
            let Some(at) = at else { return Ok(()) };
            let Some(Parsed::Command(back)) = parse_line(
                &format!("move {} {}", at.0, at.1),
                Some(frame.width),
                Some(frame.height),
                0,
                None,
            ) else {
                return Ok(());
            };
            this.state().pointer_at = Some(at);
            let (turn, index, frame_t) = {
                let t = lock(&timing);
                (t.turn, t.index, t.frame_t.unwrap_or(frame.t))
            };
            for (i, c) in [back, release].into_iter().enumerate() {
                let v = Verdict::new("allow", "release where pressed (the release was refused)");
                let done = Assessment(tokio::spawn(async move { v }));
                let now = this.clock.now();
                let t = new_timing(timing_at(
                    turn,
                    index,
                    format!("{}  [release where pressed]", c.raw),
                    frame_t,
                    now,
                    Some(now),
                    now,
                    now,
                ));
                this.state().moving_back = i == 0; // stays set if the move stalls and is cancelled
                this.dispatch(c.clone(), t.clone(), frame.clone(), Some(done), None)
                    .await?;
                this.state().moving_back = false;
                let ran = {
                    let st = this.state();
                    st.timings.last().is_some_and(|l| Arc::ptr_eq(l, &t))
                } && {
                    let tt = lock(&t);
                    tt.extra.get("verdict") == Some(&json!("allow"))
                        && tt.extra.get("error").is_none_or(|e| !Brain::truthy(e))
                };
                if !ran {
                    // Not let go here: releasing held input takes the button back to where it went down first.
                    this.say(&format!(
                        "  {} did not run: held input is let go where the button went down",
                        c.raw
                    ));
                    return Ok(());
                }
            }
            Ok(())
        })
    }

    /// `point X Y` on an element of this turn's table becomes `point #N`: the client then flies to the element's exact
    /// frame. The smallest element under the point wins; with none, the pixel point stays.
    pub fn snap(&self, cmd: Command) -> Command {
        let Some(table) = self.state().table.clone() else {
            return cmd;
        };
        if cmd.verb != "point_at" {
            return cmd;
        }
        let (x, y) = (arg_i64(&cmd, "x") as f64, arg_i64(&cmd, "y") as f64);
        let f = |el: &Value, k: &str| el.get(k).and_then(num).unwrap_or(0.0);
        let Some((_, n, el)) = table
            .elements()
            .filter(|(_, el)| {
                f(el, "x") <= x && x < f(el, "x") + f(el, "w") && f(el, "y") <= y && y < f(el, "y") + f(el, "h")
            })
            .map(|(n, el)| (f(el, "w") * f(el, "h"), n, el.clone()))
            .min_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)))
        else {
            return cmd;
        };
        let given = cmd
            .args
            .get("label")
            .filter(|l| Brain::truthy(l))
            .and_then(Value::as_str)
            .map(String::from);
        let label = given
            .clone()
            .unwrap_or_else(|| text::prefix(&element_name(&el), MAX_LABEL_CHARS).to_string());
        let line = format!("point #{n}") + &given.map(|l| format!(" {}", quote(&l))).unwrap_or_default();
        let mut args = Map::new();
        args.insert("el".into(), json!(n));
        args.insert("element".into(), el);
        args.insert("table".into(), json!(table.table));
        args.insert("label".into(), json!(label));
        let mut out = Command::new("el_point", args, &line, cmd.index);
        out.source = Some(cmd.as_written().to_string());
        out
    }

    /// The kill switch or an interrupt is set, outside the move back and release that let go of a held mouse button.
    pub fn stopping(&self) -> bool {
        (self.killswitch.stopped() || self.interrupted.is_set()) && !self.state().releasing
    }

    /// The run stopped while this line waited for the gate: it is not sent. `held` is the gate's held keys before
    /// this line's finalize.
    fn skip_stopped(&self, cmd: &Command, timing: &Timing, held: Option<BTreeSet<String>>) {
        {
            let mut t = lock(timing);
            t.dispatched_t = Some(self.clock.now());
            t.extra.insert("skipped".into(), json!("interrupted"));
        }
        if let Some(held) = held
            && held != self.gate.held()
        {
            // finalize counted a hold (or a release) that never reached the OS.
            self.gate.set_held(held);
        }
        {
            let mut st = self.state();
            if has(MUTATING, &cmd.verb) && st.turn_actions.last().is_some_and(|l| l == cmd.as_written()) {
                st.turn_actions.pop(); // _repeats recorded a line that never ran
            }
            if has(draw::ALL_DRAW_VERBS, &cmd.verb) {
                st.draw_budget.release(cmd);
            }
            if cmd.verb == "hold" && arg_str(cmd, "key") == Some("mouse") {
                st.planned_held.remove("mouse"); // the button never went down
            }
        }
        self.not_run(cmd);
        self.state()
            .confirmed
            .push(format!("{} (skipped: interrupted)", cmd.as_written()));
        self.say(&format!("  SKIPPED {}: stopped before it was sent", cmd.raw));
        self.log("stop_skipped", &[("line", json!(cmd.raw))]);
        self.finish_timing(timing);
    }

    /// gate.finalize. In the CLI the user answers a confirmation at the terminal, and the input monitor sees those
    /// keys: while the prompt is open they are the answer, not a takeover (`interrupt`).
    async fn finalize(self: &Arc<Self>, cmd: &Command, assessed: Verdict) -> Verdict {
        let app_client = self.state().cfg.app_client;
        if !self.gate.has_confirm() || app_client {
            return self.gate.finalize(cmd, assessed).await;
        }
        let this = self.clone();
        let hook: AnswerHook = Arc::new(move |open: bool| {
            let mut st = this.state();
            if open {
                st.answering = true;
                st.asked_t = monotonic();
            } else {
                st.answering = false;
                st.answered_t = monotonic();
            }
        });
        self.gate.finalize_answering(cmd, assessed, hook).await
    }

    fn context_text(&self) -> String {
        let st = self.state();
        let n = st.confirmed.len();
        format!(
            "Task: {}\nRecent: {}",
            st.task.clone().unwrap_or_default(),
            st.confirmed[n.saturating_sub(4)..].join("; ")
        )
    }

    fn spawn_assessment(self: &Arc<Self>, cmd: &Command, frame: &Frame, context: String, plan: &Plan) -> Assessment {
        let gate = self.gate.clone();
        let (cmd, frame, targets, held) = (cmd.clone(), frame.clone(), plan.targets.clone(), plan.held.clone());
        Assessment(tokio::spawn(async move {
            gate.assess(&cmd, Some(&frame), &context, "", &targets, &held, true)
                .await
        }))
    }

    /// `_dispatch`: gate and run one line, through the hooks (the app's brain wraps it).
    pub fn dispatch(
        self: &Arc<Self>,
        cmd: Command,
        timing: Timing,
        frame: Frame,
        assessment: Option<Assessment>,
        plan: Option<Plan>,
    ) -> BoxFuture<'static, Result<(), BrainError>> {
        self.hooks.dispatch(self.clone(), cmd, timing, frame, assessment, plan)
    }

    /// The plain Brain's `_dispatch`. `plan` is the `_plan(cmd)` the caller made for `assessment`; a fast line checked
    /// again gets the same keywords.
    pub fn base_dispatch(
        self: Arc<Self>,
        cmd: Command,
        timing: Timing,
        frame: Frame,
        assessment: Option<Assessment>,
        plan: Option<Plan>,
    ) -> BoxFuture<'static, Result<(), BrainError>> {
        Box::pin(async move { self.dispatch_inner(cmd, timing, frame, assessment, plan).await })
    }

    async fn dispatch_inner(
        self: &Arc<Self>,
        cmd: Command,
        timing: Timing,
        frame: Frame,
        assessment: Option<Assessment>,
        mut plan: Option<Plan>,
    ) -> Result<(), BrainError> {
        if self.stopping() {
            self.not_run(&cmd);
            self.state()
                .confirmed
                .push(format!("{} (skipped: interrupted)", cmd.as_written()));
            if let Some(a) = &assessment {
                a.cancel();
            }
            return Ok(());
        }
        self.state().turn_verbs.insert(cmd.verb.clone());
        if self.refuses(&cmd)? {
            self.refuse(&cmd, &timing, assessment.as_ref());
            return Ok(());
        }
        if Brain::extra(&timing, "draw_checked").is_none() && self.refuses_draw(&cmd, &timing, assessment.as_ref()) {
            return Ok(());
        }
        if Brain::extra(&timing, "stroke_checked").is_none()
            && self.skips_past_stroke_limit(&cmd, &timing, assessment.as_ref(), plan.as_ref().map(|p| p.key))
        {
            return Ok(());
        }
        if has(MUTATING, &cmd.verb) && self.repeats(&cmd) {
            self.not_run(&cmd);
            if let Some(a) = &assessment {
                a.cancel();
            }
            // Close the client's pending check without asking or posting the action.
            self.gate.finalize(&cmd, Verdict::new("deny", "repeated action")).await;
            {
                let mut t = lock(&timing);
                t.dispatched_t = Some(self.clock.now());
                t.extra.insert("verdict".into(), json!("deny"));
                t.extra.insert("repeat_skipped".into(), json!(true));
            }
            {
                let mut st = self.state();
                let shown = if matches!(cmd.verb.as_str(), "type" | "el_type") {
                    "type [redacted]".to_string()
                } else {
                    cmd.as_written().to_string()
                };
                st.repeat_blocked.push(shown);
                st.confirmed.push(format!(
                    "{} (skipped: the same action already ran in the last two turns)",
                    cmd.as_written()
                ));
            }
            self.say(&format!("  SKIPPED {}: repeated", cmd.raw));
            self.log("repeat_skipped", &[("line", json!(cmd.raw))]);
            self.finish_timing(&timing);
            return Ok(());
        }
        {
            let mut st = self.state();
            st.showed = true;
            if cmd.verb == "inspect" {
                st.inspected = true;
            }
        }
        let cmd = self.snap(cmd);
        let app = self.state().app_lines.clone();
        if let Some(app) = app
            .filter(|a| a.verbs().contains(&cmd.verb) && !starling_lines::commands::VERBS.contains(&cmd.verb.as_str()))
        {
            if let Some(a) = &assessment {
                a.cancel(); // the gate's screen checks don't know this verb: app_line asks about the request
            }
            return self.app_line(app, &cmd, &timing, &frame).await;
        }
        if cmd.verb == "point" {
            if let Some(a) = &assessment {
                a.cancel(); // each line the pointer returns is gated on its own
            }
            return self.point(&cmd, &timing, &frame).await;
        }
        // A note belongs to the task at dispatch, even if the active task changes while the client accepts it.
        let mut note_task_id: Option<i64> = None;
        if cmd.verb == "note" {
            let nt = self.state().note_task_id;
            note_task_id = match nt {
                Some(id) => Some(id),
                None => self.tasks.active().map(|t| t.id),
            };
        }
        match cmd.verb.as_str() {
            "task" => self.task_cmd(&cmd),
            "say" => {
                let t = arg_str(&cmd, "text").unwrap_or("").to_string();
                self.say(&format!("say: \"{t}\""));
                self.state().said.push(t);
            }
            "answer" | "el_answer" => {
                let t = arg_str(&cmd, "text").unwrap_or("").to_string();
                self.say(&format!("answer: {} chars", text::len(&t)));
                self.state().said.push(t);
            }
            "inspect" => self.inspect(&cmd, &frame),
            "done" => {
                let t = arg_str(&cmd, "text").unwrap_or("");
                self.state().done_summary = Some(if t.is_empty() { "done".into() } else { t.into() });
            }
            _ => {}
        }
        let assessment = match assessment {
            Some(a) => a,
            None => {
                let context = self.context_text();
                let p = self.plan(&cmd);
                let a = self.spawn_assessment(&cmd, &frame, context, &p);
                plan = Some(p);
                a
            }
        };
        let key = arg_str(&cmd, "key");
        let mouse = (cmd.verb == "hold" || cmd.verb == "release") && key == Some("mouse");
        let hold_at = if mouse && cmd.verb == "hold" {
            plan.as_ref()
                .and_then(|p| self.state().hold_points.remove(&p.key))
                .flatten()
        } else {
            None
        };
        let held = self.gate.held(); // restored if a stop skips this line after finalize
        let mut verdict;
        if mouse && cmd.verb == "hold" && hold_at.is_none() {
            // With no known point, a refused release could not move back to where the button went down.
            assessment.cancel();
            verdict = Verdict::new(
                "deny",
                "hold mouse needs a move or click first, so a refused release can let go safely",
            );
            self.state().feedback.push(format!(
                "{} refused: move the pointer to the start point first (move X Y), then hold mouse.",
                cmd.as_written()
            ));
        } else {
            let assessed = assessment.value().await?;
            verdict = self.finalize(&cmd, assessed).await;
        }
        {
            let mut t = lock(&timing);
            t.extra.insert("verdict".into(), json!(verdict.action));
            if verdict.fast {
                t.extra.insert("risk_backend".into(), json!(verdict.backend));
            }
            if let Some(r) = verdict.risk {
                t.extra.insert("risk".into(), json!(round_to(r, 3)));
                t.extra
                    .insert("risk_ms".into(), json!(round_to(verdict.decision_ms.unwrap_or(0.0), 1)));
                t.extra.insert("risk_backend".into(), json!(verdict.backend));
            }
        }
        if verdict.action == "deny" {
            if has(draw::ALL_DRAW_VERBS, &cmd.verb) {
                self.state().draw_budget.release(&cmd);
            }
            lock(&timing).dispatched_t = Some(self.clock.now());
            self.state()
                .confirmed
                .push(format!("{} (denied: {})", cmd.as_written(), verdict.reason));
            self.say(&format!("  DENIED {}: {}", cmd.raw, verdict.reason));
            self.finish_timing(&timing);
            let lets_go = cmd.verb == "release"
                && (key == Some("mouse") || (key == Some("all") && self.state().held_at.is_some()));
            if lets_go {
                self.release_where_pressed(cmd.clone(), timing.clone(), frame.clone())
                    .await?;
            } else if mouse && cmd.verb == "hold" {
                self.state().planned_held.remove("mouse"); // the button never went down
            }
            self.not_run(&cmd); // the planned focus never happened
            self.stop_on_refused(&cmd, &format!("{} denied", cmd.verb)); // after the let-go above
            return Ok(());
        }
        if self.stopping() {
            // Stopped while the gate ran: a stopped run sends nothing more.
            self.skip_stopped(&cmd, &timing, Some(held));
            return Ok(());
        }
        let changes0 = self.ring.changes(); // counted, not timed: see settle
        let seq0 = self.ring.seq();
        let sent = if verdict.fast {
            let mut c = cmd.clone();
            c.args.insert("ax_only".into(), json!(true));
            c
        } else {
            cmd.clone()
        };
        let mut res = self.executor.execute(&sent, Some(&frame)).await?;
        if res.error.as_deref() == Some(STOPPED_BEFORE_SEND) {
            self.skip_stopped(&cmd, &timing, Some(held)); // the sink saw the stop before it posted
            return Ok(());
        }
        if verdict.fast && res.error.as_deref().is_some_and(|e| e.starts_with(AX_FOCUS_FAILED)) {
            // The fast path assumed AX focus and the field refused it: check the line the normal way, then send it
            // without the flag.
            self.say(&format!("  {}: AX focus failed, checking it the normal way", cmd.raw));
            self.log("fast_path_fallback", &[("line", json!(cmd.raw))]);
            let context = self.context_text();
            let p = plan.clone().unwrap_or(Plan {
                targets: vec![],
                held: vec![],
                key: 0,
            });
            let again = self
                .gate
                .assess(&cmd, Some(&frame), &context, "", &p.targets, &p.held, false)
                .await;
            verdict = self.finalize(&cmd, again).await;
            {
                let mut t = lock(&timing);
                t.extra.insert("verdict".into(), json!(verdict.action));
                t.extra.insert("risk_backend".into(), json!(verdict.backend));
                if let Some(r) = verdict.risk {
                    t.extra.insert("risk".into(), json!(round_to(r, 3)));
                }
            }
            if verdict.action == "deny" {
                res = ExecResult::with_error(cmd.clone(), format!("denied: {}", verdict.reason));
            } else if self.stopping() {
                self.skip_stopped(&cmd, &timing, Some(held)); // stopped during the re-check: no re-send
                return Ok(());
            } else {
                res = self.executor.execute(&cmd, Some(&frame)).await?;
                if res.error.as_deref() == Some(STOPPED_BEFORE_SEND) {
                    self.skip_stopped(&cmd, &timing, Some(held));
                    return Ok(());
                }
            }
        }
        let dispatched = res.posted_t.unwrap_or_else(|| self.clock.now());
        lock(&timing).dispatched_t = Some(dispatched);
        if moves_focus(&cmd) {
            self.note_focus_moved();
        }
        {
            let mut st = self.state();
            if mouse && res.error.is_none() {
                st.held_at = if cmd.verb == "hold" { hold_at } else { None };
            } else if cmd.verb == "release" && key == Some("all") && res.error.is_none() {
                st.held_at = None;
            }
            if has(MUTATING, &cmd.verb) {
                // The settle wait is for the last line sent, failed or not; the no-change check is for the last line
                // that succeeded.
                st.last_dispatch_t = Some(dispatched);
                st.last_dispatch_client_t = res.posted_client_t;
                if res.error.is_none() {
                    st.last_mutating_cmd = Some(cmd.clone());
                    st.changes_at_mutation = changes0;
                    st.seq_at_mutation = seq0;
                    st.last_posted_client_t = res.posted_client_t;
                }
            }
        }
        let dry_run = self.state().cfg.dry_run;
        let mut status = match &res.error {
            None => "ok".to_string(),
            Some(e) => format!("error: {e}"),
        };
        if dry_run && !res.events.is_empty() {
            status = "ok, simulated".into();
        }
        if verdict.action == "confirm" && dry_run {
            status += ", would ask user";
        }
        self.state().confirmed.push(format!("{} ({status})", cmd.as_written()));
        self.report(&cmd, &res.events, &verdict, &timing);
        if cmd.verb == "note" && res.error.is_none() {
            self.tasks.note_for(note_task_id, arg_str(&cmd, "text").unwrap_or(""));
        }
        if cmd.verb == "open" && res.error.is_none() {
            // A URL names a resource, not the browser or mail app that handles it.
            let t = arg_str(&cmd, "text").unwrap_or("");
            self.state().opened = if crate::open_links::scheme_match(text::strip(t)) {
                None
            } else {
                Some(res.opened_app.clone().unwrap_or_else(|| t.to_string()))
            };
        }
        if let Some(err) = res.error.clone().filter(|e| !e.is_empty()) {
            Brain::set_extra(&timing, "error", json!(err));
            self.not_run(&cmd);
            {
                let mut st = self.state();
                if has(draw::ALL_DRAW_VERBS, &cmd.verb) {
                    st.draw_budget.release(&cmd); // not on screen: its kept slot is free
                }
                st.feedback.push(format!("{} failed: {err}", cmd.as_written()));
            }
            self.stop_on_refused(&cmd, &format!("{} failed: {err}", cmd.verb));
        }
        self.finish_timing(&timing);
        Ok(())
    }

    fn stop_on_refused(&self, cmd: &Command, why: &str) {
        // A release counts too: a declined `release mouse` lets go where the button went down.
        if self.hooks.stops_on_refused_line() && (has(MUTATING, &cmd.verb) || cmd.verb == "release") {
            self.killswitch.trigger(why);
        }
    }

    /// Hand one instruction to the pointer lane; gate and run each line it returns.
    /// Murmur: gate one app line and hand its request to the app; its answer is the line's feedback. The gate's rules
    /// and confirmation apply as to any line; its risk question is about the request itself, and a request naming a
    /// risky act (send, delete, pay, credentials...) always asks. A dry run hands nothing over.
    async fn app_line(
        self: &Arc<Self>,
        app: Arc<dyn AppLines>,
        cmd: &Command,
        timing: &Timing,
        frame: &Frame,
    ) -> Result<(), BrainError> {
        let text = arg_str(cmd, "text").unwrap_or("").to_string();
        let context = self.context_text();
        let gate = self.gate.clone();
        // The gate's hard rules on the request itself, as text an agent would type: dangerous shell text is denied
        // here as it is in a `type` line.
        let rules = gate.app_line_rules(&text);
        let mut v = match &rules {
            Some(r) if r.action == "deny" => r.clone(),
            _ => gate.assess(cmd, Some(frame), &context, "", &[], &[], false).await,
        };
        if v.action != "deny" {
            let risky = crate::decide::local::risky(&text);
            v = match gate.app_line_risk(cmd, Some(frame), &context).await {
                Some((Some(score), ms, backend, threshold)) if score >= threshold => Verdict::full(
                    "confirm",
                    format!("risk {score:.2} >= {}", crate::safety::gate::py_float_repr(threshold)),
                    Some(score),
                    Some(ms),
                    backend,
                ),
                Some((score, ms, backend, _)) if risky => Verdict::full(
                    "confirm",
                    "the request may send, delete, pay or sign in",
                    score,
                    Some(ms),
                    backend,
                ),
                Some((None, ms, backend, _)) => Verdict::full(
                    "confirm",
                    format!("no usable risk score: {backend}"),
                    None,
                    Some(ms),
                    backend,
                ),
                Some((score, ms, backend, _)) => Verdict::full("allow", "", score, Some(ms), backend),
                None if risky => Verdict::new("confirm", "the request may send, delete, pay or sign in"),
                None => v,
            };
            if let Some(r) = rules.filter(|r| r.action == "confirm")
                && v.action == "allow"
            {
                v = Verdict::full("confirm", r.reason, v.risk, v.decision_ms, v.backend);
            }
        }
        let held = self.gate.held();
        let verdict = self.finalize(cmd, v).await;
        {
            let mut t = lock(timing);
            t.extra.insert("verdict".into(), json!(verdict.action));
            if let Some(r) = verdict.risk {
                t.extra.insert("risk".into(), json!(round_to(r, 3)));
                t.extra.insert("risk_backend".into(), json!(verdict.backend));
            }
        }
        if verdict.action == "deny" {
            lock(timing).dispatched_t = Some(self.clock.now());
            {
                let mut st = self.state();
                st.confirmed
                    .push(format!("{} (denied: {})", cmd.as_written(), verdict.reason));
                st.feedback
                    .push(format!("{} refused: {}", cmd.as_written(), verdict.reason));
            }
            self.say(&format!("  DENIED {}: {}", cmd.raw, verdict.reason));
            self.finish_timing(timing);
            return Ok(());
        }
        if self.stopping() {
            self.skip_stopped(cmd, timing, Some(held));
            return Ok(());
        }
        if self.state().cfg.dry_run {
            lock(timing).dispatched_t = Some(self.clock.now());
            {
                let mut st = self.state();
                st.confirmed.push(format!("{} (ok, simulated)", cmd.as_written()));
                st.feedback
                    .push(format!("{} not handed over: this is a dry run.", cmd.as_written()));
            }
            self.finish_timing(timing);
            return Ok(());
        }
        self.say(&format!("{}: {}", cmd.verb, text::repr(&text)));
        let ks = self.killswitch.clone();
        let this = self.clone();
        let should_stop: Arc<dyn Fn() -> bool + Send + Sync> =
            Arc::new(move || ks.stopped() || this.interrupted.is_set());
        let result = app.run(&cmd.verb, &text, should_stop).await;
        lock(timing).dispatched_t = Some(self.clock.now());
        let answer_chars = result.as_ref().map(|a| text::len(a)).unwrap_or(0);
        match &result {
            Err(err) => {
                Brain::set_extra(timing, "error", json!(err));
                let mut st = self.state();
                st.confirmed.push(format!("{} (error: {err})", cmd.as_written()));
                st.feedback.push(format!("{} failed: {err}", cmd.as_written()));
            }
            Ok(answer) => {
                let answer = text::strip(answer).to_string();
                let mut st = self.state();
                st.confirmed.push(format!("{} (ok)", cmd.as_written()));
                st.feedback.push(format!(
                    "{} answered: {}",
                    cmd.as_written(),
                    if answer.is_empty() {
                        "(done, nothing to report)".to_string()
                    } else {
                        text::repr(&answer.chars().take(1500).collect::<String>())
                    }
                ));
            }
        }
        self.log(
            &cmd.verb,
            &[
                ("request", json!(text)),
                ("ok", json!(result.is_ok())),
                ("answer_chars", json!(answer_chars)),
            ],
        );
        self.finish_timing(timing);
        Ok(())
    }

    async fn point(self: &Arc<Self>, cmd: &Command, timing: &Timing, frame: &Frame) -> Result<(), BrainError> {
        Brain::set_extra(timing, "verdict", json!("allow"));
        let pointer = self.state().pointer.clone();
        let Some(pointer) = pointer else {
            {
                let mut t = lock(timing);
                t.dispatched_t = Some(self.clock.now());
                t.extra.insert("error".into(), json!("no_pointer"));
            }
            {
                let mut st = self.state();
                st.confirmed.push(format!("{} (error: no pointer lane)", cmd.raw));
                st.feedback.push(
                    "point is unavailable here: it needs STARLING_POINTER and a client with a target app. Use \
                     click/move/scroll lines instead."
                        .into(),
                );
            }
            self.finish_timing(timing);
            return Ok(());
        };
        let sub_index = Arc::new(AtomicU64::new(0));
        let (turn, index) = {
            let t = lock(timing);
            (t.turn, t.index)
        };
        let this = self.clone();
        let outer = cmd.raw.clone();
        let base = frame.clone();
        let dispatch: PointDispatch = Arc::new(move |line: String| {
            let this = this.clone();
            let outer = outer.clone();
            let base = base.clone();
            let sub_index = sub_index.clone();
            Box::pin(async move {
                if this.killswitch.stopped() || this.interrupted.is_set() {
                    return Ok(false);
                }
                let f = this.ring.newest().unwrap_or(base);
                let sub = match parse_line(&line, Some(f.width), Some(f.height), 0, None) {
                    Some(Parsed::Command(c)) if c.verb != "point" => c,
                    _ => return Ok(false),
                };
                let n = sub_index.fetch_add(1, Ordering::SeqCst) + 1;
                let now = this.clock.now();
                let t = new_timing(timing_at(
                    turn,
                    index,
                    format!("{line}  [point {n}]"),
                    f.t,
                    now,
                    Some(now),
                    now,
                    now,
                ));
                this.say(&format!("  point -> {line}"));
                if let Err(e) = this.dispatch(sub, t.clone(), f, None, None).await {
                    // A line that raised is a failed line, so the run stops.
                    if this.hooks.stops_on_refused_line() {
                        this.killswitch
                            .trigger(&format!("{line} inside {outer} failed with an error"));
                    }
                    return Err(e);
                }
                let ok = this.state().timings.last().is_some_and(|l| Arc::ptr_eq(l, &t)) && {
                    let tt = lock(&t);
                    tt.extra.get("verdict") != Some(&json!("deny"))
                        && tt.extra.get("error").is_none_or(|e| !Brain::truthy(e))
                };
                if !ok && this.hooks.stops_on_refused_line() {
                    this.killswitch
                        .trigger(&format!("{line} inside {outer} was denied or failed"));
                }
                Ok(ok)
            })
        });
        let instruction = arg_str(cmd, "text").unwrap_or("").to_string();
        self.say(&format!("point: {} -> {}", text::repr(&instruction), pointer.name()));
        let ks = self.killswitch.clone();
        let this = self.clone();
        let should_stop: Arc<dyn Fn() -> bool + Send + Sync> =
            Arc::new(move || ks.stopped() || this.interrupted.is_set());
        let dry = self.state().cfg.dry_run;
        let result = pointer
            .point(&instruction, self.ring.clone(), dispatch, should_stop, dry)
            .await?;
        lock(timing).dispatched_t = Some(self.clock.now());
        let summary = result.summary();
        self.say(&format!("  {summary}"));
        {
            let mut st = self.state();
            st.confirmed.push(format!("{} ({summary})", cmd.raw));
            if result.status != "done" && result.status != "pressed" {
                st.feedback
                    .push(text::strip(&format!("{} ended: {} {}", cmd.raw, result.status, result.detail)).to_string());
            }
        }
        if result.status == "error" || result.status == "stopped" {
            Brain::set_extra(timing, "error", json!(format!("point_{}", result.status)));
        }
        self.log(
            "point",
            &[
                ("instruction", json!(instruction)),
                ("status", json!(result.status)),
                ("detail", json!(result.detail)),
                ("steps", json!(result.steps)),
                (
                    "step_ms",
                    json!(result.step_ms.iter().map(|v| round_to(*v, 1)).collect::<Vec<_>>()),
                ),
                (
                    "inference_ms",
                    json!(result.inference_ms.iter().map(|v| round_to(*v, 1)).collect::<Vec<_>>()),
                ),
                ("setup_ms", json!(round_to(result.setup_ms, 1))),
                ("first_press_ms", json!(result.first_press_ms)),
                ("lines", json!(result.lines)),
            ],
        );
        self.state().last_point = Some(result);
        self.finish_timing(timing);
        Ok(())
    }

    fn report(&self, cmd: &Command, events: &[OSEvent], verdict: &Verdict, timing: &Timing) {
        let _ = cmd;
        let mut gate = verdict.action.clone();
        if let Some(r) = verdict.risk {
            gate += &format!(
                " risk={r:.2} ({}, {:.0} ms)",
                verdict.backend,
                verdict.decision_ms.unwrap_or(0.0)
            );
        }
        if verdict.fast || verdict.action == "confirm" {
            gate += &format!(" [{}]", verdict.reason);
        }
        let evs = events
            .iter()
            .filter(|e| e.kind != "sleep")
            .map(|e| e.describe())
            .collect::<Vec<_>>()
            .join(" ");
        let (show, dry) = {
            let st = self.state();
            (st.cfg.show_events, st.cfg.dry_run)
        };
        if show && !evs.is_empty() {
            self.say(&format!("  {}: {evs}", if dry { "would post" } else { "posted" }));
        }
        let f = lock(timing).format();
        self.say(&format!("  gate: {gate} | {f}"));
    }

    fn task_cmd(&self, cmd: &Command) {
        let op = arg_str(cmd, "op").unwrap_or("");
        let id = arg_i64(cmd, "id");
        let mut st = self.state();
        match op {
            "add" => {
                let t = self.tasks.add(arg_str(cmd, "text").unwrap_or(""), false);
                if st.note_task_id.is_some() && t.status == "active" {
                    st.note_task_id = Some(t.id);
                }
                st.feedback.push(format!("task #{} added ({})", t.id, t.status));
            }
            "activate" => {
                let ok = self.tasks.activate(id);
                if st.note_task_id.is_some()
                    && let Some(t) = &ok
                {
                    st.note_task_id = Some(t.id);
                }
                st.feedback.push(format!(
                    "task #{id} {}",
                    if ok.is_some() { "activated" } else { "not found" }
                ));
            }
            "done" => {
                let ok = self.tasks.done(id);
                st.feedback.push(format!(
                    "task #{id} {}",
                    if ok.is_some() { "done" } else { "not found" }
                ));
            }
            _ => {}
        }
    }

    /// Crop the region from the newest frame for the next turn, plus AX info.
    fn inspect(&self, cmd: &Command, frame: &Frame) {
        let (x, y, w, h) = (
            arg_i64(cmd, "x"),
            arg_i64(cmd, "y"),
            arg_i64(cmd, "w"),
            arg_i64(cmd, "h"),
        );
        let (left, top) = (x.max(0), y.max(0));
        let (right, bottom) = (frame.width.min(x + w), frame.height.min(y + h));
        if right <= left || bottom <= top {
            self.state()
                .feedback
                .push("inspect failed: region outside the screenshot".into());
            return;
        }
        let label = format!("inspect ({left}, {top}, {right}, {bottom})");
        match crop_jpeg(&frame.jpeg, left, top, right, bottom) {
            Ok((jpeg, cw, ch)) => {
                let mut crop = Frame::new(jpeg, cw, ch, frame.t);
                crop.label = label;
                self.state().extra_images.push(crop);
            }
            Err(e) => {
                self.state().feedback.push(format!("inspect failed: {e}"));
                return;
            }
        }
        let ax = self.state().ax_chain.clone();
        if let Some(ax) = ax
            && frame.display.is_some()
        {
            // The right and bottom edges are exclusive. Mapping uses pixel centers.
            let (gx, gy) =
                Mapping::for_frame(frame).to_global((left + right - 1) as f64 / 2.0, (top + bottom - 1) as f64 / 2.0);
            let chain = ax(gx, gy).unwrap_or_default();
            if !chain.is_empty() {
                let labels: Vec<String> = chain.iter().take(3).map(|e| e.label()).collect();
                self.state().feedback.push(format!(
                    "AX at inspect ({left}, {top}, {right}, {bottom}) center: {}",
                    labels.join(" < ")
                ));
            }
        }
    }

    // -------------------------------------------------------------- app watch

    async fn watch_app_response(self: Arc<Self>, timing: Timing) {
        let Some(t) = lock(&timing).dispatched_t else { return };
        let timeout = self.state().cfg.app_response_timeout_s;
        if let Some(f) = self.ring.wait_change_after(t, timeout, None).await {
            let mut tt = lock(&timing);
            tt.app_response_t = Some(f.t);
            tt.extra.insert("app_frame_seq".into(), json!(f.seq));
        }
    }

    // ------------------------------------------------------------------- turn

    /// Run one planner turn. Returns (#commands, stopped_early).
    pub async fn turn(self: &Arc<Self>, turn: i64) -> Result<(i64, bool), BrainError> {
        let (fpt, elements) = {
            let st = self.state();
            (st.cfg.frames_per_turn, st.elements.clone())
        };
        let frames = self.ring.latest(fpt);
        let frame = frames
            .last()
            .cloned()
            .ok_or_else(|| BrainError::new("IndexError", "list index out of range"))?;
        self.state().draw_budget.new_turn();
        // The element table read for this frame; none when the client sends no tables or its newest one is for
        // another frame size.
        let table = match &elements {
            Some(e) => e.wait_for(frame.seq, frame.width, frame.height, 0.3).await,
            None => None,
        };
        let held_now = self.gate.held();
        {
            let mut st = self.state();
            st.table = table.clone();
            // A new turn: lines that move focus have run.
            st.client_stale = false;
            st.planned_held = held_now;
        }
        let request_t = self.clock.now();
        let obs_t = frame
            .t
            .max(frame.meta.get("verified_t").and_then(|v| num(&v)).unwrap_or(frame.t));
        {
            // Feedback clock: this request includes the frames that showed earlier effects.
            let st = self.state();
            for t in &st.timings {
                let mut t = lock(t);
                if t.app_response_t.is_some()
                    && t.feedback_t.is_none()
                    && t.extra.get("app_frame_seq").and_then(Value::as_i64).unwrap_or(1 << 30) <= frame.seq
                {
                    t.feedback_t = Some(request_t);
                }
            }
        }
        {
            let mut st = self.state();
            if !st.extra_images.is_empty() {
                // The number of full screenshots is only known on this turn.
                let zooms: Vec<String> = st
                    .extra_images
                    .iter()
                    .enumerate()
                    .map(|(i, c)| format!("Image {} shows {}", i + frames.len() + 1, c.label))
                    .collect();
                let line = format!(
                    "Use image {} for screen coordinates. Zooms from the previous turn use pixel bounds (left, top, \
                     right, bottom). {}.",
                    frames.len(),
                    zooms.join(". ")
                );
                st.feedback.push(line);
            }
        }
        let cursor_px = self.cursor_px(&frame);
        let note_task_id = self.state().note_task_id;
        let a = match note_task_id {
            Some(id) => self.tasks.get(id),
            None => self.tasks.active(),
        };
        let notes = match &a {
            Some(a) if a.status != "done" => self.tasks.notes(Some(a.id), 10), // notes(None) includes every task
            _ => vec![],
        };
        let notes_app = self.hooks.notes_app(self);
        let app_notes = self
            .state()
            .app_notes
            .clone()
            .and_then(|n| n.for_app(notes_app.as_deref()));
        let tasks_summary = self.tasks.summary();
        let held_text = self.executor.held().describe();
        let (context, logged, prompt_opts, space, max_turns, max_tokens, provider) = {
            let st = self.state();
            let table_lines = table.as_ref().map(|t| t.lines(&st.space, MAX_ELEMENTS));
            let task = st.task.clone().unwrap_or_default();
            let mut args = ContextArgs::new(
                &task,
                &frame,
                turn,
                st.cfg.max_turns,
                &held_text,
                &st.confirmed,
                &st.feedback,
            );
            args.tasks_summary = &tasks_summary;
            args.notes = Some(&notes);
            args.transcript = Some(&st.transcript);
            args.cursor_px = cursor_px;
            args.hints = Some(&st.hints);
            args.dry_run = st.cfg.dry_run;
            args.space = &st.space;
            args.elements = table_lines.as_deref();
            args.elements_truncated = table.as_ref().is_some_and(|t| t.truncated);
            args.guide = st.cfg.guide;
            args.images = st.provider.supports_images();
            let app_lines = app_notes.as_ref().map(|(_, l)| l.clone());
            args.app_notes = app_notes
                .as_ref()
                .map(|(app, _)| (app.as_str(), app_lines.as_deref().unwrap_or(&[])));
            let context = build_context(&args);
            // Private hints (the user's memory) and per-app notes reach the model but never the run log.
            let public: Vec<String> = st
                .hints
                .iter()
                .filter(|h| !st.private_hints.contains(h))
                .cloned()
                .collect();
            args.hints = Some(&public);
            args.app_notes = None;
            let logged = build_context(&args);
            let opts = PromptOptions {
                pointer: st.pointer.is_some() && !st.cfg.guide,
                elements: table.is_some(),
                guide: st.cfg.guide,
                platform: st.cfg.platform.clone(),
                language: st.cfg.language.clone(),
                app_client: st.cfg.app_client,
                draw: st.cfg.draw,
                draw_visible: st.cfg.draw_visible,
                images: st.provider.supports_images(),
            };
            (
                context,
                logged,
                opts,
                st.space.clone(),
                st.cfg.max_turns,
                st.cfg.max_tokens,
                st.provider.clone(),
            )
        };
        let _ = max_turns;
        let images: Vec<Frame> = {
            let mut st = self.state();
            st.feedback.clear();
            let mut images = frames.clone();
            images.append(&mut st.extra_images);
            images
        };
        let prompt = system_prompt(&space, &prompt_opts).map_err(|e| BrainError::new("ValueError", e))?;
        let messages = vec![Message::system(prompt), Message::user(context)];
        self.say(&format!(
            "turn {turn}: frame #{} age {:.0} ms, {}x{}, {} KB -> {}",
            frame.seq,
            1000.0 * (request_t - obs_t),
            frame.width,
            frame.height,
            frame.jpeg.len() / 1024,
            provider.name()
        ));
        self.log(
            "turn",
            &[
                ("turn", json!(turn)),
                ("frame_seq", json!(frame.seq)),
                ("frame_t", json!(frame.t)),
                ("request_t", json!(request_t)),
                ("context", json!(logged)),
                ("elements", json!(table.as_ref().map(|t| t.len()).unwrap_or(0))),
            ],
        );
        let mut parser = LineParser::new(
            Some(frame.width),
            Some(frame.height),
            &space,
            table.as_ref().map(|t| t.as_elements().clone()),
        )
        .map_err(|e| BrainError::new("ValueError", e))?;

        let (tx, mut rx) = mpsc::unbounded_channel::<Option<(Command, Timing, Assessment, Plan)>>();
        let watchers: Arc<Mutex<Vec<tokio::task::AbortHandle>>> = Arc::default();
        let disp_task = {
            let this = self.clone();
            let frame = frame.clone();
            let watchers = watchers.clone();
            tokio::spawn(async move {
                while let Some(Some((cmd, timing, assessment, plan))) = rx.recv().await {
                    let hold = this.state().hold.clone();
                    if let Some(h) = hold {
                        h.wait().await; // an overlapped step_done may still end the task
                    }
                    this.dispatch(cmd.clone(), timing.clone(), frame.clone(), Some(assessment), Some(plan))
                        .await?;
                    if this.killswitch.stopped() || Brain::extra(&timing, "skipped").is_some_and(|v| Brain::truthy(&v))
                    {
                        continue; // the lines left in the queue are skipped as interrupted
                    }
                    let mutating = has(MUTATING, &cmd.verb);
                    let dry = {
                        let mut st = this.state();
                        if mutating && Brain::extra(&timing, "verdict") != Some(json!("deny")) {
                            st.turn_mutated = true;
                        }
                        st.cfg.dry_run
                    };
                    if !dry && mutating {
                        let w = tokio::spawn(this.clone().watch_app_response(timing.clone()));
                        lock(&watchers).push(w.abort_handle());
                        this.state().watchers.push(w);
                    }
                }
                Ok::<(), BrainError>(())
            })
        };
        let mut children = AbortOnDrop(vec![disp_task.abort_handle()]);
        let (replan, guide) = {
            let st = self.state();
            (st.cfg.replan_check.unwrap_or(!st.cfg.dry_run), st.cfg.guide)
        };
        let replan_task = if replan && !guide {
            let h = tokio::spawn(self.clone().replan_watch(request_t));
            children.0.push(h.abort_handle());
            Some(h)
        } else {
            None
        };
        let mut line_start: Option<f64> = None;
        let mut stopped = false;
        let mut text_parts: Vec<String> = vec![];
        let mut n_cmds: i64 = 0;
        let mut done_queued = false;
        let mut guard = StreamGuard::new();
        let mut handle =
            |this: &Arc<Brain>, parsed: Vec<Parsed>, now: f64, ls: Option<f64>, children: &mut AbortOnDrop| {
                let headers_t = mono_to_session(&this.clock, provider.timing().and_then(|t| t.headers_at));
                for p in parsed {
                    if done_queued {
                        // `done` ends the turn: lines the model wrote after it never run.
                        let raw = match &p {
                            Parsed::Command(c) => c.raw.clone(),
                            Parsed::Rejected(r) => r.raw.clone(),
                        };
                        this.say(&format!("ignored after done: {raw}"));
                        this.log("after_done", &[("turn", json!(turn)), ("raw", json!(raw))]);
                        continue;
                    }
                    let p = match p {
                        Parsed::Rejected(r) => {
                            this.say(&format!("rejected: {} ({})", text::repr(&r.raw), r.reason));
                            this.state()
                                .feedback
                                .push(format!("rejected {}: {}", text::repr(&r.raw), r.reason));
                            this.log("rejected", &[("raw", json!(r.raw)), ("reason", json!(r.reason))]);
                            continue;
                        }
                        Parsed::Command(c) => c,
                    };
                    n_cmds += 1;
                    let t = new_timing(timing_at(
                        turn,
                        n_cmds,
                        p.raw.clone(),
                        obs_t,
                        request_t,
                        headers_t,
                        ls.unwrap_or(now),
                        now,
                    ));
                    this.say(&format!("cmd {turn}.{n_cmds}  {}", p.raw));
                    let context = this.context_text();
                    let plan = this.plan(&p);
                    let assessment = this.spawn_assessment(&p, &frame, context, &plan);
                    children.0.push(assessment.0.abort_handle());
                    if p.verb == "done" {
                        done_queued = true;
                    }
                    let _ = tx.send(Some((p, t, assessment, plan)));
                }
            };
        let outcome: Result<(), (BrainError, bool)> = async {
            let mut stream = provider.stream(&messages, &images, &[], max_tokens);
            let mut finished = true;
            while let Some(item) = stream.next().await {
                let raw_chunk = item.map_err(|e| {
                    (
                        BrainError {
                            type_name: e.type_name().to_string(),
                            message: e.message(),
                            host: e.host().map(String::from),
                        },
                        false,
                    )
                })?;
                let now = self.clock.now();
                if self.killswitch.stopped() || self.interrupted.is_set() {
                    stopped = true;
                    finished = false;
                    break;
                }
                // Each part of the reply once, in order.
                let chunk = guard.feed(&raw_chunk);
                if let Some(why) = guard.diverged.clone() {
                    self.say(&format!("reply not trusted: {why}; stopping this turn"));
                    self.log("stream_diverged", &[("turn", json!(turn)), ("why", json!(why))]);
                    self.state().feedback.push(
                        "Your reply started over with different lines after some had already run. Look at the new \
                         screenshot and plan from there."
                            .into(),
                    );
                    stopped = true;
                    finished = false;
                    break;
                }
                if chunk.is_empty() {
                    continue;
                }
                text_parts.push(chunk.clone());
                if line_start.is_none() && !text::strip(&chunk).is_empty() {
                    line_start = Some(now);
                }
                if chunk.contains('\n') {
                    let parsed = parser.feed(&chunk);
                    handle(self, parsed, now, line_start, &mut children);
                    line_start = if text::strip(&parser.buffer).is_empty() {
                        None
                    } else {
                        Some(now)
                    };
                } else {
                    parser.feed(&chunk);
                }
            }
            drop(stream); // close the model stream
            if finished {
                if guard.missing() > 0 {
                    // A gap that was never filled: the lines after it never run.
                    self.say(&format!(
                        "reply incomplete: {} chunk(s) arrived after a gap that never filled",
                        guard.missing()
                    ));
                    self.log(
                        "stream_gap",
                        &[("turn", json!(turn)), ("waiting", json!(guard.missing()))],
                    );
                    self.state()
                        .feedback
                        .push("Part of your reply was lost in transit; the lines after it did not run.".into());
                } else {
                    let rest = parser.flush();
                    handle(self, rest, self.clock.now(), line_start, &mut children);
                }
            }
            let _ = tx.send(None);
            match disp_task.await {
                Ok(Ok(())) => Ok(()),
                Ok(Err(e)) => Err((e, true)),
                Err(_) => Err((BrainError::cancelled(), true)),
            }
        }
        .await;
        if let Err((exc, from_dispatcher)) = outcome {
            if !exc.is_cancelled() {
                // The dispatcher re-raises its own failures here too; only the stream's are the model's.
                self.state().model_failed = !from_dispatcher;
                let detail = exc.text(500);
                self.say(&format!("provider error: {}", text::prefix(&detail, 300)));
                self.log("provider_error", &[("error", json!(detail))]);
            }
            drop(children); // cancel the dispatcher, assessments and the replan watch
            for w in lock(&watchers).iter() {
                w.abort();
            }
            return Err(exc);
        }
        if let Some(r) = replan_task {
            r.abort();
        }
        drop(children);
        let pt = provider.timing();
        let ttft = pt
            .as_ref()
            .and_then(|t| t.first_token_at.map(|f| (f - t.request_start) * 1000.0));
        let prose = parser.prose.clone();
        self.log(
            "turn_done",
            &[
                ("turn", json!(turn)),
                ("commands", json!(n_cmds)),
                ("text", json!(text_parts.concat())),
                ("prose", json!(prose[prose.len().saturating_sub(5)..].to_vec())),
                ("ttft_ms", json!(ttft)),
                ("input_tokens", json!(pt.as_ref().and_then(|t| t.input_tokens))),
                ("output_tokens", json!(pt.as_ref().and_then(|t| t.output_tokens))),
                ("repeated_chunks", json!(guard.repeats)),
                ("reordered_chunks", json!(guard.reordered)),
                ("restarts", json!(guard.restarts)),
            ],
        );
        if n_cmds == 0 {
            self.state()
                .feedback
                .push("Your last reply had no valid command lines. Reply with commands only.".into());
            if let Some(last) = prose.last() {
                self.say(&format!(
                    "model prose (ignored): {}",
                    text::repr(text::prefix(last, 160))
                ));
            }
        }
        self.hooks.after_turn(self.clone()).await;
        // App-response watchers keep running into the next turn: they only fill in clocks.
        Ok((n_cmds, stopped || self.killswitch.stopped()))
    }

    /// This turn said something and did nothing else: no action, no wait, no pointing or inspecting, no done.
    fn asked(&self) -> bool {
        let st = self.state();
        st.turn_verbs.contains("say")
            && st
                .turn_verbs
                .iter()
                .all(|v| matches!(v.as_str(), "say" | "note" | "task"))
    }

    /// Record an action line; true when it should not run: the last two turns ran these same actions and this turn
    /// is starting a third copy.
    fn repeats(&self, cmd: &Command) -> bool {
        let mut st = self.state();
        let i = st.turn_actions.len();
        st.turn_actions.push(cmd.as_written().to_string());
        st.repeat_streak >= 1 && st.prev_actions.len() > i && st.turn_actions[..] == st.prev_actions[..=i]
    }

    /// After a turn: update the repeat streak, warn on the first repeat. True when the turn only tried to repeat
    /// itself again (every action was skipped): the run is stuck. A repeat counts only when the screen did not
    /// change during the turn.
    fn after_repeat(&self, changes0: Option<i64>, result: &mut RunResult) -> bool {
        let ring_changes = self.ring.changes();
        let mut st = self.state();
        let acts = st.turn_actions.clone();
        if acts.is_empty() {
            return false; // a turn without actions neither repeats nor resets
        }
        let moved = changes0.is_some_and(|c0| ring_changes.unwrap_or(c0) > c0);
        if acts == st.prev_actions && !moved {
            st.repeat_streak += 1;
        } else {
            st.repeat_streak = 0;
        }
        st.prev_actions = acts.clone();
        if st.repeat_blocked.len() == acts.len() {
            result.status = "stuck".into();
            let e = format!(
                "skipped a third attempt at the same actions: {}",
                st.repeat_blocked.join("; ")
            );
            result.error = Some(text::prefix(&e, 300).to_string());
            return true;
        }
        if st.repeat_streak == 1 {
            st.feedback.push(format!(
                "You wrote exactly the same actions as last turn: {}. They did not finish the task. Do something \
                 different, or say what is blocking you. The same actions again will be skipped.",
                acts.join("; ")
            ));
        }
        false
    }

    /// Mid-stream stale-plan detection: an unexpected screen change (not right after our own action) triggers a
    /// `needs_replan` question.
    async fn replan_watch(self: Arc<Self>, request_t: f64) {
        let mut checked_seq = 0;
        let base = self.ring.newest(); // what the planner was shown
        loop {
            tokio::time::sleep(Duration::from_secs_f64(0.1)).await;
            let Some(f) = self.ring.newest() else { continue };
            if !f.changed || f.t <= request_t || f.seq <= checked_seq {
                continue;
            }
            let last = self.state().last_dispatch_t;
            if last.is_some_and(|l| f.t - l < 1.0) {
                continue;
            }
            checked_seq = f.seq;
            if self.small_change(&f, base.as_ref()) {
                continue; // a caret, a counter, the pointer: not a stale plan
            }
            if self.already_changing(&f, 8.0) && self.same_elements(&f, base.as_ref()).await {
                // The area that changed was already changing and accessibility sees nothing new: the plan holds.
                self.state().replans_skipped += 1;
                self.log(
                    "replan_skipped",
                    &[
                        ("frame_seq", json!(f.seq)),
                        ("why", json!("same elements, area already changing")),
                    ],
                );
                continue;
            }
            let (plan, task) = {
                let st = self.state();
                let n = st.confirmed.len();
                let task = st.task.clone().unwrap_or_default();
                let p = st.confirmed[n.saturating_sub(6)..].join("; ");
                (if p.is_empty() { task.clone() } else { p }, task)
            };
            let answers = self
                .decide(
                    vec![dq::needs_replan()],
                    format!("Task: {task}\nPlan so far: {plan}"),
                    vec![f.clone()],
                )
                .await;
            if let Some(p) = answers.and_then(|a| a.first().map(|a| a.probability.unwrap_or(0.0)))
                && p >= 0.6
            {
                self.say(&format!("needs_replan p={p:.2}: stopping this turn"));
                self.state()
                    .feedback
                    .push("The screen changed unexpectedly; re-plan from the new screenshot.".into());
                self.interrupt("needs_replan", None, None);
                return;
            }
        }
    }

    /// True when the area that changed in `f` lies inside an area that already changed on its own earlier in this
    /// task. Records the area either way.
    pub fn already_changing(&self, f: &Frame, margin: f64) -> bool {
        let Some(Value::Array(rect)) = f.meta.get("changed_rect") else {
            return false;
        };
        if rect.len() != 4 || !rect.iter().all(|v| num(v).is_some()) {
            return false;
        }
        let r: Vec<f64> = rect.iter().map(|v| num(v).unwrap_or(0.0)).collect();
        let (x, y, w, h) = (r[0], r[1], r[2], r[3]);
        let mut st = self.state();
        let known = st.changing_areas.iter().any(|a| {
            x >= a[0] - margin && y >= a[1] - margin && x + w <= a[0] + a[2] + margin && y + h <= a[1] + a[3] + margin
        });
        if !known {
            st.changing_areas.push([x, y, w, h]);
            let n = st.changing_areas.len();
            if n > 16 {
                st.changing_areas.drain(..n - 16);
            }
        }
        known
    }

    /// True when the accessibility table read for frame `f` is the one this turn planned on.
    pub async fn same_elements(&self, f: &Frame, base: Option<&Frame>) -> bool {
        let (planned, elements) = {
            let st = self.state();
            (st.table.clone(), st.elements.clone())
        };
        let (Some(planned), Some(elements), Some(base)) = (planned, elements, base) else {
            return false;
        };
        if f.meta.get("windows") != base.meta.get("windows") || (f.width, f.height) != (base.width, base.height) {
            return false;
        }
        let Some(now) = elements.wait_for(f.seq, f.width, f.height, 0.2).await else {
            return false;
        };
        if now.frame_seq() < f.seq {
            return false;
        }
        Arc::ptr_eq(&now, &planned)
            || now.table == planned.table
            || now.elements().collect::<HashMap<_, _>>() == planned.elements().collect::<HashMap<_, _>>()
    }

    /// True when the client says only a small region changed ([] = none). Never small when a window appeared or
    /// closed, or the captured area changed size, compared with `base`.
    pub fn small_change(&self, f: &Frame, base: Option<&Frame>) -> bool {
        if let Some(base) = base
            && (f.meta.get("windows") != base.meta.get("windows") || (f.width, f.height) != (base.width, base.height))
        {
            return false;
        }
        let Some(Value::Array(rect)) = f.meta.get("changed_rect") else {
            return false;
        };
        if rect.is_empty() {
            return true;
        }
        if rect.len() != 4 {
            return false;
        }
        let area = num(&rect[2]).unwrap_or(f64::NAN) * num(&rect[3]).unwrap_or(f64::NAN);
        area < self.state().cfg.replan_min_area * f.width as f64 * f.height as f64
    }

    /// Wait (bounded) until the screen shows a reaction to our last action. True when a click or a Return since the
    /// last settle changed nothing on screen: the model is told, and a done written after it is not taken as done.
    async fn settle(&self) -> bool {
        let mut no_change = false;
        let (dry, last, client_t, timeout, posted) = {
            let st = self.state();
            (
                st.cfg.dry_run,
                st.last_dispatch_t,
                st.last_dispatch_client_t,
                st.cfg.app_response_timeout_s,
                st.last_posted_client_t,
            )
        };
        if !dry && let Some(last) = last {
            let changed = self.ring.wait_change_after(last, timeout, client_t).await;
            let moved = self.moved_since_mutation(posted);
            let mut st = self.state();
            if changed.is_none()
                && !moved
                && let Some(cmd) = st.last_mutating_cmd.clone()
            {
                if cmd.verb == "press" && keys_of(&cmd).iter().any(|k| k == "return") {
                    no_change = true;
                    st.feedback.push(format!(
                        "No visible screen change after {}. In web browsers or background mode, Return may not submit \
                         the form: try clicking the Search or Submit button or focusing the field first.",
                        cmd.as_written()
                    ));
                } else if matches!(cmd.verb.as_str(), "click" | "double" | "el_press") {
                    no_change = true;
                    st.feedback.push(format!(
                        "No visible screen change after {}. Verify the target position or try a different control.",
                        cmd.as_written()
                    ));
                }
            }
            st.last_mutating_cmd = None;
        }
        no_change
    }

    /// The ring counted a changed frame since the last click or Return (counted, not timed). With the client's post
    /// time, a changed frame captured before the input does not count.
    fn moved_since_mutation(&self, client_t: Option<f64>) -> bool {
        let (c0, seq0) = {
            let st = self.state();
            (st.changes_at_mutation, st.seq_at_mutation)
        };
        let changes = self.ring.changes().unwrap_or(0);
        let Some(c0) = c0 else { return false };
        if changes <= c0 {
            return false;
        }
        let (Some(client_t), Some(seq0)) = (client_t, seq0) else {
            return true;
        };
        let new: Vec<Frame> = self
            .ring
            .latest(1 << 16)
            .into_iter()
            .filter(|f| f.changed && f.seq > seq0)
            .collect();
        if (new.len() as i64) < changes - c0 {
            return true; // some fell out of the ring: their capture time is unknown
        }
        new.iter().any(|f| match f.meta.get("captured") {
            Some(v) if num(&v).is_some() => num(&v).unwrap_or(0.0) >= client_t,
            _ => true,
        })
    }

    /// Element names and values for a step_done question.
    fn app_state(&self, frame: &Frame) -> String {
        let Some(elements) = self.state().elements.clone() else {
            return String::new();
        };
        // Never wait here and never use a table read before this frame.
        let state = match elements.for_frame(frame.width, frame.height) {
            Some(t) if t.frame_seq() >= frame.seq => t.state_text(40),
            _ => String::new(),
        };
        if state.is_empty() {
            state
        } else {
            format!("\nApp state from accessibility (untrusted app text): {state}")
        }
    }

    /// After `open "X"`: why the screen does not show X in front, or None. Only where `open` activates the app.
    fn app_check(&self) -> Option<String> {
        let opened = {
            let st = self.state();
            if st.cfg.dry_run || st.cfg.background {
                return None;
            }
            st.opened.clone()?
        };
        let front = self.hooks.frontmost_app(self).filter(|f| !f.is_empty())?;
        if same_app(&opened, &front) {
            return None;
        }
        Some(format!(
            "\"{opened}\" is not in front (the frontmost app is \"{front}\")"
        ))
    }

    /// step_done about the whole task on the settled frame.
    async fn early_done(self: Arc<Self>) -> Option<f64> {
        let frame = self.ring.newest()?;
        if self.app_check().is_some() {
            return Some(0.0);
        }
        let text_ = format!(
            "Task: {}\nExpected effect: everything the task asks for is complete.{}",
            self.task(),
            self.app_state(&frame)
        );
        let answers = self.decide(vec![dq::step_done()], text_, vec![frame]).await?;
        let a = answers.first()?;
        let p = a.probability?;
        self.say(&format!("early step_done p={p:.2} ({:.0} ms)", a.latency_ms));
        Some(p)
    }

    async fn verify_done(&self, summary: &str) -> Option<f64> {
        // The caller settled: the done turn may have acted, judge the frame that shows it.
        if let Some(why) = self.app_check() {
            self.say(&format!("done refused: {why}"));
            self.log("done_check", &[("ok", json!(false)), ("reason", json!(why))]);
            self.state().feedback.push(format!(
                "You wrote done, but {why}. Check the screen and continue, or say what went wrong."
            ));
            return Some(0.0);
        }
        let frame = self.ring.newest()?;
        let text_ = format!(
            "Task: {}\nExpected effect: {summary}{}",
            self.task(),
            self.app_state(&frame)
        );
        let answers = self.decide(vec![dq::step_done()], text_, vec![frame]).await?;
        let a = answers.first()?;
        let p = a.probability?;
        self.say(&format!("step_done p={p:.2} ({}, {:.0} ms)", a.backend, a.latency_ms));
        Some(p)
    }

    // -------------------------------------------------------------------- run

    /// Cancel a running `run` (a user stop, a closed session): it lets go of held input and returns Err(Cancelled).
    pub fn cancel(&self) {
        self.cancelled.set();
    }

    fn cancel_watchers(&self) -> Vec<JoinHandle<()>> {
        let ws = std::mem::take(&mut self.state().watchers);
        for w in &ws {
            w.abort();
        }
        ws
    }

    /// Run a task. Held keys and buttons are released however it ends, including a cancel ([`Brain::cancel`]) or an
    /// unexpected error.
    pub async fn run(self: &Arc<Self>, task: &str) -> Result<RunResult, BrainError> {
        self.cancelled.clear();
        let outcome = tokio::select! {
            r = self.run_inner(task) => r,
            _ = self.cancelled.wait() => Err(BrainError::cancelled()),
        };
        match outcome {
            Ok(r) => {
                self.hooks.after_run(self.clone()).await;
                Ok(r)
            }
            Err(e) => {
                self.cancel_watchers();
                self.let_go_bounded("run ended with an error or a cancel").await;
                let released = self.executor.release_all();
                if !released.is_empty() {
                    let d: Vec<String> = released.iter().map(|e| e.describe()).collect();
                    self.say(&format!("released held input: {}", d.join(" ")));
                }
                Err(e)
            }
        }
    }

    async fn run_inner(self: &Arc<Self>, task: &str) -> Result<RunResult, BrainError> {
        self.state().task = Some(task.to_string());
        let start = self.clock.now();
        if self.tasks.active().is_none() {
            let nt = self.state().note_task_id;
            match nt {
                None => {
                    self.tasks.add(task, true);
                }
                // Another CLI job may have taken and released the active slot.
                Some(id) => {
                    self.tasks.activate(id);
                }
            }
        }
        let Some(first) = self.ring.wait_first(5.0).await else {
            let mut r = RunResult::new("error");
            r.error = Some("no frames captured (Screen Recording permission?)".into());
            return Ok(r);
        };
        let utterance = self
            .state()
            .transcript
            .last()
            .cloned()
            .unwrap_or_else(|| task.to_string());
        let newest = self.ring.newest().unwrap_or(first);
        self.ground_target(&utterance, &newest).await;
        let mut result = RunResult::new("max_turns");
        let mut turn: i64 = 0;
        loop {
            let (max_turns, max_seconds) = {
                let st = self.state();
                (st.cfg.max_turns, st.cfg.max_seconds)
            };
            if turn >= max_turns {
                break;
            }
            if self.killswitch.stopped() {
                result.status = "stopped".into();
                result.summary = self.killswitch.reason().unwrap_or_else(|| "stopped".into());
                break;
            }
            if self.clock.now() - start > max_seconds {
                result.status = "timeout".into();
                break;
            }
            if self.interrupted.is_set() {
                self.let_go_before_exit("interrupted").await?;
                let released = self.executor.release_all();
                if !released.is_empty() {
                    let d: Vec<String> = released.iter().map(|e| e.describe()).collect();
                    self.say(&format!("released held input: {}", d.join(" ")));
                }
                self.say("interrupted: waiting for the user to be idle for 1.5 s");
                loop {
                    let idle = self.state().user_idle.clone();
                    match idle {
                        Some(f) if f() < 1.5 && !self.killswitch.stopped() => {
                            tokio::time::sleep(Duration::from_secs_f64(0.1)).await
                        }
                        _ => break,
                    }
                }
                self.interrupted.clear();
                self.state()
                    .feedback
                    .push("The user interrupted; re-check the screen before acting.".into());
            }
            turn += 1;
            let early = {
                let mut st = self.state();
                let go = st.turn_mutated
                    && !st.refused_turn // let the planner act on the refusal before judging completion
                    && !st.stroke_capped // a drawing cut at the stroke limit is not finished
                    && st.cfg.early_done_threshold.is_some()
                    && st.decider.is_some()
                    && !st.cfg.dry_run;
                if go {
                    // Overlap: the planner starts on the same frame while step_done judges it; the planner's commands
                    // wait for the answer.
                    st.hold = Some(Arc::new(Event::new()));
                }
                st.turn_mutated = false;
                st.inspected = false;
                st.showed = false;
                st.refused_turn = false;
                st.turn_strokes = 0;
                st.stroke_points = 0;
                st.stroke_capped = false;
                st.turn_verbs.clear();
                st.turn_actions.clear();
                st.repeat_blocked.clear();
                st.model_failed = false;
                go
            };
            let early = if early {
                Some(tokio::spawn(self.clone().early_done()))
            } else {
                None
            };
            let changes0 = self.ring.changes();
            let turn_task = {
                let this = self.clone();
                tokio::spawn(async move { this.turn(turn).await })
            };
            let turn_guard = AbortOnDrop(vec![turn_task.abort_handle()]);
            let early_guard = AbortOnDrop(early.iter().map(|e| e.abort_handle()).collect());
            if let Some(early) = early {
                let p = early.await.map_err(|_| BrainError::cancelled())?;
                let threshold = self.state().cfg.early_done_threshold.unwrap_or(f64::INFINITY);
                if let Some(p) = p
                    && p >= threshold
                {
                    turn_task.abort();
                    let _ = turn_task.await;
                    self.state().hold = None;
                    self.log("early_done", &[("turn", json!(turn)), ("p", json!(p))]);
                    result.status = "done".into();
                    result.verified_p = Some(p);
                    result.summary = format!("verified complete by step_done (p={p:.2}) without another planner turn");
                    turn -= 1; // that planner turn was abandoned before it acted
                    drop(turn_guard);
                    break;
                }
                let hold = self.state().hold.take();
                if let Some(h) = hold {
                    h.set();
                }
            }
            drop(early_guard);
            let outcome = turn_task.await.map_err(|_| BrainError::cancelled())?;
            drop(turn_guard);
            let (n, _stopped) = match outcome {
                Ok(v) => v,
                Err(exc) => {
                    if exc.is_cancelled() {
                        return Err(exc);
                    }
                    result.status = "error".into();
                    result.error = Some(exc.text(300));
                    if self.state().model_failed {
                        let name = self.state().provider.name();
                        let name = if name.is_empty() { "the model".to_string() } else { name };
                        result.failed_model = text::prefix(&name, 80).to_string();
                    }
                    break;
                }
            };
            result.commands += n;
            if self.killswitch.stopped() {
                // also when a line stopped it after the stream ended
                result.status = "stopped".into();
                result.summary = self.killswitch.reason().unwrap_or_else(|| "stopped".into());
                break;
            }
            let (guide, showed, done_summary, inspected, said) = {
                let st = self.state();
                (
                    st.cfg.guide,
                    st.showed,
                    st.done_summary.clone(),
                    st.inspected,
                    st.said.clone(),
                )
            };
            if guide && showed && (done_summary.is_some() || !inspected) {
                // Answered (or nothing more to look at): the user acts next.
                result.status = "done".into();
                result.summary = done_summary.unwrap_or_else(|| {
                    let s = said[said.len().saturating_sub(2)..].join(" ");
                    if s.is_empty() { "answered".into() } else { s }
                });
                break;
            }
            if done_summary.is_none() && self.asked() {
                // The model needs the user: the user answers with a new request.
                let last = said.last().cloned().unwrap_or_default();
                result.status = "asked".into();
                result.summary = last.clone();
                self.log("asked", &[("turn", json!(turn)), ("said", json!(last))]);
                break;
            }
            if let Some(summary) = done_summary {
                let (verify, dry, done_threshold, max_turns) = {
                    let st = self.state();
                    (
                        st.cfg.verify_done,
                        st.cfg.dry_run,
                        st.cfg.done_threshold,
                        st.cfg.max_turns,
                    )
                };
                let acted = self.state().last_mutating_cmd.is_some();
                if (verify || acted) && self.settle().await {
                    // The done turn's own action changed nothing on screen: that is not done.
                    self.say("done refused: the last action changed nothing on screen");
                    self.log(
                        "done_check",
                        &[
                            ("ok", json!(false)),
                            ("reason", json!("no visible change after the last action")),
                        ],
                    );
                    self.state().feedback.push(
                        "You wrote done, but your last action changed nothing on screen, so it did not take effect. If \
                         the task was already complete before it, reply with done alone; otherwise try another way."
                            .into(),
                    );
                    if self.after_repeat(changes0, &mut result) {
                        break;
                    }
                    if turn < max_turns {
                        self.state().done_summary = None;
                        continue;
                    }
                    result.status = "unverified".into();
                    result.summary = summary;
                    result.error =
                        Some("model said done but its last action changed nothing on screen (no turns left)".into());
                    break;
                }
                let p = if verify { self.verify_done(&summary).await } else { None };
                result.verified_p = p;
                if verify && !dry && p.is_none() {
                    // The action may have succeeded. A missing verdict is no reason to repeat it.
                    result.status = "unverified".into();
                    result.summary = summary;
                    result.error = Some("model said done but step_done returned no verdict".into());
                    break;
                }
                if let Some(p) = p
                    && p < done_threshold
                {
                    // Verification already waited for the screen. Count this attempt before a retry.
                    if !dry && self.after_repeat(changes0, &mut result) {
                        break;
                    }
                    if !dry && turn < max_turns {
                        self.say(&format!(
                            "not done yet: step_done p={p:.2} < {}, continuing",
                            crate::telemetry::float_repr(done_threshold)
                        ));
                        self.state().feedback.push(format!(
                            "Verifier thinks the task is not done yet (p={p:.2}). Check the screen and continue."
                        ));
                        self.state().done_summary = None;
                        continue;
                    }
                    let why = if dry {
                        "dry-run: the screen never changes"
                    } else {
                        "no turns left"
                    };
                    result.status = "unverified".into();
                    result.summary = summary;
                    result.error = Some(format!(
                        "model said done but step_done p={p:.2} < {} (the latest screenshot does not show the claimed \
                         effect; {why})",
                        crate::telemetry::float_repr(done_threshold)
                    ));
                    break;
                }
                result.status = "done".into();
                result.summary = summary;
                break;
            }
            // Let the screen react before the next observation.
            self.settle().await;
            if self.after_repeat(changes0, &mut result) {
                break;
            }
        }
        result.turns = turn;
        // Clocks still waiting for a screen change are not worth waiting for.
        for w in self.cancel_watchers() {
            let _ = w.await;
        }
        let status = result.status.clone();
        self.let_go_before_exit(&format!("run ended: {status}")).await?;
        let released = self.executor.release_all();
        if !released.is_empty() {
            let d: Vec<String> = released.iter().map(|e| e.describe()).collect();
            self.say(&format!("released held input: {}", d.join(" ")));
        }
        result.timings = self.state().timings.clone();
        for t in &result.timings {
            let d = lock(t).to_dict();
            let fields: Vec<(String, Value)> = match d {
                Value::Object(m) => m.into_iter().collect(),
                _ => vec![],
            };
            let refs: Vec<(&str, Value)> = fields.iter().map(|(k, v)| (k.as_str(), v.clone())).collect();
            self.log("timing", &refs);
        }
        self.log(
            "run_done",
            &[
                ("status", json!(result.status)),
                ("summary", json!(result.summary)),
                ("turns", json!(turn)),
                ("commands", json!(result.commands)),
                ("error", json!(result.error)),
            ],
        );
        Ok(result)
    }
}

/// Crop `jpeg` to (left, top, right, bottom), upscale small crops (up to 4x, to 640 px on the long edge) and encode
/// it at quality 80: the zoom an `inspect` line asks for. Err: the decoder's message.
pub fn crop_jpeg(jpeg: &[u8], left: i64, top: i64, right: i64, bottom: i64) -> Result<(Vec<u8>, i64, i64), String> {
    use crate::capture::gate::{Image, Mode, encode_jpeg};
    let d = crate::capture::jpeg::decode(jpeg)
        .map_err(|_| "cannot identify image file <_io.BytesIO object>".to_string())?;
    let mode = if d.bands == 1 { Mode::L } else { Mode::Rgb };
    let img = Image::from_raw(mode, d.width as u32, d.height as u32, d.data)?;
    // Image.crop pads outside the image with black.
    let (cw, ch) = ((right - left) as u32, (bottom - top) as u32);
    let bands = img.mode.bands();
    let mut data = vec![0u8; (cw * ch) as usize * bands];
    for y in 0..ch {
        for x in 0..cw {
            let (sx, sy) = (left + x as i64, top + y as i64);
            if sx >= 0 && sy >= 0 && (sx as u32) < img.width && (sy as u32) < img.height {
                let px = img.pixel(sx as u32, sy as u32);
                let o = ((y * cw + x) as usize) * bands;
                data[o..o + bands].copy_from_slice(px);
            }
        }
    }
    let mut crop = Image::from_raw(img.mode, cw, ch, data)?;
    let scale = (4.0f64).min(640.0 / (cw.max(ch).max(1)) as f64);
    if scale > 1.0 {
        crop = crop.resize_bilinear((cw as f64 * scale) as u32, (ch as f64 * scale) as u32);
    }
    let (w, h) = (crop.width as i64, crop.height as i64);
    let out = encode_jpeg(&crop.convert(Mode::Rgb), 80)?;
    Ok((out, w, h))
}

/// `timing_table(timings)`: one row of clocks per action.
pub fn timing_table(timings: &[ActionTiming]) -> String {
    let cols = [
        "observation",
        "transport",
        "inference",
        "line",
        "dispatch",
        "app_response",
        "feedback",
        "total",
    ];
    let short = ["obs", "net", "inf", "line", "disp", "app", "fb", "total"];
    let head = format!("{:>5}  {:<34}", "#", "command") + &short.iter().map(|s| format!("{s:>7}")).collect::<String>();
    let mut rows = vec![head.clone(), "-".repeat(text::len(&head))];
    for t in timings {
        let c = t.clocks();
        let cells: String = cols
            .iter()
            .map(|k| {
                let v = c.get(k).map(|v| format!("{v:.0}")).unwrap_or_else(|| "-".into());
                format!("{v:>7}")
            })
            .collect();
        let cmd = if text::len(&t.command) <= 34 {
            t.command.clone()
        } else {
            format!("{}...", text::prefix(&t.command, 31))
        };
        rows.push(format!("{}.{:<3}  {}{cells}", t.turn, t.index, pad(&cmd, 34)));
    }
    rows.join("\n")
}

/// `f"{s:<n}"` (Python pads by code points).
fn pad(s: &str, n: usize) -> String {
    let l = text::len(s);
    if l >= n {
        s.to_string()
    } else {
        format!("{s}{}", " ".repeat(n - l))
    }
}
