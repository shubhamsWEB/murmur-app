// Port of starling/act/mapping.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): screenshot pixels <-> global display points. Pure math.
//
// The model sees a downscaled screenshot of one display (W x H pixels). CGEvent wants Quartz global points: origin at
// the main display's top-left, Y down, secondary displays offset by their bounds origin (which can be negative). Retina
// is handled by mapping to points, never backing pixels. No Y flip is needed because Quartz global space is already top-
// left based.
//
// StarlingCore has a `Mapping` of its own (the Mac client's: it clamps the shot size to 1, rounds half away from zero
// and keeps a StarlingCore.DisplayGeometry); this one is the Python's frozen dataclass, with Python's `round(v, 1)`.

import Foundation
import StarlingCore

/// `act.mapping.Mapping`
public struct Mapping: Equatable, Sendable {
    public let shotW: Int
    public let shotH: Int
    public let originX: Double
    public let originY: Double
    public let widthPt: Double
    public let heightPt: Double
    public let displayId: Int

    public init(shotW: Int, shotH: Int, originX: Double, originY: Double, widthPt: Double, heightPt: Double,
                displayId: Int = 0)
    {
        self.shotW = shotW
        self.shotH = shotH
        self.originX = originX
        self.originY = originY
        self.widthPt = widthPt
        self.heightPt = heightPt
        self.displayId = displayId
    }

    /// Positional, as the dataclass is called: `Mapping(1280, 720, origin_x=..., ...)`.
    public init(_ shotW: Int, _ shotH: Int, originX: Double, originY: Double, widthPt: Double, heightPt: Double,
                displayId: Int = 0)
    {
        self.init(shotW: shotW, shotH: shotH, originX: originX, originY: originY, widthPt: widthPt, heightPt: heightPt,
                  displayId: displayId)
    }

    /// `Mapping.for_frame(frame)`: the frame's display, or the frame itself at scale 1 when it has none.
    public static func forFrame(_ frame: Frame) -> Mapping {
        let d = frame.display ?? DisplayGeometry(0, 0.0, 0.0, Double(frame.width), Double(frame.height), 1.0)
        return Mapping(shotW: frame.width, shotH: frame.height, originX: d.x, originY: d.y, widthPt: d.widthPt,
                       heightPt: d.heightPt, displayId: d.displayId)
    }

    /// `to_global(x, y)`: the centre of screenshot pixel (x, y) (clamped into the shot) in global points, one decimal.
    public func toGlobal(_ x: Double, _ y: Double) -> (Double, Double) {
        let cx = min(max(x, 0), Double(shotW - 1))
        let cy = min(max(y, 0), Double(shotH - 1))
        let gx = originX + (cx + 0.5) * widthPt / Double(shotW)
        let gy = originY + (cy + 0.5) * heightPt / Double(shotH)
        return (STPy.round(gx, 1), STPy.round(gy, 1))
    }

    /// `to_shot(gx, gy)`: global point -> screenshot pixel, or nil if not on this display.
    public func toShot(_ gx: Double, _ gy: Double) -> (Int, Int)? {
        let lx = gx - originX, ly = gy - originY
        guard 0 <= lx, lx < widthPt, 0 <= ly, ly < heightPt else { return nil }
        return (Int(lx * Double(shotW) / widthPt), Int(ly * Double(shotH) / heightPt))
    }

    /// `scale_delta(dx, dy)`
    public func scaleDelta(_ dx: Double, _ dy: Double) -> (Double, Double) {
        (dx * widthPt / Double(shotW), dy * heightPt / Double(shotH))
    }
}
