//! Port of src/starling/providers/gemini_computer_use.py (Starling, MIT).
//!
//! Google Gemini Computer Use provider (`streamGenerateContent` SSE). Calls a Gemini computer-use model (default
//! `gemini-4-neon`) with the native `computerUse` tool enabled for `ENVIRONMENT_DESKTOP`, maps the model's normalized
//! 0-999 grid coordinates into screenshot pixel space, and streams command lines as each action arrives.
//!
//! Unknown or unsupported actions (and blocked/unconfirmed safety decisions) become `say "..."` lines and are never
//! silently dropped.
//!
//! The model's arguments are read as `json.loads` gives them (`providers::pyjson::Py`), so a wrong type is handled as
//! the Python handles it (its `repr` in the `say` line, `str()` where the Python calls it).

use std::sync::Mutex;

use futures_util::StreamExt;
use serde_json::Value;

use crate::commands::{MAX_TYPE_CHARS, MAX_WAIT_MS};
use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, TimingCell, ToolSpec, api_key,
    text_stream,
};
use crate::providers::gemini::{_drop_thinking_for_retry, default_thinking};
use crate::providers::http::sse_json;
use crate::providers::pyjson::{self, Py, PyDict, PyErr, py_repr, py_str};
use starling_pycompat::text::{lower, repr as str_repr, split, strip};

pub const DEFAULT_MODEL: &str = "gemini-4-neon";
pub const DEFAULT_BASE_URL: &str = "https://generativelanguage.googleapis.com/v1beta";
pub const DEFAULT_ENVIRONMENT: &str = "ENVIRONMENT_DESKTOP";
pub const GRID_SIZE: i64 = 1000;
pub const DEFAULT_SCROLL_MAGNITUDE: i64 = 300;

/// Extra key aliases emitted by Gemini Computer Use (X11 / Playwright / W3C names) mapped into canonical key names.
pub const GEMINI_KEY_ALIASES: &[(&str, &str)] = &[
    ("control_l", "control"),
    ("control_r", "rightcontrol"),
    ("ctrl_l", "control"),
    ("ctrl_r", "rightcontrol"),
    ("shift_l", "shift"),
    ("shift_r", "rightshift"),
    ("alt_l", "option"),
    ("alt_r", "rightoption"),
    ("option_l", "option"),
    ("option_r", "rightoption"),
    ("super_l", "cmd"),
    ("super_r", "rightcmd"),
    ("meta_l", "cmd"),
    ("meta_r", "rightcmd"),
    ("command_l", "cmd"),
    ("command_r", "rightcmd"),
    ("caps_lock", "capslock"),
    ("arrow_left", "left"),
    ("arrow_right", "right"),
    ("arrow_up", "up"),
    ("arrow_down", "down"),
    ("kp_enter", "return"),
    ("linefeed", "return"),
    ("prior", "pageup"),
    ("next", "pagedown"),
    ("bracketleft", "["),
    ("bracketright", "]"),
    ("apostrophe", "'"),
    ("grave", "`"),
    ("audio_raise_volume", "volumeup"),
    ("audio_lower_volume", "volumedown"),
    ("audio_mute", "mute"),
];

fn win32() -> bool {
    crate::platforms::sys_platform() == "win32"
}

/// Encode text as a double-quoted single-line argument for the command grammar.
pub fn quote_arg(text: &str) -> String {
    let escaped = text
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace("\r\n", "\n")
        .replace('\r', "\n")
        .replace('\n', "\\n")
        .replace('\t', "\\t");
    format!("\"{escaped}\"")
}

pub fn format_say(text: &str) -> String {
    let cleaned = split(strip(text)).join(" ");
    format!(
        "say {}",
        quote_arg(if cleaned.is_empty() { "action noted" } else { &cleaned })
    )
}

/// `float(value)` of a finite int or float (not a bool); the ValueError's message otherwise.
fn finite(value: &Py, what: &str) -> Result<f64, String> {
    let x = match value {
        Py::Int(i) => Some(*i as f64),
        Py::BigInt(s) => s.parse::<f64>().ok(),
        Py::Float(f) => Some(*f),
        _ => None,
    };
    match x {
        Some(x) if x.is_finite() => Ok(x),
        _ => Err(format!("invalid {what}: {}", py_repr(value))),
    }
}

/// Map a normalized 0-999 coordinate to `[0, size - 1]` screenshot pixels.
pub fn denormalize_coord(value: &Py, size: i64) -> Result<i64, String> {
    if size <= 0 {
        return Err(format!("screenshot dimension must be positive, got {size}"));
    }
    let v = finite(value, "coordinate")?;
    let clamped = 0.0f64.max(((GRID_SIZE - 1) as f64).min(v));
    let px = ((clamped / GRID_SIZE as f64) * size as f64) as i64;
    Ok(px.clamp(0, size - 1))
}

/// Map a normalized `(x, y)` pair on the 0-999 grid to screenshot pixels.
pub fn denormalize_point(x: &Py, y: &Py, width: i64, height: i64) -> Result<(i64, i64), String> {
    Ok((denormalize_coord(x, width)?, denormalize_coord(y, height)?))
}

/// Map a 0-999 scroll magnitude into positive screenshot pixels.
pub fn denormalize_magnitude(magnitude: &Py, axis_size: i64) -> Result<i64, String> {
    if axis_size <= 0 {
        return Err(format!("axis dimension must be positive, got {axis_size}"));
    }
    let v = finite(magnitude, "scroll magnitude")?;
    let clamped = 0.0f64.max((GRID_SIZE as f64).min(v.abs()));
    Ok(1.max(((clamped / GRID_SIZE as f64) * axis_size as f64).round_ties_even() as i64))
}

/// Normalize a Gemini Computer Use key name to the brain's key names.
pub fn normalize_gemini_key(raw: &str) -> Option<String> {
    if raw == " " {
        return Some("space".into());
    }
    let token = lower(strip(raw));
    if token.is_empty() {
        return None;
    }
    if token == "delete" {
        // X11 / Playwright `Delete` is forward delete; macOS Backspace is `BackSpace`.
        return Some("forwarddelete".into());
    }
    let token = GEMINI_KEY_ALIASES
        .iter()
        .find(|(k, _)| *k == token)
        .map_or(token.clone(), |(_, v)| v.to_string());
    let key = crate::act::keys::normalize_key(&token)?;
    // The adapter emits a command line that the parser will normalize again.
    Some(if win32() && key == "delete" {
        "backspace".into()
    } else {
        key
    })
}

fn extract_xy(args: &PyDict, width: i64, height: i64, x_key: &str, y_key: &str) -> Option<(i64, i64)> {
    let (x, y) = (args.get(x_key)?, args.get(y_key)?);
    denormalize_point(x, y, width, height).ok()
}

fn xy(args: &PyDict, width: i64, height: i64) -> Option<(i64, i64)> {
    extract_xy(args, width, height, "x", "y")
}

fn unsupported_say(name: &str, args: &PyDict, detail: &str) -> String {
    let mut bits = vec![format!("Unsupported Gemini action {name}")];
    if !detail.is_empty() {
        bits.push(detail.to_string());
    }
    if let Some(Py::Str(intent)) = args.get("intent")
        && !strip(intent).is_empty()
    {
        bits.push(format!("intent: {}", strip(intent)));
    }
    format_say(&bits.join("; "))
}

/// `str(data.get(key, default)).strip().lower()`.
fn word(data: &PyDict, key: &str, default: &str) -> String {
    lower(strip(&data.get(key).map_or(default.to_string(), py_str)))
}

/// `str(key)` of a key name the model sent, or None when it is no str.
fn key_of(raw: Option<&Py>) -> Option<String> {
    match raw {
        Some(Py::Str(s)) => normalize_gemini_key(s),
        _ => None,
    }
}

fn repr_opt(v: Option<&Py>) -> String {
    v.map_or("None".into(), py_repr)
}

/// Convert one Gemini Computer Use function call into command lines.
pub fn action_to_lines(
    name: &str,
    args: Option<&Py>,
    width: i64,
    height: i64,
    require_confirmation_blocks: bool,
) -> Vec<String> {
    let action = lower(strip(name));
    let empty = PyDict::new();
    let data: &PyDict = match args {
        Some(Py::Dict(d)) => d,
        _ => &empty,
    };
    let unsupported = |detail: &str| vec![unsupported_say(&action, data, detail)];

    // Honor Gemini Computer Use safety decisions before emitting any action.
    if let Some(Py::Dict(safety)) = data.get("safety_decision") {
        let decision = word(safety, "decision", "");
        let explanation = strip(&match safety.get("explanation") {
            Some(v) if v.truthy() => py_str(v),
            _ => String::new(),
        })
        .to_string();
        if decision == "blocked" {
            let msg = if explanation.is_empty() {
                format!("Blocked action {action}")
            } else {
                format!("Blocked action {action}: {explanation}")
            };
            return vec![format_say(&msg)];
        }
        if decision == "require_confirmation" && require_confirmation_blocks {
            let msg = if explanation.is_empty() {
                format!("Confirmation required for {action}")
            } else {
                format!("Confirmation required for {action}: {explanation}")
            };
            return vec![format_say(&msg)];
        }
    }

    let point_line = |verb: &str, tail: &str| match xy(data, width, height) {
        Some((x, y)) => vec![format!("{verb} {x} {y}{tail}")],
        None => unsupported("missing or invalid x/y"),
    };
    match action.as_str() {
        "click" | "click_at" => return point_line("click", ""),
        "double_click" => return point_line("double", ""),
        "triple_click" => return point_line("click", " left x3"),
        "right_click" => return point_line("click", " right"),
        "middle_click" => return point_line("click", " middle"),
        "move" | "hover_at" => return point_line("move", ""),
        _ => {}
    }

    if action == "drag_and_drop" {
        let start = extract_xy(data, width, height, "start_x", "start_y").or_else(|| xy(data, width, height));
        let end = extract_xy(data, width, height, "end_x", "end_y")
            .or_else(|| extract_xy(data, width, height, "destination_x", "destination_y"));
        let (Some(s), Some(e)) = (start, end) else {
            return unsupported("missing or invalid drag coordinates");
        };
        return vec![format!("drag {} {} {} {}", s.0, s.1, e.0, e.1)];
    }

    if matches!(action.as_str(), "scroll" | "scroll_at" | "scroll_document") {
        let centre = || denormalize_point(&Py::Int(500), &Py::Int(500), width, height);
        let pt = if action == "scroll_document" && !data.contains_key("x") && !data.contains_key("y") {
            centre()
        } else {
            match xy(data, width, height) {
                Some(p) => Ok(p),
                None => centre(),
            }
        };
        // denormalize_point(500, 500, ...) only fails for a size <= 0, which Python raises out of the call.
        let pt = match pt {
            Ok(p) => p,
            Err(e) => return unsupported(&e),
        };
        let direction = word(data, "direction", "down");
        let raw_mag = data
            .get("magnitude_in_pixels")
            .or_else(|| data.get("magnitude"))
            .cloned()
            .unwrap_or(Py::Int(DEFAULT_SCROLL_MAGNITUDE));
        let delta = match direction.as_str() {
            "down" => denormalize_magnitude(&raw_mag, height).map(|m| (0, m)),
            "up" => denormalize_magnitude(&raw_mag, height).map(|m| (0, -m)),
            "right" => denormalize_magnitude(&raw_mag, width).map(|m| (m, 0)),
            "left" => denormalize_magnitude(&raw_mag, width).map(|m| (-m, 0)),
            _ => return unsupported(&format!("unknown scroll direction {}", str_repr(&direction))),
        };
        return match delta {
            Ok((dx, dy)) => vec![format!("scroll {} {} {dx} {dy}", pt.0, pt.1)],
            Err(e) => unsupported(&e),
        };
    }

    if action == "type" || action == "type_text_at" {
        let mut lines = vec![];
        if data.contains_key("x") && data.contains_key("y") {
            match xy(data, width, height) {
                Some((x, y)) => lines.push(format!("click {x} {y}")),
                None => return unsupported("invalid x/y for type"),
            }
        }
        if data.get("clear_before_typing").is_some_and(Py::truthy) {
            lines.push(if win32() { "press ctrl+a" } else { "press cmd+a" }.to_string());
            lines.push("press delete".into());
        }
        if let Some(Py::Str(text)) = data.get("text")
            && !text.is_empty()
        {
            let chars: Vec<char> = text.chars().collect();
            for chunk in chars.chunks(MAX_TYPE_CHARS) {
                lines.push(format!("type {}", quote_arg(&chunk.iter().collect::<String>())));
            }
        }
        if data.get("press_enter").is_some_and(Py::truthy) {
            lines.push("press return".into());
        }
        if lines.is_empty() {
            return unsupported("empty type text");
        }
        return lines;
    }

    if matches!(action.as_str(), "press_key" | "key_down" | "key_up") {
        let raw = data.get("key");
        let Some(norm) = key_of(raw) else {
            return unsupported(&format!("unknown key {}", repr_opt(raw)));
        };
        let verb = match action.as_str() {
            "press_key" => "press",
            "key_down" => "hold",
            _ => "release",
        };
        return vec![format!("{verb} {norm}")];
    }

    if action == "hotkey" || action == "key_combination" {
        let raw = data.get("keys");
        let parts: Vec<String> = match raw {
            Some(Py::Str(s)) => s.split('+').filter(|p| !p.is_empty()).map(str::to_string).collect(),
            Some(Py::List(l)) => l.iter().map(py_str).collect(),
            _ => vec![],
        };
        if parts.is_empty() {
            return unsupported("missing keys");
        }
        let mut normalized = vec![];
        for p in &parts {
            match normalize_gemini_key(p) {
                Some(n) => normalized.push(n),
                None => {
                    return unsupported(&format!("unknown key {} in {}", str_repr(p), repr_opt(raw)));
                }
            }
        }
        return vec![format!("press {}", normalized.join("+"))];
    }

    if action == "wait" || action == "wait_5_seconds" {
        let raw = if action == "wait_5_seconds" {
            Py::Int(5)
        } else {
            data.get("seconds").cloned().unwrap_or(Py::Int(1))
        };
        let Ok(sec) = finite(&raw, "seconds") else {
            return unsupported(&format!("invalid seconds {}", py_repr(&raw)));
        };
        let ms = ((sec * 1000.0).round_ties_even() as i64).clamp(0, MAX_WAIT_MS);
        return vec![format!("wait {ms}")];
    }

    if action == "mouse_down" || action == "mouse_up" {
        // Map onto `hold mouse` / `release mouse`, moving first when Gemini gives a point (a move while the button is
        // held becomes a drag in the executor).
        let mut button = word(data, "button", "left");
        if !matches!(button.as_str(), "left" | "right" | "middle") {
            button = "left".into();
        }
        let mut lines = vec![];
        if data.contains_key("x") || data.contains_key("y") {
            match xy(data, width, height) {
                Some((x, y)) => lines.push(format!("move {x} {y}")),
                None => return unsupported("invalid x/y"),
            }
        }
        lines.push(if action == "mouse_down" {
            format!("hold mouse {button}")
        } else {
            "release mouse".into()
        });
        return lines;
    }

    // Known Gemini actions without a direct command grammar equivalent, plus any unknown action: always produce a
    // `say` line so nothing is silently dropped.
    let mut detail = vec![];
    if action == "long_press" {
        if let Some((x, y)) = xy(data, width, height) {
            detail.push(format!("at ({x}, {y})"));
        }
    } else if action == "navigate" {
        if let Some(Py::Str(url)) = data.get("url") {
            detail.push(format!("url={url}"));
        }
    } else if action == "open_app"
        && let Some(Py::Str(app)) = data.get("app_name")
    {
        detail.push(format!("app={app}"));
    }
    let name = if action.is_empty() { "unknown" } else { action.as_str() };
    vec![unsupported_say(name, data, &detail.join(", "))]
}

fn dict(items: Vec<(&str, Py)>) -> Py {
    Py::Dict(PyDict(items.into_iter().map(|(k, v)| (k.to_string(), v)).collect()))
}

fn s(text: &str) -> Py {
    Py::Str(text.to_string())
}

/// The request options beyond the messages.
#[derive(Clone, Debug, PartialEq)]
pub struct PayloadOptions {
    pub max_tokens: i64,
    pub environment: String,
    pub excluded_predefined_functions: Vec<String>,
    pub enable_prompt_injection_detection: Option<bool>,
    pub thinking_level: Option<String>,
}

impl Default for PayloadOptions {
    fn default() -> PayloadOptions {
        PayloadOptions {
            max_tokens: 800,
            environment: DEFAULT_ENVIRONMENT.into(),
            excluded_predefined_functions: vec![],
            enable_prompt_injection_detection: None,
            thinking_level: None,
        }
    }
}

/// Build a `streamGenerateContent` request body with the `computerUse` tool, in the Python's key order.
pub fn build_payload(messages: &[Message], images: &[Frame], tools: &[ToolSpec], o: &PayloadOptions) -> Py {
    let system_parts: Vec<&str> = messages
        .iter()
        .filter(|m| m.role == "system" && !m.content.is_empty())
        .map(|m| m.content.as_str())
        .collect();
    let mut contents: Vec<(String, Vec<Py>)> = messages
        .iter()
        .filter(|m| m.role != "system")
        .map(|m| {
            let role = if m.role == "assistant" { "model" } else { "user" };
            (role.to_string(), vec![dict(vec![("text", s(&m.content))])])
        })
        .collect();
    if !images.is_empty() {
        if contents.last().is_none_or(|(role, _)| role != "user") {
            contents.push(("user".into(), vec![]));
        }
        let mut parts: Vec<Py> = images
            .iter()
            .map(|f| {
                dict(vec![(
                    "inlineData",
                    dict(vec![("mimeType", s(f.mime())), ("data", s(&f.b64()))]),
                )])
            })
            .collect();
        let last = contents.last_mut().expect("a user turn");
        parts.append(&mut last.1);
        last.1 = parts;
    }
    if contents.is_empty() {
        contents.push((
            "user".into(),
            vec![dict(vec![(
                "text",
                s("Inspect the screen and choose the next action."),
            )])],
        ));
    }
    let mut cu = vec![("environment", s(&o.environment))];
    if !o.excluded_predefined_functions.is_empty() {
        cu.push((
            "excludedPredefinedFunctions",
            Py::List(o.excluded_predefined_functions.iter().map(|f| s(f)).collect()),
        ));
    }
    if let Some(b) = o.enable_prompt_injection_detection {
        cu.push(("enablePromptInjectionDetection", Py::Bool(b)));
    }
    let mut request_tools = vec![dict(vec![("computerUse", dict(cu))])];
    if !tools.is_empty() {
        let decls = tools
            .iter()
            .map(|t| {
                let mut d = vec![("name", s(&t.name)), ("description", s(&t.description))];
                let params = pyjson::from_value(&t.parameters);
                if params.truthy() {
                    d.push(("parameters", params));
                }
                dict(d)
            })
            .collect();
        request_tools.push(dict(vec![("functionDeclarations", Py::List(decls))]));
    }
    let mut gen_cfg = vec![("maxOutputTokens", Py::Int(o.max_tokens))];
    if let Some(level) = o.thinking_level.as_deref().filter(|l| !l.is_empty()) {
        gen_cfg.push(("thinkingConfig", dict(vec![("thinkingLevel", s(level))])));
    }
    let mut payload = vec![
        (
            "contents",
            Py::List(
                contents
                    .into_iter()
                    .map(|(role, parts)| dict(vec![("role", s(&role)), ("parts", Py::List(parts))]))
                    .collect(),
            ),
        ),
        ("tools", Py::List(request_tools)),
        ("generationConfig", dict(gen_cfg)),
    ];
    if !system_parts.is_empty() {
        payload.push((
            "systemInstruction",
            dict(vec![(
                "parts",
                Py::List(vec![dict(vec![("text", s(&system_parts.join("\n\n")))])]),
            )]),
        ));
    }
    dict(payload)
}

/// Provider that drives a Gemini Computer Use model and emits command lines.
pub struct GeminiComputerUseProvider {
    pub model: String,
    pub name: String,
    key: Option<String>,
    pub base_url: String,
    pub environment: String,
    pub default_width: i64,
    pub default_height: i64,
    pub excluded_predefined_functions: Vec<String>,
    pub enable_prompt_injection_detection: Option<bool>,
    /// The thinking level sent; dropped for good after a request that only worked without it.
    pub thinking_level: Mutex<Option<String>>,
    pub require_confirmation_blocks: bool,
    pub timing: TimingCell,
}

/// `thinking_level` as the constructor takes it: "auto" (the model's lowest-latency level), a level, or None.
#[derive(Clone, Debug, PartialEq)]
pub enum Thinking {
    Auto,
    Level(Option<String>),
}

impl GeminiComputerUseProvider {
    pub fn new(model: &str, api_key: Option<String>, base_url: &str) -> GeminiComputerUseProvider {
        Self::with_options(model, api_key, base_url, Thinking::Auto)
    }

    pub fn with_options(
        model: &str,
        api_key: Option<String>,
        base_url: &str,
        thinking: Thinking,
    ) -> GeminiComputerUseProvider {
        let model = if model.is_empty() { DEFAULT_MODEL } else { model };
        let model = model.strip_prefix("models/").unwrap_or(model).to_string();
        let base_url = if base_url.is_empty() {
            DEFAULT_BASE_URL
        } else {
            base_url
        };
        let thinking_level = match thinking {
            Thinking::Auto => default_thinking(&model)
                .and_then(|d| d.get("thinkingLevel").cloned())
                .and_then(|v| match v {
                    Value::String(s) => Some(s),
                    _ => None,
                }),
            Thinking::Level(l) => l,
        };
        GeminiComputerUseProvider {
            name: format!("gemini-computer-use:{model}"),
            model,
            key: api_key,
            base_url: base_url.trim_end_matches('/').to_string(),
            environment: DEFAULT_ENVIRONMENT.into(),
            default_width: 1280,
            default_height: 800,
            excluded_predefined_functions: vec![],
            enable_prompt_injection_detection: None,
            thinking_level: Mutex::new(thinking_level),
            require_confirmation_blocks: true,
            timing: TimingCell::new(),
        }
    }

    pub fn has_key(&self) -> bool {
        self.key.as_deref().is_some_and(|k| !k.is_empty())
    }

    pub fn thinking_level(&self) -> Option<String> {
        self.thinking_level.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn payload(&self, messages: &[Message], images: &[Frame], tools: &[ToolSpec], max_tokens: i64) -> Py {
        build_payload(
            messages,
            images,
            tools,
            &PayloadOptions {
                max_tokens,
                environment: self.environment.clone(),
                excluded_predefined_functions: self.excluded_predefined_functions.clone(),
                enable_prompt_injection_detection: self.enable_prompt_injection_detection,
                thinking_level: self.thinking_level(),
            },
        )
    }
}

/// `"".join(buf).strip()` as a `say` line, or None.
fn flush(buf: &mut Vec<String>) -> Option<String> {
    if buf.is_empty() {
        return None;
    }
    let combined = strip(&buf.concat()).to_string();
    buf.clear();
    if combined.is_empty() {
        None
    } else {
        Some(format_say(&combined) + "\n")
    }
}

fn get_or<'a>(v: &'a Py, key: &str, default: &'a Py) -> Result<&'a Py, PyErr> {
    Ok(v.get(key)?.unwrap_or(default))
}

impl Provider for GeminiComputerUseProvider {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        false
    }

    /// It denormalizes the 0-999 grid itself before emitting lines.
    fn coordinate_space(&self) -> Option<String> {
        Some("pixels".into())
    }

    fn timing(&self) -> Option<StreamTiming> {
        Some(self.timing.get())
    }

    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        text_stream(move |co| async move {
            let Some(key) = self.key.clone().filter(|k| !k.is_empty()) else {
                return Err(ProviderError::new("no Gemini API key (set GEMINI_API_KEY)").into());
            };
            let (width, height) = images.last().map_or((self.default_width, self.default_height), |f| {
                (f.width, f.height)
            });
            let url = format!("{}/models/{}:streamGenerateContent?alt=sse", self.base_url, self.model);
            let headers = vec![
                ("x-goog-api-key".to_string(), key),
                ("content-type".to_string(), "application/json".to_string()),
            ];
            self.timing.reset();
            let mut payload = pyjson::to_value(&self.payload(messages, images, tools, max_tokens));
            let mut retried = false;
            loop {
                let mut buffer: Vec<String> = vec![];
                let mut yielded = false;
                let attempt: Result<(), StreamError> = async {
                    let events = sse_json(
                        &url,
                        headers.clone(),
                        payload.clone(),
                        Some(&self.timing),
                        &self.base_url,
                    );
                    futures_util::pin_mut!(events);
                    while let Some(ev) = events.next().await {
                        let ev = Py::Dict(ev?);
                        if ev.has("error") {
                            let err = ev.get("error")?.cloned().unwrap_or(Py::None);
                            let status = match err.get("status")? {
                                Some(v) if v.truthy() => v.clone(),
                                _ => match err.get("code")? {
                                    Some(v) if v.truthy() => v.clone(),
                                    _ => Py::Str("unknown".into()),
                                },
                            };
                            return Err(
                                ProviderError::new(format!("Gemini Computer Use error: {}", py_str(&status))).into(),
                            );
                        }
                        if let Some(usage @ Py::Dict(_)) = ev.get("usageMetadata")? {
                            let input = usage.get("promptTokenCount")?.filter(|v| **v != Py::None);
                            let output = usage.get("candidatesTokenCount")?.filter(|v| **v != Py::None);
                            let mut t = self.timing.lock();
                            if let Some(v) = input {
                                t.input_tokens = v.as_int();
                            }
                            if let Some(v) = output {
                                t.output_tokens = v.as_int();
                            }
                        }
                        let no_parts = Py::List(vec![]);
                        let empty = Py::Dict(PyDict::new());
                        for cand in get_or(&ev, "candidates", &no_parts)?.iter()? {
                            let content = get_or(&cand, "content", &empty)?;
                            for part in get_or(content, "parts", &no_parts)?.iter()? {
                                if part.get("thought")?.is_some_and(Py::truthy) {
                                    continue;
                                }
                                let fc = match part.get("functionCall")? {
                                    Some(v) if v.truthy() => Some(v.clone()),
                                    _ => part.get("function_call")?.cloned(),
                                };
                                if let Some(fc @ Py::Dict(_)) = fc {
                                    if let Some(pending) = flush(&mut buffer) {
                                        self.timing.mark_token();
                                        yielded = true;
                                        co.yield_(Ok(pending.into())).await;
                                    }
                                    let name = py_str(&fc.get_or("name", Py::Str(String::new()))?);
                                    let lines = action_to_lines(
                                        &name,
                                        fc.get("args")?,
                                        width,
                                        height,
                                        self.require_confirmation_blocks,
                                    );
                                    for line in lines {
                                        self.timing.mark_token();
                                        yielded = true;
                                        co.yield_(Ok((line + "\n").into())).await;
                                    }
                                    continue;
                                }
                                if let Some(Py::Str(text)) = part.get("text")?
                                    && !text.is_empty()
                                {
                                    buffer.push(text.clone());
                                    if text.contains('\n')
                                        && let Some(pending) = flush(&mut buffer)
                                    {
                                        self.timing.mark_token();
                                        yielded = true;
                                        co.yield_(Ok(pending.into())).await;
                                    }
                                }
                            }
                        }
                    }
                    Ok(())
                }
                .await;
                if let Err(e) = attempt {
                    if e.is_provider_error() && !yielded && _drop_thinking_for_retry(&mut payload, &e) {
                        retried = true;
                        self.timing.reset();
                        continue;
                    }
                    return Err(e);
                }
                if let Some(pending) = flush(&mut buffer) {
                    self.timing.mark_token();
                    yielded = true;
                    co.yield_(Ok(pending.into())).await;
                }
                if retried && yielded {
                    *self.thinking_level.lock().unwrap_or_else(|e| e.into_inner()) = None;
                }
                self.timing.mark_done();
                return Ok(());
            }
        })
    }
}

/// `create(model, config)`; Err is a bad base URL.
pub fn create(model: &str, config: &crate::config::Config) -> Result<GeminiComputerUseProvider, String> {
    Ok(GeminiComputerUseProvider::new(
        model,
        api_key(config, "gemini"),
        &config.base_url("gemini")?,
    ))
}
