import AgentKit
import Foundation
#if canImport(Translation) && compiler(>=6.2)
import Translation
#endif

/// Translates meeting lines one way after another (`MeetingTranslate`): Sarvam, then the meeting's AI, then Apple's
/// translation on this Mac. Live lines go first, a few at a time; an import's lines wait until no live line does, one
/// at a time, so a long import never holds up live subtitles.
@MainActor
final class MeetingTranslator {
    private struct Job {
        let text: String
        let from: String?
        let to: String
        let terms: String
        let done: (MeetingTranslate.Result?) -> Void
    }

    private var live: [Job] = []
    private var later: [Job] = []
    private var liveRunning = 0
    private var laterRunning = false
    private let router: () -> Router?
    private let log: (String) -> Void
    /// Turned down replies and failures, said once each way per meeting.
    private var said = Set<String>()

    init(router: @escaping () -> Router?, log: @escaping (String) -> Void) {
        self.router = router
        self.log = log
    }

    func reset() { said = [] }

    /// `text` in `to`; nil when no way could translate it. `live`: a line of a meeting going on now.
    func translate(_ text: String, from: String?, to: String, terms: String, live isLive: Bool) async -> MeetingTranslate.Result? {
        await withCheckedContinuation { continuation in
            let job = Job(text: text, from: from, to: to, terms: terms) { continuation.resume(returning: $0) }
            if isLive { live.append(job) } else { later.append(job) }
            drain()
        }
    }

    private func drain() {
        while liveRunning < 3, !live.isEmpty {
            let job = live.removeFirst()
            liveRunning += 1
            Task { @MainActor in
                job.done(await run(job))
                liveRunning -= 1
                drain()
            }
        }
        guard liveRunning == 0, live.isEmpty, !laterRunning, !later.isEmpty else { return }
        let job = later.removeFirst()
        laterRunning = true
        Task { @MainActor in
            job.done(await run(job))
            laterRunning = false
            drain()
        }
    }

    private func note(_ way: String, _ text: String) {
        guard said.insert(way + text).inserted else { return }
        log("translate: \(way): \(text)")
    }

    private func run(_ job: Job) async -> MeetingTranslate.Result? {
        let same = job.from.map { MeetingLanguage.base($0) == MeetingLanguage.base(job.to) } ?? false
        guard !same else { return nil }
        // 1. Sarvam, for Indian languages and English.
        if let from = job.from, MeetingTranslate.sarvamTakes(from: from, to: job.to),
           let key = Keychain.get(SarvamTranscriber.keyAccount), !key.isEmpty {
            do {
                let reply = try await MeetingTranslate.sarvam(job.text, from: from, to: job.to, key: key)
                if let text = MeetingTranslate.cleaned(reply, source: job.text) { return .init(text: text, by: "Sarvam") }
                note("Sarvam", "a reply that wasn't a translation")
            } catch {
                note("Sarvam", error.localizedDescription)
            }
        }
        // 2. The meeting's AI.
        if let router = router() {
            do {
                var reply = ""
                for try await piece in router.write(system: MeetingTranslate.system(job.text, from: job.from, to: job.to,
                                                                                    terms: job.terms),
                                                    prompt: MeetingTranslate.prompt, maxTokens: 600, thorough: false) {
                    reply += piece
                }
                if let text = MeetingTranslate.cleaned(ModelOutput.answer(reply), source: job.text) {
                    return .init(text: text, by: router.name)
                }
                note(router.name, "a reply that wasn't a translation (\(reply.count) characters)")
            } catch {
                note(router.name, error.localizedDescription)
            }
        }
        // 3. Apple's, on this Mac (macOS 26, languages you've downloaded).
        #if canImport(Translation) && compiler(>=6.2)
        if #available(macOS 26.0, *), let from = job.from {
            do {
                let session = TranslationSession(installedSource: Locale.Language(identifier: MeetingLanguage.base(from)),
                                                 target: Locale.Language(identifier: MeetingLanguage.base(job.to)))
                let response = try await session.translate(job.text)
                if let text = MeetingTranslate.cleaned(response.targetText, source: job.text) {
                    return .init(text: text, by: "this Mac")
                }
            } catch {
                note("this Mac", error.localizedDescription)
            }
        }
        #endif
        return nil
    }
}
