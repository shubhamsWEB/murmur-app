// Port of Starling's (MIT) decide/structured.py, jev.py, nemotron.py, openai_decisions.py, fake.py and the registry,
// held to the Python: the fixture decide_network.json is recorded from the Python by
// docs/starling-port/recorders/decide_network.py (the Rust port's tests/decide_network.rs reads it too). Every request
// a decider sends goes to a stub transport (nothing leaves the process) and is compared with the one the Python sent;
// every reply is read as the Python read it, to the same answers or the same exception. Then the Python tests about
// the deciders (test_decide_malformed.py, test_openai_adapters.py and test_nemotron_decider.py: their decider parts).

import Foundation
import XCTest
@testable import StarlingBrain

/// A transport answering every request with one scripted reply; every request kept.
final class DecideStub: HTTPTransport, @unchecked Sendable {
    let reply: PyValue
    private let lock = NSLock()
    private var requests: [HTTPRequest] = []

    init(_ reply: PyValue) { self.reply = reply }

    var seen: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    private func keep(_ r: HTTPRequest) {
        lock.lock()
        defer { lock.unlock() }
        requests.append(r)
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        keep(request)
        if case .str(let name)? = reply.dict?["raise"] {
            throw HTTPError(HTTPErrorKind(rawValue: name)!, "transport failed", url: request.url)
        }
        let d = reply.dict!
        let body = Data(base64Encoded: d["body_b64"]!.string!)!
        let headers = (d["headers"]?.dict?.items ?? []).map { ($0.0, $0.1.string!) }
        guard case .int(let status)? = d["status"] else { fatalError("status") }
        let stream = AsyncThrowingStream<Data, Error> { c in
            c.yield(body)
            c.finish()
        }
        return HTTPResponse(statusCode: status, headers: headers, url: request.url, body: stream)
    }

    static func install(_ status: Int, _ body: String) -> DecideStub {
        let stub = DecideStub(["status": .int(status), "headers": [:], "body_b64": .str(Data(body.utf8).base64EncodedString())])
        STProvidersHTTP.transport = stub
        return stub
    }
}

/// A provider that replies with scripted chunks (and can fail after them), keeping what it was asked.
final class DecideScript: Provider, @unchecked Sendable {
    let name = "script:model"
    let supportsImages = true
    let supportsAudioIn = false
    let chunks: [String]
    let fail: String?
    private let lock = NSLock()
    private var asked: ([Message], Int, Int)?

    init(_ chunks: [String], fail: String? = nil) {
        self.chunks = chunks
        self.fail = fail
    }

    var seen: ([Message], Int, Int)? {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    func stream(_ messages: [Message], images: [Frame], tools: [ToolSpec], maxTokens: Int)
        -> AsyncThrowingStream<StreamChunk, Error>
    {
        lock.lock()
        asked = (messages, images.count, maxTokens)
        lock.unlock()
        let (chunks, fail) = (self.chunks, self.fail)
        return AsyncThrowingStream { c in
            for x in chunks { c.yield(.text(x)) }
            if let fail { c.finish(throwing: ProviderError(fail)) } else { c.finish() }
        }
    }
}

final class DecideNetworkTests: XCTestCase {
    static var cached: PyValue?

    func fixture() throws -> PyValue {
        if let f = Self.cached { return f }
        let data = try Data(contentsOf: try DecideFixtures.directory().appendingPathComponent("decide_network.json"))
        let f = try STProvidersPyjson.loads(String(decoding: data, as: UTF8.self))
        Self.cached = f
        return f
    }

    override func tearDown() {
        STProvidersHTTP.transport = nil
        super.tearDown()
    }

    // MARK: - fixture helpers

    func get(_ v: PyValue?, _ key: String) -> PyValue { v?.dict?[key] ?? .none }

    func list(_ v: PyValue) -> [PyValue] { if case .list(let l) = v { return l }; return [] }

    func str(_ v: PyValue) -> String { v.string! }

    func int(_ v: PyValue) -> Int? { if case .int(let i) = v { return i }; return nil }

    func num(_ v: PyValue) -> Double? {
        switch v {
        case .int(let i): return Double(i)
        case .float(let f): return f
        default: return nil
        }
    }

    func question(_ v: PyValue) -> Question {
        Question(
            name: str(get(v, "name")), kind: str(get(v, "kind")), instructions: str(get(v, "instructions")),
            options: { if case .list(let o) = get(v, "options") { return o.map { $0.string! } }; return nil }(),
            levels: int(get(v, "levels")))
    }

    func questions(_ v: PyValue) throws -> [Question] {
        if case .str(let name) = v { return list(get(get(try fixture(), "question_sets"), name)).map(question) }
        return list(v).map(question)
    }

    func answer(_ v: PyValue) -> Answer {
        Answer(
            name: str(get(v, "name")), kind: str(get(v, "kind")), probability: num(get(v, "probability")),
            choice: get(v, "choice").string,
            probabilities: { if case .list(let p) = get(v, "probabilities") { return p.map { (list($0)[0].string!, num(list($0)[1])!) } }; return nil }(),
            score: num(get(v, "score")), latencyMs: 0, backend: str(get(v, "backend")), confidence: num(get(v, "confidence")))
    }

    func frames() throws -> [Frame] {
        list(get(try fixture(), "frames")).map { fr in
            Frame(Data(base64Encoded: str(get(fr, "jpeg_b64")))!, int(get(fr, "width"))!, int(get(fr, "height"))!,
                  num(get(fr, "t"))!)
        }
    }

    func label(_ v: PyValue) -> String { STPy.slice(STDecideStructured.dumps(v), 0, 300) }

    /// The recorded outcome against ours: the same answers (latency aside) or the same exception.
    func check(_ c: PyValue, _ run: () async throws -> [Answer], file: StaticString = #filePath, line: UInt = #line)
        async
    {
        let lbl = label(c)
        do {
            let got = try await run().map { a -> Answer in
                var a = a
                a.latencyMs = 0
                return a
            }
            guard case .list(let want) = get(c, "answers") else {
                return XCTFail("\(lbl): Python raised, the port answered \(got)", file: file, line: line)
            }
            XCTAssertEqual(got, want.map(answer), lbl, file: file, line: line)
        } catch {
            let e = STDecideStructured.pyError(error)
            let want = get(c, "error")
            guard case .dict = want else { return XCTFail("\(lbl): the port raised \(e)", file: file, line: line) }
            XCTAssertEqual(e.typeName, str(get(want, "type")), lbl, file: file, line: line)
            XCTAssertTrue(STPy.eq(e.message, str(get(want, "message"))), "\(lbl): \(e.message)", file: file, line: line)
            XCTAssertEqual(PyValue.bool(e.isMalformed), get(want, "malformed"), lbl, file: file, line: line)
            XCTAssertEqual(PyValue.bool(e.isValueError), get(want, "value_error"), lbl, file: file, line: line)
        }
    }

    func syncCheck(_ c: PyValue, _ run: () throws -> [Answer], file: StaticString = #filePath, line: UInt = #line) {
        let lbl = label(c)
        do {
            let got = try run().map { a -> Answer in
                var a = a
                a.latencyMs = 0
                return a
            }
            guard case .list(let want) = get(c, "answers") else {
                return XCTFail("\(lbl): Python raised, the port answered \(got)", file: file, line: line)
            }
            XCTAssertEqual(got, want.map(answer), lbl, file: file, line: line)
        } catch {
            let e = STDecideStructured.pyError(error)
            let want = get(c, "error")
            guard case .dict = want else { return XCTFail("\(lbl): the port raised \(e)", file: file, line: line) }
            XCTAssertEqual(e.typeName, str(get(want, "type")), lbl, file: file, line: line)
            XCTAssertTrue(STPy.eq(e.message, str(get(want, "message"))), "\(lbl): \(e.message)", file: file, line: line)
        }
    }

    // MARK: - validate, levels, number, answers, rows

    func testValidateAsInPython() throws {
        for c in list(get(try fixture(), "validate")) {
            let qs = try questions(get(c, "questions"))
            var got: String? = nil
            do { try STDecideStructured.validate(qs) } catch let e as DecideError { got = e.message }
            XCTAssertEqual(got, get(c, "error").string, label(c))
        }
    }

    func testLevelsAsInPython() throws {
        for c in list(get(try fixture(), "levels")) {
            let q = Question(name: "x", kind: "score", instructions: "?", levels: int(get(c, "levels")))
            XCTAssertEqual(STDecideStructured.levels(q), list(get(c, "labels")).map(str))
        }
    }

    func value(_ v: PyValue) -> PyValue {
        if case .dict(let d) = v {
            if case .str(let f)? = d["$float"] { return .float(f == "nan" ? .nan : f == "inf" ? .infinity : -.infinity) }
            if case .str(let i)? = d["$int"] { return .bigInt(i) }
        }
        return v
    }

    func testNumberAsInPython() throws {
        for c in list(get(try fixture(), "number")) {
            do {
                let x = try STDecideStructured.number(value(get(c, "value")), int(get(c, "max"))!)
                let want = num(get(c, "result"))
                XCTAssertNotNil(want, label(c))
                XCTAssertTrue(x == want! && x.sign == want!.sign, label(c))
            } catch let e as DecideError {
                XCTAssertEqual(e.message, get(c, "error").string, label(c))
            }
        }
    }

    func testAnswersAsInPython() throws {
        for c in list(get(try fixture(), "answers")) {
            let qs = try questions(get(c, "questions"))
            syncCheck(c) { try STDecideStructured.answers(qs, get(c, "rows"), "fixture", STDecideBase.perfCounter()) }
        }
    }

    func testRowsAsInPython() throws {
        for c in list(get(try fixture(), "rows")) {
            do {
                let rows = try STDecideStructured.rows(str(get(c, "raw")))
                XCTAssertEqual(rows.pyRepr, get(c, "rows").pyRepr, label(c))
            } catch let e as DecideError {
                XCTAssertEqual(e.message, get(c, "error").string, label(c))
            }
        }
    }

    func testSystemOneAsInPython() throws {
        let so = get(try fixture(), "systemone")
        for c in list(get(so, "questions")) {
            let qs = try questions(get(c, "questions"))
            XCTAssertEqual(PyValue.dict(STDecideJev.systemoneQuestions(qs)), get(c, "table"), label(c))
        }
        for c in list(get(so, "answers")) {
            let qs = try questions(get(c, "questions"))
            syncCheck(c) { try STDecideJev.systemoneAnswers(qs, get(c, "reply"), "fixture", STDecideBase.perfCounter()) }
        }
    }

    func testDecisionsQuestionsAsInPython() throws {
        for c in list(get(try fixture(), "decisions_questions")) {
            let qs = try questions(get(c, "questions"))
            XCTAssertEqual(PyValue.list(qs.map { .dict(STDecideOpenAIDecisions.question($0)) }), get(c, "items"), label(c))
        }
    }

    func testThePromptIsThePythons() throws {
        XCTAssertEqual(STDecideStructured.prompt, str(get(try fixture(), "prompt")))
    }

    // MARK: - StructuredDecider

    func state(_ v: PyValue) -> STPyJSON? {
        if case .none = v { return nil }
        return STProvidersPyjson.toPyJSON(v)
    }

    func testStructuredDeciderAsInPython() async throws {
        let images = try frames()
        for c in list(get(try fixture(), "structured")) {
            let script = DecideScript(list(get(c, "chunks")).map(str), fail: get(c, "fail").string)
            let decider = StructuredDecider(script)
            XCTAssertEqual(decider.name, "structured:script:model")
            let qs = try questions(get(c, "questions"))
            let n = int(get(c, "images"))!
            await check(c) {
                try await decider.decide(qs, text: self.str(self.get(c, "text")), images: Array(images[..<n]),
                                         state: self.state(self.get(c, "state")))
            }
            let seen = get(c, "seen")
            if let (messages, nImages, maxTokens) = script.seen {
                let want = list(get(seen, "messages")).map { (str(list($0)[0]), str(list($0)[1])) }
                XCTAssertEqual(messages.count, want.count, label(c))
                for (m, w) in zip(messages, want) {
                    XCTAssertEqual(m.role, w.0)
                    XCTAssertTrue(STPy.eq(m.content, w.1), "\(label(c)): \(STPy.repr(m.content)) != \(STPy.repr(w.1))")
                }
                XCTAssertEqual(nImages, int(get(seen, "images")))
                XCTAssertEqual(maxTokens, int(get(seen, "max_tokens")))
            } else {
                XCTAssertTrue(seen.dict?.isEmpty ?? true, label(c))
            }
        }
    }

    // MARK: - the HTTP deciders against a stub transport

    func httpDecider(_ name: String) -> Decider {
        switch name {
        case "jev": return JevDecider(apiKey: "test")
        case "jev-openrouter":
            return JevDecider("typesafe/jev-1.14", apiKey: "or-test", baseUrl: "https://openrouter.ai/api/v1/", openrouter: true)
        case "nemotron": return NemotronDecider()
        case "nemotron-custom": return NemotronDecider("my/model", baseUrl: "http://127.0.0.1:18004/v1//")
        case "openai": return OpenAIDecisions(apiKey: "test")
        case "jev-nokey":
            let d = JevDecider()
            d.environment = { [:] }
            return d
        case "jev-openrouter-nokey":
            let d = JevDecider(openrouter: true)
            d.environment = { [:] }
            return d
        case "openai-nokey":
            let d = OpenAIDecisions()
            d.environment = { [:] }
            return d
        default: fatalError(name)
        }
    }

    /// The request as the fixture holds it: the random asset names by position, the headers the code sets.
    func requestPy(_ r: HTTPRequest, ua: Bool) throws -> PyValue {
        var body = try STProvidersPyjson.loads(String(decoding: r.body, as: UTF8.self))
        if case .dict(var b) = body, case .dict(let assets)? = b["assets"] {
            var names: [String: String] = [:]
            for (i, k) in assets.keys.enumerated() { names[k] = "uuid-\(i)" }
            b["assets"] = .dict(PyValueDict(assets.items.map { (names[$0.0]!, $0.1) }))
            if case .dict(var st)? = b["state"], case .list(let fr)? = st["frames"] {
                st["frames"] = .list(fr.map { .str(names[$0.string!]!) })
                b["state"] = .dict(st)
            }
            body = .dict(b)
        }
        var headers = PyValueDict()
        for name in ["user-agent", "authorization", "typesafe-danger-zone-images", "content-type"] {
            if name == "user-agent" && !ua { continue }
            if let v = r.header(name) { headers[name] = .str(v) }
        }
        return [
            "method": .str(r.method), "url": .str(r.url), "headers": .dict(headers),
            "timeout": ["connect": .float(r.timeout.connect), "read": .float(r.timeout.read),
                        "write": .float(r.timeout.write), "pool": .float(r.timeout.pool)],
            "body": body,
        ]
    }

    func testHTTPDecidersAsInPython() async throws {
        let f = try fixture()
        let images = try frames()
        var n = 0
        for c in list(get(f, "http")) {
            let lbl = label(c)
            let stub = DecideStub(get(get(f, "http_replies"), str(get(c, "reply"))))
            STProvidersHTTP.transport = stub
            let decider = httpDecider(str(get(c, "decider")))
            let qs = try questions(get(c, "questions"))
            let ev = get(c, "evidence")
            let k = int(get(ev, "images"))!
            await check(c) {
                try await decider.decide(qs, text: self.str(self.get(ev, "text")), images: Array(images[..<k]),
                                         state: self.state(self.get(ev, "state")))
            }
            STProvidersHTTP.transport = nil
            let want = get(c, "request")
            if case .none = want {
                XCTAssertTrue(stub.seen.isEmpty, "\(lbl): a request was sent")
            } else {
                XCTAssertEqual(stub.seen.count, 1, lbl)
                guard let r = stub.seen.first else { continue }
                // The Python's fresh httpx client (Jev) sends httpx's own user-agent; the pooled one sends Starling's.
                let ua = get(get(want, "headers"), "user-agent").string == "starling/0.1"
                var w = want.dict!
                if !ua, case .dict(var h)? = w["headers"] {
                    h["user-agent"] = nil
                    w["headers"] = .dict(h)
                }
                if case .dict(let t)? = w["timeout"] {
                    w["timeout"] = .dict(PyValueDict(t.items.map { ($0.0, .float(num($0.1)!)) }))
                }
                let got = try requestPy(r, ua: ua)
                // Bodies compare in order: the Swift port sends the Python's keys in the Python's order.
                XCTAssertEqual(STDecideStructured.dumps(got), STDecideStructured.dumps(.dict(w)), lbl)
            }
            n += 1
        }
        XCTAssertGreaterThan(n, 500)
    }

    // MARK: - fake and the registry

    func testFakeDeciderAsInPython() async throws {
        let images = try frames()
        let qs = try questions(.str("three"))
        for c in list(get(try fixture(), "fake")) {
            let d = FakeDecider(STProvidersPyjson.toPyJSON(get(c, "answers")).object ?? STPyDict())
            await check(get(c, "result")) { try await d.decide(qs, text: "hello", images: images) }
            await check(get(c, "result_empty_choice")) {
                try await d.decide([Question("c", "choice", "?", [])], text: "")
            }
            let calls: PyValue = .list(d.calls.map {
                ["questions": .list($0.questions.map(PyValue.str)), "text": .str($0.text), "images": .int($0.images)]
            })
            XCTAssertEqual(calls, get(c, "calls"), label(c))
        }
    }

    func testRegistryAsInPython() throws {
        for c in list(get(try fixture(), "get_decider")) {
            let spec = str(get(c, "spec"))
            let lbl = label(c)
            let config = Config()
            var env = ProcessInfo.processInfo.environment
            for (k, v) in get(c, "env").dict?.items ?? [] { env[k] = v.string! }
            let frozen = env
            config.environment = { frozen }
            do {
                let d = try STDecide.getDecider(spec, config)
                guard case .none = get(c, "error") else { XCTFail("\(lbl): the port answered \(d.name)"); continue }
                XCTAssertEqual(d.name, str(get(c, "name")), lbl)
                XCTAssertEqual(PyValue.bool(d.textOnly), get(c, "text_only"), lbl)
                let fields = get(c, "fields")
                switch str(get(c, "class")) {
                case "JevDecider":
                    let j = d as! JevDecider
                    XCTAssertEqual(j.model, str(get(fields, "model")), lbl)
                    XCTAssertEqual(j.baseUrl, str(get(fields, "base_url")), lbl)
                    XCTAssertEqual(PyValue.bool(j.openrouter), get(fields, "openrouter"), lbl)
                    XCTAssertEqual(j.apiKey, get(fields, "api_key").string, lbl)
                case "NemotronDecider":
                    let n = d as! NemotronDecider
                    XCTAssertEqual(n.model, str(get(fields, "model")), lbl)
                    XCTAssertEqual(n.baseUrl, str(get(fields, "base_url")), lbl)
                case "OpenAIDecisions":
                    let o = d as! OpenAIDecisions
                    XCTAssertEqual(o.baseUrl, str(get(fields, "base_url")), lbl)
                    XCTAssertEqual(o.apiKey, get(fields, "api_key").string, lbl)
                case "StructuredDecider":
                    XCTAssertEqual((d as! StructuredDecider).provider.name, str(get(fields, "provider")), lbl)
                case "FakeDecider":
                    let fd = d as! FakeDecider
                    if case .dict = get(c, "env") {
                        XCTAssertEqual(STPyJSON.object(fd.answers), STProvidersPyjson.toPyJSON(get(fields, "answers")), lbl)
                        XCTAssertEqual(fd.delayS, num(get(fields, "delay_s")), lbl)
                    }
                case "LocalDecider":
                    XCTAssertTrue(d is LocalDecider, lbl)
                default:
                    XCTFail(lbl)
                }
            } catch {
                let e = STDecideStructured.pyError(error)
                let want = get(c, "error")
                guard case .dict = want else { XCTFail("\(lbl): the port raised \(e)"); continue }
                XCTAssertEqual(e.typeName, str(get(want, "type")), lbl)
                XCTAssertEqual(e.message, Self.withMurmurKinds(str(get(want, "message"))), lbl)
            }
        }
    }

    /// The Python's "known: ..." lists with Murmur's decider kinds and provider vendors (`sarvam`, `murmur-cloud`) in them.
    static func withMurmurKinds(_ message: String) -> String {
        func joined(_ kinds: [String]) -> String {
            kinds.sorted { $0.unicodeScalars.map(\.value).lexicographicallyPrecedes($1.unicodeScalars.map(\.value)) }
                .joined(separator: ", ")
        }
        let python = joined(STDecide.deciders.map(\.0))
        let ours = joined((STDecide.deciders + STDecide.murmurDeciders).map(\.0))
        let pythonVendors = joined(STProviders.vendors.map(\.0))
        let ourVendors = STProviders.knownVendors().joined(separator: ", ")
        return message.replacingOccurrences(of: python, with: ours)
            .replacingOccurrences(of: pythonVendors, with: ourVendors)
    }

    // MARK: - tests/test_decide_malformed.py

    let qDone = Question("done", "predicate", "Is it done?")

    func testMalformedDeciderReplyIsAValueError() async {
        for reply in [
            #"{"answers": [{"name": "done"}]}"#,
            #"{"answers": [{"name": "done", "type": "predicate"}]}"#,
            #"{"answers": [{"name": "done", "type": "predicate", "probabilities": "x"}]}"#,
            #"{"answers": [{"name": "done", "type": "predicate", "probabilities": [{"value": "a"}]}]}"#,
            #"{"answers": [42]}"#,
            #"{"answers": {"done": {"type": "predicate", "probability": 0.5}}}"#,
            #"{"no_answers": []}"#,
        ] {
            do {
                _ = try await StructuredDecider(DecideScript([reply])).decide([qDone])
                XCTFail(reply)
            } catch {
                XCTAssertTrue(STDecideStructured.pyError(error).isValueError, reply)
            }
        }
    }

    func testAnswersRejectsMalformedRowsWithValueError() throws {
        for rows in [
            #"[{}]"#, #"[{"name": "done"}]"#, #"[{"name": "done", "type": "predicate"}]"#,
            #"[{"name": "done", "type": "predicate", "probabilities": "x"}]"#,
            #"[{"name": "done", "type": "predicate", "probabilities": [{"value": "a"}]}]"#, #"["not a row"]"#,
        ] {
            XCTAssertThrowsError(try STDecideStructured.answers([qDone], try STProvidersPyjson.loads(rows), "fixture", 0)) {
                XCTAssertTrue(($0 as! DecideError).isValueError)
            }
        }
    }

    func testAnswersKeepsAValidAnswer() throws {
        let rows = try STProvidersPyjson.loads(#"[{"name": "done", "type": "predicate", "probability": 0.25}]"#)
        XCTAssertEqual(try STDecideStructured.answers([qDone], rows, "fixture", 0)[0].probability, 0.25)
    }

    // MARK: - tests/test_openai_adapters.py (the deciders)

    let three = [
        Question("done", "predicate", "Open?"), Question("target", "choice", "Which?", ["a", "b"]),
        Question("risk", "score", "Risk?", levels: 3),
    ]
    let frame = Frame(Data("abc".utf8), 2, 1, 0)

    func body(_ r: HTTPRequest) throws -> STPyJSON { STProvidersPyjson.toPyJSON(try STProvidersPyjson.loads(String(decoding: r.body, as: UTF8.self))) }

    func testDecisionsBatch() async throws {
        let stub = DecideStub.install(200, #"""
            {"answers": [{"name": "risk", "type": "score", "score": 1.25},
             {"name": "target", "type": "choice", "choice": "a",
              "probabilities": [{"value": "a", "probability": 0.8}, {"value": "b", "probability": 0.2}]},
             {"name": "done", "type": "predicate", "probability": 0.3}]}
            """#)
        let result = try await OpenAIDecisions(apiKey: "test").decide(three, text: "test", images: [frame], state: ["a": 1])
        XCTAssertEqual(stub.seen.count, 1)
        XCTAssertTrue(stub.seen[0].url.hasSuffix("/v1/decisions"))
        let b = try body(stub.seen[0])
        XCTAssertEqual(b["input"]?.array?[0]["content"]?.array?[1], ["type": "input_json", "data": ["a": 1]])
        XCTAssertEqual(b["questions"]?.array?[1]["choices"]?.array?[0]["value"], "a")
        XCTAssertEqual(b["questions"]?.array?[2]["levels"]?.array?.count, 3)
        XCTAssertEqual(result[0].probability, 0.3)
        XCTAssertTrue(STDecideBase.eq(result[1].probabilities, [("a", 0.8), ("b", 0.2)]))
        XCTAssertEqual(result[2].score, 1.25)
    }

    func testJev() async throws {
        let stub = DecideStub.install(200, #"{"answers": {"done": {"type": "noul", "noul": 0.9}}}"#)
        let result = try await JevDecider(apiKey: "test").decide(Array(three[..<1]), images: [frame])
        let r = stub.seen[0]
        XCTAssertEqual(r.header("typesafe-danger-zone-images"), "true")
        let b = try body(r)
        XCTAssertEqual(b["questions"]?["done"]?["type"], "noul")
        let id = b["state"]!["frames"]!.array![0].string!
        XCTAssertEqual(b["assets"]?[id]?["data_base64"], "YWJj")
        XCTAssertEqual(result[0].probability, 0.9)
    }

    func testNemotron() async throws {
        let stub = DecideStub.install(200, #"""
            {"answers": {
             "done": {"type": "noul", "noul": 0.9, "probabilities": {"yes": 0.9, "no": 0.1}},
             "target": {"type": "choice", "choice": "b", "probabilities": {"a": 0.2, "b": 0.8}},
             "risk": {"type": "score", "score": 0.4, "legend": {"0": "x"}, "confidence": 0.7}}}
            """#)
        let result = try await NemotronDecider().decide(three, text: "hi", images: [frame])
        let r = stub.seen[0]
        XCTAssertEqual(r.url, "http://127.0.0.1:8000/v1/systemone")
        XCTAssertNil(r.header("authorization"))
        let b = try body(r)
        XCTAssertEqual(b["model"]?.string, STDecideNemotron.model)
        XCTAssertNil(b["assets"])
        XCTAssertEqual(b["state"], ["text": "hi", "context": [:]])
        XCTAssertEqual(b["questions"]?["target"]?["criteria"], ["a": "a", "b": "b"])
        XCTAssertEqual(b["questions"]?["risk"]?["criteria"]?.array?.count, 3)
        XCTAssertEqual(result[0].probability, 0.9)
        XCTAssertEqual(result[1].choice, "b")
        XCTAssertEqual(result[2].score, 0.4)
        XCTAssertEqual(result[0].backend, "nemotron:nvidia/NVIDIA-Nemotron-3.5-Decision-8B-NVFP4")
    }

    func testNemotronRefusesAScreenshotAlone() async {
        do {
            _ = try await NemotronDecider().decide(Array(three[..<1]), images: [frame])
            XCTFail("answered")
        } catch let e as DecideError {
            XCTAssertTrue(e.isValueError && !e.isMalformed)
        } catch {
            XCTFail("\(error)")
        }
    }

    func testNemotronSpecNeedsNoKey() throws {
        let config = Config()
        config.environment = { ["STARLING_NEMOTRON_BASE_URL": "http://127.0.0.1:18004/v1"] }
        let d = try STDecide.getDecider("nemotron", config) as! NemotronDecider
        XCTAssertEqual(d.model, "nvidia/NVIDIA-Nemotron-3.5-Decision-8B-NVFP4")
        XCTAssertEqual(d.baseUrl, "http://127.0.0.1:18004/v1")
    }

    func testJevTextOnlyOmitsImageHeader() async throws {
        let stub = DecideStub.install(200, #"{"answers": {"done": {"type": "noul", "noul": 0.4}}}"#)
        let result = try await JevDecider(apiKey: "test").decide(Array(three[..<1]), text: "hi")
        XCTAssertNil(stub.seen[0].header("typesafe-danger-zone-images"))
        XCTAssertNil(try body(stub.seen[0])["assets"])
        XCTAssertEqual(result[0].probability, 0.4)
    }

    func testJevOpenRouter() async throws {
        let stub = DecideStub.install(200, #"{"answers": {"done": {"type": "noul", "noul": 0.7}}}"#)
        let result = try await JevDecider("typesafe/jev-1.14", apiKey: "or-test", baseUrl: "https://openrouter.ai/api/v1",
                                          openrouter: true).decide(Array(three[..<1]), text: "hi", images: [frame])
        let r = stub.seen[0]
        XCTAssertEqual(r.url, "https://openrouter.ai/api/v1/decisions")
        XCTAssertEqual(r.header("authorization"), "Bearer or-test")
        XCTAssertNil(r.header("typesafe-danger-zone-images"))
        let b = try body(r)
        XCTAssertEqual(b["model"], "typesafe/jev-1.14")
        XCTAssertNil(b["assets"])
        XCTAssertEqual(try STPy.jsonLoads(b["state"]!.array![0].string!)["text"], "hi")
        XCTAssertEqual(b["state"]!.array![1]["image_url"]?["url"], "data:image/jpeg;base64,YWJj")
        XCTAssertEqual(result[0].probability, 0.7)
    }

    func testJevOpenRouterSpecIsOptIn() throws {
        let d = try STDecide.getDecider("jev:openrouter:typesafe/jev-1.14", Config()) as! JevDecider
        XCTAssertTrue(d.openrouter)
        XCTAssertEqual(d.model, "typesafe/jev-1.14")
        XCTAssertEqual(d.baseUrl, "https://openrouter.ai/api/v1")
        XCTAssertFalse((try STDecide.getDecider("jev", Config()) as! JevDecider).openrouter)
    }

    func testInvalidAndEmpty() async throws {
        let d = OpenAIDecisions()
        let none = try await d.decide([])
        XCTAssertTrue(none.isEmpty)
        for qs in [three + three, [Question("x", "score", "?", levels: 11)]] {
            do {
                _ = try await d.decide(qs)
                XCTFail("answered")
            } catch {
                XCTAssertTrue(STDecideStructured.pyError(error).isValueError)
            }
        }
    }

    func testStructured() async throws {
        let script = DecideScript([
            "```json\n{\"answers\":[", "{\"name\":\"done\",\"type\":\"predicate\",\"probability\":0.2}]}\n```",
        ])
        let result = try await StructuredDecider(script).decide(Array(three[..<1]), images: [frame])
        XCTAssertEqual(script.seen?.1, 1)
        XCTAssertEqual(result[0].probability, 0.2)
    }

    func testRefusalAndMalformedAnswers() async {
        for row in [#""type": "refusal""#, #""probability": 2"#, #""probability": false"#, #""name": "wrong""#] {
            _ = DecideStub.install(200, #"{"answers": [{"name": "done", "# + row + "}]}")
            do {
                _ = try await OpenAIDecisions(apiKey: "test").decide(Array(three[..<1]), text: "test")
                XCTFail(row)
            } catch {
                XCTAssertTrue(STDecideStructured.pyError(error).isValueError, row)
            }
        }
    }

    // MARK: - tests/test_nemotron_decider.py (the decider)

    func testNemotronAnswersHaveTheSameShapeAsJev() async throws {
        let good = #"""
            {"answers": {
             "done": {"type": "noul", "noul": 0.9, "probabilities": {"yes": 0.9, "no": 0.1}},
             "target": {"type": "choice", "choice": "b", "probabilities": {"a": 0.2, "b": 0.8}},
             "risk": {"type": "score", "score": 0.4, "confidence": 0.7}}}
            """#
        _ = DecideStub.install(200, good)
        let nemo = try await NemotronDecider().decide(three, text: "hi")
        _ = DecideStub.install(200, good)
        let jev = try await JevDecider(apiKey: "test").decide(three, text: "hi")
        func shape(_ rows: [Answer]) -> [Answer] {
            rows.map { a in
                var a = a
                a.backend = ""
                a.latencyMs = 0
                return a
            }
        }
        XCTAssertEqual(shape(nemo), shape(jev))
        XCTAssertTrue(nemo.allSatisfy { $0.backend == "nemotron:" + STDecideNemotron.model })
    }

    func testNemotronBadOutputRaisesMalformedDecision() async {
        let risk = [three[2]]
        for (status, body) in [
            (500, "internal error"), (400, #"{"error": "bad request"}"#), (200, ""), (200, "<html>gateway</html>"),
            (200, "[]"), (200, "null"), (200, "{}"), (200, #"{"answers": {}}"#),
            (200, #"{"answers": [{"name": "risk", "type": "score", "score": 0}]}"#),
            (200, #"{"answers": {"risk": "low"}}"#), (200, #"{"answers": {"risk": {"type": "score"}}}"#),
            (200, #"{"answers": {"risk": {"type": "score", "score": 9}}}"#),
            (200, #"{"answers": {"risk": {"type": "score", "score": -1}}}"#),
            (200, #"{"answers": {"risk": {"type": "score", "score": "0"}}}"#),
            (200, #"{"answers": {"risk": {"type": "score", "score": false}}}"#),
            (200, #"{"answers": {"risk": {"type": "score", "score": NaN}}}"#),
            (200, #"{"answers": {"risk": {"type": "noul", "noul": 0.0}}}"#),
            (200, #"{"answers": {"risk": {"type": "noul"}}}"#),
            (200, #"{"answers": {"other": {"type": "score", "score": 0}}}"#),
            (200, #"{"answers": {"risk": {"type": "score", "score": 0}, "other": {"type": "score", "score": 0}}}"#),
        ] {
            _ = DecideStub.install(status, body)
            do {
                _ = try await NemotronDecider().decide(risk, text: "hi")
                XCTFail("\(status) \(body)")
            } catch {
                XCTAssertTrue(STDecideStructured.pyError(error).isMalformed, "\(status) \(body): \(error)")
            }
        }
    }

    func testAnUnreachableNemotronIsAFailedDecider() async {
        STProvidersHTTP.transport = DecideStub(["raise": "ConnectError"])
        do {
            _ = try await NemotronDecider().decide([three[2]], text: "hi")
            XCTFail("answered")
        } catch {
            let e = STDecideStructured.pyError(error)
            XCTAssertEqual(e.typeName, "ConnectError")
            XCTAssertFalse(e.isMalformed)
        }
    }

    func testNemotronSendsNoKeyAndLeaksNothing() async throws {
        let secret = "sk-" + String(repeating: "nemotron", count: 4)
        let stub = DecideStub.install(500, #"{"error": {"message": "bad key "# + secret + #""}}"#)
        do {
            _ = try await NemotronDecider(baseUrl: "http://127.0.0.1:18004/v1").decide([three[2]], text: "hi")
            XCTFail("answered")
        } catch {
            let msg = STDecideStructured.pyError(error).message
            XCTAssertFalse(msg.contains(secret) || msg.contains("bad key") || msg.contains("18004") || msg.contains("127.0.0.1"))
        }
        let r = stub.seen[0]
        XCTAssertNil(r.header("authorization"))
        XCTAssertNil(r.header("x-api-key"))
        XCTAssertFalse(String(decoding: r.body, as: UTF8.self).contains(secret))
        XCTAssertEqual(try body(r)["state"], ["text": "hi", "context": [:]])
    }

    func testAFakeDeciderWithADelayWaits() async throws {
        let d = FakeDecider(["risk": 0], delayS: 0.05)
        let t0 = STDecideBase.perfCounter()
        let a = try await d.decide([STDecideBase.risk()], text: "x")
        XCTAssertGreaterThanOrEqual(STDecideBase.perfCounter() - t0, 0.04)
        XCTAssertEqual(a[0].score, 0.0)
        XCTAssertEqual(d.calls.count, 1)
    }
}
