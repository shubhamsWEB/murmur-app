//! Port of src/starling/providers/openrouter.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! OpenRouter: one key, most models. Any model id OpenRouter lists works, e.g.
//! openrouter:google/gemini-3.1-flash-lite or openrouter:qwen/qwen2.5-vl-72b-instruct.

use std::ops::Deref;

use serde_json::{Value, json};

use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, ToolSpec, api_key,
};
use crate::providers::http::client;
use crate::providers::openai_compatible::OpenAICompatibleProvider;

pub const DEFAULT_BASE_URL: &str = "https://openrouter.ai/api/v1";

/// `OpenRouterProvider(OpenAICompatibleProvider)`: derefs to the compatible adapter it extends.
pub struct OpenRouterProvider {
    pub inner: OpenAICompatibleProvider,
}

impl Deref for OpenRouterProvider {
    type Target = OpenAICompatibleProvider;

    fn deref(&self) -> &OpenAICompatibleProvider {
        &self.inner
    }
}

impl OpenRouterProvider {
    pub fn new(model: &str, api_key: Option<String>, base_url: &str) -> OpenRouterProvider {
        OpenRouterProvider {
            inner: OpenAICompatibleProvider::new(model, api_key, base_url, None, false, "").with_vendor("openrouter"),
        }
    }

    pub fn headers(&self) -> Result<Vec<(String, String)>, ProviderError> {
        if !self.inner.has_key() {
            return Err(ProviderError::new("no OpenRouter API key (set OPENROUTER_API_KEY)"));
        }
        let mut h = self.inner.headers();
        h.push(("x-title".into(), "Starling".into()));
        Ok(h)
    }

    pub fn payload(&self, messages: &[Message], images: &[Frame], max_tokens: i64) -> Value {
        let mut p = self.inner.payload(messages, images, max_tokens);
        if let Value::Object(m) = &mut p {
            // Keep latency low: no reasoning tokens unless the model requires them.
            m.insert("reasoning".into(), json!({"enabled": false}));
            m.insert("usage".into(), json!({"include": true}));
        }
        p
    }
}

impl Provider for OpenRouterProvider {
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
        _tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        self.inner.stream_with(
            move || self.headers().map_err(StreamError::from),
            move || self.payload(messages, images, max_tokens),
        )
    }
}

/// Public model list (no key needed): the `data` list of `GET {base_url}/models`.
pub async fn list_models(base_url: &str) -> Result<Value, StreamError> {
    let resp = client(base_url).get(&format!("{base_url}/models"), &[]).await?;
    resp.raise_for_status()?;
    let data = resp.json_py()?;
    match data.get("data")? {
        Some(v) => Ok(crate::providers::pyjson::to_value(v)),
        None => Ok(Value::Array(Vec::new())),
    }
}

/// `create(model, config)`; Err is the ValueError of a bad base URL.
pub fn create(model: &str, config: &crate::config::Config) -> Result<OpenRouterProvider, String> {
    Ok(OpenRouterProvider::new(
        model,
        api_key(config, "openrouter"),
        &config.base_url("openrouter")?,
    ))
}
