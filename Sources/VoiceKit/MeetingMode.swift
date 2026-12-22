import AgentKit
import AppKit
import AVFoundation
import FluidAudio
import Foundation

/// Meeting notes: while a call runs, Murmur listens to both sides (the call's sound and your microphone), writes
/// down what's said, keeps notes (summary, decisions, action items) as it goes, and when someone on the call asks a
/// question, drafts an answer and a few things you could say. All of it shows in a panel beside the call, which is
/// kept out of screen sharing; at the end the notes and the transcript are saved to Documents › Murmur Meetings.
///
/// Answering waits for the question to be over: the other side's lines since the last answer make one turn; once
/// they've stopped talking, a quick yes/no from the model says whether the question is finished, and then the
/// answer is written into the panel as it comes. If they carry on within three seconds of an answer, it's answered
/// again with the whole turn. ⌥⌘↩ (or Answer now) answers at once.
///
/// What the meeting is about, your instructions and your documents (Context) go with every answer and the notes.
/// Speech is transcribed with the dictation model (on this Mac, or Sarvam if chosen); the notes and answers come
/// from the model chosen for commands, so with Claude, OpenAI or Sarvam the transcript goes to that provider.
@MainActor
public final class MeetingMode {
    let state = MeetingState()
    /// Telling the call's voices apart, and the last one heard (a short stretch straight after is theirs too).
    private let voiceprints = MeetingVoices()
    private var lastVoice: (voice: Int, until: Date)?
    private let log: (String) -> Void
    /// Dictation's speech model; meetings use it through `transcriber()`.
    private let dictationTranscriber: () -> SpeechTranscriber?
    private var englishOnThisMac: SpeechTranscriber?
    private let router: () -> Router?
    private let microphone: () -> AudioDevices.Input?

    private lazy var panel = MeetingPanel(mode: self)
    private lazy var prompt = MeetingPrompt()

    private var mic: LiveMicrophone?
    /// The microphone in use, by name, and lines of yours left out as the call's echo (for the log).
    private var micName = "the default microphone"
    private var echoesLeftOut = 0
    /// Lines in a row, by side, that an English-only model couldn't make English of.
    private var notEnglish: [MeetingLine.Speaker: Int] = [:]
    private var call: AnyObject?
    private var micFeed: MeetingFeed?
    private var callFeed: MeetingFeed?
    private var pieces: AsyncStream<MeetingPiece>.Continuation?
    private var worker: Task<Void, Never>?
    private var nextID = 0
    private var ticker: Timer?
    private var hotkey: MeetingHotkey?
    private var subtitleKey: MeetingHotkey?
    private lazy var subtitleBar = SubtitleBar(state: state)

    // Languages (Phase 4).
    /// Each side's language, as its lines settle it.
    private var languages: [MeetingLine.Speaker: MeetingLanguage.Tracker] = [:]
    /// A side switched to another way of transcribing, for the language it speaks.
    private var engines: [MeetingLine.Speaker: MeetingLanguage.Engine] = [:]
    /// This Mac's other models a side switched to, loaded when first needed (kept for the next meeting).
    private var models: [MeetingLanguage.Engine: SpeechTranscriber] = [:]
    /// Each side's last half minute of stretches, transcribed again when its language turns out to need another model.
    private var recent: [MeetingLine.Speaker: [MeetingPiece]] = [:]
    private lazy var translator = MeetingTranslator(router: router, log: log)
    /// What each line was translated from and into ("en|words"), so it isn't asked twice.
    private var translated: [Int: String] = [:]
    private var translating: [Int: Task<Void, Never>] = [:]
    /// Who translated how many lines, for the log.
    private var translatedBy: [String: Int] = [:]

    // Speaking translated into the call (Phase 5).
    private let press = PressRecorder()
    private var micRate: Double = 48_000
    private var interpreter: MeetingInterpreter?
    private lazy var voiceOut = VirtualMicOutput()
    private var pressedAt: Date?
    /// They were talking when you pressed: the press is dropped.
    private var pressDropped = false
    /// The next press is the sound test's.
    private var testingSound = false

    // The measured echo gate (Phase 1).
    private var echo = EchoMeter()
    /// Whether the call was speaking, four times a second, for the last minute and a half.
    private var callSpoke: [(at: Date, speaking: Bool)] = []
    private var speakersHeard = false
    /// A saved meeting's notes written again in a language (without changing the setting for meetings).
    private var notesLanguageOverride: String?
    /// Debug runs: which recording each line of a scripted meeting came from.
    var scriptFiles: [Int: String] = [:]

    // Turn-taking.
    /// The other side's lines since the last answer.
    private var turn: [MeetingLine] = []
    private var turnChanged = Date.distantPast
    private var turnRevision = 0
    private var checkedRevision = -1
    private var checking = false
    /// What the model said about the turn last time it was asked ("wait": still asking; "no": nothing to answer).
    private var lastVerdict: String?

    /// Who turns the meeting's speech into text: its own setting, apart from the AI that answers. The dictation model
    /// (the default), or Sarvam or OpenAI in the cloud, so a meeting's speech needn't be transcribed on this Mac.
    public enum Speech: String, CaseIterable, Sendable {
        case dictation = "", sarvam, openai

        public var display: String {
            switch self {
            case .dictation: return "Same as dictation"
            case .sarvam: return "Sarvam (cloud)"
            case .openai: return "OpenAI \(OpenAITranscriber.model) (cloud)"
            }
        }

        /// The key it needs (nil: none).
        var keyChoice: RouterChoice? {
            switch self {
            case .dictation: return nil
            case .sarvam: return .sarvam
            case .openai: return .openai
            }
        }

        public var hasKey: Bool { keyChoice?.hasKey ?? true }
    }

    static let speechKey = "meeting.speech"
    public static var speechChoice: Speech {
        get { Speech(rawValue: UserDefaults.standard.string(forKey: speechKey) ?? "") ?? .dictation }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: speechKey) }
    }
    private var speech: Speech = .dictation
    private lazy var sarvam = SarvamTranscriber()
    /// What the last answer was for, and when it finished (a continuation within 3 s is answered again with it).
    private var answeredTurn: [MeetingLine] = []
    private var answeredAt: Date?
    private var answerTask: Task<Void, Never>?
    /// The meeting app (its bundle identifier), whose window is the meeting's screen.
    private var appBundle: String?

    // Who's speaking.
    /// Lines when the conversation was last asked for names, and that request.
    private var linesAtNames = 0
    private var namesTask: Task<Void, Never>?
    /// Which of the meeting's stretches (MeetingVoices) each line is, so lines follow when voices are grouped again.
    private var stretchOfLine: [Int: Int] = [:]
    /// Saved people you confirmed for a voice (a yes to "possibly Priya", or Remember this voice), and the
    /// "voice profile" pairs you said no to.
    private var confirmed: [Int: UUID] = [:]
    private var declined: Set<String> = []
    /// What your microphone heard for each of your lines, before any of the call's words were taken out of it: it's
    /// compared again, whole, as more of what they said then is written down.
    private var micHeard: [Int: String] = [:]
    /// The people the meeting app lists (its roster), for spelling names right; empty until it's read.
    var roster: [String] = []
    /// When words were last heard from either side: a meeting you started yourself ends after long silence.
    private var lastWords = Date()
    /// The meeting's sound as it's heard, in its folder (`keepAudio`).
    private var callTrack: MeetingTrack?
    private var youTrack: MeetingTrack?
    /// When the record was last written during the meeting (it's kept every minute, so a crash loses little).
    private var recordKept = Date()

    /// The file a recording you imported came from (its name), while it's being made into a meeting.
    private var importedName: String?

    static let keepAudioKey = "meeting.keepAudio"

    /// Keep each meeting's sound (on unless turned off), so it can be played back from any line and transcribed again.
    /// Kept only on this Mac, in the meeting's folder.
    public static var keepAudio: Bool {
        get { UserDefaults.standard.object(forKey: keepAudioKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: keepAudioKey) }
    }

    // Notes.
    private var notesTask: Task<Void, Never>?
    private var linesAtNotes = 0
    private var lastNotes = Date.distantPast
    /// Live updates in a row whose reply wasn't JSON notes; and whether this meeting's notes went back to Markdown
    /// (as before 1.10) because the AI couldn't give them as data.
    private var notesMisses = 0
    private var markdownNotes = false

    // Offering notes when a meeting starts.
    /// Started because a meeting app turned on the microphone: it ends when that app lets go of it.
    private var automatic = false
    private var checks: Timer?
    private var seen: (app: String, since: Date)?
    private var prompted: String?
    private var micFreeSince: Date?

    static let offerKey = "meeting.offerNotes"
    static let autoAnswerKey = "meeting.autoAnswer"
    static let instructionsKey = "meeting.instructions"
    static let aiKey = "meeting.ai"

    /// The AI that writes meeting answers and notes; nil: the one chosen for commands. A cloud model takes the work
    /// (and the fan) off this Mac.
    public static var aiChoice: RouterChoice? {
        get { UserDefaults.standard.string(forKey: aiKey).flatMap(RouterChoice.init) }
        set { UserDefaults.standard.set(newValue?.rawValue ?? "", forKey: aiKey) }
    }

    /// Asks for an API key (true when one is saved): set by the app.
    var askForKey: ((RouterChoice) -> Bool)?

    init(log: @escaping (String) -> Void, transcriber: @escaping () -> SpeechTranscriber?,
         router: @escaping () -> Router?, microphone: @escaping () -> AudioDevices.Input?) {
        self.log = log
        self.dictationTranscriber = transcriber
        self.router = router
        self.microphone = microphone
        state.autoAnswer = UserDefaults.standard.object(forKey: Self.autoAnswerKey) as? Bool ?? true
        state.instructions = UserDefaults.standard.string(forKey: Self.instructionsKey) ?? ""
        state.ai = Self.aiChoice
        state.speech = Self.speechChoice
    }

    public var isOn: Bool { state.running }

    /// Offer to take notes when a meeting app turns on the microphone (on unless turned off).
    public var offers: Bool {
        get { UserDefaults.standard.object(forKey: Self.offerKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.offerKey)
            if !newValue { prompt.hide() }
            watch()
        }
    }

    /// Looks every few seconds for a meeting app with the microphone on (while offering, or while notes started that
    /// way are running).
    func watch() {
        let wanted = offers || (state.running && automatic)
        if wanted, checks == nil {
            checks = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            }
        } else if !wanted {
            checks?.invalidate()
            checks = nil
        }
    }

    private func check() {
        let app = MicUsers.meetingApp()
        if state.running {
            guard automatic else { return }
            if app != nil {
                micFreeSince = nil
            } else if let since = micFreeSince {
                if Date().timeIntervalSince(since) >= 30 {
                    log("meeting: \(state.app ?? "the meeting app") turned the microphone off; finishing the notes")
                    stop()
                }
            } else {
                micFreeSince = Date()
            }
            return
        }
        guard offers, let app else {
            seen = nil
            prompted = nil
            prompt.hide()
            return
        }
        guard prompted != app else { return }
        if let seen, seen.app == app {
            // On for a few seconds, not a moment's voice search.
            guard Date().timeIntervalSince(seen.since) >= 5 else { return }
            prompted = app
            log("meeting: \(app) has the microphone on; offering notes")
            prompt.show(app: app, start: { [weak self] in self?.start(app: app, automatic: true) },
                        dismiss: { [weak self] in self?.log("meeting: notes not taken for \(app)") })
        } else {
            seen = (app, Date())
        }
    }

    // MARK: - A meeting

    /// Starts listening to the call and your microphone (or shows the notes, when they're already running).
    public func start(app: String? = nil, automatic: Bool = false) {
        prompt.hide()
        guard !state.running, !state.finishing else { panel.show(); return }
        state.reset()
        state.running = true
        let found = MicUsers.meeting()
        state.app = app ?? found?.name
        appBundle = found.flatMap { app == nil || app == $0.name ? $0.bundle : nil }
        self.automatic = automatic
        micFreeSince = nil
        nextID = 0
        turn = []
        answeredTurn = []
        answeredAt = nil
        checkedRevision = -1
        linesAtNotes = 0
        lastNotes = Date()
        notesMisses = 0
        markdownNotes = false
        resetLanguages()
        echo = EchoMeter()
        callSpoke = []
        speakersHeard = false
        lastVoice = nil
        linesAtNames = 0
        namesTask = nil
        stretchOfLine = [:]
        micHeard = [:]
        confirmed = [:]
        declined = []
        roster = []
        lastWords = Date()
        recordKept = Date()
        openTracks()
        Task { [weak self, voiceprints] in
            await voiceprints.reset()
            let started = Date()
            do {
                try await voiceprints.prepare()
                self?.log(String(format: "meeting: voices told apart (model ready in %.1f s)", Date().timeIntervalSince(started)))
            } catch {
                self?.log("meeting: can't tell voices apart: \(error.localizedDescription)")
            }
        }
        let (stream, continuation) = AsyncStream.makeStream(of: MeetingPiece.self)
        pieces = continuation
        worker = Task { [weak self] in
            for await piece in stream {
                guard let self else { return }
                await transcribe(piece)
            }
        }
        let send: @Sendable (MeetingPiece) -> Void = { _ = continuation.yield($0) }

        let mic = LiveMicrophone()
        do {
            let track = youTrack
            let press = self.press
            let device = microphone()
            micName = device?.name ?? "the default microphone"
            echoesLeftOut = 0
            try mic.start(device, choose: microphone, note: { [weak self] line in
                Task { @MainActor in self?.log("meeting: " + line) }
            }) { rate in
                let feed = MeetingFeed(speaker: .you, rate: rate, send: send)
                self.micFeed = feed
                self.micRate = rate
                // Muted: nothing of yours is kept, sound included (the file gets silence for that stretch).
                return { samples in
                    feed.add(samples)
                    press.add(samples)
                    if let track, !feed.muted { track.add(samples, rate: rate) }
                }
            }
            self.mic = mic
            log(String(format: "meeting: listening to %@ (%.0f Hz)", micName, mic.rate))
        } catch {
            state.problem = "Can't hear your microphone: \(error.localizedDescription)"
            log("meeting: microphone: \(error.localizedDescription)")
        }
        if #available(macOS 14.2, *) {
            let call = CallAudio()
            do {
                let track = callTrack
                try call.start { rate in
                    let feed = MeetingFeed(speaker: .them, rate: rate, send: send)
                    self.callFeed = feed
                    return { samples in
                        feed.add(samples)
                        track?.add(samples, rate: rate)
                    }
                }
                self.call = call
            } catch {
                state.problem = "Can't hear the call: \(error.localizedDescription)"
                log("meeting: call sound: \(error.localizedDescription)")
            }
        } else {
            state.problem = "Hearing the call needs macOS 14.2 or later: only your microphone is in these notes."
        }
        hotkey = MeetingHotkey { [weak self] in self?.answerNow() }
        if hotkey == nil { log("meeting: \(MeetingHotkey.display) is taken by another app") }
        subtitleKey = MeetingHotkey(.subtitles) { [weak self] in self?.cycleSubtitles() }
        subtitleBar.start()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        panel.show()
        watch()
        speech = Self.speechChoice.hasKey ? Self.speechChoice : .dictation
        if speech != Self.speechChoice {
            state.problem = "\(Self.speechChoice.display) needs an API key: the dictation model transcribes this meeting."
        }
        if speech == .dictation, dictationOnMurmurCloud, !ParakeetTranscriber.isDownloaded(.english) {
            state.problem = Self.notOnMurmurCloud
        }
        log("meeting: speech transcribed " + (speech != .dictation ? "by \(speech.display)"
            : (transcriber()?.model.isLocal ?? true) ? "on this Mac (\(transcriber()?.model.rawValue ?? "?"))"
            : "by Sarvam (the dictation model)"))
        log("meeting: notes started" + (state.app.map { " (\($0))" } ?? "") + (automatic ? ", offered" : "")
            + ", answers with \(router()?.name ?? "?")")
        // Is the panel really left out of screen sharing on this Mac?
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await self?.checkSharing()
        }
        // macOS gives silence, not an error, until System Audio Recording is allowed.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard let self, state.running, let callFeed, !callFeed.heardSound else { return }
            state.problem = "No sound from the call yet. If others are talking, allow Murmur under System Settings › "
                + "Privacy & Security › Screen & System Audio Recording (System Audio Recording Only)."
            log("meeting: no sound from the call after a minute")
        }
    }

    /// Stops listening, writes the final notes and saves them.
    public func stop() {
        guard state.running else { return }
        state.running = false
        state.finishing = true
        state.callLevel = 0
        state.micLevel = 0
        ticker?.invalidate()
        ticker = nil
        hotkey?.invalidate()
        hotkey = nil
        subtitleKey?.invalidate()
        subtitleKey = nil
        subtitleBar.stop()
        if state.interpreting { setInterpreting(false) }
        let heardOfYou = mic.map { "\(micName): \($0.summary)" }
        mic?.stop()
        mic = nil
        let yourPieces = micFeed?.pieces ?? 0
        if #available(macOS 14.2, *) { (call as? CallAudio)?.stop() }
        call = nil
        micFeed?.finish()
        callFeed?.finish()
        micFeed = nil
        callFeed = nil
        let worker = self.worker
        let pieces = self.pieces
        self.pieces = nil
        self.worker = nil
        watch()
        Task { [weak self] in
            // What was still being said goes in, then the last notes.
            try? await Task.sleep(nanoseconds: 400_000_000)
            pieces?.finish()
            await worker?.value
            guard let self else { return }
            await answerTask?.value
            await notesTask?.value
            if !state.lines.isEmpty {
                // Names first, so the final notes and the file say who said what.
                await namesTask?.value
                await guessNames(force: true)?.value
                await learnRememberedVoices()
                await finishTranslations()
                await writeNotes(final: true)
                save()
            } else {
                // Nothing said: no record, and no sound kept.
                for track in [callTrack, youTrack].compactMap({ $0 }) {
                    track.finish()
                    try? FileManager.default.removeItem(at: track.url)
                    try? FileManager.default.removeItem(at: track.url.deletingLastPathComponent())
                }
                callTrack = nil
                youTrack = nil
            }
            state.finishing = false
            log("meeting: notes finished, \(state.lines.count) lines")
            if let heardOfYou {
                log("meeting: your side: \(heardOfYou); \(yourPieces) stretches of speech, "
                    + "\(state.lines.filter { $0.speaker == .you }.count) lines, \(echoesLeftOut) left out as the call's echo")
            }
        }
    }

    func showPanel() {
        state.collapsed = false
        state.unread = false
        panel.show()
    }

    /// Folds the panel into a small pill at the top of the screen (it lights up when an answer is ready).
    func collapse() {
        state.collapsed = true
        log("meeting: panel folded")
    }

    func expand() {
        state.collapsed = false
        state.unread = false
    }

    func setLayout(_ layout: MeetingState.Layout) {
        state.layout = layout
        state.collapsed = false
        log("meeting: panel \(layout == .strip ? "near the camera" : "beside the call")")
    }

    func closePanel() {
        panel.hide()
        if !state.running, !state.finishing { state.reset() }
    }

    // MARK: - Controls (the panel and the hotkey)

    func setAutoAnswer(_ on: Bool) {
        state.autoAnswer = on
        UserDefaults.standard.set(on, forKey: Self.autoAnswerKey)
        log("meeting: auto answer \(on ? "on" : "off")")
    }

    func setMicMuted(_ muted: Bool) {
        state.micMuted = muted
        micFeed?.muted = muted
        log("meeting: microphone \(muted ? "muted" : "on") in the notes")
    }

    /// Chooses who transcribes meetings, asking for a key first if it needs one.
    func setSpeech(_ choice: Speech) {
        if let key = choice.keyChoice, !key.hasKey, askForKey?(key) != true {
            state.objectWillChange.send()
            return
        }
        Self.speechChoice = choice
        state.speech = choice
        log("meeting: speech for meetings: \(choice.display)")
    }

    /// Chooses the AI for meeting answers and notes (nil: the commands' AI), asking for a key first if it needs one.
    func setAI(_ choice: RouterChoice?) {
        if let choice, choice != .local, !choice.hasKey, askForKey?(choice) != true {
            state.objectWillChange.send()   // the picker goes back to what it was
            return
        }
        Self.aiChoice = choice
        state.ai = choice
        log("meeting: answers and notes with \(router()?.name ?? "?")" + (choice == nil ? " (the commands' AI)" : ""))
    }

    /// The AI answers and notes come from now, by name ("Claude", "Local model").
    var aiName: String {
        guard let router = router() else { return "your AI for commands" }
        return router is AnthropicRouter ? "Claude (\(AnthropicRouter.thoroughModel))" : router.name
    }

    func setInstructions(_ text: String) {
        state.instructions = text
        UserDefaults.standard.set(text, forKey: Self.instructionsKey)
    }

    /// Answers what the other side said last, now: the turn so far, else their latest lines.
    func answerNow() {
        guard state.running || !state.lines.isEmpty else { return }
        var lines = turn
        if lines.isEmpty {
            let theirs = state.lines.filter { $0.speaker == .them }
            if let last = theirs.last {
                lines = Array(theirs.filter { last.at.timeIntervalSince($0.at) < 30 }.suffix(3))
            }
        }
        guard !lines.isEmpty else {
            state.problem = "Nothing from the other side to answer yet."
            return
        }
        log("meeting: answer now")
        fire(lines, replace: false)
    }

    /// Answers from what's on your screen (the front window's text), with the conversation for context.
    /// Answers about what's on the meeting's screen (a shared slide, chart or page): the other side's latest
    /// question with a picture of the meeting, or, with no question, what's worth saying about what's shown.
    func answerFromScreen() {
        var lines = turn
        if lines.isEmpty {
            let theirs = state.lines.filter { $0.speaker == .them }
            if let last = theirs.last, Date().timeIntervalSince(last.at) < 90 {
                lines = Array(theirs.filter { last.at.timeIntervalSince($0.at) < 30 }.suffix(3))
            }
        }
        log("meeting: answer about the screen")
        fire(lines, replace: false, screen: true)
    }

    func checkSharing() async {
        guard let window = panel.window else { return }
        state.sharing = .checking
        let verdict = await ShareCheck.run(window)
        switch verdict {
        case .hidden:
            state.sharing = .hidden
            log("meeting: the panel is hidden from this Mac's screen capture")
        case .visible:
            state.sharing = .visible
            log("meeting: this Mac's screen capture can see the panel")
        case .unknown(let why):
            state.sharing = .unknown
            log("meeting: couldn't check screen sharing: \(why)")
        }
    }

    // MARK: - Words

    /// With the meeting's AI in the cloud, its speech goes to the cloud too: the meeting AI's own provider when it
    /// transcribes (OpenAI, Sarvam), else Sarvam or OpenAI when there's a key. Claude doesn't transcribe.
    private func transcribe(_ piece: MeetingPiece) async {
        remember(piece)
        do {
            guard let whole = try await sideWords(Self.audible(piece), side: piece.speaker) else { return }
            // A stretch of the call can hold two people (the next one started without a pause): each one's part
            // gets a line of its own, so nobody's words go under someone else's name.
            let parts = piece.speaker == .them ? await voiceprints.turns(piece.samples) : [0..<piece.samples.count]
            guard parts.count > 1 else {
                let text = Self.tidy(whole.text)
                if MeetingText.isWorthKeeping(text) { await heard(piece, text, language: whole.language) }
                return
            }
            log("meeting: \(parts.count) people in one stretch: a line each")
            // Whose words are whose: by when each was said, the stretch transcribed once and whole, when the speech
            // model says when; otherwise each part is transcribed by itself.
            let texts = SpeakerTurns.texts(whole.times, cuts: parts.dropFirst().map { Double($0.lowerBound) / 16_000 },
                                           whole: whole.text)
            let before = nextID
            for (index, part) in parts.enumerated() {
                let samples = Array(piece.samples[part])
                var said = texts?[index]
                var language = whole.language
                if said == nil, let part = try await sideWords(samples, side: .them) {
                    said = part.text
                    language = part.language ?? language
                }
                let text = Self.tidy(said ?? "")
                guard MeetingText.isWorthKeeping(text) else { continue }
                await heard(MeetingPiece(speaker: .them, samples: samples,
                                         at: piece.at.addingTimeInterval(Double(part.lowerBound) / 16_000),
                                         afterChange: true, first: index == 0), text, language: language)
            }
            rejoin(before..<nextID)
        } catch {
            log("meeting: couldn't transcribe: \(error.localizedDescription)")
        }
    }

    /// What was heard, as it's written down: spaces evened out, numbers in digits.
    private static func tidy(_ text: String) -> String { MeetingNumbers.write(TextCleanup.basic(text)) }

    /// Your microphone's sound loud enough to transcribe: call apps have macOS turn it down for everyone else.
    private static func audible(_ piece: MeetingPiece) -> [Float] {
        guard piece.speaker == .you else { return piece.samples }
        let raised = AudioLevel.normalize(piece.samples, maxGainDB: 24)
        return raised.gainDB > 3 ? raised.samples : piece.samples
    }

    /// OpenAI's words for a side, each in the language it was said in. It guesses the language afresh for every
    /// stretch, and a mumbled bit of Hindi came back as Dutch or Italian: such a line is heard once more, told the
    /// language that side speaks.
    private func openAIWords(_ samples: [Float], side: MeetingLine.Speaker?) async throws -> String {
        let text = try await OpenAITranscriber.transcribe(samples, prompt: OpenAITranscriber.asSpoken)
        let settled = side.flatMap { languages[$0]?.settled }
        let others = languages.filter { $0.key != side }.compactMap(\.value.settled)
        // (Not settled yet, but the other side is: people on a call mostly share a language.)
        guard let speaks = settled ?? others.first, MeetingLanguage.strayed(text, settled: speaks, others: others) else { return text }
        let again = try? await OpenAITranscriber.transcribe(samples, language: speaks, prompt: OpenAITranscriber.asSpoken)
        guard let again, !again.isEmpty else { return text }
        log("meeting: a line heard as another language, heard again as \(MeetingLanguage.name(speaks))")
        return again
    }

    /// Dictation's speech model as meetings may use it. Never Sarvam through Murmur Cloud: meetings stay on this Mac, so
    /// with dictation on Murmur Cloud (no Sarvam key of your own) it's English on this Mac, once that's downloaded.
    private func transcriber() -> SpeechTranscriber? {
        guard let own = dictationTranscriber() else { return nil }
        guard own.model == .sarvam, !SarvamTranscriber.hasKey else { return own }
        guard ParakeetTranscriber.isDownloaded(.english) else { return nil }
        if let english = englishOnThisMac { return english }
        let english = SpeechTranscriber(model: .english)
        englishOnThisMac = english
        Task { try? await english.prepare(progress: nil) }
        return english
    }

    /// Dictation goes through Murmur Cloud (Sarvam with no key of your own), which meetings never use.
    private var dictationOnMurmurCloud: Bool { dictationTranscriber()?.model == .sarvam && !SarvamTranscriber.hasKey }

    static let notOnMurmurCloud = "Meeting notes stay on this Mac, so they don't use Murmur Cloud. Download English "
        + "(Settings › Speech) to transcribe meetings here, or add your own Sarvam key."

    /// What was said in `samples`, and when each word was (when the speech model says: Parakeet does). nil when
    /// there's no speech model to ask. `choice`: the speech to use (the meeting's own, unless Transcribe again chose).
    private func words(_ samples: [Float], using choice: Speech? = nil, side: MeetingLine.Speaker? = nil) async throws
        -> (text: String, times: [TimedWord])? {
        switch choice ?? speech {
        case .sarvam, .openai:
            let cloud = choice ?? speech
            do {
                let text = cloud == .sarvam ? try await sarvam.transcribeHeard(samples, asSpoken: true).text
                    : try await openAIWords(samples, side: side)
                return (text, [])
            } catch {
                // The cloud couldn't be reached: this Mac's model for this piece, rather than losing it.
                log("meeting: cloud speech failed (\(error.localizedDescription)); this piece on this Mac")
                guard let transcriber = transcriber(), await transcriber.isReady else { throw error }
                return try await transcriber.transcribeTimed(samples)
            }
        case .dictation:
            guard let transcriber = transcriber() else {
                if dictationOnMurmurCloud { state.problem = Self.notOnMurmurCloud }
                return nil
            }
            guard await transcriber.isReady else {
                state.problem = "The speech model isn't ready yet. It's set up under Settings › Speech."
                return nil
            }
            return try await transcriber.transcribeTimed(samples)
        }
    }

    /// The parts of one stretch are written down (`ids`: their lines): parts next to each other that turned out to
    /// be one voice are one line again, so a cut that wasn't needed leaves no trace.
    private func rejoin(_ ids: Range<Int>) {
        // A part too short to tell by voice, between two parts of one voice, is that person's too.
        for at in state.lines.indices.dropFirst().dropLast() where state.lines[at].voice == nil
            && state.lines[at].speaker == .them && ids.contains(state.lines[at].id) {
            let earlier = state.lines[at - 1], later = state.lines[at + 1]
            if ids.contains(earlier.id), ids.contains(later.id), earlier.speaker == .them, later.speaker == .them,
               let voice = earlier.voice, voice == later.voice {
                state.lines[at].voice = voice
            }
        }
        var index = 1
        while index < state.lines.count {
            let earlier = state.lines[index - 1], later = state.lines[index]
            if ids.contains(earlier.id), ids.contains(later.id), earlier.speaker == .them, later.speaker == .them,
               let voice = earlier.voice, voice == later.voice {
                state.lines[index - 1].text = earlier.text + " " + later.text
                state.lines[index - 1].seconds = later.end.timeIntervalSince(earlier.at)
                state.lines[index - 1].translation = nil
                translate(earlier.id)
                state.lines.remove(at: index)
                if index < linesAtNotes { linesAtNotes -= 1 }
                turn.removeAll { $0.id == later.id }
                if let at = turn.firstIndex(where: { $0.id == earlier.id }) { turn[at] = state.lines[index - 1] }
            } else {
                index += 1
            }
        }
        linesAtNotes = min(linesAtNotes, state.lines.count)
        state.refreshSpeakers()
    }

    /// A stretch's words are known: whose voice it was, then into the transcript; its language noted, and translated
    /// when it isn't in the meeting's language. `language`: what Sarvam heard, when Sarvam transcribed it.
    private func heard(_ piece: MeetingPiece, _ text: String, language: String? = nil) async {
        do {
            // Which of them said it: by voice; a stretch too short to tell, straight after one that wasn't, is theirs.
            var voice: Int?
            if piece.speaker == .them {
                let placed = await voiceprints.hear(piece.samples)
                if let placed {
                    stretchOfLine[nextID] = placed.index
                    voice = placed.voices[placed.index]
                    // Hearing more can change who said earlier stretches: those lines move too.
                    regrouped(placed.voices)
                }
                // (Not a part cut off where the speaker changed: whoever it is, it isn't the last one.)
                if voice == nil, let lastVoice, piece.at.timeIntervalSince(lastVoice.until) < 3,
                   !piece.afterChange || piece.first { voice = lastVoice.voice }
                let end = piece.at.addingTimeInterval(Double(piece.samples.count) / 16_000)
                if let voice { lastVoice = (voice, end) } else if piece.afterChange { lastVoice = nil }
                let heard = await voiceprints.count
                if heard != state.voices {
                    state.voices = heard
                    if heard > 1 { log("meeting: \(heard) voices on the call") }
                }
            }
            let id = nextID
            var lang = language.map(MeetingLanguage.base)
                ?? MeetingLanguage.detect(text, hint: languages[piece.speaker]?.settled)
            // Hinglish is written in English letters, which reads as any number of languages: it's Hindi or English.
            if language == nil, engine(for: piece.speaker) == .hinglish, lang != "en" { lang = lang == nil ? nil : "hi" }
            add(MeetingLine(id: id, speaker: piece.speaker, text: text, at: piece.at, voice: voice,
                            seconds: Double(piece.samples.count) / 16_000, lang: lang))
            nextID += 1
            // (A line your microphone heard of the call isn't yours: it's gone, and says nothing of your language.)
            if state.lines.contains(where: { $0.id == id }) {
                if !leftEnglish(text, side: piece.speaker) { noteLanguage(lang, side: piece.speaker) }
                translate(id)
            }
            if piece.speaker == .them { await recognise() }
        }
    }

    /// The voices were grouped again: each line follows its stretch, and a voice that's gone (it turned out to be
    /// someone already heard) hands its name on.
    private func regrouped(_ voices: [Int?]) {
        var went: [Int: [Int: Int]] = [:]   // old voice → where its lines are now
        var changed = false
        for index in state.lines.indices {
            let line = state.lines[index]
            guard let stretch = stretchOfLine[line.id], voices.indices.contains(stretch) else { continue }
            let now = voices[stretch]
            guard now != line.voice else { continue }
            if let old = line.voice, let now { went[old, default: [:]][now, default: 0] += 1 }
            state.lines[index].voice = now
            changed = true
        }
        guard changed else { return }
        let left = Set(state.lines.compactMap(\.voice))
        for (old, to) in went where !left.contains(old) {
            guard let into = to.max(by: { $0.value < $1.value })?.key else { continue }
            if let name = state.names[old] { state.names[into] = VoiceName.merge(name, state.names[into] ?? name) }
            state.names[old] = nil
            if confirmed[into] == nil, let profile = confirmed[old] { confirmed[into] = profile }
            confirmed[old] = nil
            if lastVoice?.voice == old { lastVoice?.voice = into }
        }
        state.refreshSpeakers()
    }

    /// Four times a second, while both sides are heard: how loud your microphone is with the call speaking and not,
    /// so Murmur knows whether the speakers reach it.
    private func measureEcho() {
        guard state.running, let callFeed, let micFeed, !state.micMuted else { return }
        let speaking = callFeed.speaking
        echo.add(micLevel: micFeed.level, callSpeaking: speaking)
        callSpoke.append((Date(), speaking))
        if callSpoke.count > 360 { callSpoke.removeFirst(callSpoke.count - 360) }
        if echo.speakersReach != speakersHeard {
            speakersHeard = echo.speakersReach
            log(String(format: "meeting: your microphone %@ the call's speakers (%.1f× louder while they speak)%@",
                       speakersHeard ? "hears" : "no longer hears", echo.ratio ?? 0,
                       speakersHeard ? ": your lines said over theirs get the stricter echo check" : ""))
        }
    }

    /// Whether a line of yours gets the stricter echo check: the speakers reach your microphone, and the call was
    /// speaking for more than half of it.
    private func strictEcho(_ line: MeetingLine) -> Bool {
        guard speakersHeard else { return false }
        let during = callSpoke.filter { $0.at >= line.at && $0.at <= line.end }
        guard !during.isEmpty else { return false }
        return Double(during.filter(\.speaking).count) / Double(during.count) > 0.5
    }

    /// The call made no sound while `line` was said, so it can't be the call's echo, even when it's the same words (you
    /// read their number back to them).
    private func callWasQuiet(_ line: MeetingLine) -> Bool {
        let during = callSpoke.filter { $0.at >= line.at && $0.at <= line.end }
        guard during.count >= 3 else { return false }
        return Double(during.filter(\.speaking).count) / Double(during.count) < 0.2
    }

    private func add(_ line: MeetingLine) {
        var line = line
        switch line.speaker {
        case .you:
            // On speakers, your microphone hears the call too: that isn't you speaking. It's compared with all they
            // said while it was being heard, not one of their lines: the microphone cuts elsewhere than the call.
            if callWasQuiet(line) {
                micHeard[line.id] = line.text
                break
            }
            guard let yours = MeetingText.withoutEcho(line.text, theirs: MeetingText.during(line, in: state.lines).map(\.text),
                                                      strict: strictEcho(line)) else {
                echoesLeftOut += 1
                log("meeting: your microphone picked up the call (speakers?): left out once")
                return
            }
            micHeard[line.id] = line.text
            if yours != line.text {
                log("meeting: your microphone picked up the call under your words: their part left out")
                line.text = yours
            }
        case .them:
            break
        }
        // Lines stay in the order they were said: a long stretch finishes after shorter ones that began later.
        let index = state.lines.lastIndex(where: { $0.at <= line.at }).map { $0 + 1 } ?? 0
        state.lines.insert(line, at: index)
        linesAtNotes = min(linesAtNotes, index)
        if line.speaker == .them {
            // What your microphone heard of this, written down before their line was, goes now.
            for yours in state.lines where yours.speaker == .you && yours.end >= line.at.addingTimeInterval(-MeetingText.echoSlack)
                && yours.at <= line.end.addingTimeInterval(MeetingText.echoSlack) && !callWasQuiet(yours) {
                let rest = MeetingText.withoutEcho(micHeard[yours.id] ?? yours.text,
                                                   theirs: MeetingText.during(yours, in: state.lines).map(\.text),
                                                   strict: strictEcho(yours))
                guard rest != yours.text, let at = state.lines.firstIndex(where: { $0.id == yours.id }) else { continue }
                if let rest {
                    state.lines[at].text = rest
                } else {
                    state.lines.remove(at: at)
                    echoesLeftOut += 1
                    if at < linesAtNotes { linesAtNotes -= 1 }
                }
            }
        }
        lastWords = Date()
        state.endingIn = nil
        state.refreshSpeakers()
        if line.speaker == .them { joinTurn(line) }
        if state.lines.count - linesAtNames >= 20 { guessNames() }
        writeNotesIfDue()
    }

    // MARK: - Who's speaking

    /// Asks the meeting's AI for the names in what's said, when some voice has no name of yours or the library's;
    /// `force` at the end of the meeting. A voice is named only when it says its own name on its own line
    /// (`MeetingNameGuess.read`); the other names heard are offered when you name someone.
    @discardableResult
    private func guessNames(force: Bool = false) -> Task<Void, Never>? {
        guard namesTask == nil, let router = router(),
              let content = MeetingNameGuess.content(state.lines, numbers: state.numbers, names: state.names,
                                                     start: state.started, roster: roster) else { return nil }
        // An answer being written goes first (a model on this Mac does one thing at a time); names can wait.
        guard force || (state.lines.count - linesAtNames >= 20 && answerTask == nil) else { return nil }
        linesAtNames = state.lines.count
        let lines = state.lines, numbers = state.numbers, start = state.started
        let task = Task { [weak self] in
            defer { self?.namesTask = nil }
            let reply: String
            do {
                reply = ModelOutput.answer(try await Self.collect(router.write(
                    system: MeetingNameGuess.instruction + "\n\n" + content, prompt: "Reply with the JSON only.",
                    maxTokens: 400, thorough: false)))
            } catch {
                self?.log("meeting: speaker names: \(error.localizedDescription)")
                return
            }
            guard let self else { return }
            let (found, refuted) = MeetingNameGuess.read(reply, lines: lines, numbers: numbers, start: start)
            // Earlier conversation names that no longer hold go, as do names given without evidence.
            for (voice, name) in state.names where name.source == .conversation {
                if refuted[voice] == name.name || !MeetingNameGuess.holds(name, voice: voice, in: state.lines, start: start) {
                    state.names[voice] = nil
                }
            }
            for (voice, name) in found { setName(voice, name) }
            let people = MeetingNameGuess.people(reply)
            if !people.isEmpty, people != state.people { state.people = people }
            log("meeting: speaker names: \(found.count) said their own name, \(refuted.count) not kept, "
                + "\(people.count) names heard")
        }
        namesTask = task
        return task
    }

    /// Gives a voice a name unless it already has one from a higher source (you, then the library, the window, the
    /// conversation).
    private func setName(_ voice: Int, _ name: VoiceName) {
        let merged = VoiceName.merge(state.names[voice], name)
        guard merged != state.names[voice] else { return }
        state.names[voice] = merged
        state.refreshSpeakers()
    }

    /// Compares the call's voices with the ones you asked Murmur to remember, from everything heard of each so far
    /// and all together (one saved person is one voice): a clear match names the voice, a likely one is offered
    /// ("possibly Priya"). Done again as more is heard, so a name can arrive, or change, during the meeting; a name
    /// you gave is never touched.
    private func recognise() async {
        let profiles = VoiceLibrary.shared.profiles
        guard !profiles.isEmpty else { return }
        var prints = await voiceprints.prints()
        // Voices you named, and saved people you confirmed for a voice, are settled.
        for (voice, name) in state.names where name.source == .user { prints[voice] = nil }
        let settled = Set(confirmed.values)
        let matches = VoiceMatching.assign(prints, in: profiles.filter { !settled.contains($0.id) }, declined: declined)
        var found = confirmed
        for (voice, name) in state.names where name.source == .library && matches[voice]?.sure != true {
            state.names[voice] = nil
        }
        var offers: [Int: VoiceMatching.Match] = [:]
        for (voice, match) in matches {
            if match.sure {
                found[voice] = match.profile
                let name = VoiceName(name: match.name, source: .library,
                                     evidence: "\(Int((match.score * 100).rounded())) % like the voice you saved")
                if state.names[voice] != name {
                    if state.names[voice]?.name != match.name { log("meeting: a remembered voice is on the call") }
                    setName(voice, name)
                }
            } else {
                offers[voice] = match
            }
        }
        if state.suggestions != offers { state.suggestions = offers }
        state.profiles = found
        state.refreshSpeakers()
    }

    /// The meeting has ended: each remembered voice that was on the call learns from it.
    private func learnRememberedVoices() async {
        for (voice, profile) in state.profiles {
            let samples = await voiceprints.samples(voice)
            guard let print = VoiceMatching.enroll(samples) else { continue }
            VoiceLibrary.shared.learn(profile, print: print, samples: samples.count)
        }
    }

    /// You named a voice (an empty name: "Not them", it shows as Speaker N).
    func rename(_ voice: Int, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        state.names[voice] = VoiceName(name: name, source: .user)
        state.suggestions[voice] = nil
        state.refreshSpeakers()
        log("meeting: you named a voice")
    }

    /// You said two voices are one person: `from`'s lines become `into`'s.
    func merge(_ from: Int, into: Int) {
        guard from != into else { return }
        joined(from, into: into)
        Task { [weak self, voiceprints] in
            await voiceprints.merge(from, into: into)
            await self?.recognise()
        }
        log("meeting: you merged two voices")
    }

    /// Two voices are one (you said so, or their voiceprints came together): `from`'s lines, name and saved-voice
    /// match become `into`'s.
    private func joined(_ from: Int, into: Int) {
        for index in state.lines.indices where state.lines[index].voice == from { state.lines[index].voice = into }
        if let name = state.names[from] { state.names[into] = VoiceName.merge(name, state.names[into] ?? name) }
        state.names[from] = nil
        state.suggestions[from] = nil
        if confirmed[into] == nil, let profile = confirmed[from] { confirmed[into] = profile }
        confirmed[from] = nil
        if state.profiles[into] == nil, let profile = state.profiles[from] { state.profiles[into] = profile }
        state.profiles[from] = nil
        if lastVoice?.voice == from { lastVoice?.voice = into }
        state.refreshSpeakers()
    }

    /// Yes or no to "possibly Priya".
    func answerSuggestion(_ voice: Int, yes: Bool) {
        guard let match = state.suggestions.removeValue(forKey: voice) else { return }
        guard yes else {
            declined.insert("\(voice) \(match.profile)")
            return
        }
        confirmed[voice] = match.profile
        state.profiles[voice] = match.profile
        setName(voice, VoiceName(name: match.name, source: .user))
    }

    /// Why a voice can't be remembered yet, or nil when it can.
    func cantRemember(_ voice: Int) async -> String? {
        guard let name = state.names[voice]?.name, !name.isEmpty else { return "Name this person first." }
        let stretches = await voiceprints.samples(voice)
        if VoiceMatching.enroll(stretches) == nil {
            return "Murmur needs to hear a bit more of them: at least 3 sentences, about 6 seconds."
        }
        return nil
    }

    /// Remembers a named voice, so later meetings recognise it. Returns what to tell you.
    func remember(_ voice: Int) async -> String {
        if let why = await cantRemember(voice) { return why }
        guard let name = state.names[voice]?.name else { return "Name this person first." }
        let stretches = await voiceprints.samples(voice)
        guard let print = VoiceMatching.enroll(stretches),
              let profile = VoiceLibrary.shared.remember(name: name, print: print, samples: stretches.count) else {
            return "Couldn't remember this voice."
        }
        confirmed[voice] = profile.id
        state.profiles[voice] = profile.id
        state.names[voice] = VoiceName(name: name, source: .user)
        state.refreshSpeakers()
        log("meeting: a voice was remembered")
        return "Murmur will recognise \(name) in your next meetings."
    }

    // MARK: - Turn-taking

    private func joinTurn(_ line: MeetingLine) {
        // Still talking during the answer, or carrying on within three seconds of it: the answer was early, so it's
        // written again for the whole turn.
        let continuing = !answeredTurn.isEmpty && state.autoAnswer
            && (answerTask != nil || answeredAt.map { line.at.timeIntervalSince($0) < 3 } ?? false)
        if continuing, turn.isEmpty {
            answerTask?.cancel()
            answerTask = nil
            turn = answeredTurn
            state.replaceNext = true
            log("meeting: they carried on; answering again")
        }
        turn.append(line)
        // With auto answer off, the turn is only what Answer now would answer: their last few lines.
        if !state.autoAnswer, turn.count > 4 { turn.removeFirst(turn.count - 4) }
        turnChanged = Date()
        turnRevision += 1
    }

    /// Four times a second: the level meters, and whether a turn is ready to answer.
    ///
    /// Once they've paused: a last line that plainly asks something is answered at once. Otherwise a cloud AI
    /// decides from the conversation whether they asked the user something ("answer"), are still asking ("wait"), or
    /// said nothing for the user to answer ("no"), so questions without a question mark or in an unusual shape
    /// ("I'd love to hear how you handled the outage") are answered too. With a model on this Mac, a pause decides.
    private static let notHeard = "Murmur isn't getting any sound from your microphone"

    /// Your microphone gives nothing at all for 20 seconds: said while the meeting can still be saved, and taken back
    /// once it's heard.
    private func checkMicrophone() {
        guard state.running, let mic, !state.micMuted else { return }
        let told = state.problem?.hasPrefix(Self.notHeard) == true
        if mic.silentFor > 20 {
            guard !told, state.problem == nil else { return }
            state.problem = Self.notHeard + " (\(micName)), so your side isn't in the notes. Check it isn't muted, and that "
                + "it's the one you're using (Settings › Speech › Microphone)."
            log("meeting: nothing from your microphone for 20 s (\(mic.summary))")
        } else if told {
            state.problem = nil
            log("meeting: your microphone is heard again")
        }
    }

    private func tick() {
        state.setLevels(call: callFeed?.level ?? 0, mic: micFeed?.level ?? 0)
        checkMicrophone()
        measureEcho()
        endIfSilent()
        if state.running, Date().timeIntervalSince(recordKept) >= 60, !state.lines.isEmpty {
            recordKept = Date()
            saveRecord(final: false)
        }
        guard state.autoAnswer, !turn.isEmpty, answerTask == nil, !checking else { return }
        let quiet = Date().timeIntervalSince(turnChanged)
        // Wait for them to stop (a call that never goes quiet, like background noise, doesn't hold it up for long).
        if callFeed?.speaking == true, quiet < 4 { return }
        // Their line arrives once they've paused (0.6 s) and it's been transcribed: a further 0.6 s of quiet.
        guard quiet >= 0.6 else { return }
        let text = turn.map(\.text).joined(separator: " ")
        let asks = turn.contains { MeetingText.isQuestion($0.text) } || MeetingText.isQuestion(text)
        if let last = turn.last, MeetingText.isQuestion(last.text) {
            fire(turn, replace: state.consumeReplace())
            return
        }
        guard let router = router() else { return }
        if router is OllamaRouter {
            if asks, quiet >= 1.5 {
                fire(turn, replace: state.consumeReplace())
            } else if quiet >= 8 {
                log("meeting: not answering (no question heard): \"\(text.prefix(80))\"")
                turn = []
            }
            return
        }
        if checkedRevision == turnRevision {
            if lastVerdict == "wait", quiet >= 3 { fire(turn, replace: state.consumeReplace()) }
            if lastVerdict == "no", quiet >= 8 { turn = [] }
            return
        }
        // Too little to be a question ("Okay.", "Right, yes."): wait for more, then let it go.
        guard asks || MeetingText.substantiveWords(turn) >= 4 else {
            if quiet >= 8 { turn = [] }
            return
        }
        checking = true
        checkedRevision = turnRevision
        lastVerdict = nil
        let revision = turnRevision
        let user = "Conversation so far (newest last):\n\(MeetingText.transcript(state.lines, limit: 4_000, label: state.label))\n\n"
            + "What the other side said since the last answer: \"\(text)\""
        Task { [weak self] in
            let verdict = await router.choose(system: Self.decideSystem, user: user, field: "decision",
                                              options: ["answer", "wait", "no"], timeout: 3)
            guard let self else { return }
            checking = false
            guard revision == turnRevision, !turn.isEmpty, answerTask == nil else { return }
            lastVerdict = verdict
            switch verdict {
            case "answer":
                fire(turn, replace: state.consumeReplace())
            case "wait":
                log("meeting: they're still asking")
            case "no":
                log("meeting: nothing to answer: \"\(text.prefix(80))\"")
            default:
                // No verdict (the check failed or timed out): answer what looks like a question.
                if asks { fire(turn, replace: state.consumeReplace()) }
            }
        }
    }

    /// A meeting you started yourself (a call in a browser, the room) ends after `silentMinutes` with no words from
    /// anyone, after a 30 s countdown in the panel; words, not sound, keep it going, so hold music doesn't. A meeting
    /// Murmur started because a meeting app turned on its microphone ends when that app lets go instead.
    private func endIfSilent() {
        guard state.running, !automatic, Self.silentMinutes > 0 else { return }
        let left = Int((Double(Self.silentMinutes) * 60 + 30 - Date().timeIntervalSince(lastWords)).rounded(.up))
        if left > 30 {
            if state.endingIn != nil { state.endingIn = nil }
            return
        }
        if left <= 0 {
            log("meeting: nobody spoke for \(Self.silentMinutes) minutes; ended")
            stop()
            return
        }
        if state.endingIn != left { state.endingIn = left }
    }

    /// Keep going: the silence countdown starts again.
    func keepGoing() {
        lastWords = Date()
        state.endingIn = nil
    }

    static let silentMinutesKey = "meeting.silentMinutes"
    /// Minutes without words before a meeting you started yourself ends (0: never). 10 unless set.
    public static var silentMinutes: Int {
        get { UserDefaults.standard.object(forKey: silentMinutesKey) as? Int ?? 10 }
        set { UserDefaults.standard.set(newValue, forKey: silentMinutesKey) }
    }

    /// Writes an answer for `lines` into the panel (a new one, or over the last when they carried on).
    /// `screen`: look at the meeting's screen too (also when the question is about it: "this chart", "the slide").
    private func fire(_ lines: [MeetingLine], replace: Bool, screen: Bool = false) {
        let asked = lines.map(\.text).joined(separator: " ")
        if !lines.isEmpty {
            log(String(format: "meeting: answering %.1f s after their last line came in", Date().timeIntervalSince(turnChanged)))
        }
        answeredTurn = lines
        answeredAt = nil
        turn = []
        respond(.answer, question: asked.isEmpty ? "What's on the screen?" : asked,
                request: asked.isEmpty
                    ? "Nobody has asked anything yet: say what's being shown on the meeting's screen and what the user "
                        + "could say about it."
                    : "What the other side just asked: \"\(asked)\"",
                screen: screen || MeetingText.refersToScreen(asked), replace: replace)
    }

    /// A streamed reply, whole.
    private static func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> String {
        var text = ""
        for try await piece in stream { text += piece }
        return text
    }

    // MARK: - Follow-up email

    /// Drafts a follow-up email from the notes (after the meeting): thanks, what was decided, who does what, the next
    /// step. Shown under Notes, and added to the saved notes file.
    func draftEmail() {
        guard let router = router(), !state.draftingEmail, !(state.notesText.isEmpty && state.lines.isEmpty) else { return }
        state.draftingEmail = true
        log("meeting: drafting a follow-up email")
        var prompt = contextText.isEmpty ? "" : "\(contextText)\n\n"
        let notes = state.currentNotesText
        prompt += notes.isEmpty
            ? "The meeting (newest last):\n\(MeetingText.transcript(state.lines.filter { MeetingText.isSubstantive($0.text) }, label: state.label))"
            : "The meeting's notes:\n\(notes)"
        Task { [weak self] in
            guard let self else { return }
            defer { state.draftingEmail = false }
            do {
                let reply = ModelOutput.answer(try await Self.collect(router.write(system: Self.emailSystem,
                                                                                   prompt: prompt, maxTokens: 1_500,
                                                                                   thorough: true)))
                let email = MeetingText.email(reply)
                state.email = MeetingEmail(subject: email.subject, body: email.body)
                // Kept with the meeting, and in its exports.
                if state.saved != nil {
                    MeetingStore.shared.update(MeetingRecord.id(for: state.started)) {
                        $0.email = MeetingRecord.Email(subject: email.subject, body: email.body)
                    }
                }
            } catch {
                state.problem = "Couldn't draft the email: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Quick actions (the panel's buttons and the Ask box)

    /// What to say next, from where the conversation is now (no question needed).
    func whatToSay() {
        log("meeting: what should I say")
        respond(.sayNext, question: "What should I say?",
                request: "Nobody asked the user anything directly. From where the conversation is now, suggest what the "
                    + "user could say next to move it forward or add something useful.", screen: false, replace: false)
    }

    /// Sharp questions the user could ask now.
    func followUpQuestions() {
        log("meeting: follow-up questions")
        respond(.followUps, question: "Follow-up questions",
                request: "Suggest questions the user could ask now.", screen: false, replace: false)
    }

    /// The meeting so far, for when you lost the thread.
    func recap() {
        log("meeting: recap")
        respond(.recap, question: "Recap so far", request: "Recap the meeting so far.", screen: false, replace: false,
                transcriptLimit: 20_000)
    }

    /// A question you type: asked privately, answered with the meeting (and its screen, when it's about it).
    func ask(_ text: String) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        log("meeting: asked")
        respond(.asked, question: question,
                request: "The user asks you privately (they didn't say this in the meeting): \"\(question)\"",
                screen: MeetingText.refersToScreen(question), replace: false)
    }

    /// Writes a reply of `kind` into the panel: the meeting's context and conversation, the request, and (with
    /// `screen`) a picture or the text of the meeting's screen.
    private func respond(_ kind: MeetingAnswer.Kind, question: String, request: String, screen looks: Bool,
                         replace: Bool, transcriptLimit: Int = 12_000) {
        guard let router = router() else { return }
        answerTask?.cancel()
        let index = replace ? state.restartLastAnswer(question: question)
            : state.beginAnswer(question: question, kind: kind)
        // All of the meeting's context and documents, and a long stretch of the conversation: complete, precise
        // answers first.
        var base = contextText.isEmpty ? "" : "\(contextText)\n\n"
        if let glossary = state.structured?.glossary, !glossary.isEmpty {
            base += "Names and terms from this meeting: \(glossary)\n\n"
        }
        if let yours = yourLanguage {
            base += "Write the answer in \(MeetingLanguage.name(yours)), the language the user speaks, whatever language "
                + "the others speak.\n\n"
        }
        base += "Conversation so far (newest last):\n\(MeetingText.transcript(state.lines, limit: transcriptLimit, label: state.label))\n\n"
        base += request
        let system = kind.system
        let bundle = appBundle
        let opening = base
        answerTask = Task { [weak self] in
            guard let self else { return }
            var prompt = opening
            var image: Data?
            if looks {
                state.markScreen(index, looking: true)
                if let picture = await MeetingScreen.capture(bundle: bundle) {
                    if router.looksAtImages {
                        image = picture.jpeg
                        prompt += "\n\nA picture of the meeting's screen is attached (\(picture.title)): what's being "
                            + "shown or shared now. Use it when the question is about what's on it."
                        log("meeting: looked at the screen (a picture, to \(router.name))")
                    } else if let text = ScreenControl.recognise(picture.image) {
                        prompt += "\n\nText read from the meeting's screen (\(picture.title)), top to bottom; charts and "
                            + "pictures aren't described, only their words and numbers:\n\(text.prefix(6_000))"
                        log("meeting: looked at the screen (its text, read on this Mac)")
                    }
                } else {
                    state.problem = "Couldn't see the meeting's screen. Allow Murmur under System Settings › Privacy & "
                        + "Security › Screen & System Audio Recording."
                    log("meeting: couldn't capture the screen")
                }
                guard !Task.isCancelled else { return }
                state.markScreen(index, looking: false)
            }
            await write(router: router, system: system, prompt: prompt, image: image, into: index)
            guard !Task.isCancelled else { return }
            if kind == .answer { answeredAt = Date() }
            answerTask = nil
            writeNotesIfDue()
        }
    }

    /// Streams the model's answer into answer `index`.
    private func write(router: Router, system: String, prompt: String, image: Data? = nil, into index: Int) async {
        var text = ""
        let started = Date()
        var first: TimeInterval?
        do {
            for try await piece in router.write(system: system, prompt: prompt, image: image, maxTokens: 3_000,
                                                thorough: true) {
                if Task.isCancelled { return }
                if first == nil {
                    first = Date().timeIntervalSince(started)
                }
                text += piece
                state.updateAnswer(index, text: text)
            }
            state.updateAnswer(index, text: ModelOutput.answer(text), done: true)
            announce(index)
            log(String(format: "meeting: answered (%@): first words in %.1f s, done in %.1f s, %d characters of prompt",
                       router.name, first ?? 0, Date().timeIntervalSince(started), prompt.count))
        } catch {
            guard !Task.isCancelled else { return }
            state.updateAnswer(index, text: text, done: true)
            state.problem = "Couldn't draft an answer: \(error.localizedDescription)"
            log("meeting: answer failed: \(error.localizedDescription)")
        }
    }

    /// VoiceOver reads a finished answer out (when it's running); a hidden panel's pill lights up.
    private func announce(_ index: Int) {
        guard state.answers.indices.contains(index) else { return }
        if state.collapsed { state.unread = true }
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        let say = state.answers[index].spoken.spokenText
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "Answer ready. \(say)",
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: - Speaking translated into the call (Phase 5)

    /// Interpreting on or off: on, BlackHole becomes the Mac's microphone (the call hears only what Murmur says for
    /// you) and the talk key is watched; off, the real microphone is back.
    func setInterpreting(_ on: Bool) {
        if on {
            guard VirtualMic.isInstalled else {
                state.problem = "Speaking in their language needs BlackHole, a free virtual microphone: set it up under Context."
                return
            }
            guard VirtualMic.becomeDefault() else {
                state.problem = "Murmur couldn't make BlackHole the Mac's microphone."
                return
            }
            let interpreter = MeetingInterpreter(pressed: { [weak self] in self?.pressed() },
                                                 released: { [weak self] cancelled in self?.released(cancelled: cancelled) })
            interpreter.start()
            self.interpreter = interpreter
            state.interpreting = true
            state.interpretStatus = "Hold \(MeetingInterpreter.key.display) and speak"
            log("interpreter: on (BlackHole is the Mac's microphone; talk key \(MeetingInterpreter.key.display))")
        } else {
            interpreter?.stop()
            interpreter = nil
            voiceOut.stop()
            VirtualMic.restoreDefault()
            state.interpreting = false
            state.interpretStatus = nil
            log("interpreter: off (the real microphone is back)")
        }
    }

    /// Sets up BlackHole (download, check, install).
    func installVirtualMic() {
        state.virtualMicStep = "Starting…"
        Task { @MainActor [weak self] in
            do {
                try await VirtualMic.install { self?.state.virtualMicStep = $0 }
                self?.state.virtualMicStep = nil
                self?.log("interpreter: BlackHole installed")
            } catch {
                self?.state.virtualMicStep = nil
                self?.state.problem = error.localizedDescription
                self?.log("interpreter: \(error.localizedDescription)")
            }
        }
    }

    struct CallApp: Hashable {
        let name: String
        /// Whether it hears BlackHole (nil: can't tell).
        let onBlackHole: Bool?
    }

    /// The meeting app with the microphone on, and whether it hears BlackHole (an app set to "Default" does).
    var callApps: [CallApp] {
        guard let app = MicUsers.meeting() else { return [] }
        // Core Audio says an app has a microphone on, not which: one on "Default" hears BlackHole while it's the default.
        return [CallApp(name: app.name, onBlackHole: AudioDevices.defaultInput().map(VirtualMic.isBlackHole))]
    }

    private func pressed() {
        guard state.running else { return }
        // Pressed while they were talking: dropped (they'd be talked over by a voice they didn't wait for).
        pressDropped = callFeed?.speaking ?? false
        pressedAt = Date()
        // Your press is the translation's, not a line of yours in their language.
        micFeed?.muted = true
        press.begin(rate: micRate)
        state.interpretStatus = pressDropped ? "They're talking: wait for them to finish" : "Listening…"
    }

    private func released(cancelled: Bool) {
        let samples = press.end()
        micFeed?.muted = state.micMuted
        guard let pressedAt else { return }
        self.pressedAt = nil
        let releasedAt = Date()
        if cancelled {
            state.interpretStatus = "Not sent (another key was pressed)"
            return
        }
        if pressDropped {
            state.interpretStatus = "Not sent: they were talking when you pressed"
            log("interpreter: a press while they were talking: dropped")
            return
        }
        let test = testingSound
        testingSound = false
        Task { [weak self] in await self?.interpret(samples, pressedAt: pressedAt, releasedAt: releasedAt, test: test) }
    }

    /// The sound test: the next press goes through as usual while Murmur records what BlackHole hands the call.
    func testSound() {
        guard state.interpreting else { return }
        testingSound = true
        state.soundTest = "Hold \(MeetingInterpreter.key.display) and say a sentence."
    }

    /// One press, through: transcribed, translated into their language, spoken into BlackHole, and into the
    /// transcript as "You (interpreted)" with both texts.
    func interpret(_ samples: [Float], pressedAt: Date, releasedAt: Date, test: Bool = false, into: String? = nil) async {
        guard samples.count >= 8_000 else {
            state.interpretStatus = "Too short: hold the key while you speak"
            return
        }
        state.interpretStatus = "Translating…"
        var times: [String] = []
        var mark = Date()
        func lap(_ what: String) {
            times.append(String(format: "%@ %.1f s", what, Date().timeIntervalSince(mark)))
            mark = Date()
        }
        guard let heard = try? await sideWords(samples, side: .you) else {
            state.interpretStatus = "Not sent: couldn't make out what you said"
            return
        }
        let text = TextCleanup.basic(heard.text)
        guard MeetingText.isWorthKeeping(text) else {
            state.interpretStatus = "Not sent: couldn't make out what you said"
            return
        }
        lap("transcribed")
        let from = heard.language.map(MeetingLanguage.base) ?? MeetingLanguage.detect(text, hint: yourLanguage) ?? yourLanguage
        guard let target = into ?? interpretInto else {
            state.interpretStatus = "Not sent: Murmur hasn't heard which language they speak yet"
            return
        }
        guard from.map({ MeetingLanguage.base($0) != target }) ?? true else {
            state.interpretStatus = "Not sent: you spoke \(MeetingLanguage.name(target)) already"
            return
        }
        // Text that wasn't translated is never spoken.
        guard let translation = await translator.translate(text, from: from, to: target, terms: state.structured?.glossary ?? "",
                                                           live: true) else {
            state.interpretStatus = "Not sent: it couldn't be translated"
            log("interpreter: not translated: nothing sent")
            return
        }
        lap("translated by \(translation.by)")
        let voice: (samples: [Float], by: String)
        do {
            voice = try await InterpreterVoice.speak(translation.text, language: target)
        } catch {
            state.interpretStatus = "Not sent: \(error.localizedDescription)"
            return
        }
        lap("voiced by \(voice.by)")
        let listening = test ? LiveMicrophone() : nil
        let heardByCall = PressRecorder()
        if let listening, let blackhole = VirtualMic.device {
            try? listening.start(blackhole) { rate in
                heardByCall.begin(rate: rate)
                return { heardByCall.add($0) }
            }
        }
        let started = Date()
        do {
            try await voiceOut.play(voice.samples)
        } catch {
            listening?.stop()
            state.interpretStatus = "Not sent: \(error.localizedDescription)"
            return
        }
        let delay = started.timeIntervalSince(releasedAt)
        let line = MeetingLine(id: nextID, speaker: .you, text: text, at: pressedAt,
                               seconds: Double(samples.count) / 16_000, lang: from, translation: translation.text,
                               interpreted: true)
        nextID += 1
        let index = state.lines.lastIndex(where: { $0.at <= line.at }).map { $0 + 1 } ?? 0
        state.lines.insert(line, at: index)
        state.interpretStatus = String(format: "Sent in %@, %.1f s after you let go", MeetingLanguage.name(target), delay)
        log(String(format: "interpreter: sent in %@ (%@; first sound %.1f s after release)", MeetingLanguage.name(target),
                   times.joined(separator: ", "), delay))
        if let listening {
            try? await Task.sleep(nanoseconds: 400_000_000)
            listening.stop()
            await judgeSound(heardByCall.end(), sent: translation.text, language: target, recordingStarted: started,
                             releasedAt: releasedAt)
        }
    }

    /// The language a press is spoken in: the one chosen, else the one they were last heard speaking.
    var interpretInto: String? {
        state.interpretInto.isEmpty ? languages[.them]?.settled : state.interpretInto
    }

    /// The sound test's report: what the call received played back, transcribed and compared with what was sent; how
    /// long after you let go it started; silence or clipping.
    private func judgeSound(_ recording: [Float], sent: String, language: String, recordingStarted: Date,
                            releasedAt: Date) async {
        let first = InterpreterPlan.firstSound(recording)
        let delay = first.map { recordingStarted.timeIntervalSince(releasedAt) + Double($0) / 16_000 }
        var share = 0.0
        if first != nil, let heard = try? await sideWords(recording, side: .them) {
            share = InterpreterPlan.heard(heard.text, sent: sent)
            log("interpreter: sound test: the call heard “\(heard.text)”")
        }
        let verdict = InterpreterPlan.verdict(heardShare: share, delay: delay, clipped: InterpreterPlan.clips(recording))
        state.soundTest = verdict
        log("interpreter: sound test: \(verdict)")
        lastSoundTest = recording
        lastSoundShare = first == nil ? 0 : share
    }

    /// How much of what was sent the last sound test heard.
    private(set) var lastSoundShare = 0.0

    /// What the call received in the last sound test, to play back.
    private(set) var lastSoundTest: [Float] = []

    func playSoundTest() {
        guard !lastSoundTest.isEmpty else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-sound-test.wav")
        try? WAV.write(lastSoundTest, sampleRate: 16_000, to: url)
        soundTestPlayer = try? AVAudioPlayer(contentsOf: url)
        soundTestPlayer?.play()
    }

    private var soundTestPlayer: AVAudioPlayer?

    // MARK: - Languages (Phase 4)

    private func resetLanguages() {
        languages = [:]
        engines = [:]
        notEnglish = [:]
        recent = [:]
        translated = [:]
        translating = [:]
        translatedBy = [:]
        translator.reset()
        state.languages = [:]
        state.subtitle = nil
    }

    /// The language you speak: as your lines settle it, else the one you chose to translate into.
    var yourLanguage: String? {
        languages[.you]?.settled ?? (state.translateTo.isEmpty || state.translateTo == "off" ? nil : state.translateTo)
    }

    /// The language lines are translated into: the one chosen for meetings, else the one you speak, else this Mac's;
    /// nil when translating is off.
    var translationTarget: String? {
        switch state.translateTo {
        case "off": return nil
        case "": return languages[.you]?.settled ?? Self.systemLanguage
        default: return state.translateTo
        }
    }

    /// The language the notes are written in: the one chosen, else the one lines are translated into.
    var notesLanguage: String {
        if let notesLanguageOverride { return notesLanguageOverride }
        return state.notesLanguage.isEmpty ? (translationTarget ?? yourLanguage ?? Self.systemLanguage) : state.notesLanguage
    }

    static var systemLanguage: String { MeetingLanguage.base(Locale.preferredLanguages.first ?? "en") }

    private var notesLanguageNote: String {
        "\n\nWrite the notes in \(MeetingLanguage.name(notesLanguage)), whatever language was spoken; keep names, "
            + "numbers and terms as they were said."
    }

    /// A stretch kept for half a minute, in case its side's language needs another model.
    private func remember(_ piece: MeetingPiece) {
        var pieces = recent[piece.speaker] ?? []
        pieces.append(piece)
        let latest = pieces.map(\.at).max() ?? piece.at
        pieces.removeAll { $0.at.addingTimeInterval(Double($0.samples.count) / 16_000) < latest.addingTimeInterval(-35) }
        recent[piece.speaker] = pieces
    }

    /// Who transcribes a side now: the model it was switched to, else the meeting's speech.
    private func engine(for side: MeetingLine.Speaker) -> MeetingLanguage.Engine? {
        if let engine = engines[side] { return engine }
        switch speech {
        case .sarvam: return .sarvam
        case .openai: return .openai
        case .dictation:
            switch transcriber()?.model {
            case .english: return .english
            case .multilingual: return .otherLanguages
            case .hinglishApex: return .hinglish
            case .sarvam: return .sarvam
            case nil: return nil
            }
        }
    }

    private var available: MeetingLanguage.Available {
        MeetingLanguage.Available(sarvam: SarvamTranscriber.hasKey, openai: Speech.openai.hasKey,
                                  multilingual: SpeechModel.multilingual.isOnThisMac,
                                  hinglish: SpeechModel.hinglishApex.isOnThisMac)
    }

    /// What a side said, by whoever transcribes that side now, with the language when Sarvam says.
    private func sideWords(_ samples: [Float], side: MeetingLine.Speaker) async throws
        -> (text: String, times: [TimedWord], language: String?)? {
        if let engine = engines[side] {
            do {
                return try await words(samples, engine: engine, side: side)
            } catch {
                log("meeting: \(engine.display) couldn't transcribe (\(error.localizedDescription)): the meeting's own speech for this piece")
            }
        }
        // Sarvam (the meeting's speech, or the dictation model's) says which language it heard.
        if speech == .sarvam || (speech == .dictation && transcriber()?.model == .sarvam) {
            do {
                let heard = try await sarvam.transcribeHeard(samples, asSpoken: true)
                return (heard.text, [], heard.language)
            } catch {
                // The cloud couldn't be reached: as before (this Mac's model for this piece), rather than losing it.
                log("meeting: Sarvam failed (\(error.localizedDescription)); this piece as usual")
                if speech == .sarvam {
                    guard let transcriber = transcriber(), await transcriber.isReady else { throw error }
                    let heard = try await transcriber.transcribeTimed(samples)
                    return (heard.text, heard.times, nil)
                }
            }
        }
        guard let whole = try await words(samples, side: side) else { return nil }
        return (whole.text, whole.times, nil)
    }

    private func words(_ samples: [Float], engine: MeetingLanguage.Engine, side: MeetingLine.Speaker) async throws
        -> (text: String, times: [TimedWord], language: String?) {
        switch engine {
        case .sarvam:
            let heard = try await sarvam.transcribeHeard(samples, asSpoken: true)
            return (heard.text, [], heard.language)
        case .openai:
            return (try await openAIWords(samples, side: side), [], nil)
        case .english, .otherLanguages, .hinglish:
            let heard = try await model(engine).transcribeTimed(samples)
            return (heard.text, heard.times, nil)
        }
    }

    /// One of this Mac's speech models: the dictation one when it's the one wanted, else loaded once.
    private func model(_ engine: MeetingLanguage.Engine) async throws -> SpeechTranscriber {
        let wanted: SpeechModel = engine == .english ? .english : engine == .hinglish ? .hinglishApex : .multilingual
        if let own = transcriber(), own.model == wanted { return own }
        if let loaded = models[engine] { return loaded }
        let loaded = SpeechTranscriber(model: wanted)
        try await loaded.prepare()
        models[engine] = loaded
        return loaded
    }

    /// A line's language counts toward its side's: once settled (or switched), a side whose model doesn't write that
    /// language down goes to one that does, and its last half minute is transcribed again; lines not yet translated
    /// are, now that their language is known.
    private func noteLanguage(_ language: String?, side: MeetingLine.Speaker) {
        var tracker = languages[side] ?? MeetingLanguage.Tracker()
        let change = tracker.observe(language)
        languages[side] = tracker
        guard let change else { return }
        let who = side == .you ? "you" : "they"
        let now: String
        switch change {
        case .settled(let language):
            now = language
            log("meeting: \(who) speak \(MeetingLanguage.name(language))")
        case .switched(let from, let to):
            now = to
            log("meeting: \(who) went from \(MeetingLanguage.name(from)) to \(MeetingLanguage.name(to))")
        }
        state.languages[side == .you ? "you" : "them"] = now
        if let current = engine(for: side), let better = MeetingLanguage.engine(for: now, current: current, available: available) {
            engines[side] = better
            log("meeting: \(side == .you ? "your" : "their") side now transcribed by \(better.display) "
                + "(\(current.display) doesn't write \(MeetingLanguage.name(now))); the last half minute again")
            let pieces = recent[side] ?? []
            Task { [weak self] in await self?.transcribeAgain(pieces, side: side, language: now) }
        }
        // Your language decides what theirs is translated into (unless one was chosen): all of it, again.
        for line in state.lines where line.speaker == side || (side == .you && state.translateTo.isEmpty) {
            translate(line.id)
        }
    }

    /// An English-only model given another language writes nonsense in English letters, which settles as no language, or
    /// the wrong one. Two such lines in a row and the side goes to a model that takes any language, by itself, and its
    /// last half minute is heard again. True when it did.
    private func leftEnglish(_ text: String, side: MeetingLine.Speaker) -> Bool {
        guard engine(for: side) == .english, MeetingLanguage.wordCount(text) >= 5 else { return false }
        guard !MeetingLanguage.maybeEnglish(text) else { notEnglish[side] = 0; return false }
        notEnglish[side, default: 0] += 1
        guard notEnglish[side] == 2 else { return false }
        let on = available
        let found: MeetingLanguage.Engine? = on.sarvam ? .sarvam : on.hinglish ? .hinglish : on.openai ? .openai : nil
        guard let better = found else {
            state.problem = "This doesn't sound like English, the only language Murmur can write down here now. For Hindi, "
                + "download Hinglish (Settings › Speech) or add a Sarvam key."
            log("meeting: \(side == .you ? "you aren't" : "they aren't") speaking English, and there's no other speech model")
            return false
        }
        engines[side] = better
        languages[side] = MeetingLanguage.Tracker()
        log("meeting: \(side == .you ? "you aren't" : "they aren't") speaking English: that side is now transcribed by "
            + "\(better.display); the last half minute again")
        let pieces = recent[side] ?? []
        Task { [weak self] in await self?.transcribeAgain(pieces, side: side, language: nil) }
        return true
    }

    /// A side's last stretches through the model it was switched to: each of its lines in them, written again.
    private func transcribeAgain(_ pieces: [MeetingPiece], side: MeetingLine.Speaker, language: String?) async {
        let ids = state.lines.filter { $0.speaker == side }.map(\.id)
        var changed = 0
        for id in ids {
            guard let line = state.lines.first(where: { $0.id == id }),
                  let piece = pieces.first(where: { line.at >= $0.at.addingTimeInterval(-0.05)
                      && line.at < $0.at.addingTimeInterval(Double($0.samples.count) / 16_000) }) else { continue }
            let from = min(piece.samples.count, Int(max(0, line.at.timeIntervalSince(piece.at)) * 16_000))
            let length = line.seconds > 0 ? line.seconds : Double(piece.samples.count - from) / 16_000
            let to = min(piece.samples.count, from + Int(length * 16_000))
            guard to - from >= 4_800, let heard = try? await sideWords(Array(piece.samples[from..<to]), side: side) else { continue }
            var text = Self.tidy(heard.text)
            if side == .you, !callWasQuiet(line) {
                text = MeetingText.withoutEcho(text, theirs: MeetingText.during(line, in: state.lines).map(\.text)) ?? ""
            }
            guard MeetingText.isWorthKeeping(text), let at = state.lines.firstIndex(where: { $0.id == id }) else { continue }
            if state.lines[at].text != text {
                state.lines[at].text = text
                state.lines[at].translation = nil
                changed += 1
            }
            state.lines[at].lang = heard.language.map(MeetingLanguage.base) ?? language ?? MeetingLanguage.detect(text)
            // Switched without knowing the language: these lines say it.
            if language == nil { noteLanguage(state.lines[at].lang, side: side) }
            translate(id)
        }
        log("meeting: the last half minute transcribed again: \(changed) of \(ids.count) lines changed")
    }

    /// Translates a line into the meeting's language when it's in another (only finished lines come here). The
    /// translation shows under it, and in the subtitle bar.
    private func translate(_ id: Int) {
        guard let target = translationTarget, let line = state.lines.first(where: { $0.id == id }) else { return }
        // Its side's language once settled (one line that reads otherwise is more often a misreading than a switch,
        // and a real switch settles in two lines); until then, the line's own.
        let said = languages[line.speaker]?.settled ?? line.lang
        guard let language = said, MeetingLanguage.base(language) != target else {
            // In the meeting's language after all (or not known yet): nothing under it.
            if line.translation != nil, let at = state.lines.firstIndex(where: { $0.id == id }),
               said.map({ MeetingLanguage.base($0) == target }) == true {
                state.lines[at].translation = nil
            }
            return
        }
        let key = target + "|" + line.text
        guard translated[id] != key else { return }
        translated[id] = key
        let live = state.running && importedName == nil
        let terms = state.structured?.glossary ?? ""
        translating[id] = Task { [weak self] in
            guard let self else { return }
            let result = await translator.translate(line.text, from: language, to: target, terms: terms, live: live)
            translating[id] = nil
            guard let at = state.lines.firstIndex(where: { $0.id == id }), state.lines[at].text == line.text,
                  translationTarget == target else { return }
            guard let result else {
                translated[id] = nil
                return
            }
            state.lines[at].translation = result.text
            translatedBy[result.by, default: 0] += 1
            if line.speaker == .them { state.subtitle = id }
        }
    }

    /// Waits for the translations still being made (before the meeting is saved), and says who made them.
    private func finishTranslations() async {
        for task in translating.values { await task.value }
        if !translatedBy.isEmpty {
            log("meeting: \(translatedBy.values.reduce(0, +)) lines translated into \(MeetingLanguage.name(translationTarget ?? "en")) ("
                + translatedBy.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") + ")")
        }
    }

    /// Translations into another language (you picked it): every line again.
    func setTranslateTo(_ code: String) {
        state.translateTo = code
        for index in state.lines.indices where translationTarget == nil { state.lines[index].translation = nil }
        for line in state.lines { translate(line.id) }
    }

    /// The notes in another language: written again, once, from the whole meeting so far.
    func setNotesLanguage(_ code: String) {
        state.notesLanguage = code
        guard state.structured != nil || !state.notesText.isEmpty, notesTask == nil, !state.lines.isEmpty else { return }
        log("meeting: notes written again in \(MeetingLanguage.name(notesLanguage))")
        notesTask = Task { [weak self] in
            guard let self else { return }
            let keep = linesAtNotes
            linesAtNotes = 0
            await writeNotes(final: true)
            linesAtNotes = max(linesAtNotes, keep)
            notesTask = nil
        }
    }

    /// ⌃⌥S: where live translations show: the panel, the subtitle bar, nowhere.
    func cycleSubtitles() {
        state.subtitles = state.subtitles.next
        log("meeting: subtitles: \(state.subtitles.display)")
    }

    // MARK: - Notes

    private var contextText: String {
        MeetingText.context(about: state.about, instructions: state.instructions,
                            documents: state.documents.map { ($0.name, $0.text) })
    }

    /// Every minute or so of new talk, when no answer is being written (a model on this Mac does one thing at a time).
    /// When enough of substance has been said since the last update: about a paragraph's worth (80 words, not small
    /// talk) after a minute and a half, or a lot (250 words) after 45 seconds.
    private func writeNotesIfDue() {
        guard state.running, notesTask == nil, answerTask == nil, linesAtNotes <= state.lines.count else { return }
        let words = MeetingText.substantiveWords(state.lines[linesAtNotes...])
        let since = Date().timeIntervalSince(lastNotes)
        guard (words >= 80 && since >= 90) || (words >= 250 && since >= 45) else { return }
        notesTask = Task { [weak self] in
            await self?.writeNotes(final: false)
            self?.notesTask = nil
        }
    }

    /// Updates the notes from what's new since the last update (the final notes read the whole meeting again). Small
    /// talk and call logistics are left out of what the AI reads.
    ///
    /// The AI gives the notes as data (`MeetingNotes`, JSON) and they're merged here, in code: settled topics stay as
    /// they were, everything rests on lines that exist, and your edits win. A live reply that isn't JSON leaves the notes
    /// as they were; when the final notes don't come as JSON twice, or no live update ever did, this meeting's notes go
    /// back to Markdown, written as before 1.10.
    private func writeNotes(final: Bool) async {
        guard let router = router() else { return }
        let start = min(linesAtNotes, state.lines.count)
        linesAtNotes = state.lines.count
        lastNotes = Date()
        let substantive = state.lines.filter { MeetingText.isSubstantive($0.text) }
        let earlier = state.lines[..<start].filter { MeetingText.isSubstantive($0.text) }
        let fresh = state.lines[start...].filter { MeetingText.isSubstantive($0.text) }
        guard final ? !substantive.isEmpty : !fresh.isEmpty else { return }
        state.writingNotes = true
        defer { state.writingNotes = false }
        do {
            if markdownNotes {
                try await writeMarkdownNotes(final: final, substantive: substantive, earlier: earlier, fresh: fresh,
                                             router: router)
            } else if final {
                if try await writeFinalNotes(substantive, router: router) { return }
                markdownNotes = true
                log("meeting: notes: the final notes didn't come as JSON twice: written as Markdown")
                try await writeMarkdownNotes(final: true, substantive: substantive, earlier: earlier, fresh: fresh,
                                             router: router)
            } else {
                try await writeLiveNotes(earlier: Array(earlier.suffix(2)), fresh: fresh, router: router)
            }
        } catch {
            state.problem = "Couldn't write the notes: \(error.localizedDescription)"
            log("meeting: notes failed: \(error.localizedDescription)")
        }
    }

    /// The notes' view of the lines: each line's seconds into the meeting, by id.
    private func lineTimes() -> [Int: Double] {
        Dictionary(state.lines.map { ($0.id, $0.at.timeIntervalSince(state.started)) }, uniquingKeysWith: { a, _ in a })
    }

    private func promptLines(_ lines: [MeetingLine], limit: Int) -> [String] {
        var kept: [String] = []
        var total = 0
        // The newest first, so a long stretch keeps its end.
        for line in lines.reversed() {
            let row = MeetingNotes.promptLine(line, start: state.started, label: state.label(line))
            if total + row.count + 1 > limit { break }
            kept.append(row)
            total += row.count + 1
        }
        return kept.reversed()
    }

    /// A live update: the lines since the last one (and two before, for context) and the notes so far, merged.
    private func writeLiveNotes(earlier: [MeetingLine], fresh: [MeetingLine], router: Router) async throws {
        let before = state.structured ?? MeetingNotes()
        let prompt = MeetingNotes.livePrompt(context: contextText, speakers: speakersNote, notes: before,
                                             earlier: promptLines(earlier, limit: 1_500),
                                             fresh: promptLines(fresh, limit: 12_000), owners: { self.state.ownerLabel($0) })
            + notesLanguageNote
        let reply = ModelOutput.answer(try await Self.collect(router.write(system: MeetingNotes.system, prompt: prompt,
                                                                           maxTokens: 3_000, thorough: true)))
        let times = lineTimes()
        guard let parsed = MeetingNotes.parse(reply, owner: { self.state.ownerKey($0) }, time: { times[$0] }) else {
            notesMisses += 1
            log("meeting: notes: the AI's reply wasn't JSON notes (\(reply.count) characters): the notes stay as they were")
            // Never any notes as data: Markdown for the rest of this meeting, so there are notes at all.
            if notesMisses >= 2, state.structured == nil { markdownNotes = true }
            return
        }
        notesMisses = 0
        // Your edits made while the AI was writing are in the newest notes: those are what's merged into.
        let base = state.structured ?? MeetingNotes()
        let merged = base.merged(with: parsed, valid: Set(times.keys), time: { times[$0] })
        showNotes(merged, since: base)
        log("meeting: notes updated from \(fresh.count) lines: \(MeetingMode.describe(merged))")
        if Self.debugLiveNotes { checkLiveMerge(before: base, after: merged) }
    }

    /// The final notes from the whole meeting: in parts for a long one (each under an hour and 30,000 characters,
    /// written one after another and joined in code, with a title and summary for the whole). False when a part's
    /// reply wasn't JSON twice.
    private func writeFinalNotes(_ lines: [MeetingLine], router: Router) async throws -> Bool {
        let times = lineTimes()
        let rows = lines.map { MeetingNotes.promptLine($0, start: state.started, label: state.label($0)) }
        let seconds = lines.map { $0.at.timeIntervalSince(state.started) }
        let length = max(1, (lines.last.map { $0.end.timeIntervalSince(state.started) } ?? 0))
        let partMinutes = UserDefaults.standard.double(forKey: "debugNotesPartMinutes")
        let parts = MeetingNotes.parts(seconds: seconds, sizes: rows.map { $0.count + 1 },
                                       splitAbove: partMinutes > 0 ? partMinutes * 60 : MeetingNotes.splitAbove,
                                       partLength: partMinutes > 0 ? partMinutes * 60 : MeetingNotes.partLength,
                                       characters: MeetingNotes.partCharacters)
        var written: [MeetingNotes] = []
        for (index, part) in parts.enumerated() {
            let from = index == 0 ? 0 : seconds[part.lowerBound]
            let to = index == parts.count - 1 ? length : seconds[parts[index + 1].lowerBound]
            let prompt = MeetingNotes.finalPrompt(context: contextText, speakers: speakersNote, lines: Array(rows[part]),
                                                  minutes: (to - from) / 60,
                                                  part: parts.count > 1 ? (index: index + 1, count: parts.count) : nil)
                + notesLanguageNote
            var parsed: MeetingNotes?
            for attempt in 1...2 where parsed == nil {
                let reply = ModelOutput.answer(try await Self.collect(router.write(system: MeetingNotes.system,
                                                                                   prompt: prompt, maxTokens: 8_000,
                                                                                   thorough: true)))
                parsed = MeetingNotes.parse(reply, owner: { self.state.ownerKey($0) }, time: { times[$0] })
                if parsed == nil {
                    log("meeting: notes: the final notes\(parts.count > 1 ? " (part \(index + 1))" : "") weren't JSON "
                        + "(try \(attempt), \(reply.count) characters)")
                }
            }
            guard let parsed else { return false }
            written.append(parsed)
        }
        var whole = written[0]
        if written.count > 1 {
            let reply = ModelOutput.answer(try await Self.collect(router.write(
                system: "You name and summarise meetings from their parts' notes. Reply with only the JSON asked for.",
                prompt: MeetingNotes.mergePrompt(written) + notesLanguageNote, maxTokens: 600, thorough: false)))
            let object = MeetingNotes.jsonObject(reply)
            whole = MeetingNotes.joined(written, title: MeetingNotes.string(object?["title"]),
                                        summary: MeetingNotes.string(object?["summary"]))
        }
        let base = state.structured ?? MeetingNotes()
        let finished = base.finished(with: whole, valid: Set(times.keys), time: { times[$0] }, minutes: length / 60)
        showNotes(finished, since: base)
        log("meeting: notes finished from \(lines.count) lines\(parts.count > 1 ? " in \(parts.count) parts" : ""): "
            + MeetingMode.describe(finished))
        return true
    }

    /// "4 topics, 2 decisions, 3 to-dos (2 with an owner), 5 terms" for the log.
    static func describe(_ notes: MeetingNotes) -> String {
        "\(notes.topics.count) topics, \(notes.decisions.count) decisions, \(notes.todos.count) to-dos "
            + "(\(notes.todos.filter { $0.owner != nil }.count) with an owner), \(notes.terms.count) terms"
    }

    private func showNotes(_ notes: MeetingNotes, since before: MeetingNotes) {
        state.setStructured(notes)
        let fresh = before.isEmpty ? [] : notes.newKeys(since: before)
        state.fresh = fresh
        guard !fresh.isEmpty else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if self?.state.fresh == fresh { self?.state.fresh = [] }
        }
    }

    /// Debug runs (`-debugLiveNotes YES`): notes updated live in scripted meetings and imports, and every live update
    /// checked as it's merged.
    static var debugLiveNotes: Bool { UserDefaults.standard.bool(forKey: "debugLiveNotes") }
    /// What the live updates' checks found, by meeting, for `checkRecord`.
    static var liveChecks: [String: (passes: Int, problems: [String])] = [:]

    /// A live update checked: the settled topics came through exactly as they were, at most one topic is new, and a
    /// new topic began two minutes or more after the one before it.
    private func checkLiveMerge(before: MeetingNotes, after: MeetingNotes) {
        let id = MeetingRecord.id(for: state.started)
        var check = Self.liveChecks[id] ?? (0, [])
        check.passes += 1
        defer { Self.liveChecks[id] = check }
        let pass = check.passes
        let settled = before.topics.count > MeetingNotes.openTopics ? Array(before.topics.dropLast(MeetingNotes.openTopics)) : []
        for topic in settled where !after.topics.contains(where: {
            $0.title == topic.title && $0.points == topic.points && $0.evidence == topic.evidence }) {
            check.problems.append("pass \(pass): the settled topic “\(topic.title)” changed")
        }
        let old = Set(before.topics.map { MeetingNotes.key($0.title) })
        let new = after.topics.filter { topic in
            !old.contains(MeetingNotes.key(topic.title)) && !before.topics.contains { MeetingNotes.same($0, topic) }
        }
        if !before.topics.isEmpty, new.count > 1 {
            check.problems.append("pass \(pass): \(new.count) new topics")
        }
        for topic in new {
            if let previous = after.topics.last(where: { $0.start < topic.start }), topic.start - previous.start < MeetingNotes.topicGap,
               !before.topics.isEmpty {
                check.problems.append(String(format: "pass %d: “%@” began %.0f s after the topic before it",
                                                pass, topic.title, topic.start - previous.start))
            }
        }
    }

    /// You changed a note by hand (`MeetingNotes.edit`): kept, and put back after every later pass; a saved meeting's
    /// record and exports follow.
    public func editNote(_ kind: String, original: String, evidence: [Int], to text: String, done: Bool? = nil) {
        guard var notes = state.structured else { return }
        notes.edit(kind, original: original, evidence: evidence, to: text, done: done)
        state.setStructured(notes)
        log("meeting: a note edited (\(kind))")
        if !state.running, !state.finishing, state.saved != nil {
            MeetingStore.shared.update(MeetingRecord.id(for: state.started)) {
                $0.notes = notes
                $0.notesMarkdown = $0.renderedNotes()
            }
        }
    }

    /// The notes as Markdown, as before 1.10: when the AI couldn't give them as data.
    private func writeMarkdownNotes(final: Bool, substantive: [MeetingLine], earlier: [MeetingLine],
                                    fresh: [MeetingLine], router: Router) async throws {
        var prompt = contextText.isEmpty ? "" : "\(contextText)\n\n"
        prompt += speakersNote
        let notes = state.currentNotesText
        if final {
            prompt += notes.isEmpty ? "" : "Notes taken during the meeting:\n\(notes)\n\n"
            prompt += "The whole meeting (newest last):\n\(MeetingText.transcript(substantive, limit: 30_000, label: state.label))\n\n"
            prompt += "The meeting has ended. Write the final notes from the whole meeting, with a title line (# …) "
                + "naming what it was actually about."
        } else {
            prompt += notes.isEmpty ? "No notes yet.\n\n" : "Notes so far:\n\(notes)\n\n"
            if !earlier.isEmpty {
                prompt += "Just before, for context (already in the notes):\n"
                    + "\(MeetingText.transcript(Array(earlier.suffix(6)), limit: 1_500, label: state.label))\n\n"
            }
            prompt += "New since the notes were last updated:\n\(MeetingText.transcript(fresh, limit: 10_000, label: state.label))\n\n"
            prompt += "Update the notes with what's new and worth keeping, and reply with the whole notes. If nothing "
                + "new is worth noting, reply exactly: NO CHANGE"
        }
        prompt += notesLanguageNote
        // The final notes cover the whole meeting: room for a long one, so they don't stop mid-sentence.
        let reply = ModelOutput.answer(try await Self.collect(router.write(system: Self.notesSystem, prompt: prompt,
                                                                           maxTokens: final ? 8_000 : 3_000,
                                                                           thorough: true)))
        if !final, MeetingText.isNoChange(reply) {
            log("meeting: notes: nothing new worth noting")
            return
        }
        state.structured = nil
        state.setNotes(reply)
        log("meeting: notes \(final ? "finished" : "updated") as Markdown from \(final ? substantive.count : fresh.count) lines")
    }

    /// Who the transcript's labels are, for the notes: the labels in use now, so a label from earlier notes that has
    /// since changed (a voice got a name, two voices turned out to be one person) isn't carried on.
    private var speakersNote: String {
        var labels: [String] = []
        for line in state.lines {
            let label = state.label(line)
            if !labels.contains(label) { labels.append(label) }
        }
        guard labels.count > 1 else { return "" }
        return "The speakers, as labelled in the transcript now: \(labels.joined(separator: ", ")). Notes written "
            + "earlier may use a label that isn't in this list any more: say who it is from the transcript, or leave "
            + "the name out.\n\n"
    }

    /// Where meeting notes are saved: Documents › Murmur Meetings.
    public static var folder: URL? {
        // Debug runs (`-debugMeetingsFolder FOLDER`) keep their meetings out of yours.
        if let debug = UserDefaults.standard.string(forKey: "debugMeetingsFolder") {
            return URL(fileURLWithPath: (debug as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Murmur Meetings", isDirectory: true)
    }

    private func save(ended: Date = Date()) {
        let audio = closeTracks()
        guard let record = saveRecord(final: true, audio: audio, ended: ended) else { return }
        guard let folder = Self.folder else { return }
        let name = MeetingExport.markdownName(record)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name)
            try MeetingExport.markdown(record).write(to: url, atomically: true, encoding: .utf8)
            state.saved = url
            log("meeting: notes saved to \(folder.lastPathComponent)/\(url.lastPathComponent)")
        } catch {
            state.problem = "Couldn't save the notes: \(error.localizedDescription)"
        }
        // When it was written, so a later change (a speaker renamed) knows the file is still Murmur's to rewrite; and
        // the copy in your folder, if you chose one.
        MeetingStore.shared.update(record.id, export: false) { $0.markdownWritten = Date() }
        MeetingStore.shared.exportToVault(record.id)
    }

    /// The meeting as data (lines with their times, voices, names, notes, which sound files it has): written every
    /// minute while it runs, and at the end. Returns what was written.
    @discardableResult
    private func saveRecord(final: Bool, audio: MeetingRecord.Audio? = nil, ended: Date = Date()) -> MeetingRecord? {
        guard let root = MeetingRecord.folder else { return nil }
        var record = MeetingRecord(started: state.started, ended: ended, app: state.app, about: state.about,
                                   lines: state.lines, numbers: state.numbers, names: state.names,
                                   notes: state.notesText)
        if let notes = state.structured, !notes.isEmpty {
            record.notes = notes
            record.notesMarkdown = record.renderedNotes()
        }
        record.audio = audio ?? MeetingRecord.Audio(call: callTrack?.url.lastPathComponent,
                                                    you: youTrack?.url.lastPathComponent)
        record.imported = importedName
        if record.audio?.isEmpty == true { record.audio = nil }
        if final, Self.folder != nil { record.markdownFile = MeetingExport.markdownName(record) }
        do {
            lastRecord = try record.write(under: root)
            if final { MeetingStore.shared.changed() }
        } catch {
            log("meeting: couldn't keep the meeting's record: \(error.localizedDescription)")
        }
        return record
    }

    /// The meeting's sound files, when they're kept.
    private func openTracks() {
        callTrack = nil
        youTrack = nil
        guard Self.keepAudio, let root = MeetingRecord.folder else { return }
        let folder = root.appendingPathComponent(MeetingRecord.id(for: state.started), isDirectory: true)
        callTrack = MeetingTrack(url: folder.appendingPathComponent("call.m4a"), start: state.started)
        youTrack = MeetingTrack(url: folder.appendingPathComponent("you.m4a"), start: state.started)
        if callTrack == nil || youTrack == nil { log("meeting: can't keep the meeting's sound (the file couldn't be made)") }
    }

    /// Closes the sound files; the ones with sound in them are the record's.
    private func closeTracks() -> MeetingRecord.Audio? {
        var audio = MeetingRecord.Audio()
        for (track, side) in [(callTrack, "call"), (youTrack, "you")] {
            guard let track else { continue }
            let seconds = track.finish()
            if seconds >= 0.5 {
                if side == "call" { audio.call = track.url.lastPathComponent } else { audio.you = track.url.lastPathComponent }
            } else {
                try? FileManager.default.removeItem(at: track.url)
            }
        }
        callTrack = nil
        youTrack = nil
        if !audio.isEmpty { log("meeting: sound kept (\([audio.call, audio.you].compactMap { $0 }.joined(separator: ", ")))") }
        return audio.isEmpty ? nil : audio
    }

    /// Where the last meeting's record went (debug runs print it).
    private(set) var lastRecord: URL?

    // MARK: - Debug

    /// `-debugMeeting FOLDER`: plays its recordings (by name, in order) through the meeting as if they'd been heard:
    /// "NN-you-…" as your microphone, anything else as the call ("NN-them-person": the person is who really spoke,
    /// for checking). Each is transcribed, given a voice, checked for echo, then the names are asked for and the notes
    /// written, as at the end of a meeting, and the record saved. Nothing is captured from the Mac.
    /// `voicesOnly`: no transcription, names from the conversation or notes (a simulation of many meetings, where only
    /// who is told apart and recognised matters): every recording counts as a real sentence.
    /// `nameRest`: voices on show that nothing named get the name you'd type; `remember`: these people's voices are
    /// then remembered, as the button would.
    @discardableResult
    public func runScript(_ files: [URL], voicesOnly: Bool = false, nameRest: Bool = false,
                          remember keep: [String] = []) async -> URL? {
        guard !state.running, !state.finishing else { return nil }
        state.reset()
        scriptFiles = [:]
        state.app = "Scripted meeting"
        speech = Self.speechChoice.hasKey ? Self.speechChoice : .dictation
        nextID = 0
        linesAtNotes = 0
        notesMisses = 0
        markdownNotes = false
        resetLanguages()
        // Voices only: the conversation isn't real, so it isn't asked for names.
        linesAtNames = voicesOnly ? Int.max / 2 : 0
        lastVoice = nil
        stretchOfLine = [:]
        micHeard = [:]
        confirmed = [:]
        declined = []
        roster = []
        await voiceprints.reset()
        do { try await voiceprints.prepare() } catch { log("meeting script: no voice model: \(error)") }
        if !voicesOnly { openTracks() } else { callTrack = nil; youTrack = nil }
        var at = state.started
        // Who really said each line kept ("03-them-emma": emma).
        var said: [Int: String] = [:]
        for (index, file) in files.enumerated() {
            guard let samples = AudioFile16k.read(file) else {
                log("meeting script: couldn't read \(file.lastPathComponent)")
                continue
            }
            let parts = file.deletingPathExtension().lastPathComponent.lowercased().split(separator: "-").map(String.init)
            let speaker: MeetingLine.Speaker = parts.contains("you") ? .you : .them
            let piece = MeetingPiece(speaker: speaker, samples: samples, at: at)
            (speaker == .you ? youTrack : callTrack)?.place(samples, at: at.timeIntervalSince(state.started))
            let before = nextID
            if voicesOnly {
                await heard(piece, "this is sentence number \(nextID + 1) of the meeting")
            } else {
                await transcribe(piece)
            }
            at = at.addingTimeInterval(Double(samples.count) / 16_000 + 0.5)
            if nextID > before, speaker == .them, parts.count >= 3 { said[before] = parts[2] }
            for id in before..<nextID { scriptFiles[id] = file.deletingPathExtension().lastPathComponent }
            if !voicesOnly {
                let line = state.lines.last.map { "\(state.label($0)) (voice \($0.voice.map(String.init) ?? "-")): \($0.text)" }
                log("meeting script: \(file.deletingPathExtension().lastPathComponent) │ \(line ?? "(nothing kept)")")
            }
            // `-debugLiveNotes YES`: the notes updated every five lines, as a live meeting does every minute or so; after
            // the second update one decision is changed and one to-do ticked by hand, which the final notes must keep.
            if !voicesOnly, Self.debugLiveNotes, (index + 1) % 5 == 0, index + 1 < files.count {
                await notesTask?.value
                await writeNotes(final: false)
                if index + 1 == 10, let notes = state.structured {
                    if let decision = notes.decisions.first {
                        editNote("decision", original: decision.text, evidence: decision.evidence,
                                 to: decision.text + " (checked by hand)")
                        log("meeting script: edited the decision “\(decision.text)”")
                    }
                    if let todo = notes.todos.first {
                        editNote("todo", original: todo.text, evidence: todo.evidence, to: todo.text, done: true)
                        log("meeting script: ticked the to-do “\(todo.text)”")
                    }
                }
            }
        }
        if !voicesOnly {
            await notesTask?.value
            await namesTask?.value
            await guessNames(force: true)?.value
        }
        // Whose lines each voice ended up with (after any merging), and the lines left without a voice.
        var spoke: [Int: [String: Int]] = [:], unvoiced: [String: Int] = [:]
        for line in state.lines {
            guard let person = said[line.id] else { continue }
            if let voice = line.voice { spoke[voice, default: [:]][person, default: 0] += 1 } else { unvoiced[person, default: 0] += 1 }
        }
        for (voice, people) in spoke.sorted(by: { $0.key < $1.key }) {
            let shown = state.numbers[voice] != nil || state.single == voice
            log("meeting script: final voice \(voice) \(shown ? "shown" : "hidden") = "
                + people.sorted { $0.value > $1.value }.map { "\($0.key):\($0.value)" }.joined(separator: " "))
        }
        if !unvoiced.isEmpty {
            log("meeting script: final no voice = " + unvoiced.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
                .joined(separator: " "))
        }
        // What the voice library said before anything is named by hand.
        for (voice, name) in state.names.sorted(by: { $0.key < $1.key }) {
            log("meeting script: voice \(voice) → \(name.name.isEmpty ? "(none)" : name.name) [\(name.source.rawValue)]"
                + (name.evidence.map { " \($0)" } ?? ""))
        }
        for (voice, maybe) in state.suggestions.sorted(by: { $0.key < $1.key }) {
            log("meeting script: voice \(voice) is possibly \(maybe.name) (\(Int(maybe.score * 100)) %)")
        }
        await learnRememberedVoices()
        if nameRest {
            for voice in spoke.keys.sorted() where (state.names[voice]?.name ?? "").isEmpty
                && (state.numbers[voice] != nil || state.single == voice) {
                guard let person = spoke[voice]?.max(by: { $0.value < $1.value })?.key else { continue }
                rename(voice, to: person.prefix(1).uppercased() + person.dropFirst())
                log("meeting script: voice \(voice) named by hand: \(person)")
            }
        }
        let wanted = keep.map { $0.lowercased() }
        for (voice, name) in state.names.sorted(by: { $0.key < $1.key }) where wanted.contains(name.name.lowercased())
            && state.profiles[voice] == nil {
            let told = await remember(voice)
            log("meeting script: remember \(name.name): \(told)")
        }
        if !voicesOnly {
            await finishTranslations()
            await writeNotes(final: true)
            save()
        }
        log("meeting script: done, \(state.lines.count) lines, record at \(lastRecord?.path ?? "-")")
        return voicesOnly ? nil : lastRecord
    }

    // MARK: - Recordings and saved meetings
    //
    // Run on a second MeetingMode of their own (MeetingStore's), so a live meeting is never held up or mixed up with
    // them: they share only the speech model, which takes their pieces in turn.

    public enum SavedMeetingProblem: LocalizedError {
        case busy, missing, noSound, noSpeechModel, notes(String)

        public var errorDescription: String? {
            switch self {
            case .busy: return "Murmur is already working on a recording. Try again when it's done."
            case .missing: return "That meeting isn't on this Mac any more."
            case .noSound: return "This meeting's sound wasn't kept, so it can't be transcribed again."
            case .noSpeechModel: return "The speech model isn't ready yet. It's set up under Settings › Speech."
            case .notes(let problem): return problem
            }
        }
    }

    /// A recording or video made into a meeting, as if it had been heard on a call: cut into stretches, each
    /// transcribed and told apart by voice, the names that are said picked up, notes written, and saved with its sound
    /// (so it plays back from any line). `progress`: 0…1, as it goes. Faster than real time on Apple silicon.
    public func importRecording(_ url: URL, progress: @escaping @MainActor (Double) -> Void) async throws -> MeetingRecord {
        guard !state.running, !state.finishing else { throw SavedMeetingProblem.busy }
        if !Self.speechChoice.hasKey || Self.speechChoice == .dictation {
            guard let transcriber = transcriber(), await transcriber.isReady else { throw SavedMeetingProblem.noSpeechModel }
        }
        let samples = try await MeetingMedia.read(url)
        state.reset()
        state.finishing = true
        defer { state.finishing = false; importedName = nil }
        state.started = Self.freeStart(Self.recordedDate(url))
        importedName = url.lastPathComponent
        speech = Self.speechChoice.hasKey ? Self.speechChoice : .dictation
        nextID = 0
        linesAtNotes = 0
        notesMisses = 0
        markdownNotes = false
        resetLanguages()
        linesAtNames = 0
        lastVoice = nil
        stretchOfLine = [:]
        micHeard = [:]
        confirmed = [:]
        declined = []
        roster = []
        await voiceprints.reset()
        do { try await voiceprints.prepare() } catch { log("import: can't tell voices apart: \(error.localizedDescription)") }
        log(String(format: "import: %@, %.0f min, speech by %@", url.lastPathComponent, Double(samples.count) / 16_000 / 60,
                   speech == .dictation ? "this Mac" : speech.display))
        let began = Date()
        // Its sound is the meeting's sound: one side, the call's.
        youTrack = nil
        callTrack = Self.keepAudio ? MeetingRecord.folder.flatMap {
            MeetingTrack(url: $0.appendingPathComponent(MeetingRecord.id(for: state.started), isDirectory: true)
                .appendingPathComponent("call.m4a"), start: state.started)
        } : nil
        callTrack?.place(samples, at: 0)
        // Cut as a live call is, 0.1 s at a time.
        var segmenter = MeetingSegmenter(rate: 16_000)
        var fed = 0
        var notesAt = 0.0
        while fed < samples.count {
            let next = min(samples.count, fed + 1_600)
            let done = segmenter.add(Array(samples[fed..<next]))
            fed = next
            for (index, piece) in done.enumerated() {
                let held = index == done.count - 1 ? segmenter.held : 0
                let begins = Double(fed) / 16_000 - held - Double(piece.count) / 16_000
                await transcribe(MeetingPiece(speaker: .them, samples: piece, at: state.started.addingTimeInterval(begins)))
                // `-debugLiveNotes YES`: notes updated as a live meeting would be, by the recording's clock.
                if Self.debugLiveNotes, linesAtNotes <= state.lines.count {
                    let words = MeetingText.substantiveWords(state.lines[linesAtNotes...])
                    let since = begins - notesAt
                    if (words >= 80 && since >= 90) || (words >= 250 && since >= 45) {
                        notesAt = begins
                        await writeNotes(final: false)
                    }
                }
            }
            if fed % 160_000 == 0 || fed == samples.count { progress(0.9 * Double(fed) / Double(samples.count)) }
        }
        if let last = segmenter.flush() {
            let begins = Double(samples.count - last.count) / 16_000
            await transcribe(MeetingPiece(speaker: .them, samples: last, at: state.started.addingTimeInterval(begins)))
        }
        guard !state.lines.isEmpty else {
            if let track = callTrack {
                track.finish()
                try? FileManager.default.removeItem(at: track.url.deletingLastPathComponent())
            }
            callTrack = nil
            throw MeetingMedia.Problem.unreadable("no speech was heard in it")
        }
        await namesTask?.value
        await guessNames(force: true)?.value
        await learnRememberedVoices()
        progress(0.93)
        await finishTranslations()
        await writeNotes(final: true)
        // The meeting ends where the recording does.
        let length = Double(samples.count) / 16_000
        save(ended: state.started.addingTimeInterval(length))
        progress(1)
        log(String(format: "import: done, %d lines in %.0f s (%.1f× real time)", state.lines.count,
                   Date().timeIntervalSince(began), length / max(1, Date().timeIntervalSince(began))))
        guard let root = MeetingRecord.folder,
              let record = MeetingRecord.read(root.appendingPathComponent(MeetingRecord.id(for: state.started))) else {
            throw SavedMeetingProblem.missing
        }
        return record
    }

    /// When a recording was made: what the file says (a video's creation date), else when the file was made.
    static func recordedDate(_ url: URL) -> Date {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? Date()
    }

    /// `date`, or a second later until no meeting has its folder (a recording imported twice is two meetings).
    static func freeStart(_ date: Date) -> Date {
        guard let root = MeetingRecord.folder else { return date }
        var start = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        while FileManager.default.fileExists(atPath: root.appendingPathComponent(MeetingRecord.id(for: start)).path) {
            start.addTimeInterval(1)
        }
        return start
    }

    /// A saved meeting transcribed again from its sound with `choice` (a slower, more accurate model, or the cloud):
    /// each line's own stretch of sound, so its id, time, speaker and anything pointing at it stay as they were; only
    /// the words change. Your microphone's lines have the call's echo taken out again. The record as it was is kept
    /// beside it first (meeting.before-….json).
    public func transcribeAgain(_ id: String, with choice: Speech,
                                progress: @escaping @MainActor (Double) -> Void) async throws -> MeetingRecord {
        guard let root = MeetingRecord.folder, var record = MeetingRecord.read(root.appendingPathComponent(id)) else {
            throw SavedMeetingProblem.missing
        }
        var sound: [String: [Float]] = [:]
        for side in ["call", "you"] {
            if let url = record.audioURL(side, under: root) { sound[side] = try? await MeetingMedia.read(url) }
        }
        guard !sound.isEmpty else { throw SavedMeetingProblem.noSound }
        let use: Speech = choice.hasKey ? choice : .dictation
        if use == .dictation, await transcriber()?.isReady != true { throw SavedMeetingProblem.noSpeechModel }
        try record.backUp(under: root)
        let began = Date()
        var changed = 0
        // Theirs first: your lines are then checked against what they said.
        let order = record.lines.indices.sorted { (record.lines[$0].isYou ? 1 : 0, $0) < (record.lines[$1].isYou ? 1 : 0, $1) }
        var asSaid: [MeetingLine]?
        for (done, index) in order.enumerated() {
            let line = record.lines[index]
            guard let samples = sound[line.isYou ? "you" : "call"] else { continue }
            let slice = MeetingMedia.slice(samples, from: line.t - 0.15, to: record.end(of: line) + 0.25)
            if slice.count >= 4_800, let heard = try? await words(slice, using: use) {
                var text = Self.tidy(heard.text)
                if line.isYou {
                    // Their lines are all done by now.
                    if asSaid == nil { asSaid = Self.meetingLines(record) }
                    let lines = asSaid ?? []
                    text = MeetingText.withoutEcho(text, theirs: MeetingText.during(lines[index], in: lines).map(\.text)) ?? ""
                }
                if MeetingText.isWorthKeeping(text), text != line.text {
                    record.lines[index].text = text
                    record.lines[index].translation = nil
                    changed += 1
                }
            }
            progress(Double(done + 1) / Double(record.lines.count))
        }
        // Lines whose words changed are translated again.
        let target = translationTarget
        for index in record.lines.indices where record.lines[index].translation == nil {
            let line = record.lines[index]
            guard let target, let language = line.lang, MeetingLanguage.base(language) != target else { continue }
            if let result = await translator.translate(line.text, from: language, to: target,
                                                       terms: record.notes?.glossary ?? "", live: false) {
                record.lines[index].translation = result.text
            }
        }
        try record.write(under: root)
        MeetingStore.shared.exported(record.id)
        log(String(format: "meeting: transcribed again with %@: %d of %d lines changed, in %.0f s", use.display, changed,
                   record.lines.count, Date().timeIntervalSince(began)))
        return record
    }

    /// A saved meeting as the meeting going on: its lines, speakers, context and notes as they were (to write its
    /// notes again).
    private func load(_ record: MeetingRecord) {
        state.reset()
        state.started = record.started
        state.app = record.app
        state.about = record.about ?? ""
        state.lines = Self.meetingLines(record)
        state.numbers = Dictionary(record.voices.compactMap { voice in voice.number.map { (voice.voice, $0) } },
                                   uniquingKeysWith: { a, _ in a })
        state.names = Dictionary(record.voices.compactMap { voice in
            voice.name.map { (voice.voice, VoiceName(name: $0, source: VoiceName.Source(rawValue: voice.source ?? "") ?? .user,
                                                     evidence: voice.evidence)) }
        }, uniquingKeysWith: { a, _ in a })
        if let notes = record.notes { state.setStructured(notes) } else { state.setNotes(record.notesMarkdown) }
        linesAtNotes = state.lines.count
        notesMisses = 0
        markdownNotes = false
        resetLanguages()
    }

    /// A saved meeting's notes written again from its whole transcript, in `language` (your edits kept).
    public func rewriteNotes(_ id: String, language: String, progress: @escaping @MainActor (Double) -> Void) async throws
        -> MeetingRecord {
        guard !state.running, !state.finishing else { throw SavedMeetingProblem.busy }
        guard let root = MeetingRecord.folder, var record = MeetingRecord.read(root.appendingPathComponent(id)) else {
            throw SavedMeetingProblem.missing
        }
        state.finishing = true
        notesLanguageOverride = language
        defer {
            state.finishing = false
            notesLanguageOverride = nil
        }
        load(record)
        progress(0.1)
        await writeNotes(final: true)
        if let problem = state.problem { throw SavedMeetingProblem.notes(problem) }
        try record.backUp(under: root)
        record.notes = state.structured
        record.notesMarkdown = state.structured != nil ? record.renderedNotes() : state.notesText
        try record.write(under: root)
        MeetingStore.shared.exported(record.id)
        progress(1)
        log("meeting: notes written again in \(MeetingLanguage.name(language)) for \(id)")
        return record
    }

    /// A saved meeting's lines translated into `target` (a line already in it shows no translation).
    public func translateRecord(_ id: String, into target: String, progress: @escaping @MainActor (Double) -> Void) async throws
        -> MeetingRecord {
        guard let root = MeetingRecord.folder, var record = MeetingRecord.read(root.appendingPathComponent(id)) else {
            throw SavedMeetingProblem.missing
        }
        let began = Date()
        // Lines too short to tell are in the language most of their side's lines are in.
        var sides: [String: [String: Int]] = [:]
        for index in record.lines.indices {
            if record.lines[index].lang == nil { record.lines[index].lang = MeetingLanguage.detect(record.lines[index].text) }
            if let language = record.lines[index].lang { sides[record.lines[index].side, default: [:]][language, default: 0] += 1 }
        }
        let usual = sides.mapValues { counts in counts.max { $0.value < $1.value }?.key }
        var done = 0, by: [String: Int] = [:]
        for index in record.lines.indices {
            let line = record.lines[index]
            let language = line.lang ?? usual[line.side] ?? nil
            if let language, MeetingLanguage.base(language) == target {
                record.lines[index].translation = nil
            } else if let result = await translator.translate(line.text, from: language, to: target,
                                                              terms: record.notes?.glossary ?? "", live: false) {
                record.lines[index].translation = result.text
                by[result.by, default: 0] += 1
            }
            done += 1
            progress(Double(done) / Double(max(1, record.lines.count)))
        }
        try record.backUp(under: root)
        try record.write(under: root)
        MeetingStore.shared.exported(record.id)
        log(String(format: "meeting: %@ translated into %@: %d of %d lines (%@) in %.0f s", id, MeetingLanguage.name(target),
                   by.values.reduce(0, +), record.lines.count,
                   by.map { "\($0.key) \($0.value)" }.joined(separator: ", "), Date().timeIntervalSince(began)))
        return record
    }

    /// A record's lines as the meeting's own (for the echo check).
    static func meetingLines(_ record: MeetingRecord) -> [MeetingLine] {
        record.lines.map {
            MeetingLine(id: $0.id, speaker: $0.isYou ? .you : .them, text: $0.text,
                        at: record.started.addingTimeInterval($0.t), voice: $0.voice,
                        seconds: max(0, record.end(of: $0) - $0.t), lang: $0.lang, translation: $0.translation,
                        interpreted: $0.interpreted ?? false)
        }
    }

    /// Adds documents to the meeting's context (up to five), read on this Mac.
    func addDocuments() {
        let open = NSOpenPanel()
        open.allowsMultipleSelection = true
        open.canChooseDirectories = false
        open.message = "Documents for this meeting: an agenda, a spec, notes"
        NSApp.activate(ignoringOtherApps: true)
        guard open.runModal() == .OK else { return }
        for url in open.urls where state.documents.count < 5 {
            guard !state.documents.contains(where: { $0.url == url }) else { continue }
            if let text = MeetingDocuments.text(url) {
                state.documents.append(MeetingDocument(url: url, text: text))
            } else {
                state.problem = "Couldn't read the text in \(url.lastPathComponent)."
            }
        }
    }

    static let answerSystem = """
        You help the user during a live meeting or call. In the transcript, "You" is the user and the other people are \
        "Them", "Speaker 1", "Speaker 2" or their names; it's speech-to-text, so expect misheard words. The user glances at your answer and says it out \
        loud, live, so it must be quick to scan and natural to say, and complete, precise and correct. Reply in \
        exactly this shape, plain text, no preamble; use **bold** only for the one or two key words in a line:
        ANSWER: the direct answer in one short sentence the user can say first, in the first person.
        POINTS:
        - the rest of the answer, two to six bullets in the order you'd say them: the reasoning or how it works, the \
        specifics (facts, numbers, names, steps), and the trade-offs or caveats that matter. Each bullet is one \
        short spoken sentence (about 8 to 20 words) that starts with its key idea. Cover every part of the question \
        (if they asked two things, answer both, in the order asked), and get every fact, number, name, definition \
        and technical detail exactly right. Nothing generic, no filler, no stock openers ("Great question", \
        "Certainly"). A quick factual question may need only one or two points.
        EXAMPLE: one short concrete example, only when it makes the answer clearer.
        CODE: only when the question asks for code (write or fix a function, a query, a command) or a problem on \
        the screen needs it: the complete code in one fenced block with its language (```python), working as \
        written, with short comments only where they help. Then the POINTS walk through the approach out loud: the \
        idea, why it works, and its time and space cost, not the code line by line.
        ALSO:
        - two or three short bullets: a point to add, a follow-up, or a question back (for code: an edge case, \
        another approach, or how to test it).
        Use the meeting's context and documents when they're given, what was said, and general knowledge. If the \
        answer depends on facts you don't have (numbers, dates, the user's own experience), say in a point what to \
        check or fill in rather than inventing it. When a picture or the text of the meeting's screen comes with \
        the question, answer from what it shows (read charts' numbers and trends, slides' points) and say which \
        part you mean. Follow the user's instructions when they're given.
        """

    static let followUpSystem = """
        You help the user during a live meeting or call. In the transcript, "You" is the user and the other people are \
        "Them", "Speaker 1", "Speaker 2" or their names; it's speech-to-text, so expect misheard words. Suggest questions the user could ask now: sharp, \
        specific to what was actually said, the kind a thoughtful person would ask to clarify, go deeper or move \
        things forward. Reply in exactly this shape, plain text, **bold** only for a key word:
        ANSWER: one short sentence on what's worth digging into right now.
        ALSO:
        - three to five questions, each short and ready to ask out loud as written.
        Use the meeting's context when given. No generic questions that would fit any meeting.
        """

    static let recapSystem = """
        You help the user during a live meeting or call. In the transcript, "You" is the user and the other people are \
        "Them", "Speaker 1", "Speaker 2" or their names; it's speech-to-text, so expect misheard words. Recap the meeting so far for someone who lost the \
        thread for a few minutes. Reply in exactly this shape, plain text, **bold** only for key words:
        ANSWER: what the meeting is about, in one short sentence.
        POINTS:
        - what's been covered, in order, one short bullet per topic, with the specifics (names, numbers, decisions), \
        ending with where the conversation is right now.
        ALSO:
        - decisions, commitments and open questions so far, one short bullet each.
        Skip small talk and logistics. No generic lines.
        """

    static let emailSystem = """
        Write the follow-up email the user sends after this meeting, from them to the people they met. Warm, short \
        and specific, in their voice: thank them in one line, then what was agreed, who's doing what and by when \
        (only what was actually said), and the next step. Plain text, short paragraphs or a few bullets, no \
        placeholders except [Name] for a greeting you can't know. Reply in exactly this shape:
        Subject: a specific subject line
        (blank line)
        the email
        """

    static let decideSystem = """
        You watch a live meeting transcript (speech-to-text, so expect misheard words and missing punctuation). \
        "You" is the user; the other people are "Them", "Speaker 1", "Speaker 2" or their names. Decide one thing about what the other side said since the \
        last answer:
        "answer": they asked the user something, or asked them to explain, describe, show or do something (however \
        it's phrased: "tell me about…", "I'd love to hear how you…", "walk us through…", "what's your take"), and \
        they've finished asking.
        "wait": they're plainly still in the middle of asking (the sentence breaks off, or they're listing parts).
        "no": nothing for the user to answer: a statement, small talk, or talking to someone else.
        """

    static let finishedSystem = """
        You watch a live meeting transcript (speech-to-text) and decide one thing: has the other side finished \
        asking their question, so it's time to answer ("finished"), or are they plainly still in the middle of it \
        ("still asking": the sentence breaks off, or they've started listing parts and haven't finished)? When \
        unsure, say "finished".
        """

    static let notesSystem = """
        You are an excellent note-taker sitting in on the user's meeting. In the transcript, "You" is the user and the \
        other people are "Them", "Speaker 1", "Speaker 2" or their names; it's speech-to-text, so fix obvious mishearings from context and ignore \
        fragments that make no sense.
        Say who said or will do something only by the label on their lines, exactly as written. Never work out a \
        name for "Speaker 2" or "Them" from what others call them, never give anyone a gender, role or title that \
        wasn't stated, and never credit the user ("You") with a point from someone else's line. When it isn't \
        clear who said something, state the point without a name.
        Note only what someone would want to look back at: what was decided, who will do what and by when, the \
        facts, numbers, names, dates and terms that came up, problems raised and how they were resolved, and \
        questions left open. Leave out small talk, greetings, audio and screen-sharing logistics, filler, repeats, \
        and anything said only in passing. Never write generic lines like "The team discussed the project" or "They \
        talked about next steps": every bullet states the actual point, in a few plain words, with the specifics.
        Shape the notes to what the meeting actually is:
        - an interview: "## Questions asked", each question with the gist of how the user answered and anything the \
        interviewer reacted to; then "## About the role and team" for what they told the user; then "## Follow-ups".
        - a working meeting or stand-up: "## Decisions", "## Action items" ("- [ ] Who: what, by when if said"), \
        then a "##" section per real topic, named after it, and "## Open questions".
        - a call with a customer or partner: "## Their needs", "## Concerns", "## What we offered", "## Next steps".
        Leave out any section with nothing in it. Use the meeting's context when it's given. Short, specific \
        bullets. Reply with the notes only, in Markdown.
        """
}

/// One stretch of speech, ready to transcribe.
struct MeetingPiece: Sendable {
    let speaker: MeetingLine.Speaker
    let samples: [Float]
    let at: Date
    /// One person's part of a stretch that held several (`SpeakerTurns`), and whether it's the first of them.
    var afterChange = false
    var first = true
}

/// One side's sound on its way to the transcript: cut into stretches of speech, each turned to 16 kHz and sent on.
final class MeetingFeed: @unchecked Sendable {
    let speaker: MeetingLine.Speaker
    private let rate: Double
    private let send: @Sendable (MeetingPiece) -> Void
    private let lock = NSLock()
    private var segmenter: MeetingSegmenter
    private var sound = false
    private var finished = false
    private var isMuted = false
    private let work = DispatchQueue(label: "murmur.meeting.pieces", qos: .utility)

    init(speaker: MeetingLine.Speaker, rate: Double, send: @escaping @Sendable (MeetingPiece) -> Void) {
        self.speaker = speaker
        self.rate = rate
        self.send = send
        segmenter = MeetingSegmenter(rate: rate, floor: speaker == .you ? MeetingSegmenter.microphoneFloor : 0.004)
    }

    private var sent = 0
    /// Stretches of speech sent to be transcribed so far.
    var pieces: Int { lock.withLock { sent } }

    /// Whether anything but digital silence has come in.
    var heardSound: Bool { lock.withLock { sound } }
    /// Someone on this side is speaking now.
    var speaking: Bool { lock.withLock { !isMuted && segmenter.isSpeaking } }
    /// The current loudness, 0…1, for the meter.
    var level: Float { lock.withLock { isMuted ? 0 : segmenter.level } }

    /// Muted: nothing from this side goes into the notes (what was being said is dropped).
    var muted: Bool {
        get { lock.withLock { isMuted } }
        set {
            lock.withLock {
                isMuted = newValue
                if newValue { _ = segmenter.flush() }
            }
        }
    }

    /// On the audio thread: only the cutting happens here; the rest on a queue of its own.
    func add(_ samples: [Float]) {
        let (done, held): ([[Float]], Double) = lock.withLock {
            guard !finished, !isMuted else { return ([], 0) }
            if !sound, samples.contains(where: { abs($0) > 1e-5 }) { sound = true }
            let done = segmenter.add(samples)
            return (done, segmenter.held)
        }
        for (index, piece) in done.enumerated() { deliver(piece, held: index == done.count - 1 ? held : 0) }
    }

    /// What was still being said when the meeting stopped.
    func finish() {
        let last: [Float]? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            return isMuted ? nil : segmenter.flush()
        }
        if let last { deliver(last) }
    }

    /// `held`: sound that came after the piece and is already waiting for the next one (a long piece is cut at its
    /// last pause, not where it ends), so the piece began that much earlier.
    private func deliver(_ piece: [Float], held: Double = 0) {
        lock.withLock { sent += 1 }
        let at = Date().addingTimeInterval(-held - Double(piece.count) / rate)
        let rate = self.rate, speaker = self.speaker, send = self.send
        work.async {
            let samples = rate == 16_000 ? piece : ((try? AudioConverter().resample(piece, from: rate)) ?? [])
            guard !samples.isEmpty else { return }
            send(MeetingPiece(speaker: speaker, samples: samples, at: at))
        }
    }
}

/// A follow-up email drafted after the meeting.
struct MeetingEmail: Equatable {
    var subject: String
    var body: String
}

/// A document given to the meeting, with its text.
struct MeetingDocument: Identifiable, Equatable {
    var id: URL { url }
    let url: URL
    let text: String
    var name: String { url.lastPathComponent }
}

/// One drafted answer.
struct MeetingAnswer: Identifiable, Equatable {
    /// What was asked for: an answer to the other side, or one of the panel's quick actions.
    enum Kind {
        case answer, sayNext, followUps, recap, asked

        /// The heading over the extra points.
        var alsoTitle: String {
            switch self {
            case .followUps: return "Questions you could ask"
            case .recap: return "Decisions and open questions"
            default: return "You could also say"
            }
        }

        @MainActor var system: String {
            switch self {
            case .followUps: return MeetingMode.followUpSystem
            case .recap: return MeetingMode.recapSystem
            default: return MeetingMode.answerSystem
            }
        }
    }

    let id: Int
    var question: String
    var text: String
    var blocks: [MarkdownBlocks.Block]
    var writing: Bool
    var kind: Kind = .answer
    /// The answer as it's read out: sentences to say, then extra points.
    var spoken = SpokenAnswer(say: [], also: [])
    /// The meeting's screen went with the question (a picture, or its text); `looking` while it's being captured.
    var usedScreen = false
    var looking = false
    /// Code (an answer from the screen): drawn as Markdown rather than as sentences.
    var hasCode: Bool { !spoken.code.isEmpty }

    static func == (a: MeetingAnswer, b: MeetingAnswer) -> Bool {
        a.id == b.id && a.question == b.question && a.text == b.text && a.writing == b.writing
            && a.usedScreen == b.usedScreen && a.looking == b.looking
    }
}

@MainActor
final class MeetingState: ObservableObject {
    enum Tab: Hashable { case live, notes, transcript, context }
    enum Sharing: Equatable { case unchecked, checking, hidden, visible, unknown }
    enum Layout: String { case card, strip }

    @Published var running = false
    @Published var finishing = false
    @Published var app: String?
    @Published var started = Date()
    @Published var lines: [MeetingLine] = []
    @Published var answers: [MeetingAnswer] = []
    /// Which answer is shown (the newest unless you stepped back).
    @Published var shown = 0
    @Published var notesText = ""
    @Published var notes: [MarkdownBlocks.Block] = []
    /// The notes as data, when the AI gave them that way (`notesText` is then their Markdown).
    @Published var structured: MeetingNotes?
    /// Items new in the last update (`MeetingNotes.newKeys`), marked for a minute.
    @Published var fresh: Set<String> = []
    /// Lines a note rests on, shown in the transcript after you clicked the note.
    @Published var highlighted: Set<Int> = []
    @Published var jumpTo: Int?
    @Published var writingNotes = false
    // Languages (Phase 4).
    /// What each side speaks, once settled ("you"/"them" → "hi").
    @Published var languages: [String: String] = [:]
    /// The language lines are translated into: "" the one you speak, "off", or a language.
    @Published var translateTo: String = UserDefaults.standard.string(forKey: "meeting.translateTo") ?? "" {
        didSet { UserDefaults.standard.set(translateTo, forKey: "meeting.translateTo") }
    }
    /// The notes' language: "" the translations', or a language.
    @Published var notesLanguage: String = UserDefaults.standard.string(forKey: "meeting.notesLanguage") ?? "" {
        didSet { UserDefaults.standard.set(notesLanguage, forKey: "meeting.notesLanguage") }
    }
    /// What translated lines show.
    @Published var show: MeetingExport.Show = MeetingExport.Show.current {
        didSet { MeetingExport.Show.current = show }
    }
    /// Where live translations show (⌃⌥S goes round them).
    @Published var subtitles: Subtitles = Subtitles(rawValue: UserDefaults.standard.string(forKey: "meeting.subtitles") ?? "") ?? .panel {
        didSet { UserDefaults.standard.set(subtitles.rawValue, forKey: "meeting.subtitles") }
    }
    /// The newest of their lines with a translation: the subtitle.
    @Published var subtitle: Int?
    // Speaking translated into the call (Phase 5).
    @Published var interpreting = false
    /// What the last press came to ("Listening…", "Sent in Hindi, 1.9 s after you let go").
    @Published var interpretStatus: String?
    /// The language presses are spoken in: "" the one they were last heard speaking, or a language.
    @Published var interpretInto: String = UserDefaults.standard.string(forKey: "interpreter.into") ?? "" {
        didSet { UserDefaults.standard.set(interpretInto, forKey: "interpreter.into") }
    }
    /// Setting BlackHole up: the step it's on.
    @Published var virtualMicStep: String?
    @Published var soundTest: String?

    enum Subtitles: String, CaseIterable {
        case panel, bar, off

        var next: Subtitles { self == .panel ? .bar : self == .bar ? .off : .panel }
        var display: String {
            switch self {
            case .panel: return "In the panel"
            case .bar: return "Subtitle bar"
            case .off: return "Off"
            }
        }
    }
    @Published var problem: String?
    @Published var saved: URL?
    @Published var tab: Tab = .live
    @Published var copied = false
    @Published var autoAnswer = true
    @Published var micMuted = false
    /// How many voices on the call have spoken (MeetingVoices).
    @Published var voices = 0
    /// Voice → the name it's shown under, and where that came from (you, the voice library, the meeting app's
    /// window, the conversation). Voice → speaker number for the voices on show (`MeetingSpeakers.numbers`).
    @Published var names: [Int: VoiceName] = [:]
    @Published var numbers: [Int: Int] = [:]
    /// A remembered voice this one may be ("possibly Priya, 63 %"), waiting for a yes.
    @Published var suggestions: [Int: VoiceMatching.Match] = [:]
    /// Names heard in the conversation (the people taking part, as far as it shows): offered when you name a voice,
    /// never put on one by Murmur.
    @Published var people: [String] = []
    /// Voice → the remembered profile it was matched to (learns from this meeting when it ends).
    var profiles: [Int: UUID] = [:]
    /// A meeting you started yourself, nobody heard for a long while: seconds until it ends by itself.
    @Published var endingIn: Int?
    @Published var callLevel: Float = 0
    @Published var micLevel: Float = 0
    @Published var about = ""
    @Published var instructions = ""
    @Published var documents: [MeetingDocument] = []
    @Published var sharing: Sharing = .unchecked
    @Published var email: MeetingEmail?
    @Published var draftingEmail = false
    /// The AI for answers and notes (nil: the commands' AI).
    @Published var ai: RouterChoice?
    /// Who transcribes meetings (its own setting, apart from the AI).
    @Published var speech: MeetingMode.Speech = .dictation
    /// How the panel sits: a card beside the call, or a wide strip at the top of the screen, near the camera (your
    /// eyes stay close to it while you read an answer out).
    @Published var layout: Layout = Layout(rawValue: UserDefaults.standard.string(forKey: "meeting.layout") ?? "") ?? .card {
        didSet { UserDefaults.standard.set(layout.rawValue, forKey: "meeting.layout") }
    }
    /// Folded into a small pill at the top of the screen; it lights up when an answer is ready.
    @Published var collapsed = false
    @Published var unread = false
    /// How see-through the window is while you're not pointing at it: 35 % to 100 %.
    @Published var opacity: Double = {
        let saved = UserDefaults.standard.double(forKey: "meeting.opacity")
        return saved >= 0.35 && saved <= 1 ? saved : 1
    }() {
        didSet { UserDefaults.standard.set(opacity, forKey: "meeting.opacity") }
    }
    /// Solid while the pointer is on it, so it's clear when you look; see-through otherwise.
    @Published var solidOnHover: Bool = UserDefaults.standard.object(forKey: "meeting.solidOnHover") as? Bool ?? true {
        didSet { UserDefaults.standard.set(solidOnHover, forKey: "meeting.solidOnHover") }
    }
    @Published var hovering = false
    /// The window's opacity now.
    var shownOpacity: Double { hovering && solidOnHover ? 1 : opacity }

    /// The answer's text size (A− / A+, ⌘− / ⌘+): 15 to 30 points.
    @Published var textSize: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: "meeting.textSize")
        return saved >= 15 && saved <= 30 ? CGFloat(saved) : 19
    }() {
        didSet { UserDefaults.standard.set(Double(textSize), forKey: "meeting.textSize") }
    }
    /// The next answer goes over the last one (they carried on talking).
    var replaceNext = false
    private var nextAnswerID = 0

    /// Who said a line, as the transcript shows it ("You", "Them", "Speaker 2", a name).
    func label(_ line: MeetingLine) -> String {
        if line.interpreted { return "You (interpreted)" }
        return MeetingSpeakers.label(line, numbers: numbers, names: names, single: single)
    }

    /// The other side's only voice in a one-to-one call, so it can be named though it has no number.
    var single: Int? { numbers.isEmpty ? MeetingSpeakers.singleVoice(lines) : nil }

    /// The voices on show again, after a line or a name changed.
    func refreshSpeakers() {
        let fresh = MeetingSpeakers.numbers(lines, known: MeetingSpeakers.known(names, lines: lines))
        if fresh != numbers { numbers = fresh }
    }

    func reset() {
        voices = 0
        names = [:]
        numbers = [:]
        suggestions = [:]
        people = []
        profiles = [:]
        endingIn = nil
        running = false
        finishing = false
        app = nil
        started = Date()
        lines = []
        answers = []
        shown = 0
        notesText = ""
        notes = []
        structured = nil
        fresh = []
        highlighted = []
        jumpTo = nil
        languages = [:]
        subtitle = nil
        writingNotes = false
        problem = nil
        saved = nil
        tab = .live
        micMuted = false
        callLevel = 0
        micLevel = 0
        about = ""
        documents = []
        sharing = .unchecked
        replaceNext = false
        collapsed = false
        unread = false
        email = nil
        draftingEmail = false
    }

    func biggerText() { textSize = min(30, textSize + 2) }
    func smallerText() { textSize = max(15, textSize - 2) }

    func consumeReplace() -> Bool {
        defer { replaceNext = false }
        return replaceNext && !answers.isEmpty
    }

    /// A new answer, shown; returns its index.
    func beginAnswer(question: String, kind: MeetingAnswer.Kind = .answer) -> Int {
        nextAnswerID += 1
        answers.append(MeetingAnswer(id: nextAnswerID, question: question, text: "", blocks: [], writing: true,
                                     kind: kind))
        shown = answers.count - 1
        return shown
    }

    /// The last answer, written again for a longer question; returns its index.
    func restartLastAnswer(question: String) -> Int {
        guard !answers.isEmpty else { return beginAnswer(question: question) }
        let index = answers.count - 1
        answers[index].question = question
        answers[index].text = ""
        answers[index].blocks = []
        answers[index].spoken = SpokenAnswer(say: [], also: [])
        answers[index].usedScreen = false
        answers[index].writing = true
        shown = index
        return index
    }

    func markScreen(_ index: Int, looking: Bool) {
        guard answers.indices.contains(index) else { return }
        answers[index].usedScreen = true
        answers[index].looking = looking
    }

    func updateAnswer(_ index: Int, text: String, done: Bool = false) {
        guard answers.indices.contains(index) else { return }
        answers[index].text = text
        answers[index].spoken = MeetingText.spoken(text)
        if done { answers[index].writing = false }
    }

    func setNotes(_ text: String) {
        notesText = text
        notes = MarkdownBlocks.parse(text)
    }

    func setStructured(_ data: MeetingNotes) {
        structured = data
        setNotes(data.markdown(owner: ownerLabel))
    }

    /// The notes' Markdown with the speakers as they're labelled now.
    var currentNotesText: String {
        guard let structured, !structured.isEmpty else { return notesText }
        return structured.markdown(owner: ownerLabel)
    }

    /// A to-do's owner as shown: "you" → "You", "voice:2" → that voice's label now, a name as it is.
    func ownerLabel(_ owner: String) -> String {
        if owner == "you" { return "You" }
        if owner.hasPrefix("voice:"), let voice = Int(owner.dropFirst(6)) {
            if let line = lines.first(where: { $0.voice == voice && $0.speaker == .them }) { return label(line) }
            return "Them"
        }
        return owner
    }

    /// A label as the AI wrote it ("Priya", "Speaker 2", "You") to how an owner is kept; nil for a name no voice has.
    func ownerKey(_ said: String) -> String? {
        func fold(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        let wanted = fold(said)
        if wanted == "you" || wanted == "me" { return "you" }
        var seen = Set<Int>()
        for line in lines where line.speaker == .them {
            guard let voice = line.voice, seen.insert(voice).inserted else { continue }
            if fold(label(line)) == wanted { return "voice:\(voice)" }
        }
        return nil
    }

    /// How many words a line has (for "little evidence").
    func words(_ id: Int) -> Int {
        lines.first { $0.id == id }?.text.split(whereSeparator: \.isWhitespace).count ?? 0
    }

    /// Shows the lines a note rests on in the transcript.
    func show(evidence: [Int]) {
        let present = evidence.filter { id in lines.contains { $0.id == id } }
        guard let first = present.min() else { return }
        highlighted = Set(present)
        tab = .transcript
        jumpTo = first
    }

    /// Meter levels, only when they've moved enough to see.
    func setLevels(call: Float, mic: Float) {
        if abs(call - callLevel) > 0.04 { callLevel = call }
        if abs(mic - micLevel) > 0.04 { micLevel = mic }
    }
}

// MARK: - Checking a saved meeting (debug runs)

extension MeetingMode {
    /// Debug runs (a scripted meeting with expected-languages.json beside its recordings): each side's language came
    /// out as it should; their lines in another language than yours were translated, and say what the script's own
    /// translation says; lines already in your language weren't; the notes are in the notes' language; and a saved
    /// meeting's notes can be written again in another language, and its lines translated into another.
    func checkLanguages(_ record: MeetingRecord, expected file: URL) async -> [String] {
        var out: [String] = []
        guard let data = try? Data(contentsOf: file),
              let want = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ["FAIL expected-languages.json unreadable"] }
        func usual(_ side: String) -> String? {
            var counts: [String: Int] = [:]
            for line in record.lines where line.side == side { if let lang = line.lang { counts[lang, default: 0] += 1 } }
            return counts.max { $0.value < $1.value }?.key
        }
        for side in ["them", "you"] {
            guard let wanted = want[side] as? String else { continue }
            let got = usual(side)
            out.append("\(got == wanted ? "PASS" : "FAIL") \(side == "them" ? "they" : "you") speak \(MeetingLanguage.name(wanted)): "
                       + "the lines say \(got.map(MeetingLanguage.name) ?? "nothing")")
        }
        // Their translations, against the script's own.
        let script = want["translations"] as? [String: String] ?? [:]
        var scores: [Double] = [], missing: [String] = []
        for (id, file) in scriptFiles.sorted(by: { $0.key < $1.key }) {
            guard let english = script[file], let line = record.lines.first(where: { $0.id == id }) else { continue }
            guard let translation = line.translation else { missing.append(file); continue }
            let score = Self.overlap(translation, english)
            scores.append(score)
            log(String(format: "record check: %@ → “%@” (%.2f)", file, translation, score))
        }
        let sorted = scores.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let expectedCount = scriptFiles.values.filter { script[$0] != nil }.count
        out.append(String(format: "%@ their lines were translated: %d of %d, saying what the script says (median word overlap %.2f)",
                          missing.isEmpty && !scores.isEmpty && median >= 0.45 ? "PASS" : "FAIL", scores.count, expectedCount, median)
                   + (missing.isEmpty ? "" : "; not translated: \(missing.joined(separator: ", "))"))
        let yours = want["you"] as? String
        let wrongly = record.lines.filter { $0.side == "you" && $0.translation != nil && $0.lang == yours }.count
        out.append("\(wrongly == 0 ? "PASS" : "FAIL") lines already in your language aren't translated (\(wrongly) were)")
        if let notesLanguage = want["notes"] as? String, let notes = record.notes {
            let said = MeetingLanguage.detect(notes.summary + " " + notes.topics.map(\.summary).joined(separator: " "))
            out.append("\(said == notesLanguage ? "PASS" : "FAIL") the notes are in \(MeetingLanguage.name(notesLanguage)) "
                       + "(they read as \(said.map(MeetingLanguage.name) ?? "unclear"))")
        }
        // Written again in another language, and translated into another.
        if let again = want["rewrite"] as? String {
            do {
                let rewritten = try await rewriteNotes(record.id, language: again) { _ in }
                let said = rewritten.notes.map { MeetingLanguage.detect($0.summary + " " + $0.topics.map(\.summary).joined(separator: " ")) } ?? nil
                let edits = rewritten.notes?.edits.count ?? 0
                out.append("\(said == again ? "PASS" : "FAIL") the saved meeting's notes written again in \(MeetingLanguage.name(again)) "
                           + "(they read as \(said.map(MeetingLanguage.name) ?? "unclear"); \(edits) edits kept)")
                let translated = try await translateRecord(record.id, into: again) { _ in }
                let theirs = translated.lines.filter { $0.side == "them" }
                let mine = translated.lines.filter { $0.side == "you" }
                let mineDone = mine.filter { $0.translation.map { MeetingLanguage.detect($0) == again } ?? false }.count
                let theirsLeft = theirs.filter { $0.lang == again && $0.translation == nil }.count
                out.append("\(mineDone >= max(1, mine.count * 8 / 10) && theirsLeft == theirs.filter { $0.lang == again }.count ? "PASS" : "FAIL") "
                           + "translated into \(MeetingLanguage.name(again)): \(mineDone) of your \(mine.count) lines; "
                           + "theirs already in it left alone")
                let srt = MeetingExport.srt(translated, show: .both)
                let markdown = MeetingExport.markdown(translated, show: .both)
                let sample = translated.lines.first { $0.translation != nil }
                let both = sample.map { srt.contains($0.text) && srt.contains($0.translation ?? "")
                    && markdown.contains("↳ *\($0.translation ?? "")*") } ?? false
                out.append("\(both ? "PASS" : "FAIL") subtitles and Markdown carry both languages "
                           + "(\(translated.lines.filter { $0.translation != nil }.count) lines with a translation)")
            } catch {
                out.append("FAIL writing again / translating the saved meeting: \(error.localizedDescription)")
            }
        }
        return out
    }

    /// Debug runs (`-debugInterpret FILE -debugInterpretInto hi`): one press through the interpreter, from a recording
    /// of you: transcribed, translated, voiced and (with BlackHole installed) played into BlackHole while what BlackHole
    /// hands the call is recorded, transcribed back and compared with what was sent. Without BlackHole, the voice
    /// itself is transcribed back. Also: a press already in their language isn't sent.
    public func checkInterpreter(_ file: URL, into target: String) async -> [String] {
        var out: [String] = []
        guard let samples = AudioFile16k.read(file) else { return ["FAIL couldn't read \(file.lastPathComponent)"] }
        let releasedAt = Date()
        if VirtualMic.isInstalled {
            let wasDefault = AudioDevices.defaultInput()
            await interpret(samples, pressedAt: releasedAt.addingTimeInterval(-Double(samples.count) / 16_000),
                            releasedAt: releasedAt, test: true, into: target)
            if let wasDefault { VirtualMic.setDefaultInput(wasDefault.id) }
            let sent = state.lines.last { $0.interpreted }
            out.append("\(sent?.translation != nil ? "PASS" : "FAIL") a press went through: \(state.interpretStatus ?? "-")")
            if let sent { out.append("(you said “\(sent.text)”; the call was sent “\(sent.translation ?? "")”)") }
            let verdict = state.soundTest ?? "no sound test"
            out.append("\(lastSoundShare >= 0.6 && !verdict.contains("distorted") ? "PASS" : "FAIL") the sound test: \(verdict)")
        } else {
            out.append("(BlackHole isn't installed on this Mac: the voice is checked directly, nothing is sent)")
            var times: [String] = []
            var mark = Date()
            guard let heard = try? await sideWords(samples, side: .you) else { return out + ["FAIL couldn't transcribe the press"] }
            times.append(String(format: "transcribed %.1f s", Date().timeIntervalSince(mark))); mark = Date()
            let from = heard.language.map(MeetingLanguage.base) ?? MeetingLanguage.detect(heard.text) ?? "en"
            guard let translation = await translator.translate(heard.text, from: from, to: target, terms: "", live: true) else {
                return out + ["FAIL the press couldn't be translated (so nothing would be spoken)"]
            }
            times.append(String(format: "translated by %@ %.1f s", translation.by, Date().timeIntervalSince(mark))); mark = Date()
            do {
                let voice = try await InterpreterVoice.speak(translation.text, language: target)
                times.append(String(format: "voiced by %@ %.1f s", voice.by, Date().timeIntervalSince(mark)))
                let back = try? await sideWords(voice.samples, side: .them)
                let share = InterpreterPlan.heard(back?.text ?? "", sent: translation.text)
                out.append(String(format: "%@ you said “%@”; sent “%@”; the voice says “%@” (%.0f%% of it; %@; %.1f s from letting go)",
                                  share >= 0.6 ? "PASS" : "FAIL", heard.text, translation.text, back?.text ?? "", share * 100,
                                  times.joined(separator: ", "), Date().timeIntervalSince(releasedAt)))
            } catch {
                out.append("FAIL the translation couldn't be voiced: \(error.localizedDescription)")
            }
        }
        // Already in their language: nothing is sent.
        await interpret(samples, pressedAt: Date(), releasedAt: Date(), into: "en")
        let status = state.interpretStatus ?? ""
        out.append("\(status.hasPrefix("Not sent") ? "PASS" : "FAIL") a press already in their language isn't sent: \(status)")
        for line in out { log("interpreter check: " + line) }
        return out
    }

    /// How much of `expected`'s words `text` has (content words, any order), 0…1.
    static func overlap(_ text: String, _ expected: String) -> Double {
        let small: Set<String> = ["the", "a", "an", "and", "to", "of", "is", "it", "i", "we", "you", "in", "on", "for", "that",
                                  "this", "be", "are", "will", "so", "if", "at", "by", "with", "do", "our", "your"]
        func words(_ s: String) -> Set<String> {
            Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !small.contains($0) })
        }
        let want = words(expected)
        guard !want.isEmpty else { return 0 }
        return Double(want.intersection(words(text)).count) / Double(want.count)
    }

    /// Debug runs: whether a saved meeting holds together. Its sound files are there and as long as the meeting; each
    /// line's words start where its time says (within 0.3 s), and its stretch of sound says its words; renaming a
    /// speaker reaches the Markdown and a folder copy; the exports are made; transcribing again keeps every line's id,
    /// time and speaker; and playing from a line starts there. One "PASS"/"FAIL" line per check, in the log.
    public func checkRecord(_ id: String, expected: URL? = nil) async -> [String] {
        var out: [String] = []
        func say(_ text: String) {
            out.append(text)
            log("record check: " + text)
        }
        guard let root = MeetingRecord.folder, let record = MeetingRecord.read(root.appendingPathComponent(id)) else {
            say("FAIL no record \(id)")
            return out
        }
        say("\(id): \(record.lines.count) lines, \(String(format: "%.0f", record.duration)) s, sound: "
            + [record.audio?.call, record.audio?.you].compactMap { $0 }.joined(separator: ", "))
        // 1. The sound.
        var sound: [String: [Float]] = [:]
        for side in ["call", "you"] {
            guard let url = record.audioURL(side, under: root) else { continue }
            do {
                let samples = try await MeetingMedia.read(url)
                sound[side] = samples
                let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int) ?? 0
                say(String(format: "%@: %.1f s, %.1f MB an hour", url.lastPathComponent, Double(samples.count) / 16_000,
                           Double(size) / 1_048_576 / max(1, Double(samples.count) / 16_000) * 3_600))
            } catch {
                say("FAIL \(side) sound unreadable: \(error.localizedDescription)")
            }
        }
        let needed = Set(record.lines.map { $0.isYou ? "you" : "call" })
        say((needed.isSubset(of: Set(sound.keys)) ? "PASS" : "FAIL") + " every side that spoke has its sound")
        // 2. Each line is where its time says.
        var offsets: [Double] = [], likeness: [Double] = []
        var measured = 0
        let step = max(1, record.lines.count / 80)
        for index in stride(from: 0, to: record.lines.count, by: step) {
            let line = record.lines[index]
            guard let samples = sound[line.isYou ? "you" : "call"] else { continue }
            let end = record.end(of: line)
            // Where the words start can only be told after a pause: the line before on the same side ended 0.3 s or
            // more earlier (in continuous talk, the sound before a line is the line before). Looked for from the end
            // of that line, at most a second before.
            let before = record.lines[..<index].last { $0.side == line.side }.map { record.end(of: $0) }
            if let before, line.t - before < 0.3 { continue }
            measured += 1
            let from = max(line.t - 1, (before ?? -1) + 0.1)
            if let onset = Self.onset(samples, near: line.t, end: end, from: from) { offsets.append(onset - line.t) }
            let slice = MeetingMedia.slice(samples, from: line.t - MeetingReplay.leadIn, to: end + 0.25)
            if let heard = try? await words(slice, using: .dictation) {
                likeness.append(Self.likeness(heard.text, line.text))
            }
        }
        let near = offsets.filter { abs($0) <= 0.3 }.count
        let sortedOffsets = offsets.map(abs).sorted()
        if offsets.count < 5 {
            say("(where words start can't be told here: only \(offsets.count) sampled lines follow a pause)")
        } else {
            say(String(format: "%@ words start where the line's time says: %d of %d lines after a pause within 0.3 s (median %.2f s, worst %.2f s, mean shift %+.2f s)",
                       Double(near) < 0.9 * Double(offsets.count) ? "FAIL" : "PASS", near, offsets.count,
                       sortedOffsets[sortedOffsets.count / 2], sortedOffsets.last ?? 0,
                       offsets.reduce(0, +) / Double(offsets.count)))
        }
        _ = measured
        let sortedLikeness = likeness.sorted()
        let median = sortedLikeness.isEmpty ? 0 : sortedLikeness[sortedLikeness.count / 2]
        say(String(format: "%@ each line's sound says its words: median likeness %.2f, %d of %d at 0.7 or more",
                   median >= 0.8 ? "PASS" : "FAIL", median, likeness.filter { $0 >= 0.7 }.count, likeness.count))
        // 2b. The notes (Phase 3).
        let notesFile = expected?.appendingPathComponent("expected-notes.json")
        for line in await checkNotes(record, expected: notesFile.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }) {
            say(line)
        }
        // 2c. Languages and translations (Phase 4).
        if let file = expected?.appendingPathComponent("expected-languages.json"), FileManager.default.fileExists(atPath: file.path) {
            for line in await checkLanguages(record, expected: file) { say(line) }
        }
        // 3. Renaming a speaker afterwards, with a folder copy.
        let store = MeetingStore.shared
        let vaultBefore = MeetingStore.vaultFolder
        let vault = FileManager.default.temporaryDirectory.appendingPathComponent("murmur-vault-\(UUID().uuidString)")
        MeetingStore.vaultFolder = vault
        store.exportToVault(id)
        if let voice = record.speakers.first(where: { $0.label != "Them" }) ?? record.speakers.first {
            store.rename(id, voice: voice.voice, to: "Checkname Person")
            let after = MeetingRecord.read(root.appendingPathComponent(id))
            let markdown = (try? String(contentsOf: Self.folder!.appendingPathComponent(after?.markdownFile ?? ""),
                                        encoding: .utf8)) ?? ""
            let copy = after?.vaultFile.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
            let lines = record.lines.filter { $0.voice == voice.voice }.count
            let relabelled = markdown.components(separatedBy: " Checkname Person:** ").count - 1
            let owns = record.notes?.todos.filter { $0.owner == "voice:\(voice.voice)" }.count ?? 0
            let owned = markdown.components(separatedBy: "] Checkname Person: ").count - 1
            say("\(relabelled == lines && owned == owns && copy.contains("Checkname Person") && copy.hasPrefix("---\n") ? "PASS" : "FAIL") "
                + "renaming \(voice.label): \(relabelled) of \(lines) lines and \(owned) of \(owns) action items in the "
                + "Markdown, folder copy " + (copy.contains("Checkname Person") ? "updated" : "not updated"))
            store.retitle(id, "Checked meeting title")
            let titled = MeetingRecord.read(root.appendingPathComponent(id))
            let files = (try? FileManager.default.contentsOfDirectory(atPath: vault.path)) ?? []
            say("\(files.count == 1 && files[0].contains("Checked meeting title") ? "PASS" : "FAIL") a new title renames "
                + "the folder copy: \(files.joined(separator: ", "))")
            // Back exactly as it was.
            store.update(id) {
                $0.voices = record.voices
                $0.customTitle = record.customTitle
                $0.notesMarkdown = record.notesMarkdown
                $0.notes = record.notes
                $0.email = record.email
            }
            _ = titled
        } else {
            say("(no speaker to rename)")
        }
        MeetingStore.vaultFolder = vaultBefore
        try? FileManager.default.removeItem(at: vault)
        // 4. The exports.
        if let now = MeetingRecord.read(root.appendingPathComponent(id)) {
            let srt = MeetingExport.srt(now)
            let entries = srt.components(separatedBy: " --> ").count - 1
            let word = MeetingExport.word(now)
            say("\(entries == now.lines.count && word?.prefix(2) == Data("PK".utf8) ? "PASS" : "FAIL") exports: "
                + "\(entries) subtitles, Word \(word.map { "\($0.count / 1024) KB" } ?? "not made")")
        }
        // 5. Playing from a line.
        let replay = MeetingReplay()
        replay.volume = 0
        if await replay.load(record), let line = record.lines.dropFirst(record.lines.count / 2).first {
            let length = Double(sound.values.map(\.count).max() ?? 0) / 16_000
            replay.play(line)
            try? await Task.sleep(nanoseconds: 700_000_000)
            let at = replay.time, player = replay.duration
            replay.stop()
            say(String(format: "%@ playing from a line at %.1f s: playing at %.2f s after 0.7 s (sound %.1f s, player %.1f s)",
                       at >= line.t - 0.3 && at <= line.t + 1.2 && abs(player - length) < 1 ? "PASS" : "FAIL", line.t, at,
                       length, player))
        } else {
            say("FAIL the player couldn't load the sound")
        }
        // 6. Transcribing again keeps the lines.
        do {
            let again = try await transcribeAgain(id, with: .dictation) { _ in }
            let kept = zip(record.lines, again.lines).allSatisfy { $0.id == $1.id && $0.t == $1.t && $0.voice == $1.voice && $0.side == $1.side }
            let changed = zip(record.lines, again.lines).filter { $0.text != $1.text }.count
            let backups = ((try? FileManager.default.contentsOfDirectory(atPath: record.folder(under: root).path)) ?? [])
                .filter { $0.hasPrefix("meeting.before-") }
            say("\(kept && again.lines.count == record.lines.count && !backups.isEmpty ? "PASS" : "FAIL") transcribing again "
                + "kept every line's id, time and speaker (\(changed) lines' words changed; backup kept)")
        } catch {
            say("FAIL transcribing again: \(error.localizedDescription)")
        }
        return out
    }

    /// Debug runs: whether a saved meeting's notes can be trusted. They're data (not Markdown); every item rests on
    /// lines that exist, and (judged by the meeting's AI, item by item) those lines say it; the final notes have no more
    /// topics than one per three minutes; to-dos' owners are people in the meeting; edits made during the meeting were
    /// kept; the live updates kept settled topics as they were; and, for a scripted meeting with `expected-notes.json`
    /// beside its recordings, the decisions and to-dos it must have are there, with the right owners.
    func checkNotes(_ record: MeetingRecord, expected: URL?) async -> [String] {
        var out: [String] = []
        guard let notes = record.notes, !notes.isEmpty else {
            return ["FAIL the notes are data: no (\(record.notesMarkdown.isEmpty ? "no notes" : "Markdown only"))"]
        }
        let ids = Set(record.lines.map(\.id))
        struct Item { let kind: String; let text: String; let evidence: [Int] }
        var items: [Item] = notes.decisions.map { Item(kind: "decision", text: $0.text, evidence: $0.evidence) }
        items += notes.todos.map { Item(kind: "to-do", text: ($0.owner.map { record.ownerLabel($0) + ": " } ?? "") + $0.text,
                                        evidence: $0.evidence) }
        for topic in notes.topics {
            items += topic.points.map { Item(kind: "point (\(topic.title))", text: $0.text, evidence: $0.evidence) }
        }
        out.append("PASS the notes are data: " + MeetingMode.describe(notes) + ", \(items.count) items")
        let dangling = items.filter { $0.evidence.isEmpty || !Set($0.evidence).isSubset(of: ids) }.count
            + notes.topics.filter { $0.evidence.isEmpty || !Set($0.evidence).isSubset(of: ids) }.count
        out.append("\(dangling == 0 ? "PASS" : "FAIL") every item rests on lines that exist (\(dangling) don't)")
        let minutes = record.duration / 60
        let most = MeetingNotes.finalTopicLimit(minutes: minutes)
        out.append("\(notes.topics.count <= most ? "PASS" : "FAIL") \(notes.topics.count) topics for \(Int(minutes.rounded())) min "
                   + "(at most \(most))")
        let owners = notes.todos.compactMap(\.owner)
        let strangers = owners.filter { $0 != "you" && record.ownerKey(record.ownerLabel($0)) == nil }
        out.append("\(strangers.isEmpty ? "PASS" : "FAIL") to-dos' owners are people in the meeting: \(owners.count - strangers.count) "
                   + "of \(owners.count)" + (strangers.isEmpty ? "" : " (not: \(strangers.joined(separator: ", ")))"))
        // Each item judged against the lines it cites.
        if let router = router(), !items.isEmpty {
            let lines = Dictionary(record.lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let sample = Array(items.prefix(40))
            var prompt = "Meeting notes, each item with the transcript lines it cites:\n\n"
            for (index, item) in sample.enumerated() {
                prompt += "\(index + 1). [\(item.kind)] \(item.text)\n"
                for id in item.evidence.prefix(6) {
                    if let line = lines[id] { prompt += "   L\(id) \(record.label(line)): \(line.text)\n" }
                }
            }
            prompt += "\nFor each item: do its cited lines support it (they say it, or plainly imply it; a to-do's owner "
                + "must be the one the lines say will do it)? Reply with only JSON: {\"verdicts\": [{\"item\": 1, "
                + "\"supported\": true, \"why\": \"a few words\"}]}"
            do {
                let reply = ModelOutput.answer(try await Self.collect(router.write(
                    system: "You check meeting notes against the transcript lines they cite, strictly and fairly.",
                    prompt: prompt, maxTokens: 4_000, thorough: true)))
                let verdicts = (MeetingNotes.jsonObject(reply)?["verdicts"] as? [[String: Any]]) ?? []
                var supported = 0
                for verdict in verdicts {
                    let number = (verdict["item"] as? Int) ?? Int(MeetingNotes.string(verdict["item"])) ?? 0
                    if verdict["supported"] as? Bool == true {
                        supported += 1
                    } else if sample.indices.contains(number - 1) {
                        log("record check: not supported: [\(sample[number - 1].kind)] \(sample[number - 1].text) "
                            + "(\(MeetingNotes.string(verdict["why"])))")
                    }
                }
                let judged = verdicts.count
                out.append("\(judged >= sample.count && Double(supported) >= 0.9 * Double(sample.count) ? "PASS" : "FAIL") "
                           + "the notes say what their lines say: \(supported) of \(sample.count) items supported "
                           + "(judged by \(router.name)\(judged < sample.count ? ", \(judged) answered" : ""))")
            } catch {
                out.append("FAIL couldn't judge the notes: \(error.localizedDescription)")
            }
        }
        // Edits made by hand during a scripted meeting.
        for edit in notes.edits {
            if edit.kind == "decision", !edit.text.isEmpty {
                let kept = notes.decisions.contains { $0.text == edit.text }
                out.append("\(kept ? "PASS" : "FAIL") a decision changed by hand was kept by the final notes: “\(edit.text)”")
            }
            if edit.kind == "todo", edit.done == true {
                let kept = notes.todos.contains { MeetingNotes.key($0.text) == MeetingNotes.key(edit.text) && $0.done }
                out.append("\(kept ? "PASS" : "FAIL") a to-do ticked by hand stayed ticked: “\(edit.text)”")
            }
        }
        // The live updates.
        if let check = Self.liveChecks.removeValue(forKey: record.id), check.passes > 0 {
            out.append("\(check.problems.isEmpty ? "PASS" : "FAIL") \(check.passes) live updates kept settled topics and "
                       + "added at most one topic each" + (check.problems.isEmpty ? "" : ": " + check.problems.joined(separator: "; ")))
        }
        // What a scripted meeting's notes must say.
        if let expected, let data = try? Data(contentsOf: expected),
           let want = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            func has(_ text: String, _ words: [String]) -> Bool {
                let folded = text.lowercased()
                return words.contains { folded.contains($0.lowercased()) }
            }
            for words in (want["decisions"] as? [[String]]) ?? [] {
                let found = notes.decisions.first { has($0.text, words) }
                out.append("\(found != nil ? "PASS" : "FAIL") a decision about \(words.joined(separator: "/")): "
                           + (found?.text ?? "none in \(notes.decisions.map(\.text))"))
            }
            for todo in (want["todos"] as? [[String: Any]]) ?? [] {
                let who = MeetingNotes.string(todo["owner"])
                let words = (todo["any"] as? [String]) ?? []
                let key = record.ownerKey(who)
                let found = notes.todos.first { has($0.text, words) }
                let right = found != nil && found?.owner != nil && found?.owner == key
                out.append("\(right ? "PASS" : "FAIL") \(who) owns the to-do about \(words.joined(separator: "/")): "
                           + (found.map { "\($0.owner.map(record.ownerLabel) ?? "no owner"): \($0.text)" } ?? "no such to-do"))
            }
        }
        return out
    }

    /// Where speech starts near `t` (seconds): the first 10 ms frame, from a second before (or `from`), louder than a third of the
    /// line's loudest; nil for a line too quiet to tell.
    static func onset(_ samples: [Float], near t: Double, end: Double, from: Double? = nil) -> Double? {
        let frame = 160
        func rms(_ at: Int) -> Float {
            let a = max(0, at), b = min(samples.count, at + frame)
            guard b > a else { return 0 }
            var sum: Float = 0
            for i in a..<b { sum += samples[i] * samples[i] }
            return (sum / Float(b - a)).squareRoot()
        }
        let lineStart = Int(t * 16_000), lineEnd = Int(min(end, t + 3) * 16_000)
        var peak: Float = 0
        for at in stride(from: lineStart, to: lineEnd, by: frame) { peak = max(peak, rms(at)) }
        guard peak > 0.005 else { return nil }
        for at in stride(from: Int((from ?? t - 1) * 16_000), to: lineEnd, by: frame) where rms(at) > peak / 3 {
            return Double(at) / 16_000
        }
        return nil
    }

    /// How alike two transcriptions are, 0…1: the words they share in order, over the longer.
    static func likeness(_ a: String, _ b: String) -> Double {
        func words(_ s: String) -> [String] {
            s.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        }
        let x = words(a), y = words(b)
        guard !x.isEmpty, !y.isEmpty else { return x.isEmpty && y.isEmpty ? 1 : 0 }
        var row = [Int](repeating: 0, count: y.count + 1)
        for word in x {
            var diagonal = 0
            for (j, other) in y.enumerated() {
                let above = row[j + 1]
                row[j + 1] = word == other ? diagonal + 1 : max(row[j + 1], row[j])
                diagonal = above
            }
        }
        return Double(row[y.count]) / Double(max(x.count, y.count))
    }
}
