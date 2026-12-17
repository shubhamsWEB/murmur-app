// Port of starling/config.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): typed configuration from TOML + environment + overrides, with every default,
// key-name map and validation rule of the Python. The TOML reader at the end of this file is a line-by-line port of
// Python 3.13's `tomllib` (MIT, Copyright (c) 2021 Taneli Hukkinen), so a config file reads, and fails, as it does there.
//
// Lookup order (later wins): defaults, the user config, ./starling.toml, environment (STARLING_*), overrides. The
// working-directory file may not set keys, endpoints or safety settings (`STConfig.cwdConfigUntrusted`).
//
// API keys are never stored in config. Config only names the environment variable that holds each key.
//
// For Murmur, which keeps its own settings, the paths are parameters: `STConfig.configPaths` (the files `loadConfig()`
// reads when given no path), `STConfig.cwdConfig` (which of them is the untrusted working-directory file) and
// `STConfig.defaultDataDir` are settable, and `Config.environment` is where key values are read (the process environment
// unless the app supplies its own, e.g. from its keychain).

import Foundation
import StarlingCore

/// `config.ConfigError`: a config file could not be opened or parsed (a ValueError in Python).
public struct ConfigError: Error, Equatable, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Module-level names of starling/config.py.
public enum STConfig {
    /// vendor -> env var names tried in order (DEFAULT_KEY_ENVS, in the Python's order)
    public static let defaultKeyEnvs: [(String, [String])] = [
        ("openai", ["OPENAI_API_KEY"]),
        ("anthropic", ["ANTHROPIC_API_KEY", "CLAUDE_API_KEY"]),
        ("gemini", ["GEMINI_API_KEY", "GOOGLE_API_KEY"]),
        ("openrouter", ["OPENROUTER_API_KEY"]),
        ("deepseek", ["DEEPSEEK_API_KEY"]),
        ("vercel", ["AI_GATEWAY_API_KEY"]),
        ("openai-compatible", ["OPENAI_COMPATIBLE_API_KEY"]),
        ("deepgram", ["DEEPGRAM_API_KEY"]),
        ("typesafe", ["TYPESAFE_API_KEY"]),
        ("dashscope", ["DASHSCOPE_API_KEY"]),
        // Bearer key of a dexter-server started with DEXTER_SERVER_KEY (optional).
        ("dexter", ["STARLING_DEXTER_KEY"]),
    ]
    public static var defaultKeyEnvsMap: [String: [String]] { Dictionary(uniqueKeysWithValues: defaultKeyEnvs) }

    /// DEFAULT_BASE_URLS, in the Python's order
    public static let defaultBaseUrls: [(String, String)] = [
        ("openai", "https://api.openai.com/v1"),
        ("anthropic", "https://api.anthropic.com/v1"),
        ("gemini", "https://generativelanguage.googleapis.com/v1beta"),
        ("openrouter", "https://openrouter.ai/api/v1"),
        ("deepseek", "https://api.deepseek.com"),
        ("vercel", "https://ai-gateway.vercel.sh/v1"),
        ("ollama", "http://localhost:11434/v1"),
        ("lmstudio", "http://localhost:1234/v1"),
        ("vllm", "http://localhost:8000/v1"),
        ("openai-compatible", "http://localhost:8000/v1"),
        // Local Whisper server for speech-to-text. Loopback only: audio/stt.py refuses any other host.
        ("whisper-local", "http://127.0.0.1:8178/v1"),
    ]
    public static var defaultBaseUrlsMap: [String: String] { Dictionary(uniqueKeysWithValues: defaultBaseUrls) }

    /// STARLING_ENVS: environment variables that set a field of another name.
    public static let starlingEnvs: [(String, String)] = [
        ("STARLING_POINTER", "pointer"),
        ("STARLING_DEXTER_URL", "dexter_url"),
        ("STARLING_POINTER_GUARD_BOX", "pointer_guard_box"),
        ("STARLING_DEXTER_ALLOW_CLEARTEXT", "dexter_allow_cleartext"),
    ]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _cwdConfig = "starling.toml"
    nonisolated(unsafe) private static var _configPaths: [String]? = nil
    nonisolated(unsafe) private static var _defaultDataDir: String? = nil

    /// CWD_CONFIG: the working-directory config file (relative to the current directory).
    public static var cwdConfig: String {
        get { lock.lock(); defer { lock.unlock() }; return _cwdConfig }
        set { lock.lock(); _cwdConfig = newValue; lock.unlock() }
    }

    /// CONFIG_PATHS: the files `loadConfig()` reads, in order, when it is given no path.
    public static var configPaths: [String] {
        get {
            lock.lock(); defer { lock.unlock() }
            return _configPaths ?? [homeDirectory() + "/.config/starling/config.toml", _cwdConfig]
        }
        set { lock.lock(); _configPaths = newValue; lock.unlock() }
    }

    /// `str(Path.home() / ".starling")`, the default `data_dir`.
    public static var defaultDataDir: String {
        get { lock.lock(); defer { lock.unlock() }; return _defaultDataDir ?? homeDirectory() + "/.starling" }
        set { lock.lock(); _defaultDataDir = newValue; lock.unlock() }
    }

    /// Where warnings go (`print(..., file=sys.stderr)` in the Python).
    nonisolated(unsafe) public static var warn: (String) -> Void = { message in
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    /// CWD_CONFIG_UNTRUSTED: keys a config file in the working directory may not set. It can ride along with a cloned
    /// repo: it may not reroute API traffic, screen frames or voice (provider, stt, live_provider, grounder, decider),
    /// pick which env vars are read as keys, weaken the safety check, or choose a program to run (codex_bin).
    public static let cwdConfigUntrusted: Set<String> = [
        "base_urls", "keys", "key_envs", "decider", "risk_check", "risk_threshold", "risk_timeout_s", "risk_fast_path",
        "confirmations", "pointer", "dexter_url", "dexter_allow_cleartext", "codex_bin",
        // Where the screen and the voice go: a cloned repo must not pick another company than the one the user chose.
        "provider", "stt", "stt_early",
        // Live mode streams screen frames and the microphone to live_provider, and sends screen crops to the grounder.
        "live_provider", "grounder",
        // Session logs and run records: a cloned repo must not turn logging on or point it into a folder it controls.
        "data_dir", "runs_dir", "log_sessions",
        // Which display is captured, and the frame guard's allowed box.
        "display", "pointer_guard_box",
        // Per-app notes go into the planner prompt: a user who turned them off keeps them off.
        "app_notes",
        // Sent as-is to OpenAI-compatible servers: a cloned repo may not raise a billed reasoning effort.
        "reasoning_effort",
    ]

    /// Turn limits when the user has not set max_turns. Drive tasks often need more than six turns.
    public static let defaultMaxTurns = 6
    public static let driveMaxTurns = 10

    /// `Path.home()`: $HOME, else the user database.
    public static func homeDirectory(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let h = environment["HOME"] { return h }
        return NSHomeDirectory()
    }

    /// `Path(p).expanduser()`
    public static func expandUser(_ path: String, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> String
    {
        guard STPy.startsWith(path, "~") else { return path }
        let slash = STPy.find(path, "/", 1)
        let end = slash < 0 ? STPy.len(path) : slash
        if end == 1 { return homeDirectory(environment) + STPy.slice(path, 1) }
        return (STPy.slice(path, 0, end) as NSString).expandingTildeInPath + STPy.slice(path, end)
    }

    static func isLoopback(_ host: String?) -> Bool { _isLoopback(host) }

    /// `_is_loopback(host)`: "localhost" (any case, a trailing dot) or a loopback IP (an IPv4-mapped one too).
    public static func _isLoopback(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }
        let name = STPy.rstrip(STPy.lower(STPy.strip(host, "[]")), ".")
        if name == "localhost" { return true }
        guard let ip = try? STPy.ipAddress(name) else { return false }
        return ip.isLoopback
    }

    /// `ws_proxy(url)`: nil (direct) for a loopback host, so a local server never sends its key and frames through a
    /// proxy; true (the system proxy) otherwise.
    public static func wsProxy(_ url: String) -> Bool? {
        let host = (try? STPy.urlsplit(url))?.hostname
        return _isLoopback(host) ? nil : true
    }

    /// `check_base_url(vendor, url)`: throws (a ValueError) for a provider URL that would leak keys or screenshots. The
    /// error never echoes the URL, which may hold a credential.
    public static func checkBaseUrl(_ vendor: String, _ url: String,
                                    environment: [String: String] = ProcessInfo.processInfo.environment) throws
    {
        let parts: STPySplitResult
        let host: String?
        do {
            parts = try STPy.urlsplit(url)
            host = parts.hostname
            _ = try parts.port()
        } catch {
            throw STPyValueError("base URL for \(STPy.repr(vendor)) is not a valid URL")
        }
        if parts.username != nil || parts.password != nil || STPy.contains(parts.netloc, "@") {
            throw STPyValueError("base URL for \(STPy.repr(vendor)) must not contain credentials")
        }
        guard parts.scheme == "http" || parts.scheme == "https", let host, !host.isEmpty else {
            throw STPyValueError("base URL for \(STPy.repr(vendor)) must be an http:// or https:// URL")
        }
        let cleartextOK = environment["STARLING_ALLOW_CLEARTEXT_BASE_URL"] == "1"
        if parts.scheme == "http" && !_isLoopback(host) && !cleartextOK {
            throw STPyValueError(
                "base URL for \(STPy.repr(vendor)) uses cleartext http:// to \(STPy.repr(host)), which would send keys "
                    + "and screenshots unencrypted; use https://, an SSH tunnel to a local port, or set "
                    + "STARLING_ALLOW_CLEARTEXT_BASE_URL=1")
        }
    }

    /// `split_spec(spec)`: "openrouter:google/gemini-2.5-flash" -> ("openrouter", "google/gemini-2.5-flash").
    public static func splitSpec(_ spec: String) -> (String, String) {
        let (vendor, sep, rest) = STPy.partition(spec, ":")
        if sep.isEmpty { return (STPy.lower(STPy.strip(vendor)), "") }
        return (STPy.lower(STPy.strip(vendor)), STPy.strip(rest))
    }

    // MARK: validation

    /// `_checked(key, current, value)`: one TOML value against the field it sets. Ints are allowed for float fields
    /// (and become floats); bools are never ints.
    public static func checked(_ key: String, _ current: STTomlValue, _ value: STTomlValue) throws -> STTomlValue {
        let expected: String
        var ok: Bool
        var out = value
        switch current {
        case .bool:
            expected = "a boolean"
            if case .bool = value { ok = true } else { ok = false }
        case .int, .bigInt:
            expected = "an integer"
            switch value { case .int, .bigInt: ok = true; default: ok = false }
        case .float:
            expected = "a number"
            switch value {
            case .int, .bigInt, .float:
                ok = true
                out = .float(value.number ?? 0)
            default: ok = false
            }
        case .string:
            expected = "a string"
            if case .string = value { ok = true } else { ok = false }
        case .array:
            expected = "a list of strings"
            if case .array(let a) = value { ok = a.allSatisfy { $0.string != nil } } else { ok = false }
        case .table:
            expected = "a table"
            if case .table = value { ok = true } else { ok = false }
        case .datetime:
            return value
        }
        if !ok { throw STPyValueError("config \(STPy.repr(key)) must be \(expected), got \(value.pyRepr)") }
        return out
    }

    /// `_checked_ollama(value)`: [ollama] table: think = true | false | ["model", ...].
    public static func checkedOllama(_ value: STTomlValue) throws -> STTomlTable {
        guard case .table(let t) = value else {
            throw STPyValueError("config 'ollama' must be a table, got \(value.pyRepr)")
        }
        let think = t["think"] ?? .bool(false)
        var good = false
        if case .bool = think { good = true }
        if case .array(let a) = think, a.allSatisfy({ $0.string != nil }) { good = true }
        if !good {
            throw STPyValueError(
                "config 'ollama.think' must be true, false or a list of model names, got \(think.pyRepr)")
        }
        let unknown = t.keys.filter { $0 != "think" }.sorted(by: STConfig.pyLess)
        if !unknown.isEmpty {
            throw STPyValueError("config 'ollama' has unknown keys: \(Set(unknown).sorted(by: STConfig.pyLess).joined(separator: ", "))")
        }
        return t
    }

    /// Python's `<` on str: by code point.
    static func pyLess(_ a: String, _ b: String) -> Bool { a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars) }

    /// `_apply(cfg, data)`
    public static func apply(_ cfg: Config, _ data: [(String, STTomlValue)]) throws {
        let names = Set(Config.fields.map(\.name))
        for (rawKey, value) in data {
            let key = STPy.replace(rawKey, "-", "_")
            if key == "keys" || key == "base_urls" {
                guard case .table(let t) = value, t.items.allSatisfy({ $0.1.string != nil }) else {
                    throw STPyValueError("config \(STPy.repr(key)) must be a table of strings")
                }
                if key == "keys" {
                    for (vendor, env) in t.items { cfg.setKeyEnv(vendor, env.string!) }
                } else {
                    for (vendor, url) in t.items { cfg.baseUrls[vendor] = url.string! }
                }
            } else if key == "ollama" {
                let more = try checkedOllama(value)
                for (k, v) in more.items { cfg.ollama[k] = v }
            } else if names.contains(key) {
                cfg.set(key, try checked(key, cfg.get(key)!, value))
            }
        }
    }

    /// `_coerce(current, raw, env)`: an environment string for a field of this kind.
    public static func coerce(_ current: STTomlValue, _ raw: String, _ env: String = "") throws -> STTomlValue {
        let name = env.isEmpty ? "value" : env
        switch current {
        case .bool:
            return .bool(["1", "true", "yes", "on"].contains(STPy.lower(raw)))
        case .int, .bigInt:
            guard let p = STPy.parseInt(raw) else {
                throw ConfigError("\(name) must be an integer, got \(STPy.repr(raw))")
            }
            return p.overflow ? .bigInt(bigIntText(raw)) : .int(p.value)
        case .float:
            guard let v = STPy.float(raw) else { throw ConfigError("\(name) must be a number, got \(STPy.repr(raw))") }
            if !v.isFinite { throw ConfigError("\(name) must be a finite number, got \(STPy.repr(raw))") }
            return .float(v)
        case .array:
            return .array(STPy.split(raw, ",").filter { !$0.isEmpty }.map { .string($0) })
        default:
            return .string(raw)
        }
    }

    /// The decimal text Python's `int()` gives for a too-big integer in text (sign, digits of any script, "_").
    static func bigIntText(_ raw: String) -> String {
        var out = ""
        for c in STPy.strip(raw).unicodeScalars {
            if c == "-" { out += "-" } else if let d = STPy.digitValue(c) { out += String(d) }
        }
        let negative = out.hasPrefix("-")
        let digits = String(out.drop { $0 == "-" || $0 == "0" })
        return (negative ? "-" : "") + (digits.isEmpty ? "0" : digits)
    }

    /// `_untrusted(data)`: drop keys a working-directory config may not set, and say which.
    static func untrusted(_ data: [(String, STTomlValue)]) -> [(String, STTomlValue)] {
        let dropped = data.map(\.0).filter { cwdConfigUntrusted.contains(STPy.replace($0, "-", "_")) }
        if !dropped.isEmpty {
            warn("warning: ignoring \(dropped.joined(separator: ", ")) from ./starling.toml (a working-directory "
                + "config may not change keys, endpoints or safety checks; use the user config or --config)")
        }
        return data.filter { !dropped.contains($0.0) }
    }

    /// `_only_adds_exclusions(cfg, data)`: a working-directory config may hide more apps from capture, never fewer.
    static func onlyAddsExclusions(_ cfg: Config, _ data: [(String, STTomlValue)]) throws -> [(String, STTomlValue)] {
        var out: [(String, STTomlValue)] = []
        for (key, value) in data {
            var v = value
            if STPy.replace(key, "-", "_") == "exclude_bundle_ids" {
                let trusted = cfg.excludeBundleIds
                let more = try checked("exclude_bundle_ids", .array(trusted.map { .string($0) }), value)
                let extra = (more.array ?? []).compactMap(\.string).filter { b in !trusted.contains { STPy.eq($0, b) } }
                v = .array((trusted + extra).map { .string($0) })
            }
            out.append((key, v))
        }
        return out
    }

    /// `load_config(path, overrides)`. With no `path`, reads `configPaths` that exist (the one equal to `cwdConfig` as
    /// untrusted); with one, reads it (it must exist). Then STARLING_* environment variables, then `overrides` (nil
    /// values skipped).
    public static func loadConfig(_ path: String? = nil, overrides: [(String, STTomlValue?)]? = nil,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Config
    {
        let cfg = Config()
        let cwd = cwdConfig
        let paths = path.map { [expandUser($0, environment: environment)] } ?? configPaths
        for p in paths {
            if path == nil && !isFile(p) { continue }
            do {
                let bytes = try readFile(p)
                let text = try decodeUTF8Sig(bytes)
                var data = try STTomllib.loads(text).items
                if path == nil && p == cwd {
                    data = try onlyAddsExclusions(cfg, untrusted(data))
                }
                try apply(cfg, data)
            } catch let e as OSFileError {
                throw ConfigError("cannot read config \(p): \(e.strerror)")
            } catch {
                throw ConfigError("cannot read config \(p): \(error)")
            }
        }
        for (name, kind) in Config.fields {
            let env = "STARLING_" + name.uppercased()
            if let raw = environment[env], kind != .dict {
                cfg.set(name, try coerce(cfg.get(name)!, raw, env))
            }
        }
        for (env, name) in starlingEnvs {
            if let raw = environment[env], !raw.isEmpty {
                cfg.set(name, try coerce(cfg.get(name)!, raw, env))
            }
        }
        if let overrides {
            try apply(cfg, overrides.compactMap { k, v in v.map { (k, $0) } })
        }
        // Path("") is the current directory. Only store notes, tasks or logs there if the user chose it explicitly.
        if STPy.strip(cfg.dataDir).isEmpty {
            throw ConfigError("data_dir cannot be blank (check STARLING_DATA_DIR or the config file)")
        }
        if STPy.strip(cfg.runsDir).isEmpty {
            throw ConfigError("runs_dir cannot be blank (check --runs-dir, STARLING_RUNS_DIR or the config file)")
        }
        // A zero-length deque silently drops every frame. A turn needs at least one.
        if cfg.ringSize < 1 || cfg.bigInts["ring_size"] != nil {
            throw ConfigError(
                "ring_size must be between 1 and \(Int.max) (check STARLING_RING_SIZE or the config file)")
        }
        if cfg.maxTurns < 0 {
            throw ConfigError(
                "max_turns must be 0 (the mode's default) or more "
                    + "(check --max-turns, STARLING_MAX_TURNS or the config file)")
        }
        if cfg.framesPerTurn < 1 {
            throw ConfigError(
                "frames_per_turn must be at least 1 (check STARLING_FRAMES_PER_TURN or the config file)")
        }
        let early = STPy.lower(STPy.strip(cfg.sttEarly.isEmpty ? "auto" : cfg.sttEarly))
        if !["auto", "on", "off"].contains(early) {
            throw ConfigError(
                "stt_early must be auto, on or off, not \(STPy.repr(cfg.sttEarly)) "
                    + "(check STARLING_STT_EARLY or the config file)")
        }
        cfg.sttEarly = early
        return cfg
    }

    // MARK: files

    /// An OSError's errno and strerror.
    struct OSFileError: Error {
        var errno: Int32
        var strerror: String
    }

    static func isFile(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    /// `Path(p).read_bytes()`, with the OSError's strerror on failure (a folder is EISDIR, as Python's open says).
    static func readFile(_ path: String) throws -> [UInt8] {
        let fd = open(path, O_RDONLY)
        if fd < 0 {
            let e = errno
            throw OSFileError(errno: e, strerror: String(cString: strerror(e)))
        }
        defer { close(fd) }
        var st = stat()
        if fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
            throw OSFileError(errno: EISDIR, strerror: String(cString: strerror(EISDIR)))
        }
        var out: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 {
                let e = errno
                if e == EINTR { continue }
                throw OSFileError(errno: e, strerror: String(cString: strerror(e)))
            }
            if n == 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    /// `bytes.decode("utf-8-sig")`: a leading BOM dropped, strict UTF-8 with Python's error message.
    public static func decodeUTF8Sig(_ bytes: [UInt8]) throws -> String {
        let body = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? Array(bytes.dropFirst(3)) : bytes
        return try decodeUTF8(body)
    }

    /// `bytes.decode("utf-8")` (strict): Python's UnicodeDecodeError message on bad input.
    public static func decodeUTF8(_ b: [UInt8]) throws -> String {
        if let err = utf8Error(b) { throw STPyValueError(err) }
        return String(decoding: b, as: UTF8.self)
    }

    /// The message of the UnicodeDecodeError `b.decode("utf-8")` raises, or nil.
    public static func utf8Error(_ b: [UInt8]) -> String? {
        var i = 0
        let n = b.count
        func cont(_ k: Int) -> Bool { k < n && b[k] & 0xC0 == 0x80 }
        while i < n {
            let c = b[i]
            if c < 0x80 { i += 1; continue }
            var need = 0
            var lo: UInt8 = 0x80, hi: UInt8 = 0xBF
            switch c {
            case 0xC2...0xDF: need = 1
            case 0xE0: need = 2; lo = 0xA0
            case 0xE1...0xEC, 0xEE...0xEF: need = 2
            case 0xED: need = 2; hi = 0x9F
            case 0xF0: need = 3; lo = 0x90
            case 0xF1...0xF3: need = 3
            case 0xF4: need = 3; hi = 0x8F
            default:
                return message(b, i, i + 1, "invalid start byte")
            }
            // the valid prefix of the sequence
            var k = i + 1
            var valid = 1
            while valid <= need {
                if k >= n { return message(b, i, n, "unexpected end of data") }
                let x = b[k]
                let ok = valid == 1 ? (x >= lo && x <= hi) : (x & 0xC0 == 0x80)
                if !ok { return message(b, i, i + valid, "invalid continuation byte") }
                valid += 1
                k += 1
            }
            i = k
        }
        return nil
    }

    static func message(_ b: [UInt8], _ start: Int, _ end: Int, _ reason: String) -> String {
        if end - start == 1 {
            return "'utf-8' codec can't decode byte 0x\(STPy.hex(Int(b[start]), width: 2)) in position \(start): \(reason)"
        }
        return "'utf-8' codec can't decode bytes in position \(start)-\(end - 1): \(reason)"
    }
}

/// `config.Config`. A class, as the Python dataclass is shared and changed in place (`set_key_env`).
public final class Config: @unchecked Sendable {
    public enum FieldKind: Sendable { case bool, int, float, str, list, dict }

    /// Where `apiKey`/`apiKeySource` read key values and `baseUrl` reads its STARLING_*_BASE_URL overrides: the process
    /// environment unless the app supplies its own.
    public var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }

    /// Ints beyond 64 bits that Python keeps: field name -> decimal text (the field holds the clamped value).
    var bigInts: [String: String] = [:]

    public init() {}

    /// The dataclass's keyword constructor: `Config(provider="fake:demo", decider="local")`.
    public convenience init(_ configure: (Config) -> Void) {
        self.init()
        configure(self)
    }

    public convenience init(provider: String? = nil, decider: String? = nil, dryRun: Bool? = nil, stt: String? = nil,
                            maxTurns: Int? = nil, dataDir: String? = nil, runsDir: String? = nil)
    {
        self.init()
        if let provider { self.provider = provider }
        if let decider { self.decider = decider }
        if let dryRun { self.dryRun = dryRun }
        if let stt { self.stt = stt }
        if let maxTurns { self.maxTurns = maxTurns }
        if let dataDir { self.dataDir = dataDir }
        if let runsDir { self.runsDir = runsDir }
    }

    func intValue(_ v: Int, _ name: String) -> STTomlValue {
        if let t = bigInts[name] { return .bigInt(t) }
        return .int(v)
    }

    static func ordered<V>(_ d: [String: V], _ order: [String]) -> [(String, V)] {
        let known = order.filter { d[$0] != nil }.map { ($0, d[$0]!) }
        let rest = d.keys.filter { !order.contains($0) }.sorted(by: STConfig.pyLess).map { ($0, d[$0]!) }
        return known + rest
    }

    /// A `key_envs` table as Python iterates it: a list's strings; a string's characters.
    static func keyEnvMap(_ t: STTomlTable) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for (vendor, v) in t.items {
            switch v {
            case .array(let a): out[vendor] = a.compactMap(\.string)
            case .string(let s): out[vendor] = s.unicodeScalars.map { String($0) }
            default: out[vendor] = []
            }
        }
        return out
    }

    // MARK: secrets (never stored, read from the environment at call time)

    /// `api_key(vendor)`: the first set env var of the vendor's list.
    public func apiKey(_ vendor: String) -> String? {
        let env = environment()
        for name in keyEnvs[vendor] ?? [] {
            if let value = env[name], !value.isEmpty { return value }
        }
        return nil
    }

    /// `api_key_source(vendor)`: name of the env var that supplies the key (never the value).
    public func apiKeySource(_ vendor: String) -> String? {
        let env = environment()
        for name in keyEnvs[vendor] ?? [] where !(env[name] ?? "").isEmpty { return name }
        return nil
    }

    /// `base_url(vendor)`: the configured URL, checked (`STConfig.checkBaseUrl`).
    public func baseUrl(_ vendor: String) throws -> String {
        let url = baseUrlUnchecked(vendor)
        if !url.isEmpty { try STConfig.checkBaseUrl(vendor, url, environment: environment()) }
        return url
    }

    /// `base_url_unchecked(vendor)`: before check_base_url. Only for callers with a stricter check of their own.
    public func baseUrlUnchecked(_ vendor: String) -> String {
        let env = environment()["STARLING_\(STPy.replace(vendor.uppercased(), "-", "_"))_BASE_URL"]
        let raw = (env?.isEmpty == false ? env : nil) ?? (baseUrls[vendor]?.isEmpty == false ? baseUrls[vendor] : nil) ?? ""
        return STPy.rstrip(raw, "/")
    }

    /// `ollama_think(model)`: true when config keeps Ollama thinking on for `model`.
    public func ollamaThink(_ model: String) -> Bool {
        let think = ollama["think"] ?? .bool(false)
        if case .array(let a) = think { return a.contains { $0.string.map { STPy.eq($0, model) } ?? false } }
        return think == .bool(true)
    }

    /// `set_key_env(vendor, env_name)`: read the vendor's key from `envName` first; its value is scrubbed from
    /// provider errors from now on.
    public func setKeyEnv(_ vendor: String, _ envName: String) {
        STRedact.rememberEnv(envName)
        var envs = keyEnvs[vendor] ?? []
        envs.removeAll { $0 == envName }
        envs.insert(envName, at: 0)
        keyEnvs[vendor] = envs
    }

    /// `turns_for(mode)`: the user's own max_turns wins; otherwise Drive gets more turns than the other modes.
    public func turnsFor(_ mode: String) -> Int {
        if maxTurns > 0 { return maxTurns }
        return mode == "drive" ? STConfig.driveMaxTurns : STConfig.defaultMaxTurns
    }

    /// `public_dict()`: config for logs, by Python field name. Env var names only, never values.
    public func publicDict() -> STPyDict {
        STPyDict(Config.fields.map { ($0.name, get($0.name)!.json) })
    }

    // MARK: fields (generated from the dataclass, in its order)
    public var provider: String = "openrouter:google/gemini-3.1-flash-lite"
    public var decider: String = "openai:gpt-6-luna"
    public var dryRun: Bool = true
    public var maxEdge: Int = 1280
    public var fps: Double = 4.0
    public var jpegQuality: Int = 70
    public var changeThreshold: Double = 1.5
    public var heartbeatS: Double = 2.0
    public var ringSize: Int = 8
    public var display: Int = 0
    public var excludeBundleIds: [String] = []
    public var maxTurns: Int = 0
    public var maxSeconds: Double = 120.0
    public var maxTokens: Int = 600
    public var framesPerTurn: Int = 1
    public var appResponseTimeoutS: Double = 1.5
    public var coordinateSpace: String = "auto"
    public var riskThreshold: Double = 0.6
    public var riskTimeoutS: Double = 2.5
    public var riskCheck: String = "mutating"
    public var riskFastPath: Bool = true
    public var confirmations: Bool = true
    /// Murmur: which confirmations ask (`STConfirmPolicy`): "all", or "payments_deletions".
    public var confirmPolicy: String = "all"
    public var pointer: String = ""
    public var dexterUrl: String = ""
    public var pointerMaxSeconds: Double = 20.0
    public var pointerMaxPresses: Int = 2
    public var pointerGuardBox: String = ""
    public var dexterAllowCleartext: Bool = false
    public var stt: String = "openai:gpt-4o-mini-transcribe"
    public var sttLanguage: String = ""
    public var partialEveryS: Double = 1.0
    public var sttEarly: String = "auto"
    public var liveProvider: String = "gemini-live:gemini-4-live"
    public var grounder: String = "gemini-computer-use:gemini-3.5-flash-lite"
    public var liveSilenceMs: Int = 300
    /// Murmur: the decider Live's target lookup asks to pick an element from the screen's list (empty: `decider`,
    /// which also answers the safety gate's questions).
    public var liveChooser: String = ""
    public var codexBin: String = ""
    public var codexEffort: String = "low"
    public var ollama: STTomlTable = STTomlTable()
    public var reasoningEffort: String = ""
    public var runsDir: String = "runs"
    public var logSessions: Bool = false
    public var dataDir: String = STConfig.defaultDataDir
    public var appNotes: Bool = true
    public var keyEnvs: [String: [String]] = STConfig.defaultKeyEnvsMap
    public var baseUrls: [String: String] = STConfig.defaultBaseUrlsMap

    /// Every field: its Python name and kind, in the dataclass's order.
    public static let fields: [(name: String, kind: FieldKind)] = [
        ("provider", .str),
        ("decider", .str),
        ("dry_run", .bool),
        ("max_edge", .int),
        ("fps", .float),
        ("jpeg_quality", .int),
        ("change_threshold", .float),
        ("heartbeat_s", .float),
        ("ring_size", .int),
        ("display", .int),
        ("exclude_bundle_ids", .list),
        ("max_turns", .int),
        ("max_seconds", .float),
        ("max_tokens", .int),
        ("frames_per_turn", .int),
        ("app_response_timeout_s", .float),
        ("coordinate_space", .str),
        ("risk_threshold", .float),
        ("risk_timeout_s", .float),
        ("risk_check", .str),
        ("risk_fast_path", .bool),
        ("confirmations", .bool),
        ("pointer", .str),
        ("dexter_url", .str),
        ("pointer_max_seconds", .float),
        ("pointer_max_presses", .int),
        ("pointer_guard_box", .str),
        ("dexter_allow_cleartext", .bool),
        ("stt", .str),
        ("stt_language", .str),
        ("partial_every_s", .float),
        ("stt_early", .str),
        ("live_provider", .str),
        ("grounder", .str),
        ("live_silence_ms", .int),
        ("codex_bin", .str),
        ("codex_effort", .str),
        ("ollama", .dict),
        ("reasoning_effort", .str),
        ("runs_dir", .str),
        ("log_sessions", .bool),
        ("data_dir", .str),
        ("app_notes", .bool),
        ("key_envs", .dict),
        ("base_urls", .dict),
    ]

    /// `getattr(cfg, name)` as a TOML value (None for an unknown name).
    public func get(_ name: String) -> STTomlValue? {
        switch name {
        case "provider": return .string(provider)
        case "decider": return .string(decider)
        case "dry_run": return .bool(dryRun)
        case "max_edge": return intValue(maxEdge, "max_edge")
        case "fps": return .float(fps)
        case "jpeg_quality": return intValue(jpegQuality, "jpeg_quality")
        case "change_threshold": return .float(changeThreshold)
        case "heartbeat_s": return .float(heartbeatS)
        case "ring_size": return intValue(ringSize, "ring_size")
        case "display": return intValue(display, "display")
        case "exclude_bundle_ids": return .array(excludeBundleIds.map { .string($0) })
        case "max_turns": return intValue(maxTurns, "max_turns")
        case "max_seconds": return .float(maxSeconds)
        case "max_tokens": return intValue(maxTokens, "max_tokens")
        case "frames_per_turn": return intValue(framesPerTurn, "frames_per_turn")
        case "app_response_timeout_s": return .float(appResponseTimeoutS)
        case "coordinate_space": return .string(coordinateSpace)
        case "risk_threshold": return .float(riskThreshold)
        case "risk_timeout_s": return .float(riskTimeoutS)
        case "risk_check": return .string(riskCheck)
        case "risk_fast_path": return .bool(riskFastPath)
        case "confirmations": return .bool(confirmations)
        case "pointer": return .string(pointer)
        case "dexter_url": return .string(dexterUrl)
        case "pointer_max_seconds": return .float(pointerMaxSeconds)
        case "pointer_max_presses": return intValue(pointerMaxPresses, "pointer_max_presses")
        case "pointer_guard_box": return .string(pointerGuardBox)
        case "dexter_allow_cleartext": return .bool(dexterAllowCleartext)
        case "stt": return .string(stt)
        case "stt_language": return .string(sttLanguage)
        case "partial_every_s": return .float(partialEveryS)
        case "stt_early": return .string(sttEarly)
        case "live_provider": return .string(liveProvider)
        case "grounder": return .string(grounder)
        case "live_silence_ms": return intValue(liveSilenceMs, "live_silence_ms")
        case "codex_bin": return .string(codexBin)
        case "codex_effort": return .string(codexEffort)
        case "ollama": return .table(ollama)
        case "reasoning_effort": return .string(reasoningEffort)
        case "runs_dir": return .string(runsDir)
        case "log_sessions": return .bool(logSessions)
        case "data_dir": return .string(dataDir)
        case "app_notes": return .bool(appNotes)
        case "key_envs": return .table(STTomlTable(Config.ordered(keyEnvs, STConfig.defaultKeyEnvs.map(\.0)).map { ($0.0, .array($0.1.map { .string($0) })) }))
        case "base_urls": return .table(STTomlTable(Config.ordered(baseUrls, STConfig.defaultBaseUrls.map(\.0)).map { ($0.0, .string($0.1)) }))
        default: return nil
        }
    }

    /// `setattr(cfg, name, value)` for a value already checked against the field's kind.
    func set(_ name: String, _ value: STTomlValue) {
        switch name {
        case "provider": if case .string(let v) = value { provider = v }
        case "decider": if case .string(let v) = value { decider = v }
        case "dry_run": if case .bool(let v) = value { dryRun = v }
        case "max_edge": if let v = value.intValue { maxEdge = v; bigInts["max_edge"] = value.bigIntText }
        case "fps": if let v = value.number { fps = v }
        case "jpeg_quality": if let v = value.intValue { jpegQuality = v; bigInts["jpeg_quality"] = value.bigIntText }
        case "change_threshold": if let v = value.number { changeThreshold = v }
        case "heartbeat_s": if let v = value.number { heartbeatS = v }
        case "ring_size": if let v = value.intValue { ringSize = v; bigInts["ring_size"] = value.bigIntText }
        case "display": if let v = value.intValue { display = v; bigInts["display"] = value.bigIntText }
        case "exclude_bundle_ids": if case .array(let a) = value { excludeBundleIds = a.compactMap(\.string) }
        case "max_turns": if let v = value.intValue { maxTurns = v; bigInts["max_turns"] = value.bigIntText }
        case "max_seconds": if let v = value.number { maxSeconds = v }
        case "max_tokens": if let v = value.intValue { maxTokens = v; bigInts["max_tokens"] = value.bigIntText }
        case "frames_per_turn": if let v = value.intValue { framesPerTurn = v; bigInts["frames_per_turn"] = value.bigIntText }
        case "app_response_timeout_s": if let v = value.number { appResponseTimeoutS = v }
        case "coordinate_space": if case .string(let v) = value { coordinateSpace = v }
        case "risk_threshold": if let v = value.number { riskThreshold = v }
        case "risk_timeout_s": if let v = value.number { riskTimeoutS = v }
        case "risk_check": if case .string(let v) = value { riskCheck = v }
        case "risk_fast_path": if case .bool(let v) = value { riskFastPath = v }
        case "confirmations": if case .bool(let v) = value { confirmations = v }
        case "pointer": if case .string(let v) = value { pointer = v }
        case "dexter_url": if case .string(let v) = value { dexterUrl = v }
        case "pointer_max_seconds": if let v = value.number { pointerMaxSeconds = v }
        case "pointer_max_presses": if let v = value.intValue { pointerMaxPresses = v; bigInts["pointer_max_presses"] = value.bigIntText }
        case "pointer_guard_box": if case .string(let v) = value { pointerGuardBox = v }
        case "dexter_allow_cleartext": if case .bool(let v) = value { dexterAllowCleartext = v }
        case "stt": if case .string(let v) = value { stt = v }
        case "stt_language": if case .string(let v) = value { sttLanguage = v }
        case "partial_every_s": if let v = value.number { partialEveryS = v }
        case "stt_early": if case .string(let v) = value { sttEarly = v }
        case "live_provider": if case .string(let v) = value { liveProvider = v }
        case "grounder": if case .string(let v) = value { grounder = v }
        case "live_silence_ms": if let v = value.intValue { liveSilenceMs = v; bigInts["live_silence_ms"] = value.bigIntText }
        case "codex_bin": if case .string(let v) = value { codexBin = v }
        case "codex_effort": if case .string(let v) = value { codexEffort = v }
        case "ollama": if case .table(let t) = value { ollama = t }
        case "reasoning_effort": if case .string(let v) = value { reasoningEffort = v }
        case "runs_dir": if case .string(let v) = value { runsDir = v }
        case "log_sessions": if case .bool(let v) = value { logSessions = v }
        case "data_dir": if case .string(let v) = value { dataDir = v }
        case "app_notes": if case .bool(let v) = value { appNotes = v }
        case "key_envs": if case .table(let t) = value { keyEnvs = Config.keyEnvMap(t) }
        case "base_urls": if case .table(let t) = value { baseUrls = Dictionary(t.items.compactMap { k, v in v.string.map { (k, $0) } }, uniquingKeysWith: { _, b in b }) }
        default: break
        }
    }
}

// MARK: - TOML values

/// A value as `tomllib` gives it (and as config overrides pass them).
public indirect enum STTomlValue: Equatable, Sendable {
    case string(String)
    case int(Int)
    /// An integer beyond 64 bits (Python keeps it): its decimal text.
    case bigInt(String)
    case float(Double)
    case bool(Bool)
    /// A TOML date, time or date-time: Python's repr of the `datetime` object (`datetime.date(1979, 5, 27)`).
    case datetime(String)
    case array([STTomlValue])
    case table(STTomlTable)

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var array: [STTomlValue]? { if case .array(let a) = self { return a }; return nil }
    public var table: STTomlTable? { if case .table(let t) = self { return t }; return nil }
    public var isBigInt: Bool { if case .bigInt = self { return true }; return false }
    public var bigIntText: String? { if case .bigInt(let t) = self { return t }; return nil }

    /// An int's value (a big one clamped to Int's range).
    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .bigInt(let t): return t.hasPrefix("-") ? Int.min : Int.max
        default: return nil
        }
    }

    /// `float(x)` of an int or float.
    public var number: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .bigInt(let t): return Double(t)
        case .float(let f): return f
        default: return nil
        }
    }

    /// `repr(x)`
    public var pyRepr: String {
        switch self {
        case .string(let s): return STPy.repr(s)
        case .int(let i): return String(i)
        case .bigInt(let t): return t
        case .float(let f): return STPy.repr(f)
        case .bool(let b): return b ? "True" : "False"
        case .datetime(let r): return r
        case .array(let a): return "[" + a.map(\.pyRepr).joined(separator: ", ") + "]"
        case .table(let t): return "{" + t.items.map { STPy.repr($0.0) + ": " + $0.1.pyRepr }.joined(separator: ", ") + "}"
        }
    }

    /// As JSON (`json.dumps(..., default=str)` would write it: a date as its ISO text).
    public var json: STPyJSON {
        switch self {
        case .string(let s): return .string(s)
        case .int(let i): return .int(i)
        case .bigInt(let t): return .float(Double(t) ?? 0)
        case .float(let f): return .float(f)
        case .bool(let b): return .bool(b)
        case .datetime(let r): return .string(r)
        case .array(let a): return .array(a.map(\.json))
        case .table(let t): return .object(t.json)
        }
    }
}


extension STTomlValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .float(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: STTomlValue...) { self = .array(elements) }
}

/// A TOML table: keys in document order.
public struct STTomlTable: Equatable, Sendable {
    public private(set) var keys: [String] = []
    private var values: [String: STTomlValue] = [:]

    public init() {}
    public init(_ items: [(String, STTomlValue)]) { for (k, v) in items { self[k] = v } }

    public var isEmpty: Bool { keys.isEmpty }
    public var count: Int { keys.count }
    public var items: [(String, STTomlValue)] { keys.map { ($0, values[$0]!) } }

    public subscript(key: String) -> STTomlValue? {
        get { values[key] }
        set {
            if let newValue {
                if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    /// As a JSON object.
    public var json: STPyDict { STPyDict(items.map { ($0.0, $0.1.json) }) }

    public static func == (a: STTomlTable, b: STTomlTable) -> Bool {
        a.keys.count == b.keys.count && a.keys.allSatisfy { b.values[$0] != nil && a.values[$0] == b.values[$0] }
    }
}

// MARK: - tomllib (Python 3.13), line by line

/// `tomllib.TOMLDecodeError` (a ValueError): "Invalid value (at line 1, column 5)".
public struct TOMLDecodeError: Error, Equatable, CustomStringConvertible, Sendable {
    public var description: String
}

/// Python 3.13's `tomllib` (`loads`), ported from Lib/tomllib/_parser.py and _re.py (MIT, (c) 2021 Taneli Hukkinen).
public enum STTomllib {
    /// `tomllib.loads(s)`
    public static func loads(_ s: String) throws -> STTomlTable {
        return try Parser(STPy.replace(s, "\r\n", "\n")).document()
    }

    typealias Key = [String]

    static func keyRepr(_ key: Key) -> String {
        key.count == 1 ? "(\(STPy.repr(key[0])),)" : "(" + key.map { STPy.repr($0) }.joined(separator: ", ") + ")"
    }

    /// Mutable tables and arrays while parsing (the Python's nested dicts and lists, shared by reference).
    final class TTable {
        var order: [String] = []
        var map: [String: TNode] = [:]
        func has(_ k: String) -> Bool { map[k] != nil }
        func put(_ k: String, _ v: TNode) {
            if map.updateValue(v, forKey: k) == nil { order.append(k) }
        }
        var value: STTomlTable { STTomlTable(order.map { ($0, map[$0]!.value) }) }
    }

    final class TList {
        var items: [TNode] = []
    }

    enum TNode {
        case scalar(STTomlValue)
        case table(TTable)
        case list(TList)

        var value: STTomlValue {
            switch self {
            case .scalar(let v): return v
            case .table(let t): return .table(t.value)
            case .list(let l): return .array(l.items.map(\.value))
            }
        }
    }

    struct NoNest: Error {}

    final class FlagNode {
        var flags: Set<Int> = []
        var recursive: Set<Int> = []
        var nested: [String: FlagNode] = [:]
    }

    final class Flags {
        static let frozen = 0
        static let explicitNest = 1
        var root: [String: FlagNode] = [:]
        var pending: [(Key, Int)] = []

        func addPending(_ key: Key, _ flag: Int) { pending.append((key, flag)) }

        func finalizePending() {
            for (key, flag) in pending { set(key, flag, recursive: false) }
            pending.removeAll()
        }

        func unsetAll(_ key: Key) {
            var cont = root
            var parent: FlagNode? = nil
            for k in key.dropLast() {
                guard let n = cont[k] else { return }
                parent = n
                cont = n.nested
            }
            if let parent { parent.nested.removeValue(forKey: key.last!) } else { root.removeValue(forKey: key.last!) }
        }

        func set(_ key: Key, _ flag: Int, recursive: Bool) {
            var node: FlagNode? = nil
            for k in key {
                if let n = node {
                    if n.nested[k] == nil { n.nested[k] = FlagNode() }
                    node = n.nested[k]
                } else {
                    if root[k] == nil { root[k] = FlagNode() }
                    node = root[k]
                }
            }
            if recursive { node!.recursive.insert(flag) } else { node!.flags.insert(flag) }
        }

        func isSet(_ key: Key, _ flag: Int) -> Bool {
            if key.isEmpty { return false }  // document root has no flags
            var cont = root
            for k in key.dropLast() {
                guard let inner = cont[k] else { return false }
                if inner.recursive.contains(flag) { return true }
                cont = inner.nested
            }
            if let n = cont[key.last!] { return n.flags.contains(flag) || n.recursive.contains(flag) }
            return false
        }
    }

    final class NestedDict {
        let dict = TTable()

        func getOrCreateNest(_ key: Key, accessLists: Bool = true) throws -> TTable {
            var cont = dict
            for k in key {
                if !cont.has(k) { cont.put(k, .table(TTable())) }
                var node = cont.map[k]!
                if accessLists, case .list(let l) = node {
                    guard let last = l.items.last else { throw NoNest() }
                    node = last
                }
                guard case .table(let t) = node else { throw NoNest() }
                cont = t
            }
            return cont
        }

        func appendNestToList(_ key: Key) throws {
            let cont = try getOrCreateNest(Array(key.dropLast()))
            let last = key.last!
            if let existing = cont.map[last] {
                guard case .list(let l) = existing else { throw NoNest() }
                l.items.append(.table(TTable()))
            } else {
                let l = TList()
                l.items.append(.table(TTable()))
                cont.put(last, .list(l))
            }
        }
    }

    static let asciiCtrl: Set<Unicode.Scalar> = Set((0..<32).map { Unicode.Scalar(UInt8($0)) } + ["\u{7F}"])
    static let illegalBasicStr = asciiCtrl.subtracting(["\t"])
    static let illegalMultilineBasicStr = asciiCtrl.subtracting(["\t", "\n"])
    static let illegalLiteralStr = illegalBasicStr
    static let illegalMultilineLiteralStr = illegalMultilineBasicStr
    static let illegalComment = illegalBasicStr
    static let ws: Set<Unicode.Scalar> = [" ", "\t"]
    static let wsAndNewline: Set<Unicode.Scalar> = [" ", "\t", "\n"]
    static let bareKey = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_".unicodeScalars)
    static let keyInitial = bareKey.union(["\"", "'"])
    static let hexDigits = Set("0123456789abcdefABCDEF".unicodeScalars)
    static let escapes: [String: String] = [
        "\\b": "\u{08}", "\\t": "\t", "\\n": "\n", "\\f": "\u{0C}", "\\r": "\r", "\\\"": "\"", "\\\\": "\\",
    ]
    static let maxKeyParts = 1000  // sys.getrecursionlimit()

    struct Parser {
        let src: [Unicode.Scalar]
        let n: Int

        init(_ s: String) {
            src = Array(s.unicodeScalars)
            n = src.count
        }

        func ch(_ pos: Int) -> Unicode.Scalar? { pos < n && pos >= 0 ? src[pos] : nil }

        func sub(_ a: Int, _ b: Int) -> String {
            let lo = max(0, min(a, n)), hi = max(lo, min(b, n))
            return STPy.string(src[lo..<hi])
        }

        func startsWith(_ s: String, _ pos: Int) -> Bool {
            let p = Array(s.unicodeScalars)
            return pos + p.count <= n && pos >= 0 && src[pos..<(pos + p.count)].elementsEqual(p)
        }

        func err(_ pos: Int, _ msg: String) -> TOMLDecodeError {
            let coord: String
            if pos >= n {
                coord = "end of document"
            } else {
                var line = 1
                var lastNL = -1
                for k in 0..<pos where src[k] == "\n" {
                    line += 1
                    lastNL = k
                }
                let column = line == 1 ? pos + 1 : pos - lastNL
                coord = "line \(line), column \(column)"
            }
            return TOMLDecodeError(description: "\(msg) (at \(coord))")
        }

        func skipChars(_ pos: Int, _ chars: Set<Unicode.Scalar>) -> Int {
            var p = pos
            while p < n, chars.contains(src[p]) { p += 1 }
            return p
        }

        func skipUntil(_ pos: Int, _ expect: String, errorOn: Set<Unicode.Scalar>, errorOnEOF: Bool) throws -> Int {
            let e = Array(expect.unicodeScalars)
            var found: Int? = nil
            var k = pos
            while k + e.count <= n {
                if src[k..<(k + e.count)].elementsEqual(e) {
                    found = k
                    break
                }
                k += 1
            }
            let newPos: Int
            if let found {
                newPos = found
            } else {
                newPos = n
                if errorOnEOF { throw err(newPos, "Expected \(STPy.repr(expect))") }
            }
            if pos < newPos, src[pos..<newPos].contains(where: { errorOn.contains($0) }) {
                var p = pos
                while !errorOn.contains(src[p]) { p += 1 }
                throw err(p, "Found invalid character \(STPy.repr(String(src[p])))")
            }
            return newPos
        }

        func skipComment(_ pos: Int) throws -> Int {
            if ch(pos) == "#" {
                return try skipUntil(pos + 1, "\n", errorOn: STTomllib.illegalComment, errorOnEOF: false)
            }
            return pos
        }

        func skipCommentsAndArrayWS(_ pos: Int) throws -> Int {
            var p = pos
            while true {
                let before = p
                p = skipChars(p, STTomllib.wsAndNewline)
                p = try skipComment(p)
                if p == before { return p }
            }
        }

        func document() throws -> STTomlTable {
            var pos = 0
            let data = NestedDict()
            let flags = Flags()
            var header: Key = []
            while true {
                pos = skipChars(pos, STTomllib.ws)
                guard let char = ch(pos) else { break }
                if char == "\n" {
                    pos += 1
                    continue
                }
                if STTomllib.keyInitial.contains(char) {
                    pos = try keyValueRule(pos, data, flags, header)
                    pos = skipChars(pos, STTomllib.ws)
                } else if char == "[" {
                    let second = ch(pos + 1)
                    flags.finalizePending()
                    if second == "[" {
                        (pos, header) = try createListRule(pos, data, flags)
                    } else {
                        (pos, header) = try createDictRule(pos, data, flags)
                    }
                    pos = skipChars(pos, STTomllib.ws)
                } else if char != "#" {
                    throw err(pos, "Invalid statement")
                }
                pos = try skipComment(pos)
                guard let c2 = ch(pos) else { break }
                if c2 != "\n" { throw err(pos, "Expected newline or end of document after a statement") }
                pos += 1
            }
            return data.dict.value
        }

        func createDictRule(_ start: Int, _ data: NestedDict, _ flags: Flags) throws -> (Int, Key) {
            var pos = start + 1
            pos = skipChars(pos, STTomllib.ws)
            let key: Key
            (pos, key) = try parseKey(pos)
            if flags.isSet(key, Flags.explicitNest) || flags.isSet(key, Flags.frozen) {
                throw err(pos, "Cannot declare \(STTomllib.keyRepr(key)) twice")
            }
            flags.set(key, Flags.explicitNest, recursive: false)
            do { _ = try data.getOrCreateNest(key) } catch { throw err(pos, "Cannot overwrite a value") }
            if !startsWith("]", pos) { throw err(pos, "Expected ']' at the end of a table declaration") }
            return (pos + 1, key)
        }

        func createListRule(_ start: Int, _ data: NestedDict, _ flags: Flags) throws -> (Int, Key) {
            var pos = start + 2
            pos = skipChars(pos, STTomllib.ws)
            let key: Key
            (pos, key) = try parseKey(pos)
            if flags.isSet(key, Flags.frozen) {
                throw err(pos, "Cannot mutate immutable namespace \(STTomllib.keyRepr(key))")
            }
            flags.unsetAll(key)
            flags.set(key, Flags.explicitNest, recursive: false)
            do { try data.appendNestToList(key) } catch { throw err(pos, "Cannot overwrite a value") }
            if !startsWith("]]", pos) { throw err(pos, "Expected ']]' at the end of an array declaration") }
            return (pos + 2, key)
        }

        func keyValueRule(_ start: Int, _ data: NestedDict, _ flags: Flags, _ header: Key) throws -> Int {
            let (pos, key, value) = try parseKeyValuePair(start)
            let keyParent = Array(key.dropLast()), keyStem = key.last!
            let absKeyParent = header + keyParent
            for i in stride(from: 1, to: key.count, by: 1) {
                let contKey = header + Array(key[0..<i])
                if flags.isSet(contKey, Flags.explicitNest) {
                    throw err(pos, "Cannot redefine namespace \(STTomllib.keyRepr(contKey))")
                }
                flags.addPending(contKey, Flags.explicitNest)
            }
            if flags.isSet(absKeyParent, Flags.frozen) {
                throw err(pos, "Cannot mutate immutable namespace \(STTomllib.keyRepr(absKeyParent))")
            }
            let nest: TTable
            do { nest = try data.getOrCreateNest(absKeyParent) } catch { throw err(pos, "Cannot overwrite a value") }
            if nest.has(keyStem) { throw err(pos, "Cannot overwrite a value") }
            switch value {
            case .table, .list: flags.set(header + key, Flags.frozen, recursive: true)
            default: break
            }
            nest.put(keyStem, value)
            return pos
        }

        func parseKeyValuePair(_ start: Int) throws -> (Int, Key, TNode) {
            let (afterKey, key) = try parseKey(start)
            var pos = afterKey
            if ch(pos) != "=" { throw err(pos, "Expected '=' after a key in a key/value pair") }
            pos += 1
            pos = skipChars(pos, STTomllib.ws)
            let value: TNode
            (pos, value) = try parseValue(pos)
            return (pos, key, value)
        }

        func parseKey(_ start: Int) throws -> (Int, Key) {
            var (pos, part) = try parseKeyPart(start)
            var key: Key = [part]
            pos = skipChars(pos, STTomllib.ws)
            while true {
                if ch(pos) != "." { return (pos, key) }
                pos += 1
                pos = skipChars(pos, STTomllib.ws)
                (pos, part) = try parseKeyPart(pos)
                key.append(part)
                if key.count > STTomllib.maxKeyParts {
                    throw TOMLDecodeError(description: "TOML key has more than the allowed \(STTomllib.maxKeyParts) parts")
                }
                pos = skipChars(pos, STTomllib.ws)
            }
        }

        func parseKeyPart(_ pos: Int) throws -> (Int, String) {
            let c = ch(pos)
            if let c, STTomllib.bareKey.contains(c) {
                let end = skipChars(pos, STTomllib.bareKey)
                return (end, sub(pos, end))
            }
            if c == "'" { return try parseLiteralStr(pos) }
            if c == "\"" { return try parseBasicStr(pos + 1, multiline: false) }
            throw err(pos, "Invalid initial character for a key part")
        }

        func parseArray(_ start: Int) throws -> (Int, TNode) {
            var pos = start + 1
            let array = TList()
            pos = try skipCommentsAndArrayWS(pos)
            if startsWith("]", pos) { return (pos + 1, .list(array)) }
            while true {
                let val: TNode
                (pos, val) = try parseValue(pos)
                array.items.append(val)
                pos = try skipCommentsAndArrayWS(pos)
                let c = ch(pos)
                if c == "]" { return (pos + 1, .list(array)) }
                if c != "," { throw err(pos, "Unclosed array") }
                pos += 1
                pos = try skipCommentsAndArrayWS(pos)
                if startsWith("]", pos) { return (pos + 1, .list(array)) }
            }
        }

        func parseInlineTable(_ start: Int) throws -> (Int, TNode) {
            var pos = start + 1
            let nested = NestedDict()
            let flags = Flags()
            pos = skipChars(pos, STTomllib.ws)
            if startsWith("}", pos) { return (pos + 1, .table(nested.dict)) }
            while true {
                let key: Key, value: TNode
                (pos, key, value) = try parseKeyValuePair(pos)
                let keyParent = Array(key.dropLast()), keyStem = key.last!
                if flags.isSet(key, Flags.frozen) {
                    throw err(pos, "Cannot mutate immutable namespace \(STTomllib.keyRepr(key))")
                }
                let nest: TTable
                do { nest = try nested.getOrCreateNest(keyParent, accessLists: false) } catch {
                    throw err(pos, "Cannot overwrite a value")
                }
                if nest.has(keyStem) { throw err(pos, "Duplicate inline table key \(STPy.repr(keyStem))") }
                nest.put(keyStem, value)
                pos = skipChars(pos, STTomllib.ws)
                let c = ch(pos)
                if c == "}" { return (pos + 1, .table(nested.dict)) }
                if c != "," { throw err(pos, "Unclosed inline table") }
                switch value {
                case .table, .list: flags.set(key, Flags.frozen, recursive: true)
                default: break
                }
                pos += 1
                pos = skipChars(pos, STTomllib.ws)
            }
        }

        func parseBasicStrEscape(_ start: Int, multiline: Bool) throws -> (Int, String) {
            let escapeId = sub(start, start + 2)
            var pos = start + 2
            if multiline && (escapeId == "\\ " || escapeId == "\\\t" || escapeId == "\\\n") {
                if escapeId != "\\\n" {
                    pos = skipChars(pos, STTomllib.ws)
                    guard let c = ch(pos) else { return (pos, "") }
                    if c != "\n" { throw err(pos, "Unescaped '\\' in a string") }
                    pos += 1
                }
                pos = skipChars(pos, STTomllib.wsAndNewline)
                return (pos, "")
            }
            if escapeId == "\\u" { return try parseHexChar(pos, 4) }
            if escapeId == "\\U" { return try parseHexChar(pos, 8) }
            guard let r = STTomllib.escapes[escapeId] else { throw err(pos, "Unescaped '\\' in a string") }
            return (pos, r)
        }

        func parseHexChar(_ pos: Int, _ hexLen: Int) throws -> (Int, String) {
            let hex = sub(pos, pos + hexLen)
            if STPy.len(hex) != hexLen || !hex.unicodeScalars.allSatisfy({ STTomllib.hexDigits.contains($0) }) {
                throw err(pos, "Invalid hex value")
            }
            let end = pos + hexLen
            let v = UInt32(hex, radix: 16)!
            guard (0...55295).contains(v) || (57344...1_114_111).contains(v), let s = Unicode.Scalar(v) else {
                throw err(end, "Escaped character is not a Unicode scalar value")
            }
            return (end, String(s))
        }

        func parseLiteralStr(_ start: Int) throws -> (Int, String) {
            let pos = start + 1
            let end = try skipUntil(pos, "'", errorOn: STTomllib.illegalLiteralStr, errorOnEOF: true)
            return (end + 1, sub(pos, end))
        }

        func parseMultilineStr(_ start: Int, literal: Bool) throws -> (Int, String) {
            var pos = start + 3
            if startsWith("\n", pos) { pos += 1 }
            let delim: String
            var result: String
            if literal {
                delim = "'"
                let end = try skipUntil(pos, "'''", errorOn: STTomllib.illegalMultilineLiteralStr, errorOnEOF: true)
                result = sub(pos, end)
                pos = end + 3
            } else {
                delim = "\""
                (pos, result) = try parseBasicStr(pos, multiline: true)
            }
            if !startsWith(delim, pos) { return (pos, result) }
            pos += 1
            if !startsWith(delim, pos) { return (pos, result + delim) }
            pos += 1
            return (pos, result + delim + delim)
        }

        func parseBasicStr(_ start: Int, multiline: Bool) throws -> (Int, String) {
            let errorOn = multiline ? STTomllib.illegalMultilineBasicStr : STTomllib.illegalBasicStr
            var result = ""
            var pos = start
            var startPos = start
            while true {
                guard let c = ch(pos) else { throw err(pos, "Unterminated string") }
                if c == "\"" {
                    if !multiline { return (pos + 1, result + sub(startPos, pos)) }
                    if startsWith("\"\"\"", pos) { return (pos + 3, result + sub(startPos, pos)) }
                    pos += 1
                    continue
                }
                if c == "\\" {
                    result += sub(startPos, pos)
                    let parsed: String
                    (pos, parsed) = try parseBasicStrEscape(pos, multiline: multiline)
                    result += parsed
                    startPos = pos
                    continue
                }
                if errorOn.contains(c) { throw err(pos, "Illegal character \(STPy.repr(String(c)))") }
                pos += 1
            }
        }

        func parseValue(_ pos: Int) throws -> (Int, TNode) {
            let c = ch(pos)
            if c == "\"" {
                if startsWith("\"\"\"", pos) {
                    let (p, s) = try parseMultilineStr(pos, literal: false)
                    return (p, .scalar(.string(s)))
                }
                let (p, s) = try parseBasicStr(pos + 1, multiline: false)
                return (p, .scalar(.string(s)))
            }
            if c == "'" {
                if startsWith("'''", pos) {
                    let (p, s) = try parseMultilineStr(pos, literal: true)
                    return (p, .scalar(.string(s)))
                }
                let (p, s) = try parseLiteralStr(pos)
                return (p, .scalar(.string(s)))
            }
            if c == "t", startsWith("true", pos) { return (pos + 4, .scalar(.bool(true))) }
            if c == "f", startsWith("false", pos) { return (pos + 5, .scalar(.bool(false))) }
            if c == "[" { return try parseArray(pos) }
            if c == "{" { return try parseInlineTable(pos) }
            if let m = matchDatetime(pos) {
                guard let v = m.value else { throw err(pos, "Invalid date or datetime") }
                return (m.end, .scalar(v))
            }
            if let m = matchLocalTime(pos) { return (m.end, .scalar(m.value)) }
            if let m = matchNumber(pos) { return (m.end, .scalar(m.value)) }
            let three = sub(pos, pos + 3)
            if three == "inf" || three == "nan" { return (pos + 3, .scalar(.float(STPy.float(three)!))) }
            let four = sub(pos, pos + 4)
            if ["-inf", "+inf", "-nan", "+nan"].contains(four) { return (pos + 4, .scalar(.float(STPy.float(four)!))) }
            throw err(pos, "Invalid value")
        }

        // MARK: _re.py

        func isDigit(_ p: Int) -> Bool { if let c = ch(p) { return c.value >= 0x30 && c.value <= 0x39 }; return false }
        func digits(_ p: Int, _ count: Int) -> Int? {
            guard p + count <= n else { return nil }
            var v = 0
            for k in p..<(p + count) {
                guard isDigit(k) else { return nil }
                v = v * 10 + Int(src[k].value - 0x30)
            }
            return v
        }

        /// TIME: ([01][0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9])(?:\.([0-9]{1,6})[0-9]*)?
        func matchTime(_ p: Int) -> (end: Int, h: Int, m: Int, s: Int, micros: Int)? {
            guard let h = digits(p, 2), h <= 23, ch(p + 2) == ":", let m = digits(p + 3, 2), m <= 59, ch(p + 5) == ":",
                  let s = digits(p + 6, 2), s <= 59 else { return nil }
            var end = p + 8
            var micros = 0
            if ch(end) == ".", isDigit(end + 1) {
                var k = end + 1
                var frac = ""
                while isDigit(k) {
                    if frac.count < 6 { frac.unicodeScalars.append(src[k]) }
                    k += 1
                }
                micros = Int(frac.padding(toLength: 6, withPad: "0", startingAt: 0))!
                end = k
            }
            return (end, h, m, s, micros)
        }

        /// RE_DATETIME, then match_to_datetime (value nil: the date is not a real one).
        func matchDatetime(_ p: Int) -> (end: Int, value: STTomlValue?)? {
            guard let year = digits(p, 4), ch(p + 4) == "-", let month = digits(p + 5, 2), (1...12).contains(month),
                  ch(p + 7) == "-", let day = digits(p + 8, 2), (1...31).contains(day) else { return nil }
            var end = p + 10
            var time: (end: Int, h: Int, m: Int, s: Int, micros: Int)? = nil
            var tz: String? = nil  // repr of the tzinfo
            let tzValid = true
            if let sep = ch(end), sep == "T" || sep == "t" || sep == " ", let t = matchTime(end + 1) {
                time = t
                end = t.end
                if let z = ch(end), z == "Z" || z == "z" {
                    tz = "datetime.timezone.utc"
                    end += 1
                } else if let sign = ch(end), sign == "+" || sign == "-", let oh = digits(end + 1, 2), oh <= 23,
                          ch(end + 3) == ":", let om = digits(end + 4, 2), om <= 59
                {
                    let secs = (sign == "+" ? 1 : -1) * (oh * 3600 + om * 60)
                    tz = secs == 0 ? "datetime.timezone.utc" : "datetime.timezone(\(STTomllib.timedeltaRepr(secs)))"
                    end += 6
                }
            }
            let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            let mdays = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
            guard year >= 1, day <= mdays, tzValid else { return (end, nil) }
            guard let t = time else { return (end, .datetime("datetime.date(\(year), \(month), \(day))")) }
            var r = "datetime.datetime(\(year), \(month), \(day), \(t.h), \(t.m)"
            if t.micros != 0 { r += ", \(t.s), \(t.micros)" } else if t.s != 0 { r += ", \(t.s)" }
            if let tz { r += ", tzinfo=\(tz)" }
            return (end, .datetime(r + ")"))
        }

        func matchLocalTime(_ p: Int) -> (end: Int, value: STTomlValue)? {
            guard let t = matchTime(p) else { return nil }
            var r = "datetime.time(\(t.h), \(t.m)"
            if t.micros != 0 { r += ", \(t.s), \(t.micros)" } else if t.s != 0 { r += ", \(t.s)" }
            return (t.end, .datetime(r + ")"))
        }

        /// RE_NUMBER, then match_to_number.
        func matchNumber(_ p: Int) -> (end: Int, value: STTomlValue)? {
            func run(_ k: Int, _ ok: (Unicode.Scalar) -> Bool) -> Int {
                // [d](?:_?[d])*: k is at a digit already checked
                var e = k + 1
                while true {
                    if let c = ch(e), ok(c) { e += 1; continue }
                    if ch(e) == "_", let c = ch(e + 1), ok(c) { e += 2; continue }
                    return e
                }
            }
            let dec: (Unicode.Scalar) -> Bool = { $0.value >= 0x30 && $0.value <= 0x39 }
            if ch(p) == "0", let x = ch(p + 1) {
                let kinds: [(Unicode.Scalar, (Unicode.Scalar) -> Bool, Int)] = [
                    ("x", { STTomllib.hexDigits.contains($0) }, 16),
                    ("b", { $0 == "0" || $0 == "1" }, 2),
                    ("o", { $0.value >= 0x30 && $0.value <= 0x37 }, 8),
                ]
                for (letter, ok, base) in kinds where x == letter {
                    if let d = ch(p + 2), ok(d) {
                        let e = run(p + 2, ok)
                        return (e, STTomllib.intValue(sub(p + 2, e), base: base, negative: false))
                    }
                }
            }
            var k = p
            if ch(k) == "+" || ch(k) == "-" { k += 1 }
            guard let first = ch(k), dec(first) else { return nil }
            var e = first == "0" ? k + 1 : run(k, dec)
            let intEnd = e
            if ch(e) == ".", let d = ch(e + 1), dec(d) { e = run(e + 1, dec) }
            if let c = ch(e), c == "e" || c == "E" {
                var x = e + 1
                if ch(x) == "+" || ch(x) == "-" { x += 1 }
                if let d = ch(x), dec(d) { e = run(x, dec) }
            }
            let text = sub(p, e)
            if e != intEnd { return (e, .float(STPy.float(text) ?? .nan)) }
            return (e, STTomllib.intValue(sub(k, e), base: 10, negative: ch(p) == "-"))
        }
    }

    /// `int(text, base)` of digits (underscores allowed between them): an int, or its decimal text when it is too big.
    static func intValue(_ digits: String, base: Int, negative: Bool) -> STTomlValue {
        let clean = digits.unicodeScalars.filter { $0 != "_" }
        var v = 0
        var overflow = false
        for c in clean {
            let d = Int(String(c), radix: 16)!
            let (m, o1) = v.multipliedReportingOverflow(by: base)
            let (a, o2) = negative ? m.subtractingReportingOverflow(d) : m.addingReportingOverflow(d)
            if o1 || o2 { overflow = true; break }
            v = a
        }
        if !overflow { return .int(v) }
        // decimal text of a big number: repeated multiply-add on decimal digits
        var dec: [Int] = [0]  // little endian
        for c in clean {
            var carry = Int(String(c), radix: 16)!
            for i in 0..<dec.count {
                let x = dec[i] * base + carry
                dec[i] = x % 10
                carry = x / 10
            }
            while carry > 0 {
                dec.append(carry % 10)
                carry /= 10
            }
        }
        while dec.count > 1, dec.last == 0 { dec.removeLast() }
        return .bigInt((negative ? "-" : "") + dec.reversed().map(String.init).joined())
    }

    /// `repr(datetime.timedelta(seconds=s))`
    static func timedeltaRepr(_ seconds: Int) -> String {
        let days = Int((Double(seconds) / 86400).rounded(.down))
        let secs = seconds - days * 86400
        var parts: [String] = []
        if days != 0 { parts.append("days=\(days)") }
        if secs != 0 { parts.append("seconds=\(secs)") }
        return "datetime.timedelta(" + (parts.isEmpty ? "0" : parts.joined(separator: ", ")) + ")"
    }
}
