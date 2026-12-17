//! Starling's brain, ported from Python (src/starling/, Starling @ e369e3e, MIT, Copyright (c) 2026 Starling
//! contributors; shell/starling/LICENSE) into Rust for Murmur on Windows. One Rust module per Python module, same names:
//! `starling.safety.gate` is `starling_brain::safety::gate`. The Python brain is the reference; the tests hold the port
//! to it with fixtures recorded from the Python (tests/fixtures). Plan and conventions: docs/starling-port/PLAN.md.
//!
//! The line grammar, key names and draw lines (`starling_lines`), the gate's pure rules (`starling_gate`) and Python's
//! text rules (`starling_pycompat`) were already ported by Starling; this crate builds on them.

pub mod types;
pub mod clock;
pub mod telemetry;
pub mod platforms;
pub mod privacy;
pub mod redact;
pub mod config;
pub mod app_notes;
pub mod catalog;
pub mod elements;
pub mod instant;
pub mod open_links;
pub mod commands;
pub mod draw;
pub mod act;
pub mod capture;
pub mod safety;
pub mod decide;
pub mod providers;
pub mod tasks;
pub mod brain;
/// Murmur: the assistant's name (in starling-lines, which its line-grammar messages need too).
pub use starling_lines::brand;
pub mod server;
pub mod mcp;
pub mod cli;
pub mod live;
pub mod audio;
pub mod point;
