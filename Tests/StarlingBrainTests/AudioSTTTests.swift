// Audio/STT.swift held to the fixture audio_stt.json (recorded from the Python's audio/stt.py by
// docs/starling-port/recorders/audio_stt.py): language codes, error texts, pcm_to_wav, loopback_url, FakeSTT, make_stt,
// probe_local, and every HTTP engine's request and reading of each response, over a fake transport.

import Foundation
import XCTest
@testable import StarlingBrain

/// Answers from a list, and records each request as the recorder describes it.
final class AudioFakeTransport: HTTPTransport, @unchecked Sendable {
    let lock = NSLock()
    var answers: [STPyJSON]
    var seen: [STPyJSON] = []
    var urls: [String] = []

    init(_ answers: [STPyJSON]) { self.answers = answers }

    static func find(_ h: [UInt8], _ n: [UInt8], from: Int = 0) -> Int? {
        guard h.count >= n.count else { return nil }
        var i = from
        while i + n.count <= h.count {
            if h[i] == n[0] && Array(h[i..<i + n.count]) == n { return i }
            i += 1
        }
        return nil
    }

    static func parts(_ body: [UInt8], _ ctype: String) -> STPyJSON? {
        guard let r = ctype.range(of: "boundary=") else { return nil }
        let sep = Array("--\(ctype[r.upperBound...])".utf8)
        var marks: [Int] = []
        var i = 0
        while let p = find(body, sep, from: i) {
            marks.append(p)
            i = p + sep.count
        }
        var out: [STPyJSON] = []
        for k in 0..<(marks.count - 1) {
            let raw = Array(body[(marks[k] + sep.count + 2)..<(marks[k + 1] - 2)])
            let split = find(raw, Array("\r\n\r\n".utf8))!
            let head = String(decoding: raw[..<split], as: UTF8.self)
            let value = Array(raw[(split + 4)...])
            let name = head.components(separatedBy: "name=\"")[1].components(separatedBy: "\"")[0]
            if head.contains("filename=\"") {
                let fn = head.components(separatedBy: "filename=\"")[1].components(separatedBy: "\"")[0]
                let ct = head.components(separatedBy: "Content-Type: ").dropFirst().first.map {
                    STPyJSON.string($0.trimmingCharacters(in: .whitespacesAndNewlines))
                } ?? .null
                out.append(.array([.string(name), .string(fn), ct, .int(value.count), .string(AudioSupport.fnv(value))]))
            } else {
                out.append(.array([.string(name), .string(String(decoding: value, as: UTF8.self))]))
            }
        }
        return .array(out)
    }

    static func describe(_ r: HTTPRequest) -> STPyJSON {
        var headers = STPyDict()
        for (k, v) in r.headers where ["authorization", "x-goog-api-key", "content-type"].contains(k.lowercased()) {
            headers[k.lowercased()] = .string(k.lowercased() == "content-type" ? String(v.split(separator: ";")[0]) : v)
        }
        var d = STPyDict([("method", .string(r.method)), ("url", .string(r.url)), ("headers", .object(headers))])
        let body = [UInt8](r.body)
        if let p = parts(body, r.header("content-type") ?? "") {
            d["parts"] = p
        } else if !body.isEmpty {
            var json = try! STPy.jsonLoads(String(decoding: body, as: UTF8.self))
            if case .object(var top) = json, case .array(var contents)? = top["contents"] {
                for (ci, c) in contents.enumerated() {
                    guard case .object(var co) = c, case .array(var ps)? = co["parts"] else { continue }
                    for (pi, part) in ps.enumerated() {
                        guard case .object(var po) = part, case .object(var inline)? = po["inline_data"],
                              let data = inline["data"]?.string else { continue }
                        let raw = AudioSupport.b64(data)
                        inline["data"] = .array([.int(raw.count), .string(AudioSupport.fnv(raw))])
                        po["inline_data"] = .object(inline)
                        ps[pi] = .object(po)
                    }
                    co["parts"] = .array(ps)
                    contents[ci] = .object(co)
                }
                top["contents"] = .array(contents)
                json = .object(top)
            }
            d["json"] = json
        }
        return .object(d)
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let answer: STPyJSON = lock.withLock {
            seen.append(Self.describe(request))
            urls.append(request.url)
            return answers.removeFirst()
        }
        if let kind = answer.string {
            let k: HTTPErrorKind = ["connect": .connectError, "read_timeout": .readTimeout,
                                    "connect_timeout": .connectTimeout][kind] ?? .remoteProtocolError
            throw HTTPError(k, "boom", url: request.url)
        }
        let a = answer.array!
        let body = Data(a[1].string!.utf8)
        var headers: [(String, String)] = []
        for (k, v) in a[2].object ?? STPyDict() { headers.append((k, v.string!)) }
        return HTTPResponse(statusCode: a[0].int!, headers: headers, url: request.url,
                            body: AsyncThrowingStream { c in c.yield(body); c.finish() })
    }
}

final class AudioSTTTests: XCTestCase {
    typealias S = AudioSupport
    typealias A = STAudioSTT

    static func canon(_ v: STPyJSON) -> String { STPy.jsonDumps(v, sortKeys: true) }

    static func errJSON(_ e: Error) -> STPyJSON {
        if let h = e as? HTTPError { return .object(STPyDict([("error", .array([.string(h.kind.rawValue), .string(h.message)]))])) }
        if let p = e as? STPyError { return .object(STPyDict([("error", .array([.string(p.pyTypeName), .string(p.pyMessage)]))])) }
        return .object(STPyDict([("error", .array([.string("?"), .string("\(e)")]))]))
    }

    func testHelpersMatchPython() throws {
        let f = try S.load("audio_stt")
        for l in f["languages"]!.array! {
            let a = l.array!
            switch Result(catching: { try (A.normalizeLanguage(a[0].string), A.languageName(a[0].string)) }) {
            case .success(let (code, name)):
                XCTAssertEqual(STPyJSON.string(code), a[1], "\(a[0])")
                XCTAssertEqual(STPyJSON.string(name), a[2])
            case .failure(let e): XCTAssertEqual(STPyJSON.string("\(e)"), a[3], "\(a[0])")
            }
        }
        for m in f["missing"]!.array! {
            let a = m.array!
            XCTAssertEqual(A.missingSTTKey(a[0].string!).message, a[1].string!)
            XCTAssertEqual(A.missingKeyVendorLabel(a[0].string!), a[2].string!)
        }
        for t in f["too_long"]!.array! {
            let a = t.array!
            XCTAssertEqual(A.audioTooLong(a[0].string!, a[1].number!, a[2].number!).message, a[3].string!)
        }
        for s in f["seconds"]!.array! {
            let a = s.array!
            XCTAssertEqual(A.pcmSeconds(a[0].int!, a[1].int!), a[2].number!)
        }
        for w in f["wavs"]!.array! {
            let a = w.array!
            let got: STPyJSON
            do {
                let b = try A.pcmToWav(S.b64(a[0].string!), a[1].int!)
                got = .object(STPyDict([("len", .int(b.count)), ("hash", .string(S.fnv(b)))]))
            } catch { got = Self.errJSON(error) }
            XCTAssertEqual(Self.canon(got), Self.canon(a[2]), "\(a[1])")
        }
        for u in f["loopback"]!.array! {
            let a = u.array!
            switch Result(catching: { try A.loopbackUrl(a[0].string!) }) {
            case .success(let u): XCTAssertEqual(STPyJSON.string(u), a[1], a[0].string!)
            case .failure(let e): XCTAssertEqual(STPyJSON.string((e as? STTFailure)?.message ?? "\(e)"), a[2], a[0].string!)
            }
        }
        XCTAssertEqual(A.localRate, f["LOCAL_RATE"]!.int!)
        XCTAssertEqual(A.localDefaultModel, f["LOCAL_DEFAULT_MODEL"]!.string!)
        XCTAssertEqual(GeminiTranscription.promptText, f["gemini_prompt"]!.string!)
        XCTAssertEqual(A.languages.map(\.0), f["LANGUAGES"]!.object!.map(\.0))
    }

    func testFakeSTTAndMakeSTTMatchPython() async throws {
        let f = try S.load("audio_stt")
        for c in f["fake"]!.array! {
            let a = c.array!
            let s = FakeSTT(a[0].string!)
            let out = try await s.transcribe([UInt8](repeating: 0, count: a[1].int!), a[2].int!)
            XCTAssertEqual(out, a[3].string!)
            XCTAssertEqual(s.calls, a[4].int!)
        }
        for m in f["make"]!.array! {
            let a = m.array!
            let (spec, lang) = (a[0].string!, a[1].string!)
            let cfg = Config(stt: spec)
            cfg.sttLanguage = lang
            var d = STPyDict()
            do {
                let e = try A.makeSTT(spec, cfg)
                d["name"] = .string(e.name)
                d["missing_key"] = .bool(A.missingKey(e))
                switch e {
                case let x as FakeSTT:
                    d["type"] = .string("FakeSTT")
                    d["text"] = .string(x.text)
                case let x as LocalWhisper:
                    d["type"] = .string("LocalWhisper")
                    for (k, v) in [("model", x.inner.model), ("base_url", x.inner.baseUrl), ("language", x.inner.language),
                                   ("vendor", x.inner.vendor)] { d[k] = .string(v) }
                    d["key_missing"] = .bool(false)
                case let x as OpenAITranscription:
                    d["type"] = .string("OpenAITranscription")
                    for (k, v) in [("model", x.model), ("base_url", x.baseUrl), ("language", x.language), ("vendor", x.vendor)] {
                        d[k] = .string(v)
                    }
                    d["key_missing"] = .bool(x.keyMissing)
                case let x as DeepSeekTranscription:
                    d["type"] = .string("DeepSeekTranscription")
                    d["base_url"] = .string(x.baseUrl)
                    d["key_missing"] = .bool(x.keyMissing)
                case let x as GeminiTranscription:
                    d["type"] = .string("GeminiTranscription")
                    for (k, v) in [("model", x.model), ("base_url", x.baseUrl), ("language", x.language)] { d[k] = .string(v) }
                    d["key_missing"] = .bool(x.keyMissing)
                case let x as LocalTranscription:
                    d["type"] = .string("LocalTranscription")
                    d["language_hint"] = .string(x.languageHint)
                default: XCTFail("type")
                }
                XCTAssertEqual(Self.canon(.object(d)), Self.canon(a[2]), spec)
            } catch {
                XCTAssertEqual(Self.canon(Self.errJSON(error)), Self.canon(a[2]), spec)
            }
        }
    }

    static func engine(_ kind: String, _ a: [STPyJSON], _ t: HTTPTransport) throws -> any STT {
        func s(_ i: Int) -> String { a[i].string ?? "" }
        switch kind {
        case "openai":
            let e = try OpenAITranscription(s(0), a[1].string, s(2), s(3), s(4))
            e.transport = t
            return e
        case "local":
            let e = try LocalWhisper(s(0), s(1), s(2))
            e.inner.transport = t
            return e
        case "deepseek":
            let e = DeepSeekTranscription(a[0].string, s(1))
            e.transport = t
            return e
        default:
            let e = try GeminiTranscription(s(0), a[1].string, s(2), s(3))
            e.transport = t
            return e
        }
    }

    func testEnginesMatchPython() async throws {
        let f = try S.load("audio_stt")
        let cases = f["engines"]!.array!
        XCTAssertGreaterThan(cases.count, 100)
        for c in cases {
            let a = c.array!
            let t = AudioFakeTransport([a[4]])
            let e = try Self.engine(a[0].string!, a[1].array!, t)
            let pcm = a[3].string.map(S.b64) ?? [UInt8](repeating: 0, count: 2 * 16000 * 121)
            var got: STPyDict
            do {
                got = STPyDict([("text", .string(try await e.transcribe(pcm, a[2].int!)))])
            } catch {
                got = Self.errJSON(error).object!
            }
            got["requests"] = .array(t.seen)
            let last = (e as? OpenAITranscription)?.lastRequest ?? (e as? LocalWhisper)?.inner.lastRequest
            if let last { got["last_request"] = .object(STPyDict(last.map { ($0.0, .string($0.1)) })) }
            XCTAssertEqual(Self.canon(.object(got)), Self.canon(a[5]), "\(a[0]) \(a[1]) \(a[4])")
        }
    }

    func testProbeLocalMatchesPython() async throws {
        let f = try S.load("audio_stt")
        for p in f["probes"]!.array! {
            let a = p.array!
            let t = AudioFakeTransport(a[1].array!)
            let out = await A.probeLocal(a[0].string!, transport: t)
            XCTAssertEqual(out, a[2].string!)
            XCTAssertEqual(t.urls, a[3].array!.map { $0.string! })
        }
    }
}
