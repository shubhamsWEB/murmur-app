// Port of starling/privacy.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): frame privacy guard for tests and benchmarks against one target app.
//
// In Private mode (a target app, capture limited to it), the client must send only that app's windows at their screen
// positions, everything else black. `litOutside` measures how much of a frame is lit outside a box around the app, so a
// run can refuse to continue when capture is not limited to the target. This is a heuristic check on one observed frame
// (a padded box, 2% tolerance), not proof that every frame is isolated; the enforcement is the client's per-frame mask.
//
// The pixel math is Pillow's (convert to gray, threshold, mask rectangles drawn inclusive and clipped). JPEG frames are
// decoded by `STCaptureGate.codec`; the `STImage` forms take pixels already decoded.

import Foundation
import StarlingCore

/// Module-level names of starling/privacy.py.
public enum STPrivacy {
    /// gray level above which a pixel counts as content
    public static let lit = 24
    public static let maxLitOutside = 0.02

    static func decode(_ jpeg: Data) throws -> STImage {
        guard let codec = STCaptureGate.codec else { throw STCaptureGate.NoCodec() }
        return try codec.decode(jpeg).convertL()
    }

    /// Pillow's filled `ImageDraw.rectangle((x0, y0, x1, y1))`: inclusive, clipped to the image.
    static func fill(_ mask: inout [Bool], _ w: Int, _ h: Int, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) {
        let ya = max(y0, 0), yb = min(y1, h - 1), xa = max(x0, 0), xb = min(x1, w - 1)
        if ya > yb || xa > xb { return }
        for y in ya...yb { for x in xa...xb { mask[y * w + x] = true } }
    }

    /// `lit_outside(jpeg, box)` on a decoded frame: share of lit pixels outside `box` (x0, y0, x1, y1) in frame pixels.
    public static func litOutside(_ image: STImage, _ box: (Int, Int, Int, Int)) throws -> Double {
        let g = image.convertL()
        let (x0, y0, x1, y1) = box
        if x1 < x0 { throw STPyValueError("x1 must be greater than or equal to x0") }
        if y1 < y0 { throw STPyValueError("y1 must be greater than or equal to y0") }
        var covered = [Bool](repeating: false, count: g.width * g.height)
        fill(&covered, g.width, g.height, x0, y0, x1, y1)
        var count = 0
        for i in 0..<(g.width * g.height) where !covered[i] && Int(g.pixels[i]) > lit { count += 1 }
        // The mask rectangle is inclusive (x0..x1, y0..y1), clipped to the image.
        let inside = max(0, min(x1, g.width - 1) - max(x0, 0) + 1) * max(0, min(y1, g.height - 1) - max(y0, 0) + 1)
        return Double(count) / Double(max(1, g.width * g.height - inside))
    }

    /// `lit_outside(jpeg, box)`
    public static func litOutside(_ jpeg: Data, _ box: (Int, Int, Int, Int)) throws -> Double {
        try litOutside(try decode(jpeg), box)
    }

    /// `box_around(points, margin_x, margin_y)`: a box around element rects (x, y, w, h) plus margins for window chrome.
    public static func boxAround(_ points: [(Int, Int, Int, Int)], marginX: Int = 60, marginY: Int = 80)
        -> (Int, Int, Int, Int)
    {
        (points.map { $0.0 }.min()! - marginX, points.map { $0.1 }.min()! - marginY,
         points.map { $0.0 + $0.2 }.max()! + marginX, points.map { $0.1 + $0.3 }.max()! + marginY)
    }

    /// `lit_outside_rects(jpeg, rects, pad)` on a decoded frame: share of lit pixels outside the union of window rects
    /// [x, y, w, h] (each grown by `pad` px for JPEG bleed at the mask edge).
    public static func litOutsideRects(_ image: STImage, _ rects: [[Int]], pad: Int = 6) -> Double {
        let g = image.convertL()
        var covered = [Bool](repeating: false, count: g.width * g.height)
        for r in rects where r.count == 4 {
            fill(&covered, g.width, g.height, r[0] - pad, r[1] - pad, r[0] + r[2] + pad, r[1] + r[3] + pad)
        }
        var outside = 0, litOut = 0
        for i in 0..<(g.width * g.height) where !covered[i] {
            outside += 1
            if Int(g.pixels[i]) > lit { litOut += 1 }
        }
        return Double(litOut) / Double(max(1, outside))
    }

    /// `lit_outside_rects(jpeg, rects, pad)`
    public static func litOutsideRects(_ jpeg: Data, _ rects: [[Int]], pad: Int = 6) throws -> Double {
        litOutsideRects(try decode(jpeg), rects, pad: pad)
    }

    /// `_rects(rects)`: the [x, y, w, h] lists with a positive size, as ints (truncated).
    public static func rects(_ value: STPyJSON?) -> [[Int]] {
        (value?.array ?? []).compactMap { r -> [Int]? in
            guard let a = r.array, a.count == 4, let w = a[2].number, let h = a[3].number, w > 0, h > 0 else { return nil }
            let n = a.compactMap(\.number)
            guard n.count == 4, n.allSatisfy(\.isFinite) else { return nil }
            return n.map { Int($0.rounded(.towardZero)) }
        }
    }

    /// `check(jpeg, box, limit)` on a decoded frame: throws when the frame is lit outside the box beyond `limit`.
    public static func check(_ image: STImage, _ box: (Int, Int, Int, Int), limit: Double = maxLitOutside) throws {
        let frac = try litOutside(image, box)
        if frac > limit {
            throw STPyValueError(
                "frame shows content outside the target app (\(STPy.formatPercent(frac, 1)) lit); refusing to continue")
        }
    }

    /// `check(jpeg, box, limit)`
    public static func check(_ jpeg: Data, _ box: (Int, Int, Int, Int), limit: Double = maxLitOutside) throws {
        try check(try decode(jpeg), box, limit: limit)
    }
}

/// `privacy.FrameGuard`: the per-frame check installed on a session. A frame passes only when it shows nothing lit
/// outside the target's window rects, which the client's AX answer gives in the pixels of one frame size. The capture
/// crop can change size (a region switch), so rects are kept per frame size; a frame of a size not learned yet is held
/// back (dropped, `unknown` set so the session can ask AX again); held frames for more than `maxHeldS` in a row trip the
/// guard (also checked by `heldTooLong`, since held frames may stop arriving). A frame that fails the check against
/// known rects trips the guard: it and every later frame are refused. Fails closed: no rects means nothing passes.
public final class FrameGuard: @unchecked Sendable {
    public struct Size: Hashable, Sendable {
        public var w: Int
        public var h: Int
        public init(_ w: Int, _ h: Int) {
            self.w = w
            self.h = h
        }
    }

    public var bySize: [Size: [[Int]]] = [:]
    public var unknown: Size?
    /// rects valid for every size (tests)
    public var anySize: [[Int]]
    public var limit: Double
    public var passed = 0
    /// failed the check against known rects (trips the guard)
    public var blocked = 0
    /// unknown frame size, waiting for rects
    public var held = 0
    /// start of the current run of held frames
    public var heldSince: Double?
    /// held longer than this in a row trips the guard
    public var maxHeldS = 2.0
    public var tripped: String?
    public var worst = 0.0
    /// (w, h, lit outside, passed), first 64 frames
    public var log: [(Int, Int, Double, Bool)] = []
    /// `time.monotonic` (tests may fix it)
    public var monotonic: () -> Double = { STClock.monotonic() }

    /// `FrameGuard(rects, size, limit)`: with `size`, the rects are learned for that frame size; without, they hold
    /// for every size.
    public init(_ rects: STPyJSON? = nil, size: (Int, Int)? = nil, limit: Double = 0.005) {
        anySize = size == nil ? STPrivacy.rects(rects) : []
        self.limit = limit
        if let size { learn(size, rects) }
    }

    /// `held_too_long()`: trip if the current run of held frames is older than the limit, even when no new frame has
    /// arrived to notice it.
    public func heldTooLong() -> Bool {
        if tripped == nil, let since = heldSince, monotonic() - since > maxHeldS {
            tripped = "frames held (unknown size) for over \(STPy.formatG(maxHeldS)) s"
        }
        return tripped != nil
    }

    /// `learn(size, rects)`
    public func learn(_ size: (Int, Int), _ rects: STPyJSON?) {
        let r = STPrivacy.rects(rects)
        if !r.isEmpty {
            let s = Size(size.0, size.1)
            bySize[s] = r
            if unknown == s { unknown = nil }
        }
    }

    /// `guard(jpeg)` on a decoded frame: true when it may be sent.
    public func check(_ image: STImage) -> Bool {
        if tripped != nil {
            blocked += 1
            return false
        }
        let size = Size(image.width, image.height)
        let known = bySize[size] ?? []
        let rects = known.isEmpty ? anySize : known
        let frac = rects.isEmpty ? 1.0 : STPrivacy.litOutsideRects(image, rects)
        let ok = !rects.isEmpty && frac <= limit
        if log.count < 64 { log.append((size.w, size.h, STPy.round(frac, 4), ok)) }
        let now = monotonic()
        if rects.isEmpty {
            unknown = size
            held += 1
            if let since = heldSince {
                if now - since > maxHeldS {
                    tripped = "frames held (unknown size \(size.w)x\(size.h)) for over \(STPy.formatG(maxHeldS)) s"
                }
            } else {
                heldSince = now
            }
            return false
        }
        heldSince = nil
        worst = max(worst, frac)
        if ok {
            passed += 1
        } else {
            blocked += 1
            tripped = "\(size.w)x\(size.h) frame \(STPy.formatPercent(frac, 2)) lit outside the target's windows"
        }
        return ok
    }

    /// `guard(jpeg)`: a frame that cannot be decoded is refused.
    public func check(_ jpeg: Data) -> Bool {
        guard let image = try? STPrivacy.decode(jpeg) else {
            blocked += 1
            return false
        }
        return check(image)
    }
}
