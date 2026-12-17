// Port of starling/point/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Pointer lanes: a fast model that does the mouse work for one instruction.
//
// The planner (any provider) writes `point "Click the Search button"`. The brain
// hands the instruction to the configured pointer, which watches the target
// app's frames and returns ordinary command lines (move, click, double, drag,
// scroll). Each line goes through the safety gate and the client like any other.
//
//     pointer = ""                          off (default)
//     pointer = "dexter"                    dexter-server at STARLING_DEXTER_URL
//     pointer = "dexter:ws://host:8765/ws"  dexter-server at that URL

import Foundation
import StarlingCore

/// Module-level names of starling/point/__init__.py.
public enum STPoint {
    /// The package version the pointer reports to the server (`starling-{__version__}`).
    public static let packageVersion = "starling-0.2.0"

    public static func pointerUrl(_ spec: String, _ cfg: Config) throws -> String {
        let (vendor, rest) = STConfig.splitSpec(spec)
        if !STPy.eq(vendor, "dexter") {
            throw PointerError("unknown pointer \(STPy.repr(spec)) (use dexter or dexter:ws://host:port/ws)")
        }
        let url = rest.isEmpty ? cfg.dexterUrl : rest
        if url.isEmpty {
            throw PointerError("pointer dexter needs STARLING_DEXTER_URL (for example ws://127.0.0.1:8770/ws)")
        }
        try STPointDexter.checkUrl(url)
        // check_url parsed it, so urlsplit cannot fail here.
        if ((try? STPointDexter.cleartextRemote(url)) ?? true) && !cfg.dexterAllowCleartext {
            throw PointerError("\(url) would send app frames to another host unencrypted. Use wss:// or an SSH tunnel "
                + "to a 127.0.0.1 port, or set STARLING_DEXTER_ALLOW_CLEARTEXT=1 on a network you trust")
        }
        return url
    }

    /// Python's `int(text)` for base 10: surrounding whitespace, a sign, decimal digits of any script, single
    /// underscores between digits. The value as (negative, digits without leading zeros), or nil for a ValueError.
    public static func pyIntText(_ text: String) -> (Bool, String)? {
        var u = Array(STPy.strip(text).unicodeScalars)
        var neg = false
        if let f = u.first, f == "-" || f == "+" {
            neg = f == "-"
            u.removeFirst()
        }
        var digits = ""
        var prevDigit = false
        for c in u {
            if c == "_" {
                if !prevDigit { return nil }
                prevDigit = false
                continue
            }
            guard let d = STPy.digitValue(c) else { return nil }
            digits += String(d)
            prevDigit = true
        }
        if digits.isEmpty || !prevDigit { return nil }
        var trimmed = Substring(digits)
        while trimmed.count > 1 && trimmed.first == "0" { trimmed = trimmed.dropFirst() }
        let out = String(trimmed)
        return (neg && out != "0", out)
    }

    /// The box of `cfg.pointerGuardBox` (x0, y0, x1, y1), nil when unset. Values past Int are saturated.
    public static func guardBox(_ cfg: Config) throws -> (Int, Int, Int, Int)? {
        if cfg.pointerGuardBox.isEmpty { return nil }
        let bad = PointerError("pointer_guard_box must be x0,y0,x1,y1")
        var vals: [Int] = []
        for part in STPy.split(cfg.pointerGuardBox, ",") {
            guard let (neg, digits) = pyIntText(part) else { throw bad }
            let v = Int(digits) ?? Int.max
            vals.append(neg ? -v : v)
        }
        if vals.count != 4 { throw bad }
        return (vals[0], vals[1], vals[2], vals[3])
    }

    /// privacy.check against cfg.pointer_guard_box, or nil when unset. Frames decode with `codec` (by default the
    /// client's `STCaptureGate.codec`, as privacy.check does).
    public static func guardFor(_ cfg: Config, codec: STJPEGCodec? = nil) throws -> (@Sendable (Data) throws -> Void)? {
        guard let box = try guardBox(cfg) else { return nil }
        if let codec {
            return { jpeg in try STPrivacy.check(try codec.decode(jpeg), box) }
        }
        return { jpeg in try STPrivacy.check(jpeg, box) }
    }

    /// The configured pointer, or nil when it is off.
    public static func getPointer(_ spec: String, _ cfg: Config, connect: DexterConnect? = nil,
                                  codec: STJPEGCodec? = nil) throws -> DexterPointer?
    {
        if spec.isEmpty || ["off", "none"].contains(where: { STPy.eq($0, STPy.lower(STPy.strip(spec))) }) {
            return nil
        }
        let url = try pointerUrl(spec, cfg)
        return try DexterPointer(url, key: cfg.apiKey("dexter"), maxSeconds: cfg.pointerMaxSeconds,
                                 guard: try guardFor(cfg, codec: codec), packageVersion: packageVersion,
                                 connect: connect, maxPresses: cfg.pointerMaxPresses, codec: codec)
    }
}
