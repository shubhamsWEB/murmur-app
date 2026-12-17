//! Port of src/starling/providers/deepseek.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! DeepSeek Chat Completions (OpenAI format), streamed.
//!
//! `deepseek:deepseek-flash` always names the newest Flash model, which reads images. `deepseek-v4-pro` is text
//! only, so it cannot plan from the screen.

use std::ops::Deref;

use serde_json::{Value, json};

use crate::commands::NORM1000;
use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, ToolSpec, api_key,
};
use crate::providers::openai_compatible::OpenAICompatibleProvider;

/// `DeepSeekProvider(OpenAICompatibleProvider)`: derefs to the compatible adapter it extends.
pub struct DeepSeekProvider {
    pub inner: OpenAICompatibleProvider,
}

impl Deref for DeepSeekProvider {
    type Target = OpenAICompatibleProvider;

    fn deref(&self) -> &OpenAICompatibleProvider {
        &self.inner
    }
}

impl DeepSeekProvider {
    pub fn new(model: &str, api_key: Option<String>, base_url: &str) -> DeepSeekProvider {
        let mut inner =
            OpenAICompatibleProvider::new(model, api_key, base_url, None, false, "").with_vendor("deepseek");
        // Asked for pixels, deepseek-flash often misses vertically; on the 0-1000 grid it lands on the target.
        inner.coordinate_space = NORM1000.to_string();
        DeepSeekProvider { inner }
    }

    pub fn headers(&self) -> Result<Vec<(String, String)>, ProviderError> {
        if !self.inner.has_key() {
            return Err(ProviderError::new("no DeepSeek API key (set DEEPSEEK_API_KEY)"));
        }
        Ok(self.inner.headers())
    }

    pub fn payload(&self, messages: &[Message], images: &[Frame], max_tokens: i64) -> Value {
        let mut p = self.inner.payload(messages, images, max_tokens);
        if let Value::Object(m) = &mut p {
            // Thinking is on by default at high effort. It would delay the first command and can use up max_tokens
            // before any command is written.
            m.insert("thinking".into(), json!({"type": "disabled"}));
        }
        p
    }
}

impl Provider for DeepSeekProvider {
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

/// `create(model, config)`; Err is the ValueError of a bad base URL.
pub fn create(model: &str, config: &crate::config::Config) -> Result<DeepSeekProvider, String> {
    Ok(DeepSeekProvider::new(
        model,
        api_key(config, "deepseek"),
        &config.base_url("deepseek")?,
    ))
}
