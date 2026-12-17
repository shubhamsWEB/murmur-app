// Port of starling/point/dexter.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// DexterPointer: a fast pointer lane backed by a dexter-server.
//
// The planner hands over one short instruction (`Click the "Apply" button`).
// This client streams the target app's frames and a virtual cursor to a
// dexter-server (local MLX on a Mac, or a GPU box) at the server's control rate,
// asks for a step every few frames, and turns each step into Starling command
// lines that the caller dispatches through the safety gate and the client.
//
// Privacy: frames come only from the session ring, which the client fills with
// target-app frames masked to that app's windows. The session never builds a
// pointer outside Private mode (whole-screen capture). An optional guard box refuses any frame lit
// outside it before it leaves the brain.
//
// The cursor Dexter sees is virtual: the last point this lane commanded. In
// background mode the real pointer never moves, so a small arrow is drawn at the
// virtual point on each frame sent, like the cursor Dexter was trained to see.
//
// Port notes:
// - The socket is `DexterSocket`, opened by a `DexterConnect` (the Python's `connect` argument). The default,
//   `URLSessionDexterConnect`, is the Python's `websockets.connect`: `Authorization: Bearer <key>` when a key is set,
//   1 MiB messages, no proxy, a 10 s open timeout.
// - Frames decode and encode through the JPEG codec (`codec`, by default `STCaptureGate.codec`, which the client sets;
//   Pillow in the Python). The cursor is the pixels Pillow's `ImageDraw.polygon(CURSOR, fill=white, outline=black)`
//   draws (`STPointDexter.cursorPixels`, recorded from Pillow).
// - `STEP_TIMEOUT_S` is also a property (`stepTimeoutS`), for the test that shortens it (Python monkeypatches it).

import Foundation
import StarlingCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Bad pointer config or a dexter-server this client cannot use (Python's `PointerError(ValueError)`).
public struct PointerError: Error, Equatable, CustomStringConvertible, Sendable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

// `PointResult` (dexter.py's dataclass: status, detail, steps, step_ms, inference_ms, lines, setup_ms,
// first_press_ms, summary()) is declared in Brain/Loop.swift, which consumes it. Its `capture` field is not kept:
// nothing outside dexter.py reads it.

/// An exception from the socket: `kind` is the Python exception class it stands for ("ConnectionClosedError",
/// "ConnectionRefusedError"); `os` marks an OSError (or one of its subclasses).
public struct SocketError: Error, Equatable, CustomStringConvertible, Sendable {
    public var kind: String
    public var message: String
    public var os: Bool
    public init(_ kind: String, _ message: String = "", os: Bool = false) {
        self.kind = kind
        self.message = message
        self.os = os
    }
    public var description: String { message }
}

/// One open WebSocket to a dexter-server. `send` and `recv` may run at the same time.
public protocol DexterSocket: AnyObject, Sendable {
    func send(_ data: Data) async throws
    func recv() async throws -> WsMessage
    func close() async
}

/// Opens a socket to `url`, sending `Authorization: Bearer <key>` when a key is given.
public protocol DexterConnect: Sendable {
    func connect(_ url: String, key: String?) async throws -> DexterSocket
}

// The pointer lane's interface (point/__init__.py's `Pointer` protocol) is `BrainPointer` in Brain/Loop.swift.

/// The default connector: URLSession's WebSocket task (the Python's `websockets.connect`).
public struct URLSessionDexterConnect: DexterConnect {
    public init() {}

    final class Socket: DexterSocket, @unchecked Sendable {
        let task: URLSessionWebSocketTask
        let session: URLSession
        init(_ task: URLSessionWebSocketTask, _ session: URLSession) {
            self.task = task
            self.session = session
        }
        func send(_ data: Data) async throws { try await task.send(.data(data)) }
        func recv() async throws -> WsMessage {
            switch try await task.receive() {
            case .data(let d): return .binary(d)
            case .string(let s): return .text(s)
            @unknown default: return .text("")
            }
        }
        func close() async {
            task.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
    }

    public func connect(_ url: String, key: String?) async throws -> DexterSocket {
        guard let u = URL(string: url) else { throw SocketError("InvalidURI", "not a URL") }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = STPointDexter.openTimeoutS
        let session = URLSession(configuration: config)
        var request = URLRequest(url: u)
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 1 << 20
        task.resume()
        return Socket(task, session)
    }
}

/// What can end a session early: the exceptions `point` turns into an error result.
enum DexterFail: Error {
    case pointer(String)
    case wire(String)
    /// OSError or TimeoutError: the class name
    case os(String)
    /// any other exception: class name and text
    case other(String, String)

    static func from(_ error: Error) -> DexterFail {
        switch error {
        case let e as DexterFail: return e
        case let e as PointerError: return .pointer(e.description)
        case let e as WireError: return .wire(e.description)
        case let e as SocketError: return e.os ? .os(e.kind) : .other(e.kind, e.message)
        case let e as STPyValueError: return .other("ValueError", e.description)
        case let e as GestureError:
            let (k, _, m) = STPy.partition(e.description, ": ")
            return .other(k, m)
        default: return .other(String(describing: type(of: error)), String(describing: error))
        }
    }

    var nameAndText: (String, String) {
        switch self {
        case .pointer(let m): return ("PointerError", m)
        case .wire(let m): return ("WireError", m)
        case .os(let k): return (k, "")
        case .other(let k, let m): return (k, m)
        }
    }
}

/// Request pacing, ported from Dexter's step player (Python's `_Steps`).
public struct Steps: Equatable, Sendable {
    public var stride: Int
    public var lastRequest: Int?
    public var awaiting = false
    public var requestAfter = 0
    public var stepsEnd = 0
    /// (frame_id, row) to report as state
    public var rows: [(Int, ActionRow)] = []

    public init(_ stride: Int) { self.stride = stride }

    public static func == (a: Steps, b: Steps) -> Bool {
        a.stride == b.stride && a.lastRequest == b.lastRequest && a.awaiting == b.awaiting
            && a.requestAfter == b.requestAfter && a.stepsEnd == b.stepsEnd && a.rows.map(\.0) == b.rows.map(\.0)
            && a.rows.map(\.1) == b.rows.map(\.1)
    }

    public func due(_ frame: Int) -> Bool {
        guard let last = lastRequest else { return true }
        return !awaiting && frame >= requestAfter && frame - last >= stride
    }

    public mutating func requested(_ frame: Int) {
        lastRequest = frame
        awaiting = true
    }

    public mutating func take(_ actions: Actions, _ frame: Int) {
        let start = max(frame, stepsEnd)
        let n = actions.rows.count
        let end = start + n
        stepsEnd = end
        awaiting = false
        let offset = actions.firstFrameId - actions.readFrameId
        requestAfter = STPointGestures.pressesTwice(actions.rows) ? end : start + max(1, n - offset)
        rows.append(contentsOf: actions.rows.enumerated().map { (start + $0.offset, $0.element) })
    }
}

/// Module-level names of starling/point/dexter.py.
public enum STPointDexter {
    /// what Dexter's own client sends
    public static let jpegQuality = 50
    public static let lit = 24
    /// first MLX forward pass compiles kernels
    public static let warmupTimeoutS = 240.0
    public static let stepTimeoutS = 10.0
    public static let openTimeoutS = 10.0
    public static let cursor: [(Int, Int)] = [(0, 0), (0, 17), (4, 13), (7, 20), (10, 19), (7, 12), (12, 12)]
    public static let presses = ["click", "double", "drag", "scroll"]

    /// What Pillow's `ImageDraw.Draw(img).polygon(CURSOR, fill=(255, 255, 255), outline=(0, 0, 0))` paints, as
    /// (dx, dy, level) from the cursor point: level 255 (fill) or 0 (outline), every band. Recorded from Pillow 13
    /// (shell/starling/clients/brain/agent/tests/fixtures/point.json `images.cursor`; PointDexterTests checks it).
    public static let cursorPixels: [(Int, Int, UInt8)] = [
        (0, 0, 0), (0, 1, 0), (1, 1, 0), (0, 2, 0), (1, 2, 255), (2, 2, 0), (0, 3, 0), (1, 3, 255), (2, 3, 255),
        (3, 3, 0), (0, 4, 0), (1, 4, 255), (2, 4, 255), (3, 4, 255), (4, 4, 0), (0, 5, 0), (1, 5, 255), (2, 5, 255),
        (3, 5, 255), (4, 5, 255), (5, 5, 0), (0, 6, 0), (1, 6, 255), (2, 6, 255), (3, 6, 255), (4, 6, 255),
        (5, 6, 255), (6, 6, 0), (0, 7, 0), (1, 7, 255), (2, 7, 255), (3, 7, 255), (4, 7, 255), (5, 7, 255),
        (6, 7, 255), (7, 7, 0), (0, 8, 0), (1, 8, 255), (2, 8, 255), (3, 8, 255), (4, 8, 255), (5, 8, 255),
        (6, 8, 255), (7, 8, 255), (8, 8, 0), (0, 9, 0), (1, 9, 255), (2, 9, 255), (3, 9, 255), (4, 9, 255),
        (5, 9, 255), (6, 9, 255), (7, 9, 255), (8, 9, 255), (9, 9, 0), (0, 10, 0), (1, 10, 255), (2, 10, 255),
        (3, 10, 255), (4, 10, 255), (5, 10, 255), (6, 10, 255), (7, 10, 255), (8, 10, 255), (9, 10, 255),
        (10, 10, 0), (0, 11, 0), (1, 11, 255), (2, 11, 255), (3, 11, 255), (4, 11, 255), (5, 11, 255), (6, 11, 255),
        (7, 11, 255), (8, 11, 255), (9, 11, 255), (10, 11, 255), (11, 11, 0), (0, 12, 0), (1, 12, 255), (2, 12, 255),
        (3, 12, 255), (4, 12, 255), (5, 12, 255), (6, 12, 255), (7, 12, 0), (8, 12, 0), (9, 12, 0), (10, 12, 0),
        (11, 12, 0), (12, 12, 0), (0, 13, 0), (1, 13, 255), (2, 13, 255), (3, 13, 255), (4, 13, 0), (5, 13, 255),
        (6, 13, 255), (7, 13, 0), (0, 14, 0), (1, 14, 255), (2, 14, 255), (3, 14, 0), (4, 14, 0), (5, 14, 255),
        (6, 14, 255), (7, 14, 255), (8, 14, 0), (0, 15, 0), (1, 15, 255), (2, 15, 0), (5, 15, 0), (6, 15, 255),
        (7, 15, 255), (8, 15, 0), (0, 16, 0), (1, 16, 0), (5, 16, 0), (6, 16, 255), (7, 16, 255), (8, 16, 255),
        (9, 16, 0), (0, 17, 0), (6, 17, 0), (7, 17, 255), (8, 17, 255), (9, 17, 0), (6, 18, 0), (7, 18, 255),
        (8, 18, 255), (9, 18, 255), (10, 18, 0), (7, 19, 0), (8, 19, 255), (9, 19, 0), (10, 19, 0), (7, 20, 0),
        (8, 20, 0),
    ]

    /// Validate a dexter-server URL. Errors never echo the URL: it may hold a secret.
    @discardableResult
    public static func checkUrl(_ url: String) throws -> String {
        let parts: STPySplitResult
        do { parts = try STPy.urlsplit(url) } catch { throw PointerError("dexter url is not a valid URL") }
        let hasUserinfo = parts.username != nil || parts.password != nil || STPy.contains(parts.netloc, "@")
        // First, so no later error can print a URL that carries a key.
        let head = STPy.partition(url, "/ws").0
        if hasUserinfo || STPy.contains(head, "@") {
            throw PointerError("dexter url must not carry a user or password; set STARLING_DEXTER_KEY instead")
        }
        if !(STPy.eq(parts.scheme, "ws") || STPy.eq(parts.scheme, "wss")) || parts.hostname == nil {
            let scheme = parts.scheme.isEmpty ? "none" : parts.scheme
            throw PointerError("dexter url must be ws:// or wss://host:port/ws (got scheme \(STPy.repr(scheme)))")
        }
        if !STPy.eq(parts.path, "/ws") || !parts.query.isEmpty || !parts.fragment.isEmpty {
            throw PointerError("dexter-server speaks on the /ws path only")
        }
        return url
    }

    public static func isLoopback(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }
        if STPy.eq(STPy.lower(host), "localhost") { return true }
        // any other name may resolve off this Mac
        return (try? STPy.ipAddress(host))?.isLoopback ?? false
    }

    /// ws:// to a host other than this Mac: frames would cross the network unencrypted. Throws urlsplit's ValueError.
    public static func cleartextRemote(_ url: String) throws -> Bool {
        let parts = try STPy.urlsplit(url)
        return STPy.eq(parts.scheme, "ws") && !isLoopback(parts.hostname)
    }

    /// `img.convert("L").point(lambda v: 255 if v > LIT else 0).getbbox()`: (x0, y0, x1, y1), x1 and y1 exclusive.
    public static func litBbox(_ img: STImage) -> (Int, Int, Int, Int)? {
        let g = img.convertL()
        var (x0, y0, x1, y1) = (Int.max, Int.max, 0, 0)
        for y in 0..<g.height {
            let row = g.pixels[(y * g.width)..<((y + 1) * g.width)]
            guard let first = row.firstIndex(where: { Int($0) > lit }) else { continue }
            let last = row.lastIndex(where: { Int($0) > lit })!
            x0 = min(x0, first - y * g.width)
            x1 = max(x1, last - y * g.width + 1)
            y0 = min(y0, y)
            y1 = y + 1
        }
        return x0 == Int.max ? nil : (x0, y0, x1, y1)
    }

    /// `_encode` before the JPEG step: `img.crop(capture)` (black past the image's edges, as Pillow pads), and the
    /// cursor drawn at `cursor` (frame px) when `drawCursor`.
    public static func cropWithCursor(_ img: STImage, _ capture: Rect, _ cursor: (Int, Int)?, drawCursor: Bool)
        -> STImage
    {
        let rgb = img.convertRGB()
        let cw = max(capture.w, 0), ch = max(capture.h, 0)
        var data = [UInt8](repeating: 0, count: cw * ch * 3)
        for y in 0..<ch {
            let sy = capture.y + y
            if sy < 0 || sy >= rgb.height { continue }
            for x in 0..<cw {
                let sx = capture.x + x
                if sx < 0 || sx >= rgb.width { continue }
                let si = (sy * rgb.width + sx) * 3, di = (y * cw + x) * 3
                data[di] = rgb.pixels[si]
                data[di + 1] = rgb.pixels[si + 1]
                data[di + 2] = rgb.pixels[si + 2]
            }
        }
        if drawCursor, let (px, py) = cursor {
            let cx = px - capture.x, cy = py - capture.y
            for (dx, dy, level) in cursorPixels {
                let x = cx + dx, y = cy + dy
                if x >= 0, y >= 0, x < cw, y < ch {
                    let i = (y * cw + x) * 3
                    data[i] = level
                    data[i + 1] = level
                    data[i + 2] = level
                }
            }
        }
        return STImage(mode: "RGB", width: cw, height: ch, pixels: data)
    }

    /// One config handshake, no frames. Returns a plain status line.
    public static func probe(_ url: String, key: String? = nil, timeout: Double = 3.0,
                             connect: DexterConnect? = nil) async throws -> String
    {
        let pointer = try DexterPointer(url, key: key, connect: connect)
        let t0 = STClock.monotonic()
        let ws: DexterSocket
        do {
            ws = try await STPointDexter.within(timeout) { try await pointer.open() }
        } catch {
            let (kind, _) = DexterFail.from(error).nameAndText
            throw PointerError("cannot reach \(url) (\(kind))")
        }
        let cfg: ServerConfig
        do {
            try await ws.send(STPointWire.config(pointer.packageVersion))
            guard case .serverConfig(let c) = try await DexterPointer.expect(ws, ["server_config"], timeout).1 else {
                fatalError()
            }
            cfg = c
        } catch {
            await ws.close()
            let fail = DexterFail.from(error)
            if case .pointer(let m) = fail { throw PointerError(m) }
            let (kind, m) = fail.nameAndText
            throw PointerError("\(url) answered but not as a dexter-server (\(kind): \(STPy.slice(m, 0, 120)))")
        }
        await ws.close()
        let ms = (STClock.monotonic() - t0) * 1000
        let model = (cfg.model?.isEmpty ?? true) ? "unnamed" : cfg.model!
        return "model \(model), \(cfg.controlHz) Hz, handshake \(STPy.formatFixed(ms, 0)) ms"
    }

    /// `asyncio.timeout(seconds)` around one operation: throws TimeoutError (an OSError-like fail) when it runs out.
    /// The operation is cancelled, not awaited, when the time runs out.
    static func within<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        let box = OnceBox<Result<T, Error>>()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            box.onSet = { cont.resume(with: $0) }
            let work = Task {
                do { box.set(.success(try await op())) } catch { box.set(.failure(error)) }
            }
            Task {
                let ns = UInt64(max(0, min(seconds, 1e9)) * 1e9)
                try? await Task.sleep(nanoseconds: ns)
                if box.set(.failure(DexterFail.os("TimeoutError"))) { work.cancel() }
            }
        }
    }
}

/// A value set once; the first `set` wins and calls `onSet`.
final class OnceBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var pending: T?
    var onSet: ((T) -> Void)? {
        didSet {
            lock.lock()
            let p = pending
            pending = nil
            lock.unlock()
            if let p { onSet?(p) }
        }
    }

    /// True when this call set the value.
    @discardableResult
    func set(_ value: T) -> Bool {
        lock.lock()
        if done {
            lock.unlock()
            return false
        }
        done = true
        let cb = onSet
        if cb == nil { pending = value }
        lock.unlock()
        cb?(value)
        return true
    }
}

/// The line queue between the receiver and the sender (Python's asyncio.Queue): `nil` ends the sender.
final class LineQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String?] = []
    private var waiter: CheckedContinuation<String?, Never>?

    func put(_ item: String?) {
        lock.lock()
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: item)
            return
        }
        items.append(item)
        lock.unlock()
    }

    func get() async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            lock.lock()
            if !items.isEmpty {
                let first = items.removeFirst()
                lock.unlock()
                cont.resume(returning: first)
                return
            }
            waiter = cont
            lock.unlock()
        }
    }

    func clear() {
        lock.lock()
        items.removeAll()
        lock.unlock()
    }
}

/// Shared between the session loop, its sender and its receiver (one asyncio loop in the Python).
final class DexterShared: @unchecked Sendable {
    let lock = NSLock()
    var result: PointResult
    let lane: Lane
    var steps: Steps
    var failed: [String] = []
    var requestedAt: [Int: Double] = [:]
    var ending: [String] = []
    /// click-like presses, scrolls
    var used = [0, 0]
    var dropped: [String] = []
    /// `send_task.done()`
    var sendDone = false
    /// `recv_task.done()` and its `result()`
    var recvDone: Result<Void, Error>?

    init(_ result: PointResult, _ lane: Lane, _ steps: Steps) {
        self.result = result
        self.lane = lane
        self.steps = steps
    }

    func with<T>(_ body: (DexterShared) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(self)
    }
}

public final class DexterPointer: BrainPointer, @unchecked Sendable {
    public let name = "dexter"
    public let url: String
    public var key: String?
    public var maxSeconds: Double
    /// clicks, double clicks, right clicks, drags per instruction
    public var maxPresses: Int
    public var maxScrolls: Int
    public var guard_: (@Sendable (Data) throws -> Void)?
    public var drawCursor: Bool
    public var packageVersion: String
    public var connect: DexterConnect?
    /// The JPEG codec frames are read and sent with (Pillow in the Python).
    public var codec: STJPEGCodec?
    /// STEP_TIMEOUT_S (a module constant in the Python)
    public var stepTimeoutS = STPointDexter.stepTimeoutS

    public init(_ url: String, key: String? = nil, maxSeconds: Double = 20.0,
                guard guardFn: (@Sendable (Data) throws -> Void)? = nil, drawCursor: Bool = true,
                packageVersion: String = "starling", connect: DexterConnect? = nil, maxPresses: Int = 2,
                maxScrolls: Int = 10, codec: STJPEGCodec? = nil) throws
    {
        self.url = try STPointDexter.checkUrl(url)
        self.key = key
        self.maxSeconds = maxSeconds
        self.maxPresses = maxPresses
        self.maxScrolls = maxScrolls
        self.guard_ = guardFn
        self.drawCursor = drawCursor
        self.packageVersion = packageVersion
        self.connect = connect
        self.codec = codec ?? STCaptureGate.codec
    }

    // MARK: frames

    /// Decode one ring frame after the guard passed it.
    public func source(_ frame: Frame) throws -> STImage {
        if let g = guard_ { try g(frame.jpeg) }
        guard let codec else { throw STCaptureGate.NoCodec() }
        return try codec.decode(frame.jpeg).convertRGB()
    }

    /// The capture with the cursor, as a JPEG at quality 50.
    public func encode(_ img: STImage, _ capture: Rect, _ cursor: (Int, Int)?) throws -> Data {
        guard let codec else { throw STCaptureGate.NoCodec() }
        return try codec.encode(STPointDexter.cropWithCursor(img, capture, cursor, drawCursor: drawCursor),
                                quality: STPointDexter.jpegQuality)
    }

    // MARK: socket

    func open() async throws -> DexterSocket {
        try await (connect ?? URLSessionDexterConnect()).connect(url, key: key)
    }

    static func expect(_ ws: DexterSocket, _ kinds: Set<String>, _ timeout: Double) async throws -> (String, Decoded) {
        let deadline = STClock.monotonic() + timeout
        while true {
            let left = deadline - STClock.monotonic()
            if left <= 0 {
                throw PointerError("no \(kinds.sorted().joined(separator: "/")) from dexter-server in "
                    + "\(STPy.formatFixed(timeout, 0)) s")
            }
            let raw = try await STPointDexter.within(left) { try await ws.recv() }
            let (kind, value) = try STPointWire.decode(raw)
            if kinds.contains(where: { STPy.eq($0, kind) }) { return (kind, value) }
            if !["obs_ack", "keepalive", "actions"].contains(where: { STPy.eq($0, kind) }) {
                throw PointerError("unexpected \(kind) from dexter-server")
            }
        }
    }

    // MARK: run

    /// Run one instruction to done, impossible, timeout or a stop.
    ///
    /// stopAfterPress: end with status "pressed" once the first click,
    /// double click, right click, drag or scroll line ran. Dry-run uses it:
    /// nothing changes on screen there, so Dexter would never see "done".
    public func point(_ instruction: String, frames: FrameSource,
                      dispatch: @escaping (String) async throws -> Bool,
                      shouldStop: @escaping @Sendable () -> Bool = { false }, stopAfterPress: Bool = false) async
        -> PointResult
    {
        if STPy.strip(instruction).isEmpty { return PointResult("error", detail: "empty instruction") }
        let tStart = STClock.monotonic()
        guard let frame = frames.newest() else { return PointResult("error", detail: "no frame") }
        let img: STImage
        do { img = try source(frame) } catch { return PointResult("error", detail: "frame guard: \(error)") }
        let ws: DexterSocket
        do { ws = try await open() } catch {
            let kind = (error as? SocketError)?.kind ?? String(describing: type(of: error))
            return PointResult("error", detail: "cannot reach dexter-server at \(url): \(kind)")
        }
        defer { Task { await ws.close() } }
        do {
            return try await session(ws, instruction, frames, frame, img, dispatch, shouldStop, tStart,
                                     stopAfterPress)
        } catch {
            switch DexterFail.from(error) {
            case .pointer(let m), .wire(let m): return PointResult("error", detail: STPy.slice(m, 0, 300))
            case .os(let kind): return PointResult("error", detail: "dexter-server connection: \(kind)")
            case .other(let kind, let m): return PointResult("error", detail: "dexter-server: \(kind): \(STPy.slice(m, 0, 200))")
            }
        }
    }

    func session(_ ws: DexterSocket, _ instruction: String, _ frames: FrameSource, _ frame: Frame, _ img: STImage,
                 _ dispatch: @escaping (String) async throws -> Bool,
                 _ shouldStop: @escaping @Sendable () -> Bool, _ tStart: Double, _ stopAfterPress: Bool) async throws
        -> PointResult
    {
        try await ws.send(STPointWire.config(packageVersion))
        guard case .serverConfig(let cfg) = try await Self.expect(ws, ["server_config"], STPointDexter.openTimeoutS).1
        else { fatalError() }
        if !cfg.imageOnEveryCapture || !STPy.eq(cfg.combine, "play_steps") {
            throw PointerError("this dexter-server does not serve a step model")
        }
        let size = (frame.width, frame.height)
        let display = Rect(0, 0, size.0, size.1)
        var wanted = display
        if let b = STPointDexter.litBbox(img) { wanted = Rect(b.0, b.1, b.2 - b.0, b.3 - b.1) }
        try await ws.send(STPointWire.view(display, wanted))
        var (kind, value) = try await Self.expect(ws, ["view_set", "view_refused"], STPointDexter.openTimeoutS)
        if STPy.eq(kind, "view_refused") && wanted != display {
            try await ws.send(STPointWire.view(display, display))
            (kind, value) = try await Self.expect(ws, ["view_set", "view_refused"], STPointDexter.openTimeoutS)
        }
        let capture: Rect
        switch value {
        case .rect(let r): capture = r
        case .reason(let reason):
            throw PointerError("dexter-server refused the \(size.0)x\(size.1) frame: \(reason)")
        default: fatalError()
        }
        if capture.x < 0 || capture.y < 0 || capture.x + capture.w > size.0 || capture.y + capture.h > size.1 {
            throw PointerError("dexter-server set a view \(capture) outside the \(size.0)x\(size.1) frame")
        }
        let lane = Lane(capture, cursor: (capture.x + capture.w / 2, capture.y + capture.h / 2))
        try await ws.send(STPointWire.warmup(try encode(img, capture, lane.cursor)))
        _ = try await Self.expect(ws, ["warmup_done"], STPointDexter.warmupTimeoutS)
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let sid = "ff_" + String(hex.prefix(20))
        try await ws.send(try STPointWire.session("session_begin", sid))
        _ = try await Self.expect(ws, ["session_ready"], STPointDexter.openTimeoutS)
        var result = PointResult("timeout")
        result.setupMs = (STClock.monotonic() - tStart) * 1000
        let shared = DexterShared(result, lane, Steps(cfg.requestStride))
        var played: Error?
        do {
            try await play(ws, sid, cfg, instruction, frames, frame, img, shared, dispatch, shouldStop, stopAfterPress)
        } catch {
            played = error
        }
        let out = shared.with { s -> PointResult in
            s.result.lines = s.lane.sent
            return s.result
        }
        if let end = try? STPointWire.session("session_end", sid), (try? await ws.send(end)) != nil {
            _ = try? await Self.expect(ws, ["session_ended"], 2.0)
        }
        if let played { throw played }
        return out
    }

    func play(_ ws: DexterSocket, _ sid: String, _ cfg: ServerConfig, _ instruction: String, _ frames: FrameSource,
              _ frame: Frame, _ startImg: STImage, _ shared: DexterShared,
              _ dispatch: @escaping (String) async throws -> Bool,
              _ shouldStop: @escaping @Sendable () -> Bool, _ stopAfterPress: Bool) async throws
    {
        let hz = cfg.controlHz
        let queue = LineQueue()
        let capture = shared.lane.capture
        var img = startImg
        var state = [0.5, 0.5, 0.0, 0.0, 0.0]
        let (cx, cy) = shared.lane.cursor ?? (0, 0)
        state[0] = Double(cx - capture.x) / Double(capture.w)
        state[1] = Double(cy - capture.y) / Double(capture.h)
        let t0 = STClock.monotonic()
        let frameNow: @Sendable () -> Int = { Int((STClock.monotonic() - t0) * Double(hz)) }
        let (maxPresses, maxScrolls) = (self.maxPresses, self.maxScrolls)

        try await ws.send(try STPointWire.instruction(sid, instruction, 0))

        // In order, one at a time: each line waits for the gate and the client.
        let sendTask = Task {
            defer { shared.with { $0.sendDone = true } }
            while true {
                guard let line = await queue.get() else { return }
                if shared.with({ !$0.dropped.isEmpty }) { return }
                var ok: Bool
                do { ok = try await dispatch(line) } catch {
                    ok = false
                    shared.with { $0.failed.append("\(line): \(String(describing: type(of: error)))") }
                }
                let stop = shared.with { s -> Bool in
                    if !ok {
                        s.failed.append(line)
                        return true
                    }
                    let verb = String(line.split(separator: " ").first ?? "")
                    if s.result.firstPressMs == nil, STPointDexter.presses.contains(verb) {
                        s.result.firstPressMs = (STClock.monotonic() - t0) * 1000
                        if stopAfterPress {
                            s.ending.append("pressed")
                            return true
                        }
                    }
                    return false
                }
                if stop { return }
            }
        }

        @Sendable func receive() async throws {
            while true {
                let raw = try await ws.recv()
                let (kind, value) = try STPointWire.decode(raw)
                guard case .actions(let a) = value else {
                    if STPy.eq(kind, "obs_ack") || STPy.eq(kind, "keepalive") { continue }
                    throw PointerError("unexpected \(kind) during a session")
                }
                if !STPy.eq(a.sessionId, sid) { throw PointerError("actions for another session") }
                let lines: [String]? = try shared.with { s -> [String]? in
                    if let sent = s.requestedAt.removeValue(forKey: a.readFrameId) {
                        s.result.stepMs.append((STClock.monotonic() - sent) * 1000)
                    }
                    s.result.inferenceMs.append(a.inferenceMs)
                    s.result.steps += 1
                    s.steps.take(a, frameNow())
                    if let st = a.stepStatus, STPy.eq(st, "complete") || STPy.eq(st, "impossible") {
                        s.ending.append(STPy.eq(st, "complete") ? "done" : "impossible")
                        return nil
                    }
                    let g = try STPointGestures.classify(a.rows, held: s.lane.held,
                                                         buttonThreshold: cfg.buttonThreshold,
                                                         scrollThreshold: cfg.scrollThreshold,
                                                         scrollGain: cfg.scrollGain)
                    var out: [String] = []
                    for line in s.lane.lines(g) {
                        let verb = String(line.split(separator: " ").first ?? "")
                        let isPress = STPointDexter.presses.contains(verb) ? 1 : 0
                        s.used[verb == "scroll" ? 1 : 0] += isPress
                        if s.used[0] > maxPresses || s.used[1] > maxScrolls {
                            // The screen did not show the effect Dexter wanted, so it
                            // presses again. Never repeat a click without limit.
                            s.result.detail = "press limit (\(maxPresses) clicks, \(maxScrolls) scrolls) reached"
                            s.ending.append("stopped")
                            for l in out { queue.put(l) }
                            return nil
                        }
                        out.append(line)
                    }
                    return out
                }
                guard let lines else { return }
                for line in lines { queue.put(line) }
            }
        }
        let recvTask = Task {
            do {
                try await receive()
                shared.with { $0.recvDone = .success(()) }
            } catch {
                shared.with { $0.recvDone = .failure(error) }
            }
        }

        var seq = frame.seq
        var cachedKey: (Int, Int, Int)?
        var cachedJpeg = Data()
        var lastFrameId = -1
        func drop(_ reason: String) {
            shared.with { s in
                s.dropped.append(reason)
                s.result.status = "error"
                s.result.detail = reason
            }
            queue.clear()
        }
        var loopError: Error?
        loop: while true {
            if let first = shared.with({ $0.ending.first }) {
                shared.with { $0.result.status = first }
                break
            }
            if let finished = shared.with({ $0.recvDone }) {
                // raises what broke the stream
                if case .failure(let e) = finished {
                    loopError = e
                    break
                }
                shared.with { $0.result.status = $0.ending.first ?? "error" }
                break
            }
            let sendDone = shared.with { $0.sendDone }
            if shared.with({ s -> Bool in
                if !s.failed.isEmpty || sendDone {
                    s.result.status = "stopped"
                    s.result.detail = "command not run: \(s.failed.first ?? "?")"
                    return true
                }
                return false
            }) { break }
            await Task.yield()  // let the sender and receiver run between ticks
            if shouldStop() {
                shared.with { $0.result.status = "stopped"; $0.result.detail = "interrupted" }
                break
            }
            if STClock.monotonic() - t0 > maxSeconds {
                shared.with { $0.result.status = "timeout"; $0.result.detail = "no done after \(STPy.formatFixed(self.maxSeconds, 0)) s" }
                break
            }
            let fid = frameNow()
            if fid <= lastFrameId {
                let wait = Double(lastFrameId + 1) / Double(hz) - (STClock.monotonic() - t0)
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) } else { await Task.yield() }
                continue
            }
            lastFrameId = fid
            if let newest = frames.newest(), newest.seq != seq {
                if (newest.width, newest.height) != (frame.width, frame.height) {
                    // The app crop changed (window resized or moved to
                    // another display): pending points are in the old frame.
                    drop("frame size changed")
                    break
                }
                do { img = try source(newest) } catch {  // guard every new frame
                    drop("frame guard refused a frame mid-run: \(STPy.slice(String(describing: error), 0, 200))")
                    break
                }
                seq = newest.seq
            }
            let request = shared.with { s -> Bool in
                while let first = s.steps.rows.first, first.0 <= fid {
                    let row = s.steps.rows.removeFirst().1
                    state = [row[0], row[1], row[2] > cfg.buttonThreshold ? 1.0 : 0.0,
                             row[3] > cfg.buttonThreshold ? 1.0 : 0.0,
                             abs(row[4]) >= cfg.scrollThreshold ? row[4] : 0.0]
                }
                let request = s.steps.due(fid)
                if request {
                    s.steps.requested(fid)
                    s.requestedAt[fid] = STClock.monotonic()
                }
                return request
            }
            let px = STPointGestures.toPx(state[0], state[1], capture)
            let key = (seq, px.0, px.1)
            do {
                if cachedKey == nil || cachedKey! != key {
                    cachedJpeg = try encode(img, capture, px)
                    cachedKey = key
                }
                try await ws.send(try STPointWire.obs(sid, cachedJpeg, state, fid, Double(fid) / Double(hz), request))
            } catch {
                loopError = error
                break loop
            }
            state[4] = 0.0  // a scroll is reported once
        }
        // finally:
        recvTask.cancel()
        queue.put(nil)
        // Let lines already decided finish: they are short and gated.
        let waited: Bool = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let box = OnceBox<Bool>()
            box.onSet = { cont.resume(returning: $0) }
            Task {
                _ = await sendTask.result
                box.set(true)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, min(self.stepTimeoutS, 1e9)) * 1e9))
                box.set(false)
            }
        }
        if !waited {
            sendTask.cancel()
            shared.with { s in
                if s.result.status == "done" {
                    s.result.status = "timeout"
                    s.result.detail = "waiting for command acknowledgement"
                }
            }
        }
        shared.with { s in
            if !s.failed.isEmpty, !["stopped", "error"].contains(s.result.status) {
                s.result.status = "stopped"
                s.result.detail = "command not run: \(s.failed[0])"
            }
        }
        if let loopError { throw loopError }
    }
}
