# lines (commands, elements, draw, instant): done

Starling's `commands.py`, `elements.py`, `draw.py` and `instant.py` (Starling @ e369e3e, MIT) in Rust and Swift, held to
the Python by fixtures recorded from it and by ports of its tests. All tests pass (Rust: the shared crate; Swift: the
shared dev package `swiftdev/make.sh lines` and an isolated one).

| Python | Rust (`starling_brain::…`) | Swift (`StarlingBrain`) |
|---|---|---|
| `commands.py` | `src/commands.rs` (`commands`) | `Commands.swift` (`STCommands`, `Command`, `Rejected`, `Parsed`, `LineParser`) |
| `elements.py` | `src/elements.rs` (`elements`) | `Elements.swift` (`STElements`, `ElementTable`, `ElementStore`) |
| `draw.py` | `src/draw.rs` (`draw`) | `Draw.swift` (`STDraw`, `Bad`, `DrawBudget`) |
| `instant.py` | `src/instant.rs` (`instant`) | `Instant.swift` (`STInstant`, `Intent`, `InstantError`) |

## What is reused, what is ported

- **Rust**: the grammar is Starling's own `starling_lines` (parse_line, LineParser, grid, quote/unquote, draw parse,
  format_line, to_frame, asks_for_secret, strip_links), already held to the Python by its 5.4 MB fixture. `commands.rs`
  and `draw.rs` re-export it and add what the brain's Python has beyond it. Its fixture is run again here through the
  brain's own `parse_line` / `LineParser` (which read the brain's host), and it passes.
- **Swift**: StarlingCore's `CommandParser` / `DrawParser` are the Mac client's readers, not the brain's. Checked against
  Starling's line fixture (14,921 lines without a table, Mac keys): 3,130 differ in kind (command / refused / prose) and
  274 more in the refusal's words (no element tables, no link rules, `point "..."` refused, different messages). So
  the brain's grammar is ported whole into StarlingBrain, line for line the Python; StarlingCore is not touched.
- Swift regexes go through `PyPattern` (Decide/PyPattern.swift: Python's `\s \w \d \b . $` and IGNORECASE's own
  folding, `ı`~`i`, `ſ`~`s`, never ICU's `ß`~`ss`), text through `STPy` (PyCompat.swift). Rust through
  `starling_pycompat`. Links and platforms: `open_links` / `STOpenLinks`, `platforms` / `STPlatforms`, keys:
  `act::keys` / `STActKeys` (foundations').

## Public API (Python names; Rust snake_case, Swift lowerCamel in `FF<Module>`)

### commands
- Constants: `VERBS` (with the drawing verbs), `VERB_ALIASES` (with the drawing aliases), `INK_VERBS`, `ELEMENT_VERBS`,
  `MUTATING`, `POINTER`, `RECT_VERBS`, `SHOW_VERBS`, `ELEMENT_REF_VERBS`, `COORD_VERBS`, `GUIDE_VERBS`, `STRING_VERBS`,
  `MAX_STROKES_PER_TURN` (6), `MAX_STROKE_POINTS` (40), `MAX_WAIT_MS`, `MIN_COPY_PX`, `MAX_TYPE_CHARS`,
  `MAX_POINT_CHARS`, `MAX_OPEN_CHARS`, `MAX_LABEL_CHARS`, `MAX_ELEMENT_ID`, `NAME_KEYS`, `PIXELS`, `NORM1000`,
  `COORDINATE_SPACES`, `GRID`. Rust: `&[&str]` slices; Swift: `Set<String>` / `[String: String]` (same names, upper case).
- `Command { verb, args, raw, index, source }`, `.summary()`, `.as_written()` / `.asWritten`; `Rejected { raw, reason,
  index }`; `Parsed` (Rust enum `Command | Rejected` with `.to_json()`; Swift enum `.command | .rejected` with
  `.command`, `.rejected`, `.raw`, `.index`, `.json`). Rust `Command` is `starling_lines`' (args a `serde_json::Map`;
  `summary()` from the `CommandExt` trait); Swift `args` is an `STPyDict` (Python's ordered dict), with `int(k)`, `str(k)`.
- `parse_line(line, width, height, index, elements)` → `Option<Parsed>` / `Parsed?`, reading key names as the brain's
  host does (Python's `sys.platform`); Rust `parse_line_as(..., windows_keys)` for an explicit host.
- `LineParser::new(width, height, space, elements) -> Result<_, String>` (Rust: a wrapper derefs to the grammar's parser:
  `.feed`, `.flush`, `.buffer`, `.count`, `.prose`, `.elements`; `new_as` for an explicit host) /
  `try LineParser(width:height:space:elements:)` (Swift struct, `mutating feed/flush`). Refusals are ValueError's text.
- `parse_all(text, width, height, space, elements)` (Rust `Result<Vec<Parsed>, String>`, `parse_all_as`; Swift throws).
- `quote`, `unquote` (Python's `_unquote`), Swift also `unterminatedQuote`; `element_name`, `element_role`,
  `element_describe`, `element_names`, `element_dialog`, `command_element`, `element_text`, `describe_command`.
- `grid_to_px`, `grid_len_to_px`, `format_command`, `grid_to_frame`, `coordinate_space(provider_space, override)` (the
  provider's `coordinate_space` attribute, None/nil when it has none; Err/throws for an unknown override),
  `model_space(model)`.
- Element tables for the parser: Rust `Elements { table: Value, items }` (`ElementTable::as_elements()`, or a plain map
  with `table: Null`); Swift protocol `CommandElements` (`ElementTable` conforms; `ElementMap` is a plain dict).

### elements
- `MAX_ELEMENTS`, `MAX_WIRE_ELEMENTS`, `MAX_TEXT`, `PROMPT_VALUE_CHARS`, `TEXT_KEYS`, `LAYERS`, `ACTIONABLE`.
- `clean_text` / `STElements.cleanText` (Python's `_clean_text`, which dispatch.py imports).
- `parse_table(data)` → `Result<ElementTable, String>` / `throws` (ValueError's text).
- `ElementTable::new(table, frame_seq, width, height, elements: Vec<(i64, Value)>, truncated)` /
  `ElementTable(table, frameSeq, width, height, [(Int, STPyDict)], truncated:)`: `.table`, `.width`, `.height`,
  `.truncated`, `.t`, `frame_seq()` / `.frameSeq` (shared and moved forward in place, as the Python object),
  `.get(n)`, `.len()` / `.count`, `.contains(n)`, `.elements()` / `.elements` (client's order), `.keys()` / `.keys`,
  `.fits(w, h)`, `.lines(space, limit)` (Swift defaults "pixels", MAX_ELEMENTS), `.state_text(limit)` / `.stateText()`.
- `ElementStore`: `latest()` / `.latest`, `received()` / `.received`, `put(table)`, `receive(data)` (Err/throws for a
  bad full table), `clear()`, `for_frame(w, h)` / `forFrame`, `async next_table(previous)` / `try await nextTable`,
  `async wait_for(seq, w, h, timeout_s)` / `waitFor(seq, w, h, timeout: 0.3)`. Rust: share as `Arc<ElementStore>`, tables
  are `Arc<ElementTable>` ("the same table" is `Arc::ptr_eq`); Swift: a class, tables compared with `===`.

### draw
- `SHAPES`, `DRAW_VERBS`, `DRAW_ALIASES`, `ELEMENT_SHAPES`, `ELEMENT_DRAW_VERBS`, `ALL_DRAW_VERBS`, `LEGACY_KEYS`,
  `MAX_LABEL`, `MAX_TEXT`, `MAX_CARD`, `MAX_ANSWER`, `MAX_STROKE_POINTS` (48), `MAX_INK_MOVES`, `MAX_STEP`, `MAX_WIDTH`,
  `SPEED_PRESETS`, `MIN_SPEED`, `MAX_SPEED`, `COLORS`, `REFUSED_ICONS`, `MIN_ALPHA`, `LABELED`, `NEEDS_TEXT`, `WIDTHS`,
  `ICONS`, `PACED`, `EVENT_KINDS`.
- `Bad`, `tokens` (Rust `Result<Vec<String>, &str>`, Swift `Result<[String], Bad>`), `unquote`, `asks_for_secret`,
  `strip_links`, `parse`, `base_verb`, `format_line`, `to_frame`, `is_legacy`, `text_of`,
  `feedback_line(kind, ids, by)` (Swift defaults `nil`, "user").
- `DrawBudget { per_turn: 12, per_window: 24, window_s: 10.0, max_kept: 8, answers_per_turn: 2, times, turn_count,
  turn_answers, kept, kept_anonymous }` with `new_turn`, `check(cmd, now)`, `cleared`, `release(cmd)`,
  `dismissed(ids)`. Rust: `DrawBudget::default()` plus struct update; Swift: a class (shared, as the Python object),
  `DrawBudget(perTurn:perWindow:windowS:maxKept:answersPerTurn:)`.

### instant
- `REPEAT_WINDOW_S`, `NOTCH_PX`, `DEFAULT_NOTCHES`, `MAX_NOTCHES`, `MAX_OPEN_CHARS` (60), `PAGE_FRACTION`, `MAX_PAGES`,
  `MAX_LINK_CHARS`, `SHORTCUT_PHRASES`, `BROWSER_ONLY`, `BROWSER_NAMES`.
- `Intent { kind, text, keys, dx, dy, button, count, scale, pages }` (`Intent::new(kind)` / `Intent(kind, ...)`),
  `InstantError` (its message is for the user).
- `match(text, last_scroll, now, platform, app)`: Rust `instant::r#match(...) -> Result<Option<Intent>, String>`,
  Swift `try STInstant.match(_:lastScroll:now:platform:app:)`. Err/throws: ValueError (an unknown platform where a rule
  needs it; `int()` of a page count IGNORECASE let through, "scroll down fıve pages", as the Python raises).
- `plan(intent, width, height, pointer)` → `Result<Vec<String>, InstantError>` / `throws`; `is_browser(app)`;
  `scaled(v, k)` (Python's `_scaled`); `pointer_in_frame(gx, gy, frame, displays)` (displays: display id → its
  session.create entry; Rust `BTreeMap<i64, Value>`, Swift `[Int: STPyJSON]`).

## Tests (all passing)

Fixtures recorded from the Python by `docs/starling-port/recorders/{commands,elements,draw,instant}.py` into
`shell/starling/clients/brain/agent/tests/fixtures/{commands,elements,draw,instant}.json` (0.3, 0.8, 6.3, 4.2 MB), plus
Starling's `brain/lines/tests/fixtures/lines_cases.json`.

| | Rust (`brain/agent/tests/`) | Swift (`Tests/StarlingBrainTests/`) |
|---|---|---|
| commands | `commands.rs`: 22 (+1 unit) | `CommandsTests.swift`: 23 |
| elements | `elements.rs`: 18 | `ElementsTests.swift`: 18 |
| draw | `draw.rs`: 21 | `DrawTests.swift` (`BrainDrawTests`): 22 |
| instant | `instant.rs`: 24 (+1 unit) | `InstantTests.swift`: 24 |

`Tests/StarlingBrainTests/LinesFixtures.swift` finds and reads the fixtures for the Swift tests.

What they hold: every constant; quote/unquote; the element helpers over 36 elements; Starling's 20,237 lines, 318
streamed sessions and 45 templates × 17,228 swept code points (Swift; Rust through the brain's host-reading parser);
6,295 texts through asks_for_secret / strip_links (Swift); 33,608 generated draw lines with their canonical line, base
verb, legacy flag and text; to_frame and grid_to_frame at 9-14 frame sizes; DrawBudget scripts and every feedback line;
_clean_text on every code point; 87 parse_table payloads; ElementTable lines / state_text / fits; ElementStore scripts
(incl. Python's `==` of `[128.0, 96]` and `[True, True]`) and its waits (shared table moved forward in place, the
paused-clock timeout, cancellation); 7,604 instant phrases, 5,984 phrase × platform × app × host × recent-scroll cases,
46 templates × 13,121 code points, 4,600 plans, browsers, `_scaled`, 1,305 pointer mappings. Ported Python tests:
test_commands.py (all), test_coordinates.py (parsing), test_elements.py (grammar, table, store), test_element_text.py,
test_draw.py (grammar, limits, legacy, feedback, links, secrets, colours, kept slots), test_instant.py (grammar, plan,
pointer), test_instant_browser_only.py and test_instant_shortcuts.py (matching), test_open_links*.py (instant and
parser halves).

Slow ones (2 busy cores, debug): the code point sweeps. Rust instant sweep ~45 s; Swift CommandsTests ~75-120 s,
InstantTests ~40-60 s (both split over cores with concurrentPerform).

## Left out or different, and why

- Tests that need the session, the planner loop, the gate or the prompt (the wire halves of test_instant*.py,
  test_draw.py's server and prompt tests and `Brain.draw_event` / `Session.draw_event`, test_elements.py's gate and server
  tests, test_open_links.py's brain run) belong to those modules' ports.
- Rust `ElementTable`'s `frame_seq` is atomic behind `frame_seq()` / `set_frame_seq()` and its elements are reached by
  methods (`elements()`, `get`, `keys()`), so a store's in-place move is seen by every holder as in the Python.
- A payload that is not a JSON object reads as one with no fields ("invalid element table id"); Python would raise
  AttributeError. `element_role` of a list or dict role prints JSON text (Python's repr); roles are always text after
  parse_table.
- `pointer_in_frame` takes `gx`, `gy` as floats (the session converts the JSON); Python's OverflowError for an infinite
  product cannot happen inside the bounds it checks.
- `_SHORTCUT`'s named groups: each alternative is tried in order as `^(?:...)$`, which is exactly what its `lastgroup`
  reports (neither regex port has named groups).
- Swift `ElementStore.waitFor` cancelled returns what it has (Python raises CancelledError); `nextTable` is `async
  throws` and throws CancellationError, as the Python raises.
- Swift names: `Command`, `LineParser` also exist in StarlingCore (the client's); inside StarlingBrain these mean the
  brain's, and code importing both writes `StarlingBrain.Command`.
