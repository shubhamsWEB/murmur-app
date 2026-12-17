//! Shared core of the Starling Windows and Linux clients.
//!
//! Everything here is OS-neutral and runs on any machine: the wire protocol,
//! the session, the command grammar and event planning, the safety and
//! privacy rules, and fake OS backends. The `starling-windows` and
//! `starling-linux` crates add the real capture, accessibility and input
//! backends behind the traits in [`backend`].

pub mod backend;
pub mod fakes;
pub mod lines;
pub mod media;
pub mod plan;
pub mod privacy;
pub use starling_protocol as protocol;
pub mod runner;
pub mod safety;
pub mod session;
pub mod transport;

pub use session::{Client, ClientConfig};
