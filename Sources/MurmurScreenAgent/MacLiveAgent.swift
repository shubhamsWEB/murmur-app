// Live mode on the Mac: Starling's own client (StarlingClient's ClientSession: ScreenCaptureKit frames, the executor's
// keyboard and pointer, the takeover tap with Esc twice, the microphone streamer) and the brain's Session, joined in
// this process by BrainLink, as MacScreenAgent joins them for one command. Here the client asks the brain for Live
// (`live.start` with the chosen model), then streams the microphone (24 kHz PCM16 media frames) until the session
// ends: Esc twice (the client's kill switch: the brain's `live_stop`), the command key again (`stop`), or the model
// hanging up. Murmur's HUD shows what was heard and said and each step, its confirm panel answers the safety gate.

import Foundation
import StarlingBrain
import StarlingClient
import StarlingCore
#if canImport(AVFoundation)
import AVFoundation
#endif

@MainActor
public final class MacLiveAgent {
    private var client: ClientSession?
    private var session: StarlingBrain.Session?
    private var inbox: BrainInbox?
    private var mic: MicStreamer?
    /// Takes the Mac's own sound out of the microphone while another app plays aloud (`EchoGuard`).
    private var echo: EchoGuard?
    /// What the Mac is playing now, from the app; nil: the plain microphone, always (the Settings switch is off).
    public static var sound: (() -> EchoGuard.Sound)?
    /// The drawing layer: the model's answer cards and marks.
    private var overlay: OverlayController?
    private var seq: UInt32 = 0
    private var model: LiveModel = .gemini
    private var waiter: CheckedContinuation<String?, Never>?
    private var outcome: String??
    private var on = false

    public init() {}

    /// A Live session is starting or running.
    public var isRunning: Bool { client != nil }

    /// Start Live mode with `model`; returns when it ends, with what to show (nil: the user ended it). `key` is
    /// Murmur's key lookup by vendor ("openai", "gemini", "dashscope"). `speak`: play the model's voice.
    public func run(model: LiveModel, key: @escaping @Sendable (String) -> String?, host: ScreenAgentHost,
                    speak: Bool = false, delegate: MurmurDelegate? = nil, tools: MurmurTools? = nil,
                    helperModel: String? = nil, memory: String? = nil,
                    taskEnded: (@MainActor (String, String) async -> Void)? = nil) async -> String?
    {
        stop()
        guard ScreenCapturer.hasPermission else {
            return "Live mode needs Screen Recording: allow Murmur in System Settings > Privacy & Security."
        }
        #if canImport(AVFoundation)
        guard MicStreamer.permission == .authorized else {
            return "Live mode needs the microphone: allow Murmur in System Settings > Privacy & Security."
        }
        #endif
        ScreenAgentBrain.useKeys(key)
        self.model = model
        outcome = nil
        on = false
        // Murmur's own lines (open_app, search_files, set_volume …) for Live's act, as the new brain has them.
        MurmurLines.register(delegate != nil, tools: delegate == nil ? [] : (tools?.list.map(\.name) ?? []))
        begin(model, host: host, speak: speak, delegate: delegate, tools: tools, helperModel: helperModel,
              memory: memory, taskEnded: taskEnded)
        return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            if let outcome { c.resume(returning: outcome) } else { waiter = c }
        }
    }

    /// End Live mode now (the command key again, quitting): the brain is told, the microphone stops, held input is
    /// let go.
    public func stop() {
        guard let client else { return }
        client.stopLive()
        finish(nil)
    }

    private func begin(_ model: LiveModel, host: ScreenAgentHost, speak: Bool, delegate: MurmurDelegate?,
                       tools: MurmurTools?, helperModel: String?, memory: String?,
                       taskEnded: (@MainActor (String, String) async -> Void)?) {
        var env = SessionEnv()
        #if canImport(ImageIO)
        env.codec = ImageIOJPEGCodec()
        #endif
        if let delegate {
            let shown = tools.map { t in
                MurmurTools(list: t.list) { tool, value, shouldStop in
                    await MainActor.run {
                        let line = "\(tool.replacingOccurrences(of: "_", with: " ").capitalized) \(value.prefix(50))"
                        host.status("Murmur: \(line)")
                        host.live?(.working, line)
                    }
                    return await t.call(tool, value, shouldStop)
                }
            }
            env.appLines = MurmurLines(delegate, tools: shown)
        }
        var options = SessionConfig()
        options.mode = .drive
        options.driveConsent = true  // choosing Live mode and pressing the key is the consent; Esc twice stops it
        options.captureMode = .screen
        options.flyToTargets = false  // Murmur shows no companion
        options.drawingsVisible = false
        options.speakLive = speak
        // Sharper pictures for the model: small text (chat names, menus) was unreadable at 1280 px.
        options.capture.maxEdge = 1920
        options.capture.jpegQuality = 0.8
        // The drawing layer only (no companion): the model's answers and marks go on screen, next to what they're
        // about, like Skydive. Left out of the frames the model sees, as Murmur's own windows are.
        let overlay = OverlayController()
        overlay.companionHidden = true
        overlay.drawing.setVisibleToModel(false)
        overlay.show()
        self.overlay = overlay
        // Its answers and notes are typed on screen as Murmur's boxes (LiveAnswers), not drawn as cards.
        LiveAnswers.shared.attach(overlay.drawing.store)
        let client = ClientSession(config: options, overlay: overlay)
        let connection = client.connection
        let inbox = BrainInbox()
        let session: StarlingBrain.Session
        do {
            session = try StarlingBrain.Session(LiveMode.config(model, helperModel: helperModel), send: { out in
                switch out {
                case .text(let text): connection.receiveLocal(.text(text))
                case .binary(let data): connection.receiveLocal(.data(data))
                }
            }, env: env)
        } catch {
            end("Live mode couldn't start: \(error)")
            return
        }
        // Each task, as it ends, goes to Murmur's own memory (what was asked, the pages it opened, what it found).
        if let taskEnded {
            session.onTaskEnd = { request, outcome in Task { @MainActor in await taskEnded(request, outcome) } }
        }
        connection.local = { message in
            switch message {
            case .text(let text): inbox.push(.text(text))
            case .data(let data): inbox.push(.binary(data))
            }
        }
        client.events = events(model, host: host, memory: memory)
        self.client = client
        self.session = session
        self.inbox = inbox
        host.log("live: \(model.spec)\(speak ? " (spoken replies)" : "")")
        Task { @BrainActor in
            let reason = await BrainLink.serve(session, inbox)
            if let reason { await MainActor.run { connection.closeLocal(reason) } }
        }
        client.start()
    }

    private func events(_ model: LiveModel, host: ScreenAgentHost, memory: String?) -> SessionEvents {
        var e = SessionEvents()
        e.log = { line in host.log("live: \(line)") }
        e.connected = { [weak self] _ in
            // Murmur's memory first (what the user told it, what tasks found out, the last few requests): the brain
            // keeps this session's earlier tasks for follow-ups only while it has some.
            if let memory, !memory.isEmpty { self?.client?.setMemory(memory) }
            self?.client?.startLive(provider: model.spec)
        }
        e.disconnected = { [weak self] why in self?.finish("Live mode stopped: \(why)") }
        e.liveState = { [weak self] state in
            guard let self, self.client != nil else { return }
            if state.on {
                self.on = true
                host.live?(.listening, "")
                host.log("live: listening (\(model.display))")
                host.status("Live: \(model.display) is listening · Esc twice stops")
                self.startMic(host)
            } else {
                // Esc twice, live.stop, or the model hung up (error "live session closed"), or it never started.
                host.log("live: off\(state.error.map { " (\($0))" } ?? "")")
                self.finish(LiveMode.endMessage(error: state.error, model: model))
            }
        }
        e.liveActivity = { activity in
            // You started or stopped talking: the model hears you, then works out what to do.
            if activity.who == "user" { host.live?(activity.active ? .hearing : .thinking, "") }
            if activity.who == "agent", activity.active == false { host.live?(.listening, "") }
        }
        e.liveTranscript = { raw in
            guard !raw.text.isEmpty else { return }
            var t = raw
            t.text = Hinglish.latin(raw.text)
            // "Okay", "got it", "theek hai": the answers on screen close.
            if t.role == "user", t.final == true, LiveAnswerWords.isOkay(t.text), LiveAnswers.shared.isShowing {
                LiveAnswers.shared.dismissAll()
            }
            if t.role == "user" {
                host.live?(t.final == true ? .thinking : .hearing, String(t.text.suffix(90)))
            } else {
                host.live?(t.final == true ? .listening : .speaking, String(t.text.suffix(90)))
            }
            if t.final == true { host.log("live: \(t.role == "user" ? "heard" : "model"): \(t.text.prefix(200))") }
            host.status(t.role == "user" ? "You: \(t.text.suffix(80))" : String(t.text.suffix(90)))
        }
        e.say = { text in
            host.log("live: says: \(text.prefix(200))")
            host.status(text)
        }
        e.commandDone = { cmd, outcome in
            let verb = cmd.line.split(separator: " ").first.map(String.init) ?? ""
            host.log("live: ran \(cmd.line.prefix(120)) → \(outcome.ok ? "ok" : (outcome.error ?? "failed"))")
            if ["note", "say", "done", "task", "wait"].contains(verb) { return }
            let shown = LiveMode.describe(cmd.line)
            host.live?(.working, shown)
            if outcome.ok { host.status(shown + "…") } else { host.problem(LiveMode.failed(cmd.line)) }
        }
        e.error = { [weak self] err in
            host.log("live: error \(err.code): \(err.message)")
            if err.code == "capture_start" { self?.finish(err.message) }
        }
        e.confirm = { summary, reply in
            Task { @MainActor in reply(await host.confirm("Go ahead?", summary)) }
        }
        // Murmur's own clicks, keys, pointer moves and scrolling (its tools, its scripts) are not the person: Live
        // keeps going. Modifier keys alone (fn, ⌃, ⇧) act on nothing either. Esc twice still stops everything.
        e.ignoresInput = { [weak self] input in
            if input.kind == .flagsChanged || OwnInput.isOwn(input) { return true }
            // A click on an answer (closing it, keeping it, scrolling it) is using it, not taking over.
            guard let x = input.x, let y = input.y else { return false }
            return MainActor.assumeIsolated {
                if LiveAnswers.shared.contains(cgX: x, cgY: y) { return true }
                return self?.overlay?.drawing.store.cardFrames.values.contains { $0.insetBy(dx: -6, dy: -6).contains(CGPoint(x: x, y: y)) }
                    ?? false
            }
        }
        e.tookOver = { host.log("live: you used the mouse or keyboard, so the step in progress stopped") }
        return e
    }

    /// The microphone, in 40 ms chunks of 24 kHz PCM16, to the brain as media frames.
    private func startMic(_ host: ScreenAgentHost) {
        guard mic == nil else { return }
        let mic = MicStreamer()
        mic.onLevel = { level in Task { @MainActor in host.level?(Float(level)) } }
        mic.onChunk = { [weak self] chunk in
            Task { @MainActor in
                guard let self, let client = self.client else { return }
                self.seq &+= 1
                client.sendAudio(chunk, seq: self.seq)
            }
        }
        do {
            try mic.start()
            self.mic = mic
            host.log("live: microphone on (24 kHz to the model)")
            if let sound = Self.sound {
                let echo = EchoGuard(mic: mic, sound: sound, log: { line in host.log(line) })
                echo.lost = { [weak self] in
                    self?.client?.stopLive()
                    self?.finish("Live mode couldn't get the microphone back. Check that it's connected, then start Live again.")
                }
                echo.start()
                self.echo = echo
            }
        } catch {
            host.log("live: can't start the microphone: \(error)")
            client?.stopLive()
            finish("Live mode can't start the microphone.")
        }
    }

    private func teardown() {
        echo?.stop()
        echo = nil
        mic?.stop()
        mic = nil
        // The drawing layer goes with the session; answers already typed keep their own time and then hide.
        if let store = overlay?.drawing.store { LiveAnswers.shared.detach(store) }
        overlay?.drawing.store.clear(byUser: false)
        overlay?.hide()
        overlay = nil
        client?.close()
        client = nil
        session = nil
        inbox?.finish()
        inbox = nil
        on = false
    }

    private func finish(_ message: String?) {
        guard client != nil else { return }
        teardown()
        end(message)
    }

    private func end(_ message: String?) {
        MurmurLines.register(false)
        outcome = .some(message)
        let w = waiter
        waiter = nil
        w?.resume(returning: message)
    }
}
