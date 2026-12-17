// Port of starling/providers/chatgpt.py (Starling, MIT; scripts/licenses/screen-agent-LICENSE.txt).
//
// ChatGPT plan provider: plans through the user's own Codex CLI.
//
// `chatgpt:` runs the Codex CLI the user already installed and signed in with (`codex login`), in app-server mode over
// stdio (JSON-RPC, one JSON object per line). People with a ChatGPT plan can then run the brain without an API key. It
// finds `codex` in the usual install folders, then absolute PATH folders, or takes an absolute `codex_bin` /
// STARLING_CODEX_BIN, and trusts only a file and folder owned by root or the user and not writable by others; it never
// installs anything; every Codex command runs with that one path, a trimmed environment (no API keys) and the home or
// an empty folder as its working folder; it never reads the user's Codex credentials; Codex runs locked down (tools,
// apps, plugins, web search and every MCP server off, read-only sandbox, approvals never granted, ephemeral threads),
// and the model gets exactly one tool, `starling_commands`, whose lines are yielded as text for the brain's parser and
// safety gate. Any other tool fails the step closed.
//
// Each `stream()` is one ephemeral thread with one turn. One app-server process is shared per command line. The
// Rust port (providers/chatgpt.rs) has the same shape: a `ChatGPTTransport` peer (the child process, or a test's), a
// reader task, and a turn whose cleanup (unsubscribe, interrupt an unfinished turn, timing) runs however it ends.

import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public enum STProvidersChatGPT {
    public static let TOOL_NAME = "starling_commands"
    public static let MAX_LINES_PER_CALL = 24
    public static let MAX_LINE_CHARS = 2000

    public static let TOOL_DESCRIPTION = "Hand Starling the next command lines to run on the user's Mac. Each string is "
        + "one command in the Starling grammar from your instructions (for example: press cmd+t, click 412 230, type "
        + "\"hello\", done \"summary\"). Starling checks every line with its safety gate before anything happens."

    /// The one dynamic tool Codex gets.
    public static var toolSpec: PyValue {
        [
            "type": "function",
            "name": .str(TOOL_NAME),
            "description": .str(TOOL_DESCRIPTION),
            "inputSchema": [
                "type": "object",
                "properties": [
                    "lines": [
                        "type": "array",
                        "items": ["type": "string"],
                        "minItems": 1,
                        "maxItems": .int(MAX_LINES_PER_CALL),
                        "description": "Command lines, in order, one command per string.",
                    ],
                ],
                "required": ["lines"],
                "additionalProperties": false,
            ],
        ]
    }

    public static let TOOL_PREAMBLE = "You are running inside Starling through the Codex CLI. You have exactly one "
        + "tool, \(TOOL_NAME). Deliver this turn's command lines by calling \(TOOL_NAME) once with all of them, then "
        + "end your turn. Do not write the commands as chat text and do not use any other tool.\n\n"

    /// Codex features turned off for this process, when this Codex version has them.
    public static let DISABLE_FEATURES = [
        "shell_tool", "unified_exec", "apps", "plugins", "browser_use", "browser_use_external", "computer_use",
        "in_app_browser", "image_generation", "view_image", "multi_agent", "multi_agent_v2", "memories", "hooks",
        "goals", "sleep_tool", "tool_suggest", "web_search_request", "web_search_cached", "standalone_web_search",
        "skill_mcp_dependency_install", "request_permissions_tool",
    ]
    /// Fail closed: refuse to run a Codex that cannot turn these off.
    public static let REQUIRED_DISABLED = ["shell_tool"]
    /// Thread items a turn may contain. Anything else means Codex used a tool it should not have.
    public static let ALLOWED_ITEMS = ["userMessage", "agentMessage", "reasoning", "plan", "dynamicToolCall",
                                       "contextCompaction"]
    static let V1_APPROVALS = ["execCommandApproval", "applyPatchApproval"]
    static let V2_APPROVALS = ["item/commandExecution/requestApproval", "item/fileChange/requestApproval"]

    public static let SIGN_IN_HINT = "Run `codex login` in Terminal and choose Sign in with ChatGPT."
    public static let INSTALL_HINT = "Starling could not find a trusted Codex CLI. Install it yourself (see "
        + "developers.openai.com/codex), run `codex login`, or set codex_bin / STARLING_CODEX_BIN to its absolute path."
    public static let MCP_LIST_FAILED = "could not list Codex MCP servers, so Starling cannot turn them off"
    /// The package version the client reports (the Python package's `__version__`).
    public static let VERSION = "0.2.0"

    /// `_BARE_KEY`: `^[A-Za-z0-9_-]+$`
    static func bareKey(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy {
            ($0.isASCII && (CharacterSet.alphanumerics.contains($0))) || $0 == "_" || $0 == "-"
        }
    }

    /// Python's `str(x)[:n]` for an error message field (`x or default`).
    static func strPrefix(_ v: PyValue?, _ fallback: String, _ n: Int) -> String {
        let s = (v?.truthy ?? false) ? v!.pyStr : fallback
        return STPy.slice(s, 0, n)
    }

    // MARK: finding the CLI

    /// Groups whose members can already act as root (macOS): wheel, admin.
    static let TRUSTED_GIDS: [UInt32] = [0, 80]
    static let SYSTEM_PATH = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    static func join(_ a: String, _ b: String) -> String { a.hasSuffix("/") ? a + b : a + "/" + b }
    static func parent(_ p: String) -> String {
        let d = (p as NSString).deletingLastPathComponent
        return d.isEmpty ? (p.hasPrefix("/") ? "/" : "") : d
    }

    static func exists(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0
    }

    static func isDir(_ p: String) -> Bool {
        var st = stat()
        return stat(p, &st) == 0 && (st.st_mode & 0o170000) == 0o040000
    }

    /// Where `codex` usually lives. Searched before PATH, so an earlier PATH folder cannot shadow a normal install.
    public static func candidateDirs(_ home: String) -> [String] {
        var dirs = [join(home, ".local/bin"), "/opt/homebrew/bin", "/usr/local/bin", join(home, ".npm-global/bin"),
                    join(home, ".bun/bin"), join(home, ".volta/bin"), join(home, ".cargo/bin")]
        let nvm = join(home, ".nvm/versions/node")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: nvm)) ?? []
        let bins = names.filter { !$0.hasPrefix(".") }.map { join(join(nvm, $0), "bin") }.filter(exists)
        dirs += bins.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }.reversed()
        return dirs
    }

    /// Windows needs a native ownership check before a CLI can be trusted.
    public static var ownershipIssue: String? {
        #if os(Windows)
            return "Starling could not find a trusted Codex CLI because file ownership checks are unavailable on this "
                + "platform. Choose another provider."
        #else
            return nil
        #endif
    }

    /// Owned by root or this user, not writable by others (or by a group that is not wheel/admin).
    public static func safeOwner(_ path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        let me = getuid()
        if !(st.st_uid == 0 || st.st_uid == me) || st.st_mode & 0o002 != 0 { return false }
        return st.st_mode & 0o020 == 0 || TRUSTED_GIDS.contains(UInt32(st.st_gid))
    }

    /// `os.path.realpath`: what the path resolves to, as far as it exists.
    static func realpath(_ p: String) -> String {
        guard let r = Glibc_realpath(p) else { return p }
        return r
    }

    /// `path` itself (absolute, unresolved) when it is an executable file that nobody but root, admins or this user
    /// can replace: the file, its folder, and the file and folder a symlink points to. Else nil.
    public static func trustedExecutable(_ path: String) -> String? {
        guard path.hasPrefix("/"), let real = Glibc_realpath(path) else { return nil }
        var st = stat()
        guard stat(real, &st) == 0, (st.st_mode & 0o170000) == 0o100000, access(real, X_OK) == 0 else { return nil }
        return [parent(path), real, parent(real)].allSatisfy(safeOwner) ? path : nil
    }

    /// PATH folders that may be searched: absolute only, never empty, relative or the current folder.
    public static func pathDirs(_ env: [String: String]) -> [String] {
        let cwd = realpath(FileManager.default.currentDirectoryPath)
        return STPy.split(env["PATH"] ?? "", ":").filter { !$0.isEmpty && $0.hasPrefix("/") && realpath($0) != cwd }
    }

    /// `find_codex(config, env, home)`: the absolute path to the user's Codex CLI, or nil. Looks only; never installs.
    public static func findCodex(_ codexBin: String?, env: [String: String], home: String) -> String? {
        if ownershipIssue != nil { return nil }
        var explicit = codexBin ?? ""
        if explicit.isEmpty { explicit = env["STARLING_CODEX_BIN"] ?? "" }
        explicit = STPy.strip(explicit)
        if !explicit.isEmpty {
            let p = STConfig.expandUser(explicit)
            return p.hasPrefix("/") ? trustedExecutable(p) : nil
        }
        var seen = Set<String>()
        for folder in candidateDirs(home) + pathDirs(env) {
            if seen.contains(folder) || !safeOwner(folder) { continue }
            seen.insert(folder)
            if let found = trustedExecutable(join(folder, "codex")) { return found }
        }
        return nil
    }

    /// Environment variables Codex keeps: what it needs to run and reach the network, never the brain's API keys.
    public static let ENV_KEEP: Set<String> = [
        "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM", "CODEX_HOME", "SSL_CERT_FILE", "SSL_CERT_DIR",
        "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "no_proxy", "all_proxy",
        "__CF_USER_TEXT_ENCODING",
    ]

    /// `child_env(codex)`: a trimmed environment for Codex. PATH holds only trusted folders: where `codex` was found,
    /// where it really lives, the usual install folders and the system ones.
    public static func childEnv(_ codex: String, env: [String: String], home: String) -> [String: String] {
        var out = env.filter { ENV_KEEP.contains($0.key) || $0.key.hasPrefix("LC_") }
        var path: [String] = []
        for f in [parent(codex), parent(realpath(codex))] + candidateDirs(home) + SYSTEM_PATH
        where !path.contains(f) && isDir(f) && safeOwner(f) {
            path.append(f)
        }
        out["PATH"] = path.joined(separator: ":")
        return out
    }

    /// A finished CLI command (`subprocess.CompletedProcess`).
    public struct RunOutput: Equatable, Sendable {
        public var returncode: Int32
        public var stdout: String
        public var stderr: String
        public init(_ returncode: Int32, _ stdout: String, _ stderr: String) {
            self.returncode = returncode
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    /// Runs a Codex CLI command (`_run`); nil when it could not run or timed out. Tests pass their own.
    public typealias Runner = @Sendable ([String]) -> RunOutput?

    /// `_run(argv, timeout=15)`: trimmed environment, home folder as the working folder.
    public static let run: Runner = { argv in
        guard let exe = argv.first else { return nil }
        let home = STConfig.homeDirectory()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = Array(argv.dropFirst())
        p.environment = childEnv(exe, env: ProcessInfo.processInfo.environment, home: home)
        p.currentDirectoryURL = URL(fileURLWithPath: home)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let box = OutputBox()
        let g = DispatchGroup()
        for (i, pipe) in [out, err].enumerated() {
            g.enter()
            DispatchQueue.global().async {
                box.set(i, pipe.fileHandleForReading.readDataToEndOfFile())
                g.leave()
            }
        }
        let deadline = Date().addingTimeInterval(15)
        while p.isRunning && Date() < deadline { usleep(10_000) }
        if p.isRunning {
            kill(p.processIdentifier, SIGKILL)
            p.waitUntilExit()
            return nil
        }
        p.waitUntilExit()
        _ = g.wait(timeout: .now() + 2)
        return RunOutput(p.terminationReason == .exit ? p.terminationStatus : -1,
                         String(decoding: box.get(0), as: UTF8.self), String(decoding: box.get(1), as: UTF8.self))
    }

    final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = [Data(), Data()]
        func set(_ i: Int, _ d: Data) { lock.lock(); data[i] = d; lock.unlock() }
        func get(_ i: Int) -> Data { lock.lock(); defer { lock.unlock() }; return data[i] }
    }

    /// "chatgpt", "api-key", "signed-out" or "unknown": `codex login status`, classified; the output itself is never
    /// returned or printed.
    public static func loginStatus(_ codex: String, _ run: Runner) -> String {
        guard let r = run([codex, "login", "status"]) else { return "unknown" }
        let text = STPy.lower(r.stdout + "\n" + r.stderr)
        if r.returncode != 0 || text.contains("not logged in") { return "signed-out" }
        if text.contains("chatgpt") { return "chatgpt" }
        if text.contains("api key") { return "api-key" }
        return "unknown"
    }

    /// `codex features list`: the first word of each line.
    public static func availableFeatures(_ codex: String, _ run: Runner) -> Set<String> {
        guard let r = run([codex, "features", "list"]), r.returncode == 0 else { return [] }
        return Set(STProvidersHTTP.splitlines(r.stdout).compactMap { STPy.split($0).first })
    }

    /// Names of every MCP server in the user's Codex config, or nil when the list cannot be read completely. `flags`
    /// are the app-server's `--disable` flags.
    public static func mcpServerNames(_ codex: String, _ run: Runner, _ flags: [String]) -> [String]? {
        guard let r = run([codex] + flags + ["mcp", "list", "--json"]), r.returncode == 0,
              case .list(let items)? = try? STProvidersPyjson.loads(r.stdout) else { return nil }
        var names: [String] = []
        for s in items {
            // an entry we cannot name is a server we cannot turn off
            guard case .dict(let d) = s, case .str(let n)? = d["name"], !n.isEmpty else { return nil }
            names.append(n)
        }
        return names
    }

    /// The locked-down `codex app-server` command line; throws when this Codex cannot be locked down (fail closed).
    public static func launchArgv(_ codex: String, _ run: Runner) throws -> [String] {
        let features = availableFeatures(codex, run)
        let missing = REQUIRED_DISABLED.filter { !features.contains($0) }
        if !missing.isEmpty {
            throw ProviderError("this Codex CLI cannot turn off \(missing.joined(separator: ", ")), so Starling will not "
                + "run it. Update Codex (`codex --version`) and try again.")
        }
        let flags = DISABLE_FEATURES.filter { features.contains($0) }.flatMap { ["--disable", $0] }
        guard let names = mcpServerNames(codex, run, flags) else { throw ProviderError(MCP_LIST_FAILED) }
        var argv = [codex, "app-server"] + flags + ["-c", "web_search=\"disabled\""]
        for name in names {
            // every server, also those already off: the override is what we can prove
            if !bareKey(name) {
                throw ProviderError("cannot turn off the Codex MCP server \(STPy.repr(name)) for Starling; rename or "
                    + "disable it in ~/.codex/config.toml")
            }
            argv += ["-c", "mcp_servers.\(name).enabled=false"]
        }
        return argv
    }

    /// The MCP server names `launchArgv` turned off.
    public static func disabledMcpServers(_ argv: [String]) -> Set<String> {
        Set(argv.compactMap { a -> String? in
            guard a.hasPrefix("mcp_servers."), a.hasSuffix(".enabled=false") else { return nil }
            return String(a.dropFirst("mcp_servers.".count).dropLast(".enabled=false".count))
        })
    }

    /// Ask the running app-server which MCP servers it has: every one must be a server this process turned off, with
    /// no tools. Anything else, or no answer, stops the provider before any thread starts (fail closed).
    public static func verifyNoMcp(_ client: CodexClient, _ disabled: Set<String>) async throws {
        var cursor: PyValue = .none
        for _ in 0..<50 {
            var params: PyValueDict = ["detail": "toolsAndAuthOnly"]
            if cursor.truthy { params["cursor"] = cursor }
            let page: PyValue
            do {
                page = try await client.request("mcpServerStatus/list", .dict(params), timeout: 30)
            } catch {
                throw ProviderError("could not confirm that Codex MCP servers are off (\(error)), so Starling will not "
                    + "use this Codex")
            }
            guard case .dict(let pd) = page, case .list(let data)? = pd["data"] else {
                throw ProviderError("could not confirm that Codex MCP servers are off (unexpected answer)")
            }
            for server in data {
                let name = server.dict?["name"]
                var off = false
                if case .str(let n)? = name { off = disabled.contains(n) }
                if !off || (server.dict?["tools"]?.truthy ?? false) {
                    let shown: String
                    switch name {
                    case .str(let n)?: shown = STPy.repr(n)
                    case nil, .none?: shown = "None"
                    case let v?: shown = v.pyStr
                    }
                    throw ProviderError("the Codex MCP server \(shown) is still on, so Starling will not use this "
                        + "Codex. Disable it in ~/.codex/config.toml")
                }
            }
            cursor = pd["nextCursor"] ?? .none
            if !cursor.truthy { return }
        }
        throw ProviderError("could not confirm that Codex MCP servers are off (too many pages)")
    }

    // MARK: shared clients

    private static let clientsLock = NSLock()
    nonisolated(unsafe) private static var clientsByArgv: [[String]: CodexClient] = [:]
    nonisolated(unsafe) private static var startLocks: [[String]: AsyncLock] = [:]

    /// `shared_client(argv, cwd, transport_factory)`: the running app-server for this command line, or a new one,
    /// started, signed-in state read and its MCP servers checked.
    public static func sharedClient(_ argv: [String], cwd: String?, factory: ChatGPTTransportFactory?) async throws
        -> CodexClient
    {
        clientsLock.lock()
        let gate = startLocks[argv] ?? AsyncLock()
        startLocks[argv] = gate
        clientsLock.unlock()
        await gate.lock()
        defer { gate.unlock() }
        clientsLock.lock()
        let existing = clientsByArgv[argv]
        clientsLock.unlock()
        if let c = existing, !c.closed { return c }
        let transport: ChatGPTTransport = factory?(argv, cwd) ?? ChatGPTProcessTransport(argv, cwd: cwd)
        try await transport.start()
        let client = CodexClient(transport)
        do {
            try await client.start()
            try await verifyNoMcp(client, disabledMcpServers(argv))
        } catch {
            await client.close()
            throw error
        }
        clientsLock.lock()
        clientsByArgv[argv] = client
        clientsLock.unlock()
        return client
    }

    /// The running clients (tests).
    public static var clients: [CodexClient] {
        clientsLock.lock()
        defer { clientsLock.unlock() }
        return Array(clientsByArgv.values)
    }

    /// Stop every app-server this process started (tests, shutdown).
    public static func closeAll() async {
        clientsLock.lock()
        let all = Array(clientsByArgv.values)
        clientsByArgv = [:]
        startLocks = [:]
        clientsLock.unlock()
        for c in all { await c.close() }
    }

    // MARK: input

    /// Tool arguments -> clean command lines (strings only, no blank lines, capped).
    public static func splitLines(_ raw: PyValue?) -> [String] {
        var items = raw
        if case .dict(let d)? = raw { items = d["lines"] }
        let list: [PyValue]
        switch items {
        case .str(let s)?: list = [.str(s)]
        case .list(let l)?: list = l
        default: return []
        }
        var out: [String] = []
        for item in list.prefix(MAX_LINES_PER_CALL) {
            guard case .str(let s) = item else { continue }
            for line in STPy.split(STPy.replace(s, "\r", "\n"), "\n") {
                let l = STPy.strip(line)
                if !l.isEmpty { out.append(STPy.slice(l, 0, MAX_LINE_CHARS)) }
            }
        }
        return Array(out.prefix(MAX_LINES_PER_CALL))
    }

    /// `build_input(messages, images)`: (instructions, turn input). Images go inline as data URLs, never to disk.
    public static func buildInput(_ messages: [Message], _ images: [Frame]) -> (String, [PyValue]) {
        let system = messages.filter { $0.role == "system" && !$0.content.isEmpty }.map(\.content)
        let convo = messages.filter { $0.role != "system" && !$0.content.isEmpty }
        var text = convo.count == 1 ? convo[0].content
            : convo.map { "[\($0.role)]\n\($0.content)" }.joined(separator: "\n\n")
        var items: [PyValue] = images.map { ["type": "image", "url": .str($0.dataUrl())] }
        if text.isEmpty { text = "Look at the screen and choose the next commands." }
        items.append(["type": "text", "text": .str(text), "text_elements": []])
        return (TOOL_PREAMBLE + system.joined(separator: "\n\n"), items)
    }

    /// `create(model, config)`: finds the user's Codex (never installs it) and keeps an empty private work folder in
    /// the data folder.
    public static func create(_ model: String, _ config: Config) throws -> ChatGPTProvider {
        let home = STConfig.homeDirectory()
        let dataDir = config.dataDir.isEmpty ? home + "/.starling" : STConfig.expandUser(config.dataDir)
        let p = ChatGPTProvider(model)
        p.codexBin = findCodex(config.codexBin, env: ProcessInfo.processInfo.environment, home: home)
        p.workdir = join(dataDir, "chatgpt-workdir")
        p.effort = config.codexEffort
        return p
    }
}

/// `realpath(3)`, or nil when the path does not resolve.
func Glibc_realpath(_ p: String) -> String? {
    guard let r = realpath(p, nil) else { return nil }
    defer { free(r) }
    return String(cString: r)
}

/// A lock held across awaits (one app-server start at a time per command line).
final class AsyncLock: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func lock() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if held {
                waiters.append(c)
                lock.unlock()
            } else {
                held = true
                lock.unlock()
                c.resume()
            }
        }
    }

    func unlock() {
        lock.lock()
        if waiters.isEmpty {
            held = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

/// A queue whose reader can wait with a deadline (nil when it runs out, or the waiting task is cancelled).
public final class ChatGPTMailbox<T: Sendable>: @unchecked Sendable {
    public init() {}
    private let lock = NSLock()
    private var items: [T] = []
    private var waiter: (UUID, CheckedContinuation<T?, Never>)?
    private var timer: Task<Void, Never>?

    public func put(_ x: T) {
        lock.lock()
        if let (_, c) = waiter {
            waiter = nil
            let t = timer
            timer = nil
            lock.unlock()
            t?.cancel()
            c.resume(returning: x)
        } else {
            items.append(x)
            lock.unlock()
        }
    }

    private func expire(_ token: UUID) {
        lock.lock()
        if let (t, c) = waiter, t == token {
            waiter = nil
            let tm = timer
            timer = nil
            lock.unlock()
            tm?.cancel()
            c.resume(returning: nil)
        } else {
            lock.unlock()
        }
    }

    /// The next item; nil after `timeout` seconds (none: no limit) or when the waiting task is cancelled.
    public func next(timeout: Double?) async -> T? {
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
                lock.lock()
                if !items.isEmpty {
                    let x = items.removeFirst()
                    lock.unlock()
                    c.resume(returning: x)
                    return
                }
                if Task.isCancelled {
                    lock.unlock()
                    c.resume(returning: nil)
                    return
                }
                waiter = (token, c)
                if let timeout {
                    timer = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(max(0, min(timeout, 1e6)) * 1e9))
                        if !Task.isCancelled { self?.expire(token) }
                    }
                }
                lock.unlock()
            }
        } onCancel: {
            self.expire(token)
        }
    }
}

// MARK: - transport

/// One JSON-RPC peer: newline-delimited JSON objects.
public protocol ChatGPTTransport: AnyObject, Sendable {
    /// Start the peer (the child process); nothing to do for a test's.
    func start() async throws
    func send(_ msg: PyValue) async throws
    /// Next message, or nil when the peer is gone.
    func recv() async -> PyValueDict?
    func close() async
    var stderrTail: String { get }
}

extension ChatGPTTransport {
    public func start() async throws {}
    public var stderrTail: String { "" }
}

/// Builds the transport for a command line and working folder (tests give their own).
public typealias ChatGPTTransportFactory = @Sendable ([String], String?) -> ChatGPTTransport

/// Runs the Codex CLI as a child process and speaks JSON-RPC on its stdio.
public final class ChatGPTProcessTransport: ChatGPTTransport, @unchecked Sendable {
    public let argv: [String]
    public let cwd: String?
    let env: [String: String]
    private let lock = NSLock()
    private var process: Process?
    private var stdin: FileHandle?
    private var errTail: [String] = []
    private let lines = ChatGPTMailbox<PyValueDict?>()

    public init(_ argv: [String], cwd: String?) {
        self.argv = argv
        self.cwd = cwd
        env = STProvidersChatGPT.childEnv(argv[0], env: ProcessInfo.processInfo.environment,
                                          home: STConfig.homeDirectory())
    }

    public func start() async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        p.environment = env
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let i = Pipe(), o = Pipe(), e = Pipe()
        p.standardInput = i
        p.standardOutput = o
        p.standardError = e
        do { try p.run() } catch { throw ProviderError("could not start the Codex CLI (\(error))") }
        lock.lock()
        process = p
        stdin = i.fileHandleForWriting
        lock.unlock()
        let out = o.fileHandleForReading, err = e.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            var buf = Data()
            while true {
                let chunk = out.availableData
                if chunk.isEmpty { break }
                buf.append(chunk)
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf[buf.startIndex..<nl]
                    buf.removeSubrange(buf.startIndex...nl)
                    if line.count > 32 * 1024 * 1024 { continue }  // an oversized line: skip it rather than stall
                    if case .dict(let d)? = try? STProvidersPyjson.loads(bytes: Data(line)) { self?.lines.put(d) }
                }
            }
            self?.lines.put(nil)
        }
        Thread.detachNewThread { [weak self] in
            var buf = Data()
            while true {
                let chunk = err.availableData
                if chunk.isEmpty { break }
                buf.append(chunk)
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = String(decoding: buf[buf.startIndex..<nl], as: UTF8.self)
                    buf.removeSubrange(buf.startIndex...nl)
                    self?.addErr(STPy.rstrip(line))
                }
            }
        }
    }

    private func addErr(_ line: String) {
        lock.lock()
        errTail.append(line)
        if errTail.count > 20 { errTail.removeFirst(errTail.count - 20) }
        lock.unlock()
    }

    public var stderrTail: String {
        lock.lock()
        let last = errTail.suffix(3).joined(separator: " | ")
        lock.unlock()
        let n = STPy.len(last)
        return n > 400 ? STPy.slice(last, n - 400) : last
    }

    public func send(_ msg: PyValue) async throws {
        lock.lock()
        let w = stdin
        lock.unlock()
        guard let w else { throw ProviderError("the Codex CLI is not running") }
        do {
            try w.write(contentsOf: Data((STDecideStructured.dumps(msg) + "\n").utf8))
        } catch {
            throw ProviderError("the Codex CLI closed its input")
        }
    }

    public func recv() async -> PyValueDict? {
        while true {
            switch await lines.next(timeout: nil) {
            case .some(.some(let d)): return d
            case .some(.none):
                lines.put(nil)  // stays gone for later readers
                return nil
            case .none:
                if Task.isCancelled { return nil }
            }
        }
    }

    public func close() async {
        lock.lock()
        let p = process
        let w = stdin
        stdin = nil
        lock.unlock()
        guard let p, p.isRunning else { return }
        try? w?.close()  // closing its input asks it to stop
        let deadline = Date().addingTimeInterval(2)
        while p.isRunning && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
}

// MARK: - JSON-RPC client

/// JSON-RPC client for `codex app-server`: routes server requests and notifications to the thread they belong to.
public final class CodexClient: @unchecked Sendable {
    /// A message routed to a thread's queue; `.gone` when the CLI stopped.
    public enum ThreadMsg: Sendable { case msg(PyValueDict), gone }

    public let t: ChatGPTTransport
    private let lock = NSLock()
    private var next = 0
    private var pending: [Int: ChatGPTMailbox<Result<PyValueDict, ProviderError>>] = [:]
    private var threads: [String: ChatGPTMailbox<ThreadMsg>] = [:]
    private var reader: Task<Void, Never>?
    private var readerDone = false
    private var isClosed = false
    private var _account: PyValue?

    public init(_ transport: ChatGPTTransport) { t = transport }

    public var closed: Bool { lock.lock(); defer { lock.unlock() }; return isClosed || readerDone }
    public var account: PyValue? { lock.lock(); defer { lock.unlock() }; return _account }

    /// Start the reader (without the handshake: tests drive the client directly).
    public func startReader() {
        let task = Task { [self] in await readLoop() }
        lock.lock()
        reader = task
        lock.unlock()
    }

    /// `start()`: the reader, `initialize`, `initialized`, and the account (`account/read`).
    public func start() async throws {
        startReader()
        _ = try await request("initialize", [
            "clientInfo": ["name": "starling", "title": "Starling", "version": .str(STProvidersChatGPT.VERSION)],
            "capabilities": ["experimentalApi": true],
        ], timeout: 30)
        try await t.send(["method": "initialized"])
        let acct = try await request("account/read", .dict(PyValueDict()), timeout: 30)
        lock.lock()
        _account = acct.dict?["account"]
        lock.unlock()
    }

    /// Signed in: `account` is a non-empty answer.
    public var signedIn: Bool { account?.truthy ?? false }

    private func readLoop() async {
        while let msg = await t.recv() {
            if msg["method"] != nil {
                var tid = ""
                if case .dict(let p)? = msg["params"], case .str(let s)? = p["threadId"] { tid = s }
                lock.lock()
                let q = tid.isEmpty ? nil : threads[tid]
                lock.unlock()
                if let q {
                    q.put(.msg(msg))
                } else if msg["id"] != nil {
                    // a server request for no thread we run: refuse it
                    await reply(msg, error: ["code": -32601, "message": "not supported by Starling"])
                }
            } else if case .int(let id)? = msg["id"] {
                lock.lock()
                let box = pending.removeValue(forKey: id)
                lock.unlock()
                box?.put(.success(msg))
            }
        }
        let tail = t.stderrTail
        let gone = ProviderError("the Codex CLI stopped" + (tail.isEmpty ? "" : ": \(tail)"))
        lock.lock()
        readerDone = true
        let waiting = Array(pending.values)
        pending = [:]
        let queues = Array(threads.values)
        lock.unlock()
        for b in waiting { b.put(.failure(gone)) }
        for q in queues { q.put(.gone) }
    }

    /// `request(method, params, timeout)`: the reply's `result`.
    public func request(_ method: String, _ params: PyValue, timeout: Double) async throws -> PyValue {
        if closed { throw ProviderError("the Codex CLI is not running") }
        let box = ChatGPTMailbox<Result<PyValueDict, ProviderError>>()
        lock.lock()
        next += 1
        let rid = next
        pending[rid] = box
        lock.unlock()
        do {
            try await t.send(["method": .str(method), "id": .int(rid), "params": params])
        } catch {
            lock.lock()
            pending[rid] = nil
            lock.unlock()
            throw error
        }
        guard let answer = await box.next(timeout: max(0, timeout)) else {
            lock.lock()
            pending[rid] = nil
            lock.unlock()
            if Task.isCancelled { throw CancellationError() }
            throw ProviderError("the Codex CLI did not answer \(method) in \(String(format: "%.0f", timeout)) s")
        }
        let msg = try answer.get()
        if let e = msg["error"] {
            let message: PyValue? = e.dict?["message"]
            throw ProviderError("Codex \(method) failed: \(STProvidersChatGPT.strPrefix(message, "error", 200))")
        }
        return msg["result"] ?? .none
    }

    /// Answer a request from Codex.
    public func reply(_ request: PyValueDict, result: PyValue? = nil, error: PyValue? = nil) async {
        var body: PyValueDict = ["id": request["id"] ?? .none]
        if let error { body["error"] = error } else { body["result"] = result ?? PyValue.none }
        try? await t.send(.dict(body))
    }

    public func subscribe(_ threadId: String) -> ChatGPTMailbox<ThreadMsg> {
        let q = ChatGPTMailbox<ThreadMsg>()
        if closed { q.put(.gone) }
        lock.lock()
        threads[threadId] = q
        lock.unlock()
        return q
    }

    public func unsubscribe(_ threadId: String) {
        lock.lock()
        threads[threadId] = nil
        lock.unlock()
    }

    public func close() async {
        lock.lock()
        isClosed = true
        let r = reader
        reader = nil
        lock.unlock()
        await t.close()
        r?.cancel()
    }
}

// MARK: - provider

/// Plans with the user's ChatGPT plan through their own Codex CLI.
public final class ChatGPTProvider: Provider, @unchecked Sendable {
    public let model: String
    public let name: String
    public var codexBin: String?
    public var workdir: String?
    public var effort = "low"
    private let lock = NSLock()
    private var argv: [String]?
    public var factory: ChatGPTTransportFactory?
    public var runner: STProvidersChatGPT.Runner = STProvidersChatGPT.run
    public var turnTimeoutS = 90.0
    public let timingCell = TimingCell()

    public init(_ model: String = "", argv: [String]? = nil) {
        let m = model == "default" ? "" : model
        self.model = m
        name = "chatgpt:\(m.isEmpty ? "default" : m)"
        self.argv = argv
    }

    public var supportsImages: Bool { true }
    public var supportsAudioIn: Bool { false }
    public var coordinateSpace: String? { "pixels" }
    public var timing: StreamTiming? { timingCell.timing }

    func launch() throws -> [String] {
        lock.lock()
        let known = argv
        lock.unlock()
        if let known { return known }
        guard let bin = codexBin else {
            throw ProviderError(STProvidersChatGPT.ownershipIssue ?? STProvidersChatGPT.INSTALL_HINT)
        }
        let a = try STProvidersChatGPT.launchArgv(bin, runner)
        lock.lock()
        argv = a
        lock.unlock()
        return a
    }

    func client() async throws -> CodexClient {
        // launch() runs the CLI and waits for it: off the cooperative pool.
        let a: [String] = try await withCheckedThrowingContinuation { c in
            DispatchQueue.global().async {
                do { c.resume(returning: try self.launch()) } catch { c.resume(throwing: error) }
            }
        }
        if let w = workdir { try? STTasks.mkdirOwnerOnly(w) }
        let client = try await STProvidersChatGPT.sharedClient(a, cwd: workdir, factory: factory)
        if !client.signedIn {
            throw ProviderError("the Codex CLI is not signed in. \(STProvidersChatGPT.SIGN_IN_HINT)")
        }
        return client
    }

    /// Start the shared app-server now (no thread, no turn, nothing about the screen), so the first request does not
    /// wait for it.
    public func warm() async throws { _ = try await client() }

    /// `_thread_params(instructions)`: the locked-down thread every turn runs in.
    public func threadParams(_ instructions: String) -> PyValueDict {
        var p: PyValueDict = [
            "baseInstructions": .str(instructions),
            "sandbox": "read-only",
            "approvalPolicy": "never",
            "ephemeral": true,
            "dynamicTools": [STProvidersChatGPT.toolSpec],
            "config": ["web_search": "disabled"],
            "serviceName": "starling",
        ]
        if let w = workdir { p["cwd"] = .str(w) }
        if !model.isEmpty { p["model"] = .str(model) }
        return p
    }

    /// Refuse a request from Codex: approvals are cancelled, anything else is not supported.
    static func deny(_ client: CodexClient, _ msg: PyValueDict) async {
        let method = msg["method"]?.string ?? ""
        if STProvidersChatGPT.V2_APPROVALS.contains(method) {
            await client.reply(msg, result: ["decision": "cancel"])
        } else if STProvidersChatGPT.V1_APPROVALS.contains(method) {
            await client.reply(msg, result: ["decision": "abort"])
        } else {
            await client.reply(msg, error: ["code": -32601, "message": "not supported by Starling"])
        }
    }

    static func idOf(_ v: PyValue?) -> String {
        guard case .dict(let d)? = v, let id = d["id"], id.truthy else { return "" }
        return id.pyStr
    }

    public func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        STProvidersBase.generator { yield in
            self.timingCell.reset()
            let client = try await self.client()
            let (instructions, items) = STProvidersChatGPT.buildInput(messages, images)
            let started = try await client.request("thread/start", .dict(self.threadParams(instructions)), timeout: 60)
            let threadId = Self.idOf(started.dict?["thread"])
            if threadId.isEmpty { throw ProviderError("Codex thread/start returned no thread id") }
            let queue = client.subscribe(threadId)
            var turnId = ""
            var finished = false
            defer {
                // The `finally` of a turn: forget the thread, interrupt an unfinished turn (fire and forget), close
                // the timing.
                client.unsubscribe(threadId)
                if !turnId.isEmpty && !finished && !client.closed {
                    // Stopped (Esc twice, a new utterance, an error): stop Codex too.
                    let params: PyValue = ["threadId": .str(threadId), "turnId": .str(turnId)]
                    Task { _ = try? await client.request("turn/interrupt", params, timeout: 5) }
                }
                self.timingCell.markDone()
            }
            var sentLines = 0
            var text: [String] = []
            // Each tool call runs once: Codex can deliver a call again (the same callId), also after a retry.
            var callsSeen = Set<String>()
            let attempt = 0
            var attemptLen = 0
            var turnParams: PyValueDict = ["threadId": .str(threadId), "input": .list(items)]
            if !self.effort.isEmpty { turnParams["effort"] = .str(self.effort) }
            let turn = try await client.request("turn/start", .dict(turnParams), timeout: 60)
            turnId = Self.idOf(turn.dict?["turn"])
            self.timingCell.markHeaders()
            let timeoutError = ProviderError("the Codex turn took longer than \(String(format: "%.0f", self.turnTimeoutS)) s")
            let deadline = Date().addingTimeInterval(max(0, self.turnTimeoutS))
            loop: while true {
                let left = deadline.timeIntervalSinceNow
                if left <= 0 { throw timeoutError }
                guard let next = await queue.next(timeout: left) else {
                    try Task.checkCancellation()
                    throw timeoutError
                }
                guard case .msg(let msg) = next else {
                    let tail = client.t.stderrTail
                    throw ProviderError("the Codex CLI stopped mid-turn" + (tail.isEmpty ? "" : ": \(tail)"))
                }
                let method = msg["method"]?.string ?? ""
                let params = msg["params"]?.dict ?? PyValueDict()
                if msg["id"] != nil {
                    // a request from Codex
                    let namespaced = params["namespace"]?.truthy ?? false
                    if method == "item/tool/call" && params["tool"] == .str(STProvidersChatGPT.TOOL_NAME) && !namespaced {
                        let callV = params["callId"]
                        let call = (callV?.truthy ?? false) ? callV!.pyStr : ""
                        var lines = STProvidersChatGPT.splitLines(params["arguments"])
                        let repeated = !call.isEmpty && callsSeen.contains(call)
                        callsSeen.insert(call)
                        if repeated { lines = [] }  // already queued: answer again, run nothing
                        await client.reply(msg, result: [
                            "success": true,
                            "contentItems": [[
                                "type": "inputText",
                                "text": .str("Starling received \(lines.count) line(s). Each one goes through its "
                                    + "safety gate; you will see the result in the next screenshot. End your turn now."),
                            ]],
                        ])
                        for line in lines {
                            self.timingCell.markToken()
                            sentLines += 1
                            yield(.delta(Delta(line + "\n", attemptLen, attempt)))
                            attemptLen += STPy.len(line) + 1
                        }
                        continue
                    }
                    await Self.deny(client, msg)
                    throw ProviderError("Codex asked for \(method.isEmpty ? "a tool" : method), which Starling does "
                        + "not allow; the step was stopped")
                }
                switch method {
                case "item/started":
                    let item = params["item"]?.dict
                    let kind = item?["type"] ?? .none
                    let allowed = kind.string.map { STProvidersChatGPT.ALLOWED_ITEMS.contains($0) } ?? false
                    if !allowed || (kind == "dynamicToolCall" && item?["tool"] != .str(STProvidersChatGPT.TOOL_NAME)) {
                        let shown = kind.string ?? (kind == .none ? "None" : kind.pyStr)
                        throw ProviderError("Codex started a \(shown) step, which Starling does not allow; the step "
                            + "was stopped")
                    }
                case "item/agentMessage/delta":
                    let d = params["delta"]
                    text.append((d?.truthy ?? false) ? d!.pyStr : "")
                case "thread/tokenUsage/updated":
                    if case .dict(let u)? = params["tokenUsage"], case .dict(let last)? = u["last"] {
                        if let v = last["inputTokens"] { self.timingCell.setInputTokens(STProvidersBase.tokens(v)) }
                        if let v = last["outputTokens"] { self.timingCell.setOutputTokens(STProvidersBase.tokens(v)) }
                    }
                case "error":
                    if !(params["willRetry"]?.truthy ?? false) {
                        let e = params["error"]?.dict
                        throw ProviderError("Codex error: \(STProvidersChatGPT.strPrefix(e?["message"], "unknown", 200))")
                    }
                    // Codex retries the request but continues the reply: only the failed attempt's chat text is
                    // dropped; the lines already sent keep their place.
                    text = []
                case "turn/completed":
                    finished = true
                    let tdict = params["turn"]?.dict
                    if tdict?["status"] == "failed" {
                        let e = tdict?["error"]?.dict
                        throw ProviderError("Codex turn failed: \(STProvidersChatGPT.strPrefix(e?["message"], "unknown", 200))")
                    }
                    break loop
                default:
                    break
                }
            }
            let joined = STPy.strip(text.joined())
            if sentLines == 0 && !joined.isEmpty {
                // The model wrote its lines as chat text: the parser and the safety gate decide what they are.
                self.timingCell.markToken()
                yield(.text(joined + "\n"))
            }
        }
    }
}
