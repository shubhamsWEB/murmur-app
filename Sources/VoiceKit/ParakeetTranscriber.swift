import FluidAudio
import Foundation

/// Speech to text with NVIDIA's Parakeet TDT on the Neural Engine (through FluidAudio).
/// Each model downloads once from Hugging Face (about 600 MB) and is cached by FluidAudio; after that it runs offline.
public actor ParakeetTranscriber {
    public enum Model: String, CaseIterable, Sendable {
        /// English: Parakeet Ultra (a post-trained TDT 0.6B v3) held to English, or v2 on a Mac that hasn't updated
        /// yet. Ultra was the most accurate on Murmur's test set (220 clips: Indian English, the same with a fan on,
        /// fast speech, long dictations, US English), 9.5 % of words wrong against v2's 11.3 %, at the same speed:
        /// fewer words left out of fast speech (3.9 % against 6.9 %) and of long dictations. v2 stays a little ahead
        /// on US English (2.3 % against 3.1 %).
        case english
        /// 25 European languages, detected automatically: Parakeet Ultra (a post-trained TDT 0.6B v3), or v3 on a
        /// Mac that hasn't updated yet.
        case multilingual

        public var display: String {
            switch self {
            case .english: return "English (most accurate)"
            case .multilingual: return "Multilingual (25 European languages)"
            }
        }

        /// English stays on v2 (English-only and the most accurate for it). Other languages use Parakeet Ultra, a
        /// post-trained v3 with fewer mistakes in all 25 languages at the same speed (mean FLEURS WER 14.81 % →
        /// 11.67 %). A Mac that already has v3 keeps using it until you choose to update (a 630 MB download).
        var version: AsrModelVersion {
            switch self {
            case .english: return ParakeetTranscriber.englishVersion
            case .multilingual: return ParakeetTranscriber.multilingualVersion
            }
        }
    }

    /// Ultra when it's here, or when nothing is (a new download is always Ultra); v3 while that's all there is.
    static var multilingualVersion: AsrModelVersion {
        if modelsExist(.ultra) { return .ultra }
        return modelsExist(.v3) ? .v3 : .ultra
    }

    /// Other languages still run on v3 and the more accurate Ultra isn't downloaded yet.
    public static var multilingualUpdateAvailable: Bool { multilingualVersion == .v3 }

    /// English: Ultra when it's here, or when nothing is (a new download is always Ultra); v2 while that's all there
    /// is. Both choices share Ultra's one download.
    static var englishVersion: AsrModelVersion {
        if modelsExist(.ultra) { return .ultra }
        return modelsExist(.v2) ? .v2 : .ultra
    }

    /// English still runs on v2 and the more accurate Ultra isn't downloaded yet.
    public static var englishUpdateAvailable: Bool { englishVersion == .v2 }

    /// Frees the disk space v3 used (about 480 MB) once Ultra is in use.
    public static func removeOldMultilingual() {
        guard modelsExist(.ultra) else { return }
        let old = AsrModels.defaultCacheDirectory(for: .v3)
        if FileManager.default.fileExists(atPath: old.path) { try? FileManager.default.removeItem(at: old) }
    }

    private static func modelsExist(_ version: AsrModelVersion) -> Bool {
        AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: version), version: version)
    }

    public nonisolated let model: Model
    /// The Parakeet build this one loads, fixed when it's made (so an update to Ultra can load next to it).
    nonisolated let version: AsrModelVersion

    /// Whether the model's files are already on this Mac (picking it then needs no download).
    public static func isDownloaded(_ model: Model) -> Bool {
        AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: model.version), version: model.version)
    }
    private var manager: AsrManager?
    private var loading: Task<AsrManager, Error>?

    /// Silence after the recording. Parakeet is a transducer: it emits each word a little after hearing it, and at
    /// the very end of the audio the last word can be dropped. Silence after it costs nothing and lets it out (in
    /// one endpoint-detection study, padding cut word errors 14.9 % → 13.6 %, deletions at the end: 2401.08916).
    static let trailingSilence = 8_000   // half a second at 16 kHz

    /// Parakeet hears 15 seconds at a time (240,000 samples). Given more, FluidAudio cuts it at fixed points with two
    /// seconds of overlap and stitches the windows back together, and its own notes on long audio list what goes
    /// wrong at those seams: short words dropped, words glued or doubled, and whole clauses lost where the overlap
    /// is quiet (FluidAudio issues #747, #758, #803). So a dictation longer than `pieceSeconds` goes in pieces cut
    /// at its own pauses (SpeechPieces), each heard whole in one window: with `edgeSilence` before it and the half
    /// second after, every piece stays under 15 s.
    static let pieceSeconds = 14.0
    /// A cut goes at the quietest moment between 6 and 14 seconds into a piece: nearly always a real pause.
    static let earliestCut = 6.0
    /// Silence before every piece after the first (the first starts with the moment before the key).
    static let edgeSilence = 4_800       // 0.3 s
    /// Where the last dictation was cut, in seconds (empty when it went whole), for the log.
    public private(set) var lastCuts: [Double] = []

    /// Vocabulary (English): FluidAudio's word spotter (Parakeet CTC 110M, about 106 MB, downloaded once) proposes
    /// swaps toward the listed words; DictationVocabulary decides which to make, from how sure Parakeet was of each
    /// word. Until the spotter is here, dictation runs without it.
    private var spotter: CtcModels?
    private var spotterLoading: Task<CtcModels, Error>?
    private var boosting: (terms: [String], session: VocabularyBoostingSession)?
    /// The last transcription's words with how sure Parakeet was of each, and the spotter's proposed swaps.
    public private(set) var lastHeard: [DictationVocabulary.HeardWord] = []
    public private(set) var lastSwaps: [DictationVocabulary.Replacement] = []
    /// The last transcription's words with when each was said (meetings cut a stretch between two speakers by it).
    public private(set) var lastTimes: [TimedWord] = []

    /// Whether the word spotter is on this Mac already.
    public static var vocabularyModelIsDownloaded: Bool {
        CtcModels.modelsExist(at: CtcModels.defaultCacheDirectory(for: .ctc110m))
    }

    /// Downloads (first time only) and loads the word spotter. English only; safe to call more than once.
    public func prepareVocabulary() async throws {
        guard model == .english, spotter == nil else { return }
        if let spotterLoading { _ = try await spotterLoading.value; return }
        let task = Task { try await CtcModels.downloadAndLoad(variant: .ctc110m) }
        spotterLoading = task
        do {
            spotter = try await task.value
            spotterLoading = nil
        } catch {
            spotterLoading = nil
            throw error
        }
    }

    /// The spotter's session for these terms (made once per list).
    private func boostingSession(for terms: [String], models: CtcModels) async throws -> VocabularyBoostingSession {
        if let boosting, boosting.terms == terms { return boosting.session }
        let vocabulary = CustomVocabularyContext(terms: terms.map { CustomVocabularyTerm(text: $0) })
        let made = try await VocabularyBoostingSession(vocabulary: vocabulary, ctcModels: models)
        boosting = (terms, made)
        return made
    }

    public init(model: Model = .english) {
        self.model = model
        self.version = model.version
    }

    /// Parakeet Ultra even though v2 (English) or v3 (other languages) is what's on this Mac: the update, downloading
    /// next to the old one.
    static func ultra(_ model: Model) -> ParakeetTranscriber {
        ParakeetTranscriber(model: model, version: .ultra)
    }

    /// English on Ultra: only Latin-script words (Ultra knows 25 languages and decides which one it's hearing; held to
    /// English it can't drift into Cyrillic or Greek). Nothing for v2, which only knows English, or other languages.
    nonisolated var language: Language? {
        model == .english && version != .v2 ? .english : nil
    }

    private init(model: Model, version: AsrModelVersion) {
        self.model = model
        self.version = version
    }

    public var isReady: Bool { manager != nil }

    /// Downloads (first time only) and loads the model. Safe to call more than once. `progress` gets the fraction
    /// done (0…1) and whether it's downloading (true) or preparing the model for the Neural Engine (false).
    public func prepare(progress: (@Sendable (Double, Bool) -> Void)? = nil) async throws {
        _ = try await loadedManager(progress: progress)
    }

    /// The words in `samples` and when each was said, returned together: two meetings (a live one and an import) can
    /// share this model, and `lastTimes` could by then be the other one's.
    public func transcribeTimed(_ samples: [Float]) async throws -> (text: String, times: [TimedWord]) {
        let manager = try await loadedManager()
        var audio = samples + [Float](repeating: 0, count: Self.trailingSilence)
        if audio.count < 16_000 { audio += [Float](repeating: 0, count: 16_000 - audio.count) }
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(audio, decoderState: &state, language: language)
        let times = buildWordTimings(from: result.tokenTimings ?? []).map { TimedWord($0.word, $0.startTime, $0.endTime) }
        return (result.text, times)
    }

    /// Parakeet's own text, always. `vocabulary`: words to listen for (English, once the spotter is here); the
    /// spotter's proposals go to `lastSwaps` and Parakeet's word confidences to `lastHeard`, for the caller to
    /// decide. `pad`: half a second of silence after the audio (off only to compare with how it was). Longer than
    /// `pieceSeconds`: in pieces cut at its pauses, each heard whole (`lastCuts` says where).
    public func transcribe(_ samples: [Float], vocabulary: [String] = [], pad: Bool = true) async throws -> String {
        let manager = try await loadedManager()
        let pieces = SpeechPieces.cuts(samples, longest: Self.pieceSeconds, earliest: Self.earliestCut)
        lastCuts = pieces.dropFirst().map { Double($0.lowerBound) / 16_000 }
        var texts: [String] = []
        var heard: [DictationVocabulary.HeardWord] = [], times: [TimedWord] = []
        var swaps: [DictationVocabulary.Replacement] = []
        for (index, piece) in (pieces.isEmpty ? [0..<0] : pieces).enumerated() {
            let lead = index == 0 ? 0 : Self.edgeSilence
            var audio = [Float](repeating: 0, count: lead) + samples[piece]
            if pad { audio += [Float](repeating: 0, count: Self.trailingSilence) }
            // Parakeet wants at least a second of audio: pad short clips with silence.
            if audio.count < 16_000 { audio += [Float](repeating: 0, count: 16_000 - audio.count) }
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            let result = try await manager.transcribe(audio, decoderState: &state, language: language)
            let timings = result.tokenTimings ?? []
            let offset = Double(piece.lowerBound - lead) / 16_000
            heard += DictationVocabulary.words(fromPieces: timings.map { ($0.token, $0.confidence) })
            times += buildWordTimings(from: timings).map { TimedWord($0.word, $0.startTime + offset, $0.endTime + offset) }
            texts.append(result.text.trimmingCharacters(in: .whitespacesAndNewlines))
            let proposed = await proposedSwaps(result.text, timings: timings, audio: audio, vocabulary: vocabulary)
            swaps += proposed
        }
        lastHeard = heard
        lastTimes = times
        lastSwaps = swaps
        return texts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The spotter's swaps toward the listed words for one window, not made (DictationVocabulary decides). Any
    /// failure proposes none, and Parakeet's text stands.
    private func proposedSwaps(_ text: String, timings: [TokenTiming], audio: [Float],
                               vocabulary: [String]) async -> [DictationVocabulary.Replacement] {
        guard model == .english, !vocabulary.isEmpty, let spotter, !timings.isEmpty,
              let session = try? await boostingSession(for: vocabulary, models: spotter),
              let output = await session.rescore(text: text, tokenTimings: timings, audioSamples: audio),
              output.wasModified
        else { return [] }
        return output.replacements.filter(\.shouldReplace).compactMap { swap in
            swap.replacementWord.map { DictationVocabulary.Replacement(original: swap.originalWord, replacement: $0) }
        }
    }

    private func loadedManager(progress: (@Sendable (Double, Bool) -> Void)? = nil) async throws -> AsrManager {
        if let manager { return manager }
        if let loading { return try await loading.value }
        let version = self.version
        let task = Task { () throws -> AsrManager in
            let models = try await AsrModels.downloadAndLoad(version: version, progressHandler: { update in
                switch update.phase {
                case .compiling: progress?(update.fractionCompleted, false)
                default: progress?(update.fractionCompleted, true)
                }
            })
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return manager
        }
        loading = task
        do {
            let loaded = try await task.value
            manager = loaded
            loading = nil
            return loaded
        } catch {
            loading = nil
            throw error
        }
    }
}
