//! The brain's side of the wire: every client-to-brain payload with every
//! field of its schema, and the brain-to-client payloads the client crates
//! do not decode yet. Rust brain phase 1.
//!
//! Received payloads reject unknown fields, as the schema does
//! (`additionalProperties: false`). `clients/protocol/tests/spec.rs` decodes
//! every example of the spec through [`ClientEvent::decode`] and checks each
//! type's fields against the schema.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::{BRAIN_TO_CLIENT, CLIENT_TO_BRAIN, Envelope, Mode, NackScope, ev};

// ------------------------------------------------------------------ client -> brain

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Platform {
    Macos,
    Windows,
    Linux,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Capture {
    Screen,
    App,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Display {
    pub id: u32,
    pub width_pt: f64,
    pub height_pt: f64,
    pub scale: f64,
    pub origin: [f64; 2],
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct SessionCreate {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub displays: Option<Vec<Display>>,
    pub modes: Vec<Mode>,
    pub mode: Mode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_backend: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_app: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub drive_consent: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture: Option<Capture>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confirmations: Option<bool>,
    /// Absent: the brain assumes its own OS.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<Platform>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_notes: Option<bool>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct InputTextAppend {
    pub text: String,
    /// A History replay: the task starts with origin model, never remembered.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replay: Option<bool>,
    /// The explicit Run button: the text names a routine, never a new prompt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub routine_only: Option<bool>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Empty {}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct CommandResult {
    pub cmd_id: String,
    pub ok: bool,
    pub at: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub observed: Option<Map<String, Value>>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct CommandResults {
    pub results: Vec<CommandResult>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct InputNack {
    pub scope: NackScope,
    pub cmd_ids: Vec<String>,
    pub released: Vec<String>,
}

/// A task id: the brain's own integer, or a string a client echoes back.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(untagged)]
pub enum TaskId {
    Int(i64),
    Str(String),
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct TaskAction {
    pub task_id: TaskId,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct ConfirmReply {
    pub confirm_id: String,
    pub approved: bool,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

/// The focused element of the target app: what Space or Return would press.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct AxFocus {
    pub role: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub after_cmd: Option<String>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct ClientState {
    pub held: Vec<String>,
    /// The target's name when it is frontmost, else null.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frontmost_app: Option<String>,
    pub pointer: Point,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub drive_consent: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ax_focus: Option<AxFocus>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct FrameMeta {
    pub seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scale: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changed_rect: Option<Vec<i64>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub region: Option<[f64; 4]>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub windows: Option<u32>,
    /// When the pixels were captured, on the client clock of `ts` and a
    /// command result's `at` (never later than `ts`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub captured: Option<f64>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct LiveStart {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    /// Spoken replies are opt-in: anything but true keeps the voice silent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speak: Option<bool>,
}

/// One row of the accessibility table. Role and names are untrusted app text.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
#[serde(deny_unknown_fields)]
pub struct AxElement {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub n: Option<u32>,
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub help: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ancestor: Option<String>,
    /// Title and text of the dialog, sheet or alert around the element.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dialog: Option<String>,
    /// The open menu, popover, sheet or dialog the element sits in, on top
    /// of the app ("menu", "popover", "sheet" or "dialog"); listed first.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub layer: Option<String>,
    pub x: i64,
    pub y: i64,
    pub w: i64,
    pub h: i64,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct AxElements {
    pub table: String,
    pub frame_seq: u64,
    pub frame: [u32; 2],
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub elements: Option<Vec<AxElement>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub truncated: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unchanged: Option<bool>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct AxResult {
    pub query_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    pub elements: Vec<AxElement>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub windows: Option<Vec<[i64; 4]>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame: Option<[u32; 2]>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct MemorySet {
    pub text: String,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum RoutineAction {
    Press,
    Focus,
    Type,
    Plan,
}

/// One routine step. Which fields an action needs (role and label, and word
/// for type) is checked where the brain builds the routine catalog.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct RoutineStep {
    pub action: RoutineAction,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub word: Option<u32>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct RoutinePlan {
    pub request: String,
    pub target: String,
    pub steps: Vec<RoutineStep>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Routine {
    pub name: String,
    pub plan: RoutinePlan,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct RoutinesSet {
    pub routines: Vec<Routine>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct AnswerInsert {
    pub text: String,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum DrawKind {
    Cleared,
    Dismissed,
    Moved,
    Paused,
    Resumed,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum DrawBy {
    User,
    Client,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct DrawEvent {
    pub kind: DrawKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ids: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub by: Option<DrawBy>,
}

/// A decoded client event, as the brain receives it.
#[derive(Debug, Clone, PartialEq)]
pub enum ClientEvent {
    SessionCreate(SessionCreate),
    InputTextAppend(InputTextAppend),
    InputAudioEnd,
    CommandResults(CommandResults),
    InputNack(InputNack),
    TaskActivate(TaskAction),
    TaskDismiss(TaskAction),
    TaskFinish(TaskAction),
    ConfirmReply(ConfirmReply),
    ClientState(ClientState),
    FrameMeta(FrameMeta),
    LiveStart(LiveStart),
    LiveStop,
    AxResult(AxResult),
    AxElements(AxElements),
    MemorySet(MemorySet),
    RoutinesSet(RoutinesSet),
    AnswerInsert(AnswerInsert),
    DrawEvent(DrawEvent),
}

/// One received text frame: the envelope's fields and the decoded event.
#[derive(Debug, Clone, PartialEq)]
pub struct Incoming {
    pub id: Option<String>,
    pub session: Option<String>,
    pub ts: f64,
    pub event: ClientEvent,
}

impl ClientEvent {
    /// Decode the `data` of a client event named `kind`. A brain-to-client
    /// name or an unknown name is an error.
    pub fn decode(kind: &str, data: Value) -> Result<ClientEvent, String> {
        fn d<T: serde::de::DeserializeOwned>(kind: &str, data: Value) -> Result<T, String> {
            serde_json::from_value(data).map_err(|e| format!("bad {kind} data: {e}"))
        }
        Ok(match kind {
            ev::SESSION_CREATE => ClientEvent::SessionCreate(d(kind, data)?),
            ev::INPUT_TEXT_APPEND => ClientEvent::InputTextAppend(d(kind, data)?),
            ev::INPUT_AUDIO_END => d::<Empty>(kind, data).map(|_| ClientEvent::InputAudioEnd)?,
            ev::COMMAND_RESULTS => ClientEvent::CommandResults(d(kind, data)?),
            ev::INPUT_NACK => ClientEvent::InputNack(d(kind, data)?),
            ev::TASK_ACTIVATE => ClientEvent::TaskActivate(d(kind, data)?),
            ev::TASK_DISMISS => ClientEvent::TaskDismiss(d(kind, data)?),
            ev::TASK_FINISH => ClientEvent::TaskFinish(d(kind, data)?),
            ev::CONFIRM_REPLY => ClientEvent::ConfirmReply(d(kind, data)?),
            ev::CLIENT_STATE => ClientEvent::ClientState(d(kind, data)?),
            ev::FRAME_META => ClientEvent::FrameMeta(d(kind, data)?),
            ev::LIVE_START => ClientEvent::LiveStart(d(kind, data)?),
            ev::LIVE_STOP => d::<Empty>(kind, data).map(|_| ClientEvent::LiveStop)?,
            ev::AX_RESULT => ClientEvent::AxResult(d(kind, data)?),
            ev::AX_ELEMENTS => ClientEvent::AxElements(d(kind, data)?),
            ev::MEMORY_SET => ClientEvent::MemorySet(d(kind, data)?),
            ev::ROUTINES_SET => ClientEvent::RoutinesSet(d(kind, data)?),
            ev::ANSWER_INSERT => ClientEvent::AnswerInsert(d(kind, data)?),
            ev::DRAW_EVENT => ClientEvent::DrawEvent(d(kind, data)?),
            other if BRAIN_TO_CLIENT.contains(&other) => return Err(format!("{other} goes brain to client")),
            other => return Err(format!("unknown event {other}")),
        })
    }

    /// The event name on the wire.
    pub fn kind(&self) -> &'static str {
        match self {
            ClientEvent::SessionCreate(_) => ev::SESSION_CREATE,
            ClientEvent::InputTextAppend(_) => ev::INPUT_TEXT_APPEND,
            ClientEvent::InputAudioEnd => ev::INPUT_AUDIO_END,
            ClientEvent::CommandResults(_) => ev::COMMAND_RESULTS,
            ClientEvent::InputNack(_) => ev::INPUT_NACK,
            ClientEvent::TaskActivate(_) => ev::TASK_ACTIVATE,
            ClientEvent::TaskDismiss(_) => ev::TASK_DISMISS,
            ClientEvent::TaskFinish(_) => ev::TASK_FINISH,
            ClientEvent::ConfirmReply(_) => ev::CONFIRM_REPLY,
            ClientEvent::ClientState(_) => ev::CLIENT_STATE,
            ClientEvent::FrameMeta(_) => ev::FRAME_META,
            ClientEvent::LiveStart(_) => ev::LIVE_START,
            ClientEvent::LiveStop => ev::LIVE_STOP,
            ClientEvent::AxResult(_) => ev::AX_RESULT,
            ClientEvent::AxElements(_) => ev::AX_ELEMENTS,
            ClientEvent::MemorySet(_) => ev::MEMORY_SET,
            ClientEvent::RoutinesSet(_) => ev::ROUTINES_SET,
            ClientEvent::AnswerInsert(_) => ev::ANSWER_INSERT,
            ClientEvent::DrawEvent(_) => ev::DRAW_EVENT,
        }
    }
}

impl Incoming {
    /// Parse one client text frame.
    pub fn parse(text: &str) -> Result<Incoming, String> {
        let env: Envelope = serde_json::from_str(text).map_err(|e| format!("bad envelope: {e}"))?;
        if !CLIENT_TO_BRAIN.contains(&env.kind.as_str()) {
            return Err(format!("not a client event: {}", env.kind));
        }
        let event = ClientEvent::decode(&env.kind, env.data)?;
        Ok(Incoming {
            id: env.id,
            session: env.session,
            ts: env.ts,
            event,
        })
    }
}

// ------------------------------------------------------------------ brain -> client

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum SafetyOutcome {
    Allow,
    Confirm,
    Block,
}

/// `computer.safety.started` and `computer.safety.finished`.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct SafetyEvent {
    pub cmd_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub risk: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outcome: Option<SafetyOutcome>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// Only on `computer.safety.started` for a line that acts at a point:
    /// where it will act, in pixels of frame `frame_seq` (feedback only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<SafetyTarget>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame_seq: Option<u32>,
    /// Only on a second `computer.safety.finished` for a line that sent a
    /// target but was not sent after all: the overlay goes back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub withdrawn: Option<bool>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct SafetyTarget {
    pub x: f64,
    pub y: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display: Option<u32>,
}

/// Latency of one command, in milliseconds per stage.
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct ClockReport {
    pub cmd_id: String,
    #[serde(default)]
    pub obs: Option<f64>,
    #[serde(default)]
    pub net: Option<f64>,
    #[serde(default)]
    pub inf: Option<f64>,
    #[serde(default)]
    pub line: Option<f64>,
    #[serde(default)]
    pub disp: Option<f64>,
    #[serde(default)]
    pub app: Option<f64>,
    #[serde(default)]
    pub fb: Option<f64>,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum InkShape {
    Circle,
    Rect,
    Arrow,
    Line,
    Text,
    Clear,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct InkDraw {
    pub shape: InkShape,
    pub params: Map<String, Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ttl_ms: Option<u64>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct LiveState {
    pub on: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fps: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_rate: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Speaker {
    User,
    Agent,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct LiveTranscript {
    pub role: Speaker,
    pub text: String,
    #[serde(rename = "final", default, skip_serializing_if = "Option::is_none")]
    pub is_final: Option<bool>,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct LiveActivity {
    pub who: Speaker,
    pub active: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interrupted: Option<bool>,
}

/// One brain envelope as JSON text: brain frames always carry id, session and ts.
pub fn encode_brain(kind: &str, id: &str, session: &str, ts: f64, data: &impl Serialize) -> Result<String, String> {
    if !BRAIN_TO_CLIENT.contains(&kind) {
        return Err(format!("not a brain event: {kind}"));
    }
    let env = Envelope {
        kind: kind.to_string(),
        id: Some(id.to_string()),
        session: Some(session.to_string()),
        ts,
        data: serde_json::to_value(data).map_err(|e| e.to_string())?,
    };
    serde_json::to_string(&env).map_err(|e| e.to_string())
}
