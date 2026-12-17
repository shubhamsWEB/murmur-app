//! Port of src/starling/point/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
//! shell/starling/LICENSE).
//!
//! Pointer lanes: a fast model that does the mouse work for one instruction.
//!
//! The planner (any provider) writes `point "Click the Search button"`. The brain
//! hands the instruction to the configured pointer, which watches the target
//! app's frames and returns ordinary command lines (move, click, double, drag,
//! scroll). Each line goes through the safety gate and the client like any other.
//!
//! ```text
//! pointer = ""                          off (default)
//! pointer = "dexter"                    dexter-server at STARLING_DEXTER_URL
//! pointer = "dexter:ws://host:8765/ws"  dexter-server at that URL
//! ```

pub mod dexter;
pub mod gestures;
pub mod wire;

use std::sync::Arc;

pub use dexter::{
    BoxFut, DexterConnect, DexterPointer, DexterSocket, Dispatch, Guard, PointResult, Pointer, PointerError,
    ShouldStop, SocketError, check_url, cleartext_remote,
};

use crate::config::{Config, split_spec};
use starling_pycompat::text;

/// The package version the pointer reports to the server (`starling-{__version__}`).
pub const PACKAGE_VERSION: &str = "starling-0.2.0";

pub fn pointer_url(spec: &str, cfg: &Config) -> Result<String, PointerError> {
    let (vendor, rest) = split_spec(spec);
    if vendor != "dexter" {
        return Err(PointerError(format!(
            "unknown pointer {} (use dexter or dexter:ws://host:port/ws)",
            text::repr(spec)
        )));
    }
    let url = if rest.is_empty() { cfg.dexter_url.clone() } else { rest };
    if url.is_empty() {
        return Err(PointerError(
            "pointer dexter needs STARLING_DEXTER_URL (for example ws://127.0.0.1:8770/ws)".into(),
        ));
    }
    check_url(&url)?;
    // check_url parsed it, so urlsplit cannot fail here.
    if cleartext_remote(&url).unwrap_or(true) && !cfg.dexter_allow_cleartext {
        return Err(PointerError(format!(
            "{url} would send app frames to another host unencrypted. Use wss:// or an SSH tunnel to a \
             127.0.0.1 port, or set STARLING_DEXTER_ALLOW_CLEARTEXT=1 on a network you trust"
        )));
    }
    Ok(url)
}

/// Python's `int(text)` for base 10: surrounding whitespace, a sign, decimal digits of any script, single
/// underscores between digits. The value as (negative, digits without leading zeros), or None for a ValueError.
pub fn py_int_text(s: &str) -> Option<(bool, String)> {
    let s = text::strip(s);
    let (neg, body) = match s.chars().next() {
        Some('-') => (true, &s[1..]),
        Some('+') => (false, &s[1..]),
        _ => (false, s),
    };
    let mut digits = String::new();
    let mut prev_digit = false;
    for c in body.chars() {
        if c == '_' {
            if !prev_digit {
                return None;
            }
            prev_digit = false;
            continue;
        }
        let d = text::digit_value(c)?;
        digits.push(char::from_digit(d, 10)?);
        prev_digit = true;
    }
    if digits.is_empty() || !prev_digit {
        return None;
    }
    let trimmed = digits.trim_start_matches('0');
    let digits = if trimmed.is_empty() {
        "0".to_string()
    } else {
        trimmed.to_string()
    };
    Some((neg && digits != "0", digits))
}

/// `int(text)` saturated to i64.
fn py_int(s: &str) -> Option<i64> {
    let (neg, digits) = py_int_text(s)?;
    let v: i64 = digits.parse().unwrap_or(i64::MAX);
    Some(if neg { -v } else { v })
}

/// The box of `cfg.pointer_guard_box` (x0, y0, x1, y1), None when unset. Values past i64 are saturated.
pub fn guard_box(cfg: &Config) -> Result<Option<(i64, i64, i64, i64)>, PointerError> {
    if cfg.pointer_guard_box.is_empty() {
        return Ok(None);
    }
    let bad = || PointerError("pointer_guard_box must be x0,y0,x1,y1".into());
    let parts: Vec<&str> = cfg.pointer_guard_box.split(',').collect();
    let vals: Vec<i64> = parts.iter().map(|p| py_int(p)).collect::<Option<_>>().ok_or_else(bad)?;
    let [x0, y0, x1, y1] = vals[..] else { return Err(bad()) };
    Ok(Some((x0, y0, x1, y1)))
}

/// privacy.check against cfg.pointer_guard_box, or None when unset.
pub fn guard_for(cfg: &Config) -> Result<Option<Guard>, PointerError> {
    let Some(bx) = guard_box(cfg)? else { return Ok(None) };
    let guard: Guard = Arc::new(move |jpeg: &[u8]| crate::privacy::check(jpeg, bx, crate::privacy::MAX_LIT_OUTSIDE));
    Ok(Some(guard))
}

/// The configured pointer, or None when it is off. `connect` opens its sockets (see [`DexterConnect`]).
pub fn get_pointer(
    spec: &str,
    cfg: &Config,
    connect: Option<Arc<dyn DexterConnect>>,
) -> Result<Option<DexterPointer>, PointerError> {
    if spec.is_empty() || matches!(text::lower(text::strip(spec)).as_str(), "off" | "none") {
        return Ok(None);
    }
    let mut p = DexterPointer::new(&pointer_url(spec, cfg)?)?;
    p.key = cfg.api_key("dexter");
    p.max_seconds = cfg.pointer_max_seconds;
    p.max_presses = cfg.pointer_max_presses;
    p.guard = guard_for(cfg)?;
    p.package_version = PACKAGE_VERSION.into();
    p.connect = connect;
    Ok(Some(p))
}
