# audio (the whole package): done

All of the upstream brain's `audio/` package is ported to Rust and Swift: voice activity (`vad.py`), what a finished
recording asks for (`utterance.py`), early transcription (`early.py`), **the voice pipeline that acts before the user
stops talking (`voice.py`)**, the audio sources (`sources.py`), every speech-to-text engine (`stt.py`) and the
on-device model catalog and runner (`local_speech.py`). Each is held to the Python by fixtures recorded from it, and
its Python tests are ported. What needs a real model, microphone or network sits behind a protocol Murmur fills in;
the tests use fakes and never touch the network, the microphone or real input.

**Tests: Rust 64, Swift 61, all passing.** (Rust in the shared crate; Swift in an isolated dev package,
`scratchpad/swiftdev/audio-iso`, which links every StarlingBrain file and only my tests.)

| Python | Rust (`starling_brain::audio::…`) | Swift (`StarlingBrain`) | Tests (Rust / Swift) |
|---|---|---|---|
| `vad.py` | `src/audio/vad.rs` | `Audio/VAD.swift` (`STAudioVAD`, `EnergyVAD`, `VADEvent`) | 14 / 13 |
| `utterance.py` | `src/audio/utterance.rs` | `Audio/Utterance.swift` (`STAudioUtterance`) | 8 / 8 |
| `early.py` | `src/audio/early.rs` | `Audio/Early.swift` (`STAudioEarly`, `EarlyTranscriber`, `EarlyRun`) | 16 / 14 |
| `voice.py` | `src/audio/voice.rs` | `Audio/Voice.swift` (`STAudioVoice`, `VoicePipeline`, `VoiceEvent`) | 8 / 8 |
| `sources.py` | `src/audio/sources.rs` | `Audio/Sources.swift` (`STAudioSources`, `WavError`, `Microphone`) | 7 / 7 |
| `stt.py` | `src/audio/stt.rs` | `Audio/STT.swift` (`STT`, `STAudioSTT`, the engines) | 4 / 4 |
| `local_speech.py` | `src/audio/local_speech.rs` (+ `sha256.rs`) | `Audio/LocalSpeech.swift` (`STAudioLocalSpeech`, `SHA256Digest`) | 7 / 7 |

My only edit outside my own files is the `pub mod` lines in `src/audio/mod.rs`.

## Acting while the user is still talking

That is `VoicePipeline` (voice.py), not early transcription:

- **While speech is going on**, the pipeline transcribes the audio so far every `partial_every_s` (1 s by default).
- **The decision**: a partial with at least `min_words_for_intent` words (4) goes to the decider with two
  questions, `addressed_to_agent` and `intent_complete` ("does this partial already hold a complete, actionable
  request?").
- **Acting early**: when the smaller of the two probabilities reaches `act_threshold` (0.7), **`on_intent(partial)`
  fires and the brain can start the task.**
- **The final transcript**: when the utterance ends (the VAD's hangover, or the noise escape), the final transcript
  goes to `on_final`, so the brain can correct course.
- **With no decider**, every utterance is for the agent and the final starts it.
- **Stale partials are guarded**: a partial that comes back after the utterance ended never fires (no `on_intent`
  after the final). An intent callback that is still running can receive the final.
- **Combined with early transcription** (`early = true`), the final itself is transcribed in the hangover pause, so it
  is ready the moment the utterance closes.

Push to talk works differently, as in the Python session: nothing is planned before the keys are released. Early
transcription only removes the transcription wait at release.

## API for Murmur

PCM everywhere is 16-bit little-endian mono at the recording's rate (Rust `&[u8]`/`Vec<u8>`, Swift `[UInt8]`).

**Murmur's speech-to-text.** Implement `STT` on Parakeet and the rest:

- **Rust**: `name()`, `transcribe(&[u8], rate) -> SttFuture`; optional `key_missing()` and `as_any()`.
- **Swift**: `name`, `transcribe(_:_:) async throws`; optional `keyMissing`.

Murmur's on-device models plug into `local_speech` instead, which then serves the brain's specs (`parakeet:v3` etc.)
through `make_stt`:

- `LocalSpeechEngine.load(spec, folder) -> LoadedModel`, where `LoadedModel.transcribe(pcm, rate, language)`.
- Register it with `set_engine` / `STAudioLocalSpeech.engine`.
- Murmur passes the system's preferred languages with `set_preferred_languages` / `preferredLanguages`.
- The brain picks the language per utterance as the Python does.

**Acting before the user stops talking** (Rust shown; Swift is `VoicePipeline(stt, decider, partialEverySeconds:,
onIntent:, onFinal:)` and `try await pipe.run(chunks)` over an `AsyncSequence` of `([UInt8], Int)`):

```rust
let mut pipe = VoicePipeline::new(stt.clone(), Some(decider));     // decider: the decide port's Decider
pipe.early = early_enabled(&cfg).unwrap_or(false);                 // final transcribed in the hangover
pipe.on_intent = Some(Arc::new(|partial| Box::pin(async move { /* start the task now */ })));
pipe.on_final = Some(callback(|text| { /* the final transcript: correct course */ }));
let chunks = mic_chunks(murmur_mic, 16000, CHUNK_MS)?;             // or wav_chunks(path, realtime, CHUNK_MS)
let events = pipe.run(chunks).await?;                              // partial / intent / final / ignored / stt_error
```

- `run` needs a tokio runtime (Rust).
- `pipe.events()`, `stt_failures()` and `had_final_decision_failure()` report what happened (the Python CLI's
  messages use them).

**Push to talk** (as before): see `EarlyTranscriber`.

- `feed(chunk, &recording)` on every chunk; `take().await` at release.
- On `None`, `heard_speech` and then a full transcription.
- Then `clean_transcript` and `is_stop`.
- `early_enabled(&cfg)` decides whether to use it.

**Sources.**

- **WAV files**: `read_wav`, `write_wav`, `resample`, `wav_chunks(path, realtime, chunk_ms)`, which turns `~/` into
  the home folder and reports errors with the user's spelling of the path.
- **The microphone**: Murmur implements `Microphone.start(rate, blocksize, sink)` (Rust: returns a guard that stops it
  when dropped; Swift: a `MicrophoneStream`), and `mic_chunks` turns it into the chunk stream.

**Cloud and loopback STT.**

- `make_stt(spec, cfg)` builds `OpenAITranscription` (openai, groq, openai-compatible), `GeminiTranscription`,
  `LocalWhisper` (loopback only, no proxy, no redirects), `DeepSeekTranscription` (120 s cap), `FakeSTT`, or the
  on-device `LocalTranscription`.
- HTTP goes through the providers' `Transport`. Murmur can give its own with `stt::set_transport` /
  `STAudioSTT.transport`; tests set an engine's `transport`.
- `probe_local(base)` checks a local Whisper server.
- `stt_failure_reason(err)` gives the short failure reasons ("HTTP 503", "timed out", "no server answered", "network
  error", "no API key", the error's Python name).

**Model downloads.**

- `install(spec, progress, copies, fetcher)` copies a verified copy (another app's, such as Handy's) or downloads
  through Murmur's `ModelFetcher`.
- Each file's size and SHA-256 are checked before it appears under its name, and overlapping installs stay intact.
- Also available: `installed`, `remove`, `problem`, `models_root` (or `set_models_root`), `preload`, and
  `LocalTranscription.warm()`.

## Fixtures and recorders

Recorders: `docs/starling-port/recorders/audio_*.py` (venv Python, `-I`). `audio_pcm.py` is shared: PCM described as
segments; FNV-1a hashes; floats as their IEEE bits.

Fixtures (`shell/starling/clients/brain/agent/tests/fixtures/`):

| Fixture | Size | What it holds |
|---|---|---|
| `audio_vad.json` | 1.4 MB | `rms_dbfs` bit for bit on 480 buffers; Python's exact int division on 407 pairs; the Python tests' streams with the full VAD state after every chunk |
| `audio_vad_sweeps.json` | 0.7 MB | 70 random streams, chunkings and settings |
| `audio_utterance.json` | 0.8 MB | `heard_speech` on 509 recordings; `clean_transcript`, `_norm` and `is_stop` on 2,545 texts and on every code point alone |
| `audio_early.json` | 1.4 MB | 105 scripted recordings with a scripted STT and a fake clock: the state after every step, every `take()`, every STT call |
| `audio_voice.json` | 0.2 MB | 77 scripted pipeline runs |
| `audio_sources.json` | 1.1 MB | 346 WAV files, `write_wav` bytes, 502 resamples |
| `audio_stt.json` | 1.2 MB | 110 engine request/response cases, plus helpers, `make_stt` and `probe_local` |
| `audio_local_speech.json` | 0.1 MB | the catalog, SHA-256 vectors, language choices |

More on the larger ones:

- **`audio_voice.json`**:
  - **Clock and fakes**: a fake clock drives each run. The fake STT and decider answer after a number of clock
    ticks, or never, or fail in each way.
  - **Recorded**: one row per tick; the events with their times and probabilities; the callbacks in order; every STT
    and decider call; the VAD's speech snapshots; and the outcome.
  - **Scripts**: they cover the Python tests (acts before the utterance ends, background talk ignored, failing
    decider, no decider, early final, cancelled and late partials, input failure, intent callback receiving the
    final, snapshots only when a partial can start), every STT failure kind, every decision failure, and 40 random
    runs.
- **`audio_sources.json`**: the 346 WAV files are valid ones of every shape and malformed ones reaching every `wave`
  error path, with `read_wav`'s result or error text.
- **`audio_stt.json`**:
  - **Engine cases**: OpenAI, compatible, Groq, the loopback Whisper server, DeepSeek and Gemini, each against 13
    responses (good, null, empty, bad JSON, non-dict, non-str, 401, 503, redirects, connect, timeout, protocol
    errors), plus Gemini bodies. Each records the request (URL, headers, multipart parts or JSON) and the result or
    error.
  - **Helpers**: language codes, `MissingSTTKey`, `AudioTooLong`, `pcm_to_wav`, 24 `loopback_url`s, `FakeSTT`,
    `make_stt` for 14 specs, 8 `probe_local` cases.

Python tests ported:

- `test_audio_cli.py`: VAD, WAV, resample, home paths, and the pipeline acting before the end.
- The VAD tests: `test_vad_empty_frame.py`, `test_vad_noise_escape.py`, `test_voice_snapshots.py`.
- Voice: `test_voice_e2e.py`'s unit checks, `test_stale_voice.py`, `test_voice_partial_cancel.py` (through the
  fixture), and `test_voice_file_stt_errors.py`'s failure reasons.
- Early transcription: `test_early_stt.py`'s unit tests and its voice-pipeline test.
- Local speech: `test_voice_local.py`'s `voice_stays_local`, `test_local_speech.py`'s install and catalog tests, and
  `test_canary_language.py`.

Not ported: the tests that need the session, the CLI or the Python packaging (`test_voice_decision_errors.py`,
`test_voice_file_stt_errors.py`'s CLI runs, the session tests of `test_early_stt.py`, the packaging checks of
`test_local_speech.py`).

## Different from the Python, and why

**Byte order and numbers**

- PCM is read as little-endian; Python's `array("h")` reads the host's order, and every Murmur host is little-endian.
- Python's ints are `i64` / `Int`. Rust's `rms_dbfs` sums in `u128`; Swift's sums in `UInt64` (exact up to 2**34
  full-scale samples).
- `log10` is the C library's in all three: dB values match bit for bit on Linux, and the tests allow one last-bit
  difference elsewhere.

**Text**

- `None` inputs are `_opt` functions (Rust) or optionals (Swift).
- Strings can't hold lone surrogates.
- Swift compares text by code point.

**Async**

- **Rust (tokio)**: the current-thread runtime schedules like asyncio. Dropping a `take()` or `run()` future lets
  go of its tasks.
- **Swift partials**: a `Task` starts at once, where asyncio waits for the next loop pass. `VoicePipeline` therefore
  holds each partial at a gate until the run loop moves on, so a partial cancelled in the same pass never calls the
  STT, as in Python.
- **Swift early runs**: an early run is started from `feed`. If it is superseded right after, it may have called the
  STT already (the result is never used).
- **Swift cancellation**: cancelling the task that runs `run()` ends it with `CancellationError` and no further
  callback, as asyncio's `CancelledError` does. A `CancellationError` from the STT is not counted as an STT failure,
  as in Python.
- **The decider timeout**: Python's `asyncio.timeout(5)` is `tokio::time::timeout` in Rust and a task group racing a
  sleep in Swift.

**Errors**

- Python's exceptions are typed errors that carry the Python class name and `str()`: `SttFailure` / `STTFailure`,
  `WavError`, and the providers' `HttpError` (httpx's classes).
- An error with no Python name reads as "Exception" (Rust) or its Swift type name.

**What the app supplies**

- **Microphone**: `sounddevice` is replaced by `Microphone`.
- **Model runtime**: ONNX Runtime / onnx-asr are replaced by `LocalSpeechEngine`.
  - `runtime_available` / `python_supported` become "an engine is registered".
  - The audio is handed to the engine at its own rate; the brain keeps the Python's rule that under 0.1 s at 16 kHz
    is "".
- **Downloads and hashing**: `httpx.Client` downloads are replaced by `ModelFetcher`. `hashlib` is a small SHA-256
  in each port (checked against hashlib).
- **Preferred languages**: the macOS preferred languages come from the app (`set_preferred_languages`), not
  `NSLocale` inside the brain.

**HTTP details**

- The STT engines' multipart bodies use their own boundary, and the tests compare the parts.
- `loopback_url` reads URLs the way httpx does for every case recorded (default ports dropped, trailing slashes
  stripped, leading-zero IPv4 refused, spaces percent-encoded); other exotic URLs could differ.
- This httpx counts a 3xx response as a redirect even without a `location` header; the ports do the same.

**Swift test harness**

- The voice fixture replay waits until every task is parked (on the source, a fake, or a callback) and nothing
  changes over a few polls. It is stable run serially (as `swift test` runs) and under moderate parallel load.
- The two random scripts whose fake callback deadlocks by design were dropped from the recorder, so the fixture no
  longer depends on that.
- Swift crash fix (16 Dec): `AudioVoiceTests` sometimes aborted the test run with "VoiceTask deallocated with
  non-zero retain count". The cause was in the source, not the test. The test's settle check reads the pipeline's
  `pending` and `earlyNow` (and `EarlyTranscriber.run`) from its own thread while the run swaps them, and those were
  plain stored references. A read racing the run's release of the last reference retained an object that was
  already deinitializing.
  - Fix: `VoicePipeline.pending`, `earlyNow`, `awaitingEarly` and `awaitingDecision` are now read and written under
    the pipeline's lock. A replaced reference is let go after the lock is released.
  - `EarlyTranscriber.run` is now a locked getter over `_run`.
- A second flake showed up after the crash was fixed: a parity mismatch in `random_9` in one serial run. The cause
  was the harness's settle check. It accepted "a partial started, and some other task is parked in a fake" as
  settled, so a partial still runnable on a loaded machine could be overtaken. Every wait is now matched to its task:
  - `VoiceTask.taskKey` and `EarlyRun.taskKey` record the task that runs them.
  - The pipeline exposes, internal and under its lock: `decidingTask` (the child task asking the decider),
    `takingFrom` / `EarlyTranscriber.taking` (the early run the final waits for) and `awaitingPending`.
  - The test counts a task as settled only when it, or the task it waits on, is parked.
  - Checked with four concurrent test processes on two cores, three rounds, all clean.

**Not ported**

- `local_speech.Model`'s numpy resampling and `onnx_asr` calls: the app's engine does that.
- `sources.mic_chunks`'s sounddevice code: replaced by `Microphone`.

## For the rename (Starling → Starling)

The rename is parked. These are the references to the word in my files, all plain text in the three case forms:

- **Header comments, module and type names**: "Port of src/starling/…", `starling_brain`, `StarlingBrain`, `FF…`.
- **Behaviour**:
  - **The wake word**: the polite word `starling` in `utterance` (`POLITE` / `polite`).
  - **Environment variables**: `STARLING_MODELS_DIR` and `STARLING_SPEECH_LANGUAGE` in `local_speech`.
  - **The model folders**: `Starling/models`, `.starling/models`.
  - **User-facing texts**: "starling doctor" in `LocalWhisper`'s no-server message, "starling speech-model install"
    in `problem()`, and `NO_RUNTIME`'s "Starling.dmg … Starling folder".
  - **The user agent**: `starling/0.1` comes from the providers port.
- **Fixtures**: `audio_utterance.json` holds the word as test text ("Starling, stop.", 474 times in the three case
  forms). `audio_stt.json` holds it in `LocalWhisper`'s recorded error text ("run: starling doctor"), matching the
  code. It never appears inside base64 data, and all hashes are of audio, so a same-length rename keeps every fixture
  valid.
