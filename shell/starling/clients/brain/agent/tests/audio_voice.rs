//! src/audio/voice.rs held to tests/fixtures/audio_voice.json (recorded from the Python's audio/voice.py by
//! docs/starling-port/recorders/audio_voice.py), plus the Python's own VoicePipeline tests (test_audio_cli.py,
//! test_stale_voice.py, test_voice_partial_cancel.py, test_voice_snapshots.py, test_voice_file_stt_errors.py's
//! failure reasons).
//!
//! The scripts run on tokio's current-thread runtime with paused time; "settle" is a 1 ms sleep on the paused clock,
//! which only advances once every task is waiting (the recorder's twenty-odd `sleep(0)`s).

mod audio_support;

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use audio_support::{bits, build, fixture, fnv};
use starling_brain::audio::stt::{STT, SttFailure, SttFuture};
use starling_brain::audio::voice::{
    SourceError, TextCallback, VoicePipeline, callback, intent_complete, stt_failure_reason,
};
use starling_brain::decide::base::{Answer, DecideError, DecideFuture, Decider, Question};
use starling_brain::providers::http::{HttpError, HttpErrorKind};
use starling_brain::types::Frame;
use futures_util::stream::{self, BoxStream};
use serde_json::{Value, json};
use tokio::sync::{Notify, mpsc};

/// The tick count and the calls waiting for one.
type TickState = (i64, Vec<(i64, Arc<Notify>)>);

#[derive(Default)]
struct Ticks {
    state: Mutex<TickState>,
}

impl Ticks {
    async fn wait(&self, n: i64) {
        if n == 0 {
            tokio::task::yield_now().await;
            return;
        }
        if n < 0 {
            std::future::pending::<()>().await;
        }
        let ev = Arc::new(Notify::new());
        {
            let mut s = self.state.lock().unwrap();
            let due = s.0 + n;
            s.1.push((due, ev.clone()));
        }
        ev.notified().await;
    }

    fn tick(&self) {
        let mut s = self.state.lock().unwrap();
        s.0 += 1;
        let now = s.0;
        s.1.retain(|(due, ev)| {
            if *due <= now {
                ev.notify_one();
                false
            } else {
                true
            }
        });
    }
}

fn cycle(xs: &Value, i: usize) -> i64 {
    match xs.as_array() {
        Some(a) if !a.is_empty() => a[i % a.len()].as_i64().unwrap(),
        _ => 0,
    }
}

fn error_of(kind: &str) -> Box<dyn std::error::Error + Send + Sync> {
    let http = |k, m: &str| -> Box<dyn std::error::Error + Send + Sync> { Box::new(HttpError::new(k, m, "http://x")) };
    match kind {
        "http503" => Box::new(SttFailure::runtime("STT HTTP 503: upstream exploded")),
        "http401" => Box::new(SttFailure::runtime("local STT HTTP 401: denied")),
        "nokey" => Box::new(SttFailure::runtime("no API key for STT openai:gpt-4o-mini-transcribe")),
        "value" => Box::new(SttFailure::new("ValueError", "anything else, with details")),
        "timeout" => http(HttpErrorKind::ReadTimeout, "slow"),
        "connect_timeout" => http(HttpErrorKind::ConnectTimeout, "slow"),
        "connect" => http(HttpErrorKind::ConnectError, "refused"),
        "protocol" => http(HttpErrorKind::RemoteProtocolError, "bad"),
        _ => panic!("{kind}"),
    }
}

/// The recorder's `SttFake`. (Its `late` calls return their text when cancelled; a cancelled Rust future is dropped,
/// which reaches the same end: the pipeline no longer accepts partials when it cancels one.)
struct SttFake {
    cfg: Value,
    ticks: Arc<Ticks>,
    calls: Mutex<Vec<Value>>,
}

impl SttFake {
    fn text_for(&self, i: usize, pcm: &[u8], rate: i64) -> String {
        if let Some(t) = self.cfg["texts"].as_array() {
            return t[i.min(t.len() - 1)].as_str().unwrap().to_string();
        }
        let words: Vec<&str> = self.cfg["words"].as_str().unwrap().split_whitespace().collect();
        let n = ((pcm.len() as f64 / 2.0 / rate as f64 * 3.0) as i64)
            .min(words.len() as i64)
            .max(1);
        words[..n as usize].join(" ")
    }
}

impl STT for SttFake {
    fn name(&self) -> String {
        "fake:voice".into()
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            let i = {
                let mut c = self.calls.lock().unwrap();
                c.push(json!([pcm.len(), fnv(pcm), rate]));
                c.len() - 1
            };
            self.ticks.wait(cycle(&self.cfg["delays"], i)).await;
            if let Some(kind) = self.cfg["errors"][i.to_string()].as_str() {
                return Err(error_of(kind));
            }
            Ok(self.text_for(i, pcm, rate))
        })
    }
}

/// The recorder's `DeciderFake`.
struct DeciderFake {
    cfg: Value,
    ticks: Arc<Ticks>,
    calls: Mutex<Vec<Value>>,
}

impl Decider for DeciderFake {
    fn name(&self) -> &str {
        "fake"
    }

    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        text: &'a str,
        _images: &'a [Frame],
        _state: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        Box::pin(async move {
            let i = {
                let mut c = self.calls.lock().unwrap();
                c.push(json!([
                    questions.iter().map(|q| q.name.clone()).collect::<Vec<_>>(),
                    text
                ]));
                c.len() - 1
            };
            self.ticks.wait(cycle(&self.cfg["delays"], i)).await;
            let o = self.cfg["outcomes"][i.to_string()].as_str();
            match o {
                Some("fail") => {
                    return Err(DecideError::Other {
                        type_name: "RuntimeError".into(),
                        message: "offline".into(),
                    });
                }
                Some("timeout") => {
                    return Err(DecideError::Other {
                        type_name: "TimeoutError".into(),
                        message: String::new(),
                    });
                }
                Some("empty") => return Ok(vec![]),
                _ => {}
            }
            let mut ans: HashMap<String, Value> = HashMap::new();
            if let Some(a) = self.cfg["answers"].as_object() {
                ans.extend(a.iter().map(|(k, v)| (k.clone(), v.clone())));
            }
            for bt in self.cfg["by_text"].as_array().into_iter().flatten() {
                if text.contains(bt[0].as_str().unwrap()) {
                    ans.extend(bt[1].as_object().unwrap().iter().map(|(k, v)| (k.clone(), v.clone())));
                }
            }
            Ok(questions
                .iter()
                .map(|q| {
                    let mut a = Answer::new(q.name.clone(), q.kind.clone());
                    a.probability = if o == Some("none") {
                        None
                    } else {
                        match ans.get(&q.name) {
                            None => Some(0.5),
                            Some(v) => v.as_f64(),
                        }
                    };
                    a
                })
                .collect())
        })
    }
}

async fn settle() {
    tokio::time::sleep(Duration::from_millis(1)).await;
}

fn opt_bits(p: Option<f64>) -> Value {
    p.map(|p| json!(bits(p))).unwrap_or(Value::Null)
}

#[derive(Debug)]
struct OsError(String);

impl std::fmt::Display for OsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for OsError {}

async fn play(sc: &Value) {
    let name = sc["name"].as_str().unwrap();
    let clock = Arc::new(Mutex::new(0.0f64));
    let ticks = Arc::new(Ticks::default());
    let stt = Arc::new(SttFake {
        cfg: sc["stt"].clone(),
        ticks: ticks.clone(),
        calls: Mutex::default(),
    });
    let decider = (!sc["decider"].is_null()).then(|| {
        Arc::new(DeciderFake {
            cfg: sc["decider"].clone(),
            ticks: ticks.clone(),
            calls: Mutex::default(),
        })
    });
    let log: Arc<Mutex<Vec<Value>>> = Arc::default();
    let final_seen = Arc::new((Mutex::new(false), Notify::new()));
    let waits = sc["intent_waits_final"].as_bool().unwrap();
    let on_intent: TextCallback = {
        let (log, final_seen) = (log.clone(), final_seen.clone());
        Arc::new(move |text: String| {
            let (log, final_seen) = (log.clone(), final_seen.clone());
            Box::pin(async move {
                log.lock().unwrap().push(json!(["intent", text]));
                if waits {
                    loop {
                        let n = final_seen.1.notified();
                        if *final_seen.0.lock().unwrap() {
                            break;
                        }
                        n.await;
                    }
                    log.lock().unwrap().push(json!(["intent_done", text]));
                }
            })
        })
    };
    let on_final = {
        let (log, final_seen) = (log.clone(), final_seen.clone());
        callback(move |text| {
            log.lock().unwrap().push(json!(["final", text]));
            *final_seen.0.lock().unwrap() = true;
            final_seen.1.notify_waiters();
        })
    };
    let p = &sc["pipeline"];
    let mut pipe = VoicePipeline::new(stt.clone(), decider.clone().map(|d| d as Arc<dyn Decider>));
    pipe.partial_every_s = p["partial_every_s"].as_f64().unwrap();
    pipe.act_threshold = p["act_threshold"].as_f64().unwrap();
    pipe.min_words_for_intent = p["min_words_for_intent"].as_i64().unwrap();
    pipe.early = p["early"].as_bool().unwrap();
    pipe.on_intent = Some(on_intent);
    pipe.on_final = Some(on_final);
    let c = clock.clone();
    pipe.monotonic = Arc::new(move || *c.lock().unwrap());
    let c = clock.clone();
    pipe.perf_counter = Arc::new(move || *c.lock().unwrap());
    let snapshots: Arc<Mutex<Vec<usize>>> = Arc::default();
    let s2 = snapshots.clone();
    pipe.vad_observer = Some(Arc::new(move |evs| {
        s2.lock()
            .unwrap()
            .extend(evs.iter().filter(|e| e.kind == "speech").map(|e| e.pcm.len()));
    }));
    let pipe = Arc::new(pipe);
    let rate = sc["rate"].as_i64().unwrap();
    let (tx, rx) = mpsc::unbounded_channel::<Result<(Vec<u8>, i64), SourceError>>();
    let source: BoxStream<'static, Result<(Vec<u8>, i64), SourceError>> = Box::pin(stream::unfold(
        rx,
        |mut rx| async move { rx.recv().await.map(|x| (x, rx)) },
    ));
    let p2 = pipe.clone();
    let task = tokio::spawn(async move { p2.run(source).await });
    let mut trace = vec![];
    let pcm = build(&sc["stream"], &Value::Null);
    let chunk = sc["chunk"].as_u64().unwrap() as usize;
    let mut tx = Some(tx);
    let row = |trace: &mut Vec<Value>| {
        trace.push(json!([
            pipe.events().len(),
            stt.calls.lock().unwrap().len(),
            decider.as_ref().map_or(0, |d| d.calls.lock().unwrap().len()),
            log.lock().unwrap().len()
        ]));
    };
    for c in pcm.chunks(chunk) {
        *clock.lock().unwrap() += c.len() as f64 / 2.0 / rate as f64;
        ticks.tick();
        settle().await;
        tx.as_ref().unwrap().send(Ok((c.to_vec(), rate))).unwrap();
        settle().await;
        row(&mut trace);
    }
    // The end of the stream: closed, or an OSError.
    *clock.lock().unwrap() += 0.03;
    ticks.tick();
    settle().await;
    let end = sc["end"].as_str().unwrap();
    if end != "ok" {
        let _ = tx.as_ref().unwrap().send(Err(Box::new(OsError(end.into()))));
    }
    tx.take();
    settle().await;
    row(&mut trace);
    for _ in 0..400 {
        if task.is_finished() {
            break;
        }
        *clock.lock().unwrap() += 0.03;
        ticks.tick();
        settle().await;
        settle().await;
        row(&mut trace);
    }
    let outcome = if task.is_finished() {
        match task.await.unwrap() {
            Ok(_) => "ok".to_string(),
            Err(e) => format!("OSError: {e}"),
        }
    } else {
        task.abort();
        let _ = task.await;
        "hang".to_string()
    };
    let events: Vec<Value> = pipe
        .events()
        .iter()
        .map(|e| {
            json!([
                e.kind,
                e.text,
                bits(e.t),
                opt_bits(e.probability),
                bits(e.stt_ms),
                bits(e.decide_ms)
            ])
        })
        .collect();
    let got = json!({
        "trace": trace, "events": events, "log": *log.lock().unwrap(), "stt_calls": *stt.calls.lock().unwrap(),
        "decider_calls": decider.as_ref().map_or(json!([]), |d| json!(*d.calls.lock().unwrap())),
        "snapshots": *snapshots.lock().unwrap(), "stt_failures": pipe.stt_failures(),
        "had_final_decision_failure": pipe.had_final_decision_failure(), "outcome": outcome,
    });
    for k in [
        "outcome",
        "events",
        "log",
        "stt_calls",
        "decider_calls",
        "snapshots",
        "stt_failures",
        "had_final_decision_failure",
        "trace",
    ] {
        assert_eq!(got[k], sc[k], "{name}: {k}");
    }
}

#[tokio::test(start_paused = true)]
async fn recorded_scripts_match() {
    let f = fixture("audio_voice");
    let scripts = f["scripts"].as_array().unwrap();
    assert!(scripts.len() >= 70);
    for sc in scripts {
        play(sc).await;
    }
    assert_eq!(intent_complete().instructions, f["intent_complete"].as_str().unwrap());
}

#[test]
fn failure_reasons_match_python() {
    // test_voice_file_stt_errors.py: short reasons, never the response text.
    let f = fixture("audio_voice");
    for r in f["reasons"].as_array().unwrap() {
        let e = error_of(r[0].as_str().unwrap());
        assert_eq!(stt_failure_reason(e.as_ref()), r[1].as_str().unwrap(), "{}", r[0]);
    }
}

// ---- the Python tests, on real time (no fixture)

const RATE: i64 = 16000;

/// FakeSTT: partial transcripts grow with the audio, like a real recognizer.
struct Growing(&'static str, Mutex<usize>);

impl STT for Growing {
    fn name(&self) -> String {
        "fake".into()
    }
    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            *self.1.lock().unwrap() += 1;
            let words: Vec<&str> = self.0.split_whitespace().collect();
            let n = ((pcm.len() as f64 / 2.0 / rate as f64 * 3.0) as usize)
                .min(words.len())
                .max(1);
            Ok(words[..n].join(" "))
        })
    }
}

fn tone(seconds: f64) -> Vec<u8> {
    let n = (RATE as f64 * seconds) as usize;
    (0..n)
        .flat_map(|i| {
            ((8000.0 * (2.0 * std::f64::consts::PI * 220.0 * i as f64 / RATE as f64).sin()) as i16).to_le_bytes()
        })
        .collect()
}

fn silence(seconds: f64) -> Vec<u8> {
    vec![0; 2 * (RATE as f64 * seconds) as usize]
}

fn chunks(pcm: Vec<u8>, ms: i64) -> BoxStream<'static, Result<(Vec<u8>, i64), SourceError>> {
    let step = (RATE * ms / 1000 * 2) as usize;
    let parts: Vec<_> = pcm.chunks(step).map(|c| Ok((c.to_vec(), RATE))).collect();
    Box::pin(stream::iter(parts))
}

fn fake_decider(answers: Value) -> Arc<dyn Decider> {
    Arc::new(starling_brain::decide::fake::FakeDecider::from_json(answers, 0.0))
}

fn recorder(list: &Arc<Mutex<Vec<String>>>) -> TextCallback {
    let l = list.clone();
    callback(move |t| l.lock().unwrap().push(t))
}

#[tokio::test(start_paused = true)]
async fn test_voice_pipeline_acts_before_utterance_ends() {
    let (intents, finals) = (Arc::default(), Arc::default());
    let mut pipe = VoicePipeline::new(
        Arc::new(Growing("search for jev in the browser please", Mutex::new(0))),
        Some(fake_decider(
            json!({"addressed_to_agent": 0.95, "intent_complete": 0.9}),
        )),
    );
    pipe.partial_every_s = 0.3;
    pipe.on_intent = Some(recorder(&intents));
    pipe.on_final = Some(recorder(&finals));
    // Real-time pacing: the paused clock moves 30 ms per chunk.
    let step = (RATE * 30 / 1000 * 2) as usize;
    let pcm = [silence(0.3), tone(2.5), silence(0.8)].concat();
    let parts: Vec<_> = pcm.chunks(step).map(|c| c.to_vec()).collect();
    let paced = stream::unfold(parts.into_iter(), |mut it| async move {
        let c = it.next()?;
        tokio::time::sleep(Duration::from_millis(30)).await;
        Some((Ok((c, RATE)), it))
    });
    pipe.monotonic = Arc::new(clock_now);
    let events = pipe.run(Box::pin(paced)).await.unwrap();
    let intent: Vec<_> = events.iter().filter(|e| e.kind == "intent").collect();
    let fin: Vec<_> = events.iter().filter(|e| e.kind == "final").collect();
    assert!(!intent.is_empty() && !fin.is_empty());
    assert!(intent[0].t < fin[0].t); // started acting before the final transcript
    let (intents, finals) = (intents.lock().unwrap().clone(), finals.lock().unwrap().clone());
    assert_ne!(intents[0], finals[0]); // the intent came from a partial
    assert_eq!(finals, ["search for jev in the browser please"]);
}

/// The paused tokio clock as seconds (Python's time.monotonic under real-time pacing).
fn clock_now() -> f64 {
    static T0: std::sync::OnceLock<tokio::time::Instant> = std::sync::OnceLock::new();
    let t0 = *T0.get_or_init(tokio::time::Instant::now);
    (tokio::time::Instant::now() - t0).as_secs_f64()
}

#[tokio::test(start_paused = true)]
async fn test_voice_pipeline_ignores_background_talk() {
    let intents = Arc::default();
    let mut pipe = VoicePipeline::new(
        Arc::new(Growing("yeah see you tomorrow", Mutex::new(0))),
        Some(fake_decider(json!({"addressed_to_agent": 0.1}))),
    );
    pipe.on_intent = Some(recorder(&intents));
    let events = pipe.run(chunks([tone(0.8), silence(0.8)].concat(), 30)).await.unwrap();
    assert!(intents.lock().unwrap().is_empty());
    assert_eq!(events.last().unwrap().kind, "ignored");
}

struct Broken;

impl Decider for Broken {
    fn name(&self) -> &str {
        "broken"
    }
    fn decide<'a>(
        &'a self,
        _q: &'a [Question],
        _t: &'a str,
        _i: &'a [Frame],
        _s: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        Box::pin(async {
            Err(DecideError::Other {
                type_name: "RuntimeError".into(),
                message: "offline".into(),
            })
        })
    }
}

#[tokio::test(start_paused = true)]
async fn test_voice_pipeline_ignores_speech_when_the_decider_fails() {
    let (intents, finals) = (Arc::default(), Arc::default());
    let mut pipe = VoicePipeline::new(
        Arc::new(Growing("delete the folder", Mutex::new(0))),
        Some(Arc::new(Broken)),
    );
    pipe.on_intent = Some(recorder(&intents));
    pipe.on_final = Some(recorder(&finals));
    let events = pipe.run(chunks([tone(0.8), silence(0.8)].concat(), 30)).await.unwrap();
    assert!(intents.lock().unwrap().is_empty() && finals.lock().unwrap().is_empty());
    assert_eq!(events.last().unwrap().kind, "ignored");
    // No decider configured still means every utterance is for the agent.
    let finals = Arc::default();
    let mut pipe = VoicePipeline::new(Arc::new(Growing("open mail", Mutex::new(0))), None);
    pipe.on_final = Some(recorder(&finals));
    pipe.run(chunks([tone(0.8), silence(0.8)].concat(), 30)).await.unwrap();
    assert_eq!(*finals.lock().unwrap(), ["open mail"]);
}

/// test_stale_voice.py's DelayedPartial: the first call waits until resumed (and notes being cancelled).
struct DelayedPartial {
    started: Notify,
    resume: Arc<(Mutex<bool>, Notify)>,
    cancelled: Arc<Mutex<bool>>,
    calls: Mutex<usize>,
}

struct OnDrop(Arc<Mutex<bool>>, bool);

impl Drop for OnDrop {
    fn drop(&mut self) {
        if self.1 {
            *self.0.lock().unwrap() = true;
        }
    }
}

impl STT for DelayedPartial {
    fn name(&self) -> String {
        "fixture".into()
    }
    fn transcribe<'a>(&'a self, _pcm: &'a [u8], _rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            let n = {
                let mut c = self.calls.lock().unwrap();
                *c += 1;
                *c
            };
            if n != 1 {
                return Ok("the final verified transcript".into());
            }
            self.started.notify_one();
            let mut guard = OnDrop(self.cancelled.clone(), true);
            loop {
                let w = self.resume.1.notified();
                if *self.resume.0.lock().unwrap() {
                    break;
                }
                w.await;
            }
            guard.1 = false;
            Ok("an outdated partial transcript".into())
        })
    }
}

fn delayed() -> Arc<DelayedPartial> {
    Arc::new(DelayedPartial {
        started: Notify::new(),
        resume: Arc::new((Mutex::new(false), Notify::new())),
        cancelled: Arc::default(),
        calls: Mutex::new(0),
    })
}

fn speech90() -> Vec<u8> {
    b"\x40\x1f".repeat((RATE * 90 / 1000) as usize)
}

#[tokio::test]
async fn test_late_partial_cannot_emit_an_intent_after_final() {
    let stt = delayed();
    let (intents, finals) = (Arc::default(), Arc::default());
    let mut pipe = VoicePipeline::new(stt.clone(), None);
    pipe.partial_every_s = 0.0;
    pipe.on_intent = Some(recorder(&intents));
    pipe.on_final = Some(recorder(&finals));
    let s = stt.clone();
    let source = stream::unfold(0, move |i| {
        let s = s.clone();
        async move {
            match i {
                0 | 1 => Some((Ok((speech90(), RATE)), i + 1)),
                2 => {
                    s.started.notified().await;
                    Some((Ok((vec![0; RATE as usize], RATE)), 3))
                }
                _ => {
                    *s.resume.0.lock().unwrap() = true;
                    s.resume.1.notify_waiters();
                    None
                }
            }
        }
    });
    let events = tokio::time::timeout(Duration::from_secs(3), pipe.run(Box::pin(source)))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(*finals.lock().unwrap(), ["the final verified transcript"]);
    assert_eq!(*intents.lock().unwrap(), ["the final verified transcript"]);
    assert_eq!(events.iter().map(|e| e.kind.as_str()).collect::<Vec<_>>(), ["final"]);
}

#[tokio::test]
async fn test_input_failure_cancels_pending_partial() {
    let stt = delayed();
    let mut pipe = VoicePipeline::new(stt.clone(), None);
    pipe.partial_every_s = 0.0;
    let s = stt.clone();
    let source = stream::unfold(0, move |i| {
        let s = s.clone();
        async move {
            match i {
                0 | 1 => Some((Ok((speech90(), RATE)), i + 1)),
                2 => {
                    s.started.notified().await;
                    Some((
                        Err(Box::new(OsError("synthetic input failure".into())) as SourceError),
                        3,
                    ))
                }
                _ => None,
            }
        }
    });
    let err = tokio::time::timeout(Duration::from_secs(3), pipe.run(Box::pin(source)))
        .await
        .unwrap()
        .unwrap_err();
    assert_eq!(err.to_string(), "synthetic input failure");
    assert!(*stt.cancelled.lock().unwrap());
}

#[tokio::test]
async fn test_running_intent_callback_can_receive_final_before_finishing() {
    let stt = delayed();
    *stt.resume.0.lock().unwrap() = true;
    let intent_started = Arc::new(Notify::new());
    let final_seen = Arc::new((Mutex::new(false), Notify::new()));
    let intent_done = Arc::new(Mutex::new(false));
    let mut pipe = VoicePipeline::new(stt.clone(), None);
    pipe.partial_every_s = 0.0;
    pipe.min_words_for_intent = 1;
    {
        let (is, fs, done) = (intent_started.clone(), final_seen.clone(), intent_done.clone());
        pipe.on_intent = Some(Arc::new(move |_t| {
            let (is, fs, done) = (is.clone(), fs.clone(), done.clone());
            Box::pin(async move {
                is.notify_one();
                loop {
                    let w = fs.1.notified();
                    if *fs.0.lock().unwrap() {
                        break;
                    }
                    w.await;
                }
                *done.lock().unwrap() = true;
            })
        }));
        let fs = final_seen.clone();
        pipe.on_final = Some(callback(move |_| {
            *fs.0.lock().unwrap() = true;
            fs.1.notify_waiters();
        }));
    }
    let is = intent_started.clone();
    let source = stream::unfold(0, move |i| {
        let is = is.clone();
        async move {
            match i {
                0 | 1 => Some((Ok((speech90(), RATE)), i + 1)),
                2 => {
                    is.notified().await;
                    Some((Ok((vec![0; RATE as usize], RATE)), 3))
                }
                _ => None,
            }
        }
    });
    tokio::time::timeout(Duration::from_secs(3), pipe.run(Box::pin(source)))
        .await
        .unwrap()
        .unwrap();
    assert!(*intent_done.lock().unwrap());
}
