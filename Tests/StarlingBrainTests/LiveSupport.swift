// Test support for the live/ port (Starling @ e369e3e, MIT): the stub session, resolver and decider the recorder
// (docs/starling-port/recorders/live.py) ran LiveAgent against, a recording WebSocket, a scripted Gemini session and
// a JPEG codec that hands back the pixels Pillow decoded.

import Foundation
import XCTest
@testable import StarlingBrain

enum LiveFixtures {
    nonisolated(unsafe) static var cached: PyValue?

    static func load() throws -> PyValue {
        if let c = cached { return c }
        let f = try ProvidersFixtures.load("live")
        cached = f
        return f
    }

    static func cands() throws -> [PyValue] { try load()["match_fixture"].list }

    static func bytes(_ v: PyValue) -> [UInt8] { [UInt8](Data(base64Encoded: v.text) ?? Data()) }
    static func b64(_ b: [UInt8]) -> String { Data(b).base64EncodedString() }
}

/// JSON equality with numbers compared by value (Python's 1 and 1.0 alike).
func liveSame(_ a: PyValue, _ b: PyValue) -> Bool {
    func num(_ v: PyValue) -> Double? {
        switch v {
        case .int(let i): return Double(i)
        case .float(let f): return f
        default: return nil
        }
    }
    if let x = num(a), let y = num(b) { return x == y }
    switch (a, b) {
    case (.list(let x), .list(let y)): return x.count == y.count && zip(x, y).allSatisfy { liveSame($0, $1) }
    case (.dict(let x), .dict(let y)):
        return x.count == y.count && x.items.allSatisfy { k, v in y[k].map { liveSame(v, $0) } ?? false }
    default: return a == b
    }
}

func liveAssertSame(_ got: PyValue, _ want: PyValue, _ ctx: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(liveSame(got, want), "\(ctx)\n got: \(STDecideStructured.dumps(got))\nwant: \(STDecideStructured.dumps(want))",
                  file: file, line: line)
}

func liveOutcome(_ line: String) -> [String] {
    if line.contains("DENY") || line.hasPrefix("press return") { return ["\(line) (denied: risk 1.00 (not confirmed))"] }
    if line.hasPrefix("box") { return ["\(line) (not drawn: no overlay)"] }
    if line.contains("BUSY") { return ["busy: another action is running"] }
    if line.contains("EMPTY") { return [] }
    if line.contains("ERRWORD") { return ["\(line) (error: stale)"] }
    return ["\(line) (ok)"]
}

final class LiveStubSession: LiveHost, @unchecked Sendable {
    let lock = NSLock()
    var nowValue = 12.5
    let ring = FrameRing(8)
    var held: Bool
    var emitted: [PyValue] = []
    var acted: [[String]] = []
    var turns = 0
    var started: [PyValue] = []
    var stops = 0
    var published = 0
    var added: [PyValue] = []
    var act: (@Sendable ([String]) async throws -> [String])?
    var onStop: (@Sendable () -> Void)?
    var live: LiveAgent?
    var disconnected = 0
    /// Frames the scripted wait/newest hand out (the Python test's Mock side effects), when set.
    var scripted: ([Frame], [Frame])?

    init(held: Bool = true, frame: Bool = true) {
        self.held = held
        if frame { ring.push(Frame(Data("jpg".utf8), 1280, 831, 100.0)) }
    }

    func locked<T>(_ f: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return f()
    }

    func now() -> Double { locked { nowValue } }

    func newestFrame() -> Frame? {
        let s: Frame?? = locked {
            guard scripted != nil else { return .none }
            return .some(scripted!.1.isEmpty ? nil : scripted!.1.removeFirst())
        }
        if let s { return s }
        return ring.newest()
    }

    func waitFrame(_ predicate: @escaping @Sendable (Frame) -> Bool, timeout: Double) async -> Frame? {
        let s: Frame?? = locked {
            guard scripted != nil else { return .none }
            return .some(scripted!.0.isEmpty ? nil : scripted!.0.removeFirst())
        }
        if let s {
            if let f = s { return f }
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
            return nil
        }
        return await ring.waitFor(predicate, timeout: timeout)
    }

    func emit(_ kind: String, _ data: PyValueDict) async { locked { emitted.append([.str(kind), .dict(data)]) } }

    func emitMedia(_ kind: Int, _ payload: [UInt8]) async {
        locked { emitted.append(["media", ["kind": .int(kind), "payload": .str(LiveFixtures.b64(payload))]]) }
    }

    func liveTurn() -> TurnGuard {
        let h = locked { turns += 1; return held }
        return TurnGuard(h)
    }

    func liveAct(_ lines: [String]) async throws -> [String] {
        let f = locked { acted.append(lines); return act }
        if let f { return try await f(lines) }
        return lines.flatMap(liveOutcome)
    }

    func start(_ text: String, user: Bool) async throws -> PyValue {
        locked { started.append([.str(text), .bool(user)]) }
        if text.contains("busy") { throw PyException("ValueError", "busy: another action is running") }
        return ["task_id": 7, "state": "active"]
    }

    func addTask(_ text: PyValue) -> PyValue { locked { added.append(text); return .int(40 + added.count) } }
    func publishTasks() async { locked { published += 1 } }

    func stop() async {
        let h = locked { stops += 1; return onStop }
        h?()
    }

    static func describe(_ id: PyValue, _ text: String) -> PyValue {
        ["id": id, "state": "done", "notes": ["n1", "last note"], "text": .str(text)]
    }

    func recentTasks(_ n: Int) -> [PyValue] { (1..<4).prefix(n).map { LiveStubSession.describe(.int($0), "task \($0)") } }
    func describeTask(_ taskId: PyValue) -> PyValue { LiveStubSession.describe(taskId, "") }
    func waitJob() async {}
    func isLive(_ agent: LiveAgent) -> Bool { locked { live === agent } }
    func liveStopDisconnected() async { locked { disconnected += 1; live = nil } }
}

final class LiveStubResolver: TargetFinder, @unchecked Sendable {
    let cands: [PyValue]
    let lock = NSLock()
    var finds: [PyValue] = []
    var counts = [0, 0, 0, 0]

    init(_ cands: [PyValue]) { self.cands = cands }

    func find(_ target: String, waitS: Double) async throws -> Found? {
        lock.lock(); finds.append([.str(target), .float(waitS)]); lock.unlock()
        guard let (i, s) = try STLiveResolve.matchAx(target, cands) else {
            lock.lock(); counts[3] += 1; lock.unlock()
            return nil
        }
        lock.lock(); counts[0] += 1; lock.unlock()
        let c = cands[i]
        func n(_ k: String) -> Double { STLiveResolve.number(c[k]) ?? 0 }
        return Found(Int(n("x") + n("w") / 2), Int(n("y") + n("h") / 2), STLiveResolve.describe(c), "ax", 0.0, s,
                     c["role"].text)
    }

    var stats: PyValue {
        lock.lock(); defer { lock.unlock() }
        return ["ax": .int(counts[0]), "ax_choice": .int(counts[1]), "grounder": .int(counts[2]), "miss": .int(counts[3])]
    }
}

final class LiveFixedStats: TargetFinder, @unchecked Sendable {
    let value: PyValue
    init(_ value: PyValue) { self.value = value }
    func find(_ target: String, waitS: Double) async throws -> Found? { nil }
    var stats: PyValue { value }
}

final class LiveStubDecider: Decider, @unchecked Sendable {
    let name = "stub"
    let lock = NSLock()
    var asked: [PyValue] = []

    func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws -> [Answer] {
        let q = questions[0]
        lock.lock()
        asked.append([.str(q.name), .str(q.kind), .str(q.instructions), .int(images.count)])
        lock.unlock()
        let s = q.instructions
        if s.contains("boom") { throw DecideError.other(typeName: "RuntimeError", message: "boom") }
        if s.contains("none") { return [] }
        var a = Answer(name: "check", kind: "predicate")
        a.probability = s.contains("nullp") ? nil : s.contains("half") ? 0.5 : s.contains("yes") ? 0.834 : 0.2
        return [a]
    }
}

/// A WebSocket that records what is sent and replays scripted frames, then closes with `code`.
final class LiveFakeWs: LiveWsConnection, @unchecked Sendable {
    let lock = NSLock()
    var sent: [String] = []
    var incoming: [String]
    let code: Int
    var closed = false

    init(_ incoming: [String] = [], code: Int = 1006) {
        self.incoming = incoming
        self.code = code
    }

    var sentNow: [String] { lock.lock(); defer { lock.unlock() }; return sent }

    func send(_ text: String) async throws { lock.lock(); sent.append(text); lock.unlock() }

    func recv() async throws -> String {
        let next: String? = { lock.lock(); defer { lock.unlock() }; return incoming.isEmpty ? nil : incoming.removeFirst() }()
        guard let next else { throw LiveWsClosed(code) }
        return next
    }

    func close() async { lock.lock(); closed = true; lock.unlock() }
}

/// A Gemini session that replays messages, then raises ProviderError(end).
final class LiveStubGemini: GeminiLiveSessionAPI, @unchecked Sendable {
    let lock = NSLock()
    var msgs: [PyValue]
    let end: String
    var audio: [([UInt8], Int)] = []
    var frames: [Bool] = []
    var frameWaits: [Bool] = []
    var texts: [String] = []
    var tools: [[PyValue]] = []

    init(_ msgs: [PyValue], end: String = "closed") {
        self.msgs = msgs
        self.end = end
    }

    func connect() async throws {}
    var reconnectCount: Int { 0 }
    var lastSendAt: Double? { nil }
    func clock() -> Double { 0 }
    func sendAudio(_ pcm: [UInt8], sampleRate: Int) async throws { lock.lock(); audio.append((pcm, sampleRate)); lock.unlock() }

    func sendFrame(_ frame: Frame, wait: Bool) async throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        frameWaits.append(wait)
        return frames.isEmpty ? true : frames.removeFirst()
    }

    func sendText(_ text: String) async throws { lock.lock(); texts.append(text); lock.unlock() }
    func sendToolResponse(_ responses: [PyValue]) async throws { lock.lock(); tools.append(responses); lock.unlock() }

    func recvMessage() async throws -> PyValue {
        let next: PyValue? = {
            lock.lock()
            defer { lock.unlock() }
            return msgs.isEmpty ? Optional<PyValue>.none : .some(msgs.removeFirst())
        }()
        guard let next else { throw ProviderError(end) }
        return next
    }

    func close() async throws {}
}

/// Pillow's decoded pixels for the recorded JPEGs; crops encode to a placeholder (the client's codec's job).
final class LiveFixtureCodec: STJPEGCodec, @unchecked Sendable {
    let images: [Data: STImage]

    init(_ fixture: PyValue) {
        var m: [Data: STImage] = [:]
        if case .dict(let d) = fixture["agent"]["images"] {
            for (_, im) in d.items {
                let jpeg = Data(base64Encoded: im["jpeg"].text)!
                m[jpeg] = STImage(mode: "L", width: im["w"].intValue!, height: im["h"].intValue!,
                                  pixels: LiveFixtures.bytes(im["gray"]))
            }
        }
        images = m
    }

    func decode(_ jpeg: Data) throws -> STImage {
        guard let im = images[jpeg] else { throw PyException("UnidentifiedImageError", "cannot identify image file") }
        return im
    }

    func encode(_ image: STImage, quality: Int) throws -> Data { Data("crop \(image.width)x\(image.height)".utf8) }
}

func liveEvent(_ e: PyValue) -> LiveEvent {
    var ev = LiveEvent(e["kind"].text, text: e["text"].text, final: e["final"].boolValue ?? false,
                       callId: e["call_id"].text, name: e["name"].text, args: e["args"],
                       audio: LiveFixtures.bytes(e["audio"]), active: e["active"].boolValue ?? false)
    if case .dict = e["usage"] {
        let u = e["usage"]
        ev.usage = Usage(u["in_text"].intValue!, u["in_audio"].intValue!, u["in_image"].intValue!, u["out_text"].intValue!,
                         u["out_audio"].intValue!)
    }
    return ev
}

func liveEventValue(_ e: LiveEvent) -> PyValue {
    ["kind": .str(e.kind), "text": .str(e.text), "final": .bool(e.final), "call_id": .str(e.callId), "name": .str(e.name),
     "args": e.args, "audio": .str(LiveFixtures.b64(e.audio)), "active": .bool(e.active),
     "usage": e.usage.map { $0.asDict } ?? .none]
}

func liveFoundValue(_ f: Found) -> PyValue {
    ["x": .int(f.x), "y": .int(f.y), "label": .str(f.label), "via": .str(f.via), "score": .float(f.score),
     "role": .str(f.role)]
}

func liveErrValue(_ e: Error) -> PyValue {
    let (t, m) = LiveAgent.pyError(e)
    return ["error": .str(t), "message": .str(m)]
}
