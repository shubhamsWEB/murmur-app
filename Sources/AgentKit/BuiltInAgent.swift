import Foundation
import Observation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Murmur Agent run by Murmur itself (`murmur-engine agent-service`: llama.cpp in Murmur's engine), so commands work
/// with nothing else installed. It takes Ollama's chat request and gives Ollama's reply, made the way Ollama makes
/// them, so `OllamaClient` sends Murmur Agent's requests here and everything above it is unchanged.
///
/// Used for Murmur Agent when its file is downloaded (`AgentDownload`); for any other local model, and for Murmur
/// Agent before it's downloaded, Ollama as before. When Ollama isn't there at all, the built-in model answers for the
/// other local models too, so a command never fails for want of Ollama.
public enum BuiltInAgent {
    static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Murmur")
    }
    /// The same name as `AgentModelFiles` (MurmurIndex).
    static let fileName = "murmur-agent-v1-Q4_K_M.gguf"
    public static let sizeText = "2.8 GB"
    public static var socket: URL { support.appendingPathComponent("agent.sock") }

    /// Whether the model is downloaded (only a verified file gets its final name).
    public static var installed: Bool {
        FileManager.default.fileExists(atPath: support.appendingPathComponent("Models/\(fileName)").path)
    }

    /// The local models it runs: Murmur Agent as Ollama names it (`murmur-agent`, `…:v1`, `shubhama664/murmur-agent:v1`).
    /// Later versions trained on the short prompt (v2 on) stay in Ollama until their file is here.
    public static func serves(_ model: String) -> Bool {
        let parts = model.split(separator: ":", maxSplits: 1).map(String.init)
        guard let name = parts.first, name == LocalModels.agent || name.hasSuffix("/" + LocalModels.agent) else { return false }
        return parts.count == 1 || parts[1] == "v1" || parts[1] == "latest"
    }

    public enum Problem: LocalizedError {
        case unavailable
        case failed(String)
        public var errorDescription: String? {
            switch self {
            case .unavailable: return "Murmur's own model isn't ready."
            case .failed(let why): return why
            }
        }
    }

    // MARK: Asking

    /// One Ollama-style chat turn: the reply message as Ollama's /api/chat gives it.
    static func chat(messages: [[String: Any]], tools: [[String: Any]], maxTokens: Int?, temperature: Double,
                     timeout: TimeInterval) async throws -> [String: Any] {
        var options: [String: Any] = ["temperature": temperature]
        if let maxTokens { options["num_predict"] = maxTokens }
        var body: [String: Any] = ["op": "chat", "messages": messages, "tools": tools, "think": false, "options": options]
        if let system = messages.first?["content"] as? String, messages.first?["role"] as? String == "system",
           let stable = stablePart(of: system) {
            body["stable_system"] = stable
        }
        let reply = try await ask(body, timeout: timeout)
        if let stats = reply["stats"] as? [String: Any] { lastStats = stats }
        if let error = reply["error"] as? String { throw Problem.failed(error) }
        guard let message = reply["message"] as? [String: Any] else { throw Problem.failed("no answer") }
        return message
    }

    /// The last request's timings (prompt tokens, how many were reused, milliseconds), for the log.
    nonisolated(unsafe) public static var lastStats: [String: Any]?

    /// One of `options` for `field`, as a short constrained answer (Ollama's `format` with an enum).
    static func decide(system: String, user: String, field: String, options: [String], timeout: TimeInterval) async
        -> String? {
        let reply = try? await ask(["op": "decide", "system": system, "user": user, "field": field, "options": options,
                                    "max": 24], timeout: timeout)
        guard let choice = reply?["choice"] as? String, options.contains(choice) else { return nil }
        return choice
    }

    /// Loads the model (and reads these rules) ahead of a command, so the first command starts at once.
    public static func warm(system: String? = nil, tools: [[String: Any]] = []) {
        guard installed else { return }
        DispatchQueue.global(qos: .utility).async {
            var body: [String: Any] = ["op": "warm"]
            if let system {
                body["system"] = system
                body["tools"] = tools
                if let stable = stablePart(of: system) { body["stable_system"] = stable }
            }
            _ = request(body, timeout: 600)
        }
    }

    /// How much of Murmur's system message is the same every command: its rules, before the skills and the context
    /// (`CommandAgent.route`: rules, skills, then "Now: …"). Their model state is then saved once and reused.
    static func stablePart(of system: String) -> Int? {
        let ends = ["\n\n# Skills", "\n\nNow: "].compactMap { system.range(of: $0)?.lowerBound }
        guard let end = ends.min() else { return nil }
        return system.distance(from: system.startIndex, to: end)
    }

    /// The request on a background thread; a cancelled command closes the connection (the service stops early).
    static func ask(_ body: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        guard installed else { throw Problem.unavailable }
        let box = Connection()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    if let reply = request(body, timeout: timeout, connection: box) {
                        continuation.resume(returning: reply)
                    } else {
                        continuation.resume(throwing: box.isCancelled ? CancellationError() : Problem.unavailable)
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// The open connection, so a cancelled command can close it from another thread.
    final class Connection: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32 = -1
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func set(_ value: Int32) -> Bool {
            lock.withLock {
                fd = value
                return !cancelled
            }
        }
        func cancel() {
            lock.withLock {
                cancelled = true
                if fd >= 0 { shutdown(fd, Int32(SHUT_RDWR)) }
            }
        }
    }

    /// One request to the agent service, starting it when it isn't running.
    static func request(_ body: [String: Any], timeout: Double, connection: Connection? = nil) -> [String: Any]? {
        var fd = LocalReader.connect(socket.path)
        if fd == nil, launch() {
            let deadline = Date().addingTimeInterval(15)
            while fd == nil, Date() < deadline {
                usleep(100_000)
                fd = LocalReader.connect(socket.path)
            }
        }
        guard let fd else { return nil }
        defer { close(fd) }
        if let connection, !connection.set(fd) { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        LocalReader.send(fd, data + Data("\n".utf8))
        guard let line = LocalReader.readLine(fd, timeout: timeout),
              let reply = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
        return reply
    }

    /// Starts the agent service (it frees the model after a quiet spell and exits a little later).
    static func launch() -> Bool {
        guard installed, let engine = LocalReader.engine else { return false }
        let process = Process()
        process.executableURL = engine
        process.arguments = ["agent-service"]
        process.qualityOfService = .userInitiated     // a person is waiting for its answers
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return (try? process.run()) != nil
    }
}

/// Downloads Murmur Agent for the built-in model (`murmur-engine download-agent-model`: checked byte for byte, copied
/// from Ollama instead when it's already there), in the background, picking up where it stopped. Settings and setup
/// show how far it is.
@MainActor
@Observable
public final class AgentDownload {
    public static let shared = AgentDownload()

    public enum State: Equatable, Sendable {
        case idle
        case downloading(done: Int64, total: Int64)
        case verifying
        case waiting(String)
        case done
        case failed(String)
    }

    public private(set) var state: State = .idle
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var buffer = Data()

    init() {
        if BuiltInAgent.installed { state = .done }
    }

    public var isDownloading: Bool {
        switch state {
        case .downloading, .verifying, .waiting: return true
        default: return false
        }
    }

    /// Starts the download unless the model is there or it's already coming.
    public func ensure() {
        guard !BuiltInAgent.installed else { state = .done; return }
        guard process?.isRunning != true, let engine = LocalReader.engine else { return }
        let process = Process()
        process.executableURL = engine
        process.arguments = ["download-agent-model"]
        process.qualityOfService = .utility
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            Task { @MainActor in self?.read(data) }
        }
        process.terminationHandler = { [weak self] ended in
            let status = ended.terminationStatus
            Task { @MainActor in self?.ended(status) }
        }
        do {
            try process.run()
            self.process = process
            state = .downloading(done: 0, total: 0)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func read(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[..<end]
            buffer.removeSubrange(...end)
            guard let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            switch event["event"] as? String {
            case "progress":
                state = .downloading(done: (event["all_bytes"] as? NSNumber)?.int64Value ?? 0,
                                     total: (event["all_total"] as? NSNumber)?.int64Value ?? 0)
            case "verifying": state = .verifying
            case "waiting": state = .waiting("Waiting for the internet")
            case "retry": state = .waiting(event["message"] as? String ?? "Trying again")
            case "error": state = .failed(event["message"] as? String ?? "The download failed")
            case "done": state = .done
            default: break
            }
        }
    }

    private func ended(_ status: Int32) {
        process = nil
        if BuiltInAgent.installed {
            state = .done
            BuiltInAgent.warm()
        } else if case .failed = state {
        } else {
            state = .failed("The download stopped (\(status)). It starts again next time.")
        }
    }

    /// One line for Settings and setup, or nil when there's nothing to say.
    public var summary: String? {
        switch state {
        case .idle: return nil
        case .done: return "Murmur Agent is on this Mac."
        case .downloading(let done, let total):
            guard total > 0 else { return "Downloading Murmur Agent…" }
            return "Downloading Murmur Agent: \(Int(Double(done) / Double(total) * 100))% of "
                + ByteCountFormatter.string(fromByteCount: total, countStyle: .file) + "."
        case .verifying: return "Checking Murmur Agent…"
        case .waiting(let why): return "Murmur Agent: \(why)."
        case .failed(let why): return "Murmur Agent didn't download: \(why)"
        }
    }
}
