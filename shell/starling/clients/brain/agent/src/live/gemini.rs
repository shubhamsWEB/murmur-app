//! Port of src/starling/live/gemini.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Gemini Live backend for the always-on session (default: gemini-4-live).
//!
//! Audio and video go in through `realtimeInput`, function calls come back as `toolCall` and are answered with
//! `toolResponse`. Built on `providers.gemini_live.GeminiLiveSession`, which handles the 1 fps video cap, context
//! window compression (past the 2-minute audio+video cap) and session resumption (past the 10-minute socket cap and
//! the 120 s idle close).
//!
//! The session is the [`GeminiSession`] trait: the calls this backend makes on `GeminiLiveSession`. By default it is
//! [`crate::providers::gemini_live::GeminiLiveSession`]; [`set_session_factory`] (or the backend's `factory`) puts
//! another in its place (tests, an app's own transport).

use std::sync::{Arc, Mutex, RwLock};

use serde_json::{Value, json};

use super::base::{BoxFut, Frame, LiveBackend, LiveEvent, LiveEvents, PyErr, ToolSpec, Usage, resample_pcm16};
use super::openai::{b64decode, get, int_of, or, text_of};
use crate::providers::base::{Co, generator};
use crate::providers::pyjson::{Py, PyDict, py_str, to_value};

pub const DEFAULT_BASE_URL: &str = "https://generativelanguage.googleapis.com/v1beta";

/// `usageMetadata` -> Usage. Each turn bills the whole context window.
pub fn usage_from(meta: &Py) -> Result<Usage, PyErr> {
    let mut u = Usage::default();
    let none = Py::List(Vec::new());
    let zero = Py::Int(0);
    for d in iter_items(or(get(meta, "promptTokensDetails")?, &none))? {
        let n = int_of(or(get(d, "tokenCount")?, &zero))?;
        match get(d, "modality")? {
            Some(Py::Str(m)) if m == "AUDIO" => u.in_audio += n,
            Some(Py::Str(m)) if m == "IMAGE" || m == "VIDEO" => u.in_image += n,
            _ => u.in_text += n,
        }
    }
    if !get(meta, "promptTokensDetails")?.is_some_and(Py::truthy) {
        u.in_text += int_of(or(get(meta, "promptTokenCount")?, &zero))?;
    }
    for d in iter_items(or(get(meta, "responseTokensDetails")?, &none))? {
        let n = int_of(or(get(d, "tokenCount")?, &zero))?;
        match get(d, "modality")? {
            Some(Py::Str(m)) if m == "AUDIO" => u.out_audio += n,
            _ => u.out_text += n,
        }
    }
    if !get(meta, "responseTokensDetails")?.is_some_and(Py::truthy) {
        u.out_text += int_of(or(get(meta, "responseTokenCount")?, &zero))?;
    }
    u.out_text += int_of(or(get(meta, "thoughtsTokenCount")?, &zero))?;
    Ok(u)
}

/// `for x in v`: a list's items, a str's characters, a dict's keys; TypeError for a number.
fn iter_items(v: &Py) -> Result<Vec<&Py>, PyErr> {
    match v {
        Py::List(l) => Ok(l.iter().collect()),
        Py::Str(_) | Py::Dict(_) => {
            // Iterating yields str items; their `.get` raises.
            Err(PyErr::new("AttributeError", "'str' object has no attribute 'get'"))
        }
        Py::None => Err(PyErr::new("TypeError", "'NoneType' object is not iterable")),
        other => Err(PyErr::new(
            "TypeError",
            format!("'{}' object is not iterable", other.type_name()),
        )),
    }
}

/// `LiveSessionConfig(...)` as this backend fills it.
#[derive(Debug, Clone, PartialEq)]
pub struct GeminiLiveOptions {
    pub input_audio_transcription: bool,
    pub silence_duration_ms: Option<i64>,
    pub proactive_video: bool,
    pub thinking_level: Option<String>,
    pub media_resolution: Option<String>,
    pub max_reconnects: i64,
}

/// What `GeminiLiveSession(...)` is built with.
#[derive(Debug, Clone)]
pub struct GeminiSessionParams {
    pub model: String,
    pub api_key: String,
    pub base_url: String,
    pub config: GeminiLiveOptions,
    pub system_instruction: String,
    pub tools: Vec<ToolSpec>,
}

/// The calls the backend makes on `providers.gemini_live.GeminiLiveSession`.
pub trait GeminiSession: Send + Sync {
    fn connect(&self) -> BoxFut<'_, Result<(), PyErr>>;
    /// `session.state.reconnect_count`
    fn reconnect_count(&self) -> i64;
    /// `session.last_send_at`
    fn last_send_at(&self) -> Option<f64>;
    /// `session._clock()`
    fn clock(&self) -> f64;
    /// `send_audio(pcm, sample_rate=rate)`
    fn send_audio<'a>(&'a self, pcm: &'a [u8], sample_rate: i64) -> BoxFut<'a, Result<(), PyErr>>;
    /// `send_frame(frame, wait=wait)`
    fn send_frame<'a>(&'a self, frame: &'a Frame, wait: bool) -> BoxFut<'a, Result<bool, PyErr>>;
    fn send_text<'a>(&'a self, text: &'a str) -> BoxFut<'a, Result<(), PyErr>>;
    /// `send_tool_response([{"id", "name", "response"}])`
    fn send_tool_response<'a>(&'a self, responses: &'a [Value]) -> BoxFut<'a, Result<(), PyErr>>;
    /// The next server message (a dict); Err ProviderError when the session is over.
    fn recv_message(&self) -> BoxFut<'_, Result<Py, PyErr>>;
    fn close(&self) -> BoxFut<'_, Result<(), PyErr>>;
}

/// Builds a session.
pub type GeminiSessionFactory = Arc<dyn Fn(GeminiSessionParams) -> Arc<dyn GeminiSession> + Send + Sync>;

fn factory_slot() -> &'static RwLock<Option<GeminiSessionFactory>> {
    static SLOT: RwLock<Option<GeminiSessionFactory>> = RwLock::new(None);
    &SLOT
}

/// Set (or clear) how Gemini Live sessions are made (default: providers::gemini_live::session_factory).
pub fn set_session_factory(factory: Option<GeminiSessionFactory>) {
    *factory_slot().write().unwrap_or_else(|e| e.into_inner()) = factory;
}

pub struct GeminiLiveBackend {
    pub model: String,
    pub name: String,
    key: String,
    pub base_url: String,
    pub config: GeminiLiveOptions,
    /// This backend's factory (None: the process's).
    pub factory: Option<GeminiSessionFactory>,
    session: Mutex<Option<Arc<dyn GeminiSession>>>,
    frames_sent: Mutex<i64>,
}

/// GeminiLiveBackend's keyword arguments.
#[derive(Debug, Clone)]
pub struct GeminiOptions {
    pub silence_ms: Option<i64>,
    pub proactive_video: bool,
    pub thinking_level: Option<String>,
    pub media_resolution: Option<String>,
}

impl Default for GeminiOptions {
    fn default() -> GeminiOptions {
        GeminiOptions {
            silence_ms: Some(300),
            proactive_video: false,
            thinking_level: None,
            media_resolution: Some("MEDIA_RESOLUTION_LOW".into()),
        }
    }
}

impl GeminiLiveBackend {
    pub const MAX_FPS: f64 = 1.0;
    /// native rate; the API also resamples other rates
    pub const AUDIO_RATE: i64 = 16_000;
    /// frames are a video stream: keep them whole
    pub const PREFERS_CROPS: bool = false;

    pub fn new(
        model: &str,
        api_key: Option<&str>,
        base_url: &str,
        opts: GeminiOptions,
    ) -> Result<GeminiLiveBackend, PyErr> {
        let Some(key) = api_key.filter(|k| !k.is_empty()) else {
            return Err(PyErr::new("ProviderError", "no Gemini API key (set GEMINI_API_KEY)"));
        };
        let model = model.strip_prefix("models/").unwrap_or(model).to_string();
        Ok(GeminiLiveBackend {
            name: format!("gemini-live:{model}"),
            model,
            key: key.to_string(),
            base_url: base_url.to_string(),
            config: GeminiLiveOptions {
                input_audio_transcription: true,
                silence_duration_ms: opts.silence_ms,
                proactive_video: opts.proactive_video,
                thinking_level: opts.thinking_level,
                media_resolution: opts.media_resolution,
                max_reconnects: 1_000_000,
            },
            factory: None,
            session: Mutex::new(None),
            frames_sent: Mutex::new(0),
        })
    }

    /// Use this session (the Python tests assign `backend.session`).
    pub fn set_session(&self, session: Option<Arc<dyn GeminiSession>>) {
        *self.session.lock().unwrap_or_else(|e| e.into_inner()) = session;
    }

    pub fn session(&self) -> Option<Arc<dyn GeminiSession>> {
        self.session.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn need(&self, attr: &str) -> Result<Arc<dyn GeminiSession>, PyErr> {
        self.session()
            .ok_or_else(|| PyErr::new("AttributeError", format!("'NoneType' object has no attribute '{attr}'")))
    }

    /// One server message -> the events it yields. Err: the exception the Python raises.
    pub fn parse_message(msg: &Py) -> Result<Vec<LiveEvent>, PyErr> {
        let mut out = Vec::new();
        Self::parse_into(msg, &mut out)?;
        Ok(out)
    }

    /// The events a message yields before any exception, and the exception (the Python has yielded those events
    /// already when it raises).
    pub fn parse_partial(msg: &Py) -> (Vec<LiveEvent>, Option<PyErr>) {
        let mut out = Vec::new();
        let err = Self::parse_into(msg, &mut out).err();
        (out, err)
    }

    fn parse_into(msg: &Py, out: &mut Vec<LiveEvent>) -> Result<(), PyErr> {
        let empty_list = Py::List(Vec::new());
        let empty = Py::Dict(PyDict::new());
        if let Some(err) = get(msg, "error")? {
            let fallback = Py::Str("error".into());
            let status = get(err, "status")?;
            let pick = if status.is_some_and(Py::truthy) {
                status.expect("checked")
            } else {
                or(get(err, "code")?, &fallback)
            };
            out.push(LiveEvent::new("error").with_text(py_str(pick)));
            return Ok(());
        }
        if let Some(call @ Py::Dict(_)) = get(msg, "toolCall")? {
            for fc in iter_items(or(get(call, "functionCalls")?, &empty_list))? {
                let id = match get(fc, "id")? {
                    None => String::new(),
                    Some(v) => py_str(v),
                };
                let args = to_value(or(get(fc, "args")?, &empty));
                out.push(LiveEvent::new("tool_call").with_call(id, text_of(get(fc, "name")?, ""), args));
            }
        }
        let cancel = match get(msg, "toolCallCancellation")? {
            Some(c) if c.truthy() => Some(c),
            _ => get(msg, "tool_call_cancellation")?,
        };
        if let Some(cancel @ Py::Dict(_)) = cancel {
            let ids: Vec<String> = iter_ids(or(get(cancel, "ids")?, &empty_list))?;
            if !ids.is_empty() {
                out.push(LiveEvent::new("tool_cancel").with_args(json!({"ids": ids})));
            }
        }
        if let Some(va @ Py::Dict(_)) = get(msg, "voiceActivity")? {
            let start = matches!(get(va, "type")?, Some(Py::Str(t)) if t == "ACTIVITY_START");
            out.push(LiveEvent::new("activity").with_active(start));
        }
        if let Some(sc @ Py::Dict(_)) = get(msg, "serverContent")? {
            if let Some(tx @ Py::Dict(_)) = get(sc, "inputTranscription")?
                && get(tx, "text")?.is_some_and(Py::truthy)
            {
                let finished = get(tx, "finished")?.is_some_and(Py::truthy);
                out.push(
                    LiveEvent::new("transcript_in")
                        .with_text(text_of(get(tx, "text")?, ""))
                        .with_final(finished),
                );
            }
            // Text riding on the interrupted message is the tail of the reply just cut off. LiveAgent clears its
            // reply on "interrupted", so yielding that tail after it would open the next reply with it. Display only:
            // audio is left as it was.
            let interrupted = get(sc, "interrupted")?.is_some_and(Py::truthy);
            if interrupted {
                out.push(LiveEvent::new("interrupted"));
            }
            if let Some(turn @ Py::Dict(_)) = get(sc, "modelTurn")? {
                for part in iter_parts(or(get(turn, "parts")?, &empty_list))? {
                    let Py::Dict(_) = part else {
                        continue;
                    };
                    if get(part, "thought")?.is_some_and(Py::truthy) {
                        continue;
                    }
                    if let Some(inline @ Py::Dict(_)) = get(part, "inlineData")?
                        && get(inline, "data")?.is_some_and(Py::truthy)
                    {
                        let data = get(inline, "data")?.expect("checked");
                        out.push(LiveEvent::new("audio_out").with_audio(b64decode(data)?));
                    }
                    if get(part, "text")?.is_some_and(Py::truthy) && !interrupted {
                        out.push(LiveEvent::new("transcript_out").with_text(text_of(get(part, "text")?, "")));
                    }
                }
            }
            if let Some(o @ Py::Dict(_)) = get(sc, "outputTranscription")?
                && get(o, "text")?.is_some_and(Py::truthy)
                && !interrupted
            {
                out.push(LiveEvent::new("transcript_out").with_text(text_of(get(o, "text")?, "")));
            }
            let complete = get(sc, "turnComplete")?.is_some_and(Py::truthy);
            let in_progress = matches!(get(sc, "interactionStatus")?, Some(Py::Str(t)) if t == "IN_PROGRESS");
            if complete && !in_progress {
                out.push(LiveEvent::new("turn_complete"));
            }
        }
        if let Some(meta @ Py::Dict(_)) = get(msg, "usageMetadata")? {
            out.push(LiveEvent::new("usage").with_usage(usage_from(meta)?));
        }
        Ok(())
    }
}

/// `[str(i) for i in ids]`
fn iter_ids(v: &Py) -> Result<Vec<String>, PyErr> {
    match v {
        Py::List(l) => Ok(l.iter().map(py_str).collect()),
        Py::Str(s) => Ok(s.chars().map(|c| c.to_string()).collect()),
        Py::Dict(d) => Ok(d.0.iter().map(|(k, _)| k.clone()).collect()),
        other => Err(PyErr::new(
            "TypeError",
            format!("'{}' object is not iterable", other.type_name()),
        )),
    }
}

/// `for part in parts`: the items that can be dicts (a str's characters and a dict's keys never are).
fn iter_parts(v: &Py) -> Result<Vec<&Py>, PyErr> {
    match v {
        Py::List(l) => Ok(l.iter().collect()),
        Py::Str(_) | Py::Dict(_) => Ok(Vec::new()),
        other => Err(PyErr::new(
            "TypeError",
            format!("'{}' object is not iterable", other.type_name()),
        )),
    }
}

impl LiveBackend for GeminiLiveBackend {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn model(&self) -> String {
        self.model.clone()
    }

    fn max_fps(&self) -> f64 {
        Self::MAX_FPS
    }

    fn audio_rate(&self) -> i64 {
        Self::AUDIO_RATE
    }

    fn prefers_crops(&self) -> bool {
        Self::PREFERS_CROPS
    }

    fn frames_sent(&self) -> i64 {
        *self.frames_sent.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn reconnects(&self) -> i64 {
        self.session().map_or(0, |s| s.reconnect_count())
    }

    fn idle_s(&self) -> f64 {
        match self.session() {
            Some(s) => s.last_send_at().map_or(0.0, |at| s.clock() - at),
            None => 0.0,
        }
    }

    fn connect<'a>(&'a self, system: &'a str, tools: &'a [ToolSpec]) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(async move {
            // The backend's factory, else the app's, else providers::gemini_live (as the Python always uses).
            let factory = self
                .factory
                .clone()
                .or_else(|| factory_slot().read().unwrap_or_else(|e| e.into_inner()).clone())
                .unwrap_or_else(crate::providers::gemini_live::session_factory);
            let session = factory(GeminiSessionParams {
                model: self.model.clone(),
                api_key: self.key.clone(),
                base_url: self.base_url.clone(),
                config: self.config.clone(),
                system_instruction: system.to_string(),
                tools: tools.to_vec(),
            });
            self.set_session(Some(session.clone()));
            session.connect().await
        })
    }

    fn send_audio<'a>(&'a self, pcm: &'a [u8], rate: i64) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(async move {
            let chunk = resample_pcm16(pcm, rate, Self::AUDIO_RATE)?;
            self.need("send_audio")?.send_audio(&chunk, Self::AUDIO_RATE).await
        })
    }

    fn send_frame<'a>(&'a self, frame: &'a Frame, _note: &'a str) -> BoxFut<'a, Result<bool, PyErr>> {
        Box::pin(async move {
            let ok = self.need("send_frame")?.send_frame(frame, false).await?;
            if ok {
                *self.frames_sent.lock().unwrap_or_else(|e| e.into_inner()) += 1;
            }
            Ok(ok)
        })
    }

    fn send_text<'a>(&'a self, text: &'a str) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(async move { self.need("send_text")?.send_text(text).await })
    }

    fn send_tool_result<'a>(
        &'a self,
        call_id: &'a str,
        name: &'a str,
        result: &'a Value,
    ) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(async move {
            let responses = [json!({"id": call_id, "name": name, "response": result})];
            self.need("send_tool_response")?.send_tool_response(&responses).await
        })
    }

    fn events(self: Arc<Self>) -> LiveEvents {
        Box::pin(generator(move |co: Co<Result<LiveEvent, PyErr>>| async move {
            let session = self.session();
            loop {
                let Some(s) = session.as_ref() else {
                    co.yield_(Err(PyErr::new(
                        "AttributeError",
                        "'NoneType' object has no attribute 'recv_message'",
                    )))
                    .await;
                    return;
                };
                let msg = match s.recv_message().await {
                    Ok(m) => m,
                    Err(e) if e.type_name == "ProviderError" => {
                        co.yield_(Ok(LiveEvent::new("error").with_text(e.message))).await;
                        co.yield_(Ok(LiveEvent::new("closed"))).await;
                        return;
                    }
                    Err(e) => {
                        co.yield_(Err(e)).await;
                        return;
                    }
                };
                // The events of one message come out in order; an exception part-way ends the generator after the
                // events before it.
                match GeminiLiveBackend::parse_partial(&msg) {
                    (events, None) => {
                        for ev in events {
                            co.yield_(Ok(ev)).await;
                        }
                    }
                    (events, Some(e)) => {
                        for ev in events {
                            co.yield_(Ok(ev)).await;
                        }
                        co.yield_(Err(e)).await;
                        return;
                    }
                }
            }
        }))
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async move {
            if let Some(s) = self.session() {
                s.close().await?;
            }
            Ok(())
        })
    }
}

/// `create(model, config, **kw)`
pub fn create(
    model: &str,
    api_key: Option<&str>,
    base_url: Option<&str>,
    opts: GeminiOptions,
) -> Result<GeminiLiveBackend, PyErr> {
    let model = if model.is_empty() { "gemini-4-live" } else { model };
    GeminiLiveBackend::new(
        model,
        api_key,
        base_url.filter(|u| !u.is_empty()).unwrap_or(DEFAULT_BASE_URL),
        opts,
    )
}
