# server (Rust): status

**Done, written by foundations-rust.** `server/session.py`, `server/dispatch.py` and `server/routines.py` are ported
into `shell/starling/clients/brain/agent/src/server/` (crate `starling-brain`), with the session running on the real
planner loop (`brain/loop.rs`) through `dispatch::loop_factory`. All tests pass; `cargo clippy -p starling-brain
--all-targets` is clean for these files (also for `x86_64-pc-windows-msvc`); rustfmt (edition 2024) is clean.

## Modules

| Python | Rust | Tests (all passing) |
|---|---|---|
| server/session.py | `src/server/session.rs` | `tests/server.rs` (6; `server.json`), `tests/server_flows.rs` (14), `tests/server_loop.rs` (3) |
| server/dispatch.py (incl. `SessionBrain`) | `src/server/dispatch.rs` | same files |
| server/routines.py | `src/server/routines.rs` | `tests/server.rs` (catalog, match, handoff) |
| server/__init__.py (`Hub.websocket` only) | `src/server/mod.rs` (`connection`) | `tests/server_flows.rs` |
| mcp/__init__.py | `src/mcp.rs` (+ `src/mcp_tools.json`, recorded) | `tests/mcp.rs` (4; `mcp.json`) |
| cli.py (what starting a brain for the app uses) | `src/cli.rs` | `tests/cli.rs` (4; `cli.json`) |

Test counts now: server.rs 6, server_flows.rs 15, server_loop.rs 5, mcp.rs 4, cli.rs 4 (34, all passing).

Fixture: `tests/fixtures/server.json` (766 KB), from `docs/starling-port/recorders/server.py`: the helpers (hints,
insert text, failure messages, `_point`, `cli._key_vendor`, `recoverable`, `_cmd_serial`, `client_to_session`,
`scripted`, `MissingKey`, `_reported_name`, `WireGate.reported_held`, `target`, `stale`, `crop_png`'s decoded pixels),
routines (catalog, match, handoff), and sessions fed messages that need no planner (16 `session.create` cases; frames
and `media.frame.meta`; push-to-talk audio; every other event type, malformed ones included; control `call`s), each
message checked for the events sent, the exception and the session's fields after it.

## How the app uses it

```rust
let env = SessionEnv {
    // The planner loop, with the Dexter pointer lane (pass the app's WebSocket connector; None: no lane at all).
    brain: Some(starling_brain::server::dispatch::loop_factory(Some(dexter_lanes(Some(app_ws_connect))))),
    stt: Some(Arc::new(|cfg| Ok(murmur_stt(cfg)))),                       // Murmur's speech-to-text (audio::stt::STT)
    live: Some(live_factory),                                             // optional: builds a LiveAgent
};
// One client connection: the same messages as the WebSocket protocol, over channels.
starling_brain::server::connection(cfg, env, incoming_rx, outgoing_tx).await
```

- `connection` is `Hub.websocket`: first message `session.create` within 10 s (else `Err(INVALID_CREATE)`), then every
  message to `Session::receive`; refusals become `error` events (`dry_run_only`, `missing_key`, `bad_event`).
- `Incoming::{Text, Binary}` in, `Outgoing::{Text, Binary}` out (text: the JSON event; binary: `>BdI` header + payload).
- `Session` (a cloneable handle): `new(cfg, Some(tx), env)`, `create`, `receive`, `media`, `start(text, StartOptions)`,
  `stop(notify)`, `close`, `call(op, args)` (the MCP control ops), `live_start/live_stop/live_act/live_turn`,
  `insert_answer`, `publish_tasks`, `describe`, `label`, `emit`, `emit_media`, `request/resolve`, `validate_mode`,
  `scripted_ok`, `brain(...)`, `history/remember`, `turn_busy/idle`, `require_key`, accessors (`cfg`, `clock`,
  `ring`, `tasks`, `elements`, `held`, `telemetry`, `with_state`). `Session` implements live/agent.rs's `LiveHost`;
  `LiveAgentSession` wraps a `LiveAgent` as the session's `LiveSession`.
- Helpers (pub): `memory_hint`, `history_hint`, `insert_text`, `transcription_error`, `point_of`, `failure_message`,
  `failure_note`, `key_vendor` (cli.py's `_key_vendor`), `jpeg_size`, `question_from`, `valid_draw_id`, constants
  (`MODES`, `MAX_TALK_S`, `INSTANT_ERRORS`, `BACKGROUND_HINT`, ...), `PyError`, `RunResult`, `StartOptions`.
- dispatch.rs: `target`, `crop_png`, `stale`, `decode_frame`, `reported_name`, `reported_held`, `wire_gate` /
  `WireGate` (the SafetyGate set up as the subclass does; `finalize` reports `computer.safety.finished`), `WireSink`,
  `DryRunOnly`, `MissingKey`, `VENDOR_NAMES`, `scripted`, `RECOVERY_HINTS`, `MAX_RECOVERIES`, `FOCUS_REPORT_LAG_S`,
  `cmd_serial`, `recoverable`, `client_to_session`; SessionBrain: `SessionHooks` (the loop's `BrainHooks`: its
  `_dispatch`, `client_focus`, `frontmost_app`, `notes_app`, `_note_focus_moved`, `report_updates` after each turn and
  run, `_release_after_stalled_move`), `SharedSink` (the loop's `CommandSink`), `impl BrainGate for WireGate`,
  `SessionBrain` (the session's `SessionPlanner`: `run`, `raw`, routine `replay`/`handoff`, ...), `NoModel`,
  `loop_factory`, `PointerFactory`.
- routines.rs: `key`, `catalog`, `match_`, `replay` (over the `ReplayBrain` trait), `handoff`.
- Pointer lane: `dexter_lanes(connect)` is the `PointerFactory` that builds point/'s `DexterPointer` from the
  config (`get_pointer`) and wraps it as the loop's `BrainPointer` (`PointerLane`, reading the session's ring). Used
  only by a client capturing one target app (Private mode), never in Guide, as in the Python.
- Provider warm-up: `Provider::warm()` (default: nothing to do) and `Session::warm_provider`, started by `create` for
  `chatgpt` / `codex` models and cancelled by `close`, as the Python does.

## MCP (`src/mcp.rs`)

The Python serves its tools with FastMCP (stdio or local HTTP); Murmur has its own MCP server, so this is what a
server answers with: `tools()` (FastMCP's tool list, byte for byte from the Python: names, descriptions, input and
output schemas), `call_tool(bridge, name, args)` (FastMCP's and pydantic's argument checks: lax ints, the mode
literal, `Decision` with levels 2..10, JSON given as a string pre-parsed; the result as FastMCP shapes it: text and
image blocks, `{"result": ...}` structured content for the list tools, `Error executing tool <name>: ...`), `Bridge`
(the one connected app's session, a local session when none is connected, "connect only one app for MCP control"
with two), `McpBridge` (the trait), `http_token` / `authorized` (STARLING_MCP_TOKEN's rule and the constant-time
bearer check) and `http_address` (127.0.0.1 only). Differences: a pydantic error is its first line only; JSON text
blocks list object keys sorted where Python keeps insertion order (same JSON); stdio/HTTP transports are the app's.

## cli.py, the part the app needs (`src/cli.rs`)

What `starling serve` does before it listens, which the app needs to start a brain the same way:
`config_from_args(ServeArgs, env, config_paths)` (the options, `--key-env`, `--exclude-app`, the spoken language
normalized, `--runs-dir` turning session logs on), `apply_key_envs`, `key_vendor`, `vendor_has_key`, `serve_notes`
(the offline `local` safety checker when the decider has no key, DeepSeek's speech-to-text when DeepSeek is the model
and the configured one has no key, and the plain-words notes), `pointer_note`, the app constants (`KEY_ENV_FOR`,
`APP_ID`, `APP_PROVIDERS`, `APP_KEYS_ENV`, `app_keychain_service`), and audio/stt.py's `normalize_language`,
`language_name`, `loopback_url`, which serve_notes reads. CLI-only and not ported: `run` (a terminal runner with its own
capture and input), `doctor` and its helpers (`app_selection`, `selected_key_report`, permission and server checks),
`replay`, `bench`, `models`, `notes`, `speech-model`, `mcp`, and serve's process concerns (interpreter line,
exit-with-app, the socket).

## Dependencies

`png` 0.17 (the `copy` line's picture: Pillow's PNG save). Uses `providers::pyjson` (Python's `json.loads`) to read
events.

## Left out or different (and why)

- **Transport**: channels instead of the WebSocket; `serve`, the control socket and its endpoint file
  (`Hub.control`, `socket_path`, `_start_windows_control`) are not ported: the app owns its transport and calls
  `Session::call` for MCP control itself.
- **Event JSON**: the top-level keys are in the Python's order; keys inside `data` come out sorted (serde_json's map).
  An event to a closed channel is dropped (the Python's `ws.send` raises ConnectionClosed into the task).
- **Cancellation**: a stopped job ends at its next await, as asyncio's cancel: a planned task and a transcription end
  silently, an Insert still reports "Insert did not run", an instant command still logs its timings. A cancelled
  brain run is cancelled through `Brain::cancel` and a direct batch is stopped and then lets go, and `stop` waits
  (at most 5 s) for that let-go, as the Python's gather does. `_cancelled_job` (Live closing a job through its delegate
  watcher) has no path here: only `stop` cancels the session's job.
- **Speech-to-text** is Murmur's (`SessionEnv::stt`). Its failures are reported with the generic texts
  (`transcription_error(spec, "")`): audio/voice.py's `stt_failure_reason`, and the MissingSTTKey / AudioTooLong /
  LocalSpeechError messages, belong to the Python's own engines, which Murmur does not ship.
- **Live mode** starts through `SessionEnv::live` (building the backend, resolver and grounder is the integration's,
  as `make_backend` and friends are other modules); without one, `live.start` answers `live.state` with the error.
- **Provider warm-up** warms Codex for real now that the ChatGPT plan provider is ported (`providers/chatgpt.rs`,
  providers.md): `create` with a `chatgpt:` / `codex:` model starts the Codex app-server in the background
  (tests/server_flows.rs, tests/chatgpt.rs). Swift too: `Session.warmProvider()` started at `create`, cancelled at
  `close` (Providers/ChatGPT.swift, `Provider.warm()`).
- **Pointer lane**: Dexter's WebSocket comes from the app (`DexterConnect`); without one, `point` lines end with
  "cannot reach dexter-server" (point.md).
- **Local sessions** (no channel): `call` does not start a screen capturer (capture backends are not ported; Murmur's
  clients capture), so `observe`/`act`/`decide` need frames in the ring.
- **Frames**: checked by this crate's JPEG decoder (libjpeg-exact for baseline files); a bad frame is refused as in the
  Python, but Pillow's exception classes and texts are not reproduced (the Hub answers every one with `bad_event`).
- **Exceptions** cross the API as `PyError { name, message }`; KeyError/TypeError texts for malformed events are
  approximations (all of them are `bad_event` on the wire). `_cmd_serial` returns an i128 (22 digits at most).
- **Telemetry**: with `log_sessions`, a run log that cannot be created is skipped (the Python raises at session start).
- **The `done` line** goes through the gate and to the client like any other line, as in the Python.

## Names for the rename (anything not the plain word)

Wire and user-facing strings that contain the name: `session.created`'s `brain: "starling/0.2"` (a protocol value
clients may check), "the most Starling transcribes at a time" (push-to-talk overflow error), "No screen frame yet:
Starling needs Screen Recording to act." (instant commands), and the copied `BACKGROUND_HINT`. No URLs, bundle ids,
env var names, hashes or encodings of the name in these files or in `server.json`.
