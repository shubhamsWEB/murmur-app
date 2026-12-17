// Port of starling/providers/base.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Provider contract shared by every model adapter.
//
// A provider streams plain text. The brain parses complete command lines out of that text while the model is still
// writing, so adapters must yield text deltas as soon as they arrive and never buffer the whole reply.
//
// Adapter conventions (all providers, including the OpenAI ones):
//
// - Module exposes `create(model, config) -> Provider`. Use `config.apiKey(vendor)` and `config.baseUrl(vendor)`
//   instead of reading env vars directly (here `STProvidersBase.apiKey` adds the key the embedding app hands over).
// - Set `timing` (a `StreamTiming`) at the start of every `stream()` call so the brain can split transport time from
//   inference time. Optional: the brain falls back to first-token time if it is missing.
// - Use the shared HTTP client (`STProvidersHTTP`) directly. No vendor SDKs.
// - Never log or raise with the API key in the message.
// - An adapter that can see the same text twice (a retried turn, a reconnect that resends, a tool call delivered
//   again) yields `Delta`s: text with its position in the reply and the attempt it belongs to. The brain then runs
//   each line once (brain/stream_guard). Plain text deltas are taken as they come.
//
// Swift shape: `stream(...)` returns an `AsyncThrowingStream<StreamChunk, Error>` that starts its request when first
// read (a Python async generator) and cancels it when the reader stops (`aclose()`). The reply is read ahead into the
// stream's buffer rather than one chunk per `next()`. Errors are `ProviderError`, `HTTPError` (httpx's transport
// errors) or `PyException` (any other Python exception a malformed reply raises); all adopt `STPyError`, so
// `STRedact.errorText` shows them as the Python shows the exception.
//
// Murmur: keys live in the Keychain. `STProvidersBase.keyLookup` is the app's lookup (vendor name -> key); the
// environment the config reads comes first, the app's lookup is the fallback (`STProvidersBase.apiKey`). Base URLs are
// set through `config.baseUrls` (or `STARLING_<VENDOR>_BASE_URL`), as in the Python; Murmur Cloud is
// `openai-compatible` with its URL and a bearer token.

import Foundation

/// A text delta that says where it belongs: `offset` is its position in the reply's text for this `attempt`. A
/// provider that starts the reply over counts `attempt` up and starts again at offset 0.
public struct Delta: Equatable, Sendable, CustomStringConvertible {
    public var text: String
    public var offset: Int
    public var attempt: Int

    public init(_ text: String, _ offset: Int, _ attempt: Int = 0) {
        self.text = text
        self.offset = offset
        self.attempt = attempt
    }

    public var description: String { text }
}

/// One item of a provider's stream: plain text (Python's `str`) or a `Delta`.
public enum StreamChunk: Equatable, Sendable, CustomStringConvertible {
    case text(String)
    case delta(Delta)

    /// `str(chunk)`
    public var text: String {
        switch self {
        case .text(let t): return t
        case .delta(let d): return d.text
        }
    }

    /// `chunk if isinstance(chunk, Delta) else None`
    public var asDelta: Delta? { if case .delta(let d) = self { return d }; return nil }

    public var description: String { text }
}

/// Raised for HTTP or protocol errors. The message is scrubbed of configured keys and token shapes (`STRedact`) as a
/// backstop; adapters should still never put a key in it.
public struct ProviderError: Error, STPyError, Equatable, CustomStringConvertible, Sendable {
    public let message: String

    public init(_ message: String) { self.message = STRedact.redact(message) }

    public var pyTypeName: String { "ProviderError" }
    public var pyMessage: String { message }
    public var description: String { message }
}

/// Wall-clock marks (`time.monotonic` seconds, `STClock.monotonic()`) for one streamed request.
public struct StreamTiming: Equatable, Sendable {
    public var requestStart: Double = STClock.monotonic()
    /// Response headers received (transport done).
    public var headersAt: Double?
    /// First non-empty text delta.
    public var firstTokenAt: Double?
    public var doneAt: Double?
    /// What the server reported: an int is kept, anything else is nil (Python keeps whatever the reply held).
    public var inputTokens: Int?
    public var outputTokens: Int?

    public init() {}

    public mutating func markHeaders() { if headersAt == nil { headersAt = STClock.monotonic() } }
    public mutating func markToken() { if firstTokenAt == nil { firstTokenAt = STClock.monotonic() } }
    public mutating func markDone() { doneAt = STClock.monotonic() }
}

/// A provider's `timing` attribute: replaced at the start of each `stream()` call, read while the reply streams.
public final class TimingCell: @unchecked Sendable {
    private let lock = NSLock()
    private var value = StreamTiming()

    public init() {}

    public var timing: StreamTiming { lock.lock(); defer { lock.unlock() }; return value }
    /// `self.timing = StreamTiming()`
    public func reset() { lock.lock(); value = StreamTiming(); lock.unlock() }
    public func markHeaders() { lock.lock(); value.markHeaders(); lock.unlock() }
    public func markToken() { lock.lock(); value.markToken(); lock.unlock() }
    public func markDone() { lock.lock(); value.markDone(); lock.unlock() }
    public func setTokens(input: Int?, output: Int?) {
        lock.lock(); value.inputTokens = input; value.outputTokens = output; lock.unlock()
    }
    public func setInputTokens(_ n: Int?) { lock.lock(); value.inputTokens = n; lock.unlock() }
    public func setOutputTokens(_ n: Int?) { lock.lock(); value.outputTokens = n; lock.unlock() }
}

/// The provider contract (`typing.Protocol` in the Python).
public protocol Provider: AnyObject, Sendable {
    /// "openai:gpt-6.1-terra"
    var name: String { get }
    var supportsImages: Bool { get }
    var supportsAudioIn: Bool { get }
    /// `getattr(provider, "coordinate_space", None)`: "norm1000" for Gemini; nil leaves it to the brain (pixels).
    var coordinateSpace: String? { get }
    /// `getattr(provider, "timing", None)`: the current turn's marks.
    var timing: StreamTiming? { get }

    /// Yield text deltas. Python's defaults: images `[]`, tools `[]`, maxTokens 800 (the extension's overloads).
    func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>

    /// Start whatever the provider needs before its first request (Codex's app-server); nothing for most.
    func warm() async throws
}

extension Provider {
    public func warm() async throws {}
    public var coordinateSpace: String? { nil }
    public var timing: StreamTiming? { nil }

    public func stream(_ messages: [Message]) -> AsyncThrowingStream<StreamChunk, Error> {
        stream(messages, images: [], tools: [], maxTokens: 800)
    }

    public func stream(_ messages: [Message], images: [Frame]) -> AsyncThrowingStream<StreamChunk, Error> {
        stream(messages, images: images, tools: [], maxTokens: 800)
    }

    public func stream(_ messages: [Message], images: [Frame], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        stream(messages, images: images, tools: [], maxTokens: maxTokens)
    }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec])
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        stream(messages, images: images, tools: tools, maxTokens: 800)
    }
}

/// What a generator body yields through (`yield text`).
public struct ProviderYield: Sendable {
    let continuation: AsyncThrowingStream<StreamChunk, Error>.Continuation

    public func callAsFunction(_ chunk: StreamChunk) { continuation.yield(chunk) }
    public func callAsFunction(_ text: String) { continuation.yield(.text(text)) }
}

public enum STProvidersBase {
    // MARK: keys from the app

    private static let keyLock = NSLock()
    nonisolated(unsafe) private static var lookup: (@Sendable (String) -> String?)?

    /// The app's key lookup (vendor -> key), or nil. Murmur reads its keys from the Keychain here.
    public static var keyLookup: (@Sendable (String) -> String?)? {
        get { keyLock.lock(); defer { keyLock.unlock() }; return lookup }
        set { keyLock.lock(); lookup = newValue; keyLock.unlock() }
    }

    /// The key the app hands over for `vendor` (nil without a lookup, or for an empty key).
    public static func appKey(_ vendor: String) -> String? {
        guard let key = keyLookup?(vendor), !key.isEmpty else { return nil }
        return key
    }

    /// `config.api_key(vendor)` (the environment the config reads, now), else the app's key for it.
    public static func apiKey(_ config: Config, _ vendor: String) -> String? {
        config.apiKey(vendor) ?? appKey(vendor)
    }

    /// A token count as this port keeps it: an int, else nil (Python keeps whatever the reply held).
    public static func tokens(_ v: PyValue) -> Int? {
        if case .int(let i) = v { return i }
        return nil
    }

    // MARK: async generators

    /// A stream from a generator body: it starts when the stream is first read, ends with the body's error, and is
    /// cancelled when the reader stops.
    public static func generator(_ body: @escaping @Sendable (ProviderYield) async throws -> Void)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        let box = LazyStream(body)
        return AsyncThrowingStream(unfolding: { try await box.next() })
    }
}

/// Starts the body on the first `next()`; cancels it when released (the reader stopped).
final class LazyStream: @unchecked Sendable {
    private let body: @Sendable (ProviderYield) async throws -> Void
    private var iterator: AsyncThrowingStream<StreamChunk, Error>.AsyncIterator?
    private var task: Task<Void, Never>?

    init(_ body: @escaping @Sendable (ProviderYield) async throws -> Void) { self.body = body }

    deinit { task?.cancel() }

    func next() async throws -> StreamChunk? {
        if iterator == nil {
            let (stream, continuation) = AsyncThrowingStream<StreamChunk, Error>.makeStream()
            let body = self.body
            let task = Task {
                do {
                    try await body(ProviderYield(continuation: continuation))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
            self.task = task
            iterator = stream.makeAsyncIterator()
        }
        return try await iterator!.next()
    }
}
