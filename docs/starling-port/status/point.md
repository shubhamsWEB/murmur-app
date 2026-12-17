# point (Rust and Swift): status

**Done.** starling/point/ (`__init__`, `wire`, `gestures`, `dexter`) is ported to Rust and Swift, held to one fixture
recorded from the Python, and the module's own tests (tests/test_pointer.py, tests/test_gestures.py) are ported on
both sides.

| Python | Rust (`starling_brain::point`) | Swift (`StarlingBrain`) |
|---|---|---|
| point/__init__.py | `src/point/mod.rs` | `Point/Point.swift` (`STPoint`) |
| point/wire.py | `src/point/wire.rs` | `Point/Wire.swift` (`STPointWire`, `Rect`, `ServerConfig`, `Actions`, `WireError`, `MsgValue`) |
| point/gestures.py | `src/point/gestures.rs` | `Point/Gestures.swift` (`STPointGestures`, `Gesture`, `Lane`) |
| point/dexter.py | `src/point/dexter.rs` | `Point/Dexter.swift` (`STPointDexter`, `DexterPointer`, `Steps`, `PointerError`) |

## Fixtures and tests

- Recorder `docs/starling-port/recorders/point.py` → `tests/fixtures/point.json` (about 5 MB): 208 encoder cases
  (every message, ValueErrors, str8/16/32 and bin8/16/32 lengths), 4,328 decode cases (the tests' messages; every field
  of every message swapped for every msgpack type; missing and extra fields; bytes keys, non-str keys, duplicate keys;
  bad UTF-8; float32; ExtType and Timestamp forms and their reprs; truncation, trailing bytes, the 1024-container
  stack; 2,100 random hostile messages, byte strings and bit flips), 1,553 classify (incl. Python 3.12+'s compensated
  `sum()`, infinite and NaN scrolls), 1,016 to_px, 800 presses_twice, 405 Lane scripts (incl. scroll ticks past 2**53),
  200 `_Steps` scripts, 300 summaries, 59 URLs, 23 hosts, 184 pointer configs, 21 guard boxes, 120 lit boxes on raw
  images + 10 on Pillow JPEGs, Pillow's cursor polygon, 80 crops with the cursor.
- **Rust**: `tests/point.rs` (19 tests, every fixture section, all cases equal) and `tests/point_session.rs` (17: the
  ported test_pointer.py session tests against an in-memory fake dexter-server with tokio's paused clock, the gesture,
  grammar, config, URL-secret and probe tests, plus stop/blank/timeout cases). 36 pass; clippy clean for these files.
- **Swift**: `PointWireTests` (19, the same fixture sections) and `PointDexterTests` (16, the session tests with a
  test codec and an in-memory fake). 35 pass on Linux.
- Parity: 100% of fixture cases on both sides, except what is listed below as not compared.

## Public API

Rust: `wire::{decode, decode_message, config, view, warmup, session, instruction, obs, keepalive, pack, packb, unpackb,
MsgValue, WsMessage, Rect, ServerConfig, Actions, Decoded, WireError}`; `gestures::{classify, to_px, presses_twice,
Lane, Gesture, int_text}`; `dexter::{DexterPointer (new, run, source, encode, fields), PointResult, PointerError,
Steps, check_url, is_loopback, cleartext_remote, lit_bbox, decode_rgb, crop_with_cursor, probe, Pointer trait,
DexterSocket, DexterConnect, SocketError, Dispatch, ShouldStop, Guard}`; `point::{pointer_url, guard_for, guard_box,
get_pointer(spec, cfg, connect)}`.

Swift: `STPoint.pointerUrl/guardFor/guardBox/getPointer(_:_:connect:codec:)`; `STPointWire.*`; `STPointGestures.*`,
`Lane`, `Gesture`; `STPointDexter.checkUrl/isLoopback/cleartextRemote/litBbox/cropWithCursor/probe`, `DexterPointer`
(conforms to Brain/Loop.swift's `BrainPointer`), `DexterSocket`, `DexterConnect`, `URLSessionDexterConnect`.

## Differences, and why

- **WebSocket**: Rust has no WebSocket client in the crate, so `DexterConnect` is supplied by the app (Murmur's
  Windows shell has tungstenite); without one `point` ends with "cannot reach dexter-server ... NotImplementedError".
  Swift's default connector is URLSession's WebSocket task (compiles on Linux; not exercised by tests: no network).
- **msgpack** is written by hand in `wire` on both sides (no msgpack dependency; Cargo.toml left alone). The fixture
  holds it to Python's `msgpack` 1.2.4 byte for byte.
- **Images**: Rust decodes frames as Pillow does (`capture::jpeg`) and holds lit boxes to Pillow JPEGs; the JPEG it
  sends is `encode_jpeg` at quality 50 (same picture, not libjpeg's bytes). Swift uses the client's `STJPEGCodec`
  (`DexterPointer.codec`, default `STCaptureGate.codec`); its JPEG cases are not compared on Linux (no codec), the raw
  ones are. The cursor is a table of the pixels Pillow draws (recorded, checked), not a polygon rasteriser.
- `STEP_TIMEOUT_S` is also a per-pointer field (`step_timeout_s` / `stepTimeoutS`) for the test that shortens it.
- Swift: `PointResult` and the `Pointer` protocol were already declared in `Brain/Loop.swift` (as `PointResult` and
  `BrainPointer`) by the brain port; Point/ uses those instead of declaring its own. The Swift `PointResult` has no
  `capture` field (nothing outside dexter.py reads it); Rust's has it.
- `int(scroll)` past 2**53 and `-ticks * 40` are exact big-integer text on both sides.
- Not ported: the Brain/Session tests in test_pointer.py and test_point_decline.py (they belong to brain.loop and
  server.session), `pointer_check` (cli.py) and the MCP tool test (mcp/), neither ported.
