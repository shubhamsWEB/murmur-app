//! Port of src/starling/tasks/routines.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
//! shell/starling/LICENSE).
//!
//! Portable steps from an acknowledged task. Never serialize a raw command or AX value.
//!
//! A routine keeps the user's request, the target app and one step per acknowledged action: an element's role and
//! visible name (never its id, value or coordinates), or "plan" where the brain has to look again. Typing is kept
//! only as a reference to a word of the request, into a search field. Replaying a step rebuilds an element command
//! for exactly one enabled match in the live table, and every replayed line goes through the safety gate as new.
//!
//! Python's `ValueError`s are `Err(message)`. The private helpers keep their names without the underscore
//! (`_public_line` is [`public_line`]). Difference from the Python: an acknowledged element without a `role`
//! (Python raises KeyError there; tables always carry one) is kept as a "plan" step.

use serde_json::{Map, Value, json};

use crate::commands::{Command, MUTATING, Parsed, command_element, element_dialog, element_name, parse_line, quote};
use crate::decide::local::readings;
use crate::decide::pyunicode::casefold;
use crate::elements::{ACTIONABLE, ElementTable};
use crate::redact::redact;
use crate::safety::gate::{SENSITIVE_FIELD, SafetyGate, fast_name_ok, letter_script};
use starling_pycompat::text::{is_printable, len, split, strip};

pub const MAX_STEPS: usize = 40;

/// Python's truth value of an element (`not el`): None, null and an empty object are false.
fn present(el: Option<&Value>) -> Option<&Value> {
    el.filter(|e| match e {
        Value::Null => false,
        Value::Object(o) => !o.is_empty(),
        Value::Bool(b) => *b,
        Value::Array(a) => !a.is_empty(),
        Value::String(s) => !s.is_empty(),
        Value::Number(n) => n.as_f64().is_some_and(|x| x != 0.0),
    })
}

fn role_of(el: &Value) -> Option<&str> {
    el.get("role").and_then(Value::as_str)
}

fn actionable(el: &Value) -> bool {
    role_of(el).is_some_and(|r| ACTIONABLE.contains(&r))
}

/// `_public_line`: one short line of plain, printable text that holds no secret redact() would scrub.
pub fn public_line(value: &Value, limit: usize) -> bool {
    match value {
        Value::String(s) => public_line_str(s, limit),
        _ => false,
    }
}

/// `_public_line` for a string.
pub fn public_line_str(value: &str, limit: usize) -> bool {
    let n = len(value);
    0 < n && n <= limit && !strip(value).is_empty() && is_printable(value) && redact(value, &[]) == value
}

/// `_search_field`: an ordinary named search field. Unknown focus, a dialog, or a credential-like alias rules out
/// recording the whole task, including its request. Checked again against the live field.
pub fn search_field(el: &Value) -> bool {
    SafetyGate::fast_field(el)
        && (role_of(el) == Some("AXSearchField") || casefold(&element_name(el)).contains("search"))
}

/// `str.isalpha()`.
fn isalpha(word: &str) -> bool {
    !word.is_empty() && word.chars().all(|c| letter_script(c).is_some())
}

/// `_word`: the request's `index`-th word (from 1), when it is a plain search term. `index` is any JSON value; only
/// an int (not a bool) counts.
pub fn word(request: &str, index: Option<&Value>) -> Result<String, String> {
    let words = split(request);
    let i = match index {
        Some(Value::Number(n)) if n.is_i64() || n.is_u64() => n.as_i64(),
        _ => None,
    };
    let Some(i) = i.filter(|&i| 1 <= i && (i as usize) <= words.len()) else {
        return Err("invalid routine word".into());
    };
    let w = words[i as usize - 1];
    if len(w) > 40 || !isalpha(w) || !fast_name_ok(w) {
        return Err("not a plain search term".into());
    }
    Ok(w.to_string())
}

/// `_valid_goal`: a public request and target, and a request that names nothing sensitive.
pub fn valid_goal(request: &Value, target: &Value) -> bool {
    public_line(request, 512)
        && public_line(target, 256)
        && !readings(request.as_str().unwrap_or(""))
            .iter()
            .any(|r| SENSITIVE_FIELD.is_search(r))
}

/// One step: `action` is "press", "focus", "type" or "plan"; a plan step may keep the element as a hint.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Step {
    pub action: String,
    pub role: String,
    pub label: String,
    /// For "type": which word of the request (from 1).
    pub word: Option<i64>,
}

impl Step {
    /// `Step(action, role, label, word)`.
    pub fn new(
        action: impl Into<String>,
        role: impl Into<String>,
        label: impl Into<String>,
        word: Option<i64>,
    ) -> Step {
        Step {
            action: action.into(),
            role: role.into(),
            label: label.into(),
            word,
        }
    }

    /// `Step("plan")`.
    pub fn plan() -> Step {
        Step::new("plan", "", "", None)
    }

    pub fn payload(&self) -> Value {
        if self.action == "plan" && self.role.is_empty() {
            return json!({"action": "plan"});
        }
        let mut out = Map::new();
        out.insert("action".into(), json!(self.action));
        out.insert("role".into(), json!(self.role));
        out.insert("label".into(), json!(self.label));
        if let Some(w) = self.word {
            out.insert("word".into(), json!(w));
        }
        Value::Object(out)
    }

    /// `Step.read(data, request)`: a saved step, checked as strictly as a new one.
    pub fn read(data: &Value, request: &str) -> Result<Step, String> {
        if *data == json!({"action": "plan"}) {
            return Ok(Step::plan());
        }
        let Some(d) = data.as_object() else {
            return Err("invalid routine step".into());
        };
        let action = d.get("action").and_then(Value::as_str);
        let role = d.get("role").and_then(Value::as_str);
        let (Some(action), Some(role)) = (action.filter(|a| ["press", "focus", "type", "plan"].contains(a)), role)
        else {
            return Err("invalid routine action or role".into());
        };
        if !ACTIONABLE.contains(&role) {
            return Err("invalid routine action or role".into());
        }
        let label = d.get("label").unwrap_or(&Value::Null);
        if !public_line(label, 200) {
            return Err("invalid routine label".into());
        }
        let label = label.as_str().unwrap_or_default();
        let raw_word = d.get("word");
        let mut step = Step::new(action, role, label, None);
        if action == "type" {
            if !search_field(&json!({"role": role, "title": label})) {
                return Err("not a search field".into());
            }
            word(request, raw_word)?;
            step.word = raw_word.and_then(Value::as_i64);
        } else if d.contains_key("word") {
            return Err("unexpected routine word".into());
        }
        if *data != step.payload() {
            return Err("unexpected routine field".into());
        }
        Ok(step)
    }

    /// Rebuild an element command for exactly one enabled target in this frame. Err when the step types a word the
    /// request does not have as a plain search term.
    pub fn resolve(&self, table: &ElementTable, request: &str) -> Result<Option<Command>, String> {
        if self.action == "plan" || table.truncated {
            return Ok(None);
        }
        let matches: Vec<(i64, &Value)> = table
            .elements()
            .filter(|(_, el)| role_of(el) == Some(self.role.as_str()) && element_name(el) == self.label)
            .collect();
        let [(n, el)] = matches[..] else {
            return Ok(None);
        };
        if el.get("enabled") == Some(&Value::Bool(false)) || !element_dialog(el).is_empty() {
            return Ok(None);
        }
        let mut line = format!("{} #{n}", self.action);
        if self.action == "type" {
            if !search_field(el) {
                return Ok(None);
            }
            let w = self.word.map(Value::from);
            line.push(' ');
            line.push_str(&quote(&word(request, w.as_ref())?));
        }
        Ok(
            match parse_line(
                &line,
                Some(table.width),
                Some(table.height),
                0,
                Some(table.as_elements()),
            ) {
                Some(Parsed::Command(c)) => Some(c),
                _ => None,
            },
        )
    }
}

/// A saved routine: the request, the target app and its steps.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Routine {
    pub request: String,
    pub target: String,
    pub steps: Vec<Step>,
}

impl Routine {
    pub fn payload(&self) -> Value {
        json!({
            "request": self.request,
            "target": self.target,
            "steps": self.steps.iter().map(Step::payload).collect::<Vec<_>>(),
        })
    }

    /// `Routine.read(data)`.
    pub fn read(data: &Value) -> Result<Routine, String> {
        let invalid = || Err("invalid routine".to_string());
        let Some(d) = data.as_object() else {
            return invalid();
        };
        if d.len() != 3 || !["request", "target", "steps"].iter().all(|k| d.contains_key(*k)) {
            return invalid();
        }
        let (request, target, steps) = (&d["request"], &d["target"], &d["steps"]);
        if !valid_goal(request, target) {
            return invalid();
        }
        let Some(steps) = steps.as_array().filter(|s| (1..=MAX_STEPS).contains(&s.len())) else {
            return invalid();
        };
        let request = request.as_str().unwrap_or_default().to_string();
        let steps = steps
            .iter()
            .map(|s| Step::read(s, &request))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Routine {
            request,
            target: target.as_str().unwrap_or_default().to_string(),
            steps,
        })
    }
}

/// The steps of a task as it runs, from the lines the client acknowledged.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Recording {
    pub request: String,
    pub target: String,
    pub steps: Vec<Step>,
    pub eligible: bool,
}

impl Recording {
    pub fn new(request: impl Into<String>, target: impl Into<String>) -> Recording {
        Recording {
            request: request.into(),
            target: target.into(),
            steps: vec![],
            eligible: true,
        }
    }

    /// Note one line the client acknowledged; `hit` is the table element under a pixel line.
    pub fn acknowledge(&mut self, cmd: &Command, hit: Option<&Value>) {
        if !self.eligible || !MUTATING.contains(&cmd.verb.as_str()) {
            return;
        }
        if self.steps.len() >= MAX_STEPS || cmd.verb == "type" || cmd.args.contains_key("dictation_id") {
            self.eligible = false; // do not save a partial task or typing into unknown focus
            return;
        }
        let mut el = present(command_element(cmd));
        let mut action = match el {
            Some(_) => cmd.verb.strip_prefix("el_").unwrap_or(&cmd.verb).to_string(),
            None => "plan".to_string(),
        };
        if hit.is_some() {
            el = present(hit);
        }
        if cmd.verb == "click"
            && cmd.args.get("button") == Some(&json!("left"))
            && cmd.args.get("count") == Some(&json!(1))
        {
            el = present(hit);
            action = "press".into();
        }
        let mut word_at = None;
        if cmd.verb == "el_type" {
            // Refer to a word the user supplied. Never copy the model's typed text.
            if el.is_none_or(|e| !search_field(e)) {
                self.eligible = false;
                return;
            }
            let text = cmd.args.get("text").and_then(Value::as_str).unwrap_or_default();
            let Some(i) = split(&self.request).iter().position(|w| *w == text) else {
                self.eligible = false;
                return;
            };
            let i = i as i64 + 1;
            if word(&self.request, Some(&json!(i))).is_err() {
                self.eligible = false;
                return;
            }
            word_at = Some(i);
        }
        match el {
            Some(e) if actionable(e) && !element_name(e).is_empty() && element_dialog(e).is_empty() => {
                self.steps.push(Step::new(
                    action,
                    role_of(e).unwrap_or_default(),
                    element_name(e),
                    word_at,
                ));
            }
            // never reuse bare coordinates or key sequences
            _ => self.steps.push(Step::plan()),
        }
    }

    /// The routine to offer for saving once the task ended with `status`, or None.
    pub fn candidate(&self, status: &str) -> Option<Routine> {
        if status != "done"
            || !self.eligible
            || self.steps.is_empty()
            || !valid_goal(&json!(self.request), &json!(self.target))
        {
            return None;
        }
        if !self
            .steps
            .iter()
            .filter(|s| !s.role.is_empty())
            .all(|s| public_line_str(&s.label, 200))
        {
            return None;
        }
        Some(Routine {
            request: self.request.clone(),
            target: self.target.clone(),
            steps: self.steps.clone(),
        })
    }
}
