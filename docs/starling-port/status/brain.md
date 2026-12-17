# brain (loop, prompt, stream_guard): done, Rust and Swift

`starling/brain/loop.py`, `prompt.py` and `stream_guard.py` (Starling @ e369e3e, MIT), the part that runs each command
line the moment the model finishes writing it, ported to Rust and Swift. Both ports are held to the Python by fixtures
recorded from it and by ports of its loop tests. All tests pass.

| Python | Rust (`starling_brain::brain`) | Swift (`StarlingBrain`) |
|---|---|---|
| `brain/stream_guard.py` | `src/brain/stream_guard.rs` | `Brain/StreamGuard.swift` (`StreamGuard`, `STBrainStreamGuard`) |
| `brain/prompt.py` (+ audio/stt.py's `language_name`) | `src/brain/prompt.rs` | `Brain/Prompt.swift` (`STBrainPrompt`) |
| `brain/loop.py` (+ act/ax.py's `AXElement`, point/dexter.py's `PointResult`) | `src/brain/loop.rs` (`r#loop`) | `Brain/Loop.swift` (`Brain`, `BrainActor`, `STBrainLoop`) |

The prompt texts in both ports are generated from the Python module (character for character) and checked against it.

## Running a turn from Murmur

**Swift.** Everything the Python ran on its asyncio loop runs on the global actor `BrainActor`.

```swift
@BrainActor func go() async throws {
    let brain = try Brain(provider: p, decider: d, ring: ring, executor: sink, gate: gate, clock: clock,
                          telemetry: tele, killswitch: ks, config: BrainConfig(maxTurns: 10, dryRun: false))
    let result = try await brain.run("open Safari and search for cats")   // RunResult
}
```

- `executor`: any `CommandSink` (`held`, `killswitch`, `execute(_:_:) async throws -> ExecResult`, `releaseAll()`).
  StarlingBrain's `Executor` conforms; Murmur's executor plugs in by subclassing `Executor` or conforming. Each line is
  handed to `execute` as soon as it is parsed and gated, while the model is still streaming.
- `ring`: any `FrameSource` (`FrameRing` conforms). `gate`: any `BrainGate` (`SafetyGate` conforms; the app's wire gate
  can wrap one). `pointer`: any `BrainPointer` (Point/Dexter.swift's lane conforms). `cursor`, `axChain`, `userIdle`,
  `elements`, `appNotes`, `printer` as the Python's keywords.
- Stop: `killswitch.onEscape(t)` (Esc twice) or `killswitch.trigger(reason)`; takeover: `brain.interrupt(reason,
  keycode:at:)` (safe from any thread); cancel: cancel the Task running `run` (held input is let go first, then
  released). `brain.drawEvent`, `brain.addUtterance`, `brain.hints` / `privateHints`, `brain.transcript` as in the Python.
- The app's brain (server/dispatch.py's `SessionBrain`) subclasses `Brain`: `stopsOnRefusedLine`, `clientFocus()`,
  `frontmostApp()`, `notesApp()`, `_noteFocusMoved()`, `_dispatch(...)`, `_turn(_:)`, `run(_:)`, `_finalize`,
  `_releaseAfterStalledMove()`, `refuses(_:)` are `open`; the state the Python subclass reads (`_releasing`,
  `_doneSummary`, `_refusedTurn`, `_focusMovedT`, `_hit`, ...) is public with the Python names.

**Rust.**

```rust
let mut parts = BrainParts::new(provider, Some(decider), ring, sink, gate, clock, killswitch);
parts.config = Some(BrainConfig { dry_run: false, max_turns: 10, ..BrainConfig::default() });
parts.hooks = Some(Arc::new(MySessionHooks { .. }));          // SessionBrain's overrides (optional)
let brain = Brain::new(parts)?;                                // Arc<Brain>
let result = brain.run("open Safari and search for cats").await?;   // Result<RunResult, BrainError>
```

- `CommandSink` (`execute`, `release_all`, `held`), `FrameSource` (`FrameRing` implements it), `BrainGate`
  (`SafetyGate` implements it), `BrainPointer`; `LocalSink::new(Executor)` is the brain's own executor as a sink.
- `BrainHooks` is the Python subclass's overrides: `stops_on_refused_line`, `client_focus`, `frontmost_app`,
  `notes_app`, `note_focus_moved`, `dispatch` (default `Brain::base_dispatch`), `after_turn`, `after_run`,
  `release_after_stalled_move`. server/dispatch.rs's SessionBrain functions plug in here.
- Stop: `killswitch.trigger` / `on_escape`; takeover: `brain.interrupt(reason, keycode, at)` (any thread); cancel:
  `brain.cancel()` (lets go of held input, then `Err(BrainError::cancelled())`). State with the Python's names:
  `brain.state()` (a mutex guard: never hold it across an await).
- Also: `moves_focus`, `global_shortcut`, `global_combos`, `same_app`, `timing_table`, `return_keycodes`, `DEICTIC`,
  `LET_GO_TIMEOUT_S`, `ANSWER_KEY`, `ANSWER_GRACE_S`, `STOPPED_BEFORE_SEND`, `TEXT_ROLES`, `AXElement`, `PointResult`,
  `RunResult` (timings are `Arc<Mutex<ActionTiming>>`, shared as the Python's objects), `Printer` / `printer(clock)`.
- prompt: `system_prompt(space, &PromptOptions)`, `build_context(&ContextArgs)`, `plain_note`, `language_name`,
  `normalize_language`, `platform_prompt`, `SYSTEM_PROMPT` and every prompt constant. stream_guard: `StreamGuard`
  (`feed`, `feed_at`, `text()`, `missing()`, counters, `diverged`), `MAX_PENDING`.

Swift prompt: `STBrainPrompt.systemPrompt(_:pointer:elements:guide:platform:language:appClient:draw:drawVisible:)`,
`buildContext(task:frame:turn:maxTurns:held:confirmed:feedback:...)`, `plainNote`, `languageName`, constants.

## Tests (all passing)

Fixtures (`shell/starling/clients/brain/agent/tests/fixtures/`, recorders in `docs/starling-port/recorders/`):

- `brain_stream_guard.json` (2.2 MB, `brain_stream_guard.py`): 4,510 chunk sequences (the test file's own, `unreliable()`
  over 8 replies x 6 chunk sizes x 6 seeds x 5 restarts, 3,000 random mutations: repeats, swaps, gaps, other text at an
  offset, overlaps, plain text mixed in, new and stale attempts, over MAX_PENDING), every feed's output and the end state.
- `brain_prompt.json` (1.9 MB, `brain_prompt.py`): 512 flag combinations of `system_prompt` x platforms, 72 language
  cases (with the ValueErrors), the prompt constants, 2,580 `plain_note` inputs, 700 `build_context` turns (macOS and
  Windows host).
- `brain_loop.json` (0.75 MB, `brain_loop.py`): 77 whole runs on the fakes covering test_brain.py's scenarios,
  test_stream_repeats.py (12 unreliable seeds, a restart), test_cli_stops_on_refusal.py (declines, let-go where pressed,
  release all, failed open), the stroke limits, Guide and draw refusals, Background refusals per platform, grid
  coordinates, Windows keys, language hint, hints/cursor/transcript, inspect, tasks and notes, prose and fences, point
  without a pointer. Recorded per run: result, every timing with its verdict and risk, every planner request (system
  prompt and context text), posted events, confirmed lines, feedback, said, tasks, notes, held keys, the decider's
  step_done / target questions, confirm prompts, telemetry events.

| | Rust (`brain/agent/tests/`) | Swift (`Tests/StarlingBrainTests/`) |
|---|---|---|
| stream_guard | `brain_stream_guard.rs`: 9 | `BrainStreamGuardTests.swift`: 4 |
| prompt | `brain_prompt.rs`: 6 | `BrainPromptTests.swift`: 4 |
| loop | `brain_loop.rs`: 13 (77 scenarios in one) | `BrainLoopTests.swift`: 15 (77 scenarios in one) |
| helpers | `brain_support/mod.rs` | `BrainSupport.swift` |

Ported Python loop tests (beyond the scenarios): dispatch while streaming (the click lands >100 ms before the model
finishes), lines after done never run, a cancelled run releases held input, the kill switch stops a run mid-stream, the
target decider sees the newest frame, early step_done ends the task before the next turn acts, small changes and new
windows, the timing table, each line once from an unreliable provider (12 seeds), Esc twice mid-drag lets go where the
mouse went down, a takeover while the gate decides skips the typing line, the terminal answer window (Return grace, keys
before the prompt, only user input counts), a typed yes at the prompt is not a takeover, the guard tests of
test_stream_repeats.py, moves_focus / global_shortcut / same_app.

Commands: Rust `cargo test -p starling-brain --test brain_loop --test brain_prompt --test brain_stream_guard` (clippy and
rustfmt clean for these files). Swift: `swift test --filter "BrainStreamGuardTests|BrainPromptTests|BrainLoopTests"`.
At the time of writing the shared Swift dev package did not compile because of another agent's in-progress `Live/`
files, so the Swift tests ran in an isolated copy (`swiftdev/brain-swift-iso`, the same package with `Live` excluded);
nothing of mine depends on Live.

## How the fixtures stay honest across schedulers

What the loop decides must not depend on how asyncio happened to interleave tasks, or neither port (tokio, Swift
concurrency) could be held to it. The recorder runs every scenario twice, the second time with the provider yielding to
the event loop before every chunk, and keeps only what comes out the same; all 77 do. Replies arrive in one chunk unless
a scenario is about chunking, so every line of a turn is parsed (and planned) before the first is dispatched, on any
scheduler. Left out of the comparison: the gate's risk questions to the decider (whether one was asked before its line
was refused, and the "Recent: ..." it carries, depend on how far dispatch got; the verdicts and risks are compared in
the timings) and measured times (`risk_ms`, `app_frame_seq`, clock fields).

## Different from the Python, and why

- **Event loop.** Python's single asyncio loop is `BrainActor` in Swift and one state mutex (never held across an await)
  plus tokio tasks in Rust. Cancelling an asyncio task is `Task.cancel()` (Swift) or aborting the tokio task (Rust); every
  wait in the loop is cancellation-aware so a cancel lands where the Python's CancelledError would. Swift tasks stay
  cancelled after a caught cancel, so the clean-up the Python runs after catching CancelledError (let go, release) runs
  in a fresh task. In Rust a run is cancelled with `Brain::cancel()`, not by dropping its future (a dropped future cannot
  run the let-go; `LocalSink` still lets go when the executor's future is dropped).
- **Overrides.** The Python's `SessionBrain` subclass: Swift subclasses `Brain` (open methods); Rust uses the
  `BrainHooks` trait. The gate, executor, frame source and pointer are protocols / traits.
- **`interrupt`** is safe from any thread (Python: the monitor schedules it on the loop with call_soon_threadsafe).
- **Terminal confirmation window.** Swift swaps `gate.confirm` as the Python does; Rust's `BrainGate::finalize_answering`
  (the gate's `confirm` field cannot be swapped through an `Arc`) is SafetyGate.finalize with the answer window around
  the confirm call.
- **`inspect`** has no Pillow: the crop is decoded and encoded by the app's codec (Swift `STCaptureGate.codec`, none on
  Linux; Rust's own JPEG decoder and encoder), upscaled bilinear (Pillow's default `resize` is bicubic), so the zoom's
  bytes differ; geometry, labels and feedback are the Python's. An unreadable frame gives "inspect failed: cannot
  identify image file <_io.BytesIO object>" (Python's repr adds a memory address).
- `_hold_points` is keyed by a planning number carried in `Plan` (Python: `id(cmd)`).
- Rust `Delta.offset` is unsigned, so a negative offset cannot come from a provider; `StreamGuard::feed_at` takes the
  Python's signed offset (the fixture's negative-offset case runs through it).
- Rust `_same_elements` compares element dicts with serde_json equality (1 and 1.0 differ; Python's are equal).
- `AXElement` (act/ax.py, not ported: the clients read accessibility) and `PointResult` (point/dexter.py) are defined in
  the loop files, since the loop consumes them; Point/Dexter.swift uses the Swift ones.
- audio/stt.py's `normalize_language` / `language_name` (the prompt's only import from audio) are ported into prompt.

## Not ported here, and why

Python tests that need modules outside these three: the CLI input monitor and terminal pacing (test_cli_stops_on_refusal's
`run_with_the_cli_monitor` cases, act/interrupt.py and cli.py are not ported), and everything that drives the brain
through the server session (`SessionBrain`, WireGate, WireSink: test_gate_preview, test_let_go_where_pressed,
test_background_recovery, test_drive_*'s session halves, test_issue86's session half, test_pointer's session cases):
those belong to the server.session / server.dispatch ports, which build on this API.

## Words the planned rename must handle

Besides plain "Starling" / "starling" in comments and the `Port of starling/...` header lines, these files carry the name
as data:

- Prompt text the model sees (prompt.rs / Prompt.swift, generated from the Python): "You are Starling, an agent that
  operates a ... computer", "You are Starling in Guide mode" (both Guide prompts), and build_context's "not instructions
  from Starling". The recorded fixtures (`brain_prompt.json`, `brain_loop.json`) contain the same texts.
- Feedback text: "point is unavailable here: it needs STARLING_POINTER and a client with a target app" (an environment
  variable name; loop.rs / Loop.swift, and in `brain_loop.json`).
- `brain_loop.json` also holds executor.py's "open needs the Starling app client" (another module's text, recorded).
- No URLs, bundle ids, user agents or hashes of text containing the name.
