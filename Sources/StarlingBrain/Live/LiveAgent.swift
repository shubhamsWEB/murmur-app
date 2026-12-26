// Port of starling/live/agent.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): the always-on live session. One realtime model hears the user and watches
// the screen; its function calls become Starling line commands.
//
//     mic PCM ──────────────┐
//     screen frames (≤fps) ─┼─> LiveBackend (Gemini Live / OpenAI Realtime / Qwen)
//                           │         │ tool calls          │ transcripts, audio
//                           │         v                     v
//                           │   act / find / check / say / task   -> client bubble, speaker
//                           │     │      │      │            └─ delegate -> planner loop
//                           │     │      │      └─ Decider (Decisions API)
//                           │     │      └─ Resolver: AX tree -> grounding model
//                           │     └─ Session.live_act -> safety gate -> computer.commands
//
// The Python agent holds the session object (`self.s`); here the session is the `LiveHost` protocol (the parts of
// server.session.Session the agent calls), so the session port adopts it and tests use a stub. Tool calls run as
// Tasks; a cancelled call stops at once (its handler is raced against the cancellation, as asyncio interrupts the
// coroutine where it waits) and still answers "stopped by the user", as the Python's `except CancelledError` does.
// Frames are compared with Pillow's own arithmetic (gray, the BICUBIC resampler, difference, threshold, bounding
// box); JPEG decoding and the crop's encoding are the client's codec (`STCaptureGate.codec`).

import Foundation
import StarlingCore

/// Module-level names of starling/live/agent.py.
public enum STLiveAgent {
    /// LIVE_PROMPT (`sys.platform` decides the host's name and its select-all key).
    public static func livePrompt(windows: Bool = STActKeys.hostIsWindows) -> String {
        let host = windows ? "Windows PC" : "Mac"
        let key = windows ? "ctrl" : "cmd"
        return """
            You are Starling, a voice and screen assistant on the user's \(host). You hear the user live and see their screen as a video (about one frame per second; the newest frame is the current screen).

            Act with tools as soon as the request is clear, even mid-sentence; harmless steps need no permission. Keep spoken replies to a few words and never read out coordinates.

            Tools:
            - act(lines): run Starling command lines in order, one per item:
                click @"target"    double @"target"    move @"target"    scroll @"target" 0 5
                type "text"        press enter         press \(key)+a       wait 300
              @"target" is a short description of a visible element ("search field", "Search button", "second result"); Starling locates it. A ref from find (@t1) also works. Never write pixel coordinates.
              To fill a field: click @"the field", then type "text", then press enter if it should submit.
            - find(target): check whether an element exists and where; returns a ref like t1.
            - check(question): yes/no question about the current screen, answered by a fast verifier. Use it to confirm an outcome instead of guessing.
            - say(text): show a short message on screen (for things the user must read).
            - draw(lines): draw on the user's screen to show where, never acting, one line per item:
                circle @"target" 30    step 1 @"target" "Type here"    label @"target" "This one"    arrow 40 40 @"target"
                answer "a written answer with details"    clear
              @"target" becomes the target's centre. Drawings fade after a few seconds; Esc clears them.
            - task(op, text): op "delegate" hands long or multi-app jobs to the planner (it works while you keep talking; you get a note when it ends), "add" notes a task for later, "status" lists tasks, "stop" stops the delegated job.

            If a tool fails, fix it or tell the user in a few words. If the user corrects you, follow the correction. Spelled letters ("J E V") mean that exact word.
            """
    }

    public static let LIVE_PROMPT = livePrompt()
    /// The prompt's first rule, and Murmur's instead: wait for the whole request, then do only that.
    public static let EAGER = "Act with tools as soon as the request is clear, even mid-sentence; harmless steps need no permission."
    public static let PATIENT = "Act once the user has finished saying what they want; harmless steps need no permission. Do exactly what was asked and nothing more: no extra clicks, checks, searches or steps they didn't ask for. If you couldn't make out what they said, ask in a few words instead of guessing."
    /// Murmur: who a Live session answers. Its microphone is always on, and a model that hears everything took a
    /// film's lines and other people's talk for requests. Added to the instructions while `listensSelectively` is on.
    public static let SELECTIVE = """
        [Who you answer] The microphone is always on and hears more than the user: a film, a video or music playing \
        on this computer, a TV, other people in the room, a phone or video call, and the user talking to someone \
        else or to themselves. Act only on what is said to you: a request, a question, or an answer to what you \
        asked. A sentence that starts with your name ("Starling, …") always is. For anything else do nothing at \
        all: no tool, no reply, no remark that you heard it. Dialogue, narration, lyrics, small talk and one side of \
        a call are never requests, even when they contain words like open, call, send or stop. If you can't tell \
        whether something was said to you and it would send, buy, delete or change something, ask "Was that for \
        me?" before acting.
        """
    /// Set by the app (Murmur's "Listen selectively" setting) before a Live session starts.
    nonisolated(unsafe) public static var listensSelectively = false
    /// Murmur: how Live uses the app's own lines (added after their list when the app has them).
    public static let APP_LINES_NOTE = """
        [Murmur in Live] Write those lines inside act's lines, like any other line: act "open_app \"WhatsApp\"" \
        runs at once, and act's result carries each line's answer. To open or switch to an app always write \
        open_app, never Spotlight, the Dock or the Finder; to find a file write search_files. Act on the screen \
        only for what no line covers. Keep spoken and written replies to a short sentence.
        When the user asks something they should read (an answer, details, a summary, a list, text from the screen), \
        show it on screen with draw: answer @"what it is about" "the answer" puts it beside that thing (answer \
        "the answer" alone when it is about nothing on screen); say only a few words aloud. Answers are typed on \
        screen and hide by themselves once the user has had time to read them (or when they close them, say okay \
        or press Esc); draw clear removes yours.
        """

    /// TOOLS
    public static let TOOLS: [ToolSpec] = {
        func schema(_ json: String) -> STPyDict { (try? STPy.jsonLoads(json))?.object ?? STPyDict() }
        func lines(_ desc: String) -> STPyDict {
            schema(#"{"type": "object", "properties": {"lines": {"type": "array", "items": {"type": "string"}, "description": "\#(desc)"}}, "required": ["lines"]}"#)
        }
        func one(_ name: String) -> STPyDict {
            schema(#"{"type": "object", "properties": {"\#(name)": {"type": "string"}}, "required": ["\#(name)"]}"#)
        }
        return [
            ToolSpec(name: "act", description: #"Run Starling command lines in order (click @"target", type "text", press KEY, scroll, wait). Use @"description" or a find ref instead of coordinates."#,
                     parameters: lines("One command per item.")),
            ToolSpec(name: "find", description: "Locate a visible UI element by description. Returns a ref (t1, t2...) for act, or found=false.",
                     parameters: one("target")),
            ToolSpec(name: "check", description: "Ask a fast verifier a yes/no question about the current screen, e.g. 'Does the result list show Jev?'.",
                     parameters: one("question")),
            ToolSpec(name: "say", description: "Show a short message to the user on screen.", parameters: one("text")),
            ToolSpec(name: "draw", description: #"Draw on the user's screen to show where (circle, arrow, step badge, label, answer card, clear). Never acts. Use @"description" for a place."#,
                     parameters: lines("One draw line per item.")),
            ToolSpec(name: "task", description: "Task list and delegation. op: delegate (planner runs a long job in the background), add, status, stop.",
                     parameters: schema(#"{"type": "object", "properties": {"op": {"type": "string", "enum": ["delegate", "add", "status", "stop"]}, "text": {"type": "string"}}, "required": ["op"]}"#)),
        ]
    }()

    public static let verbPattern = #"^\s*(?:[-*•>]+\s*|\d+[.)]\s+|`+)?([A-Za-z_]+)\b"#
    public static let refPattern = #"(?:(?<=^)|(?<=[\s(,]))@(?:"([^"]+)"|'([^']+)'|(t\d+)\b)"#
    static let VERB = PyPattern(verbPattern)
    static let REF = PyPattern(refPattern)
    /// Lines whose @"target" / @tN become coordinates: pointer actions, and Guide's `point` (it shows a place, never
    /// acts), whose target is only the word right after it: `point "instruction"` is text and stays verbatim.
    public static let REF_VERBS: Set<String> = STCommands.POINTER.union(["point"])
    public static let RAW_TOLERANCE_PX = 16
    /// Outcome words that mean the line did not run. They also appear inside text the user asked to type, so only the
    /// outcome is inspected, never the command.
    public static let ACT_FAIL = ["denied", "error", "skipped", "busy", "refused"]

    /// REF matches: (start, end, group 1, group 2, group 3), code point offsets.
    static func refMatches(_ s: String) -> [(Int, Int, String?, String?, String?)] {
        REF.re.finditer(s).map { ($0.start, $0.end, $0.group(1), $0.group(2), $0.group(3)) }
    }

    /// Cheap energy check on PCM16LE (RMS over full scale).
    public static func voiced(_ pcm: [UInt8], threshold: Double = 0.01) -> Bool {
        let n = min(pcm.count / 2 * 2, 4800) / 2  // first 100 ms is plenty
        if n == 0 { return false }
        var sum = 0
        var count = 0
        var i = 0
        while i < n {
            let v = Int(Int16(bitPattern: UInt16(pcm[2 * i]) | UInt16(pcm[2 * i + 1]) << 8))
            sum += v * v
            count += 1
            i += 4
        }
        return (Double(sum) / Double(count)).squareRoot() / 32768 > threshold
    }

    // MARK: - Pillow's pixels

    static let precisionBits = 32 - 8 - 2

    static func bicubic(_ x: Double) -> Double {
        let a = -0.5
        let x = abs(x)
        if x < 1 { return ((a + 2) * x - (a + 3)) * x * x + 1 }
        if x < 2 { return (((x - 5) * x + 8) * x - 4) * a }
        return 0
    }

    struct Coeffs {
        var ksize: Int
        var bounds: [(Int, Int)]
        var k: [Int32]

        init(_ inSize: Int, _ outSize: Int) {
            let scale = Double(Float(inSize)) / Double(outSize)
            let filterscale = max(scale, 1.0)
            let support = 2.0 * filterscale
            ksize = Int(support.rounded(.up)) * 2 + 1
            bounds = []
            k = [Int32](repeating: 0, count: outSize * ksize)
            var pre = [Double](repeating: 0, count: ksize)
            for xx in 0..<outSize {
                let center = (Double(xx) + 0.5) * scale
                let ss = 1.0 / filterscale
                let xmin = max(0, Int((center - support + 0.5).rounded(.towardZero)))
                let xmax = min(inSize, Int((center + support + 0.5).rounded(.towardZero)))
                let n = max(0, xmax - xmin)
                var ww = 0.0
                for x in 0..<n {
                    let w = bicubic((Double(x) + Double(xmin) - center + 0.5) * ss)
                    pre[x] = w
                    ww += w
                }
                for x in 0..<n {
                    let v = ww != 0 ? pre[x] / ww : pre[x]
                    let scaled = v * Double(1 << STLiveAgent.precisionBits)
                    k[xx * ksize + x] = Int32((v < 0 ? -0.5 + scaled : 0.5 + scaled).rounded(.towardZero))
                }
                bounds.append((xmin, n))
            }
        }
    }

    static func clip8(_ v: Int32) -> UInt8 { UInt8(max(0, min(255, v >> Int32(precisionBits)))) }

    /// `img.resize((w, h))` of an "L" image: Pillow's default BICUBIC, two passes (Pillow 13's order).
    public static func resizeBicubic(_ img: STImage, _ width: Int, _ height: Int) -> STImage {
        let src = img.convertL()
        if width == src.width && height == src.height { return src }
        let (inW, inH) = (src.width, src.height)
        if width == 0 || height == 0 || inW == 0 || inH == 0 { return STImage.new("L", width, height) }
        let needH = width != inW, needV = height != inH
        let (dw, dh) = (inW - width, inH - height)
        let horizontalFirst = !(dh > 0 && dh > dw * 2)
        let horiz = Coeffs(inW, width)
        var vert = Coeffs(inH, height)
        func hpass(_ data: [UInt8], _ w: Int, _ offset: Int, _ rows: Int) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: width * rows)
            for y in 0..<rows {
                let row = (y + offset) * w
                for x in 0..<width {
                    let (xmin, n) = horiz.bounds[x]
                    var ss: Int32 = 1 << Int32(precisionBits - 1)
                    for i in 0..<n { ss = ss &+ Int32(data[row + xmin + i]) &* horiz.k[x * horiz.ksize + i] }
                    out[y * width + x] = clip8(ss)
                }
            }
            return out
        }
        func vpass(_ data: [UInt8], _ w: Int, _ c: Coeffs) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: w * height)
            for y in 0..<height {
                let (ymin, n) = c.bounds[y]
                for x in 0..<w {
                    var ss: Int32 = 1 << Int32(precisionBits - 1)
                    for i in 0..<n { ss = ss &+ Int32(data[(ymin + i) * w + x]) &* c.k[y * c.ksize + i] }
                    out[y * w + x] = clip8(ss)
                }
            }
            return out
        }
        var data = src.pixels
        var w = inW
        if horizontalFirst {
            if needH {
                let first = vert.bounds[0].0
                let last = vert.bounds[height - 1].0 + vert.bounds[height - 1].1
                for i in vert.bounds.indices { vert.bounds[i].0 -= first }
                data = hpass(data, w, first, last - first)
                w = width
            }
            if needV { data = vpass(data, w, vert) }
        } else {
            if needV { data = vpass(data, w, vert) }
            if needH {
                data = hpass(data, w, 0, height)
                w = width
            }
        }
        return STImage(mode: "L", width: w, height: data.count / max(1, w), pixels: data)
    }

    /// (changed fraction 0..1, bounding box in `cur` pixels) between frames.
    public static func diffBox(_ prev: STImage?, _ cur: STImage, threshold: Int = 24) -> (Double, (Int, Int, Int, Int)?) {
        guard let prev, prev.width == cur.width, prev.height == cur.height else {
            return (1.0, (0, 0, cur.width, cur.height))
        }
        let w = 160
        let h = max(1, Int((Double(cur.height * w) / Double(cur.width)).rounded(.toNearestOrEven)))
        let a = resizeBicubic(prev.convertL(), w, h)
        let b = resizeBicubic(cur.convertL(), w, h)
        var (x0, y0, x1, y1) = (Int.max, Int.max, 0, 0)
        var any = false
        for y in 0..<h {
            for x in 0..<w where abs(Int(a.pixels[y * w + x]) - Int(b.pixels[y * w + x])) > threshold {
                any = true
                x0 = min(x0, x)
                y0 = min(y0, y)
                x1 = max(x1, x + 1)
                y1 = max(y1, y + 1)
            }
        }
        if !any { return (0.0, nil) }
        let sx = Double(cur.width) / Double(w), sy = Double(cur.height) / Double(h)
        let box = (Int(Double(x0) * sx), Int(Double(y0) * sy), Int(Double(x1) * sx) + 1, Int(Double(y1) * sy) + 1)
        return (Double((x1 - x0) * (y1 - y0)) / Double(w * h), box)
    }

    /// `LiveAgent._crop(f, img, box)`: the changed region, padded 24 px, as its own frame, and the note that says
    /// where it sits. Throws Pillow's ValueError for a box past the image, or the codec's error.
    public static func cropFrame(_ f: Frame, _ img: STImage, _ box: (Int, Int, Int, Int)) throws -> (Frame, String) {
        let pad = 24
        let (x0, y0) = (max(0, box.0 - pad), max(0, box.1 - pad))
        let (x1, y1) = (min(img.width, box.2 + pad), min(img.height, box.3 + pad))
        if x1 < x0 { throw PyException("ValueError", "Coordinate 'right' is less than 'left'") }
        if y1 < y0 { throw PyException("ValueError", "Coordinate 'lower' is less than 'upper'") }
        let b = img.bands
        var px = [UInt8]()
        px.reserveCapacity((x1 - x0) * (y1 - y0) * b)
        for y in y0..<y1 {
            let row = y * img.width
            px.append(contentsOf: img.pixels[((row + x0) * b)..<((row + x1) * b)])
        }
        let region = STImage(mode: img.mode, width: x1 - x0, height: y1 - y0, pixels: px)
        let jpeg = try STCaptureGate.encodeJpeg(region, quality: 75)
        let note = "Screen update: only the region x=\(x0) y=\(y0) w=\(x1 - x0) h=\(y1 - y0) of the \(img.width)x\(img.height) screen changed; this image is that region."
        var meta = f.meta
        meta["crop"] = [.int(x0), .int(y0), .int(x1 - x0), .int(y1 - y0)]
        return (Frame(jpeg, x1 - x0, y1 - y0, f.t, seq: f.seq, meta: meta), note)
    }

    // MARK: - act outcomes

    /// The text inside the last balanced parenthesis group at the end of `text`, or nil. Parentheses inside
    /// double-quoted text (element names, typed text; inner quotes are backslash-escaped) do not count.
    public static func trailingGroup(_ text: String) -> String? {
        guard text.hasSuffix(")") else { return nil }
        let c = Array(text.unicodeScalars)
        func escaped(_ i: Int) -> Bool {
            var n = 0
            while i - n - 1 >= 0 && c[i - n - 1] == "\\" { n += 1 }
            return n % 2 == 1
        }
        var depth = 0
        var quoted = false
        for i in stride(from: c.count - 1, through: 0, by: -1) {
            if c[i] == "\"" && !escaped(i) {
                quoted.toggle()
            } else if quoted {
                continue
            } else if c[i] == ")" {
                depth += 1
            } else if c[i] == "(" {
                depth -= 1
                if depth == 0 {
                    var s = String.UnicodeScalarView()
                    s.append(contentsOf: c[(i + 1)..<(c.count - 1)])
                    return String(s)
                }
            }
        }
        return nil
    }

    /// True when one `act` result says that line did not run.
    ///
    /// A result is either a bare outcome (`busy: ...`, `denied: ...`) or a command plus the outcome the brain appends
    /// (`type "busy" (ok)`, `click 1 2 (denied: risk 1.00 (not confirmed))`).
    public static func actFailed(_ status: String) -> Bool {
        let text = STPy.strip(status)
        if text.isEmpty || text == "no result" { return true }
        // Only the brain's own trailing group counts: a reason can quote an element name such as button "Send (ok)",
        // which must never read as ok.
        let known = { (o: String) in STPy.startsWith(o, anyOf: ACT_FAIL + ["ok", "pointer "]) }
        guard let outcome = trailingGroup(text), known(outcome) else {
            // No outcome group the brain wrote (bare "busy: ...", or a status that cannot be read): fail closed, so
            // it never lets a batch go on.
            return !STPy.endsWith(text, "(ok)")
        }
        if STPy.startsWith(outcome, "ok") { return false }
        if STPy.startsWith(outcome, "pointer ") {
            let parts = STPy.split(outcome)
            let kind = parts.count > 1 ? STPy.rstrip(parts[1], ",") : ""
            return !["done", "pressed"].contains(kind)
        }
        return STPy.startsWith(outcome, anyOf: ACT_FAIL)
    }

    /// `s[-n:]`
    static func tail(_ s: String, _ n: Int) -> String {
        let count = STPy.len(s)
        return count <= n ? s : STPy.slice(s, count - n)
    }
}

/// `with session.live_turn() as held:` — `held` says whether this batch has the turn; `release()` leaves it.
public final class TurnGuard: @unchecked Sendable {
    public let held: Bool
    private var onRelease: (() -> Void)?
    private let lock = NSLock()

    public init(_ held: Bool, release: (() -> Void)? = nil) {
        self.held = held
        self.onRelease = release
    }

    public func release() {
        lock.lock()
        let r = onRelease
        onRelease = nil
        lock.unlock()
        r?()
    }

    deinit { onRelease?() }
}

/// What the agent uses of `server.session.Session` (`self.s` in the Python).
public protocol LiveHost: AnyObject, Sendable {
    /// `s.clock.now()`
    func now() -> Double
    /// `s.ring.newest()`
    func newestFrame() -> Frame?
    /// `await s.ring.wait_for(predicate, timeout=timeout)`
    func waitFrame(_ predicate: @escaping @Sendable (Frame) -> Bool, timeout: Double) async -> Frame?
    /// `await s.emit(kind, **data)`
    func emit(_ kind: String, _ data: PyValueDict) async
    /// `await s.emit_media(kind, payload)`
    func emitMedia(_ kind: Int, _ payload: [UInt8]) async
    /// `s.live_turn()`
    func liveTurn() -> TurnGuard
    /// `await s.live_act(lines)`: one outcome per line.
    func liveAct(_ lines: [String]) async throws -> [String]
    /// `await s.start(text, user=user)`: the task's `{"task_id", "state"}`; throws ValueError (busy) or another error.
    func start(_ text: String, user: Bool) async throws -> PyValue
    /// `s.tasks.add(text).id`
    func addTask(_ text: PyValue) -> PyValue
    /// `await s.publish_tasks()`
    func publishTasks() async
    /// `await s.stop()`
    func stop() async
    /// `[s.describe(t) for t in s.tasks.recent(n)]`
    func recentTasks(_ n: Int) -> [PyValue]
    /// `s.describe(s.tasks.get(task_id))`
    func describeTask(_ taskId: PyValue) -> PyValue
    /// `await asyncio.gather(s.job, return_exceptions=True)` when a job runs.
    func waitJob() async
    /// `s.live is agent`
    func isLive(_ agent: LiveAgent) -> Bool
    /// Murmur: what the instructions add for the app's own lines ("" without them).
    func liveInstructions() -> String
    /// Murmur: the app lines' answers from the last act (taken once).
    func takeLiveAnswers() async -> [String]
    /// `await s.live_stop(disconnected=True)`
    func liveStopDisconnected() async
}

extension LiveHost {
    public func liveInstructions() -> String { "" }
    public func takeLiveAnswers() async -> [String] { [] }
}

public struct LiveMetrics: Equatable, Sendable {
    public var startedT = 0.0
    public var framesSent = 0
    public var framesSkipped = 0
    public var cropsSent = 0
    public var audioS = 0.0
    public var toolCalls: [PyValue] = []
    public var usage = Usage()
    public var decisions = 0
    public var decisionTokens = 0
    public var interrupts = 0
    public var errors: [String] = []
    public var speechEvents: [(Double, Bool)] = []

    public static func == (a: LiveMetrics, b: LiveMetrics) -> Bool {
        a.framesSent == b.framesSent && a.toolCalls == b.toolCalls && a.usage == b.usage && a.errors == b.errors
            && a.interrupts == b.interrupts && a.decisions == b.decisions
    }
}

/// A running tool call or delegate watcher, as `cancelTools()` returns it.
public struct ToolHandle: Sendable {
    let task: Task<Void, Never>
    public func wait() async { await task.value }
}

public final class LiveAgent: @unchecked Sendable {
    public let s: LiveHost
    public let backend: LiveBackend
    public let resolver: TargetFinder?
    public let decider: Decider?
    public let cropBelow: Double
    public let keepaliveS: Double
    /// Frame pacing (LiveKit-style): the backend's max fps while the user speaks or the agent acts, one frame per
    /// `idleGapS` otherwise.
    public let idleGapS: Double
    public let busyHoldS: Double
    /// Spoken replies are opt-in: the model's voice goes to the client only when it asked for it (live.start speak:
    /// true); transcripts always do.
    public let speak: Bool

    // The Python instance attributes, under `lock`.
    private let lock = NSLock()
    public var lastVoiceT: Double { get { locked { _lastVoiceT } } set { locked { _lastVoiceT = newValue } } }
    public var lastToolT: Double { get { locked { _lastToolT } } set { locked { _lastToolT = newValue } } }
    public var trace: [PyValue] { locked { _trace } }
    public var metrics: LiveMetrics { get { locked { _metrics } } set { locked { _metrics = newValue } } }
    /// `refs`, in insertion order ("t1", "t2", ...).
    public var refs: [(String, Found)] { locked { _refs } }
    public var repeatedCalls: Int { locked { _repeatedCalls } }
    public var lastActT: Double? { locked { _lastActT } }
    public var agentText: String { locked { _agentText } }
    public var userText: String { locked { _userText } }
    public var closed: Bool { locked { _closed } }
    /// `len(self.tasks)`
    public var tasksCount: Int { locked { tasks.count } }

    private var _lastVoiceT = -1e9
    private var _lastToolT = -1e9
    private var _trace: [PyValue] = []
    private var _metrics = LiveMetrics()
    private var _refs: [(String, Found)] = []
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var toolTasks: [String: Int] = [:]
    private var cancelledCalls: Set<String> = []
    /// Answers to finished calls by id (the newest 64), in insertion order.
    private var answered: [(String, PyValue)] = []
    private var _repeatedCalls = 0
    private var _lastActT: Double?
    private var _agentText = ""
    private var _userText = ""
    private var _closed = false
    private var loops: [(Int, Task<Void, Never>)] = []
    private var nextKey = 1
    private var audioQueue: [[UInt8]?] = []
    private var audioWaiter: CheckedContinuation<[UInt8]?, Never>?
    private let actLock = STLiveAsyncLock()
    /// Replace `frame_gap` (the Python tests assign `agent.frame_gap = lambda: 0`).
    public var frameGapOverride: (@Sendable () -> Double)?

    @TaskLocal static var currentKey: Int?

    public init(_ session: LiveHost, _ backend: LiveBackend, _ resolver: TargetFinder?, _ decider: Decider?,
                cropBelow: Double = 0.3, keepaliveS: Double = 60.0, idleGapS: Double = 3.0, busyHoldS: Double = 4.0,
                speak: Bool = false)
    {
        self.s = session
        self.backend = backend
        self.resolver = resolver
        self.decider = decider
        self.cropBelow = cropBelow
        self.keepaliveS = keepaliveS
        self.idleGapS = idleGapS
        self.busyHoldS = busyHoldS
        self.speak = speak
    }

    func locked<T>(_ f: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return f()
    }

    private func key() -> Int { locked { nextKey += 1; return nextKey } }

    /// The answer kept for a call id.
    public func answered(_ callId: String) -> PyValue? { locked { answered.first { $0.0 == callId }?.1 } }

    // MARK: - lifecycle

    public func start() async throws {
        // Murmur: the assistant's name in the instructions (Starling's by default).
        // Its tools' descriptions too ("Run Starling command lines" ...).
        let tools = STLiveAgent.TOOLS.map { t in
            ToolSpec(name: t.name, description: STBrand.named(t.description), parameters: t.parameters)
        }
        // Murmur: the app's own lines (open_app, search_files …) when it has them.
        let extra = s.liveInstructions()
        var base = STBrand.named(STLiveAgent.LIVE_PROMPT)
        // Murmur: act on the whole request, not half of it (Starling acts mid-sentence).
        if !extra.isEmpty { base = base.replacingOccurrences(of: STLiveAgent.EAGER, with: STLiveAgent.PATIENT) }
        let system = base + (extra.isEmpty ? "" : "\n\n" + extra)
            + (STLiveAgent.listensSelectively ? "\n\n" + STBrand.named(STLiveAgent.SELECTIVE) : "")
        try await backend.connect(system, tools)
        let now = s.now()
        locked { _metrics.startedT = now }
        var made: [(Int, Task<Void, Never>)] = []
        for which in 0..<3 {
            let k = key()
            let t = Task {
                await LiveAgent.$currentKey.withValue(k) {
                    switch which {
                    case 0: await self.eventsLoop()
                    case 1: await self.framesLoop()
                    default: await self.audioLoop()
                    }
                }
            }
            made.append((k, t))
        }
        locked { loops = made }
    }

    /// Whether the pumps have all ended.
    public var loopTasks: [Task<Void, Never>] { locked { loops.map(\.1) } }

    public func close() async throws {
        locked { _closed = true }
        _ = cancelTools()
        // A provider disconnect initiates shutdown from the event loop task itself.
        let me = LiveAgent.currentKey
        let others = locked { loops.filter { $0.0 != me }.map(\.1) }
        for t in others { t.cancel() }
        endAudio()
        for t in others { await t.value }
        try await backend.close()
    }

    /// Cancel the running tool calls and return them, so a caller can wait until they have let go of the session.
    /// The calling task is left alone: `task stop` is itself a tool and has to finish Session.stop and send its reply.
    public func cancelTools() -> [ToolHandle] {
        let caller = LiveAgent.currentKey
        let running = locked { tasks.filter { $0.key != caller }.map(\.value) }
        for t in running { t.cancel() }
        return running.map { ToolHandle(task: $0) }
    }

    /// The running tool calls and watchers, without cancelling them (`list(agent.tasks)` to gather).
    public func taskHandles() -> [ToolHandle] { locked { tasks.values.map { ToolHandle(task: $0) } } }

    /// Client mic PCM16 24 kHz. Never blocks the receive loop.
    public func feedAudio(_ pcm: [UInt8]) {
        lock.lock()
        if let w = audioWaiter {
            audioWaiter = nil
            lock.unlock()
            w.resume(returning: pcm)
            return
        }
        if audioQueue.count < 500 { audioQueue.append(pcm) }
        lock.unlock()
    }

    /// `audio_q.put_nowait(None)`: ends the audio pump.
    public func endAudio() {
        lock.lock()
        if let w = audioWaiter {
            audioWaiter = nil
            lock.unlock()
            w.resume(returning: nil)
            return
        }
        audioQueue.append(nil)
        lock.unlock()
    }

    private func nextAudio() async -> [UInt8]? {
        await withCheckedContinuation { (c: CheckedContinuation<[UInt8]?, Never>) in
            lock.lock()
            if !audioQueue.isEmpty {
                let v = audioQueue.removeFirst()
                lock.unlock()
                c.resume(returning: v)
            } else {
                audioWaiter = c
                lock.unlock()
            }
        }
    }

    // MARK: - pumps

    func audioLoop() async {
        while !Task.isCancelled {
            guard let pcm = await nextAudio() else { return }
            let now = s.now()
            locked {
                _metrics.audioS += Double(pcm.count) / 2 / 24000
                if STLiveAgent.voiced(pcm) { _lastVoiceT = now }
            }
            do { try await backend.sendAudio(pcm, 24000) } catch { return }
        }
    }

    /// Seconds between frames right now.
    public func frameGap() -> Double {
        if let f = locked({ frameGapOverride }) { return f() }
        let now = s.now()
        let busy = locked { now - _lastVoiceT < 1.0 || now - _lastToolT < busyHoldS || !tasks.isEmpty }
        let fast = 1.0 / max(0.05, backend.maxFps)
        return busy ? fast : max(fast, idleGapS)
    }

    /// Change-gated frames at <= the backend's fps (paced by activity); crops of small changes for backends that bill
    /// each image separately. Runs until cancelled or a send fails.
    public func framesLoop() async {
        var lastSeq = 0
        var lastSent = STClock.monotonic() - 1e9
        var prev: STImage?
        while !Task.isCancelled {
            let after = lastSeq
            let host = s
            let waited: Frame?? = await STLiveAsync.race(timeout: nil) { await host.waitFrame({ $0.seq > after }, timeout: 5) }
            if Task.isCancelled { return }
            if waited ?? nil == nil {
                let f = s.newestFrame()
                if let f, prev != nil, backend.idleS > keepaliveS {
                    do { _ = try await backend.sendFrame(f, "") } catch { return }  // keeps the 120 s idle timer away
                }
                continue
            }
            // Wait out the gap, but wake early when the user starts talking.
            while true {
                let wait = frameGap() - (STClock.monotonic() - lastSent)
                if wait <= 0 || Task.isCancelled { break }
                await STLiveAsync.sleep(min(wait, 0.1))
            }
            guard let f = s.newestFrame() else { return }
            lastSeq = f.seq
            guard let codec = STCaptureGate.codec, let img = try? codec.decode(f.jpeg).convertRGB() else { continue }
            let (frac, box) = STLiveAgent.diffBox(prev, img)
            guard let box else {
                locked { _metrics.framesSkipped += 1 }
                continue
            }
            var send = f, note = ""
            if backend.prefersCrops && prev != nil && frac < cropBelow {
                guard let (c, n) = try? STLiveAgent.cropFrame(f, img, box) else { return }
                send = c
                note = n
                locked { _metrics.cropsSent += 1 }
            }
            do {
                if try await backend.sendFrame(send, note) {
                    locked { _metrics.framesSent += 1 }
                    lastSent = STClock.monotonic()
                    prev = img
                }
            } catch {
                return
            }
        }
    }

    func eventsLoop() async {
        final class Events: @unchecked Sendable {
            var it: AsyncThrowingStream<LiveEvent, Error>.AsyncIterator
            init(_ s: AsyncThrowingStream<LiveEvent, Error>) { it = s.makeAsyncIterator() }
        }
        let events = Events(backend.events())
        while !Task.isCancelled {
            // A cancelled pump stops at once, as asyncio interrupts the generator where it waits.
            let next: LiveEvent?? = await STLiveAsync.race(timeout: nil) { try? await events.it.next() }
            guard let ev = next ?? nil else { return }  // cancelled, ended, or the generator's exception
            await onEvent(ev)
            if ev.kind == "closed" {
                if s.isLive(self) { await s.liveStopDisconnected() }
                return
            }
        }
    }

    private func t3() -> Double { STPy.round(s.now(), 3) }

    /// `_on_event(ev)`
    public func onEvent(_ ev: LiveEvent) async {
        switch ev.kind {
        case "tool_call":
            let cid = ev.callId
            let t = t3()
            let repeated: (Bool, PyValue?) = locked {
                guard !cid.isEmpty, toolTasks[cid] != nil || answered.contains(where: { $0.0 == cid }) else {
                    return (false, nil)
                }
                // The same call again (a reconnect that resends it): never a second click. A running call answers
                // when it finishes.
                _repeatedCalls += 1
                _trace.append(.dict(["t": .float(t), "repeated_call": .str(ev.name)]))
                return (true, answered.first { $0.0 == cid }?.1)
            }
            if repeated.0 {
                if let a = repeated.1 { await reply(ev, a) }
                return
            }
            spawnTool(ev)
        case "tool_cancel":
            let ids = ((try? ev.args.get("ids")) ?? nil).flatMap { v -> [String]? in
                if case .list(let l) = v { return l.map(\.pyStr) }
                return nil
            } ?? []
            locked {
                for cid in ids {
                    guard let k = toolTasks[cid], let task = tasks[k] else { continue }
                    cancelledCalls.insert(cid)
                    task.cancel()
                }
            }
        case "transcript_in":
            let t = t3()
            let text: String = locked {
                _userText = ev.final ? ev.text : _userText + ev.text
                _trace.append(.dict(["t": .float(t), "user": .str(STLiveAgent.tail(_userText, 200))]))
                return STLiveAgent.tail(_userText, 400)
            }
            await s.emit("live.transcript", ["role": "user", "text": .str(text), "final": .bool(ev.final)])
        case "transcript_out":
            let text: String = locked {
                _agentText += ev.text
                return STLiveAgent.tail(_agentText, 400)
            }
            await s.emit("live.transcript", ["role": "agent", "text": .str(text), "final": false])
        case "audio_out":
            if speak { await s.emitMedia(3, ev.audio) }
        case "activity":
            let now = s.now()
            locked {
                _metrics.speechEvents.append((now, ev.active))
                _trace.append(.dict(["t": .float(STPy.round(now, 3)), "vad": .str(ev.active ? "start" : "end")]))
                if ev.active { _userText = "" }
            }
            await s.emit("live.activity", ["who": "user", "active": .bool(ev.active)])
        case "interrupted":
            // Discard the partial reply before either turn_complete or the next reply arrives.
            locked {
                _agentText = ""
                _metrics.interrupts += 1
            }
            await s.emit("live.activity", ["who": "agent", "active": false, "interrupted": true])
        case "turn_complete":
            let t = t3()
            let text: String? = locked {
                let text = _agentText
                _agentText = ""
                if STPy.strip(text).isEmpty { return nil }
                _trace.append(.dict(["t": .float(t), "agent": .str(STLiveAgent.tail(text, 200))]))
                return STLiveAgent.tail(text, 400)
            }
            if let text { await s.emit("live.transcript", ["role": "agent", "text": .str(text), "final": true]) }
        case "usage":
            if let u = ev.usage { locked { _metrics.usage.add(u) } }
        case "error":
            locked { _metrics.errors.append(STPy.slice(ev.text, 0, 200)) }
        default:
            break
        }
    }

    private func spawnTool(_ ev: LiveEvent) {
        let k = key()
        let cid = ev.callId
        lock.lock()
        let task = Task {
            await LiveAgent.$currentKey.withValue(k) {
                await self.runTool(ev)
            }
            self.locked {
                self.tasks[k] = nil
                if !cid.isEmpty {
                    self.cancelledCalls.remove(cid)
                    // Cancelled before it answered: still never run again.
                    if !self.answered.contains(where: { $0.0 == cid }) {
                        self.answered.append((cid, ["ok": false, "error": "cancelled"]))
                    }
                    if self.toolTasks[cid] == k { self.toolTasks[cid] = nil }
                }
            }
        }
        tasks[k] = task
        if !cid.isEmpty { toolTasks[cid] = k }
        lock.unlock()
    }

    // MARK: - tools

    private func runTool(_ ev: LiveEvent) async {
        let t0 = s.now()
        locked { _lastToolT = t0 }
        let result = await STLiveAsync.race(timeout: nil) { await self.dispatch(ev.name, ev.args) }
        guard let result else {
            let mine = locked { cancelledCalls.remove(ev.callId) != nil }
            if !mine { await reply(ev, ["ok": false, "error": "stopped by the user"]) }
            return
        }
        await finishTool(ev, t0, result)
    }

    /// `await agent._tool(ev)` in place (no task): the handler, its metrics and trace, and the reply.
    public func tool(_ ev: LiveEvent) async {
        let t0 = s.now()
        locked { _lastToolT = t0 }
        let result = await dispatch(ev.name, ev.args)
        await finishTool(ev, t0, result)
    }

    private func finishTool(_ ev: LiveEvent, _ t0: Double, _ result: PyValue) async {
        let done = s.now()
        locked {
            _lastToolT = done
            let ok = ((try? result.get("ok")) ?? nil)?.truthy ?? true
            _metrics.toolCalls.append(.dict(["t": .float(t0), "done_t": .float(done), "name": .str(ev.name),
                                             "args": ev.args, "ok": .bool(ok)]))
            _trace.append(.dict(["t": .float(STPy.round(t0, 3)), "ms": .int(Int(((done - t0) * 1000).rounded(.toNearestOrEven))),
                                 "tool": .str(ev.name), "args": ev.args, "result": result]))
        }
        await reply(ev, result)
    }

    /// The handler's result, with the Python's error results for exceptions.
    public func dispatch(_ name: String, _ args: PyValue) async -> PyValue {
        let params: [String: [String]] = ["act": ["lines"], "find": ["target"], "check": ["question"], "say": ["text"],
                                          "task": ["op", "text"], "draw": ["lines"]]
        guard let allowed = params[name] else { return ["ok": false, "error": .str("unknown tool \(name)")] }
        func bad(_ msg: String) -> PyValue { ["ok": false, "error": .str(STPy.slice("bad arguments: \(msg)", 0, 200))] }
        guard case .dict(let a) = args else {
            return bad("starling.live.agent.LiveAgent.tool_\(name)() argument after ** must be a mapping, not \(args.typeName)")
        }
        if let k = a.keys.first(where: { !allowed.contains($0) }) {
            return bad("LiveAgent.tool_\(name)() got an unexpected keyword argument '\(k)'")
        }
        do {
            switch name {
            case "act": return try await toolAct(a)
            case "find": return try await toolFind(a)
            case "check": return try await toolCheck(a)
            case "say": return try await toolSay(a)
            case "task": return try await toolTask(a)
            default: return try await toolDraw(a)
            }
        } catch {
            let (t, m) = LiveAgent.pyError(error)
            if t == "TypeError" { return bad(m) }
            return ["ok": false, "error": .str(STPy.slice("\(t): \(m)", 0, 200))]
        }
    }

    /// An error as the Python's exception: class name and `str()`.
    static func pyError(_ e: Error) -> (String, String) {
        if let p = e as? STPyError { return (p.pyTypeName, p.pyMessage) }
        if let d = e as? DecideError { return (d.typeName, d.message) }
        if e is CancellationError { return ("CancelledError", "") }
        return (String(describing: type(of: e)), "\(e)")
    }

    private func reply(_ ev: LiveEvent, _ result: PyValue) async {
        if !ev.callId.isEmpty {
            locked {
                if let i = answered.firstIndex(where: { $0.0 == ev.callId }) {
                    answered[i].1 = result
                } else {
                    answered.append((ev.callId, result))
                }
                while answered.count > 64 { answered.removeFirst() }
            }
        }
        do {
            try await backend.sendToolResult(ev.callId, ev.name, result)
        } catch {
            let m = LiveAgent.pyError(error).1
            locked { _metrics.errors.append(STPy.slice("tool reply: \(m)", 0, 200)) }
        }
    }

    private func addRef(_ f: Found) -> String {
        locked {
            let k = "t\(_refs.count + 1)"
            _refs.append((k, f))
            return k
        }
    }

    private func ref(_ key: String) -> Found? { locked { _refs.first { $0.0 == key }?.1 } }

    private func find(_ target: String, _ waitS: Double) async throws -> Found? {
        guard let resolver else { throw PyException("AttributeError", "'NoneType' object has no attribute 'find'") }
        return try await resolver.find(target, waitS: waitS)
    }

    private func toolFind(_ a: PyValueDict) async throws -> PyValue {
        let v = a["target"] ?? .str("")
        guard case .str(let target) = v else {
            throw PyException("AttributeError", "'\(v.typeName)' object has no attribute 'lower'")
        }
        guard let f = try await find(target, 0.6) else { return ["ok": true, "found": false, "target": .str(target)] }
        await s.emit("ink.draw", ["shape": "circle",
                                  "params": ["x": .int(f.x - 14), "y": .int(f.y - 14), "w": 28, "h": 28],
                                  "color": "#4285ff", "ttl_ms": 900])
        let r = addRef(f)
        return ["ok": true, "found": true, "ref": .str(r), "label": .str(f.label), "via": .str(f.via)]
    }

    /// Replace @"target" / @tN with coordinates: `.success(line)` or `.failure(error)`.
    public func resolveLine(_ line: String) async throws -> Result<String, LiveLineError> {
        let m = STLiveAgent.VERB.match(line)
        var verb = ""
        var verbEnd = 0
        if let m {
            let word = (m.group(1) ?? "").lowercased()
            verb = STCommands.VERB_ALIASES[word] ?? word
            verbEnd = m.end
        }
        var resolved = line
        let matches = STLiveAgent.refMatches(resolved)
        if STLiveAgent.REF_VERBS.contains(verb) && !matches.isEmpty {
            let scalars = Array(resolved.unicodeScalars)
            func sub(_ a: Int, _ b: Int) -> String {
                var v = String.UnicodeScalarView()
                v.append(contentsOf: scalars[a..<b])
                return String(v)
            }
            var parts = ""
            var pos = 0
            let rest = sub(verbEnd, scalars.count)
            let targetAt = scalars.count - STPy.len(STPy.lstrip(rest))
            for (start, end, g1, g2, g3) in matches {
                if verb == "point" && start != targetAt { continue }
                parts += sub(pos, start)
                let f: Found
                if let desc = g1 ?? g2 {
                    guard let found = try await find(desc, 1.5) else {
                        return .failure(LiveLineError("could not find \(STPy.repr(desc)) on screen"))
                    }
                    _ = addRef(found)
                    f = found
                } else {
                    let k = g3 ?? ""
                    guard let found = ref(k) else { return .failure(LiveLineError("unknown ref \(k)")) }
                    f = found
                }
                parts += "\(f.x) \(f.y)"
                pos = end
            }
            parts += sub(pos, scalars.count)
            resolved = parts
        }
        let frame = s.newestFrame()
        let p = STCommands.parseLine(resolved, width: frame?.width, height: frame?.height)
        guard let p else { return .failure(LiveLineError("not a command: \(STPy.repr(line))")) }
        guard case .command(let cmd) = p else {
            if case .rejected(let r) = p { return .failure(LiveLineError("bad line \(STPy.repr(line)): \(r.reason)")) }
            fatalError()
        }
        if STCommands.POINTER.contains(cmd.verb) {
            func arg(_ k: String) throws -> Int {
                guard let v = cmd.args[k]?.int else { throw PyException("KeyError", STPy.repr(k)) }
                return v
            }
            let pts = cmd.verb == "drag"
                ? [(try arg("x1"), try arg("y1")), (try arg("x2"), try arg("y2"))]
                : [(try arg("x"), try arg("y"))]
            let rs = refs
            for (x, y) in pts {
                let near = rs.contains {
                    abs($0.1.x - x) <= STLiveAgent.RAW_TOLERANCE_PX && abs($0.1.y - y) <= STLiveAgent.RAW_TOLERANCE_PX
                }
                if !near {
                    return .failure(LiveLineError("\(STPy.repr(line)): use @\"description\" or a find ref, not raw coordinates"))
                }
            }
        }
        return .success(resolved)
    }

    /// `lines` as act/draw read it: nil for "no lines"; throws for a value Python cannot slice.
    private static func readLines(_ a: PyValueDict) throws -> [PyValue]? {
        guard let v = a["lines"] else { return nil }
        switch v {
        case .str(let s):
            let items = STLiveResolve.splitlines(s).filter { !STPy.strip($0).isEmpty }.prefix(12).map { PyValue.str($0) }
            return items.isEmpty ? nil : Array(items)
        case .list(let l) where !l.isEmpty: return Array(l.prefix(12))
        case let v where !v.truthy: return nil
        case .dict: throw PyException("KeyError", "slice(None, 12, None)")
        default: throw PyException("TypeError", "'\(v.typeName)' object is not subscriptable")
        }
    }

    private static func itemStr(_ v: PyValue) throws -> String {
        guard case .str(let s) = v else {
            throw PyException("AttributeError", "'\(v.typeName)' object has no attribute 'strip'")
        }
        return s
    }

    private func toolAct(_ a: PyValueDict) async throws -> PyValue {
        // A value that cannot be sliced fails at `lines[:12]`, inside the turn.
        var lines: [PyValue] = []
        var sliceError: Error?
        do {
            guard let l = try LiveAgent.readLines(a) else { return ["ok": false, "error": "no lines"] }
            lines = l
        } catch {
            sliceError = error
        }
        await actLock.lock()
        defer { actLock.unlock() }
        var done: [PyValue] = []
        // One turn for the whole batch: a typed request, an instant command or a delegated task cannot start between
        // two lines (while the next target is looked up) and act in the middle.
        let turn = s.liveTurn()
        defer { turn.release() }
        if !turn.held {
            return ["ok": false, "done": .list(done), "error": "busy: another action is running (task stop to cancel it)"]
        }
        if let sliceError { throw sliceError }
        for item in lines {
            let line = STPy.strip(try LiveAgent.itemStr(item))
            let resolved: String
            switch try await resolveLine(line) {
            case .success(let r): resolved = r
            case .failure(let e): return ["ok": false, "done": .list(done), "error": .str(e.message)]
            }
            let out = try await s.liveAct([resolved])
            let status = out.last ?? "no result"
            done.append(.str(status))
            let now = s.now()
            locked { _lastActT = now }
            let answers = await s.takeLiveAnswers()  // Murmur: what an app line found or did, for the model
            if !answers.isEmpty { done.append(contentsOf: answers.map { .str($0) }) }
            if STLiveAgent.actFailed(status) { return ["ok": false, "done": .list(done), "error": .str(status)] }
        }
        return ["ok": true, "done": .list(done)]
    }

    /// Draw lines only (draw.py), through the same path as act: the brain's draw limits, the client's checks.
    /// @"target" becomes its centre.
    private func toolDraw(_ a: PyValueDict) async throws -> PyValue {
        guard let lines = try LiveAgent.readLines(a) else { return ["ok": false, "error": "no lines"] }
        let frame = s.newestFrame()
        var ready: [String] = []
        for item in lines {
            var line = STPy.strip(try LiveAgent.itemStr(item))
            while let (start, end, g1, g2, g3) = STLiveAgent.refMatches(line).first {
                let desc = g1 ?? g2
                let f: Found?
                if let desc { f = try await find(desc, 1.5) } else { f = ref(g3 ?? "") }
                guard let f else {
                    return ["ok": false, "error": .str("could not find \(STPy.repr(desc ?? g3 ?? "")) on screen")]
                }
                if desc != nil { _ = addRef(f) }
                line = STPy.slice(line, 0, start) + "\(f.x) \(f.y)" + STPy.slice(line, end)
            }
            let p = STCommands.parseLine(line, width: frame?.width, height: frame?.height)
            if case .command(let c) = p, STDraw.ALL_DRAW_VERBS.contains(c.verb) {
                ready.append(c.raw)
                continue
            }
            var reason = "not a draw line"
            if case .rejected(let r) = p { reason = r.reason }
            return ["ok": false, "error": .str("\(STPy.repr(line)): \(reason)")]
        }
        await actLock.lock()
        let out: [String]
        do {
            out = try await s.liveAct(ready)
        } catch {
            actLock.unlock()
            throw error
        }
        actLock.unlock()
        let ok = !out.contains { $0.contains("denied") || $0.contains("error") || $0.contains("not drawn") }
        return ["ok": .bool(ok), "done": .list(out.map { .str($0) })]
    }

    private func toolCheck(_ a: PyValueDict) async throws -> PyValue {
        let question: String
        if let v = a["question"], v.truthy { question = v.pyStr } else { question = "Is the task done?" }
        if let t = lastActT {
            // look at a frame taken after the last action
            _ = await s.waitFrame({ $0.t > t + 0.15 }, timeout: 1.2)
        }
        guard let frame = s.newestFrame() else { return ["ok": false, "error": "no screen frame"] }
        guard let decider else { throw PyException("AttributeError", "'NoneType' object has no attribute 'decide'") }
        let q = Question(name: "check", kind: "predicate", instructions: question)
        let r: Result<[Answer], Error>? = await STLiveAsync.race(timeout: 8) {
            do { return .success(try await decider.decide([q], text: "", images: [frame], state: nil)) } catch {
                return .failure(error)
            }
        }
        guard let r else { throw PyException("TimeoutError", "") }
        let answers = try r.get()
        locked { _metrics.decisions += 1 }
        guard let p = answers.first?.probability else { return ["ok": false, "error": "no answer"] }
        return ["ok": true, "answer": .str(p >= 0.5 ? "yes" : "no"), "probability": .float(STPy.round(p, 2))]
    }

    private func toolSay(_ a: PyValueDict) async throws -> PyValue {
        let text: PyValue
        switch a["text"] {
        case nil: text = .str("")
        case .str(let s)?: text = .str(STPy.slice(s, 0, 300))
        case .list(let l)?: text = .list(Array(l.prefix(300)))
        case .dict?: throw PyException("KeyError", "slice(None, 300, None)")
        case let v?: throw PyException("TypeError", "'\(v.typeName)' object is not subscriptable")
        }
        await s.emit("say", ["text": text])
        return ["ok": true]
    }

    private func toolTask(_ a: PyValueDict) async throws -> PyValue {
        var op = "status"
        if let v = a["op"] { op = v.string ?? "" }  // a non-str op compares unequal to every op: the status list
        let textValue = a["text"] ?? .str("")
        switch op {
        case "delegate":
            guard case .str(let text) = textValue else {
                throw PyException("AttributeError", "'\(textValue.typeName)' object has no attribute 'strip'")
            }
            if STPy.strip(text).isEmpty { return ["ok": false, "error": "delegate needs text"] }
            // The live model wrote this text: never a user task for memory.
            let t: PyValue
            do {
                t = try await s.start(text, user: false)
            } catch {
                let (type, message) = LiveAgent.pyError(error)
                if type == "ValueError" { return ["ok": false, "error": .str(message)] }
                throw error
            }
            let taskId = (try? t.get("task_id")) ?? nil ?? .none
            spawnWatcher(taskId)
            return ["ok": true, "task_id": taskId, "state": ((try? t.get("state")) ?? nil) ?? .none,
                    "note": "the planner is working; you will get a note when it ends"]
        case "add":
            let id = s.addTask(textValue)
            await s.publishTasks()
            return ["ok": true, "task_id": id]
        case "stop":
            await s.stop()
            return ["ok": true]
        default:
            return ["ok": true, "tasks": .list(s.recentTasks(8))]
        }
    }

    private func spawnWatcher(_ taskId: PyValue) {
        let k = key()
        lock.lock()
        let task = Task {
            await LiveAgent.$currentKey.withValue(k) {
                _ = await STLiveAsync.race(timeout: nil) { await self.watchDelegate(taskId) }
            }
            self.locked { self.tasks[k] = nil }
        }
        tasks[k] = task
        lock.unlock()
    }

    private func watchDelegate(_ taskId: PyValue) async {
        await s.waitJob()
        let d = s.describeTask(taskId)
        var note = ""
        if case .list(let n)? = d.dict?["notes"], let last = n.last { note = last.pyStr }
        let state = d.dict?["state"]?.pyStr ?? "None"
        let text = STBrand.named("[Starling note] Delegated task #\(taskId.pyStr) ended (\(state)): \(note)")
        try? await backend.sendText(STPy.slice(text, 0, 500))
    }

    // MARK: - report

    public func summary() -> PyValue {
        let now = s.now()
        let m = metrics
        let mins = max(1e-6, (now - m.startedT) / 60)
        return [
            "provider": .str(backend.name),
            "frames_sent": .int(m.framesSent),
            "frames_per_min": .float(STPy.round(Double(m.framesSent) / mins, 1)),
            "crops_sent": .int(m.cropsSent),
            "audio_s": .float(STPy.round(m.audioS, 1)),
            "tool_calls": .int(m.toolCalls.count),
            "usage": m.usage.asDict,
            "cost_usd": .float(STPy.round(m.usage.cost(backend.model), 5)),
            "resolver": resolver?.stats ?? .dict(PyValueDict()),
            "decisions": .int(m.decisions),
            "interrupts": .int(m.interrupts),
            "errors": .list(m.errors.suffix(5).map { .str($0) }),
        ]
    }
}

/// `_resolve_line`'s error text.
public struct LiveLineError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// asyncio.Lock
final class STLiveAsyncLock: @unchecked Sendable {
    private let mutex = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func lock() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            mutex.lock()
            if held {
                waiters.append(c)
                mutex.unlock()
            } else {
                held = true
                mutex.unlock()
                c.resume()
            }
        }
    }

    func unlock() {
        mutex.lock()
        if waiters.isEmpty {
            held = false
            mutex.unlock()
        } else {
            let next = waiters.removeFirst()
            mutex.unlock()
            next.resume()
        }
    }
}
