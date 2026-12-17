// Port of starling/act/keys.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): key names -> macOS virtual key codes (ANSI layout) and modifier flags.
// Pure data, so the parser and tests can use it anywhere.
//
// StarlingCore's `Keys` (the Mac client's) has the same codes and flags but not all of the brain's aliases (rightwin,
// rightalt, rightctrl), nor its Windows rule for "delete", and trims and lowercases with Foundation; this is the
// brain's table and reading, as the Python has them.

import Foundation
import StarlingCore

/// Module-level names of starling/act/keys.py.
public enum STActKeys {
    /// KEY_CODES
    public static let keyCodes: [String: Int] = [
        // letters
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45,
        "m": 46,
        // digits
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
        // punctuation
        "=": 24, "+": 24, "-": 27, "]": 30, "[": 33, "'": 39, ";": 41, "\\": 42, ",": 43, "/": 44, ".": 47, "`": 50,
        // named keys
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwarddelete": 117, "home": 115, "end": 119,
        "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126, "help": 114, "capslock": 57,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111, "volumeup": 72, "volumedown": 73, "mute": 74,
        // modifiers
        "cmd": 55, "shift": 56, "option": 58, "control": 59, "fn": 63, "rightcmd": 54, "rightshift": 60,
        "rightoption": 61, "rightcontrol": 62,
    ]

    /// ALIASES
    public static let aliases: [String: String] = [
        "command": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd", "⌘": "cmd",
        "rightwin": "rightcmd", "rightalt": "rightoption", "rightctrl": "rightcontrol",
        "alt": "option", "opt": "option", "⌥": "option",
        "ctrl": "control", "ctl": "control", "⌃": "control",
        "⇧": "shift",
        "enter": "return", "ret": "return", "↩": "return",
        "esc": "escape",
        "backspace": "delete", "bksp": "delete", "del": "forwarddelete",
        "pgup": "pageup", "pgdn": "pagedown", "page_up": "pageup", "page_down": "pagedown",
        "arrowleft": "left", "arrowright": "right", "arrowup": "up", "arrowdown": "down",
        "spacebar": "space", "minus": "-", "equal": "=", "equals": "=", "comma": ",", "period": ".", "slash": "/",
        "backslash": "\\", "semicolon": ";", "quote": "'", "backtick": "`", "grave": "`", "plus": "+",
    ]

    /// MODIFIER_FLAGS (CGEventFlags)
    public static let modifierFlags: [String: Int] = [
        "shift": 0x0002_0000, "control": 0x0004_0000, "option": 0x0008_0000, "cmd": 0x0010_0000, "fn": 0x0080_0000,
        "rightshift": 0x0002_0000, "rightcontrol": 0x0004_0000, "rightoption": 0x0008_0000, "rightcmd": 0x0010_0000,
    ]

    /// MODIFIERS
    public static let modifiers: Set<String> = Set(modifierFlags.keys)

    /// The brain's own OS is Windows (`sys.platform == "win32"`). Tests set it to read keys as either host does.
    nonisolated(unsafe) public static var hostIsWindows: Bool = {
        #if os(Windows)
            return true
        #else
            return false
        #endif
    }()

    /// `normalize_key(name)`: the canonical key name, or nil if unknown.
    public static func normalizeKey(_ name: String) -> String? {
        let k = STPy.lower(STPy.strip(name))
        if k.isEmpty { return nil }
        if STPy.len(k) == 1, isExactKey(k) { return k }
        // Keep the internal Quartz names stable across platforms. On Windows the literal Delete key is forward
        // delete, while Backspace remains 0x08.
        if hostIsWindows, k == "delete" { return "forwarddelete" }
        let a = aliases.first(where: { STPy.eq($0.key, k) })?.value ?? k
        return isExactKey(a) ? a : nil
    }

    /// A dictionary hit by code point (Swift's String equality would also accept a canonically equal spelling).
    static func isExactKey(_ k: String) -> Bool {
        keyCodes.keys.contains { STPy.eq($0, k) }
    }

    /// `parse_combo(combo)`: "cmd+shift+t" -> ["cmd", "shift", "t"]; nil if any key is unknown.
    public static func parseCombo(_ combo: String) -> [String]? {
        let text = STPy.strip(combo)
        if text == "+" { return nil }
        var parts = STPy.split(STPy.replace(text, " ", ""), "+")
        // "cmd++" means cmd and "+"; treat empty trailing part as "+"
        if !parts.isEmpty, parts[parts.count - 1].isEmpty, STPy.endsWith(text, "++") {
            parts = Array(parts.dropLast(2)) + ["+"]
        }
        var keys: [String] = []
        for p in parts {
            if p.isEmpty { return nil }
            guard let n = normalizeKey(p) else { return nil }
            keys.append(n)
        }
        return keys.isEmpty ? nil : keys
    }

    /// `flags_for(keys)`
    public static func flagsFor<S: Sequence>(_ keys: S) -> Int where S.Element == String {
        keys.reduce(0) { $0 | (modifierFlags[$1] ?? 0) }
    }
}
