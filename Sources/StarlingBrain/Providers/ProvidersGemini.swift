// Port of starling/providers/gemini.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Google Gemini `streamGenerateContent` (SSE) over the shared HTTP client.

import Foundation

public enum STProvidersGemini {
    /// `int()` of a run of decimal digits of any script, saturating (the rules only compare with 3, 4 and 8).
    static func digits(_ s: [Unicode.Scalar]) -> Int {
        s.reduce(0) { v, c in
            let (m, o1) = v.multipliedReportingOverflow(by: 10)
            let (a, o2) = m.addingReportingOverflow(STPy.digitValue(c) ?? 0)
            return o1 || o2 ? Int.max : a
        }
    }

    /// `re.search(r"gemini-(\d+)(?:\.(\d+))?", model)` with Python's `\d` (decimal digits of any script).
    static func version(_ model: String) -> (Int, Int?)? {
        let u = Array(model.unicodeScalars)
        let tag = Array("gemini-".unicodeScalars)
        var i = 0
        while i + tag.count < u.count {
            if Array(u[i..<(i + tag.count)]) == tag {
                var j = i + tag.count
                let start = j
                while j < u.count, STPy.isDecimal(u[j]) { j += 1 }
                if j > start {
                    let major = digits(Array(u[start..<j]))
                    var minor: Int?
                    if j + 1 < u.count, u[j] == ".", STPy.isDecimal(u[j + 1]) {
                        var k = j + 1
                        while k < u.count, STPy.isDecimal(u[k]) { k += 1 }
                        minor = digits(Array(u[(j + 1)..<k]))
                    }
                    return (major, minor)
                }
            }
            i += 1
        }
        return nil
    }

    /// Lowest-latency thinking setting for a control loop.
    ///
    /// Gemini 2.x Flash takes `thinkingBudget: 0`; Gemini 3.x Flash (except 3.8) uses `thinkingLevel: minimal`;
    /// Gemini 4 models and `gemini-3.8-flash` reject `minimal` and support `low` as their lowest level. Gemini 2/3 Pro
    /// models keep defaults.
    public static func defaultThinking(_ model: String) -> PyValueDict? {
        let v = version(model)
        let major = v?.0 ?? 2
        let minor = v?.1 ?? 0
        if major >= 4 {
            if ["live", "image", "tts", "embedding", "decision"].contains(where: { STPy.contains(model, $0) }) {
                return nil
            }
            return ["thinkingLevel": "low"]
        }
        if !STPy.contains(model, "flash") { return nil }
        if major < 3 { return ["thinkingBudget": 0] }
        if major == 3 && minor >= 8 { return ["thinkingLevel": "low"] }
        return ["thinkingLevel": "minimal"]
    }

    public static func buildPayload(_ messages: [Message], _ images: [Frame], _ maxTokens: Int,
                                    _ thinking: PyValueDict?) -> PyValueDict
    {
        let system = messages.filter { $0.role == "system" }.map(\.content).joined(separator: "\n\n")
        var contents: [(String, [PyValue])] = []
        for m in messages where m.role != "system" {
            contents.append((m.role == "assistant" ? "model" : "user", [["text": .str(m.content)]]))
        }
        if !images.isEmpty {
            if contents.last?.0 != "user" { contents.append(("user", [])) }
            let parts: [PyValue] = images.map { ["inline_data": ["mime_type": .str($0.mime), "data": .str($0.b64())]] }
            contents[contents.count - 1].1 = parts + contents[contents.count - 1].1
        }
        var gen: PyValueDict = ["maxOutputTokens": .int(maxTokens), "temperature": 0.2]
        if let thinking, !thinking.isEmpty { gen["thinkingConfig"] = .dict(thinking) }
        var payload: PyValueDict = [
            "contents": .list(contents.map { ["role": .str($0.0), "parts": .list($0.1)] }), "generationConfig": .dict(gen),
        ]
        if !system.isEmpty { payload["systemInstruction"] = ["parts": [["text": .str(system)]]] }
        return payload
    }

    /// Retry a bad request once, reusing the frames encoded for this turn.
    public static func _dropThinkingForRetry(_ payload: inout PyValueDict, _ exc: Error) -> Bool {
        // Only the prefix comes from the HTTP status. The error body or an SSE error on a successful response can
        // also mention "HTTP 400".
        guard let e = exc as? ProviderError, STPy.startsWith(e.message, "HTTP 400 from ") else { return false }
        guard case .dict(var gen)? = payload["generationConfig"], let dropped = gen["thinkingConfig"] else { return false }
        gen["thinkingConfig"] = nil
        payload["generationConfig"] = .dict(gen)
        return dropped != .none
    }

    /// `create(model, config)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config) throws -> GeminiProvider {
        GeminiProvider(model, apiKey: STProvidersBase.apiKey(config, "gemini"), baseUrl: try config.baseUrl("gemini"))
    }
}

public final class GeminiProvider: Provider, @unchecked Sendable {
    public let model: String
    public let name: String
    let key: String?
    public let baseUrl: String
    private let lock = NSLock()
    private var _thinking: PyValueDict?
    public let timingCell = TimingCell()

    /// `GeminiProvider(model, api_key, base_url)` with `thinking="auto"` (`defaultThinking(model)`).
    public convenience init(_ model: String, apiKey: String?, baseUrl: String) {
        let m = STPy.removePrefix(model, "models/")
        self.init(m, apiKey: apiKey, baseUrl: baseUrl, thinking: STProvidersGemini.defaultThinking(m))
    }

    /// With an explicit thinking setting (nil: the model's defaults).
    public init(_ model: String, apiKey: String?, baseUrl: String, thinking: PyValueDict?) {
        self.model = STPy.removePrefix(model, "models/")
        self.name = "gemini:\(self.model)"
        self.key = apiKey
        self.baseUrl = baseUrl
        // Flash models think by default; for a control loop latency matters more.
        self._thinking = thinking
    }

    /// The current thinking setting (nil once a retry without it worked).
    public var thinking: PyValueDict? {
        get { lock.lock(); defer { lock.unlock() }; return _thinking }
        set { lock.lock(); _thinking = newValue; lock.unlock() }
    }

    public var hasKey: Bool { !(key ?? "").isEmpty }
    public var supportsImages: Bool { true }
    /// Via inline audio parts; the MVP streams text only.
    public var supportsAudioIn: Bool { true }
    /// Gemini writes points on a 0-1000 grid whatever the prompt asks; the brain converts them to the frame's pixels.
    public var coordinateSpace: String? { "norm1000" }
    public var timing: StreamTiming? { timingCell.timing }

    static func items(_ v: PyValue, _ key: String) throws -> [PyValue] {
        guard let x = try v.get(key) else { return [] }
        return try x.iter()
    }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            guard let key = self.key, !key.isEmpty else { throw ProviderError("no Gemini API key (set GEMINI_API_KEY)") }
            let url = "\(self.baseUrl)/models/\(self.model):streamGenerateContent?alt=sse"
            let headers = [("x-goog-api-key", key), ("content-type", "application/json")]
            self.timingCell.reset()
            var payload = STProvidersGemini.buildPayload(messages, images, maxTokens, self.thinking)
            var retried = false
            while true {
                var yielded = false
                do {
                    let events = STProvidersHTTP.sseJson(url, headers: headers, payload: .dict(payload),
                                                         timing: self.timingCell, baseUrl: self.baseUrl)
                    for try await d in events {
                        let ev = PyValue.dict(d)
                        if ev.has("error") {
                            var err: PyValue = .dict(PyValueDict())
                            if case .dict? = try ev.get("error") { err = try ev.get("error")! }
                            let status = try err.get("status") ?? .str("unknown")
                            let message = pyOr(try err.get("message"), .str(""))
                            let detail = STPy.slice(STRedact.redactProviderText(message.pyStr), 0, 200)
                            throw ProviderError("Gemini error: \(status.pyStr)" + (detail.isEmpty ? "" : ": \(detail)"))
                        }
                        for cand in try GeminiProvider.items(ev, "candidates") {
                            let content = try cand.get("content") ?? .dict(PyValueDict())
                            for part in try GeminiProvider.items(content, "parts") {
                                let text = try part.get("text") ?? .none
                                let thought = try part.get("thought")?.truthy ?? false
                                if text.truthy && !thought {
                                    self.timingCell.markToken()
                                    // Any output rules out retrying the first request. Only a nonblank reply confirms
                                    // the fallback.
                                    if !yielded {
                                        if !retried {
                                            yielded = true
                                        } else {
                                            guard case .str(let s) = text else { throw PyException.noAttribute(text, "isspace") }
                                            yielded = !STPy.isSpace(s)
                                        }
                                    }
                                    yield(text.pyStr)
                                }
                            }
                        }
                        if let usage = try ev.get("usageMetadata"), usage.truthy {
                            let input = try usage.get("promptTokenCount").flatMap(STProvidersBase.tokens)
                            let output = try usage.get("candidatesTokenCount").flatMap(STProvidersBase.tokens)
                            self.timingCell.setTokens(input: input, output: output)
                        }
                    }
                    try Task.checkCancellation()
                } catch let exc as ProviderError {
                    if !yielded && STProvidersGemini._dropThinkingForRetry(&payload, exc) {
                        retried = true
                        self.timingCell.reset()
                        continue
                    }
                    throw exc
                }
                if retried && yielded { self.thinking = nil }
                self.timingCell.markDone()
                return
            }
        }
    }
}
