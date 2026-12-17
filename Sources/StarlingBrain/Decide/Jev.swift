// Port of src/starling/decide/jev.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Opt-in TypeSafe System One adapter. No network access until decide().
//
// Talks to TypeSafe directly (`jev[:<model>]`, POST /systemone) or to the same model through OpenRouter's Decisions
// API (`jev:openrouter:typesafe/jev-1.14`, POST /decisions), so one OpenRouter key covers planner and decider.

import Foundation

/// decide/jev.py's functions.
public enum STDecideJev {
    /// `systemone_questions(questions)`: the questions as System One's table, by name.
    public static func systemoneQuestions(_ questions: [Question]) -> PyValueDict {
        var items = PyValueDict()
        for q in questions {
            var item = PyValueDict()
            item["instructions"] = .str(q.instructions)
            item["type"] = .str(q.kind)
            if q.kind == "predicate" {
                item["type"] = .str("noul")
            } else if q.kind == "choice" {
                var criteria = PyValueDict()
                for option in q.options ?? [] { criteria[option] = .str(option) }
                item["criteria"] = .dict(criteria)
            } else {
                item["criteria"] = .list(STDecideStructured.levels(q).map(PyValue.str))
            }
            items[q.name] = .dict(item)
        }
        return items
    }

    /// `systemone_answers(questions, reply, backend, start)`: answers from a System One reply; a ValueError when it is
    /// malformed.
    public static func systemoneAnswers(_ questions: [Question], _ reply: PyValue, _ backend: String, _ start: Double)
        throws -> [Answer]
    {
        guard case .dict(let r) = reply, case .dict(let table)? = r["answers"] else {
            throw DecideError.valueError("System One reply has no answers object")
        }
        var rows: [PyValue] = []
        for (name, row) in table.items {
            guard case .dict(var row) = row else { throw DecideError.valueError("Invalid decision answer") }
            if case .str("noul")? = row["type"] {
                guard let noul = row["noul"] else { throw DecideError.valueError("Missing noul in decision answer") }
                row = ["type": "predicate", "probability": noul]
            }
            row["name"] = .str(name)  // dict(row, name=name)
            rows.append(.dict(row))
        }
        return try STDecideStructured.answers(questions, .list(rows), backend, start)
    }

    /// `str(uuid4())`
    public static func uuid4() -> String { UUID().uuidString.lowercased() }

    /// `state or {}`: a missing or falsy state is an empty dict.
    public static func context(_ state: STPyJSON?) -> PyValue {
        let v = STDecideStructured.statePy(state)
        return v.truthy ? v : .dict(PyValueDict())
    }

    /// httpx's `response.json()`: UTF-8 (a BOM is skipped), read as Python's json reads it. Invalid UTF-8 is Python's
    /// UnicodeDecodeError; a JSONDecodeError and a UnicodeDecodeError are ValueErrors, a RecursionError is not.
    public static func responseJSON(_ response: HTTPFullResponse) throws -> PyValue {
        var b = [UInt8](response.content)
        var offset = 0
        if b.starts(with: [0xEF, 0xBB, 0xBF]) {
            b.removeFirst(3)
            offset = 3
        }
        if let (bad, n, reason) = utf8Error(b) {
            let at = bad + offset
            let message = n > 1
                ? "'utf-8' codec can't decode bytes in position \(at)-\(at + n - 1): \(reason)"
                : "'utf-8' codec can't decode byte 0x\(STPy.hex(Int(b[bad]), width: 2)) in position \(at): \(reason)"
            throw DecideError.value(typeName: "UnicodeDecodeError", message: message)
        }
        do {
            return try STProvidersPyjson.loads(String(decoding: b, as: UTF8.self))
        } catch {
            throw STDecideStructured.pyError(error)
        }
    }

    /// The first invalid UTF-8 sequence: its offset, its length (Python's error range) and Python's reason.
    static func utf8Error(_ b: [UInt8]) -> (Int, Int, String)? {
        var i = 0
        while i < b.count {
            let c = b[i]
            if c < 0x80 { i += 1; continue }
            let len: Int
            let second: ClosedRange<UInt8>
            switch c {
            case 0xC2...0xDF: (len, second) = (2, 0x80...0xBF)
            case 0xE0: (len, second) = (3, 0xA0...0xBF)
            case 0xE1...0xEC, 0xEE...0xEF: (len, second) = (3, 0x80...0xBF)
            case 0xED: (len, second) = (3, 0x80...0x9F)
            case 0xF0: (len, second) = (4, 0x90...0xBF)
            case 0xF1...0xF3: (len, second) = (4, 0x80...0xBF)
            case 0xF4: (len, second) = (4, 0x80...0x8F)
            default: return (i, 1, "invalid start byte")
            }
            for k in 1..<len {
                if i + k >= b.count { return (i, b.count - i, "unexpected end of data") }
                let ok = k == 1 ? second.contains(b[i + k]) : (0x80...0xBF).contains(b[i + k])
                if !ok { return (i, k, "invalid continuation byte") }
            }
            i += len
        }
        return nil
    }

    /// `os.environ[name]`: a KeyError when it is not set.
    public static func environ(_ environment: [String: String], _ name: String) throws -> String {
        guard let v = environment[name] else { throw DecideError.other(typeName: "KeyError", message: STPy.repr(name)) }
        return v
    }

    /// `create(model, config)`: `jev:openrouter:typesafe/jev-1.14` goes through OpenRouter's Decisions API.
    public static func create(_ model: String, _ config: Config) throws -> JevDecider {
        do {
            if STPy.startsWith(model, "openrouter:") {
                let base = try config.baseUrl("openrouter")
                return JevDecider(STPy.partition(model, ":").2, apiKey: STProvidersBase.apiKey(config, "openrouter"),
                                  baseUrl: base.isEmpty ? "https://openrouter.ai/api/v1" : base, openrouter: true)
            }
            let base = try config.baseUrl("typesafe")
            return JevDecider(model.isEmpty ? "jev-latest" : model, apiKey: STProvidersBase.apiKey(config, "typesafe"),
                              baseUrl: base.isEmpty ? "https://api.typesafe.ai/v1" : base)
        } catch {
            throw STDecideStructured.pyError(error)
        }
    }
}

public final class JevDecider: Decider, @unchecked Sendable {
    public let model: String
    public let apiKey: String?
    public let baseUrl: String
    /// OpenRouter serves Jev as "typesafe/jev-x.y" on POST /decisions.
    public let openrouter: Bool
    public let name: String
    /// Where a missing key is looked up (`os.environ`), read at decide time.
    public var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }

    public init(_ model: String = "jev-latest", apiKey: String? = nil, baseUrl: String = "https://api.typesafe.ai/v1",
                openrouter: Bool = false)
    {
        self.model = model
        self.apiKey = apiKey
        self.baseUrl = STPy.rstrip(baseUrl, "/")
        self.openrouter = openrouter
        name = openrouter ? "openrouter:\(model)" : "typesafe:\(model)"
    }

    /// The request the decider sends: (url, headers, body).
    public func request(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?, key: String)
        -> (String, [(String, String)], PyValue)
    {
        var evidence = PyValueDict()
        evidence["text"] = .str(text)
        evidence["context"] = STDecideJev.context(state)
        var body = PyValueDict()
        body["model"] = .str(model)
        body["state"] = .dict(evidence)
        body["questions"] = .dict(STDecideJev.systemoneQuestions(questions))
        var path = "systemone"
        if openrouter {
            // OpenRouter takes inline image parts in a `state` array.
            path = "decisions"
            var st: [PyValue] = [.str(STDecideStructured.dumps(.dict(evidence)))]
            for f in images {
                st.append(["type": "image_url", "image_url": ["url": .str("data:image/jpeg;base64," + f.b64())]])
            }
            body["state"] = .list(st)
        } else if !images.isEmpty {
            var assets = PyValueDict()
            for f in images {
                assets[STDecideJev.uuid4()] = ["type": "image", "format": "jpg", "data_base64": .str(f.b64())]
            }
            // evidence is body["state"]: the frames show there.
            evidence["frames"] = .list(assets.keys.map(PyValue.str))
            body["state"] = .dict(evidence)
            body["assets"] = .dict(assets)
        }
        var headers = [("Authorization", "Bearer \(key)")]
        if !images.isEmpty && !openrouter { headers.append(("TypeSafe-Danger-Zone-Images", "true")) }
        return ("\(baseUrl)/\(path)", headers, .dict(body))
    }

    public func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws
        -> [Answer]
    {
        if questions.isEmpty { return [] }
        try STDecideStructured.validate(questions)
        let key = try (apiKey.flatMap { $0.isEmpty ? nil : $0 }
            ?? STDecideJev.environ(environment(), openrouter ? "OPENROUTER_API_KEY" : "TYPESAFE_API_KEY"))
        let start = STDecideBase.perfCounter()
        let (url, headers, body) = request(questions, text: text, images: images, state: state, key: key)
        // `async with httpx.AsyncClient(timeout=30) as client`: a client of its own.
        let client = STProvidersHTTP.freshClient(timeout: .all(30))
        let response: HTTPFullResponse
        do {
            response = try await client.post(url, headers: headers, json: body)
            try response.raiseForStatus()
        } catch {
            throw STDecideStructured.pyError(error)
        }
        return try STDecideJev.systemoneAnswers(questions, try STDecideJev.responseJSON(response), name, start)
    }
}
