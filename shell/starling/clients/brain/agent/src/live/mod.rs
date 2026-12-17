//! Port of src/starling/live/ (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Live mode: one always-on realtime session (voice + screen) that acts through Starling line commands. See the Live
//! mode section of Starling's README.
pub mod agent;
pub mod base;
pub mod fake;
pub mod gemini;
pub mod openai;
pub mod qwen;
pub mod proxy;
pub mod resolve;
pub mod start;
pub mod ws;

use std::sync::Arc;

pub use agent::{LIVE_PROMPT, LiveAgent, TOOLS};
pub use base::{LiveBackend, LiveEvent, PRICES, PyErr, Usage};
pub use resolve::{Found, ProviderGrounder, Resolver, match_ax};

use crate::config::{Config, split_spec};

pub const DEFAULT_LIVE: &str = "gemini-live:gemini-4-live";
pub const LIVE_VENDORS: &[(&str, &str)] = &[
    ("gemini-live", "gemini"),
    ("gemini", "gemini"),
    ("openai-realtime", "openai"),
    ("realtime", "openai"),
    ("openai", "openai"),
    ("qwen", "qwen"),
    ("qwen-omni", "qwen"),
    ("dashscope", "qwen"),
    ("fake", "fake"),
];

/// `make_backend`'s keyword arguments (the session passes `silence_ms=cfg.live_silence_ms`).
#[derive(Debug, Clone, Copy, Default)]
pub struct MakeOptions {
    /// None: not passed (each backend's own default, 300).
    pub silence_ms: Option<i64>,
}

/// `make_backend(spec, config, **kw)` with the vendor's key and base URL looked up by `key` and `base_url` (the
/// config's: [`make_backend`]). Err: the Python's exception (ValueError for an unknown provider, ProviderError for a
/// missing key).
pub fn make_backend_with(
    spec: Option<&str>,
    key: &dyn Fn(&str) -> Option<String>,
    base_url: &dyn Fn(&str) -> Result<String, String>,
    opts: MakeOptions,
) -> Result<Arc<dyn LiveBackend>, PyErr> {
    let spec = spec.filter(|s| !s.is_empty()).unwrap_or(DEFAULT_LIVE);
    let (vendor, model) = split_spec(spec);
    let Some((_, module)) = LIVE_VENDORS.iter().find(|(v, _)| *v == vendor) else {
        let mut known: Vec<&str> = LIVE_VENDORS.iter().map(|(v, _)| *v).collect();
        known.sort();
        return Err(PyErr::new(
            "ValueError",
            format!(
                "unknown live provider {}; known: {}",
                starling_pycompat::text::repr(&vendor),
                known.join(", ")
            ),
        ));
    };
    let url = |vendor: &str| base_url(vendor).map_err(|e| PyErr::new("ValueError", e));
    let silence = opts.silence_ms.unwrap_or(300);
    Ok(match *module {
        "fake" => Arc::new(fake::create(&model, silence)),
        "gemini" => {
            let o = gemini::GeminiOptions {
                silence_ms: Some(silence),
                ..gemini::GeminiOptions::default()
            };
            let k = key("gemini");
            let u = url("gemini")?;
            Arc::new(gemini::create(&model, k.as_deref(), Some(&u), o)?)
        }
        "openai" => {
            let o = openai::RealtimeOptions {
                silence_ms: silence,
                ..openai::RealtimeOptions::default()
            };
            let k = key("openai");
            let u = url("openai")?;
            Arc::new(openai::create(&model, k.as_deref(), Some(&u), o)?)
        }
        _ => {
            let o = openai::RealtimeOptions {
                silence_ms: silence,
                ..openai::RealtimeOptions::default()
            };
            let k = key("dashscope");
            let u = url("dashscope")?;
            Arc::new(qwen::create(&model, k.as_deref(), Some(&u), o)?)
        }
    })
}

/// `make_backend(spec, config, **kw)`: keys from the environment the config names, then the app's key lookup.
pub fn make_backend(spec: Option<&str>, config: &Config, opts: MakeOptions) -> Result<Arc<dyn LiveBackend>, PyErr> {
    make_backend_with(
        spec,
        &|vendor| crate::providers::base::api_key(config, vendor),
        &|vendor| config.base_url(vendor),
        opts,
    )
}
