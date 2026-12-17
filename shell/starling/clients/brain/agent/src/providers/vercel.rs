//! Port of src/starling/providers/vercel.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Vercel AI Gateway: one key (AI_GATEWAY_API_KEY), models from many labs.
//!
//! Spec `vercel:<provider/model>`, e.g. `vercel:google/gemini-3.1-flash-lite`. The gateway speaks OpenAI Chat
//! Completions at https://ai-gateway.vercel.sh/v1, so frames travel as `image_url` parts. There is no default model
//! yet: the spec must name one.
//!
//! Starling drives models with command lines (the brain grammar). When the brain passes tools, they are sent as OpenAI
//! function tools, and a streamed tool call comes back as one command line (`click 120 340`), so it goes through the
//! same parser and safety gate as text.

use std::collections::BTreeMap;
use std::ops::Deref;

use futures_util::StreamExt;
use serde_json::{Value, json};

use crate::commands::quote;
use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, ToolSpec, api_key, text_stream,
};
use crate::providers::http::sse_json;
use crate::providers::openai_compatible::{OpenAICompatibleProvider, chat_event};
use crate::providers::pyjson::{Py, PyDict, PyErr, float_repr, loads, py_int, py_str};

pub const BASE_URL: &str = "https://ai-gateway.vercel.sh/v1";
pub const KEY_ENV: &str = "AI_GATEWAY_API_KEY";
/// Tool arguments that already hold a whole command line.
const LINE_ARGS: [&str; 2] = ["line", "command"];

fn _arg(value: &Py) -> String {
    match value {
        Py::Bool(b) => (if *b { "true" } else { "false" }).into(),
        Py::Float(f) if f.is_finite() && f.fract() == 0.0 => {
            if *f == 0.0 {
                "0".into()
            } else {
                format!("{f:.0}")
            }
        }
        Py::Float(f) => float_repr(*f),
        Py::Int(i) => i.to_string(),
        Py::BigInt(s) => s.clone(),
        other => quote(&py_str(other)),
    }
}

/// The keys of the tool's declared `properties`, in order (`list(spec.parameters.get("properties") or {})`).
fn declared(spec: Option<&ToolSpec>) -> Vec<Py> {
    let Some(spec) = spec else { return Vec::new() };
    match spec.parameters.get("properties") {
        Some(Value::Object(m)) if !m.is_empty() => m.keys().map(|k| Py::Str(k.clone())).collect(),
        Some(Value::Array(a)) if !a.is_empty() => a.iter().map(crate::providers::pyjson::from_value).collect(),
        Some(Value::String(s)) if !s.is_empty() => s.chars().map(|c| Py::Str(c.to_string())).collect(),
        _ => Vec::new(),
    }
}

/// One command line for a function call: the verb, then its arguments in the order the tool declares them (numbers
/// bare, text quoted).
pub fn tool_call_line(name: &str, arguments: &str, tools: &[ToolSpec]) -> String {
    let name = starling_pycompat::text::strip(name);
    let args = if starling_pycompat::text::strip(arguments).is_empty() {
        PyDict::new()
    } else {
        match loads(arguments) {
            Ok(Py::Dict(d)) => d,
            _ => PyDict::new(),
        }
    };
    for key in LINE_ARGS {
        if let Some(Py::Str(line)) = args.get(key)
            && args.len() == 1
        {
            return starling_pycompat::text::strip(line).to_string();
        }
    }
    let spec = tools.iter().find(|t| t.name == name);
    let mut order: Vec<Py> = declared(spec);
    for (k, _) in &args.0 {
        if !order.iter().any(|o| o.as_str() == Some(k)) {
            order.push(Py::Str(k.clone()));
        }
    }
    let mut parts = vec![name.to_string()];
    for k in &order {
        let Some(k) = k.as_str() else { continue };
        match args.get(k) {
            Some(Py::None) | None => {}
            Some(v) => parts.push(_arg(v)),
        }
    }
    parts.join(" ")
}

/// `VercelProvider(OpenAICompatibleProvider)`: derefs to the compatible adapter it extends.
pub struct VercelProvider {
    pub inner: OpenAICompatibleProvider,
}

impl Deref for VercelProvider {
    type Target = OpenAICompatibleProvider;

    fn deref(&self) -> &OpenAICompatibleProvider {
        &self.inner
    }
}

impl VercelProvider {
    pub fn new(model: &str, api_key: Option<String>, base_url: &str) -> VercelProvider {
        VercelProvider {
            inner: OpenAICompatibleProvider::new(model, api_key, base_url, None, false, "").with_vendor("vercel"),
        }
    }

    pub fn headers(&self) -> Result<Vec<(String, String)>, ProviderError> {
        if !self.inner.has_key() {
            return Err(ProviderError::new(format!("no Vercel AI Gateway key (set {KEY_ENV})")));
        }
        Ok(self.inner.headers())
    }

    pub fn payload(&self, messages: &[Message], images: &[Frame], max_tokens: i64) -> Value {
        self.inner.payload(messages, images, max_tokens)
    }

    pub fn request(&self, messages: &[Message], images: &[Frame], tools: &[ToolSpec], max_tokens: i64) -> Value {
        let mut p = self.payload(messages, images, max_tokens);
        if !tools.is_empty()
            && let Value::Object(m) = &mut p
        {
            let tools: Vec<Value> = tools
                .iter()
                .map(|t| {
                    let empty = match &t.parameters {
                        Value::Object(o) => o.is_empty(),
                        Value::Null => true,
                        Value::Array(a) => a.is_empty(),
                        Value::String(s) => s.is_empty(),
                        Value::Bool(b) => !b,
                        Value::Number(n) => n.as_f64() == Some(0.0),
                    };
                    let parameters =
                        if empty { json!({"type": "object", "properties": {}}) } else { t.parameters.clone() };
                    json!({"type": "function", "function": {"name": t.name, "description": t.description, "parameters": parameters}})
                })
                .collect();
            m.insert("tools".into(), Value::Array(tools));
            m.insert("tool_choice".into(), json!("auto"));
        }
        p
    }
}

/// `slot[field] += fn.get(field) or ""`, with Python's TypeError for a value that is no str.
fn append(slot: &mut String, value: Py) -> Result<(), PyErr> {
    match value {
        Py::Str(s) => {
            slot.push_str(&s);
            Ok(())
        }
        v if !v.truthy() => Ok(()),
        v => Err(PyErr::new(
            "TypeError",
            format!("can only concatenate str (not \"{}\") to str", v.type_name()),
        )),
    }
}

impl Provider for VercelProvider {
    fn name(&self) -> String {
        self.inner.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        false
    }

    fn coordinate_space(&self) -> Option<String> {
        Some(self.inner.coordinate_space.clone())
    }

    fn timing(&self) -> Option<StreamTiming> {
        Some(self.inner.timing.get())
    }

    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        text_stream(move |co| async move {
            let inner = &self.inner;
            if inner.base_url.is_empty() {
                return Err(ProviderError::new("no base URL for vercel").into());
            }
            inner.timing.reset();
            // index -> (name, arguments)
            let mut calls: BTreeMap<i128, (String, String)> = BTreeMap::new();
            let url = format!("{}/chat/completions", inner.base_url);
            let hdrs = self.headers()?;
            let payload = self.request(messages, images, tools, max_tokens);
            let events = sse_json(&url, hdrs, payload, Some(&inner.timing), &inner.base_url);
            futures_util::pin_mut!(events);
            while let Some(ev) = events.next().await {
                let ev = Py::Dict(ev?);
                chat_event(&ev, "vercel", &inner.timing, &co, |delta| {
                    let tool_calls = crate::providers::pyjson::or(delta.get("tool_calls")?, Py::List(Vec::new()));
                    for tc in tool_calls.iter()? {
                        let index = match tc.get("index")? {
                            Some(i) => py_int(i)?,
                            None => calls.len() as i128,
                        };
                        let slot = calls.entry(index).or_insert_with(|| (String::new(), String::new()));
                        let func = crate::providers::pyjson::or(tc.get("function")?, Py::Dict(PyDict::new()));
                        append(&mut slot.0, func.get("name")?.cloned().unwrap_or(Py::None))?;
                        append(&mut slot.1, func.get("arguments")?.cloned().unwrap_or(Py::None))?;
                    }
                    Ok(())
                })
                .await?;
            }
            for (name, arguments) in calls.values() {
                if !name.is_empty() {
                    inner.timing.mark_token();
                    let line = format!("\n{}\n", tool_call_line(name, arguments, tools));
                    co.yield_(Ok(line.into())).await;
                }
            }
            inner.timing.mark_done();
            Ok::<(), StreamError>(())
        })
    }
}

/// `create(model, config)`; Err is the ValueError of a bad base URL.
pub fn create(model: &str, config: &crate::config::Config) -> Result<VercelProvider, String> {
    let base_url = config.base_url("vercel")?;
    let base_url = if base_url.is_empty() {
        BASE_URL.to_string()
    } else {
        base_url
    };
    Ok(VercelProvider::new(model, api_key(config, "vercel"), &base_url))
}
