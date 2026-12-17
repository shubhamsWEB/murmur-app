//! Port of src/starling/decide/base.py (Starling @ e369e3e, MIT; shell/starling/LICENSE).
//!
//! Decider contract: bounded, typed judgments answered by a fast backend.
//!
//! Backends: OpenAI Decisions API (`openai:<model>`), structured output on any provider (`structured:<provider spec>`),
//! TypeSafe Jev (`jev:...`), Nemotron Decision on your own server (`nemotron[:<model>]`), and the offline `local`
//! heuristic decider in `decide/local.rs`.
//!
//! Adapter convention: each backend module exposes `create(spec_rest, config) -> Decider`, where `spec_rest` is the
//! decider string after the first colon (for "structured:openrouter:x/y" it is "openrouter:x/y").
//!
//! Python's `Decider` is a protocol with an `async def decide(...)`; here it is the [`Decider`] trait whose `decide`
//! returns a boxed future, so deciders can be held as `Arc<dyn Decider>`. Python's exceptions come back as
//! [`DecideError`], which keeps the Python class name (callers print `type(exc).__name__`).

use std::fmt;
use std::future::Future;
use std::pin::Pin;

use serde_json::{Map, Value};

pub use crate::types::Frame;

/// `MalformedDecision` (a `ValueError`): the backend answered, but with nothing usable: an error status, no JSON, an
/// empty or incomplete answer set, a wrong type or an out-of-range value. Unlike a backend that cannot be reached,
/// this fails closed: the safety gate asks instead of falling back to the offline check. The message never carries the
/// reply body or the URL.
pub const MALFORMED_DECISION: &str = "MalformedDecision";

/// An exception a decider raises, with its Python class.
#[derive(Debug, Clone, PartialEq)]
pub enum DecideError {
    /// `MalformedDecision(message)`.
    Malformed(String),
    /// `ValueError` or one of its subclasses other than `MalformedDecision` (`JSONDecodeError`): the class name and
    /// `str(exc)`.
    Value { type_name: String, message: String },
    /// Any other exception (`KeyError` for a missing key variable, httpx's `HTTPStatusError`, `ConnectError`,
    /// `ReadTimeout`, the providers' `ProviderError`, `TypeError`, `RecursionError`...): the class name and `str(exc)`.
    Other { type_name: String, message: String },
}

impl DecideError {
    /// `MalformedDecision(message)`.
    pub fn malformed(message: impl Into<String>) -> DecideError {
        DecideError::Malformed(message.into())
    }

    /// `ValueError(message)`.
    pub fn value(message: impl Into<String>) -> DecideError {
        DecideError::Value {
            type_name: "ValueError".into(),
            message: message.into(),
        }
    }

    /// Any other exception class.
    pub fn other(type_name: impl Into<String>, message: impl Into<String>) -> DecideError {
        DecideError::Other {
            type_name: type_name.into(),
            message: message.into(),
        }
    }

    /// `type(exc).__name__`.
    pub fn type_name(&self) -> &str {
        match self {
            DecideError::Malformed(_) => MALFORMED_DECISION,
            DecideError::Value { type_name, .. } | DecideError::Other { type_name, .. } => type_name,
        }
    }

    /// `str(exc)`.
    pub fn message(&self) -> &str {
        match self {
            DecideError::Malformed(m) => m,
            DecideError::Value { message, .. } | DecideError::Other { message, .. } => message,
        }
    }

    /// `isinstance(exc, MalformedDecision)`.
    pub fn is_malformed(&self) -> bool {
        matches!(self, DecideError::Malformed(_))
    }

    /// `isinstance(exc, ValueError)` (MalformedDecision is one).
    pub fn is_value_error(&self) -> bool {
        matches!(self, DecideError::Malformed(_) | DecideError::Value { .. })
    }
}

impl fmt::Display for DecideError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for DecideError {}

/// One question: `kind` is "predicate", "choice" or "score" (kept as text, as in Python, so a bad kind can be
/// represented and refused by `structured::validate`).
#[derive(Debug, Clone, PartialEq)]
pub struct Question {
    pub name: String,
    pub kind: String,
    pub instructions: String,
    /// For choice.
    pub options: Option<Vec<String>>,
    /// For score (2-10).
    pub levels: Option<i64>,
}

impl Question {
    /// `Question(name, kind, instructions)`.
    pub fn new(name: impl Into<String>, kind: impl Into<String>, instructions: impl Into<String>) -> Question {
        Question {
            name: name.into(),
            kind: kind.into(),
            instructions: instructions.into(),
            options: None,
            levels: None,
        }
    }

    /// `options=[...]`.
    pub fn with_options<S: Into<String>>(mut self, options: impl IntoIterator<Item = S>) -> Question {
        self.options = Some(options.into_iter().map(Into::into).collect());
        self
    }

    /// `levels=n`.
    pub fn with_levels(mut self, levels: i64) -> Question {
        self.levels = Some(levels);
        self
    }
}

/// One answer. `probabilities` is Python's `dict[str, float]` in insertion order (a key set twice keeps its first
/// place and its last value): read it with [`Answer::probability_of`].
#[derive(Debug, Clone, PartialEq)]
pub struct Answer {
    pub name: String,
    pub kind: String,
    /// Predicate.
    pub probability: Option<f64>,
    /// Choice.
    pub choice: Option<String>,
    pub probabilities: Option<Vec<(String, f64)>>,
    /// Score (0 .. levels-1; may be fractional).
    pub score: Option<f64>,
    pub latency_ms: f64,
    pub backend: String,
    /// Choice confidence when the backend reports it (Decisions API).
    pub confidence: Option<f64>,
}

impl Answer {
    /// `Answer(name, kind)` with the dataclass defaults.
    pub fn new(name: impl Into<String>, kind: impl Into<String>) -> Answer {
        Answer {
            name: name.into(),
            kind: kind.into(),
            probability: None,
            choice: None,
            probabilities: None,
            score: None,
            latency_ms: 0.0,
            backend: String::new(),
            confidence: None,
        }
    }

    /// `answer.probabilities[key]`, when there are probabilities and the key is one of them.
    pub fn probability_of(&self, key: &str) -> Option<f64> {
        self.probabilities
            .as_ref()?
            .iter()
            .find(|(k, _)| k == key)
            .map(|&(_, v)| v)
    }

    /// `dataclasses.asdict(answer)` as JSON (the control channel's `decide` reply). A non-finite float is `null`
    /// here; Python's json would write NaN or Infinity.
    pub fn to_value(&self) -> Value {
        let num = |v: Option<f64>| v.map_or(Value::Null, Value::from);
        let mut m = Map::new();
        m.insert("name".into(), Value::from(self.name.clone()));
        m.insert("kind".into(), Value::from(self.kind.clone()));
        m.insert("probability".into(), num(self.probability));
        m.insert("choice".into(), self.choice.clone().map_or(Value::Null, Value::from));
        m.insert(
            "probabilities".into(),
            self.probabilities.as_ref().map_or(Value::Null, |p| {
                Value::Object(p.iter().map(|(k, v)| (k.clone(), Value::from(*v))).collect())
            }),
        );
        m.insert("score".into(), num(self.score));
        m.insert("latency_ms".into(), Value::from(self.latency_ms));
        m.insert("backend".into(), Value::from(self.backend.clone()));
        m.insert("confidence".into(), num(self.confidence));
        Value::Object(m)
    }
}

/// Insert into an ordered `dict[str, float]` as Python does: an existing key keeps its place and takes the new value.
pub fn dict_set(dict: &mut Vec<(String, f64)>, key: String, value: f64) {
    match dict.iter_mut().find(|(k, _)| *k == key) {
        Some(slot) => slot.1 = value,
        None => dict.push((key, value)),
    }
}

pub type DecideResult = Result<Vec<Answer>, DecideError>;

/// What `decide` returns: Python's coroutine.
pub type DecideFuture<'a> = Pin<Box<dyn Future<Output = DecideResult> + Send + 'a>>;

/// `Decider`: `name`, and `async def decide(questions, *, text="", images=(), state=None) -> list[Answer]`.
pub trait Decider: Send + Sync {
    /// `decider.name`.
    fn name(&self) -> &str;

    /// `getattr(decider, "text_only", False)`: the backend reads text only (Nemotron), so the safety gate keeps its
    /// offline check as a floor.
    fn text_only(&self) -> bool {
        false
    }

    /// `await decider.decide(questions, text=text, images=images, state=state)`; pass `""`, `&[]` and `None` for
    /// Python's defaults.
    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        text: &'a str,
        images: &'a [Frame],
        state: Option<&'a Value>,
    ) -> DecideFuture<'a>;
}

// The five standard questions. Builders keep wording in one place so every backend sees identical instructions.

pub fn addressed_to_agent() -> Question {
    Question::new(
        "addressed_to_agent",
        "predicate",
        concat!(
            "Is this transcript chunk a request or instruction addressed to the computer ",
            "assistant (as opposed to background talk, a phone call, or the user talking ",
            "to someone else)?"
        ),
    )
}

pub fn target<S: Into<String>>(options: impl IntoIterator<Item = S>) -> Question {
    Question::new(
        "target",
        "choice",
        concat!(
            "The user referred to something on screen (for example 'this' or 'that'). ",
            "Which candidate element do they most likely mean?"
        ),
    )
    .with_options(options)
}

pub fn step_done() -> Question {
    Question::new(
        "step_done",
        "predicate",
        "Looking at the latest screenshot, has the expected effect described in the text happened?",
    )
}

/// `risk(levels=5)`.
pub fn risk(levels: i64) -> Question {
    Question::new(
        "risk",
        "score",
        concat!(
            "Is executing this computer action right now irreversible and high-risk? High ",
            "only for: sending a message, email or post (pressing Send, or Return in a ",
            "message box), deleting files or data, purchases and payments, entering a ",
            "password or other credentials. Everything else is low, even when it changes ",
            "something: opening, navigating, scrolling, typing into ordinary fields, ",
            "editing a draft, saving, closing or quitting an app, dragging, copying, pasting."
        ),
    )
    .with_levels(levels)
}

pub fn needs_replan() -> Question {
    Question::new(
        "needs_replan",
        "predicate",
        concat!(
            "Given the latest screenshot and the plan in the text, is the plan stale ",
            "(the screen changed in a way that makes the remaining steps wrong, e.g. a ",
            "dialog, error, login wall or a different app appeared)?"
        ),
    )
}
