// Audio/LocalSpeech.swift held to the fixture audio_local_speech.json (recorded from the Python's
// audio/local_speech.py by docs/starling-port/recorders/audio_local_speech.py), plus test_local_speech.py's install
// tests and test_canary_language.py, with a fake engine and fake downloads.

import Foundation
import XCTest
@testable import StarlingBrain

final class AudioLocalSpeechTests: XCTestCase {
    typealias S = AudioSupport
    typealias L = STAudioLocalSpeech

    static func sha(_ b: [UInt8]) -> String {
        var d = SHA256Digest()
        d.update(b)
        return d.hex()
    }

    func testCatalogSha256AndLanguageMatchPython() throws {
        let f = try S.load("audio_local_speech")
        let ours: [STPyJSON] = L.models.map { spec, m in
            .array([.string(spec), .string(m.folder), .string(m.repo), .string(m.revision),
                    .array(m.files.map { .array([.string($0.0), .string($0.1), .int(Int($0.2)), .string($0.3)]) }),
                    .string(m.kind), .string(m.variant), .array(m.languages.map { .string($0) })])
        }
        XCTAssertEqual(STPyJSON.array(ours), f["models"]!)
        for c in f["sha256"]!.array! {
            let b = S.b64(c.array![0].string!)
            XCTAssertEqual(Self.sha(b), c.array![1].string!)
            var d = SHA256Digest()
            var i = 0
            while i < b.count {
                d.update(Array(b[i..<min(b.count, i + 7)]))
                i += 7
            }
            XCTAssertEqual(d.hex(), c.array![1].string!)
        }
        for c in f["languages"]!.array! {
            let a = c.array!
            XCTAssertEqual(L.language(a[0].array!.map { $0.string! }, wanted: a[1].array!.map { $0.string! }), a[2].string!)
        }
        XCTAssertEqual(L.rate, f["RATE"]!.int!)
        XCTAssertEqual(L.defaultSpec, f["DEFAULT"]!.string!)
    }

    struct HTTPStatusError: STPyError {
        var pyTypeName: String { "HTTPStatusError" }
        var pyMessage: String { "404" }
    }

    /// test_local_speech.py's `web()`.
    final class Web: ModelFetcher, @unchecked Sendable {
        let data: [String: [UInt8]]
        let lock = NSLock()
        var seen: [String] = []
        init(_ data: [String: [UInt8]]) { self.data = data }
        func get(_ url: String) throws -> AnyIterator<[UInt8]> {
            lock.withLock { seen.append(url) }
            guard let d = data[String(url.split(separator: "/").last!)] else { throw HTTPStatusError() }
            var chunks = stride(from: 0, to: d.count, by: 1000).map { Array(d[$0..<min(d.count, $0 + 1000)]) }.makeIterator()
            return AnyIterator { chunks.next() }
        }
    }

    static func tiny() -> (LocalModel, [String: [UInt8]]) {
        let data = ["a.onnx": [UInt8](repeating: 0x61, count: 5000), "vocab.txt": [UInt8](repeating: 0x62, count: 10)]
        let m = LocalModel(folder: "tiny", repo: "org/tiny", revision: "abc123",
                           files: [("a.onnx", "onnx/a.onnx", 5000, sha(data["a.onnx"]!)),
                                   ("vocab.txt", "vocab.txt", 10, sha(data["vocab.txt"]!))], kind: "whisper", variant: "int8")
        return (m, data)
    }

    static func installedIn(_ m: LocalModel, _ folder: URL) -> Bool {
        m.files.allSatisfy { L.size(folder.appendingPathComponent($0.0)) == $0.2 }
    }

    static func partsLeft(_ folder: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".part") }.count
    }

    func testInstallDownloadsAPinnedRevisionAndReportsProgress() throws {
        let (m, data) = Self.tiny()
        let folder = try FoundationsFixtures.tempDir().appendingPathComponent("tiny")
        let web = Web(data)
        var steps: [Double] = []
        XCTAssertFalse(Self.installedIn(m, folder))
        let got = try L.installModel(m, folder: folder, progress: { steps.append($0) }, copies: [], fetcher: web)
        XCTAssertTrue(Self.installedIn(m, got))
        XCTAssertEqual([UInt8](try Data(contentsOf: got.appendingPathComponent("a.onnx"))), data["a.onnx"]!)
        XCTAssertTrue(web.seen.allSatisfy { $0.hasPrefix("https://huggingface.co/org/tiny/resolve/abc123/") })
        XCTAssertEqual(steps, steps.sorted())
        XCTAssertEqual(steps.last, 1.0)
    }

    func testOverlappingSpeechInstallsKeepEachDownloadIntact() throws {
        let (m, data) = Self.tiny()
        let folder = try FoundationsFixtures.tempDir().appendingPathComponent("tiny")
        var second: URL?
        let first = try L.installModel(m, folder: folder, progress: { _ in
            if second == nil {
                // Pause the first write while the other installer completes.
                second = try? L.installModel(m, folder: folder, copies: [], fetcher: Web(data))
            }
        }, copies: [], fetcher: Web(data))
        XCTAssertEqual(first, second)
        for (n, d) in data { XCTAssertEqual([UInt8](try Data(contentsOf: first.appendingPathComponent(n))), d) }
        XCTAssertEqual(Self.partsLeft(first), 0)
    }

    func testAWrongOrFailedDownloadNeverLooksInstalled() throws {
        let (m, data) = Self.tiny()
        let folder = try FoundationsFixtures.tempDir().appendingPathComponent("tiny")
        var bad = data
        bad["a.onnx"] = [UInt8](repeating: 0x78, count: 5000)
        XCTAssertThrowsError(try L.installModel(m, folder: folder, copies: [], fetcher: Web(bad))) {
            XCTAssertTrue("\($0)".contains("not the expected"), "\($0)")
        }
        XCTAssertThrowsError(try L.installModel(m, folder: folder, copies: [], fetcher: Web(["a.onnx": data["a.onnx"]!]))) {
            XCTAssertTrue("\($0)".contains("Download failed (HTTPStatusError)"), "\($0)")
        }
        XCTAssertFalse(Self.installedIn(m, folder))
        XCTAssertEqual(Self.partsLeft(folder), 0)
    }

    func testInstallReusesAVerifiedCopy() throws {
        let (m, data) = Self.tiny()
        let d = try FoundationsFixtures.tempDir()
        let other = d.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other.appendingPathComponent("tiny/onnx"), withIntermediateDirectories: true)
        try Data(data["a.onnx"]!).write(to: other.appendingPathComponent("tiny/onnx/a.onnx"))
        try Data(repeating: 0x7A, count: 10).write(to: other.appendingPathComponent("tiny/vocab.txt")) // wrong content
        let web = Web(data)
        let folder = try L.installModel(m, folder: d.appendingPathComponent("models/tiny"), copies: [other], fetcher: web)
        XCTAssertTrue(Self.installedIn(m, folder))
        XCTAssertEqual(web.seen.map { String($0.split(separator: "/").last!) }, ["vocab.txt"])
    }

    func testTheCatalogIsPinnedAndEachSpecMakesARecognizer() throws {
        for (spec, m) in L.models {
            XCTAssertTrue(m.revision.count == 40 && m.files.allSatisfy { $0.3.count == 64 && $0.2 > 0 })
            XCTAssertEqual(try STAudioSTT.makeSTT(spec, Config()).name, spec)
        }
        XCTAssertEqual(Set(L.models.map(\.1.folder)).count, L.models.count)
    }

    /// onnx-asr stand-in: records each load and the language each utterance was told.
    final class Runtime: LocalSpeechEngine, @unchecked Sendable {
        let lock = NSLock()
        var loads = 0
        var languages: [String?] = []
        final class Loaded: LoadedModel {
            let spec: String
            let rt: Runtime
            init(_ spec: String, _ rt: Runtime) {
                self.spec = spec
                self.rt = rt
            }
            func transcribe(_ pcm: [UInt8], _ rate: Int, language: String?) throws -> String {
                rt.lock.withLock { rt.languages.append(language) }
                return " test "
            }
        }
        func load(_ spec: String, folder: URL) throws -> LoadedModel {
            lock.withLock { loads += 1 }
            return Loaded(spec, self)
        }
    }

    /// Every model "installed" (sparse files of the right sizes) and a fake runtime; the user's language is English.
    static func runtime() throws -> Runtime {
        let root = try FoundationsFixtures.tempDir()
        for (_, m) in L.models {
            let folder = root.appendingPathComponent(m.folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (n, _, size, _) in m.files {
                let p = folder.appendingPathComponent(n).path
                _ = FileManager.default.createFile(atPath: p, contents: nil)
                let h = FileHandle(forWritingAtPath: p)!
                try h.truncate(atOffset: size)
                try h.close()
            }
        }
        L.modelsRootOverride = root
        L.preferredLanguages = ["en"]
        L.unload()
        let rt = Runtime()
        L.engine = rt
        return rt
    }

    static let canary = "canary:180m-flash"

    static func recognize(_ spec: String, _ code: String) async throws -> String {
        let cfg = Config()
        cfg.sttLanguage = code
        return try await STAudioSTT.makeSTT(spec, cfg).transcribe([UInt8](repeating: 0, count: 6400), L.rate)
    }

    func testCanaryLanguageChoices() async throws {
        // test_canary_uses_supported_language_or_system_default (STARLING_SPEECH_LANGUAGE unset: the preferred "en")
        for (code, expected) in [("fr-FR", "fr"), ("ES", "es"), ("de_DE", "de"), ("auto", "en"), ("ja", "en")] {
            let rt = try Self.runtime()
            let text = try await Self.recognize(Self.canary, code)
            XCTAssertEqual(text, "test")
            XCTAssertEqual(rt.languages.last!, expected, code)
        }
        // test_preloaded_model_does_not_keep_another_requests_language
        let rt = try Self.runtime()
        _ = try L.run(Self.canary, nil)
        for code in ["fr", "es", "", "fr"] { _ = try await Self.recognize(Self.canary, code) }
        XCTAssertEqual(rt.loads, 1)
        XCTAssertEqual(rt.languages.map { $0! }, ["fr", "es", "en", "fr"])
        // test_auto_detecting_models_keep_their_own_language_detection
        for spec in ["parakeet:v3", "whisper:small", "whisper:turbo"] {
            let rt = try Self.runtime()
            _ = try await Self.recognize(spec, "fr")
            XCTAssertEqual(rt.languages, [nil], spec)
        }
        // Without a runtime: the user is told why.
        L.engine = nil
        L.unload()
        do {
            _ = try await STAudioSTT.makeSTT("parakeet:v3", Config()).transcribe([UInt8](repeating: 0, count: 6400), L.rate)
            XCTFail("no error")
        } catch {
            XCTAssertEqual("\(error)", L.noRuntime)
        }
        L.modelsRootOverride = nil
    }
}
