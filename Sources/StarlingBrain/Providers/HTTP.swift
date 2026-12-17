// Port of starling/providers/_http.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Small shared HTTP helpers for adapters (one HTTP client, no vendor SDKs).
//
// The Python uses httpx; this is URLSession (FoundationNetworking on Linux) behind a small `HTTPTransport` protocol,
// so a test or the app can hand in its own (`STProvidersHTTP.transport`) and see every request whole. What httpx does
// that the adapters rely on is kept: `user-agent: starling/0.1` on the pooled client; no proxy for a loopback base URL
// (`trust_env=False`), the system's otherwise; redirects not followed; a compact JSON body with
// `content-type: application/json`; `aiter_lines` (incremental UTF-8 with U+FFFD for bad bytes, `str.splitlines`
// line ends, a trailing CR held until the next chunk); httpx's error class names for transport failures.
//
// Differences: URLSession has one idle timeout (the read timeout, 60 s by default: it also bounds the connect, where
// httpx gives that 10 s); it adds `Accept-Encoding` and decompresses; one pooled session per base URL (Swift has no
// event loop to key it by).

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `httpx.Timeout(connect=10.0, read=60.0, write=30.0, pool=10.0)`
public struct HTTPTimeout: Equatable, Sendable {
    public var connect: Double
    public var read: Double
    public var write: Double
    public var pool: Double

    public init(connect: Double, read: Double, write: Double, pool: Double) {
        self.connect = connect
        self.read = read
        self.write = write
        self.pool = pool
    }

    /// `httpx.Timeout(t)`
    public static func all(_ t: Double) -> HTTPTimeout { HTTPTimeout(connect: t, read: t, write: t, pool: t) }
}

/// The httpx exception classes a request can raise.
public enum HTTPErrorKind: String, Sendable, CaseIterable {
    case connectError = "ConnectError"
    case connectTimeout = "ConnectTimeout"
    case readTimeout = "ReadTimeout"
    case writeTimeout = "WriteTimeout"
    case poolTimeout = "PoolTimeout"
    case readError = "ReadError"
    case writeError = "WriteError"
    case remoteProtocolError = "RemoteProtocolError"
    case localProtocolError = "LocalProtocolError"
    case proxyError = "ProxyError"
    case unsupportedProtocol = "UnsupportedProtocol"
    case invalidURL = "InvalidURL"
    case decodingError = "DecodingError"
    case httpStatusError = "HTTPStatusError"
}

/// An httpx exception: its class, its message and the host of the request it carries.
public struct HTTPError: Error, STPyError, Equatable, CustomStringConvertible, Sendable {
    public var kind: HTTPErrorKind
    public var message: String
    public var host: String?

    public init(_ kind: HTTPErrorKind, _ message: String, url: String) {
        self.kind = kind
        self.message = message
        self.host = STProvidersHTTP.host(url)
    }

    public var pyTypeName: String { kind.rawValue }
    public var pyMessage: String { message }
    public var requestHost: String? { host }
    public var description: String { message }
}

/// One request as it goes on the wire.
public struct HTTPRequest: Sendable {
    public var method: String
    public var url: String
    /// The client's headers (`user-agent`) first, then the request's.
    public var headers: [(String, String)]
    public var body: Data
    public var timeout: HTTPTimeout
    /// httpx `trust_env`: use the proxy settings (false for a loopback base URL).
    public var trustEnv: Bool

    public func header(_ name: String) -> String? {
        headers.first { $0.0.lowercased() == name.lowercased() }?.1
    }
}

/// A response whose headers have arrived; the body streams.
public final class HTTPResponse: @unchecked Sendable {
    public let statusCode: Int
    public let headers: [(String, String)]
    public let url: String
    public let body: AsyncThrowingStream<Data, Error>

    public init(statusCode: Int, headers: [(String, String)], url: String, body: AsyncThrowingStream<Data, Error>) {
        self.statusCode = statusCode
        self.headers = headers
        self.url = url
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.0.lowercased() == name.lowercased() }?.1
    }

    /// `response.is_success`
    public var isSuccess: Bool { (200..<300).contains(statusCode) }

    /// `await response.aread()`
    public func aread() async throws -> Data {
        var out = Data()
        for try await chunk in body { out.append(chunk) }
        return out
    }

    /// `response.aiter_lines()`
    public func lines() -> HTTPLines { HTTPLines(body: body) }
}

/// `aiter_lines()` over a response body.
public struct HTTPLines: AsyncSequence {
    public typealias Element = String
    let body: AsyncThrowingStream<Data, Error>

    public struct AsyncIterator: AsyncIteratorProtocol {
        var body: AsyncThrowingStream<Data, Error>.AsyncIterator
        var text = UTF8Decoder()
        var lines = LineDecoder()
        var ready: [String] = []
        var ended = false

        public mutating func next() async throws -> String? {
            while true {
                if !ready.isEmpty { return ready.removeFirst() }
                if ended { return nil }
                if let chunk = try await body.next() {
                    let t = text.decode([UInt8](chunk))
                    if !t.isEmpty { ready += lines.decode(t) }
                } else {
                    ended = true
                    let t = text.flush()
                    if !t.isEmpty { ready += lines.decode(t) }
                    ready += lines.flush()
                }
            }
        }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(body: body.makeAsyncIterator()) }
}

/// A complete response (`await client.post(...)`).
public struct HTTPFullResponse: Sendable {
    public var statusCode: Int
    public var headers: [(String, String)]
    public var url: String
    public var content: Data

    public func header(_ name: String) -> String? {
        headers.first { $0.0.lowercased() == name.lowercased() }?.1
    }

    public var isSuccess: Bool { (200..<300).contains(statusCode) }

    /// `response.text`
    public var text: String { STProvidersHTTP.decodeUTF8([UInt8](content)) }

    /// `response.json()` as Python reads it.
    public func jsonValue() throws -> PyValue { try STProvidersPyjson.loads(bytes: content) }

    /// `response.json()` as the brain's JSON value.
    public func json() throws -> STPyJSON { STProvidersPyjson.toPyJSON(try jsonValue()) }

    /// `response.raise_for_status()` with httpx's message.
    public func raiseForStatus() throws {
        if isSuccess { return }
        let errorType: String
        switch statusCode / 100 {
        case 1: errorType = "Informational response"
        case 3: errorType = "Redirect response"
        case 4: errorType = "Client error"
        case 5: errorType = "Server error"
        default: errorType = "Invalid status code"
        }
        let reason = HTTPURLResponse.localizedString(forStatusCode: statusCode).capitalized
        var message = "\(errorType) '\(statusCode) \(STProvidersHTTP.reasonPhrase(statusCode) ?? reason)' for url '\(url)'\n"
        if (300..<400).contains(statusCode), let location = header("location") {
            message += "Redirect location: '\(location)'\n"
        }
        message += "For more information check: https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/\(statusCode)"
        throw HTTPError(.httpStatusError, message, url: url)
    }
}

/// What sends requests: URLSession by default, a stub in tests, or whatever the app hands in.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// An `httpx.AsyncClient`: its default headers, timeout and proxy use, over a transport.
public struct HTTPClient: Sendable {
    public let transport: HTTPTransport
    public var headers: [(String, String)]
    public var timeout: HTTPTimeout
    public var trustEnv: Bool
    let identity: ObjectIdentifier?

    public init(transport: HTTPTransport, headers: [(String, String)] = [("user-agent", STProvidersHTTP.userAgent)],
                timeout: HTTPTimeout = STProvidersHTTP.defaultTimeout, trustEnv: Bool = true)
    {
        self.transport = transport
        self.headers = headers
        self.timeout = timeout
        self.trustEnv = trustEnv
        self.identity = (transport as AnyObject?).map(ObjectIdentifier.init)
    }

    /// The same pooled client (`a is b`).
    public func same(_ other: HTTPClient) -> Bool { identity != nil && identity == other.identity }

    func build(_ method: String, _ url: String, _ extra: [(String, String)], json: PyValue?, timeout: HTTPTimeout?)
        -> HTTPRequest
    {
        var all: [(String, String)] = []
        for (k, v) in headers + extra {
            if let i = all.firstIndex(where: { $0.0.lowercased() == k.lowercased() }) { all[i].1 = v } else {
                all.append((k, v))
            }
        }
        var body = Data()
        if let json {
            if !all.contains(where: { $0.0.lowercased() == "content-type" }) {
                all.append(("content-type", "application/json"))
            }
            body = Data(STProvidersPyjson.dumps(json).utf8)
        }
        return HTTPRequest(method: method, url: url, headers: all, body: body, timeout: timeout ?? self.timeout,
                           trustEnv: trustEnv)
    }

    /// `client.stream(method, url, headers=..., json=...)`: the response once its headers are in.
    public func stream(_ method: String, _ url: String, headers: [(String, String)], json: PyValue?) async throws
        -> HTTPResponse
    {
        try await transport.send(build(method, url, headers, json: json, timeout: nil))
    }

    /// `await client.request(...)`: the whole response.
    public func request(_ method: String, _ url: String, headers: [(String, String)] = [], json: PyValue? = nil,
                        timeout: HTTPTimeout? = nil) async throws -> HTTPFullResponse
    {
        let resp = try await transport.send(build(method, url, headers, json: json, timeout: timeout))
        let content = try await resp.aread()
        return HTTPFullResponse(statusCode: resp.statusCode, headers: resp.headers, url: resp.url, content: content)
    }

    public func post(_ url: String, headers: [(String, String)] = [], json: PyValue, timeout: HTTPTimeout? = nil)
        async throws -> HTTPFullResponse
    {
        try await request("POST", url, headers: headers, json: json, timeout: timeout)
    }

    /// `await client.post(url, json=body)` with the brain's JSON value as the body.
    public func post(_ url: String, headers: [(String, String)] = [], body: STPyJSON, timeout: HTTPTimeout? = nil)
        async throws -> HTTPFullResponse
    {
        try await request("POST", url, headers: headers, json: STProvidersPyjson.from(body), timeout: timeout)
    }

    public func get(_ url: String, headers: [(String, String)] = []) async throws -> HTTPFullResponse {
        try await request("GET", url, headers: headers)
    }
}

public enum STProvidersHTTP {
    public static let defaultTimeout = HTTPTimeout(connect: 10.0, read: 60.0, write: 30.0, pool: 10.0)
    public static let userAgent = "starling/0.1"

    // MARK: transport and pool

    private static let lock = NSLock()
    nonisolated(unsafe) private static var override: HTTPTransport?
    nonisolated(unsafe) private static var pool: [String: HTTPClient] = [:]

    /// Send every adapter request through this transport (nil: back to URLSession). For tests and for an app that
    /// brings its own HTTP stack.
    public static var transport: HTTPTransport? {
        get { lock.lock(); defer { lock.unlock() }; return override }
        set { lock.lock(); override = newValue; lock.unlock() }
    }

    /// One pooled client per base URL so TLS sessions are reused. A local model should not require NO_PROXY to be
    /// reachable: a loopback base URL gets a client without the proxy settings.
    public static func client(_ baseUrl: String) -> HTTPClient {
        let trustEnv = !STConfig._isLoopback(host(baseUrl))
        lock.lock()
        defer { lock.unlock() }
        if let o = override { return HTTPClient(transport: o, trustEnv: trustEnv) }
        if let c = pool[baseUrl] { return c }
        let c = HTTPClient(transport: URLSessionTransport(trustEnv: trustEnv), trustEnv: trustEnv)
        pool[baseUrl] = c
        return c
    }

    /// `httpx.AsyncClient(timeout=t)` as openai_responses makes one: its own, with the proxy settings, no Starling
    /// user agent.
    public static func freshClient(timeout: HTTPTimeout) -> HTTPClient {
        let t: HTTPTransport = transport ?? URLSessionTransport(trustEnv: true)
        return HTTPClient(transport: t, headers: [], timeout: timeout, trustEnv: true)
    }

    /// Close the pooled clients (the next request opens new connections).
    public static func acloseAll() {
        lock.lock()
        let old = pool
        pool = [:]
        lock.unlock()
        for c in old.values { (c.transport as? URLSessionTransport)?.invalidate() }
    }

    // MARK: URLs

    /// A URL's scheme, host and port as httpx normalizes them: scheme and host lowercased, a non-ASCII host in IDNA,
    /// an IPv6 host as written (in brackets), the scheme's default port dropped.
    static func urlParts(_ url: String) -> (scheme: String, host: String, port: Int?)? {
        guard let sep = url.range(of: "://") else { return nil }
        let scheme = url[..<sep.lowerBound].lowercased()
        let rest = url[sep.upperBound...]
        let authority = rest[..<(rest.firstIndex(where: { "/?#".contains($0) }) ?? rest.endIndex)]
        let hostport = authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority
        var host: String
        var port: Substring?
        if hostport.hasPrefix("[") {
            guard let close = hostport.firstIndex(of: "]") else { return nil }
            host = hostport[...close].lowercased()
            let after = hostport[hostport.index(after: close)...]
            port = after.hasPrefix(":") ? after.dropFirst() : nil
        } else if let colon = hostport.lastIndex(of: ":") {
            host = String(hostport[..<colon])
            port = hostport[hostport.index(after: colon)...]
        } else {
            host = String(hostport)
        }
        host = host.unicodeScalars.allSatisfy(\.isASCII) ? host.lowercased() : idnaEncode(host)
        var p: Int?
        if let port, !port.isEmpty {
            guard let v = Int(port) else { return nil }
            p = v
        }
        let defaults = ["http": 80, "ws": 80, "https": 443, "wss": 443]
        if p != nil, p == defaults[scheme] { p = nil }
        return (scheme, host, p)
    }

    /// Keep local and remote pools separate without caching paths or query strings. (`_origin`)
    public static func origin(_ url: String) -> String {
        guard let (scheme, host, port) = urlParts(url) else { return url }
        return port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }

    /// `httpx.URL(url).host`: lowercased, IPv6 without brackets, an IDNA host ("xn--...") read back as Unicode.
    public static func host(_ url: String) -> String? {
        guard var h = urlParts(url)?.host else { return nil }
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.hasPrefix("xn--") {
            return h.split(separator: ".", omittingEmptySubsequences: false).map { label in
                punycodeDecode(String(label)) ?? String(label)
            }.joined(separator: ".")
        }
        return h
    }

    static func idnaEncode(_ host: String) -> String {
        host.lowercased().split(separator: ".", omittingEmptySubsequences: false).map { label -> String in
            let s = String(label)
            if s.unicodeScalars.allSatisfy(\.isASCII) { return s }
            return punycodeEncode(s).map { "xn--" + $0 } ?? s
        }.joined(separator: ".")
    }

    static let pcBase = 36, pcTmin = 1, pcTmax = 26, pcSkew = 38, pcDamp = 700

    static func adapt(_ delta0: Int, _ numPoints: Int, _ first: Bool) -> Int {
        var delta = first ? delta0 / pcDamp : delta0 / 2
        delta += delta / numPoints
        var k = 0
        while delta > ((pcBase - pcTmin) * pcTmax) / 2 {
            delta /= pcBase - pcTmin
            k += pcBase
        }
        return k + (pcBase - pcTmin + 1) * delta / (delta + pcSkew)
    }

    static func digitChar(_ d: Int) -> Character {
        Character(Unicode.Scalar(UInt8(d < 26 ? 97 + d : 22 + d)))
    }

    /// RFC 3492 encoding of one label (without "xn--").
    static func punycodeEncode(_ label: String) -> String? {
        let input = label.unicodeScalars.map { Int($0.value) }
        var out = String(String.UnicodeScalarView(label.unicodeScalars.filter(\.isASCII)))
        let b = out.count
        var h = b
        if b > 0 { out.append("-") }
        var n = 128, delta = 0, bias = 72
        while h < input.count {
            guard let m = input.filter({ $0 >= n }).min() else { return nil }
            delta += (m - n) * (h + 1)
            n = m
            for c in input {
                if c < n { delta += 1 }
                if c == n {
                    var q = delta
                    var k = pcBase
                    while true {
                        let t = k <= bias ? pcTmin : (k >= bias + pcTmax ? pcTmax : k - bias)
                        if q < t { break }
                        out.append(digitChar(t + (q - t) % (pcBase - t)))
                        q = (q - t) / (pcBase - t)
                        k += pcBase
                    }
                    out.append(digitChar(q))
                    bias = adapt(delta, h + 1, h == b)
                    delta = 0
                    h += 1
                }
            }
            delta += 1
            n += 1
        }
        return out
    }

    /// One IDNA label "xn--..." decoded; nil when it is not one or does not decode.
    static func punycodeDecode(_ label: String) -> String? {
        guard label.hasPrefix("xn--") else { return nil }
        let input = Array(label.dropFirst(4).unicodeScalars)
        var out: [Unicode.Scalar] = []
        var start = 0
        if let dash = input.lastIndex(of: "-") {
            out = Array(input[..<dash])
            guard out.allSatisfy(\.isASCII) else { return nil }
            start = dash + 1
        }
        var n = 128, i = 0, bias = 72, pos = start
        while pos < input.count {
            let oldI = i
            var w = 1
            var k = pcBase
            while true {
                guard pos < input.count else { return nil }
                let c = input[pos].value
                pos += 1
                let digit: Int
                switch c {
                case 97...122: digit = Int(c) - 97
                case 65...90: digit = Int(c) - 65
                case 48...57: digit = Int(c) - 22
                default: return nil
                }
                i += digit * w
                let t = k <= bias ? pcTmin : (k >= bias + pcTmax ? pcTmax : k - bias)
                if digit < t { break }
                w *= pcBase - t
                k += pcBase
            }
            bias = adapt(i - oldI, out.count + 1, oldI == 0)
            n += i / (out.count + 1)
            i %= out.count + 1
            guard let scalar = Unicode.Scalar(n) else { return nil }
            out.insert(scalar, at: i)
            i += 1
        }
        var s = String.UnicodeScalarView()
        s.append(contentsOf: out)
        return String(s)
    }

    static func reasonPhrase(_ status: Int) -> String? {
        let phrases: [Int: String] = [
            200: "OK", 201: "Created", 204: "No Content", 301: "Moved Permanently", 302: "Found",
            303: "See Other", 304: "Not Modified", 307: "Temporary Redirect", 308: "Permanent Redirect",
            400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found",
            405: "Method Not Allowed", 408: "Request HTTPTimeout", 409: "Conflict", 410: "Gone", 413: "Payload Too Large",
            415: "Unsupported Media Type", 418: "I'm a teapot", 422: "Unprocessable Entity", 429: "Too Many Requests",
            500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
            504: "Gateway HTTPTimeout",
        ]
        return phrases[status]
    }

    // MARK: text and lines

    /// `bytes.decode("utf-8", "replace")`
    public static func decodeUTF8(_ bytes: [UInt8]) -> String {
        var d = UTF8Decoder()
        return d.decode(bytes) + d.flush()
    }

    /// `str.splitlines()`
    public static func splitlines(_ text: String) -> [String] {
        var out: [String] = []
        var cur = String.UnicodeScalarView()
        var any = false
        let u = Array(text.unicodeScalars)
        var i = 0
        while i < u.count {
            any = true
            let c = u[i]
            if isNewline(c) {
                if c == "\r", i + 1 < u.count, u[i + 1] == "\n" { i += 1 }
                out.append(String(cur))
                cur = String.UnicodeScalarView()
            } else {
                cur.append(c)
            }
            i += 1
        }
        if any && !cur.isEmpty { out.append(String(cur)) }
        return out
    }

    /// The line ends of Python's `str.splitlines`.
    public static func isNewline(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x0A, 0x0D, 0x0B, 0x0C, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029: return true
        default: return false
        }
    }

    // MARK: errors

    /// Error message only, with credentials scrubbed. Drops account ids and other echoed fields; keeps the error code
    /// when the body has one. (`_safe_error_text`)
    public static func safeErrorText(_ body: Data, limit: Int = 400) -> String {
        var text = decodeUTF8([UInt8](body))
        if let data = try? STProvidersPyjson.loads(text) { text = errorText(of: data) }
        // Scrub before cutting, so a key is never left half-visible at the limit.
        return STPy.slice(STRedact.redactProviderText(text), 0, limit)
    }

    /// `_safe_error_text` of a body already parsed (`_event_reason` passes `json.dumps({"error": err})`).
    public static func safeErrorText(of data: PyValue, limit: Int) -> String {
        STPy.slice(STRedact.redactProviderText(errorText(of: data)), 0, limit)
    }

    static func errorText(of data: PyValue) -> String {
        var err: PyValue
        if case .dict(let d) = data { err = d["error"] ?? data } else { err = data }
        if case .list(let items) = err, case .dict(let first)? = items.first {
            err = first["error"] ?? .dict(first)
        }
        guard case .dict(let e) = err else { return err.pyStr }
        let pick = [e["message"], e["type"], e["status"]].compactMap { $0 }.first { $0.truthy } ?? err
        var text = pick.pyStr
        let code: PyValue?
        if let c = e["code"], c.truthy { code = c } else { code = e["status"] }
        switch code {
        case .str?, .int?, .bigInt?, .bool?:
            let c = code!.pyStr
            // After the message, not before: "invalid_api_key: Incorrect..." reads to redact() as "api_key: <value>".
            if !STPy.contains(text, c) { text = "\(text) (\(c))" }
        default: break
        }
        return text
    }

    // MARK: SSE and JSON posts

    /// `_sse_data`: each `data:` value, and nil at each event boundary (a blank line, and the end of the stream).
    static func sseData(_ resp: HTTPResponse, _ each: (String?) async throws -> Void) async throws {
        for try await line in resp.lines() {
            if line.isEmpty {
                try await each(nil)
            } else if STPy.startsWith(line, "data:") {
                let data = STPy.strip(STPy.slice(line, 5))
                if data == "[DONE]" { break }
                if !data.isEmpty { try await each(data) }
            }
        }
        try await each(nil)
    }

    /// POST `payload` and yield each SSE `data:` JSON object as it arrives.
    public static func sseJson(_ url: String, headers: [(String, String)], payload: PyValue, timing: TimingCell?,
                               baseUrl: String = "") -> AsyncThrowingStream<PyValueDict, Error>
    {
        let (stream, continuation) = AsyncThrowingStream<PyValueDict, Error>.makeStream()
        let task = Task {
            do {
                let c = client(baseUrl.isEmpty ? origin(url) : baseUrl)
                let resp = try await c.stream("POST", url, headers: headers, json: payload)
                timing?.markHeaders()
                if resp.statusCode >= 400 {
                    let body = try await resp.aread()
                    throw ProviderError("HTTP \(resp.statusCode) from \(host(url) ?? ""): \(safeErrorText(body))")
                }
                var pending: [String] = []
                try await sseData(resp) { data in
                    let raw: String
                    if let data {
                        if !pending.isEmpty {
                            pending.append(data)
                            return
                        }
                        // Some compatible servers omit separators between complete objects.
                        raw = data
                    } else {
                        if pending.isEmpty { return }
                        raw = pending.joined(separator: "\n")
                        pending.removeAll()
                    }
                    do {
                        if case .dict(let event) = try STProvidersPyjson.loads(raw) { continuation.yield(event) }
                    } catch let e as PyJSONDecodeError {
                        if e.recursion { throw e }
                        // Only an incomplete first line can continue after a newline.
                        if let data, e.pos == raw.unicodeScalars.count { pending.append(data) }
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// POST `payload` and return the reply's JSON, as Python reads it.
    public static func postJsonValue(_ url: String, headers: [(String, String)], payload: PyValue,
                                     baseUrl: String = "", timeout: Double? = nil) async throws -> PyValue
    {
        let c = client(baseUrl.isEmpty ? origin(url) : baseUrl)
        let t = (timeout ?? 0) != 0 ? HTTPTimeout.all(timeout!) : defaultTimeout
        let resp = try await c.post(url, headers: headers, json: payload, timeout: t)
        if resp.statusCode >= 400 {
            throw ProviderError("HTTP \(resp.statusCode) from \(host(url) ?? ""): \(safeErrorText(resp.content))")
        }
        return try resp.jsonValue()
    }

    /// `post_json(...)`: the reply as the brain's JSON value.
    public static func postJson(_ url: String, headers: [(String, String)], payload: STPyJSON, baseUrl: String = "",
                                timeout: Double? = nil) async throws -> STPyJSON
    {
        STProvidersPyjson.toPyJSON(try await postJsonValue(url, headers: headers, payload: STProvidersPyjson.from(payload),
                                                           baseUrl: baseUrl, timeout: timeout))
    }
}

/// httpx's incremental UTF-8 decoding (`errors="replace"`): a sequence cut between chunks waits for the rest; each
/// maximal invalid part becomes one U+FFFD, as Python's decoder does.
public struct UTF8Decoder: Sendable {
    var pending: [UInt8] = []

    public init() {}

    /// The length of a well-formed sequence at `i`, 0 when it is cut short at the end, or -n for an invalid part of
    /// n bytes (Unicode's maximal subpart).
    static func sequence(_ b: [UInt8], _ i: Int) -> Int {
        let c = b[i]
        if c < 0x80 { return 1 }
        let need: Int
        var lo: UInt8 = 0x80, hi: UInt8 = 0xBF
        switch c {
        case 0xC2...0xDF: need = 1
        case 0xE0: need = 2; lo = 0xA0
        case 0xE1...0xEC, 0xEE...0xEF: need = 2
        case 0xED: need = 2; hi = 0x9F
        case 0xF0: need = 3; lo = 0x90
        case 0xF1...0xF3: need = 3
        case 0xF4: need = 3; hi = 0x8F
        default: return -1
        }
        for k in 1...need {
            guard i + k < b.count else { return 0 }
            let x = b[i + k]
            let (l, h) = k == 1 ? (lo, hi) : (UInt8(0x80), UInt8(0xBF))
            if x < l || x > h { return -k }
        }
        return need + 1
    }

    public mutating func decode(_ bytes: [UInt8]) -> String {
        let b = pending + bytes
        var out = String.UnicodeScalarView()
        var i = 0
        while i < b.count {
            let n = UTF8Decoder.sequence(b, i)
            if n == 0 { break }
            if n < 0 {
                out.append("\u{FFFD}")
                i += -n
                continue
            }
            // String(decoding:) keeps a BOM (String(bytes:encoding:) would drop it; Python keeps it).
            out.append(contentsOf: String(decoding: b[i..<(i + n)], as: UTF8.self).unicodeScalars)
            i += n
        }
        pending = Array(b[i...])
        return String(out)
    }

    /// The end of the stream: an incomplete sequence left over is one U+FFFD.
    public mutating func flush() -> String {
        if pending.isEmpty { return "" }
        pending = []
        return "\u{FFFD}"
    }
}

/// httpx's `LineDecoder`: lines out of text that arrives in pieces, with `str.splitlines` line ends; a CR at the end
/// of a piece is held until the next one shows whether an LF follows.
public struct LineDecoder: Sendable {
    var buffer: [String] = []
    var trailingCR = false

    public init() {}

    public mutating func decode(_ input: String) -> [String] {
        var text = input
        if trailingCR {
            text = "\r" + text
            trailingCR = false
        }
        if text.unicodeScalars.last == "\r" {
            trailingCR = true
            text = String(String.UnicodeScalarView(text.unicodeScalars.dropLast()))
        }
        if text.isEmpty { return [] }
        let trailingNewline = text.unicodeScalars.last.map(STProvidersHTTP.isNewline) ?? false
        var lines = STProvidersHTTP.splitlines(text)
        if lines.count == 1 && !trailingNewline {
            buffer.append(lines[0])
            return []
        }
        if !buffer.isEmpty {
            let first = buffer.joined()
            buffer = []
            if lines.isEmpty { lines = [first] } else { lines[0] = first + lines[0] }
        }
        if !trailingNewline, let last = lines.popLast() { buffer = [last] }
        return lines
    }

    public mutating func flush() -> [String] {
        if buffer.isEmpty && !trailingCR { return [] }
        let line = buffer.joined()
        buffer = []
        trailingCR = false
        return [line]
    }
}

// MARK: - URLSession transport

/// URLSession with httpx's behaviour: no redirects, the proxy only when `trustEnv`, the body as it arrives.
public final class URLSessionTransport: NSObject, HTTPTransport, URLSessionDataDelegate, @unchecked Sendable {
    private let trustEnv: Bool
    private let lock = NSLock()
    private var sessions: [Double: URLSession] = [:]
    private var states: [Int: State] = [:]

    final class State {
        var response: CheckedContinuation<HTTPResponse, Error>?
        let body: AsyncThrowingStream<Data, Error>.Continuation
        let stream: AsyncThrowingStream<Data, Error>
        let url: String
        var gotResponse = false

        init(url: String) {
            self.url = url
            (stream, body) = AsyncThrowingStream<Data, Error>.makeStream()
        }
    }

    public init(trustEnv: Bool) {
        self.trustEnv = trustEnv
        super.init()
    }

    /// One session per idle timeout (URLSession's timeout is per session for streaming tasks).
    private func session(_ timeout: HTTPTimeout) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        let key = timeout.read
        if let s = sessions[key] { return s }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout.read > 0 ? timeout.read : 60
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.httpCookieStorage = nil
        config.urlCache = nil
        if !trustEnv {
            config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0]
        }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        sessions[key] = s
        return s
    }

    func invalidate() {
        lock.lock()
        let all = sessions.values
        sessions = [:]
        lock.unlock()
        for s in all { s.finishTasksAndInvalidate() }
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let url = URL(string: request.url), let scheme = url.scheme?.lowercased() else {
            throw HTTPError(.invalidURL, "Invalid URL '\(request.url)'", url: request.url)
        }
        guard scheme == "http" || scheme == "https" else {
            throw HTTPError(.unsupportedProtocol, "Request URL has an unsupported protocol '\(scheme)://'.",
                            url: request.url)
        }
        var req = URLRequest(url: url)
        req.httpMethod = request.method
        for (k, v) in request.headers { req.setValue(v, forHTTPHeaderField: k) }
        if !request.body.isEmpty || request.method == "POST" { req.httpBody = request.body }
        req.timeoutInterval = request.timeout.read > 0 ? request.timeout.read : 60
        let state = State(url: request.url)
        let task = session(request.timeout).dataTask(with: req)
        state.body.onTermination = { _ in task.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPResponse, Error>) in
                lock.lock()
                state.response = cont
                states[task.taskIdentifier] = state
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func state(_ task: URLSessionTask) -> State? {
        lock.lock()
        defer { lock.unlock() }
        return states[task.taskIdentifier]
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    {
        if let s = state(dataTask), let http = response as? HTTPURLResponse {
            var headers: [(String, String)] = []
            for (k, v) in http.allHeaderFields {
                headers.append(((k as? String ?? "\(k)").lowercased(), v as? String ?? "\(v)"))
            }
            s.gotResponse = true
            let r = HTTPResponse(statusCode: http.statusCode, headers: headers, url: s.url, body: s.stream)
            s.response?.resume(returning: r)
            s.response = nil
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state(dataTask)?.body.yield(data)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void)
    {
        completionHandler(nil)  // httpx does not follow redirects
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let s = states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let s else { return }
        if let error {
            let mapped = URLSessionTransport.map(error, url: s.url, afterResponse: s.gotResponse)
            if let cont = s.response {
                s.response = nil
                cont.resume(throwing: mapped)
            }
            s.body.finish(throwing: mapped)
        } else {
            if let cont = s.response {
                s.response = nil
                cont.resume(throwing: HTTPError(.remoteProtocolError, "Server disconnected without sending a response.",
                                                url: s.url))
            }
            s.body.finish()
        }
    }

    static func map(_ error: Error, url: String, afterResponse: Bool) -> Error {
        guard let e = error as? URLError else { return error }
        let kind: HTTPErrorKind
        switch e.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
             .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
            kind = .connectError
        case .timedOut: kind = afterResponse ? .readTimeout : .readTimeout
        case .unsupportedURL: kind = .unsupportedProtocol
        case .badURL: kind = .invalidURL
        case .cancelled: return CancellationError()
        case .networkConnectionLost: kind = afterResponse ? .remoteProtocolError : .readError
        default: kind = .readError
        }
        return HTTPError(kind, e.localizedDescription, url: url)
    }
}
