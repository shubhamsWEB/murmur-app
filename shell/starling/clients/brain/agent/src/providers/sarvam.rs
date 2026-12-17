//! Sarvam's models as a planner and decider: `sarvam:<model>` (Sarvam's own API with the user's key) and
//! `murmur-cloud:<model>` (the same request through Murmur Cloud, with the sign-in token in place of a key).
//!
//! The request is the one Murmur's command router already sends (`ChatCompletions.sarvam` and `.cloud` in
//! Sources/AgentKit/Router.swift, `Router::Sarvam` and `Router::Cloud` in shell/src-tauri/src/ai/mod.rs): OpenAI's Chat
//! Completions at `<base>/chat/completions`, `authorization: Bearer <key or token>`, with reasoning off
//! (`reasoning_effort: "none"`). A model that refuses that with a 400 about reasoning is asked again without it, and
//! that is remembered for the model while the app runs. The body is otherwise the OpenAI-compatible adapter's
//! (`max_tokens`, `temperature`, `stream_options.include_usage`, all of which Sarvam and Murmur Cloud take).
//!
//! Sarvam's models read text only (Murmur: "OpenAI's models look at pictures; Sarvam's text models don't"). So no
//! screenshot is ever sent: when the brain hands over frames, they are left out and the last user message says so,
//! and the model works from the text, which is the element table (the app's accessibility elements with their
//! positions) when the client sends one. `supports_images()` is false, and a decider over it is `text_only`, so the
//! safety gate keeps its offline check as a floor.

use std::collections::HashMap;
use std::ops::Deref;
use std::sync::{LazyLock, Mutex};

use futures_util::StreamExt;
use serde_json::{Value, json};

use crate::config::{Config, Env};
use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, ToolSpec, app_key, text_stream,
};
use crate::providers::openai_compatible::OpenAICompatibleProvider;

/// Sarvam's API (`https://api.sarvam.ai/v2/chat/completions`).
pub const SARVAM_BASE_URL: &str = "https://api.sarvam.ai/v2";
/// Murmur Cloud's pass-through to Sarvam (`<Murmur Cloud>/sarvam/v2/chat/completions`). Another server: the base URL
/// `STARLING_MURMUR_CLOUD_BASE_URL` or `base_urls["murmur-cloud"]`, ending in `/sarvam/v2`.
pub const MURMUR_CLOUD_BASE_URL: &str = "https://cloud.usemurmur.live/sarvam/v2";
/// The model when the spec names none (`sarvam:`), as in Murmur.
pub const DEFAULT_MODEL: &str = "sarvam-105b";

/// Murmur's vendor names next to the Python's table: vendor -> adapter module.
pub const VENDORS: &[(&str, &str)] = &[("sarvam", "sarvam"), ("murmur-cloud", "sarvam")];

/// The environment variables read for the key, in order, before the app's own (the Keychain account of the same
/// name as the vendor: "sarvam", "murmur-cloud").
pub fn key_envs(vendor: &str) -> &'static [&'static str] {
    match vendor {
        "murmur-cloud" => &["MURMUR_CLOUD_TOKEN"],
        _ => &["SARVAM_API_KEY"],
    }
}

/// The default base URL for the vendor.
pub fn default_base_url(vendor: &str) -> &'static str {
    match vendor {
        "murmur-cloud" => MURMUR_CLOUD_BASE_URL,
        _ => SARVAM_BASE_URL,
    }
}

/// Added to the last user message when frames were left out.
pub const TEXT_ONLY_NOTE: &str = "(No screenshot is attached: this model reads text only. Work from the text above, \
                                  such as the listed elements and their @ positions.)";

/// One way of asking for little reasoning, best first: the configured effort ("none" unless config sets one), then
/// nothing about reasoning.
const STEPS: usize = 2;

/// The step each vendor and model settled on, for this run of the app.
static SETTLED: LazyLock<Mutex<HashMap<String, usize>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

/// Forget every settled step (tests).
pub fn reset_settled() {
    SETTLED.lock().unwrap_or_else(|e| e.into_inner()).clear();
}

/// A 400 that turns down the reasoning field ("reasoning_effort is not supported for this model").
pub fn refuses_reasoning(error: &StreamError) -> bool {
    let msg = error.message();
    matches!(error, StreamError::Provider(_)) && msg.starts_with("HTTP 400 ") && msg.to_lowercase().contains("reason")
}

pub struct SarvamProvider {
    pub inner: OpenAICompatibleProvider,
    /// The reasoning effort asked for first: config `reasoning_effort`, else "none".
    pub effort: String,
}

impl Deref for SarvamProvider {
    type Target = OpenAICompatibleProvider;

    fn deref(&self) -> &OpenAICompatibleProvider {
        &self.inner
    }
}

impl SarvamProvider {
    /// `vendor` is "sarvam" or "murmur-cloud" (its name in specs and errors); an empty `model` is [`DEFAULT_MODEL`]
    /// and an empty `effort` "none".
    pub fn new(vendor: &str, model: &str, api_key: Option<String>, base_url: &str, effort: &str) -> SarvamProvider {
        let model = if model.trim().is_empty() { DEFAULT_MODEL } else { model };
        let inner = OpenAICompatibleProvider::new(model, api_key, base_url, Some(vendor), false, "");
        let effort = effort.trim();
        SarvamProvider {
            inner,
            effort: if effort.is_empty() { "none" } else { effort }.to_string(),
        }
    }

    fn settled_key(&self) -> String {
        format!("{}|{}", self.inner.vendor, self.inner.model)
    }

    /// The reasoning step this model settled on (0 until a refusal).
    pub fn step(&self) -> usize {
        let settled = SETTLED.lock().unwrap_or_else(|e| e.into_inner());
        settled.get(&self.settled_key()).copied().unwrap_or(0).min(STEPS - 1)
    }

    fn settle(&self, step: usize) {
        SETTLED
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(self.settled_key(), step);
    }

    /// The key or token is needed: none is a plain error before anything is sent.
    pub fn headers(&self) -> Result<Vec<(String, String)>, ProviderError> {
        if !self.inner.has_key() {
            return Err(ProviderError::new(if self.inner.vendor == "murmur-cloud" {
                "not signed in to Murmur Cloud (sign in in Murmur's settings)"
            } else {
                "no Sarvam API key (add it in Murmur's settings or set SARVAM_API_KEY)"
            }));
        }
        Ok(self.inner.headers())
    }

    /// The messages as sent: with frames left out, the last user message says so.
    pub fn messages(&self, messages: &[Message], dropped_frames: bool) -> Vec<Message> {
        let mut out = messages.to_vec();
        if dropped_frames {
            match out.iter_mut().rev().find(|m| m.role == "user") {
                Some(last) if !last.content.is_empty() => {
                    last.content = format!("{}\n\n{TEXT_ONLY_NOTE}", last.content);
                }
                Some(last) => last.content = TEXT_ONLY_NOTE.to_string(),
                None => out.push(Message::user(TEXT_ONLY_NOTE)),
            }
        }
        out
    }

    /// The request body at reasoning `step`; never an image.
    pub fn payload(&self, messages: &[Message], max_tokens: i64, step: usize) -> Value {
        let mut p = self.inner.payload(messages, &[], max_tokens);
        if let Value::Object(m) = &mut p
            && step == 0
        {
            m.insert("reasoning_effort".into(), json!(self.effort));
        }
        p
    }
}

impl Provider for SarvamProvider {
    fn name(&self) -> String {
        self.inner.name.clone()
    }

    fn supports_images(&self) -> bool {
        false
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
        text_stream(move |co| async move {
            let messages = self.messages(messages, !images.is_empty());
            let mut step = self.step();
            loop {
                let payload = self.payload(&messages, max_tokens, step);
                let mut inner = self
                    .inner
                    .stream_with(move || self.headers().map_err(StreamError::from), move || payload);
                let mut answered = false;
                let mut refused = false;
                while let Some(chunk) = inner.next().await {
                    match chunk {
                        Ok(c) => {
                            answered = true;
                            co.yield_(Ok(c)).await;
                        }
                        Err(e) if !answered && step + 1 < STEPS && refuses_reasoning(&e) => {
                            refused = true;
                            break;
                        }
                        Err(e) => return Err(e),
                    }
                }
                drop(inner);
                if refused {
                    step += 1;
                    continue;
                }
                self.settle(step);
                return Ok(());
            }
        })
    }
}

/// The key for `vendor`: the config's own environment variables for it when it names some, else
/// [`key_envs`], else the app's key (Murmur's Keychain or Credential Manager).
pub fn key(config: &Config, vendor: &str, env: &Env) -> Option<String> {
    if config.key_envs.contains_key(vendor) {
        return config.api_key_in(vendor, env).or_else(|| app_key(vendor));
    }
    for name in key_envs(vendor) {
        crate::redact::remember_env(name); // its value is scrubbed from provider errors
        if let Some(v) = env.get(name).filter(|v| !v.is_empty()) {
            return Some(v.to_string());
        }
    }
    app_key(vendor)
}

/// `create(model, config, vendor)`; Err is a bad base URL.
pub fn create(model: &str, config: &Config, vendor: &str) -> Result<SarvamProvider, String> {
    create_in(model, config, vendor, &Env::process())
}

/// [`create`] with the environment given.
pub fn create_in(model: &str, config: &Config, vendor: &str, env: &Env) -> Result<SarvamProvider, String> {
    let configured = config.base_url_in(vendor, env)?;
    let base_url = if configured.is_empty() {
        default_base_url(vendor).to_string()
    } else {
        configured
    };
    Ok(SarvamProvider::new(
        vendor,
        model,
        key(config, vendor, env),
        &base_url,
        &config.reasoning_effort,
    ))
}
