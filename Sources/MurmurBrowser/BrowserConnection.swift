// The Chrome DevTools Protocol over Murmur's pipe: a command gets a number and waits for the answer with that
// number; everything else the browser says is an event, handed to whoever listens.

import Foundation

#if !os(Windows)
/// One thing the browser said without being asked: a page loaded, a dialog opened, a tab appeared.
public struct BrowserEvent: @unchecked Sendable {
    public let method: String
    /// The tab's session it came from; nil for the browser itself.
    public let session: String?
    public let params: [String: Any]
}

/// An answer's fields. Plain JSON, held in a box so it can cross to whoever asked.
public struct BrowserReply: @unchecked Sendable {
    public let fields: [String: Any]

    public subscript(_ key: String) -> Any? { fields[key] }
    public func string(_ key: String) -> String? { fields[key] as? String }
    public func object(_ key: String) -> [String: Any]? { fields[key] as? [String: Any] }
}

public final class BrowserConnection: @unchecked Sendable {
    private let pipe: BrowserPipe
    private let lock = NSLock()
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<Result<BrowserReply, BrowserFailure>, Never>] = [:]
    private var listeners: [Int: (BrowserEvent) -> Void] = [:]
    private var nextListener = 1
    private var gone = false
    /// Called once, when the browser has gone.
    public var onGone: (@Sendable () -> Void)?

    init(pipe: BrowserPipe) {
        self.pipe = pipe
        let reader = Thread { [weak self] in
            pipe.readAll { message in self?.received(message) }
            self?.ended()
        }
        reader.name = "Murmur browser pipe"
        reader.stackSize = 1 << 20
        reader.start()
    }

    public var isAlive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !gone
    }

    public var processID: Int32 { pipe.pid }

    /// Sends a command and waits for its answer. `session`: the tab it's for; nil for the browser itself.
    public func send(_ method: String, _ params: [String: Any] = [:], session: String? = nil,
                     timeout: Double = 30) async throws -> BrowserReply {
        var message: [String: Any] = ["method": method, "params": params]
        if let session { message["sessionId"] = session }
        guard let id = newID() else { throw BrowserFailure.gone }
        message["id"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: message) else {
            throw BrowserFailure.refused("\(method): its parameters aren't JSON")
        }
        let result: Result<BrowserReply, BrowserFailure> = await withCheckedContinuation { continuation in
            guard self.wait(id, continuation) else {
                continuation.resume(returning: .failure(.gone))
                return
            }
            if !pipe.send(data) {
                finish(id, .failure(.gone))
                return
            }
            // The answer, or this: whichever comes first.
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(id, .failure(.timeout(method)))
            }
        }
        return try result.get()
    }

    /// Sends a command without waiting for its answer (which is dropped when it comes). For a tab that is held
    /// until it's told to run: it answers nothing before that, so what it must hear first is sent ahead.
    public func post(_ method: String, _ params: [String: Any] = [:], session: String? = nil) {
        var message: [String: Any] = ["method": method, "params": params]
        if let session { message["sessionId"] = session }
        guard let id = newID() else { return }
        message["id"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        _ = pipe.send(data)
    }

    /// The next command's number; nil when the browser has gone.
    private func newID() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard !gone else { return nil }
        nextID += 1
        return nextID - 1
    }

    private func wait(_ id: Int, _ continuation: CheckedContinuation<Result<BrowserReply, BrowserFailure>, Never>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !gone else { return false }
        waiting[id] = continuation
        return true
    }

    private func finish(_ id: Int, _ result: Result<BrowserReply, BrowserFailure>) {
        lock.lock()
        let continuation = waiting.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(returning: result)
    }

    /// Listens to everything the browser says. The token stops it (`stopListening`). Called on the pipe's thread:
    /// keep it short.
    @discardableResult
    public func listen(_ handler: @escaping (BrowserEvent) -> Void) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let token = nextListener
        nextListener += 1
        listeners[token] = handler
        return token
    }

    public func stopListening(_ token: Int) {
        lock.lock()
        listeners[token] = nil
        lock.unlock()
    }

    /// Waits for one event that `matches`, up to `timeout` seconds. Nil when none came.
    public func waitFor(_ method: String, session: String? = nil, timeout: Double,
                        where matches: @escaping ([String: Any]) -> Bool = { _ in true }) async -> BrowserEvent? {
        let box = EventBox()
        let token = listen { event in
            guard event.method == method, session == nil || event.session == session, matches(event.params) else { return }
            box.resolve(event)
        }
        defer { stopListening(token) }
        return await box.wait(timeout: timeout)
    }

    private func received(_ data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let id = object["id"] as? Int {
            if let error = object["error"] as? [String: Any] {
                finish(id, .failure(.refused((error["message"] as? String) ?? "the browser refused")))
            } else {
                finish(id, .success(BrowserReply(fields: (object["result"] as? [String: Any]) ?? [:])))
            }
            return
        }
        guard let method = object["method"] as? String else { return }
        let event = BrowserEvent(method: method, session: object["sessionId"] as? String,
                                 params: (object["params"] as? [String: Any]) ?? [:])
        lock.lock()
        let handlers = Array(listeners.values)
        lock.unlock()
        for handler in handlers { handler(event) }
    }

    private func ended() {
        lock.lock()
        let already = gone
        gone = true
        let left = waiting
        waiting = [:]
        lock.unlock()
        for (_, continuation) in left { continuation.resume(returning: .failure(.gone)) }
        if !already { onGone?() }
    }

    /// Asks the browser to close (so it writes its cookies down), then makes sure the process ends.
    public func close() async {
        _ = try? await send("Browser.close", timeout: 3)
        pipe.shutDown()
    }

    /// Ends the process without asking: for when Murmur itself is quitting and can't wait.
    public func closeNow() {
        pipe.shutDown(grace: 1)
    }
}

/// One event, waited for with a time limit.
final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<BrowserEvent?, Never>?
    private var early: BrowserEvent?
    private var done = false

    func resolve(_ event: BrowserEvent?) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let waiting = continuation
        continuation = nil
        if waiting == nil { early = event }
        lock.unlock()
        waiting?.resume(returning: event)
    }

    /// Keeps the continuation until the event comes; when it already has, gives it back at once.
    private func hold(_ continuation: CheckedContinuation<BrowserEvent?, Never>) -> (event: BrowserEvent?, Void)? {
        lock.lock()
        defer { lock.unlock() }
        if done { return (early, ()) }
        self.continuation = continuation
        return nil
    }

    func wait(timeout: Double) async -> BrowserEvent? {
        await withCheckedContinuation { (continuation: CheckedContinuation<BrowserEvent?, Never>) in
            if let ready = self.hold(continuation) {
                continuation.resume(returning: ready.event)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.resolve(nil) }
        }
    }
}
#endif
