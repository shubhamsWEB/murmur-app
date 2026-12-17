//! Port of src/starling/decide/openai_decisions.py (Starling @ e369e3e, MIT; shell/starling/LICENSE).
//!
//! One Decisions request per shared observation.

use std::time::Instant;

use serde_json::Value;

use super::base::{Answer, DecideError, DecideFuture, Decider, Frame, Question};
use super::jev::{environ, http_error, response_json};
use super::structured::{answers, levels, state_py, validate};
use crate::config::Env;
use crate::providers::http::{self, Timeout};
use crate::providers::openai_responses::image_part;
use crate::providers::pyjson::{self, Py, PyDict};

/// `question(q)`: one question as the Decisions API takes it.
pub fn question(q: &Question) -> PyDict {
    let mut item = PyDict::new();
    item.insert("name", Py::Str(q.name.clone()));
    item.insert("type", Py::Str(q.kind.clone()));
    item.insert("instructions", Py::Str(q.instructions.clone()));
    if q.kind == "choice" {
        let choices = q
            .options
            .iter()
            .flatten()
            .map(|option| {
                let mut c = PyDict::new();
                c.insert("value", Py::Str(option.clone()));
                Py::Dict(c)
            })
            .collect();
        item.insert("choices", Py::List(choices));
    } else if q.kind == "score" {
        let ls = levels(q)
            .into_iter()
            .enumerate()
            .map(|(i, label)| {
                let mut l = PyDict::new();
                l.insert("label", Py::Str(i.to_string()));
                l.insert("description", Py::Str(label));
                Py::Dict(l)
            })
            .collect();
        item.insert("levels", Py::List(ls));
    }
    item
}

pub const MODEL: &str = "gpt-6-luna";

pub struct OpenAIDecisions {
    pub api_key: Option<String>,
    pub base_url: String,
    /// Where a missing key is looked up (`os.environ`); None: this process's environment, read at decide time.
    pub env: Option<Env>,
}

impl OpenAIDecisions {
    pub const NAME: &'static str = "openai:gpt-6-luna";

    /// `OpenAIDecisions(api_key=None, base_url="https://api.openai.com/v1")`.
    pub fn new(api_key: Option<String>, base_url: &str) -> OpenAIDecisions {
        OpenAIDecisions {
            api_key,
            base_url: base_url.trim_end_matches('/').to_string(),
            env: None,
        }
    }

    /// The request body.
    pub fn body(&self, questions: &[Question], text: &str, images: &[Frame], state: Option<&Value>) -> Py {
        let mut parts: Vec<Py> = vec![];
        if !text.is_empty() {
            let mut p = PyDict::new();
            p.insert("type", Py::Str("input_text".into()));
            p.insert("text", Py::Str(text.to_string()));
            parts.push(Py::Dict(p));
        }
        if let Some(state) = state {
            let mut p = PyDict::new();
            p.insert("type", Py::Str("input_json".into()));
            p.insert("data", state_py(Some(state)));
            parts.push(Py::Dict(p));
        }
        parts.extend(images.iter().map(|f| pyjson::from_value(&image_part(f))));
        let mut input = PyDict::new();
        input.insert("role", Py::Str("user".into()));
        input.insert("content", Py::List(parts));
        let mut body = PyDict::new();
        body.insert("model", Py::Str(MODEL.into()));
        body.insert("input", Py::List(vec![Py::Dict(input)]));
        body.insert(
            "questions",
            Py::List(questions.iter().map(|q| Py::Dict(question(q))).collect()),
        );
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
        let start = Instant::now();
        let body = self.body(questions, text, images, state);
        let key = match self.api_key.as_deref().filter(|k| !k.is_empty()) {
            Some(k) => k.to_string(),
            None => environ(self.env.as_ref(), "OPENAI_API_KEY")?,
        };
        // Pooled per base URL: risk, step_done and replan questions reuse one warm TLS connection instead of a fresh
        // handshake per call.
        let timeout = Timeout {
            connect: 10.0,
            read: 30.0,
            write: 30.0,
            pool: 30.0,
        };
        let response = http::client(&self.base_url)
            .post(
                &format!("{}/decisions", self.base_url),
                &[("Authorization".to_string(), format!("Bearer {key}"))],
                &pyjson::to_value(&body),
                Some(timeout),
            )
            .await
            .map_err(http_error)?;
        response.raise_for_status().map_err(http_error)?;
        let reply = response_json(&response)?;
        // response.json()["answers"]
        let rows = match &reply {
            Py::Dict(d) => d
                .get("answers")
                .ok_or_else(|| DecideError::other("KeyError", "'answers'"))?,
            Py::List(_) => {
                return Err(DecideError::other(
                    "TypeError",
                    "list indices must be integers or slices, not str",
                ));
            }
            Py::Str(_) => {
                return Err(DecideError::other(
                    "TypeError",
                    "string indices must be integers, not 'str'",
                ));
            }
            other => {
                return Err(DecideError::other(
                    "TypeError",
                    format!("'{}' object is not subscriptable", other.type_name()),
                ));
            }
        };
        answers(questions, rows, Self::NAME, start)
    }
}

impl Default for OpenAIDecisions {
    fn default() -> OpenAIDecisions {
        OpenAIDecisions::new(None, "https://api.openai.com/v1")
    }
}

impl Decider for OpenAIDecisions {
    fn name(&self) -> &str {
        Self::NAME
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

/// `create(model, config)`: only gpt-6-luna answers Decisions.
pub fn create(model: &str, config: &crate::config::Config) -> Result<OpenAIDecisions, DecideError> {
    if !model.is_empty() && model != MODEL {
        return Err(DecideError::value("Decisions requires gpt-6-luna"));
    }
    let base = config.base_url("openai").map_err(DecideError::value)?;
    let base = if base.is_empty() {
        "https://api.openai.com/v1".to_string()
    } else {
        base
    };
    Ok(OpenAIDecisions::new(
        crate::providers::base::api_key(config, "openai"),
        &base,
    ))
}
