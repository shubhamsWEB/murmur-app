//! Port of src/starling/providers/gemini.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Google Gemini `streamGenerateContent` (SSE) over the shared HTTP client.

use std::sync::{Mutex, OnceLock};

use starling_pycompat::re::{PyRe, group};
use starling_pycompat::text::digit_value;
use futures_util::StreamExt;
use serde_json::{Map, Value, json};

use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, TimingCell, ToolSpec, api_key,
    text_stream,
};
use crate::providers::http::{headers, sse_json};
use crate::providers::pyjson::{Py, PyErr, is_space_str, py_str};

/// `int()` of a run of decimal digits of any script, saturating (Python's ints have no limit; the rules only compare
/// with 3, 4 and 8).
fn digits(s: &str) -> i64 {
    s.chars()
        .filter_map(digit_value)
        .fold(0i64, |v, d| v.saturating_mul(10).saturating_add(d as i64))
}

/// Lowest-latency thinking setting for a control loop.
///
/// Gemini 2.x Flash takes `thinkingBudget: 0`; Gemini 3.x Flash (except 3.8) uses `thinkingLevel: minimal`; Gemini 4
/// models and `gemini-3.8-flash` reject `minimal` and support `low` as their lowest level. Gemini 2/3 Pro models keep
/// defaults.
pub fn default_thinking(model: &str) -> Option<Value> {
    static VERSION: OnceLock<PyRe> = OnceLock::new();
    let re = VERSION.get_or_init(|| PyRe::plain(r"gemini-(\d+)(?:\.(\d+))?"));
    let m = re.search(model);
    let major = m.as_ref().map_or(2, |c| digits(group(c, 1)));
    let minor = match &m {
        Some(c) if c.get(2).is_some() => digits(group(c, 2)),
        _ => 0,
    };
    if major >= 4 {
        if ["live", "image", "tts", "embedding", "decision"]
            .iter()
            .any(|tag| model.contains(tag))
        {
            return None;
        }
        return Some(json!({"thinkingLevel": "low"}));
    }
    if !model.contains("flash") {
        return None;
    }
    if major < 3 {
        return Some(json!({"thinkingBudget": 0}));
    }
    if major == 3 && minor >= 8 {
        return Some(json!({"thinkingLevel": "low"}));
    }
    Some(json!({"thinkingLevel": "minimal"}))
}

fn truthy(v: &Option<Value>) -> bool {
    match v {
        Some(Value::Object(m)) => !m.is_empty(),
        Some(Value::Null) | None => false,
        Some(_) => true,
    }
}

pub fn build_payload(messages: &[Message], images: &[Frame], max_tokens: i64, thinking: &Option<Value>) -> Value {
    let system = messages
        .iter()
        .filter(|m| m.role == "system")
        .map(|m| m.content.as_str())
        .collect::<Vec<_>>()
        .join("\n\n");
    let mut contents: Vec<(String, Vec<Value>)> = Vec::new();
    for m in messages {
        if m.role == "system" {
            continue;
        }
        let role = if m.role == "assistant" { "model" } else { "user" };
        contents.push((role.into(), vec![json!({"text": m.content})]));
    }
    if !images.is_empty() {
        if contents.last().is_none_or(|(role, _)| role != "user") {
            contents.push(("user".into(), Vec::new()));
        }
        let mut parts: Vec<Value> = images
            .iter()
            .map(|f| json!({"inline_data": {"mime_type": f.mime(), "data": f.b64()}}))
            .collect();
        if let Some(last) = contents.last_mut() {
            parts.append(&mut last.1);
            last.1 = parts;
        }
    }
    let mut gen_cfg = Map::new();
    gen_cfg.insert("maxOutputTokens".into(), json!(max_tokens));
    gen_cfg.insert("temperature".into(), json!(0.2));
    if truthy(thinking) {
        gen_cfg.insert("thinkingConfig".into(), thinking.clone().unwrap_or(Value::Null));
    }
    let mut payload = Map::new();
    payload.insert(
        "contents".into(),
        Value::Array(
            contents
                .into_iter()
                .map(|(role, parts)| json!({"role": role, "parts": parts}))
                .collect(),
        ),
    );
    payload.insert("generationConfig".into(), Value::Object(gen_cfg));
    if !system.is_empty() {
        payload.insert("systemInstruction".into(), json!({"parts": [{"text": system}]}));
    }
    Value::Object(payload)
}

/// Retry a bad request once, reusing the frames encoded for this turn.
pub fn _drop_thinking_for_retry(payload: &mut Value, exc: &StreamError) -> bool {
    // Only the prefix comes from the HTTP status. The error body or an SSE error on a successful response can also
    // mention "HTTP 400".
    if !exc.is_provider_error() || !exc.message().starts_with("HTTP 400 from ") {
        return false;
    }
    payload
        .get_mut("generationConfig")
        .and_then(Value::as_object_mut)
        .and_then(|g| g.remove("thinkingConfig"))
        .is_some_and(|v| !v.is_null())
}

pub struct GeminiProvider {
    pub model: String,
    pub name: String,
    key: Option<String>,
    pub base_url: String,
    /// Flash models think by default; for a control loop latency matters more.
    pub thinking: Mutex<Option<Value>>,
    pub timing: TimingCell,
}

impl GeminiProvider {
    /// `GeminiProvider(model, api_key, base_url)` with `thinking="auto"` (`default_thinking(model)`).
    pub fn new(model: &str, api_key: Option<String>, base_url: &str) -> GeminiProvider {
        let model = model.strip_prefix("models/").unwrap_or(model).to_string();
        let thinking = default_thinking(&model);
        GeminiProvider::with_thinking(&model, api_key, base_url, thinking)
    }

    /// With an explicit thinking setting (None: the model's defaults).
    pub fn with_thinking(
        model: &str,
        api_key: Option<String>,
        base_url: &str,
        thinking: Option<Value>,
    ) -> GeminiProvider {
        let model = model.strip_prefix("models/").unwrap_or(model).to_string();
        GeminiProvider {
            name: format!("gemini:{model}"),
            model,
            key: api_key,
            base_url: base_url.to_string(),
            thinking: Mutex::new(thinking),
            timing: TimingCell::new(),
        }
    }

    /// The current thinking setting (None once a retry without it worked).
    pub fn thinking(&self) -> Option<Value> {
        self.thinking.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn has_key(&self) -> bool {
        self.key.as_deref().is_some_and(|k| !k.is_empty())
    }
}

fn tokens(v: Option<&Py>) -> Option<i64> {
    match v {
        Some(Py::Int(i)) => Some(*i),
        _ => None,
    }
}

/// `x.get(key, default)` then iterate it, with Python's errors for a value that is no dict or cannot be iterated.
fn items(v: &Py, key: &str) -> Result<Vec<Py>, PyErr> {
    match v.get(key)? {
        None => Ok(Vec::new()),
        Some(x) => x.iter(),
    }
}

impl Provider for GeminiProvider {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    /// Via inline audio parts; the MVP streams text only.
    fn supports_audio_in(&self) -> bool {
        true
    }

    /// Gemini writes points on a 0-1000 grid whatever the prompt asks; the brain converts them to the frame's pixels
    /// (commands.grid_to_frame).
    fn coordinate_space(&self) -> Option<String> {
        Some("norm1000".into())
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
                return Err(ProviderError::new("no Gemini API key (set GEMINI_API_KEY)").into());
            };
            let url = format!("{}/models/{}:streamGenerateContent?alt=sse", self.base_url, self.model);
            let hdrs = headers([("x-goog-api-key", key), ("content-type", "application/json")]);
            self.timing.reset();
            let mut payload = build_payload(messages, images, max_tokens, &self.thinking());
            let mut retried = false;
            loop {
                let mut yielded = false;
                let attempt: Result<(), StreamError> = async {
                    let events = sse_json(&url, hdrs.clone(), payload.clone(), Some(&self.timing), &self.base_url);
                    futures_util::pin_mut!(events);
                    while let Some(ev) = events.next().await {
                        let ev = Py::Dict(ev?);
                        if ev.has("error") {
                            let err = match ev.get("error")? {
                                Some(e @ Py::Dict(_)) => e.clone(),
                                _ => Py::Dict(Default::default()),
                            };
                            let status = err.get("status")?.cloned().unwrap_or(Py::Str("unknown".into()));
                            let message = crate::providers::pyjson::or(err.get("message")?, Py::Str(String::new()));
                            let detail = crate::redact::redact_provider_text(&py_str(&message), &[]);
                            let detail = starling_pycompat::text::prefix(&detail, 200);
                            let mut msg = format!("Gemini error: {}", py_str(&status));
                            if !detail.is_empty() {
                                msg.push_str(&format!(": {detail}"));
                            }
                            return Err(ProviderError::new(msg).into());
                        }
                        for cand in items(&ev, "candidates")? {
                            let content = cand.get("content")?.cloned().unwrap_or(Py::Dict(Default::default()));
                            for part in items(&content, "parts")? {
                                let text = part.get("text")?.cloned().unwrap_or(Py::None);
                                let thought = part.get("thought")?.is_some_and(Py::truthy);
                                if text.truthy() && !thought {
                                    self.timing.mark_token();
                                    // Any output rules out retrying the first request. Only a nonblank reply confirms
                                    // the fallback.
                                    if !yielded {
                                        yielded = !retried
                                            || match &text {
                                                Py::Str(s) => !is_space_str(s),
                                                other => return Err(PyErr::no_attribute(other, "isspace").into()),
                                            };
                                    }
                                    co.yield_(Ok(py_str(&text).into())).await;
                                }
                            }
                        }
                        if let Some(usage) = ev.get("usageMetadata")?
                            && usage.truthy()
                        {
                            let input = tokens(usage.get("promptTokenCount")?);
                            let output = tokens(usage.get("candidatesTokenCount")?);
                            let mut t = self.timing.lock();
                            t.input_tokens = input;
                            t.output_tokens = output;
                        }
                    }
                    Ok(())
                }
                .await;
                if let Err(exc) = attempt {
                    if exc.is_provider_error() && !yielded && _drop_thinking_for_retry(&mut payload, &exc) {
                        retried = true;
                        self.timing.reset();
                        continue;
                    }
                    return Err(exc);
                }
                if retried && yielded {
                    *self.thinking.lock().unwrap_or_else(|e| e.into_inner()) = None;
                }
                self.timing.mark_done();
                return Ok(());
            }
        })
    }
}

/// `create(model, config)`; Err is the ValueError of a bad base URL.
pub fn create(model: &str, config: &crate::config::Config) -> Result<GeminiProvider, String> {
    Ok(GeminiProvider::new(
        model,
        api_key(config, "gemini"),
        &config.base_url("gemini")?,
    ))
}
