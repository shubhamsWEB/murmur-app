//! Shared helpers for the safety gate's tests (port of Starling's src/starling/safety/gate.py, MIT): fixtures,
//! commands and gates from their JSON, and scripted deciders.
#![allow(dead_code)]

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

use starling_brain::commands::Command;
use starling_brain::decide::base::{Answer, DecideError, DecideFuture, Decider, Question};
use starling_brain::decide::local::LocalDecider;
use starling_brain::safety::gate::{ConfirmFn, SafetyGate, SafetyGateOptions, Verdict, py_float_repr};
use starling_brain::types::Frame;
use serde_json::{Map, Value};

pub fn fixture_path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(name)
}

pub fn load(name: &str) -> Value {
    let text = std::fs::read_to_string(fixture_path(name)).unwrap_or_else(|e| panic!("{name}: {e}"));
    serde_json::from_str(&text).unwrap()
}

pub fn gate_tests() -> &'static Value {
    static F: OnceLock<Value> = OnceLock::new();
    F.get_or_init(|| load("gate_tests.json"))
}

pub fn gate_sweeps() -> &'static Value {
    static F: OnceLock<Value> = OnceLock::new();
    F.get_or_init(|| load("gate_sweeps.json"))
}

pub fn strs(v: &Value) -> Vec<String> {
    v.as_array()
        .into_iter()
        .flatten()
        .map(|s| s.as_str().unwrap().to_string())
        .collect()
}

/// A command from the recorders' {verb, args, raw, source?}.
pub fn command(v: &Value) -> Command {
    let mut c = Command::new(
        v["verb"].as_str().unwrap(),
        v["args"].as_object().cloned().unwrap_or_default(),
        v["raw"].as_str().unwrap(),
        0,
    );
    c.source = v.get("source").and_then(Value::as_str).map(str::to_string);
    c
}

pub fn cmd(verb: &str, args: Value, raw: &str) -> Command {
    Command::new(verb, args.as_object().cloned().unwrap_or_default(), raw, 0)
}

/// A score as the recorders wrote it: Ok(None) for null, Ok(Some) for an int or float, Err for a type an `f64`
/// cannot hold (str, bool, bytes).
pub fn score(v: &Value) -> Result<Option<f64>, String> {
    if v.is_null() {
        return Ok(None);
    }
    if let Some(i) = v.get("int") {
        return Ok(Some(i.as_f64().unwrap()));
    }
    if let Some(f) = v.get("float") {
        return Ok(Some(match f {
            Value::String(s) if s == "nan" => f64::NAN,
            Value::String(s) if s == "inf" => f64::INFINITY,
            Value::String(s) if s == "-inf" => f64::NEG_INFINITY,
            // Python's repr, read exactly (serde_json's own float reading can be one unit off in the last place).
            _ => v["repr"].as_str().unwrap().parse().unwrap(),
        }));
    }
    Err(v["repr"].as_str().unwrap_or("?").to_string())
}

/// Python's text for a score the port holds as a float: `repr(float(x))`.
pub fn float_repr_of(v: &Value) -> Option<(String, String)> {
    let r = v.get("repr")?.as_str()?.to_string();
    let f = score(v).ok()??;
    Some((r, py_float_repr(f)))
}

pub fn answers(v: &Value) -> Result<Vec<Answer>, String> {
    let mut out = vec![];
    for a in v.as_array().unwrap() {
        let mut ans = Answer::new(a["name"].as_str().unwrap_or(""), a["kind"].as_str().unwrap_or("score"));
        ans.score = score(&a["score"])?;
        out.push(ans);
    }
    Ok(out)
}

#[derive(Clone)]
pub enum Behaviour {
    Answers(Vec<Answer>),
    Raises(String),
    Timeout,
}

/// A decider that answers from a script and notes the text of each question.
pub struct Script {
    pub name: String,
    pub text_only: bool,
    pub behaviour: Behaviour,
    pub asked: Mutex<Vec<(Vec<String>, String, usize)>>,
}

impl Script {
    pub fn new(name: &str, behaviour: Behaviour) -> Arc<Script> {
        Arc::new(Script {
            name: name.into(),
            text_only: false,
            behaviour,
            asked: Mutex::new(vec![]),
        })
    }

    pub fn text_only(name: &str, behaviour: Behaviour) -> Arc<Script> {
        Arc::new(Script {
            name: name.into(),
            text_only: true,
            behaviour,
            asked: Mutex::new(vec![]),
        })
    }

    pub fn score(s: f64) -> Arc<Script> {
        let mut a = Answer::new("risk", "score");
        a.score = Some(s);
        Script::new("fake", Behaviour::Answers(vec![a]))
    }

    pub fn calls(&self) -> usize {
        self.asked.lock().unwrap().len()
    }

    pub fn texts(&self) -> Vec<String> {
        self.asked.lock().unwrap().iter().map(|a| a.1.clone()).collect()
    }
}

impl Decider for Script {
    fn name(&self) -> &str {
        &self.name
    }

    fn text_only(&self) -> bool {
        self.text_only
    }

    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        text: &'a str,
        images: &'a [Frame],
        _state: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        self.asked.lock().unwrap().push((
            questions.iter().map(|q| q.name.clone()).collect(),
            text.to_string(),
            images.len(),
        ));
        let behaviour = self.behaviour.clone();
        Box::pin(async move {
            match behaviour {
                Behaviour::Answers(a) => Ok(a),
                Behaviour::Raises(name) if name == "MalformedDecision" => Err(DecideError::malformed("bad reply")),
                Behaviour::Raises(name) => Err(DecideError::other(name, "down")),
                Behaviour::Timeout => {
                    tokio::time::sleep(std::time::Duration::from_secs(3600)).await;
                    Ok(vec![])
                }
            }
        })
    }
}

/// The offline check, noting the text it read.
#[derive(Default)]
pub struct LocalSpy {
    pub texts: Mutex<Vec<String>>,
}

impl Decider for LocalSpy {
    fn name(&self) -> &str {
        "local"
    }

    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        text: &'a str,
        images: &'a [Frame],
        state: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        self.texts.lock().unwrap().push(text.to_string());
        Box::pin(async move { LocalDecider::new().decide(questions, text, images, state).await })
    }
}

/// A gate with the recorded settings (missing ones at Python's defaults) and held keys.
pub fn gate(state: &Value, decider: Option<Arc<dyn Decider>>, confirm: Option<ConfirmFn>) -> SafetyGate {
    let d = SafetyGateOptions::default();
    let opts = SafetyGateOptions {
        threshold: state.get("threshold").and_then(Value::as_f64).unwrap_or(d.threshold),
        timeout_s: state.get("timeout_s").and_then(Value::as_f64).unwrap_or(d.timeout_s),
        mode: state
            .get("mode")
            .and_then(Value::as_str)
            .unwrap_or("mutating")
            .to_string(),
        levels: state.get("levels").and_then(Value::as_i64).unwrap_or(d.levels),
        confirm,
        live: state.get("live").and_then(Value::as_bool).unwrap_or(false),
        confirmations: state.get("confirmations").and_then(Value::as_bool).unwrap_or(true),
        platform: Some(state["platform"].as_str().unwrap().to_string()),
        fast_path: state.get("fast_path").and_then(Value::as_bool).unwrap_or(true),
    };
    let g = SafetyGate::new(decider, opts).unwrap();
    g.held_set().extend(strs(&state["held"]));
    match state.get("reported") {
        Some(Value::Array(_)) => {
            let reported: BTreeSet<String> = strs(&state["reported"]).into_iter().collect();
            SafetyGate {
                reported_held: Some(Arc::new(move || reported.clone())),
                ..g
            }
        }
        _ => g,
    }
}

pub fn confirm_fn(kind: &str) -> ConfirmFn {
    match kind {
        "yes" => Arc::new(|_, _| Box::pin(async { Ok(true) })),
        "no" => Arc::new(|_, _| Box::pin(async { Ok(false) })),
        _ => Arc::new(|_, _| Box::pin(async { Err("confirm failed".to_string()) })),
    }
}

pub fn verdict(v: &Value) -> Verdict {
    let risk = match &v["risk"] {
        Value::Null => None,
        Value::Object(o) => match o["float"].as_str().unwrap() {
            "nan" => Some(f64::NAN),
            "inf" => Some(f64::INFINITY),
            _ => Some(f64::NEG_INFINITY),
        },
        r => r.as_f64(),
    };
    Verdict {
        action: v["action"].as_str().unwrap().into(),
        reason: v["reason"].as_str().unwrap().into(),
        risk,
        decision_ms: None,
        backend: v["backend"].as_str().unwrap().into(),
        fast: v["fast"].as_bool().unwrap(),
    }
}

/// Two floats from Python and Rust: equal, both NaN, or (the fixture's JSON numbers are read by serde_json, which can
/// be one unit off in the last place) within a few units in the last place.
pub fn same_float(a: Option<f64>, b: Option<f64>) -> bool {
    match (a, b) {
        (None, None) => true,
        (Some(a), Some(b)) => {
            a == b || (a.is_nan() && b.is_nan()) || (a - b).abs() <= 4.0 * f64::EPSILON * a.abs().max(b.abs())
        }
        _ => false,
    }
}

/// Differences between a verdict and the recorded one (decision_ms is not compared: it is a time).
pub fn verdict_diff(got: &Verdict, want: &Value) -> Option<String> {
    let w = verdict(want);
    let same_risk = same_float(got.risk, w.risk);
    if got.action == w.action && got.reason == w.reason && same_risk && got.backend == w.backend && got.fast == w.fast {
        return None;
    }
    Some(format!(
        "got ({:?}, {:?}, {:?}, {:?}, fast {}) want ({:?}, {:?}, {:?}, {:?}, fast {})",
        got.action, got.reason, got.risk, got.backend, got.fast, w.action, w.reason, w.risk, w.backend, w.fast
    ))
}

pub fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .start_paused(true)
        .build()
        .unwrap()
}

pub fn frame() -> Frame {
    Frame::new(vec![0u8; 4], 128, 96, 0.0)
}

pub fn obj(pairs: &[(&str, Value)]) -> Value {
    let mut m = Map::new();
    for (k, v) in pairs {
        m.insert(k.to_string(), v.clone());
    }
    Value::Object(m)
}

pub fn report(what: &str, n: usize, diffs: &[String]) {
    eprintln!("{what}: {n} cases, {} differences", diffs.len());
    assert!(
        diffs.is_empty(),
        "{what}: {} differences:\n{}",
        diffs.len(),
        diffs[..diffs.len().min(60)].join("\n")
    );
}
