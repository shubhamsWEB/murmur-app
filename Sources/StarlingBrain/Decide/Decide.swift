// Port of src/starling/decide/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Decider registry.
//
// Specs:
//   local                          offline heuristics (default, no network)
//   openai:gpt-6-luna              OpenAI Decisions API
//   structured:<provider spec>     JSON answers from any provider, e.g.
//                                  structured:openrouter:google/gemini-2.5-flash
//   jev[:<model>]                  TypeSafe Jev (optional)
//   jev:openrouter:<model>         Jev through OpenRouter's Decisions API,
//                                  e.g. jev:openrouter:typesafe/jev-1.14
//   nemotron[:<model>]             NVIDIA Nemotron 3.5 Decision on your own
//                                  vLLM or SGLang server (text only, no key)
//   sarvam[:<model>]               Murmur's: JSON answers from Sarvam (text only;
//                                  structured:sarvam:<model>, sarvam-105b by default)
//   murmur-cloud[:<model>]         the same through Murmur Cloud
//
// The Python imports the backend module by name and calls its `create(rest, config)`; here each module is a switch
// case.

import Foundation

/// decide/__init__.py's names.
public enum STDecide {
    /// `DECIDERS`: spec kind -> module name inside starling.decide.
    public static let deciders: [(String, String)] = [
        ("local", "local"),
        ("heuristic", "local"),
        ("none", "local"),
        ("fake", "fake"),
        ("openai", "openai_decisions"),
        ("openai-decisions", "openai_decisions"),
        ("decisions", "openai_decisions"),
        ("structured", "structured"),
        ("jev", "jev"),
        ("typesafe", "jev"),
        ("nemotron", "nemotron"),
    ]

    /// Murmur's decider kinds next to the Python's table: `sarvam[:<model>]` and `murmur-cloud[:<model>]` are
    /// `structured:` over the provider of the same spec.
    public static let murmurDeciders: [(String, String)] = [
        ("sarvam", "structured_vendor"), ("murmur-cloud", "structured_vendor"),
    ]

    /// `get_decider(spec, config)`: the decider the spec names (`config` nil: the defaults). Throws DecideError (the
    /// ValueError).
    public static func getDecider(_ spec: String, _ config: Config? = nil) throws -> Decider {
        let config = config ?? Config()
        let (kind, rest) = STConfig.splitSpec(spec)
        guard let module = (deciders + murmurDeciders).first(where: { $0.0 == kind })?.1 else {
            let known = (deciders + murmurDeciders).map(\.0).sorted {
                $0.unicodeScalars.map(\.value).lexicographicallyPrecedes($1.unicodeScalars.map(\.value))
            }
            throw DecideError.valueError("unknown decider \(STPy.repr(kind)); known: \(known.joined(separator: ", "))")
        }
        switch module {
        case "local": return STDecideLocal.create(rest, config)
        case "fake": return try STDecideFake.create(rest, config)
        case "openai_decisions": return try STDecideOpenAIDecisions.create(rest, config)
        case "structured": return try STDecideStructured.create(rest, config)
        case "structured_vendor": return try STDecideStructured.create("\(kind):\(rest)", config)
        case "jev": return try STDecideJev.create(rest, config)
        default: return try STDecideNemotron.create(rest, config)
        }
    }
}
