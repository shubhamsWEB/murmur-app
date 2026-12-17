//! Port of src/starling/mcp/__init__.py (Starling, MIT).
//!
//! The MCP tools: what an MCP client (an agent in another app) can ask of the session. The Python serves them with
//! FastMCP over stdio or local HTTP; here they are what a server answers with, transport left to the app (Murmur has
//! its own MCP server): [`tools`] is FastMCP's tool list exactly as the Python builds it (from `mcp_tools.json`,
//! recorded from the Python), and [`call_tool`] validates arguments as FastMCP and pydantic do, calls the session
//! through a [`McpBridge`], and shapes the result as FastMCP does (content blocks, plus structured content for the
//! tools that return lists). [`Bridge`] is the Python's `Bridge`: the session of the one connected app, or a local
//! session when none is connected. [`http_token`] / [`authorized`] are the local HTTP transport's bearer check.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};

use starling_pycompat::text::{is_printable, strip};
use serde_json::{Map, Value, json};

use crate::server::session::Session;
use crate::telemetry::{dumps_ordered, dumps_with};

/// FastMCP's tool list (name, description, inputSchema, outputSchema), as the Python builds it.
pub const TOOLS_JSON: &str = include_str!("mcp_tools.json");

/// The MCP server's name.
pub const SERVER_NAME: &str = "starling";
/// The input modes a tool may name.
pub const MODES: [&str; 4] = ["dry-run", "background", "drive", "guide"];

pub fn tools() -> Vec<Value> {
    serde_json::from_str(TOOLS_JSON).unwrap_or_default()
}

/// A boxed future.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Where the tools' operations go (the Python's `Bridge.call(op, **args)`): Ok(value), or Err(the exception's text).
pub trait McpBridge: Send + Sync {
    fn call<'a>(&'a self, op: &'a str, args: Map<String, Value>) -> BoxFuture<'a, Result<Value, String>>;
}

/// The Python's `Bridge`: the connected app's session (the brain's control endpoint: exactly one may be connected),
/// else a local session of its own (`Session(load_config())`), kept until an app connects again.
pub struct Bridge {
    /// The sessions of the connected apps (`Hub.sessions`).
    pub sessions: Arc<dyn Fn() -> Vec<Session> + Send + Sync>,
    /// Makes the local session when no app is connected.
    pub make_local: Arc<dyn Fn() -> Session + Send + Sync>,
    local: Mutex<Option<Session>>,
}

impl Bridge {
    pub fn new(
        sessions: Arc<dyn Fn() -> Vec<Session> + Send + Sync>,
        make_local: Arc<dyn Fn() -> Session + Send + Sync>,
    ) -> Bridge {
        Bridge {
            sessions,
            make_local,
            local: Mutex::new(None),
        }
    }

    pub async fn close(&self) {
        let local = self.local.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(s) = local {
            s.close().await;
        }
    }
}

impl McpBridge for Bridge {
    fn call<'a>(&'a self, op: &'a str, args: Map<String, Value>) -> BoxFuture<'a, Result<Value, String>> {
        Box::pin(async move {
            let sessions = (self.sessions)();
            match sessions.len() {
                0 => {} // offline: the local session answers
                1 => {
                    // `Hub.control`: a ValueError (and its subclasses) keeps its text, anything else is a plain
                    // failure.
                    let out = sessions[0].call(op, &args).await.map_err(|e| {
                        if ["ValueError", "MissingKey", "DryRunOnly", "JSONDecodeError"].contains(&e.name.as_str()) {
                            e.message
                        } else {
                            "control request failed".to_string()
                        }
                    });
                    if out.is_ok() {
                        self.close().await;
                    }
                    return out;
                }
                _ => return Err("connect only one app for MCP control".into()),
            }
            let local = {
                let mut slot = self.local.lock().unwrap_or_else(|e| e.into_inner());
                slot.get_or_insert_with(|| (self.make_local)()).clone()
            };
            local.call(op, &args).await.map_err(|e| e.message)
        })
    }
}

/// What a tool call returns: MCP content blocks, and structured content for the tools with an output schema.
#[derive(Debug, Clone, PartialEq)]
pub struct ToolResult {
    pub content: Vec<Value>,
    pub structured: Option<Value>,
}

/// FastMCP's ToolError text: `Error executing tool <name>: <why>`.
fn tool_error(name: &str, why: &str) -> String {
    format!("Error executing tool {name}: {why}")
}

/// pydantic's first line for invalid arguments (or output).
fn validation(name: &str, errors: usize, what: &str) -> String {
    let s = if errors == 1 { "" } else { "s" };
    tool_error(name, &format!("{errors} validation error{s} for {name}{what}"))
}

/// `pydantic_core.to_json(value, indent=2)`: JSON with two-space indents, non-ASCII as is.
pub fn to_json(value: &Value) -> String {
    dumps_with(value, false, Some(2))
}

/// FastMCP's `_convert_to_content`: a list is its items' blocks, a string one text block, anything else its JSON.
pub fn convert_to_content(result: &Value) -> Vec<Value> {
    match result {
        Value::Null => vec![],
        Value::Array(items) => items.iter().flat_map(convert_to_content).collect(),
        Value::String(s) => vec![json!({"type": "text", "text": s})],
        other => vec![json!({"type": "text", "text": to_json(other)})],
    }
}

/// FastMCP's `pre_parse_json` for a parameter that is not a plain string: a JSON text that is not itself a string
/// or a number becomes its value.
fn pre_parse(v: &Value) -> Value {
    if let Value::String(s) = v
        && let Ok(parsed) = crate::providers::pyjson::loads(s)
    {
        use crate::providers::pyjson::Py;
        if !matches!(
            parsed,
            Py::Str(_) | Py::Int(_) | Py::BigInt(_) | Py::Float(_) | Py::Bool(_)
        ) {
            return crate::providers::pyjson::to_value(&parsed);
        }
    }
    v.clone()
}

/// pydantic's lax `int`: an int, a bool, a float without a fraction, or a string of one.
fn lax_int(v: &Value) -> Option<i64> {
    match v {
        Value::Bool(b) => Some(i64::from(*b)),
        Value::Number(n) => n.as_i64().or_else(|| {
            n.as_f64()
                .filter(|f| f.fract() == 0.0 && f.is_finite() && f.abs() < 9.2e18)
                .map(|f| f as i64)
        }),
        Value::String(s) => strip(s).parse::<i64>().ok(),
        _ => None,
    }
}

fn str_list(v: &Value) -> Option<Vec<Value>> {
    match v {
        Value::Array(a) if a.iter().all(Value::is_string) => Some(a.clone()),
        _ => None,
    }
}

/// `Decision`: (the model's fields with None for the optional ones, errors).
fn decision(q: &Value) -> (Value, usize) {
    let Value::Object(q) = q else {
        return (Value::Null, 1);
    };
    let mut errors = 0;
    let mut text = |k: &str| match q.get(k) {
        Some(Value::String(s)) => json!(s),
        _ => {
            errors += 1;
            Value::Null
        }
    };
    let name = text("name");
    let instructions = text("instructions");
    let kind = match q.get("kind").and_then(Value::as_str) {
        Some(k @ ("predicate" | "choice" | "score")) => json!(k),
        _ => {
            errors += 1;
            Value::Null
        }
    };
    let options = match q.get("options") {
        None | Some(Value::Null) => Value::Null,
        Some(o) => match str_list(o) {
            Some(l) => Value::Array(l),
            None => {
                errors += 1;
                Value::Null
            }
        },
    };
    let levels = match q.get("levels") {
        None | Some(Value::Null) => Value::Null,
        Some(l) => match lax_int(l) {
            Some(n) if (2..=10).contains(&n) => json!(n),
            _ => {
                errors += 1;
                Value::Null
            }
        },
    };
    (
        json!({"name": name, "kind": kind, "instructions": instructions, "options": options, "levels": levels}),
        errors,
    )
}

/// The `observe` text: `json.dumps(data)` without the JPEG, in the session's field order.
fn observe_text(data: &Map<String, Value>) -> String {
    let mut items: Vec<(String, Value)> = vec![];
    for k in ["seq", "label", "mode", "tasks"] {
        if let Some(v) = data.get(k) {
            items.push((k.into(), v.clone()));
        }
    }
    for (k, v) in data {
        if !["jpeg", "seq", "label", "mode", "tasks"].contains(&k.as_str()) {
            items.push((k.clone(), v.clone()));
        }
    }
    dumps_ordered(&items)
}

/// `call_tool(name, arguments)`: Err is the ToolError's text (its first line for invalid arguments).
pub async fn call_tool(bridge: &dyn McpBridge, name: &str, args: &Map<String, Value>) -> Result<ToolResult, String> {
    let get = |k: &str| args.get(k);
    let mut errors = 0;
    let mut call_args = Map::new();
    let op: &str;
    let mut output: Option<fn(&Value) -> bool> = None;
    match name {
        "starling_observe" => op = "observe",
        "starling_run_task" => {
            op = "run_task";
            match get("text") {
                Some(Value::String(t)) => {
                    call_args.insert("text".into(), json!(t));
                }
                _ => errors += 1,
            }
            match get("mode").map(pre_parse) {
                None | Some(Value::Null) => {
                    call_args.insert("mode".into(), Value::Null);
                }
                Some(Value::String(m)) if MODES.contains(&m.as_str()) => {
                    call_args.insert("mode".into(), json!(m));
                }
                Some(_) => errors += 1,
            }
            for k in ["provider", "decider"] {
                match get(k).map(pre_parse) {
                    None | Some(Value::Null) => {
                        call_args.insert(k.into(), Value::Null);
                    }
                    Some(Value::String(v)) => {
                        call_args.insert(k.into(), json!(v));
                    }
                    Some(_) => errors += 1,
                }
            }
        }
        "starling_task_status" => {
            op = "task_status";
            match get("id").map(pre_parse).as_ref().and_then(lax_int) {
                Some(id) => {
                    call_args.insert("id".into(), json!(id));
                }
                None => errors += 1,
            }
        }
        "starling_tasks" => {
            op = "tasks";
            output = Some(|v| matches!(v, Value::Array(a) if a.iter().all(Value::is_object)));
        }
        "starling_act" | "starling_point" => {
            op = "act";
            output = Some(|v| str_list(v).is_some());
            if name == "starling_act" {
                match get("lines").map(pre_parse).as_ref().and_then(str_list) {
                    Some(lines) => {
                        call_args.insert("lines".into(), Value::Array(lines));
                    }
                    None => errors += 1,
                }
            } else {
                match get("instruction") {
                    Some(Value::String(i)) => {
                        let quoted = i.replace('\\', "\\\\").replace('"', "\\\"");
                        call_args.insert("lines".into(), json!([format!("point \"{quoted}\"")]));
                    }
                    _ => errors += 1,
                }
            }
        }
        "starling_decide" => {
            op = "decide";
            output = Some(|v| matches!(v, Value::Array(a) if a.iter().all(Value::is_object)));
            match get("questions").map(pre_parse) {
                Some(Value::Array(qs)) => {
                    let mut out = vec![];
                    for q in &qs {
                        let (d, e) = decision(q);
                        errors += e;
                        out.push(d);
                    }
                    call_args.insert("questions".into(), Value::Array(out));
                }
                _ => errors += 1,
            }
        }
        "starling_stop" => op = "stop",
        "starling_set_mode" => {
            op = "set_mode";
            match get("mode").map(pre_parse) {
                Some(Value::String(m)) if MODES.contains(&m.as_str()) => {
                    call_args.insert("mode".into(), json!(m));
                }
                _ => errors += 1,
            }
        }
        _ => return Err(format!("Unknown tool: {name}")),
    }
    if errors > 0 {
        return Err(validation(name, errors, "Arguments"));
    }
    let result = bridge.call(op, call_args).await.map_err(|e| tool_error(name, &e))?;
    if name == "starling_observe" {
        let Value::Object(mut data) = result else {
            return Err(tool_error(name, "'jpeg'"));
        };
        let jpeg = data.remove("jpeg").ok_or_else(|| tool_error(name, "'jpeg'"))?;
        return Ok(ToolResult {
            content: vec![
                json!({"type": "text", "text": observe_text(&data)}),
                json!({"type": "image", "data": jpeg, "mimeType": "image/jpeg"}),
            ],
            structured: None,
        });
    }
    let content = convert_to_content(&result);
    match output {
        None => Ok(ToolResult {
            content,
            structured: None,
        }),
        Some(valid) if valid(&result) => Ok(ToolResult {
            content,
            structured: Some(json!({ "result": result })),
        }),
        Some(_) => Err(validation(name, 1, "Output")),
    }
}

/// `LocalHTTP`'s token rule: STARLING_MCP_TOKEN must be 32+ printable ASCII characters without spaces. Ok: the
/// `Authorization` value a request must carry.
pub fn http_token(token: &str) -> Result<String, String> {
    if token.chars().count() < 32 || !token.is_ascii() || !is_printable(token) || token.contains(' ') {
        return Err("Set STARLING_MCP_TOKEN to a random token (32+ printable ASCII characters, no spaces)".into());
    }
    Ok(format!("Bearer {token}"))
}

/// The bearer check: exactly one `Authorization` header (any case), equal to `expected` (compared in constant
/// time, `hmac.compare_digest`).
pub fn authorized(headers: &[(&[u8], &[u8])], expected: &str) -> bool {
    let values: Vec<&[u8]> = headers
        .iter()
        .filter(|(k, _)| k.eq_ignore_ascii_case(b"authorization"))
        .map(|(_, v)| *v)
        .collect();
    if values.len() != 1 {
        return false;
    }
    let (a, b) = (values[0], expected.as_bytes());
    let mut diff = (a.len() ^ b.len()) as u8 | u8::from(a.len() != b.len());
    for i in 0..a.len().max(b.len()) {
        diff |= a.get(i).copied().unwrap_or(0) ^ b.get(i).copied().unwrap_or(0);
    }
    diff == 0
}

/// `run(http)`'s address rule: local HTTP only on 127.0.0.1. Ok: (host, port).
pub fn http_address(http: &str) -> Result<(String, u16), String> {
    let (host, port) = http
        .rsplit_once(':')
        .ok_or("not enough values to unpack (expected 2, got 1)")?;
    if host != "127.0.0.1" {
        return Err("MCP HTTP requires 127.0.0.1".into());
    }
    let port = strip(port).parse::<u16>().map_err(|_| {
        format!(
            "invalid literal for int() with base 10: {}",
            starling_pycompat::text::repr(port)
        )
    })?;
    Ok((host.to_string(), port))
}
