//! Port of src/starling/decide/__init__.py (Starling @ e369e3e, MIT; shell/starling/LICENSE).
//!
//! Decider registry.
//!
//! Specs:
//!   local                          offline heuristics (default, no network)
//!   openai:gpt-6-luna              OpenAI Decisions API
//!   structured:<provider spec>     JSON answers from any provider, e.g.
//!                                  structured:openrouter:google/gemini-2.5-flash
//!   jev[:<model>]                  TypeSafe Jev (optional)
//!   jev:openrouter:<model>         Jev through OpenRouter's Decisions API,
//!                                  e.g. jev:openrouter:typesafe/jev-1.14
//!   nemotron[:<model>]             NVIDIA Nemotron 3.5 Decision on your own
//!                                  vLLM or SGLang server (text only, no key)
//!   sarvam[:<model>]               Murmur's: JSON answers from Sarvam (text only;
//!                                  structured:sarvam:<model>, sarvam-105b by default)
//!   murmur-cloud[:<model>]         the same through Murmur Cloud
//!
//! The Python imports the backend module by name and calls its `create(rest, config)`; here each module is a match
//! arm.
pub mod base;
pub mod fake;
pub mod jev;
pub mod local;
pub mod nemotron;
pub mod openai_decisions;
pub mod structured;
// Python's unicodedata (NFKC, casefold, categories) for local.rs, generated from the brain's Python.
pub mod pyunicode;
#[rustfmt::skip]
pub mod pyunicode_tables;

use std::sync::Arc;

use starling_pycompat::text::repr;

pub use base::{Answer, DecideError, Decider, Question};

use crate::config::{Config, split_spec};

/// `DECIDERS`: spec kind -> module name inside starling.decide.
pub const DECIDERS: &[(&str, &str)] = &[
    ("local", "local"),
    ("heuristic", "local"),
    ("none", "local"),
    ("fake", "fake"),
    ("openai", "openai_decisions"),
    ("openai-decisions", "openai_decisions"),
    ("decisions", "openai_decisions"),
    ("structured", "structured"),
    ("jev", "jev"),
    ("typesafe", "jev"),
    ("nemotron", "nemotron"),
];

/// Murmur's decider kinds next to the Python's table: `sarvam[:<model>]` and `murmur-cloud[:<model>]` are
/// `structured:` over the provider of the same spec.
pub const MURMUR_DECIDERS: &[(&str, &str)] = &[("sarvam", "structured_vendor"), ("murmur-cloud", "structured_vendor")];

/// `get_decider(spec, config)`: the decider the spec names (`config` None: the defaults). Err is the ValueError.
pub fn get_decider(spec: &str, config: Option<&Config>) -> Result<Arc<dyn Decider>, DecideError> {
    let default;
    let config = match config {
        Some(c) => c,
        None => {
            default = Config::default();
            &default
        }
    };
    let (kind, rest) = split_spec(spec);
    let Some(&(_, module)) = DECIDERS.iter().chain(MURMUR_DECIDERS).find(|(k, _)| *k == kind) else {
        let mut known: Vec<&str> = DECIDERS.iter().chain(MURMUR_DECIDERS).map(|(k, _)| *k).collect();
        known.sort_unstable();
        return Err(DecideError::value(format!(
            "unknown decider {}; known: {}",
            repr(&kind),
            known.join(", ")
        )));
    };
    Ok(match module {
        "local" => Arc::new(local::create(&rest, config)),
        "fake" => Arc::new(fake::create(&rest, config)?),
        "openai_decisions" => Arc::new(openai_decisions::create(&rest, config)?),
        "structured" => Arc::new(structured::create(&rest, config)?),
        "structured_vendor" => Arc::new(structured::create(&format!("{kind}:{rest}"), config)?),
        "jev" => Arc::new(jev::create(&rest, config)?),
        "nemotron" => Arc::new(nemotron::create(&rest, config)?),
        other => unreachable!("decide module {other}"),
    })
}
