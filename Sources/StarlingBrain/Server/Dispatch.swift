// Port of starling/server/dispatch.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): the per-run bridge from the streaming planner to an acknowledging client.
//
// This file holds the module's functions, constants and errors: `target`, `crop_png`, `stale`, `_reported_name`,
// `WireGate.reported_held`, `DryRunOnly`, `VENDOR_NAMES`, `MissingKey`, `scripted`, `RECOVERY_HINTS`,
// `MAX_RECOVERIES`, `FOCUS_REPORT_LAG_S`, `_cmd_serial`, `recoverable`, `client_to_session`, `CLIPBOARD_NOTICE`.
// Images go through the client's JPEG codec (`STCaptureGate.codec` by default; Pillow in the Python); the `copy`
// picture is written by a small PNG writer here (stored deflate blocks: the same pixels as Pillow's PNG, not the same
// bytes).

import Foundation
import StarlingCore

/// A scripted (fake:) planner asked to act outside dry-run.
public struct DryRunOnly: Error, Equatable, CustomStringConvertible, Sendable {
    public static let MESSAGE = "The Demo model is scripted and runs in dry-run only. "
        + "Switch to Dry-run, or pick a real model for Background or Drive."
    public var description: String
    public init(_ message: String = DryRunOnly.MESSAGE) { description = message }
}

/// The chosen model needs an API key that is not set (code `missing_key`).
///
/// The message leads with "No key for <provider>." so it survives the Mac overlay's 40 characters.
public struct MissingKey: Error, Equatable, CustomStringConvertible, Sendable {
    public var vendor: String
    public var env: String
    public var description: String
    public init(_ vendor: String, _ env: String) {
        self.vendor = vendor
        self.env = env
        let name = STServerDispatch.VENDOR_NAMES[vendor] ?? vendor
        description = "No key for \(name). Add it in Settings > Models, or set \(env)."
    }
}

/// Module-level names of starling/server/dispatch.py.
public enum STServerDispatch {
    public static let CLIPBOARD_NOTICE = "I copied a picture to your clipboard. It replaced what you had copied before."

    /// How the apps name each keyed vendor (Settings > Models).
    public static let VENDOR_NAMES: [String: String] = [
        "openrouter": "OpenRouter", "openai": "OpenAI", "anthropic": "Anthropic", "gemini": "Gemini",
        "deepseek": "DeepSeek", "vercel": "Vercel AI Gateway", "typesafe": "Typesafe",
    ]

    public static let SCRIPTED_VENDORS: Set<String> = ["fake"]

    /// Client refusals the planner can work around. Nothing was posted for any of
    /// them, so another turn is safe. A safety denial, a failed post or anything
    /// unknown still stops the task, and so does every refusal in Drive mode, where
    /// the real pointer and keyboard are in play.
    public static let RECOVERY_HINTS: [String: String] = [
        "no_target_app": "no app is receiving input yet. Write open \"App name\" for the app you need, or click "
            + "inside one of its windows first; system-wide shortcuts such as Spotlight do not work here.",
        "open_not_found": "no app or folder has that name on this computer. Use the exact app name, or do the job "
            + "in an app that is already open.",
        "off_target_app": "this session is limited to one app, so another app or a folder cannot be opened. Do the "
            + "task inside the shared app, or tell the user with say what you need them to share.",
        "element_disabled": "that element is disabled right now. Look at the screenshot for what must happen first.",
        "off_target_element": "that element is not in the app you are working in. Use the elements listed this turn.",
        "background_focus": "focusing that element would bring its app to the front, which Background mode never "
            + "does. Click it by its position, or type into it with type #N; if it really needs focus, say so with "
            + "say and ask the user to switch to Drive mode.",
    ]
    /// refusals in a row before the task stops
    public static let MAX_RECOVERIES = 2
    /// a client.state this long after a focus move reflects it
    public static let FOCUS_REPORT_LAG_S = 1.2

    /// `target(cmd, frame)`: where a line acts ({x, y, display}), or nil.
    public static func target(_ cmd: Command, _ frame: Frame) -> STPyDict? {
        let display = frame.meta["display"] ?? .int(0)
        if STCommands.ELEMENT_REF_VERBS.contains(cmd.verb) {
            guard let el = cmd.args["element"]?.object, let x = el["x"]?.int, let y = el["y"]?.int,
                  let w = el["w"]?.int, let h = el["h"]?.int else { return nil }
            return ["x": .int(x + Int(floor(Double(w) / 2))), "y": .int(y + Int(floor(Double(h) / 2))),
                    "display": display]
        }
        if !STCommands.COORD_VERBS.contains(cmd.verb) { return nil }
        let a = cmd.args
        return ["x": a["x"] ?? a["x1"] ?? .null, "y": a["y"] ?? a["y1"] ?? .null, "display": display]
    }

    /// `crop_png(frame, a)`: the region of `frame` (`copy X Y W H`) as a base64 PNG with its size, clipped to the
    /// frame, or nil when nothing of it is inside (or the frame does not decode).
    public static func cropPng(_ frame: Frame, _ a: STPyDict, codec: STJPEGCodec? = STCaptureGate.codec) -> STPyDict? {
        guard let crop = cropRegion(frame, a, codec: codec) else { return nil }
        return ["png": .string(png(crop).base64EncodedString()), "width": .int(crop.width),
                "height": .int(crop.height)]
    }

    /// The pixels `crop_png` puts in its PNG (RGB).
    public static func cropRegion(_ frame: Frame, _ a: STPyDict, codec: STJPEGCodec? = STCaptureGate.codec) -> STImage? {
        guard let codec, let img = try? codec.decode(frame.jpeg), let x = a["x"]?.int, let y = a["y"]?.int,
              let w = a["w"]?.int, let h = a["h"]?.int else { return nil }
        let box = (max(0, x), max(0, y), min(img.width, x + w), min(img.height, y + h))
        if box.2 - box.0 < 2 || box.3 - box.1 < 2 { return nil }
        return crop(img.convertRGB(), box)
    }

    /// Pillow's `img.crop(box)` inside the image.
    static func crop(_ img: STImage, _ box: (Int, Int, Int, Int)) -> STImage {
        let b = img.bands, w = box.2 - box.0, h = box.3 - box.1
        var out = [UInt8]()
        out.reserveCapacity(w * h * b)
        for y in box.1..<box.3 {
            let start = (y * img.width + box.0) * b
            out.append(contentsOf: img.pixels[start..<(start + w * b)])
        }
        return STImage(mode: img.mode, width: w, height: h, pixels: out)
    }

    /// An 8-bit RGB (or L) PNG of `img`, its image data in stored deflate blocks.
    public static func png(_ img: STImage) -> Data {
        func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
        var table = [UInt32](repeating: 0, count: 256)
        for n in 0..<256 {
            var c = UInt32(n)
            for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            table[n] = c
        }
        func crc(_ bytes: [UInt8]) -> UInt32 {
            var c: UInt32 = 0xFFFF_FFFF
            for x in bytes { c = table[Int((c ^ UInt32(x)) & 255)] ^ (c >> 8) }
            return c ^ 0xFFFF_FFFF
        }
        func chunk(_ kind: String, _ body: [UInt8]) -> [UInt8] {
            let k = Array(kind.utf8)
            return be32(UInt32(body.count)) + k + body + be32(crc(k + body))
        }
        let bands = img.mode == "L" ? 1 : 3
        let src = bands == 1 ? img : img.convertRGB()
        var raw = [UInt8]()
        raw.reserveCapacity((src.width * bands + 1) * src.height)
        for y in 0..<src.height {
            raw.append(0)
            raw.append(contentsOf: src.pixels[(y * src.width * bands)..<((y + 1) * src.width * bands)])
        }
        var z: [UInt8] = [0x78, 0x01]
        var i = 0
        repeat {
            let n = min(65535, raw.count - i)
            let last: UInt8 = i + n >= raw.count ? 1 : 0
            z += [last, UInt8(n & 255), UInt8(n >> 8), UInt8(~n & 255), UInt8((~n >> 8) & 255)]
            z += raw[i..<(i + n)]
            i += n
        } while i < raw.count
        var a: UInt32 = 1, b: UInt32 = 0
        for x in raw {
            a = (a + UInt32(x)) % 65521
            b = (b + a) % 65521
        }
        z += be32(b << 16 | a)
        let ihdr = be32(UInt32(src.width)) + be32(UInt32(src.height)) + [8, bands == 1 ? 0 : 2, 0, 0, 0]
        let bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + chunk("IHDR", ihdr) + chunk("IDAT", z)
            + chunk("IEND", [])
        return Data(bytes)
    }

    /// `stale(cmd, frame, latest, now)`: the line was planned on a frame that no longer shows its target. Frames
    /// decode through `codec`; a frame that does not decode counts as changed.
    public static func stale(_ cmd: Command, _ frame: Frame, _ latest: Frame?, _ now: Double,
                             codec: STJPEGCodec? = STCaptureGate.codec) -> Bool
    {
        if STCommands.ELEMENT_REF_VERBS.contains(cmd.verb) { return false }  // the client re-reads the element
        guard let point = target(cmd, frame), let latest, latest !== frame, now - frame.t > 1.5 else { return false }
        if frame.width != latest.width || frame.height != latest.height
            || (frame.meta["display"] ?? .null) != (latest.meta["display"] ?? .null)
        {
            return true
        }
        if frame.jpeg == latest.jpeg { return false }
        guard let x = point["x"]?.int, let y = point["y"]?.int else { return false }
        let u = cmd.args["x2"]?.int ?? x, v = cmd.args["y2"]?.int ?? y
        let box = (min(x, u) - 8, min(y, v) - 8, max(x, u) + 9, max(y, v) + 9)
        func pixels(_ f: Frame) -> [UInt8]? {
            guard let codec, let im = try? codec.decode(f.jpeg) else { return nil }
            return STPointDexter.cropWithCursor(im, Rect(box.0, box.1, box.2 - box.0, box.3 - box.1), nil,
                                                drawCursor: false).pixels
        }
        guard let a = pixels(frame), let b = pixels(latest) else { return true }
        return a != b
    }

    /// `_reported_name(name)`: a client's held-key name as the gate names it: mouse_left -> mouse, ctrl -> control,
    /// alt -> option, win -> cmd, rightctrl -> control. A name normalize_key does not know stays as sent, lowercased.
    public static func reportedName(_ name: String) -> String {
        let k = STPy.lower(STPy.strip(name))
        if k.hasPrefix("mouse") { return "mouse" }
        return STSafetyGate.unside(STActKeys.normalizeKey(k) ?? k)
    }

    /// `WireGate.reported_held()`: keys the client says are down (client.state `held`), named as the gate names
    /// them. A report the gate cannot read counts as every modifier held.
    public static func reportedHeld(_ state: STPyDict) -> Set<String> {
        let names = state["held"] ?? .null
        if !names.truthy { return [] }
        guard let list = names.array, list.allSatisfy({ $0.string != nil }) else {
            return STSafetyGate.MODIFIER_KEYS
        }
        return Set(list.map { reportedName($0.string!) })
    }

    /// True for providers that replay a fixed script instead of looking at the screen.
    public static func scripted(_ spec: String?) -> Bool {
        SCRIPTED_VENDORS.contains(STPy.lower(STPy.strip(STPy.partition(spec ?? "", ":").0)))
    }

    /// `_cmd_serial(cmd_id)`: c_000000000012 -> 12; 0 for anything else. Values past Int saturate at Int.max (the
    /// Python's int has no bound; every such id is later than any command a session sent).
    public static func cmdSerial(_ cmdId: STPyJSON?) -> Int {
        guard let s = cmdId?.string, s.hasPrefix("c_"), STPy.len(s) <= 24 else { return 0 }
        let digits = Array(s.unicodeScalars.dropFirst(2))
        if digits.isEmpty { return 0 }
        var v = 0
        var overflow = false
        for c in digits {
            guard let d = STPy.digitValue(c) else { return 0 }
            let (m, o1) = v.multipliedReportingOverflow(by: 10)
            let (n, o2) = m.addingReportingOverflow(d)
            if o1 || o2 { overflow = true }
            v = n
        }
        return overflow ? Int.max : v
    }

    /// The planner hint for a client refusal it may recover from, else nil.
    public static func recoverable(_ error: STPyJSON?, _ mode: String) -> String? {
        guard let e = error?.string, mode == "background" || mode == "dry-run" else { return nil }
        return RECOVERY_HINTS[STPy.strip(STPy.split(e, ":", maxsplit: 1)[0])]
    }

    /// A client-clock time on the session clock, offset by the newest frame (its client timestamp vs when it reached
    /// the brain; on loopback the upload time, a few ms, is the error). nil without both.
    public static func clientToSession(_ at: STPyJSON?, _ frame: Frame?) -> Double? {
        guard let frame else { return nil }
        func num(_ v: STPyJSON?) -> Double? {
            switch v {
            case .int(let i)?: return Double(i)
            case .float(let f)?: return f
            case .bool(let b)?: return b ? 1 : 0
            default: return nil
            }
        }
        guard let a = num(at), let c = num(frame.meta["client_ts"]) else { return nil }
        return a + (frame.t - c)
    }
}

// MARK: - WireGate

/// `WireGate(SafetyGate)`: the safety gate of a session whose client acts. Swift's `SafetyGate` is final, so this
/// wraps one set up as the Python subclass sets itself up: live outside dry-run, `ask` as its confirm, the session's
/// held set, the client's reported held keys counted with the gate's own (`held_keys` / `mouse_held` overrides), and
/// `finalize` reporting `computer.safety.finished` first.
public final class WireGate: BrainGate, @unchecked Sendable {
    public let gate: SafetyGate
    unowned let s: Session

    public init(_ session: Session, _ decider: Decider?) throws {
        s = session
        let cfg = session.cfg
        let live = session.mode != "dry-run"
        // risk_check = "off" only applies to dry runs. In background and drive mode, sends, deletes, purchases,
        // payments and credentials are always risk-checked, whatever the config file says; they ask first unless
        // the user turned confirmations off in the app.
        gate = try SafetyGate(decider, threshold: cfg.riskThreshold, timeoutS: cfg.riskTimeoutS,
                              mode: live ? "mutating" : cfg.riskCheck, live: live,
                              confirmations: session.confirmations, platform: session.platform,
                              fastPath: cfg.riskFastPath)
        gate.heldBox = session.held
        gate.confirmPolicy = cfg.confirmPolicy
        let report = session.reportedHeldBox
        gate.reportedHeld = { STServerDispatch.reportedHeld(["held": report.value ?? .null]) }
        gate.confirm = { [weak self] cmd, verdict in
            guard let self else { return false }
            return await self.ask(cmd, verdict)
        }
    }

    public var confirm: ((Command, Verdict) async throws -> Bool)? {
        get { gate.confirm }
        set { gate.confirm = newValue }
    }

    public var held: Set<String> {
        get { gate.held }
        set { gate.held = newValue }
    }

    /// `reported_held()`
    public func reportedHeld() -> Set<String> { STServerDispatch.reportedHeld(s.state) }

    public func mouseHeld(_ held: [String]) -> Bool { gate.mouseHeld(held) }

    public func assess(_ cmd: Command, _ frame: Frame?, _ context: String, under: String, targets: [STPyJSON],
                       held: [String], allowFast: Bool) async -> Verdict
    {
        await gate.assess(cmd, frame, context, under: under, targets: targets, held: held, allowFast: allowFast)
    }

    /// `ask(cmd, verdict)`: a confirm.request to the client, answered by confirm.reply (60 s).
    public func ask(_ cmd: Command, _ verdict: Verdict) async -> Bool {
        let key = STServerSession.uuidHex()
        s.label("Waiting for you")
        // A floor on the target names what the line lands on: `press space (button "Delete selected")`.
        let reason = verdict.reason
        let target = reason.hasPrefix("target is ") ? String(reason.dropFirst("target is ".count))
            : (reason.hasPrefix("the focused element") ? reason : "")
        let what = target.isEmpty ? STCommands.describeCommand(cmd) : "\(cmd.raw) (\(target))"
        let heldNow = gate.held.sorted()
        let summary = what + (heldNow.isEmpty ? "" : " (held: " + heldNow.joined(separator: ", ") + ")")
        let approved = await s.request(key, "confirm.request", 60, [
            ("confirm_id", .string(key)), ("cmd_id", s.cmdId.map { .string($0) } ?? .null),
            ("summary", .string(summary)), ("countdown_s", .int(60)),
        ])
        s.label("Working")
        return approved == .bool(true)
    }

    public func finalize(_ cmd: Command, _ v: Verdict) async -> Verdict {
        let v = gate.orderedVerdict(cmd, v)
        s.emit("computer.safety.finished", [
            ("cmd_id", s.cmdId.map { .string($0) } ?? .null),
            ("outcome", .string(v.action == "deny" ? "block" : v.action)),
            ("risk", v.risk.map { .float($0) } ?? .null), ("reason", .string(v.reason)),
        ])
        return await gate.finalize(cmd, v)
    }
}

// MARK: - WireSink

/// `WireSink(Executor)`: runs a session's lines on its client (`computer.commands`, acknowledged), or here in the
/// brain for a local session.
public final class WireSink: Executor, @unchecked Sendable {
    unowned let s: Session
    /// Set when a scripted planner drives this sink: its lines never leave dry-run.
    public let scripted: Bool
    public var clipboardSaid = false
    /// The brain's stop check (SessionBrain sets it): asked again after the last await before a line is posted.
    public var stopping: @BrainActor () -> Bool = { false }

    public init(_ session: Session, scripted: Bool = false) {
        s = session
        self.scripted = scripted
        super.init(DryRunBackend(), session.clock)
    }

    public override func execute(_ cmd: Command, _ frame: Frame?) async throws -> ExecResult {
        let s = self.s
        if scripted && !s.scriptedOk(s.mode) { return ExecResult(cmd, error: "dry_run_only") }
        if s.mode == "guide" && !STCommands.GUIDE_VERBS.contains(cmd.verb) {
            // The brain refuses these first; this holds even if a caller skips it.
            return ExecResult(cmd, error: "guide_mode: Guide never acts")
        }
        if cmd.verb == "say" { s.emit("say", [("text", cmd.args["text"] ?? .null)]) }
        if cmd.verb == "task" { s.publishTasks() }
        if s.local {
            s.sentCmdId = s.cmdId  // runs here, in the brain: not withdrawn
            let res = try await super.execute(cmd, frame)
            if cmd.verb == "scroll" && res.error == nil {
                s.lastScroll = (s.clock.now(), cmd.args["dx"]?.int ?? 0, cmd.args["dy"]?.int ?? 0)
            }
            return res
        }
        try s.validateMode(s.mode)
        guard let frame else { return ExecResult(cmd, error: "no frame") }
        if STServerDispatch.stale(cmd, frame, s.ring.newest(), s.clock.now(), codec: s.codec) {
            return ExecResult(cmd, error: "stale_target")
        }
        if cmd.verb == "inspect" {
            s.emit("ink.draw", [("shape", "rect"), ("params", .object(cmd.args)), ("color", "#4285ff"),
                                ("ttl_ms", .int(1200))])
        }
        var item: STPyDict = ["cmd_id": s.cmdId.map { .string($0) } ?? .null, "line": .string(cmd.raw),
                              "seq": .int(frame.seq), "frame_seq": .int(frame.seq), "mode": .string(s.mode)]
        if let point = STServerDispatch.target(cmd, frame) { item["target"] = .object(point) }
        if cmd.verb == "copy" {
            // The picture is cut from the frame the model looked at, so it is
            // exactly what it asked for and nothing the client did not send.
            guard let image = STServerDispatch.cropPng(frame, cmd.args, codec: s.codec) else {
                return ExecResult(cmd, error: "bad_command: nothing to copy in that region")
            }
            item["image"] = .object(image)
        }
        if STCommands.ELEMENT_REF_VERBS.contains(cmd.verb) {
            guard let table = cmd.args["table"], table != .null else { return ExecResult(cmd, error: "no element table") }
            // The client resolves #N in this table and re-reads the element.
            item["element"] = .object(["table": table, "n": cmd.args["el"] ?? .null])
            if cmd.args["ax_only"]?.truthy ?? false {
                // The line took the gate's fast path: no click or keys at the element's centre if AX focus fails.
                item["ax_only"] = .bool(true)
            }
        }
        let decided = s.clock.now()
        s.label("Working")
        if await stopping() {
            // A stop or interrupt landed while the label went out: post nothing.
            return ExecResult(cmd, error: STBrainLoop.STOPPED_BEFORE_SEND)
        }
        s.sentCmdId = s.cmdId
        let reply = await s.request(s.cmdId ?? "", "computer.commands", 30, [("cmds", .array([.object(item)]))])
        guard let reply, reply["ok"] == .bool(true) else {
            let err = reply?["error"].flatMap { $0.truthy ? $0 : nil }
            return ExecResult(cmd, error: err.map(STCommands.pyStr) ?? "no acknowledgement")
        }
        if STCommands.MUTATING.contains(cmd.verb) {
            let acked = s.clock.now()
            s.acted.append((acked, cmd.verb, cmd.raw))
            if s.acted.count > STServerSession.ACTION_TIMES_KEPT { s.acted.removeFirst() }
            let posted = STServerDispatch.clientToSession(reply["at"], s.ring.newest())
            s.actionTimes.append(["line": .string(cmd.raw), "frame_t": .float(frame.t), "decided_t": .float(decided),
                                  "posted_t": posted.map { .float($0) } ?? .null, "acked_t": .float(acked)])
            if s.actionTimes.count > STServerSession.ACTION_TIMES_KEPT { s.actionTimes.removeFirst() }
        }
        if cmd.verb == "copy" && s.mode != "dry-run" && !clipboardSaid {
            // The picture replaced whatever the user had copied: say so, once per task.
            clipboardSaid = true
            s.emit("say", [("text", .string(STServerDispatch.CLIPBOARD_NOTICE))])
        }
        if cmd.verb == "scroll" {  // "again" / "a little more" repeat it (instant.py)
            s.lastScroll = (s.clock.now(), cmd.args["dx"]?.int ?? 0, cmd.args["dy"]?.int ?? 0)
        }
        var clientT: Double?
        switch reply["at"] {
        case .int(let i)?: clientT = Double(i)
        case .float(let f)? where f.isFinite: clientT = f
        default: clientT = nil
        }
        let result = ExecResult(cmd, postedT: s.clock.now(), postedClientT: clientT)
        if cmd.verb == "open" && s.mode == "drive", let observed = reply["observed"]?.object,
           let display = observed["opened_app"]?.string, STPy.isPrintable(display), STPy.len(display) <= 256
        {
            result.openedApp = display
        }
        if cmd.verb == "open" && s.mode == "drive", let observed = reply["observed"]?.object,
           let browser = observed["opened_in"]?.string, STPy.isPrintable(browser), STPy.len(browser) <= 256
        {
            result.openedIn = browser
        }
        return result
    }
}

// MARK: - SessionBrain

/// `NoModel`: the planner stand-in for instant commands and routine replays: they never call a model.
public final class NoModel: Provider, @unchecked Sendable {
    public init() {}
    public var name: String { "instant" }
    public var supportsImages: Bool { false }
    public var supportsAudioIn: Bool { false }
    public var coordinateSpace: String? { STCommands.PIXELS }
    public var timing: StreamTiming? { nil }
    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        AsyncThrowingStream { $0.finish(throwing: STTFailure.runtime("instant commands never call a model")) }
    }
}

/// `SessionBrain(Brain)`: the planner loop of a session whose client acks each line.
public final class SessionBrain: Brain {
    public var recording: Recording?
    var recoveries = 0
    public override var stopsOnRefusedLine: Bool { false }  // _dispatch below stops or recovers on each line

    var sink: WireSink? { executor as? WireSink }
    var s: Session { sink!.s }

    public override init(provider: Provider, decider: Decider?, ring: FrameSource, executor: CommandSink,
                         gate: BrainGate, clock: SessionClock, telemetry: Telemetry? = nil, tasks: TaskStore? = nil,
                         killswitch: KillSwitch? = nil, config: BrainConfig? = nil,
                         printer: ((String) -> Void)? = nil, cursor: (() throws -> (Double, Double))? = nil,
                         axChain: ((Double, Double) throws -> [AXElement])? = nil, userIdle: (() -> Double)? = nil,
                         pointer: BrainPointer? = nil, elements: ElementStore? = nil, appNotes: AppNotes? = nil) throws
    {
        try super.init(provider: provider, decider: decider, ring: ring, executor: executor, gate: gate, clock: clock,
                       telemetry: telemetry, tasks: tasks, killswitch: killswitch, config: config, printer: printer,
                       cursor: cursor, axChain: axChain, userIdle: userIdle, pointer: pointer, elements: elements,
                       appNotes: appNotes)
        if let sink { sink.stopping = { [weak self] in self?._stopping() ?? false } }
    }

    /// The client's last report (client.state); nil in Private mode when another app is in front, or before the
    /// first report.
    public override func frontmostApp() -> String? { s.state["frontmost_app"]?.string }

    /// The target app when the session has one (input goes only there), else the app the client reports in front.
    public override func notesApp() -> String? { s.targetApp ?? frontmostApp() }

    public override func _noteFocusMoved() {
        // Kept on the session, not this brain: each task gets a new brain, and the client's report may predate any.
        super._noteFocusMoved()
        s.focusMovedT = _focusMovedT
        s.focusMovedSerial = s.serial
    }

    /// The focused element of the target app from the client's last client.state `ax_focus` ({role, title,
    /// dialog?}); nil when the report may predate the last line that moved focus. Untrusted app text, read only by
    /// the safety gate.
    public override func clientFocus() -> STPyDict? {
        let s = self.s
        if s.stateT < s.focusMovedT + STServerDispatch.FOCUS_REPORT_LAG_S { return nil }
        guard let f = s.state["ax_focus"]?.object else { return nil }
        let after = STServerDispatch.cmdSerial(f["after_cmd"])
        // Older than the last focus move, or naming a command this session never sent: not a report to trust.
        if after < s.focusMovedSerial || after > s.serial { return nil }
        guard let role = STElements.cleanText(f["role"]) else { return nil }
        var el: STPyDict = ["role": .string(STPy.slice(role, 0, 64))]
        if let title = STElements.cleanText(f["title"]) { el["title"] = .string(title) }
        if let context = STElements.cleanText(f["context"]) { el["dialog"] = .string(context) }
        return el
    }

    public override func _dispatch(_ cmd: Command, _ timing: ActionTiming, _ frame: Frame,
                                   _ assessment: Assessment? = nil, _ plan: Plan? = nil) async throws
    {
        if try cmd.verb == "point" || refuses(cmd) {
            // Not sent to the client: the pointer lane returns lines, and each one comes back through this method
            // (cmd id, gate, client ack). Guide mode refuses acting lines before they get a command id.
            return try await super._dispatch(cmd, timing, frame, assessment, plan)
        }
        let s = self.s
        if (interrupted.isSet || killswitch.stopped) && !_releasing {
            _notRun(cmd)
            assessment?.cancel()
            return
        }
        if refusesDraw(cmd, timing, assessment) { return }  // over a limit or not drawable: the run goes on
        if skipsPastStrokeLimit(cmd, timing, assessment) { return }  // past this turn's drawing limit
        if !s.local, let sink {
            sink.held.keys = (s.state["held"]?.array ?? []).compactMap(\.string)
        }
        s.serial += 1
        s.cmdId = String(format: "c_%012d", s.serial)
        // Where the line will act, so the overlay can fly there while the gate decides (feedback only: nothing is
        // posted before the gate allows it, and a denied or stopped line never reaches the client).
        let preview = STCommands.MUTATING.contains(cmd.verb) && cmd.verb != "copy" && s.mode != "guide"
            ? STServerDispatch.target(cmd, frame) : nil
        let cmdId = s.cmdId!
        if let preview {
            s.emit("computer.safety.started", [("cmd_id", .string(cmdId)), ("target", .object(preview)),
                                               ("frame_seq", .int(frame.seq))])
        } else {
            s.emit("computer.safety.started", [("cmd_id", .string(cmdId))])
        }
        do {
            try await super._dispatch(cmd, timing, frame, assessment, plan)
        } catch {
            if preview != nil && s.sentCmdId != cmdId {
                s.emit("computer.safety.finished", [("cmd_id", .string(cmdId)), ("withdrawn", .bool(true))])
            }
            throw error
        }
        if preview != nil && s.sentCmdId != cmdId {
            // It showed where it would act but never went out: the client takes the overlay back.
            s.emit("computer.safety.finished", [("cmd_id", .string(cmdId)), ("withdrawn", .bool(true))])
        }
        timing.extra["cmd_id"] = s.cmdId.map { .string($0) } ?? .null
        report(timing)
        if timing.extra["repeat_skipped"]?.truthy ?? false || timing.extra["skipped"]?.truthy ?? false { return }
        let error = timing.extra["error"].flatMap { $0.truthy ? $0 : nil }
        if error != nil && STDraw.ALL_DRAW_VERBS.contains(cmd.verb) {
            return  // a drawing the client could not show: the model gets the feedback line, the run goes on
        }
        if error != nil || timing.extra["verdict"] == .string("deny") {
            _doneSummary = nil
            // A previous click may have succeeded. Its screen cannot verify the refused step.
            _refusedTurn = true
            interrupt("command rejected")
            let text = error?.string
            if text == "stale_target" {
                let seq = frame.seq
                if await s.ring.waitFor({ $0.seq > seq }, timeout: 5) == nil { killswitch.trigger("no fresh frame") }
            } else if let hint = STServerDispatch.recoverable(error, s.mode), recoveries < STServerDispatch.MAX_RECOVERIES {
                // The client refused the line and posted nothing: tell the planner why and let it try another way.
                recoveries += 1
                let code = STPy.split(text ?? "", ":", maxsplit: 1)[0]
                feedback.append("\(cmd.raw) did not run (\(code)): \(hint)")
            } else {
                killswitch.trigger("command failed or denied")
            }
        } else if cmd.verb == "note" {
            s.publishTasks()
        } else if STCommands.MUTATING.contains(cmd.verb) {
            recoveries = 0
            if let recording, ["allow", "confirm"].contains(timing.extra["verdict"]?.string ?? "") {
                var hit: STPyDict?
                if STCommands.COORD_VERBS.contains(cmd.verb) {
                    let (kx, ky) = cmd.verb == "drag" ? ("x1", "y1") : ("x", "y")
                    hit = _hit(cmd.args[kx]?.int ?? 0, cmd.args[ky]?.int ?? 0)
                }
                recording.acknowledge(cmd, hit: hit.map { .object($0) })
            }
        }
    }

    /// `report(timing)`: clock.report for one line.
    public func report(_ timing: ActionTiming) {
        let c = timing.clocks()
        func v(_ k: String) -> STPyJSON { (c[k] ?? nil).map { .float($0) } ?? .null }
        s.emit("clock.report", [("cmd_id", timing.extra["cmd_id"] ?? .null), ("obs", v("observation")),
                                ("net", v("transport")), ("inf", v("inference")), ("line", v("line")),
                                ("disp", v("dispatch")), ("app", v("app_response")), ("fb", v("feedback"))])
    }

    /// Re-send clocks that gained app response or feedback since.
    public func reportUpdates() {
        for t in timings {
            guard let app = t.appResponseT else { continue }
            let mark: STPyJSON = .array([.float(app), t.feedbackT.map { .float($0) } ?? .null])
            if t.extra["reported"] != mark {
                report(t)
                t.extra["reported"] = mark
            }
        }
    }

    public override func _turn(_ turn: Int) async throws -> (Int, Bool) {
        let result = try await super._turn(turn)
        reportUpdates()
        return result
    }

    public override func run(_ task: String) async throws -> RunResult {
        let result = try await super.run(task)
        reportUpdates()
        return result
    }

    /// `raw(lines)`: direct commands (MCP act, Live act, Insert, instant commands) through the gate and the client;
    /// the confirmed lines.
    public func raw(_ lines: [String]) async throws -> [String] {
        guard let frame = ring.newest(), !lines.isEmpty else {
            throw STPyValueError("need a frame and at least one command")
        }
        let table = elements?.forFrame(frame.width, frame.height)
        var commands: [Command] = []
        for line in lines {
            guard let cmd = STCommands.parseLine(line, width: frame.width, height: frame.height, elements: table)?
                .command, !line.contains("\n"), !line.contains("\r")
            else { throw STPyValueError("invalid command batch") }
            commands.append(cmd)
        }
        task = "Direct commands"
        do {
            for (i, cmd) in commands.enumerated() {
                let t = clock.now()
                try await _dispatch(cmd, ActionTiming(turn: 1, index: i + 1, command: cmd.raw, frameT: frame.t,
                                                      requestT: t, headersT: t, lineStartT: t, lineDoneT: t), frame)
                let last = timings.last?.extra ?? STPyDict()
                if interrupted.isSet || (last["verdict"] == .string("deny") && !(last["soft"]?.truthy ?? false)) {
                    break
                }
            }
        } catch {
            await _letGoBounded("direct commands ended")
            throw error
        }
        // MCP act, Live act and Insert end here, and the caller then goes back to Listening: never leave the mouse
        // button down.
        await _letGoBounded("direct commands ended")
        return confirmed
    }

    /// The move back stalled: send `release mouse` without waiting for its acknowledgement. The client runs lines in
    /// order, so the button goes up after the move, where it went down.
    public override func _releaseAfterStalledMove() async {
        let s = self.s
        guard !s.local, let frame = ring.newest() else { return }
        s.serial += 1
        s.cmdId = String(format: "c_%012d", s.serial)
        let item: STPyDict = ["cmd_id": .string(s.cmdId!), "line": "release mouse", "seq": .int(frame.seq),
                              "frame_seq": .int(frame.seq), "mode": .string(s.mode)]
        s.emit("computer.commands", [("cmds", .array([.object(item)]))])
    }
}

extension SessionBrain: ReplayBrain {
    public var replaySession: ReplaySession { s }
    public var killswitchStopped: Bool { killswitch.stopped }
    public var interruptedIsSet: Bool { interrupted.isSet }
    public var dryRun: Bool { cfg.dryRun }
    public var appResponseTimeoutS: Double { cfg.appResponseTimeoutS }
    public func replayDispatch(_ cmd: Command, _ timing: ActionTiming, _ frame: Frame) async throws {
        try await _dispatch(cmd, timing, frame)
    }
    public func replayLog(_ type: String, _ fields: [(String, STPyJSON)]) { _log(type, fields) }
    public func waitFor(_ predicate: @escaping (Frame) -> Bool, timeout: Double) async -> Frame? {
        await s.ring.waitFor(predicate, timeout: timeout)
    }
}
