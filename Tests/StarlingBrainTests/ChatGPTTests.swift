// Providers/ChatGPT.swift held to shell/starling/clients/brain/agent/tests/fixtures/chatgpt.json (recorded from the
// Python by docs/starling-port/recorders/chatgpt.py, the same fixture the Rust port is held to): the helpers, and the
// provider against an in-memory Codex, message for message. Plus the Python tests' stand-in Codex CLI
// (tests/chatgpt_support/codex_stub.py, a real child process speaking the app-server protocol) on POSIX.

import Foundation
import XCTest
@testable import StarlingBrain

final class ChatGPTTests: XCTestCase {
    let frame = Frame(Data([0xFF, 0xD8] + Array("jpeg".utf8)), 64, 40, 0)
    let msgs = [Message(role: "system", content: "SYSTEM PROMPT"),
                Message(role: "user", content: "Task: open a new Safari tab")]

    func runner(_ rc: Int32, _ out: String, _ err: String = "") -> STProvidersChatGPT.Runner {
        { _ in STProvidersChatGPT.RunOutput(rc, out, err) }
    }

    func sorted(_ s: Set<String>) -> PyValue {
        .list(s.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }.map { .str($0) })
    }

    override func tearDown() async throws {
        await STProvidersChatGPT.closeAll()
    }

    func testHelpersMatchThePython() throws {
        let h = try ProvidersFixtures.load("chatgpt")["helpers"]
        for c in h["split_lines"].list {
            let raw: PyValue? = c[0] == .none ? nil : c[0]
            XCTAssertEqual(PyValue.list(STProvidersChatGPT.splitLines(raw).map { .str($0) }), c[1], c[0].pyRepr)
        }
        XCTAssertEqual(frame.dataUrl(), h["frame_data_url"].text)
        for c in h["build_input"].list {
            let ms = c["messages"].list.map { Message(role: $0[0].text, content: $0[1].text) }
            let images = Array(repeating: frame, count: c["images"].intValue!)
            let (ins, items) = STProvidersChatGPT.buildInput(ms, images)
            XCTAssertEqual(ins, c["instructions"].text)
            XCTAssertEqual(PyValue.list(items), c["items"])
        }
        XCTAssertEqual(STProvidersChatGPT.toolSpec, h["tool_spec"])
        XCTAssertEqual(STProvidersChatGPT.TOOL_PREAMBLE, h["preamble"].text)
        for c in h["login_status"].list {
            var run: STProvidersChatGPT.Runner = { _ in nil }
            if c[0] != .none { run = runner(Int32(c[0].intValue!), c[1].text, c[2].text) }
            XCTAssertEqual(STProvidersChatGPT.loginStatus("/x/codex", run), c[3].text, c.pyRepr)
        }
        for c in h["features"].list {
            let got = STProvidersChatGPT.availableFeatures("/x/codex", runner(Int32(c[0].intValue!), c[1].text))
            XCTAssertEqual(sorted(got), c[2], c.pyRepr)
        }
        for c in h["mcp_names"].list {
            // Python's json.loads(None) is a TypeError: no list.
            let run = runner(Int32(c[1].intValue!), c[0] == .none ? "\u{0}" : c[0].text)
            let got = STProvidersChatGPT.mcpServerNames("/x/codex", run, ["--disable", "plugins"])
            XCTAssertEqual(got.map { PyValue.list($0.map { .str($0) }) } ?? .none, c[2], c.pyRepr)
        }
        for c in h["launch_argv"].list {
            let features = c["features"].text
            let mcp = c["mcp"].string
            let calls = Locked<[[String]]>([])
            let run: STProvidersChatGPT.Runner = { argv in
                calls.value.append(argv)
                if Array(argv[1..<3]) == ["features", "list"] { return STProvidersChatGPT.RunOutput(0, features, "") }
                return mcp.map { STProvidersChatGPT.RunOutput(0, $0, "") }
            }
            do {
                let argv = try STProvidersChatGPT.launchArgv("/x/codex", run)
                XCTAssertEqual(PyValue.list(argv.map { .str($0) }), c["argv"], c.pyRepr)
                XCTAssertEqual(sorted(STProvidersChatGPT.disabledMcpServers(argv)), c["disabled"])
            } catch {
                XCTAssertEqual((error as? ProviderError)?.message, c["error"].text, c.pyRepr)
            }
            XCTAssertEqual(PyValue.list(calls.value.map { .list($0.map { .str($0) }) }), c["calls"], c.pyRepr)
        }
        for c in h["thread_params"].list {
            let p = ChatGPTProvider(c["model"].text)
            p.workdir = c["workdir"].string
            XCTAssertEqual(p.name, c["name"].text)
            XCTAssertEqual(PyValue.dict(p.threadParams("INS")), c["params"], c.pyRepr)
        }
    }

    /// Codex on the other end (the Python tests' MemoryTransport and fake_codex), answering as each message arrives.
    final class Memory: ChatGPTTransport, @unchecked Sendable {
        let lock = NSLock()
        var sent: [PyValue] = []
        let inbox = ChatGPTMailbox<PyValueDict?>()
        let turn: [PyValue]
        let setup: PyValue
        var mcpCalls = 0

        init(turn: [PyValue], setup: PyValue) {
            self.turn = turn
            self.setup = setup
        }

        func send(_ msg: PyValue) async throws {
            lock.lock()
            sent.append(msg)
            lock.unlock()
            let m = msg["method"].string ?? ""
            let rid = msg["id"]
            func reply(_ result: PyValue) { inbox.put(["id": rid, "result": result]) }
            switch m {
            case "initialize": reply([:])
            case "account/read": reply(setup["account"] == .none ? ["account": ["type": "chatgpt"]] : setup["account"])
            case "mcpServerStatus/list":
                let pages = setup["mcp_pages"] == .none ? [["data": [], "nextCursor": .none]] : setup["mcp_pages"].list
                lock.lock()
                let page = pages[min(mcpCalls, pages.count - 1)]
                mcpCalls += 1
                lock.unlock()
                reply(page)
            case "thread/start": reply(setup["thread"] == .none ? ["thread": ["id": "T"]] : setup["thread"])
            case "turn/start":
                reply(["turn": ["id": "U", "status": "inProgress", "items": []]])
                for x in turn { inbox.put(x.dict) }
            case "turn/interrupt": reply([:])
            default: break
            }
        }

        func recv() async -> PyValueDict? {
            guard let m = await inbox.next(timeout: nil) else { return nil }
            if m == nil { inbox.put(nil) }
            return m
        }

        func close() async { inbox.put(nil) }

        var sentNow: [PyValue] { lock.lock(); defer { lock.unlock() }; return sent }
    }

    func testConversationsWithAnInMemoryCodexMatchThePython() async throws {
        let convos = try ProvidersFixtures.load("chatgpt")["conversations"].list
        XCTAssertFalse(convos.isEmpty)
        for (i, c) in convos.enumerated() {
            let t = Memory(turn: c["turn"].list, setup: c["setup"])
            var argv = ["codex", "app-server"]
            for n in c["disabled"].list { argv += ["-c", "mcp_servers.\(n.text).enabled=false"] }
            let p = ChatGPTProvider("", argv: argv)
            p.factory = { _, _ in t }
            p.turnTimeoutS = 2
            var chunks: [PyValue] = []
            var failure: PyValue = .none
            do {
                for try await chunk in p.stream(msgs, images: [frame], tools: [], maxTokens: 800) {
                    switch chunk {
                    case .delta(let d): chunks.append([.str(d.text), .int(d.offset), .int(d.attempt)])
                    case .text(let s): chunks.append([.str(s), .none, .none])
                    }
                }
            } catch {
                failure = .str((error as? ProviderError)?.message ?? "\(error)")
            }
            try await Task.sleep(nanoseconds: 150_000_000)  // the fire-and-forget interrupt
            await STProvidersChatGPT.closeAll()
            XCTAssertEqual(PyValue.list(chunks), c["chunks"], "case \(i): \(c["turn"].pyRepr)")
            XCTAssertEqual(failure, c["error"], "case \(i)")
            XCTAssertEqual(PyValue.list(t.sentNow), c["sent"], "case \(i)")
            let timing = p.timing!
            XCTAssertEqual(PyValue.list([timing.inputTokens.map { .int($0) } ?? .none,
                                         timing.outputTokens.map { .int($0) } ?? .none]), c["tokens"], "case \(i)")
        }
    }

    func testChatGPTNeedsNoAPIKeyAndNoModel() throws {
        let cfg = Config()
        cfg.codexBin = "/nonexistent/codex"
        let p = try XCTUnwrap(try STProviders.getProvider("chatgpt:", cfg) as? ChatGPTProvider)
        XCTAssertEqual(p.name, "chatgpt:default")
        XCTAssertNil(p.codexBin)
        XCTAssertEqual(p.coordinateSpace, "pixels")
        XCTAssertEqual(try STProviders.getProvider("codex:some-model", Config()).name, "chatgpt:some-model")
    }

    func testAMissingCLIFailsWithPlainWords() async throws {
        let cfg = Config()
        cfg.codexBin = "/nonexistent/codex"
        let p = try STProviders.getProvider("chatgpt:", cfg)
        do {
            for try await _ in p.stream(msgs, images: [], tools: [], maxTokens: 800) {}
            XCTFail("no error")
        } catch {
            XCTAssertTrue("\(error)".contains("could not find a trusted Codex CLI"), "\(error)")
        }
        // The warm-up fails the same way, quietly for the session.
        do { try await p.warm(); XCTFail("warmed") } catch {}
    }

    // MARK: POSIX: finding a trusted CLI, and the stub Codex CLI

    func temp(_ tag: String) throws -> String {
        let d = NSTemporaryDirectory() + "ffb-swift-chatgpt-\(getpid())-\(tag)"
        try? FileManager.default.removeItem(atPath: d)
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        chmod(d, 0o755)
        return d
    }

    @discardableResult
    func makeExe(_ path: String, _ mode: mode_t = 0o755) throws -> String {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        chmod(dir, 0o755)
        try "#!/bin/sh\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, mode)
        return path
    }

    func testFindCodexUsesTrustedFoldersAndNeverInstalls() throws {
        let tmp = try temp("find")
        let home = tmp + "/home"
        let s = try makeExe(home + "/.local/bin/codex")
        XCTAssertEqual(STProvidersChatGPT.findCodex(nil, env: ["PATH": "/usr/bin:/bin"], home: home), s)
        XCTAssertNil(STProvidersChatGPT.findCodex(nil, env: ["PATH": "/usr/bin"], home: tmp + "/nobody"))
        XCTAssertEqual(STProvidersChatGPT.findCodex(s, env: [:], home: home), s)
        XCTAssertNil(STProvidersChatGPT.findCodex(tmp + "/missing", env: [:], home: home))
        XCTAssertEqual(STProvidersChatGPT.findCodex(nil, env: ["STARLING_CODEX_BIN": s], home: tmp + "/x"), s)
        // A relative explicit choice is refused.
        XCTAssertNil(STProvidersChatGPT.findCodex("codex", env: [:], home: tmp + "/nobody"))
        XCTAssertNil(STProvidersChatGPT.findCodex("./codex", env: [:], home: tmp + "/nobody"))
        // Usual install folders win over earlier PATH folders.
        let shadow = try makeExe(tmp + "/early/codex")
        XCTAssertEqual(STProvidersChatGPT.findCodex(nil, env: ["PATH": (shadow as NSString).deletingLastPathComponent],
                                                    home: home), s)
        // Relative, empty and current-folder PATH entries never run.
        for p in [".", "", ":", "./", "work", "bin:."] {
            XCTAssertNil(STProvidersChatGPT.findCodex(nil, env: ["PATH": p], home: tmp + "/nobody"), p)
        }
        let other = try makeExe(tmp + "/tools/codex")
        XCTAssertEqual(STProvidersChatGPT.findCodex(nil, env: ["PATH": ".:" + tmp + "/tools"], home: tmp + "/nobody"),
                       other)
    }

    func testACodexOthersCanReplaceIsRefused() throws {
        let tmp = try temp("replace")
        XCTAssertNil(STProvidersChatGPT.trustedExecutable(try makeExe(tmp + "/a/codex", 0o757)))
        try makeExe(tmp + "/b/codex")
        chmod(tmp + "/b", 0o777)
        XCTAssertNil(STProvidersChatGPT.trustedExecutable(tmp + "/b/codex"))
        let target = try makeExe(tmp + "/shared/codex.js")
        chmod(tmp + "/shared", 0o777)
        try FileManager.default.createDirectory(atPath: tmp + "/c", withIntermediateDirectories: true)
        symlink(target, tmp + "/c/codex")
        XCTAssertNil(STProvidersChatGPT.trustedExecutable(tmp + "/c/codex"))
        let good = try makeExe(tmp + "/d/codex")
        try FileManager.default.createDirectory(atPath: tmp + "/e", withIntermediateDirectories: true)
        symlink(good, tmp + "/e/codex")
        // the path found is kept, not its target
        XCTAssertEqual(STProvidersChatGPT.trustedExecutable(tmp + "/e/codex"), tmp + "/e/codex")
        for d in ["a", "b", "shared"] { chmod(tmp + "/" + d, 0o755) }
    }

    func testCodexGetsATrimmedEnvironment() throws {
        let tmp = try temp("env")
        let exe = try makeExe(tmp + "/bin/codex")
        let out = STProvidersChatGPT.childEnv(exe, env: [
            "OPENAI_API_KEY": "sk-test", "STARLING_APP_KEYS": "OPENAI_API_KEY", "HOME": "/home/x", "LC_ALL": "C",
            "PATH": "/nonsense", "HTTPS_PROXY": "http://p",
        ], home: tmp + "/home")
        XCTAssertNotNil(out["HOME"])
        XCTAssertNotNil(out["LC_ALL"])
        XCTAssertNotNil(out["HTTPS_PROXY"])
        XCTAssertNil(out["OPENAI_API_KEY"])
        XCTAssertNil(out["STARLING_APP_KEYS"])
        let path = out["PATH"]!
        XCTAssertTrue(path.split(separator: ":").allSatisfy { $0.hasPrefix("/") }, path)
        XCTAssertTrue(path.hasPrefix(tmp + "/bin"), path)
        XCTAssertFalse(path.contains("/nonsense"))
    }

    /// The stub `codex` (tests/chatgpt_support/codex_stub.py run by python3) and its JSONL log.
    struct Stub {
        let exe: String
        let log: String
        let home: String
        let settings: String

        func mode(_ m: String) throws {
            try STDecideStructured.dumps(["CODEX_STUB_LOG": .str(log), "CODEX_STUB_MODE": .str(m)])
                .write(toFile: settings, atomically: true, encoding: .utf8)
        }

        func entries() -> [PyValue] {
            let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { try? STProvidersPyjson.loads(String($0)) }
        }

        var config: Config {
            let c = Config()
            c.provider = "chatgpt:"
            c.codexBin = exe
            c.dataDir = home + "/data"
            return c
        }

        func provider() throws -> Provider { try STProviders.getProvider("chatgpt:", config) }
    }

    func stub(_ tag: String) throws -> Stub? {
        guard let python = ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
            .first(where: { FileManager.default.fileExists(atPath: $0) }) else { return nil }
        let home = try temp(tag)
        let script = try ProvidersFixtures.directory().deletingLastPathComponent()
            .appendingPathComponent("chatgpt_support/codex_stub.py").path
        let s = Stub(exe: home + "/bin/codex", log: home + "/codex.jsonl", home: home,
                     settings: home + "/stub-settings.json")
        try FileManager.default.createDirectory(atPath: home + "/bin", withIntermediateDirectories: true)
        chmod(home + "/bin", 0o755)
        try ("#!\(python)\nimport json, os, runpy\nos.environ.update(json.load(open(\(STPy.repr(s.settings)), "
            + "encoding='utf-8')))\nrunpy.run_path(\(STPy.repr(script)), run_name='__main__')\n")
            .write(toFile: s.exe, atomically: true, encoding: .utf8)
        chmod(s.exe, 0o755)
        try s.mode("lines")
        return s
    }

    func collect(_ p: Provider) async -> Result<String, Error> {
        var out = ""
        do {
            for try await c in p.stream(msgs, images: [frame], tools: [], maxTokens: 800) { out += c.text }
            return .success(out)
        } catch {
            return .failure(error)
        }
    }

    func testTheStubProcessRoundTripIsLockedDownOnTheWire() async throws {
        guard let stub = try stub("round") else { return }
        let p = try stub.provider()
        let out = await collect(p)
        await STProvidersChatGPT.closeAll()
        XCTAssertEqual(try out.get(), "press cmd+t\ndone \"opened a new Safari tab\"\n")
        XCTAssertEqual(p.timing?.inputTokens, 1200)
        XCTAssertEqual(p.timing?.outputTokens, 30)
        let entries = stub.entries()
        let argvs = entries.map { $0["argv"] }.filter { $0 != .none }
        XCTAssertTrue(argvs.contains(["features", "list"]))
        XCTAssertFalse(argvs.contains { $0[0] == "login" })
        let sent = entries.map { $0["in"] }.filter { $0 != .none }
        XCTAssertEqual(Array(sent.prefix(6).map { $0["method"] }),
                       ["initialize", "initialized", "account/read", "mcpServerStatus/list", "mcpServerStatus/list",
                        "thread/start"])
        let cwd = stub.home + "/data/chatgpt-workdir"
        XCTAssertEqual(sent[5]["params"]["cwd"], .str(cwd))
        var st = stat()
        XCTAssertEqual(stat(cwd, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cwd), [])
        for e in entries where e["argv"] != .none {
            XCTAssertFalse(e["env"].list.contains { $0.text.hasSuffix("_API_KEY") }, e["env"].pyRepr)
        }
    }

    func testTheStubInItsOtherModes() async throws {
        guard let stub = try stub("modes") else { return }
        let cases: [(String, Bool, String)] = [
            ("signed-out", false, "the Codex CLI is not signed in. Run `codex login`"),
            ("shell", false, "commandExecution"),
            ("text", true, "press cmd+t\ndone \"typed as text\"\n"),
            ("mcp-list-fails", false, "could not list Codex MCP servers"),
            ("mcp-list-garbage", false, "could not list Codex MCP servers"),
            ("mcp-still-on", false, "'plugin-server' is still on"),
            ("mcp-status-unsupported", false, "could not confirm that Codex MCP servers are off"),
        ]
        for (mode, ok, want) in cases {
            try stub.mode(mode)
            let got = await collect(try stub.provider())
            await STProvidersChatGPT.closeAll()
            switch got {
            case .success(let g): XCTAssertTrue(ok, mode); XCTAssertEqual(g, want, mode)
            case .failure(let e): XCTAssertFalse(ok, mode); XCTAssertTrue("\(e)".contains(want), "\(mode): \(e)")
            }
        }
        try stub.mode("hang")
        let p = try XCTUnwrap(try stub.provider() as? ChatGPTProvider)
        p.turnTimeoutS = 0.5
        guard case .failure(let e) = await collect(p) else { return XCTFail("no timeout") }
        XCTAssertTrue("\(e)".contains("longer than"), "\(e)")
        try await Task.sleep(nanoseconds: 400_000_000)
        await STProvidersChatGPT.closeAll()
        XCTAssertTrue(stub.entries().contains { $0["in"]["method"] == "turn/interrupt" })
    }

    func testOneCodexProcessServesManyTurnsAndTheWarmUpStartsIt() async throws {
        guard let stub = try stub("many") else { return }
        let p = try stub.provider()
        try await p.warm()
        for _ in 0..<3 {
            if case .failure(let e) = await collect(p) { XCTFail("\(e)") }
        }
        await STProvidersChatGPT.closeAll()
        XCTAssertEqual(stub.entries().filter { $0["argv"][0] == "app-server" }.count, 1)
    }
}
