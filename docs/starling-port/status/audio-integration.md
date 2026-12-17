# Audio integration: spoken commands on the new agent brain

Status: written and checked as far as Linux allows. **Not built on a Mac or run on Windows yet. Nothing is committed.**

With "Use the new agent brain" on, a command spoken with the command key (Mac: the command modifier with the dictation
key; Windows: Alt with the dictation key) goes through the brain's voice pipeline. The pipeline transcribes while you
speak. The command starts as soon as the words so far make a complete request, before the key comes up. The final
transcript then corrects the running command. With the setting off, nothing here runs. Plain dictation never runs
this code, whatever the setting.

## How a press goes

1. The key goes down and the microphone comes on, as before. Once the command key is known (held from the start or
   added while talking) and the microphone is live, a `CommandVoice` (Mac) or `VoiceCommand` (Windows) starts.
2. It listens to the recording through a new hook (`MicRecorder.listen` / `audio::Recording::listen`). The hook first
   gets everything recorded so far, including the half second before the key, then each buffer as it comes.
3. The pipeline runs with `early: true` at the microphone's own rate. It transcribes partials every 1 s with a speech
   model on this computer, or every 2 s when each partial is an upload (Sarvam, Murmur Cloud, OpenAI). When
   `min(addressed_to_agent, intent_complete) >= 0.7`, it fires `on_intent(partial)`.
4. The first request is handed on as **Start(text)**, which starts the command at once. Every later request is
   handed on as **Update(whole request so far)**. A later request is either a later utterance in the same press
   (joined to the earlier finals) or the final transcript. When nothing acted early, the pipeline gives an
   utterance's final as both intent and final; that request is handed on once.
5. The key comes up and the recording stops. The stream then ends, so the VAD flushes. The final comes from the early
   transcriber, usually already done during the hangover pause.
   - If a request was handed on, the usual transcription is skipped.
   - If none was, the recording goes the usual way (transcribe, decide, run), so a command is never lost. This
     happens when no speech was found (for example a very quiet mic) or the transcription failed.
6. Esc, a too-short tap or a shortcut cancels the press, and nothing is handed on.

### Deciding

`CommandKeyDecider` answers the two questions differently:

- **addressed_to_agent** is always 1.0, because holding the command key says so. Without this, the brain's offline
  decider would drop requests that don't look imperative (0.3 < 0.5).
- **intent_complete** goes to the commands' model: `structured:<spec>` over the provider the task will use. The model
  is chosen the way `runOnNewAgentBrain` / `run_on_new_brain` choose it, so it is never Murmur Cloud.
  - Keys come from Murmur's keychain and are set before each call.
  - Without a usable model (Murmur Agent), intent_complete is 0. The command then starts on the final words, which is
    still a little earlier than before, because the final is transcribed during the pause.

I checked the offline `local` decider: it answers intent_complete with its generic 0.5. On its own it would never act
early, which is why the model is used. Each partial with 4 or more words costs one model call until the command
starts.

## Interface with the command path (integration agent)

`integration.md` did not exist when I wrote this. I used the entry points the integration agent had already added,
unchanged:

| | Mac | Windows |
|---|---|---|
| Start (on_intent, or the first final) | `DictationController.runOnNewAgentBrain(text)` (private, same class), run as the `commandTask`, the way a command is run after release | `Assistant::run(text, spot, front, explicit: true, log)` on its own thread (it blocks) |
| Update (later finals) | `MacScreenAgent.update(final:)` → `ScreenAgentCorrection` (kept / restarted / steered / notRunning); the result is logged | `Assistant::final_transcript(text)`; the running task takes it once (`screen_agent::Correction`) |

Notes for the integration agent:

- **Windows race.** `final_transcript` stores the text against the current `generation`. The Start thread bumps the
  generation on entering `Assistant::run`, and an update comes at least a VAD hangover (500 ms) plus a transcription
  later. In practice the order holds, but it is not guaranteed. Keying the slot by request, or a returned handle,
  would make it exact.
- **Windows steering.** On Windows a final after a step has run is `Correction::Unchanged`. The Mac steers the
  planner with a hint instead.
- **Mac ordering.** The Mac awaits the Start task (which first stops any previous command) before `update(final:)`,
  so an update never reaches a task that hasn't begun.

## Adapters

| Brain protocol | Mac (`Sources/VoiceKit/CommandVoice.swift`) | Windows (`shell/src-tauri/src/dictation/voice.rs`) |
|---|---|---|
| STT: dictation's engine | `DictationSTT` over `SpeechTranscriber`: Parakeet (English, multilingual), Whisper (Hinglish), **Sarvam Saaras with your key or Murmur Cloud**. 16 kHz, leveled, with the press's vocabulary | `EngineStt` over `worker::Engine`: Parakeet here, the Hinglish worker, **Sarvam (your key or Murmur Cloud)**, offline fallback. Leveled as dictation does; one transcription at a time |
| STT: OpenAI | `OpenAISTT` over `OpenAITranscriber`; opt in with `defaults write com.copico.Murmur commandSpeech openai` | `OpenAiStt` over `cloud::openai`; opt in with `MURMUR_COMMAND_STT=openai` |
| Microphone | `LiveMic` fed by `MicRecorder.listen` | `LiveMic` fed by `Recording::listen`, through `mic_chunks` |
| LocalSpeechEngine | `MurmurSpeechEngine`: `parakeet:v3` → multilingual, `parakeet:v2` → English. Sync over async with a semaphore on the brain's detached task | `MurmurSpeechEngine`: same specs, over `speech::Recognizer` from Murmur's model folder |
| Decider | `CommandKeyDecider` | `CommandKeyDecider` |

The `LocalSpeechEngine` adapters are written but not registered. The brain checks its own model files
(`local_speech::problem`) before it calls an engine, and Murmur's models live elsewhere. The spoken command uses the
STT adapters directly instead.

## Files

Mac (built only on macOS):

- **new** `Sources/VoiceKit/CommandVoice.swift`: the adapters, `CommandKeyDecider`, `CommandVoice` (one press) and
  `CommandVoice.brainModel` (a copy of `runOnNewAgentBrain`'s model choice, so I didn't edit that function).
- **new** `Tests/VoiceKitTests/CommandVoiceTests.swift`: 5 tests.
- `Sources/VoiceKit/MicRecorder.swift`: `listen(_:)`, a private `listener`, which is called in `append` while
  recording and cleared on stop and shutdown (16 diff lines).
- `Sources/VoiceKit/DictationController.swift` (80 diff lines):
  - `commandVoice` and `voiceCommandBegun` properties;
  - `startCommandVoice()`, called when the mic goes live with the command key held, and when the command key is
    added while listening;
  - `voiceHeard(_:)`;
  - cancel in `cancel()` and on a too-short recording;
  - the voice branch at the top of `finishRecording`'s task.

Windows:

- **new** `shell/src-tauri/src/dictation/voice.rs`: the adapters, `CommandKeyDecider`, `VoiceCommand`, `brain_model`
  and `command_decider`, plus 5 tests.
- `shell/src-tauri/src/dictation/audio.rs`: `Recording::listen` and a listener in the cpal callback; cleared in
  `finish`.
- `shell/src-tauri/src/dictation/mod.rs` (93 diff lines):
  - `pub mod voice`;
  - a `voice` field;
  - `mode_key` now takes `self: &Arc<Self>` and calls `start_voice()`;
  - `start_voice` and `voice_heard`;
  - cancel in `cancel()` and on a too-short press;
  - the voice branch in `end()`'s thread.

Copies of the three pre-existing files from before my edits are in the scratchpad:

- `DictationController.swift.before`
- `MicRecorder.swift.before`
- `win-dictation-mod.rs.before`

### Fixes after review (16 Dec)

- **Windows: no audio lost on a short press.** `LiveMic` no longer refuses a pipeline that starts after the key came
  up. It sends everything it kept, then ends the stream. This lost audio before when the pipeline thread started
  late, and it is what made `without_a_model_the_command_starts_on_the_final_words` fail under a loaded parallel
  `cargo test`.
- **Both platforms: the pipeline's clock is the audio it has been given.** It advances one 100 ms block per VAD feed,
  so "a partial every second" means every second of speech, on a busy computer too.
- **The tests use explicit synchronization instead of sleeps.**
  - A fake STT gives 4 words for under 2 s of audio and the whole request after that.
  - The "acts while you speak" test pushes 1.5 s of speech, waits on a channel or stream for the Start, then pushes
    the rest and checks for the Update.
  - The Mac cancel test waits for the pipeline to end instead of sleeping.
- **Checked:**
  - Windows: 5 full parallel `cargo test --bin murmur-shell` runs (194 passed each). The voice tests passed 30 times
    with two processes running at once and 16 test threads each. Clippy and the Windows cross-check are clean.
  - Mac code on Linux: 3 serial and 3 parallel runs, and 20 runs as 4 processes at a time on 2 cores.

## What was checked here

- **Windows:** `cargo check --tests` and `cargo clippy --tests` on Linux show no warnings in the touched files. The
  cross-check for `x86_64-pc-windows-msvc` (`wincheck.sh check`) passes.
  `cargo test --bin murmur-shell dictation::voice` passes 5 tests:
  - PCM round trip;
  - the mic keeps what came before start and ends on finish;
  - the key decider;
  - a press with no model starts once, on the final;
  - a paced press with a model acts while speaking, then updates with the final.
- **Mac:** `CommandVoice.swift` type-checks with Swift 6.2 on Linux, against the real `StarlingBrain` and the real
  `MurmurScreenAgent/ScreenAgentBrain.swift`. Murmur's Mac-only types are stubbed (scratchpad package
  `swiftdev/cmdvoice`). VoiceKit there depends only on MurmurScreenAgent, as in Murmur, so the transitive
  `import StarlingBrain` was exercised. Its 5 tests pass, three runs in a row.
  - `DictationController.swift` and `MicRecorder.swift` cannot be compiled on Linux (AppKit, AVFoundation). Those
    edits were checked by reading only.

## What Shubham must build and verify

Mac:

1. Build the app (`./build.sh`, or `swift build`).
   - If `import StarlingBrain` fails in VoiceKit with "no such module", add `"StarlingBrain"` to VoiceKit's
     dependencies in `Package.swift`. I did not edit `Package.swift`.
   - Watch for Swift 5-mode concurrency warnings in `DictationController.startCommandVoice` / `voiceHeard`. These are
     the closures passed to `CommandVoice.make`, and `self` captured in a `Task`.
2. `swift test --filter CommandVoiceTests` should pass 5 tests.
3. With the setting **off**, dictation and commands should behave exactly as before, with no `voice:` lines in the
   log.
4. With the setting **on**, hold the command key and say "open the downloads folder in Finder", pausing before
   release.
   - Expect `voice: the new agent brain listens as you speak (…)`, then `voice: acting on "…" while you speak` before
     you let go. The HUD switches to working while the key is still held.
   - After release, expect `voice: whole request "…": kept` (or `restarted` / `steered`).
5. Repeat with the dictation language set to Sarvam:
   - with your Sarvam key;
   - signed in to Murmur Cloud without a key.

   Partials upload every 2 s.
6. Try a Claude, OpenAI, Sarvam and Ollama command model. Then try Murmur Agent: it should log
   `acts on the final words only`, and the command should start on release.
7. Check cancelling:
   - Esc during a hands-free command;
   - a quick tap;
   - a shortcut with the key held.

   None should start a command.
8. Whisper quietly. If the pipeline hears nothing, the log says `voice: no request from the pipeline …; transcribing
   the recording`, and the command still runs.
9. Optional: `defaults write com.copico.Murmur commandSpeech openai` (with an OpenAI key) uses OpenAI's
   transcription.

Windows:

1. Build. Then run `cargo test --bin murmur-shell dictation::voice`, which should pass 5 tests.
2. Run steps 3–8 above with Alt and the dictation key, both held from the start and with Alt added while talking. The
   lines go to `dictation.log`. Also check that a correction after a step reads as `Unchanged`.
3. Optional: run with `MURMUR_COMMAND_STT=openai` set.

## Known limits

- The VAD hears the raw microphone, before Murmur's leveling (EnergyVAD floor -45 dBFS, 12 dB over the noise). A
  very quiet mic falls back to the usual path, as described above.
- On a pause longer than the hangover (500 ms), the VAD splits the request into two utterances. The second goes in
  as an Update with the whole request. On the Mac that restarts the task if nothing has run yet, and steers it
  otherwise; Windows can only restart.
- Partials cost one STT call each: local CPU, or an upload for Sarvam, Murmur Cloud or OpenAI. They also cost one
  command-model call each until the command starts. Murmur Cloud's free plan pays for the uploads.
- On the Mac, the early partials use dictation's `SpeechTranscriber` actor. If the usual path runs afterwards (the
  fallback), it transcribes again and its own word swaps win.

## Name references

Per the parked rename, the new comments don't name the upstream project. The only references are code identifiers:

- `import StarlingBrain` and the `StarlingBrain.` type prefixes in `CommandVoice.swift` and
  `CommandVoiceTests.swift`;
- the `starling_brain::` paths in `dictation/voice.rs`;
- this file's folder, `docs/starling-port/`.
