//! Port of src/starling/audio/voice.py (Starling @ e369e3e, MIT).
//!
//! Voice pipeline: audio chunks -> VAD -> partial + final STT -> `addressed_to_agent` decision -> utterance callbacks.
//!
//! Acting before the utterance ends: while speech is ongoing we transcribe the audio so far every `partial_every_s`.
//! As soon as a partial is judged addressed to the agent with p >= `act_threshold`, `on_intent(partial)` fires and the
//! brain can start. The final transcript is delivered later through `on_final` so the brain can correct course.
//!
//! asyncio becomes tokio: a partial transcription is a task spawned on the current runtime (`run` must be awaited
//! inside one), shared state sits behind a mutex. The clocks (`monotonic`, `perf_counter`) are fields so tests can
//! drive them.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use starling_pycompat::re::PyRe;
use starling_pycompat::text::split;
use futures_util::{Stream, StreamExt};
use tokio::task::JoinHandle;

use super::early::EarlyTranscriber;
use super::stt::{STT, SttError, SttFailure};
use super::utterance::clean_transcript;
use super::vad::{EnergyVAD, VADEvent};
use crate::decide::base::{Decider, Question, addressed_to_agent};
use crate::providers::http::{HttpError, HttpErrorKind};

/// `INTENT_COMPLETE`.
pub fn intent_complete() -> Question {
    Question::new(
        "intent_complete",
        "predicate",
        concat!(
            "This is a partial live transcript; the speaker may still be talking. Does it ",
            "already contain a complete, actionable request (what to do and on what), so an ",
            "assistant could start acting now without waiting for the rest?"
        ),
    )
}

/// `VoiceEvent`: `kind` is "partial", "intent", "final", "ignored" or "stt_error"; `t` is seconds since the pipeline
/// started.
#[derive(Debug, Clone, PartialEq)]
pub struct VoiceEvent {
    pub kind: String,
    pub text: String,
    pub t: f64,
    pub probability: Option<f64>,
    pub stt_ms: f64,
    pub decide_ms: f64,
}

impl VoiceEvent {
    pub fn new(kind: &str, text: impl Into<String>, t: f64) -> VoiceEvent {
        VoiceEvent {
            kind: kind.into(),
            text: text.into(),
            t,
            probability: None,
            stt_ms: 0.0,
            decide_ms: 0.0,
        }
    }
}

/// `TranscriptionFailed`: speech was heard but could not be transcribed: not the same as silence or speech meant for
/// someone else.
#[derive(Debug, Clone, PartialEq)]
pub struct TranscriptionFailed(pub String);

impl std::fmt::Display for TranscriptionFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for TranscriptionFailed {}

/// `VoiceDecisionFailed`: the decider could not judge a final transcript and no request was accepted.
#[derive(Debug, Clone, PartialEq)]
pub struct VoiceDecisionFailed(pub String);

impl std::fmt::Display for VoiceDecisionFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for VoiceDecisionFailed {}

fn http_status_re() -> &'static PyRe {
    static R: std::sync::OnceLock<PyRe> = std::sync::OnceLock::new();
    R.get_or_init(|| PyRe::plain(r"\bHTTP (\d{3})\b"))
}

/// `stt_failure_reason(exc)`: a short reason for a failed transcription: a status code or the kind of failure, never
/// the provider's response text. httpx's exception classes are `HttpError`'s kinds; any other error is read by its
/// text, and named by `SttFailure::type_name` (or "Exception" when it has no Python name).
pub fn stt_failure_reason(err: &(dyn std::error::Error + 'static)) -> String {
    if let Some(h) = err.downcast_ref::<HttpError>() {
        use HttpErrorKind::*;
        match h.kind {
            ConnectTimeout | ReadTimeout | WriteTimeout | PoolTimeout => return "timed out".into(),
            ConnectError => return "no server answered".into(),
            ReadError | WriteError | RemoteProtocolError | LocalProtocolError | ProxyError | UnsupportedProtocol => {
                return "network error".into();
            }
            _ => {}
        }
    }
    let text = err.to_string();
    if let Some(m) = http_status_re().search(&text) {
        return format!("HTTP {}", starling_pycompat::re::group(&m, 1));
    }
    if text.contains("no API key") {
        return "no API key".into();
    }
    if let Some(h) = err.downcast_ref::<HttpError>() {
        return h.kind.name().into();
    }
    if let Some(f) = err.downcast_ref::<SttFailure>() {
        return f.type_name.clone();
    }
    "Exception".into()
}

/// An `on_intent` / `on_final` callback: Python's `Callable[[str], Awaitable[None] | None]`.
pub type TextCallback = Arc<dyn Fn(String) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;

/// A plain function as a callback (Python's sync callables, such as `list.append`).
pub fn callback(f: impl Fn(String) + Send + Sync + 'static) -> TextCallback {
    Arc::new(move |s| {
        f(s);
        Box::pin(async {})
    })
}

/// A clock: Python's `time.monotonic` / `time.perf_counter`.
pub type Clock = Arc<dyn Fn() -> f64 + Send + Sync>;

/// Sees the events of every VAD feed.
pub type VadObserver = Arc<dyn Fn(&[VADEvent]) + Send + Sync>;

/// What a chunk source can fail with (Python: the exception the async iterator raises).
pub type SourceError = Box<dyn std::error::Error + Send + Sync>;

#[derive(Default)]
struct Shared {
    events: Vec<VoiceEvent>,
    stt_failures: Vec<String>,
    had_final_decision_failure: bool,
    fired: bool,
    accept_partials: bool,
    pending_fired: bool,
}

fn lock(s: &Mutex<Shared>) -> std::sync::MutexGuard<'_, Shared> {
    s.lock().unwrap_or_else(|e| e.into_inner())
}

/// What a partial task needs (it outlives a borrow of the pipeline).
#[derive(Clone)]
struct Ctx {
    stt: Arc<dyn STT>,
    decider: Option<Arc<dyn Decider>>,
    act_threshold: f64,
    min_words_for_intent: i64,
    on_intent: Option<TextCallback>,
    on_final: Option<TextCallback>,
    monotonic: Clock,
    perf_counter: Clock,
    shared: Arc<Mutex<Shared>>,
    start: f64,
}

impl Ctx {
    /// `_addressed(text, partial)`: P(addressed to agent). For partials, batch `intent_complete` in the same call and
    /// return the smaller of the two probabilities, so we only act early once the request itself is already clear.
    async fn addressed(&self, text: &str, partial: bool) -> (Option<f64>, f64) {
        let Some(decider) = &self.decider else {
            return (Some(1.0), 0.0);
        };
        let mut questions = vec![addressed_to_agent()];
        if partial {
            questions.push(intent_complete());
        }
        let t0 = (self.perf_counter)();
        let answers = tokio::time::timeout(Duration::from_secs(5), decider.decide(&questions, text, &[], None)).await;
        let ms = ((self.perf_counter)() - t0) * 1000.0;
        match answers {
            Ok(Ok(answers)) => {
                let mut p: Option<f64> = None;
                for a in answers.iter().filter_map(|a| a.probability) {
                    // Python's min(): a later value replaces the smallest so far only when it is smaller.
                    p = Some(match p {
                        Some(m) if a < m => a,
                        Some(m) => m,
                        None => a,
                    });
                }
                (p, ms)
            }
            _ => (None, ms),
        }
    }

    async fn emit(cb: &Option<TextCallback>, text: &str) {
        if let Some(cb) = cb {
            cb(text.to_string()).await;
        }
    }

    fn now(&self) -> f64 {
        (self.monotonic)() - self.start
    }

    /// `partial(pcm, rate)`.
    async fn partial(self, pcm: Vec<u8>, rate: i64) {
        let t0 = (self.perf_counter)();
        let text = match self.stt.transcribe(&pcm, rate).await {
            Ok(t) => clean_transcript(&t),
            Err(_) => return,
        };
        let stt_ms;
        {
            let mut s = lock(&self.shared);
            if !s.accept_partials {
                return;
            }
            stt_ms = ((self.perf_counter)() - t0) * 1000.0;
            let mut ev = VoiceEvent::new("partial", text.clone(), self.now());
            ev.stt_ms = stt_ms;
            s.events.push(ev);
            if s.fired || (split(&text).len() as i64) < self.min_words_for_intent {
                return;
            }
        }
        let (p, dms) = self.addressed(&text, true).await;
        {
            let mut s = lock(&self.shared);
            if !(s.accept_partials && p.is_some_and(|p| p >= self.act_threshold) && !s.fired) {
                return;
            }
            s.fired = true;
            s.pending_fired = true;
            s.events.push(VoiceEvent {
                kind: "intent".into(),
                text: text.clone(),
                t: self.now(),
                probability: p,
                stt_ms,
                decide_ms: dms,
            });
        }
        Ctx::emit(&self.on_intent, &text).await;
    }

    /// `_final(pcm, rate, start, early)`.
    async fn final_(&self, pcm: &[u8], rate: i64, early: Option<EarlyTranscriber>) {
        let t0 = (self.perf_counter)();
        let text = match early {
            Some(mut e) => e.take().await,
            None => None,
        };
        let text: Result<String, SttError> = match text {
            Some(t) => Ok(t),
            None => self.stt.transcribe(pcm, rate).await,
        };
        let text = match text {
            Ok(t) => clean_transcript(&t),
            Err(exc) => {
                let reason = stt_failure_reason(exc.as_ref());
                let mut s = lock(&self.shared);
                s.stt_failures.push(reason.clone());
                s.events.push(VoiceEvent::new("stt_error", reason, self.now()));
                return;
            }
        };
        let stt_ms = ((self.perf_counter)() - t0) * 1000.0;
        if text.is_empty() {
            return;
        }
        let fired = lock(&self.shared).fired;
        let (p, dms) = if fired {
            (Some(1.0), 0.0)
        } else {
            self.addressed(&text, false).await
        };
        let kind = if p.is_some_and(|p| p >= 0.5) {
            "final"
        } else {
            "ignored"
        };
        let fire_intent;
        {
            // p is None only when a configured decider failed or gave no answer: fail closed, so speech nobody judged
            // as addressed never starts a task.
            let mut s = lock(&self.shared);
            if p.is_none() {
                s.had_final_decision_failure = true;
            }
            s.events.push(VoiceEvent {
                kind: kind.into(),
                text: text.clone(),
                t: self.now(),
                probability: p,
                stt_ms,
                decide_ms: dms,
            });
            if kind != "final" {
                return;
            }
            fire_intent = !s.fired;
            if fire_intent {
                s.fired = true;
            }
        }
        if fire_intent {
            Ctx::emit(&self.on_intent, &text).await;
        }
        Ctx::emit(&self.on_final, &text).await;
    }
}

/// The run's tasks, let go of however `run` ends (also when its future is dropped).
struct Live {
    shared: Arc<Mutex<Shared>>,
    pending: Option<JoinHandle<()>>,
    early: Option<EarlyTranscriber>,
}

impl Drop for Live {
    fn drop(&mut self) {
        lock(&self.shared).accept_partials = false;
        if let Some(p) = self.pending.take() {
            p.abort();
        }
        if let Some(mut e) = self.early.take() {
            e.cancel();
        }
    }
}

/// `VoicePipeline`. Settings are public fields; `events()`, `stt_failures()` and `had_final_decision_failure()` read
/// what runs recorded.
pub struct VoicePipeline {
    pub stt: Arc<dyn STT>,
    pub decider: Option<Arc<dyn Decider>>,
    pub partial_every_s: f64,
    pub act_threshold: f64,
    pub min_words_for_intent: i64,
    /// Transcribe the final in the VAD's hangover pause (audio/early.py).
    pub early: bool,
    pub on_intent: Option<TextCallback>,
    pub on_final: Option<TextCallback>,
    pub monotonic: Clock,
    pub perf_counter: Clock,
    /// Sees the events of every VAD feed (tests: which speech snapshots were made).
    pub vad_observer: Option<VadObserver>,
    shared: Arc<Mutex<Shared>>,
}

/// Python's `time.monotonic()`.
pub fn monotonic() -> f64 {
    crate::clock::monotonic()
}

impl VoicePipeline {
    pub fn new(stt: Arc<dyn STT>, decider: Option<Arc<dyn Decider>>) -> VoicePipeline {
        VoicePipeline {
            stt,
            decider,
            partial_every_s: 1.0,
            act_threshold: 0.7,
            min_words_for_intent: 4,
            early: false,
            on_intent: None,
            on_final: None,
            monotonic: Arc::new(monotonic),
            perf_counter: Arc::new(super::early::perf_counter),
            vad_observer: None,
            shared: Arc::default(),
        }
    }

    /// `pipe.events`.
    pub fn events(&self) -> Vec<VoiceEvent> {
        lock(&self.shared).events.clone()
    }

    /// `pipe.stt_failures`: reasons of the final transcriptions that failed (`stt_failure_reason`).
    pub fn stt_failures(&self) -> Vec<String> {
        lock(&self.shared).stt_failures.clone()
    }

    pub fn had_final_decision_failure(&self) -> bool {
        lock(&self.shared).had_final_decision_failure
    }

    /// `run(chunks)`: every event so far once the chunks end; Err when the source fails (after letting go of the
    /// pending partial and the early run).
    pub async fn run<S>(&self, chunks: S) -> Result<Vec<VoiceEvent>, SourceError>
    where
        S: Stream<Item = Result<(Vec<u8>, i64), SourceError>> + Unpin,
    {
        let ctx = Ctx {
            stt: self.stt.clone(),
            decider: self.decider.clone(),
            act_threshold: self.act_threshold,
            min_words_for_intent: self.min_words_for_intent,
            on_intent: self.on_intent.clone(),
            on_final: self.on_final.clone(),
            monotonic: self.monotonic.clone(),
            perf_counter: self.perf_counter.clone(),
            shared: self.shared.clone(),
            start: (self.monotonic)(),
        };
        {
            let mut s = lock(&self.shared);
            s.had_final_decision_failure = false;
            s.fired = false;
            s.accept_partials = false;
        }
        let mut live = Live {
            shared: self.shared.clone(),
            pending: None,
            early: None,
        };
        let result = self.run_inner(&ctx, chunks, &mut live).await;
        // finally: accept_partials = False; cancel and await the pending partial; cancel the early run.
        lock(&self.shared).accept_partials = false;
        if let Some(p) = live.pending.take() {
            p.abort();
            let _ = p.await;
        }
        if let Some(mut e) = live.early.take() {
            e.cancel();
        }
        result.map(|_| self.events())
    }

    async fn finish_utterance(&self, ctx: &Ctx, live: &mut Live, pcm: &[u8], rate: i64) {
        // A recognizer or decider may still return a result when cancelled.
        let pending_fired = {
            let mut s = lock(&self.shared);
            s.accept_partials = false;
            s.pending_fired
        };
        // Stop unpublished partials. An intent callback that already started may need the final transcript before
        // it can return.
        if !pending_fired && let Some(p) = live.pending.take() {
            if !p.is_finished() {
                p.abort();
            }
            let _ = p.await;
        }
        let current = live.early.take();
        ctx.final_(pcm, rate, current).await;
        lock(&self.shared).fired = false;
    }

    async fn run_inner<S>(&self, ctx: &Ctx, mut chunks: S, live: &mut Live) -> Result<(), SourceError>
    where
        S: Stream<Item = Result<(Vec<u8>, i64), SourceError>> + Unpin,
    {
        let mut vad: Option<EnergyVAD> = None;
        let mut last_partial = 0.0;
        let mut rate = 0;
        while let Some(item) = chunks.next().await {
            let (pcm, r) = item?;
            rate = r;
            let v = vad.get_or_insert_with(|| EnergyVAD::new(rate));
            // Copy the utterance so far only when we can submit it.
            let partial_due = {
                let s = lock(&self.shared);
                s.accept_partials
                    && live.pending.as_ref().is_none_or(|p| p.is_finished())
                    && (self.monotonic)() - last_partial >= self.partial_every_s
            };
            let mut fed = false;
            let events = v.feed_speech(&pcm, partial_due);
            if let Some(obs) = &self.vad_observer {
                obs(&events);
            }
            let noise_db = v.noise_db;
            for ev in events {
                match ev.kind.as_str() {
                    "start" => {
                        if self.early {
                            // Starts from the floor the VAD has learned, so a fan heard before the request is not
                            // taken for voice.
                            let mut e = EarlyTranscriber::new(self.stt.clone(), rate);
                            e.noise_db = noise_db;
                            live.early = Some(e);
                        }
                        fed = true; // this chunk is the VAD's pre-roll, not the pause
                        last_partial = (self.monotonic)();
                        let mut s = lock(&self.shared);
                        s.accept_partials = true;
                        s.fired = false;
                    }
                    "speech" => {
                        if let Some(e) = live.early.as_mut()
                            && !fed
                        {
                            e.feed(&pcm, &ev.pcm);
                            fed = true;
                        }
                        last_partial = (self.monotonic)();
                        lock(&self.shared).pending_fired = false;
                        live.pending = Some(tokio::spawn(ctx.clone().partial(ev.pcm, rate)));
                    }
                    "end" => {
                        if let Some(e) = live.early.as_mut()
                            && !fed
                        {
                            e.feed(&pcm, &ev.pcm);
                            fed = true;
                        }
                        self.finish_utterance(ctx, live, &ev.pcm, rate).await;
                    }
                    _ => {}
                }
            }
            if let Some(e) = live.early.as_mut()
                && !fed
            {
                // No speech snapshot this chunk (none is copied between partials): the early run copies the
                // utterance only when it starts.
                let v = vad.as_ref().unwrap();
                e.feed_with(&pcm, || v.utterance());
            }
        }
        if let Some(v) = vad.as_mut() {
            for ev in v.flush() {
                self.finish_utterance(ctx, live, &ev.pcm, rate).await;
            }
        }
        if let Some(p) = live.pending.take() {
            let _ = p.await;
        }
        Ok(())
    }
}
