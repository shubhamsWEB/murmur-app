// Port of starling/providers/openai_realtime.py (Starling, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// One explicit turn per WebSocket. Audio chunks are raw mono PCM16LE at 24 kHz.
//
// The socket is the live module's (`LiveWsConnection`): the provider's own connector when set (tests), else
// `STLiveOpenAI.connector` (URLSession's WebSocket unless the app sets another). Frames are written as Python's
// `json.dumps` writes them.

import Foundation

public enum STProvidersOpenAIRealtime {
    public static let DEFAULT_MODEL = "gpt-realtime-2.1"
    public static let DEFAULT_BASE_URL = "https://api.openai.com/v1"
    /// `asyncio.timeout(60)` around each read.
    public static let READ_TIMEOUT_S = 60.0

    /// `v[key]` on a value `json.loads` gave, with Python's errors.
    public static func getitem(_ v: PyValue, _ key: String) throws -> PyValue {
        switch v {
        case .dict(let d):
            guard let x = d[key] else { throw PyException("KeyError", STPy.repr(key)) }
            return x
        case .list: throw PyException("TypeError", "list indices must be integers or slices, not str")
        case .str: throw PyException("TypeError", "string indices must be integers, not 'str'")
        default: throw PyException("TypeError", "'\(v.typeName)' object is not subscriptable")
        }
    }

    /// `websockets`' `ConnectionClosed` as the exception it is (close codes 1000 and 1001 are the OK kind).
    static func closedError(_ code: Int) -> PyException {
        PyException(code == 1000 || code == 1001 ? "ConnectionClosedOK" : "ConnectionClosedError",
                    code == 1006 ? "no close frame received or sent" : "received \(code); then sent \(code)")
    }

    /// `create(model, config)`; throws the ValueError of a bad base URL.
    public static func create(_ model: String, _ config: Config) throws -> OpenAIRealtime {
        let base = try config.baseUrl("openai")
        let p = OpenAIRealtime(model, apiKey: STProvidersBase.apiKey(config, "openai"),
                               baseUrl: base.isEmpty ? DEFAULT_BASE_URL : base)
        p.environment = config.environment  // the config's environment (an app's own, e.g. Murmur's empty one)
        return p
    }
}

public final class OpenAIRealtime: Provider, @unchecked Sendable {
    public let model: String
    public let name: String
    public let apiKey: String?
    public let baseUrl: String
    public let timingCell = TimingCell()
    /// Opens the socket; nil: `STLiveOpenAI.connector`.
    public var connector: LiveWsConnector?
    /// Where a missing key is read (`os.environ`); nil: this process's environment, read at stream time.
    public var environment: (@Sendable () -> [String: String])?

    public init(_ model: String = STProvidersOpenAIRealtime.DEFAULT_MODEL, apiKey: String? = nil,
                baseUrl: String = STProvidersOpenAIRealtime.DEFAULT_BASE_URL)
    {
        self.model = model
        name = "openai-realtime:\(model)"
        self.apiKey = apiKey
        self.baseUrl = STPy.rstrip(baseUrl, "/")
    }

    public var supportsImages: Bool { true }
    public var supportsAudioIn: Bool { true }
    public var timing: StreamTiming? { timingCell.timing }

    /// `base_url.replace("https://", "wss://", 1) + "/realtime?" + urlencode({"model": model})`.
    public var url: String {
        STPy.replace1(baseUrl, "https://", "wss://") + "/realtime?model=" + STLiveOpenAI.quotePlus(model)
    }

    /// The `session` of the first `session.update`.
    public func session(_ messages: [Message], _ tools: [ToolSpec], _ maxTokens: Int) -> PyValueDict {
        var session: PyValueDict = [
            "type": "realtime",
            "output_modalities": ["text"],
            "max_output_tokens": .int(maxTokens),
            "audio": ["input": ["turn_detection": .none, "format": ["type": "audio/pcm", "rate": 24000]]],
        ]
        if !tools.isEmpty {
            session["tools"] = .list(tools.map {
                ["type": "function", "name": .str($0.name), "description": .str($0.description),
                 "parameters": STProvidersPyjson.from(.object($0.parameters))]
            })
        }
        let instructions = messages.filter { $0.role == "system" || $0.role == "developer" }.map(\.content)
        if !instructions.isEmpty { session["instructions"] = .str(instructions.joined(separator: "\n")) }
        return session
    }

    /// Every text frame before the audio: the session, the conversation, the frames.
    public func opening(_ messages: [Message], _ images: [Frame], _ tools: [ToolSpec], _ maxTokens: Int) -> [String] {
        var out = [STDecideStructured.dumps(["type": "session.update", "session": .dict(session(messages, tools, maxTokens))])]
        for m in messages where m.role != "system" && m.role != "developer" {
            let kind = m.role == "assistant" ? "output_text" : "input_text"
            out.append(STDecideStructured.dumps([
                "type": "conversation.item.create",
                "item": ["type": "message", "role": .str(m.role),
                         "content": [["type": .str(kind), "text": .str(m.content)]]],
            ]))
        }
        for f in images {
            out.append(STDecideStructured.dumps([
                "type": "conversation.item.create",
                "item": ["type": "message", "role": "user",
                         "content": [["type": "input_image", "image_url": .str("data:image/jpeg;base64," + f.b64())]]],
            ]))
        }
        return out
    }

    func key() throws -> String {
        if let k = apiKey, !k.isEmpty { return k }
        let env = (environment ?? { ProcessInfo.processInfo.environment })()
        guard let k = env["OPENAI_API_KEY"] else { throw PyException("KeyError", "'OPENAI_API_KEY'") }
        return k
    }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        stream(messages, images: images, tools: tools, maxTokens: maxTokens, audio: nil)
    }

    /// `stream(..., audio=...)`: `audio` is the utterance, sent and committed before the response is asked for.
    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int,
                       audio: AsyncStream<Data>?) -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            self.timingCell.reset()
            let key = try self.key()
            let url = self.url
            let req = LiveWsRequest(url: url, headers: [("Authorization", "Bearer \(key)")], maxSize: 1 << 20,
                                    proxy: STConfig.wsProxy(url))
            let ws = try await (self.connector ?? STLiveOpenAI.connector)(req)
            do {
                self.timingCell.markHeaders()
                for frame in self.opening(messages, images, tools, maxTokens) { try await ws.send(frame) }
                var size = 0
                if let audio {
                    for await chunk in audio where !chunk.isEmpty {
                        size += chunk.count
                        try await ws.send(STDecideStructured.dumps(
                            ["type": "input_audio_buffer.append", "audio": .str(chunk.base64EncodedString())]))
                    }
                }
                if size > 0 { try await ws.send(STDecideStructured.dumps(["type": "input_audio_buffer.commit"])) }
                try await ws.send(STDecideStructured.dumps(["type": "response.create"]))
                while true {
                    let raw = try await Self.recv(ws)
                    let event = try STProvidersPyjson.loads(raw)
                    let kind = try STProvidersOpenAIRealtime.getitem(event, "type")
                    if kind == "response.output_text.delta" {
                        self.timingCell.markToken()
                        yield(try STProvidersOpenAIRealtime.getitem(event, "delta").pyStr)
                    } else if kind == "error" {
                        let code = try STProvidersOpenAIRealtime.getitem(event, "error").get("code") ?? .none
                        throw ProviderError("Realtime error: \(code.pyStr)")
                    } else if kind == "response.done" {
                        self.timingCell.markDone()
                        let status = try STProvidersOpenAIRealtime.getitem(
                            try STProvidersOpenAIRealtime.getitem(event, "response"), "status")
                        if status != "completed" { throw ProviderError("Realtime response: \(status.pyStr)") }
                        break
                    }
                }
            } catch {
                await ws.close()
                throw error
            }
            await ws.close()
        }
    }

    /// One frame, within `READ_TIMEOUT_S` (Python's `TimeoutError` after that); a close is `ConnectionClosed`.
    static func recv(_ ws: LiveWsConnection) async throws -> String {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                do { return try await ws.recv() } catch let c as LiveWsClosed {
                    throw STProvidersOpenAIRealtime.closedError(c.code)
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(STProvidersOpenAIRealtime.READ_TIMEOUT_S * 1e9))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let text = first else { throw PyException("TimeoutError", "") }
            return text
        }
    }
}
