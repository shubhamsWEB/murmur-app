//! Murmur: the assistant's name in what users and models read (the planner and Live prompts, the safety gate's
//! reasons, a few errors). Starling's by default, so every recorded fixture reads as before; Murmur sets "Murmur".

use std::sync::RwLock;

/// The name the texts were written with.
pub const DEFAULT: &str = "Starling";

fn slot() -> &'static RwLock<Option<String>> {
    static SLOT: RwLock<Option<String>> = RwLock::new(None);
    &SLOT
}

/// The assistant's name now.
pub fn name() -> String {
    slot()
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
        .unwrap_or_else(|| DEFAULT.to_string())
}

/// Set the assistant's name (process-wide). An empty name goes back to the default.
pub fn set_name(name: &str) {
    let name = name.trim();
    *slot().write().unwrap_or_else(|e| e.into_inner()) =
        (!name.is_empty() && name != DEFAULT).then(|| name.to_string());
}

/// `text`, written with the default name, with the name now.
pub fn named(text: &str) -> String {
    let n = name();
    if n == DEFAULT {
        text.to_string()
    } else {
        text.replace(DEFAULT, &n)
    }
}
