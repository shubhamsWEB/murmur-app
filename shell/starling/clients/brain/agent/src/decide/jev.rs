//! Port of src/starling/decide/jev.py (Starling @ e369e3e, MIT; shell/starling/LICENSE).
//!
//! Opt-in TypeSafe System One adapter. No network access until decide().
//!
//! Talks to TypeSafe directly (`jev[:<model>]`, POST /systemone) or to the same model through OpenRouter's Decisions
//! API (`jev:openrouter:typesafe/jev-1.14`, POST /decisions), so one OpenRouter key covers planner and decider.

use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

use serde_json::Value;

use super::base::{Answer, DecideError, DecideFuture, Decider, Frame, Question};
use super::structured::{answers, dumps, levels, state_py, validate};
use crate::config::Env;
use crate::providers::http::{self, FullResponse, HttpError, Timeout};
use crate::providers::pyjson::{self, Py, PyDict};

/// `systemone_questions(questions)`: the questions as System One's table, by name.
pub fn systemone_questions(questions: &[Question]) -> PyDict {
    let mut items = PyDict::new();
    for q in questions {
        let mut item = PyDict::new();
        item.insert("instructions", Py::Str(q.instructions.clone()));
        item.insert("type", Py::Str(q.kind.clone()));
        if q.kind == "predicate" {
            item.insert("type", Py::Str("noul".into()));
        } else if q.kind == "choice" {
            let mut criteria = PyDict::new();
            for option in q.options.iter().flatten() {
                criteria.insert(option.clone(), Py::Str(option.clone()));
            }
            item.insert("criteria", Py::Dict(criteria));
        } else {
            item.insert("criteria", Py::List(levels(q).into_iter().map(Py::Str).collect()));
        }
        items.insert(q.name.clone(), Py::Dict(item));
    }
    items
}

/// `systemone_answers(questions, reply, backend, start)`: answers from a System One reply; a ValueError when it is
/// malformed.
pub fn systemone_answers(
    questions: &[Question],
    reply: &Py,
    backend: &str,
    start: Instant,
) -> Result<Vec<Answer>, DecideError> {
    let table = match reply {
        Py::Dict(d) => d.get("answers"),
        _ => None,
    };
    let Some(Py::Dict(table)) = table else {
        return Err(DecideError::value("System One reply has no answers object"));
    };
    let mut rows = Vec::with_capacity(table.len());
    for (name, row) in &table.0 {
        let Py::Dict(row) = row else {
            return Err(DecideError::value("Invalid decision answer"));
        };
        let mut row = row.clone();
        if matches!(row.get("type"), Some(Py::Str(t)) if t == "noul") {
            let Some(noul) = row.get("noul").cloned() else {
                return Err(DecideError::value("Missing noul in decision answer"));
            };
            row = PyDict::new();
            row.insert("type", Py::Str("predicate".into()));
            row.insert("probability", noul);
        }
        // dict(row, name=name)
        row.insert("name", Py::Str(name.clone()));
        rows.push(Py::Dict(row));
    }
    answers(questions, &Py::List(rows), backend, start)
}

/// `str(uuid4())`
pub fn uuid4() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos() as u64);
    let half = |salt: u64| {
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u64(salt);
        h.write_u64(n);
        h.write_u64(now);
        h.finish()
    };
    let mut b = [0u8; 16];
    b[..8].copy_from_slice(&half(1).to_le_bytes());
    b[8..].copy_from_slice(&half(2).to_le_bytes());
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &h[0..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..32]
    )
}

/// `state or {}`: a missing or falsy state is an empty dict.
pub fn context(state: Option<&Value>) -> Py {
    match state_py(state) {
        v if v.truthy() => v,
        _ => Py::Dict(PyDict::new()),
    }
}

/// An httpx error as the exception it is.
pub fn http_error(e: HttpError) -> DecideError {
    DecideError::other(e.kind.name(), e.message)
}

/// httpx's `response.json()`: UTF-8 (a BOM is skipped), read as Python's json reads it. Invalid UTF-8 is Python's
/// UnicodeDecodeError; a JSONDecodeError and a UnicodeDecodeError are ValueErrors, a RecursionError is not.
pub fn response_json(response: &FullResponse) -> Result<Py, DecideError> {
    let body = response
        .content
        .strip_prefix(b"\xef\xbb\xbf".as_slice())
        .unwrap_or(&response.content);
    let text = std::str::from_utf8(body).map_err(|e| {
        let bad = e.valid_up_to();
        let at = bad + (response.content.len() - body.len());
        let (n, reason) = match e.error_len() {
            None => (body.len() - bad, "unexpected end of data"),
            Some(1) if matches!(body[bad], 0x80..=0xc1 | 0xf5..=0xff) => (1, "invalid start byte"),
            Some(n) => (n, "invalid continuation byte"),
        };
        let message = if n > 1 {
            format!(
                "'utf-8' codec can't decode bytes in position {at}-{}: {reason}",
                at + n - 1
            )
        } else {
            format!(
                "'utf-8' codec can't decode byte 0x{:02x} in position {at}: {reason}",
                body[bad]
            )
        };
        DecideError::Value {
            type_name: "UnicodeDecodeError".into(),
            message,
        }
    })?;
    pyjson::loads(text).map_err(|e| {
        if e.recursion {
            DecideError::other(e.type_name(), e.to_string())
        } else {
            DecideError::Value {
                type_name: e.type_name().to_string(),
                message: e.to_string(),
            }
        }
    })
}

/// `os.environ[name]`: a KeyError when it is not set.
pub fn environ(env: Option<&Env>, name: &str) -> Result<String, DecideError> {
    let value = match env {
        Some(env) => env.get(name).map(str::to_string),
        None => Env::process().get(name).map(str::to_string),
    };
    value.ok_or_else(|| DecideError::other("KeyError", pyjson::py_repr(&Py::Str(name.to_string()))))
}

pub struct JevDecider {
    pub model: String,
    pub api_key: Option<String>,
    pub base_url: String,
    /// OpenRouter serves Jev as "typesafe/jev-x.y" on POST /decisions.
    pub openrouter: bool,
    pub name: String,
    /// Where a missing key is looked up (`os.environ`); None: this process's environment, read at decide time.
    pub env: Option<Env>,
}

impl JevDecider {
    /// `JevDecider(model="jev-latest", api_key=None, base_url="https://api.typesafe.ai/v1", openrouter=False)`.
    pub fn new(model: &str, api_key: Option<String>, base_url: &str, openrouter: bool) -> JevDecider {
        JevDecider {
            model: model.to_string(),
            api_key,
            base_url: base_url.trim_end_matches('/').to_string(),
            openrouter,
            name: if openrouter {
                format!("openrouter:{model}")
            } else {
                format!("typesafe:{model}")
            },
            env: None,
        }
    }

    /// The request the decider sends: (url, headers, body).
    pub fn request(
        &self,
        questions: &[Question],
        text: &str,
        images: &[Frame],
        state: Option<&Value>,
        key: &str,
    ) -> (String, Vec<(String, String)>, Py) {
        let mut evidence = PyDict::new();
        evidence.insert("text", Py::Str(text.to_string()));
        evidence.insert("context", context(state));
        let mut body = PyDict::new();
        body.insert("model", Py::Str(self.model.clone()));
        body.insert("state", Py::Dict(evidence.clone()));
        body.insert("questions", Py::Dict(systemone_questions(questions)));
        let mut path = "systemone";
        if self.openrouter {
            // OpenRouter takes inline image parts in a `state` array.
            path = "decisions";
            let mut state = vec![Py::Str(dumps(&Py::Dict(evidence)))];
            for f in images {
                let mut url = PyDict::new();
                url.insert("url", Py::Str(format!("data:image/jpeg;base64,{}", f.b64())));
                let mut part = PyDict::new();
                part.insert("type", Py::Str("image_url".into()));
                part.insert("image_url", Py::Dict(url));
                state.push(Py::Dict(part));
            }
            body.insert("state", Py::List(state));
        } else if !images.is_empty() {
            let mut assets = PyDict::new();
            for f in images {
                let mut asset = PyDict::new();
                asset.insert("type", Py::Str("image".into()));
                asset.insert("format", Py::Str("jpg".into()));
                asset.insert("data_base64", Py::Str(f.b64()));
                assets.insert(uuid4(), Py::Dict(asset));
            }
            // evidence is body["state"]: the frames show there.
            evidence.insert(
                "frames",
                Py::List(assets.0.iter().map(|(k, _)| Py::Str(k.clone())).collect()),
            );
            body.insert("state", Py::Dict(evidence));
            body.insert("assets", Py::Dict(assets));
        }
        let mut headers = vec![("Authorization".to_string(), format!("Bearer {key}"))];
        if !images.is_empty() && !self.openrouter {
            headers.push(("TypeSafe-Danger-Zone-Images".to_string(), "true".to_string()));
        }
        (format!("{}/{path}", self.base_url), headers, Py::Dict(body))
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
        let key = match self.api_key.as_deref().filter(|k| !k.is_empty()) {
            Some(k) => k.to_string(),
            None => environ(
                self.env.as_ref(),
                if self.openrouter {
                    "OPENROUTER_API_KEY"
                } else {
                    "TYPESAFE_API_KEY"
                },
            )?,
        };
        let start = Instant::now();
        let (url, headers, body) = self.request(questions, text, images, state, &key);
        // `async with httpx.AsyncClient(timeout=30) as client`: a client of its own.
        let client = http::fresh_client(Timeout::all(30.0));
        let response = client
            .post(&url, &headers, &pyjson::to_value(&body), None)
            .await
            .map_err(http_error)?;
        response.raise_for_status().map_err(http_error)?;
        systemone_answers(questions, &response_json(&response)?, &self.name, start)
    }
}

impl Decider for JevDecider {
    fn name(&self) -> &str {
        &self.name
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

/// `create(model, config)`: `jev:openrouter:typesafe/jev-1.14` goes through OpenRouter's Decisions API.
pub fn create(model: &str, config: &crate::config::Config) -> Result<JevDecider, DecideError> {
    use crate::providers::base::api_key;
    if let Some(rest) = model.strip_prefix("openrouter:") {
        let base = config.base_url("openrouter").map_err(DecideError::value)?;
        let base = if base.is_empty() {
            "https://openrouter.ai/api/v1".to_string()
        } else {
            base
        };
        return Ok(JevDecider::new(rest, api_key(config, "openrouter"), &base, true));
    }
    let base = config.base_url("typesafe").map_err(DecideError::value)?;
    let base = if base.is_empty() {
        "https://api.typesafe.ai/v1".to_string()
    } else {
        base
    };
    let model = if model.is_empty() { "jev-latest" } else { model };
    Ok(JevDecider::new(model, api_key(config, "typesafe"), &base, false))
}
