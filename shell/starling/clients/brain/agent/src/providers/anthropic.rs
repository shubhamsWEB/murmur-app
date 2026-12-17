//! Port of src/starling/providers/anthropic.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Anthropic Messages API (streaming SSE) over the shared HTTP client.

use futures_util::StreamExt;
use serde_json::{Map, Value, json};

use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, TimingCell, ToolSpec, api_key,
    text_stream,
};
use crate::providers::http::{headers, sse_json};
use crate::providers::pyjson::{Py, PyErr, py_str};

pub const API_VERSION: &str = "2023-06-01";

pub fn build_payload(model: &str, messages: &[Message], images: &[Frame], max_tokens: i64) -> Value {
    let system = messages
        .iter()
        .filter(|m| m.role == "system")
        .map(|m| m.content.as_str())
        .collect::<Vec<_>>()
        .join("\n\n");
    let mut convo: Vec<(String, Vec<Value>)> = Vec::new();
    for m in messages {
        if m.role == "system" {
            continue;
        }
        convo.push((m.role.clone(), vec![json!({"type": "text", "text": m.content})]));
    }
    if !images.is_empty() {
        if convo.last().is_none_or(|(role, _)| role != "user") {
            convo.push(("user".into(), Vec::new()));
        }
        let mut blocks: Vec<Value> = images
            .iter()
            .map(|f| json!({"type": "image", "source": {"type": "base64", "media_type": f.mime(), "data": f.b64()}}))
            .collect();
        // Images before the text of the last user turn, as Anthropic recommends.
        if let Some(last) = convo.last_mut() {
            blocks.append(&mut last.1);
            last.1 = blocks;
        }
    }
    let convo: Vec<Value> = convo
        .into_iter()
        .map(|(role, content)| json!({"role": role, "content": content}))
        .collect();
    let mut payload = Map::new();
    payload.insert("model".into(), json!(model));
    payload.insert("max_tokens".into(), json!(max_tokens));
    payload.insert("messages".into(), Value::Array(convo));
    payload.insert("stream".into(), json!(true));
    if !system.is_empty() {
        payload.insert("system".into(), json!(system));
    }
    Value::Object(payload)
}

pub struct AnthropicProvider {
    pub model: String,
    pub name: String,
    key: Option<String>,
    pub base_url: String,
    pub timing: TimingCell,
}

impl AnthropicProvider {
    pub fn new(model: &str, api_key: Option<String>, base_url: &str) -> AnthropicProvider {
        AnthropicProvider {
            model: model.to_string(),
            name: format!("anthropic:{model}"),
            key: api_key,
            base_url: base_url.to_string(),
            timing: TimingCell::new(),
        }
    }

    /// Whether a key was found (never the key).
    pub fn has_key(&self) -> bool {
        self.key.as_deref().is_some_and(|k| !k.is_empty())
    }
}

/// `ev.get(key, {})` then `.get(inner)`: Python's AttributeError when the middle value is not a dict.
fn nested<'v>(ev: &'v Py, key: &str, inner: &str) -> Result<Option<&'v Py>, PyErr> {
    match ev.get(key)? {
        None => Ok(None),
        Some(v) => v.get(inner),
    }
}

fn tokens(v: Option<&Py>) -> Option<i64> {
    match v {
        Some(Py::Int(i)) => Some(*i),
        _ => None,
    }
}

impl Provider for AnthropicProvider {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        false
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
        text_stream(move |co| async move {
            let Some(key) = self.key.as_deref().filter(|k| !k.is_empty()) else {
                return Err(ProviderError::new("no Anthropic API key (set ANTHROPIC_API_KEY)").into());
            };
            self.timing.reset();
            let hdrs = headers([
                ("x-api-key", key),
                ("anthropic-version", API_VERSION),
                ("content-type", "application/json"),
            ]);
            let payload = build_payload(&self.model, messages, images, max_tokens);
            let url = format!("{}/messages", self.base_url);
            let events = sse_json(&url, hdrs, payload, Some(&self.timing), &self.base_url);
            futures_util::pin_mut!(events);
            while let Some(ev) = events.next().await {
                let ev = Py::Dict(ev?);
                let kind = ev.get("type")?.cloned().unwrap_or(Py::None);
                match kind.as_str() {
                    Some("content_block_delta") => {
                        let delta = ev.get("delta")?;
                        let Some(delta @ Py::Dict(_)) = delta else {
                            return Err(ProviderError::new("Anthropic sent an invalid content block delta").into());
                        };
                        if delta.get("type")?.and_then(Py::as_str) != Some("text_delta") {
                            continue;
                        }
                        let Some(Py::Str(text)) = delta.get("text")? else {
                            return Err(ProviderError::new("Anthropic sent an invalid content block delta").into());
                        };
                        if !text.is_empty() {
                            self.timing.mark_token();
                            co.yield_(Ok(text.clone().into())).await;
                        }
                    }
                    Some("message_start") => {
                        let usage = match ev.get("message")? {
                            None => None,
                            Some(m) => m.get("usage")?,
                        };
                        let input = match usage {
                            None => None,
                            Some(u) => u.get("input_tokens")?,
                        };
                        self.timing.lock().input_tokens = tokens(input);
                    }
                    Some("message_delta") => {
                        self.timing.lock().output_tokens = tokens(nested(&ev, "usage", "output_tokens")?);
                    }
                    Some("error") => {
                        let kind = match ev.get("error")? {
                            None => Py::Str("unknown".into()),
                            Some(e) => e.get("type")?.cloned().unwrap_or(Py::Str("unknown".into())),
                        };
                        return Err(ProviderError::new(format!("Anthropic error: {}", py_str(&kind))).into());
                    }
                    Some("message_stop") => {
                        self.timing.mark_done();
                        return Ok(());
                    }
                    _ => {}
                }
            }
            Err(StreamError::provider("Anthropic stream ended before message_stop"))
        })
    }
}

/// `create(model, config)`; Err is the ValueError of a bad base URL.
pub fn create(model: &str, config: &crate::config::Config) -> Result<AnthropicProvider, String> {
    Ok(AnthropicProvider::new(
        model,
        api_key(config, "anthropic"),
        &config.base_url("anthropic")?,
    ))
}
