import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(IOKit)
import IOKit
#endif

/// Murmur Cloud: Murmur's optional free plan (cloud/ in this repo is its server). Sign in with an email code; then
/// dictation can go to Sarvam's speech-to-text, and commands and dictation cleanup to Sarvam 105B, through Murmur
/// Cloud, within a free monthly allowance, with no model to download. Murmur works fully without it.
///
/// Only those two: what you say to dictate, and a command (with what Murmur reads on the screen to carry it out). Your
/// files, the search index and memory stay on this Mac and never go to Murmur Cloud (meeting notes use it when commands
/// do, unless another AI is picked for them): the memory reader and
/// screen vision use a model on this Mac or your own key (`RouterChoice.allowedForPrivateWork`).
///
/// The sign-in token lives only in the Keychain (`tokenAccount`), is sent only to `base` (https, or http://127.0.0.1
/// for a local test server), and is never logged.
public enum MurmurCloud {
    /// The Keychain account the sign-in token is kept under (and `RouterChoice.cloud.keyAccount`).
    public static let tokenAccount = "murmur-cloud"

    /// Murmur Cloud itself.
    public static let production = URL(string: "https://cloud.usemurmur.live")!

    /// Where Murmur Cloud is: `defaults write com.copico.Murmur murmurCloudURL https://…` for a test server. Only an
    /// https address, or http on this Mac (127.0.0.1 or localhost) for a server run with `wrangler dev`, is used:
    /// anything else falls back to Murmur Cloud itself, so the token never goes anywhere else or in the clear.
    public static var base: URL { resolveBase(UserDefaults.standard.string(forKey: "murmurCloudURL")) }

    static func resolveBase(_ text: String?) -> URL {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard !cleaned.isEmpty, let url = URL(string: cleaned), isAllowedBase(url) else { return production }
        return url
    }

    /// An address the token may be sent to: https with a host, or http to this Mac only.
    public static func isAllowedBase(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        if scheme == "https" { return true }
        return scheme == "http" && (host == "127.0.0.1" || host == "localhost")
    }

    /// A Sarvam endpoint ("/speech-to-text", "/v2/chat/completions"), through Murmur Cloud.
    public static func sarvam(_ path: String) -> URL {
        base.appendingPathComponent("sarvam").appendingPathComponent(String(path.drop { $0 == "/" }))
    }

    public static var token: String? { Keychain.get(tokenAccount).flatMap { $0.isEmpty ? nil : $0 } }
    public static var isSignedIn: Bool { token != nil }

    /// The email signed in with (shown in Settings; not a secret).
    public static var email: String? {
        get { UserDefaults.standard.string(forKey: "murmurCloudEmail") }
        set { UserDefaults.standard.set(newValue, forKey: "murmurCloudEmail") }
    }

    /// This install's own random id: Murmur Cloud counts devices per account by it. Not a hardware id.
    public static var device: String {
        if let id = UserDefaults.standard.string(forKey: "murmurCloudDevice"), id.count >= 8 { return id }
        let id = "mac-" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: "murmurCloudDevice")
        return id
    }

    /// This computer's signature for Murmur Cloud: the SHA-256 of a Murmur-only prefix and the Mac's hardware UUID
    /// (IOPlatformUUID), so the same Mac is the same computer after a reinstall or under another email (the allowance
    /// is per computer as well as per account). The UUID itself never leaves the Mac, and the hash can't be turned back
    /// into it or matched with any other app's. Without a UUID (not a Mac), the install's own id stands in.
    public static var machine: String {
        machineSignature(hardwareID() ?? "install:\(device)")
    }

    static func machineSignature(_ raw: String) -> String {
        "m1-" + SHA256.hash(Data("murmur-cloud-machine-v1:\(raw)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func hardwareID() -> String? {
        #if canImport(IOKit)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        return value?.isEmpty == false ? value : nil
        #else
        return nil
        #endif
    }

    // MARK: The allowance

    public struct Allowance: Equatable, Sendable {
        public let email: String?
        public let leftPercent: Int
        public let usedPaise: Int
        public let allowancePaise: Int
        public let speechMinutes: Int
        public let requests: Int
        /// "2027-01-01".
        public let renews: String

        public var usedUp: Bool { leftPercent <= 0 }

        /// "64% of this month's free allowance left · renews 1 Jan".
        public var summary: String {
            usedUp ? "This month's free allowance is used up · renews \(Self.pretty(renews))"
                : "\(leftPercent)% of this month's free allowance left · renews \(Self.pretty(renews))"
        }

        /// "12 min of dictation · 140 requests this month".
        public var usage: String {
            "\(speechMinutes) min of dictation · \(requests) \(requests == 1 ? "request" : "requests") this month"
        }

        public static func pretty(_ day: String) -> String {
            let input = DateFormatter()
            input.dateFormat = "yyyy-MM-dd"
            input.locale = Locale(identifier: "en_US_POSIX")
            input.timeZone = TimeZone(identifier: "UTC")
            guard let date = input.date(from: day) else { return day.isEmpty ? "next month" : day }
            let output = DateFormatter()
            output.dateFormat = "d MMM"
            output.locale = Locale(identifier: "en_GB")
            output.timeZone = TimeZone(identifier: "UTC")
            return output.string(from: date)
        }

        init?(_ json: [String: Any]) {
            guard let left = Self.int(json["leftPercent"]) else { return nil }
            email = json["email"] as? String
            leftPercent = max(0, min(100, left))
            usedPaise = Self.int(json["usedPaise"]) ?? 0
            allowancePaise = Self.int(json["allowancePaise"]) ?? 0
            speechMinutes = Self.int(json["speechMinutes"]) ?? 0
            requests = Self.int(json["requests"]) ?? 0
            renews = json["renews"] as? String ?? ""
        }

        private static func int(_ value: Any?) -> Int? {
            if let value = value as? Int { return value }
            if let value = value as? Double { return Int(value.rounded()) }
            if let value = value as? NSNumber { return value.intValue }
            return nil
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _lastAllowance: Allowance?

    /// The allowance as last seen (sign-in, Settings, a refusal): for the renewal date in messages.
    public static var lastAllowance: Allowance? {
        get { lock.withLock { _lastAllowance } }
        set {
            lock.withLock {
                _lastAllowance = newValue
                _outUntil = newValue?.usedUp == true ? Date().addingTimeInterval(outFor) : nil
            }
        }
    }

    nonisolated(unsafe) private static var _outUntil: Date?
    /// How long a "nothing left" is believed before Murmur Cloud is asked again (it renews, and it can be raised).
    static let outFor: TimeInterval = 3 * 3600

    /// Murmur Cloud said there's nothing left (your allowance for the month, or everyone's for the day): your own keys
    /// take over in commands and Live meanwhile (`CommandChoice`).
    public static var isOut: Bool { lock.withLock { _outUntil.map { $0 > Date() } ?? false } }

    /// The first day of next month, as Murmur Cloud counts months (India time), "2027-01-01".
    static func nextRenewal(after now: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 19_800)!   // UTC+5:30
        let parts = calendar.dateComponents([.year, .month], from: now)
        let year = parts.year ?? 2026, month = parts.month ?? 1
        return String(format: "%04d-%02d-01", month == 12 ? year + 1 : year, month == 12 ? 1 : month + 1)
    }

    // MARK: What went wrong, in words that say what to do

    /// Everything Murmur Cloud can refuse or fail with, as the app says it: never a raw error or JSON. `message` for
    /// Settings and answers; `brief` for the one-line pill.
    public struct Problem: LocalizedError, Equatable, Sendable {
        public enum Kind: String, Sendable {
            case offline, unreachable, notAvailable, emailNotSetUp, emailFailed, tooManyCodes, tooManyAccounts
            case throwawayEmail, badEmail, updateNeeded, codeWrong, codeExpired, codeTries, tooManyDevices
            case deviceSwitching, allowanceUsed, busy, signedOut, tooLong, notFound, other
        }

        public let kind: Kind
        public let message: String
        public let brief: String

        public var errorDescription: String? { message }

        /// Dictation and commands go back to this Mac's models for it (rather than failing).
        public var fallsBackToThisMac: Bool {
            [.offline, .unreachable, .notAvailable, .allowanceUsed, .busy, .signedOut].contains(kind)
        }

        init(_ kind: Kind, _ message: String, brief: String? = nil) {
            self.kind = kind
            self.message = message
            self.brief = brief ?? message
        }

        static let elsewhere = "Everything else in Murmur keeps working on this Mac."

        public static let offline = Problem(
            .offline, "You're offline. Connect to the internet and try again. " + elsewhere,
            brief: "Offline · Murmur Cloud needs the internet")
        public static let unreachable = Problem(
            .unreachable, "Can't reach Murmur Cloud right now. It may be down or not available yet. Try again later. "
                + elsewhere,
            brief: "Can't reach Murmur Cloud right now")
        public static let signedOut = Problem(
            .signedOut, "You've been signed out of Murmur Cloud, so dictation and commands are back on this Mac. Sign "
                + "in again in Commands & AI → Murmur Cloud to keep using it.",
            brief: "Signed out of Murmur Cloud · using this Mac")

        /// A failed request that never got an answer: offline, or the server can't be reached (down, not deployed,
        /// its name doesn't resolve, or its certificate is wrong).
        public static func network(_ error: Error) -> Problem {
            let offlineCodes: Set<URLError.Code> = [.notConnectedToInternet, .networkConnectionLost,
                                                    .dataNotAllowed, .internationalRoamingOff, .callIsActive]
            if let error = error as? URLError, offlineCodes.contains(error.code) { return .offline }
            return .unreachable
        }

        /// Murmur Cloud's answer (`status`, and its `{error: {code, message}}`), in the app's words.
        public static func from(status: Int, code: String?, message: String?, now: Date = Date()) -> Problem {
            switch code ?? "" {
            case "email_not_set_up":
                return Problem(.emailNotSetUp, "Murmur Cloud can't send sign-in emails yet, so you can't sign in right "
                    + "now. Try again later. " + elsewhere, brief: "Murmur Cloud sign-in isn't available yet")
            case "not_set_up":
                return Problem(.notAvailable, "Murmur Cloud isn't available yet. Try again later. " + elsewhere,
                               brief: "Murmur Cloud isn't available yet")
            case "email_failed":
                return Problem(.emailFailed, "Murmur Cloud couldn't send the email just now. Wait a minute, then ask "
                    + "for a new code.")
            case "too_many_codes":
                return Problem(.tooManyCodes, "Too many codes were asked for. Wait an hour, then ask for a new one.")
            case "too_many_tries":
                return Problem(.codeTries, "Too many sign-in tries from this network. Wait an hour, then try again.")
            case "too_many_accounts":
                return Problem(.tooManyAccounts, "Too many new Murmur Cloud accounts were made from this network "
                    + "today. Try again tomorrow.")
            case "throwaway_email":
                return Problem(.throwawayEmail, "Use an email address you keep: temporary inboxes can't sign in to "
                    + "Murmur Cloud.")
            case "bad_email":
                return Problem(.badEmail, "That doesn't look like an email address. Check it and try again.")
            case "bad_device":
                return Problem(.updateNeeded, "Update Murmur to the latest version, then try again.")
            case "bad_request" where status == 400:
                return Problem(.codeWrong, "Enter the six-digit code from the email.")
            case "code_wrong":
                return Problem(.codeWrong, "That code isn't right. Check the latest email from Murmur and try again.")
            case "code_expired":
                return Problem(.codeExpired, "That code has expired. Ask for a new one.")
            case "code_tries":
                return Problem(.codeTries, "Too many wrong codes. Ask for a new one.")
            case "too_many_devices":
                return Problem(.tooManyDevices, "This account is already signed in on as many devices as it allows. "
                    + "Sign out of Murmur Cloud on one of them, then try again.")
            case "device_switching":
                return Problem(.deviceSwitching, "This Mac has already signed in with two Murmur Cloud accounts this "
                    + "month. Sign in with one of those, or wait until next month.")
            case "allowance_used":
                return allowanceUsed(now: now)
            case "busy":
                return busy
            case "signed_out":
                return .signedOut
            case "too_long":
                return Problem(.tooLong, "That was too long to send to Murmur Cloud in one piece. Try a shorter one.",
                               brief: "Too long for Murmur Cloud · try a shorter one")
            case "not_found":
                return Problem(.notFound, "Murmur Cloud doesn't offer that yet. Update Murmur, or try again later.")
            default:
                break
            }
            switch status {
            case 401: return .signedOut
            case 402: return allowanceUsed(now: now)
            case 429: return Problem(.other, "Murmur Cloud is getting too many requests right now. Wait a minute and "
                + "try again.", brief: "Murmur Cloud is busy · try again in a minute")
            case 502, 503, 504, 521, 522, 523, 524, 530:
                // The server's own refusals carry a code (above); these come from what's in front of it.
                return .unreachable
            default: break
            }
            // Something Murmur Cloud passed on from Sarvam: its words, when they're words.
            if let text = message?.trimmingCharacters(in: .whitespacesAndNewlines), readable(text) {
                return Problem(.other, "Murmur Cloud: \(text)", brief: "Murmur Cloud couldn't do that")
            }
            return Problem(.other, "Murmur Cloud had a problem. Try again in a moment.",
                           brief: "Murmur Cloud had a problem · try again")
        }

        static func allowanceUsed(now: Date = Date()) -> Problem {
            let day = Allowance.pretty(lastAllowance?.renews.isEmpty == false ? lastAllowance!.renews
                                                                                : nextRenewal(after: now))
            return Problem(.allowanceUsed, "Your free Murmur Cloud allowance for this month is used up. It renews on "
                + "\(day). Until then, Murmur uses the models on this Mac, or your own Claude, OpenAI or Sarvam key if you add one.",
                brief: "Murmur Cloud allowance used up until \(day)")
        }

        static let busy = Problem(.busy, "Murmur Cloud has reached today's limit for everyone. It's back tomorrow; "
            + "until then, Murmur uses the models on this Mac.", brief: "Murmur Cloud at today's limit · back tomorrow")

        /// A message worth showing as it is: short plain words, not JSON, HTML or a stack.
        static func readable(_ text: String) -> Bool {
            !text.isEmpty && text.count <= 240 && !text.hasPrefix("{") && !text.hasPrefix("[") && !text.hasPrefix("<")
                && !text.contains("\n")
        }
    }

    /// The problem in a Murmur Cloud reply's body (`{error: {code, message}}`), whatever shape the body is.
    public static func problem(in data: Data, status: Int) -> Problem {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = json?["error"] as? [String: Any]
        return Problem.from(status: status, code: error?["code"] as? String,
                            message: (error?["message"] as? String) ?? (json?["error"] as? String))
    }

    /// A refusal's own words from Sarvam-shaped errors ({error: {message}}).
    public static func message(in data: Data) -> String? {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (json?["error"] as? [String: Any])?["message"] as? String
    }

    // MARK: Signing in and out

    /// Why the sign-in ended: you signed out, the token stopped working (expired, or this device was removed), or the
    /// account was deleted.
    public enum SessionEnd: String, Sendable {
        case signedOut, expired, deleted

        /// What the app tells you.
        public var note: String {
            switch self {
            case .signedOut: return "Signed out of Murmur Cloud. Dictation and commands now run on this Mac."
            case .expired: return Problem.signedOut.message
            case .deleted: return "Your Murmur Cloud account is deleted. Dictation and commands now run on this Mac."
            }
        }
    }

    /// Posted (on the main queue) when the sign-in ends; `userInfo["reason"]` is a `SessionEnd`'s raw value. The app
    /// moves dictation back to this Mac and says why.
    public static let sessionEnded = Notification.Name("MurmurCloud.sessionEnded")

    /// Sends a sign-in code to the address.
    public static func sendCode(to email: String) async throws {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard looksLikeEmail(address) else { throw Problem.from(status: 400, code: "bad_email", message: nil) }
        _ = try await send("auth/start", body: ["email": address, "device": device, "machine": machine])
    }

    /// Checks the code; signed in when it's right. Returns this month's allowance.
    @discardableResult
    public static func signIn(email: String, code: String) async throws -> Allowance? {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = String(code.filter(\.isNumber))
        guard digits.count == 6 else { throw Problem.from(status: 400, code: "bad_request", message: nil) }
        let json = try await send("auth/verify", body: ["email": address, "code": digits, "device": device, "machine": machine])
        guard let token = json["token"] as? String, !token.isEmpty, Keychain.set(tokenAccount, token) else {
            throw Problem(.other, "Murmur Cloud didn't sign you in. Try again.")
        }
        Self.email = json["email"] as? String ?? address
        let allowance = Allowance(json)
        lastAllowance = allowance
        return allowance
    }

    /// Signs out: forgets the token here at once (dictation and commands go back to this Mac), and tells Murmur Cloud
    /// to remove this device, in the background (best effort: offline, the token is forgotten all the same).
    public static func signOut() {
        let saved = Self.token
        endSession(.signedOut)
        guard let saved else { return }
        Task.detached {
            _ = try? await Self.send("auth/signout", token: saved, timeout: 8)
        }
    }

    /// Deletes the Murmur Cloud account (its devices and usage) on the server, then signs out here.
    public static func deleteAccount() async throws {
        guard let token else { throw Problem.signedOut }
        do {
            _ = try await send("account/delete", token: token)
        } catch let problem as Problem where problem.kind == .signedOut {
            // The token had already stopped working: nothing to delete it with. Signed out here; say so.
            throw Problem(.signedOut, "Your Murmur Cloud sign-in had already expired, so the account couldn't be "
                + "deleted from here. Sign in again, then delete it.")
        }
        endSession(.deleted)
    }

    /// This month's allowance, as Murmur Cloud counts it. A sign-in that no longer works ends here (and says so).
    public static func refresh() async throws -> Allowance {
        guard let token else { throw Problem.signedOut }
        let json = try await send("me", method: "GET", token: token, timeout: 15)
        guard let allowance = Allowance(json) else { throw Problem(.other, "Murmur Cloud had a problem. Try again.") }
        lastAllowance = allowance
        return allowance
    }

    /// This month's allowance; nil when signed out or it can't be checked.
    public static func allowance() async -> Allowance? {
        try? await refresh()
    }

    /// What every Murmur Cloud refusal passes through on its way to the user (commands, dictation, Settings): a
    /// sign-in that no longer works ends here, once, so nothing keeps sending a dead token.
    public static func noted(_ problem: Problem) -> Problem {
        if problem.kind == .signedOut, isSignedIn { endSession(.expired) }
        if [.allowanceUsed, .busy].contains(problem.kind) { lock.withLock { _outUntil = Date().addingTimeInterval(outFor) } }
        return problem
    }

    private static let endLock = NSLock()

    /// Forgets the sign-in on this Mac: the token from the Keychain, the email, and Murmur Cloud as the commands'
    /// model. Dictation's model is the app's (it follows `sessionEnded`).
    static func endSession(_ reason: SessionEnd) {
        let ended: Bool = endLock.withLock {
            let had = token != nil
            Keychain.set(tokenAccount, "")
            return had || reason != .expired
        }
        email = nil
        lastAllowance = nil
        if RouterChoice.current == .cloud { RouterChoice.current = .local }
        guard ended else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: sessionEnded, object: nil, userInfo: ["reason": reason.rawValue])
        }
    }

    /// The shape of an address (Murmur Cloud checks it properly).
    public static func looksLikeEmail(_ text: String) -> Bool {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.count <= 200 && address.range(of: #"^[^\s@]+@[^\s@]+\.[A-Za-z]{2,}$"#,
                                                       options: .regularExpression) != nil
    }

    /// One request to Murmur Cloud: JSON in and out, the token (when there is one) only ever to `base`. Throws a
    /// `Problem` for anything but a 200.
    private static func send(_ path: String, method: String = "POST", body: [String: String]? = nil,
                             token: String? = nil, timeout: TimeInterval = 20) async throws -> [String: Any] {
        let url = base.appendingPathComponent(path)
        guard isAllowedBase(url) else { throw Problem.unreachable }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body ?? [:])
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw Problem.network(error)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let refusal = problem(in: data, status: status)
            throw token == nil ? refusal : noted(refusal)
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}
