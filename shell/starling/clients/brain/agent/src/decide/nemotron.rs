//! Port of src/starling/decide/nemotron.py (Starling @ e369e3e, MIT; shell/starling/LICENSE).
//!
//! NVIDIA Nemotron 3.5 Decision on your own vLLM or SGLang server (`nemotron[:<model>]`).
//!
//! The same System One request as Jev (POST /systemone), with no key. The model reads text only, so frames are never
//! sent: a screenshot question is judged from the text that comes with it (task, plan, accessibility state). A
//! question with nothing but a screenshot fails, so Live mode's `check` tool and the MCP `decide` op do not work with
//! this backend. `text_only` makes the safety gate keep its offline check as a floor: this model cannot see what a
//! pixel click lands on.
//!
//! A reply that is not a complete, well-formed answer set (an error status, no JSON, empty, a missing question, a
//! wrong type, a value out of range) raises MalformedDecision, and the safety gate asks: it never reads such a reply as
//! "no risk" and never drops to the offline check for it. A server that cannot be reached or times out is a failed
//! decider, like any other backend. No key is sent or read, and errors never echo the reply body or the URL.

use std::time::Instant;

use serde_json::Value;

use super::base::{Answer, DecideError, DecideFuture, Decider, Frame, Question};
use super::jev::{context, http_error, response_json, systemone_answers, systemone_questions};
use super::structured::{state_py, validate};
use crate::providers::http::{self, Timeout};
use crate::providers::pyjson::{self, Py, PyDict};

pub const MODEL: &str = "nvidia/NVIDIA-Nemotron-3.5-Decision-8B-NVFP4";

pub struct NemotronDecider {
    pub model: String,
    pub base_url: String,
    pub name: String,
}

impl NemotronDecider {
    /// `NemotronDecider(model=MODEL, base_url="http://127.0.0.1:8000/v1")`.
    pub fn new(model: &str, base_url: &str) -> NemotronDecider {
        NemotronDecider {
            model: model.to_string(),
            base_url: base_url.trim_end_matches('/').to_string(),
            name: format!("nemotron:{model}"),
        }
    }

    /// The request body (no key, no frames).
    pub fn body(&self, questions: &[Question], text: &str, state: Option<&Value>) -> Py {
        let mut evidence = PyDict::new();
        evidence.insert("text", Py::Str(text.to_string()));
        evidence.insert("context", context(state));
        let mut body = PyDict::new();
        body.insert("model", Py::Str(self.model.clone()));
        body.insert("state", Py::Dict(evidence));
        body.insert("questions", Py::Dict(systemone_questions(questions)));
        Py::Dict(body)
    }

    pub async fn decide_async(
        &self,
        questions: &[Question],
        text: &str,
        images: &[Frame],
        state: Option<&Value>,
    ) -> Result<Vec<Answer>, DecideError> {
        if questions.is_empty() {
            return Ok(vec![]);
        }
        validate(questions)?;
        if !images.is_empty() && text.is_empty() && !state_py(state).truthy() {
            return Err(DecideError::value(
                "Nemotron Decision reads text only and got only a screenshot",
            ));
        }
        let start = Instant::now();
        let body = self.body(questions, text, state);
        let url = format!("{}/systemone", self.base_url);
        let response = http::client(&self.base_url)
            .post(&url, &[], &pyjson::to_value(&body), Some(Timeout::all(10.0)))
            .await
            .map_err(http_error)?;
        if response.status_code >= 400 {
            return Err(DecideError::malformed(format!(
                "Nemotron server answered HTTP {}",
                response.status_code
            )));
        }
        // JSONDecodeError and every shape check are ValueErrors; RecursionError too: no usable answers.
        response_json(&response)
            .and_then(|reply| systemone_answers(questions, &reply, &self.name, start))
            .map_err(|e| match e.type_name() {
                n if e.is_value_error() || n == "RecursionError" => {
                    DecideError::malformed("Nemotron server sent no usable answers")
                }
                _ => e,
            })
    }
}

impl Default for NemotronDecider {
    fn default() -> NemotronDecider {
        NemotronDecider::new(MODEL, "http://127.0.0.1:8000/v1")
    }
}

impl Decider for NemotronDecider {
    fn name(&self) -> &str {
        &self.name
    }

    fn text_only(&self) -> bool {
        true
    }

    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        text: &'a str,
        images: &'a [Frame],
        state: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        Box::pin(self.decide_async(questions, text, images, state))
    }
}

/// `create(model, config)`
pub fn create(model: &str, config: &crate::config::Config) -> Result<NemotronDecider, DecideError> {
    let base = config.base_url("nemotron").map_err(DecideError::value)?;
    let base = if base.is_empty() {
        "http://127.0.0.1:8000/v1".to_string()
    } else {
        base
    };
    Ok(NemotronDecider::new(
        if model.is_empty() { MODEL } else { model },
        &base,
    ))
}
