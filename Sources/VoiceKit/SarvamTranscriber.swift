import AgentKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Dictation by Sarvam's speech-to-text (Saaras), with the user's Sarvam key: Hindi, Hinglish, English and 20 more
/// Indian languages, mixed as spoken. The one speech model that isn't on this Mac: picked only by choice, and the
/// recording goes to Sarvam (nothing else does). A dictation over 28 seconds goes in pieces cut at its pauses, sent
/// together and put back in order.
actor SarvamTranscriber {
    static let endpoint = URL(string: "https://api.sarvam.ai/speech-to-text")!
    static let keyAccount = "sarvam"

    enum Failure: LocalizedError {
        case noKey
        case unreachable
        case refused(Int, String)
        /// Murmur Cloud said no, or couldn't be reached: what to do, in the app's words (`MurmurCloud.Problem`).
        case cloud(MurmurCloud.Problem)
        /// Signed in to Murmur Cloud, but this isn't dictation: meetings stay on this Mac.
        case notForMeetings

        var errorDescription: String? {
            switch self {
            case .noKey: return "No Sarvam API key. Add one under Commands & AI → API keys."
            case .cloud(let problem): return problem.message
            case .notForMeetings:
                return "Meetings don't go through Murmur Cloud: they stay on this Mac. Download a speech model in "
                    + "Settings → Dictation, or add your own Sarvam key."
            case .unreachable: return "Couldn't reach Sarvam. Check your internet connection."
            case .refused(let code, let detail):
                let why = detail.isEmpty ? "" : ": \(detail.prefix(160))"
                switch code {
                case 401, 403: return "Sarvam rejected the API key (\(code))\(why)"
                case 429: return "Sarvam says you're over your rate limit or out of credits (429)\(why)"
                default: return "Sarvam returned \(code)\(why)"
                }
            }
        }
    }

    /// How what you say is written (Settings → Dictation, with Sarvam picked).
    static var output: SarvamAudio.Output {
        UserDefaults.standard.string(forKey: "sarvamOutput").flatMap(SarvamAudio.Output.init) ?? .standard
    }

    /// Saaras v4 refused a mode (English letters, translation) this launch: those go to v3.
    private static let modesLock = NSLock()
    nonisolated(unsafe) private static var modesOnV3 = false
    static var onV3: Bool {
        get { modesLock.withLock { modesOnV3 } }
        set { modesLock.withLock { modesOnV3 = newValue } }
    }

    /// The language to expect; "unknown" lets Sarvam tell (the default).
    static var language: String { UserDefaults.standard.string(forKey: "sarvamLanguage") ?? "unknown" }

    static var hasKey: Bool { Keychain.get(keyAccount).map { !$0.isEmpty } ?? false }

    /// Sarvam can be used: your own key, or, for dictation, Murmur Cloud.
    static func hasAccess(cloud: Bool) -> Bool { hasKey || (cloud && MurmurCloud.isSignedIn) }

    /// Dictation's transcriber goes through Murmur Cloud when there's no key of your own; meetings' never does.
    let cloud: Bool

    init(cloud: Bool = false) { self.cloud = cloud }

    /// Where a piece goes and how it's signed: your key to Sarvam, or the sign-in token to Murmur Cloud.
    struct Access: Sendable {
        let url: URL
        let header: String
        let value: String
        let viaCloud: Bool
    }

    private func access() throws -> Access {
        if let key = Keychain.get(Self.keyAccount), !key.isEmpty {
            return Access(url: Self.endpoint, header: "api-subscription-key", value: key, viaCloud: false)
        }
        if let token = MurmurCloud.token {
            guard cloud else { throw Failure.notForMeetings }
            return Access(url: MurmurCloud.sarvam("/speech-to-text"), header: "Authorization", value: "Bearer \(token)",
                          viaCloud: true)
        }
        throw Failure.noKey
    }

    /// The language Sarvam heard in the last dictation, for the log.
    private(set) var lastLanguage: String?

    /// `keyterms`: names and terms to listen for (Saaras v4 only).
    func transcribe(_ samples: [Float], keyterms: [String] = []) async throws -> String {
        try await transcribeHeard(samples, keyterms: keyterms).text
    }

    /// The words, and the language Sarvam heard them in ("hi-IN"), together: a meeting's two sides ask at once, so
    /// `lastLanguage` could be the other side's by the time it's read.
    /// `asSpoken`: each language in its own script and found by itself, whatever dictation is set to (meetings).
    func transcribeHeard(_ samples: [Float], keyterms: [String] = [], asSpoken: Bool = false) async throws
        -> (text: String, language: String?) {
        let key = try access()
        let output = asSpoken ? SarvamAudio.Output.spoken : Self.output
        let expected = asSpoken ? "unknown" : Self.language
        let pieces = SarvamAudio.pieces(samples)
        guard !pieces.isEmpty else { return ("", nil) }
        do {
            return try await transcribe(samples, pieces: pieces, output: output, keyterms: keyterms, language: expected, key: key)
        } catch Failure.refused(let code, _) where (code == 400 || code == 422) && output != .spoken && !Self.onV3 {
            // v4 doesn't take this mode after all: v3, from now on.
            lastLanguage = nil
            Self.onV3 = true
            return try await transcribe(samples, pieces: pieces, output: output, keyterms: keyterms, language: expected, key: key)
        }
    }

    private func transcribe(_ samples: [Float], pieces: [Range<Int>], output: SarvamAudio.Output, keyterms: [String],
                            language expected: String, key: Access) async throws -> (text: String, language: String?) {
        let onV3 = Self.onV3
        var fields = output.fields(onV3: onV3) + [("language_code", expected)]
        if output.takesKeyterms(onV3: onV3), let terms = SarvamAudio.keyterms(keyterms) { fields.append(("keyterms", terms)) }
        let results = try await withThrowingTaskGroup(of: (Int, String, String?).self) { group in
            for (index, piece) in pieces.enumerated() {
                let wav = SarvamAudio.wav(samples[piece], edge: SarvamAudio.edgeSilence)
                group.addTask { let (text, language) = try await Self.send(wav, fields: fields, key: key); return (index, text, language) }
            }
            var texts = [String](repeating: "", count: pieces.count)
            var language: String?
            for try await (index, text, heard) in group {
                texts[index] = text
                if index == 0 { language = heard }
            }
            return (texts, language)
        }
        lastLanguage = results.1
        let text = results.0.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            .joined(separator: " ")
        return (text, results.1)
    }

    /// One piece: its text, and the language Sarvam heard.
    private static func send(_ wav: Data, fields: [(String, String)], key: Access) async throws -> (String, String?) {
        let boundary = "murmur-\(UUID().uuidString)"
        var request = URLRequest(url: key.url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(key.value, forHTTPHeaderField: key.header)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = SarvamAudio.form(boundary: boundary, fields: fields, file: wav)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            if key.viaCloud { throw Failure.cloud(MurmurCloud.Problem.network(error)) }
            throw Failure.unreachable
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            // Murmur Cloud's refusals (the allowance, a sign-in that stopped working) in the app's words; a sign-in
            // that stopped working ends here. Sarvam's own (a 400 or 422 for a mode it doesn't take) stay Sarvam's, so
            // the v3 retry still happens.
            if key.viaCloud, ![400, 422].contains(code) {
                throw Failure.cloud(MurmurCloud.noted(MurmurCloud.problem(in: data, status: code)))
            }
            let detail = ((json["error"] as? [String: Any])?["message"] as? String) ?? ""
            throw Failure.refused(code, detail)
        }
        return (json["transcript"] as? String ?? "", json["language_code"] as? String)
    }
}
