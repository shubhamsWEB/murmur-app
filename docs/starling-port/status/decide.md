# decide: done

Port of `starling/decide/` (Starling @ e369e3e, MIT) to Rust (`starling_brain::decide`) and Swift (`StarlingBrain`,
`Sources/StarlingBrain/Decide/`). Every module is ported, every rule held to the Python by recorded fixtures, all
tests passing (Rust 66, Swift 63).

## Modules and files

| Python | Rust (`brain/agent/src/decide/`) | Swift (`Sources/StarlingBrain/Decide/`) |
|---|---|---|
| `decide/__init__.py` | `mod.rs` (`DECIDERS`, `get_decider`) | `Decide.swift` (`STDecide.deciders`, `STDecide.getDecider`) |
| `base.py` | `base.rs` | `Base.swift` |
| `local.py` | `local.rs` | `Local.swift` |
| `structured.py` | `structured.rs` | `Structured.swift` |
| `fake.py` | `fake.rs` | `Fake.swift` |
| `jev.py` | `jev.rs` | `Jev.swift` |
| `nemotron.py` | `nemotron.rs` | `Nemotron.swift` |
| `openai_decisions.py` | `openai_decisions.rs` | `OpenAIDecisions.swift` |
| (Python's `unicodedata`, `str.casefold`) | `pyunicode.rs` + generated `pyunicode_tables.rs` | `PyUnicode.swift` + generated `PyUnicodeTables.swift` |
| (Python's `re` for local.py's patterns) | `starling_pycompat::re::PyRe` (Starling's) | `PyPattern.swift` (on STPyRe) |

Recorders (`docs/starling-port/recorders/`): `decide_unicode.py` (writes both table files and checks them against
`unicodedata` on every code point and 200,000 random combining sequences), `decide_local.py` →
`tests/fixtures/decide_local.json`, `decide_network.py` → `tests/fixtures/decide_network.json`.

## Public API

### Rust: `starling_brain::decide`

- `base`: `Question { name, kind: String, instructions, options: Option<Vec<String>>, levels: Option<i64> }`
  (`Question::new(name, kind, instr).with_options([..]).with_levels(n)`); `Answer { name, kind, probability:
  Option<f64>, choice: Option<String>, probabilities: Option<Vec<(String, f64)>> (Python's ordered dict;
  `probability_of(key)`), score: Option<f64>, latency_ms: f64, backend: String, confidence: Option<f64> }`
  (`Answer::new`, `to_value()` = `asdict`); `dict_set`.
  `trait Decider: Send + Sync { fn name(&self) -> &str; fn text_only(&self) -> bool { false }; fn decide<'a>(&'a
  self, questions: &'a [Question], text: &'a str, images: &'a [Frame], state: Option<&'a Value>) -> DecideFuture<'a> }`
  (a boxed `Send` future of `Result<Vec<Answer>, DecideError>`; hold deciders as `Arc<dyn Decider>`; the gate's
  `asyncio.timeout` is `tokio::time::timeout`).
  `DecideError::{Malformed(msg), Value { type_name, message }, Other { type_name, message }}` keeps the Python class:
  `.type_name()` (`type(exc).__name__`: "MalformedDecision", "ValueError", "JSONDecodeError", "KeyError",
  "HTTPStatusError", "ConnectError", "ReadTimeout", "ProviderError", "RecursionError"...), `.message()` (`str(exc)`),
  `.is_malformed()`, `.is_value_error()`. Builders: `addressed_to_agent()`, `target(options)`, `step_done()`,
  `risk(levels)` (Python default 5), `needs_replan()`.
- `local`: `LocalDecider` (unit struct; `LocalDecider.answer(&qs, text)` is the synchronous answer, as the Python
  coroutine never awaits), `normalize`, `strip_marks`, `readings` (4 strings), `risky`, `imperative`,
  `risk_level(text, levels)`, `translate_lookalikes`, `invisible(c)`, `LOOKALIKES`, `py_sum` (Python 3.12+'s
  compensated float `sum`), `create`. Patterns as `PyRe` statics with the Python's text: `RISKY`, `BACKS_OUT` (gate:
  `BACKS_OUT.match_(name).is_some()`), `MILD`, `IMPERATIVE`, `RISKY_I18N`, `RISKY_I18N_PLAIN`, `IMPERATIVE_I18N`,
  `IMPERATIVE_I18N_PLAIN`, `MARKED_SAFE`, and their sources `*_PATTERN`, `RISKY_WORDS`, `IMPERATIVE_WORDS`.
- `pyunicode`: `nfd`, `nfkd`, `nfc`, `nfkc` (`unicodedata.normalize`), `casefold`, `category(c)` (two letters, "Cn"
  unassigned), `combining(c)`, `UNIDATA` ("15.1.0"). Any module that needs Python's Unicode reading can use it.
- `structured`: `validate`, `levels`, `level_count` (`q.levels or 5`), `number`, `rows` (`_rows`), `answers(qs, &Py,
  backend, Instant)`, `PROMPT`, `dumps`/`dumps_with` (`json.dumps` of an ordered `Py`, Python's floats and escapes),
  `payload`, `messages`, `unfence`, `StructuredDecider::new(Arc<dyn Provider>)` (`name`, `provider`), `create`.
- `fake`: `FakeDecider::new(Map<String, Value>, delay_s)`, `::from_json(json!({"risk": 0}), delay_s)`, `::empty()`,
  `.calls() -> Vec<FakeCall { questions, text, images }>`, `fake::shared(..) -> Arc<FakeDecider>`, `create`,
  `create_in(&Env)` (STARLING_FAKE_ANSWERS / STARLING_FAKE_DECIDE_MS).
- `jev`: `JevDecider::new(model, api_key, base_url, openrouter)` (pub fields `model`, `api_key`, `base_url`,
  `openrouter`, `name`, `env: Option<Env>` = where a missing key is read, None = the process), `.request(..)` (url,
  headers, body), `systemone_questions`, `systemone_answers`, `response_json` (httpx's `response.json()` incl.
  UnicodeDecodeError), `context` (`state or {}`), `environ`, `http_error`, `uuid4`, `create`.
- `nemotron`: `MODEL`, `NemotronDecider::new(model, base_url)` / `::default()` (`text_only()` true), `.body(..)`,
  `create`.
- `openai_decisions`: `MODEL`, `question(q)`, `OpenAIDecisions::new(api_key, base_url)` / `::default()` (pub `env`),
  `.body(..)`, `NAME`, `create`.
- `mod`: `DECIDERS`, `get_decider(spec, Option<&Config>) -> Result<Arc<dyn Decider>, DecideError>`.

HTTP goes through `providers::http` (`client(base_url)` for Nemotron and Decisions, `fresh_client` for Jev), so
`providers::http::set_transport` reroutes the deciders too (tests; an app with its own HTTP stack). Keys come from
`providers::base::api_key(config, vendor)` (the environment, then the app's key lookup).

### Swift: `StarlingBrain`

- `Base.swift`: `struct Question` (`Question("risk", "score", "How risky?", levels: 3)`, `Question("target", "choice",
  "Which?", ["a", "b"])`), `struct Answer` (`probabilities: [(String, Double)]?`, `probability(of:)`, `asDict`),
  `protocol Decider: AnyObject, Sendable { var name; var textOnly (default false); func decide(_:text:images:state:
  STPyJSON?) async throws -> [Answer] }` plus `decide(_:text:images:)` with Python's defaults, `enum DecideError
  { malformed(String), value(typeName:message:), other(typeName:message:) }` (`.typeName`, `.message`,
  `.isMalformed`, `.isValueError`, `DecideError.valueError(msg)`), `STDecideBase.addressedToAgent() / target(_:) /
  stepDone() / risk(_ levels = 5) / needsReplan()`, `STDecideBase.perfCounter()`.
- `Local.swift`: `final class LocalDecider` (`answer(_:text:)` synchronous); `STDecideLocal.normalize`, `.stripMarks`,
  `.readings`, `.isRisky` (Python `risky`), `.isImperative`, `.riskLevel(_:_:)`, `.translateLookalikes`,
  `.invisible`, `.lookalikes`, `.pySum`, `.create`; the patterns as `PyPattern` (`.risky`, `.backsOut` (gate:
  `STDecideLocal.backsOut.match(name) != nil`), `.mild`, `.imperative`, `.riskyI18n`, `.riskyI18nPlain`,
  `.imperativeI18n`, `.imperativeI18nPlain`, `.markedSafe`) and their Python text (`.riskyPattern`...).
- `PyUnicode.swift`: `PyUnicode.nfd/nfkd/nfc/nfkc/casefold/lower` (final sigma)/`category`/`combining`,
  `isWord/isSpace/isDigit` (Python's `\w \s \d`), `words` (`findall(r"\w+")`).
- `PyPattern.swift`: `PyPattern(pythonPattern, ignoreCase:)`: Python `re` text translated to ICU so it matches what
  Python matches (`\w \s \d \b` as Python's classes; IGNORECASE as sre's simple-lowercase classes plus
  `re._casefix`, not ICU's full folding; `.`, `$`, `\Z` as Python's; anything else Python-only stops with a
  fatalError). `.search`, `.isSearch`, `.match`, `.fullmatch`, `.sub(repl, s)`, `.icu`. Usable by any port of Python
  patterns.
- `Structured.swift`: `STDecideStructured.validate / levels / levelCount / number / rows / answers(qs, PyValue,
  backend, start) / prompt / dumps / payload / messages / unfence / pyError (any thrown error as the Python exception)
  / create`, `final class StructuredDecider(provider)`.
- `Fake.swift`: `FakeDecider(STPyDict, delayS:)` (`.calls: [FakeDecideCall]`), `STDecideFake.create(_:_:)`,
  `create(environment:)`.
- `Jev.swift`: `JevDecider(model, apiKey:, baseUrl:, openrouter:)` (`.environment` = where a missing key is read),
  `STDecideJev.systemoneQuestions / systemoneAnswers / responseJSON / context / environ / uuid4 / create`.
- `Nemotron.swift`: `NemotronDecider(model, baseUrl:)` (`textOnly` true), `STDecideNemotron.model / create`.
- `OpenAIDecisions.swift`: `OpenAIDecisions(apiKey:, baseUrl:)`, `STDecideOpenAIDecisions.question / create`.
- `Decide.swift`: `STDecide.deciders`, `STDecide.getDecider(spec, config) throws -> Decider`.

HTTP goes through `STProvidersHTTP` (`STProvidersHTTP.transport = stub` reroutes the deciders too).

## Tests (all passing)

Rust (`brain/agent/tests/`):
- `decide_local.rs`, 35 tests: patterns and word lists equal the Python's text; the invisible set over every code
  point; 2,863 texts (every text the Python tests use, every word the patterns spell out) with normalize,
  strip_marks, readings, risky, imperative, BACKS_OUT.match, each pattern's first-match span and risk_level at 8
  levels; 84,199 sweep rows (those words in 20 spellings: case, prefixes, joiners, lookalikes, fullwidth, invisible
  characters, combining marks, Turkish i; and every code point below U+800 plus a sample above, next to risk words);
  test_risk_word_forms.py's 20,000 seeded joiner texts (risky now and before joiners); 6,320 Unicode rows (NFD, NFKD,
  NFC, NFKC, casefold, lower, normalize, strip_marks of every code point they change and random combining
  sequences); 35,797 categories; 44 LocalDecider.decide cases; the builders; and the ported tests of
  test_local_decider.py, test_local_decider_word_forms.py and the decider part of test_risk_word_forms.py.
- `decide_network.rs`, 31 tests: validate, levels, number, answers (68 row sets), rows (22 replies), System One
  tables and 87 replies, Decisions questions, StructuredDecider over 70 scripted replies (the exact messages,
  max_tokens, images), 520 HTTP cases (Jev, Jev through OpenRouter, Nemotron, OpenAI Decisions against a stub
  transport: the request's method, url, headers, timeout and JSON body, and the answers or the exact exception for
  50 replies: statuses, redirects, empty, non-JSON, BOM, invalid UTF-8, deep nesting, NaN, duplicate keys, transport
  errors, missing keys), FakeDecider, the registry over 30 specs; and the ported tests of test_decide_malformed.py,
  the decider parts of test_openai_adapters.py and test_nemotron_decider.py.

Swift (`Tests/StarlingBrainTests/`): `DecideLocalTests.swift` 32 tests and `DecideNetworkTests.swift` 31 tests, on
the same fixtures and the same ports (the sweep in one test). The Swift HTTP test also holds the request body's key
order to the Python's.

The gate-level halves of test_safety_decider_fallback.py and test_nemotron_decider.py (SafetyGate.check with a stub,
text-only or Nemotron decider) are the safety gate's: `gate_tests.py` records every gate call the Python suite
makes, decider answers included. The VoicePipeline half of test_nemotron_decider.py waits for audio/voice (not
ported).

## Differences, and why

- Rust request bodies go through `serde_json::Value` (`providers::http::Client::post` takes one), whose maps sort
  their keys: the same JSON as the Python's, with keys in sorted order. The Swift port sends the Python's order.
- Rust `state` is `serde_json::Value` (sorted keys), so a state dict whose keys the caller did not write in sorted
  order is dumped in sorted order in the structured prompt and in Jev-through-OpenRouter's `state[0]` text. No
  Starling caller passes `state`; Swift's `STPyJSON` keeps the caller's order.
- `Question.levels` is an int and `Answer` fields are typed: Python could hold a non-int `levels` (refused by
  `validate`) or a bool/str score from a third-party decider (the gate's `normalized_score` handles it); here those
  cannot be built.
- httpx's `response.json()` on bytes: UTF-16/32 detection and `surrogatepass` (UTF-8-encoded surrogates accepted) are
  not reproduced; invalid UTF-8 is Python's UnicodeDecodeError with its message; a lone `\ud800` escape reads as
  U+FFFD (neither Rust nor Swift strings can hold one). Nesting deeper than 9,998 is a RecursionError (Python's
  limit moves by a few levels with the stack depth: 9,994 inside asyncio).
- `FakeDecider`: a scripted choice that is not text becomes its `str()`; Rust's `float()` of scripted text accepts
  Python's forms approximately (Swift uses `STPy.float`).
- `uuid4` in Rust is built from std's random hasher seeds (unique, RFC 4122 v4 layout), not the OS's CSPRNG.
- Rust compiles the patterns with fancy-regex (pycompat), which is slow in debug builds: `decide_local` takes about a
  minute on two cores (the sweep is split in four tests).

## Notes for other modules

- `STPy.jsonLoads` (PyCompat.swift) is recursive with no depth limit (a deep reply can overflow the stack) and
  `STPy.repr(Double)` / `STPy.jsonDumps` write floats as Swift's `description`, which differs from Python's `repr`
  for some values (1e15 is "1e+15" in Swift, "1000000000000000.0" in Python). decide reads replies with
  `STProvidersPyjson.loads` (iterative) and writes floats with `STProvidersPyjson.floatRepr`.
- In Swift, a plain `nil` returned from a closure whose result is `STPyJSON?` can become `STPyJSON.null` (STPyJSON is
  ExpressibleByNilLiteral); write `Optional.none`.
