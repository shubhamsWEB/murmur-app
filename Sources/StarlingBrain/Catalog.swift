// Port of starling/catalog.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): live model catalogs (OpenRouter, Vercel AI Gateway) filtered to models that
// can drive Starling: they take images and call tools.
//
// The catalog request is a plain GET of the public model list: no key, no cookie, no prompt, no screen. It goes to the
// same host as the provider (`config.baseUrl(vendor) + "/models"`), with a session of its own so no default header of
// the model clients can ride along. The result is cached in the profile folder (`data_dir/catalog/<vendor>.json`) with
// its fetch date for 24 hours; when the network fails, the cache is used whatever its age and its date is shown.
//
// `tested_models.json` (Starling's, next to catalog.py) lists the models that passed the Starling benchmark; its text is
// `STCatalog.testedModelsJSON` here, and a file of the same shape can be named instead (`testedPath`).

import Foundation
import StarlingCore
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// `catalog.CatalogError`
public struct CatalogError: Error, Equatable, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// `catalog.Model`
public struct Model: Equatable, Sendable {
    public var id: String
    public var name: String
    public var vision: Bool
    public var tools: Bool
    public var context: Int
    public var tested: Bool

    public init(id: String, name: String, vision: Bool, tools: Bool, context: Int = 0, tested: Bool = false) {
        self.id = id
        self.name = name
        self.vision = vision
        self.tools = tools
        self.context = context
        self.tested = tested
    }

    public func drivesStarling() -> Bool { vision && tools }

    /// `asdict(model)`
    public var dict: STPyDict {
        ["id": .string(id), "name": .string(name), "vision": .bool(vision), "tools": .bool(tools), "context": .int(context),
         "tested": .bool(tested)]
    }
}

/// `catalog.Catalog`
public final class Catalog: @unchecked Sendable {
    public var vendor: String
    public var models: [Model]
    /// epoch seconds
    public var fetchedAt: Double
    /// network, cache or stale cache, plus any fetch or write failure
    public var source: String

    public init(_ vendor: String, _ models: [Model], _ fetchedAt: Double, _ source: String) {
        self.vendor = vendor
        self.models = models
        self.fetchedAt = fetchedAt
        self.source = source
    }

    /// `date`: "2026-12-16 08:30 UTC"
    public var date: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        return f.string(from: Date(timeIntervalSince1970: fetchedAt))
    }

    /// `filtered(vision=, tools=)`
    public func filtered(vision: Bool = false, tools: Bool = false) -> [Model] {
        models.filter { ($0.vision || !vision) && ($0.tools || !tools) }
    }
}

/// Module-level names of starling/catalog.py.
public enum STCatalog {
    public static let catalogVendors = ["openrouter", "vercel"]
    public static let ttlS = 24.0 * 3600
    public static let timeout = 15.0
    public static let userAgent = "starling-catalog/1"
    /// a model list, not a download
    public static let maxBytes = 16 * 1024 * 1024

    /// Starling's tested_models.json (src/starling/tested_models.json @ e369e3e).
    public static let testedModelsJSON = """
        {
          "about": "Models that passed the Starling benchmark (item 395). starling models marks them 'tested with Starling'. Add an id only after it passes the benchmark.",
          "updated": "2026-12-15",
          "models": {
            "openrouter": [],
            "vercel": []
          }
        }
        """

    // MARK: parsing (Python's operators on JSON values, so odd entries are skipped or fail as they do there)

    /// What makes `parse` skip an entry (TypeError, ValueError) or fail (AttributeError).
    enum Skip: Error { case typeOrValue, attribute(String) }

    static func typeName(_ v: STPyJSON) -> String {
        switch v {
        case .null: return "NoneType"
        case .bool: return "bool"
        case .int: return "int"
        case .float: return "float"
        case .string: return "str"
        case .array: return "list"
        case .object: return "dict"
        }
    }

    /// `x.get(key, default)` on a value that must be a dict (AttributeError otherwise).
    static func get(_ v: STPyJSON, _ key: String, _ d: STPyJSON = .null) throws -> STPyJSON {
        guard let o = v.object else { throw Skip.attribute("'\(typeName(v))' object has no attribute 'get'") }
        return o[key] ?? d
    }

    /// `a or b`
    static func or(_ a: STPyJSON, _ b: STPyJSON) -> STPyJSON { a.truthy ? a : b }

    /// `needle in hay`
    static func contains(_ hay: STPyJSON, _ needle: String) throws -> Bool {
        switch hay {
        case .string(let s): return STPy.contains(s, needle)
        case .array(let a): return a.contains(.string(needle))
        case .object(let o): return o[needle] != nil
        default: throw Skip.typeOrValue
        }
    }

    /// `str(x)`
    static func str(_ v: STPyJSON) -> String {
        switch v {
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .int(let i): return String(i)
        case .float(let f): return STPy.repr(f)
        case .string(let s): return s
        default: return repr(v)
        }
    }

    static func repr(_ v: STPyJSON) -> String {
        switch v {
        case .string(let s): return STPy.repr(s)
        case .array(let a): return "[" + a.map(repr).joined(separator: ", ") + "]"
        case .object(let o): return "{" + o.items.map { STPy.repr($0.0) + ": " + repr($0.1) }.joined(separator: ", ") + "}"
        default: return str(v)
        }
    }

    /// `int(x)`
    static func int(_ v: STPyJSON) throws -> Int {
        switch v {
        case .bool(let b): return b ? 1 : 0
        case .int(let i): return i
        case .float(let f):
            guard f.isFinite else { throw Skip.typeOrValue }
            return Int(f.rounded(.towardZero))
        case .string(let s):
            guard let p = STPy.parseInt(s) else { throw Skip.typeOrValue }
            return p.value
        default: throw Skip.typeOrValue
        }
    }

    /// `_openrouter(entry)`
    static func openrouter(_ entry: STPyJSON) throws -> Model? {
        let arch = or(try get(entry, "architecture"), .object(STPyDict()))
        let inputs = or(try get(arch, "input_modalities"), .array([]))
        let outputs = or(try get(arch, "output_modalities"), .array([.string("text")]))
        if !(try contains(outputs, "text")) { return nil }
        let params = or(try get(entry, "supported_parameters"), .array([]))
        let id = entry["id"]!
        return Model(id: str(id), name: str(or(try get(entry, "name"), id)), vision: try contains(inputs, "image"),
                     tools: try contains(params, "tools"), context: try int(or(try get(entry, "context_length"), .int(0))))
    }

    /// `_vercel(entry)`
    static func vercel(_ entry: STPyJSON) throws -> Model? {
        if try get(entry, "type", .string("language")) != .string("language") { return nil }
        let tags = or(try get(entry, "tags"), .array([]))
        let mods = or(try get(entry, "modalities"), .object(STPyDict()))
        if !(try contains(or(try get(mods, "output"), .array([.string("text")])), "text")) { return nil }
        let id = entry["id"]!
        let name = str(or(try get(entry, "name"), id))
        let vision = try contains(tags, "vision") || (try contains(or(try get(mods, "input"), .array([])), "image"))
        let tools = try contains(tags, "tool-use")
            || (try contains(or(try get(entry, "supported_parameters"), .array([])), "tools"))
        return Model(id: str(id), name: name, vision: vision, tools: tools,
                     context: try int(or(try get(entry, "context_window"), .int(0))))
    }

    /// `parse(vendor, body)`: the models that output text, sorted by id. Entries the parser cannot read are skipped.
    public static func parse(_ vendor: String, _ body: STPyJSON) throws -> [Model] {
        guard let data = body.object?["data"]?.array else {
            throw CatalogError("\(vendor) catalog: no model list in the answer")
        }
        var out: [Model] = []
        for entry in data {
            guard entry.object != nil, let id = entry["id"], id.truthy else { continue }
            do {
                let model = vendor == "openrouter" ? try openrouter(entry) : try vercel(entry)
                if let model { out.append(model) }
            } catch Skip.typeOrValue {
                continue
            } catch Skip.attribute(let message) {
                throw STPyValueError(message)
            }
        }
        return out.enumerated().sorted {
            $0.element.id.unicodeScalars.lexicographicallyPrecedes($1.element.id.unicodeScalars)
                || ($0.element.id == $1.element.id && $0.offset < $1.offset)
        }.map(\.element)
    }

    // MARK: tested

    /// `tested_ids(vendor, path)`: the ids marked "tested with Starling" (Starling's list, or the file at `path`).
    public static func testedIds(_ vendor: String, _ path: String? = nil) -> Set<String> {
        let text: String
        if let path {
            guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let s = try? STConfig.decodeUTF8([UInt8](d)) else { return [] }
            text = s
        } else {
            text = testedModelsJSON
        }
        guard let data = try? STPy.jsonLoads(text), let ids = data.object?["models"]?.object?[vendor]?.array else {
            return []
        }
        return Set(ids.compactMap(\.string))
    }

    // MARK: fetch

    /// `catalog_url(vendor, cfg)`
    public static func catalogUrl(_ vendor: String, _ cfg: Config) throws -> String {
        if !catalogVendors.contains(vendor) {
            throw CatalogError("no public catalog for \(STPy.repr(vendor)); pick one of: \(catalogVendors.joined(separator: ", "))")
        }
        return try cfg.baseUrl(vendor) + "/models"
    }

    /// A network failure (Python's httpx.HTTPError), named as httpx names it ("ConnectError", "ReadTimeout").
    public struct HTTPError: Error, Equatable, CustomStringConvertible, Sendable {
        public var name: String
        public init(_ name: String) { self.name = name }
        public var description: String { name }
    }

    /// What answers a GET: the status and the body. Tests pass their own.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Int, Data)

    /// `fetch(url, transport)`: GET the public model list. Only user-agent and accept headers are sent: no key, no
    /// cookie, no proxy credentials, no redirect followed.
    public static func fetch(_ url: String, transport: Transport? = nil) async throws -> STPyJSON {
        guard let u = URL(string: url) else { throw HTTPError("InvalidURL") }
        var req = URLRequest(url: u, timeoutInterval: timeout)
        req.httpShouldHandleCookies = false
        req.setValue(userAgent, forHTTPHeaderField: "user-agent")
        req.setValue("application/json", forHTTPHeaderField: "accept")
        let host = (try? STPy.urlsplit(url))?.hostname ?? ""
        let (status, body) = try await (transport ?? defaultTransport)(req)
        if status >= 400 { throw CatalogError("HTTP \(status) from \(host)") }
        if body.count > maxBytes { throw CatalogError("catalog from \(host) is larger than \(maxBytes / (1 << 20)) MB") }
        guard let text = try? STConfig.decodeUTF8([UInt8](body)), let json = try? STPy.jsonLoads(text) else {
            throw CatalogError("catalog from \(host) is not JSON")
        }
        return json
    }

    /// A session of its own: no cookies, no cache, no proxy from the environment, no redirects.
    static let defaultTransport: Transport = { req in
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        let delegate = NoRedirects()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, resp) = try await session.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch let e as URLError {
            switch e.code {
            case .timedOut: throw HTTPError("ReadTimeout")
            case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed:
                throw HTTPError("ConnectError")
            default: throw HTTPError("TransportError")
            }
        }
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void)
        {
            completionHandler(nil)
        }
    }

    // MARK: cache

    /// `cache_path(cfg, vendor)`
    public static func cachePath(_ cfg: Config, _ vendor: String) -> String {
        STConfig.expandUser(cfg.dataDir) + "/catalog/\(vendor).json"
    }

    /// `_valid_cached_model(row)`: a string such as "false" would pass the capability filters by truthiness.
    static func validCachedModel(_ row: STPyJSON) -> Bool {
        guard let o = row.object, let id = o["id"]?.string, !STPy.strip(id).isEmpty, o["name"]?.string != nil,
              o["vision"]?.bool != nil, o["tools"]?.bool != nil, let ctx = o["context"]?.int, ctx >= 0 else { return false }
        return true
    }

    /// `_read_cache(path)`: (fetched_at, models), or nil when the file is missing or not a cache.
    static func readCache(_ path: String) -> (Double, [Model])? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)), let text = try? STConfig.decodeUTF8([UInt8](d)),
              let data = try? STPy.jsonLoads(text), let obj = data.object, let rows = obj["models"]?.array,
              rows.allSatisfy(validCachedModel) else { return nil }
        let models = rows.map {
            Model(id: $0["id"]!.string!, name: $0["name"]!.string!, vision: $0["vision"]!.bool!, tools: $0["tools"]!.bool!,
                  context: $0["context"]!.int!)
        }
        // float(data["fetched_at"])
        let fetched: Double
        switch obj["fetched_at"] {
        case .int(let i): fetched = Double(i)
        case .float(let f): fetched = f
        case .bool(let b): fetched = b ? 1 : 0
        case .string(let s):
            guard let f = STPy.float(s) else { return nil }
            fetched = f
        default: return nil
        }
        return (fetched, models)
    }

    /// `_write_cache(path, fetched_at, models)`: concurrent refreshes write separate temp files, then rename.
    static func writeCache(_ path: String, _ fetchedAt: Double, _ models: [Model]) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let rows: [STPyJSON] = models.map {
            var d = $0.dict
            d["tested"] = nil
            return .object(d)
        }
        let body = STPy.jsonDumps(.object(["fetched_at": .float(fetchedAt), "models": .array(rows)]))
        let tmp = dir + "/tmp\(UUID().uuidString.prefix(8).lowercased())"
        do {
            try Data(body.utf8).write(to: URL(fileURLWithPath: tmp))
            if rename(tmp, path) != 0 {
                let e = errno
                throw CatalogError("[Errno \(e)] \(String(cString: strerror(e)))")
            }
        } catch {
            unlink(tmp)
            throw error
        }
    }

    /// `load(vendor, cfg, refresh=, now=, transport=, tested_path=)`: the catalog for `vendor`: from the cache when under
    /// 24 h old (unless `refresh`), else from the network, else the stale cache with its date.
    public static func load(_ vendor: String, _ cfg: Config, refresh: Bool = false,
                            now: () -> Double = { Date().timeIntervalSince1970 }, transport: Transport? = nil,
                            testedPath: String? = nil) async throws -> Catalog
    {
        let url = try catalogUrl(vendor, cfg)
        let path = cachePath(cfg, vendor)
        let cached = readCache(path)
        let t = now()
        let cat: Catalog
        if let cached, !refresh, 0 <= t - cached.0, t - cached.0 < ttlS {
            cat = Catalog(vendor, cached.1, cached.0, "cache")
        } else {
            do {
                let models = try parse(vendor, try await fetch(url, transport: transport))
                cat = Catalog(vendor, models, t, "network")
                do {
                    try writeCache(path, t, models)
                } catch {
                    cat.source = "network (cache write failed)"
                }
            } catch let e as CatalogError {
                cat = try stale(vendor, cached, e.message)
            } catch let e as HTTPError {
                cat = try stale(vendor, cached, e.name)
            }
        }
        let tested = testedIds(vendor, testedPath)
        for i in cat.models.indices { cat.models[i].tested = tested.contains(cat.models[i].id) }
        return cat
    }

    static func stale(_ vendor: String, _ cached: (Double, [Model])?, _ reason: String) throws -> Catalog {
        guard let cached else {
            throw CatalogError("could not fetch the \(vendor) catalog (\(reason)) and there is no cached copy")
        }
        return Catalog(vendor, cached.1, cached.0, "stale cache (network failed: \(reason))")
    }

    /// `to_json(cat, models)`: the shape the app reads (`starling models --json`).
    public static func toJson(_ cat: Catalog, _ models: [Model]) -> STPyDict {
        ["vendor": .string(cat.vendor), "fetched_at": .string(cat.date), "source": .string(cat.source),
         "models": .array(models.map { .object($0.dict) })]
    }
}
