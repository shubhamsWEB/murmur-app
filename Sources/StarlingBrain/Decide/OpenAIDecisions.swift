// Port of src/starling/decide/openai_decisions.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// One Decisions request per shared observation.

import Foundation

/// decide/openai_decisions.py's functions.
public enum STDecideOpenAIDecisions {
    public static let model = "gpt-6-luna"

    /// `question(q)`: one question as the Decisions API takes it.
    public static func question(_ q: Question) -> PyValueDict {
        var item = PyValueDict()
        item["name"] = .str(q.name)
        item["type"] = .str(q.kind)
        item["instructions"] = .str(q.instructions)
        if q.kind == "choice" {
            item["choices"] = .list((q.options ?? []).map { ["value": .str($0)] })
        } else if q.kind == "score" {
            item["levels"] = .list(STDecideStructured.levels(q).enumerated().map { i, label in
                ["label": .str(String(i)), "description": .str(label)]
            })
        }
        return item
    }

    /// `create(model, config)`: only gpt-6-luna answers Decisions.
    public static func create(_ model: String, _ config: Config) throws -> OpenAIDecisions {
        if !model.isEmpty && model != Self.model { throw DecideError.valueError("Decisions requires gpt-6-luna") }
        let base: String
        do {
            base = try config.baseUrl("openai")
        } catch {
            throw STDecideStructured.pyError(error)
        }
        return OpenAIDecisions(apiKey: STProvidersBase.apiKey(config, "openai"),
                               baseUrl: base.isEmpty ? "https://api.openai.com/v1" : base)
    }
}

public final class OpenAIDecisions: Decider, @unchecked Sendable {
    public let name = "openai:gpt-6-luna"
    public let apiKey: String?
    public let baseUrl: String
    /// Where a missing key is looked up (`os.environ`), read at decide time.
    public var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }

    public init(apiKey: String? = nil, baseUrl: String = "https://api.openai.com/v1") {
        self.apiKey = apiKey
        self.baseUrl = STPy.rstrip(baseUrl, "/")
    }

    /// The request body.
    public func body(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) -> PyValue {
        var parts: [PyValue] = text.isEmpty ? [] : [["type": "input_text", "text": .str(text)]]
        if let state { parts.append(["type": "input_json", "data": STProvidersPyjson.from(state)]) }
        parts += images.map(STProvidersOpenAIResponses.imagePart)
        return [
            "model": .str(STDecideOpenAIDecisions.model),
            "input": [["role": "user", "content": .list(parts)]],
            "questions": .list(questions.map { .dict(STDecideOpenAIDecisions.question($0)) }),
        ]
    }

    public func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws
        -> [Answer]
    {
        if questions.isEmpty { return [] }
        try STDecideStructured.validate(questions)
        let start = STDecideBase.perfCounter()
        let body = body(questions, text: text, images: images, state: state)
        let key = try (apiKey.flatMap { $0.isEmpty ? nil : $0 } ?? STDecideJev.environ(environment(), "OPENAI_API_KEY"))
        // Pooled per base URL: risk, step_done and replan questions reuse one warm TLS connection instead of a fresh
        // handshake per call.
        let response: HTTPFullResponse
        do {
            response = try await STProvidersHTTP.client(baseUrl).post(
                "\(baseUrl)/decisions", headers: [("Authorization", "Bearer \(key)")], json: body,
                timeout: HTTPTimeout(connect: 10, read: 30, write: 30, pool: 30))
            try response.raiseForStatus()
        } catch {
            throw STDecideStructured.pyError(error)
        }
        // response.json()["answers"]
        let rows: PyValue
        switch try STDecideJev.responseJSON(response) {
        case .dict(let d):
            guard let r = d["answers"] else { throw DecideError.other(typeName: "KeyError", message: "'answers'") }
            rows = r
        case .list:
            throw DecideError.other(typeName: "TypeError", message: "list indices must be integers or slices, not str")
        case .str:
            throw DecideError.other(typeName: "TypeError", message: "string indices must be integers, not 'str'")
        case let other:
            throw DecideError.other(typeName: "TypeError", message: "'\(other.typeName)' object is not subscriptable")
        }
        return try STDecideStructured.answers(questions, rows, name, start)
    }
}
