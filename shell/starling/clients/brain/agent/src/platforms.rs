//! Port of src/starling/platforms.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! The client's OS, from `platform` in session.create: macos, windows, linux.
//!
//! It decides which keyboard the planner writes for (ctrl shortcuts on Windows
//! and Linux, where `cmd` is the Windows or Super key), which key combos the
//! safety gate treats as deleting or as plain navigation, and which shell text
//! it denies. A client that names no platform gets the brain's own OS.
//!
//! The brain's own OS is Python's `sys.platform`. Here it is [`sys_platform`]: the OS this build runs on, unless the
//! embedding app sets another for the process ([`set_brain_host`]) or a test pins one for its thread
//! ([`as_brain_host`], tests/brain_host.py's helper of the same name, which also sets what `act/keys.py` reads).

use std::cell::Cell;
use std::sync::Mutex;

pub const PLATFORMS: [&str; 3] = ["macos", "windows", "linux"];
pub const PLATFORM_NAMES: [(&str, &str); 3] = [("macos", "macOS"), ("windows", "Windows"), ("linux", "Linux")];

/// `PLATFORM_NAMES[platform]`.
pub fn platform_name(platform: &str) -> Option<&'static str> {
    PLATFORM_NAMES.iter().find(|(k, _)| *k == platform).map(|(_, v)| *v)
}

/// What `sys.platform` says on each OS the brain runs on (tests/brain_host.py SYS_PLATFORM).
pub fn sys_platform_for(platform: &str) -> Option<&'static str> {
    match platform {
        "macos" => Some("darwin"),
        "windows" => Some("win32"),
        "linux" => Some("linux"),
        _ => None,
    }
}

static PROCESS_HOST: Mutex<Option<&'static str>> = Mutex::new(None);

thread_local! {
    static THREAD_HOST: Cell<Option<&'static str>> = const { Cell::new(None) };
}

fn build_sys_platform() -> &'static str {
    if cfg!(windows) {
        "win32"
    } else if cfg!(target_os = "macos") {
        "darwin"
    } else {
        "linux"
    }
}

/// `sys.platform` of the brain: "darwin", "win32" or "linux".
pub fn sys_platform() -> &'static str {
    if let Some(p) = THREAD_HOST.with(Cell::get) {
        return p;
    }
    if let Some(p) = *PROCESS_HOST.lock().unwrap_or_else(|e| e.into_inner()) {
        return p;
    }
    build_sys_platform()
}

/// Read key names and the brain's own OS as on `platform` ("macos", "windows", "linux") for the whole process, or
/// as on this build's OS again with None. For an embedding app whose brain serves one OS.
pub fn set_brain_host(platform: Option<&str>) -> Result<(), String> {
    let value = match platform {
        None => None,
        Some(p) => {
            Some(sys_platform_for(p).ok_or_else(|| format!("unknown platform {}", starling_pycompat::text::repr(p)))?)
        }
    };
    *PROCESS_HOST.lock().unwrap_or_else(|e| e.into_inner()) = value;
    Ok(())
}

/// Restores the thread's previous brain host when dropped.
pub struct BrainHostGuard {
    previous: Option<&'static str>,
}

impl Drop for BrainHostGuard {
    fn drop(&mut self) {
        THREAD_HOST.with(|h| h.set(self.previous));
    }
}

/// tests/brain_host.py `as_brain_host`: the brain reads key names and its own OS as on `platform`, on this thread,
/// until the guard is dropped. Panics on an unknown platform (a test mistake).
pub fn as_brain_host(platform: &str) -> BrainHostGuard {
    let name = sys_platform_for(platform).unwrap_or_else(|| panic!("unknown platform {platform:?}"));
    let previous = THREAD_HOST.with(|h| h.replace(Some(name)));
    BrainHostGuard { previous }
}

/// The brain's own OS: Windows when it runs there, else macOS.
pub fn local_platform() -> &'static str {
    if sys_platform() == "win32" { "windows" } else { "macos" }
}

/// The platform a client named, or the brain's own OS when it named none.
pub fn resolve_platform(platform: Option<&str>) -> Result<String, String> {
    match platform {
        None => Ok(local_platform().to_string()),
        Some(p) if PLATFORMS.contains(&p) => Ok(p.to_string()),
        Some(p) => Err(format!("unknown platform {}", starling_pycompat::text::repr(p))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_and_pins_the_host() {
        assert_eq!(resolve_platform(Some("linux")).unwrap(), "linux");
        assert_eq!(resolve_platform(Some("beos")).unwrap_err(), "unknown platform 'beos'");
        {
            let _g = as_brain_host("windows");
            assert_eq!(local_platform(), "windows");
            assert_eq!(resolve_platform(None).unwrap(), "windows");
            let _h = as_brain_host("linux");
            assert_eq!(local_platform(), "macos");
            assert_eq!(sys_platform(), "linux");
        }
        assert_eq!(sys_platform(), build_sys_platform());
    }
}
