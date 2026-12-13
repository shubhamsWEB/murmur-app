import Foundation
import LlamaRuntime
import MurmurIndex
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// `murmur-engine agent-service [--socket PATH | --stdio] [--agent-model FILE] [--idle SECONDS]`: Murmur Agent, the
/// model commands run on, for the app. It answers Ollama's chat request with Ollama's reply, made the way Ollama makes
/// it (`AgentChat`, `LlamaAgent`), so the app treats it as it treats Ollama.
///
/// On the Mac (and Linux) it listens on a Unix socket in Application Support: one request per connection, one JSON line
/// each way. With `--stdio` (always, on Windows) the app that started it writes requests on its standard input and
/// reads the replies on its standard output, each with the request's `id`, as the search service's: no socket, no
/// port, nothing another program can reach.
///   → {"op": "chat", "messages": […], "tools": […], "think": false, "options": {"temperature": 0, "num_predict": n},
///      "stable_system": n}   (how many characters of the system message are the same every command: its state is saved)
///   ← {"message": {"role": "assistant", "content": …, "tool_calls": […]}, "stats": {…}}
///   → {"op": "decide", "system": …, "user": …, "field": …, "options": [...]}        ← {"choice": …}
///   → {"op": "warm", "system": …, "tools": […]}   loads the model and reads these rules ahead of a command  ← {"ok": true}
///   → {"op": "status"}                             ← {"loaded": …, "model": …, "context": …}
///   → {"op": "release"}                            frees the model now                                       ← {"ok": true}
///   → {"op": "cancel", "id": n}                    (--stdio) stops request n where it is; it still gets its reply
///   → {"op": "quit"}                               (--stdio) ends the service
///   ← {"error": …} when it can't
/// Requests are answered in order, at the app's priority (a person is waiting). The model stays loaded while commands
/// come (Ollama's keep_alive), is freed after a quiet spell, sooner on a small machine or when the Mac asks for memory,
/// and the service exits once it's been unused for `--idle` seconds (the app starts it again when it's next needed).
func agentService(_ args: Arguments) -> Int32 {
    let small = AgentModelFiles.isSmallMachine()
    let keepAlive: TimeInterval = small ? 180 : 900
    let idle = Double(args.values["--idle"] ?? "") ?? keepAlive + 120
    let host = AgentHost(file: args.values["--agent-model"].map(URL.init(fileURLWithPath:)), small: small)
    #if os(Windows)
    return agentServiceOnPipes(host, keepAlive: keepAlive, idle: idle)
    #else
    if args.flags.contains("--stdio") { return agentServiceOnPipes(host, keepAlive: keepAlive, idle: idle) }
    let path = args.values["--socket"] ?? AgentModelFiles.socket.path
    guard let server = UnixSocket.listen(at: path) else { return 0 }   // another one already listens there
    defer { close(server); unlink(path) }
    #if os(macOS)
    // The Mac running low: what can be read again goes first, then (if no command is running) the model itself.
    let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())
    pressure.setEventHandler { host.memoryPressure(critical: pressure.data.contains(.critical)) }
    pressure.resume()
    #endif
    var last = Date()
    while Date().timeIntervalSince(last) < idle {
        host.unloadIfIdle(after: keepAlive)
        guard let client = UnixSocket.accept(server, timeout: 1) else { continue }
        defer { close(client) }
        guard let line = UnixSocket.readLine(client, timeout: 30),
              let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
        let reply = host.handle(request, clientGone: { UnixSocket.hungUp(client) })
        if let data = try? JSONSerialization.data(withJSONObject: reply) {
            UnixSocket.write(client, data + Data("\n".utf8))
        }
        last = Date()
    }
    host.unload()
    return 0
    #endif
}

/// The service on its standard input and output (`--stdio`). A thread reads the requests as they come, so one that's
/// running can be cancelled, and the app going away (its end of the pipe closed) ends the service at once.
private func agentServiceOnPipes(_ host: AgentHost, keepAlive: TimeInterval, idle: TimeInterval) -> Int32 {
    let inbox = AgentInbox()
    Thread.detachNewThread {
        while let line = readLine() {
            guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            switch request["op"] as? String {
            case "cancel": inbox.cancel((request["id"] as? NSNumber)?.intValue)
            case "quit": inbox.close()
            default: inbox.add(request)
            }
        }
        inbox.close()
    }
    emit(["event": "ready"])
    var last = Date()
    while Date().timeIntervalSince(last) < idle {
        host.unloadIfIdle(after: keepAlive)
        guard let request = inbox.next(timeout: 1) else {
            if inbox.closed { break }
            continue
        }
        let id = (request["id"] as? NSNumber)?.intValue
        var reply = host.handle(request, clientGone: { inbox.closed || inbox.cancelled(id) })
        reply["id"] = request["id"] ?? NSNull()
        emit(reply)
        inbox.done(id)
        last = Date()
    }
    host.unload()
    #if os(Linux)
    // glibc's exit() flushes the C streams under stdin's lock, which the reader holds in readLine(): it would never
    // end. The replies went straight to the file descriptor; nothing is left to flush.
    _exit(0)
    #else
    return 0
    #endif
}

/// The requests read and not yet answered, and which of them were cancelled.
private final class AgentInbox: @unchecked Sendable {
    private let condition = NSCondition()
    private var waiting: [[String: Any]] = []
    private var stopped: Set<Int> = []
    private var ended = false

    var closed: Bool { condition.withLock { ended } }

    func add(_ request: [String: Any]) {
        condition.withLock {
            waiting.append(request)
            condition.signal()
        }
    }

    func close() {
        condition.withLock {
            ended = true
            condition.signal()
        }
    }

    func cancel(_ id: Int?) {
        guard let id else { return }
        condition.withLock { _ = stopped.insert(id) }
    }

    func cancelled(_ id: Int?) -> Bool {
        guard let id else { return false }
        return condition.withLock { stopped.contains(id) }
    }

    func done(_ id: Int?) {
        guard let id else { return }
        condition.withLock { _ = stopped.remove(id) }
    }

    /// The next request, waiting up to `timeout` seconds for one.
    func next(timeout: TimeInterval) -> [String: Any]? {
        condition.withLock {
            if waiting.isEmpty, !ended { _ = condition.wait(until: Date().addingTimeInterval(timeout)) }
            return waiting.isEmpty ? nil : waiting.removeFirst()
        }
    }
}

/// The loaded model and what's done with it; one request at a time (the service's loop), except memory warnings.
final class AgentHost: @unchecked Sendable {
    private let lock = NSLock()
    private var agent: LlamaAgent?
    private var lastUse = Date()
    private var running = false
    private let file: URL?
    private let small: Bool

    init(file: URL?, small: Bool) {
        self.file = file
        self.small = small
    }

    func handle(_ request: [String: Any], clientGone: @escaping () -> Bool) -> [String: Any] {
        let op = request["op"] as? String ?? "chat"
        switch op {
        case "status":
            return lock.withLock {
                ["loaded": agent != nil,
                 "model": (agent?.file ?? file ?? AgentModelFiles.installed())?.lastPathComponent ?? "",
                 "installed": (file ?? AgentModelFiles.installed()) != nil,
                 "context": Int(agent?.settings.contextSize ?? LlamaAgent.Settings.forMachine(snapshotFolder: nil).contextSize)]
            }
        case "release":
            unload()
            return ["ok": true]
        default:
            break
        }
        do {
            let agent = try loaded()
            lock.withLock { running = true }
            defer {
                lock.withLock {
                    running = false
                    lastUse = Date()
                }
                if small { touchBusy() }
            }
            switch op {
            case "warm":
                // Reads the rules so the first command doesn't (saved to disk for every later one too).
                if let system = request["system"] as? String {
                    let messages: [[String: Any]] = [["role": "system", "content": system], ["role": "user", "content": ""]]
                    let prompt = AgentChat.render(messages: messages, tools: request["tools"] as? [[String: Any]] ?? [],
                                                  stableSystem: request["stable_system"] as? Int ?? system.count)
                    _ = try agent.complete(prompt, sampling: .init(maxTokens: 0), stop: clientGone)
                }
                return ["ok": true]
            case "decide":
                let messages: [[String: Any]] = [["role": "system", "content": request["system"] as? String ?? ""],
                                                 ["role": "user", "content": request["user"] as? String ?? ""]]
                let field = request["field"] as? String ?? "answer"
                let options = request["options"] as? [String] ?? []
                let grammar = LlamaAgent.choiceGrammar(field: field, options: options)
                let (text, stats) = try agent.complete(AgentChat.render(messages: messages, tools: []),
                                                       sampling: .init(maxTokens: request["max"] as? Int ?? 24, grammar: grammar),
                                                       stop: clientGone)
                let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
                return ["choice": object?[field] as? String ?? "", "stats": stats.json]
            default:
                let messages = request["messages"] as? [[String: Any]] ?? []
                let tools = request["tools"] as? [[String: Any]] ?? []
                let options = request["options"] as? [String: Any] ?? [:]
                let think = request["think"] as? Bool ?? false
                var sampling = LlamaAgent.Sampling(temperature: (options["temperature"] as? NSNumber)?.doubleValue ?? 0,
                                                   maxTokens: (options["num_predict"] as? NSNumber)?.intValue)
                if let seed = (options["seed"] as? NSNumber)?.uint32Value { sampling.seed = seed }
                if request["format"] != nil { sampling.grammar = LlamaReader.json }
                let prompt = AgentChat.render(messages: messages, tools: tools, think: think,
                                              stableSystem: request["stable_system"] as? Int)
                let (text, stats) = try agent.complete(prompt, sampling: sampling, stop: clientGone)
                do {
                    let reply = try AgentChat.parse(text, tools: tools)
                    return ["message": reply.message, "stats": stats.json]
                } catch let problem as AgentChat.ParseError {
                    // As Ollama answers a call it can't read: the app asks again, sampling a little.
                    return ["error": problem.description, "stats": stats.json]
                }
            }
        } catch {
            return ["error": "\(error)"]
        }
    }

    private func loaded() throws -> LlamaAgent {
        try lock.withLock {
            if let agent { return agent }
            guard let file = file ?? AgentModelFiles.installed() else {
                throw WorkerError.notFound("Murmur Agent isn't downloaded yet")
            }
            if small { touchBusy() }
            let agent = try LlamaAgent(file: file, settings: .forMachine(snapshotFolder: AgentModelFiles.states))
            self.agent = agent
            return agent
        }
    }

    func unloadIfIdle(after keepAlive: TimeInterval) {
        let freed: Bool = lock.withLock {
            guard agent != nil, !running, Date().timeIntervalSince(lastUse) > keepAlive else { return false }
            agent?.close()
            agent = nil
            return true
        }
        if freed, small { try? FileManager.default.removeItem(at: AgentModelFiles.busyMarker) }
    }

    func unload() {
        lock.withLock {
            agent?.close()
            agent = nil
        }
        if small { try? FileManager.default.removeItem(at: AgentModelFiles.busyMarker) }
    }

    func memoryPressure(critical: Bool) {
        lock.withLock {
            guard !running else { return }      // a command's request finishes first
            agent?.trim()
            if critical, Date().timeIntervalSince(lastUse) > 20 {
                agent?.close()
                agent = nil
            }
        }
    }

    private func touchBusy() {
        let marker = AgentModelFiles.busyMarker
        if !FileManager.default.fileExists(atPath: marker.path) {
            FileManager.default.createFile(atPath: marker.path, contents: Data())
        } else {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: marker.path)
        }
    }
}
