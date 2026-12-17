# foundations-rust (Rust): status

**Done.** Every module in the brief is ported into `shell/starling/clients/brain/agent` (crate `starling-brain`),
held to fixtures recorded from the Python and to ports of the modules' own Python tests. All of it passes, in the
shared crate (`cargo test -p starling-brain`) and in a scratch crate of these files only. `cargo clippy -p
starling-brain --all-targets` is clean, and so is clippy for `x86_64-pc-windows-msvc` (lib and tests). rustfmt
(edition 2024, `clients/rustfmt.toml`) is clean on every file.

Then (coordinator, 16:29): the server port (`src/server/`), done; see `server.md`.

## Modules

| Python | Rust | Tests (all passing) |
|---|---|---|
| types.py | `src/types.rs` | `tests/clock.rs` (types.json) + 3 unit |
| clock.py | `src/clock.rs` | `tests/clock.rs` (3; clock.json) + 2 unit |
| telemetry.py | `src/telemetry.rs` | `tests/telemetry.rs` (12; telemetry.json, test_replay_bom/test_replay_tail reads) |
| platforms.py | `src/platforms.rs` | `tests/platforms.rs` (1; platforms.json) + 1 unit |
| privacy.py | `src/privacy.rs` (+ `src/capture/jpeg.rs`) | `tests/privacy.rs` (12; privacy.json, test_privacy.py) + 1 unit |
| redact.py | `src/redact.rs` | `tests/redact.rs` (11; redact.json, test_redact.py) + 1 unit |
| config.py | `src/config.rs` | `tests/config.rs` (8; config.json, test_config_*.py, test_storage_paths.py) |
| app_notes.py | `src/app_notes.rs` | `tests/app_notes.rs` (20; test_app_notes.py), `tests/app_notes_sweeps.rs` (4; app_notes_sweeps.json) |
| catalog.py | `src/catalog.rs` | `tests/catalog.rs` (8; catalog.json, test_catalog_*.py) |
| open_links.py | `src/open_links.rs` | `tests/open_links.rs` (4; open_links.json) |
| act/keys.py | `src/act/keys.rs` | `tests/act_keys.rs` (4) + 2 unit |
| act/mapping.py | `src/act/mapping.rs` | `tests/act_mapping.rs` (5) |
| act/events.py | `src/act/events.rs` | `tests/act_events.rs` (9; act_events.json, act_events_sweeps.json, test_act.py, test_mouse_hold.py) |
| act/executor.py (+ quartz.py's DryRunBackend) | `src/act/executor.rs` | `tests/act_executor.rs` (8; act_executor.json) |
| capture/gate.py | `src/capture/gate.rs` | `tests/capture_gate.rs` (7; capture_gate.json) |
| capture/ring.py | `src/capture/ring.rs` | `tests/capture_ring.rs` (11; capture_ring.json, ring tests of test_settle_race/test_frame_*.py) |
| safety/killswitch.py | `src/safety/killswitch.rs` | `tests/safety_killswitch.rs` (2) + 1 unit |
| tasks/__init__.py | `src/tasks/mod.rs` | `tests/tasks.rs` (9; tasks.json, test_task_queries.py, test_cli_task_history.py's store parts) |
| act/__init__.py, capture/__init__.py | `src/act/mod.rs`, `src/capture/mod.rs` | |

Counts: 138 integration tests in 18 files, plus 11 unit tests in these files (the crate's lib has 22).

## Public API (names are the Python's; `_private` names lose the underscore when public)

- **types**: `Message`, `DisplayGeometry`, `Frame` (+ builders, `mime/b64/data_url`), `FrameMeta` (the frame's `meta`
  dict, shared by clones as Python shares the object), `ToolSpec`.
- **clock**: `monotonic()` (tokio clock, so paused-time tests move it), `wall_now()`, `round_to`, `SessionClock`
  (share as `Arc`), `CLOCKS`, `ms`, `ActionTiming` (`clocks/format/to_dict`), `Clocks`.
- **platforms**: `PLATFORMS`, `PLATFORM_NAMES`, `platform_name`, `local_platform`, `resolve_platform`, `sys_platform()`,
  `set_brain_host(Some("windows"))` (the app), `as_brain_host(p)` (test guard, thread-local).
- **act::keys**: re-exports `starling_lines::keys::{KEY_NAMES, ALIASES, MODIFIERS, is_key, is_modifier}`; `KEY_CODES`,
  `MODIFIER_FLAGS`, `key_code`, `modifier_flag`, `flags_for`, `normalize_key(_as)`, `parse_combo(_as)`, `windows_keys`.
- **act::mapping**: `Mapping` (`new`, `for_frame`, `to_global`, `try_to_global`, `to_shot`, `scale_delta`).
- **act::events**: `OSEvent`, `HeldState`, `plan_events(&Command, Option<&Mapping>, &mut HeldState) -> Result<_,
  String>`, `release_all`, `SCROLL_PX_PER_LINE`, `TYPE_CHUNK`.
- **act::executor**: `INPUT_VERBS`, `ExecResult`, `trait Backend { name, post }`, `BackendError`, `DryRunBackend`,
  `Executor::new(backend, clock, Option<Arc<KillSwitch>>, live)`, `async execute(&Command, Option<&Frame>)`,
  `release_all()`.
- **safety::killswitch**: `KillSwitch` (`new/default/on_escape/trigger/stopped/reason`, all `&self`).
- **tasks**: `SCHEMA`, `Task`, `TaskRow/NoteRow/HistoryRow`, `TaskStore` (`new`, `in_memory(session)`, `open(path,
  session)`; `add/activate/done/get/active/list/recent/note_targets_since/note/note_for/notes/log/summary/close`,
  `task_rows/note_rows/history`); `pub mod routines` kept.
- **redact**: `MARK`, `MAX_SCAN`, `redact`, `scrub_long_tokens`, `redact_provider_text`, `error_text(name, message,
  host, limit)`, `ERROR_TEXT_LIMIT`, `remember_env`, `configured_secrets`, `proxy_passwords`, `set_system_proxies`;
  `*_in(.., &Env)` variants.
- **config**: `Env`, the constants (`DEFAULT_KEY_ENVS`, `DEFAULT_BASE_URLS`, `STARLING_ENVS`, `CWD_CONFIG(_UNTRUSTED)`,
  `DEFAULT_MAX_TURNS`, `DRIVE_MAX_TURNS`, `FIELDS`), `Config` (pub fields, Python defaults; `api_key(_source)`,
  `base_url(_unchecked)`, `ollama_think`, `set_key_env`, `turns_for`, `public_dict`, `get`), `ConfigValue`,
  `ConfigError`, `is_loopback`, `ws_proxy`, `check_base_url(_in)`, `split_spec`, `coerce`, `toml_loads`,
  `datetime_repr`, `load_config(path, overrides)`, `load_config_in(path, overrides, env, paths, cwd_config)`, app
  hooks `set_home_dir/home_dir/expanduser/set_config_paths/config_paths/set_warn_hook`.
- **telemetry**: `Telemetry` (`new/disabled/event/event_at/event_map/close`), `RunRecordError`, `ReadRunError`,
  `iter_run`, `read_run`, Python JSON text `float_repr/json_str/dumps/dumps_with/dumps_ordered`.
- **app_notes**: constants, `AppNotesError`, `app_key`, `shown_name_hint`, `Notes`, `AppNotes`
  (`new/in_data_dir/all/for_app/add/remove/clear`), test seams `ByteLock`, `Replace`, `SharingViolation`.
- **catalog**: constants, `Model`, `Catalog`, `parse`, `tested_ids`, `catalog_url`, `fetch`, `load(LoadOptions)`,
  `read_cache/cache_text/write_cache/valid_cached_model`, `Transport` + `reqwest_get`.
- **privacy**: `LIT`, `MAX_LIT_OUTSIDE`, `DEFAULT_PAD`, `lit_outside(_gray)`, `lit_outside_rects(_gray)`, `box_around`,
  `rects_of`, `FrameGuard`, `check(_gray)`, `decode_gray`.
- **capture**: `gate::{ChangeGate, Image, Mode, diff_score, downscale, fit_size, thumbnail, encode_jpeg, THUMB}`,
  `ring::FrameRing` (async `wait_for/wait_first/wait_change_after`), `jpeg::decode` (libjpeg-turbo's decode, exact).
- **open_links**: re-exports `starling_lines::links::{link_error, REFUSED, INVALID}`; `instant_link`,
  `scheme_match`, `domain_fullmatch`, `urlparse::{urlsplit, SplitResult, unquote, ip_address, IpAddress}`.

## Dependencies added to brain/agent/Cargo.toml

`serde_json` feature `float_roundtrip` (fixture floats read exactly, as Python reads them), `toml` 1 (config files),
`jpeg-encoder` 0.6.1 (capture), `zune-jpeg` 0.4 (progressive/CMYK fallback for privacy), `libc` (unix: flock,
localtime_r), `windows-sys` 0.61 (Windows: LockFileEx, GetLocalTime). Uses `providers::pyjson` (the providers
agent's `json.loads`) read-only in app_notes and telemetry.

## Fixtures

Recorded by foundations-rust (recorders in `docs/starling-port/recorders/`): `act_keys`, `act_mapping`,
`act_events_sweeps`, `safety_killswitch`, `platforms`, `open_links`, `capture_gate`, `capture_ring`, `privacy`,
`catalog`, `app_notes_sweeps`. Used from foundations-swift: `redact`, `act_events`, `act_executor`, `config`, `clock`,
`types`, `tasks`, `telemetry`. (`act_events.py`: I overwrote foundations-swift's recorder at 14:51 and rebuilt it; it
regenerates their `act_events.json` byte for byte.)

## Left out or different (and why)

- **TaskStore file**: a JSON file, not SQLite (no SQLite dependency; only the CLI used a file). Stores sharing a
  file behave as SQLite connections do: every read takes the file's current tables, every change holds an exclusive
  `<file>.lock` (flock / LockFileEx) from read to write, so parallel writers lose nothing (tested with 8 threads). A
  file that becomes unreadable is not overwritten. A multi-statement method commits once, not per statement.
- **TOML**: the `toml` crate (TOML 1.1, 64-bit ints) instead of tomllib (TOML 1.0, big ints). Known differing texts are
  listed in `tests/config.rs` (`TOML_DIFFERENCES`, `TOML_TEXT_DIFFERENCES`); TOML error texts differ. A
  `key_envs` value given as a string is kept as its characters. `py_int` saturates on overflow; ring_size `i64::MAX`
  counts as overflow.
- **JSON object key order**: serde_json maps are sorted, so nested objects in telemetry events and `dumps` come out
  sorted where Python keeps insertion order (top-level fields keep Python's order). Not changed: it would change
  serde_json for every agent (`preserve_order`).
- **NaN**: a serde_json value has no NaN, so `read_run` holds a Python-written NaN/Infinity as null.
- **Lone surrogates** (`"\ud800"` in a JSON file) read as U+FFFD (Rust strings cannot hold one): app_notes keeps
  such a note where Python drops it as unprintable.
- **RecursionError** (a JSON file nested ~10000 deep): Python lets it out of `AppNotes.all/for_app` and `read_run`;
  here it is an ordinary unreadable-file error.
- **OS error texts**: app_notes' read errors are Python's (`[Errno 21] Is a directory: '...'`) on macOS/Linux; on
  Windows and for write errors they are Rust's text.
- **JPEG**: `encode_jpeg` makes valid JPEGs, but not libjpeg's exact bytes (decoded thumbnails match). Decoding is
  libjpeg-turbo-exact for baseline files (every non-progressive privacy fixture is byte-identical); progressive and
  CMYK files fall back to zune-jpeg (within a few levels). The h1v2 fancy-upsampling path is untested (no fixture
  makes one).
- **Environment**: `os.environ` is the `Env` type (tests pass one, no `set_var`); the OS proxy setting comes from
  `set_system_proxies`; file locations are set by the app (`set_home_dir`, `set_config_paths`).
- **redact.error_text** takes the exception's class name, message and request host instead of an exception object.
- **catalog**: the reqwest transport needs the app to install a rustls crypto provider (the workspace uses
  `rustls-no-provider`).
- **act**: OS posting (quartz.py, windows.py) is not part of this brief; `DryRunBackend` is in executor.rs.
  `release_all` with an unknown held key gives keycode None where Python raises KeyError (unreachable: keys are
  checked when held).

## Names for the rename (anything not the plain word)

All references to the name in these files are the plain word in one of three cases (`starling`, `Starling`,
`STARLING`), which the planned mechanical rename covers: env vars `STARLING_*` (config.rs, tests/config.rs), file
names `starling.toml`, `~/.config/starling/config.toml`, `~/.starling` (config.rs), the catalog user agent
`starling-catalog/1`, `Model::drives_starling`, the embedded tested_models.json text, executor error texts ("open
needs the Starling app client"). No URLs, bundle ids, author names, hashes, or hex/base64 encodings of the name in
these files or in the fixtures they use (searched, case-insensitive). One abbreviation: tests' temp folder prefix
`ffb-` ("starling-brain"), in tests/{catalog,config,app_notes,app_notes_sweeps,tasks,telemetry}.rs.
