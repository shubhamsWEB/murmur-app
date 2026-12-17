//! Port of src/starling/safety/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
//! shell/starling/LICENSE).
//!
//! Safety: allow/deny rules, decider risk scores, confirmations, kill switch.
pub mod gate;
pub mod killswitch;

pub use gate::{SafetyGate, Verdict, terminal_confirm};
pub use killswitch::KillSwitch;
