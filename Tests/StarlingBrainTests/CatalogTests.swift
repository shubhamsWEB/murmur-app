// Tests for Catalog.swift, the port of starling/catalog.py (Starling @ e369e3e, MIT): tests/test_catalog_cache_rows.py,
// test_catalog_tested_metadata.py and test_catalog_writes.py, with a fake transport (no network), and the parsers on
// odd entries as the Python reads them.

import Foundation
import XCTest
@testable import StarlingBrain
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class CatalogTests: XCTestCase {
    let model: STPyDict = ["id": "saved", "name": "Saved", "vision": true, "tools": true, "context": 4096]

    func saved(_ dir: URL, _ rows: STPyJSON) throws -> Config {
        let cfg = Config(dataDir: dir.path)
        let path = STCatalog.cachePath(cfg, "openrouter")
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data(STPy.jsonDumps(["fetched_at": 100, "models": rows]).utf8).write(to: URL(fileURLWithPath: path))
        return cfg
    }

    final class Calls: @unchecked Sendable {
        var n = 0
    }

    func answering(_ status: Int, _ body: STPyJSON, _ calls: Calls = Calls()) -> STCatalog.Transport {
        { _ in
            calls.n += 1
            return (status, Data(STPy.jsonDumps(body).utf8))
        }
    }

    func with(_ key: String, _ value: STPyJSON) -> STPyJSON {
        var m = model
        m[key] = value
        return .object(m)
    }

    func testBadCacheIsRefreshedAndRepaired() async throws {
        let bad: [STPyJSON] = [
            [:], [.object(model), with("id", ["bad"])], [with("id", "  ")], [with("name", nil)], [with("vision", "false")],
            [with("tools", "false")], [with("context", true)], [with("context", -1)],
        ]
        for rows in bad {
            let cfg = try saved(try FoundationsFixtures.tempDir(), rows)
            let calls = Calls()
            let t = answering(200, ["data": [["id": "fresh"]]], calls)
            let fresh = try await STCatalog.load("openrouter", cfg, now: { 101 }, transport: t)
            let again = try await STCatalog.load("openrouter", cfg, now: { 102 }, transport: t)
            XCTAssertEqual(fresh.source, "network")
            XCTAssertEqual(again.source, "cache")
            XCTAssertEqual(calls.n, 1)
            XCTAssertEqual(again.models.map(\.id), ["fresh"])
            XCTAssertTrue(again.filtered(vision: true, tools: true).isEmpty)
        }
    }

    func testBadCapabilityFlagsAreNotAnOfflineFallback() async throws {
        let cfg = try saved(try FoundationsFixtures.tempDir(), [with("vision", "false")])
        do {
            _ = try await STCatalog.load("openrouter", cfg, now: { 101 + STCatalog.ttlS }, transport: answering(503, nil))
            XCTFail("no cached copy")
        } catch let e as CatalogError {
            XCTAssertTrue(e.message.contains("no cached copy"), e.message)
            XCTAssertEqual(e.message, "could not fetch the openrouter catalog (HTTP 503 from openrouter.ai) and there is no cached copy")
        }
    }

    func testValidEmptyCatalogIsStillACacheHit() async throws {
        let cfg = try saved(try FoundationsFixtures.tempDir(), [])
        let calls = Calls()
        let hit = try await STCatalog.load("openrouter", cfg, now: { 101 }, transport: answering(500, nil, calls))
        XCTAssertEqual(hit.source, "cache")
        XCTAssertTrue(hit.models.isEmpty)
        XCTAssertEqual(calls.n, 0)
    }

    func testStaleCacheWhenTheNetworkFails() async throws {
        let cfg = try saved(try FoundationsFixtures.tempDir(), [.object(model)])
        let t: STCatalog.Transport = { _ in throw STCatalog.HTTPError("ConnectError") }
        let cat = try await STCatalog.load("openrouter", cfg, now: { 100 + STCatalog.ttlS }, transport: t)
        XCTAssertEqual(cat.source, "stale cache (network failed: ConnectError)")
        XCTAssertEqual(cat.models.map(\.id), ["saved"])
        XCTAssertEqual(cat.date, "1970-01-01 00:01 UTC")
        XCTAssertEqual(STPy.jsonDumps(.object(STCatalog.toJson(cat, cat.models))),
                       "{\"vendor\": \"openrouter\", \"fetched_at\": \"1970-01-01 00:01 UTC\", \"source\": \"stale cache (network failed: ConnectError)\", \"models\": [{\"id\": \"saved\", \"name\": \"Saved\", \"vision\": true, \"tools\": true, \"context\": 4096, \"tested\": false}]}")
    }

    func testTestedMetadataNeverCrashesCatalogOrMarksArbitraryValues() async throws {
        for metadata: STPyJSON in [["models": ["example/model"]], ["models": ["openrouter": ["example/model", 123]]]] {
            let dir = try FoundationsFixtures.tempDir()
            let tested = dir.path + "/tested.json"
            try Data(STPy.jsonDumps(metadata).utf8).write(to: URL(fileURLWithPath: tested))
            let result = try await STCatalog.load("openrouter", Config(dataDir: dir.path),
                                                  transport: answering(200, ["data": [["id": "example/model"], ["id": "123"]]]),
                                                  testedPath: tested)
            XCTAssertEqual(result.models.map(\.id), ["123", "example/model"])
            XCTAssertEqual(result.models.filter(\.tested).map(\.id), metadata["models"]?.object != nil ? ["example/model"] : [])
        }
        XCTAssertEqual(STCatalog.testedIds("openrouter"), [])
    }

    func testCacheIsWrittenAndReadBack() async throws {
        let dir = try FoundationsFixtures.tempDir()
        let cfg = Config(dataDir: dir.path)
        let body: STPyJSON = ["data": [
            ["id": "b/vision-tools", "name": "B", "architecture": ["input_modalities": ["text", "image"]],
             "supported_parameters": ["tools"], "context_length": "8192"],
            ["id": "a/text", "context_length": 1000.9],
            ["id": "c/image-out", "architecture": ["output_modalities": ["image"]]],
            ["id": "", "name": "no id"], ["id": "d/bad-context", "context_length": "8k"],
            ["id": "e/odd", "architecture": ["input_modalities": "image"], "supported_parameters": 5],
            ["id": 42, "name": nil], "not a dict",
        ]]
        let cat = try await STCatalog.load("openrouter", cfg, refresh: true, now: { 1000 }, transport: answering(200, body))
        XCTAssertEqual(cat.models.map(\.id), ["42", "a/text", "b/vision-tools"])
        XCTAssertEqual(cat.models.map(\.context), [0, 1000, 8192])
        XCTAssertEqual(cat.models.map(\.vision), [false, false, true])
        XCTAssertEqual(cat.filtered(vision: true, tools: true).map(\.id), ["b/vision-tools"])
        let text = try String(contentsOfFile: STCatalog.cachePath(cfg, "openrouter"), encoding: .utf8)
        XCTAssertEqual(text, "{\"fetched_at\": 1000.0, \"models\": [{\"id\": \"42\", \"name\": \"42\", \"vision\": false, \"tools\": false, \"context\": 0}, {\"id\": \"a/text\", \"name\": \"a/text\", \"vision\": false, \"tools\": false, \"context\": 1000}, {\"id\": \"b/vision-tools\", \"name\": \"B\", \"vision\": true, \"tools\": true, \"context\": 8192}]}")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path + "/catalog"), ["openrouter.json"])
    }

    func testVercelEntriesAndErrors() async throws {
        let models = try STCatalog.parse("vercel", ["data": [
            ["id": "v/one", "type": "language", "tags": ["vision", "tool-use"], "context_window": 128_000],
            ["id": "v/embed", "type": "embedding"],
            ["id": "v/two", "modalities": ["input": ["image"], "output": ["text"]], "supported_parameters": ["tools"]],
            ["id": "v/img", "modalities": ["output": ["image"]]],
        ]])
        XCTAssertEqual(models.map(\.id), ["v/one", "v/two"])
        XCTAssertTrue(models.allSatisfy { $0.drivesStarling() })
        XCTAssertThrowsError(try STCatalog.parse("openrouter", ["models": []])) {
            XCTAssertEqual("\($0)", "openrouter catalog: no model list in the answer")
        }
        // A non-dict architecture is an AttributeError in the Python: not skipped.
        XCTAssertThrowsError(try STCatalog.parse("openrouter", ["data": [["id": "x", "architecture": "text"]]]))
        XCTAssertThrowsError(try STCatalog.catalogUrl("openai", Config())) {
            XCTAssertEqual("\($0)", "no public catalog for 'openai'; pick one of: openrouter, vercel")
        }
        XCTAssertEqual(try STCatalog.catalogUrl("vercel", Config()), "https://ai-gateway.vercel.sh/v1/models")
        do {
            _ = try await STCatalog.fetch("https://openrouter.ai/api/v1/models", transport: { _ in (200, Data("nope".utf8)) })
            XCTFail("not JSON")
        } catch {
            XCTAssertEqual("\(error)", "catalog from openrouter.ai is not JSON")
        }
    }

    func testFetchSendsOnlyUserAgentAndAccept() async throws {
        final class Seen: @unchecked Sendable { var req: URLRequest? }
        let seen = Seen()
        _ = try await STCatalog.fetch("https://openrouter.ai/api/v1/models") { req in
            seen.req = req
            return (200, Data("{\"data\": []}".utf8))
        }
        XCTAssertEqual(seen.req?.value(forHTTPHeaderField: "user-agent"), "starling-catalog/1")
        XCTAssertEqual(seen.req?.value(forHTTPHeaderField: "accept"), "application/json")
        XCTAssertNil(seen.req?.value(forHTTPHeaderField: "authorization"))
        XCTAssertEqual(seen.req?.httpShouldHandleCookies, false)
    }
}
