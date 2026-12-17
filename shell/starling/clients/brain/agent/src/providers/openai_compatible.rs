//! Port of src/starling/providers/openai_compatible.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling
//! contributors).
//!
//! OpenAI-compatible Chat Completions streaming: Ollama, LM Studio, vLLM, any server that speaks
//! /v1/chat/completions. OpenRouter, DeepSeek and Vercel build on this (Python subclasses; here they wrap an
//! `OpenAICompatibleProvider` and deref to it).
//!
//! Murmur Cloud is one of these servers: an `OpenAICompatibleProvider` with its base URL and its token as the key, sent
//! as `authorization: Bearer <token>` (or the spec `openai-compatible:<model>` with `base_urls["openai-compatible"]`
//! and the key from the app's lookup).

use futures_util::StreamExt;
use serde_json::{Map, Value, json};

use crate::providers::base::{
    Co, Frame, Message, Provider, ProviderError, StreamChunk, StreamError, StreamTiming, TextStream, TimingCell,
    ToolSpec, api_key, text_stream,
};
use crate::providers::http::sse_json;
use crate::providers::pyjson::{Py, PyDict, PyErr, py_str};

pub const OLLAMA_PORT: u32 = 11434;

/// Thinking off on Ollama. /v1/chat/completions reads `reasoning_effort` ("none" turns thinking off; GPT-OSS maps it
/// to "low"); the native /api/chat reads `think`. Ollama ignores fields it does not know, so both are sent and
/// whichever this Ollama version reads takes effect.
pub fn ollama_think_off() -> Map<String, Value> {
    let mut m = Map::new();
    m.insert("reasoning_effort".into(), json!("none"));
    m.insert("think".into(), json!(false));
    m
}

pub fn build_payload(model: &str, messages: &[Message], images: &[Frame], max_tokens: i64) -> Value {
    let mut out: Vec<(String, Value)> = messages
        .iter()
        .map(|m| (m.role.clone(), Value::String(m.content.clone())))
        .collect();
    if !images.is_empty() {
        if out.last().is_none_or(|(role, _)| role != "user") {
            out.push(("user".into(), Value::String(String::new())));
        }
        if let Some(last) = out.last_mut() {
            let text = last.1.as_str().unwrap_or("").to_string();
            let mut parts: Vec<Value> = images
                .iter()
                .map(|f| json!({"type": "image_url", "image_url": {"url": f.data_url()}}))
                .collect();
            if !text.is_empty() {
                parts.push(json!({"type": "text", "text": text}));
            }
            last.1 = Value::Array(parts);
        }
    }
    let mut p = Map::new();
    p.insert("model".into(), json!(model));
    p.insert(
        "messages".into(),
        Value::Array(
            out.into_iter()
                .map(|(role, content)| json!({"role": role, "content": content}))
                .collect(),
        ),
    );
    p.insert("stream".into(), json!(true));
    p.insert("max_tokens".into(), json!(max_tokens));
    p.insert("temperature".into(), json!(0.2));
    p.insert("stream_options".into(), json!({"include_usage": true}));
    Value::Object(p)
}

pub struct OpenAICompatibleProvider {
    pub vendor: String,
    /// Ollama thinking models spend seconds thinking before the first command line; off unless config keeps it on
    /// (is_ollama, create).
    pub think_off: bool,
    /// Config reasoning_effort, only from create() below: the OpenRouter, DeepSeek and Vercel wrappers build their
    /// own and never send it.
    pub reasoning_effort: String,
    pub model: String,
    pub name: String,
    pub(crate) key: Option<String>,
    pub base_url: String,
    pub timing: TimingCell,
    pub coordinate_space: String,
}

impl OpenAICompatibleProvider {
    /// `OpenAICompatibleProvider(model, api_key, base_url, vendor=None, think_off=False, reasoning_effort="")`.
    pub fn new(
        model: &str,
        api_key: Option<String>,
        base_url: &str,
        vendor: Option<&str>,
        think_off: bool,
        reasoning_effort: &str,
    ) -> OpenAICompatibleProvider {
        let vendor = match vendor {
            Some(v) if !v.is_empty() => v.to_string(),
            _ => "openai-compatible".to_string(),
        };
        OpenAICompatibleProvider {
            name: format!("{vendor}:{model}"),
            vendor,
            think_off,
            reasoning_effort: starling_pycompat::text::strip(reasoning_effort).to_string(),
            model: model.to_string(),
            key: api_key,
            base_url: base_url.to_string(),
            timing: TimingCell::new(),
            coordinate_space: crate::commands::model_space(model).to_string(),
        }
    }

    /// The same with another vendor name (the subclasses' class attribute).
    pub(crate) fn with_vendor(mut self, vendor: &str) -> OpenAICompatibleProvider {
        self.vendor = vendor.to_string();
        self.name = format!("{vendor}:{}", self.model);
        self
    }

    /// Whether a key was found (never the key).
    pub fn has_key(&self) -> bool {
        self.key.as_deref().is_some_and(|k| !k.is_empty())
    }

    pub fn headers(&self) -> Vec<(String, String)> {
        let mut h = vec![("content-type".to_string(), "application/json".to_string())];
        if let Some(key) = self.key.as_deref().filter(|k| !k.is_empty()) {
            h.push(("authorization".into(), format!("Bearer {key}")));
        }
        h
    }

    pub fn payload(&self, messages: &[Message], images: &[Frame], max_tokens: i64) -> Value {
        let mut p = build_payload(&self.model, messages, images, max_tokens);
        if let Value::Object(m) = &mut p {
            if self.think_off {
                m.extend(ollama_think_off());
            } else if !self.reasoning_effort.is_empty() {
                m.insert("reasoning_effort".into(), json!(self.reasoning_effort));
            }
        }
        p
    }

    /// The stream with this adapter's (or a wrapper's) headers and payload: `headers` runs after the timing reset and
    /// may refuse (a missing key).
    pub fn stream_with<'a>(
        &'a self,
        headers: impl FnOnce() -> Result<Vec<(String, String)>, StreamError> + Send + 'a,
        payload: impl FnOnce() -> Value + Send + 'a,
    ) -> TextStream<'a> {
        text_stream(move |co| async move {
            if self.base_url.is_empty() {
                return Err(ProviderError::new(format!("no base URL for {}", self.vendor)).into());
            }
            self.timing.reset();
            let url = format!("{}/chat/completions", self.base_url);
            let hdrs = headers()?;
            let events = sse_json(&url, hdrs, payload(), Some(&self.timing), &self.base_url);
            futures_util::pin_mut!(events);
            while let Some(ev) = events.next().await {
                let ev = Py::Dict(ev?);
                chat_event(&ev, &self.vendor, &self.timing, &co, |_| Ok(())).await?;
            }
            self.timing.mark_done();
            Ok(())
        })
    }
}

/// `redact_provider_text(msg)[:200]` for whatever the server put in `error.message`; Python's errors for a value
/// that is no str.
pub(crate) fn redacted_message(msg: &Py) -> Result<String, PyErr> {
    match msg {
        Py::Str(s) => {
            Ok(starling_pycompat::text::prefix(&crate::redact::redact_provider_text(s, &[]), 200).to_string())
        }
        Py::List(l) if l.is_empty() => Ok("[]".into()),
        Py::List(_) => Err(PyErr::new(
            "TypeError",
            "expected string or bytes-like object, got 'list'",
        )),
        Py::Dict(_) => Err(PyErr::new("TypeError", "unhashable type: 'slice'")),
        other => Err(PyErr::new(
            "TypeError",
            format!("'{}' object is not subscriptable", other.type_name()),
        )),
    }
}

/// One Chat Completions event: an error ends the stream; each choice's `delta.content` is yielded; `usage` fills the
/// token counts. `delta_hook` sees each delta (Vercel collects tool calls there).
pub(crate) async fn chat_event(
    ev: &Py,
    vendor: &str,
    timing: &TimingCell,
    co: &Co<Result<StreamChunk, StreamError>>,
    mut delta_hook: impl FnMut(&Py) -> Result<(), PyErr>,
) -> Result<(), StreamError> {
    if ev.has("error") {
        let err = ev.get("error")?.cloned().unwrap_or(Py::None);
        let msg = match &err {
            Py::Dict(_) => err.get("message")?.cloned().unwrap_or(Py::Str(String::new())),
            other => Py::Str(py_str(other)),
        };
        return Err(ProviderError::new(format!("{vendor} error: {}", redacted_message(&msg)?)).into());
    }
    let choices = crate::providers::pyjson::or(ev.get("choices")?, Py::List(Vec::new()));
    for choice in choices.iter()? {
        let delta = crate::providers::pyjson::or(choice.get("delta")?, Py::Dict(PyDict::new()));
        let text = delta.get("content")?.cloned().unwrap_or(Py::None);
        if text.truthy() {
            timing.mark_token();
            co.yield_(Ok(py_str(&text).into())).await;
        }
        delta_hook(&delta)?;
    }
    if let Some(usage) = ev.get("usage")?
        && usage.truthy()
    {
        let input = tokens(usage.get("prompt_tokens")?);
        let output = tokens(usage.get("completion_tokens")?);
        let mut t = timing.lock();
        t.input_tokens = input;
        t.output_tokens = output;
    }
    Ok(())
}

pub(crate) fn tokens(v: Option<&Py>) -> Option<i64> {
    match v {
        Some(Py::Int(i)) => Some(*i),
        _ => None,
    }
}

impl Provider for OpenAICompatibleProvider {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        false
    }

    fn coordinate_space(&self) -> Option<String> {
        Some(self.coordinate_space.clone())
    }

    fn timing(&self) -> Option<StreamTiming> {
        Some(self.timing.get())
    }

    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        _tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        self.stream_with(
            move || Ok(self.headers()),
            move || self.payload(messages, images, max_tokens),
        )
    }
}

/// The `ollama:` spec, or any compatible spec at Ollama's port on this Mac.
pub fn is_ollama(vendor: &str, base_url: &str) -> bool {
    if vendor == "ollama" {
        return true;
    }
    let Ok(parts) = crate::open_links::urlparse::urlsplit(base_url) else {
        return false;
    };
    match parts.port() {
        Ok(port) => port == Some(OLLAMA_PORT) && crate::config::is_loopback(parts.hostname().as_deref()),
        Err(_) => false,
    }
}

/// `create(model, config, vendor="openai-compatible")`; Err is the ValueError of a bad base URL.
pub fn create(model: &str, config: &crate::config::Config, vendor: &str) -> Result<OpenAICompatibleProvider, String> {
    let key_vendor = if config.key_envs.contains_key(vendor) {
        vendor
    } else {
        "openai-compatible"
    };
    let base_url = config.base_url(vendor)?;
    let think_off = is_ollama(vendor, &base_url) && !config.ollama_think(model);
    Ok(OpenAICompatibleProvider::new(
        model,
        api_key(config, key_vendor),
        &base_url,
        Some(vendor),
        think_off,
        &config.reasoning_effort,
    ))
}
