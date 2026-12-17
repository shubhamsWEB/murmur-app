//! Port of src/starling/providers/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Provider registry: "vendor:model" -> Provider instance.
//!
//! The Python imports each adapter module lazily and calls its `create(model, config)`; here each vendor's module is a
//! match arm. `get_provider` gives the provider as `Arc<dyn Provider>`; [`build`] gives the concrete adapter (to read
//! its fields, as the Python's tests do). The embedding app may add its own vendor names for an adapter module
//! ([`register_vendor`]), next to Python's table, which stays as it is. Murmur's own vendors are built in beside it
//! ([`sarvam::VENDORS`]: `sarvam:<model>` and `murmur-cloud:<model>`).
pub mod anthropic;
pub mod base;
pub mod chatgpt;
pub mod deepseek;
pub mod fake;
pub mod gemini;
pub mod gemini_computer_use;
pub mod gemini_live;
pub mod http;
pub mod openai_compatible;
pub mod openai_realtime;
pub mod openai_responses;
pub mod openrouter;
pub mod pyjson;
pub mod sarvam;
pub mod vercel;

use std::sync::{Arc, RwLock};

use starling_pycompat::text::repr;

pub use base::{Delta, Frame, Message, Provider, ProviderError, StreamChunk, StreamError, StreamTiming, ToolSpec};

use crate::config::{Config, split_spec};

/// vendor alias -> module name inside starling.providers
pub const VENDORS: &[(&str, &str)] = &[
    ("openai", "openai_responses"),
    ("openai-responses", "openai_responses"),
    ("openai-realtime", "openai_realtime"),
    ("realtime", "openai_realtime"),
    ("anthropic", "anthropic"),
    ("claude", "anthropic"),
    ("gemini", "gemini"),
    ("google", "gemini"),
    ("gemini-live", "gemini_live"),
    ("gemini-computer-use", "gemini_computer_use"),
    ("openrouter", "openrouter"),
    ("deepseek", "deepseek"),
    ("vercel", "vercel"),
    ("openai-compatible", "openai_compatible"),
    ("ollama", "openai_compatible"),
    ("lmstudio", "openai_compatible"),
    ("vllm", "openai_compatible"),
    ("chatgpt", "chatgpt"),
    ("codex", "chatgpt"),
    ("fake", "fake"),
];

fn app_vendors() -> &'static RwLock<Vec<(String, String)>> {
    static APP: RwLock<Vec<(String, String)>> = RwLock::new(Vec::new());
    &APP
}

/// Add a vendor name of the app's own for one of the adapter modules (e.g. "murmur-cloud" -> "openai_compatible").
/// A name already in [`VENDORS`] or [`sarvam::VENDORS`] is left as it is.
pub fn register_vendor(alias: &str, module: &str) {
    let alias = alias.trim().to_lowercase();
    if alias.is_empty() || VENDORS.iter().chain(sarvam::VENDORS).any(|(v, _)| *v == alias) {
        return;
    }
    let mut app = app_vendors().write().unwrap_or_else(|e| e.into_inner());
    app.retain(|(v, _)| *v != alias);
    app.push((alias, module.to_string()));
}

/// Remove a name [`register_vendor`] added.
pub fn unregister_vendor(alias: &str) {
    let alias = alias.trim().to_lowercase();
    app_vendors()
        .write()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|(v, _)| *v != alias);
}

/// `VENDORS.get(vendor)`, then Murmur's, then the app's names.
pub fn vendor_module(vendor: &str) -> Option<String> {
    if let Some((_, m)) = VENDORS.iter().chain(sarvam::VENDORS).find(|(v, _)| *v == vendor) {
        return Some(m.to_string());
    }
    let app = app_vendors().read().unwrap_or_else(|e| e.into_inner());
    app.iter().find(|(v, _)| v == vendor).map(|(_, m)| m.clone())
}

/// Every known vendor name, sorted.
pub fn known_vendors() -> Vec<String> {
    let mut names: Vec<String> = VENDORS
        .iter()
        .chain(sarvam::VENDORS)
        .map(|(v, _)| v.to_string())
        .collect();
    names.extend(
        app_vendors()
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .map(|(v, _)| v.clone()),
    );
    names.sort();
    names
}

/// The adapter `get_provider` built, as its own type.
pub enum Built {
    Anthropic(anthropic::AnthropicProvider),
    Gemini(gemini::GeminiProvider),
    OpenAIResponses(openai_responses::OpenAIResponses),
    OpenAICompatible(openai_compatible::OpenAICompatibleProvider),
    OpenRouter(openrouter::OpenRouterProvider),
    DeepSeek(deepseek::DeepSeekProvider),
    Vercel(vercel::VercelProvider),
    Fake(fake::FakeProvider),
    ChatGPT(chatgpt::ChatGPTProvider),
    Sarvam(sarvam::SarvamProvider),
    OpenAIRealtime(openai_realtime::OpenAIRealtime),
    GeminiComputerUse(gemini_computer_use::GeminiComputerUseProvider),
    GeminiLive(gemini_live::GeminiLiveProvider),
}

impl Built {
    /// The Python class name (`type(p).__name__`).
    pub fn class_name(&self) -> &'static str {
        match self {
            Built::Anthropic(_) => "AnthropicProvider",
            Built::Gemini(_) => "GeminiProvider",
            Built::OpenAIResponses(_) => "OpenAIResponses",
            Built::OpenAICompatible(_) => "OpenAICompatibleProvider",
            Built::OpenRouter(_) => "OpenRouterProvider",
            Built::DeepSeek(_) => "DeepSeekProvider",
            Built::Vercel(_) => "VercelProvider",
            Built::Fake(_) => "FakeProvider",
            Built::ChatGPT(_) => "ChatGPTProvider",
            Built::Sarvam(_) => "SarvamProvider",
            Built::OpenAIRealtime(_) => "OpenAIRealtime",
            Built::GeminiComputerUse(_) => "GeminiComputerUseProvider",
            Built::GeminiLive(_) => "GeminiLiveProvider",
        }
    }

    pub fn as_provider(&self) -> &dyn Provider {
        match self {
            Built::Anthropic(p) => p,
            Built::Gemini(p) => p,
            Built::OpenAIResponses(p) => p,
            Built::OpenAICompatible(p) => p,
            Built::OpenRouter(p) => p,
            Built::DeepSeek(p) => p,
            Built::Vercel(p) => p,
            Built::Fake(p) => p,
            Built::ChatGPT(p) => p,
            Built::Sarvam(p) => p,
            Built::OpenAIRealtime(p) => p,
            Built::GeminiComputerUse(p) => p,
            Built::GeminiLive(p) => p,
        }
    }

    pub fn into_arc(self) -> Arc<dyn Provider> {
        match self {
            Built::Anthropic(p) => Arc::new(p),
            Built::Gemini(p) => Arc::new(p),
            Built::OpenAIResponses(p) => Arc::new(p),
            Built::OpenAICompatible(p) => Arc::new(p),
            Built::OpenRouter(p) => Arc::new(p),
            Built::DeepSeek(p) => Arc::new(p),
            Built::Vercel(p) => Arc::new(p),
            Built::Fake(p) => Arc::new(p),
            Built::ChatGPT(p) => Arc::new(p),
            Built::Sarvam(p) => Arc::new(p),
            Built::OpenAIRealtime(p) => Arc::new(p),
            Built::GeminiComputerUse(p) => Arc::new(p),
            Built::GeminiLive(p) => Arc::new(p),
        }
    }
}

/// `get_provider(spec, config)` as the adapter's own type. Err is the ValueError's message.
pub fn build(spec: &str, config: Option<&Config>) -> Result<Built, String> {
    let default;
    let config = match config {
        Some(c) => c,
        None => {
            default = Config::default();
            &default
        }
    };
    let (vendor, model) = split_spec(spec);
    let Some(mod_name) = vendor_module(&vendor) else {
        return Err(format!(
            "unknown provider vendor {}; known: {}",
            repr(&vendor),
            known_vendors().join(", ")
        ));
    };
    if model.is_empty() && !["fake", "chatgpt", "codex", "sarvam", "murmur-cloud"].contains(&vendor.as_str()) {
        // chatgpt: = Codex's default model; sarvam: = sarvam-105b
        return Err(format!(
            "provider spec {} needs a model, e.g. {vendor}:<model>",
            repr(spec)
        ));
    }
    Ok(match mod_name.as_str() {
        "anthropic" => Built::Anthropic(anthropic::create(&model, config)?),
        "gemini" => Built::Gemini(gemini::create(&model, config)?),
        "openai_responses" => Built::OpenAIResponses(openai_responses::create(&model, config)?),
        "openai_compatible" => Built::OpenAICompatible(openai_compatible::create(&model, config, &vendor)?),
        "openrouter" => Built::OpenRouter(openrouter::create(&model, config)?),
        "deepseek" => Built::DeepSeek(deepseek::create(&model, config)?),
        "vercel" => Built::Vercel(vercel::create(&model, config)?),
        "fake" => Built::Fake(fake::create(&model, Some(config))?),
        "chatgpt" => Built::ChatGPT(chatgpt::create(&model, config)?),
        "sarvam" => Built::Sarvam(sarvam::create(&model, config, &vendor)?),
        "openai_realtime" => Built::OpenAIRealtime(openai_realtime::create(&model, config)?),
        "gemini_computer_use" => Built::GeminiComputerUse(gemini_computer_use::create(&model, config)?),
        "gemini_live" => Built::GeminiLive(gemini_live::create(&model, config)?),
        // gemini_live: the live wave's.
        other => {
            return Err(format!(
                "provider {} is not available in this build (starling.providers.{other})",
                repr(&vendor)
            ));
        }
    })
}

/// `get_provider(spec, config)`. Err is the ValueError's message.
pub fn get_provider(spec: &str, config: Option<&Config>) -> Result<Arc<dyn Provider>, String> {
    build(spec, config).map(Built::into_arc)
}
