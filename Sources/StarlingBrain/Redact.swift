// Port of starling/redact.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): scrub credentials from text before it is shown or logged.
//
// Provider gateways sometimes echo the request back in an error: the key in a `?key=` query, an
// `Authorization: Bearer ...` header, or the raw key in a message. `redact` replaces every configured key value (the env
// vars the brain reads keys from) and common token shapes with `[redacted]`, and keeps the rest (status codes, error
// types, plain messages) so errors stay useful.
//
// The patterns are the Python ones written for ICU: Python's `\s`, `\S` and `\b` are spelled out (STPyRe.s, .notS,
// .wordStart, .wordEnd) so they match the same characters.

import Foundation
import StarlingCore

/// A Swift error that carries what Python's `error_text` reads from an exception: `type(exc).__name__`, `str(exc)` and,
/// for an HTTP error, the host of its request.
public protocol STPyError: Error {
    var pyTypeName: String { get }
    var pyMessage: String { get }
    var requestHost: String? { get }
}

extension STPyError {
    public var requestHost: String? { nil }
}

extension STPyValueError: STPyError {
    public var pyTypeName: String { "ValueError" }
    public var pyMessage: String { description }
}

extension STPyJSONError: STPyError {
    public var pyTypeName: String { "JSONDecodeError" }
    public var pyMessage: String { description }
}

/// Module-level names of starling/redact.py.
public enum STRedact {
    public static let mark = "[redacted]"

    /// redact() looks at this much of a text and drops the rest.
    public static let maxScan = 64 * 1024

    static let secretSuffixes = ["_API_KEY", "_KEY", "_TOKEN", "_SECRET"]
    static let minSecretLen = 8  // shorter values are not keys and would scrub ordinary words

    private static let lock = NSLock()
    nonisolated(unsafe) private static var extraEnvs: Set<String> = []

    /// Where env vars are read (the process environment; tests may swap it).
    nonisolated(unsafe) public static var environment: () -> [String: String] = { ProcessInfo.processInfo.environment }

    /// Auth schemes beyond Bearer/Basic (compat gateways echo these back).
    static let authSchemes = "(?:Token|ApiKey|API-Key|OAuth|Digest|Negotiate|Hawk|Mutual|HOBA"
        + "|MAC|HMAC|AWS4-HMAC-SHA256|SCRAM-SHA-[0-9]+)"

    static let S = STPyRe.s
    static let sb = STPyRe.sBody
    static let WS = STPyRe.wordStart
    static let WE = STPyRe.wordEnd

    static let token = STPyRe(STPyRe.notS + "+")

    static let patterns: [(STPyRe, String)] = [
        // Authorization: Bearer <token>, Basic <token>
        (STPyRe(WS + "(Bearer|Basic)" + S + "+[A-Za-z0-9._~+/=\\-]{6,}", ignoreCase: true), "\\1 " + mark),
        // Authorization: <scheme> <token>: scrub the token, keep the scheme word.
        (STPyRe("(authorization\"?" + S + "*[:=]" + S + "*\"?" + authSchemes + S + "+)[^" + sb + "\"',;\\&\\}]{6,}",
                ignoreCase: true), "\\1" + mark),
        // Authorization: a scheme not listed above: nothing of the value survives.
        (STPyRe("(authorization\"?" + S + "*[:=]" + S + "*\"?)"
                + "(?!" + S + "*(?:(?:Bearer|Basic)|" + authSchemes + ")" + WE + ")[^\\r\\n\"']+", ignoreCase: true),
         "\\1" + mark),
        // ?key=... &api_key=... &access_token=..., and the signature of a signed URL.
        (STPyRe("([?\\&;](?:key|api[_\\-]?key|apikey|access[_\\-]?token|token|secret|sig|signature"
                + "|x-amz-signature|x-amz-security-token|x-amz-credential|x-goog-signature|x-goog-credential)=)"
                + "[^\\&" + sb + "\"'<>]+", ignoreCase: true), "\\1" + mark),
        // api-key: ..., x-api-key=..., "api_key": "...", Authorization: <raw token>
        (STPyRe("((?:x-goog-api-key|x-api-key|api[_\\-]?key|access[_\\-]?token|authorization)\"?" + S + "*[:=]" + S
                + "*\"?)(?!Bearer" + WE + "|Basic" + WE + "|" + authSchemes + WE + ")[^" + sb + "\"',;\\&\\}]{6,}",
                ignoreCase: true), "\\1" + mark),
        // Signature=... outside a query, and Azure connection-string secrets.
        (STPyRe("(" + WS + "(?:signature|accountkey|sharedaccesskey|sharedaccesssignature)\"?" + S + "*=" + S
                + "*\"?)[^" + sb + "\"',;\\&\\}]{6,}", ignoreCase: true), "\\1" + mark),
        // OpenAI, OpenRouter, Anthropic, DashScope style: sk-..., sk-or-v1-..., sk-ant-...
        (STPyRe(WS + "sk-[A-Za-z0-9_\\-]{8,}"), mark),
        // Slack tokens: xoxb- (bot), xoxp- (user), xoxa-, xoxo-, xoxs-, xoxr-
        (STPyRe(WS + "xox[abposr]-[A-Za-z0-9\\-]{8,}"), mark),
        // Vercel AI Gateway keys
        (STPyRe(WS + "vck_[A-Za-z0-9_\\-]{16,}"), mark),
        // Google API keys
        (STPyRe(WS + "AIza[0-9A-Za-z_\\-]{30,}"), mark),
        // JWTs: three base64url segments, the first carrying the {"alg"... header (eyJ...)
        (STPyRe(WS + "eyJ[A-Za-z0-9_\\-]{8,}\\.[A-Za-z0-9_\\-]{4,}\\.[A-Za-z0-9_\\-]{4,}"), mark),
    ]

    /// `remember_env(name)`: treat env var `name` as holding a secret from now on.
    public static func rememberEnv(_ name: String) {
        guard !name.isEmpty else { return }
        lock.lock()
        extraEnvs.insert(name)
        lock.unlock()
    }

    /// Forget every name `rememberEnv` added (tests).
    static func resetRememberedEnvs() {
        lock.lock()
        extraEnvs.removeAll()
        lock.unlock()
    }

    static func secretEnvNames(_ env: [String: String]) -> Set<String> {
        var names = Set(STConfig.defaultKeyEnvs.flatMap(\.1))
        lock.lock()
        names.formUnion(extraEnvs)
        lock.unlock()
        for k in env.keys where secretSuffixes.contains(where: { STPy.endsWith(k.uppercased(), $0) }) {
            names.insert(k)
        }
        return names
    }

    private static let appSecretLock = NSLock()
    nonisolated(unsafe) private static var _appSecrets: Set<String> = []

    /// Murmur: scrub `value` (a key the app handed over, from its Keychain) from errors and logs too, as the
    /// environment's keys are.
    public static func rememberSecret(_ value: String) {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard STPy.len(v) >= minSecretLen else { return }
        appSecretLock.lock(); _appSecrets.insert(v); appSecretLock.unlock()
    }

    /// `configured_secrets()`: values of every key env var that is set, longest first (and the app's keys).
    public static func configuredSecrets() -> [String] {
        let env = environment()
        appSecretLock.lock()
        let app = _appSecrets
        appSecretLock.unlock()
        let values = Set(secretEnvNames(env).map { env[$0] ?? "" }).union(app)
        return values.filter { STPy.len($0) >= minSecretLen }.sorted { STPy.len($0) > STPy.len($1) }
    }

    /// `urllib.request.getproxies_environment()`: scheme -> proxy URL, lowercase names winning.
    static func proxies(_ env: [String: String]) -> [String: String] {
        var proxies: [String: String] = [:]
        var environment: [(String, String, String)] = []
        for (name, value) in env {
            let u = Array(name.unicodeScalars)
            guard u.count > 5, u[u.count - 6] == "_", STPy.lower(STPy.slice(name, -5)) == "proxy" else { continue }
            let proxyName = STPy.lower(STPy.slice(name, 0, -6))
            environment.append((name, value, proxyName))
            if !value.isEmpty { proxies[proxyName] = value }
        }
        if env["REQUEST_METHOD"] != nil { proxies.removeValue(forKey: "http") }
        for (name, value, proxyName) in environment where STPy.slice(name, -6) == "_proxy" {
            if !value.isEmpty { proxies[proxyName] = value } else { proxies.removeValue(forKey: proxyName) }
        }
        return proxies
    }

    /// `proxy_passwords()`: passwords in the proxies this process would use (the *_PROXY env vars), raw and
    /// percent-decoded, so an error that quotes one outside a URL is still scrubbed.
    public static func proxyPasswords() -> [String] {
        var out = Set<String>()
        for url in proxies(environment()).values {
            guard let parts = try? STPy.urlsplit(STPy.contains(url, "://") ? url : "//" + url) else { continue }
            if let password = parts.password, !password.isEmpty {
                out.insert(password)
                out.insert(STPy.unquote(password))
            }
        }
        return out.sorted(by: STConfig.pyLess)
    }

    /// user:password@ in a URL: scrub from the first :// to the last "@" of the whitespace-free token.
    static func scrubUrlCredentials(_ token: String) -> String {
        let start = STPy.find(token, "://")
        if start < 0 { return token }
        let at = STPy.rfind(token, "@")
        if at < start + 3 { return token }
        return STPy.slice(token, 0, start) + "://" + mark + STPy.slice(token, at)
    }

    /// `redact(text, extra)`: `text` with configured key values, the passwords of the proxies in use, `extra` values,
    /// URL credentials and token shapes scrubbed.
    public static func redact(_ input: String, extra: [String] = []) -> String {
        if input.isEmpty { return input }
        var text = STPy.slice(input, 0, maxScan)
        // Longest first across ALL sources: replacing a short prefix value first would leave the tail of a longer
        // secret it prefixes visible.
        let candidates = proxyPasswords() + extra
        let values = Set(configuredSecrets() + candidates.filter { !$0.isEmpty && STPy.len($0) >= minSecretLen })
            .sorted { STPy.len($0) > STPy.len($1) }
        for value in values where STPy.contains(text, value) {
            text = STPy.replace(text, value, mark)
        }
        if STPy.contains(text, "://") {
            text = token.sub(text) { scrubUrlCredentials($0.group()!) }
        }
        for (pattern, repl) in patterns {
            text = pattern.sub(text, template: repl)
        }
        return text
    }

    // A run of key characters, or one with a "****" mask in it. "+", "/" and "=" belong to the run too.
    static let keyishRun = STPyRe("(?<![A-Za-z0-9_\\-*+/=])[A-Za-z0-9_\\-*+/=]{12,}(?![A-Za-z0-9_\\-*+/=])")
    static let longPiece = 16  // a key's random part; model ids, UUIDs and dates split shorter
    static let base64Min = 20  // alphanumerics in a base64 secret (AWS: 40, Azure AccountKey: 86)

    // Ids a user quotes to a provider's support: never secrets, always kept.
    static let supportId = STPyRe("(?:req_|gen-)[A-Za-z0-9]", ignoreCase: true)
    // A value right after one of these labels is a request or trace id, however random it looks.
    static let idLabel = STPyRe(
        WS + "(?:request[" + sb + "_\\-]?id|cf[" + sb + "_\\-]?ray|trace[" + sb + "_\\-]?id|trace|correlation["
            + sb + "_\\-]?id)[\"']?" + S + "*(?:[:=]|is)?" + S + "*[\"'`\\(]?" + S + "*(?=\\n?\\z)",
        ignoreCase: true)

    /// `_looks_random(piece)`
    static func looksRandom(_ piece: String) -> Bool {
        let u = Array(piece.unicodeScalars)
        if u.count < longPiece { return false }
        let digits = u.filter(STPy.isDigit).count
        let letters = u.filter(STPy.isAlpha).count
        return digits >= 2 && letters >= 2 && Set(u).count >= 10
    }

    /// `_looks_base64(run)`
    static func looksBase64(_ run: String) -> Bool {
        let compact = run.unicodeScalars.filter(STPy.isAlnum)
        if compact.count < base64Min || !looksRandom(STPy.string(compact)) { return false }
        let kinds: [Character] = compact.map { STPy.isDigit($0) ? "d" : STPy.isUpper($0) ? "u" : "l" }
        var switches = 0
        for i in 1..<kinds.count where kinds[i] != kinds[i - 1] { switches += 1 }
        return Double(switches) >= 0.3 * Double(compact.count)
    }

    static func isSupportId(_ m: STPyMatch) -> Bool {
        let run = m.group()!
        if supportId.match(run) != nil { return true }
        return idLabel.search(m.before(40)) != nil
    }

    static func scrubKeyish(_ m: STPyMatch) -> String {
        let run = m.group()!
        if isSupportId(m) { return run }
        if STPy.contains(run, "****"), run.unicodeScalars.contains(where: { $0.value < 0x80 && STPy.isAlnum($0) }) {
            return mark  // a masked key: what is left of it still identifies it
        }
        let pieces = run.split(omittingEmptySubsequences: false) { "-_*+/=".contains($0) }.map(String.init)
        if pieces.contains(where: looksRandom) { return mark }
        if run.contains(where: { "+/=".contains($0) }) && looksBase64(run) { return mark }
        return run
    }

    /// `scrub_long_tokens(text)`: key-like tokens of no known shape scrubbed (a long random-looking piece, a base64
    /// secret, a "****"-masked key); request and trace ids a user needs for support are kept.
    public static func scrubLongTokens(_ text: String) -> String {
        if text.isEmpty { return text }
        return keyishRun.sub(STPy.slice(text, 0, maxScan), scrubKeyish)
    }

    /// `redact_provider_text(text, extra)`: `redact`, then `scrub_long_tokens`: for a provider's error message.
    public static func redactProviderText(_ text: String, extra: [String] = []) -> String {
        scrubLongTokens(redact(text, extra: extra))
    }

    // A URL runs to the next space or quote.
    static let url = STPyRe(WS + "[A-Za-z][A-Za-z0-9+.\\-]*://[^" + sb + "'\"<>]+")

    /// `_url_end(url)`: where `url` (as the URL pattern matched it) really ends.
    static func urlEnd(_ url: String) -> Int {
        let u = Array(url.unicodeScalars)
        var end = u.count
        let hostStart = STPy.find(url, "://") + 3
        let hostEnds = ["/", "?", "#"].map { STPy.find(url, $0, hostStart) }.filter { $0 >= 0 }
        let hostEnd = hostEnds.min() ?? end
        let parens = ["(", ")"].map { STPy.find(url, $0, hostStart, hostEnd) }.filter { $0 >= 0 }
        if let paren = parens.min() { end = paren }
        var openAt: [Int] = []
        for i in 0..<end {
            if u[i] == "(" {
                openAt.append(i)
            } else if u[i] == ")" {
                if !openAt.isEmpty {
                    openAt.removeLast()
                } else {
                    end = i
                    break
                }
            }
        }
        if let first = openAt.first, first < end { end = first }
        while end > 0, ".,;:!?".unicodeScalars.contains(u[end - 1]) { end -= 1 }
        return end
    }

    /// `_url_origin(match)`: a URL cut to scheme://host[:port] (no user, password, path or query); text after the URL's
    /// real end is kept as is.
    static func urlOrigin(_ whole: String) -> String {
        let end = urlEnd(whole)
        var link = STPy.slice(whole, 0, end)
        var tail = STPy.slice(whole, end)
        if !tail.isEmpty, STPy.contains(tail, "://") {
            tail = url.sub(tail) { urlOrigin($0.group()!) }
        }
        let schemeEnd = STPy.find(link, "://")
        let at = STPy.rfind(link, "@")
        if at > schemeEnd {
            link = STPy.slice(link, 0, schemeEnd + 3) + STPy.slice(link, at + 1)
        }
        let parts: STPySplitResult
        let port: Int?
        do {
            parts = try STPy.urlsplit(link)
            port = try parts.port()
        } catch {
            return "[url]" + tail
        }
        guard let host = parts.hostname else { return "[url]" + tail }
        let rest = !STPy.strip(parts.path, "/").isEmpty || !parts.query.isEmpty || !parts.fragment.isEmpty ? "/…" : ""
        let portText = port.map { $0 != 0 ? ":\($0)" : "" } ?? ""
        return "\(parts.scheme)://\(host)\(portText)\(rest)\(tail)"
    }

    /// `error_text(exc, limit)` for a Swift error: its Python name, message and request host when it is an `STPyError`,
    /// else its type name and description.
    public static func errorText(_ error: Error, limit: Int = 300) -> String {
        if let e = error as? STPyError {
            return errorText(name: e.pyTypeName, detail: e.pyMessage, host: e.requestHost, limit: limit)
        }
        let name = String(describing: type(of: error))
        let detail = String(describing: error)
        return errorText(name: name, detail: detail, host: nil, limit: limit)
    }

    /// `error_text(exc, limit)`: one line that names what went wrong, safe to show and log. Keys, proxy passwords and
    /// token shapes are scrubbed before the text is cut; every URL is cut to its scheme and host; a network error that
    /// names no host gets the host it was talking to; a reply that was not JSON says so. Line breaks become spaces.
    public static func errorText(name: String, detail rawDetail: String, host: String?, limit: Int = 300) -> String {
        var detail = STPy.strip(rawDetail)
        if name == "JSONDecodeError" { detail = "the reply was not valid JSON (\(detail))" }
        var text = name == "ProviderError" && !detail.isEmpty ? detail : !detail.isEmpty ? "\(name): \(detail)" : name
        if let host, !host.isEmpty, !STPy.contains(detail, host) { text += " (\(host))" }
        text = url.sub(redact(text)) { urlOrigin($0.group()!) }
        return STPy.slice(STPy.split(text).joined(separator: " "), 0, limit)
    }
}
