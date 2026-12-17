//! A command spoken with the new agent brain on: the brain's voice pipeline listens while Alt and the dictation key are
//! held, transcribes as you speak, and starts the command as soon as the words so far already make a complete request
//! (`on_intent`), before the key comes up. The final transcript then corrects it (`on_final`): the task goes on,
//! starts again, or is told the whole request, as `Assistant::final_transcript` and `screen_agent::Correction` say.
//!
//! Here are the adapters from Murmur to the pipeline: the recording as its `Microphone`, Murmur's speech engine
//! (Parakeet, the Hinglish worker, Sarvam with your key or Murmur Cloud) and OpenAI's as its `STT`, Murmur's
//! recognizer as its `LocalSpeechEngine`, and the command key as the answer to "is this addressed to the assistant?".
//! Plain dictation never comes here.

use super::{cloud, level, speech, worker};
use starling_brain::audio::local_speech::{LoadedModel, LocalSpeechEngine};
use starling_brain::audio::sources::{mic_chunks, MicSink, Microphone};
use starling_brain::audio::stt::{SttFailure, SttFuture, STT};
use starling_brain::audio::voice::{TextCallback, VoiceEvent, VoicePipeline};
use starling_brain::decide::base::{Answer, DecideFuture, Decider, Frame, Question};
use serde_json::Value;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

/// How often the words so far are transcribed while you speak: every second on this PC, every two seconds when each
/// partial is an upload (Sarvam, Murmur Cloud, OpenAI).
const PARTIAL_EVERY_LOCAL_S: f64 = 1.0;
const PARTIAL_EVERY_ONLINE_S: f64 = 2.0;
/// The pipeline's blocks, in milliseconds of sound.
const BLOCK_MS: i64 = 100;

// MARK: Sound

/// Mono f32 samples as 16-bit little-endian PCM.
pub fn pcm16(samples: &[f32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(samples.len() * 2);
    for s in samples {
        let v = (s.clamp(-1.0, 1.0) * 32767.0).round() as i16;
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

/// 16-bit little-endian PCM as mono f32 samples (an odd last byte is dropped).
pub fn floats(pcm: &[u8]) -> Vec<f32> {
    pcm.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0).collect()
}

// MARK: The microphone

/// The dictation's recording as the pipeline's microphone: `push` gets the recording's samples as they come (from
/// `audio::Recording::listen`), the pipeline gets them as PCM16 blocks of the size it asked for, at the recording's
/// own rate (`start`'s rate is taken as that: the pipeline is started with it). `finish` ends the stream, as the key
/// coming up does; what came before `start` is kept for it.
pub struct LiveMic {
    state: Mutex<MicState>,
}

#[derive(Default)]
struct MicState {
    sink: Option<MicSink>,
    /// Bytes per block (0 until started).
    block: usize,
    pending: Vec<u8>,
    closed: bool,
}

impl LiveMic {
    pub fn new() -> Arc<LiveMic> {
        Arc::new(LiveMic { state: Mutex::new(MicState::default()) })
    }

    /// The recording's next samples (mono, at its rate).
    pub fn push(&self, mono: &[f32]) {
        let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
        if st.closed {
            return;
        }
        st.pending.extend_from_slice(&pcm16(mono));
        Self::deliver(&mut st, false);
    }

    /// The key came up (or the command was cancelled): the rest goes out and the stream ends.
    pub fn finish(&self) {
        let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
        if st.closed {
            return;
        }
        Self::deliver(&mut st, true);
        st.closed = true;
        st.sink = None; // the stream's sender: dropping it ends `mic_chunks`
    }

    fn deliver(st: &mut MicState, all: bool) {
        if st.block == 0 || st.sink.is_none() {
            return;
        }
        while st.pending.len() >= st.block || (all && !st.pending.is_empty()) {
            let n = st.block.min(st.pending.len());
            let block: Vec<u8> = st.pending.drain(..n).collect();
            if let Some(sink) = &st.sink {
                sink(block);
            }
        }
    }
}

impl Microphone for LiveMic {
    fn start(&self, _rate: i64, blocksize: i64, sink: MicSink) -> Result<Box<dyn Send>, String> {
        let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
        st.block = (blocksize.max(1) as usize) * 2;
        st.sink = Some(sink);
        // Ended before the pipeline got here (a short press, a slow start): everything kept goes out and the stream
        // ends with it, so nothing said is lost.
        let ended = st.closed;
        Self::deliver(&mut st, ended);
        if ended {
            st.sink = None;
        }
        Ok(Box::new(()))
    }
}

// MARK: Speech to text

/// Murmur's dictation engine as the pipeline's STT: Parakeet on this PC, the Hinglish worker, or Sarvam (your key, or
/// Murmur Cloud's free plan), leveled as dictation levels it. One transcription at a time (a partial and the final can
/// overlap); each on a thread of its own, as the engines block.
pub struct EngineStt {
    engine: Arc<worker::Engine>,
    model: speech::Model,
    quiet: bool,
    one: Arc<Mutex<()>>,
}

impl EngineStt {
    pub fn new(engine: Arc<worker::Engine>, model: speech::Model, quiet: bool) -> EngineStt {
        EngineStt { engine, model, quiet, one: Arc::default() }
    }

    pub fn is_local(&self) -> bool {
        self.engine.is_local()
    }
}

impl STT for EngineStt {
    fn name(&self) -> String {
        format!("murmur:{}", self.model.name())
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        let samples = floats(pcm);
        let (engine, one, model, quiet) = (self.engine.clone(), self.one.clone(), self.model, self.quiet);
        Box::pin(async move {
            let (tx, rx) = tokio::sync::oneshot::channel();
            std::thread::spawn(move || {
                let _one = one.lock().unwrap_or_else(|p| p.into_inner());
                let leveled = level::normalize_with(&samples, rate as f32, if quiet { 40.0 } else { 30.0 },
                                                    model.lifts_words());
                let _ = tx.send(engine.words(&leveled.samples, rate as u32));
            });
            match rx.await {
                Ok(Ok(text)) => Ok(text),
                Ok(Err(error)) => Err(Box::new(SttFailure::runtime(error)) as _),
                Err(_) => Err(Box::new(SttFailure::runtime("the speech engine stopped")) as _),
            }
        })
    }

    fn key_missing(&self) -> bool {
        self.model == speech::Model::Sarvam && !cloud::sarvam_usable(true)
    }
}

/// OpenAI's speech to text (your OpenAI key), as meeting notes use it.
pub struct OpenAiStt;

impl STT for OpenAiStt {
    fn name(&self) -> String {
        "openai".into()
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        let samples = floats(pcm);
        Box::pin(async move {
            let (tx, rx) = tokio::sync::oneshot::channel();
            std::thread::spawn(move || {
                let _ = tx.send(crate::ai::blocking(cloud::openai(&samples, rate as u32)).map_err(|e| e.to_string()));
            });
            match rx.await {
                Ok(Ok(text)) => Ok(text),
                Ok(Err(error)) => Err(Box::new(SttFailure::runtime(error)) as _),
                Err(_) => Err(Box::new(SttFailure::runtime("OpenAI's transcription stopped")) as _),
            }
        })
    }

    fn key_missing(&self) -> bool {
        !cloud::has_key("openai")
    }
}

// MARK: Local models

/// Murmur's own recognizer for the brain's local speech models: "parakeet:v3" is Murmur's multilingual Parakeet,
/// "parakeet:v2" its English one, from where Murmur keeps them (the brain's `folder` is not used). The brain still
/// checks its own model files before it loads one (`local_speech::problem`), so this answers only once those are
/// there; the command key's pipeline uses `EngineStt` instead.
#[allow(dead_code)] // for `local_speech::set_engine`, when the brain's own local STT is wanted
pub struct MurmurSpeechEngine;

#[allow(dead_code)]
struct MurmurModel {
    spec: String,
    recognizer: speech::Recognizer,
}

impl LocalSpeechEngine for MurmurSpeechEngine {
    fn load(&self, spec: &str, _folder: &Path) -> Result<Box<dyn LoadedModel>, SttFailure> {
        let model = match spec {
            "parakeet:v3" => speech::Model::Multilingual,
            "parakeet:v2" => speech::Model::English,
            other => return Err(SttFailure::runtime(format!("{other} is not one of Murmur's speech models"))),
        };
        let folder = speech::default_folder(model)
            .filter(|folder| speech::installed(model, folder))
            .ok_or_else(|| SttFailure::runtime(format!("{} isn't downloaded", model.title())))?;
        let recognizer = speech::Recognizer::load(model, &folder).map_err(SttFailure::runtime)?;
        Ok(Box::new(MurmurModel { spec: spec.to_string(), recognizer }))
    }
}

impl LoadedModel for MurmurModel {
    fn spec(&self) -> &str {
        &self.spec
    }

    fn transcribe(&mut self, pcm: &[u8], rate: i64, _language: Option<&str>) -> Result<String, SttFailure> {
        Ok(self.recognizer.words(&floats(pcm), rate as u32))
    }
}

// MARK: Deciding

/// The pipeline's questions with the command key held: it is addressed to the assistant (the key says so), and
/// whether the words so far are already a complete request goes to the commands' model (`inner`). Without one it is
/// never complete early, so the command starts on the final transcript. Keys are set before each call: the brain's
/// session clears them when a task ends.
pub struct CommandKeyDecider {
    pub inner: Option<Arc<dyn Decider>>,
    pub keys: crate::screen_agent::KeyLookup,
}

impl Decider for CommandKeyDecider {
    fn name(&self) -> &str {
        "command-key"
    }

    fn decide<'a>(&'a self, questions: &'a [Question], text: &'a str, images: &'a [Frame],
                  state: Option<&'a Value>) -> DecideFuture<'a> {
        Box::pin(async move {
            let mut answers = Vec::new();
            let mut rest = Vec::new();
            for q in questions {
                if q.name == "addressed_to_agent" {
                    let mut a = Answer::new(q.name.clone(), q.kind.clone());
                    a.probability = Some(1.0);
                    a.backend = "command-key".into();
                    answers.push(a);
                } else {
                    rest.push(q.clone());
                }
            }
            if rest.is_empty() {
                return Ok(answers);
            }
            match &self.inner {
                Some(inner) => {
                    // Murmur's keys, each also scrubbed from errors and logs by value.
                    starling_brain::providers::base::set_key_lookup(Some(crate::screen_agent::scrubbed(self.keys.clone())));
                    answers.extend(inner.decide(&rest, text, images, state).await?);
                }
                None => {
                    for q in rest {
                        let mut a = Answer::new(q.name.clone(), q.kind.clone());
                        a.probability = Some(0.0);
                        a.backend = "command-key".into();
                        answers.push(a);
                    }
                }
            }
            Ok(answers)
        })
    }
}

// MARK: One spoken command

/// What the pipeline hands on: the request so far. `Start` once (the first complete request, early or final), then
/// `Update` with the whole request as it grows (a later utterance in the same press, or the final transcript).
pub enum Heard {
    Start(String),
    Update(String),
}

/// How a spoken command ended.
pub struct Ended {
    /// A request was handed on (the command was started).
    pub started: bool,
    pub events: Vec<VoiceEvent>,
    pub stt_failures: Vec<String>,
}

/// The pipeline for one press of the command key, on a thread of its own. `finish` when the key comes up.
pub struct VoiceCommand {
    mic: Arc<LiveMic>,
    cancelled: Arc<AtomicBool>,
    thread: Option<JoinHandle<Ended>>,
}

impl VoiceCommand {
    /// Starts listening to `mic` (the recording, at `rate`). `heard` must not block: the pipeline waits for it.
    pub fn start(mic: Arc<LiveMic>, rate: u32, stt: Arc<dyn STT>, online: bool, decider: Arc<dyn Decider>,
                 heard: Arc<dyn Fn(Heard) + Send + Sync>, log: Arc<dyn Fn(&str) + Send + Sync>) -> VoiceCommand {
        let cancelled = Arc::new(AtomicBool::new(false));
        // The finals so far, whether a request was handed on, and the last one handed on.
        let so_far: Arc<Mutex<(Vec<String>, bool, String)>> = Arc::default();
        let hand_on = {
            let (cancelled, so_far, heard) = (cancelled.clone(), so_far.clone(), heard.clone());
            move |text: String, is_final: bool| {
                if cancelled.load(Ordering::SeqCst) {
                    return;
                }
                let mut st = so_far.lock().unwrap_or_else(|p| p.into_inner());
                let mut words = st.0.clone();
                words.push(text.clone());
                if is_final {
                    st.0.push(text);
                }
                let request = words.join(" ");
                // The final of an utterance nothing acted on comes as its intent and then its final: once is enough.
                if st.1 && request == st.2 {
                    return;
                }
                st.2 = request.clone();
                let first = !st.1;
                st.1 = true;
                drop(st);
                heard(if first { Heard::Start(request) } else { Heard::Update(request) });
            }
        };
        let hand_on = Arc::new(hand_on);
        let on_intent: TextCallback = {
            let (hand_on, log) = (hand_on.clone(), log.clone());
            Arc::new(move |text: String| {
                log(&format!("voice: acting on \"{}\" while you speak", crate::ai::cut(&text, 80)));
                hand_on(text, false);
                Box::pin(async {})
            })
        };
        let on_final: TextCallback = {
            let (hand_on, log) = (hand_on.clone(), log.clone());
            Arc::new(move |text: String| {
                log(&format!("voice: final transcript \"{}\"", crate::ai::cut(&text, 80)));
                hand_on(text, true);
                Box::pin(async {})
            })
        };
        let source = mic.clone();
        let started = so_far.clone();
        let thread = std::thread::Builder::new()
            .name("murmur-voice-command".into())
            .spawn(move || {
                let mut pipe = VoicePipeline::new(stt, Some(decider));
                pipe.early = true;
                pipe.partial_every_s = if online { PARTIAL_EVERY_ONLINE_S } else { PARTIAL_EVERY_LOCAL_S };
                pipe.on_intent = Some(on_intent);
                pipe.on_final = Some(on_final);
                // The pipeline's clock is the sound it has been given (a block per VAD feed): "a partial every second"
                // is a second of speech, however busy the computer is.
                let heard_s = Arc::new(Mutex::new(0.0f64));
                let (now, feed) = (heard_s.clone(), heard_s);
                pipe.monotonic = Arc::new(move || *now.lock().unwrap_or_else(|p| p.into_inner()));
                pipe.vad_observer = Some(Arc::new(move |_| {
                    *feed.lock().unwrap_or_else(|p| p.into_inner()) += BLOCK_MS as f64 / 1000.0;
                }));
                let ran = tokio::runtime::Builder::new_current_thread().enable_all().build()
                    .map_err(|e| e.to_string())
                    .and_then(|runtime| runtime.block_on(async {
                        let chunks = mic_chunks(source, rate as i64, BLOCK_MS)?;
                        pipe.run(chunks).await.map_err(|e| e.to_string())
                    }));
                if let Err(error) = ran {
                    log(&format!("voice: the pipeline stopped: {error}"));
                }
                let started = started.lock().unwrap_or_else(|p| p.into_inner()).1;
                Ended { started, events: pipe.events(), stt_failures: pipe.stt_failures() }
            })
            .ok();
        VoiceCommand { mic, cancelled, thread }
    }

    /// The key came up: the last words are transcribed (most of them already were, in the pause before it) and handed
    /// on. Blocks until then.
    pub fn finish(mut self) -> Ended {
        self.mic.finish();
        self.thread.take().and_then(|t| t.join().ok())
            .unwrap_or(Ended { started: false, events: vec![], stt_failures: vec![] })
    }

    /// Cancelled (Esc, a tap, a shortcut): nothing more is handed on; the thread ends by itself.
    pub fn cancel(mut self) {
        self.cancelled.store(true, Ordering::SeqCst);
        self.mic.finish();
        self.thread.take();
    }
}

impl Drop for VoiceCommand {
    fn drop(&mut self) {
        if self.thread.is_some() {
            self.cancelled.store(true, Ordering::SeqCst);
            self.mic.finish();
        }
    }
}

/// The commands' model as the brain names it, as `Assistant::run_on_new_brain` chooses it (Murmur Cloud: the model on
/// this PC); None for Murmur Agent, which the brain can't call.
pub fn brain_model(choices: &crate::commands::Choices) -> Option<crate::screen_agent::BrainModel> {
    use crate::ai::{self, Router};
    let model = match ai::current(&choices.ai) {
        Router::Cloud { .. } => ai::local(&choices.ai),
        chosen => chosen,
    };
    let spec = match &model {
        Router::Ollama { model } => format!("ollama:{model}"),
        Router::Anthropic { model, .. } => format!("anthropic:{model}"),
        Router::OpenAI { model } => format!("openai:{model}"),
        Router::Sarvam { model } => format!("sarvam:{model}"),
        _ => return None,
    };
    Some(crate::screen_agent::BrainModel { spec, sarvam_base: ai::SARVAM.trim_end_matches("/chat/completions").to_string() })
}

/// The decider for a spoken command: the command key, and the commands' model for "is the request complete yet?"
/// (structured answers over the same provider the task will use; never Murmur Cloud).
pub fn command_decider(choices: &crate::commands::Choices) -> CommandKeyDecider {
    let keys: crate::screen_agent::KeyLookup = Arc::new(|vendor: &str| match vendor {
        "anthropic" | "openai" | "sarvam" => crate::ai::keys::get(vendor).filter(|k| !k.trim().is_empty()),
        _ => None,
    });
    let inner = brain_model(choices).and_then(|model| {
        let config = crate::screen_agent::brain_config(&model);
        starling_brain::decide::get_decider(&format!("structured:{}", model.spec), Some(&config)).ok()
    });
    CommandKeyDecider { inner, keys }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pcm_round_trip() {
        let back = floats(&pcm16(&[0.0, 0.5, -0.5, 1.5]));
        assert_eq!(back.len(), 4);
        assert!((back[1] - 0.5).abs() < 1e-3 && (back[2] + 0.5).abs() < 1e-3 && (back[3] - 1.0).abs() < 1e-3);
    }

    #[test]
    fn the_microphone_keeps_what_came_before_it_started_and_ends_on_finish() {
        let mic = LiveMic::new();
        mic.push(&[0.1; 150]);
        let got: Arc<Mutex<Vec<usize>>> = Arc::default();
        let into = got.clone();
        let _guard = mic.start(16_000, 100, Box::new(move |b| into.lock().unwrap().push(b.len()))).unwrap();
        mic.push(&[0.1; 60]);
        mic.finish();
        mic.push(&[0.1; 500]);
        assert_eq!(*got.lock().unwrap(), vec![200, 200, 20]);
        // Ended before it started: all of it goes out at once, and the stream ends.
        let late = LiveMic::new();
        late.push(&[0.1; 250]);
        late.finish();
        let got: Arc<Mutex<Vec<usize>>> = Arc::default();
        let into = got.clone();
        let _guard = late.start(16_000, 100, Box::new(move |b| into.lock().unwrap().push(b.len()))).unwrap();
        late.push(&[0.1; 100]);
        assert_eq!(*got.lock().unwrap(), vec![200, 200, 100]);
        assert!(late.state.lock().unwrap().sink.is_none());
    }

    fn speech(seconds: f64, rate: u32, loud: bool) -> Vec<f32> {
        let mut x: u64 = 12345;
        (0..(seconds * rate as f64) as usize).map(|_| {
            x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            let r = (((x >> 1) as i64) % 2000 - 1000) as f32 / 1000.0;
            if loud { r * 0.3 } else { r * 0.0005 }
        }).collect()
    }

    /// What a press hands on, as it arrives.
    fn listener() -> (Arc<dyn Fn(Heard) + Send + Sync>, std::sync::mpsc::Receiver<String>) {
        let (tx, rx) = std::sync::mpsc::channel();
        let tx = Mutex::new(tx);
        (Arc::new(move |h| {
            let _ = tx.lock().unwrap().send(match h {
                Heard::Start(t) => format!("start:{t}"),
                Heard::Update(t) => format!("update:{t}"),
            });
        }), rx)
    }

    /// The words so far: four for under two seconds of sound, the whole request after that.
    struct Words;

    impl STT for Words {
        fn name(&self) -> String {
            "words".into()
        }

        fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
            let long = pcm.len() as i64 >= 2 * 2 * rate;
            Box::pin(async move {
                Ok(if long { "open the downloads folder in explorer" } else { "open the downloads folder" }.to_string())
            })
        }
    }

    fn quiet_speech_quiet() -> (Vec<f32>, Vec<f32>) {
        let mut first = speech(0.3, 48_000, false);
        first.extend(speech(1.5, 48_000, true));
        let mut rest = speech(1.0, 48_000, true);
        rest.extend(speech(0.3, 48_000, false));
        (first, rest)
    }

    struct Fixed(f64);

    impl Decider for Fixed {
        fn name(&self) -> &str {
            "fixed"
        }

        fn decide<'a>(&'a self, questions: &'a [Question], _text: &'a str, _images: &'a [Frame],
                      _state: Option<&'a Value>) -> DecideFuture<'a> {
            Box::pin(async move {
                Ok(questions.iter().map(|q| {
                    let mut a = Answer::new(q.name.clone(), q.kind.clone());
                    a.probability = Some(self.0);
                    a
                }).collect())
            })
        }
    }

    #[test]
    fn without_a_model_the_command_starts_on_the_final_words() {
        // All of it pushed and the key up at once, before the pipeline's thread has even started: nothing is lost.
        let (heard, rx) = listener();
        let mic = LiveMic::new();
        let voice = VoiceCommand::start(mic.clone(), 48_000, Arc::new(Words), false,
                                        Arc::new(CommandKeyDecider { inner: None, keys: Arc::new(|_: &str| None) }),
                                        heard, Arc::new(|_: &str| {}));
        let (first, rest) = quiet_speech_quiet();
        mic.push(&first);
        mic.push(&rest);
        let ended = voice.finish();
        assert!(ended.started);
        assert_eq!(rx.try_iter().collect::<Vec<_>>(), vec!["start:open the downloads folder in explorer".to_string()]);
        let kinds: Vec<_> = ended.events.iter().map(|e| e.kind.as_str()).filter(|k| *k != "partial").collect();
        assert_eq!(kinds, vec!["final"]);
    }

    #[test]
    fn with_a_model_it_acts_while_you_speak_and_the_final_updates() {
        let (heard, rx) = listener();
        let mic = LiveMic::new();
        let voice = VoiceCommand::start(mic.clone(), 48_000, Arc::new(Words), false,
                                        Arc::new(CommandKeyDecider { inner: Some(Arc::new(Fixed(0.9))),
                                                                     keys: Arc::new(|_: &str| None) }),
                                        heard, Arc::new(|_: &str| {}));
        let (first, rest) = quiet_speech_quiet();
        // A second and a half of speech, then the speaker is still talking: the partial due after a second of it is
        // complete enough, and the command starts before the rest arrives.
        for chunk in first.chunks(4_800) {
            mic.push(chunk);
        }
        let early = rx.recv_timeout(std::time::Duration::from_secs(30)).expect("a request while still speaking");
        assert_eq!(early, "start:open the downloads folder");
        for chunk in rest.chunks(4_800) {
            mic.push(chunk);
        }
        let ended = voice.finish();
        assert!(ended.started);
        assert_eq!(rx.try_iter().collect::<Vec<_>>(), vec!["update:open the downloads folder in explorer".to_string()]);
        assert!(ended.events.iter().any(|e| e.kind == "intent"));
    }

    #[test]
    fn the_command_key_answers_addressed_and_nothing_is_complete_without_a_model() {
        let d = CommandKeyDecider { inner: None, keys: Arc::new(|_: &str| None) };
        let qs = [starling_brain::decide::base::addressed_to_agent(), starling_brain::audio::voice::intent_complete()];
        let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
        let answers = runtime.block_on(d.decide(&qs, "open the downloads folder", &[], None)).unwrap();
        let p: Vec<_> = answers.iter().map(|a| (a.name.as_str(), a.probability)).collect();
        assert_eq!(p, vec![("addressed_to_agent", Some(1.0)), ("intent_complete", Some(0.0))]);
    }

    #[test]
    fn esc_stops_a_run_whether_or_not_it_has_checked_yet() {
        use crate::commands::{run_stopped, stop_run_on, RunId};
        use std::sync::atomic::AtomicU64;
        // Esc before the run's check: it skips.
        let (generation, stopped) = (AtomicU64::new(0), AtomicU64::new(0));
        let run = RunId(1);
        let me = generation.fetch_add(1, Ordering::SeqCst) + 1;
        stop_run_on(&generation, &stopped, run);
        assert!(run_stopped(&stopped, run));
        // Esc after the run's check, before it is busy: the generation moved on, so its first step sees the stop.
        let (generation, stopped) = (AtomicU64::new(0), AtomicU64::new(0));
        let me2 = generation.fetch_add(1, Ordering::SeqCst) + 1;
        assert!(!run_stopped(&stopped, RunId(2)));
        stop_run_on(&generation, &stopped, RunId(2));
        assert_ne!(generation.load(Ordering::SeqCst), me2, "the run must see itself stopped");
        let _ = me;
    }

    #[test]
    fn a_final_transcript_that_comes_before_its_run_has_started_still_pairs_with_it() {
        use crate::commands::{Finals, RunId};
        let finals = Finals::default();
        let (first, second) = (RunId(1), RunId(2));
        // The update arrives first (the run's thread hasn't begun): it waits for that run, and only that run.
        finals.give(first, "open the downloads folder in explorer");
        assert_eq!(finals.take(second), None);
        assert_eq!(finals.take(first).as_deref(), Some("open the downloads folder in explorer"));
        assert_eq!(finals.take(first), None, "taken once");
        // A newer final for the same run replaces the one before it.
        finals.give(second, "open downloads");
        finals.give(second, "open the downloads folder");
        assert_eq!(finals.take(second).as_deref(), Some("open the downloads folder"));
    }
}
