//! Port of src/starling/act/ (Starling @ e369e3e, MIT): act/__init__.py is empty. The OS backends (act/quartz.py,
//! act/windows.py, act/ax.py, act/interrupt*.py) are the Swift and Rust clients' in Murmur; DryRunBackend is in
//! executor.rs.
pub mod events;
pub mod executor;
pub mod keys;
pub mod mapping;
