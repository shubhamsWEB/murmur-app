// Port of starling/point/gestures.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Dexter step rows to Starling command lines (pure, no I/O).
//
// A Dexter step is a few mouse rows 33 ms apart, all aimed at one cursor
// target: (x, y) in 0..1 of the capture, left and right button levels, and a
// scroll level. The model picks one gesture per step (move, hold, click, double
// click, right click, scroll up, scroll down); `classify` reads it back from the
// rows. `Lane` turns gestures into ordinary Starling lines (`move`, `click`,
// `double`, `click X Y right`, `scroll`, `drag`), so they go through the same
// safety gate, modes and client executor as any planner line.
//
// A hold is never sent as a raw button press. It is remembered and sent as one
// `drag X1 Y1 X2 Y2` when Dexter lets go (or a `click` when it did not move), so
// a run that stops mid-hold leaves no button down in the target app.

import Foundation
import StarlingCore

public struct Gesture: Equatable, Sendable {
    /// move | hold | release | click | double | right | scroll
    public var kind: String
    /// 0..1 of the capture
    public var x: Double
    public var y: Double
    /// scroll: + up, - down (wheel lines). A Python int: here an integral Double (`int(scroll)` of a float is exactly
    /// that float's integer part, however large).
    public var ticks: Double

    public init(_ kind: String, _ x: Double, _ y: Double, ticks: Double = 0) {
        self.kind = kind
        self.x = x
        self.y = y
        self.ticks = ticks
    }
}

/// An error `classify` raises in the Python (`OverflowError`, `ValueError`, `IndexError`).
public struct GestureError: Error, Equatable, CustomStringConvertible, Sendable {
    /// "OverflowError: cannot convert float infinity to integer"
    public var description: String
}

/// Module-level names of starling/point/gestures.py.
public enum STPointGestures {
    /// smaller moves are not worth a command
    public static let moveMinPx = 3
    /// a hold released closer than this is a click
    public static let dragMinPx = 4
    /// one wheel line in Starling's scroll grammar (EventPlan.scrollPxPerLine)
    public static let scrollPx = 40

    /// Python's builtin `sum()` of floats (3.12+): Neumaier's compensated sum, the compensation added at the end unless
    /// it is zero or not finite.
    public static func pySum(_ values: [Double]) -> Double {
        guard let first = values.first else { return 0 }
        var f = 0.0 + first  // 0 + item: int 0 plus a float (-0.0 becomes 0.0)
        var c = 0.0
        for x in values.dropFirst() {
            let t = f + x
            if abs(f) >= abs(x) { c += (f - t) + x } else { c += (x - t) + f }
            f = t
        }
        if c != 0 && c.isFinite { f += c }
        return f
    }

    /// The gesture one step's rows perform, given whether left was held before.
    public static func classify(_ rows: [ActionRow], held: Bool, buttonThreshold: Double = 0.5,
                                scrollThreshold: Double = 0.5, scrollGain: Double = 1.0) throws -> Gesture
    {
        guard let last = rows.last else { throw GestureError(description: "IndexError: list index out of range") }
        let (x, y) = (last[0], last[1])
        let left = rows.map { $0[2] > buttonThreshold }
        if rows.contains(where: { $0[3] > buttonThreshold }) { return Gesture("right", x, y) }
        let scroll = pySum(rows.filter { abs($0[4]) >= scrollThreshold }.map { $0[4] }) * scrollGain
        if scroll != 0 {
            if scroll.isNaN { throw GestureError(description: "ValueError: cannot convert float NaN to integer") }
            if scroll.isInfinite {
                throw GestureError(description: "OverflowError: cannot convert float infinity to integer")
            }
            let whole = scroll.rounded(.towardZero)
            return Gesture("scroll", x, y, ticks: whole != 0 ? whole : (scroll > 0 ? 1 : -1))
        }
        let befores = [held] + left.dropLast()
        let presses = zip(befores, left).filter { $0.1 && !$0.0 }.count
        if presses >= 2 { return Gesture("double", x, y) }
        if left.allSatisfy({ $0 }) { return Gesture("hold", x, y) }
        if held { return Gesture("release", x, y) }
        if left[0] || presses > 0 { return Gesture("click", x, y) }
        return Gesture("move", x, y)
    }

    /// Python's `max(v, 0.0)` then `min(.., 1.0)`: NaN stays NaN, -0.0 stays -0.0.
    static func clamp01(_ v: Double) -> Double {
        let v = 0.0 > v ? 0.0 : v
        return 1.0 < v ? 1.0 : v
    }

    static func roundInt(_ v: Double) -> Int {
        let r = v.rounded(.toNearestOrEven)
        if r.isNaN { return 0 }
        if r >= 9.2e18 { return Int.max }
        if r <= -9.2e18 { return Int.min }
        return Int(r)
    }

    /// 0..1 of the capture to frame pixels (same rule as Dexter's own client).
    public static func toPx(_ x: Double, _ y: Double, _ capture: Rect) -> (Int, Int) {
        let px = roundInt(Double(capture.x) + clamp01(x) * Double(capture.w))
        let py = roundInt(Double(capture.y) + clamp01(y) * Double(capture.h))
        return (min(px, capture.x + capture.w - 1), min(py, capture.y + capture.h - 1))
    }

    /// `str(int(v))` for an integral `v`: its exact decimal value, however large.
    public static func intText(_ v: Double) -> String {
        let v = v.rounded(.towardZero)
        if abs(v) < 9_007_199_254_740_992.0 { return String(Int64(v)) }
        let bits = abs(v).bitPattern
        let exp = Int((bits >> 52) & 0x7FF) - 1075
        let mant = (bits & ((1 << 52) - 1)) | (1 << 52)
        var limbs: [UInt64] = [mant % 1_000_000_000, (mant / 1_000_000_000) % 1_000_000_000,
                               mant / 1_000_000_000_000_000_000]
        for _ in 0..<max(exp, 0) {
            var carry: UInt64 = 0
            for i in limbs.indices {
                let x = limbs[i] * 2 + carry
                limbs[i] = x % 1_000_000_000
                carry = x / 1_000_000_000
            }
            if carry > 0 { limbs.append(carry) }
        }
        while limbs.count > 1 && limbs.last == 0 { limbs.removeLast() }
        var out = v < 0 ? "-" : ""
        out += String(limbs.last!)
        for l in limbs.reversed().dropFirst() {
            let s = String(l)
            out += String(repeating: "0", count: 9 - s.count) + s
        }
        return out
    }

    /// The decimal text of Python's `-ticks * SCROLL_PX` for an integral `ticks` (exact, however large).
    public static func scrollDyText(_ ticks: Double) -> String {
        if abs(ticks) < Double(1 << 47) { return String(-Int64(ticks) * Int64(scrollPx)) }
        let digits = Array(intText(abs(ticks)).utf8)
        var out: [UInt8] = []
        var carry = 0
        for d in digits.reversed() {
            let v = Int(d - 48) * scrollPx + carry
            out.append(UInt8(48 + v % 10))
            carry = v / 10
        }
        while carry > 0 {
            out.append(UInt8(48 + carry % 10))
            carry /= 10
        }
        while out.count > 1 && out.last == 48 { out.removeLast() }
        let text = String(decoding: out.reversed(), as: UTF8.self)
        return ticks > 0 ? "-" + text : text
    }

    /// A double click: wait for the whole step before asking again.
    public static func pressesTwice(_ rows: [ActionRow], threshold: Double = 0.5) -> Bool {
        for column in [2, 3] {
            let down = rows.map { $0[column] >= threshold }
            let befores = [false] + down.dropLast()
            if zip(befores, down).filter({ $0.1 && !$0.0 }).count >= 2 { return true }
        }
        return false
    }
}

/// Gesture to command lines, with the hold and last-commanded-point state.
public final class Lane: @unchecked Sendable {
    public var capture: Rect
    /// last commanded point, frame px
    public var cursor: (Int, Int)?
    public var holdFrom: (Int, Int)?
    public var sent: [String] = []

    public init(_ capture: Rect, cursor: (Int, Int)? = nil, holdFrom: (Int, Int)? = nil) {
        self.capture = capture
        self.cursor = cursor
        self.holdFrom = holdFrom
    }

    public var held: Bool { holdFrom != nil }

    public func lines(_ g: Gesture) -> [String] {
        let (x, y) = STPointGestures.toPx(g.x, g.y, capture)
        var out: [String] = []
        if STPy.eq(g.kind, "hold") {
            if holdFrom == nil { holdFrom = (x, y) }
        } else if STPy.eq(g.kind, "release") {
            let (sx, sy) = holdFrom ?? (x, y)
            holdFrom = nil
            if abs(sx - x) + abs(sy - y) < STPointGestures.dragMinPx {
                out.append("click \(sx) \(sy)")
            } else {
                out.append("drag \(sx) \(sy) \(x) \(y)")
            }
        } else if held {
            // Any other gesture while a hold is pending: Dexter changed its
            // mind. Drop the hold (nothing was pressed) and do the gesture.
            holdFrom = nil
        }
        switch g.kind {
        case _ where STPy.eq(g.kind, "click"): out.append("click \(x) \(y)")
        case _ where STPy.eq(g.kind, "double"): out.append("double \(x) \(y)")
        case _ where STPy.eq(g.kind, "right"): out.append("click \(x) \(y) right")
        case _ where STPy.eq(g.kind, "scroll"): out.append("scroll \(x) \(y) 0 \(STPointGestures.scrollDyText(g.ticks))")
        case _ where STPy.eq(g.kind, "move"):
            if let last = cursor, abs(last.0 - x) + abs(last.1 - y) < STPointGestures.moveMinPx {
                break
            }
            out.append("move \(x) \(y)")
            // Only a sent move changes where the pointer really is; a
            // dropped step must stay measured from the last one sent.
            cursor = (x, y)
        default:
            cursor = (x, y)
        }
        sent.append(contentsOf: out)
        return out
    }
}
