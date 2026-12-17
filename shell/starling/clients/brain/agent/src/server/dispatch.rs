//! Port of src/starling/server/dispatch.py (Starling, MIT).
//!
//! Per-run bridge from the streaming planner to an acknowledging client.
//!
//! - The helpers (`target`, `crop_png`, `stale`, `reported_name`, `recoverable`, `client_to_session`, `cmd_serial`,
//!   `scripted`, `MissingKey`, `DryRunOnly`) are the Python's, function for function.
//! - `wire_gate` builds the session's SafetyGate as the Python's `WireGate` subclass sets it up: its options from the
//!   session, `confirm` asking the client (`confirm.request`), the session's held set, and the keys the client reports
//!   held (`reported_held`). `WireGate::finalize` sends `computer.safety.finished` and then runs the gate's own
//!   finalize, as the subclass does.
//! - `WireSink` is the Python's `Executor` subclass: it holds an `Executor` (dry-run backend) and runs it only for a
//!   local session; for an app client it sends the line in `computer.commands` and waits for the acknowledgement.
//! - `SessionBrain`'s overrides of the planner loop are here as what they decide, for the loop to call:
//!   `frontmost_app`, `notes_app`, `note_focus_moved`, `client_focus`, `begin_dispatch` / `withdraw` /
//!   `after_dispatch` (its `_dispatch` around the loop's own), `report` / `report_updates`, `raw_commands` /
//!   `raw_stops` (its `raw`), and `release_after_stalled_move`.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex};

use base64::Engine;
use starling_pycompat::text::{is_printable, len, lower, strip};
use serde_json::{Map, Value, json};

use crate::act::executor::{DryRunBackend, ExecResult, Executor};
use crate::act::keys::normalize_key;
use crate::capture::gate::{Image, Mode};
use crate::clock::ActionTiming;
use crate::commands::{COORD_VERBS, Command, ELEMENT_REF_VERBS, GUIDE_VERBS, MUTATING, describe_command};
use crate::decide::base::Decider;
use crate::elements::{ElementTable, clean_text};
use crate::safety::gate::{MODIFIER_KEYS, SafetyGate, SafetyGateOptions, Verdict, unside};
use crate::server::session::{PyError, Session};
use crate::types::Frame;

/// `brain.loop.STOPPED_BEFORE_SEND`: a stop or interrupt landed before the line went out.
pub const STOPPED_BEFORE_SEND: &str = "stopped_before_send";

fn int_of(v: Option<&Value>) -> Option<i64> {
    v.and_then(Value::as_i64)
}

/// `target(cmd, frame)`: where a line acts, `{x, y, display}` in frame pixels, or None for a line without a point.
pub fn target(cmd: &Command, frame: &Frame) -> Option<Value> {
    let display = frame.meta.get("display").unwrap_or(json!(0));
    if ELEMENT_REF_VERBS.contains(&cmd.verb.as_str()) {
        let el = cmd.args.get("element")?;
        let g = |k: &str| int_of(el.get(k)).unwrap_or(0);
        return Some(json!({
            "x": g("x") + g("w").div_euclid(2),
            "y": g("y") + g("h").div_euclid(2),
            "display": display,
        }));
    }
    if !COORD_VERBS.contains(&cmd.verb.as_str()) {
        return None;
    }
    let a = &cmd.args;
    let x = a.get("x").or_else(|| a.get("x1")).cloned().unwrap_or(Value::Null);
    let y = a.get("y").or_else(|| a.get("y1")).cloned().unwrap_or(Value::Null);
    Some(json!({"x": x, "y": y, "display": display}))
}

pub const CLIPBOARD_NOTICE: &str = "I copied a picture to your clipboard. It replaced what you had copied before.";

/// A frame's JPEG decoded as Pillow opens it: "L" for a grayscale file, else "RGB".
pub fn decode_frame(jpeg: &[u8]) -> Result<Image, String> {
    if let Ok(d) = crate::capture::jpeg::decode(jpeg) {
        let mode = if d.bands == 1 { Mode::L } else { Mode::Rgb };
        return Image::from_raw(mode, d.width as u32, d.height as u32, d.data);
    }
    use zune_jpeg::zune_core::colorspace::ColorSpace;
    use zune_jpeg::zune_core::options::DecoderOptions;
    let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::RGB);
    let mut decoder = zune_jpeg::JpegDecoder::new_with_options(jpeg, options);
    let pixels = decoder
        .decode()
        .map_err(|e| format!("cannot identify image file: {e:?}"))?;
    let (w, h) = decoder.dimensions().ok_or("cannot identify image file")?;
    let mode = match pixels.len() / (w * h).max(1) {
        1 => Mode::L,
        4 => Mode::Rgba,
        _ => Mode::Rgb,
    };
    Image::from_raw(mode, w as u32, h as u32, pixels)
}

/// Pillow's `im.crop(box).tobytes()`: the box may reach outside the image, where pixels are zero.
pub fn crop_bytes(img: &Image, bx: (i64, i64, i64, i64)) -> Vec<u8> {
    let bands = match img.mode {
        Mode::L => 1,
        Mode::Rgb => 3,
        Mode::Rgba => 4,
    };
    let (x0, y0, x1, y1) = bx;
    let (w, h) = ((x1 - x0).max(0), (y1 - y0).max(0));
    let (iw, ih) = (img.width as i64, img.height as i64);
    let mut out = vec![0u8; (w * h) as usize * bands];
    for y in 0..h {
        let sy = y0 + y;
        if !(0..ih).contains(&sy) {
            continue;
        }
        for x in 0..w {
            let sx = x0 + x;
            if !(0..iw).contains(&sx) {
                continue;
            }
            let src = ((sy * iw + sx) as usize) * bands;
            let dst = ((y * w + x) as usize) * bands;
            out[dst..dst + bands].copy_from_slice(&img.data[src..src + bands]);
        }
    }
    out
}

/// `copy X Y W H`: that region of `frame` as a base64 PNG with its size (`{png, width, height}`), clipped to the
/// frame, or None when nothing of it is inside.
pub fn crop_png(frame: &Frame, a: &Map<String, Value>) -> Option<Value> {
    let img = decode_frame(&frame.jpeg).ok()?;
    let (x, y, w, h) = (
        int_of(a.get("x"))?,
        int_of(a.get("y"))?,
        int_of(a.get("w"))?,
        int_of(a.get("h"))?,
    );
    let bx = (
        x.max(0),
        y.max(0),
        (img.width as i64).min(x + w),
        (img.height as i64).min(y + h),
    );
    if bx.2 - bx.0 < 2 || bx.3 - bx.1 < 2 {
        return None;
    }
    let crop = Image::from_raw(
        img.mode,
        (bx.2 - bx.0) as u32,
        (bx.3 - bx.1) as u32,
        crop_bytes(&img, bx),
    )
    .ok()?
    .convert(Mode::Rgb);
    let mut buf = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut buf, crop.width, crop.height);
        enc.set_color(png::ColorType::Rgb);
        enc.set_depth(png::BitDepth::Eight);
        let mut writer = enc.write_header().ok()?;
        writer.write_image_data(&crop.data).ok()?;
    }
    Some(json!({
        "png": base64::engine::general_purpose::STANDARD.encode(&buf),
        "width": crop.width,
        "height": crop.height,
    }))
}

/// Is `frame` the same frame as `other` (Python's `is`)?
pub fn same_frame(frame: &Frame, other: &Frame) -> bool {
    frame.seq == other.seq && frame.meta.same(&other.meta) && Arc::ptr_eq(&frame.jpeg, &other.jpeg)
}

/// `stale(cmd, frame, latest, now)`: the screen changed under the line's target since the frame it was planned on.
pub fn stale(cmd: &Command, frame: &Frame, latest: Option<&Frame>, now: f64) -> bool {
    if ELEMENT_REF_VERBS.contains(&cmd.verb.as_str()) {
        return false; // the client re-reads the element itself before acting
    }
    let Some(point) = target(cmd, frame) else {
        return false;
    };
    let Some(latest) = latest else { return false };
    if same_frame(latest, frame) || now - frame.t <= 1.5 {
        return false;
    }
    if (frame.width, frame.height, frame.meta.get("display"))
        != (latest.width, latest.height, latest.meta.get("display"))
    {
        return true;
    }
    if frame.jpeg == latest.jpeg {
        return false;
    }
    let (Some(x), Some(y)) = (int_of(point.get("x")), int_of(point.get("y"))) else {
        return false;
    };
    let u = int_of(cmd.args.get("x2")).unwrap_or(x);
    let v = int_of(cmd.args.get("y2")).unwrap_or(y);
    let bx = (x.min(u) - 8, y.min(v) - 8, x.max(u) + 9, y.max(v) + 9);
    let pixels = |f: &Frame| decode_frame(&f.jpeg).map(|im| crop_bytes(&im, bx));
    match (pixels(frame), pixels(latest)) {
        (Ok(a), Ok(b)) => a != b,
        // Pillow raises on a frame it cannot read: the line is not sent.
        _ => true,
    }
}

/// `_reported_name`: a client's held-key name as the gate names it: mouse_left -> mouse, ctrl -> control, alt ->
/// option, win -> cmd, rightctrl -> control. A name normalize_key does not know stays as sent, lowercased.
pub fn reported_name(name: &str) -> String {
    let k = lower(strip(name));
    if k.starts_with("mouse") {
        return "mouse".into();
    }
    let n = normalize_key(&k).filter(|n| !n.is_empty()).unwrap_or(k);
    unside(&n)
}

/// `WireGate.reported_held`: keys the client says are down (client.state `held`), named as the gate names them. A
/// report the gate cannot read counts as every modifier held.
pub fn reported_held(state: &Map<String, Value>) -> BTreeSet<String> {
    // `state.get("held") or []`
    let Some(names) = state.get("held").filter(|v| truthy(v)) else {
        return BTreeSet::new();
    };
    match names {
        Value::Array(a) if a.iter().all(Value::is_string) => {
            a.iter().map(|k| reported_name(k.as_str().unwrap_or(""))).collect()
        }
        _ => MODIFIER_KEYS.iter().map(|k| k.to_string()).collect(),
    }
}

/// The session's gate, set up as the Python's `WireGate.__init__` sets it: live outside dry-run, risk checks
/// forced on ("mutating") when live, confirmations, platform and fast path from the session, `confirm` asking the
/// client, and the held set shared with the session.
pub fn wire_gate(session: &Session, decider: Option<Arc<dyn Decider>>) -> Result<WireGate, String> {
    let cfg = session.cfg();
    let (mode, confirmations, platform) =
        session.with_state(|st| (st.mode.clone(), st.confirmations, st.platform.clone()));
    let live = mode != "dry-run";
    let ask_session = session.clone();
    let mut gate = SafetyGate::new(
        decider,
        SafetyGateOptions {
            threshold: cfg.risk_threshold,
            timeout_s: cfg.risk_timeout_s,
            // risk_check = "off" only applies to dry runs. In background and
            // drive mode, sends, deletes, purchases, payments and credentials
            // are always risk-checked, whatever the config file says; they ask
            // first unless the user turned confirmations off in the app.
            mode: if live {
                "mutating".into()
            } else {
                cfg.risk_check.clone()
            },
            confirm: Some(Arc::new(move |cmd, verdict| {
                let s = ask_session.clone();
                Box::pin(async move { Ok(ask(&s, &cmd, &verdict).await) })
            })),
            live,
            confirmations,
            platform,
            fast_path: cfg.risk_fast_path,
            ..SafetyGateOptions::default()
        },
    )?;
    gate.held = session.held();
    let state_session = session.clone();
    gate.reported_held = Some(Arc::new(move || {
        state_session.with_state(|st| reported_held(&st.state.to_map()))
    }));
    Ok(WireGate {
        gate: Arc::new(gate),
        session: session.clone(),
    })
}

/// `WireGate.ask`: put the line to the user (`confirm.request`, 60 s); true only for an explicit yes.
pub async fn ask(s: &Session, cmd: &Command, verdict: &Verdict) -> bool {
    let key = crate::server::session::uuid_hex();
    s.label("Waiting for you").await;
    // A floor on the target names what the line lands on: `press space
    // (button "Delete selected")`, `press #2 (button "OK" in dialog ...)`.
    let target = if let Some(rest) = verdict.reason.strip_prefix("target is ") {
        rest.to_string()
    } else if verdict.reason.starts_with("the focused element") {
        verdict.reason.clone()
    } else {
        String::new()
    };
    let what = if target.is_empty() {
        describe_command(cmd)
    } else {
        format!("{} ({target})", cmd.raw)
    };
    let held: Vec<String> = s
        .held()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .cloned()
        .collect();
    let summary = if held.is_empty() {
        what
    } else {
        format!("{what} (held: {})", held.join(", "))
    };
    let cmd_id = s.with_state(|st| st.cmd_id.clone());
    let mut data = Map::new();
    data.insert("confirm_id".into(), json!(key));
    data.insert("cmd_id".into(), json!(cmd_id));
    data.insert("summary".into(), json!(summary));
    data.insert("countdown_s".into(), json!(60));
    let approved = s.request(&key, "confirm.request", 60.0, data).await;
    s.label("Working").await;
    approved == Some(Value::Bool(true))
}

/// The Python's `WireGate`: the SafetyGate plus its `finalize` override.
#[derive(Clone)]
pub struct WireGate {
    pub gate: Arc<SafetyGate>,
    pub session: Session,
}

impl WireGate {
    /// `finalize`: say how the check ended (`computer.safety.finished`), then the gate's own finalize.
    pub async fn finalize(&self, cmd: &Command, v: Verdict) -> Verdict {
        let v = self.gate.ordered_verdict(cmd, v);
        let s = &self.session;
        let cmd_id = s.with_state(|st| st.cmd_id.clone());
        let mut data = Map::new();
        data.insert("cmd_id".into(), json!(cmd_id));
        data.insert(
            "outcome".into(),
            json!(if v.action == "deny" { "block" } else { v.action.as_str() }),
        );
        data.insert("risk".into(), json!(v.risk));
        data.insert("reason".into(), json!(v.reason));
        s.emit("computer.safety.finished", data).await;
        self.gate.finalize(cmd, v).await
    }
}

/// A scripted (fake:) planner asked to act outside dry-run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DryRunOnly(pub String);

impl DryRunOnly {
    pub const MESSAGE: &'static str = "The Demo model is scripted and runs in dry-run only. Switch to Dry-run, or pick a real model for Background or Drive.";
}

impl Default for DryRunOnly {
    fn default() -> DryRunOnly {
        DryRunOnly(DryRunOnly::MESSAGE.into())
    }
}

impl std::fmt::Display for DryRunOnly {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for DryRunOnly {}

/// How the apps name each keyed vendor (Settings > Models).
pub const VENDOR_NAMES: &[(&str, &str)] = &[
    ("openrouter", "OpenRouter"),
    ("openai", "OpenAI"),
    ("anthropic", "Anthropic"),
    ("gemini", "Gemini"),
    ("deepseek", "DeepSeek"),
    ("vercel", "Vercel AI Gateway"),
    ("typesafe", "Typesafe"),
];

/// The chosen model needs an API key that is not set (code `missing_key`). The message leads with "No key for
/// <provider>." so it survives the Mac overlay's 40 characters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MissingKey {
    pub vendor: String,
    pub env: String,
    pub message: String,
}

impl MissingKey {
    pub fn new(vendor: &str, env: &str) -> MissingKey {
        let name = VENDOR_NAMES
            .iter()
            .find(|(k, _)| *k == vendor)
            .map_or(vendor, |(_, n)| *n);
        MissingKey {
            vendor: vendor.into(),
            env: env.into(),
            message: format!("No key for {name}. Add it in Settings > Models, or set {env}."),
        }
    }
}

impl std::fmt::Display for MissingKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for MissingKey {}

pub const SCRIPTED_VENDORS: &[&str] = &["fake"];

/// True for providers that replay a fixed script instead of looking at the screen.
pub fn scripted(spec: Option<&str>) -> bool {
    let spec = spec.unwrap_or("");
    let vendor = spec.split_once(':').map_or(spec, |(v, _)| v);
    SCRIPTED_VENDORS.contains(&lower(strip(vendor)).as_str())
}

/// Python's `isinstance(at, (int, float)) and not isinstance(at, bool) and math.isfinite(at)`.
fn finite_number(v: Option<&Value>) -> Option<f64> {
    match v {
        Some(Value::Number(n)) => n.as_f64().filter(|x| x.is_finite()),
        _ => None,
    }
}

/// The Python's `WireSink(Executor)`: runs lines in this process for a local session, sends them to the app client
/// otherwise.
pub struct WireSink {
    pub executor: Executor,
    pub s: Session,
    /// Set when a scripted planner drives this sink: its lines never leave dry-run.
    pub scripted: bool,
    pub clipboard_said: bool,
    /// The brain's stop check (the session's brain sets it): asked again after the last await before a line is
    /// posted.
    pub stopping: Arc<dyn Fn() -> bool + Send + Sync>,
}

impl WireSink {
    pub fn new(session: &Session, scripted: bool) -> WireSink {
        WireSink {
            executor: Executor::new(Box::new(DryRunBackend::new()), session.clock(), None, false),
            s: session.clone(),
            scripted,
            clipboard_said: false,
            stopping: Arc::new(|| false),
        }
    }

    /// Err: what the Python raises (`BackendError` from a local executor, `ValueError` for a mode that is no longer
    /// available).
    pub async fn execute(&mut self, cmd: &Command, frame: &Frame) -> Result<ExecResult, PyError> {
        let s = self.s.clone();
        let (mode, local) = s.with_state(|st| (st.mode.clone(), s.local()));
        if self.scripted && !s.scripted_ok(&mode) {
            return Ok(ExecResult::with_error(cmd.clone(), "dry_run_only"));
        }
        if mode == "guide" && !GUIDE_VERBS.contains(&cmd.verb.as_str()) {
            // The brain refuses these first; this holds even if a caller skips it.
            return Ok(ExecResult::with_error(cmd.clone(), "guide_mode: Guide never acts"));
        }
        if cmd.verb == "say" {
            let text = cmd.args.get("text").cloned().unwrap_or(Value::Null);
            s.emit("say", one("text", text)).await;
        }
        if cmd.verb == "task" {
            s.publish_tasks(None, None).await;
        }
        if local {
            s.with_state(|st| st.sent_cmd_id = st.cmd_id.clone()); // runs here, in the brain: not withdrawn
            let res = self
                .executor
                .execute(cmd, Some(frame))
                .await
                .map_err(|e| PyError::new("BackendError", e.0))?;
            if cmd.verb == "scroll" && res.error.is_none() {
                let now = s.clock().now();
                let (dx, dy) = (
                    int_of(cmd.args.get("dx")).unwrap_or(0),
                    int_of(cmd.args.get("dy")).unwrap_or(0),
                );
                s.with_state(|st| st.last_scroll = Some((now, dx, dy)));
            }
            return Ok(res);
        }
        if let Err(e) = s.validate_mode(&mode) {
            return Err(PyError::value(e));
        }
        if stale(cmd, frame, s.ring().newest().as_ref(), s.clock().now()) {
            return Ok(ExecResult::with_error(cmd.clone(), "stale_target"));
        }
        if cmd.verb == "inspect" {
            let mut d = Map::new();
            d.insert("shape".into(), json!("rect"));
            d.insert("params".into(), Value::Object(cmd.args.clone()));
            d.insert("color".into(), json!("#4285ff"));
            d.insert("ttl_ms".into(), json!(1200));
            s.emit("ink.draw", d).await;
        }
        let cmd_id = s.with_state(|st| st.cmd_id.clone());
        let mut item = Map::new();
        item.insert("cmd_id".into(), json!(cmd_id));
        item.insert("line".into(), json!(cmd.raw));
        item.insert("seq".into(), json!(frame.seq));
        item.insert("frame_seq".into(), json!(frame.seq));
        item.insert("mode".into(), json!(mode));
        if let Some(point) = target(cmd, frame) {
            item.insert("target".into(), point);
        }
        if cmd.verb == "copy" {
            // The picture is cut from the frame the model looked at, so it is
            // exactly what it asked for and nothing the client did not send.
            match crop_png(frame, &cmd.args) {
                Some(image) => {
                    item.insert("image".into(), image);
                }
                None => {
                    return Ok(ExecResult::with_error(
                        cmd.clone(),
                        "bad_command: nothing to copy in that region",
                    ));
                }
            }
        }
        if ELEMENT_REF_VERBS.contains(&cmd.verb.as_str()) {
            let table = cmd.args.get("table").cloned().unwrap_or(Value::Null);
            if table.is_null() {
                return Ok(ExecResult::with_error(cmd.clone(), "no element table"));
            }
            // The client resolves #N in this table and re-reads the element.
            let n = cmd.args.get("el").cloned().unwrap_or(Value::Null);
            item.insert("element".into(), json!({"table": table, "n": n}));
            if cmd.args.get("ax_only").is_some_and(truthy) {
                // The line took the gate's fast path: no click or keys at the
                // element's centre if AX focus fails (ax_focus_failed).
                item.insert("ax_only".into(), json!(true));
            }
        }
        let decided = s.clock().now();
        s.label("Working").await;
        if (self.stopping)() {
            // A stop or interrupt landed while the label went out: post nothing.
            return Ok(ExecResult::with_error(cmd.clone(), STOPPED_BEFORE_SEND));
        }
        s.with_state(|st| st.sent_cmd_id = st.cmd_id.clone());
        let key = cmd_id.clone().unwrap_or_default();
        let reply = s
            .request(&key, "computer.commands", 30.0, one("cmds", json!([item])))
            .await;
        let ok = reply.as_ref().and_then(|r| r.get("ok")) == Some(&Value::Bool(true));
        if !ok {
            let error = reply
                .as_ref()
                .and_then(|r| r.get("error"))
                .filter(|e| truthy(e))
                .map(py_str)
                .unwrap_or_else(|| "no acknowledgement".into());
            return Ok(ExecResult::with_error(cmd.clone(), error));
        }
        let reply = reply.unwrap_or(Value::Null);
        if MUTATING.contains(&cmd.verb.as_str()) {
            let acked = s.clock().now();
            let posted = client_to_session(reply.get("at"), s.ring().newest().as_ref());
            s.with_state(|st| {
                st.push_acted(acked, &cmd.verb, &cmd.raw);
                st.push_action_time(json!({
                    "line": cmd.raw,
                    "frame_t": frame.t,
                    "decided_t": decided,
                    "posted_t": posted,
                    "acked_t": acked,
                }));
            });
        }
        if cmd.verb == "copy" && mode != "dry-run" && !self.clipboard_said {
            // The picture replaced whatever the user had copied: say so, once per task.
            self.clipboard_said = true;
            s.emit("say", one("text", json!(CLIPBOARD_NOTICE))).await;
        }
        if cmd.verb == "scroll" {
            // "again" / "a little more" repeat it (instant.rs)
            let now = s.clock().now();
            let (dx, dy) = (
                int_of(cmd.args.get("dx")).unwrap_or(0),
                int_of(cmd.args.get("dy")).unwrap_or(0),
            );
            s.with_state(|st| st.last_scroll = Some((now, dx, dy)));
        }
        let mut result = ExecResult::new(cmd.clone());
        result.posted_t = Some(s.clock().now());
        result.posted_client_t = finite_number(reply.get("at"));
        let observed = reply.get("observed");
        if cmd.verb == "open"
            && mode == "drive"
            && let Some(Value::Object(observed)) = observed
            && let Some(Value::String(display)) = observed.get("opened_app")
            && is_printable(display)
            && len(display) <= 256
        {
            result.opened_app = Some(display.clone());
        }
        Ok(result)
    }
}

/// A one-field event body.
pub fn one(key: &str, value: Value) -> Map<String, Value> {
    let mut m = Map::new();
    m.insert(key.into(), value);
    m
}

/// Python's truth value of a JSON value.
pub fn truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64().is_some_and(|x| x != 0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

/// Python's `str()` of a JSON value from a reply.
pub fn py_str(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        other => crate::providers::pyjson::py_str(&crate::providers::pyjson::from_value(other)),
    }
}

// Client refusals the planner can work around. Nothing was posted for any of
// them, so another turn is safe. A safety denial, a failed post or anything
// unknown still stops the task, and so does every refusal in Drive mode, where
// the real pointer and keyboard are in play.
pub const RECOVERY_HINTS: &[(&str, &str)] = &[
    (
        "no_target_app",
        "no app is receiving input yet. Write open \"App name\" for the app you need, or click inside one of its \
         windows first; system-wide shortcuts such as Spotlight do not work here.",
    ),
    (
        "open_not_found",
        "no app or folder has that name on this computer. Use the exact app name, or do the job in an app that is \
         already open.",
    ),
    (
        "off_target_app",
        "this session is limited to one app, so another app or a folder cannot be opened. Do the task inside the \
         shared app, or tell the user with say what you need them to share.",
    ),
    (
        "element_disabled",
        "that element is disabled right now. Look at the screenshot for what must happen first.",
    ),
    (
        "off_target_element",
        "that element is not in the app you are working in. Use the elements listed this turn.",
    ),
    (
        "background_focus",
        "focusing that element would bring its app to the front, which Background mode never does. Click it by its \
         position, or type into it with type #N; if it really needs focus, say so with say and ask the user to switch \
         to Drive mode.",
    ),
];
/// Refusals in a row before the task stops.
pub const MAX_RECOVERIES: i64 = 2;
/// A client.state this long after a focus move reflects it.
pub const FOCUS_REPORT_LAG_S: f64 = 1.2;

/// `_cmd_serial`: c_000000000012 -> 12; 0 for anything else (no command run yet). At most 22 digits, so an i128
/// holds every value Python's int() gives.
pub fn cmd_serial(cmd_id: Option<&Value>) -> i128 {
    if let Some(Value::String(id)) = cmd_id
        && let Some(digits) = id.strip_prefix("c_")
        && !digits.is_empty()
        && digits
            .chars()
            .all(|c| starling_pycompat::text::digit_value(c).is_some())
        && len(id) <= 24
    {
        // Python's int() of Unicode digits.
        let mut n: i128 = 0;
        for c in digits.chars() {
            n = n * 10 + starling_pycompat::text::digit_value(c).unwrap_or(0) as i128;
        }
        return n;
    }
    0
}

/// The planner hint for a client refusal it may recover from, else None.
pub fn recoverable(error: Option<&str>, mode: &str) -> Option<&'static str> {
    let error = error?;
    if mode != "background" && mode != "dry-run" {
        return None;
    }
    let code = strip(error.split(':').next().unwrap_or(""));
    RECOVERY_HINTS.iter().find(|(k, _)| *k == code).map(|(_, h)| *h)
}

/// A client-clock time on the session clock, offset by the newest frame (its client timestamp vs when it reached
/// the brain; on loopback the upload time, a few ms, is the error). None without both.
pub fn client_to_session(at: Option<&Value>, frame: Option<&Frame>) -> Option<f64> {
    let frame = frame?;
    let client_ts = match frame.meta.get("client_ts") {
        Some(Value::Number(n)) => n.as_f64()?,
        _ => return None,
    };
    let at = match at {
        Some(Value::Number(n)) => n.as_f64()?,
        // Python's bool is an int: True is 1.
        Some(Value::Bool(b)) => f64::from(u8::from(*b)),
        _ => return None,
    };
    Some(at + (frame.t - client_ts))
}

// ------------------------------------------------------------ SessionBrain's overrides

/// `SessionBrain.frontmost_app`: the client's last report (client.state); None in Private mode when another app is
/// in front, or before the first report.
pub fn frontmost_app(session: &Session) -> Option<String> {
    session.with_state(|st| {
        st.state
            .get("frontmost_app")
            .and_then(Value::as_str)
            .map(str::to_string)
    })
}

/// `SessionBrain.notes_app`: the target app when the session has one (input goes only there), else the app the
/// client reports in front.
pub fn notes_app(session: &Session) -> Option<String> {
    session
        .with_state(|st| st.target_app.clone())
        .or_else(|| frontmost_app(session))
}

/// `SessionBrain._note_focus_moved` (after the loop's own, which sets `focus_moved_t`): kept on the session, not the
/// brain: each task (and each Insert) gets a new brain, and the client's report may predate any of them.
pub fn note_focus_moved(session: &Session, focus_moved_t: f64) {
    session.with_state(|st| {
        st.focus_moved_t = focus_moved_t;
        st.focus_moved_serial = st.serial;
    });
}

/// `SessionBrain.client_focus`: the focused element of the target app from the client's last client.state
/// `ax_focus` ({role, title?, dialog?}), untrusted app text read only by the safety gate. None when the report may
/// predate the last line that moved focus (see the Python's docstring).
pub fn client_focus(session: &Session) -> Option<Value> {
    session.with_state(|st| {
        if st.state_t < st.focus_moved_t + FOCUS_REPORT_LAG_S {
            return None;
        }
        let Some(Value::Object(f)) = st.state.get("ax_focus") else {
            return None;
        };
        let after = cmd_serial(f.get("after_cmd"));
        if after < i128::from(st.focus_moved_serial) || after > i128::from(st.serial) {
            // Older than the last focus move, or naming a command this
            // session never sent (c_999999999999): not a report to trust.
            return None;
        }
        let role = clean_text(f.get("role"));
        let title = clean_text(f.get("title"));
        let context = clean_text(f.get("context"));
        let role = role.filter(|r| !r.is_empty())?;
        let mut el = Map::new();
        el.insert("role".into(), json!(starling_pycompat::text::prefix(&role, 64)));
        if let Some(t) = title {
            el.insert("title".into(), json!(t));
        }
        if let Some(c) = context {
            el.insert("dialog".into(), json!(c));
        }
        Some(Value::Object(el))
    })
}

/// What `SessionBrain._dispatch` did before the loop's own `_dispatch`: the new command id and the preview target
/// (where the line will act, so the overlay can fly there while the gate decides; feedback only).
pub struct Dispatching {
    pub cmd_id: String,
    pub preview: Option<Value>,
}

/// `SessionBrain._dispatch`, the part before the loop's dispatch (the caller has already handled `point`, refused
/// lines, a stop in force, draw refusals and the stroke limit as the Python does): the held keys the client reports
/// go to the sink, the session's serial moves on, and `computer.safety.started` goes out.
pub async fn begin_dispatch(
    session: &Session,
    sink: Option<&mut WireSink>,
    cmd: &Command,
    frame: &Frame,
) -> Dispatching {
    let local = session.local();
    if !local && let Some(sink) = sink {
        sink.executor.held.keys = session.with_state(|st| held_list(&st.state.to_map()));
    }
    let (cmd_id, mode) = session.with_state(|st| {
        st.serial += 1;
        st.cmd_id = Some(format!("c_{:012}", st.serial));
        (st.cmd_id.clone().unwrap_or_default(), st.mode.clone())
    });
    let preview = if MUTATING.contains(&cmd.verb.as_str()) && cmd.verb != "copy" && mode != "guide" {
        target(cmd, frame)
    } else {
        None
    };
    let mut data = one("cmd_id", json!(cmd_id));
    if let Some(p) = &preview {
        data.insert("target".into(), p.clone());
        data.insert("frame_seq".into(), json!(frame.seq));
    }
    session.emit("computer.safety.started", data).await;
    Dispatching { cmd_id, preview }
}

/// The client's `held` list as strings (`list(state.get("held", []))`).
pub fn held_list(state: &Map<String, Value>) -> Vec<String> {
    match state.get("held") {
        Some(Value::Array(a)) => a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect(),
        _ => vec![],
    }
}

/// The `finally` of `SessionBrain._dispatch`: a line that showed where it would act but never went out (blocked,
/// declined, stale target, repeat guard, stopped) takes the overlay back.
pub async fn withdraw(session: &Session, d: &Dispatching) {
    if d.preview.is_some() && session.with_state(|st| st.sent_cmd_id.as_deref() != Some(d.cmd_id.as_str())) {
        let mut data = one("cmd_id", json!(d.cmd_id));
        data.insert("withdrawn".into(), json!(true));
        session.emit("computer.safety.finished", data).await;
    }
}

/// What the loop does after a dispatched line (the rest of `SessionBrain._dispatch`, after `report`).
#[derive(Debug, Clone, PartialEq)]
pub enum AfterDispatch {
    /// Nothing more (skipped, a drawing the client could not show, or a line that ran).
    Continue,
    /// The line was refused or denied and the client refused it in a way the planner can work around: set
    /// `_done_summary = None`, `_refused_turn = True`, `interrupt("command rejected")`, and add this feedback line.
    Recover(String),
    /// Refused or denied: as Recover's first steps, then wait up to 5 s for a frame newer than the line's
    /// (`stale_target`); without one, trigger the kill switch with "no fresh frame".
    WaitFresh,
    /// Refused or denied: as Recover's first steps, then trigger the kill switch with this reason.
    Stop(&'static str),
    /// A `note` line ran: the session published its tasks.
    Noted,
    /// A mutating line ran: recoveries are reset; when the brain records a routine and the verdict was allow or
    /// confirm, `recording.acknowledge(cmd, hit)` with the element hit at this point (x, y), if any.
    Ran { acknowledge: bool, at: Option<(i64, i64)> },
}

/// The end of `SessionBrain._dispatch`: decides from the line's timing what the run does next. `recoveries` is the
/// brain's `_recoveries`; `recording` whether it records a routine.
pub async fn after_dispatch(
    session: &Session,
    cmd: &Command,
    timing: &ActionTiming,
    recoveries: &mut i64,
    recording: bool,
) -> AfterDispatch {
    let extra = &timing.extra;
    if extra.get("repeat_skipped").is_some_and(truthy) || extra.get("skipped").is_some_and(truthy) {
        // The repeat guard skipped it, or a stop landed while it was gated
        // and it was never sent: the stop or interrupt already in force
        // decides what happens next.
        return AfterDispatch::Continue;
    }
    let error = extra.get("error").filter(|e| truthy(e)).map(py_str);
    if error.is_some() && crate::draw::ALL_DRAW_VERBS.contains(&cmd.verb.as_str()) {
        // A drawing the client could not show: the model gets the feedback
        // line, nothing was acted on, the run goes on.
        return AfterDispatch::Continue;
    }
    if error.is_some() || extra.get("verdict") == Some(&json!("deny")) {
        if error.as_deref() == Some("stale_target") {
            return AfterDispatch::WaitFresh;
        }
        let mode = session.with_state(|st| st.mode.clone());
        if let Some(hint) = recoverable(error.as_deref(), &mode)
            && *recoveries < MAX_RECOVERIES
        {
            // The client refused the line and posted nothing: tell the
            // planner why and let it try another way on the next turn.
            *recoveries += 1;
            let e = error.unwrap_or_default();
            let code = e.split(':').next().unwrap_or("");
            return AfterDispatch::Recover(format!("{} did not run ({code}): {hint}", cmd.raw));
        }
        return AfterDispatch::Stop("command failed or denied");
    }
    if cmd.verb == "note" {
        session.publish_tasks(None, None).await;
        return AfterDispatch::Noted;
    }
    if MUTATING.contains(&cmd.verb.as_str()) {
        *recoveries = 0;
        let verdict = extra.get("verdict").and_then(Value::as_str);
        let acknowledge = recording && matches!(verdict, Some("allow" | "confirm"));
        let mut at = None;
        if acknowledge && COORD_VERBS.contains(&cmd.verb.as_str()) {
            let (x, y) = if cmd.verb == "drag" { ("x1", "y1") } else { ("x", "y") };
            if let (Some(x), Some(y)) = (int_of(cmd.args.get(x)), int_of(cmd.args.get(y))) {
                at = Some((x, y));
            }
        }
        return AfterDispatch::Ran { acknowledge, at };
    }
    AfterDispatch::Continue
}

/// `SessionBrain.report`: the line's clocks to the client (`clock.report`).
pub async fn report(session: &Session, timing: &ActionTiming) {
    let c = timing.clocks();
    let g = |k: &str| c.get(k).map_or(Value::Null, |v| json!(v));
    let mut d = one("cmd_id", timing.extra.get("cmd_id").cloned().unwrap_or(Value::Null));
    for (key, name) in [
        ("obs", "observation"),
        ("net", "transport"),
        ("inf", "inference"),
        ("line", "line"),
        ("disp", "dispatch"),
        ("app", "app_response"),
        ("fb", "feedback"),
    ] {
        d.insert(key.into(), g(name));
    }
    session.emit("clock.report", d).await;
}

/// `SessionBrain.report_updates`: re-send clocks that gained app response or feedback since.
pub async fn report_updates(session: &Session, timings: &mut [ActionTiming]) {
    for t in timings.iter_mut() {
        if let Some(app) = t.app_response_t {
            let now = json!([app, t.feedback_t]);
            if t.extra.get("reported") != Some(&now) {
                report(session, t).await;
                t.extra.insert("reported".into(), now);
            }
        }
    }
}

/// `SessionBrain.raw`, its checks: the lines parsed against the newest frame (and its element table); Err for no
/// frame, no lines, or a line that is not one command.
pub fn raw_commands(
    frame: Option<&Frame>,
    table: Option<&ElementTable>,
    lines: &[String],
) -> Result<Vec<Command>, String> {
    let frame = frame
        .filter(|_| !lines.is_empty())
        .ok_or("need a frame and at least one command")?;
    let mut out = vec![];
    for line in lines {
        let parsed = crate::commands::parse_line(
            line,
            Some(frame.width),
            Some(frame.height),
            0,
            table.map(ElementTable::as_elements),
        );
        match parsed {
            Some(crate::commands::Parsed::Command(c)) if !line.contains('\n') && !line.contains('\r') => out.push(c),
            _ => return Err("invalid command batch".into()),
        }
    }
    Ok(out)
}

/// `SessionBrain.raw`: stop after a line when the run was interrupted or the line was denied (and not softly).
pub fn raw_stops(interrupted: bool, last: &Map<String, Value>) -> bool {
    interrupted || (last.get("verdict") == Some(&json!("deny")) && !last.get("soft").is_some_and(truthy))
}

/// `SessionBrain._release_after_stalled_move`: the move back stalled: send `release mouse` without waiting for its
/// acknowledgement. The client runs lines in order, so the button goes up after the move, where it went down.
pub async fn release_after_stalled_move(session: &Session) {
    let frame = session.ring().newest();
    let Some(frame) = frame else { return };
    if session.local() {
        return;
    }
    let (cmd_id, mode) = session.with_state(|st| {
        st.serial += 1;
        st.cmd_id = Some(format!("c_{:012}", st.serial));
        (st.cmd_id.clone().unwrap_or_default(), st.mode.clone())
    });
    let item = json!({
        "cmd_id": cmd_id, "line": "release mouse", "seq": frame.seq, "frame_seq": frame.seq, "mode": mode,
    });
    session.emit("computer.commands", one("cmds", json!([item]))).await;
}

/// Shared mutable state of one brain run that the session reads (the Python reads the brain object itself).
pub type Shared<T> = Arc<Mutex<T>>;

// ------------------------------------------------------------ SessionBrain over the planner loop

use crate::brain::r#loop::{
    Assessment, Brain, BrainConfig, BrainError, BrainGate, BrainHooks, BrainParts as LoopParts, CommandSink,
    FrameSource, Plan, Timing,
};
use crate::server::routines::{BoxFuture as RoutineFuture, ReplayBrain};
use crate::server::session::{BoxFuture, BrainFactory, BrainParts, RunResult, SessionPlanner};
use crate::tasks::routines::{Recording, Routine};

/// The wire sink as the loop's `CommandSink`: one line at a time.
pub struct SharedSink {
    pub sink: tokio::sync::Mutex<WireSink>,
}

impl CommandSink for SharedSink {
    fn execute<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
    ) -> crate::brain::r#loop::BoxFuture<'a, Result<ExecResult, BrainError>> {
        Box::pin(async move {
            let mut sink = self.sink.lock().await;
            let Some(frame) = frame else {
                return Err(BrainError::new(
                    "AttributeError",
                    "'NoneType' object has no attribute 'seq'",
                ));
            };
            sink.execute(cmd, frame)
                .await
                .map_err(|e| BrainError::new(&e.name, e.message))
        })
    }

    fn release_all(&self) -> Vec<crate::act::events::OSEvent> {
        match self.sink.try_lock() {
            Ok(mut sink) => sink.executor.release_all(),
            Err(_) => vec![],
        }
    }

    fn held(&self) -> crate::act::events::HeldState {
        self.sink
            .try_lock()
            .map(|s| s.executor.held.clone())
            .unwrap_or_default()
    }
}

impl BrainGate for WireGate {
    fn assess<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
        context: &'a str,
        under: &'a str,
        targets: &'a [Value],
        held: &'a [String],
        allow_fast: bool,
    ) -> crate::brain::r#loop::BoxFuture<'a, Verdict> {
        BrainGate::assess(&*self.gate, cmd, frame, context, under, targets, held, allow_fast)
    }

    fn finalize<'a>(&'a self, cmd: &'a Command, v: Verdict) -> crate::brain::r#loop::BoxFuture<'a, Verdict> {
        Box::pin(WireGate::finalize(self, cmd, v))
    }

    fn has_confirm(&self) -> bool {
        self.gate.confirm.is_some()
    }

    fn held(&self) -> BTreeSet<String> {
        self.gate.held_set().clone()
    }

    fn set_held(&self, held: BTreeSet<String>) {
        *self.gate.held_set() = held;
    }

    fn mouse_held(&self) -> bool {
        self.gate.mouse_held(&[])
    }

    fn app_line_risk<'a>(
        &'a self,
        cmd: &'a Command,
        frame: Option<&'a Frame>,
        context: &'a str,
    ) -> crate::brain::r#loop::BoxFuture<'a, crate::brain::r#loop::AppLineRisk> {
        BrainGate::app_line_risk(&*self.gate, cmd, frame, context)
    }

    fn app_line_rules(&self, text: &str) -> Option<Verdict> {
        BrainGate::app_line_rules(&*self.gate, text)
    }
}

/// What the Python's `SessionBrain` adds to the loop: its overrides, its `_recoveries` count and its recording.
pub struct SessionHooks {
    pub session: Session,
    pub sink: Arc<SharedSink>,
    pub recoveries: Mutex<i64>,
    pub recording: Mutex<Option<Recording>>,
}

impl SessionHooks {
    async fn session_dispatch(
        self: Arc<Self>,
        brain: Arc<Brain>,
        cmd: Command,
        timing: Timing,
        frame: Frame,
        assessment: Option<Assessment>,
        plan: Option<Plan>,
    ) -> Result<(), BrainError> {
        let s = self.session.clone();
        if cmd.verb == "point" || brain.refuses(&cmd)? {
            // Not sent to the client: the pointer lane returns lines, and each one comes back through this method.
            // Guide mode refuses acting lines before they get a command id.
            return brain.base_dispatch(cmd, timing, frame, assessment, plan).await;
        }
        if (brain.interrupted.is_set() || brain.killswitch.stopped()) && !brain.state().releasing {
            brain.not_run(&cmd);
            if let Some(a) = &assessment {
                a.cancel();
            }
            return Ok(());
        }
        if brain.refuses_draw(&cmd, &timing, assessment.as_ref()) {
            return Ok(()); // over a limit or not drawable on this client: no command id, the run goes on
        }
        if brain.skips_past_stroke_limit(&cmd, &timing, assessment.as_ref(), plan.as_ref().map(|p| p.key)) {
            return Ok(()); // past this turn's mouse-drawing limit: no command id, the run goes on next turn
        }
        if !s.local() {
            let keys = s.with_state(|st| held_list(&st.state.to_map()));
            self.sink.sink.lock().await.executor.held.keys = keys;
        }
        let d = begin_dispatch(&s, None, &cmd, &frame).await;
        let out = brain
            .clone()
            .base_dispatch(cmd.clone(), timing.clone(), frame.clone(), assessment, plan)
            .await;
        withdraw(&s, &d).await;
        out?;
        let cmd_id = s.with_state(|st| st.cmd_id.clone());
        let snapshot = {
            let mut t = timing.lock().unwrap_or_else(|e| e.into_inner());
            t.extra.insert("cmd_id".into(), json!(cmd_id));
            t.clone()
        };
        report(&s, &snapshot).await;
        let recording = self.recording.lock().unwrap_or_else(|e| e.into_inner()).is_some();
        let mut recoveries = *self.recoveries.lock().unwrap_or_else(|e| e.into_inner());
        let after = after_dispatch(&s, &cmd, &snapshot, &mut recoveries, recording).await;
        *self.recoveries.lock().unwrap_or_else(|e| e.into_inner()) = recoveries;
        let refused = |brain: &Brain| {
            {
                let mut st = brain.state();
                st.done_summary = None;
                // A previous click may have succeeded. Its screen cannot verify the refused step.
                st.refused_turn = true;
            }
            brain.interrupt("command rejected", None, None);
        };
        match after {
            AfterDispatch::Continue | AfterDispatch::Noted => {}
            AfterDispatch::Recover(line) => {
                refused(&brain);
                brain.state().feedback.push(line);
            }
            AfterDispatch::WaitFresh => {
                refused(&brain);
                let seq = frame.seq;
                if s.ring()
                    .wait_for(move |f: &Frame| f.seq > seq, 5.0, None)
                    .await
                    .is_none()
                {
                    brain.killswitch.trigger("no fresh frame");
                }
            }
            AfterDispatch::Stop(reason) => {
                refused(&brain);
                brain.killswitch.trigger(reason);
            }
            AfterDispatch::Ran { acknowledge, at } => {
                if acknowledge {
                    let hit = at.and_then(|(x, y)| brain.hit(x as f64, y as f64));
                    if let Some(r) = self.recording.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
                        r.acknowledge(&cmd, hit.as_ref());
                    }
                }
            }
        }
        Ok(())
    }
}

/// `report_updates` over the loop's timings.
async fn report_timing_updates(session: &Session, timings: &[Timing]) {
    for t in timings {
        let due = {
            let t = t.lock().unwrap_or_else(|e| e.into_inner());
            t.app_response_t
                .map(|app| (json!([app, t.feedback_t]), t.clone()))
                .filter(|(now, t)| t.extra.get("reported") != Some(now))
        };
        if let Some((now, snapshot)) = due {
            report(session, &snapshot).await;
            t.lock()
                .unwrap_or_else(|e| e.into_inner())
                .extra
                .insert("reported".into(), now);
        }
    }
}

/// The hooks, shared between the brain and the session's planner handle.
pub struct HookRef(pub Arc<SessionHooks>);

impl BrainHooks for HookRef {
    fn stops_on_refused_line(&self) -> bool {
        false // the session's dispatch stops or recovers on each line
    }

    fn client_focus(&self, _brain: &Brain) -> Option<Value> {
        client_focus(&self.0.session)
    }

    fn frontmost_app(&self, _brain: &Brain) -> Option<String> {
        frontmost_app(&self.0.session)
    }

    fn notes_app(&self, _brain: &Brain) -> Option<String> {
        notes_app(&self.0.session)
    }

    fn note_focus_moved(&self, brain: &Brain) {
        note_focus_moved(&self.0.session, brain.state().focus_moved_t);
    }

    fn dispatch(
        &self,
        brain: Arc<Brain>,
        cmd: Command,
        timing: Timing,
        frame: Frame,
        assessment: Option<Assessment>,
        plan: Option<Plan>,
    ) -> crate::brain::r#loop::BoxFuture<'static, Result<(), BrainError>> {
        Box::pin(
            self.0
                .clone()
                .session_dispatch(brain, cmd, timing, frame, assessment, plan),
        )
    }

    fn after_turn(&self, brain: Arc<Brain>) -> crate::brain::r#loop::BoxFuture<'static, ()> {
        let s = self.0.session.clone();
        Box::pin(async move {
            let timings = brain.state().timings.clone();
            report_timing_updates(&s, &timings).await;
        })
    }

    fn after_run(&self, brain: Arc<Brain>) -> crate::brain::r#loop::BoxFuture<'static, ()> {
        self.after_turn(brain)
    }

    fn release_after_stalled_move(&self, _brain: Arc<Brain>) -> crate::brain::r#loop::BoxFuture<'static, ()> {
        let s = self.0.session.clone();
        Box::pin(async move { release_after_stalled_move(&s).await })
    }
}

/// The running SessionBrain as the session drives it.
pub struct SessionBrain {
    pub brain: Arc<Brain>,
    pub hooks: Arc<SessionHooks>,
    /// The run or batch in flight (its own task, so a cancelled caller still lets it let go of held input).
    running: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

fn py_error(e: BrainError) -> PyError {
    PyError::new(&e.type_name, e.message)
}

fn run_result(r: crate::brain::r#loop::RunResult) -> RunResult {
    RunResult {
        timings: r.timing_values(),
        status: r.status,
        summary: r.summary,
        turns: r.turns,
        commands: r.commands,
        error: r.error,
        verified_p: r.verified_p,
        failed_model: r.failed_model,
    }
}

/// What a dropped caller (a stopped job) does to the work it started, as asyncio's cancel reaches it: a run is
/// cancelled through the brain (it lets go of held input itself); a batch of direct lines stops at once and then lets
/// go, as `raw`'s `finally` does.
struct CancelOnDrop<'a> {
    brain: Option<Arc<Brain>>,
    abort: bool,
    running: &'a Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl Drop for CancelOnDrop<'_> {
    fn drop(&mut self) {
        let Some(b) = self.brain.take() else { return };
        if !self.abort {
            b.cancel();
            return;
        }
        let mut running = self.running.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(h) = running.take() {
            h.abort();
        }
        if let Ok(rt) = tokio::runtime::Handle::try_current() {
            *running = Some(rt.spawn(async move { b.let_go_bounded("direct commands ended").await }));
        }
    }
}

impl SessionBrain {
    /// Run `work` on the brain in its own task; the returned future cancels it when dropped (`abort`: stop it at
    /// once and let go, for a batch of direct lines).
    async fn in_task<T: Send + 'static>(
        &self,
        work: impl std::future::Future<Output = T> + Send + 'static,
        abort: bool,
    ) -> Result<T, PyError> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        let handle = tokio::spawn(async move {
            let _ = tx.send(work.await);
        });
        *self.running.lock().unwrap_or_else(|e| e.into_inner()) = Some(handle);
        let mut guard = CancelOnDrop {
            brain: Some(self.brain.clone()),
            abort,
            running: &self.running,
        };
        let out = rx.await.map_err(|_| PyError::new("CancelledError", ""));
        guard.brain = None;
        out
    }

    /// `SessionBrain.raw(lines)`: the lines run in order on the newest frame; the confirmed lines.
    async fn raw_lines(brain: Arc<Brain>, lines: Vec<String>) -> Result<Vec<String>, PyError> {
        let frame = brain.ring.newest();
        let table = {
            let elements = brain.state().elements.clone();
            match (&elements, &frame) {
                (Some(e), Some(f)) => e.for_frame(f.width, f.height),
                _ => None,
            }
        };
        let commands = raw_commands(frame.as_ref(), table.as_deref(), &lines).map_err(PyError::value)?;
        let frame = frame.expect("checked by raw_commands");
        brain.state().task = Some("Direct commands".into());
        let mut out = Ok(());
        for (i, cmd) in commands.into_iter().enumerate() {
            let t = brain.clock.now();
            let mut timing = ActionTiming::new(1, i as i64 + 1, cmd.raw.clone());
            timing.frame_t = Some(frame.t);
            timing.request_t = Some(t);
            timing.headers_t = Some(t);
            timing.line_start_t = Some(t);
            timing.line_done_t = Some(t);
            let timing: Timing = Arc::new(Mutex::new(timing));
            if let Err(e) = brain.dispatch(cmd, timing, frame.clone(), None, None).await {
                out = Err(py_error(e));
                break;
            }
            let last = brain
                .state()
                .timings
                .last()
                .map(|t| t.lock().unwrap_or_else(|e| e.into_inner()).extra.clone())
                .unwrap_or_default();
            if raw_stops(brain.interrupted.is_set(), &last) {
                break;
            }
        }
        // MCP act, Live act and Insert end here, and the caller then goes back to Listening: never leave the mouse
        // button down.
        brain.let_go_bounded("direct commands ended").await;
        out.map(|()| brain.state().confirmed.clone())
    }
}

impl SessionPlanner for SessionBrain {
    fn guide(&self) -> bool {
        self.brain.state().cfg.guide
    }

    fn run(&self, task: String) -> BoxFuture<'_, Result<RunResult, PyError>> {
        let brain = self.brain.clone();
        Box::pin(async move {
            self.in_task(async move { brain.run(&task).await }, false)
                .await?
                .map(run_result)
                .map_err(py_error)
        })
    }

    fn raw(&self, lines: Vec<String>) -> BoxFuture<'_, Result<Vec<String>, PyError>> {
        let brain = self.brain.clone();
        Box::pin(async move { self.in_task(SessionBrain::raw_lines(brain, lines), true).await? })
    }

    fn replay(&self, routine: Routine) -> BoxFuture<'_, Result<Option<RunResult>, PyError>> {
        let mut rb = ReplayOn {
            brain: self.brain.clone(),
            session: self.hooks.session.clone(),
        };
        Box::pin(async move {
            self.in_task(
                async move { crate::server::routines::replay(&mut rb, &routine).await },
                true,
            )
            .await
        })
    }

    fn handoff(&self, routine: &Routine) -> String {
        let extras: Vec<Map<String, Value>> = self
            .brain
            .state()
            .timings
            .iter()
            .map(|t| t.lock().unwrap_or_else(|e| e.into_inner()).extra.clone())
            .collect();
        crate::server::routines::handoff(&extras, routine)
    }

    fn confirmed(&self) -> Vec<String> {
        self.brain.state().confirmed.clone()
    }

    fn said(&self) -> Vec<String> {
        self.brain.state().said.clone()
    }

    fn timings(&self) -> Vec<ActionTiming> {
        self.brain
            .state()
            .timings
            .iter()
            .map(|t| t.lock().unwrap_or_else(|e| e.into_inner()).clone())
            .collect()
    }

    fn set_recording(&self, recording: Recording) {
        *self.hooks.recording.lock().unwrap_or_else(|e| e.into_inner()) = Some(recording);
    }

    fn recording_candidate(&self, status: &str) -> Option<Option<Routine>> {
        self.hooks
            .recording
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(|r| r.candidate(status))
    }

    fn draw_event(&self, kind: &str, ids: &[String], by: &str) {
        self.brain.draw_event(kind, Some(ids), by);
    }

    fn steer(&self, hint: &str) -> bool {
        // The loop reads its hints when it builds each turn's context.
        self.brain.state().hints.push(hint.to_string());
        true
    }

    fn kill(&self, why: &str) {
        self.brain.killswitch.trigger(why);
    }

    fn settle(&self) -> BoxFuture<'_, ()> {
        Box::pin(async move {
            let handle = self.running.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(h) = handle {
                // Bounded: letting go has its own time limits.
                let _ = tokio::time::timeout(std::time::Duration::from_secs(5), h).await;
            }
        })
    }
}

/// `routines.replay` on the loop's brain.
struct ReplayOn {
    brain: Arc<Brain>,
    session: Session,
}

impl ReplayBrain for ReplayOn {
    fn session(&self) -> Session {
        self.session.clone()
    }

    fn ring(&self) -> Arc<crate::capture::ring::FrameRing> {
        self.session.ring()
    }

    fn elements(&self) -> Option<Arc<crate::elements::ElementStore>> {
        self.brain.state().elements.clone()
    }

    fn clock(&self) -> Arc<crate::clock::SessionClock> {
        self.brain.clock.clone()
    }

    fn set_task(&mut self, task: &str) {
        self.brain.state().task = Some(task.into());
    }

    fn set_table(&mut self, table: Arc<ElementTable>) {
        self.brain.state().table = Some(table);
    }

    fn killswitch_stopped(&self) -> bool {
        self.brain.killswitch.stopped()
    }

    fn interrupted(&self) -> bool {
        self.brain.interrupted.is_set()
    }

    fn dry_run(&self) -> bool {
        self.brain.state().cfg.dry_run
    }

    fn app_response_timeout_s(&self) -> f64 {
        self.brain.state().cfg.app_response_timeout_s
    }

    fn timing_extras(&self) -> Vec<Map<String, Value>> {
        self.brain
            .state()
            .timings
            .iter()
            .map(|t| t.lock().unwrap_or_else(|e| e.into_inner()).extra.clone())
            .collect()
    }

    fn timings(&self) -> Vec<ActionTiming> {
        self.brain
            .state()
            .timings
            .iter()
            .map(|t| t.lock().unwrap_or_else(|e| e.into_inner()).clone())
            .collect()
    }

    fn dispatch<'a>(&'a mut self, cmd: Command, timing: ActionTiming, frame: Frame) -> RoutineFuture<'a, ActionTiming> {
        Box::pin(async move {
            let timing: Timing = Arc::new(Mutex::new(timing));
            let _ = self.brain.dispatch(cmd, timing.clone(), frame, None, None).await;
            timing.lock().unwrap_or_else(|e| e.into_inner()).clone()
        })
    }

    fn log(&mut self, type_: &str, fields: &[(&str, Value)]) {
        if let Some(t) = &self.brain.telemetry {
            t.event(type_, fields);
        }
    }
}

/// The planner stand-in for instant commands and routines: they never call a model.
pub struct NoModel;

impl crate::providers::Provider for NoModel {
    fn name(&self) -> String {
        "instant".into()
    }

    fn supports_images(&self) -> bool {
        false
    }

    fn supports_audio_in(&self) -> bool {
        false
    }

    fn coordinate_space(&self) -> Option<String> {
        Some(crate::commands::PIXELS.into())
    }

    fn stream<'a>(
        &'a self,
        _messages: &'a [crate::types::Message],
        _images: &'a [Frame],
        _tools: &'a [crate::types::ToolSpec],
        _max_tokens: i64,
    ) -> crate::providers::base::TextStream<'a> {
        Box::pin(futures_util::stream::once(async {
            Err(crate::providers::StreamError::from(
                crate::providers::ProviderError::new("instant commands never call a model"),
            ))
        }))
    }
}

/// Builds the pointer lane from its spec (`get_pointer(cfg.pointer, cfg)`), on the session's ring: Ok(None) for
/// none, Err for a bad pointer config (the Python's PointerError, raised where the session builds its brain).
pub type PointerFactory = Arc<
    dyn Fn(
            &str,
            &crate::config::Config,
            Arc<crate::capture::ring::FrameRing>,
        ) -> Result<Option<Arc<dyn crate::brain::r#loop::BrainPointer>>, String>
        + Send
        + Sync,
>;

/// point/'s lane (a `point::Pointer`, Dexter) as the loop's `BrainPointer`. It watches the session's own ring, the
/// ring the brain reads.
pub struct PointerLane {
    pub pointer: Arc<dyn crate::point::Pointer>,
    pub ring: Arc<crate::capture::ring::FrameRing>,
}

impl crate::brain::r#loop::BrainPointer for PointerLane {
    fn name(&self) -> String {
        self.pointer.name().to_string()
    }

    fn point<'a>(
        &'a self,
        instruction: &'a str,
        _frames: Arc<dyn FrameSource>,
        dispatch: crate::brain::r#loop::PointDispatch,
        should_stop: Arc<dyn Fn() -> bool + Send + Sync>,
        stop_after_press: bool,
    ) -> crate::brain::r#loop::BoxFuture<'a, Result<crate::brain::r#loop::PointResult, BrainError>> {
        let run: crate::point::Dispatch = Arc::new(move |line: String| {
            let f = dispatch(line);
            Box::pin(async move { f.await.map_err(|e| e.message) })
        });
        Box::pin(async move {
            let r = self
                .pointer
                .point(instruction, &self.ring, run, should_stop, stop_after_press)
                .await;
            Ok(crate::brain::r#loop::PointResult {
                status: r.status,
                detail: r.detail,
                steps: r.steps,
                step_ms: r.step_ms,
                inference_ms: r.inference_ms,
                lines: r.lines,
                setup_ms: r.setup_ms,
                first_press_ms: r.first_press_ms,
            })
        })
    }
}

/// The session's pointer lane as the Python's `get_pointer` makes it: Dexter, its sockets opened by `connect` (the
/// app's WebSocket client; None: the lane reports it cannot reach dexter-server).
pub fn dexter_lanes(connect: Option<Arc<dyn crate::point::DexterConnect>>) -> PointerFactory {
    Arc::new(move |spec, cfg, ring| {
        let pointer = crate::point::get_pointer(spec, cfg, connect.clone()).map_err(|e| e.0)?;
        Ok(pointer.map(|p| {
            Arc::new(PointerLane {
                pointer: Arc::new(p),
                ring,
            }) as Arc<dyn crate::brain::r#loop::BrainPointer>
        }))
    })
}

/// The session's brain on the planner loop (the Python's `SessionBrain(...)` in `Session.brain`). `pointer` builds
/// the pointer lane from its spec when the session has one (None: no pointer lane).
pub fn loop_factory(pointer: Option<PointerFactory>) -> BrainFactory {
    loop_factory_with(pointer, None)
}

/// Murmur: [`loop_factory`] with the app's own lines (`murmur "<request>"`) for planning brains outside Guide, their
/// prompt hint among the brain's hints. None: Starling's grammar and prompt.
pub fn loop_factory_with(
    pointer: Option<PointerFactory>,
    app_lines: Option<Arc<dyn crate::brain::r#loop::AppLines>>,
) -> BrainFactory {
    Arc::new(move |parts: BrainParts| {
        let app_lines = app_lines
            .clone()
            .filter(|_| !parts.config.guide && parts.provider.is_some());
        let s = parts.session.clone();
        let sink = Arc::new(SharedSink {
            sink: tokio::sync::Mutex::new(parts.sink),
        });
        let hooks = Arc::new(SessionHooks {
            session: s.clone(),
            sink: sink.clone(),
            recoveries: Mutex::new(0),
            recording: Mutex::new(None),
        });
        let c = parts.config;
        let config = BrainConfig {
            dry_run: c.dry_run,
            max_turns: c.max_turns,
            max_seconds: c.max_seconds,
            max_tokens: c.max_tokens,
            frames_per_turn: c.frames_per_turn,
            app_response_timeout_s: c.app_response_timeout_s,
            coordinate_space: c.coordinate_space,
            language: c.language,
            guide: c.guide,
            platform: c.platform,
            app_client: c.app_client,
            background: c.background,
            draw: c.draw,
            draw_visible: c.draw_visible,
            ..BrainConfig::default()
        };
        let killswitch = sink
            .sink
            .try_lock()
            .map(|k| k.executor.killswitch.clone())
            .unwrap_or_default();
        let provider: Arc<dyn crate::providers::Provider> = match parts.provider {
            Some(p) => p,
            None => Arc::new(NoModel),
        };
        let ring: Arc<dyn FrameSource> = s.ring();
        let mut lp = LoopParts::new(
            provider,
            parts.decider,
            ring,
            sink.clone(),
            Arc::new(parts.gate),
            s.clock(),
            killswitch,
        );
        lp.telemetry = s.telemetry();
        lp.tasks = Some(s.tasks());
        lp.config = Some(config);
        lp.printer = Some(Arc::new(|_: &str| {}));
        lp.pointer = match (&pointer, &parts.pointer) {
            (Some(make), Some(spec)) => make(spec, s.cfg(), s.ring()).map_err(|e| PyError::new("PointerError", e))?,
            _ => None,
        };
        lp.elements = parts.elements;
        lp.app_notes = parts.app_notes.map(Arc::new);
        lp.hooks = Some(Arc::new(HookRef(hooks.clone())));
        lp.app_lines = app_lines.clone();
        let brain = Brain::new(lp).map_err(PyError::value)?;
        {
            let mut st = brain.state();
            st.hints.extend(parts.hints);
            st.private_hints.extend(parts.private_hints);
            if let Some(app) = &app_lines {
                st.hints.push(app.hint());
            }
        }
        // SessionBrain sets the sink's stop check to the brain's.
        let weak = Arc::downgrade(&brain);
        if let Ok(mut sk) = sink.sink.try_lock() {
            sk.stopping = Arc::new(move || weak.upgrade().is_some_and(|b| b.stopping()));
        }
        Ok(Arc::new(SessionBrain {
            brain,
            hooks,
            running: Mutex::new(None),
        }) as Arc<dyn SessionPlanner>)
    })
}
