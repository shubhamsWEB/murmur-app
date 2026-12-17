# server (Swift): status

**Done.** server/session.py, server/dispatch.py and server/routines.py are ported to Swift in
`Sources/StarlingBrain/Server/`. It is modelled on the Rust port (`src/server/`): channels instead of the WebSocket,
the same seams for what Murmur supplies. The planner is the real loop (Brain/Loop.swift); the pointer lane is
point/'s `DexterPointer`. Tests reuse the Rust port's fixture (`tests/fixtures/server.json`): nothing was recorded twice.

| Python | Swift | What is in it |
|---|---|---|
| server/routines.py | `Server/ServerRoutines.swift` (`STServerRoutines`) | `key`, `catalog`, `match`, `replay` (over `ReplayBrain` / `ReplaySession`), `handoff` |
| server/dispatch.py | `Server/Dispatch.swift` | `STServerDispatch` (`target`, `crop_png` + a PNG writer, `stale`, `_reported_name`, `reported_held`, `scripted`, `RECOVERY_HINTS`, `recoverable`, `_cmd_serial`, `client_to_session`, ...), `DryRunOnly`, `MissingKey`, `WireGate`, `WireSink`, `NoModel`, `SessionBrain` |
| server/session.py | `Server/Session.swift` | `STServerSession` (module functions and constants, cli.py's `_key_vendor`, `jpegSize`), `Session`, `Incoming` / `Outgoing`, `SessionEnv`, `LiveSession`, `PyError`, `Job` |

## How the app uses it

```swift
let env = SessionEnv(stt: { cfg in murmurSTT(cfg) },          // Murmur's speech-to-text (audio.stt's STT)
                     live: { session, spec, speak in try await startLive(session, spec, speak) },  // optional
                     pointerConnect: URLSessionDexterConnect(),  // the pointer lane's sockets (optional)
                     codec: imageIOCodec)                         // JPEG in and out (default STCaptureGate.codec)
let session = try Session(cfg, send: { out in connection.send(out) }, env: env)  // send nil = a local session
try session.create(firstMessageData)        // session.create's data
try await session.receive(.text(json))      // every later message; .binary(frame or PCM)
let result = try await session.call("act", ["lines": ["click 10 10"]])  // MCP control ops
await session.close()
```

- An error thrown by `receive` or `create` is the Python's exception, as `PyError(name, message)` or the typed error
  (`MissingKey`, `DryRunOnly`). The connection answers each one with an `error` event (`bad_event`, `missing_key`,
  `dry_run_only`), as `Hub.websocket` does. That loop (Hub) belongs to the integration work.
- The planned task, the transcription, Insert and `act` run as `Job`s on `BrainActor`, the loop's actor (the Python's
  single asyncio loop). Call the session from one task at a time.
- `SessionBrain` subclasses `StarlingBrain.Brain`. It overrides `stopsOnRefusedLine`, `frontmostApp`, `notesApp`,
  `_noteFocusMoved`, `clientFocus`, `_dispatch`, `_turn`, `run` and `_releaseAfterStalledMove`, and adds `raw`,
  `report`, `reportUpdates`, `recording` and `ReplayBrain`. These are the same pieces as the Rust port's `BrainHooks`.
  - **Name clash:** AgentKit also has a `Brain` class. Write `StarlingBrain.Brain` wherever both modules are imported.
- `WireGate` conforms to `BrainGate` and wraps a `SafetyGate`, since Swift's `SafetyGate` is final. It gives the gate:
  - live input outside dry-run;
  - `ask` as its `confirm`;
  - the session's `HeldKeys`;
  - the client's reported keys through the gate's `reportedHeld` hook.

  Its `finalize` reports `computer.safety.finished` and then defers to the gate.
- `WireSink` subclasses `Executor` and is the `CommandSink` (`computer.commands`, acknowledged; local sessions run
  lines in the brain).
- **Pointer lane:** `Session.pointer()` builds `STPoint.getPointer(cfg.pointer, cfg, connect: env.pointerConnect,
  codec:)`. It returns nothing unless the client is remote, has a target app and captures in Private mode.
  - `brain()` hands the pointer to `SessionBrain` (never in Guide).
  - `Session.pointerLane` overrides it, as the Python's tests monkeypatch `Session.pointer`.
- `SessionEnv.provider` stands in for `get_provider` (tests use it for a scripted planner).

## Tests (Linux, all passing; the session suite passed 6 runs out of 6)

| Suite | Tests | What |
|---|---|---|
| `ServerSwiftTests` | 17 | server.json `helpers` and `routines` |
| `ServerSessionTests` | 18 | 4 fixture tests: server.json `sessions` (16 create cases, 19 frame steps, 8 audio steps, 45 event and control steps), each step's events, exception and session fields; plus ports of test_server.py (held modifier and delete confirmation, confirmations off, consent and revocation, planner hints, risk_check off, inspect and say, nack and fresh frame, region freshness, malformed media), test_pointer.py's session tests (pointer only for a target-app client in Private mode; a background `point` through SessionBrain, WireGate and WireSink with one gate and one acknowledged command per line) and test_gate_preview.py (target before the gate answers; no target for lines without a point; a sent line is never withdrawn; a planned task ends done with clock reports) |

The Point and BrainLoop suites still pass alongside (85 tests across the five suites).

## Differences, and why

- **Transport:** channels instead of a WebSocket.
  - `Hub`, `serve`, the control socket and the connection loop are not ported: the app owns its transport.
  - The first-message rule and the `bad_event` / `missing_key` answers go in that loop.
- **Frames:**
  - With a codec, a frame is decoded to be checked, as Pillow's `load()` does.
  - Without one (Linux), the session reads the JPEG's size from its frame header and requires its end-of-image marker.
  - Pillow's exception texts are not reproduced. Every such error is `bad_event` on the wire, and the fixture test
    compares only ValueError, KeyError and JSONDecodeError texts, as the Rust test does.
- **Cancellation:**
  - A cancelled job stops at its next wait.
  - A reply it was waiting for comes back empty (`request` returns nil), so `plan`, `run_instant` and `act` check for
    the cancel afterwards and end as the Python's CancelledError would.
  - `_cancelled_job` (Live closing a job) only runs from inside the job.
- **Not started here:**
  - `warm_provider`: the Swift providers have no local process to warm.
  - The local screen capturer: Murmur's clients capture, so a local session's `observe`, `act` and `decide` need
    frames in the ring.
- **Speech-to-text** comes from `SessionEnv.stt`. Its failures get the generic texts: `transcriptionError` reads
  `STAudioVoice.sttFailureReason`. The Python engines' MissingSTTKey, AudioTooLong and LocalSpeechError texts are not
  reproduced; Murmur does not ship those engines.
- **Live mode** starts through `SessionEnv.live`. Without it, `live.start` answers `live.state` with the error, as in
  Rust.
- `_cmd_serial` saturates at `Int.max`. `crop_png`'s PNG holds the same pixels as Pillow's, but not the same bytes.
- **Not ported (they monkeypatch Python internals):** test_gate_preview's declined-line, stale-drop, repeat-guard and
  stop-after-label tests; test_background_recovery, test_let_go_where_pressed, test_drive_*, test_issue86's session
  halves; test_server.py's HTTP, WebSocket and MCP tests.
