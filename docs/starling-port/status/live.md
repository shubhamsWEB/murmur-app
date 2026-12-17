# live: done

Port of `starling/live/` (Starling @ e369e3e, MIT): `__init__`, `base`, `fake`, `resolve`, `agent`, `openai`, `gemini`,
`qwen`, the realtime path that acts while the user speaks, to Rust (`starling_brain::live`) and Swift
(`Sources/StarlingBrain/Live/`). Every function is held to the Python by one recorded fixture, and Starling's own live
tests are ported to both languages.

Second wave (closing the gaps): `providers/gemini_live.py` (GeminiLiveSession, GeminiLiveProvider) in both languages,
now the default Gemini Live session; a Rust WebSocket client (`live/ws.rs`, tokio-tungstenite with rustls) as the
default transport of the realtime backends, Gemini Live and the Dexter pointer lane; Swift's `Server/Session.swift`
adopting `LiveHost` and starting Live as the Python's `live_start` does; and the session-level tests of test_live.py.

## Files

| Python | Rust (`shell/starling/clients/brain/agent/src/live/`) | Swift (`Sources/StarlingBrain/Live/`) |
|---|---|---|
| `__init__.py` | `mod.rs` (`make_backend`, `make_backend_with`, `DEFAULT_LIVE`, `LIVE_VENDORS`) | `Live.swift` (`STLive`) |
| `base.py` | `base.rs` | `LiveBase.swift` (`STLiveBase`, `Usage`, `LiveEvent`, `LiveBackend`) |
| `fake.py` | `fake.rs` | `LiveFake.swift` (`FakeLiveBackend`, `STLiveFake`) |
| `resolve.py` | `resolve.rs` | `Resolve.swift` (`STLiveResolve`, `Found`, `ProviderGrounder`, `Resolver`) |
| `agent.py` | `agent.rs` | `LiveAgent.swift` (`STLiveAgent`, `LiveAgent`, `LiveHost`, `TurnGuard`) |
| `openai.py` | `openai.rs` | `LiveOpenAI.swift` (`OpenAIRealtimeBackend`, `STLiveOpenAI`, `URLSessionLiveWs`) |
| `qwen.py` | `qwen.rs` (the realtime backend in its Qwen flavor) | `Qwen.swift` (`QwenOmniBackend`, a subclass, as in the Python) |
| `gemini.py` | `gemini.rs` | `LiveGemini.swift` (`GeminiLiveBackend`, `STLiveGemini`) |
| `providers/gemini_live.py` | `src/providers/gemini_live.rs` | `Providers/GeminiLive.swift` (`STGeminiLive`, `LiveSessionConfig`, `LiveSessionState`, `GeminiLiveSession`, `GeminiLiveProvider`) |
| `websockets` (the client the Python imports) | `ws.rs` (`connect`, `Ws`, `connector`, `install_default`, `DexterWs`, `utf8_decode`) | URLSession (`URLSessionLiveWs`, unchanged; binary frames now decoded strictly) |
| `server/session.py` `live_start`'s agent | `start.rs` (`session_factory`, `session_factory_observed`, `default_backend_maker`) | `Server/Session.swift` (`Session.liveAgentFactory`, `LiveAgentSession`, `extension Session: LiveHost`) |

Swift file names avoid the target's existing `Fake.swift`/`Base.swift`/`ProvidersGemini.swift` (wave 1 note).

Recorders: `docs/starling-port/recorders/live.py` → `tests/fixtures/live.json` (3.4 MB) and
`docs/starling-port/recorders/gemini_live.py` → `tests/fixtures/gemini_live.json` (357 KB). Run with the venv's Python,
`-I`, from outside the checkout.

## The fixture (what both ports are held to)

- base: the price tables; Usage total/cost (Python's compensated float `sum`)/add for 60 usages × 9 models;
  `resample_pcm16` over 144 cases (13 rate pairs incl. 24000→7 and 30→2400, PCM of 0-301 samples, odd byte counts, the
  single-byte IndexError); `voiced` over 41 inputs × 6 thresholds (246 checks).
- resolve: `words` ×105 (unicode, Kelvin sign, İ, ligatures, plurals), `candidate_text`/`describe` ×42 candidates
  (non-str titles, None, bools, floats), `match_ax` ×1,352 (3 candidate sets incl. layers, zero/negative sizes, equal
  scores, ordinals, every role word; 5 thresholds) with the 3,780 per-candidate scores, the 5 TypeError/KeyError cases,
  `ProviderGrounder.locate` ×384 (4 coordinate spaces × 4 frame sizes × 24 replies: prompt, messages, max_tokens, token
  counts, the parsed point), `Resolver.find` ×71 (AX hit, no AX, grounder hit/miss/error/(0,0), the choice tier with 13
  chooser answers over 3 candidate sets: the exact question, options with `repr(value[:40])`, probabilities,
  confidence, the 0.4 cut, the 40-option cap), `Found.as_dict`.
- wire: OpenAI Realtime and Qwen: 10 constructions each (url with `urlencode` vs raw, `rstrip("/")`, first-occurrence
  `https://` → `wss://`, session.update with all/no/one tools, speak, transcribe None/""), 10 send scripts each
  (frames, crops, the keep_images chain at 1/2/3, reconnect, audio at 3 rates, text, tool results): **121 text frames,
  compared byte for byte in Swift**; 20 event streams each (65 server frames: deltas, audio, bad base64, transcripts,
  function calls completed/incomplete/non-JSON/list/NaN arguments, response.done usage shapes, errors, bad JSON, a
  list or `null` frame, close codes 1000/1006/4001/none). Gemini: 12 message streams (48 messages: tool calls,
  cancellations under both spellings, voice activity, transcriptions, interrupted tails, thoughts, inline audio,
  interactionStatus, usage, errors, end of session), 6 constructions, the send paths; both `usage_from`s; `make_backend`
  ×16 specs.
- agent: `act_failed` and `_trailing_group` ×470 statuses (the tests' and 400 random strings of quotes, backslashes,
  parentheses and outcome words); `diff_box` ×304 over 80 JPEGs (10 sizes from 1×1 to 300×199, 160-wide, 2×400, gray,
  4:2:2, 4:4:4, progressive; same/small/corner/big/faint changes; 4 thresholds); `_crop` ×20; the frames loop of
  `test_openai_crops_keep_a_full_screen_in_context` at keep_images 1/2/3; 7 LiveAgent runs, 117 steps (tool calls and
  events against the recorder's stub session: replies, emits, acted lines, trace, resolver calls, texts, last act time,
  refs, metrics, decider questions, turns, task calls), the delegate note, `summary` ×5, `frame_gap` ×48.

- gemini_live (`gemini_live.json`): `build_ws_url` ×18 (schemes, versions, ports, paths, a built Bidi URL, IPv6,
  userinfo, empty); `build_setup_message` ×300 (6 configs × 6 thinking levels × 3 tool sets × max_tokens/system/handle,
  `models/` prefix), **byte for byte in both ports** (Rust compares setups with tool schemas as JSON, serde_json orders
  their keys); `_decode_ws_message` ×9 (str, UTF-8 bytes, invalid UTF-8, non-objects, bad JSON, NaN); 25
  GeminiLiveSession scenarios, 100 calls over 47 scripted sockets (setup and its errors, closes with the key in the
  reason, setup timeout and a passed deadline, control fields under both spellings, goAway rotation and a failed one,
  drops with and without a handle, the reconnect budget, the handle TTL, the 1 fps cap with and without wait, barge-in
  cancel with and without VAD, turns with thoughts / inline audio / usage / interactionStatus / interrupted / errors /
  timeouts / cancel after the first delta): each result or exception, the state, connected, last_send_at, the clock,
  the timing marks, **53 text frames byte for byte**, the connect URL/headers/proxy/TLS, callbacks and socket closes;
  11 GeminiLiveProvider.stream scenarios (planner images paced or not, live frames, mic audio, turns, barge-in, a
  resume over two sockets, no key): **30 frames byte for byte**, deltas, state, timing, callbacks.

## Tests (all passing)

Rust: **96** (`cargo test -p starling-brain --test live --test live_behaviour --test gemini_live --test live_ws
--test live_ws_proxy --test live_session`)
- `tests/live.rs`, 20 tests over `live.json` (every case above).
- `tests/live_behaviour.rs`, 39 tests: the ports of test_live.py (match_ax targets and ordinals, voiced and resample,
  usage cost, Gemini events / interaction status and tool cancel / text on the interrupted message / 16 kHz audio,
  OpenAI session update / only completed calls / crops cannot outlive their screen, Qwen arguments.done, the resolver's
  unchanged and unrelated tables / AX poll still finds / wakes on a matching table but uses fresh coordinates (in
  flight and not), the end-to-end run with the fake backend (mic PCM in, two acts at the search field and the second
  result), raw coordinates and unknown refs, draw at found targets and never act, frame pacing, voice only when asked,
  interruption discards the reply (both orders), the discarded reply never runs, the grounder's coordinate space, the
  act_failed tests, stop after a refused confirm / not after typing the words, the batch holds the turn between lines,
  the stop tool cancels the running tool and answers, tool_cancel cancels in flight, the provider disconnect),
  test_live_agent_refs.py (4), test_stream_repeats.py's "a live tool call delivered again runs once",
  test_companion.py's "a delegated task is never a user task", make_backend specs.
- `tests/gemini_live.rs`, 16 tests: 6 over `gemini_live.json` (consts and config defaults, URLs, setups, decodes,
  the session scenarios, the provider scenarios), the 9 Gemini Live tests of test_gemini_providers.py (URL and setup
  payload, planner images paced before the prompt ×3 modes with the clock at each send, audio/frames/rate limit and
  transcription via the provider scenarios, the frame cap after one second, client barge-in cancel, resumption on
  goAway and a socket drop, NON_BLOCKING tools for deeper thinking, the redacted close reason, a failed rotation
  closes the socket, a setup timeout closes it) and "GeminiLiveBackend uses GeminiLiveSession by default".
- `tests/live_ws.rs`, 9 tests against a WebSocket server on 127.0.0.1 in the test (nothing leaves the machine): the
  OpenAI realtime backend over the default connector (Authorization, path, session.update, a delta, close 4001 with
  its reason → "closed (4001)"), an http:// base is InvalidURI, a Gemini Live session over the default connector
  (x-goog-api-key, path, a binary setupComplete, a turn, invalid UTF-8 → UnicodeDecodeError, close 1011 with the key
  in the reason → redacted), the Dexter socket (Bearer key, binary echo, text, close 4003 → ConnectionClosedError
  twice and on send, close 1000 → ConnectionClosedOK, no key → no header), connection refused (an OSError), an open
  timeout (TimeoutError), a 403 upgrade (InvalidStatus), a message over max_size (closed 1009), and Python's
  UnicodeDecodeError texts.
- `tests/live_ws_proxy.rs`, 5 tests against a SOCKS5 proxy, an HTTP CONNECT proxy and a WebSocket server on 127.0.0.1
  in the test: test_live.py's `test_live_uses_system_socks_proxy` (Gemini Live and OpenAI Realtime dial the system
  SOCKS proxy given as macOS reports it, asking it for `live.invalid:443`) and
  `test_loopback_base_url_never_goes_through_the_proxy` (3 sites × 3 loopback URLs: the proxy never sees a request),
  SOCKS5 end to end with a username and a percent-encoded password (SOCKS_PROXY, then ALL_PROXY with local name
  resolution, then NO_PROXY going direct, then a wrong password), HTTP CONNECT end to end with Proxy-Authorization, a
  407 and a dead proxy, and the proxy choice order and `parse_proxy` / Windows `ProxyServer` parsing.
- `tests/live_session.rs`, 7 tests (the 7th: a session with no app factory starts Live itself): the session-level tests of test_live.py on a real `server::session::Session` with
  `live::start::session_factory`: live.start and Esc twice through the protocol with the mic routed to the agent
  (and not buffered), a provider disconnect releasing the session for a restart (live.state on/off/on, "live session
  closed", the backend closed once), a late disconnect cleanup that must not turn off the replacement, scripted
  models' dry-run rule, a missing key keeping the session available for a retry, and startup errors closing the
  backend and hiding a token and proxy passwords (×3, one test because they set environment variables).
- Clippy clean and rustfmt'd (`rustfmt.toml`, 120 columns) for these files.

Swift: **77** (`swiftdev/make.sh live`; the XCTest classes `LiveTests`, `LiveBehaviourTests`, `GeminiLiveTests`,
`LiveSessionTests`)
- `LiveTests.swift`, 17 tests over `live.json`. Wire frames, session updates and tool schemas are compared byte
  for byte with what Python's `json.dumps` sent.
- `LiveBehaviourTests.swift`, 36 tests: the same ports as Rust.
- `GeminiLiveTests.swift`, 17 tests: the same as Rust's `gemini_live.rs` (setups, tool responses and every frame byte
  for byte, the key order being Python's) plus Python's UnicodeDecodeError texts.
- `LiveSessionTests.swift`, 7 tests: Rust's six on `Session` with `Session.liveAgentFactory` (the proxy-password test
  split from the token one).
- `LiveSupport.swift`: the stub session/resolver/decider, a recording WebSocket, a scripted Gemini session and a JPEG
  codec that hands back the pixels Pillow decoded.
- `ServerSessionTests` (18) and `ServerSwiftTests` (17) stay green with Session's changes.

The apps' Live mode (integration.md → "Live mode"): `Tests/MurmurScreenAgentTests/LiveModeTests.swift` (5, run on Linux
against a stub of StarlingClient) and 4 tests in `shell/src-tauri/src/screen_agent.rs` (fake backends, the fake live
model, a fake microphone).

## Public API

### Rust (`starling_brain::live`)

- `base`: `PRICES`, `PRICE_KEYS`, `price`, `DECISIONS_PER_M_INPUT`, `STT_PER_MIN`, `Usage` (`new`, `fields`, `add`,
  `cost`, `total`, `to_value`), `LiveEvent` (`new(kind)` + `with_text/final/call/args/audio/active/usage`; `final_`,
  `args: Value`), `trait LiveBackend` (`name`, `model`, `max_fps`, `audio_rate`, `prefers_crops`, `frames_sent`,
  `reconnects`, `idle_s`, `connect`, `send_audio`, `send_frame`, `send_text`, `send_tool_result`, `events(self: Arc)`,
  `close`; boxed futures, `Result<_, PyErr>`), `LiveEvents`, `BoxFut`, `resample_pcm16`.
- `agent`: `live_prompt()`, `LIVE_PROMPT`, `tools()`, `TOOLS`, `voiced`, `resize_bicubic`, `decode_rgb`, `diff_box`,
  `crop_frame`, `trailing_group`, `act_failed`, `ACT_FAIL`, `RAW_TOLERANCE_PX`, `ref_verbs`, `LiveMetrics`,
  **`trait LiveHost`** (what the agent uses of Session: `now`, `newest_frame`, `wait_frame`, `emit(kind, data)`,
  `emit_media`, `live_turn() -> TurnGuard`, `live_act`, `start(text, user)`, `add_task`, `publish_tasks`, `stop`,
  `recent_tasks`, `describe_task`, `wait_job`, `is_live(agent_id)`, `live_stop_disconnected`), `wait_in_ring` (a
  host's `wait_frame` over a FrameRing), `TurnGuard`, `ToolHandle`, `LiveAgentOptions`, `LiveAgent::new(host, backend,
  resolver, decider, opts) -> Arc<LiveAgent>` with `start`, `close`, `cancel_tools`, `task_handles`, `feed_audio`,
  `end_audio`, `on_event`, `tool`, `dispatch(name, args)`, `resolve_line`, `frame_gap`, `set_frame_gap`,
  `frames_loop`, `summary`, `state()` (trace, metrics, refs, texts), `id`, `loops_done`, `wait_events_loop`.
  `server::session` already implements `LiveHost` against this.
- `resolve`: `words`, `candidate_text`, `describe`, `score_candidate`, `match_ax(target, cands, threshold)` (index and
  score), `splitlines`, `Found`, `trait Grounder`, `ProviderGrounder` (`new(spec, &config)`, `with_provider`,
  `locate_point`, `messages`, counts), `trait TargetFinder`, `Resolver` (`new(ax_query, grounder, frame, chooser,
  elements)`, `find_target`, `choice_options`, `stats_snapshot`, pub `max_choices`, `ax_poll_s`), `AxQuery`,
  `FrameSource`, `Stats`, `found_value`, the role/ordinal/stop tables.
- `fake`: `FakeLiveBackend` (`new(model, script, silence_ms, think_s)`, `put`, `drain`, `results`, `state`,
  `set_max_fps`), `fixture_script`, `create`.
- `openai`: `OpenAIRealtimeBackend` (`new`, `with_flavor`, `url`, `session_update`, `connect_socket`, `send`, `frame`,
  `audio`, `text`, `tool_result`, `parse_event`, `set_ws`, `set_keep_images`, pub `connector`), `Flavor`,
  `RealtimeOptions`, `usage_from`, `b64decode` (Python's non-validating b64decode, its errors), `b64encode`,
  `quote_plus`, the socket: `trait WsConnection`, `WsError::{Closed(code, reason), Other}`, `WsRequest`, `WsConnector`,
  `set_ws_connector`. `qwen`: `QwenOmniBackend::new`, `session_update`, `send_frame`, `create`, constants.
- `gemini`: `GeminiLiveBackend` (`new`, `set_session`, `session`, `parse_message`, `parse_partial`, pub `factory`),
  `GeminiOptions`, `GeminiLiveOptions`, `GeminiSessionParams`, `trait GeminiSession`, `set_session_factory`,
  `usage_from`, `create`, `DEFAULT_BASE_URL`.
- `make_backend(spec, &config, MakeOptions { silence_ms })`, `make_backend_with(spec, key, base_url, opts)`.
- `ws`: `connect(url, &WsOptions { headers, max_size, open_timeout })` → `Ws` (`send(Incoming)`, `recv()`, `close()`;
  send and receive run at the same time), `WsFailure { kind, message, os, close }` (the Python class `websockets`
  raises; `to_py()`), `Incoming::{Text, Binary}`, `connector()` (the default `WsConnector`), `install_default()`,
  `DexterWs` (a `point::DexterConnect`: Bearer key, 1 MiB messages, the 10 s open timeout), `utf8_decode`.
  `openai::WsError::Closed(code, reason)` now carries the reason.
- `start`: `session_factory(make) -> server::session::LiveFactory` (the Python's `live_start` agent),
  `session_factory_observed(make, on_start)`, `default_backend_maker()`, `BackendMaker`, `OnStart`.
- `providers::gemini_live`: `build_ws_url`, `decode_ws_message`, `build_setup_message`, `LiveSessionConfig`,
  `LiveSessionState` (`valid_handle`, `to_value`), `GeminiLiveSession::new(model, key, SessionOptions { base_url,
  config, system_instruction, tools, max_tokens, state, on_audio, on_input_transcription, on_interrupt, clock,
  sleep, connector })` with `connect`, `close`, `reconnect`, `recv_message`, `send_audio`, `send_audio_end`,
  `send_frame`, `send_text`, `send_client_content`, `send_tool_response`, `cancel`, `reset_cancel`, `receive_turn`,
  `state()`, `connected()`, `last_send_at()` (and `impl live::gemini::GeminiSession`), `session_factory()`,
  `GeminiLiveProvider` (`new`, pub `config`/`clock`/`sleep`/`connector`/callbacks/`state`/`timing_cell`,
  `open_session`, `cancel`, `stream_live(messages, images, tools, max_tokens, LiveInputs { audio, frames,
  pace_images })`, `impl Provider`), `create`, the constants.

### Swift (StarlingBrain)

The same shapes: `STLiveBase`, `Usage`, `LiveEvent` (`final`, `args: PyValue`), `protocol LiveBackend`; `STLiveAgent`
(`livePrompt(windows:)`, `LIVE_PROMPT`, `TOOLS`, `voiced`, `resizeBicubic`, `diffBox`, `cropFrame`, `trailingGroup`,
`actFailed`), **`protocol LiveHost`** (as Rust's, `emit(kind, PyValueDict)`, `addTask(PyValue)`, `isLive(LiveAgent)`),
`TurnGuard`, `LiveAgent(host, backend, resolver, decider, cropBelow:…, speak:)` (`start`, `close`, `cancelTools`,
`taskHandles`, `feedAudio`, `endAudio`, `onEvent`, `tool`, `dispatch`, `resolveLine`, `frameGap`, `frameGapOverride`,
`framesLoop`, `summary`, `trace`, `metrics`, `refs`, `answered`, `loopTasks`); `STLiveResolve`, `Found`,
`protocol Grounder`, `ProviderGrounder`, `protocol TargetFinder`, `Resolver`; `FakeLiveBackend`; `OpenAIRealtimeBackend`
(open class, `connector`, `setWs`, `parseEvent`), `QwenOmniBackend`, `LiveWsConnection`, `LiveWsClosed`,
`LiveWsRequest`, `STLiveOpenAI.connector` (default `URLSessionLiveWs`), `LiveWsClosed(code, reason:)`,
`STLiveOpenAI.utf8Decode`; `GeminiLiveBackend`, `GeminiLiveSessionAPI`, `STLiveGemini.sessionFactory` (nil: the port's
`STGeminiLive.makeSession`); `STLive.makeBackend`. `Providers/GeminiLive.swift`: `STGeminiLive` (`buildWsUrl`,
`decodeWsMessage`, `buildSetupMessage`, `makeSession`, constants), `LiveSessionConfig`, `LiveSessionState` (`value`),
`LiveSessionStateBox`, `GeminiLiveSession` (as Rust's, `connect(timing:)`, `sendAudio(_:rate:)`, `receiveTurn(timing:)`
an `AsyncThrowingStream` that runs only as it is read, as the Python generator), `GeminiLiveProvider` (`streamLive(...,
audio:, frames:, paceImages:)`, `openSession`, `cancel`, `create`). `Server/Session.swift`: `extension Session:
LiveHost`, `LiveAgentSession`, `Session.liveAgentFactory(makeBackend:onStart:)` (used when `SessionEnv.live` is nil),
`Session.LiveBackendMaker`.

## For the integration

- Both sessions start Live by themselves now: Rust `server::session`'s `live_start` uses
  `live::start::session_factory(default_backend_maker())` when `SessionEnv.live` is unset, Swift's `Session` uses
  `Session.liveAgentFactory()`.
- Rust's realtime backends and Gemini Live open their socket with `live::ws::connector()` unless the app set one
  (`set_ws_connector`) or the backend has its own; the Dexter pointer lane gets `live::ws::DexterWs` as its
  `DexterConnect` (pass it where the session opens the pointer lane). TLS is rustls with ring and the platform's
  verifier, as reqwest's; the process's installed CryptoProvider is used when there is one. The system proxy is
  honoured (below).
- Gemini Live works end to end in both languages through `GeminiLiveSession` (no factory needed), and
  `providers::get_provider("gemini-live:…")` / `STProviders.getProvider` now make a `GeminiLiveProvider`.
- The apps' Live mode (Mac and Windows) is described in `integration.md` → "Live mode".
- Swift decodes and encodes frames with the client's codec (`STCaptureGate.codec`); without one the frame loop skips
  every frame (as the Python skips a frame Pillow cannot open).

## Different from the Python, and why

- JSON: Rust events carry `serde_json::Value` (sorted keys): the realtime messages are written in the Python's order
  except a tool's JSON schema and a tool result dict, which are the same JSON with keys sorted (tested semantically;
  Swift is byte for byte). A NaN or infinity in a model's tool arguments becomes null in Rust (serde_json cannot hold
  it); Swift's PyValue keeps it, as Python does (the fixture writes it as null, and the Swift test reads it so).
- A text field the server sends as another JSON type (`"delta": 5`) becomes its `str()`; the Python carries the object
  (and the agent then fails on it).
- Tool arguments of the wrong type: the common cases raise what the Python raises (`'int' object is not
  subscriptable`, `KeyError: slice(None, 12, None)`, `'NoneType' object has no attribute 'strip'`, an unexpected
  keyword, `argument after ** must be a mapping`). A non-str `target` fails before reaching the resolver (the Python
  hands it over and the resolver raises); a non-str `question` is used as its `str()`; Rust's `add_task` takes the
  `str()` of a non-str text (Swift passes the value).
- A candidate's `role` is compared as text (the clients always send a string); numbers are int/float/bool as Python
  compares them.
- Rust crops are encoded with this crate's JPEG encoder (not libjpeg's bytes; same quality); decoding is
  libjpeg-turbo-exact (`capture::jpeg`), with zune-jpeg for progressive JPEGs (the progressive fixture is the one image
  whose gray differs by rounding; `diff_box` is held to Pillow's own decoded pixels).
- asyncio cancellation is a flag the tool task races (Rust: `select!`; Swift: a cancellation-aware race), so a call
  cancelled while it awaits answers "stopped by the user" or stays silent (tool_cancel) exactly as the Python; a
  cancel arriving during the final reply send does not interrupt that send. In Swift the pumps race their waits the
  same way, so `close()` never hangs on a backend whose stream ignores cancellation (the abandoned wait finishes on
  its own), and a cancelled `Resolver.find` throws CancellationError (asyncio's CancelledError).
- The WebSocket client's proxy (Rust `live/proxy.rs`): `websockets`' order first, `WSS_PROXY`/`WS_PROXY`, then
  `SOCKS_PROXY` (an `http://` value meaning `socks5h://`, as macOS reports it), then Windows' system SOCKS setting
  (`ProxyServer`'s `socks=`), then what reqwest's `system-proxy` feature reads through hyper-util's
  `Matcher::from_system`: `HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY`, `NO_PROXY`, the Windows Internet Settings and
  macOS's system configuration. Python's urllib reads the environment and the OS the same way, except that it never
  reads `ALL_PROXY` (websockets ignores the `all` key) and it reports a Windows SOCKS setting as `socks://`, which
  websockets then rejects: here ALL_PROXY counts and the Windows SOCKS setting is used as `socks5h://`. Tunnels:
  SOCKS5 / SOCKS5h (with username and password), SOCKS4 / 4a, HTTP CONNECT and HTTPS CONNECT (TLS to the proxy),
  `Proxy-Authorization: Basic` from the URL's credentials. Errors are websockets' (`InvalidProxy`, the dial's
  OSError, `ProxyError: failed to connect to SOCKS proxy`, `InvalidProxyStatus: proxy rejected connection: HTTP
  407`, `InvalidProxyMessage`). A loopback host (`config::ws_proxy`) and the Dexter lane connect directly, as the
  Python's `proxy=None`. Swift's URLSession socket keeps the system proxy unless the host is loopback, as before.
  The Windows registry read (`windows-registry`) is type-checked only by the code's shape here: the
  `x86_64-pc-windows-msvc` check of this crate cannot build `ring` without the Windows SDK; its parsing
  (`windows_socks_setting`) is tested on Linux.
- Close codes and reasons, `ConnectionClosedOK` (1000/1001) / `ConnectionClosedError`, "no close frame received or
  sent" (1006), the close frame's text (`1007 (invalid frame payload data) reason`), the answering close frame,
  InvalidURI for a non-ws scheme, InvalidStatus, open timeouts and the OSError subclasses follow `websockets`; a
  message over max_size closes with 1009 as `websockets` does.
- GeminiLiveSession: the socket's timeouts (setup, receive) are real time, as asyncio's; the clock and the sleep are
  the session's (the recorder patches `asyncio.sleep` and passes a clock, and so do the tests). Swift's
  `receiveTurn` processes one server message per read, so the deltas of one message are handed over after the whole
  message is read (the same deltas, callbacks and state; only the moment `done` is marked moves).
- Session-level tests not ported: the pending live confirmation blocking every other action, the live act blocking
  another turn, a command started during connect, the cancelled delegate finished on close/disconnect, the stop tool
  cancelling a delegated job then a follow-up action, and the AX-table wake-up on a real session. They patch
  `Session.emit`/`ax_query`/`FakeLiveBackend.connect` and FixtureApp's gate; their agent-side behaviour is covered by
  the stub-session ports in `live_behaviour` / `LiveBehaviourTests`. Swift's `LiveHost.liveTurn()` takes the turn from
  any task (owner: the job, else the running task), reading the session's fields as the rest of `Session` does (it is
  driven from one task at a time).
