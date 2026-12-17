// Tests for Config.swift, the port of starling/config.py (Starling @ e369e3e, MIT) and of Python's tomllib: the
// recorded fixture (docs/starling-port/recorders/config.py) and the Python's own config tests
// (tests/test_config_validation.py, test_config_errors.py, test_config_key_map_types.py, test_storage_paths.py and the
// config parts of test_providers.py).

import Foundation
import XCTest
@testable import StarlingBrain

final class ConfigTests: XCTestCase {
    let home = "/home/fixture"
    var savedCwd = ""

    override func setUp() {
        savedCwd = FileManager.default.currentDirectoryPath
        STConfig.defaultDataDir = home + "/.starling"
    }

    override func tearDown() {
        _ = FileManager.default.changeCurrentDirectoryPath(savedCwd)
        STConfig.configPaths = [STConfig.homeDirectory() + "/.config/starling/config.toml", "starling.toml"]
        STConfig.cwdConfig = "starling.toml"
        STConfig.warn = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        STRedact.resetRememberedEnvs()
    }

    /// The fixture's tagged form of a value.
    func tag(_ v: STTomlValue) -> STPyJSON {
        switch v {
        case .bool(let b): return ["b": .bool(b)]
        case .int(let i): return ["i": .string(String(i))]
        case .bigInt(let t): return ["i": .string(t)]
        case .float(let f): return ["f": .string(STPy.repr(f))]
        case .string(let s): return ["s": .string(s)]
        case .datetime(let r): return ["d": .string(r)]
        case .array(let a): return ["a": .array(a.map(tag))]
        case .table(let t): return ["t": .array(t.items.map { .array([.string($0.0), tag($0.1)]) })]
        }
    }

    /// A tagged value back to a TOML value (for overrides).
    func untag(_ j: STPyJSON) -> STTomlValue {
        let o = j.object!
        let (k, v) = o.items[0]
        switch k {
        case "b": return .bool(v.bool!)
        case "i": return Int(v.string!).map { .int($0) } ?? .bigInt(v.string!)
        case "f": return .float(Double(v.string!)!)
        case "s": return .string(v.string!)
        case "a": return .array(v.array!.map(untag))
        case "t": return .table(STTomlTable(v.array!.map { ($0.array![0].string!, untag($0.array![1])) }))
        default: return .datetime(v.string!)
        }
    }

    /// key_envs and base_urls compare as maps (the port keeps them in Swift dictionaries).
    func sameField(_ name: String, _ got: STPyJSON, _ want: STPyJSON) -> Bool {
        if name == "key_envs" || name == "base_urls", let g = got["t"]?.array, let w = want["t"]?.array {
            // Known difference: a key_envs entry that is a string (Python keeps the str and iterates its characters
            // when it reads keys) is held as the list of those characters.
            func norm(_ v: STPyJSON) -> STPyJSON {
                if let s = v["s"]?.string { return ["a": .array(s.unicodeScalars.map { ["s": .string(String($0))] })] }
                return v
            }
            func dict(_ a: [STPyJSON]) -> [String: String] {
                Dictionary(uniqueKeysWithValues: a.map { ($0.array![0].string!, STPy.jsonDumps(norm($0.array![1]))) })
            }
            return dict(g) == dict(w)
        }
        return got == want
    }

    func check(_ cfg: Config, _ fields: [STPyJSON], _ label: String) {
        for row in fields {
            let name = row.array![0].string!, want = row.array![1]
            let got = tag(cfg.get(name)!)
            XCTAssertTrue(sameField(name, got, want), "\(label): \(name) = \(STPy.jsonDumps(got)), not \(STPy.jsonDumps(want))")
        }
    }

    func testConstants() throws {
        let f = try FoundationsFixtures.load("config")
        XCTAssertEqual(STConfig.defaultKeyEnvs.map { [$0.0] + $0.1 },
                       f["default_key_envs"]!.array!.map { [$0.array![0].string!] + FoundationsFixtures.strings($0.array![1]) })
        XCTAssertEqual(STConfig.defaultBaseUrls.map { [$0.0, $0.1] }, f["default_base_urls"]!.array!.map(FoundationsFixtures.strings))
        XCTAssertEqual(STConfig.starlingEnvs.map { [$0.0, $0.1] }, f["starling_envs"]!.array!.map(FoundationsFixtures.strings))
        XCTAssertEqual(STConfig.cwdConfigUntrusted.sorted(), FoundationsFixtures.strings(f["cwd_config_untrusted"]))
        XCTAssertEqual(STConfig.defaultMaxTurns, f["default_max_turns"]!.int!)
        XCTAssertEqual(STConfig.driveMaxTurns, f["drive_max_turns"]!.int!)
        XCTAssertEqual(Config.fields.map(\.name), f["defaults"]!.array!.map { $0.array![0].string! })
        check(Config(), f["defaults"]!.array!, "defaults")
    }

    func testTomllib() throws {
        let f = try FoundationsFixtures.load("config")
        for c in f["tomllib"]!.array! {
            let text = c["text"]!.string!
            do {
                let t = try STTomllib.loads(text)
                XCTAssertEqual(tag(.table(t)), c["out"], "toml \(STPy.repr(text))")
                XCTAssertNil(c["error"], "toml \(STPy.repr(text))")
            } catch {
                XCTAssertEqual("\(error)", c["error"]?.string, "toml \(STPy.repr(text))")
            }
        }
    }

    func hexBytes(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    func testLoadConfig() throws {
        let f = try FoundationsFixtures.load("config")
        var n = 0
        for c in f["load_config"]!.array! {
            let label = c["name"]!.string!
            let dir = try FoundationsFixtures.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            for (name, hex) in c["files"]!.object! {
                try hexBytes(hex.string!).write(to: dir.appendingPathComponent(name))
            }
            _ = FileManager.default.changeCurrentDirectoryPath(dir.path)
            STConfig.configPaths = [dir.path + "/user.toml", "starling.toml"]
            STConfig.cwdConfig = "starling.toml"
            var warnings = ""
            STConfig.warn = { warnings += $0 + "\n" }
            STRedact.resetRememberedEnvs()
            var env = FoundationsFixtures.env(c["env"])
            env["HOME"] = home
            var path: String? = nil
            if c["explicit"]!.bool! { path = dir.path + "/explicit.toml" }
            if let p = c["explicit_path"]?.string { path = p.replacingOccurrences(of: "{dir}", with: dir.path) }
            let overrides = c["overrides"]?.array.map { rows in
                rows.map { r -> (String, STTomlValue?) in
                    (r.array![0].string!, r.array![1].isNull ? nil : untag(r.array![1]))
                }
            }
            do {
                let cfg = try STConfig.loadConfig(path, overrides: overrides, environment: env)
                XCTAssertNil(c["out"]!["error"], "\(label): loaded")
                check(cfg, c["out"]!["fields"]?.array ?? [], label)
            } catch {
                let message = "\(error)".replacingOccurrences(of: dir.path, with: "{dir}")
                XCTAssertEqual(message, c["out"]!["error"]?.string, label)
                let type = error is ConfigError ? "ConfigError" : "ValueError"
                XCTAssertEqual(type, c["out"]!["error_type"]?.string, label)
            }
            XCTAssertEqual(warnings.replacingOccurrences(of: dir.path, with: "{dir}"), c["warnings"]!.string!, label)
            n += 1
        }
        XCTAssertGreaterThan(n, 100)
    }

    func testHelpers() throws {
        let f = try FoundationsFixtures.load("config")
        for c in f["check_base_url"]!.array! {
            let label = FoundationsFixtures.label(c)
            do {
                try STConfig.checkBaseUrl(c["vendor"]!.string!, c["url"]!.string!,
                                          environment: FoundationsFixtures.env(c["env"]))
                XCTAssertTrue(c["error"]!.isNull, label)
            } catch {
                XCTAssertEqual("\(error)", c["error"]?.string, label)
            }
        }
        for c in f["is_loopback"]!.array! {
            XCTAssertEqual(STConfig._isLoopback(c.array![0].string), c.array![1].bool!, "\(c)")
        }
        for c in f["ws_proxy"]!.array! {
            XCTAssertEqual(STConfig.wsProxy(c.array![0].string!), c.array![1].bool, "\(c)")
        }
        for c in f["split_spec"]!.array! {
            let (a, b) = STConfig.splitSpec(c.array![0].string!)
            XCTAssertEqual([a, b], FoundationsFixtures.strings(c.array![1]), "\(c)")
        }
        for c in f["coerce"]!.array! {
            let label = FoundationsFixtures.label(c)
            do {
                let v = try STConfig.coerce(untag(c["current"]!), c["raw"]!.string!, "STARLING_X")
                XCTAssertEqual(tag(v), c["out"], label)
            } catch {
                XCTAssertEqual("\(error)", c["error"]?.string, label)
            }
        }
    }

    func testMethods() throws {
        let f = try FoundationsFixtures.load("config")
        let env = ["OPENAI_API_KEY": "", "ANTHROPIC_API_KEY": "", "CLAUDE_API_KEY": "claude-k", "MY_CLAUDE": "mine",
                   "STARLING_OLLAMA_BASE_URL": "http://localhost:1/v1/", "STARLING_OPENAI_COMPATIBLE_BASE_URL": "",
                   "GEMINI_API_KEY": "g", "GOOGLE_API_KEY": "g2"]
        let cfg = Config()
        cfg.environment = { env }
        var didSet = false
        for c in f["methods"]!.array! {
            let label = FoundationsFixtures.label(c)
            let arg = c["arg"]!, out = c["out"]!
            switch c["fn"]!.string! {
            case "api_key": XCTAssertEqual(cfg.apiKey(arg.string!), out.string, label)
            case "api_key_source": XCTAssertEqual(cfg.apiKeySource(arg.string!), out.string, label)
            case "key_envs_after_set":
                if !didSet {
                    cfg.setKeyEnv("anthropic", "MY_CLAUDE")
                    cfg.setKeyEnv("anthropic", "CLAUDE_API_KEY")
                    cfg.setKeyEnv("newvendor", "MY_CLAUDE")
                    didSet = true
                }
                var want: [String: [String]] = [:]
                for r in out.array! { want[r.array![0].string!] = FoundationsFixtures.strings(r.array![1]) }
                XCTAssertEqual(cfg.keyEnvs, want, label)
            case "base_url_unchecked":
                if arg.string == "slash" { cfg.baseUrls["slash"] = "https://h.example/v1///" }
                XCTAssertEqual(cfg.baseUrlUnchecked(arg.string!), out.string!, label)
            case "ollama_think":
                let c2 = Config()
                if !arg.array![0].isNull { c2.ollama = STTomlTable([("think", untag(arg.array![0]))]) }
                XCTAssertEqual(c2.ollamaThink(arg.array![1].string!), out.bool!, label)
            case "turns_for":
                let c2 = Config(maxTurns: arg.array![0].int!)
                XCTAssertEqual(c2.turnsFor(arg.array![1].string!), out.int!, label)
            default: XCTFail(label)
            }
        }
    }

    // tests/test_providers.py, test_config_*.py, test_storage_paths.py

    func write(_ text: String) throws -> String {
        let dir = try FoundationsFixtures.tempDir()
        let path = dir.appendingPathComponent("starling.toml").path
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    func testRegistryAndConfig() throws {
        let path = try write("provider = \"anthropic:m\"\nmax_turns = 9\n[keys]\nanthropic = \"MY_CLAUDE\"\n")
        let env = ["MY_CLAUDE": "secret-value-123", "HOME": home]
        let cfg = try STConfig.loadConfig(path, environment: env)
        cfg.environment = { env }
        XCTAssertEqual(cfg.provider, "anthropic:m")
        XCTAssertEqual(cfg.maxTurns, 9)
        XCTAssertEqual(cfg.apiKey("anthropic"), "secret-value-123")
        XCTAssertEqual(cfg.apiKeySource("anthropic"), "MY_CLAUDE")
        XCTAssertFalse(STPy.jsonDumps(.object(cfg.publicDict())).contains("secret-value-123"))
        XCTAssertEqual(try STConfig.loadConfig(path, environment: env.merging(["STARLING_MAX_TURNS": "4"]) { $1 }).maxTurns, 4)
        XCTAssertEqual(STConfig.splitSpec("openrouter:a/b:free").0, "openrouter")
        XCTAssertEqual(STConfig.splitSpec("openrouter:a/b:free").1, "a/b:free")
    }

    func testBaseUrlsRefuseCredentialsAndRemoteCleartext() {
        let cfg = Config()
        cfg.environment = { [:] }
        for vendor in ["openai", "ollama", "lmstudio", "vllm", "openai-compatible"] {
            XCTAssertNoThrow(try cfg.baseUrl(vendor))
        }
        for url in ["http://127.0.0.1:8000/v1", "http://[::1]:8000/v1", "https://api.example.com/v1/"] {
            cfg.baseUrls["x"] = url
            XCTAssertEqual(try cfg.baseUrl("x"), STPy.rstrip(url, "/"))
        }
        cfg.baseUrls["x"] = "https://user:s3cret-value@example.com/v1"
        XCTAssertThrowsError(try cfg.baseUrl("x")) { XCTAssertFalse("\($0)".contains("s3cret")) }
        for url in ["http://192.168.1.10:11434/v1", "ftp://example.com", "https://example.com:notaport"] {
            cfg.baseUrls["x"] = url
            XCTAssertThrowsError(try cfg.baseUrl("x"))
        }
        cfg.environment = { ["STARLING_ALLOW_CLEARTEXT_BASE_URL": "1"] }
        cfg.baseUrls["x"] = "http://192.168.1.10:11434/v1"
        XCTAssertEqual(try cfg.baseUrl("x"), "http://192.168.1.10:11434/v1")
    }

    func testIntegerIsAcceptedForAFloatField() throws {
        let cfg = try STConfig.loadConfig(try write("fps = 4\n"), environment: ["HOME": home])
        XCTAssertEqual(cfg.fps, 4.0)
    }

    func testQuotedNumberIsRejectedAtLoadTime() throws {
        XCTAssertThrowsError(try STConfig.loadConfig(try write("max_turns = \"6\"\n"), environment: [:])) {
            XCTAssertTrue("\($0)".contains("max_turns"))
        }
    }

    func testBlankStorageDirectoryNamesTheSetting() throws {
        for name in ["data_dir", "runs_dir"] {
            let env = "STARLING_" + name.uppercased()
            XCTAssertThrowsError(try STConfig.loadConfig(try write("\(name) = \"\"\n"), environment: [:])) {
                XCTAssertTrue("\($0)".contains(name))
            }
            XCTAssertThrowsError(try STConfig.loadConfig(try write(""), environment: [env: " \t"])) {
                XCTAssertTrue("\($0)".contains(name))
            }
            XCTAssertThrowsError(try STConfig.loadConfig(try write(""), overrides: [(name, .string(""))], environment: [:])) {
                XCTAssertTrue("\($0)".contains(name))
            }
        }
    }

    func testOnlyTheFinalPathsMatterAndAnExplicitDotIsValid() throws {
        let cfg = try STConfig.loadConfig(try write("data_dir = \"\"\nruns_dir = \"\"\n"), overrides: [("runs_dir", .string("."))],
                                          environment: ["STARLING_DATA_DIR": "my saved data", "STARLING_RUNS_DIR": ""])
        XCTAssertEqual(cfg.dataDir, "my saved data")
        XCTAssertEqual(cfg.runsDir, ".")
    }

    func testOptionalDefaultConfigFilesMayBeAbsent() throws {
        STConfig.configPaths = ["/nonexistent/absent.toml"]
        XCTAssertNoThrow(try STConfig.loadConfig(environment: [:]))
    }

    func testExplicitConfigExpandsHome() throws {
        let dir = try FoundationsFixtures.tempDir()
        try Data("max_turns = 29\n".utf8).write(to: dir.appendingPathComponent("starling-test.toml"))
        XCTAssertEqual(try STConfig.loadConfig("~/starling-test.toml", environment: ["HOME": dir.path]).maxTurns, 29)
    }

    func testTurnsFor() {
        XCTAssertEqual(Config().turnsFor("drive"), 10)
        XCTAssertEqual(Config().turnsFor("dry-run"), 6)
        XCTAssertEqual(Config(maxTurns: 3).turnsFor("drive"), 3)
    }
}
