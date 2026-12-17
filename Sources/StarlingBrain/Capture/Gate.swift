// Port of starling/capture/gate.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): image helpers (downscale, JPEG encode) and change gating.
//
// The Python works on Pillow images. `STImage` holds the pixels as Pillow does (mode "L" or "RGB", 8 bits per
// channel), and its `convertL()` and `resize(_:_:)` are Pillow's own arithmetic (ITU-R 601 luma in 16-bit fixed point;
// the BILINEAR resampler with its antialiasing support and 22-bit fixed-point coefficients), so thumbnails and change
// scores are the Python's to the bit. JPEG itself is the client's: set `STCaptureGate.codec` (on the Mac, ImageIO) for
// `encodeJpeg` and for the privacy checks that read JPEG frames.

import Foundation
import StarlingCore

/// A decoded image, as Pillow holds it.
public struct STImage: Equatable, Sendable {
    /// "L" (one byte per pixel), "RGB" (three) or "RGBA" (four; converted, not resized)
    public var mode: String
    public var width: Int
    public var height: Int
    public var pixels: [UInt8]

    public init(mode: String, width: Int, height: Int, pixels: [UInt8]) {
        self.mode = mode
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public var bands: Int { mode == "RGBA" ? 4 : mode == "RGB" ? 3 : 1 }
    public var size: (Int, Int) { (width, height) }

    /// `Image.new(mode, size, color)`: every pixel `color` (one value per band).
    public static func new(_ mode: String, _ width: Int, _ height: Int, _ color: [UInt8] = [0]) -> STImage {
        let b = mode == "RGBA" ? 4 : mode == "RGB" ? 3 : 1
        var px = [UInt8](repeating: 0, count: width * height * b)
        if color.contains(where: { $0 != 0 }) {
            for i in 0..<(width * height) { for c in 0..<b { px[i * b + c] = color[min(c, color.count - 1)] } }
        }
        return STImage(mode: mode, width: width, height: height, pixels: px)
    }

    /// `img.convert("L")`: `(R*19595 + G*38470 + B*7471 + 0x8000) >> 16` (alpha ignored; an "L" image is copied).
    public func convertL() -> STImage {
        if mode == "L" { return self }
        let b = bands
        var out = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let r = Int(pixels[b * i]), g = Int(pixels[b * i + 1]), bl = Int(pixels[b * i + 2])
            out[i] = UInt8((r * 19595 + g * 38470 + bl * 7471 + 0x8000) >> 16)
        }
        return STImage(mode: "L", width: width, height: height, pixels: out)
    }

    /// `img.convert("RGB")`: gray replicated, alpha dropped.
    public func convertRGB() -> STImage {
        switch mode {
        case "RGB": return self
        case "RGBA":
            var out = [UInt8]()
            out.reserveCapacity(width * height * 3)
            for i in 0..<(width * height) { out.append(contentsOf: pixels[(4 * i)..<(4 * i + 3)]) }
            return STImage(mode: "RGB", width: width, height: height, pixels: out)
        default:
            return STImage(mode: "RGB", width: width, height: height, pixels: pixels.flatMap { [$0, $0, $0] })
        }
    }

    static let precisionBits = 32 - 8 - 2

    /// Pillow's `precompute_coeffs` for the bilinear filter (support 1), normalized to fixed point.
    static func coeffs(_ inSize: Int, _ outSize: Int) -> (ksize: Int, bounds: [Int], kk: [Int32]) {
        let scale = Double(inSize) / Double(outSize)
        let filterscale = max(scale, 1.0)
        let support = 1.0 * filterscale
        let ksize = Int(support.rounded(.up)) * 2 + 1
        var kk = [Double](repeating: 0, count: outSize * ksize)
        var bounds = [Int](repeating: 0, count: outSize * 2)
        for xx in 0..<outSize {
            let center = 0.0 + (Double(xx) + 0.5) * scale
            var ww = 0.0
            let ss = 1.0 / filterscale
            var xmin = Int(center - support + 0.5)
            if xmin < 0 { xmin = 0 }
            var xmax = Int(center + support + 0.5)
            if xmax > inSize { xmax = inSize }
            xmax -= xmin
            for x in 0..<max(xmax, 0) {
                var a = (Double(x + xmin) - center + 0.5) * ss
                if a < 0 { a = -a }
                let w = a < 1.0 ? 1.0 - a : 0.0
                kk[xx * ksize + x] = w
                ww += w
            }
            for x in 0..<max(xmax, 0) where ww != 0 { kk[xx * ksize + x] /= ww }
            bounds[2 * xx] = xmin
            bounds[2 * xx + 1] = xmax
        }
        let one = Double(1 << precisionBits)
        let fixed = kk.map { $0 < 0 ? Int32(-0.5 + $0 * one) : Int32(0.5 + $0 * one) }
        return (ksize, bounds, fixed)
    }

    /// Pillow's clip8: `in >> PRECISION_BITS` clamped to 0...255.
    @inline(__always) static func clip8(_ v: Int) -> UInt8 {
        let s = v >> precisionBits
        return s <= 0 ? 0 : s >= 255 ? 255 : UInt8(s)
    }

    /// One horizontal pass over `rows` rows of `src` (from row `offset`) to width `w`.
    static func horizontal(_ src: [UInt8], _ srcW: Int, _ rows: Int, _ offset: Int, _ w: Int, _ b: Int, _ k: Int,
                           _ bounds: [Int], _ kk: [Int32]) -> [UInt8]
    {
        let half = 1 << (precisionBits - 1)
        var out = [UInt8](repeating: 0, count: w * rows * b)
        for yy in 0..<rows {
            let y = yy + offset
            for xx in 0..<w {
                let xmin = bounds[2 * xx], xmax = bounds[2 * xx + 1]
                for c in 0..<b {
                    var ss = half
                    for x in 0..<xmax { ss += Int(src[(y * srcW + x + xmin) * b + c]) * Int(kk[xx * k + x]) }
                    out[(yy * w + xx) * b + c] = clip8(ss)
                }
            }
        }
        return out
    }

    /// One vertical pass over all `srcW` columns to height `h`.
    static func vertical(_ src: [UInt8], _ srcW: Int, _ h: Int, _ b: Int, _ k: Int, _ bounds: [Int],
                         _ kk: [Int32]) -> [UInt8]
    {
        let half = 1 << (precisionBits - 1)
        var out = [UInt8](repeating: 0, count: srcW * h * b)
        for yy in 0..<h {
            let ymin = bounds[2 * yy], ymax = bounds[2 * yy + 1]
            for xx in 0..<srcW {
                for c in 0..<b {
                    var ss = half
                    for y in 0..<ymax { ss += Int(src[((y + ymin) * srcW + xx) * b + c]) * Int(kk[yy * k + y]) }
                    out[(yy * srcW + xx) * b + c] = clip8(ss)
                }
            }
        }
        return out
    }

    /// `img.resize((w, h), Image.Resampling.BILINEAR)`: Pillow 13's two-pass resampler, vertical pass first when the
    /// height shrinks by more than twice what the width does, else horizontal first. "RGBA" is resized premultiplied
    /// (Pillow's RGBa), as Image.resize does.
    public func resize(_ w: Int, _ h: Int) -> STImage {
        if w == width && h == height { return self }
        if mode == "RGBA" {
            var pre = self
            pre.mode = "RGBa"
            for i in 0..<(width * height) {
                let a = Int(pixels[4 * i + 3])
                for c in 0..<3 {
                    let t = Int(pixels[4 * i + c]) * a + 128  // MULDIV255
                    pre.pixels[4 * i + c] = UInt8(((t >> 8) + t) >> 8)
                }
            }
            var out = pre.resize(w, h)
            out.mode = "RGBA"
            for i in 0..<(w * h) {
                let a = Int(out.pixels[4 * i + 3])
                if a == 255 || a == 0 { continue }
                for c in 0..<3 { out.pixels[4 * i + c] = UInt8(min(255, (255 * Int(out.pixels[4 * i + c])) / a)) }
            }
            return out
        }
        let b = mode == "RGBa" ? 4 : bands
        let needH = w != width, needV = h != height
        let horizontalFirst = !((height - h) > 0 && (height - h) > (width - w) * 2)
        let (kh, bh, kkh) = STImage.coeffs(width, w)
        let (kv, bv0, kkv) = STImage.coeffs(height, h)
        var bv = bv0
        if horizontalFirst {
            var src = pixels, srcW = width, srcH = height
            if needH {
                let first = bv[0]
                let last = bv[h * 2 - 2] + bv[h * 2 - 1]
                for i in 0..<h { bv[i * 2] -= first }
                src = STImage.horizontal(src, srcW, last - first, first, w, b, kh, bh, kkh)
                srcW = w
                srcH = last - first
            }
            if needV {
                src = STImage.vertical(src, srcW, h, b, kv, bv, kkv)
                srcH = h
            }
            return STImage(mode: mode, width: srcW, height: srcH, pixels: src)
        }
        var src = pixels, srcW = width
        if needV { src = STImage.vertical(src, srcW, h, b, kv, bv, kkv) }
        if needH {
            src = STImage.horizontal(src, srcW, h, 0, w, b, kh, bh, kkh)
            srcW = w
        }
        return STImage(mode: mode, width: srcW, height: h, pixels: src)
    }
}

/// JPEG in and out, from the client (Pillow's codec in the Python).
public protocol STJPEGCodec: Sendable {
    /// The JPEG's pixels as Pillow would open them (mode "L" or "RGB").
    func decode(_ jpeg: Data) throws -> STImage
    /// `img.save(buf, "JPEG", quality=quality, optimize=False)`
    func encode(_ image: STImage, quality: Int) throws -> Data
}

/// Module-level names of starling/capture/gate.py.
public enum STCaptureGate {
    /// THUMB
    public static let thumb = (96, 60)

    /// The JPEG codec the embedding app supplies (none on Linux).
    nonisolated(unsafe) public static var codec: STJPEGCodec?

    public struct NoCodec: Error, CustomStringConvertible {
        public var description: String { "no JPEG codec: set STCaptureGate.codec" }
    }

    /// `fit_size(width, height, max_edge)`: size with the long edge capped at max_edge, aspect kept, never upscaled.
    public static func fitSize(_ width: Int, _ height: Int, _ maxEdge: Int) -> (Int, Int) {
        let longEdge = max(width, height)
        if longEdge <= maxEdge { return (width, height) }
        let s = Double(maxEdge) / Double(longEdge)
        return (max(1, Int(STPy.round(Double(width) * s))), max(1, Int(STPy.round(Double(height) * s))))
    }

    /// `downscale(img, max_edge)`
    public static func downscale(_ img: STImage, _ maxEdge: Int) -> STImage {
        let (w, h) = fitSize(img.width, img.height, maxEdge)
        if w == img.width && h == img.height { return img }
        return img.resize(w, h)
    }

    /// `encode_jpeg(img, quality)`: an RGB JPEG (an "L" image is converted first, as Pillow's convert("RGB") does).
    public static func encodeJpeg(_ img: STImage, quality: Int = 70) throws -> Data {
        guard let codec else { throw NoCodec() }
        return try codec.encode(img.convertRGB(), quality: quality)
    }

    /// `thumbnail(img)`: gray, 96x60, bilinear.
    public static func thumbnail(_ img: STImage) -> STImage {
        img.convertL().resize(thumb.0, thumb.1)
    }

    /// `diff_score(a, b)`: mean absolute difference of two gray thumbnails, 0..255. nil -> 255.
    public static func diffScore(_ a: STImage?, _ b: STImage) -> Double {
        guard let a else { return 255.0 }
        let w = min(a.width, b.width), h = min(a.height, b.height)
        if w * h == 0 { return 0 }
        var hist = [Int](repeating: 0, count: 256)
        for y in 0..<h {
            for x in 0..<w {
                hist[abs(Int(a.pixels[y * a.width + x]) - Int(b.pixels[y * b.width + x]))] += 1
            }
        }
        var sum = 0.0
        for (j, n) in hist.enumerated() { sum += Double(j * n) }
        return sum / Double(w * h)
    }
}

/// `capture.gate.ChangeGate`: keep a frame when it differs enough from the last kept frame, or when `heartbeatS` has
/// passed so the model never works from a stale view.
public final class ChangeGate: @unchecked Sendable {
    public var threshold: Double
    public var heartbeatS: Double
    public private(set) var lastThumb: STImage?
    public private(set) var lastKeptT: Double?

    public init(threshold: Double = 1.5, heartbeatS: Double = 2.0) {
        self.threshold = threshold
        self.heartbeatS = heartbeatS
    }

    /// `check(img, t)`: (keep, changed, score).
    public func check(_ img: STImage, _ t: Double) -> (Bool, Bool, Double) {
        let th = STCaptureGate.thumbnail(img)
        let score = STCaptureGate.diffScore(lastThumb, th)
        let changed = score >= threshold
        let heartbeat = lastKeptT.map { t - $0 >= heartbeatS } ?? true
        let keep = changed || heartbeat
        if keep {
            lastThumb = th
            lastKeptT = t
        }
        return (keep, changed, score)
    }
}
