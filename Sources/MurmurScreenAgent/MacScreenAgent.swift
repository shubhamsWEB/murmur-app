// The Mac half of Murmur's commands on the ported brain, as Starling runs on a Mac: Starling's own client
// (StarlingClient's ClientSession: ScreenCaptureKit frames, the executor's keyboard and pointer, the takeover tap,
// Esc twice) and the brain's Session (StarlingBrain), joined in this process by BrainLink instead of a WebSocket.
// Murmur's HUD shows each step, its confirm panel answers the safety gate, and its answer panel shows the result.
// One task at a time.
//
// StarlingBrain, StarlingClient and StarlingCore each have their own Command, Executor, SessionClock, Session and
// more: a use that could mean two of them names its module.

import Foundation
import StarlingBrain
import StarlingClient
import StarlingCore
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

#if canImport(ImageIO)
/// The brain's JPEG codec on the Mac (ImageIO): `inspect` zooms, `copy` pictures and stale checks decode frames.
struct ImageIOJPEGCodec: STJPEGCodec {
    struct Failed: Error, CustomStringConvertible { var description: String }

    func decode(_ jpeg: Data) throws -> STImage {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw Failed(description: "cannot identify image file") }
        let (w, h) = (img.width, img.height)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw Failed(description: "cannot decode image") }
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[3 * i] = rgba[4 * i]
            rgb[3 * i + 1] = rgba[4 * i + 1]
            rgb[3 * i + 2] = rgba[4 * i + 2]
        }
        return STImage(mode: "RGB", width: w, height: h, pixels: rgb)
    }

    func encode(_ image: STImage, quality: Int) throws -> Data {
        let rgb = image.mode == "RGB" ? image : image.convertRGB()
        let (w, h) = (rgb.width, rgb.height)
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[4 * i] = rgb.pixels[3 * i]
            rgba[4 * i + 1] = rgb.pixels[3 * i + 1]
            rgba[4 * i + 2] = rgb.pixels[3 * i + 2]
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw Failed(description: "cannot build image") }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            throw Failed(description: "cannot encode JPEG")
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: Double(quality) / 100] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Failed(description: "cannot encode JPEG") }
        return out as Data
    }
}
#endif

/// What the final transcript did to a task started early on a partial one.
public enum ScreenAgentCorrection: String, Sendable {
    /// The same words (case, punctuation and spacing aside): the task goes on.
    case kept
    /// Different, and no step had been carried out: the task was stopped and started again with the final words.
    case restarted
    /// Different, after a step was carried out: the running planner was given the final words for its next steps
    /// (it never starts again, which could repeat what was done).
    case steered
    /// The run hasn't begun yet: it begins with these words.
    case pending
    /// No task is running (it ended, or none started).
    case notRunning
}

/// Murmur's entry point: a spoken request run through the ported brain on this Mac's screen.
@MainActor
public final class MacScreenAgent {
    /// One request as asked: what a restart needs.
    private struct Ask {
        var request: String
        var model: ScreenAgentModel
        var host: ScreenAgentHost
        var memory: String?
        var dryRun: Bool
        var delegate: MurmurDelegate?
        var tools: MurmurTools?
    }

    /// How the last run ended: what it said to the user, its closing summary (`done "…"`), nothing to say ("Done."),
    /// or a problem (stopped, an error, a hang-up). Live types answers and summaries on screen (LiveAnswerFilter takes
    /// out its own narration); a problem or a bare "done" is a moment's line under the orb.
    public enum Ending: Equatable { case answer, summary, done, problem }
    public private(set) var lastEnding: Ending = .done
    private var ending: Ending = .problem

    private var ask: Ask?
    private var client: ClientSession?
    /// Live only: the drawing layer, so the brain can outline things and put an answer beside them (LiveAnswers).
    private var overlay: OverlayController?
    /// The last run's drawing layer, kept after it ended so its outlines stay their usual time (they fade on their
    /// own); it goes when the next run starts, when they've faded, or when Live ends.
    private var lingering: OverlayController?
    private var session: StarlingBrain.Session?
    private var inbox: BrainInbox?
    private var waiter: CheckedContinuation<String, Never>?
    private var outcome: String?
    /// The request's task (the brain's tasks the model adds are not waited for).
    private var taskID: String?
    /// A step that acts has run (anything but note, say, done, task and wait).
    private var acted = false
    private var said: String?
    private var lastError: String?
    /// Why the last task failed (the brain's code: stuck, max_turns, timeout, …); nil when it didn't.
    public private(set) var lastErrorCode: String?
    /// Off when a stronger model is waiting to take over from this one: running out of turns hands over, not repeats.
    public var carryOnOnLimit = true
    /// A final transcript that came before its run began (the voice pipeline's update can beat the run's start): for
    /// that run only, and only for a little while.
    private var pendingFinal: (run: Int, text: String, at: Date)?
    /// The last run id handed out (`newRun`), and the running one's.
    private var reserved = 0
    private var runID: Int?
    /// How long a final transcript waits for its run to begin.
    static let pendingFor: TimeInterval = 30
    /// This session's hand-over gate (see `HandOver`).
    private var handOver = HandOver()
    /// Murmur's confirm panel is up, or was just answered: the user's mouse and keys there are not taking over.
    private var asking = false
    private var quietUntil = Date.distantPast
    /// The user touched the mouse or keyboard while a step ran: the task stopped for that.
    private var tookOver = false
    /// Times this run has carried on after the user's mouse or keyboard paused it.
    private var carriedOn = 0
    /// An instant "open X" found no app or folder X: the request goes to the planner instead (once).
    private var plannerRetry: String?
    private var retriedInstant = false
    /// Spots a brain repeating one step (21 Dec: `inspect` 45 times on a model that is sent no pictures).
    private var loop = LoopGuard()

    public init() {}

    public var isRunning: Bool { client != nil }

    /// Stop the running task (Esc, Stop Command, a new command): nothing queued runs, held keys and buttons are let
    /// go, and the brain is told.
    public func stop() {
        pendingFinal = nil
        guard let client else { return }
        client.userStop()
        finish("Stopped.")
    }

    /// Live ended (or Esc): the last run's outlines go now.
    public func clearDrawings() {
        dropLingering()
    }

    private func dropLingering() {
        guard let old = lingering else { return }
        lingering = nil
        LiveAnswers.shared.detach(old.drawing.store)
        old.drawing.store.clear(byUser: false)
        old.hide()
    }

    /// An id for a run about to start (a spoken command's first words): give it to `run(…, runID:)` and to
    /// `update(final:run:)`, so its final transcript never reaches another run.
    public func newRun() -> Int {
        reserved += 1
        return reserved
    }

    /// The run `run` was reserved for won't start (it returned early: no key, no permission, Murmur Agent): its
    /// pending final transcript goes.
    public func discard(run: Int) {
        if pendingFinal?.run == run { pendingFinal = nil }
    }

    /// The pending final transcript for `run`, taken once (and any other dropped): nil for another run, an expired
    /// one, or the same words.
    func takeFinal(forRun run: Int?, request: String, now: Date = Date()) -> String? {
        defer { pendingFinal = nil }
        guard let p = pendingFinal, let run, p.run == run, now.timeIntervalSince(p.at) < Self.pendingFor,
              !ScreenAgentBrain.sameWords(p.text, request) else { return nil }
        return p.text
    }

    /// Run `request` with Murmur's command model; returns what to show the user when the task ends. `key` is Murmur's
    /// key lookup ("anthropic", "openai", "sarvam"). `memory`: what Murmur remembers for you, as the planner's private
    /// hint (the session's `memory.set`). `dryRun`: plan and gate every step, post no input. `delegate`: Murmur's own
    /// agent, for the planner's `murmur "<request>"` lines (nil: no such line). `request` may be a partial transcript
    /// (an early start): give the final one to `update(final:)` while this runs.
    public func run(_ request: String, model: ScreenAgentModel, key: @escaping @Sendable (String) -> String?,
                    host: ScreenAgentHost, memory: String? = nil, dryRun: Bool = false,
                    delegate: MurmurDelegate? = nil, tools: MurmurTools? = nil, runID: Int? = nil) async -> String
    {
        // A final transcript that came first is this run's (taken before stop(), which clears it); any other goes.
        let early = takeFinal(forRun: runID, request: request)
        stop()
        self.runID = runID
        let request = early ?? request
        if early != nil { host.log("new agent brain: the final transcript came first; starting with it") }
        guard ScreenCapturer.hasPermission else {
            lastEnding = .problem
            return "The agent needs Screen Recording: allow Murmur in System Settings > Privacy & Security."
        }
        ScreenAgentBrain.useKeys(key)
        ask = Ask(request: request, model: model, host: host, memory: memory, dryRun: dryRun, delegate: delegate,
                  tools: delegate == nil ? nil : tools)
        MurmurLines.register(delegate != nil, tools: delegate == nil ? [] : (tools?.list.map(\.name) ?? []))
        outcome = nil
        begin()
        return await withCheckedContinuation { (c: CheckedContinuation<String, Never>) in
            if let outcome { c.resume(returning: outcome) } else { waiter = c }
        }
    }

    /// Something more the user said while the task runs: given to it as a hint, no restart. False when nothing runs.
    public func steer(_ text: String) async -> Bool {
        guard let session, ask != nil else { return false }
        let hint = "While you work the user also said: \"\(text)\". It most likely repeats or refines this task: fold it "
            + "in. If it is clearly a separate task, finish this one first, then do it. Don't redo steps already done."
        return await Task { @BrainActor in
            guard let brain = session.planning else { return false }
            brain.hints.append(hint)
            return true
        }.value
    }

    /// A hint to the planner mid-task (the loop guard's), as `steer` gives one.
    private func nudge(_ hint: String) async {
        guard let session, ask != nil else { return }
        await Task { @BrainActor in session.planning?.hints.append(hint) }.value
    }

    /// The final transcript of the request `run` was started with early. Kept, restarted or steered as
    /// `ScreenAgentCorrection` says.
    @discardableResult
    public func update(final text: String, run: Int? = nil) async -> ScreenAgentCorrection {
        guard var current = ask, let client, run == nil || run == runID else {
            // The run hasn't begun yet (its start is on its way, the newest reserved): it begins with these words.
            if let run, run == reserved, ask == nil || runID != run {
                pendingFinal = (run, text, Date())
                return .pending
            }
            return .notRunning
        }
        if ScreenAgentBrain.sameWords(text, current.request) { return .kept }
        // The restart claims the hand-over gate first, so a `murmur` line dispatched now can't slip in before the old
        // session closes.
        if !acted && handOver.restart() {
            current.host.log("new agent brain: the final transcript differs and nothing was done yet; starting again")
            client.userStop()
            teardown()
            current.request = text
            ask = current
            begin()
            return .restarted
        }
        guard let session else { return .notRunning }
        let heard = current.request
        // The words come from the user's own voice, as the request did.
        let hint = "The user has finished speaking. The task started from their first words (\"\(heard)\"); "
            + "their whole request is: \"\(text)\". Work toward the whole request from here; do not repeat steps "
            + "already done."
        let steered = await Task { @BrainActor in
            guard let brain = session.planning else { return false }
            brain.hints.append(hint)
            return true
        }.value
        current.host.log("new agent brain: final transcript \(steered ? "given to the running task" : "came too late")")
        return steered ? .steered : .notRunning
    }

    /// A fresh client and session for `ask`: session.create, then frames; the request goes once the session is made.
    private func begin() {
        guard let ask else { return }
        loop = LoopGuard()
        var env = SessionEnv()
        #if canImport(ImageIO)
        env.codec = ImageIOJPEGCodec()
        #endif
        let gate = HandOver()  // each session starts open
        handOver = gate
        if let delegate = ask.delegate {
            // Murmur's tools: one that changes something claims the hand-over gate as a handed-over request does.
            let tools = ask.tools.map { t in
                let readOnly = Set(t.list.filter(\.readsOnly).map(\.name))
                return MurmurTools(list: t.list) { tool, value, shouldStop in
                    if !readOnly.contains(tool), !gate.handOver() {
                        return (answer: "", error: "not run: the task is starting again with the user's whole request")
                    }
                    await MainActor.run { ask.host.status("Murmur: \(tool.replacingOccurrences(of: "_", with: " ")) \(value.prefix(50))") }
                    return await t.call(tool, value, shouldStop)
                }
            }
            env.appLines = MurmurLines({ request, shouldStop in
                // Decided at once, not on the main actor later: a restart can't slip in between.
                guard gate.handOver() else {
                    return (answer: "", error: "not handed over: the task is starting again with the user's whole request")
                }
                await MainActor.run { ask.host.status("Murmur: \(request.prefix(60))…") }
                return await delegate(request, shouldStop)
            }, tools: tools)
        }
        var options = SessionConfig()
        options.mode = ask.dryRun ? .dryRun : .drive
        options.driveConsent = !ask.dryRun  // turning the setting on is the consent; Esc twice stops it
        options.captureMode = .screen
        options.flyToTargets = false  // Murmur shows no companion
        // In Live the brain may draw (outline, point at) and put an answer beside what it's about, typed on screen as
        // Murmur's boxes (LiveAnswers). Outside Live nothing is drawn.
        let drawing = ScreenAgentBrain.live && !ask.dryRun
        // Its own outlines and arrows are in the screenshots its model sees, and the brain is told so: hidden, the
        // model drew a highlight, didn't see it, and drew it again until it ran out of turns, and the check at the end
        // refused the task ("the latest screenshot does not show the claimed effect", 17 Dec). Murmur's answer boxes
        // stay out of every screenshot.
        options.drawingsVisible = drawing
        // A task that ends on a drawing or an answer needs no screen check (Brain.answersShownOffScreen).
        Brain.answersShownOffScreen = drawing
        if let old = self.overlay {  // a restart: the run before's layer goes first
            LiveAnswers.shared.detach(old.drawing.store)
            old.drawing.store.clear(byUser: false)
            old.hide()
        }
        dropLingering()  // a new request: the last one's outlines go
        var overlay: OverlayController?
        if drawing {
            let o = OverlayController()
            o.companionHidden = true
            o.drawing.setVisibleToModel(true)
            o.show()
            LiveAnswers.shared.attach(o.drawing.store)
            overlay = o
        }
        self.overlay = overlay
        let client = ClientSession(config: options, overlay: overlay)
        let connection = client.connection
        let inbox = BrainInbox()
        let session: StarlingBrain.Session
        do {
            session = try StarlingBrain.Session(ScreenAgentBrain.config(for: ask.model), send: { out in
                switch out {
                case .text(let text): connection.receiveLocal(.text(text))
                case .binary(let data): connection.receiveLocal(.data(data))
                }
            }, env: env)
        } catch {
            end("The agent brain couldn't start: \(error)")
            return
        }
        connection.local = { message in
            switch message {
            case .text(let text): inbox.push(.text(text))
            case .data(let data): inbox.push(.binary(data))
            }
        }
        client.events = events(ask.request, memory: ask.memory, host: ask.host)
        self.client = client
        self.session = session
        self.inbox = inbox
        taskID = nil
        acted = false
        said = nil
        ending = .problem
        lastError = nil
        lastErrorCode = nil
        tookOver = false
        carriedOn = 0
        plannerRetry = nil
        retriedInstant = false
        asking = false
        ask.host.log("new agent brain: \(ask.model.spec)\(ask.dryRun ? " (dry run)" : ""): \"\(ask.request.prefix(80))\"")
        Task { @BrainActor in
            let reason = await BrainLink.serve(session, inbox)
            if let reason { await MainActor.run { connection.closeLocal(reason) } }
        }
        client.start()
    }

    private func events(_ request: String, memory: String?, host: ScreenAgentHost) -> SessionEvents {
        var e = SessionEvents()
        e.log = { line in host.log("new agent brain: \(line)") }
        e.connected = { [weak self] _ in
            guard let client = self?.client else { return }
            if let memory, !memory.isEmpty { client.setMemory(memory) }
            client.sendText(request)
            host.live?(.thinking, "Thinking…")
        }
        e.disconnected = { [weak self] why in self?.finish("The agent brain stopped: \(why)") }
        e.say = { [weak self] text in
            self?.said = text
            host.status(text)
        }
        e.commands = { [weak self] cmds in
            // A step counts as acted once it is sent to run (in flight), not only when it has run.
            if cmds.contains(where: { !Self.bookkeeping($0.line) }) { self?.acted = true }
            if let first = cmds.first(where: { !Self.bookkeeping($0.line) }) { host.live?(.working, LiveMode.describe(first.line)) }
        }
        e.commandDone = { [weak self] cmd, outcome in
            // Every step in app.log while Live is on: a step run again shows there.
            if ScreenAgentBrain.live {
                host.log("new agent brain: ran \(STRedactLine.short(cmd.line)) → \(outcome.ok ? "ok" : (outcome.error ?? "failed"))")
            }
            if Self.bookkeeping(cmd.line) { return }
            self?.acted = true
            if let self {
                switch self.loop.record(cmd.line, textOnly: self.ask?.model.kind == .sarvam) {
                case .fine: break
                case .nudge(let hint):
                    host.log("new agent brain: repeating \(STRedactLine.short(cmd.line)); told to try something else")
                    Task { await self.nudge(hint) }
                case .stop(let why):
                    host.log("new agent brain: repeating \(STRedactLine.short(cmd.line)); stopping it")
                    self.lastErrorCode = "stuck"
                    self.finish(why)
                    return
                }
            }
            let shown = LiveMode.describe(cmd.line)
            if outcome.ok {
                host.status(shown + "…")
                host.live?(.thinking, "Working out the next step")
            } else {
                host.problem(LiveMode.failed(cmd.line))
            }
        }
        e.error = { [weak self] err in
            guard let self, self.client != nil else { return }
            host.log("new agent brain: error \(err.code): \(err.message)")
            // "Open my recent LinkedIn post" matched the brain's no-model "open <app>" and found no such app (18 Dec:
            // the task ended there). It's a task for the planner: asked again in words no shortcut matches.
            if err.code == "instant", err.message.contains("no app or folder by that name"), !self.retriedInstant {
                self.retriedInstant = true
                self.plannerRetry = "Do this on screen: \(request)"
                return
            }
            self.lastError = err.message
            self.lastErrorCode = err.code
            // The session refused the request itself (no key for the model, ...): no task will start.
            if taskID == nil, ["missing_key", "dry_run_only", "bad_event"].contains(err.code) {
                finish(ScreenAgentBrain.refusal(err.code, err.message))
            } else if err.code == "capture_start" {
                finish(err.message)
            }
        }
        e.task = { [weak self] t in
            guard let self, self.client != nil else { return }
            if taskID == nil, t.origin == "user" { taskID = t.task_id }
            guard t.task_id == taskID else { return }
            switch t.state {
            case "done":
                // What it said to the user is the answer; failing that, its closing summary (the task's last note);
                // failing that, "Done."
                // The brain's own bookkeeping isn't an answer (18 Dec: "verified complete by step_done (p=0.96)
                // without another planner turn" was shown to the user).
                let note = t.notes?.last.flatMap { $0.hasPrefix("verified complete by") ? nil : $0 }
                let summary = note?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                ending = said != nil ? .answer : ["", "done", "done.", "answered", "ok", "finished"].contains(summary) ? .done : .summary
                finish(said ?? note ?? "Done.")
            case "stopped":
                if let retry = self.plannerRetry, let client = self.client {
                    self.plannerRetry = nil
                    self.taskID = nil
                    host.log("new agent brain: no app by that name; the planner takes it")
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        client.sendText(retry)
                    }
                } else if ["max_turns", "timeout"].contains(self.lastErrorCode ?? ""), self.carryOnOnLimit, self.carriedOn < Self.limitCarryOns,
                          let client = self.client {
                    // Out of turns or time on a long task: it carries on from what's on screen instead of stopping.
                    self.carriedOn += 1
                    self.lastErrorCode = nil
                    self.taskID = nil
                    host.status("Still working on it…")
                    host.log("new agent brain: hit its turn or time limit; carrying on (\(self.carriedOn))")
                    client.sendText(Self.continueOn(request))
                } else if tookOver, self.carriedOn < Self.carryOnTimes, let client = self.client {
                    // The user's mouse or keyboard paused it (18 Dec: moving the pointer ended the task outright).
                    // It waits until they're still, then carries on from what's on screen. Esc twice stops it.
                    self.carriedOn += 1
                    self.tookOver = false
                    host.status("Paused while you use the mouse or keyboard. It carries on when you stop.")
                    host.log("new agent brain: paused for your mouse or keyboard; carries on once they're still")
                    Task { @MainActor [weak self] in
                        let still = await Self.waitUntilStill()
                        guard let self, self.client === client else { return }
                        guard still else {
                            self.finish("Stopped: you kept using the mouse or keyboard. Say it again when you're ready.")
                            return
                        }
                        self.taskID = nil
                        host.log("new agent brain: carrying on")
                        client.sendText(Self.carryOn(request))
                    }
                } else if tookOver {
                    finish("Stopped: you used the mouse or keyboard while Murmur was working. Keep your hands off "
                        + "until it's done; Esc twice stops it on purpose.")
                } else {
                    finish("Stopped" + ((lastError ?? t.notes?.last).map { ": \($0)" } ?? "."))
                }
            default: break
            }
        }
        e.confirm = { [weak self] summary, reply in
            Task { @MainActor in
                host.log("new agent brain: asks \"\(summary.prefix(200))\"")
                self?.asking = true
                let ok = await host.confirm("Go ahead?", summary)
                self?.asking = false
                // Moving back from the panel is not taking over either.
                self?.quietUntil = Date().addingTimeInterval(1.5)
                host.log("new agent brain: \(ok ? "approved" : "declined")")
                reply(ok)
            }
        }
        e.ignoresInput = { [weak self] input in
            // Modifier keys alone (Murmur's dictation key fn, ⌃ for a command, ⇧ for typing) act on nothing.
            if input.kind == .flagsChanged { return true }
            // In Live the user keeps working beside it: their mouse and keys never stop a task (18 Dec: moving the
            // pointer ended the task and its thinking). Esc twice still stops it (the tap counts Esc before this).
            if ScreenAgentBrain.live { return true }
            // Murmur's own tools and scripts posted it, not the person.
            if OwnInput.isOwn(input) { return true }
            return MainActor.assumeIsolated {
                guard let self else { return false }
                return self.asking || Date() < self.quietUntil
            }
        }
        e.tookOver = { [weak self] in
            MainActor.assumeIsolated { self?.tookOver = true }
            host.log("new agent brain: stopped because the mouse or keyboard was used")
        }
        return e
    }

    /// How many times one run carries on after the user's mouse or keyboard paused it.
    static let carryOnTimes = 5
    /// How many times a task that ran out of turns or time carries on before it gives up.
    static let limitCarryOns = 4

    nonisolated static func continueOn(_ request: String) -> String {
        "Continue this task: \"\(request)\". Look at the screen first: steps already done stay done, so don't repeat "
            + "them. Do only what's left, and say done when the screen shows the result."
    }
    /// How long the mouse and keyboard stay still before it carries on, and how long it waits for that.
    static let stillFor: TimeInterval = 1.5
    static let waitForStill: TimeInterval = 60

    /// The request again after a pause, said so the planner looks before acting.
    nonisolated static func carryOn(_ request: String) -> String {
        "Carry on with this task: \"\(request)\". The user used the mouse or keyboard for a moment, so the screen "
            + "may have changed: look at it again, then do only what's left."
    }

    /// Seconds since the user last moved, clicked, scrolled or typed.
    nonisolated static func secondsSinceInput() -> TimeInterval {
        let kinds: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel,
                                    .keyDown, .otherMouseDown]
        return kinds.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
    }

    /// Waits until the mouse and keyboard have been still for `stillFor`; false if that doesn't happen in time.
    static func waitUntilStill() async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < waitForStill {
            if secondsSinceInput() >= stillFor { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    /// note, say, done, task and wait change nothing on screen.
    nonisolated static func bookkeeping(_ line: String) -> Bool {
        ["note", "say", "done", "task", "wait"].contains(line.split(separator: " ").first.map(String.init) ?? "")
    }

    /// The client lets go of held input, stops capture and hangs up; the brain's session closes.
    private func teardown() {
        if let overlay {
            // What it drew stays its usual time after the run (17 Dec: a highlight drawn just before done was wiped
            // with the run, so nothing showed). Answers already typed keep their own time.
            self.overlay = nil
            dropLingering()
            lingering = overlay
            DispatchQueue.main.asyncAfter(deadline: .now() + DrawLimits.life + 2) { [weak self, weak overlay] in
                guard let self, let overlay, self.lingering === overlay else { return }
                if overlay.drawing.store.items.allSatisfy({ !$0.keep }) { self.dropLingering() }
            }
        }
        client?.close()
        client = nil
        session = nil
        inbox?.finish()
        inbox = nil
    }

    /// End the run with `answer`.
    private func finish(_ answer: String) {
        guard client != nil else { return }
        let dryRun = ask?.dryRun ?? false
        teardown()
        // A dry run plans and checks every step but posts nothing; the model's own words read as if it acted.
        end(dryRun ? "Dry run, nothing was typed or clicked. " + answer : answer)
    }

    private func end(_ answer: String) {
        lastEnding = ending
        ending = .problem  // anything that ends a run without "done" is a problem (stopped, an error, a hang-up)
        ask = nil
        runID = nil
        pendingFinal = nil  // a final transcript for a run that ended never reaches the next one
        MurmurLines.register(false)
        outcome = answer
        let w = waiter
        waiter = nil
        w?.resume(returning: answer)
    }
}

/// A step's line for the log: typed text and long arguments cut, so what was typed (a message, a password field's
/// value) never lands in app.log whole.
enum STRedactLine {
    static func short(_ line: String) -> String {
        let verb = line.split(separator: " ").first.map(String.init) ?? ""
        if ["type", "el_type", "paste"].contains(verb) { return "\(verb) (\(line.count - verb.count - 1) characters)" }
        return line.count > 100 ? String(line.prefix(97)) + "..." : line
    }
}
