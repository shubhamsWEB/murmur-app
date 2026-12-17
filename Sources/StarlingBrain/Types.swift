// Port of starling/types.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): shared value types used across providers, deciders, capture and the brain.
// Kept dependency-free so every module (and every provider adapter) can use it.
//
// StarlingCore has a `DisplayGeometry` of its own (the Mac client's, with a UInt32 id and no `is_main`); this is the
// brain's, field for field the Python dataclass. Inside StarlingBrain this one is meant; StarlingCore's is
// `StarlingCore.DisplayGeometry`.

import Foundation
import StarlingCore

/// One chat message. `content` is plain text; images travel separately.
public struct Message: Equatable, Sendable {
    /// "system" | "user" | "assistant"
    public var role: String
    public var content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// Where a captured display sits in global screen space.
///
/// The main display starts at (0, 0) and Y grows downward. Geometry is in Quartz points on macOS and physical pixels on
/// Windows (scale 1).
public struct DisplayGeometry: Equatable, Sendable {
    public var displayId: Int
    public var x: Double
    public var y: Double
    public var widthPt: Double
    public var heightPt: Double
    /// backing pixels per point (Retina = 2)
    public var scale: Double
    public var isMain: Bool

    public init(displayId: Int, x: Double, y: Double, widthPt: Double, heightPt: Double, scale: Double = 2.0,
                isMain: Bool = true)
    {
        self.displayId = displayId
        self.x = x
        self.y = y
        self.widthPt = widthPt
        self.heightPt = heightPt
        self.scale = scale
        self.isMain = isMain
    }

    /// Positional, as the Python dataclass is called: `DisplayGeometry(0, 0.0, 0.0, w, h, 1.0)`.
    public init(_ displayId: Int, _ x: Double, _ y: Double, _ widthPt: Double, _ heightPt: Double, _ scale: Double = 2.0,
                _ isMain: Bool = true)
    {
        self.init(displayId: displayId, x: x, y: y, widthPt: widthPt, heightPt: heightPt, scale: scale, isMain: isMain)
    }
}

/// One captured, downscaled, JPEG-encoded screen frame.
///
/// A class, as the Python dataclass is shared by reference: the ring numbers it (`seq`) and the session adds to `meta`
/// after the pixels arrive, and every holder sees that.
public final class Frame: @unchecked Sendable {
    public var jpeg: Data
    /// screenshot pixel space the model sees (<= 1280 long edge)
    public var width: Int
    public var height: Int
    /// session clock seconds at capture
    public var t: Double
    public var seq: Int
    public var display: DisplayGeometry?
    /// passed the change gate
    public var changed: Bool
    /// change score vs previous kept frame (0..255)
    public var diff: Double
    /// e.g. "screen 1 of 2 (cursor here)"
    public var label: String
    public var meta: [String: STPyJSON]

    public init(jpeg: Data, width: Int, height: Int, t: Double, seq: Int = 0, display: DisplayGeometry? = nil,
                changed: Bool = true, diff: Double = 0.0, label: String = "", meta: [String: STPyJSON] = [:])
    {
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.t = t
        self.seq = seq
        self.display = display
        self.changed = changed
        self.diff = diff
        self.label = label
        self.meta = meta
    }

    /// Positional, as the Python dataclass is called: `Frame(jpeg, w, h, t)`.
    public convenience init(_ jpeg: Data, _ width: Int, _ height: Int, _ t: Double, seq: Int = 0,
                            display: DisplayGeometry? = nil, changed: Bool = true, diff: Double = 0.0,
                            label: String = "", meta: [String: STPyJSON] = [:])
    {
        self.init(jpeg: jpeg, width: width, height: height, t: t, seq: seq, display: display, changed: changed,
                  diff: diff, label: label, meta: meta)
    }

    public var mime: String { "image/jpeg" }

    public func b64() -> String { jpeg.base64EncodedString() }

    public func dataUrl() -> String { "data:image/jpeg;base64,\(b64())" }

    /// `dataclasses.replace`-style copy (a new object, `meta` copied).
    public func copy() -> Frame {
        Frame(jpeg: jpeg, width: width, height: height, t: t, seq: seq, display: display, changed: changed, diff: diff,
              label: label, meta: meta)
    }
}

/// Optional function/tool description. The MVP drives models with the line-command grammar, so most adapters ignore
/// tools. `parameters` is a JSON schema; its key order is kept (providers send it as written).
public struct ToolSpec: Equatable, Sendable {
    public var name: String
    public var description: String
    public var parameters: STPyDict

    public init(name: String, description: String, parameters: STPyDict = STPyDict()) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}
