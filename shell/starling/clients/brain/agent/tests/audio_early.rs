//! src/audio/early.rs and stt.rs held to tests/fixtures/audio_early.json (recorded from the Python's audio/early.py
//! by docs/starling-port/recorders/audio_early.py), plus the Python's own tests (test_early_stt.py's unit tests; the
//! session ones need the session port, and the voice-pipeline one is reproduced with the VAD + early glue Murmur uses).
//!
//! The scripts run on tokio's current-thread runtime with paused time, which schedules like asyncio: a task spawned
//! in `feed()` does not run until the test awaits. "settle" is a 1 ms sleep on the paused clock, which only advances
//! once every task is waiting.

mod audio_support;

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use audio_support::{bits, build, fixture, fnv};
use starling_brain::audio::early::{EarlyTranscriber, check_mode, early_enabled};
use starling_brain::audio::stt::{STT, SttFuture, voice_stays_local};
use starling_brain::audio::utterance::{clean_transcript, heard_speech};
use starling_brain::audio::vad::EnergyVAD;
use starling_brain::config::Config;
use serde_json::{Value, json};
use tokio::sync::Notify;

#[derive(Default)]
struct Inner {
    calls: Vec<Value>,
    results: HashMap<usize, (Option<String>, bool)>,
    gates: HashMap<usize, Arc<Notify>>,
}

/// The recorder's `ScriptSTT`.
struct ScriptStt {
    gated: bool,
    text: Option<String>,
    words: Option<String>,
    fail: HashSet<usize>,
    inner: Mutex<Inner>,
}

impl ScriptStt {
    fn new(cfg: &Value) -> ScriptStt {
        ScriptStt {
            gated: cfg["mode"] == "gated",
            text: cfg["text"].as_str().map(String::from),
            words: cfg["words"].as_str().map(String::from),
            fail: cfg["fail"]
                .as_array()
                .map(|a| a.iter().map(|v| v.as_u64().unwrap() as usize).collect())
                .unwrap_or_default(),
            inner: Mutex::default(),
        }
    }

    fn text_for(&self, pcm: &[u8], rate: i64) -> String {
        match &self.words {
            Some(w) => {
                let words: Vec<&str> = w.split_whitespace().collect();
                let n = ((pcm.len() as f64 / 2.0 / rate as f64 * 3.0) as i64)
                    .clamp(i64::MIN, words.len() as i64)
                    .max(1);
                words[..n as usize].join(" ")
            }
            None => self.text.clone().unwrap(),
        }
    }

    fn gate(inner: &mut Inner, i: usize) -> Arc<Notify> {
        inner.gates.entry(i).or_insert_with(|| Arc::new(Notify::new())).clone()
    }

    fn release(&self, i: usize, text: Option<String>, fail: bool) {
        let mut inner = self.inner.lock().unwrap();
        inner.results.insert(i, (text, fail));
        Self::gate(&mut inner, i).notify_one();
    }

    fn ncalls(&self) -> usize {
        self.inner.lock().unwrap().calls.len()
    }
}

impl STT for ScriptStt {
    fn name(&self) -> String {
        "fake:script".into()
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            let (i, gate) = {
                let mut inner = self.inner.lock().unwrap();
                let i = inner.calls.len();
                inner.calls.push(json!([pcm.len(), fnv(pcm), rate]));
                (i, Self::gate(&mut inner, i))
            };
            if !self.gated {
                tokio::task::yield_now().await;
                if self.fail.contains(&i) {
                    return Err("STT HTTP 500".into());
                }
                return Ok(self.text_for(pcm, rate));
            }
            gate.notified().await;
            let (text, fail) = self.inner.lock().unwrap().results[&i].clone();
            if fail {
                return Err("STT HTTP 500".into());
            }
            Ok(text.unwrap_or_else(|| self.text_for(pcm, rate)))
        })
    }
}

async fn settle() {
    tokio::time::sleep(Duration::from_millis(1)).await;
}

fn row(e: &EarlyTranscriber, stt: &ScriptStt) -> Value {
    json!([
        e.heard,
        e.silent,
        e.snap_len,
        e.valid,
        e.task_state(),
        e.rest.len(),
        bits(e.noise_db),
        e.stats.started,
        e.stats.used,
        e.stats.discarded,
        bits(e.stats.wait_ms),
        stt.ncalls()
    ])
}

fn with_result(row: Value, r: Option<String>) -> Value {
    let mut v = row.as_array().unwrap().clone();
    v.push(json!(r));
    Value::Array(v)
}

fn set_params(e: &mut EarlyTranscriber, p: &Value) {
    for (k, x) in p.as_object().unwrap() {
        match k.as_str() {
            "pause_ms" => e.pause_ms = x.as_i64().unwrap(),
            "noise_db" => e.noise_db = x.as_f64().unwrap(),
            "after_margin_db" => e.after_margin_db = x.as_f64().unwrap(),
            "after_min_db" => e.after_min_db = x.as_f64().unwrap(),
            "margin_db" => e.margin_db = x.as_f64().unwrap(),
            "min_db" => e.min_db = x.as_f64().unwrap(),
            _ => panic!("unknown param {k}"),
        }
    }
}

fn opt_text(v: &Value) -> Option<String> {
    v.as_str().map(String::from)
}

/// Plays one recorded script; every row must match.
async fn play(sc: &Value, signals: &Value) {
    let name = sc["name"].as_str().unwrap();
    let stt = Arc::new(ScriptStt::new(&sc["stt"]));
    let clock = Arc::new(Mutex::new(0.0f64));
    let mut e = EarlyTranscriber::new(stt.clone(), sc["rate"].as_i64().unwrap());
    set_params(&mut e, &sc["params"]);
    let c = clock.clone();
    e.perf_counter = Arc::new(move || *c.lock().unwrap());
    let pcm = build(&sc["stream"], signals);
    let trace = sc["trace"].as_array().unwrap();
    let mut audio: Vec<u8> = Vec::new();
    let (mut pos, mut n_row) = (0usize, 0usize);
    let mut check = |got: Value| {
        assert_eq!(got, trace[n_row], "{name}: row {n_row}");
        n_row += 1;
    };
    let release_all = |text: Option<String>, fail: bool| {
        let (n, done): (usize, HashSet<usize>) = {
            let inner = stt.inner.lock().unwrap();
            (inner.calls.len(), inner.results.keys().copied().collect())
        };
        for i in 0..n {
            if !done.contains(&i) {
                stt.release(i, text.clone(), fail);
            }
        }
    };
    let mut ops = sc["ops"].as_array().unwrap().iter();
    while let Some(op) = ops.next() {
        match op[0].as_str().unwrap() {
            "feed" => {
                let (n, piece) = (op[1].as_u64().unwrap() as usize, op[2].as_u64().unwrap() as usize);
                let (each, by_fn) = (op[3].as_i64().unwrap() != 0, op[4] == "fn");
                let mut i = 0;
                while i < n {
                    let chunk = &pcm[pos + i..pos + n.min(i + piece)];
                    audio.extend_from_slice(chunk);
                    if by_fn {
                        e.feed_with(chunk, || audio.clone());
                    } else {
                        e.feed(chunk, &audio);
                    }
                    if each {
                        settle().await;
                    }
                    check(row(&e, &stt));
                    i += piece;
                }
                pos += n;
                continue;
            }
            "settle" => settle().await,
            "release" => stt.release(
                op[1].as_u64().unwrap() as usize,
                opt_text(&op[2]),
                op[3].as_bool().unwrap(),
            ),
            "release_all" => release_all(opt_text(&op[1]), op[2].as_bool().unwrap()),
            "advance" => *clock.lock().unwrap() += op[1].as_f64().unwrap() / 1000.0,
            "take" => {
                let r = e.take().await;
                check(with_result(row(&e, &stt), r));
                continue;
            }
            "cancel" => e.cancel(),
            "take_start" => {
                // take() runs as its own task in the Python; here its future is polled while the ops up to
                // take_join run (they only touch the STT and the clock).
                let mut result: Option<Option<String>> = None;
                let mut fut: Pin<Box<dyn Future<Output = Option<String>> + '_>> = Box::pin(e.take());
                let pump = async |fut: &mut Pin<Box<dyn Future<Output = Option<String>> + '_>>,
                                  result: &mut Option<Option<String>>| loop {
                    tokio::select! {
                        biased;
                        r = fut.as_mut(), if result.is_none() => *result = Some(r),
                        _ = tokio::time::sleep(Duration::from_millis(1)) => break,
                    }
                };
                pump(&mut fut, &mut result).await;
                check(json!(["pending", stt.ncalls()]));
                for op in ops.by_ref() {
                    match op[0].as_str().unwrap() {
                        "settle" => pump(&mut fut, &mut result).await,
                        "release" => stt.release(
                            op[1].as_u64().unwrap() as usize,
                            opt_text(&op[2]),
                            op[3].as_bool().unwrap(),
                        ),
                        "release_all" => release_all(opt_text(&op[1]), op[2].as_bool().unwrap()),
                        "advance" => *clock.lock().unwrap() += op[1].as_f64().unwrap() / 1000.0,
                        "take_join" => break,
                        other => panic!("{name}: {other} while take() is pending"),
                    }
                    check(json!(["pending", stt.ncalls()]));
                }
                let r = match result {
                    Some(r) => r,
                    None => fut.as_mut().await,
                };
                drop(fut);
                check(with_result(row(&e, &stt), r));
                continue;
            }
            other => panic!("{name}: unknown op {other}"),
        }
        check(row(&e, &stt));
    }
    assert_eq!(n_row, trace.len(), "{name}");
    e.cancel();
    settle().await;
    assert_eq!(
        Value::Array(stt.inner.lock().unwrap().calls.clone()),
        sc["calls"],
        "{name}: STT calls"
    );
}

#[tokio::test(start_paused = true)]
async fn recorded_scripts_match() {
    let f = fixture("audio_early");
    let scripts = f["scripts"].as_array().unwrap();
    assert!(scripts.len() >= 100);
    for sc in scripts {
        play(sc, &f["signals"]).await;
    }
}

#[test]
fn no_runtime_means_no_early_run() {
    let f = fixture("audio_early");
    let nl = &f["no_loop"];
    let mut e = EarlyTranscriber::new(
        Arc::new(ScriptStt::new(&json!({"mode": "instant", "text": "x"}))),
        24000,
    );
    let pcm = build(&nl["stream"], &Value::Null);
    let mut audio = vec![];
    for c in pcm.chunks(960) {
        audio.extend_from_slice(c);
        e.feed(c, &audio);
    }
    assert_eq!(
        json!([e.stats.started, e.valid, e.snap_len, e.heard, e.silent]),
        json!([nl["started"], nl["valid"], nl["snap_len"], nl["heard"], nl["silent"]])
    );
}

#[test]
fn settings_match_python() {
    let f = fixture("audio_early");
    for m in f["modes"].as_array().unwrap() {
        let got = check_mode(m[0].as_str());
        assert_eq!(
            json!([got.as_ref().ok(), got.as_ref().err()]),
            json!([m[1], m[2]]),
            "{}",
            m[0]
        );
    }
    for m in f["voice_stays_local"].as_array().unwrap() {
        let cfg = Config {
            stt: m[0].as_str().unwrap().into(),
            ..Config::default()
        };
        assert_eq!(voice_stays_local(&cfg), m[1].as_bool().unwrap(), "{}", m[0]);
    }
    for m in f["early_enabled"].as_array().unwrap() {
        let cfg = Config {
            stt: m[0].as_str().unwrap().into(),
            stt_early: m[1].as_str().unwrap().into(),
            ..Config::default()
        };
        let got = early_enabled(&cfg);
        assert_eq!(
            json!([got.as_ref().ok(), got.as_ref().err()]),
            json!([m[2], m[3]]),
            "{} {}",
            m[0],
            m[1]
        );
    }
    let d = &f["defaults"];
    let e = EarlyTranscriber::new(
        Arc::new(ScriptStt::new(&json!({"mode": "instant", "text": "x"}))),
        16000,
    );
    assert_eq!(
        json!([e.pause_ms, e.after_min_db]),
        json!([d["pause_ms"], d["after_min_db"]])
    );
}

// ---- test_early_stt.py

const RATE: i64 = 24000;

fn voiced(ms: i64) -> Vec<u8> {
    b"\x00\x10\x00\xf0".repeat((RATE * ms / 1000 / 2) as usize)
}

fn quiet(ms: i64) -> Vec<u8> {
    vec![0; 2 * (RATE * ms / 1000) as usize]
}

fn tone(ms: i64, dbfs: f64, hz: f64) -> Vec<u8> {
    let amp = 32768.0 * 10f64.powf(dbfs / 20.0) * 2f64.sqrt();
    (0..RATE * ms / 1000)
        .flat_map(|i| ((amp * (2.0 * std::f64::consts::PI * hz * i as f64 / RATE as f64).sin()) as i16).to_le_bytes())
        .collect()
}

/// `CountingSTT`.
struct CountingStt {
    text: String,
    delay: Duration,
    fail: bool,
    calls: Mutex<Vec<usize>>,
}

impl CountingStt {
    fn new() -> Arc<CountingStt> {
        Arc::new(CountingStt {
            text: "search for jev".into(),
            delay: Duration::ZERO,
            fail: false,
            calls: Mutex::default(),
        })
    }
}

impl STT for CountingStt {
    fn name(&self) -> String {
        "fake:counting".into()
    }

    fn transcribe<'a>(&'a self, pcm: &'a [u8], _rate: i64) -> SttFuture<'a> {
        Box::pin(async move {
            self.calls.lock().unwrap().push(pcm.len());
            tokio::time::sleep(self.delay).await;
            if self.fail {
                return Err("STT HTTP 500".into());
            }
            Ok(self.text.clone())
        })
    }
}

/// `feed_all`: 20 ms pieces, the way a microphone delivers them.
fn feed_all(early: &mut EarlyTranscriber, chunks: &[Vec<u8>]) -> Vec<u8> {
    let mut audio = vec![];
    for c in chunks {
        for piece in c.chunks((RATE * 2 / 50) as usize) {
            audio.extend_from_slice(piece);
            early.feed(piece, &audio);
        }
    }
    audio
}

#[tokio::test(start_paused = true)]
async fn test_pause_then_release_uses_the_early_transcript() {
    let stt = CountingStt::new();
    let mut early = EarlyTranscriber::new(stt.clone(), RATE);
    let speech = voiced(600);
    feed_all(&mut early, &[speech.clone(), quiet(400)]);
    assert_eq!(early.stats.started, 1);
    assert_eq!(early.take().await.as_deref(), Some("search for jev"));
    let calls = stt.calls.lock().unwrap().clone();
    assert_eq!(calls.len(), 1);
    assert!(speech.len() < calls[0] && calls[0] < speech.len() + quiet(400).len());
    assert_eq!(early.stats.used, 1);
}

#[tokio::test(start_paused = true)]
async fn test_speaking_again_after_the_pause_discards_the_early_transcript() {
    let mut early = EarlyTranscriber::new(CountingStt::new(), RATE);
    feed_all(&mut early, &[voiced(600), quiet(300), voiced(400)]);
    assert!(early.stats.started == 1 && early.stats.discarded == 1);
    assert_eq!(early.take().await, None);
}

#[tokio::test(start_paused = true)]
async fn test_a_soft_last_word_over_a_fan_drops_the_early_transcript() {
    let mut early = EarlyTranscriber::new(CountingStt::new(), RATE);
    let fan = |ms| tone(ms, -48.0, 120.0);
    let audio = feed_all(
        &mut early,
        &[
            fan(1000),
            tone(800, -30.0, 200.0),
            fan(500),
            tone(600, -40.0, 200.0),
            fan(400),
        ],
    );
    assert_eq!(audio.len(), 158_400);
    assert!(early.stats.started >= 1 && early.stats.discarded >= 1);
    assert_eq!(early.take().await, None);
}

#[tokio::test(start_paused = true)]
async fn test_the_fan_alone_after_the_pause_keeps_the_early_transcript() {
    let stt = CountingStt::new();
    let mut early = EarlyTranscriber::new(stt.clone(), RATE);
    let fan = |ms| tone(ms, -48.0, 120.0);
    feed_all(&mut early, &[fan(1000), tone(800, -30.0, 200.0), fan(900)]);
    assert_eq!(early.take().await.as_deref(), Some("search for jev"));
    assert_eq!(stt.calls.lock().unwrap().len(), 1);
}

#[tokio::test(start_paused = true)]
async fn test_a_soft_last_word_in_a_quiet_room_drops_the_early_transcript() {
    let mut early = EarlyTranscriber::new(CountingStt::new(), RATE);
    feed_all(
        &mut early,
        &[
            quiet(300),
            tone(800, -30.0, 200.0),
            quiet(400),
            tone(500, -50.0, 200.0),
            quiet(300),
        ],
    );
    assert_eq!(early.take().await, None);
}

#[tokio::test(start_paused = true)]
async fn test_a_second_pause_starts_a_new_early_run() {
    let mut early = EarlyTranscriber::new(CountingStt::new(), RATE);
    feed_all(&mut early, &[voiced(500), quiet(300)]);
    tokio::time::sleep(Duration::from_millis(10)).await; // the first run finishes
    feed_all(&mut early, &[voiced(400), quiet(300)]);
    assert_eq!(early.stats.started, 2);
    assert_eq!(early.take().await.as_deref(), Some("search for jev"));
}

#[tokio::test(start_paused = true)]
async fn test_silence_alone_never_starts_a_transcription() {
    let stt = CountingStt::new();
    let mut early = EarlyTranscriber::new(stt.clone(), RATE);
    feed_all(&mut early, &[quiet(2000)]);
    assert_eq!(early.take().await, None);
    assert!(stt.calls.lock().unwrap().is_empty());
}

#[tokio::test(start_paused = true)]
async fn test_a_failed_early_run_falls_back_to_the_full_transcription() {
    let stt = Arc::new(CountingStt {
        fail: true,
        ..Arc::try_unwrap(CountingStt::new()).ok().unwrap()
    });
    let mut early = EarlyTranscriber::new(stt, RATE);
    feed_all(&mut early, &[voiced(500), quiet(300)]);
    assert_eq!(early.take().await, None);
}

#[test]
fn test_no_event_loop_means_no_early_run() {
    let mut early = EarlyTranscriber::new(CountingStt::new(), RATE);
    feed_all(&mut early, &[voiced(500), quiet(300)]);
    assert_eq!(early.stats.started, 0);
}

#[test]
fn test_auto_is_on_only_when_speech_stays_on_this_computer() {
    for (stt, mode, expected) in [
        ("openai:gpt-4o-mini-transcribe", "auto", false),
        ("whisper-local", "auto", true),
        ("whisper:small", "auto", true),
        ("openai:gpt-4o-mini-transcribe", "on", true),
        ("whisper-local", "off", false),
    ] {
        let cfg = Config {
            stt: stt.into(),
            stt_early: mode.into(),
            ..Config::default()
        };
        assert_eq!(early_enabled(&cfg), Ok(expected), "{stt} {mode}");
    }
}

#[test]
fn test_an_unknown_setting_is_an_error() {
    assert!(
        early_enabled(&Config {
            stt_early: "sometimes".into(),
            ..Config::default()
        })
        .is_err()
    );
}

#[test]
fn test_whisper_local_and_local_models_keep_voice_local() {
    // test_voice_local.py: voice_stays_local(cfg) and not voice_stays_local(Config()).
    assert!(voice_stays_local(&Config {
        stt: "whisper-local".into(),
        ..Config::default()
    }));
    assert!(!voice_stays_local(&Config::default()));
    for spec in ["parakeet:v3", "canary:180m-flash", "whisper:small", "whisper:turbo"] {
        assert!(
            voice_stays_local(&Config {
                stt: spec.into(),
                ..Config::default()
            }),
            "{spec}"
        );
    }
}

/// test_voice_pipeline_transcribes_the_final_during_the_hangover, with voice.py's VAD + early glue written out:
/// the early run starts in the pause before the VAD's 500 ms hangover closes the utterance, and the final transcript
/// is that run's (one STT call).
#[tokio::test(start_paused = true)]
async fn test_voice_pipeline_transcribes_the_final_during_the_hangover() {
    let stt = CountingStt::new();
    let rate = 16000;
    let mut vad: Option<EnergyVAD> = None;
    let mut early: Option<EarlyTranscriber> = None;
    let mut finals = vec![];
    let v = b"\x00\x10\x00\xf0".repeat((rate * 700 / 1000 / 2) as usize);
    let stream = [vec![0; 2 * 3200], v, vec![0; 2 * 14400]].concat();
    for pcm in stream.chunks(640) {
        let vad = vad.get_or_insert_with(|| EnergyVAD::new(rate));
        let mut fed = false;
        for ev in vad.feed_speech(pcm, true) {
            match ev.kind.as_str() {
                "start" => {
                    let mut e = EarlyTranscriber::new(stt.clone(), rate);
                    e.noise_db = vad.noise_db;
                    early = Some(e);
                    fed = true;
                }
                "speech" | "end" => {
                    if let Some(e) = early.as_mut()
                        && !fed
                    {
                        e.feed(pcm, &ev.pcm);
                        fed = true;
                    }
                    if ev.kind == "end" {
                        let text = match early.take() {
                            Some(mut e) => e.take().await,
                            None => None,
                        };
                        let text = match text {
                            Some(t) => t,
                            None if heard_speech(&ev.pcm, rate) => stt.transcribe(&ev.pcm, rate).await.unwrap(),
                            None => String::new(),
                        };
                        finals.push(clean_transcript(&text));
                    }
                }
                _ => {}
            }
        }
        if let Some(e) = early.as_mut()
            && !fed
        {
            e.feed_with(pcm, || vad.utterance());
        }
        tokio::task::yield_now().await;
    }
    assert_eq!(finals, ["search for jev"]);
    assert_eq!(stt.calls.lock().unwrap().len(), 1);
}
