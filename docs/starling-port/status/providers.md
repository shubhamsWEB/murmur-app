# providers: done

Port of `starling/providers/` (Starling @ e369e3e, MIT): the registry, base, _http, fake, anthropic, gemini,
openai_responses, openai_compatible, openrouter, deepseek and vercel, to Rust (`starling_brain::providers`) and Swift
(`Sources/StarlingBrain/Providers/`). chatgpt (the Codex app-server client), gemini_computer_use and openai_realtime
have since been ported to both (below). Only gemini_live is left, to the live wave (status/live.md); the registry
answers "not available in this build" for it until then. Murmur's own vendors `sarvam:<model>` and
`murmur-cloud:<model>` are added in both languages (Murmur additions, below).

All tests pass: Rust in the shared crate (`cargo test -p starling-brain`), Swift in the shared Linux dev package
(`swiftdev/make.sh providers`, `swift test --filter StarlingBrainTests.Providers`). Clippy and rustfmt clean for these
files.

## Files

| Python | Rust (`shell/starling/clients/brain/agent/src/providers/`) | Swift (`Sources/StarlingBrain/Providers/`) |
|---|---|---|
| `__init__.py` | `mod.rs` | `Providers.swift` (`STProviders`) |
| `base.py` | `base.rs` | `ProvidersBase.swift` (`STProvidersBase`) |
| `_http.py` | `http.rs` | `HTTP.swift` (`STProvidersHTTP`) |
| `fake.py` | `fake.rs` | `ProvidersFake.swift` (`STProvidersFake`, `FakeProvider`) |
| `anthropic.py` | `anthropic.rs` | `Anthropic.swift` |
| `gemini.py` | `gemini.rs` | `ProvidersGemini.swift` |
| `openai_responses.py` | `openai_responses.rs` | `OpenAIResponses.swift` |
| `openai_compatible.py` | `openai_compatible.rs` | `OpenAICompatible.swift` |
| `openrouter.py` | `openrouter.rs` | `OpenRouter.swift` |
| `deepseek.py` | `deepseek.rs` | `DeepSeek.swift` |
| `vercel.py` | `vercel.rs` | `Vercel.swift` |
| `chatgpt.py` | `chatgpt.rs` | `ChatGPT.swift` (`STProvidersChatGPT`, `ChatGPTProvider`, `CodexClient`) |
| `gemini_computer_use.py` | `gemini_computer_use.rs` | `GeminiComputerUse.swift` |
| `openai_realtime.py` | `openai_realtime.rs` | `OpenAIRealtime.swift` |
| (Murmur's: Sarvam, Murmur Cloud) | `sarvam.rs` | `Sarvam.swift` (`STProvidersSarvam`, `SarvamProvider`) |
| (Python's `json` and `str()` as the adapters use them) | `pyjson.rs` | `PyValue.swift` (`PyValue`, `STProvidersPyjson`) |

Swift file names: SwiftPM needs unique file names in a target. `Decide/Base.swift` exists and live/ has base.py,
fake.py and gemini.py too, so these three are `ProvidersBase.swift`, `ProvidersFake.swift`, `ProvidersGemini.swift`.

Recorders: `docs/starling-port/recorders/providers_scenarios.py` → `tests/fixtures/providers_scenarios.json` (923
scenarios: every adapter × 8 conversations × 0/1/2 frames × tool lists, config shapes, base URLs, missing keys, the
registry's errors, and every recorded stream sample of the Python tests plus sweeps, each body also cut at 1-64 bytes);
`providers_helpers.py` → `providers_helpers.json` (json.loads ×605, httpx lines ×102, sse_json ×138,
_safe_error_text ×168, _event_reason ×16, URL host/origin ×16, default_thinking ×39, tool_call_line ×32, is_ollama
×16, unreliable ×1200, demo ×10, fake streams ×360, fake create ×264).

## Tests

- Rust (`brain/agent/tests/`): `providers_scenarios.rs` (1 test over the 923 scenarios: requests by method, URL,
  headers and JSON body; chunks; error class and message; timing marks and tokens; Gemini's thinking after),
  `providers_helpers.rs` (14), `providers_behaviour.rs` (10: lazy streams, Gemini's cancelled fallback, the pool per
  base URL and runtime, loopback without proxy, the fake's timing, post_json, list_models, transport errors through
  `redact::error_text`, the app's key lookup, a vendor name of the app's own), `providers_net.rs` (1: reqwest against
  a local server), lib unit tests in the modules (9), `chatgpt.rs` (11, below), `sarvam.rs` (7, below).
- Swift (`Tests/StarlingBrainTests/`): `ProvidersScenariosTests` (1 over the 923 scenarios, bodies compared byte for
  byte with what httpx sent), `ProvidersHelpersTests` (14), `ProvidersBehaviourTests` (9, including URLSession against a
  local server: loopback skips the proxy, a remote URL uses `http_proxy`, SSE as written, no redirects,
  ConnectError naming the host), `ProvidersFixtures.swift` (loader and stub transport), `SarvamTests` (6, below).
- The registry tests compare the Python's "unknown provider vendor ...; known: ..." and "unknown decider ...; known:
  ..." messages with Murmur's vendor and decider names added to the list (`providers_scenarios`, `decide_network`, and
  their Swift twins).
- `providers_net.rs` needs a TLS crypto provider in the test binary (reqwest is built `rustls-no-provider`, as
  murmur-shell builds it). Without one it says so and checks nothing; with
  `rustls = { version = "0.23", default-features = false, features = ["ring", "std"] }` under `[dev-dependencies]` and
  `let _ = rustls::crypto::ring::default_provider().install_default();` before `run`, it passes (checked in a scratch
  copy of the crate). Cargo.toml isn't mine, so the line is not added.

## Rust API (`starling_brain::providers`)

- `trait Provider: Send + Sync { name() -> String; supports_images(); supports_audio_in(); coordinate_space() ->
  Option<String> (default None); timing() -> Option<StreamTiming> (default None); stream<'a>(&'a self, messages: &'a
  [Message], images: &'a [Frame], tools: &'a [ToolSpec], max_tokens: i64) -> TextStream<'a> }`. Python defaults: `&[]`,
  `&[]`, 800. Hold as `Arc<dyn Provider>`.
- `TextStream<'a>` = pinned boxed `Stream<Item = Result<StreamChunk, StreamError>> + Send`: nothing is sent before the
  first poll; dropping it closes the request (`aclose()`).
- `StreamChunk::{Text(String), Delta(Delta)}` (`.text()`, `.as_delta()`, `.into_text()`); `Delta { text, offset,
  attempt }`.
- `StreamError::{Provider(ProviderError), Http(HttpError), Python { type_name, message }}` with `.type_name()`
  (`type(exc).__name__`), `.message()` (`str(exc)`), `.host()` (the request's host), `.is_provider_error()`; feed
  `redact::error_text(e.type_name(), &e.message(), e.host(), limit)`. `ProviderError::new(msg)` redacts.
- `StreamTiming { request_start, headers_at, first_token_at, done_at, input_tokens, output_tokens }`, `TimingCell`.
- `base::set_key_lookup(Some(Arc<dyn Fn(&str) -> Option<String> + Send + Sync>))`, `base::app_key(vendor)`,
  `base::api_key(&config, vendor)` (environment first, as the Python; the app's key after).
- `base::generator` / `base::text_stream`: async generators without macros (`co.yield_(v).await`).
- `http`: `client(base_url) -> Client` (`.post(url, &headers, &json, Option<Timeout>)`, `.get`, `.stream`,
  `.request`, `.trust_env()`, `.same()`), `fresh_client(timeout)`, `aclose_all()`, `post_json(url, &headers, &payload,
  base_url, Option<f64>) -> Result<Value, StreamError>`, `sse_json(url, headers, payload, Option<&TimingCell>,
  base_url)`, `safe_error_text(body, limit)`, `safe_error_text_of(&Py, limit)`, `origin(url)`, `host_of(url)`,
  `USER_AGENT`, `DEFAULT_TIMEOUT`, `Timeout`, `HttpError { kind: HttpErrorKind, message, host }`, `Request`,
  `Response`, `FullResponse` (`.json()` serde Value, `.json_py()`, `.raise_for_status()`), `Utf8Decoder`,
  `LineDecoder`, `trait Transport`, `set_transport(Some(Arc<dyn Transport>))` (tests, or the app's own HTTP stack),
  `ReqwestTransport`.
- `pyjson`: `loads(text)`, `loads_bytes`, `Py`, `PyDict`, `py_str`, `py_repr`, `float_repr`, `PyErr`, `to_value`,
  `from_value`.
- Registry: `get_provider(spec, Option<&Config>) -> Result<Arc<dyn Provider>, String>` (Err = the ValueError),
  `build(spec, config) -> Result<Built, String>` (the concrete adapter: `Built::Gemini(g)` etc.), `VENDORS`,
  `vendor_module`, `known_vendors`, `register_vendor(alias, module)`, `unregister_vendor(alias)`.
- Adapters: `AnthropicProvider`, `GeminiProvider` (`thinking()`), `OpenAIResponses`, `OpenAICompatibleProvider`
  (`headers()`, `payload()`, `stream_with`), `OpenRouterProvider`, `DeepSeekProvider`, `VercelProvider`
  (`request()`; the three deref to `OpenAICompatibleProvider`), each module's `create(model, &config)` and its Python
  functions (`anthropic::build_payload`, `gemini::default_thinking`, `openai_responses::{image_part, inputs,
  _event_reason}`, `openai_compatible::{is_ollama, build_payload}`, `openrouter::list_models`,
  `vercel::tool_call_line`), `FakeProvider` (`new`, `scripted`, pub `chunk`, `delay_s`, `first_token_s`,
  `unreliable_seed`, `restart_after`, `calls()`), `fake::{unreliable, PyRandom, create, _demo_script}`.

## Swift API (StarlingBrain)

- `protocol Provider: AnyObject, Sendable { name; supportsImages; supportsAudioIn; coordinateSpace: String? (default
  nil); timing: StreamTiming? (default nil); stream(_:images:tools:maxTokens:) -> AsyncThrowingStream<StreamChunk,
  Error> }` plus overloads with Python's defaults (`stream(msgs)`, `stream(msgs, images:)`, `...maxTokens:`).
- `StreamChunk` (`.text`, `.asDelta`), `Delta`, `ProviderError`, `HTTPError` (`kind: HTTPErrorKind`), `PyException`,
  `PyJSONDecodeError`: all adopt `STPyError`, so `STRedact.errorText(error)` reads them as Python reads the exception.
- `StreamTiming`, `TimingCell`; `STProvidersBase.keyLookup` (`(String) -> String?`, the app's), `.appKey`,
  `.apiKey(config, vendor)`, `.generator { yield in ... }`, `.tokens`.
- `STProvidersHTTP`: `client(baseUrl) -> HTTPClient` (`post(url, headers:, json: PyValue, timeout:)`,
  `post(url, headers:, body: STPyJSON, timeout:)`, `get`, `stream`, `request`, `same`), `freshClient`, `acloseAll`,
  `postJson(url, headers:, payload: STPyJSON, baseUrl:, timeout:) -> STPyJSON`, `postJsonValue` (PyValue),
  `sseJson`, `safeErrorText(body, limit:)`, `safeErrorText(of:limit:)`, `origin`, `host`, `userAgent`,
  `defaultTimeout`, `transport` (set a `HTTPTransport` for tests or the app), `URLSessionTransport`, `HTTPTimeout`,
  `HTTPRequest`, `HTTPResponse` (`lines()`, `aread()`), `HTTPFullResponse` (`json()` STPyJSON, `jsonValue()`,
  `raiseForStatus()`), `UTF8Decoder`, `LineDecoder`.
- `PyValue` / `PyValueDict` (Python's values, ordered dicts, big ints kept), `STProvidersPyjson.loads`, `.dumps`
  (httpx's body), `.floatRepr`, `.from(STPyJSON)`, `.toPyJSON`.
- `STProviders.getProvider(spec, config) throws -> Provider` (`STPyValueError`), `.vendors`, `.registerVendor`,
  `.unregisterVendor`, `.vendorModule`, `.knownVendors`.
- Adapters as classes (`AnthropicProvider`, `GeminiProvider` with `thinking`, `OpenAIResponses` with `environment`,
  `open class OpenAICompatibleProvider` subclassed by `OpenRouterProvider`, `DeepSeekProvider`, `VercelProvider` as in
  the Python), `FakeProvider`, and the module enums `STProvidersAnthropic`, `STProvidersGemini`,
  `STProvidersOpenAIResponses` (`imagePart`, `imagePartJSON`, `inputs`, `_eventReason`), `STProvidersOpenAICompatible`
  (`isOllama`, `buildPayload`), `STProvidersOpenRouter` (`listModels`), `STProvidersDeepSeek`, `STProvidersVercel`
  (`toolCallLine`), `STProvidersFake` (`unreliable`, `_demoScript`, `create(model, config, environment:)`),
  `PyRandom`.

## Murmur additions

- Keys from the Keychain / Credential Manager: the app sets `set_key_lookup` / `STProvidersBase.keyLookup`; every
  adapter takes the environment variable first (as the Python), then the app's key. OpenAI Responses reads its key at
  call time, as in the Python.
- Sarvam and Murmur Cloud are built in, next to the Python's table (`sarvam::VENDORS` / `STProvidersSarvam.vendors`,
  which `register_vendor` cannot take over): see "Sarvam and Murmur Cloud" below. An app may still add a vendor name
  of its own for an adapter: `register_vendor("acme", "openai_compatible")` / `STProviders.registerVendor(...)`, then
  `base_urls["acme"]` and `key_envs["acme"] = []` (tested).
- For the integration: keys handed by the app are not in the environment, so `redact` does not scrub them by value
  (their shapes still are). Hand them to redact too (Swift: `STRedact.environment`; Rust: an `Env`/hook in redact).

## Sarvam and Murmur Cloud (`sarvam:<model>`, `murmur-cloud:<model>`)

Planner specs `sarvam:sarvam-105b` and `murmur-cloud:sarvam-105b` (an empty model is `sarvam-105b`, Murmur's default),
and the decider specs `sarvam[:<model>]` and `murmur-cloud[:<model>]` (`structured:` over the same provider, named
`structured:sarvam:sarvam-105b`). Built on the OpenAI-compatible adapter (Rust `SarvamProvider` wraps
`OpenAICompatibleProvider`; Swift subclasses it).

- Request: the one Murmur's command router sends today (`ChatCompletions.sarvam` / `.cloud` in
  Sources/AgentKit/Router.swift, `Router::Sarvam` / `Router::Cloud` on Windows). `POST <base>/chat/completions` with
  `authorization: Bearer <key or token>`, `reasoning_effort: "none"` (config `reasoning_effort` replaces it), and the
  adapter's own fields (`stream`, `max_tokens`, `temperature: 0.2`, `stream_options.include_usage`; Murmur Cloud adds
  `include_usage` itself and caps `max_tokens` at 4096). A 400 whose error mentions reasoning (a model that always
  reasons) is asked again once without `reasoning_effort`, and that step is remembered for the vendor and model for
  the rest of the run, as Murmur's `reasoningSteps` do. Any other error is the adapter's (`HTTP <status> from <host>:
  <Sarvam's message>`).
- Where: `sarvam` → `https://api.sarvam.ai/v2`; `murmur-cloud` → `https://cloud.usemurmur.live/sarvam/v2`. Another
  server (Murmur's `murmurCloudURL`): `STARLING_MURMUR_CLOUD_BASE_URL` or `base_urls["murmur-cloud"]`, ending in
  `/sarvam/v2`, checked as every base URL is (https unless loopback).
- Key: config `key_envs[vendor]` when it names some; else `SARVAM_API_KEY` / `MURMUR_CLOUD_TOKEN`; else the app's key
  lookup for the vendor name, which matches Murmur's Keychain accounts (`sarvam`, `murmur-cloud`, the sign-in token).
  None: "no Sarvam API key (add it in Murmur's settings or set SARVAM_API_KEY)" / "not signed in to Murmur Cloud (sign
  in in Murmur's settings)", before anything is sent.
- **Screenshots: never. The model gets element text only.** Sarvam's chat models read text (Murmur: "OpenAI's models
  look at pictures; Sarvam's text models don't"), so `supports_images()` is false and every frame the brain hands
  over is left out of the request; the last user message gets one line saying no screenshot is attached and to work
  from the text (`TEXT_ONLY_NOTE`). What the planner reads is the turn's text: the task, notes and feedback, and the
  element table (the app's accessibility elements as `#N` with their `@` positions) when the client sends one. In an
  app with no accessibility table (a canvas, a game, most of a web page's pixels) it has nothing to see and can only
  say so. The brain loop and prompt (not this module) still don't read `supports_images`: the system prompt keeps
  saying "coordinates are pixels in the attached screenshot". Worth a follow-up there: with a text-only provider,
  prefer the element commands and say the positions come from the list.
- Decider: `StructuredDecider::text_only()` / `.textOnly` is now `!provider.supports_images()` (false for every adapter
  the Python has, so nothing changes there; true for Sarvam), so the safety gate keeps its offline check as a floor
  when Sarvam decides, as it does for Nemotron.
- Tests (stub transport, made-up keys from a test key lookup or a test `Env`, never the network or a real key):
  Rust `tests/sarvam.rs` (7: the registry and base URLs, the exact request body with frames left out, Murmur Cloud's
  token and its Sarvam-shaped 429, the missing-key errors, the reasoning fallback and its memory, other errors not
  retried, the decider, and a dry-run session that plans `press cmd+t` / `done` through `sarvam:` with no image in
  any request); Swift `SarvamTests` (6, the same less the session).

## ChatGPT plan (`chatgpt:` / `codex:`)

`providers/chatgpt.rs` ports chatgpt.py whole: finding a trusted Codex CLI (owner and mode checks on each folder and
the file, the install folders, then absolute PATH folders, or `codex_bin` / `STARLING_CODEX_BIN`), the trimmed child
environment, `codex login status`, feature and MCP-server checks before launch, `codex app-server` over JSON-RPC
(one process per argv and workdir, shared by every turn, closed by `close_all`), one thread per turn with the single
`starling_commands` tool, approvals cancelled, and the stream's deltas, retries, token usage and errors as the Python.
`Provider::warm()` starts the app-server, so `Session::warm_provider` warms Codex for real. Tests: `tests/chatgpt.rs`
(11: the helpers and 24 conversations held to `tests/fixtures/chatgpt.json` from `recorders/chatgpt.py` with an
in-memory app-server; on Unix, the CLI search, ownership refusals, the environment, and Starling's own stub app-server
`tests/chatgpt_support/codex_stub.py` in every mode, one process for many turns, and a dry-run session planning
through it). Swift: `Providers/ChatGPT.swift`, the same shape (a `ChatGPTTransport` peer, `ChatGPTProcessTransport` on
Foundation's `Process`, `CodexClient` with a reader task, one shared client per command line, `closeAll`), held to the
same fixture by `Tests/StarlingBrainTests/ChatGPTTests.swift` (10: the helpers, the 24 conversations against an
in-memory Codex, the CLI search, ownership refusals, the trimmed environment, and the stub app-server in every mode and
for many turns with the warm-up). The Swift `Provider` protocol gained `warm()` (default: nothing), and the Swift session
now starts it for `chatgpt` / `codex` planners at `session.create` and cancels it at `close`, as the Rust session does.

## Gemini Computer Use (`gemini-computer-use:<model>`)

Both ports: `action_to_lines` (every Gemini action to command lines, 0-999 grid to screenshot pixels, safety decisions
and anything unsupported as `say` lines), `build_payload`, the key aliases, and the stream (text buffered into `say`
lines, function calls as lines, usage, the one retry without `thinkingConfig` after an HTTP 400, after which the level
stays off). The model's arguments are read as `json.loads` gives them, so a wrong type behaves as in the Python.
Recorder `recorders/gemini_computer_use.py` → `tests/fixtures/gemini_computer_use.json` (945 action cases on macOS and
Windows, 90 payloads, 32 streams over a fake httpx transport). Rust `tests/gemini_computer_use.rs` (5), Swift
`GeminiComputerUseTests` (5; bodies byte for byte as httpx sent them). Differences: an int too big for a float in a
coordinate (Python's OverflowError) reads as invalid; a 0-width frame for the scroll centre is a `say` line where Python
raises.

## OpenAI Realtime (`openai-realtime:<model>`, `realtime:<model>`)

One turn per WebSocket, text out, audio in (PCM16 at 24 kHz). Rust `providers::openai_realtime::OpenAIRealtime`
(`stream` is the Provider's; `stream_audio(..., audio)` takes the utterance as a stream of chunks), Swift
`OpenAIRealtime` (`stream(..., audio: AsyncStream<Data>?)`). The socket is the live module's, reused rather than
duplicated: Rust `live::openai::{WsConnection, WsRequest, WsConnector, ws_connector}` and `live::ws::connector`
(tokio-tungstenite), plus its `b64encode` and `quote_plus`; Swift `LiveWsConnection`, `LiveWsRequest`,
`STLiveOpenAI.connector` (URLSession) and `quotePlus`. Nothing under live/ was changed. Recorder
`recorders/openai_realtime.py` → `tests/fixtures/openai_realtime.json` (70 cases: messages, frames, tools, audio,
base URLs, models, keys, and the server's events and errors), every frame compared byte for byte: Rust
`tests/openai_realtime.rs` (2), Swift `OpenAIRealtimeTests` (2). Differences: websockets' ConnectionClosed text is
approximated ("received <code>; then sent <code>", or "no close frame received or sent" for 1006); a non-str delta is
yielded as its `str()`.

## Different from the Python, and why

- JSON: a lone surrogate from a `\ud800` escape reads as U+FFFD (Rust and Swift strings cannot hold one); the nesting
  limit is fixed at 9998 (Python's from a shallow stack) and needs no stack. Token counts keep ints only (Python keeps
  whatever the server sent, a float or NaN included). A non-str text delta (`"delta": 5`) is yielded as its `str()`
  where Python yields the object (and the brain then fails on it).
- Rust request bodies are serde_json without `preserve_order`: the same JSON as Python's, keys in sorted order on the
  wire. Swift bodies are byte for byte httpx's. Rust `ToolSpec.parameters` (types.rs) is a serde Value, so a tool's
  `properties` order there is alphabetical: `vercel.tool_call_line` follows it (the brain passes no tools today).
- Transport: Rust has connect + read time for the response headers and the read timeout per body read (reqwest has no
  write or pool timeout); Swift has URLSession's idle timeout (the read timeout, which also bounds the connect). No
  `accept-encoding` from reqwest; URLSession adds its own and decompresses. OpenAI Responses sends no Starling user
  agent (Python sends httpx's). The Rust pool is per base URL and tokio runtime; the Swift one per base URL. The Swift
  stream reads ahead into its buffer (the Python generator reads one chunk per `anext`). macOS proxy bypass for
  loopback uses `connectionProxyDictionary` (HTTPEnable/HTTPSEnable off): checked on Linux only.
- `instantiate()` (reflection over a module's classes) is not ported: each registry is a match; decide has its own.
- `STARLING_FAKE_UNRELIABLE` with a non-decimal digit (`"²"`, where Python's `isdigit()` passes and `int()` raises) is
  ignored instead of failing.

## Names for the rename (chatgpt, sarvam and the providers added since; anything not the plain word)

- chatgpt.rs: the tool name `starling_commands` (sent to Codex and read back), the env var `STARLING_CODEX_BIN`, the
  app-server `clientInfo.name` and `serviceName` `"starling"`, and the work folder `~/.starling/chatgpt-workdir`
  when the config has no `data_dir` (a path on disk). The plain word is in its user-facing texts (the tool description
  and preamble, the install and MCP errors, "not supported by Starling").
- ChatGPT.swift: the same names as chatgpt.rs.
- gemini_computer_use.rs / GeminiComputerUse.swift and openai_realtime.rs / OpenAIRealtime.swift: none.
- sarvam.rs / Sarvam.swift: the env var `STARLING_MURMUR_CLOUD_BASE_URL` (the config's `STARLING_<VENDOR>_BASE_URL`
  rule). Nothing else.
