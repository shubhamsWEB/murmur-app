//! Port of src/starling/live/openai.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors), with
//! the parts of src/starling/live/qwen.py that override it (see [`crate::live::qwen`]).
//!
//! OpenAI Realtime backend for the always-on session (gpt-realtime-2.1).
//!
//! One persistent WebSocket with server VAD (barge-in cancels the reply), audio in at 24 kHz, screen frames as still
//! `input_image` conversation items, and function calling. Realtime has no video input, so every frame is a separate
//! image item that stays in the context: we send changed regions when they are small and delete old image items so
//! the 128K context does not fill up.
//!
//! The Python opens the socket with `websockets` (certifi's roots, the system proxy unless the host is loopback).
//! Here a [`WsConnector`] opens a [`WsConnection`] (`send` a text frame, `recv` one, `close`): the backend's own, else
//! the app's ([`set_ws_connector`]), else [`crate::live::ws::connector`] (tokio-tungstenite with rustls). Messages are written
//! as Python's `json.dumps` writes them (key order, `", "` and `": "`, `\uXXXX` escapes); a tool's JSON schema keeps
//! serde_json's key order.

use std::sync::{Arc, Mutex, MutexGuard, RwLock};

use serde_json::Value;

use super::base::{BoxFut, Frame, LiveBackend, LiveEvent, LiveEvents, PyErr, ToolSpec, Usage, resample_pcm16};
use crate::decide::structured::dumps;
use crate::providers::base::{Co, generator};
use crate::providers::pyjson::{self, Py, PyDict, from_value, py_int, to_value};

// ------------------------------------------------------------------------------------------------------ the socket

/// Why `recv` stopped.
#[derive(Debug, Clone, PartialEq)]
pub enum WsError {
    /// `websockets.exceptions.ConnectionClosed`: the close code (1006 when no close frame went either way) and reason.
    Closed(u16, String),
    /// Any other exception, as the Python's.
    Other(PyErr),
}

/// One open WebSocket.
pub trait WsConnection: Send + Sync {
    /// Send one text frame.
    fn send(&self, text: String) -> BoxFut<'_, Result<(), PyErr>>;
    /// The next text frame.
    fn recv(&self) -> BoxFut<'_, Result<String, WsError>>;
    /// Close the socket (`__aexit__`).
    fn close(&self) -> BoxFut<'_, Result<(), PyErr>>;
}

/// What `websockets.connect` is called with.
#[derive(Debug, Clone, PartialEq)]
pub struct WsRequest {
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub max_size: usize,
    /// `config.ws_proxy(url)`: None for a direct connection (a loopback host), Some(true) for the system proxy.
    pub proxy: Option<bool>,
}

/// Opens a socket.
pub type WsConnector = Arc<dyn Fn(WsRequest) -> BoxFut<'static, Result<Arc<dyn WsConnection>, PyErr>> + Send + Sync>;

fn connector_slot() -> &'static RwLock<Option<WsConnector>> {
    static SLOT: RwLock<Option<WsConnector>> = RwLock::new(None);
    &SLOT
}

/// Set (or clear) the process's WebSocket connector for the realtime backends.
pub fn set_ws_connector(connector: Option<WsConnector>) {
    *connector_slot().write().unwrap_or_else(|e| e.into_inner()) = connector;
}

pub fn ws_connector() -> Option<WsConnector> {
    connector_slot().read().unwrap_or_else(|e| e.into_inner()).clone()
}

// ------------------------------------------------------------------------------------------------- Python helpers

pub(crate) fn dict(items: Vec<(&str, Py)>) -> Py {
    Py::Dict(PyDict(items.into_iter().map(|(k, v)| (k.to_string(), v)).collect()))
}

pub(crate) fn s(text: &str) -> Py {
    Py::Str(text.to_string())
}

/// `obj.get(key)` on a value json.loads gave: Err AttributeError for a value that is not a dict.
pub(crate) fn get<'a>(obj: &'a Py, key: &str) -> Result<Option<&'a Py>, PyErr> {
    match obj {
        Py::Dict(d) => Ok(d.get(key)),
        other => Err(PyErr::no_attribute(other, "get")),
    }
}

/// `x or default`
pub(crate) fn or<'a>(v: Option<&'a Py>, default: &'a Py) -> &'a Py {
    match v {
        Some(v) if v.truthy() => v,
        _ => default,
    }
}

/// A text field of an event as the LiveEvent carries it: a str as is, anything else as its `str()`.
pub(crate) fn text_of(v: Option<&Py>, default: &str) -> String {
    match v {
        None => default.to_string(),
        Some(Py::Str(s)) => s.clone(),
        Some(other) => pyjson::py_str(other),
    }
}

/// `int(v)` as a token count.
pub(crate) fn int_of(v: &Py) -> Result<i64, PyErr> {
    py_int(v).map(|i| i.clamp(i64::MIN as i128, i64::MAX as i128) as i64)
}

/// `base64.b64decode(v)` (not validating: characters outside the alphabet are skipped, padding is checked).
pub fn b64decode(v: &Py) -> Result<Vec<u8>, PyErr> {
    let text = match v {
        Py::Str(s) => s,
        other => {
            return Err(PyErr::new(
                "TypeError",
                format!(
                    "argument should be a bytes-like object or ASCII string, not '{}'",
                    other.type_name()
                ),
            ));
        }
    };
    if !text.is_ascii() {
        return Err(PyErr::new(
            "ValueError",
            "string argument should contain only ASCII characters",
        ));
    }
    let value = |c: u8| -> Option<u32> {
        match c {
            b'A'..=b'Z' => Some((c - b'A') as u32),
            b'a'..=b'z' => Some((c - b'a') as u32 + 26),
            b'0'..=b'9' => Some((c - b'0') as u32 + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    };
    let (mut out, mut quad, mut left, mut pads, mut data_chars) = (Vec::new(), 0u32, 0u32, 0u32, 0usize);
    for &c in text.as_bytes() {
        if c == b'=' {
            if quad >= 2 {
                pads += 1;
                if quad + pads >= 4 {
                    return Ok(out);
                }
            }
            continue;
        }
        let Some(v) = value(c) else {
            continue;
        };
        data_chars += 1;
        pads = 0;
        match quad {
            0 => {
                quad = 1;
                left = v;
            }
            1 => {
                quad = 2;
                out.push(((left << 2) | (v >> 4)) as u8);
                left = v & 0x0f;
            }
            2 => {
                quad = 3;
                out.push(((left << 4) | (v >> 2)) as u8);
                left = v & 0x03;
            }
            _ => {
                quad = 0;
                out.push(((left << 6) | v) as u8);
                left = 0;
            }
        }
    }
    match quad {
        0 => Ok(out),
        1 => Err(PyErr::new(
            "Error",
            format!(
                "Invalid base64-encoded string: number of data characters ({data_chars}) cannot be 1 more than a multiple of 4"
            ),
        )),
        _ => Err(PyErr::new("Error", "Incorrect padding")),
    }
}

/// `base64.b64encode(b).decode()`
pub fn b64encode(b: &[u8]) -> String {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD.encode(b)
}

/// `urllib.parse.quote_plus(text)` (what `urlencode` writes for a value).
pub fn quote_plus(text: &str) -> String {
    let mut out = String::new();
    for b in text.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'_' | b'.' | b'-' | b'~' => out.push(b as char),
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

// --------------------------------------------------------------------------------------------------------- usage

/// `usage` of a `response.done` -> Usage.
pub fn usage_from(u: &Py) -> Result<Usage, PyErr> {
    let empty = Py::Dict(PyDict::new());
    let i = or(get(u, "input_token_details")?, &empty);
    let o = or(get(u, "output_token_details")?, &empty);
    let zero = Py::Int(0);
    let field = |d: &Py, k: &str| -> Result<i64, PyErr> { int_of(or(get(d, k)?, &zero)) };
    let mut out = Usage::new(
        field(i, "text_tokens")?,
        field(i, "audio_tokens")?,
        field(i, "image_tokens")?,
        field(o, "text_tokens")?,
        field(o, "audio_tokens")?,
    );
    if !i.truthy() && get(u, "input_tokens")?.is_some_and(Py::truthy) {
        out.in_text = int_of(get(u, "input_tokens")?.expect("checked"))?;
    }
    if !o.truthy() && get(u, "output_tokens")?.is_some_and(Py::truthy) {
        out.out_text = int_of(get(u, "output_tokens")?.expect("checked"))?;
    }
    Ok(out)
}

// ------------------------------------------------------------------------------------------------------- backend

/// OpenAI Realtime, or Qwen Omni (DashScope), which follows the same event shape with its documented differences.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Flavor {
    OpenAI,
    Qwen,
}

/// The mutable half of the backend.
#[derive(Debug, Clone)]
pub struct RealtimeState {
    pub images: Vec<String>,
    pub crops_since_full: i64,
    pub seq: i64,
    pub frames_sent: i64,
    pub reconnects: i64,
    pub prefers_crops: bool,
    pub keep_images: usize,
    pub max_fps: f64,
}

pub struct OpenAIRealtimeBackend {
    pub flavor: Flavor,
    pub model: String,
    pub name: String,
    key: String,
    pub base_url: String,
    pub silence_ms: i64,
    pub speak: bool,
    pub transcribe: Option<String>,
    /// This backend's connector (None: the process's, [`set_ws_connector`]).
    pub connector: Option<WsConnector>,
    ws: Mutex<Option<Arc<dyn WsConnection>>>,
    lock: tokio::sync::Mutex<()>,
    state: Mutex<RealtimeState>,
}

/// The backend's keyword arguments (`silence_ms=300, speak=False, transcribe="gpt-4o-mini-transcribe"`).
#[derive(Debug, Clone)]
pub struct RealtimeOptions {
    pub silence_ms: i64,
    pub speak: bool,
    pub transcribe: Option<String>,
}

impl Default for RealtimeOptions {
    fn default() -> RealtimeOptions {
        RealtimeOptions {
            silence_ms: 300,
            speak: false,
            transcribe: Some("gpt-4o-mini-transcribe".into()),
        }
    }
}

impl OpenAIRealtimeBackend {
    pub const MAX_FPS: f64 = 0.5; // every image is a separate item billed on each reply
    pub const AUDIO_RATE: i64 = 24_000;
    pub const PREFERS_CROPS: bool = true;
    pub const KEEP_IMAGES: usize = 2;
    pub const VENDOR: &'static str = "openai";
    pub const FUNCTION_CALL_EVENT: &'static str = "response.output_item.done";

    /// `OpenAIRealtimeBackend(model, api_key=, base_url="https://api.openai.com/v1", ...)`. Err: ProviderError
    /// without a key.
    pub fn new(
        model: &str,
        api_key: Option<&str>,
        base_url: &str,
        opts: RealtimeOptions,
    ) -> Result<OpenAIRealtimeBackend, PyErr> {
        Self::with_flavor(Flavor::OpenAI, model, api_key, base_url, opts)
    }

    pub fn with_flavor(
        flavor: Flavor,
        model: &str,
        api_key: Option<&str>,
        base_url: &str,
        opts: RealtimeOptions,
    ) -> Result<OpenAIRealtimeBackend, PyErr> {
        let vendor = match flavor {
            Flavor::OpenAI => Self::VENDOR,
            Flavor::Qwen => super::qwen::VENDOR,
        };
        let Some(key) = api_key.filter(|k| !k.is_empty()) else {
            return Err(PyErr::new("ProviderError", format!("no {vendor} API key")));
        };
        let (max_fps, prefers_crops) = match flavor {
            Flavor::OpenAI => (Self::MAX_FPS, Self::PREFERS_CROPS),
            Flavor::Qwen => (super::qwen::MAX_FPS, super::qwen::PREFERS_CROPS),
        };
        Ok(OpenAIRealtimeBackend {
            flavor,
            model: model.to_string(),
            name: format!("{vendor}-realtime:{model}"),
            key: key.to_string(),
            base_url: base_url.trim_end_matches('/').to_string(),
            silence_ms: opts.silence_ms,
            speak: opts.speak,
            transcribe: opts.transcribe,
            connector: None,
            ws: Mutex::new(None),
            lock: tokio::sync::Mutex::new(()),
            state: Mutex::new(RealtimeState {
                images: Vec::new(),
                crops_since_full: 0,
                seq: 0,
                frames_sent: 0,
                reconnects: 0,
                prefers_crops,
                keep_images: Self::KEEP_IMAGES,
                max_fps,
            }),
        })
    }

    pub fn vendor(&self) -> &'static str {
        match self.flavor {
            Flavor::OpenAI => Self::VENDOR,
            Flavor::Qwen => super::qwen::VENDOR,
        }
    }

    pub fn function_call_event(&self) -> &'static str {
        match self.flavor {
            Flavor::OpenAI => Self::FUNCTION_CALL_EVENT,
            Flavor::Qwen => super::qwen::FUNCTION_CALL_EVENT,
        }
    }

    pub fn state(&self) -> MutexGuard<'_, RealtimeState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn set_keep_images(&self, n: usize) {
        self.state().keep_images = n;
    }

    /// Use this socket as the open connection (the Python tests assign `backend._ws`).
    pub fn set_ws(&self, ws: Option<Arc<dyn WsConnection>>) {
        *self.ws.lock().unwrap_or_else(|e| e.into_inner()) = ws;
    }

    fn ws(&self) -> Option<Arc<dyn WsConnection>> {
        self.ws.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn url(&self) -> String {
        let wss = self.base_url.replacen("https://", "wss://", 1);
        match self.flavor {
            Flavor::OpenAI => format!("{wss}/realtime?model={}", quote_plus(&self.model)),
            Flavor::Qwen => format!("{wss}/realtime?model={}", self.model),
        }
    }

    pub(crate) fn tool_items(tools: &[ToolSpec]) -> Py {
        Py::List(
            tools
                .iter()
                .map(|t| {
                    dict(vec![
                        ("type", s("function")),
                        ("name", s(&t.name)),
                        ("description", s(&t.description)),
                        ("parameters", from_value(&t.parameters)),
                    ])
                })
                .collect(),
        )
    }

    /// The `session.update` message.
    pub fn session_update(&self, system: &str, tools: &[ToolSpec]) -> Py {
        if self.flavor == Flavor::Qwen {
            return super::qwen::session_update(self, system, tools);
        }
        let mut audio_in = vec![
            ("format", dict(vec![("type", s("audio/pcm")), ("rate", Py::Int(24000))])),
            (
                "turn_detection",
                dict(vec![
                    ("type", s("server_vad")),
                    ("silence_duration_ms", Py::Int(self.silence_ms)),
                    ("create_response", Py::Bool(true)),
                    ("interrupt_response", Py::Bool(true)),
                ]),
            ),
        ];
        if let Some(t) = self.transcribe.as_deref().filter(|t| !t.is_empty()) {
            audio_in.push(("transcription", dict(vec![("model", s(t))])));
        }
        let session = dict(vec![
            ("type", s("realtime")),
            ("instructions", s(system)),
            (
                "output_modalities",
                Py::List(vec![s(if self.speak { "audio" } else { "text" })]),
            ),
            ("audio", dict(vec![("input", dict(audio_in))])),
            ("tools", Self::tool_items(tools)),
            ("tool_choice", s("auto")),
        ]);
        dict(vec![("type", s("session.update")), ("session", session)])
    }

    pub async fn connect_socket(&self, system: &str, tools: &[ToolSpec]) -> Result<(), PyErr> {
        let url = self.url();
        let proxy = crate::config::ws_proxy(&url).map_err(|e| PyErr::new("ValueError", e))?;
        let request = WsRequest {
            url,
            headers: vec![("Authorization".into(), format!("Bearer {}", self.key))],
            max_size: 16 << 20,
            proxy,
        };
        // The backend's connector, else the app's, else live::ws (tokio-tungstenite with rustls).
        let connector = self
            .connector
            .clone()
            .or_else(ws_connector)
            .unwrap_or_else(super::ws::connector);
        let ws = connector(request).await?;
        self.set_ws(Some(ws));
        self.send(&self.session_update(system, tools)).await?;
        let mut st = self.state();
        st.images.clear();
        st.crops_since_full = 0;
        st.prefers_crops = false; // no full screen in the new conversation yet
        Ok(())
    }

    /// `_send(payload)`: one text frame, `json.dumps(payload)`.
    pub async fn send(&self, payload: &Py) -> Result<(), PyErr> {
        let Some(ws) = self.ws() else {
            return Err(PyErr::new("ProviderError", "Realtime WebSocket is not connected"));
        };
        let _guard = self.lock.lock().await;
        ws.send(dumps(payload)).await
    }

    pub fn image_content(&self, frame: &Frame) -> Py {
        dict(vec![
            ("type", s("input_image")),
            ("image_url", s(&format!("data:{};base64,{}", frame.mime(), frame.b64()))),
        ])
    }

    pub async fn frame(&self, frame: &Frame, note: &str) -> Result<bool, PyErr> {
        if self.flavor == Flavor::Qwen {
            return super::qwen::send_frame(self, frame).await;
        }
        let crop = frame.meta.contains_key("crop");
        let item_id = {
            let mut st = self.state();
            if crop && (st.images.is_empty() || !st.prefers_crops) {
                return Ok(false);
            }
            st.seq += 1;
            format!("img_{:06}", st.seq)
        };
        let mut content = vec![self.image_content(frame)];
        if !note.is_empty() {
            content.insert(0, dict(vec![("type", s("input_text")), ("text", s(note))]));
        }
        let item = dict(vec![
            ("id", s(&item_id)),
            ("type", s("message")),
            ("role", s("user")),
            ("content", Py::List(content)),
        ]);
        self.send(&dict(vec![("type", s("conversation.item.create")), ("item", item)]))
            .await?;
        // Crops are relative to the previous update. Keep the whole chain from its full screen, then replace it with
        // a fresh full screen.
        let rebase = self.state().crops_since_full > 0 && !crop;
        loop {
            let victim = {
                let st = self.state();
                if st.images.is_empty() || !(rebase || st.images.len() >= st.keep_images) {
                    break;
                }
                // retire dependent crops before their base
                if rebase { st.images.len() - 1 } else { 0 }
            };
            let id = self.state().images[victim].clone();
            self.send(&dict(vec![
                ("type", s("conversation.item.delete")),
                ("item_id", s(&id)),
            ]))
            .await?;
            self.state().images.remove(victim);
        }
        let mut st = self.state();
        st.images.push(item_id);
        st.crops_since_full = if crop { st.crops_since_full + 1 } else { 0 };
        st.prefers_crops = ((st.crops_since_full + 1) as usize) < st.keep_images;
        st.frames_sent += 1;
        Ok(true)
    }

    pub async fn audio(&self, pcm: &[u8], rate: i64) -> Result<(), PyErr> {
        let dst = match self.flavor {
            Flavor::OpenAI => 24000,
            Flavor::Qwen => 16000,
        };
        let audio = b64encode(&resample_pcm16(pcm, rate, dst)?);
        self.send(&dict(vec![
            ("type", s("input_audio_buffer.append")),
            ("audio", s(&audio)),
        ]))
        .await
    }

    pub async fn text(&self, text: &str) -> Result<(), PyErr> {
        let content = Py::List(vec![dict(vec![("type", s("input_text")), ("text", s(text))])]);
        let item = dict(vec![("type", s("message")), ("role", s("user")), ("content", content)]);
        self.send(&dict(vec![("type", s("conversation.item.create")), ("item", item)]))
            .await?;
        self.send(&dict(vec![("type", s("response.create"))])).await
    }

    pub async fn tool_result(&self, call_id: &str, result: &Value) -> Result<(), PyErr> {
        let item = dict(vec![
            ("type", s("function_call_output")),
            ("call_id", s(call_id)),
            ("output", s(&dumps(&from_value(result)))),
        ]);
        self.send(&dict(vec![("type", s("conversation.item.create")), ("item", item)]))
            .await?;
        self.send(&dict(vec![("type", s("response.create"))])).await
    }

    /// One server message -> the events it yields. Err: the exception the Python raises.
    pub fn parse_event(&self, ev: &Py) -> Result<Vec<LiveEvent>, PyErr> {
        let mut out = Vec::new();
        self.parse_event_into(ev, &mut out)?;
        Ok(out)
    }

    /// The events of one message in order; on an exception, those yielded before it stay in `out`.
    pub fn parse_event_into(&self, ev: &Py, out: &mut Vec<LiveEvent>) -> Result<(), PyErr> {
        let empty_str = s("");
        let empty = Py::Dict(PyDict::new());
        let kind = get(ev, "type")?.unwrap_or(&empty_str);
        let kind = match kind {
            Py::Str(k) => k.as_str(),
            _ => "\u{0}not a str",
        };
        match kind {
            "response.output_text.delta" | "response.output_audio_transcript.delta" => {
                out.push(LiveEvent::new("transcript_out").with_text(text_of(get(ev, "delta")?, "")));
            }
            "response.output_audio.delta" => {
                out.push(LiveEvent::new("audio_out").with_audio(b64decode(get(ev, "delta")?.unwrap_or(&empty_str))?));
            }
            "conversation.item.input_audio_transcription.delta" => {
                out.push(LiveEvent::new("transcript_in").with_text(text_of(get(ev, "delta")?, "")));
            }
            "conversation.item.input_audio_transcription.completed" => {
                out.push(
                    LiveEvent::new("transcript_in")
                        .with_text(text_of(get(ev, "transcript")?, ""))
                        .with_final(true),
                );
            }
            "input_audio_buffer.speech_started" => out.push(LiveEvent::new("activity").with_active(true)),
            "input_audio_buffer.speech_stopped" => out.push(LiveEvent::new("activity").with_active(false)),
            k if k == self.function_call_event() => {
                let mut call = ev;
                if k == "response.output_item.done" {
                    // The argument stream can end even when the call is interrupted.
                    call = or(get(ev, "item")?, &empty);
                    let is_call = matches!(get(call, "type")?, Some(Py::Str(t)) if t == "function_call");
                    let completed = matches!(get(call, "status")?, Some(Py::Str(t)) if t == "completed");
                    if !is_call || !completed {
                        return Ok(());
                    }
                }
                let braces = s("{}");
                let raw = or(get(call, "arguments")?, &braces);
                let args = match raw {
                    Py::Str(text) => match pyjson::loads(text) {
                        Ok(v) => to_value(&v),
                        Err(e) if e.type_name() == "JSONDecodeError" => {
                            serde_json::json!({"_raw": to_value(get(call, "arguments")?.unwrap_or(&Py::None))})
                        }
                        Err(e) => return Err(PyErr::new(e.type_name(), e.to_string())),
                    },
                    other => {
                        return Err(PyErr::new(
                            "TypeError",
                            format!(
                                "the JSON object must be str, bytes or bytearray, not {}",
                                other.type_name()
                            ),
                        ));
                    }
                };
                out.push(LiveEvent::new("tool_call").with_call(
                    text_of(get(call, "call_id")?, ""),
                    text_of(get(call, "name")?, ""),
                    args,
                ));
            }
            "response.done" => {
                let resp = or(get(ev, "response")?, &empty);
                if matches!(get(resp, "status")?, Some(Py::Str(t)) if t == "cancelled") {
                    out.push(LiveEvent::new("interrupted"));
                }
                if let Some(u) = get(resp, "usage")?.filter(|u| u.truthy()) {
                    out.push(LiveEvent::new("usage").with_usage(usage_from(u)?));
                }
                out.push(LiveEvent::new("turn_complete"));
            }
            "error" => {
                let err = or(get(ev, "error")?, &empty);
                let fallback = s("error");
                let code = get(err, "code")?;
                let message = get(err, "message")?;
                let pick = if code.is_some_and(Py::truthy) {
                    code.expect("checked")
                } else {
                    or(message, &fallback)
                };
                out.push(LiveEvent::new("error").with_text(pyjson::py_str(pick)));
            }
            _ => {}
        }
        Ok(())
    }
}

impl LiveBackend for OpenAIRealtimeBackend {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn model(&self) -> String {
        self.model.clone()
    }

    fn max_fps(&self) -> f64 {
        self.state().max_fps
    }

    fn audio_rate(&self) -> i64 {
        match self.flavor {
            Flavor::OpenAI => Self::AUDIO_RATE,
            Flavor::Qwen => super::qwen::AUDIO_RATE,
        }
    }

    fn prefers_crops(&self) -> bool {
        self.state().prefers_crops
    }

    fn frames_sent(&self) -> i64 {
        self.state().frames_sent
    }

    fn reconnects(&self) -> i64 {
        self.state().reconnects
    }

    fn connect<'a>(&'a self, system: &'a str, tools: &'a [ToolSpec]) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(self.connect_socket(system, tools))
    }

    fn send_audio<'a>(&'a self, pcm: &'a [u8], rate: i64) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(self.audio(pcm, rate))
    }

    fn send_frame<'a>(&'a self, frame: &'a Frame, note: &'a str) -> BoxFut<'a, Result<bool, PyErr>> {
        Box::pin(self.frame(frame, note))
    }

    fn send_text<'a>(&'a self, text: &'a str) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(self.text(text))
    }

    fn send_tool_result<'a>(
        &'a self,
        call_id: &'a str,
        _name: &'a str,
        result: &'a Value,
    ) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(self.tool_result(call_id, result))
    }

    fn events(self: Arc<Self>) -> LiveEvents {
        Box::pin(generator(move |co: Co<Result<LiveEvent, PyErr>>| async move {
            loop {
                let Some(ws) = self.ws() else {
                    co.yield_(Err(PyErr::new(
                        "AttributeError",
                        "'NoneType' object has no attribute 'recv'",
                    )))
                    .await;
                    return;
                };
                let text = match ws.recv().await {
                    Ok(t) => t,
                    Err(WsError::Closed(code, _)) => {
                        co.yield_(Ok(LiveEvent::new("error").with_text(format!("closed ({code})"))))
                            .await;
                        co.yield_(Ok(LiveEvent::new("closed"))).await;
                        return;
                    }
                    Err(WsError::Other(e)) => {
                        co.yield_(Err(e)).await;
                        return;
                    }
                };
                let mut events = Vec::new();
                let parsed = pyjson::loads(&text)
                    .map_err(|e| PyErr::new(e.type_name(), e.to_string()))
                    .and_then(|ev| self.parse_event_into(&ev, &mut events));
                for ev in events {
                    co.yield_(Ok(ev)).await;
                }
                if let Err(e) = parsed {
                    co.yield_(Err(e)).await;
                    return;
                }
            }
        }))
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async move {
            let ws = self.ws.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(ws) = ws {
                let _ = ws.close().await;
            }
            Ok(())
        })
    }
}

/// `create(model, config, **kw)`: the key and base URL from the config (and the app's key lookup).
pub fn create(
    model: &str,
    api_key: Option<&str>,
    base_url: Option<&str>,
    opts: RealtimeOptions,
) -> Result<OpenAIRealtimeBackend, PyErr> {
    let model = if model.is_empty() { "gpt-realtime-2.1" } else { model };
    let base = base_url
        .filter(|u| !u.is_empty())
        .unwrap_or("https://api.openai.com/v1");
    OpenAIRealtimeBackend::new(model, api_key, base, opts)
}
