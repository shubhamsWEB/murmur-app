# gate (done)

Port of Starling's safety gate and routines (Starling @ e369e3e, MIT) to Rust (`starling_brain`) and Swift
(`StarlingBrain`). Every verdict, reason, risk and backend text is held to the Python by fixtures recorded from it.

## Module → files

| Python | Rust (`shell/starling/clients/brain/agent/`) | Swift (`Sources/StarlingBrain/`) |
|---|---|---|
| `safety/gate.py` | `src/safety/gate.rs` (on Starling's `starling_gate` crate) | `Safety/SafetyGate.swift` |
| `safety/__init__.py` | `src/safety/mod.rs` (re-exports `SafetyGate`, `Verdict`, `terminal_confirm`, `KillSwitch`) | `Safety/Safety.swift` (`STSafety`: the Python `re` engine and character tables the gate reads with) |
| `tasks/routines.py` | `src/tasks/routines.rs` | `Tasks/Routines.swift` |

**Swift file name:** `Safety/SafetyGate.swift`, not `Safety/Gate.swift`: `Capture/Gate.swift` (capture/gate.py) is in the
same target, and SwiftPM refuses two files with one base name ("multiple producers"), as Providers did with
`ProvidersBase.swift`. Heads-up for wave 2: `server/routines.py` as `Server/Routines.swift` will collide with
`Tasks/Routines.swift` the same way; name it `Server/ServerRoutines.swift`.

## Public API

### Rust: `starling_brain::safety::gate`

- `SafetyGate::new(decider: Option<Arc<dyn Decider>>, SafetyGateOptions { threshold: 0.6, timeout_s: 2.5, mode:
  "mutating", levels: 5, confirm: None, live: false, confirmations: true, platform: None, fast_path: true }) ->
  Result<SafetyGate, String>` (Err: Python's ValueError for an unknown platform). `SafetyGateOptions::default()` has
  Python's defaults.
- Fields (all `pub`, Python's names): `fast_path, platform, decider, fallback (Arc<dyn Decider>, LocalDecider), threshold,
  timeout_s, mode, levels, confirm (Option<ConfirmFn>), live, confirmations, held (Arc<Mutex<BTreeSet<String>>>, shared:
  the session can hold the same set, Python's `self.held = session.held`), reported_held (Option<ReportedHeld>), and the
  combo tables confirm_combos / close_combos / send_combos / safe_combos`. `gate.held_set()` locks `held`.
- Methods: `keys_down(cmd, held)`, `held_keys(held)`, `mouse_held(held)`, `rule_check(cmd, held) -> Option<Verdict>`,
  `needs_risk_check(cmd, held)`, `fast_allow(cmd, held) -> Option<String>`, `async risk(cmd, frame, context, under,
  targets) -> (Option<f64>, f64, String)`, `async assess(cmd, frame: Option<&Frame>, context, under, targets: &[Value],
  held: &[String], allow_fast) -> Verdict`, `async check(cmd, frame, context)`, `ordered_verdict(cmd, v)`,
  `closes(cmd) -> Option<String>`, `async finalize(cmd, v) -> Verdict`; associated `SafetyGate::floor(cmd, under,
  targets) -> String`, `SafetyGate::fast_field(&Value) -> bool`, `SafetyGate::describe` (Python's `_describe`).
- `Verdict { action: String ("allow" | "confirm" | "deny"), reason, risk: Option<f64>, decision_ms: Option<f64>,
  backend, fast }`, `Verdict::new(action, reason)`, `Verdict::full(action, reason, risk, decision_ms, backend)`.
- `ConfirmFn = Arc<dyn Fn(Command, Verdict) -> Pin<Box<dyn Future<Output = Result<bool, String>> + Send>>>` (an Err
  counts as "no"); `terminal_confirm(cmd, verdict)` is one (stdin, 60 s).
- **For the app client's WireGate (server/dispatch.py, wave 2):** set `gate.reported_held = Some(Arc::new(|| keys the
  client reports))`; every check then counts them as held (Python's overridden `held_keys` / `mouse_held`). Share the
  session's held set by putting its `Arc` in `gate.held`. WireGate's `finalize` = emit `computer.safety.finished` with
  `gate.ordered_verdict(..)`, then `gate.finalize(..)`. `unside` (Python `_unside`) is public for `_reported_name`;
  starling_gate's `keys::reported_name` and `rules::reported_held` are that function already.
- Module names: `DENY_TEXT`, `WINDOWS_DENY_TEXT` (pattern texts), `deny_text`, `windows_deny_text`, `normalize_for_deny`
  (starling_gate's), `LINE_BREAKS`, `at_command_position(text, code_point_index)`, `starts_starling_agent(text) ->
  Option<&str>`, `STARLING_AGENT_PATTERN`, `CHECKS_OFF_PATTERN`, `CONFIRM_COMBOS`, `WINDOWS_CONFIRM_COMBOS`,
  `CLOSE_COMBOS`, `WINDOWS_CLOSE_COMBOS`, `CLOSE_REASON`, `SEND_COMBOS`, `WINDOWS_SEND_COMBOS`, `FOCUS_KEYS`,
  `SAFE_KEYS`, `SAFE_COMBOS`, `WINDOWS_SAFE_COMBOS`, `MODIFIER_KEYS`, `CHORD_MODIFIERS`, `CHECK_VERBS`, `TEXT_VERBS`,
  `is_focus_key`, `has_line_break`, `presses_focus`, `leaves_field_at(text) -> i64` (-1: none), `tab_then_press`
  (`_tab_then_press`), `typed_key`, `FAST_INPUT_ROLES`, `FAST_VERBS`, `AX_FOCUS_FAILED`, `SENSITIVE_FIELD` (PyRe) /
  `SENSITIVE_FIELD_PATTERN`, `KNOWN_SCRIPTS`, `letter_script(c)`, `fast_name_ok`, `plain_line`, `normalized_score(&Answer,
  levels)`, `risk_answer(&[Answer], name)`, `py_float_repr`, `rule_command(cmd)` (the starling_gate view of a command).

### Rust: `starling_brain::tasks::routines`

`MAX_STEPS`; `Step { action, role, label, word: Option<i64> }` with `Step::new`, `Step::plan()`, `payload() -> Value`,
`Step::read(&Value, request) -> Result<Step, String>`, `resolve(&ElementTable, request) -> Result<Option<Command>,
String>`; `Routine { request, target, steps }` with `payload()`, `Routine::read(&Value)`; `Recording { request, target,
steps, eligible }` with `Recording::new(request, target)`, `acknowledge(&Command, hit: Option<&Value>)`,
`candidate(status) -> Option<Routine>`; `public_line(&Value, limit)` / `public_line_str`, `search_field`, `word(request,
Option<&Value>)`, `valid_goal(&Value, &Value)` (Python's `_public_line`, `_search_field`, `_word`, `_valid_goal`).
Errors are Python's ValueError messages ("invalid routine", "not a search field", ...).

### Swift

- `final class SafetyGate` — `init(_ decider: Decider? = nil, threshold: 0.6, timeoutS: 2.5, mode: "mutating", levels: 5,
  confirm: ((Command, Verdict) async throws -> Bool)? = nil, live: false, confirmations: true, platform: String? = nil,
  fastPath: true) throws` (STPyValueError "unknown platform 'x'"). Properties as Python's in lowerCamel; `held:
  Set<String>` lives in `heldBox: HeldKeys` (a lock-protected reference box: give the gate the session's box to share it);
  `reportedHeld: (() -> Set<String>)?` (WireGate's report, as in Rust). Methods `keysDown(_:_:)`, `heldKeys(_:)`,
  `mouseHeld(_:)`, `ruleCheck(_:_:)`, `needsRiskCheck(_:_:)`, `fastAllow(_:_:)`, `risk(...) async`, `assess(_ cmd, _ frame
  = nil, _ context = "", under:, targets: [STPyJSON], held: [String], allowFast:) async -> Verdict`, `check(_:_:_:)
  async`, `orderedVerdict(_:_:)`, `closes(_:)`, `finalize(_:_:) async`; static `floor(_:_:_:)`, `fastField(_:)`,
  `describe(_:_:_:)`.
- `struct Verdict(_ action, _ reason = "", _ risk = nil, _ decisionMs = nil, _ backend = "", fast: false)`.
- `enum STSafetyGate`: every module name above in lowerCamel or as the Python constant (`DENY_TEXT` is the compiled
  `STSafety.PyRe`, `DENY_TEXT_PATTERN` its text; `startsStarlingAgent`, `atCommandPosition`, `normalizeForDeny`,
  `deniedText(_:windows:)`, `leavesFieldAt`, `tabThenPress`, `unside`, `typedKey`, `fastNameOk`, `plainLine`,
  `normalizedScore`, `riskAnswer`, `floatRepr`, `terminalConfirm` ...).
- `enum STSafety`: `STSafety.PyRe` (Python `re` semantics: `search`, `found`, `finditer`, `sub`; usable by anyone who
  needs a Python pattern matched exactly, no ICU) and `STSafety.PyStr` (Python's `\w`, `\s`, `\d` and isalpha-with-script
  tables).
- `enum STTasksRoutines` (`MAX_STEPS`, `publicLine`, `searchField`, `word`, `validGoal`), `struct Step`, `struct Routine`,
  `final class Recording` (Python object semantics), same methods as Rust; errors are `STPyValueError`.

## Tests (all passing)

Fixtures in `shell/starling/clients/brain/agent/tests/fixtures/`, recorded with the venv's `python -I` by
`docs/starling-port/recorders/`:

- `gate_tests.json` (gate_tests.py: Starling's whole pytest suite run with the gate instrumented: 15,014 gate calls,
  assess with the decider's recorded answer, the question text and the offline check's text, finalize with the confirm's
  answer, WireGate calls with the client's reported keys; 4,019 module-function calls).
- `gate_sweeps.json` (gate_sweeps.py: 17,203 typed texts with every command position and the rule verdict per platform,
  2,330 field names, 12,296 typed keys, 2,505 elements, 20,190 rule cases, 24,000 ordered verdicts, 17,856 finalize,
  7,402 assess with scripted deciders (scores, NaN, out of range, no risk answer, malformed, failing, timing out,
  text-only), 930 in-order and streamed sequences, the pattern texts).
- `gate_unicode.json` (gate_unicode.py: Python 3.13 / unidata 15.1 tables, every code point).
- `routines_tests.json` (routines_tests.py: the routine tests instrumented) and `routines_sweeps.json` (routines_sweeps.py:
  1,124 function calls, 751 reads, 780 resolves, 900 recordings / 11,097 calls).
- And starling_gate's own `brain/gate/tests/fixtures/gate_cases.json` (unchanged).

Rust (`cargo test -p starling-brain --test gate_fixtures --test gate_python --test gate_parity --test routines_fixtures
--test routines_python`): **96 tests** — gate_fixtures 14 (every fixture section above and the pattern texts, 0
differences), gate_parity 1 (all 11,696 rule cases of gate_cases.json through the whole SafetyGate, the 45
typed-Starling-agent cases starling_gate still lists as pending included), gate_python 69 (Starling's gate tests ported,
plus: the gate and its futures are Send/Sync for tokio::spawn), routines_fixtures 1, routines_python 11.
Shared helpers: `tests/gate_support/mod.rs`. `cargo clippy -p starling-brain --tests` clean for these files.

Swift (`swift test --filter "SafetyGate|TasksRoutines"`, in the shared dev package with every other agent's files):
**66 tests** — SafetyGateFixtureTests 13 (same sections, 0
differences), SafetyGateParityTests 7 (gate_cases.json: 15,434 texts and 8,042 probes and fuzz through normalize_for_deny
and both deny patterns, 671,892 swept code points through 39 templates, all 11,696 rule cases through the whole gate,
Python's IGNORECASE for every letter, the class tables, the pattern texts), SafetyGateTests 32 (Starling's gate tests
ported), TasksRoutinesTests 14. Helpers: `SafetyGateSupport.swift`.

Ported Python tests: test_gate_floor (gate parts), test_safety_decider_fallback, test_gate_fast_path (gate parts),
test_gate_self_launch, test_hold_bypass_probes (gate parts), test_gate_quit_close (gate parts), test_safety_tasks_capture
(gate parts), test_risk_word_forms (gate parts), test_gate_round3 (gate parts), test_gate_focus_holds (gate parts),
test_routine_steps, test_routine_replay_asks_again (routine parts). The tests that drive the brain or the server over the
wire (test_gate_bypasses, test_gate_preview, test_gate_round4/5, the server halves of the files above, test_routines)
wait for those modules' ports; every call they make into the gate or the routines is in gate_tests.json /
routines_tests.json and replayed exactly.

## Left out or different, and why

- **Scores are floats.** `Answer.score` is `f64` / `Double` in both decide ports, so a score the Python held as an int
  prints as a float in "unusable risk score 5.0" (Python: `5`), and a str, bool or bytes score cannot reach the gate (1
  recorded call skipped, counted in the test).
- **Step limits.** Python's `re` never gives up. starling_gate / pycompat (Rust) and `STSafety.PyRe` (Swift) stop after
  50 million steps; a deny pattern that runs out denies, a typed-Starling-agent search that runs out refuses. No recorded
  input comes near it. Worst known inputs at the 2,000-character type cap (`sh$(` repeated): Python ~10 ms; Swift debug
  build ~1.5 s (release is far faster); the ported speed tests use a looser bound than Python's 50 ms.
- **An offline check that fails** (a test-replaced `fallback` that errors) counts as no usable score (the gate asks);
  the Python raises.
- **Recording.acknowledge** with an element that has no `role` keeps a "plan" step (Python raises KeyError; tables always
  carry a role).
- **gate_cases.json `reported`** (server/dispatch.py's `_reported_name`) is not run in Swift: it is dispatch's, for its
  port (Rust: starling_gate's parity test runs it).
- **starling_gate is unchanged** (it stays Starling's): its own rule layer still lacks the typed-agent rule and its
  pending_rust.json still lists those 45 cases; `starling_brain::safety::gate` adds the rule on top and matches Python on
  all of them.
- `terminal_confirm` is ported (Rust: stdin on a blocking thread; Swift: `readLine` on a detached task; 60 s) but not
  tested (interactive).
