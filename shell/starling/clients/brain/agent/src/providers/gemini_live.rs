//! Port of src/starling/providers/gemini_live.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Google Gemini Live API provider (bidirectional WebSocket).
//!
//! Streams raw 16 kHz mono PCM16LE mic audio chunks and change-gated JPEG screen frames (strictly capped at <= 1 fps)
//! over `BidiGenerateContent`, yields text deltas as they arrive (via `outputAudioTranscription` for native-audio
//! models like `gemini-4-live`, plus any non-thought text parts), supports VAD and explicit client barge-in
//! cancellation, and configures both `contextWindowCompression` and `sessionResumption` so audio+video sessions
//! survive past the 2-minute uncompressed limit and 10-minute socket lifetime.
//!
//! Port notes: the socket is [`crate::live::openai::WsConnection`], opened by the session's `connector` (default: the
//! app's connector from `live::openai::set_ws_connector`, else [`crate::live::ws::connector`]). The clock and the
//! sleep are fields (the Python tests pass a clock and patch `asyncio.sleep`); the timeouts on the socket are real
//! time, as asyncio's. Messages are written as `json.dumps` writes them; a tool's JSON schema keeps serde_json's key
//! order. The session implements [`crate::live::gemini::GeminiSession`], so `live::gemini` uses it by default.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use futures_util::StreamExt;
use serde_json::Value;

use super::base::{
    Co, Frame, Message, Provider, ProviderError, StreamChunk, StreamError, StreamTiming, TextStream, TimingCell,
    ToolSpec, generator,
};
use crate::decide::structured::dumps;
use crate::live::base::{BoxFut, PyErr};
use crate::live::openai::{WsConnection, WsConnector, WsError, WsRequest, b64decode, b64encode, dict, s};
use crate::providers::pyjson::{self, Py, PyDict, from_value, py_str};
use starling_pycompat::text::strip;

pub const DEFAULT_MODEL: &str = "gemini-4-live";
pub const DEFAULT_BASE_URL: &str = "https://generativelanguage.googleapis.com/v1beta";
pub const DEFAULT_AUDIO_SAMPLE_RATE: i64 = 16_000;
pub const MAX_VIDEO_FPS: f64 = 1.0;
/// 2 hours per Gemini Live API docs
pub const RESUMPTION_HANDLE_TTL_S: f64 = 2.0 * 60.0 * 60.0;
pub const DEFAULT_RECV_TIMEOUT_S: f64 = 60.0;
/// websockets' default `max_size` (the Python passes none).
pub const MAX_MESSAGE: usize = 1 << 20;

/// Build the BidiGenerateContent WebSocket URL from a Gemini REST base URL.
pub fn build_ws_url(base_url: &str) -> String {
    let base = if base_url.is_empty() {
        DEFAULT_BASE_URL
    } else {
        base_url
    };
    let (scheme, netloc, path) = match crate::open_links::urlparse::urlsplit(base) {
        Ok(p) => (p.scheme.clone(), p.netloc.clone(), p.path.clone()),
        Err(_) => (String::new(), String::new(), String::new()),
    };
    if (scheme == "ws" || scheme == "wss") && path.contains("BidiGenerateContent") {
        return base_url.to_string();
    }
    let ws_scheme = if scheme == "http" || scheme == "ws" {
        "ws"
    } else {
        "wss"
    };
    let host = if netloc.is_empty() {
        "generativelanguage.googleapis.com".to_string()
    } else {
        netloc
    };
    let segments: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    let version = match segments.first() {
        Some(v) if v.starts_with('v') => *v,
        _ => "v1beta",
    };
    format!("{ws_scheme}://{host}/ws/google.ai.generativelanguage.{version}.GenerativeService.BidiGenerateContent")
}

/// `_decode_ws_message(raw)`: the message as a dict; Err the Python's exception.
pub fn decode_ws_message(raw: &str) -> Result<PyDict, PyErr> {
    match pyjson::loads(raw).map_err(|e| PyErr::new(e.type_name(), e.to_string()))? {
        Py::Dict(d) => Ok(d),
        _ => Err(provider_error("Gemini Live sent a non-object WebSocket payload")),
    }
}

/// `ProviderError(text)` (its message scrubbed, as the Python's constructor does).
fn provider_error(text: &str) -> PyErr {
    PyErr::new("ProviderError", ProviderError::new(text).message())
}

/// Configuration for a Gemini Live API session.
#[derive(Debug, Clone, PartialEq)]
pub struct LiveSessionConfig {
    pub response_modalities: Vec<String>,
    pub output_audio_transcription: bool,
    pub input_audio_transcription: bool,
    pub audio_sample_rate: i64,
    pub max_fps: f64,
    /// Context window compression keeps audio+video sessions running past 2 min.
    pub enable_context_compression: bool,
    pub compression_trigger_tokens: Option<i64>,
    pub compression_target_tokens: Option<i64>,
    /// Session resumption carries state across ~10 min WebSocket rotations.
    pub enable_session_resumption: bool,
    /// Barge-in: START_OF_ACTIVITY_INTERRUPTS cancels generation when user speaks.
    pub activity_handling: String,
    pub disable_automatic_vad: bool,
    pub silence_duration_ms: Option<i64>,
    pub prefix_padding_ms: Option<i64>,
    pub turn_coverage: Option<String>,
    pub media_resolution: Option<String>,
    pub thinking_level: Option<String>,
    pub proactive_video: bool,
    pub max_reconnects: i64,
    pub recv_timeout_s: f64,
}

impl Default for LiveSessionConfig {
    fn default() -> LiveSessionConfig {
        LiveSessionConfig {
            response_modalities: vec!["AUDIO".into()],
            output_audio_transcription: true,
            input_audio_transcription: false,
            audio_sample_rate: DEFAULT_AUDIO_SAMPLE_RATE,
            max_fps: MAX_VIDEO_FPS,
            enable_context_compression: true,
            compression_trigger_tokens: None,
            compression_target_tokens: None,
            enable_session_resumption: true,
            activity_handling: "START_OF_ACTIVITY_INTERRUPTS".into(),
            disable_automatic_vad: false,
            silence_duration_ms: None,
            prefix_padding_ms: None,
            turn_coverage: None,
            media_resolution: None,
            thinking_level: None,
            proactive_video: false,
            max_reconnects: 3,
            recv_timeout_s: DEFAULT_RECV_TIMEOUT_S,
        }
    }
}

impl LiveSessionConfig {
    #[allow(clippy::manual_clamp)] // min(max(...)) as the Python's: a NaN max_fps goes where min/max send it
    pub fn clamped_min_frame_interval(&self) -> f64 {
        let fps = self.max_fps.max(0.05).min(MAX_VIDEO_FPS);
        1.0 / fps
    }
}

fn nonempty(v: &Option<String>) -> Option<&str> {
    v.as_deref().filter(|s| !s.is_empty())
}

/// Construct the initial `BidiGenerateContentSetup` client message.
pub fn build_setup_message(
    model: &str,
    cfg: &LiveSessionConfig,
    system_instruction: &str,
    tools: &[ToolSpec],
    max_tokens: Option<i64>,
    resumption_handle: Option<&str>,
) -> Py {
    let model_resource = if model.starts_with("models/") {
        model.to_string()
    } else {
        format!("models/{model}")
    };
    let mut gen_cfg = vec![(
        "responseModalities",
        Py::List(cfg.response_modalities.iter().map(|m| s(m)).collect()),
    )];
    if let Some(n) = max_tokens.filter(|n| *n > 0) {
        gen_cfg.push(("maxOutputTokens", Py::Int(n)));
    }
    if let Some(r) = nonempty(&cfg.media_resolution) {
        gen_cfg.push(("mediaResolution", s(r)));
    }
    if let Some(t) = nonempty(&cfg.thinking_level) {
        gen_cfg.push(("thinkingConfig", dict(vec![("thinkingLevel", s(t))])));
    }
    let mut setup = vec![("model", s(&model_resource)), ("generationConfig", dict(gen_cfg))];
    if !system_instruction.is_empty() {
        setup.push((
            "systemInstruction",
            dict(vec![(
                "parts",
                Py::List(vec![dict(vec![("text", s(system_instruction))])]),
            )]),
        ));
    }
    if !tools.is_empty() {
        // Deeper thinking on gemini-4-live (LOW/MEDIUM/HIGH) requires NON_BLOCKING declarations.
        let non_blocking = nonempty(&cfg.thinking_level)
            .is_some_and(|t| matches!(strip(t).to_uppercase().as_str(), "LOW" | "MEDIUM" | "HIGH"));
        let decls = tools
            .iter()
            .map(|t| {
                let mut d = vec![("name", s(&t.name)), ("description", s(&t.description))];
                let params = from_value(&t.parameters);
                if params.truthy() {
                    d.push(("parameters", params));
                }
                if non_blocking {
                    d.push(("behavior", s("NON_BLOCKING")));
                }
                dict(d)
            })
            .collect();
        setup.push((
            "tools",
            Py::List(vec![dict(vec![("functionDeclarations", Py::List(decls))])]),
        ));
    }
    if cfg.output_audio_transcription {
        setup.push(("outputAudioTranscription", dict(vec![])));
    }
    if cfg.input_audio_transcription {
        setup.push(("inputAudioTranscription", dict(vec![])));
    }
    // Realtime input & barge-in configuration.
    let mut rt_cfg = vec![("activityHandling", s(&cfg.activity_handling))];
    let mut aad = vec![];
    if cfg.disable_automatic_vad {
        aad.push(("disabled", Py::Bool(true)));
    }
    if let Some(ms) = cfg.silence_duration_ms {
        aad.push(("silenceDurationMs", Py::Int(ms)));
    }
    if let Some(ms) = cfg.prefix_padding_ms {
        aad.push(("prefixPaddingMs", Py::Int(ms)));
    }
    if !aad.is_empty() {
        rt_cfg.push(("automaticActivityDetection", dict(aad)));
    }
    if let Some(t) = nonempty(&cfg.turn_coverage) {
        rt_cfg.push(("turnCoverage", s(t)));
    }
    setup.push(("realtimeInputConfig", dict(rt_cfg)));
    if cfg.enable_context_compression {
        let mut sliding = vec![];
        if let Some(n) = cfg.compression_target_tokens {
            sliding.push(("targetTokens", s(&n.to_string())));
        }
        let mut comp = vec![("slidingWindow", dict(sliding))];
        if let Some(n) = cfg.compression_trigger_tokens {
            comp.push(("triggerTokens", s(&n.to_string())));
        }
        setup.push(("contextWindowCompression", dict(comp)));
    }
    if cfg.enable_session_resumption {
        let mut resumption = vec![];
        if let Some(h) = resumption_handle.filter(|h| !h.is_empty()) {
            resumption.push(("handle", s(h)));
        }
        setup.push(("sessionResumption", dict(resumption)));
    }
    if cfg.proactive_video {
        setup.push((
            "proactivity",
            dict(vec![
                ("proactiveAudio", Py::Bool(true)),
                ("proactiveVideo", Py::Bool(true)),
            ]),
        ));
    }
    dict(vec![("setup", dict(setup))])
}

/// Observable session state for resumption, GoAway, and barge-in tracking.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct LiveSessionState {
    pub resumption_handle: Option<String>,
    pub resumption_handle_at: Option<f64>,
    pub resumable: bool,
    pub go_away_received: bool,
    pub go_away_time_left: Option<String>,
    pub reconnect_count: i64,
    pub interrupted_count: i64,
    pub frames_sent: i64,
    pub frames_dropped_rate_limit: i64,
    pub audio_bytes_sent: i64,
    pub cancelled_tool_ids: Vec<String>,
}

impl LiveSessionState {
    pub fn valid_handle(&self, now: f64) -> Option<String> {
        let handle = self.resumption_handle.as_deref().filter(|h| !h.is_empty())?;
        let at = self.resumption_handle_at?;
        if now - at >= RESUMPTION_HANDLE_TTL_S {
            return None;
        }
        Some(handle.to_string())
    }

    /// `dataclasses.asdict(state)`
    pub fn to_value(&self) -> Value {
        serde_json::json!({
            "resumption_handle": self.resumption_handle, "resumption_handle_at": self.resumption_handle_at,
            "resumable": self.resumable, "go_away_received": self.go_away_received,
            "go_away_time_left": self.go_away_time_left, "reconnect_count": self.reconnect_count,
            "interrupted_count": self.interrupted_count, "frames_sent": self.frames_sent,
            "frames_dropped_rate_limit": self.frames_dropped_rate_limit, "audio_bytes_sent": self.audio_bytes_sent,
            "cancelled_tool_ids": self.cancelled_tool_ids,
        })
    }
}

pub type Clock = Arc<dyn Fn() -> f64 + Send + Sync>;
/// `asyncio.sleep(seconds)`
pub type Sleep = Arc<dyn Fn(f64) -> BoxFut<'static, ()> + Send + Sync>;
pub type OnAudio = Arc<dyn Fn(&[u8]) + Send + Sync>;
pub type OnText = Arc<dyn Fn(&str) + Send + Sync>;
pub type OnInterrupt = Arc<dyn Fn() + Send + Sync>;

/// `time.monotonic`
pub fn monotonic_clock() -> Clock {
    Arc::new(crate::clock::monotonic)
}

/// `asyncio.sleep`
pub fn tokio_sleep() -> Sleep {
    Arc::new(|s| Box::pin(tokio::time::sleep(Duration::from_secs_f64(s.max(0.0)))))
}

/// The socket opener a session uses when it has none of its own: the app's, else this crate's.
pub fn default_connector() -> WsConnector {
    crate::live::openai::ws_connector().unwrap_or_else(crate::live::ws::connector)
}

/// What `GeminiLiveSession(...)` takes beyond the model and key.
#[derive(Clone)]
pub struct SessionOptions {
    pub base_url: String,
    pub config: LiveSessionConfig,
    pub system_instruction: String,
    pub tools: Vec<ToolSpec>,
    pub max_tokens: Option<i64>,
    /// Shared with a provider that keeps resumption across turns.
    pub state: Option<Arc<Mutex<LiveSessionState>>>,
    pub on_audio: Option<OnAudio>,
    pub on_input_transcription: Option<OnText>,
    pub on_interrupt: Option<OnInterrupt>,
    pub clock: Clock,
    pub sleep: Sleep,
    pub connector: Option<WsConnector>,
}

impl Default for SessionOptions {
    fn default() -> SessionOptions {
        SessionOptions {
            base_url: DEFAULT_BASE_URL.into(),
            config: LiveSessionConfig::default(),
            system_instruction: String::new(),
            tools: Vec::new(),
            max_tokens: None,
            state: None,
            on_audio: None,
            on_input_transcription: None,
            on_interrupt: None,
            clock: monotonic_clock(),
            sleep: tokio_sleep(),
            connector: None,
        }
    }
}

/// `asyncio.Event`
#[derive(Default)]
struct Event {
    set: AtomicBool,
    notify: tokio::sync::Notify,
}

impl Event {
    fn set(&self) {
        self.set.store(true, Ordering::SeqCst);
        self.notify.notify_waiters();
    }

    fn clear(&self) {
        self.set.store(false, Ordering::SeqCst);
    }

    fn is_set(&self) -> bool {
        self.set.load(Ordering::SeqCst)
    }

    async fn wait(&self) {
        loop {
            let n = self.notify.notified();
            if self.is_set() {
                return;
            }
            n.await;
        }
    }
}

/// Managed persistent Gemini Live WebSocket session with 1 fps cap, barge-in cancel, context compression, and
/// automatic session resumption.
pub struct GeminiLiveSession {
    pub model: String,
    key: String,
    pub base_url: String,
    pub config: LiveSessionConfig,
    pub system_instruction: String,
    pub tools: Vec<ToolSpec>,
    pub max_tokens: Option<i64>,
    pub state: Arc<Mutex<LiveSessionState>>,
    on_audio: Option<OnAudio>,
    on_input_transcription: Option<OnText>,
    on_interrupt: Option<OnInterrupt>,
    clock: Clock,
    sleep: Sleep,
    connector: Option<WsConnector>,
    ws: Mutex<Option<Arc<dyn WsConnection>>>,
    send_lock: tokio::sync::Mutex<()>,
    last_frame_at: Mutex<Option<f64>>,
    cancel_event: Event,
    closed: AtomicBool,
    last_send_at: Mutex<Option<f64>>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// `a or b` of two dict lookups.
fn either<'a>(d: &'a PyDict, a: &str, b: &str) -> Option<&'a Py> {
    match d.get(a) {
        Some(v) if v.truthy() => Some(v),
        _ => d.get(b),
    }
}

fn status_of(err: &Py) -> Result<String, PyErr> {
    let Py::Dict(e) = err else {
        return Err(PyErr::no_attribute(err, "get"));
    };
    let pick = match e.get("status") {
        Some(v) if v.truthy() => v.clone(),
        _ => match e.get("code") {
            Some(v) if v.truthy() => v.clone(),
            _ => Py::Str("unknown".into()),
        },
    };
    Ok(py_str(&pick))
}

impl GeminiLiveSession {
    pub fn new(model: &str, api_key: &str, opts: SessionOptions) -> GeminiLiveSession {
        let base = if opts.base_url.is_empty() {
            DEFAULT_BASE_URL
        } else {
            &opts.base_url
        };
        GeminiLiveSession {
            model: model.strip_prefix("models/").unwrap_or(model).to_string(),
            key: api_key.to_string(),
            base_url: base.trim_end_matches('/').to_string(),
            config: opts.config,
            system_instruction: opts.system_instruction,
            tools: opts.tools,
            max_tokens: opts.max_tokens,
            state: opts.state.unwrap_or_default(),
            on_audio: opts.on_audio,
            on_input_transcription: opts.on_input_transcription,
            on_interrupt: opts.on_interrupt,
            clock: opts.clock,
            sleep: opts.sleep,
            connector: opts.connector,
            ws: Mutex::new(None),
            send_lock: tokio::sync::Mutex::new(()),
            last_frame_at: Mutex::new(None),
            cancel_event: Event::default(),
            closed: AtomicBool::new(false),
            last_send_at: Mutex::new(None),
        }
    }

    pub fn state(&self) -> MutexGuard<'_, LiveSessionState> {
        lock(&self.state)
    }

    pub fn now(&self) -> f64 {
        (self.clock)()
    }

    pub fn last_send_at(&self) -> Option<f64> {
        *lock(&self.last_send_at)
    }

    /// Whether a socket is open (`session._ws is not None`).
    pub fn connected(&self) -> bool {
        lock(&self.ws).is_some()
    }

    fn ws(&self) -> Option<Arc<dyn WsConnection>> {
        lock(&self.ws).clone()
    }

    fn valid_handle(&self) -> Option<String> {
        let now = self.now();
        self.state().valid_handle(now)
    }

    /// Open the WebSocket, send `setup`, and wait for `setupComplete`.
    pub async fn connect(&self, timing: Option<&TimingCell>) -> Result<(), PyErr> {
        self.closed.store(false, Ordering::SeqCst);
        let url = build_ws_url(&self.base_url);
        let proxy = crate::config::ws_proxy(&url).map_err(|e| PyErr::new("ValueError", e))?;
        let request = WsRequest {
            url,
            headers: vec![("x-goog-api-key".into(), self.key.clone())],
            max_size: MAX_MESSAGE,
            proxy,
        };
        let connector = self.connector.clone().unwrap_or_else(default_connector);
        let ws = connector(request).await?;
        *lock(&self.ws) = Some(ws);
        let r = async {
            if let Some(t) = timing {
                t.mark_headers();
            }
            let handle = self.valid_handle();
            let setup = build_setup_message(
                &self.model,
                &self.config,
                &self.system_instruction,
                &self.tools,
                self.max_tokens,
                handle.as_deref(),
            );
            self.send_json(&setup).await?;
            self.await_setup_complete().await
        }
        .await;
        if r.is_err() {
            // A socket that never finished setup is closed, not left in self._ws.
            self.close().await;
        }
        r
    }

    fn ws_closed_error(&self, code: u16, reason: &str) -> PyErr {
        let reason = crate::redact::redact(strip(reason), &[&self.key]);
        let detail = if reason.is_empty() {
            format!("code={code}")
        } else {
            format!("code={code}, reason={reason}")
        };
        provider_error(&format!("Gemini Live WebSocket closed ({detail})"))
    }

    async fn await_setup_complete(&self) -> Result<(), PyErr> {
        let deadline = self.now() + self.config.recv_timeout_s;
        loop {
            let remaining = deadline - self.now();
            if remaining <= 0.0 {
                return Err(provider_error("Gemini Live setup timed out"));
            }
            let ws = self
                .ws()
                .ok_or_else(|| PyErr::new("AttributeError", "'NoneType' object has no attribute 'recv'"))?;
            let raw = match tokio::time::timeout(Duration::from_secs_f64(remaining), ws.recv()).await {
                Err(_) => return Err(provider_error("Gemini Live setup timed out")),
                Ok(Err(WsError::Closed(code, reason))) => return Err(self.ws_closed_error(code, &reason)),
                Ok(Err(WsError::Other(e))) => return Err(e),
                Ok(Ok(raw)) => raw,
            };
            let msg = decode_ws_message(&raw)?;
            self.handle_control_fields(&msg);
            if let Some(err) = msg.get("error") {
                let status = status_of(err)?;
                return Err(provider_error(&format!(
                    "Gemini Live setup error: {}",
                    crate::redact::redact(&status, &[&self.key])
                )));
            }
            if msg.contains_key("setupComplete") || msg.contains_key("setup_complete") {
                return Ok(());
            }
        }
    }

    pub async fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        let ws = lock(&self.ws).take();
        if let Some(ws) = ws {
            let _ = ws.close().await;
        }
    }

    /// Reconnect using the latest valid session resumption handle.
    pub async fn reconnect(&self, timing: Option<&TimingCell>) -> Result<bool, PyErr> {
        if !self.config.enable_session_resumption {
            return Ok(false);
        }
        if self.state().reconnect_count >= self.config.max_reconnects {
            return Ok(false);
        }
        if self.valid_handle().is_none() {
            return Ok(false);
        }
        self.close().await;
        {
            let mut st = self.state();
            st.reconnect_count += 1;
            st.go_away_received = false;
        }
        self.connect(timing).await?;
        Ok(true)
    }

    async fn send_json(&self, payload: &Py) -> Result<(), PyErr> {
        if self.ws().is_none() && !self.closed.load(Ordering::SeqCst) {
            // A socket rotation (goAway or drop) is in progress: wait for it.
            for _ in 0..50 {
                (self.sleep)(0.1).await;
                if self.ws().is_some() || self.closed.load(Ordering::SeqCst) {
                    break;
                }
            }
        }
        let Some(ws) = self.ws() else {
            return Err(provider_error("Gemini Live WebSocket is not connected"));
        };
        {
            let _g = self.send_lock.lock().await;
            ws.send(dumps(payload)).await?;
        }
        *lock(&self.last_send_at) = Some(self.now());
        Ok(())
    }

    /// Answer `toolCall.functionCalls` (each: id, name, response).
    pub async fn send_tool_response(&self, responses: &[Value]) -> Result<(), PyErr> {
        let list = Py::List(responses.iter().map(from_value).collect());
        self.send_json(&dict(vec![("toolResponse", dict(vec![("functionResponses", list)]))]))
            .await
    }

    /// Next server message for an always-on session (no turn boundaries). Reconnects with the saved resumption handle
    /// when the socket drops, and rotates proactively after `goAway` so the 10-minute socket cap never ends the
    /// session.
    pub async fn recv_message(&self) -> Result<PyDict, PyErr> {
        loop {
            let go_away = self.state().go_away_received;
            if go_away && self.valid_handle().is_some() && !self.rotate().await {
                return Err(provider_error("Gemini Live WebSocket rotation failed"));
            }
            let Some(ws) = self.ws() else {
                return Err(provider_error("Gemini Live WebSocket is not connected"));
            };
            let raw = match ws.recv().await {
                Ok(raw) => raw,
                Err(WsError::Closed(code, reason)) => {
                    if !self.closed.load(Ordering::SeqCst) && self.valid_handle().is_some() && self.rotate().await {
                        continue;
                    }
                    return Err(self.ws_closed_error(code, &reason));
                }
                Err(WsError::Other(e)) => return Err(e),
            };
            let msg = decode_ws_message(&raw)?;
            self.handle_control_fields(&msg);
            return Ok(msg);
        }
    }

    /// Open a new socket with the resumption handle (no reconnect budget).
    async fn rotate(&self) -> bool {
        let ws = lock(&self.ws).take();
        if let Some(ws) = ws {
            let _ = ws.close().await;
        }
        {
            let mut st = self.state();
            st.reconnect_count += 1;
            st.go_away_received = false;
        }
        Box::pin(self.connect(None)).await.is_ok()
    }

    /// Send one raw 16-bit little-endian mono PCM audio chunk.
    pub async fn send_audio(&self, pcm_chunk: &[u8], sample_rate: Option<i64>) -> Result<(), PyErr> {
        if pcm_chunk.is_empty() {
            return Ok(());
        }
        let rate = sample_rate.filter(|r| *r != 0).unwrap_or(self.config.audio_sample_rate);
        self.state().audio_bytes_sent += pcm_chunk.len() as i64;
        let audio = dict(vec![
            ("mimeType", s(&format!("audio/pcm;rate={rate}"))),
            ("data", s(&b64encode(pcm_chunk))),
        ]);
        self.send_json(&dict(vec![("realtimeInput", dict(vec![("audio", audio)]))]))
            .await
    }

    /// Flush cached server audio at end of utterance or mic pause.
    pub async fn send_audio_end(&self) -> Result<(), PyErr> {
        self.send_json(&dict(vec![(
            "realtimeInput",
            dict(vec![("audioStreamEnd", Py::Bool(true))]),
        )]))
        .await
    }

    /// Send a JPEG screen frame, enforcing Gemini Live's <= 1 fps cap: true if sent, false if dropped by the cap.
    /// With `wait`, sleeps until the next slot instead of dropping.
    pub async fn send_frame(&self, frame: &Frame, wait: bool) -> Result<bool, PyErr> {
        let min_interval = self.config.clamped_min_frame_interval();
        let mut now = self.now();
        let last = *lock(&self.last_frame_at);
        if let Some(last) = last {
            let elapsed = now - last;
            if elapsed < min_interval {
                if !wait {
                    self.state().frames_dropped_rate_limit += 1;
                    return Ok(false);
                }
                (self.sleep)(min_interval - elapsed).await;
                now = self.now();
            }
        }
        *lock(&self.last_frame_at) = Some(now);
        self.state().frames_sent += 1;
        let video = dict(vec![("mimeType", s(frame.mime())), ("data", s(&frame.b64()))]);
        self.send_json(&dict(vec![("realtimeInput", dict(vec![("video", video)]))]))
            .await?;
        Ok(true)
    }

    /// Send realtime text input.
    pub async fn send_text(&self, text: &str) -> Result<(), PyErr> {
        if text.is_empty() {
            return Ok(());
        }
        self.send_json(&dict(vec![("realtimeInput", dict(vec![("text", s(text))]))]))
            .await
    }

    /// Send structured conversation turns via `clientContent`.
    pub async fn send_client_content(&self, messages: &[Message], turn_complete: bool) -> Result<(), PyErr> {
        let turns: Vec<Py> = messages
            .iter()
            .filter(|m| m.role != "system")
            .map(|m| {
                let role = if m.role == "assistant" { "model" } else { "user" };
                dict(vec![
                    ("role", s(role)),
                    ("parts", Py::List(vec![dict(vec![("text", s(&m.content))])])),
                ])
            })
            .collect();
        if turns.is_empty() && !turn_complete {
            return Ok(());
        }
        self.send_json(&dict(vec![(
            "clientContent",
            dict(vec![
                ("turns", Py::List(turns)),
                ("turnComplete", Py::Bool(turn_complete)),
            ]),
        )]))
        .await
    }

    /// Barge-in cancel: stop yielding the active turn and interrupt server generation.
    pub async fn cancel(&self) {
        self.cancel_event.set();
        if let Some(f) = &self.on_interrupt {
            f();
        }
        if self.ws().is_some() && !self.closed.load(Ordering::SeqCst) {
            let msg = if self.config.disable_automatic_vad {
                dict(vec![("realtimeInput", dict(vec![("activityStart", dict(vec![]))]))])
            } else {
                // Per BidiGenerateContentClientContent docs, a clientContent message interrupts any in-flight model
                // generation.
                dict(vec![(
                    "clientContent",
                    dict(vec![("turns", Py::List(vec![])), ("turnComplete", Py::Bool(false))]),
                )])
            };
            let _ = self.send_json(&msg).await;
        }
    }

    pub fn reset_cancel(&self) {
        self.cancel_event.clear();
    }

    fn handle_control_fields(&self, msg: &PyDict) {
        let now = self.now();
        let mut st = self.state();
        if let Some(Py::Dict(update)) = either(msg, "sessionResumptionUpdate", "session_resumption_update") {
            st.resumable = update.get("resumable").is_some_and(Py::truthy);
            if let Some(Py::Str(h)) = either(update, "newHandle", "new_handle")
                && !h.is_empty()
            {
                st.resumption_handle = Some(h.clone());
                st.resumption_handle_at = Some(now);
            }
        }
        if let Some(Py::Dict(go_away)) = either(msg, "goAway", "go_away") {
            st.go_away_received = true;
            if let Some(tl) = either(go_away, "timeLeft", "time_left").filter(|v| !matches!(v, Py::None)) {
                st.go_away_time_left = Some(py_str(tl));
            }
        }
        if let Some(Py::Dict(cancel)) = either(msg, "toolCallCancellation", "tool_call_cancellation")
            && let Some(Py::List(ids)) = cancel.get("ids")
        {
            st.cancelled_tool_ids.extend(ids.iter().map(py_str));
        }
    }

    /// Yield text deltas for the active model turn until complete or cancelled. Automatically reconnects with the
    /// saved session resumption handle if the server rotates the WebSocket (`goAway` or connection drop).
    pub fn receive_turn<'a>(
        &'a self,
        timing: Option<&'a TimingCell>,
    ) -> std::pin::Pin<Box<dyn futures_util::Stream<Item = Result<String, PyErr>> + Send + 'a>> {
        Box::pin(generator(move |co: Co<Result<String, PyErr>>| async move {
            if let Err(e) = self.turn_body(timing, &co).await {
                co.yield_(Err(e)).await;
            }
        }))
    }

    async fn turn_body(&self, timing: Option<&TimingCell>, co: &Co<Result<String, PyErr>>) -> Result<(), PyErr> {
        self.cancel_event.clear();
        loop {
            if self.cancel_event.is_set() {
                return Ok(());
            }
            let ws = self
                .ws()
                .ok_or_else(|| PyErr::new("AttributeError", "'NoneType' object has no attribute 'recv'"))?;
            let timeout = Duration::from_secs_f64(self.config.recv_timeout_s.max(0.0));
            let got = tokio::select! {
                biased;
                r = tokio::time::timeout(timeout, ws.recv()) => Some(r),
                _ = self.cancel_event.wait() => None,
            };
            let raw = match got {
                None => return Ok(()),
                Some(Err(_)) => return Err(provider_error("Gemini Live receive timed out")),
                Some(Ok(Err(WsError::Closed(code, reason)))) => {
                    if Box::pin(self.reconnect(timing)).await? {
                        continue;
                    }
                    return Err(self.ws_closed_error(code, &reason));
                }
                Some(Ok(Err(WsError::Other(e)))) => return Err(e),
                Some(Ok(Ok(raw))) => raw,
            };
            let msg = decode_ws_message(&raw)?;
            self.handle_control_fields(&msg);
            if let Some(err) = msg.get("error") {
                return Err(provider_error(&format!("Gemini Live error: {}", status_of(err)?)));
            }
            if let (Some(Py::Dict(usage)), Some(t)) = (either(&msg, "usageMetadata", "usage_metadata"), timing) {
                let int = |v: Option<&Py>| match v {
                    Some(Py::Int(i)) => Some(*i),
                    Some(Py::Float(f)) => Some(*f as i64),
                    _ => None,
                };
                if let Some(v) = usage.get("promptTokenCount").filter(|v| !matches!(v, Py::None)) {
                    t.lock().input_tokens = int(Some(v));
                }
                if let Some(v) = usage.get("responseTokenCount").filter(|v| !matches!(v, Py::None)) {
                    t.lock().output_tokens = int(Some(v));
                }
            }
            let Some(Py::Dict(sc)) = either(&msg, "serverContent", "server_content") else {
                // Reconnect proactively on GoAway if we are between turns and have a handle.
                let (go_away, resumable) = {
                    let st = self.state();
                    (st.go_away_received, st.resumable)
                };
                if go_away && resumable && self.valid_handle().is_some() && Box::pin(self.reconnect(timing)).await? {
                    continue;
                }
                continue;
            };
            if let Some(Py::Dict(tx)) = either(sc, "inputTranscription", "input_transcription")
                && let Some(Py::Str(text)) = tx.get("text")
                && !text.is_empty()
                && let Some(f) = &self.on_input_transcription
            {
                f(text);
            }
            if sc.get("interrupted").is_some_and(Py::truthy) {
                self.state().interrupted_count += 1;
                if let Some(f) = &self.on_interrupt {
                    f();
                }
                // Generation was cancelled by barge-in; stop yielding the interrupted turn.
                return Ok(());
            }
            if let Some(Py::Dict(turn)) = either(sc, "modelTurn", "model_turn") {
                let parts: Vec<Py> = match turn.get("parts") {
                    None => vec![],
                    Some(Py::List(l)) => l.clone(),
                    Some(Py::Str(_)) | Some(Py::Dict(_)) => vec![],
                    Some(other) => {
                        return Err(PyErr::new(
                            "TypeError",
                            format!("'{}' object is not iterable", other.type_name()),
                        ));
                    }
                };
                for part in &parts {
                    let Py::Dict(part) = part else {
                        continue;
                    };
                    if part.get("thought").is_some_and(Py::truthy) {
                        continue;
                    }
                    if let Some(Py::Dict(inline)) = either(part, "inlineData", "inline_data")
                        && let Some(f) = &self.on_audio
                        && let Some(data @ Py::Str(b)) = inline.get("data")
                        && !b.is_empty()
                    {
                        f(&b64decode(data)?);
                    }
                    if let Some(Py::Str(text)) = part.get("text")
                        && !text.is_empty()
                    {
                        if let Some(t) = timing {
                            t.mark_token();
                        }
                        co.yield_(Ok(text.clone())).await;
                    }
                }
            }
            if let Some(Py::Dict(out)) = either(sc, "outputTranscription", "output_transcription")
                && let Some(Py::Str(text)) = out.get("text")
                && !text.is_empty()
            {
                if let Some(t) = timing {
                    t.mark_token();
                }
                co.yield_(Ok(text.clone())).await;
            }
            let turn_complete = either(sc, "turnComplete", "turn_complete").is_some_and(Py::truthy);
            let in_progress = matches!(
                either(sc, "interactionStatus", "interaction_status"),
                Some(Py::Str(s)) if s == "IN_PROGRESS"
            );
            if turn_complete && !in_progress {
                if let Some(t) = timing {
                    t.mark_done();
                }
                return Ok(());
            }
        }
    }
}

impl crate::live::gemini::GeminiSession for GeminiLiveSession {
    fn connect(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(GeminiLiveSession::connect(self, None))
    }

    fn reconnect_count(&self) -> i64 {
        self.state().reconnect_count
    }

    fn last_send_at(&self) -> Option<f64> {
        GeminiLiveSession::last_send_at(self)
    }

    fn clock(&self) -> f64 {
        self.now()
    }

    fn send_audio<'a>(&'a self, pcm: &'a [u8], sample_rate: i64) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(GeminiLiveSession::send_audio(self, pcm, Some(sample_rate)))
    }

    fn send_frame<'a>(&'a self, frame: &'a Frame, wait: bool) -> BoxFut<'a, Result<bool, PyErr>> {
        Box::pin(GeminiLiveSession::send_frame(self, frame, wait))
    }

    fn send_text<'a>(&'a self, text: &'a str) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(GeminiLiveSession::send_text(self, text))
    }

    fn send_tool_response<'a>(&'a self, responses: &'a [Value]) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(GeminiLiveSession::send_tool_response(self, responses))
    }

    fn recv_message(&self) -> BoxFut<'_, Result<Py, PyErr>> {
        Box::pin(async move { GeminiLiveSession::recv_message(self).await.map(Py::Dict) })
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async move {
            GeminiLiveSession::close(self).await;
            Ok(())
        })
    }
}

/// How `live::gemini::GeminiLiveBackend` makes its session when the app sets no factory: a [`GeminiLiveSession`]
/// with the backend's options.
pub fn session_factory() -> crate::live::gemini::GeminiSessionFactory {
    Arc::new(|p: crate::live::gemini::GeminiSessionParams| {
        let config = LiveSessionConfig {
            input_audio_transcription: p.config.input_audio_transcription,
            silence_duration_ms: p.config.silence_duration_ms,
            proactive_video: p.config.proactive_video,
            thinking_level: p.config.thinking_level.clone(),
            media_resolution: p.config.media_resolution.clone(),
            max_reconnects: p.config.max_reconnects,
            ..LiveSessionConfig::default()
        };
        let opts = SessionOptions {
            base_url: p.base_url,
            config,
            system_instruction: p.system_instruction,
            tools: p.tools,
            ..SessionOptions::default()
        };
        Arc::new(GeminiLiveSession::new(&p.model, &p.api_key, opts)) as Arc<dyn crate::live::gemini::GeminiSession>
    })
}

// --------------------------------------------------------------------------------------------------- the provider

/// What `stream()` takes beyond the Provider protocol: mic audio, live frames, and whether planner images wait for
/// their 1 fps slot (None: when neither audio nor frames is given).
#[derive(Default)]
pub struct LiveInputs {
    pub audio: Option<futures_util::stream::BoxStream<'static, Vec<u8>>>,
    pub frames: Option<futures_util::stream::BoxStream<'static, Frame>>,
    pub pace_images: Option<bool>,
}

/// `Provider` adapter for the Gemini Live API (WebSocket).
pub struct GeminiLiveProvider {
    pub model: String,
    pub name: String,
    key: Option<String>,
    pub base_url: String,
    pub config: LiveSessionConfig,
    pub persist_resumption: bool,
    pub on_audio: Option<OnAudio>,
    pub on_input_transcription: Option<OnText>,
    pub on_interrupt: Option<OnInterrupt>,
    pub clock: Clock,
    pub sleep: Sleep,
    pub connector: Option<WsConnector>,
    pub state: Arc<Mutex<LiveSessionState>>,
    pub timing_cell: Arc<TimingCell>,
    active: Mutex<Option<Arc<GeminiLiveSession>>>,
}

impl GeminiLiveProvider {
    /// Whether it has a key (never the key itself).
    pub fn has_key(&self) -> bool {
        self.key.as_deref().is_some_and(|k| !k.is_empty())
    }

    pub fn new(model: &str, api_key: Option<&str>, base_url: &str) -> GeminiLiveProvider {
        let model = if model.is_empty() { DEFAULT_MODEL } else { model };
        let model = model.strip_prefix("models/").unwrap_or(model).to_string();
        let base = if base_url.is_empty() {
            DEFAULT_BASE_URL
        } else {
            base_url
        };
        GeminiLiveProvider {
            name: format!("gemini-live:{model}"),
            model,
            key: api_key.filter(|k| !k.is_empty()).map(str::to_string),
            base_url: base.trim_end_matches('/').to_string(),
            config: LiveSessionConfig::default(),
            persist_resumption: true,
            on_audio: None,
            on_input_transcription: None,
            on_interrupt: None,
            clock: monotonic_clock(),
            sleep: tokio_sleep(),
            connector: None,
            state: Arc::new(Mutex::new(LiveSessionState::default())),
            timing_cell: Arc::new(TimingCell::new()),
            active: Mutex::new(None),
        }
    }

    /// Create a persistent `GeminiLiveSession`.
    pub fn open_session(
        &self,
        system_instruction: &str,
        tools: &[ToolSpec],
        max_tokens: Option<i64>,
    ) -> Result<Arc<GeminiLiveSession>, PyErr> {
        let Some(key) = self.key.as_deref() else {
            return Err(provider_error("no Gemini API key (set GEMINI_API_KEY)"));
        };
        let state = if self.persist_resumption {
            self.state.clone()
        } else {
            Arc::new(Mutex::new(LiveSessionState::default()))
        };
        let opts = SessionOptions {
            base_url: self.base_url.clone(),
            config: self.config.clone(),
            system_instruction: system_instruction.to_string(),
            tools: tools.to_vec(),
            max_tokens,
            state: Some(state),
            on_audio: self.on_audio.clone(),
            on_input_transcription: self.on_input_transcription.clone(),
            on_interrupt: self.on_interrupt.clone(),
            clock: self.clock.clone(),
            sleep: self.sleep.clone(),
            connector: self.connector.clone(),
        };
        Ok(Arc::new(GeminiLiveSession::new(&self.model, key, opts)))
    }

    /// Cancel the currently active `stream()` turn (barge-in).
    pub async fn cancel(&self) {
        let s = lock(&self.active).clone();
        if let Some(s) = s {
            s.cancel().await;
        }
    }

    /// Run one Live turn: send screen frames (<= 1 fps), messages, and optional mic PCM audio chunks, yielding text
    /// deltas as soon as they arrive.
    pub fn stream_live<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        tools: &'a [ToolSpec],
        max_tokens: i64,
        inputs: LiveInputs,
    ) -> TextStream<'a> {
        Box::pin(generator(move |co: Co<Result<StreamChunk, StreamError>>| async move {
            if let Err(e) = self.stream_body(messages, images, tools, max_tokens, inputs, &co).await {
                let err = if e.type_name == "ProviderError" {
                    StreamError::provider(&e.message)
                } else {
                    StreamError::Python {
                        type_name: e.type_name,
                        message: e.message,
                    }
                };
                co.yield_(Err(err)).await;
            }
        }))
    }

    async fn stream_body(
        &self,
        messages: &[Message],
        images: &[Frame],
        tools: &[ToolSpec],
        max_tokens: i64,
        inputs: LiveInputs,
        co: &Co<Result<StreamChunk, StreamError>>,
    ) -> Result<(), PyErr> {
        if self.key.is_none() {
            return Err(provider_error("no Gemini API key (set GEMINI_API_KEY)"));
        }
        self.timing_cell.reset();
        let system_instruction = messages
            .iter()
            .filter(|m| m.role == "system" && !m.content.is_empty())
            .map(|m| m.content.clone())
            .collect::<Vec<_>>()
            .join("\n\n");
        let non_system: Vec<Message> = messages.iter().filter(|m| m.role != "system").cloned().collect();
        let session = self.open_session(&system_instruction, tools, Some(max_tokens))?;
        *lock(&self.active) = Some(session.clone());
        let mut frame_task: Option<tokio::task::JoinHandle<()>> = None;
        let LiveInputs {
            audio,
            frames,
            pace_images,
        } = inputs;
        let result: Result<(), PyErr> = async {
            session.connect(Some(&self.timing_cell)).await?;
            // Planner prompts reference images by position. Wait for each slot unless that would delay live audio or
            // video.
            let pace = pace_images.unwrap_or(audio.is_none() && frames.is_none());
            for frame in images {
                session.send_frame(frame, pace).await?;
            }
            // Stream concurrent live screen frames if caller supplied a stream.
            if let Some(mut frames) = frames {
                let s = session.clone();
                frame_task = Some(tokio::spawn(async move {
                    while let Some(f) = frames.next().await {
                        if s.send_frame(&f, false).await.is_err() {
                            return;
                        }
                    }
                }));
                tokio::task::yield_now().await;
            }
            // Stream mic PCM audio chunks if provided.
            if let Some(mut audio) = audio {
                if !non_system.is_empty() {
                    session.send_client_content(&non_system, false).await?;
                }
                let mut sent_audio = false;
                while let Some(chunk) = audio.next().await {
                    if !chunk.is_empty() {
                        sent_audio = true;
                        session.send_audio(&chunk, None).await?;
                    }
                }
                if sent_audio {
                    session.send_audio_end().await?;
                } else if !non_system.is_empty() {
                    session.send_client_content(&[], true).await?;
                }
            } else if !non_system.is_empty() {
                session.send_client_content(&non_system, true).await?;
            } else {
                session
                    .send_text("Describe what is on screen and suggest the next step.")
                    .await?;
            }
            let mut turn = session.receive_turn(Some(&self.timing_cell));
            while let Some(delta) = turn.next().await {
                co.yield_(Ok(StreamChunk::Text(delta?))).await;
            }
            Ok(())
        }
        .await;
        if let Some(t) = frame_task {
            t.abort();
            let _ = t.await;
        }
        *lock(&self.active) = None;
        session.close().await;
        result
    }
}

impl Provider for GeminiLiveProvider {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        true
    }

    /// Gemini models point on a 0-1000 grid.
    fn coordinate_space(&self) -> Option<String> {
        Some(crate::commands::NORM1000.to_string())
    }

    fn timing(&self) -> Option<StreamTiming> {
        Some(self.timing_cell.get())
    }

    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        self.stream_live(messages, images, tools, max_tokens, LiveInputs::default())
    }
}

/// `create(model, config)`
pub fn create(model: &str, config: &crate::config::Config) -> Result<GeminiLiveProvider, String> {
    let key = super::base::api_key(config, "gemini");
    let base = config.base_url("gemini")?;
    Ok(GeminiLiveProvider::new(model, key.as_deref(), &base))
}
