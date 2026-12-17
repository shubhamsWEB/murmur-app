//! Port of src/starling/providers/openai_responses.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling
//! contributors).
//!
//! Stream text commands from the OpenAI Responses SSE endpoint.
//!
//! As in the Python, each turn opens its own client (`httpx.AsyncClient(timeout=60)`: 60 s for connect and each
//! read, the environment's proxy settings, no Starling user agent) and reads the key at call time: the key given,
//! else `OPENAI_API_KEY`, else (Murmur) the app's key for "openai".

use futures_util::StreamExt;
use serde_json::{Map, Value, json};

use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, TimingCell, ToolSpec, app_key,
    text_stream,
};
use crate::providers::http::{Timeout, fresh_client, host_of, json_error, safe_error_text, safe_error_text_of};
use crate::providers::pyjson::{Py, PyDict, PyErr, loads, py_repr, py_str};

pub const DEFAULT_MODEL: &str = "gpt-6-luna";
pub const DEFAULT_BASE_URL: &str = "https://api.openai.com/v1";

pub fn image_part(frame: &Frame) -> Value {
    json!({"type": "input_image", "image_url": format!("data:image/jpeg;base64,{}", frame.b64())})
}

pub fn inputs(messages: &[Message], images: &[Frame]) -> Vec<Value> {
    let mut items: Vec<(String, Value)> = messages
        .iter()
        .map(|m| (m.role.clone(), Value::String(m.content.clone())))
        .collect();
    if !images.is_empty() {
        if items.last().is_none_or(|(role, _)| role != "user") {
            items.push(("user".into(), Value::String(String::new())));
        }
        if let Some(last) = items.last_mut() {
            let text = last.1.as_str().unwrap_or("").to_string();
            let mut parts: Vec<Value> = Vec::new();
            if !text.is_empty() {
                parts.push(json!({"type": "input_text", "text": text}));
            }
            parts.extend(images.iter().map(image_part));
            last.1 = Value::Array(parts);
        }
    }
    items
        .into_iter()
        .map(|(role, content)| json!({"role": role, "content": content}))
        .collect()
}

pub struct OpenAIResponses {
    pub model: String,
    pub name: String,
    pub api_key: Option<String>,
    pub base_url: String,
    pub timing: TimingCell,
}

impl Default for OpenAIResponses {
    fn default() -> OpenAIResponses {
        OpenAIResponses::new(DEFAULT_MODEL, None, DEFAULT_BASE_URL)
    }
}

impl OpenAIResponses {
    pub fn new(model: &str, api_key: Option<String>, base_url: &str) -> OpenAIResponses {
        OpenAIResponses {
            model: model.to_string(),
            name: format!("openai:{model}"),
            api_key,
            base_url: base_url.trim_end_matches('/').to_string(),
            timing: TimingCell::new(),
        }
    }

    /// `self.api_key or os.environ.get("OPENAI_API_KEY")`, then the app's key.
    fn key(&self) -> Option<String> {
        self.api_key
            .clone()
            .filter(|k| !k.is_empty())
            // Through the config's Env, so an app that keeps its own keys (Murmur) is not overridden by the variable.
            .or_else(|| {
                crate::config::Env::process()
                    .get("OPENAI_API_KEY")
                    .filter(|k| !k.is_empty())
                    .map(str::to_string)
            })
            .or_else(|| app_key("openai"))
    }

    pub fn body(&self, messages: &[Message], images: &[Frame], tools: &[ToolSpec], max_tokens: i64) -> Value {
        let mut body = Map::new();
        body.insert("model".into(), json!(self.model));
        body.insert("input".into(), Value::Array(inputs(messages, images)));
        body.insert("stream".into(), json!(true));
        body.insert("store".into(), json!(false));
        body.insert("max_output_tokens".into(), json!(max_tokens));
        if !tools.is_empty() {
            let tools: Vec<Value> = tools
                .iter()
                .map(|t| {
                    json!({"type": "function", "name": t.name, "description": t.description, "parameters": t.parameters})
                })
                .collect();
            body.insert("tools".into(), Value::Array(tools));
        }
        Value::Object(body)
    }
}

fn tokens(v: Option<&Py>) -> Option<i64> {
    match v {
        Some(Py::Int(i)) => Some(*i),
        _ => None,
    }
}

/// `event[key]`: Python's KeyError when it is missing.
fn index<'e>(event: &'e Py, key: &str) -> Result<&'e Py, PyErr> {
    match event {
        Py::Dict(d) => d
            .get(key)
            .ok_or_else(|| PyErr::new("KeyError", py_repr(&Py::Str(key.into())))),
        other => Err(PyErr::new(
            "TypeError",
            format!("'{}' object is not subscriptable", other.type_name()),
        )),
    }
}

/// ": <code>: <message>" of an error event, scrubbed, or "".
pub fn _event_reason(event: &Py) -> String {
    let mut err = event.get("error").ok().flatten().cloned();
    if !matches!(err, Some(Py::Dict(_))) {
        err = match event.get("response").ok().flatten() {
            Some(Py::Dict(r)) => {
                let e = r.get("error").cloned().unwrap_or(Py::None);
                if e.truthy() {
                    Some(e)
                } else {
                    r.get("incomplete_details").cloned()
                }
            }
            _ => None,
        };
    }
    let Some(err @ Py::Dict(_)) = err else {
        return String::new();
    };
    let mut wrapper = PyDict::new();
    wrapper.insert("error", err);
    let text = safe_error_text_of(&Py::Dict(wrapper), 200);
    if text.is_empty() { text } else { format!(": {text}") }
}

impl Provider for OpenAIResponses {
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
        tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        text_stream(move |co| async move {
            self.timing.reset();
            let body = self.body(messages, images, tools, max_tokens);
            let Some(key) = self.key() else {
                return Err(ProviderError::new("no OpenAI API key (set OPENAI_API_KEY)").into());
            };
            let client = fresh_client(Timeout::all(60.0));
            let url = format!("{}/responses", self.base_url);
            let hdrs = vec![("Authorization".to_string(), format!("Bearer {key}"))];
            let mut response = client.stream("POST", &url, &hdrs, Some(&body)).await?;
            self.timing.mark_headers();
            let host = host_of(&self.base_url).unwrap_or_default();
            if !response.is_success() {
                // The body says why (invalid_api_key, model_not_found, rate_limit_exceeded); keys are scrubbed from it.
                let reason = safe_error_text(&response.aread().await?, 200);
                let mut msg = format!("HTTP {} from {host}", response.status_code);
                if !reason.is_empty() {
                    msg.push_str(&format!(": {reason}"));
                }
                return Err(ProviderError::new(msg).into());
            }
            let content_type = response.header("content-type").unwrap_or("").to_string();
            let mut saw_event = false;
            let lines = response.aiter_lines();
            futures_util::pin_mut!(lines);
            while let Some(line) = lines.next().await {
                let line = line?;
                let Some(rest) = line.strip_prefix("data:") else {
                    continue;
                };
                let data = starling_pycompat::text::strip(rest);
                if data == "[DONE]" {
                    self.timing.mark_done();
                    return Ok(());
                }
                let event = match loads(data) {
                    Ok(e) => e,
                    Err(e) if e.recursion => return Err(json_error(e)),
                    Err(_) => {
                        return Err(ProviderError::new(format!("{host} sent a reply that is not valid JSON")).into());
                    }
                };
                saw_event = true;
                let kind = match &event {
                    Py::Dict(d) => d.get("type").cloned().unwrap_or(Py::None),
                    _ => Py::None,
                };
                match kind.as_str() {
                    Some("response.output_text.delta") => {
                        self.timing.mark_token();
                        let delta = index(&event, "delta")?;
                        co.yield_(Ok(py_str(delta).into())).await;
                    }
                    Some("response.completed") => {
                        self.timing.mark_done();
                        let usage = crate::providers::pyjson::or(
                            index(&event, "response")?.get("usage")?,
                            Py::Dict(PyDict::new()),
                        );
                        let input = tokens(usage.get("input_tokens")?);
                        let output = tokens(usage.get("output_tokens")?);
                        let mut t = self.timing.lock();
                        t.input_tokens = input;
                        t.output_tokens = output;
                        return Ok(());
                    }
                    Some(k @ ("error" | "response.failed" | "response.incomplete" | "response.refusal.done")) => {
                        return Err(
                            ProviderError::new(format!("OpenAI Responses: {k}{}", _event_reason(&event))).into(),
                        );
                    }
                    _ => {}
                }
            }
            if !saw_event {
                let kind = content_type.split(';').next().unwrap_or("");
                let kind = if kind.is_empty() { "no content type" } else { kind };
                return Err(ProviderError::new(format!("{host} sent no stream events (reply type {kind})")).into());
            }
            Err(StreamError::provider("Responses stream ended prematurely"))
        })
    }
}

/// `create(model, config)`; Err is the ValueError of a bad base URL.
pub fn create(model: &str, config: &crate::config::Config) -> Result<OpenAIResponses, String> {
    let base_url = config.base_url("openai")?;
    let base_url = if base_url.is_empty() {
        DEFAULT_BASE_URL.to_string()
    } else {
        base_url
    };
    Ok(OpenAIResponses::new(
        model,
        crate::providers::base::api_key(config, "openai"),
        &base_url,
    ))
}
