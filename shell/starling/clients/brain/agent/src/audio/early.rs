//! Port of src/starling/audio/early.py (Starling @ e369e3e, MIT).
//!
//! Early transcription: start speech-to-text in the pause at the end of a request, before the recording ends.
//!
//! People stop talking a few hundred milliseconds before they let go of the talk keys (push to talk) and the VAD
//! waits `hangover_ms` of silence before it closes an utterance (continuous voice). Both waits used to come before any
//! transcription started. Here, once the speaker has been quiet for `pause_ms`, what was said so far is transcribed at
//! once. When the recording then ends with nothing but quiet audio after that point, that transcript is the answer,
//! so the release or hangover no longer adds a whole transcription to the wait. If the speaker talks again, the early
//! transcript is thrown away and the recording is transcribed in full as before.
//!
//! Talking again is judged more strictly than speech is found: once the pause has started a run, any sound more than
//! `after_margin_db` above the noise floor, or above the level the full recording counts as sound
//! (`utterance::SILENCE_DBFS`), drops it. A quiet last word ("... and close it", said lower than the rest, over a fan)
//! is below the voice threshold but is still part of the request, so only quiet as low as the room keeps the early
//! transcript. The pause itself is timed on that same quiet.
//!
//! Only the decision of when to start is new: the same STT object transcribes the same audio (minus trailing quiet),
//! so the result goes through the same cleaning, stop-word and safety handling as any other transcript.
//!
//! `stt_early` in the config: "auto" (default) only for speech-to-text that stays on this computer (an on-device
//! model or the loopback Whisper server), where a discarded early run costs nothing but CPU; "on" for any vendor (a
//! cloud service may then be called twice for one request); "off" never.
//!
//! asyncio becomes tokio: the early run is a task spawned on the current runtime (none: no early run, as Python
//! without an event loop), and `take` awaits it.

use std::sync::{Arc, OnceLock};
use std::time::Instant;

use starling_pycompat::text::{lower, repr, strip};
use tokio::task::JoinHandle;

use super::stt::{STT, SttError, voice_stays_local};
use super::utterance::SILENCE_DBFS;
use super::vad::rms_dbfs;
use crate::config::Config;

pub const MODES: &[&str] = &["auto", "on", "off"];
pub const WINDOW_MS: i64 = 30;

/// `check_mode(value)`: the stt_early setting, normalized; Err (Python's ValueError text) when it is not one of
/// `MODES`. `None` and "" read as "auto".
pub fn check_mode(value: Option<&str>) -> Result<String, String> {
    let raw = match value {
        None | Some("") => "auto",
        Some(v) => v,
    };
    let mode = lower(strip(raw));
    if !MODES.contains(&mode.as_str()) {
        return Err(format!(
            "stt_early must be one of {} (got {})",
            MODES.join(", "),
            repr(raw)
        ));
    }
    Ok(mode)
}

/// `early_enabled(config)`: whether `config` asks for early transcription with its speech-to-text. Err when
/// `stt_early` is not a mode (Python raises ValueError).
pub fn early_enabled(config: &Config) -> Result<bool, String> {
    let mode = check_mode(Some(&config.stt_early))?;
    Ok(match mode.as_str() {
        "off" => false,
        "on" => true,
        _ => voice_stays_local(config),
    })
}

/// `EarlyStats`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct EarlyStats {
    /// Early transcriptions begun ...
    pub started: i64,
    /// ... whose transcript became the answer.
    pub used: i64,
    /// ... dropped because the speaker went on.
    pub discarded: i64,
    /// Last use: how long the end of the recording still waited for the early transcript.
    pub wait_ms: f64,
}

/// Python's `time.perf_counter()`.
pub fn perf_counter() -> f64 {
    static T0: OnceLock<Instant> = OnceLock::new();
    T0.get_or_init(Instant::now).elapsed().as_secs_f64()
}

/// How a 30 ms window sounds (`_level`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Level {
    /// Speech.
    Voice,
    /// Under the voice threshold, above the room.
    Sound,
    Quiet,
}

/// Lets go of the early run when `take` is dropped while it waits (asyncio cancels the task an awaiting task waits on).
struct AbortOnDrop(JoinHandle<Result<String, SttError>>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// `EarlyTranscriber`: watches one recording as it arrives and transcribes it early.
///
/// `feed(chunk, audio)` after appending `chunk` to `audio` (the whole recording so far); `take()` when the recording
/// ends: the transcript, or `None` when the caller should transcribe the whole recording itself. Settings are public
/// fields (set them after `new`, as the Python's keyword arguments); `perf_counter` is the clock `stats.wait_ms` reads.
pub struct EarlyTranscriber {
    pub stt: Arc<dyn STT>,
    pub rate: i64,
    pub pause_ms: i64,
    /// Above the noise floor counts as voice.
    pub margin_db: f64,
    /// Absolute floor for voice.
    pub min_db: f64,
    /// Quiet is at most this far above the floor ...
    pub after_margin_db: f64,
    /// ... or at most this loud.
    pub after_min_db: f64,
    pub noise_db: f64,
    pub stats: EarlyStats,
    pub heard: bool,
    /// Samples of quiet since the last voiced window.
    pub silent: i64,
    /// Bytes of the recording the running transcription covers.
    pub snap_len: Option<usize>,
    /// Only quiet audio arrived after the snapshot.
    pub valid: bool,
    task: Option<JoinHandle<Result<String, SttError>>>,
    /// An incomplete window carried to the next chunk.
    pub rest: Vec<u8>,
    pub perf_counter: Arc<dyn Fn() -> f64 + Send + Sync>,
}

impl EarlyTranscriber {
    pub fn new(stt: Arc<dyn STT>, rate: i64) -> EarlyTranscriber {
        EarlyTranscriber {
            stt,
            rate,
            pause_ms: 250,
            margin_db: 12.0,
            min_db: -45.0,
            after_margin_db: 6.0,
            after_min_db: SILENCE_DBFS + 3.0,
            noise_db: -60.0,
            stats: EarlyStats::default(),
            heard: false,
            silent: 0,
            snap_len: None,
            valid: false,
            task: None,
            rest: Vec::new(),
            perf_counter: Arc::new(perf_counter),
        }
    }

    /// `_task`: "none", "running" or "done" (Python's `None`, `not task.done()`, `task.done()`).
    pub fn task_state(&self) -> &'static str {
        match &self.task {
            None => "none",
            Some(t) if t.is_finished() => "done",
            Some(_) => "running",
        }
    }

    /// `_window_bytes`.
    pub fn window_bytes(&self) -> usize {
        (self.rate * WINDOW_MS / 1000).saturating_mul(2).max(2) as usize
    }

    /// `_level(window)`.
    pub fn level(&mut self, window: &[u8]) -> Level {
        let db = rms_dbfs(window);
        if db > py_max(self.min_db, self.noise_db + self.margin_db) {
            return Level::Voice;
        }
        let sound = db > py_max(self.after_min_db, self.noise_db + self.after_margin_db);
        // Before any voice the floor follows the room freely (a fan that was already on); after it, only quiet moves
        // it, so a soft last word cannot lift the floor over itself.
        if !self.heard || !sound {
            self.noise_db = 0.95 * self.noise_db + 0.05 * db;
        }
        if sound { Level::Sound } else { Level::Quiet }
    }

    /// `feed(chunk, audio)`: `audio` is the recording so far, `chunk` included; it is copied only when an early run
    /// starts.
    pub fn feed(&mut self, chunk: &[u8], audio: &[u8]) {
        self.feed_with(chunk, || audio.to_vec());
    }

    /// `feed(chunk, audio)` with `audio` a function returning the recording so far (called only when a run starts).
    pub fn feed_with(&mut self, chunk: &[u8], audio: impl FnOnce() -> Vec<u8>) {
        let mut data = std::mem::take(&mut self.rest);
        data.extend_from_slice(chunk);
        let step = self.window_bytes();
        let whole = data.len() - data.len() % step;
        self.rest = data[whole..].to_vec();
        for i in (0..whole).step_by(step) {
            let level = self.level(&data[i..i + step]);
            if level == Level::Quiet || (level == Level::Sound && !self.heard) {
                self.silent += (step / 2) as i64;
                continue;
            }
            if level == Level::Voice {
                self.heard = true;
            }
            self.silent = 0;
            if self.snap_len.is_some() && self.valid {
                // They went on talking, maybe softly: the early transcript is incomplete.
                self.valid = false;
                self.stats.discarded += 1;
            }
        }
        if self.heard
            && self.silent * 1000 >= self.pause_ms * self.rate
            && !self.valid
            && self.task.as_ref().is_none_or(|t| t.is_finished())
        {
            let pcm = audio();
            self.start(pcm);
        }
    }

    fn start(&mut self, pcm: Vec<u8>) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return; // no runtime: the caller transcribes at the end as before
        };
        self.snap_len = Some(pcm.len());
        self.valid = true;
        self.stats.started += 1;
        let (stt, rate) = (self.stt.clone(), self.rate);
        self.task = Some(handle.spawn(async move { stt.transcribe(&pcm, rate).await }));
    }

    /// `take()`: the early transcript when it covers everything that was said, else `None`.
    ///
    /// `None` also when the early run failed: the caller then transcribes the whole recording, which reports any error
    /// the usual way.
    pub async fn take(&mut self) -> Option<String> {
        let task = self.task.take();
        let valid = self.valid;
        self.valid = false;
        self.snap_len = None;
        let mut task = AbortOnDrop(task?);
        if !valid {
            // Superseded. A local model cannot be interrupted mid-run (it holds one lock), so the full transcription
            // simply queues behind it.
            task.0.abort();
            let _ = (&mut task.0).await;
            return None;
        }
        let t0 = (self.perf_counter)();
        let text = match (&mut task.0).await {
            Ok(Ok(text)) => text,
            _ => return None,
        };
        if strip(&text).is_empty() {
            return None;
        }
        self.stats.used += 1;
        self.stats.wait_ms = ((self.perf_counter)() - t0) * 1000.0;
        Some(text)
    }

    /// `cancel()`: drop any early run (the recording was discarded).
    pub fn cancel(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort(); // a finished run is left as it is
        }
        self.valid = false;
        self.snap_len = None;
    }
}

/// Python's `max(a, b)`.
fn py_max(a: f64, b: f64) -> f64 {
    if b > a { b } else { a }
}
