# foundations-swift: status (done)

Swift port of Starling's foundation modules (Starling @ e369e3e, MIT) into `Sources/StarlingBrain/` (target
StarlingBrain, Swift 5 mode, Foundation only: builds and passes on Linux). Every file starts with the line naming the
Python module it ports. **All 119 XCTests pass on Linux** in the shared dev package (`swiftdev/make.sh
foundations-swift`), with the real Commands.swift and every other agent's file compiled in; the fixtures behind them
hold several thousand recorded Python cases.

## Module → file

| Python | Swift | Tests (XCTest) |
|---|---|---|
| (Python's own str/json/re/urllib/ipaddress rules) | `PyCompat.swift` | `PyCompatTests` (2; fixture `pycompat_swift.json`, 5622 cases) |
| types.py | `Types.swift` | `TypesTests` (2; `types.json`) |
| clock.py | `Clock.swift` | `ClockTests` (2; `clock.json`) |
| telemetry.py | `Telemetry.swift` | `TelemetryTests` (5; `telemetry.json`) |
| platforms.py | `Platforms.swift` | `PlatformsTests` (1; `platforms.json`) |
| privacy.py | `Privacy.swift` | `PrivacyTests` (8) |
| redact.py | `Redact.swift` | `RedactTests` (13; `redact.json`, 347 cases + 48 error_text) |
| config.py (+ Python's tomllib) | `Config.swift` | `ConfigTests` (14; `config.json`: 100 TOML docs, 118 load_config scenarios, helpers) |
| app_notes.py | `AppNotes.swift` | `AppNotesTests` (16) |
| catalog.py | `Catalog.swift` | `CatalogTests` (8) |
| open_links.py | `OpenLinks.swift` | `OpenLinksTests` (3; `open_links.json`) |
| act/keys.py | `Act/Keys.swift` | `ActKeysTests` (5; `act_keys.json`) |
| act/mapping.py | `Act/Mapping.swift` | `ActMappingTests` (4; `act_mapping.json`) |
| act/events.py | `Act/Events.swift` | `ActEventsTests` (8; `act_events.json`, `act_events_sweeps.json`) |
| act/executor.py (+ quartz.py's DryRunBackend) | `Act/Executor.swift` | `ActExecutorTests` (7; `act_executor.json`) |
| capture/gate.py | `Capture/Gate.swift` | `CaptureGateTests` (3; `capture_gate.json`: Pillow's own pixels) |
| capture/ring.py | `Capture/Ring.swift` | `CaptureRingTests` (9) |
| safety/killswitch.py | `Safety/Killswitch.swift` | `SafetyKillswitchTests` (3; `safety_killswitch.json`) |
| tasks/__init__.py | `Tasks/Tasks.swift` | `TasksTests` (6; `tasks.json`) |

Test helper: `Tests/StarlingBrainTests/FoundationsFixtures.swift` (finds the fixtures from `#filePath` with symlinks
resolved; reads them with Python's JSON rules). The tests also port the modules' own Python tests (test_act.py,
test_redact.py, test_model_errors.py, test_config_*.py, test_storage_paths.py, test_providers.py's config tests,
test_app_notes.py's store tests, test_catalog_*.py, test_privacy.py, test_frame_notifications.py,
test_settle_race.py's ring tests, test_safety_tasks_capture.py, test_task_queries.py, test_data_dir.py,
test_replay_tail.py).

Fixtures recorded by foundations-swift (recorders in `docs/starling-port/recorders/`): `redact.json`,
`pycompat_swift.json` (+ `pycompat_tables_swift.py`, which generates PyCompat's Python 3.13 character tables),
`config.json`, `act_executor.json`, `tasks.json`, `clock.json` + `types.json` (clock.py), `telemetry.json`,
`act_events.json` (its recorder is now foundations-rust's rebuild; same bytes). Used from foundations-rust:
`act_keys`, `act_mapping`, `act_events_sweeps`, `capture_gate`, `open_links`, `platforms`, `safety_killswitch`.

## Public API (names are the Python's, lowerCamelCase)

**PyCompat.swift** (for any module that reads text as Python does):
- `STPy`: character classes from Python 3.13's tables (`isPrintable/isSpace/isDecimal/isDigit/isNumeric/isAlpha/
  isUpper/isLower/isAlnum/isWord` on a scalar; `isPrintable/isSpace/isDecimal/isDigit/isAlpha/isAlnum/isAscii` on a
  str), `digitValue`; str by code point: `len`, `slice(s, a, b)`, `eq` (code-point `==`), `strip/lstrip/rstrip`
  (± chars), `split(s, maxsplit:)`, `split(s, sep, maxsplit:)`, `partition`, `rpartition`, `find`, `rfind`,
  `contains`, `count`, `replace`, `startsWith`, `endsWith` (± `anyOf:`), `removePrefix`, `removeSuffix`, `lower`
  (full mapping, final sigma); `repr(String)`, `repr(Double)`, `repr([String])`, `formatFixed`, `formatG`,
  `formatPercent`, `hex`; `round(x)` (ties to even), `round(x, n)`; `int(text)` / `parseInt(text)` (Python `int()`,
  `overflow` flag), `float(text)`.
- `STPyJSON` (ordered, int/float apart, Python `==`) + `STPyDict` (insertion-ordered; dictionary literals keep
  order); `STPy.jsonLoads` (C scanner and its error texts: `STPyJSONError`), `STPy.jsonDumps(_, ensureAscii:indent:
  sortKeys:)` (byte for byte Python), `STPy.jsonString`; conversions to and from StarlingCore's `JSONValue`.
- `STPyRe` (Python `re` calls on NSRegularExpression: `search`, `match`, `fullmatch`, `finditer`, `sub(s) { m in }`,
  `sub(s, template:)`, `split`; `ignoreCase:` is Python's IGNORECASE exactly (ı/İ/K/ſ, never ß for ss); building
  blocks `STPyRe.s/.notS/.sBody/.w/.wordStart/.wordEnd/.b`), `STPyMatch` (`group`, `start`/`end` in code points,
  `before(n)`).
- `STPy.urlsplit` → `STPySplitResult` (`hostname`, `username`, `password`, `port() throws`), `STPy.unquote`,
  `STPy.ipAddress` → `STPy.IPAddress` (`isLoopback`, `ipv4Mapped`); `STPyValueError`.

**Types.swift**: `Message(role:content:)`, `DisplayGeometry(displayId:x:y:widthPt:heightPt:scale:isMain:)` (also
positional), `final class Frame` (by reference: `jpeg, width, height, t, seq, display, changed, diff, label, meta:
[String: STPyJSON]`; `mime`, `b64()`, `dataUrl()`, `copy()`), `ToolSpec(name:description:parameters: STPyDict)`.

**Clock.swift**: `STClock.clocks`, `.ms(a, b)`, `.monotonic()`, `.time()`; `open class SessionClock(monotonic:wall:)`
(`now()` open, `fromMono`, `wall`, `t0Mono`, `t0Wall`); `final class ActionTiming` (`clocks()`, `clockList()`,
`format()`, `toDict()`).

**Telemetry.swift**: `final class Telemetry(_ runsDir, _ clock, sessionId:, enabled:) throws` (`event(type, [k: v])`,
`event(type, fields: STPyDict)`, `close()`, `path`, `sessionId`); `RunRecordError(line, message, unterminated)`;
`STTelemetry.iterRun(path) { record in }`, `STTelemetry.readRun(path)`.

**Platforms.swift**: `STPlatforms.platforms`, `.platformNames`, `.localPlatform()`, `.resolvePlatform(_:) throws`.
The brain's own OS is `STActKeys.hostIsWindows` (Python's `sys.platform == "win32"`).

**Redact.swift**: `STRedact.mark`, `.maxScan`, `rememberEnv`, `configuredSecrets()`, `proxyPasswords()`,
`redact(_:extra:)`, `scrubLongTokens`, `redactProviderText(_:extra:)`, `errorText(_ error:, limit:)`,
`errorText(name:detail:host:limit:)`; `protocol STPyError { pyTypeName; pyMessage; requestHost }` (adopt it so
`errorText` names your error as Python names the exception); `STRedact.environment` (settable).

**Config.swift**: `final class Config` (every field with the Python default; `apiKey`, `apiKeySource`, `baseUrl
throws`, `baseUrlUnchecked`, `ollamaThink`, `setKeyEnv`, `turnsFor`, `publicDict()`, `get(pythonName)`;
`environment` closure = where key values are read, so Murmur can supply keys from its keychain); `STConfig`
(`defaultKeyEnvs`, `defaultBaseUrls`, `starlingEnvs`, `cwdConfigUntrusted`, `defaultMaxTurns`, `driveMaxTurns`,
`loadConfig(_ path:, overrides:, environment:) throws`, `checkBaseUrl`, `wsProxy`, `_isLoopback`, `splitSpec`,
`checked`, `checkedOllama`, `apply`, `coerce`, `decodeUTF8Sig`, `expandUser`; settable `configPaths`, `cwdConfig`,
`defaultDataDir`, `warn`); `ConfigError`; `STTomllib.loads` → `STTomlTable` / `STTomlValue`; `TOMLDecodeError`.

**AppNotes.swift**: `final class AppNotes(path)` / `.inDataDir(dir)` (`all()`, `forApp(name)`, `add(app, line)`,
`remove(app)`, `clear()`), `AppNotesError`, `STAppNotes` (`fileName`, `maxApps`, `maxLines`, `maxChars`,
`maxAppName`, `appKey`, `shownNameHint`).

**Catalog.swift**: `Model` (`drivesStarling()`, `dict`), `final class Catalog` (`date`, `filtered(vision:tools:)`),
`CatalogError`, `STCatalog` (`catalogVendors`, `ttlS`, `parse`, `testedIds`, `catalogUrl`, `fetch(url, transport:)
async`, `cachePath`, `load(vendor, cfg, refresh:, now:, transport:, testedPath:) async throws`, `toJson`,
`Transport`, `HTTPError`, `testedModelsJSON`).

**OpenLinks.swift**: `STOpenLinks.scheme`, `.refused`, `.invalid`, `instantLink(name)`, `linkError(name)`.

**Act/**: `STActKeys` (`keyCodes`, `aliases`, `modifierFlags`, `modifiers`, `normalizeKey`, `parseCombo`,
`flagsFor`, `hostIsWindows`); `struct Mapping` (`forFrame`, `toGlobal`, `toShot`, `scaleDelta`); `struct OSEvent`
(`describe()`), `final class HeldState` (`modifiers`, `flags`, `describe()`, `copy()`),
`STActEvents.planEvents(_ cmd: Command, _ mapping, _ held) throws` (+ `planEvents(verb:args:mapping:held:)`),
`STActEvents.releaseAll(held)`, `PlanError` (the Python exception's text); `protocol InputBackend`,
`open class DryRunBackend` (`posted`), `final class ExecResult`, `STActExecutor.inputVerbs`, `open class
Executor(_ backend, _ clock, _ killswitch, live:)` (`execute(_:_:) async throws`, `releaseAll()`, `held`, `pointer`,
`pressedAt`, `userEventCount`): subclass it for the wire sink.

**Capture/**: `STImage` (Pillow's pixels: "L"/"RGB"/"RGBA"; `convertL()`, `convertRGB()`, `resize(w, h)` = Pillow 13
BILINEAR exactly, pass order and RGBA premultiplying included), `protocol STJPEGCodec` (the client supplies it:
`STCaptureGate.codec`), `STCaptureGate` (`thumb`, `fitSize`, `downscale`, `encodeJpeg`, `thumbnail`, `diffScore`),
`final class ChangeGate(threshold:heartbeatS:)` (`check(img, t)`); `final class FrameRing(_ size)` (`push(_:seq:)`,
`notify()`, `latest`, `newest`, `seq`, `changedAfter`, `waitFor(_:timeout:poll:) async`, `waitFirst`,
`waitChangeAfter(_:timeout:clientT:)`, `changes`, `lastChangedT`), `STCaptureRing.showsAfter`.

**Privacy.swift**: `STPrivacy` (`lit`, `maxLitOutside`, `litOutside`, `boxAround`, `litOutsideRects`, `rects`,
`check`, each on an `STImage` or on JPEG through the codec), `final class FrameGuard(rects, size:, limit:)`
(`check(image)`, `check(jpeg)`, `learn`, `heldTooLong()`, counters, `tripped`, `log`, settable `monotonic`).

**Safety/Killswitch.swift**: `final class KillSwitch(windowS:)` (`onEscape`, `trigger`, `stopped`, `reason`).

**Tasks/Tasks.swift**: `final class TaskStore(_ path = ":memory:", session:) throws` (every Python method, each
`throws SQLiteError`), `TasksTask(id:title:status:)`, `STTasks.schema`.

## Different from the Python, and why

- **Names**: Python's `tasks.Task` is `TasksTask` (`Task` would shadow Swift concurrency's `Task` for the whole
  target). StarlingCore's `DisplayGeometry`, `Mapping`, `OSEvent`, `HeldState` and `AppNotes` are the Mac client's
  (other fields, rounding, typing chunks, the client-side notes UI), not the Python's, so StarlingBrain has its own of
  each; inside StarlingBrain the bare name is the brain's and StarlingCore's is `StarlingCore.X`. StarlingCore's
  `Keys` lacks three aliases and the Windows "delete" rule, so `STActKeys` is the brain's table.
- **Paths and environment are parameters** (Murmur keeps its own settings): `STConfig.configPaths/cwdConfig/
  defaultDataDir`, `loadConfig(environment:)`, `Config.environment`, `STRedact.environment`; warnings go through
  `STConfig.warn` (stderr by default).
- **Images**: Pillow images are `STImage`; JPEG encode and decode are the client's (`STCaptureGate.codec`; none on
  Linux). The privacy checks take decoded frames (or JPEG through the codec). `STPrivacy.check` throws
  `STPyValueError` (Python: RuntimeError) with the same text.
- **Async**: `FrameRing.waitFor` in a cancelled task returns nil at once (Python raises CancelledError);
  `Executor.execute` throws CancellationError where Python raises CancelledError, after letting go of held input.
  `STCatalog.load`/`fetch` are async (URLSession; tests pass a fake `Transport`); network failures are named from
  URLError codes ("ConnectError", "ReadTimeout", "TransportError") where httpx names its exception classes.
- **SQLite** is the system library opened at run time (dlopen; on macOS `/usr/lib/libsqlite3.dylib`), with Python's
  sqlite3 transaction rule (BEGIN before a write, commit after).
- **Windows-only code is not ported**: app_notes' msvcrt locking and sharing retries, catalog's replace retries (the
  Swift brain runs on macOS and Linux; Murmur's Windows app gets the Rust port).
- **Values Swift cannot hold**: a lone surrogate in JSON becomes U+FFFD; JSON integers beyond 64 bits become floats;
  TOML/env integers beyond 64 bits are clamped (their text kept, so `ring_size`'s range check and message match). A
  `key_envs` value that is a string (Python keeps the str and iterates its characters) is held as that list of
  characters, so the same env vars are read. Swift dictionaries compare keys by canonical equivalence, so two keys
  that differ only in Unicode normalization collide (Python keeps both); every other comparison is by code point.
- **Unicode**: Python 3.13's tables (Unicode 15.1) are generated into PyCompat; regex `\w`/`\b` use `\p{L}\p{N}_` on
  ICU's Unicode data, and `lower()`'s final-sigma context uses Swift's cased/case-ignorable properties.
- **Python exceptions with no Swift counterpart**: `release_all` with a key KEY_CODES does not know (only a failed
  `hold` can leave one) gives it no keycode instead of raising KeyError; tomllib's RecursionError for a key of more
  than 1000 parts is a TOMLDecodeError; OSError texts are "[Errno N] strerror: 'path'" from the C library.
- Not ported (as PLAN.md says): the Python OS backends (act/quartz.py except DryRunBackend, act/windows.py, capture
  backends) and the CLI. PyCompat.swift is an addition: the Swift counterpart of Starling's Rust `starling_pycompat`,
  used by these ports and available to the others.
