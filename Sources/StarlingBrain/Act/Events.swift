// Port of starling/act/events.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): command -> list of OS input events. Pure, so dry-run and tests see exactly
// what live mode would post.
//
// StarlingCore has an `OSEvent`, `HeldState` and `EventPlanner` of its own (the Mac client's, on its own Command enum,
// typed keys and buttons, UTF-16 typing chunks); these are the brain's, as the Python has them: string kinds, Python's
// rounding, typing in chunks of 20 code points, a held state shared by reference.

import Foundation
import StarlingCore

/// `act.events.OSEvent`
public struct OSEvent: Equatable, Sendable {
    /// mouse_move | mouse_down | mouse_up | mouse_drag | key_down | key_up | scroll | unicode | sleep
    public var kind: String
    public var x: Double?
    public var y: Double?
    public var button: String
    public var clickState: Int
    public var keycode: Int?
    public var key: String?
    public var flags: Int
    public var text: String?
    public var dx: Int
    public var dy: Int
    public var ms: Int

    public init(_ kind: String, _ x: Double? = nil, _ y: Double? = nil, button: String = "left", clickState: Int = 1,
                keycode: Int? = nil, key: String? = nil, flags: Int = 0, text: String? = nil, dx: Int = 0, dy: Int = 0,
                ms: Int = 0)
    {
        self.kind = kind
        self.x = x
        self.y = y
        self.button = button
        self.clickState = clickState
        self.keycode = keycode
        self.key = key
        self.flags = flags
        self.text = text
        self.dx = dx
        self.dy = dy
        self.ms = ms
    }

    /// `describe()`: "mouse_down(10.0,20.0) left n=2 flags=0x100000".
    public func describe() -> String {
        func f1(_ v: Double?) -> String { v.map { STPy.formatFixed($0, 1) } ?? "None" }
        switch kind {
        case "mouse_move", "mouse_down", "mouse_up", "mouse_drag":
            let extra = kind != "mouse_move" ? " \(button)" : ""
            let cs = (kind == "mouse_down" || kind == "mouse_up") && clickState > 1 ? " n=\(clickState)" : ""
            let fl = flags != 0 ? " flags=0x\(STPy.hex(flags))" : ""
            let at = x == nil || y == nil ? "cursor" : "\(f1(x)),\(f1(y))"
            return "\(kind)(\(at))\(extra)\(cs)\(fl)"
        case "key_down", "key_up":
            let fl = flags != 0 ? " flags=0x\(STPy.hex(flags))" : ""
            return "\(kind)(\(key ?? "None")=0x\(STPy.hex(keycode ?? 0, width: 2)))\(fl)"
        case "scroll":
            return "scroll(\(f1(x)),\(f1(y)) dx=\(dx) dy=\(dy))"
        case "unicode":
            let t = text ?? ""
            return "unicode(\(STPy.repr(STPy.slice(t, 0, 40)))\(STPy.len(t) > 40 ? "..." : ""))"
        case "sleep":
            return "sleep(\(ms)ms)"
        default:
            return kind
        }
    }
}

/// `act.events.HeldState`: keys (in press order) and the mouse button the agent is holding. A class: the executor, the
/// loop and the session read and change the same one.
public final class HeldState: @unchecked Sendable, Equatable {
    public var keys: [String]
    public var button: String?

    public init(keys: [String] = [], button: String? = nil) {
        self.keys = keys
        self.button = button
    }

    /// `deepcopy(held)`
    public func copy() -> HeldState { HeldState(keys: keys, button: button) }

    /// `modifiers`: held keys that are modifiers, in press order.
    public var modifiers: [String] { keys.filter { STActKeys.modifiers.contains($0) } }

    /// `flags`
    public var flags: Int { STActKeys.flagsFor(modifiers) }

    /// `describe()`: "cmd, shift, mouse:left" or "none".
    public func describe() -> String {
        var parts = keys
        if let button, !button.isEmpty { parts.append("mouse:\(button)") }
        return parts.isEmpty ? "none" : parts.joined(separator: ", ")
    }

    public static func == (a: HeldState, b: HeldState) -> Bool { a.keys == b.keys && a.button == b.button }
}

/// Module-level names of starling/act/events.py.
public enum STActEvents {
    /// Pixels per scroll "line" in the screenshot space the model sees.
    public static let scrollPxPerLine = 40
    /// CGEventKeyboardSetUnicodeString handles up to 20 UTF-16 units (the Python cuts 20 code points).
    public static let typeChunk = 20

    /// `plan_events` raises ValueError for a pointer command without a frame mapping.
    public struct PlanError: Error, Equatable, CustomStringConvertible, Sendable {
        public var description: String
    }

    static func num(_ args: [String: STPyJSON], _ key: String) -> Double { args[key]?.number ?? 0 }

    /// `KEY_CODES[k]`, which raises KeyError (its text is the key's repr) for a key it does not know.
    static func code(_ k: String) throws -> Int {
        guard let c = STActKeys.keyCodes[k], STActKeys.isExactKey(k) else { throw PlanError(description: STPy.repr(k)) }
        return c
    }
    static func int(_ args: [String: STPyJSON], _ key: String, _ d: Int) -> Int {
        guard let v = args[key] else { return d }
        if case .int(let i) = v { return i }
        if case .bool(let b) = v { return b ? 1 : 0 }
        return v.number.map { Int($0) } ?? d
    }

    /// `plan_events(cmd, mapping, held)`: translate one command. Changes `held` for hold/release. Throws where the
    /// Python raises (a pointer command without a mapping; a frame of no pixels, Python's ZeroDivisionError).
    public static func planEvents(_ cmd: Command, _ mapping: Mapping?, _ held: HeldState) throws -> [OSEvent] {
        var args: [String: STPyJSON] = [:]
        for (k, v) in cmd.args { args[k] = v }
        return try planEvents(verb: cmd.verb, args: args, mapping: mapping, held: held)
    }

    /// `plan_events` on a command's verb and arguments.
    public static func planEvents(verb v: String, args a: [String: STPyJSON], mapping: Mapping?,
                                  held: HeldState) throws -> [OSEvent]
    {
        let f = held.flags
        if ["move", "click", "double", "scroll", "drag"].contains(v) && mapping == nil {
            throw PlanError(description: "pointer command without a frame mapping")
        }
        /// `a[key]`, which raises KeyError (its text the key's repr) when the command has no such argument.
        func req(_ key: String) throws -> STPyJSON {
            guard let v = a[key] else { throw PlanError(description: STPy.repr(key)) }
            return v
        }
        func n(_ key: String) throws -> Double { try req(key).number ?? 0 }
        /// `mapping.to_global(x, y)`, which divides by the shot size (ZeroDivisionError for a frame of no pixels).
        func g(_ x: Double, _ y: Double) throws -> (Double, Double) {
            let m = mapping!
            if m.shotW == 0 || m.shotH == 0 { throw PlanError(description: "float division by zero") }
            return m.toGlobal(x, y)
        }

        if v == "move" {
            let (x, y) = try g(try n("x"), try n("y"))
            if let b = held.button, !b.isEmpty {  // moving with a held button is a drag
                return [OSEvent("mouse_drag", x, y, button: b, flags: f)]
            }
            return [OSEvent("mouse_move", x, y, flags: f)]
        }

        if v == "click" || v == "double" {
            let (x, y) = try g(try n("x"), try n("y"))
            let button = a["button"]?.string ?? "left"
            let count = v == "double" ? 2 : int(a, "count", 1)
            var evs = [OSEvent("mouse_move", x, y, flags: f)]
            if count >= 1 {
                for n in 1...count {
                    evs.append(OSEvent("mouse_down", x, y, button: button, clickState: n, flags: f))
                    evs.append(OSEvent("mouse_up", x, y, button: button, clickState: n, flags: f))
                }
            }
            return evs
        }

        if v == "drag" {
            let (x1, y1) = try g(try n("x1"), try n("y1"))
            let (x2, y2) = try g(try n("x2"), try n("y2"))
            var evs = [OSEvent("mouse_move", x1, y1, flags: f), OSEvent("mouse_down", x1, y1, flags: f),
                       OSEvent("sleep", ms: 50)]
            let steps = 8
            for i in 1...steps {
                let di = Double(i), ds = Double(steps)
                evs.append(OSEvent("mouse_drag", x1 + (x2 - x1) * di / ds, y1 + (y2 - y1) * di / ds, flags: f))
                evs.append(OSEvent("sleep", ms: 12))
            }
            evs.append(OSEvent("mouse_up", x2, y2, flags: f))
            return evs
        }

        if v == "scroll" {
            let (x, y) = try g(try n("x"), try n("y"))
            // Model gives pixel deltas in screenshot space (positive dy = content moves down the page, i.e. scroll
            // down). CGEvent line units: negative = down.
            let dy = try n("dy")
            var linesY = dy != 0 ? -Int(STPy.round(dy / Double(scrollPxPerLine))) : 0
            let dx = try n("dx")
            var linesX = dx != 0 ? -Int(STPy.round(dx / Double(scrollPxPerLine))) : 0
            if dy != 0 && linesY == 0 { linesY = dy > 0 ? -1 : 1 }
            if dx != 0 && linesX == 0 { linesX = dx > 0 ? -1 : 1 }
            return [OSEvent("mouse_move", x, y, flags: f), OSEvent("scroll", x, y, flags: f, dx: linesX, dy: linesY)]
        }

        if v == "type" {
            let text = Array((try req("text").string ?? "").unicodeScalars)
            var evs: [OSEvent] = []
            var i = 0
            while i < text.count {
                evs.append(OSEvent("unicode", flags: f, text: STPy.string(text[i..<min(i + typeChunk, text.count)])))
                i += typeChunk
            }
            return evs
        }

        if v == "press" {
            let keys = (try req("keys").array ?? []).compactMap(\.string)
            let mods = keys.filter { STActKeys.modifiers.contains($0) }
            let mains = keys.filter { !STActKeys.modifiers.contains($0) }
            let flags = f | STActKeys.flagsFor(mods)
            var evs: [OSEvent] = []
            var acc = f
            for m in mods {
                acc |= STActKeys.flagsFor([m])
                evs.append(OSEvent("key_down", keycode: try code(m), key: m, flags: acc))
            }
            for k in mains {
                evs.append(OSEvent("key_down", keycode: try code(k), key: k, flags: flags))
                evs.append(OSEvent("key_up", keycode: try code(k), key: k, flags: flags))
            }
            for m in mods.reversed() {
                acc &= ~STActKeys.flagsFor([m]) | f
                evs.append(OSEvent("key_up", keycode: try code(m), key: m, flags: acc))
            }
            return evs
        }

        if v == "hold" || v == "release" {
            let k = try req("key").string ?? ""
            if v == "hold" && k == "mouse" {
                if let b = held.button, !b.isEmpty { return [] }
                held.button = a["button"]?.string ?? "left"
                return [OSEvent("mouse_down", button: held.button!, flags: f)]
            }
            if v == "release" && k == "mouse" {
                guard let b = held.button, !b.isEmpty else { return [] }
                held.button = nil
                return [OSEvent("mouse_up", button: b, flags: f)]
            }
            if v == "hold" {
                if held.keys.contains(k) { return [] }
                held.keys.append(k)
                return [OSEvent("key_down", keycode: try code(k), key: k, flags: held.flags)]
            }
            if k == "all" { return releaseAll(held) }
            guard let i = held.keys.firstIndex(of: k) else { return [] }
            held.keys.remove(at: i)
            return [OSEvent("key_up", keycode: try code(k), key: k, flags: held.flags)]
        }

        if v == "wait" {
            _ = try req("ms")
            return [OSEvent("sleep", ms: int(a, "ms", 0))]
        }

        return []  // say, done, note, task, inspect: no OS input
    }

    /// `release_all(held)`: the mouse button first, then keys in reverse press order. (A key the Python's KEY_CODES
    /// does not know, which only a failed `hold` can leave held, gets no keycode here; the Python raises KeyError.)
    public static func releaseAll(_ held: HeldState) -> [OSEvent] {
        var evs: [OSEvent] = []
        if let b = held.button, !b.isEmpty {
            evs.append(OSEvent("mouse_up", button: b))
            held.button = nil
        }
        while let k = held.keys.popLast() {
            evs.append(OSEvent("key_up", keycode: STActKeys.keyCodes[k], key: k, flags: held.flags))
        }
        return evs
    }
}
