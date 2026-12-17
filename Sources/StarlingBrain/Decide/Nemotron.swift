// Port of src/starling/decide/nemotron.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// NVIDIA Nemotron 3.5 Decision on your own vLLM or SGLang server (`nemotron[:<model>]`).
//
// The same System One request as Jev (POST /systemone), with no key. The model reads text only, so frames are never
// sent: a screenshot question is judged from the text that comes with it (task, plan, accessibility state). A question
// with nothing but a screenshot fails, so Live mode's `check` tool and the MCP `decide` op do not work with this
// backend. `textOnly` makes the safety gate keep its offline check as a floor: this model cannot see what a pixel
// click lands on.
//
// A reply that is not a complete, well-formed answer set (an error status, no JSON, empty, a missing question, a wrong
// type, a value out of range) raises MalformedDecision, and the safety gate asks: it never reads such a reply as "no
// risk" and never drops to the offline check for it. A server that cannot be reached or times out is a failed
// decider, like any other backend. No key is sent or read, and errors never echo the reply body or the URL.

import Foundation

/// decide/nemotron.py's names.
public enum STDecideNemotron {
    public static let model = "nvidia/NVIDIA-Nemotron-3.5-Decision-8B-NVFP4"
    public static let defaultBaseUrl = "http://127.0.0.1:8000/v1"

    /// `create(model, config)`
    public static func create(_ model: String, _ config: Config) throws -> NemotronDecider {
        let base: String
        do {
            base = try config.baseUrl("nemotron")
        } catch {
            throw STDecideStructured.pyError(error)
        }
        return NemotronDecider(model.isEmpty ? Self.model : model, baseUrl: base.isEmpty ? defaultBaseUrl : base)
    }
}

public final class NemotronDecider: Decider {
    public var textOnly: Bool { true }
    public let model: String
    public let baseUrl: String
    public let name: String

    public init(_ model: String = STDecideNemotron.model, baseUrl: String = STDecideNemotron.defaultBaseUrl) {
        self.model = model
        self.baseUrl = STPy.rstrip(baseUrl, "/")
        name = "nemotron:\(model)"
    }

    /// The request body (no key, no frames).
    public func body(_ questions: [Question], text: String, state: STPyJSON?) -> PyValue {
        var evidence = PyValueDict()
        evidence["text"] = .str(text)
        evidence["context"] = STDecideJev.context(state)
        var body = PyValueDict()
        body["model"] = .str(model)
        body["state"] = .dict(evidence)
        body["questions"] = .dict(STDecideJev.systemoneQuestions(questions))
        return .dict(body)
    }

    public func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws
        -> [Answer]
    {
        if questions.isEmpty { return [] }
        try STDecideStructured.validate(questions)
        if !images.isEmpty && text.isEmpty && !STDecideStructured.statePy(state).truthy {
            throw DecideError.valueError("Nemotron Decision reads text only and got only a screenshot")
        }
        let start = STDecideBase.perfCounter()
        let response: HTTPFullResponse
        do {
            response = try await STProvidersHTTP.client(baseUrl).post(
                "\(baseUrl)/systemone", json: body(questions, text: text, state: state), timeout: .all(10))
        } catch {
            throw STDecideStructured.pyError(error)
        }
        if response.statusCode >= 400 {
            throw DecideError.malformed("Nemotron server answered HTTP \(response.statusCode)")
        }
        do {
            return try STDecideJev.systemoneAnswers(questions, try STDecideJev.responseJSON(response), name, start)
        } catch let e as DecideError where e.isValueError || e.typeName == "RecursionError" {
            // JSONDecodeError and every shape check are ValueErrors; RecursionError too: no usable answers.
            throw DecideError.malformed("Nemotron server sent no usable answers")
        }
    }
}
