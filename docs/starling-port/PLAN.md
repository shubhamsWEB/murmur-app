# Porting Starling's brain into Murmur

Shubham asked for Starling (the upstream MIT project (scripts/licenses/screen-agent-LICENSE.txt), MIT, the open-source answer to OpenAI Skydive) to be
brought into Murmur **exactly**: its orchestration, agent loop, decision model, safety gate and computer-use harness,
the same code where the language allows it and a line-by-line port where it doesn't, with everything Murmur's own brain
can already do kept.

Starling @ `e369e3ecf6733df6e6de389d2050f487c8f361cf`. Reference checkout (read only, never edit):
`/tmp/claude-0/-home-claude/94c360b3-e83b-5458-8f9b-a9615e7f4cb9/scratchpad/starling-src/repo`
(`src/starling/` the Python brain, `tests/` its tests, `app/` the Swift client, `clients/` the Rust clients).
A Python with the brain installed: `.../scratchpad/starling-src/venv/bin/python` (run it with `-I`, from a directory that
isn't inside the checkout; its own suite passes here: `cd repo && ../venv/bin/python -m pytest -q tests`).

License: MIT. Every ported file starts with a line saying what it ports and that it's Starling's (MIT); the license
text is `scripts/licenses/screen-agent-LICENSE.txt` and `shell/starling/LICENSE`.

## What is where in Murmur

| Part | Language | Where | How it got there |
|---|---|---|---|
| Starling's Mac client core (line grammar, keys, draw geometry, protocol, mapping, element table, safety helpers) | Swift | `Sources/StarlingCore/` (+ `Tests/StarlingCoreTests/`) | copied as is |
| Starling's Mac client (capture, executor, accessibility, input tap, companion overlay, draw overlay, session) | Swift | `Sources/StarlingClient/` | copied as is |
| Starling's Rust clients (protocol, core session/safety/privacy, Windows and Linux backends) and Rust brain parts already ported by Starling (`brain/gate`, `brain/lines`, `brain/pycompat`) | Rust | `shell/starling/clients/` (+ `shell/starling/protocol/`) | copied as is |
| **The rest of the brain** | Rust | `shell/starling/clients/brain/agent/` (crate `starling-brain`) | **ported here** |
| **The rest of the brain** | Swift | `Sources/StarlingBrain/` (+ `Tests/StarlingBrainTests/`) | **ported here** |

Murmur's Mac app is Swift (AgentKit has Murmur's own agent: `Sources/AgentKit/CommandAgent.swift`), Murmur's Windows app
is Rust (`shell/src-tauri/`, its agent in `src/commands/`). Each gets the brain in its own language.

## Naming: one file per Python module, same names

**Rust** (`starling_brain`): `starling/x/y.py` → `src/x/y.rs`, module `starling_brain::x::y`. Classes and dataclasses keep
their names (`SafetyGate`, `Verdict`, `Brain`), functions and fields keep their snake_case names. `brain/loop.py` is
`src/brain/loop.rs`, declared `pub mod r#loop;`. The skeleton already declares every module (`src/lib.rs` and each
`mod.rs`); fill the file you own, and add a `pub mod` only inside your own package folder.

- Reuse what Starling already ported: `starling_lines` (commands.py's grammar, keys, draw lines, links), `starling_gate`
  (the gate's deny and key rules), `starling_pycompat` (Python's `str`/`re` behaviour: use it wherever the Python leans on
  `re` or `str` methods, so text is read the same way). `commands.rs`, `draw.rs`, `open_links.rs` and `act/keys.rs` in
  this crate re-export those and add only what the Python module has beyond them.
- Python `asyncio` → `tokio` (`async fn`, `tokio::spawn`, `tokio::sync::{mpsc, watch, Notify, Mutex}`,
  `tokio::time`). `X | None` → `Option<X>`. Exceptions → `Result<_, E>` with an error type per module (or `anyhow`-free
  `String` where the Python only shows the message). `dict[str, Any]` → `serde_json::Value`.

**Swift** (`StarlingBrain`): `starling/x/y.py` → `Sources/StarlingBrain/X/Y.swift` (UpperCamel folders and files:
`Safety/Gate.swift`, `Brain/Loop.swift`, `Decide/OpenAIDecisions.swift`; top-level modules sit at the root:
`Commands.swift`). Classes and dataclasses keep their Python names. Module-level functions and constants go in a caseless
enum named `FF` + the dotted path in UpperCamel: `starling.safety.gate.leaves_field_at` → `STSafetyGate.leavesFieldAt`,
`starling.commands.parse_line` → `STCommands.parseLine`. Functions, parameters and fields are lowerCamelCase of the Python
name. `asyncio` → Swift concurrency (`async`, `Task`, actors, `AsyncStream`). Swift 5 language mode (as the rest of the
targets). It must build on Linux too (Foundation only; no AppKit/CoreGraphics in StarlingBrain itself: put anything that
needs the Mac behind a protocol the client side fills in).

- Reuse StarlingCore where it already mirrors the Python (its `Commands.swift` says "mirror of starling/commands.py",
  `Keys.swift`, `Draw.swift`, `DrawGeometry.swift`, `ElementTable.swift`, `AppNotes.swift`, `Mapping.swift`,
  `OpenTarget.swift`, `Safety.swift`). Check the parity with fixtures before relying on it; where the brain's Python does
  more than the client's Swift, port the difference into StarlingBrain (never edit StarlingCore: it stays Starling's).

## Exactness: fixtures from the Python

The Python is the reference. For every module, record what the Python does and hold both ports to it:

1. Write a small recorder in `docs/starling-port/recorders/<module>.py` that imports the Python module (from the venv
   above) and runs it over many inputs: every input its tests in `repo/tests/` use, plus sweeps of your own (edge cases,
   unicode, empty, huge). It writes `shell/starling/clients/brain/agent/tests/fixtures/<module>.json`.
2. A Rust test (`brain/agent/tests/<module>.rs`) and a Swift test (`Tests/StarlingBrainTests/<Package><Module>Tests.swift`)
   read that JSON and require the same output for every case. The Swift test finds the file from `#filePath`, walking
   up to `shell/starling/clients/brain/agent/tests/fixtures/` (as `Tests/StarlingCoreTests/ProtocolSpecTests.swift`
   finds the protocol), so it works on the Mac and in the Linux dev build.
3. Port the module's own Python tests too (the behavioural ones: timing, ordering, async), as Rust and Swift tests.

Tests never touch the network, the real screen or the real input. Starling's fakes (`providers/fake.py`,
`decide/fake.py`, `live/fake.py`) are ported for that.

## Building and testing

- Rust: `cd shell/starling/clients && CARGO_TARGET_DIR=/tmp/claude-0/-home-claude/94c360b3-e83b-5458-8f9b-a9615e7f4cb9/scratchpad/cargo-<you> cargo test -p starling-brain`
  (your own target dir, so nobody waits on a lock). `cargo clippy -p starling-brain` clean for your files.
- Swift (Linux): `export PATH=/opt/swift/swift-6.2.4-RELEASE-ubuntu24.04/usr/bin:$PATH`, then
  `d=$(/tmp/claude-0/-home-claude/94c360b3-e83b-5458-8f9b-a9615e7f4cb9/scratchpad/swiftdev/make.sh <you>) && cd $d && swift build && swift test --filter StarlingBrainTests`.
  It symlinks Murmur's `Sources/StarlingCore`, `Sources/StarlingBrain` and the tests, with Linux stand-ins for the few
  Darwin calls StarlingCore makes (`Shims/`); your own `.build`.
- Other agents are writing other files of the same crate and target at the same time. Write each file whole (one
  write, compiling), and if the build breaks in a file you don't own, wait a minute and build again; never edit it.
  If you need something from a module that isn't written yet, read the Python for its names (the port keeps them) and
  write against that; check `docs/starling-port/status/` for what's done.

## Rules

- No git writes of any kind (no commit, stash, checkout, branch). Shubham builds and checks before anything is
  committed.
- Only edit the files you own (listed in your brief), your fixtures, recorders and tests. Murmur's own code
  (AgentKit, VoiceKit, MurmurApp, `shell/src-tauri`) is changed only by the integration work, later.
- No network except package registries (crates.io, the Swift toolchain is installed). No API keys anywhere.
- When done, write `docs/starling-port/status/<your-name>.md`: what you ported (Python module → Rust file, Swift file),
  the public API others use, the tests and their counts, and anything left out or different, with why.

## What isn't ported, and why

Starling parts Murmur has its own of, or doesn't ship: `cli.py`, `bench_live.py`, `update.py` (Murmur has its own
updater), `mcp/` (Murmur has its own MCP server; can come later), `accounts.py`, the Python OS backends (`act/quartz.py`,
`act/windows.py`, `act/ax.py`, `act/interrupt*.py`, `capture/backends.py`, `capture/capturer.py`, `capture/displays*.py`,
`_win32.py`: in Murmur the Swift and Rust clients capture and act). Speech-to-text was first left to Murmur's own
dictation, then ported for the voice pipeline (acting while you speak): `audio/stt.py`, `audio/local_speech.py`,
`audio/sources.py` and `audio/voice.py` are in both ports, with Murmur's engines plugged in as adapters (see
`status/audio.md` and `status/audio-integration.md`), beside `audio/early.py`, `audio/utterance.py` and `audio/vad.py`.

## Waves

1. **Foundations and leaves** (parallel): types, clock, telemetry, platforms, privacy, redact, config, app_notes,
   catalog, open_links, act (keys, mapping, events, executor), capture (gate, ring), safety.killswitch, tasks;
   commands, elements, draw, instant; decide (all) and providers (base, http, fake, anthropic, gemini,
   openai_responses, openai_compatible, openrouter, deepseek, vercel); safety.gate and tasks.routines.
2. **The brain** (parallel by language): brain.loop, brain.prompt, brain.stream_guard; then server.session,
   server.dispatch, server.routines as an in-process session (the same messages as Starling's protocol, over a channel
   instead of a WebSocket, so the copied clients drive it unchanged except for their transport).
3. **The rest**: live (agent, resolve, base, fake, gemini, openai, qwen) with providers gemini_live, openai_realtime,
   gemini_computer_use, chatgpt; audio (early, utterance, vad); point (dexter, gestures, wire).
4. **Into Murmur**: Mac (AgentKit and the app: Starling's brain and client as Murmur's screen agent, its modes
   Dry-run, Background, Drive and Guide, the companion, Esc twice; Murmur's own tools kept and reachable from it) and
   Windows (`shell/src-tauri` on `starling-brain` and `starling-windows`), Murmur's keys and Murmur Cloud as providers,
   license notices.
5. **Independent check**: an agent that didn't write the port compares it with the Python, module by module.

## Notes from wave 1, for wave 2 on

- Swift file names must be unique in the StarlingBrain target: `Capture/Gate.swift` and `Safety/SafetyGate.swift`,
  `Decide/Base.swift` and `Providers/ProvidersBase.swift`, `Tasks/Routines.swift`. So `server/routines.py` becomes
  `Server/ServerRoutines.swift`, and likewise for any other clash (live/base, live/fake, live/gemini).
- `tasks.Task` is `TasksTask` in Swift, and StarlingCore's client types (`DisplayGeometry`, `Mapping`, `OSEvent`,
  `HeldState`, `AppNotes`, `Keys`) are `StarlingCore.X` inside StarlingBrain.
- The WireGate in server.dispatch sets `reported_held` / `reportedHeld` to the keys the client reports and gives the
  gate the session's shared held set (`Arc<Mutex<…>>` in Rust, the `HeldKeys` box in Swift).
- Murmur's keys reach the providers through `set_key_lookup` / `STProvidersBase.keyLookup` (environment first, as in
  Starling). They aren't in the environment, so integration must also hand them to redact, to scrub them by value.
- Murmur Cloud is the spec `murmur-cloud:<model>` (`register_vendor("murmur-cloud", "openai_compatible")`).
- To make the Rust providers' real-socket test check something: rustls (ring, std) as a dev-dependency of
  starling-brain, installed with `rustls::crypto::ring::default_provider().install_default()` in providers_net.rs.
  Left until no agent is editing the crate's Cargo.toml.
- `tests/fixtures/gate_sweeps.json` is about 22 MB: trim or compress it before anything is committed.
- Known Swift helper issues (foundations-swift's PyCompat): `STPy.jsonLoads` has no depth limit; `STPy.repr(Double)`
  and `STPy.jsonDumps` format some floats unlike Python (1e15 as "1e+15"); `STPyJSON` accepts a bare `nil` literal as
  JSON null. decide and providers use their own `loads` and `floatRepr` meanwhile.

## Rename (parked 16 Dec, to finish after the port)
apply.py (scratchpad/rename) renames cleanly except where the word is a behaviour: the gate's self-launch rule and the
local decider's address word. Their fixtures hold disguised spellings (st''arling, fullwidth, soft hyphens, per-char
streams), so a text rename breaks 8 Rust tests. Fix: rename the Python source and recorders the same way, then
re-record decide_local, gate_tests, gate_sweeps, gate_cases and providers_helpers. Decide then whether the decider's
address word should be "murmur".
