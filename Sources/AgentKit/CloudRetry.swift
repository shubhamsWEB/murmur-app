import Foundation

/// When a model in the cloud doesn't answer: which failures pass by themselves, and how it's asked again before the
/// task is given up (22 Dec: one short drop at Murmur Cloud ended a task halfway).
enum CloudRetry {
    struct Try: Equatable {
        /// Seconds to wait first: a dropped connection or a restarting server needs a moment.
        let pause: Double
        /// Asked of another of Murmur Cloud's models.
        let otherModel: Bool
    }

    /// No answer at all, or a server's own trouble. Not a refusal: a wrong key, a used-up allowance or a request that's
    /// too long is refused the same way every time.
    static func worthIt(_ error: Error) -> Bool {
        guard let failure = error as? RouterError else { return false }
        switch failure {
        case .noKey: return false
        case .unreachable: return true
        case .http(let provider, let code, let detail):
            // Murmur Cloud also answers 503 for "today's limit is reached" and "not set up".
            if provider == ChatCompletions.cloudName, code == 503 {
                return detail == MurmurCloud.Problem.unreachable.message
            }
            return [408, 429, 500, 502, 503, 504, 520, 521, 522, 523, 524, 529, 530].contains(code)
        }
    }

    /// The tries after a first one that failed in `seconds`. One that failed quickly is asked twice more, the second
    /// time on another model on Murmur Cloud. One that ran out of time already kept you waiting a minute: once more,
    /// at once.
    static func tries(after seconds: Double, cloud: Bool) -> [Try] {
        if seconds > 30 { return [Try(pause: 0, otherModel: cloud)] }
        return [Try(pause: 1, otherModel: false), Try(pause: 3, otherModel: cloud)]
    }

    /// Another model Murmur Cloud offers, for when `model` doesn't answer.
    static func otherModel(than model: String, offered: [String]) -> String? {
        ["glm5.3-flash", "deepseekv4.1-flash-1214", "gemma4"].first {
            $0 != model && (offered.isEmpty || offered.contains($0))
        }
    }
}
