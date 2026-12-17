//! Shared test setup for the planner loop (Starling's tests/test_brain.py `make`, MIT): a brain on the fakes, with
//! everything a test looks at afterwards.
#![allow(dead_code)]

use std::sync::{Arc, Mutex};

use starling_brain::act::events::OSEvent;
use starling_brain::act::executor::{DryRunBackend, ExecResult, Executor};
use starling_brain::brain::r#loop::{
    BoxFuture, Brain, BrainConfig, BrainError, BrainParts, CommandSink, LocalSink, Printer,
};
use starling_brain::capture::ring::FrameRing;
use starling_brain::clock::SessionClock;
use starling_brain::commands::Command;
use starling_brain::decide::base::{Answer, DecideError, DecideFuture, Decider, Question};
use starling_brain::providers::fake::FakeProvider;
use starling_brain::safety::gate::{ConfirmFn, SafetyGate, SafetyGateOptions, Verdict};
use starling_brain::safety::killswitch::KillSwitch;
use starling_brain::telemetry::{Telemetry, read_run};
use starling_brain::types::{DisplayGeometry, Frame};
use serde_json::{Map, Value, json};

pub fn display() -> DisplayGeometry {
    DisplayGeometry::new(1, 0.0, 0.0, 1512.0, 982.0).with_scale(2.0)
}

#[derive(Debug, Clone, PartialEq)]
pub struct DecideCall {
    pub questions: Vec<String>,
    pub text: String,
    pub images: usize,
}

/// decide/fake.py's FakeDecider, plus the deciders the Python tests subclass it into (`mode`).
pub struct ScenarioDecider {
    pub answers: Mutex<Map<String, Value>>,
    pub mode: Option<String>,
    pub delay_s: f64,
    pub calls: Mutex<Vec<DecideCall>>,
    /// Called on every risk question (the takeover-while-deciding test).
    pub on_risk: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

impl ScenarioDecider {
    pub fn new(answers: Value, mode: Option<&str>) -> Arc<ScenarioDecider> {
        Arc::new(ScenarioDecider {
            answers: Mutex::new(answers.as_object().cloned().unwrap_or_default()),
            mode: mode.map(String::from),
            delay_s: 0.0,
            calls: Mutex::new(vec![]),
            on_risk: Mutex::new(None),
        })
    }

    pub fn calls(&self) -> Vec<DecideCall> {
        self.calls.lock().unwrap().clone()
    }
}

fn py_float(v: &Value) -> f64 {
    match v {
        Value::Bool(b) => *b as i64 as f64,
        _ => v.as_f64().unwrap_or(0.0),
    }
}

impl Decider for ScenarioDecider {
    fn name(&self) -> &str {
        "fake"
    }

    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        text: &'a str,
        images: &'a [Frame],
        _state: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        Box::pin(async move {
            let names: Vec<String> = questions.iter().map(|q| q.name.clone()).collect();
            let record = || {
                self.calls.lock().unwrap().push(DecideCall {
                    questions: names.clone(),
                    text: text.to_string(),
                    images: images.len(),
                })
            };
            match self.mode.as_deref() {
                Some("release_risky") => {
                    *self.answers.lock().unwrap() = json!({"risk": if text.contains("Proposed action: release") { 4 } else { 0 }, "step_done": 0.0}).as_object().unwrap().clone();
                }
                Some("press_risky") => {
                    *self.answers.lock().unwrap() =
                        json!({"risk": if text.contains("Proposed action: press") { 4 } else { 0 }, "step_done": 0.0})
                            .as_object()
                            .unwrap()
                            .clone();
                }
                Some("step_done_timeout") if names[0] == "step_done" => {
                    record();
                    return Err(DecideError::Other {
                        type_name: "TimeoutError".into(),
                        message: "offline test".into(),
                    });
                }
                Some("no_probability") => {
                    record();
                    return Ok(vec![answer("step_done", "predicate")]);
                }
                Some("step_done_error") if names[0] == "step_done" => {
                    record();
                    return Err(DecideError::Value {
                        type_name: "ValueError".into(),
                        message: format!("bad reply {}", "x".repeat(200)),
                    });
                }
                _ => {}
            }
            let hook = self.on_risk.lock().unwrap().clone();
            if names.iter().any(|n| n == "risk")
                && let Some(f) = hook
            {
                f();
                tokio::task::yield_now().await;
            }
            record();
            if self.delay_s > 0.0 {
                tokio::time::sleep(std::time::Duration::from_secs_f64(self.delay_s)).await;
            }
            let answers = self.answers.lock().unwrap().clone();
            Ok(questions
                .iter()
                .map(|q| {
                    let v = answers.get(&q.name).filter(|v| !v.is_null());
                    let mut a = answer(&q.name, &q.kind);
                    match q.kind.as_str() {
                        "predicate" => a.probability = Some(v.map(py_float).unwrap_or(0.5)),
                        "choice" => {
                            a.choice = v
                                .and_then(|v| v.as_str().map(String::from))
                                .or_else(|| q.options.as_ref().and_then(|o| o.first().cloned()))
                        }
                        _ => a.score = Some(v.map(py_float).unwrap_or(0.0)),
                    }
                    a
                })
                .collect())
        })
    }
}

pub fn answer(name: &str, kind: &str) -> Answer {
    Answer {
        name: name.into(),
        kind: kind.into(),
        probability: None,
        choice: None,
        probabilities: None,
        score: None,
        latency_ms: 0.0,
        backend: "fake".into(),
        confidence: None,
    }
}

/// What happens to the screen after each line runs (test_brain.py `_screen_moves_after_each_action`).
pub enum Moves {
    Never,
    Each,
    First(usize),
}

pub type AfterHook = Arc<dyn Fn(&Command) + Send + Sync>;

/// A sink that runs lines on the brain's own executor and then, as the test says, pushes a changed frame.
pub struct TestSink {
    pub inner: LocalSink,
    pub ring: Arc<FrameRing>,
    pub moves: Moves,
    pub count: Mutex<usize>,
    pub size: (i64, i64),
    pub with_display: bool,
    /// Runs after each line (a test's own hook).
    pub after: Mutex<Option<AfterHook>>,
}

impl CommandSink for TestSink {
    fn execute<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
    ) -> BoxFuture<'a, Result<ExecResult, BrainError>> {
        Box::pin(async move {
            let res = self.inner.execute(cmd, frame).await?;
            let n = {
                let mut c = self.count.lock().unwrap();
                *c += 1;
                *c
            };
            let push = match self.moves {
                Moves::Never => false,
                Moves::Each => true,
                Moves::First(k) => n <= k,
            };
            if push {
                let t = self.ring.newest().map(|f| f.t).unwrap_or(0.0);
                let mut f = Frame::new(
                    vec![0xff, 0xd8, b'm', (self.ring.seq() % 256) as u8],
                    self.size.0,
                    self.size.1,
                    t,
                );
                if self.with_display {
                    f = f.with_display(display());
                }
                self.ring.push(f, None);
            }
            let after = self.after.lock().unwrap().clone();
            if let Some(a) = after {
                a(cmd);
            }
            Ok(res)
        })
    }

    fn release_all(&self) -> Vec<OSEvent> {
        self.inner.release_all()
    }

    fn held(&self) -> starling_brain::act::events::HeldState {
        self.inner.held()
    }
}

pub struct Made {
    pub brain: Arc<Brain>,
    pub provider: Arc<FakeProvider>,
    pub posted: Arc<Mutex<Vec<OSEvent>>>,
    pub decider: Option<Arc<ScenarioDecider>>,
    pub gate: Arc<SafetyGate>,
    pub ring: Arc<FrameRing>,
    pub sink: Arc<TestSink>,
    pub killswitch: Arc<KillSwitch>,
    pub telemetry_dir: std::path::PathBuf,
    pub telemetry: Arc<Telemetry>,
    pub asked: Arc<Mutex<Vec<String>>>,
    pub prints: Arc<Mutex<Vec<String>>>,
}

pub struct Spec {
    pub scripts: Vec<String>,
    pub chunk: usize,
    pub delay_s: f64,
    pub unreliable_seed: Option<i128>,
    pub restart_after: Option<i64>,
    pub answers: Option<Value>,
    pub decider_mode: Option<String>,
    pub cfg: BrainConfig,
    pub gate_platform: Option<String>,
    pub gate_live: bool,
    pub gate_confirmations: bool,
    pub confirm: Option<bool>,
    pub executor_live: bool,
    pub moves: Moves,
    pub frame: (i64, i64),
    pub with_display: bool,
}

impl Spec {
    /// test_brain.py `make(script)`: max_turns 3, the fake decider answering risk 0 and step_done 0.9, dry run.
    pub fn new(scripts: &[&str]) -> Spec {
        Spec {
            scripts: scripts.iter().map(|s| s.to_string()).collect(),
            chunk: 5,
            delay_s: 0.0,
            unreliable_seed: None,
            restart_after: None,
            answers: Some(json!({"risk": 0, "step_done": 0.9})),
            decider_mode: None,
            cfg: BrainConfig {
                max_turns: 3,
                ..BrainConfig::default()
            },
            gate_platform: None,
            gate_live: false,
            gate_confirmations: true,
            confirm: None,
            executor_live: false,
            moves: Moves::Never,
            frame: (1280, 831),
            with_display: true,
        }
    }

    /// test_brain.py `_live`: live, app_response_timeout 0.01 s, six turns, step_done 0.1.
    pub fn live(scripts: &[&str]) -> Spec {
        let mut s = Spec::new(scripts);
        s.cfg.dry_run = false;
        s.cfg.app_response_timeout_s = 0.01;
        s.cfg.max_turns = 6;
        s.answers = Some(json!({"risk": 0, "step_done": 0.1}));
        s
    }
}

static TELE_N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub fn make(spec: Spec) -> Made {
    let clock = Arc::new(SessionClock::new());
    let ring = Arc::new(FrameRing::new(8));
    let mut f = Frame::new(
        vec![0xffu8, 0xd8, b'j', b'p', b'e', b'g'],
        spec.frame.0,
        spec.frame.1,
        0.0,
    );
    if spec.with_display {
        f = f.with_display(display());
    }
    ring.push(f, None);
    let backend = DryRunBackend::new();
    let posted = backend.log();
    let ks = Arc::new(KillSwitch::default());
    let mut provider = FakeProvider::new("", Some(spec.scripts.clone()));
    provider.chunk = spec.chunk;
    provider.delay_s = spec.delay_s;
    provider.unreliable_seed = spec.unreliable_seed;
    provider.restart_after = spec.restart_after;
    let provider = Arc::new(provider);
    let decider = spec
        .answers
        .clone()
        .map(|a| ScenarioDecider::new(a, spec.decider_mode.as_deref()));
    let asked: Arc<Mutex<Vec<String>>> = Arc::default();
    let confirm: Option<ConfirmFn> = spec.confirm.map(|yes| {
        let asked = asked.clone();
        let f: ConfirmFn = Arc::new(move |cmd: Command, _v: Verdict| {
            asked.lock().unwrap().push(cmd.raw.clone());
            Box::pin(async move { Ok(yes) }) as starling_brain::safety::gate::ConfirmFuture
        });
        f
    });
    let gate = Arc::new(
        SafetyGate::new(
            decider.clone().map(|d| d as Arc<dyn Decider>),
            SafetyGateOptions {
                platform: spec.gate_platform.clone(),
                live: spec.gate_live,
                confirmations: spec.gate_confirmations,
                confirm,
                ..SafetyGateOptions::default()
            },
        )
        .unwrap(),
    );
    let mut executor = Executor::new(Box::new(backend), clock.clone(), Some(ks.clone()), spec.executor_live);
    executor.live = spec.executor_live;
    let sink = Arc::new(TestSink {
        inner: LocalSink::new(executor),
        ring: ring.clone(),
        moves: spec.moves,
        count: Mutex::new(0),
        size: spec.frame,
        with_display: spec.with_display,
        after: Mutex::new(None),
    });
    let n = TELE_N.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    let dir = std::env::temp_dir().join(format!("brain-loop-tests-{}-{n}", std::process::id()));
    let telemetry = Arc::new(Telemetry::new(&dir, clock.clone(), Some("run"), true).unwrap());
    let prints: Arc<Mutex<Vec<String>>> = Arc::default();
    let p2 = prints.clone();
    let printer: Printer = Arc::new(move |m: &str| p2.lock().unwrap().push(m.to_string()));
    let mut parts = BrainParts::new(
        provider.clone(),
        decider.clone().map(|d| d as Arc<dyn Decider>),
        ring.clone(),
        sink.clone(),
        gate.clone(),
        clock,
        ks.clone(),
    );
    parts.config = Some(spec.cfg);
    parts.printer = Some(printer);
    parts.telemetry = Some(telemetry.clone());
    let brain = Brain::new(parts).unwrap();
    Made {
        brain,
        provider,
        posted,
        decider,
        gate,
        ring,
        sink,
        killswitch: ks,
        telemetry_dir: dir,
        telemetry,
        asked,
        prints,
    }
}

impl Made {
    pub fn posted(&self) -> Vec<OSEvent> {
        self.posted.lock().unwrap().clone()
    }

    pub fn clicks(&self) -> usize {
        self.posted().iter().filter(|e| e.kind == "mouse_down").count()
    }

    pub fn typed(&self) -> Vec<String> {
        self.posted()
            .iter()
            .filter(|e| e.kind == "unicode")
            .map(|e| e.text.clone().unwrap_or_default())
            .collect()
    }

    /// The user message of planner call `i`.
    pub fn context(&self, i: usize) -> String {
        self.provider.calls.lock().unwrap()[i].messages[1].content.clone()
    }

    pub fn n_calls(&self) -> usize {
        self.provider.calls.lock().unwrap().len()
    }

    pub fn telemetry_events(&self) -> Vec<Map<String, Value>> {
        self.telemetry.close();
        read_run(self.telemetry_dir.join("run.jsonl")).unwrap_or_default()
    }

    pub fn confirmed(&self) -> Vec<String> {
        self.brain.state().confirmed.clone()
    }
}
