//! Port of src/starling/decide/fake.py (Starling @ e369e3e, MIT; shell/starling/LICENSE).
//!
//! Scripted decider for tests: answers come from a dict, calls are recorded.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Map, Value};

use super::base::{Answer, DecideError, DecideFuture, Decider, Frame, Question};
use crate::config::Env;
use crate::providers::pyjson::{self, Py};

/// One recorded call: `{"questions": [names], "text": text, "images": len(images)}`.
#[derive(Debug, Clone, PartialEq)]
pub struct FakeCall {
    pub questions: Vec<String>,
    pub text: String,
    pub images: usize,
}

pub struct FakeDecider {
    /// name -> probability (predicate) | choice str (choice) | score float (score).
    pub answers: Map<String, Value>,
    pub delay_s: f64,
    calls: Mutex<Vec<FakeCall>>,
}

/// Python's `float(v)` of a scripted answer: a number, a bool, or text `float()` reads.
fn py_float(v: &Value) -> Result<f64, DecideError> {
    match v {
        Value::Bool(b) => Ok(if *b { 1.0 } else { 0.0 }),
        Value::Number(n) => Ok(n.as_f64().unwrap_or(f64::NAN)),
        Value::String(s) => {
            let t = starling_pycompat::text::strip(s).replace('_', "");
            let lowered = t.to_ascii_lowercase();
            let unsigned = lowered.trim_start_matches(['+', '-']);
            let named = matches!(unsigned, "inf" | "infinity" | "nan");
            let parsed = if named || t.chars().all(|c| c.is_ascii_digit() || "+-.eE".contains(c)) {
                lowered.parse::<f64>().ok()
            } else {
                None
            };
            parsed.ok_or_else(|| {
                DecideError::value(format!(
                    "could not convert string to float: {}",
                    pyjson::py_repr(&Py::Str(s.clone()))
                ))
            })
        }
        other => Err(DecideError::other(
            "TypeError",
            format!(
                "float() argument must be a string or a real number, not '{}'",
                pyjson::from_value(other).type_name()
            ),
        )),
    }
}

impl FakeDecider {
    pub const NAME: &'static str = "fake";

    /// `FakeDecider(answers, delay_s)`.
    pub fn new(answers: Map<String, Value>, delay_s: f64) -> FakeDecider {
        FakeDecider {
            answers,
            delay_s,
            calls: Mutex::new(Vec::new()),
        }
    }

    /// `FakeDecider()`: every answer the default.
    pub fn empty() -> FakeDecider {
        FakeDecider::new(Map::new(), 0.0)
    }

    /// `FakeDecider({"risk": 1})` from a JSON object (anything else: no scripted answers).
    pub fn from_json(answers: Value, delay_s: f64) -> FakeDecider {
        match answers {
            Value::Object(m) => FakeDecider::new(m, delay_s),
            _ => FakeDecider::new(Map::new(), delay_s),
        }
    }

    /// `decider.calls`, as recorded so far.
    pub fn calls(&self) -> Vec<FakeCall> {
        self.calls.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn answer(&self, questions: &[Question]) -> Result<Vec<Answer>, DecideError> {
        let mut out = Vec::with_capacity(questions.len());
        for q in questions {
            let v = self.answers.get(&q.name).filter(|v| !v.is_null());
            let mut a = Answer::new(q.name.clone(), q.kind.clone());
            a.backend = Self::NAME.to_string();
            if q.kind == "predicate" {
                a.probability = Some(match v {
                    None => 0.5,
                    Some(v) => py_float(v)?,
                });
            } else if q.kind == "choice" {
                a.choice = match v {
                    // A scripted choice is used as it is; one that is not text reads as its str().
                    Some(Value::String(s)) => Some(s.clone()),
                    Some(other) => Some(pyjson::py_str(&pyjson::from_value(other))),
                    None => q.options.as_ref().and_then(|o| o.first().cloned()),
                };
            } else {
                a.score = Some(match v {
                    None => 0.0,
                    Some(v) => py_float(v)?,
                });
            }
            out.push(a);
        }
        Ok(out)
    }
}

impl Decider for FakeDecider {
    fn name(&self) -> &str {
        Self::NAME
    }

    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        text: &'a str,
        images: &'a [Frame],
        _state: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        Box::pin(async move {
            self.calls.lock().unwrap_or_else(|e| e.into_inner()).push(FakeCall {
                questions: questions.iter().map(|q| q.name.clone()).collect(),
                text: text.to_string(),
                images: images.len(),
            });
            if self.delay_s != 0.0 {
                // asyncio.sleep: a negative or NaN delay returns at once.
                let secs = if self.delay_s.is_finite() && self.delay_s > 0.0 {
                    self.delay_s
                } else {
                    0.0
                };
                tokio::time::sleep(Duration::from_secs_f64(secs)).await;
            }
            self.answer(questions)
        })
    }
}

/// `create(spec_rest, config)`: offline benchmarks can set STARLING_FAKE_ANSWERS (JSON, question name -> answer) and
/// STARLING_FAKE_DECIDE_MS (simulated latency).
pub fn create(_spec_rest: &str, _config: &crate::config::Config) -> Result<FakeDecider, DecideError> {
    create_in(&Env::process())
}

/// `create` reading the given environment.
pub fn create_in(env: &Env) -> Result<FakeDecider, DecideError> {
    let raw = env
        .get("STARLING_FAKE_ANSWERS")
        .filter(|s| !s.is_empty())
        .unwrap_or("{}");
    let answers = pyjson::loads(raw).map_err(|e| DecideError::Value {
        type_name: e.type_name().to_string(),
        message: e.to_string(),
    })?;
    let ms = match env.get("STARLING_FAKE_DECIDE_MS").filter(|s| !s.is_empty()) {
        Some(s) => py_float(&Value::String(s.to_string()))?,
        None => 0.0,
    };
    Ok(FakeDecider::from_json(pyjson::to_value(&answers), ms / 1000.0))
}

/// A shared handle (the tests keep one to read `calls` after handing it to the gate).
pub fn shared(answers: Map<String, Value>, delay_s: f64) -> Arc<FakeDecider> {
    Arc::new(FakeDecider::new(answers, delay_s))
}
