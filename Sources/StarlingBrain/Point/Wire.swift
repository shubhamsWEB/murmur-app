// Port of starling/point/wire.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// dexter-server wire format (protocol 106): msgpack maps over one WebSocket.
//
// Client to server: config, view, warmup, session_begin, instruction, obs,
// session_end, keepalive. Server to client: server_config, view_set,
// view_refused, warmup_done, session_ready, obs_ack, actions, session_ended.
// Every map carries "type". Decoding is strict: anything malformed raises
// WireError, so a bad or hostile server cannot inject odd values.
//
// The Python packs and unpacks with the `msgpack` package (`packb(use_bin_type=True)`,
// `unpackb(raw=False, strict_map_key=True)`). `MsgValue`, `STPointWire.packb` and `STPointWire.unpackb` do what that
// package does for these messages: the smallest encoding of each value, float64 floats, str and bin kept apart, UTF-8
// checked, map keys only str or bytes, duplicate keys (the last value wins, at the first key's place), ExtType codes
// 0..127 and the timestamp type (-1), trailing bytes refused, and the unpacker's stack of 1024 open containers.
// `MsgValue.pyRepr` is Python's `repr` of what `unpackb` returns, for the error texts that quote a server value.
// Strings compare code point by code point (Python's `==`), never by Swift's canonical equivalence.

import Foundation
import StarlingCore

/// The server sent something this client does not accept (Python's `WireError(ValueError)`).
public struct WireError: Error, Equatable, CustomStringConvertible, Sendable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

public struct Rect: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int

    public init(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    public func toMap() -> MsgValue {
        .dict([("x", .int(Int64(x))), ("y", .int(Int64(y))), ("w", .int(Int64(w))), ("h", .int(Int64(h)))])
    }

    /// The dataclass repr: `Rect(x=1, y=2, w=3, h=4)`.
    public var description: String { "Rect(x=\(x), y=\(y), w=\(w), h=\(h))" }
}

public struct ServerConfig: Equatable, Sendable {
    public var controlHz: Int
    public var requestStride: Int
    public var imagesPerRequest: Int
    public var imageStride: Int
    public var imageOnEveryCapture: Bool
    public var buttonThreshold: Double
    public var cursorDeadzone: Double
    public var scrollThreshold: Double
    public var scrollGain: Double
    public var combine: String
    public var model: String?
}

public typealias ActionRow = [Double]

public struct Actions: Equatable, Sendable {
    public var sessionId: String
    /// each row: x, y, left, right, scroll
    public var rows: [ActionRow]
    public var firstFrameId: Int
    public var readFrameId: Int
    public var inferenceMs: Double
    public var stepStatus: String?

    public init(sessionId: String, rows: [ActionRow], firstFrameId: Int, readFrameId: Int, inferenceMs: Double,
                stepStatus: String?)
    {
        self.sessionId = sessionId
        self.rows = rows
        self.firstFrameId = firstFrameId
        self.readFrameId = readFrameId
        self.inferenceMs = inferenceMs
        self.stepStatus = stepStatus
    }
}

/// What `decode` returns beside the message type.
public enum Decoded: Equatable, Sendable {
    case serverConfig(ServerConfig)
    /// view_set
    case rect(Rect)
    /// view_refused: the reason, cut to 300 characters
    case reason(String)
    /// warmup_done, keepalive
    case none
    /// session_ready, session_ended
    case sessionId(String)
    /// obs_ack: (session_id, frame_id)
    case obsAck(String, Int)
    case actions(Actions)
}

/// A WebSocket message as the socket hands it over.
public enum WsMessage: Equatable, Sendable {
    case binary(Data)
    case text(String)
}

// MARK: - msgpack values

/// A value as Python's `msgpack.unpackb(raw=False)` returns it (and as `packb` takes it).
public indirect enum MsgValue: Equatable, Sendable {
    case nil_
    case bool(Bool)
    /// A Python int from -2**63 to 2**63-1.
    case int(Int64)
    /// A Python int from 2**63 to 2**64-1.
    case uint(UInt64)
    case float(Double)
    case str(String)
    case bin([UInt8])
    case array([MsgValue])
    /// A dict in insertion order; keys are str or bin after unpacking.
    case map([MsgEntry])
    /// `msgpack.ExtType(code, data)`, code 0..127.
    case ext(Int8, [UInt8])
    /// `msgpack.Timestamp(seconds, nanoseconds)` (ext type -1).
    case timestamp(Int64, UInt32)

    public static func == (a: MsgValue, b: MsgValue) -> Bool {
        switch (a, b) {
        case (.nil_, .nil_): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.int(let x), .int(let y)): return x == y
        case (.uint(let x), .uint(let y)): return x == y
        case (.float(let x), .float(let y)): return x.bitPattern == y.bitPattern || x == y
        case (.str(let x), .str(let y)): return STPy.eq(x, y)
        case (.bin(let x), .bin(let y)): return x == y
        case (.array(let x), .array(let y)): return x == y
        case (.map(let x), .map(let y)): return x == y
        case (.ext(let c, let d), .ext(let e, let f)): return c == e && d == f
        case (.timestamp(let s, let n), .timestamp(let t, let m)): return s == t && n == m
        default: return false
        }
    }

    /// A map with str keys, in this order.
    public static func dict(_ items: [(String, MsgValue)]) -> MsgValue {
        .map(items.map { MsgEntry(.str($0.0), $0.1) })
    }

    /// `raw.get(name)` for a str key (nil for anything not a map).
    public func get(_ name: String) -> MsgValue? {
        guard case .map(let items) = self else { return nil }
        for e in items { if case .str(let k) = e.key, STPy.eq(k, name) { return e.value } }
        return nil
    }

    public var isMap: Bool { if case .map = self { return true }; return false }

    /// Python's `repr` of the unpacked value.
    public var pyRepr: String {
        switch self {
        case .nil_: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .int(let i): return String(i)
        case .uint(let u): return String(u)
        case .float(let f): return STProvidersPyjson.floatRepr(f)
        case .str(let s): return STPy.repr(s)
        case .bin(let b): return STPointWire.bytesRepr(b)
        case .array(let items): return "[" + items.map(\.pyRepr).joined(separator: ", ") + "]"
        case .map(let items): return "{" + items.map { $0.key.pyRepr + ": " + $0.value.pyRepr }.joined(separator: ", ") + "}"
        case .ext(let code, let data): return "ExtType(code=\(code), data=\(STPointWire.bytesRepr(data)))"
        case .timestamp(let s, let ns): return "Timestamp(seconds=\(s), nanoseconds=\(ns))"
        }
    }
}

public struct MsgEntry: Equatable, Sendable {
    public var key: MsgValue
    public var value: MsgValue
    public init(_ key: MsgValue, _ value: MsgValue) {
        self.key = key
        self.value = value
    }
}

/// Module-level names of starling/point/wire.py.
public enum STPointWire {
    public static let protocolVersion = 106
    /// x, y (0..1 of the capture), left, right, scroll
    public static let stateWidth = 5
    public static let rowWidth = 5
    public static let stepStatuses = ["none", "complete", "impossible"]
    public static let maxRows = 64
    /// The C unpacker's stack: at most this many containers open at once.
    static let stackSize = 1024

    /// `SESSION_ID.match(sid)` (`^[A-Za-z0-9_-]{1,64}$`): `$` also matches before one final newline.
    public static func sessionIdOk(_ sid: String) -> Bool {
        var u = Array(sid.unicodeScalars)
        if u.last == "\n" { u.removeLast() }
        return (1...64).contains(u.count) && u.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A)
                || ($0.value >= 0x61 && $0.value <= 0x7A) || $0 == "_" || $0 == "-"
        }
    }

    /// `repr(b)` for bytes.
    public static func bytesRepr(_ b: [UInt8]) -> String {
        let quote: UInt8 = b.contains(0x27) && !b.contains(0x22) ? 0x22 : 0x27
        var out = "b" + String(UnicodeScalar(quote))
        for c in b {
            switch c {
            case quote, 0x5C: out += "\\" + String(UnicodeScalar(c))
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x20...0x7E: out += String(UnicodeScalar(c))
            default: out += "\\x" + STPy.hex(Int(c), width: 2)
            }
        }
        return out + String(UnicodeScalar(quote))
    }

    // MARK: packb

    /// `msgpack.packb(value, use_bin_type=True)`.
    public static func packb(_ v: MsgValue) -> Data {
        var out = [UInt8]()
        pack(v, &out)
        return Data(out)
    }

    static func be<T: FixedWidthInteger>(_ v: T, _ out: inout [UInt8]) {
        withUnsafeBytes(of: v.bigEndian) { out.append(contentsOf: $0) }
    }

    static func packLen(_ n: Int, fix: UInt8, fixMax: Int, codes: (UInt8, UInt8, UInt8), with8: Bool,
                        _ out: inout [UInt8])
    {
        if n <= fixMax {
            out.append(fix | UInt8(n))
        } else if with8 && n <= 0xFF {
            out.append(codes.0)
            out.append(UInt8(n))
        } else if n <= 0xFFFF {
            out.append(codes.1)
            be(UInt16(n), &out)
        } else {
            out.append(codes.2)
            be(UInt32(n), &out)
        }
    }

    static func packInt(_ d: Int64, _ out: inout [UInt8]) {
        if d < -(1 << 5) {
            if d < -(1 << 15) {
                if d < -(1 << 31) {
                    out.append(0xD3)
                    be(d, &out)
                } else {
                    out.append(0xD2)
                    be(Int32(d), &out)
                }
            } else if d < -(1 << 7) {
                out.append(0xD1)
                be(Int16(d), &out)
            } else {
                out.append(0xD0)
                out.append(UInt8(bitPattern: Int8(d)))
            }
        } else if d < (1 << 7) {
            out.append(UInt8(bitPattern: Int8(d)))
        } else if d < (1 << 8) {
            out.append(0xCC)
            out.append(UInt8(d))
        } else if d < (1 << 16) {
            out.append(0xCD)
            be(UInt16(d), &out)
        } else if d < (1 << 32) {
            out.append(0xCE)
            be(UInt32(d), &out)
        } else {
            out.append(0xCF)
            be(UInt64(d), &out)
        }
    }

    static func pack(_ v: MsgValue, _ out: inout [UInt8]) {
        switch v {
        case .nil_: out.append(0xC0)
        case .bool(let b): out.append(b ? 0xC3 : 0xC2)
        case .int(let i): packInt(i, &out)
        case .uint(let u):
            if u <= UInt64(Int64.max) {
                packInt(Int64(u), &out)
            } else {
                out.append(0xCF)
                be(u, &out)
            }
        case .float(let f):
            out.append(0xCB)
            be(f.bitPattern, &out)
        case .str(let s):
            let bytes = Array(s.utf8)
            packLen(bytes.count, fix: 0xA0, fixMax: 31, codes: (0xD9, 0xDA, 0xDB), with8: true, &out)
            out.append(contentsOf: bytes)
        case .bin(let b):
            if b.count <= 0xFF {
                out.append(0xC4)
                out.append(UInt8(b.count))
            } else if b.count <= 0xFFFF {
                out.append(0xC5)
                be(UInt16(b.count), &out)
            } else {
                out.append(0xC6)
                be(UInt32(b.count), &out)
            }
            out.append(contentsOf: b)
        case .array(let items):
            packLen(items.count, fix: 0x90, fixMax: 15, codes: (0, 0xDC, 0xDD), with8: false, &out)
            for item in items { pack(item, &out) }
        case .map(let items):
            packLen(items.count, fix: 0x80, fixMax: 15, codes: (0, 0xDE, 0xDF), with8: false, &out)
            for e in items {
                pack(e.key, &out)
                pack(e.value, &out)
            }
        case .ext(let code, let data):
            switch data.count {
            case 1: out.append(0xD4)
            case 2: out.append(0xD5)
            case 4: out.append(0xD6)
            case 8: out.append(0xD7)
            case 16: out.append(0xD8)
            case let n where n <= 0xFF: out.append(contentsOf: [0xC7, UInt8(n)])
            case let n where n <= 0xFFFF:
                out.append(0xC8)
                be(UInt16(n), &out)
            case let n:
                out.append(0xC9)
                be(UInt32(n), &out)
            }
            out.append(UInt8(bitPattern: code))
            out.append(contentsOf: data)
        case .timestamp(let s, let ns):
            if s >> 34 == 0 {
                let data64 = (UInt64(ns) << 34) | UInt64(s)
                if data64 & 0xFFFF_FFFF_0000_0000 == 0 {
                    out.append(contentsOf: [0xD6, 0xFF])
                    be(UInt32(data64), &out)
                } else {
                    out.append(contentsOf: [0xD7, 0xFF])
                    be(data64, &out)
                }
            } else {
                out.append(contentsOf: [0xC7, 12, 0xFF])
                be(ns, &out)
                be(s, &out)
            }
        }
    }

    // MARK: unpackb

    /// What `msgpack.unpackb` raised on (the decoder reports every such error as "not msgpack").
    public struct UnpackError: Error, Equatable, Sendable {}

    struct Reader {
        let data: [UInt8]
        var pos = 0
        var open = 0

        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, n <= data.count - pos else { throw UnpackError() }
            defer { pos += n }
            return data[pos..<(pos + n)]
        }

        mutating func byte() throws -> UInt8 { try take(1).first! }

        mutating func be(_ n: Int) throws -> UInt64 {
            try take(n).reduce(0) { ($0 << 8) | UInt64($1) }
        }

        mutating func string(_ n: Int) throws -> MsgValue {
            let raw = Array(try take(n))
            // Strict UTF-8 (macOS 14 has no String(validating:as:)): a lossy decode that re-encodes to other bytes held
            // something invalid.
            let s = String(decoding: raw, as: UTF8.self)
            guard s.utf8.elementsEqual(raw) else { throw UnpackError() }
            return .str(s)
        }

        mutating func ext(_ n: Int) throws -> MsgValue {
            let code = Int8(bitPattern: try byte())
            let data = Array(try take(n))
            if code == -1 {
                func u(_ s: ArraySlice<UInt8>) -> UInt64 { s.reduce(0) { ($0 << 8) | UInt64($1) } }
                switch data.count {
                case 4: return .timestamp(Int64(u(data[0..<4])), 0)
                case 8:
                    let d = u(data[0..<8])
                    let ns = UInt32(d >> 34)
                    if ns >= 1_000_000_000 { throw UnpackError() }
                    return .timestamp(Int64(d & 0x3_FFFF_FFFF), ns)
                case 12:
                    let ns = UInt32(u(data[0..<4]))
                    if ns >= 1_000_000_000 { throw UnpackError() }
                    return .timestamp(Int64(bitPattern: u(data[4..<12])), ns)
                default: throw UnpackError()
                }
            }
            if code < 0 { throw UnpackError() }  // ExtType: "code must be 0~127"
            return .ext(code, data)
        }

        mutating func container(_ n: Int, map: Bool) throws -> MsgValue {
            if n == 0 { return map ? .map([]) : .array([]) }
            if open >= STPointWire.stackSize { throw UnpackError() }
            open += 1
            defer { open -= 1 }
            if map {
                var items: [MsgEntry] = []
                for _ in 0..<n {
                    let k = try value()
                    switch k {
                    case .str, .bin: break
                    default: throw UnpackError()  // strict_map_key
                    }
                    let v = try value()
                    if let i = items.firstIndex(where: { $0.key == k }) { items[i].value = v } else {
                        items.append(MsgEntry(k, v))
                    }
                }
                return .map(items)
            }
            var items: [MsgValue] = []
            for _ in 0..<n { items.append(try value()) }
            return .array(items)
        }

        mutating func value() throws -> MsgValue {
            let b = try byte()
            switch b {
            case 0x00...0x7F: return .int(Int64(b))
            case 0x80...0x8F: return try container(Int(b & 0x0F), map: true)
            case 0x90...0x9F: return try container(Int(b & 0x0F), map: false)
            case 0xA0...0xBF: return try string(Int(b & 0x1F))
            case 0xC0: return .nil_
            case 0xC1: throw UnpackError()
            case 0xC2: return .bool(false)
            case 0xC3: return .bool(true)
            case 0xC4...0xC6:
                let n = Int(try be(1 << Int(b - 0xC4)))
                return .bin(Array(try take(n)))
            case 0xC7...0xC9: return try ext(Int(try be(1 << Int(b - 0xC7))))
            case 0xCA: return .float(Double(Float(bitPattern: UInt32(try be(4)))))
            case 0xCB: return .float(Double(bitPattern: try be(8)))
            case 0xCC...0xCE: return .int(Int64(try be(1 << Int(b - 0xCC))))
            case 0xCF:
                let u = try be(8)
                return u <= UInt64(Int64.max) ? .int(Int64(u)) : .uint(u)
            case 0xD0: return .int(Int64(Int8(bitPattern: UInt8(try be(1)))))
            case 0xD1: return .int(Int64(Int16(bitPattern: UInt16(try be(2)))))
            case 0xD2: return .int(Int64(Int32(bitPattern: UInt32(try be(4)))))
            case 0xD3: return .int(Int64(bitPattern: try be(8)))
            case 0xD4...0xD8: return try ext(1 << Int(b - 0xD4))
            case 0xD9...0xDB: return try string(Int(try be(1 << Int(b - 0xD9))))
            case 0xDC: return try container(Int(try be(2)), map: false)
            case 0xDD: return try container(Int(try be(4)), map: false)
            case 0xDE: return try container(Int(try be(2)), map: true)
            case 0xDF: return try container(Int(try be(4)), map: true)
            default: return .int(Int64(Int8(bitPattern: b)))  // negative fixint
            }
        }
    }

    /// `msgpack.unpackb(data, raw=False, strict_map_key=True)`; throws for anything it raises on.
    public static func unpackb(_ data: Data) throws -> MsgValue {
        var r = Reader(data: Array(data))
        let v = try r.value()
        if r.pos != r.data.count { throw UnpackError() }  // ExtraData
        return v
    }

    // MARK: encode

    /// `pack(kind, **fields)`: `{"type": kind, **fields}`.
    public static func pack(_ kind: String, _ fields: [(String, MsgValue)] = []) -> Data {
        packb(.dict([("type", .str(kind))] + fields))
    }

    public static func config(_ packageVersion: String) -> Data {
        pack("config", [("protocol_version", .int(Int64(protocolVersion))), ("package_version", .str(packageVersion)),
                        ("platform", .str("macos")), ("features", .array([]))])
    }

    public static func view(_ display: Rect, _ wanted: Rect) -> Data {
        pack("view", [("display", display.toMap()), ("wanted", wanted.toMap())])
    }

    public static func warmup(_ jpeg: Data) -> Data {
        pack("warmup", [("frame", .bin(Array(jpeg)))])
    }

    /// Throws the ValueError "bad session message".
    public static func session(_ kind: String, _ sessionId: String) throws -> Data {
        if !(STPy.eq(kind, "session_begin") || STPy.eq(kind, "session_end")) || !sessionIdOk(sessionId) {
            throw STPyValueError("bad session message")
        }
        return pack(kind, [("session_id", .str(sessionId))])
    }

    public static func instruction(_ sessionId: String, _ text: String, _ frameId: Int) throws -> Data {
        if STPy.strip(text).isEmpty { throw STPyValueError("blank instruction") }
        return pack("instruction", [("session_id", .str(sessionId)), ("text", .str(text)),
                                    ("frame_id", .int(Int64(frameId)))])
    }

    public static func obs(_ sessionId: String, _ jpeg: Data, _ state: [Double], _ frameId: Int, _ t: Double,
                           _ request: Bool) throws -> Data
    {
        if state.count != stateWidth { throw STPyValueError("state needs 5 values") }
        return pack("obs", [("session_id", .str(sessionId)), ("frame", .bin(Array(jpeg))),
                            ("state", .array(state.map { .float($0) })), ("frame_id", .int(Int64(frameId))),
                            ("t", .float(t)), ("request", .bool(request))])
    }

    public static func keepalive() -> Data { pack("keepalive") }

    // MARK: decode

    enum Kind { case int, str, dict, list, bool, num }

    static func field(_ raw: MsgValue, _ name: String, _ kind: Kind) throws -> MsgValue {
        guard raw.isMap, let value = raw.get(name) else { throw WireError("missing field \(STPy.repr(name))") }
        let ok: Bool
        switch (kind, value) {
        case (.int, .int), (.int, .uint): ok = true
        case (.str, .str): ok = true
        case (.dict, .map): ok = true
        case (.list, .array): ok = true
        case (.bool, .bool): ok = true
        // isinstance(value, (int, float)): a bool is an int there.
        case (.num, .int), (.num, .uint), (.num, .float), (.num, .bool): ok = true
        default: ok = false
        }
        if !ok { throw WireError("field \(STPy.repr(name)) has the wrong type") }
        return value
    }

    static func int(_ raw: MsgValue, _ name: String, _ low: Int64 = -(1 << 53), _ high: Int64 = 1 << 53) throws -> Int {
        let value = try field(raw, name, .int)
        if case .int(let i) = value, low <= i, i <= high { return Int(i) }
        throw WireError("field \(STPy.repr(name)) out of range")
    }

    static func numOf(_ value: MsgValue, _ name: String) throws -> Double {
        let f: Double
        switch value {
        case .int(let i): f = Double(i)
        case .uint(let u): f = Double(u)
        case .float(let x): f = x
        default: throw WireError("field \(STPy.repr(name)) must be a finite number")
        }
        if !f.isFinite { throw WireError("field \(STPy.repr(name)) must be a finite number") }
        return f
    }

    static func num(_ raw: MsgValue, _ name: String) throws -> Double {
        try numOf(try field(raw, name, .num), name)
    }

    static func string(_ raw: MsgValue, _ name: String) throws -> String {
        guard case .str(let s) = try field(raw, name, .str) else { fatalError() }
        return s
    }

    static func rect(_ raw: MsgValue) throws -> Rect {
        let lim: Int64 = 1 << 20
        let r = Rect(try int(raw, "x", -lim, lim), try int(raw, "y", -lim, lim), try int(raw, "w", -lim, lim),
                     try int(raw, "h", -lim, lim))
        if r.w < 1 || r.h < 1 { throw WireError("rect needs a positive size") }
        return r
    }

    static func sessionId(_ raw: MsgValue) throws -> String {
        let sid = try string(raw, "session_id")
        if !sessionIdOk(sid) { throw WireError("bad session id") }
        return sid
    }

    /// `decode(data)` of a WebSocket message: a text message is "expected a binary message".
    public static func decode(_ message: WsMessage) throws -> (String, Decoded) {
        switch message {
        case .binary(let data): return try decode(data)
        case .text: throw WireError("expected a binary message")
        }
    }

    /// (type, value) for one server message. Throws WireError.
    public static func decode(_ data: Data) throws -> (String, Decoded) {
        let raw: MsgValue
        do { raw = try unpackb(data) } catch { throw WireError("not msgpack") }
        let kind = try string(raw, "type")
        func isKind(_ names: String...) -> Bool { names.contains { STPy.eq(kind, $0) } }
        if isKind("server_config") {
            let pv = raw.get("protocol_version")
            var speaks = false
            switch pv {
            case .int(let i)?: speaks = i == Int64(protocolVersion)
            case .float(let f)?: speaks = f == Double(protocolVersion)
            default: speaks = false
            }
            if !speaks {
                throw WireError("server speaks protocol \(pv?.pyRepr ?? "None"), this client \(protocolVersion)")
            }
            let sched = try field(raw, "image_schedule", .dict)
            let play = try field(raw, "play", .dict)
            let combine = try field(raw, "combine", .dict)
            var model: String?
            if case .str(let m)? = raw.get("model") { model = m }
            let controlHz = try int(raw, "control_hz", 1, 240)
            let requestStride = try int(sched, "request_stride", 1, 1000)
            let imagesPerRequest = try int(sched, "images_per_request", 1, 1000)
            let imageStride = try int(sched, "image_stride", 1, 1000)
            guard case .bool(let every) = try field(sched, "image_on_every_capture", .bool) else { fatalError() }
            return (kind, .serverConfig(ServerConfig(
                controlHz: controlHz, requestStride: requestStride, imagesPerRequest: imagesPerRequest,
                imageStride: imageStride, imageOnEveryCapture: every,
                buttonThreshold: try num(play, "button_threshold"), cursorDeadzone: try num(play, "cursor_deadzone"),
                scrollThreshold: try num(play, "scroll_threshold"), scrollGain: try num(play, "scroll_gain"),
                combine: try string(combine, "name"), model: model)))
        }
        if isKind("view_set") { return (kind, .rect(try rect(try field(raw, "capture", .dict)))) }
        if isKind("view_refused") { return (kind, .reason(STPy.slice(try string(raw, "reason"), 0, 300))) }
        if isKind("warmup_done", "keepalive") { return (kind, .none) }
        if isKind("session_ready", "session_ended") { return (kind, .sessionId(try sessionId(raw))) }
        if isKind("obs_ack") { return (kind, .obsAck(try sessionId(raw), try int(raw, "frame_id"))) }
        if isKind("actions") {
            guard case .array(let rows) = try field(raw, "rows", .list) else { fatalError() }
            if !(1...maxRows).contains(rows.count) { throw WireError("actions need 1 to 64 rows") }
            var parsed: [ActionRow] = []
            for row in rows {
                guard case .array(let vals) = row, vals.count == rowWidth else {
                    throw WireError("an action row needs 5 values")
                }
                parsed.append(try vals.map { v in
                    switch v {
                    case .int, .uint, .float, .bool: return try numOf(v, "v")
                    default: throw WireError("field 'v' has the wrong type")
                    }
                })
            }
            var status: String?
            switch raw.get("step_status") {
            case nil, .nil_?: status = nil
            case .str(let s)? where stepStatuses.contains(where: { STPy.eq($0, s) }): status = s
            case let other?: throw WireError("unknown step_status \(other.pyRepr)")
            }
            let out = Actions(sessionId: try sessionId(raw), rows: parsed, firstFrameId: try int(raw, "first_frame_id"),
                              readFrameId: try int(raw, "read_frame_id"), inferenceMs: try num(raw, "inference_ms"),
                              stepStatus: status)
            if out.firstFrameId <= out.readFrameId { throw WireError("first_frame_id must be after read_frame_id") }
            return (kind, .actions(out))
        }
        throw WireError("unexpected message \(STPy.repr(kind))")
    }
}
