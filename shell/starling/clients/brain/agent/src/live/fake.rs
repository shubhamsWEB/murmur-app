//! Port of src/starling/live/fake.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Scripted live backend for tests and offline benches (no network).
//!
//! It behaves like a realtime model from the outside: it listens to the audio it is sent (energy VAD), and when an
//! utterance ends (`silence_ms` of quiet after speech) it waits `think_s` and calls the next scripted tool. Everything
//! around it is real: audio path, frame pacing, tools, AX resolver, safety gate, client execution. Use it to measure
//! Starling's own overhead; model latency must come from a real backend.
//!
//! Spec: `fake:fixture` (the FixtureApp request: search for Jev, then open the second result) or `fake:<anything>`
//! with a script passed in code.

use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::agent::voiced;
use super::base::{BoxFut, Frame, LiveBackend, LiveEvent, LiveEvents, PyErr, ToolSpec, Usage};
use crate::providers::base::{Co, generator};

/// One scripted reply: the tool calls the model makes after an utterance.
pub type ScriptTurn = Vec<(String, Value)>;

/// FIXTURE_SCRIPT
pub fn fixture_script() -> Vec<ScriptTurn> {
    vec![
        vec![(
            "act".into(),
            json!({"lines": ["click @\"search field\"", "type \"Jev\"", "press enter"]}),
        )],
        vec![
            ("act".into(), json!({"lines": ["click @\"second result\""]})),
            ("check".into(), json!({"question": "Is the second result opened?"})),
        ],
    ]
}

/// What the fake has seen.
#[derive(Debug, Default)]
pub struct FakeState {
    pub frames_sent: i64,
    pub reconnects: i64,
    /// (tool name, result) for every tool result sent back.
    pub results: Vec<(String, Value)>,
    pub system: String,
    pub tools: Vec<String>,
    pub max_fps: f64,
    speaking: bool,
    quiet_s: f64,
    utterance: usize,
    calls: i64,
}

pub struct FakeLiveBackend {
    pub model: String,
    pub name: String,
    pub script: Vec<ScriptTurn>,
    pub silence_s: f64,
    pub think_s: f64,
    tx: mpsc::UnboundedSender<LiveEvent>,
    rx: Arc<tokio::sync::Mutex<mpsc::UnboundedReceiver<LiveEvent>>>,
    state: Arc<Mutex<FakeState>>,
}

impl FakeLiveBackend {
    pub const AUDIO_RATE: i64 = 24_000;

    /// `FakeLiveBackend(model="fixture", script=None, silence_ms=300, think_s=0.0)`
    pub fn new(model: &str, script: Option<Vec<ScriptTurn>>, silence_ms: i64, think_s: f64) -> FakeLiveBackend {
        let model = if model.is_empty() { "fixture" } else { model }.to_string();
        let (tx, rx) = mpsc::unbounded_channel();
        FakeLiveBackend {
            name: format!("fake:{model}"),
            model,
            script: script.unwrap_or_else(fixture_script),
            silence_s: silence_ms as f64 / 1000.0,
            think_s,
            tx,
            rx: Arc::new(tokio::sync::Mutex::new(rx)),
            state: Arc::new(Mutex::new(FakeState {
                max_fps: 1.0,
                ..FakeState::default()
            })),
        }
    }

    pub fn state(&self) -> MutexGuard<'_, FakeState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// `await backend.q.put(ev)`
    pub fn put(&self, ev: LiveEvent) {
        let _ = self.tx.send(ev);
    }

    /// `backend.q.get_nowait()` until empty: what is queued and not yet read by `events()`.
    pub fn drain(&self) -> Vec<LiveEvent> {
        let mut out = Vec::new();
        if let Ok(mut rx) = self.rx.try_lock() {
            while let Ok(ev) = rx.try_recv() {
                out.push(ev);
            }
        }
        out
    }

    pub fn results(&self) -> Vec<(String, Value)> {
        self.state().results.clone()
    }

    pub fn set_max_fps(&self, fps: f64) {
        self.state().max_fps = fps;
    }

    fn respond(&self, calls: ScriptTurn) {
        let (tx, state, think) = (self.tx.clone(), self.state.clone(), self.think_s);
        tokio::spawn(async move {
            if think > 0.0 {
                tokio::time::sleep(Duration::from_secs_f64(think)).await;
            }
            for (name, args) in calls {
                let n = {
                    let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                    st.calls += 1;
                    st.calls
                };
                let _ = tx.send(LiveEvent::new("tool_call").with_call(format!("call_{n}"), name, args));
            }
            let _ = tx.send(LiveEvent::new("turn_complete"));
        });
    }
}

impl LiveBackend for FakeLiveBackend {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn model(&self) -> String {
        self.model.clone()
    }

    fn max_fps(&self) -> f64 {
        self.state().max_fps
    }

    fn audio_rate(&self) -> i64 {
        Self::AUDIO_RATE
    }

    fn prefers_crops(&self) -> bool {
        false
    }

    fn frames_sent(&self) -> i64 {
        self.state().frames_sent
    }

    fn reconnects(&self) -> i64 {
        self.state().reconnects
    }

    fn connect<'a>(&'a self, system: &'a str, tools: &'a [ToolSpec]) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(async move {
            let mut st = self.state();
            st.system = system.to_string();
            st.tools = tools.iter().map(|t| t.name.clone()).collect();
            Ok(())
        })
    }

    fn send_audio<'a>(&'a self, pcm: &'a [u8], rate: i64) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(async move {
            let dur = pcm.len() as f64 / 2.0 / rate as f64;
            let mut respond = None;
            {
                let mut st = self.state();
                if voiced(pcm, 0.01) {
                    if !st.speaking {
                        st.speaking = true;
                        self.put(LiveEvent::new("activity").with_active(true));
                    }
                    st.quiet_s = 0.0;
                    return Ok(());
                }
                if !st.speaking {
                    return Ok(());
                }
                st.quiet_s += dur;
                if st.quiet_s >= self.silence_s {
                    st.speaking = false;
                    self.put(LiveEvent::new("activity").with_active(false));
                    self.put(
                        LiveEvent::new("transcript_in")
                            .with_text(format!("(utterance {})", st.utterance + 1))
                            .with_final(true),
                    );
                    if st.utterance < self.script.len() {
                        respond = Some(self.script[st.utterance].clone());
                    }
                    st.utterance += 1;
                }
            }
            if let Some(calls) = respond {
                self.respond(calls);
            }
            Ok(())
        })
    }

    fn send_frame<'a>(&'a self, _frame: &'a Frame, _note: &'a str) -> BoxFut<'a, Result<bool, PyErr>> {
        Box::pin(async move {
            self.state().frames_sent += 1;
            Ok(true)
        })
    }

    fn send_text<'a>(&'a self, _text: &'a str) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(async move {
            self.put(LiveEvent::new("transcript_out").with_text("ok"));
            self.put(LiveEvent::new("turn_complete"));
            Ok(())
        })
    }

    fn send_tool_result<'a>(
        &'a self,
        _call_id: &'a str,
        name: &'a str,
        result: &'a Value,
    ) -> BoxFut<'a, Result<(), PyErr>> {
        Box::pin(async move {
            self.state().results.push((name.to_string(), result.clone()));
            self.put(LiveEvent::new("usage").with_usage(Usage::default()));
            Ok(())
        })
    }

    fn events(self: Arc<Self>) -> LiveEvents {
        let rx = self.rx.clone();
        Box::pin(generator(move |co: Co<Result<LiveEvent, PyErr>>| async move {
            loop {
                let ev = rx.lock().await.recv().await;
                let Some(ev) = ev else {
                    return;
                };
                let closed = ev.kind == "closed";
                co.yield_(Ok(ev)).await;
                if closed {
                    return;
                }
            }
        }))
    }

    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async move {
            self.put(LiveEvent::new("closed"));
            Ok(())
        })
    }
}

/// `create(model, config, silence_ms=300)`
pub fn create(model: &str, silence_ms: i64) -> FakeLiveBackend {
    FakeLiveBackend::new(model, None, silence_ms, 0.0)
}
