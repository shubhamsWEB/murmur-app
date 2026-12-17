//! Port of src/starling/act/keys.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Key names -> macOS virtual key codes (ANSI layout) and modifier flags.
//! Pure data, no OS calls, so the parser and tests can use it anywhere.
//!
//! The names, aliases and combos are Starling's own Rust port (`starling_lines::keys`), re-exported here; this module
//! adds what keys.py has beyond them: the key codes, the modifier flags, `flags_for`, and `normalize_key` /
//! `parse_combo` reading `sys.platform` as the Python does ([`crate::platforms::sys_platform`]).

pub use starling_lines::keys::{ALIASES, KEY_NAMES, MODIFIERS, is_key, is_modifier};

/// `KEY_CODES`, in the Python dict's order.
pub const KEY_CODES: &[(&str, i64)] = &[
    // letters
    ("a", 0),
    ("s", 1),
    ("d", 2),
    ("f", 3),
    ("h", 4),
    ("g", 5),
    ("z", 6),
    ("x", 7),
    ("c", 8),
    ("v", 9),
    ("b", 11),
    ("q", 12),
    ("w", 13),
    ("e", 14),
    ("r", 15),
    ("y", 16),
    ("t", 17),
    ("o", 31),
    ("u", 32),
    ("i", 34),
    ("p", 35),
    ("l", 37),
    ("j", 38),
    ("k", 40),
    ("n", 45),
    ("m", 46),
    // digits
    ("1", 18),
    ("2", 19),
    ("3", 20),
    ("4", 21),
    ("6", 22),
    ("5", 23),
    ("9", 25),
    ("7", 26),
    ("8", 28),
    ("0", 29),
    // punctuation
    ("=", 24),
    ("+", 24),
    ("-", 27),
    ("]", 30),
    ("[", 33),
    ("'", 39),
    (";", 41),
    ("\\", 42),
    (",", 43),
    ("/", 44),
    (".", 47),
    ("`", 50),
    // named keys
    ("return", 36),
    ("tab", 48),
    ("space", 49),
    ("delete", 51),
    ("escape", 53),
    ("forwarddelete", 117),
    ("home", 115),
    ("end", 119),
    ("pageup", 116),
    ("pagedown", 121),
    ("left", 123),
    ("right", 124),
    ("down", 125),
    ("up", 126),
    ("help", 114),
    ("capslock", 57),
    ("f1", 122),
    ("f2", 120),
    ("f3", 99),
    ("f4", 118),
    ("f5", 96),
    ("f6", 97),
    ("f7", 98),
    ("f8", 100),
    ("f9", 101),
    ("f10", 109),
    ("f11", 103),
    ("f12", 111),
    ("volumeup", 72),
    ("volumedown", 73),
    ("mute", 74),
    // modifiers
    ("cmd", 55),
    ("shift", 56),
    ("option", 58),
    ("control", 59),
    ("fn", 63),
    ("rightcmd", 54),
    ("rightshift", 60),
    ("rightoption", 61),
    ("rightcontrol", 62),
];

/// `MODIFIER_FLAGS`, in the Python dict's order.
pub const MODIFIER_FLAGS: &[(&str, u64)] = &[
    ("shift", 0x0002_0000),
    ("control", 0x0004_0000),
    ("option", 0x0008_0000),
    ("cmd", 0x0010_0000),
    ("fn", 0x0080_0000),
    ("rightshift", 0x0002_0000),
    ("rightcontrol", 0x0004_0000),
    ("rightoption", 0x0008_0000),
    ("rightcmd", 0x0010_0000),
];

/// `KEY_CODES[name]`, or None for a name that is not a key.
pub fn key_code(name: &str) -> Option<i64> {
    KEY_CODES.iter().find(|(k, _)| *k == name).map(|(_, c)| *c)
}

/// `MODIFIER_FLAGS.get(name, 0)`.
pub fn modifier_flag(name: &str) -> u64 {
    MODIFIER_FLAGS.iter().find(|(k, _)| *k == name).map_or(0, |(_, f)| *f)
}

/// Does the brain read key names like a Windows brain (`sys.platform == "win32"`)?
pub fn windows_keys() -> bool {
    crate::platforms::sys_platform() == "win32"
}

/// The canonical key name, or None if unknown. On Windows the literal Delete key is forward delete, while
/// Backspace remains backspace (`delete`).
pub fn normalize_key(name: &str) -> Option<String> {
    starling_lines::keys::normalize_key(name, windows_keys())
}

/// "cmd+shift+t" -> ["cmd", "shift", "t"]; None if any key is unknown.
pub fn parse_combo(combo: &str) -> Option<Vec<String>> {
    starling_lines::keys::parse_combo(combo, windows_keys())
}

/// [`normalize_key`] for an explicit host (`windows_keys`: as on Windows).
pub fn normalize_key_as(name: &str, windows_keys: bool) -> Option<String> {
    starling_lines::keys::normalize_key(name, windows_keys)
}

/// [`parse_combo`] for an explicit host.
pub fn parse_combo_as(combo: &str, windows_keys: bool) -> Option<Vec<String>> {
    starling_lines::keys::parse_combo(combo, windows_keys)
}

pub fn flags_for<S: AsRef<str>>(keys: &[S]) -> u64 {
    keys.iter().fold(0, |f, k| f | modifier_flag(k.as_ref()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codes_flags_and_names_agree() {
        assert_eq!(KEY_CODES.len(), KEY_NAMES.len());
        for ((k, _), name) in KEY_CODES.iter().zip(KEY_NAMES) {
            assert_eq!(k, name);
        }
        assert_eq!(MODIFIER_FLAGS.len(), MODIFIERS.len());
        assert_eq!(flags_for(&["cmd", "shift", "t"]), 0x0012_0000);
        assert_eq!(key_code("t"), Some(17));
        assert_eq!(key_code("nope"), None);
    }

    #[test]
    fn delete_follows_the_host() {
        let _g = crate::platforms::as_brain_host("windows");
        assert_eq!(normalize_key("Delete").as_deref(), Some("forwarddelete"));
        let _m = crate::platforms::as_brain_host("macos");
        assert_eq!(normalize_key("Delete").as_deref(), Some("delete"));
        assert_eq!(
            parse_combo("ctrl+alt+del").unwrap(),
            ["control", "option", "forwarddelete"]
        );
    }
}
