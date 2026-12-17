//! Port of src/starling/capture/__init__.py (Starling @ e369e3e, MIT).
//!
//! Screen capture: continuous, change-gated, downscaled, timestamped frames. In Murmur the clients capture
//! (capture/backends.py, capturer.py and displays*.py are theirs); the brain keeps the gate and the ring.
pub mod gate;
pub mod jpeg;
pub mod ring;

pub use gate::{ChangeGate, diff_score, downscale, encode_jpeg, fit_size};
pub use ring::FrameRing;
