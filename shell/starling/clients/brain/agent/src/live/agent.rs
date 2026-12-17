//! Port of src/starling/live/agent.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! The always-on live session: one realtime model hears the user and watches the screen; its function calls become
//! Starling line commands.
//!
//! ```text
//!     mic PCM ──────────────┐
//!     screen frames (≤fps) ─┼─> LiveBackend (Gemini Live / OpenAI Realtime / Qwen)
//!                           │         │ tool calls          │ transcripts, audio
//!                           │         v                     v
//!                           │   act / find / check / say / task   -> client bubble, speaker
//!                           │     │      │      │            └─ delegate -> planner loop
//!                           │     │      │      └─ Decider (Decisions API)
//!                           │     │      └─ Resolver: AX tree -> grounding model
//!                           │     └─ Session.live_act -> safety gate -> computer.commands
//! ```
//!
//! The Python agent holds the session object (`self.s`). Here the session is the [`LiveHost`] trait: the parts of
//! `server.session.Session` the agent calls (clock, frames, emit, live_turn, live_act, the task list, stop), so the
//! session port implements it and tests use a stub. Tool calls run as tokio tasks; asyncio's cancellation is a flag
//! each tool task watches, so a cancelled call still answers "stopped by the user" as the Python's `except
//! CancelledError` does. Frames are decoded as Pillow decodes them ([`crate::capture::jpeg`]) and compared with
//! Pillow's own arithmetic (gray conversion, the BICUBIC resampler, difference, threshold, bounding box), so the
//! change boxes and crops are the Python's; a crop's JPEG bytes are this crate's encoder's.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use std::time::Duration;

use futures_util::StreamExt;
use serde_json::{Map, Value, json};
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;

use super::base::{BoxFut, Frame, LiveBackend, LiveEvent, PyErr, ToolSpec, Usage};
use super::resolve::{Found, TargetFinder, splitlines, type_name, value_str};
use crate::capture::gate::{Image, Mode, encode_jpeg};
use crate::clock::round_to;
use crate::commands::{POINTER, Parsed, VERB_ALIASES, parse_line};
use crate::decide::base::{Decider, Question};
use crate::draw::ALL_DRAW_VERBS;
use crate::providers::pyjson::from_value;
use starling_pycompat::pattern::{Flags, translate};
use starling_pycompat::re::PyRe;
use starling_pycompat::text::{lstrip, prefix, repr, split, strip};

/// The live model's instructions (`sys.platform` decides the host's name and its select-all key).
pub fn live_prompt() -> String {
    let win = crate::platforms::sys_platform() == "win32";
    let host = if win { "Windows PC" } else { "Mac" };
    let key = if win { "ctrl" } else { "cmd" };
    format!(
        r#"You are Starling, a voice and screen assistant on the user's {host}. You hear the user live and see their screen as a video (about one frame per second; the newest frame is the current screen).

Act with tools as soon as the request is clear, even mid-sentence; harmless steps need no permission. Keep spoken replies to a few words and never read out coordinates.

Tools:
- act(lines): run Starling command lines in order, one per item:
    click @"target"    double @"target"    move @"target"    scroll @"target" 0 5
    type "text"        press enter         press {key}+a       wait 300
  @"target" is a short description of a visible element ("search field", "Search button", "second result"); Starling locates it. A ref from find (@t1) also works. Never write pixel coordinates.
  To fill a field: click @"the field", then type "text", then press enter if it should submit.
- find(target): check whether an element exists and where; returns a ref like t1.
- check(question): yes/no question about the current screen, answered by a fast verifier. Use it to confirm an outcome instead of guessing.
- say(text): show a short message on screen (for things the user must read).
- draw(lines): draw on the user's screen to show where, never acting, one line per item:
    circle @"target" 30    step 1 @"target" "Type here"    label @"target" "This one"    arrow 40 40 @"target"
    answer "a written answer with details"    clear
  @"target" becomes the target's centre. Drawings fade after a few seconds; Esc clears them.
- task(op, text): op "delegate" hands long or multi-app jobs to the planner (it works while you keep talking; you get a note when it ends), "add" notes a task for later, "status" lists tasks, "stop" stops the delegated job.

If a tool fails, fix it or tell the user in a few words. If the user corrects you, follow the correction. Spelled letters ("J E V") mean that exact word."#
    )
}

/// LIVE_PROMPT, read once (as the Python module computes it at import).
pub static LIVE_PROMPT: LazyLock<String> = LazyLock::new(live_prompt);

/// The live model's tools.
pub fn tools() -> Vec<ToolSpec> {
    let lines = |desc: &str| {
        json!({
            "type": "object",
            "properties": {"lines": {"type": "array", "items": {"type": "string"}, "description": desc}},
            "required": ["lines"],
        })
    };
    let one = |name: &str| json!({"type": "object", "properties": {name: {"type": "string"}}, "required": [name]});
    vec![
        ToolSpec::new(
            "act",
            r#"Run Starling command lines in order (click @"target", type "text", press KEY, scroll, wait). Use @"description" or a find ref instead of coordinates."#,
        )
        .with_parameters(lines("One command per item.")),
        ToolSpec::new(
            "find",
            "Locate a visible UI element by description. Returns a ref (t1, t2...) for act, or found=false.",
        )
        .with_parameters(one("target")),
        ToolSpec::new(
            "check",
            "Ask a fast verifier a yes/no question about the current screen, e.g. 'Does the result list show Jev?'.",
        )
        .with_parameters(one("question")),
        ToolSpec::new("say", "Show a short message to the user on screen.").with_parameters(one("text")),
        ToolSpec::new(
            "draw",
            r#"Draw on the user's screen to show where (circle, arrow, step badge, label, answer card, clear). Never acts. Use @"description" for a place."#,
        )
        .with_parameters(lines("One draw line per item.")),
        ToolSpec::new(
            "task",
            "Task list and delegation. op: delegate (planner runs a long job in the background), add, status, stop.",
        )
        .with_parameters(json!({
            "type": "object",
            "properties": {
                "op": {"type": "string", "enum": ["delegate", "add", "status", "stop"]},
                "text": {"type": "string"},
            },
            "required": ["op"],
        })),
    ]
}

/// TOOLS
pub static TOOLS: LazyLock<Vec<ToolSpec>> = LazyLock::new(tools);

pub const VERB_PATTERN: &str = r"^\s*(?:[-*•>]+\s*|\d+[.)]\s+|`+)?([A-Za-z_]+)\b";
pub const REF_PATTERN: &str = r#"(?:(?<=^)|(?<=[\s(,]))@(?:"([^"]+)"|'([^']+)'|(t\d+)\b)"#;
static VERB: LazyLock<PyRe> = LazyLock::new(|| PyRe::plain(VERB_PATTERN));
/// REF, for finditer (PyRe has no finditer; the same translation of the Python pattern).
static REF: LazyLock<fancy_regex::Regex> =
    LazyLock::new(|| fancy_regex::Regex::new(&translate(REF_PATTERN, Flags::default())).expect("REF"));

/// Lines whose @"target" / @tN become coordinates: pointer actions, and Guide's `point` (it shows a place, never
/// acts), whose target is only the word right after it: `point "instruction"` is text and stays verbatim.
pub fn ref_verbs() -> Vec<&'static str> {
    let mut v: Vec<&'static str> = POINTER.to_vec();
    v.push("point");
    v
}
pub const RAW_TOLERANCE_PX: i64 = 16;

/// REF matches in `text`: (start, end, group 1, group 2, group 3), byte offsets.
type RefMatch = (usize, usize, Option<String>, Option<String>, Option<String>);

fn ref_matches(text: &str) -> Vec<RefMatch> {
    REF.captures_iter(text)
        .filter_map(Result::ok)
        .map(|c| {
            let m = c.get(0).expect("group 0");
            let g = |i: usize| c.get(i).map(|x| x.as_str().to_string());
            (m.start(), m.end(), g(1), g(2), g(3))
        })
        .collect()
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct LiveMetrics {
    pub started_t: f64,
    pub frames_sent: i64,
    pub frames_skipped: i64,
    pub crops_sent: i64,
    pub audio_s: f64,
    pub tool_calls: Vec<Value>,
    pub usage: Usage,
    pub decisions: i64,
    pub decision_tokens: i64,
    pub interrupts: i64,
    pub errors: Vec<String>,
    pub speech_events: Vec<(f64, bool)>,
}

/// Cheap energy check on PCM16LE (RMS over full scale). Python's default threshold is 0.01.
pub fn voiced(pcm: &[u8], threshold: f64) -> bool {
    let even = &pcm[..pcm.len() / 2 * 2];
    let head = &even[..even.len().min(4800)]; // first 100 ms is plenty
    let a: Vec<i64> = head
        .chunks_exact(2)
        .map(|c| i16::from_le_bytes([c[0], c[1]]) as i64)
        .collect();
    if a.is_empty() {
        return false;
    }
    let picked: Vec<i64> = a.iter().step_by(4).copied().collect();
    let sum: i64 = picked.iter().map(|x| x * x).sum();
    (sum as f64 / picked.len() as f64).sqrt() / 32768.0 > threshold
}

// ------------------------------------------------------------------------------------------------- Pillow's pixels

const PRECISION_BITS: u32 = 32 - 8 - 2;

fn bicubic(x: f64) -> f64 {
    let a = -0.5;
    let x = x.abs();
    if x < 1.0 {
        ((a + 2.0) * x - (a + 3.0)) * x * x + 1.0
    } else if x < 2.0 {
        (((x - 5.0) * x + 8.0) * x - 4.0) * a
    } else {
        0.0
    }
}

/// `precompute_coeffs` + `normalize_coeffs_8bpc` for the bicubic filter (support 2).
struct Coeffs {
    ksize: usize,
    bounds: Vec<(usize, usize)>,
    k: Vec<i32>,
}

impl Coeffs {
    fn new(in_size: usize, out_size: usize) -> Coeffs {
        let scale = in_size as f32 as f64 / out_size as f64;
        let filterscale = scale.max(1.0);
        let support = 2.0 * filterscale;
        let ksize = support.ceil() as usize * 2 + 1;
        let mut bounds = Vec::with_capacity(out_size);
        let mut k = vec![0i32; out_size * ksize];
        let mut pre = vec![0f64; ksize];
        for xx in 0..out_size {
            let center = (xx as f64 + 0.5) * scale;
            let ss = 1.0 / filterscale;
            let xmin = ((center - support + 0.5) as i64).max(0) as usize;
            let xmax = ((center + support + 0.5) as i64).min(in_size as i64) as usize;
            let n = xmax.saturating_sub(xmin);
            let mut ww = 0.0;
            for (x, slot) in pre.iter_mut().enumerate().take(n) {
                let w = bicubic((x as f64 + xmin as f64 - center + 0.5) * ss);
                *slot = w;
                ww += w;
            }
            for (x, w) in pre.iter().enumerate().take(n) {
                let v = if ww != 0.0 { w / ww } else { *w };
                k[xx * ksize + x] = if v < 0.0 {
                    (-0.5 + v * (1u32 << PRECISION_BITS) as f64) as i32
                } else {
                    (0.5 + v * (1u32 << PRECISION_BITS) as f64) as i32
                };
            }
            bounds.push((xmin, n));
        }
        Coeffs { ksize, bounds, k }
    }
}

fn clip8(v: i32) -> u8 {
    (v >> PRECISION_BITS).clamp(0, 255) as u8
}

/// `img.resize((w, h))` of an "L" image: Pillow's default BICUBIC, two passes (Pillow 13's order), 22-bit fixed point.
pub fn resize_bicubic(img: &Image, width: u32, height: u32) -> Image {
    let src = img.convert(Mode::L);
    if (width, height) == src.size() {
        return src;
    }
    let (in_w, in_h) = (src.width as usize, src.height as usize);
    let (out_w, out_h) = (width as usize, height as usize);
    if out_w == 0 || out_h == 0 || in_w == 0 || in_h == 0 {
        return Image::new(Mode::L, width, height, &[0]);
    }
    let need_h = out_w != in_w;
    let need_v = out_h != in_h;
    let (dw, dh) = (in_w as i64 - out_w as i64, in_h as i64 - out_h as i64);
    let horizontal_first = !(dh > 0 && dh > dw * 2);
    let horiz = Coeffs::new(in_w, out_w);
    let mut vert = Coeffs::new(in_h, out_h);
    let hpass = |data: &[u8], w: usize, offset: usize, rows: usize| -> Vec<u8> {
        let mut out = vec![0u8; out_w * rows];
        for y in 0..rows {
            let row = &data[(y + offset) * w..];
            for x in 0..out_w {
                let (xmin, n) = horiz.bounds[x];
                let k = &horiz.k[x * horiz.ksize..];
                let mut ss: i32 = 1 << (PRECISION_BITS - 1);
                for i in 0..n {
                    ss = ss.wrapping_add(row[xmin + i] as i32 * k[i]);
                }
                out[y * out_w + x] = clip8(ss);
            }
        }
        out
    };
    let vpass = |data: &[u8], w: usize, c: &Coeffs| -> Vec<u8> {
        let mut out = vec![0u8; w * out_h];
        for y in 0..out_h {
            let (ymin, n) = c.bounds[y];
            let k = &c.k[y * c.ksize..];
            for x in 0..w {
                let mut ss: i32 = 1 << (PRECISION_BITS - 1);
                for i in 0..n {
                    ss = ss.wrapping_add(data[(ymin + i) * w + x] as i32 * k[i]);
                }
                out[y * w + x] = clip8(ss);
            }
        }
        out
    };
    let mut data = src.data.clone();
    let mut w = in_w;
    if horizontal_first {
        if need_h {
            let first = vert.bounds[0].0;
            let last = vert.bounds[out_h - 1].0 + vert.bounds[out_h - 1].1;
            for b in vert.bounds.iter_mut() {
                b.0 -= first;
            }
            data = hpass(&data, w, first, last - first);
            w = out_w;
        }
        if need_v {
            data = vpass(&data, w, &vert);
        }
    } else {
        if need_v {
            data = vpass(&data, w, &vert);
        }
        if need_h {
            data = hpass(&data, w, 0, out_h);
            w = out_w;
        }
    }
    let h = data.len() / w.max(1);
    Image {
        mode: Mode::L,
        width: w as u32,
        height: h as u32,
        data,
    }
}

/// `Image.open(BytesIO(jpeg)).convert("RGB")`: decoded as libjpeg-turbo decodes it, or by `zune-jpeg` for what that
/// decoder does not take (progressive, CMYK).
pub fn decode_rgb(jpeg: &[u8]) -> Result<Image, String> {
    if let Ok(d) = crate::capture::jpeg::decode(jpeg) {
        let mode = if d.bands == 1 { Mode::L } else { Mode::Rgb };
        return Ok(Image::from_raw(mode, d.width as u32, d.height as u32, d.data)?.convert(Mode::Rgb));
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
    Ok(Image::from_raw(mode, w as u32, h as u32, pixels)?.convert(Mode::Rgb))
}

/// A box (x0, y0, x1, y1).
pub type BBox = (i64, i64, i64, i64);

/// (changed fraction 0..1, bounding box in `cur` pixels) between frames. Python's default threshold is 24.
pub fn diff_box(prev: Option<&Image>, cur: &Image, threshold: u8) -> (f64, Option<BBox>) {
    let full = (0, 0, cur.width as i64, cur.height as i64);
    let Some(prev) = prev.filter(|p| p.size() == cur.size()) else {
        return (1.0, Some(full));
    };
    let w: u32 = 160;
    let h = ((cur.height as f64 * w as f64 / cur.width as f64).round_ties_even() as i64).max(1) as u32;
    let a = resize_bicubic(&prev.convert(Mode::L), w, h);
    let b = resize_bicubic(&cur.convert(Mode::L), w, h);
    let (mut x0, mut y0, mut x1, mut y1) = (u32::MAX, u32::MAX, 0u32, 0u32);
    let mut any = false;
    for y in 0..h {
        for x in 0..w {
            let i = (y * w + x) as usize;
            if a.data[i].abs_diff(b.data[i]) > threshold {
                any = true;
                x0 = x0.min(x);
                y0 = y0.min(y);
                x1 = x1.max(x + 1);
                y1 = y1.max(y + 1);
            }
        }
    }
    if !any {
        return (0.0, None);
    }
    let (sx, sy) = (cur.width as f64 / w as f64, cur.height as f64 / h as f64);
    let bx = (
        (x0 as f64 * sx) as i64,
        (y0 as f64 * sy) as i64,
        (x1 as f64 * sx) as i64 + 1,
        (y1 as f64 * sy) as i64 + 1,
    );
    let frac = ((x1 - x0) as i64 * (y1 - y0) as i64) as f64 / (w as i64 * h as i64) as f64;
    (frac, Some(bx))
}

/// `img.crop((x0, y0, x1, y1))` inside the image (Pillow refuses a box drawn backwards).
fn crop(img: &Image, x0: i64, y0: i64, x1: i64, y1: i64) -> Result<Image, PyErr> {
    if x1 < x0 {
        return Err(PyErr::new("ValueError", "Coordinate 'right' is less than 'left'"));
    }
    if y1 < y0 {
        return Err(PyErr::new("ValueError", "Coordinate 'lower' is less than 'upper'"));
    }
    let b = img.mode.bands();
    let (w, h) = ((x1 - x0) as usize, (y1 - y0) as usize);
    let mut data = Vec::with_capacity(w * h * b);
    for y in y0..y1 {
        for x in x0..x1 {
            if x >= 0 && y >= 0 && (x as u32) < img.width && (y as u32) < img.height {
                data.extend_from_slice(img.pixel(x as u32, y as u32));
            } else {
                data.extend(std::iter::repeat_n(0, b));
            }
        }
    }
    Ok(Image {
        mode: img.mode,
        width: w as u32,
        height: h as u32,
        data,
    })
}

/// `LiveAgent._crop(f, img, box)`: the changed region, padded 24 px, as its own frame, and the note that says where it
/// sits. Err: Pillow's ValueError for a box past the image.
pub fn crop_frame(f: &Frame, img: &Image, bx: BBox) -> Result<(Frame, String), PyErr> {
    let pad = 24;
    let (x0, y0) = ((bx.0 - pad).max(0), (bx.1 - pad).max(0));
    let (x1, y1) = ((img.width as i64).min(bx.2 + pad), (img.height as i64).min(bx.3 + pad));
    let region = crop(img, x0, y0, x1, y1)?;
    let jpeg = encode_jpeg(&region, 75).map_err(|e| PyErr::new("OSError", e))?;
    let note = format!(
        "Screen update: only the region x={x0} y={y0} w={} h={} of the {}x{} screen changed; this image is that region.",
        x1 - x0,
        y1 - y0,
        img.width,
        img.height
    );
    let mut meta = f.meta.snapshot();
    meta.insert("crop".into(), json!([x0, y0, x1 - x0, y1 - y0]));
    Ok((
        Frame::new(jpeg, x1 - x0, y1 - y0, f.t).with_seq(f.seq).with_meta(meta),
        note,
    ))
}

// --------------------------------------------------------------------------------------------------- act outcomes

/// Outcome words that mean the line did not run. They also appear inside text the user asked to type, so only the
/// outcome is inspected, never the command.
pub const ACT_FAIL: [&str; 5] = ["denied", "error", "skipped", "busy", "refused"];

/// Whether the quote at `chars[i]` is escaped: an odd run of backslashes before it. quote() writes a name ending in
/// a backslash as two backslashes and then the closing quote, which is not escaped.
fn escaped(chars: &[char], i: usize) -> bool {
    let mut n = 0;
    while i > n && chars[i - n - 1] == '\\' {
        n += 1;
    }
    n % 2 == 1
}

/// The text inside the last balanced parenthesis group at the end of `text`, or None. Parentheses inside
/// double-quoted text (element names, typed text; inner quotes are backslash-escaped) do not count.
pub fn trailing_group(text: &str) -> Option<String> {
    if !text.ends_with(')') {
        return None;
    }
    let chars: Vec<char> = text.chars().collect();
    let (mut depth, mut quoted) = (0i64, false);
    for i in (0..chars.len()).rev() {
        let c = chars[i];
        if c == '"' && !escaped(&chars, i) {
            quoted = !quoted;
        } else if quoted {
            continue;
        } else if c == ')' {
            depth += 1;
        } else if c == '(' {
            depth -= 1;
            if depth == 0 {
                return Some(chars[i + 1..chars.len() - 1].iter().collect());
            }
        }
    }
    None
}

/// True when one `act` result says that line did not run.
///
/// A result is either a bare outcome (`busy: ...`, `denied: ...`) or a command plus the outcome the brain appends
/// (`type "busy" (ok)`, `click 1 2 (denied: risk 1.00 (not confirmed))`).
pub fn act_failed(status: &str) -> bool {
    let text = strip(status);
    if text.is_empty() || text == "no result" {
        return true;
    }
    // Only the brain's own trailing group counts: a reason can quote an element name such as button "Send (ok)",
    // which must never read as ok.
    let outcome = trailing_group(text);
    let known = |o: &str| ACT_FAIL.iter().any(|w| o.starts_with(w)) || o.starts_with("ok") || o.starts_with("pointer ");
    let Some(outcome) = outcome.filter(|o| known(o)) else {
        // No outcome group the brain wrote (bare "busy: ...", or a status that cannot be read): fail closed, so it
        // never lets a batch go on.
        return !text.ends_with("(ok)");
    };
    if outcome.starts_with("ok") {
        return false;
    }
    if outcome.starts_with("pointer ") {
        let parts = split(&outcome);
        let kind = if parts.len() > 1 {
            parts[1].trim_end_matches(',')
        } else {
            ""
        };
        return !matches!(kind, "done" | "pressed");
    }
    ACT_FAIL.iter().any(|w| outcome.starts_with(w))
}

// ------------------------------------------------------------------------------------------------------ the session

/// `with session.live_turn() as held:` — `held` says whether this batch has the turn; dropping the guard leaves it.
pub struct TurnGuard {
    held: bool,
    release: Option<Box<dyn FnOnce() + Send>>,
}

impl TurnGuard {
    pub fn new(held: bool, release: Option<Box<dyn FnOnce() + Send>>) -> TurnGuard {
        TurnGuard { held, release }
    }

    pub fn held(&self) -> bool {
        self.held
    }
}

impl Drop for TurnGuard {
    fn drop(&mut self) {
        if let Some(r) = self.release.take() {
            r();
        }
    }
}

/// A frame predicate for [`LiveHost::wait_frame`].
pub type FramePredicate = Box<dyn Fn(&Frame) -> bool + Send + Sync>;

/// What the agent uses of `server.session.Session` (`self.s` in the Python).
pub trait LiveHost: Send + Sync {
    /// `s.clock.now()`
    fn now(&self) -> f64;
    /// `s.ring.newest()`
    fn newest_frame(&self) -> Option<Frame>;
    /// `await s.ring.wait_for(predicate, timeout=timeout)`
    fn wait_frame(&self, predicate: FramePredicate, timeout: f64) -> BoxFut<'_, Option<Frame>>;
    /// `await s.emit(kind, **data)`: `data` is a JSON object.
    fn emit<'a>(&'a self, kind: &'a str, data: Value) -> BoxFut<'a, ()>;
    /// `await s.emit_media(kind, payload)`
    fn emit_media(&self, kind: u8, payload: Vec<u8>) -> BoxFut<'_, ()>;
    /// `s.live_turn()`
    fn live_turn(&self) -> TurnGuard;
    /// `await s.live_act(lines)`: one outcome per line.
    fn live_act(&self, lines: Vec<String>) -> BoxFut<'_, Result<Vec<String>, PyErr>>;
    /// `await s.start(text, user=user)`: the task's `{"task_id", "state"}`; Err ValueError (busy) or another error.
    fn start<'a>(&'a self, text: &'a str, user: bool) -> BoxFut<'a, Result<Value, PyErr>>;
    /// `s.tasks.add(text).id` (a `text` the model sent as another JSON type arrives as its `str()`)
    fn add_task(&self, text: &str) -> Value;
    /// `await s.publish_tasks()`
    fn publish_tasks(&self) -> BoxFut<'_, ()>;
    /// `await s.stop()`
    fn stop(&self) -> BoxFut<'_, ()>;
    /// `[s.describe(t) for t in s.tasks.recent(n)]`
    fn recent_tasks(&self, n: usize) -> Vec<Value>;
    /// `s.describe(s.tasks.get(task_id))`
    fn describe_task(&self, task_id: &Value) -> Value;
    /// `await asyncio.gather(s.job, return_exceptions=True)` when a job runs.
    fn wait_job(&self) -> BoxFut<'_, ()>;
    /// `s.live is agent`
    fn is_live(&self, agent_id: u64) -> bool;
    /// `await s.live_stop(disconnected=True)`
    fn live_stop_disconnected(&self) -> BoxFut<'_, ()>;
}

/// `await s.ring.wait_for(...)` for a host over a [`crate::capture::ring::FrameRing`].
pub fn wait_in_ring<'a>(
    ring: &'a crate::capture::ring::FrameRing,
    predicate: FramePredicate,
    timeout: f64,
) -> BoxFut<'a, Option<Frame>> {
    Box::pin(async move { ring.wait_for(|f| predicate(f), timeout, None).await })
}

// --------------------------------------------------------------------------------------------------- cancellation

/// asyncio's `task.cancel()` for a tool task: a flag the task's select watches.
#[derive(Default)]
struct Cancel {
    set: std::sync::atomic::AtomicBool,
    notify: tokio::sync::Notify,
}

impl Cancel {
    fn cancel(&self) {
        self.set.store(true, Ordering::SeqCst);
        self.notify.notify_waiters();
    }

    async fn cancelled(&self) {
        loop {
            let n = self.notify.notified();
            if self.set.load(Ordering::SeqCst) {
                return;
            }
            n.await;
        }
    }
}

/// A running tool call or delegate watcher, as `cancel_tools` returns it: `wait()` until it has finished.
pub struct ToolHandle {
    done: watch::Receiver<bool>,
}

impl ToolHandle {
    pub async fn wait(mut self) {
        let _ = self.done.wait_for(|d| *d).await;
    }
}

struct TaskEntry {
    cancel: Arc<Cancel>,
    done: watch::Receiver<bool>,
}

tokio::task_local! {
    /// The agent task running now (a tool call, a watcher or a pump), for "leave the caller alone".
    static CURRENT: u64;
}

fn current_key() -> Option<u64> {
    CURRENT.try_with(|k| *k).ok()
}

// ------------------------------------------------------------------------------------------------------- the agent

/// LiveAgent's keyword arguments.
#[derive(Debug, Clone, Copy)]
pub struct LiveAgentOptions {
    pub crop_below: f64,
    pub keepalive_s: f64,
    pub idle_gap_s: f64,
    pub busy_hold_s: f64,
    pub speak: bool,
}

impl Default for LiveAgentOptions {
    fn default() -> LiveAgentOptions {
        LiveAgentOptions {
            crop_below: 0.3,
            keepalive_s: 60.0,
            idle_gap_s: 3.0,
            busy_hold_s: 4.0,
            speak: false,
        }
    }
}

/// The agent's mutable state (the Python instance attributes).
#[derive(Default)]
pub struct AgentState {
    pub last_voice_t: f64,
    pub last_tool_t: f64,
    pub trace: Vec<Value>,
    pub metrics: LiveMetrics,
    /// `refs`, in insertion order ("t1", "t2", ...).
    pub refs: Vec<(String, Found)>,
    tasks: HashMap<u64, TaskEntry>,
    tool_tasks: HashMap<String, u64>,
    cancelled_calls: HashSet<String>,
    /// Answers to finished calls by id (the newest 64), in insertion order.
    answered: Vec<(String, Value)>,
    pub repeated_calls: i64,
    pub last_act_t: Option<f64>,
    pub agent_text: String,
    pub user_text: String,
    pub closed: bool,
}

impl AgentState {
    pub fn ref_of(&self, key: &str) -> Option<&Found> {
        self.refs.iter().find(|(k, _)| k == key).map(|(_, f)| f)
    }

    pub fn answered(&self, call_id: &str) -> Option<&Value> {
        self.answered.iter().find(|(k, _)| k == call_id).map(|(_, v)| v)
    }

    pub fn answered_ids(&self) -> Vec<String> {
        self.answered.iter().map(|(k, _)| k.clone()).collect()
    }

    /// `len(self.tasks)`
    pub fn tasks_len(&self) -> usize {
        self.tasks.len()
    }
}

static AGENT_IDS: AtomicU64 = AtomicU64::new(1);

pub struct LiveAgent {
    pub s: Arc<dyn LiveHost>,
    pub backend: Arc<dyn LiveBackend>,
    pub resolver: Option<Arc<dyn TargetFinder>>,
    pub decider: Option<Arc<dyn Decider>>,
    pub crop_below: f64,
    pub keepalive_s: f64,
    /// Frame pacing (LiveKit-style): the backend's max fps while the user speaks or the agent acts, one frame per
    /// `idle_gap_s` otherwise.
    pub idle_gap_s: f64,
    pub busy_hold_s: f64,
    /// Spoken replies are opt-in: the model's voice goes to the client only when it asked for it (live.start speak:
    /// true); transcripts always do.
    pub speak: bool,
    /// This agent's identity for [`LiveHost::is_live`].
    pub id: u64,
    st: Mutex<AgentState>,
    act_lock: tokio::sync::Mutex<()>,
    audio_tx: mpsc::Sender<Option<Vec<u8>>>,
    audio_rx: Mutex<Option<mpsc::Receiver<Option<Vec<u8>>>>>,
    loops: Mutex<Vec<(u64, JoinHandle<()>)>>,
    keys: AtomicU64,
    frame_gap_override: Mutex<Option<Arc<dyn Fn() -> f64 + Send + Sync>>>,
}

type ToolResult = Result<Value, PyErr>;

/// `s[-n:]`
fn tail(s: &str, n: usize) -> &str {
    let count = s.chars().count();
    if count <= n {
        return s;
    }
    match s.char_indices().nth(count - n) {
        Some((i, _)) => &s[i..],
        None => "",
    }
}

/// `f"{type(exc).__name__}: {exc}"[:200]`
fn exc_text(e: &PyErr) -> String {
    prefix(&format!("{}: {}", e.type_name, e.message), 200).to_string()
}

fn value_is_falsy(v: &Value) -> bool {
    !from_value(v).truthy()
}

/// A str parameter's value: Some(text) for a str, None for another type.
fn str_param<'a>(args: &'a Map<String, Value>, key: &str, default: &'a str) -> Result<&'a str, &'a Value> {
    match args.get(key) {
        None => Ok(default),
        Some(Value::String(s)) => Ok(s),
        Some(v) => Err(v),
    }
}

/// `lines` as the act/draw tools read it: a str becomes its non-blank lines; Err is the result or exception for a
/// value Python cannot slice or iterate as lines.
enum Lines {
    Items(Vec<Value>),
    Empty,
}

fn read_lines(args: &Map<String, Value>) -> Result<Lines, PyErr> {
    let Some(v) = args.get("lines") else {
        return Ok(Lines::Empty);
    };
    match v {
        Value::String(s) => {
            let items: Vec<Value> = splitlines(s)
                .into_iter()
                .filter(|l| !strip(l).is_empty())
                .take(12)
                .map(|l| Value::String(l.to_string()))
                .collect();
            Ok(if items.is_empty() {
                Lines::Empty
            } else {
                Lines::Items(items)
            })
        }
        Value::Array(a) if !a.is_empty() => Ok(Lines::Items(a.iter().take(12).cloned().collect())),
        v if value_is_falsy(v) => Ok(Lines::Empty),
        Value::Object(_) => Err(PyErr::new("KeyError", "slice(None, 12, None)")),
        v => Err(PyErr::new(
            "TypeError",
            format!("'{}' object is not subscriptable", type_name(v)),
        )),
    }
}

fn item_str(v: &Value) -> Result<&str, PyErr> {
    v.as_str().ok_or_else(|| {
        PyErr::new(
            "AttributeError",
            format!("'{}' object has no attribute 'strip'", type_name(v)),
        )
    })
}

impl LiveAgent {
    pub fn new(
        session: Arc<dyn LiveHost>,
        backend: Arc<dyn LiveBackend>,
        resolver: Option<Arc<dyn TargetFinder>>,
        decider: Option<Arc<dyn Decider>>,
        opts: LiveAgentOptions,
    ) -> Arc<LiveAgent> {
        let (audio_tx, audio_rx) = mpsc::channel(500);
        Arc::new(LiveAgent {
            s: session,
            backend,
            resolver,
            decider,
            crop_below: opts.crop_below,
            keepalive_s: opts.keepalive_s,
            idle_gap_s: opts.idle_gap_s,
            busy_hold_s: opts.busy_hold_s,
            speak: opts.speak,
            id: AGENT_IDS.fetch_add(1, Ordering::Relaxed),
            st: Mutex::new(AgentState {
                last_voice_t: -1e9,
                last_tool_t: -1e9,
                ..AgentState::default()
            }),
            act_lock: tokio::sync::Mutex::new(()),
            audio_tx,
            audio_rx: Mutex::new(Some(audio_rx)),
            loops: Mutex::new(Vec::new()),
            keys: AtomicU64::new(1),
            frame_gap_override: Mutex::new(None),
        })
    }

    /// The agent's state (trace, metrics, refs, texts, ...).
    pub fn state(&self) -> MutexGuard<'_, AgentState> {
        self.st.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn next_key(&self) -> u64 {
        self.keys.fetch_add(1, Ordering::Relaxed)
    }

    // ------------------------------------------------------------------------------------------------- lifecycle

    pub async fn start(self: &Arc<Self>) -> Result<(), PyErr> {
        // Murmur: the assistant's name in the instructions (Starling's by default).
        // Its tools' descriptions too ("Run Starling command lines" ...).
        let tools: Vec<ToolSpec> = TOOLS
            .iter()
            .map(|t| ToolSpec {
                description: crate::brand::named(&t.description),
                ..t.clone()
            })
            .collect();
        self.backend.connect(&crate::brand::named(&LIVE_PROMPT), &tools).await?;
        self.state().metrics.started_t = self.s.now();
        let mut loops = Vec::new();
        for which in 0..3 {
            let key = self.next_key();
            let me = self.clone();
            let fut = async move {
                match which {
                    0 => me.events_loop().await,
                    1 => me.frames_loop().await,
                    _ => me.audio_loop().await,
                }
            };
            loops.push((key, tokio::spawn(CURRENT.scope(key, fut))));
        }
        *self.loops.lock().unwrap_or_else(|e| e.into_inner()) = loops;
        Ok(())
    }

    /// Whether the pumps have all ended (`all(task.done() for task in loops)`).
    pub fn loops_done(&self) -> bool {
        self.loops
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .all(|(_, h)| h.is_finished())
    }

    /// Wait for the events pump (`await agent.loops[0]`).
    pub async fn wait_events_loop(&self) {
        let (key, handle) = {
            let mut loops = self.loops.lock().unwrap_or_else(|e| e.into_inner());
            if loops.is_empty() {
                return;
            }
            let (key, h) = loops.remove(0);
            // A stand-in that ends at once, so `loops_done` still sees three.
            loops.insert(0, (key, tokio::spawn(async {})));
            (key, h)
        };
        let _ = handle.await;
        // Let the stand-in end too, so `loops_done` is true once the pumps are.
        loop {
            let done = self
                .loops
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .find(|(k, _)| *k == key)
                .is_none_or(|(_, h)| h.is_finished());
            if done {
                break;
            }
            tokio::task::yield_now().await;
        }
    }

    pub async fn close(self: &Arc<Self>) -> Result<(), PyErr> {
        self.state().closed = true;
        self.cancel_tools();
        // A provider disconnect initiates shutdown from the event loop task itself.
        let me = current_key();
        let others: Vec<JoinHandle<()>> = {
            let mut loops = self.loops.lock().unwrap_or_else(|e| e.into_inner());
            let mut keep = Vec::new();
            let mut others = Vec::new();
            for (k, h) in loops.drain(..) {
                if Some(k) == me {
                    keep.push((k, h));
                } else {
                    h.abort();
                    others.push(h);
                }
            }
            *loops = keep;
            others
        };
        for h in others {
            let _ = h.await;
        }
        self.backend.close().await
    }

    /// Cancel the running tool calls and return them, so a caller can wait until they have let go of the session.
    /// The calling task is left alone: `task stop` is itself a tool and has to finish Session.stop and send its reply.
    pub fn cancel_tools(&self) -> Vec<ToolHandle> {
        let caller = current_key();
        let st = self.state();
        let mut out = Vec::new();
        for (k, t) in st.tasks.iter() {
            if Some(*k) == caller || *t.done.borrow() {
                continue;
            }
            t.cancel.cancel();
            out.push(ToolHandle { done: t.done.clone() });
        }
        out
    }

    /// The running tool calls and watchers, without cancelling them (`list(agent.tasks)` to gather).
    pub fn task_handles(&self) -> Vec<ToolHandle> {
        self.state()
            .tasks
            .values()
            .map(|t| ToolHandle { done: t.done.clone() })
            .collect()
    }

    /// Client mic PCM16 24 kHz. Never blocks the receive loop.
    pub fn feed_audio(&self, pcm: Vec<u8>) {
        let _ = self.audio_tx.try_send(Some(pcm));
    }

    /// `audio_q.put_nowait(None)`: ends the audio pump.
    pub fn end_audio(&self) {
        let _ = self.audio_tx.try_send(None);
    }

    // ----------------------------------------------------------------------------------------------------- pumps

    async fn audio_loop(self: Arc<Self>) {
        let Some(mut rx) = self.audio_rx.lock().unwrap_or_else(|e| e.into_inner()).take() else {
            return;
        };
        while let Some(Some(pcm)) = rx.recv().await {
            let now = self.s.now();
            {
                let mut st = self.state();
                st.metrics.audio_s += pcm.len() as f64 / 2.0 / 24000.0;
                if voiced(&pcm, 0.01) {
                    st.last_voice_t = now;
                }
            }
            if self.backend.send_audio(&pcm, 24000).await.is_err() {
                return; // the exception ends the pump, as it ends the Python task
            }
        }
    }

    /// Replace `frame_gap` (the Python tests assign `agent.frame_gap = lambda: 0`).
    pub fn set_frame_gap(&self, f: Option<Arc<dyn Fn() -> f64 + Send + Sync>>) {
        *self.frame_gap_override.lock().unwrap_or_else(|e| e.into_inner()) = f;
    }

    /// Seconds between frames right now.
    pub fn frame_gap(&self) -> f64 {
        if let Some(f) = self
            .frame_gap_override
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            return f();
        }
        let now = self.s.now();
        let st = self.state();
        let busy = now - st.last_voice_t < 1.0 || now - st.last_tool_t < self.busy_hold_s || !st.tasks.is_empty();
        let fast = 1.0 / self.backend.max_fps().max(0.05);
        if busy { fast } else { fast.max(self.idle_gap_s) }
    }

    /// Change-gated frames at <= the backend's fps (paced by activity); crops of small changes for backends that bill
    /// each image separately. Runs until cancelled or a send fails.
    pub async fn frames_loop(self: Arc<Self>) {
        let mut last_seq = 0i64;
        let mut last_sent = crate::clock::monotonic() - 1e9;
        let mut prev: Option<Image> = None;
        loop {
            let after = last_seq;
            let f = self.s.wait_frame(Box::new(move |f: &Frame| f.seq > after), 5.0).await;
            if f.is_none() {
                let f = self.s.newest_frame();
                let idle = self.backend.idle_s();
                if let Some(f) = f
                    && prev.is_some()
                    && idle > self.keepalive_s
                    && self.backend.send_frame(&f, "").await.is_err()
                {
                    return; // keeps the 120 s idle timer away
                }
                continue;
            }
            // Wait out the gap, but wake early when the user starts talking.
            loop {
                let wait = self.frame_gap() - (crate::clock::monotonic() - last_sent);
                if wait <= 0.0 {
                    break;
                }
                tokio::time::sleep(Duration::from_secs_f64(wait.min(0.1))).await;
            }
            let Some(f) = self.s.newest_frame() else {
                return;
            };
            last_seq = f.seq;
            let Ok(img) = decode_rgb(&f.jpeg) else {
                continue;
            };
            let (frac, bx) = diff_box(prev.as_ref(), &img, 24);
            let Some(bx) = bx else {
                self.state().metrics.frames_skipped += 1;
                continue;
            };
            let (mut send, mut note) = (f.clone(), String::new());
            if self.backend.prefers_crops() && prev.is_some() && frac < self.crop_below {
                match crop_frame(&f, &img, bx) {
                    Ok((c, n)) => {
                        send = c;
                        note = n;
                    }
                    Err(_) => return,
                }
                self.state().metrics.crops_sent += 1;
            }
            match self.backend.send_frame(&send, &note).await {
                Ok(true) => {
                    self.state().metrics.frames_sent += 1;
                    last_sent = crate::clock::monotonic();
                    prev = Some(img);
                }
                Ok(false) => {}
                Err(_) => return,
            }
        }
    }

    async fn events_loop(self: Arc<Self>) {
        let mut events = self.backend.clone().events();
        while let Some(ev) = events.next().await {
            let Ok(ev) = ev else {
                return; // the generator's exception ends the pump
            };
            self.on_event(ev.clone()).await;
            if ev.kind == "closed" {
                if self.s.is_live(self.id) {
                    self.s.live_stop_disconnected().await;
                }
                return;
            }
        }
    }

    fn t3(&self) -> f64 {
        round_to(self.s.now(), 3)
    }

    /// `_on_event(ev)`
    pub async fn on_event(self: &Arc<Self>, ev: LiveEvent) {
        let s = &self.s;
        match ev.kind.as_str() {
            "tool_call" => {
                let cid = ev.call_id.clone();
                let repeated = {
                    let st = self.state();
                    !cid.is_empty() && (st.tool_tasks.contains_key(&cid) || st.answered.iter().any(|(k, _)| *k == cid))
                };
                if repeated {
                    // The same call again (a reconnect that resends it): never a second click. A running call answers
                    // when it finishes.
                    let t = self.t3();
                    let answer = {
                        let mut st = self.state();
                        st.repeated_calls += 1;
                        st.trace.push(json!({"t": t, "repeated_call": ev.name}));
                        st.answered(&cid).cloned()
                    };
                    if let Some(answer) = answer {
                        self.reply(&ev, answer).await;
                    }
                    return;
                }
                self.spawn_tool(ev);
            }
            "tool_cancel" => {
                let ids: Vec<String> = match ev.args.get("ids") {
                    Some(Value::Array(a)) => a.iter().map(value_str).collect(),
                    _ => Vec::new(),
                };
                let mut st = self.state();
                for cid in ids {
                    let Some(key) = st.tool_tasks.get(&cid).copied() else {
                        continue;
                    };
                    let running = st
                        .tasks
                        .get(&key)
                        .filter(|t| !*t.done.borrow())
                        .map(|t| t.cancel.clone());
                    if let Some(cancel) = running {
                        st.cancelled_calls.insert(cid);
                        cancel.cancel();
                    }
                }
            }
            "transcript_in" => {
                let t = self.t3();
                let (text400, final_) = {
                    let mut st = self.state();
                    st.user_text = if ev.final_ {
                        ev.text.clone()
                    } else {
                        format!("{}{}", st.user_text, ev.text)
                    };
                    let entry = json!({"t": t, "user": tail(&st.user_text, 200)});
                    st.trace.push(entry);
                    (tail(&st.user_text, 400).to_string(), ev.final_)
                };
                s.emit(
                    "live.transcript",
                    json!({"role": "user", "text": text400, "final": final_}),
                )
                .await;
            }
            "transcript_out" => {
                let text = {
                    let mut st = self.state();
                    st.agent_text.push_str(&ev.text);
                    tail(&st.agent_text, 400).to_string()
                };
                s.emit(
                    "live.transcript",
                    json!({"role": "agent", "text": text, "final": false}),
                )
                .await;
            }
            "audio_out" => {
                if self.speak {
                    s.emit_media(3, ev.audio.clone()).await;
                }
            }
            "activity" => {
                let now = s.now();
                {
                    let mut st = self.state();
                    st.metrics.speech_events.push((now, ev.active));
                    st.trace
                        .push(json!({"t": round_to(now, 3), "vad": if ev.active { "start" } else { "end" }}));
                    if ev.active {
                        st.user_text.clear();
                    }
                }
                s.emit("live.activity", json!({"who": "user", "active": ev.active}))
                    .await;
            }
            "interrupted" => {
                // Discard the partial reply before either turn_complete or the next reply arrives.
                {
                    let mut st = self.state();
                    st.agent_text.clear();
                    st.metrics.interrupts += 1;
                }
                s.emit(
                    "live.activity",
                    json!({"who": "agent", "active": false, "interrupted": true}),
                )
                .await;
            }
            "turn_complete" => {
                let t = self.t3();
                let text = {
                    let mut st = self.state();
                    let text = std::mem::take(&mut st.agent_text);
                    if strip(&text).is_empty() {
                        None
                    } else {
                        st.trace.push(json!({"t": t, "agent": tail(&text, 200)}));
                        Some(tail(&text, 400).to_string())
                    }
                };
                if let Some(text) = text {
                    s.emit("live.transcript", json!({"role": "agent", "text": text, "final": true}))
                        .await;
                }
            }
            "usage" => {
                if let Some(u) = ev.usage {
                    self.state().metrics.usage.add(&u);
                }
            }
            "error" => {
                self.state().metrics.errors.push(prefix(&ev.text, 200).to_string());
            }
            _ => {}
        }
    }

    fn spawn_tool(self: &Arc<Self>, ev: LiveEvent) {
        let key = self.next_key();
        let cancel = Arc::new(Cancel::default());
        let (done_tx, done_rx) = watch::channel(false);
        {
            let mut st = self.state();
            st.tasks.insert(
                key,
                TaskEntry {
                    cancel: cancel.clone(),
                    done: done_rx,
                },
            );
            if !ev.call_id.is_empty() {
                st.tool_tasks.insert(ev.call_id.clone(), key);
            }
        }
        let me = self.clone();
        let cid = ev.call_id.clone();
        let fut = async move {
            me.run_tool(ev, cancel).await;
            {
                let mut st = me.state();
                st.tasks.remove(&key);
                if !cid.is_empty() {
                    st.cancelled_calls.remove(&cid);
                    // Cancelled before it answered: still never run again.
                    if !st.answered.iter().any(|(k, _)| *k == cid) {
                        st.answered
                            .push((cid.clone(), json!({"ok": false, "error": "cancelled"})));
                    }
                    if st.tool_tasks.get(&cid) == Some(&key) {
                        st.tool_tasks.remove(&cid);
                    }
                }
            }
            let _ = done_tx.send(true);
        };
        tokio::spawn(CURRENT.scope(key, fut));
    }

    // ----------------------------------------------------------------------------------------------------- tools

    async fn run_tool(self: &Arc<Self>, ev: LiveEvent, cancel: Arc<Cancel>) {
        let t0 = self.s.now();
        self.state().last_tool_t = t0;
        let outcome = tokio::select! {
            r = self.dispatch(&ev.name, &ev.args) => Some(r),
            _ = cancel.cancelled() => None,
        };
        let result = match outcome {
            None => {
                let mine = self.state().cancelled_calls.remove(&ev.call_id);
                if !mine {
                    self.reply(&ev, json!({"ok": false, "error": "stopped by the user"}))
                        .await;
                }
                return;
            }
            Some(r) => r,
        };
        self.finish_tool(&ev, t0, result).await;
    }

    /// `await agent._tool(ev)` run in place (no task): the handler, its metrics and trace, and the reply.
    pub async fn tool(self: &Arc<Self>, ev: &LiveEvent) {
        let t0 = self.s.now();
        self.state().last_tool_t = t0;
        let result = self.dispatch(&ev.name, &ev.args).await;
        self.finish_tool(ev, t0, result).await;
    }

    async fn finish_tool(self: &Arc<Self>, ev: &LiveEvent, t0: f64, result: Value) {
        let done = self.s.now();
        {
            let mut st = self.state();
            st.last_tool_t = done;
            let ok = match result.get("ok") {
                None => true,
                Some(v) => !value_is_falsy(v),
            };
            st.metrics
                .tool_calls
                .push(json!({"t": t0, "done_t": done, "name": ev.name, "args": ev.args, "ok": ok}));
            st.trace.push(json!({
                "t": round_to(t0, 3),
                "ms": ((done - t0) * 1000.0).round_ties_even() as i64,
                "tool": ev.name,
                "args": ev.args,
                "result": result,
            }));
        }
        self.reply(ev, result).await;
    }

    /// The handler's result, with the Python's error results for exceptions.
    pub async fn dispatch(self: &Arc<Self>, name: &str, args: &Value) -> Value {
        const PARAMS: &[(&str, &[&str])] = &[
            ("act", &["lines"]),
            ("find", &["target"]),
            ("check", &["question"]),
            ("say", &["text"]),
            ("task", &["op", "text"]),
            ("draw", &["lines"]),
        ];
        let Some((_, params)) = PARAMS.iter().find(|(n, _)| *n == name) else {
            return json!({"ok": false, "error": format!("unknown tool {name}")});
        };
        let bad = |msg: String| json!({"ok": false, "error": prefix(&format!("bad arguments: {msg}"), 200)});
        let Value::Object(args) = args else {
            return bad(format!(
                "starling.live.agent.LiveAgent.tool_{name}() argument after ** must be a mapping, not {}",
                type_name(args)
            ));
        };
        if let Some(k) = args.keys().find(|k| !params.contains(&k.as_str())) {
            return bad(format!(
                "LiveAgent.tool_{name}() got an unexpected keyword argument '{k}'"
            ));
        }
        let r: ToolResult = match name {
            "act" => self.tool_act(args).await,
            "find" => self.tool_find(args).await,
            "check" => self.tool_check(args).await,
            "say" => self.tool_say(args).await,
            "task" => self.tool_task(args).await,
            _ => self.tool_draw(args).await,
        };
        match r {
            Ok(v) => v,
            Err(e) if e.type_name == "TypeError" => bad(e.message),
            Err(e) => json!({"ok": false, "error": exc_text(&e)}),
        }
    }

    async fn reply(&self, ev: &LiveEvent, result: Value) {
        if !ev.call_id.is_empty() {
            let mut st = self.state();
            match st.answered.iter_mut().find(|(k, _)| *k == ev.call_id) {
                Some(slot) => slot.1 = result.clone(),
                None => st.answered.push((ev.call_id.clone(), result.clone())),
            }
            while st.answered.len() > 64 {
                st.answered.remove(0);
            }
        }
        if let Err(e) = self.backend.send_tool_result(&ev.call_id, &ev.name, &result).await {
            self.state()
                .metrics
                .errors
                .push(prefix(&format!("tool reply: {}", e.message), 200).to_string());
        }
    }

    fn add_ref(&self, found: Found) -> String {
        let mut st = self.state();
        let key = format!("t{}", st.refs.len() + 1);
        st.refs.push((key.clone(), found));
        key
    }

    async fn find(&self, target: &str, wait_s: f64) -> Result<Option<Found>, PyErr> {
        match self.resolver.as_ref() {
            Some(r) => r.find(target, wait_s).await,
            None => Err(PyErr::new(
                "AttributeError",
                "'NoneType' object has no attribute 'find'",
            )),
        }
    }

    async fn tool_find(&self, args: &Map<String, Value>) -> ToolResult {
        let target = str_param(args, "target", "").map_err(|v| {
            PyErr::new(
                "AttributeError",
                format!("'{}' object has no attribute 'lower'", type_name(v)),
            )
        })?;
        let Some(f) = self.find(target, 0.6).await? else {
            return Ok(json!({"ok": true, "found": false, "target": target}));
        };
        self.s
            .emit(
                "ink.draw",
                json!({
                    "shape": "circle",
                    "params": {"x": f.x - 14, "y": f.y - 14, "w": 28, "h": 28},
                    "color": "#4285ff",
                    "ttl_ms": 900,
                }),
            )
            .await;
        let (label, via) = (f.label.clone(), f.via.clone());
        let r = self.add_ref(f);
        Ok(json!({"ok": true, "found": true, "ref": r, "label": label, "via": via}))
    }

    /// Replace @"target" / @tN with coordinates: Ok(Ok(line)) or Ok(Err(error)).
    pub async fn resolve_line(&self, line: &str) -> Result<Result<String, String>, PyErr> {
        let m_verb = VERB.match_(line);
        let (verb, verb_end) = match &m_verb {
            Some(c) => {
                let word = c.get(1).map_or("", |m| m.as_str()).to_ascii_lowercase();
                let verb = VERB_ALIASES
                    .iter()
                    .find(|(k, _)| *k == word)
                    .map_or(word.clone(), |(_, v)| (*v).to_string());
                (verb, c.get(0).map_or(0, |m| m.end()))
            }
            None => (String::new(), 0),
        };
        let mut resolved = line.to_string();
        let matches = ref_matches(&resolved);
        if ref_verbs().contains(&verb.as_str()) && !matches.is_empty() {
            let mut parts = String::new();
            let mut pos = 0;
            let target_at = line.len() - lstrip(&line[verb_end..]).len();
            for (start, end, g1, g2, g3) in matches {
                if verb == "point" && start != target_at {
                    continue;
                }
                parts.push_str(&resolved[pos..start]);
                let desc = g1.or(g2);
                let f = match desc {
                    Some(desc) => {
                        let Some(f) = self.find(&desc, 1.5).await? else {
                            return Ok(Err(format!("could not find {} on screen", repr(&desc))));
                        };
                        self.add_ref(f.clone());
                        f
                    }
                    None => {
                        let key = g3.unwrap_or_default();
                        match self.state().ref_of(&key).cloned() {
                            Some(f) => f,
                            None => return Ok(Err(format!("unknown ref {key}"))),
                        }
                    }
                };
                parts.push_str(&format!("{} {}", f.x, f.y));
                pos = end;
            }
            parts.push_str(&resolved[pos..]);
            resolved = parts;
        }
        let frame = self.s.newest_frame();
        let p = parse_line(
            &resolved,
            frame.as_ref().map(|f| f.width),
            frame.as_ref().map(|f| f.height),
            0,
            None,
        );
        let cmd = match p {
            Some(Parsed::Rejected(r)) => return Ok(Err(format!("bad line {}: {}", repr(line), r.reason))),
            None => return Ok(Err(format!("not a command: {}", repr(line)))),
            Some(Parsed::Command(c)) => c,
        };
        if POINTER.contains(&cmd.verb.as_str()) {
            let arg = |k: &str| -> Result<i64, PyErr> {
                cmd.args
                    .get(k)
                    .and_then(Value::as_i64)
                    .ok_or_else(|| PyErr::new("KeyError", repr(k)))
            };
            let pts = if cmd.verb == "drag" {
                vec![(arg("x1")?, arg("y1")?), (arg("x2")?, arg("y2")?)]
            } else {
                vec![(arg("x")?, arg("y")?)]
            };
            let st = self.state();
            for (x, y) in pts {
                let near = st
                    .refs
                    .iter()
                    .any(|(_, f)| (f.x - x).abs() <= RAW_TOLERANCE_PX && (f.y - y).abs() <= RAW_TOLERANCE_PX);
                if !near {
                    return Ok(Err(format!(
                        "{}: use @\"description\" or a find ref, not raw coordinates",
                        repr(line)
                    )));
                }
            }
        }
        Ok(Ok(resolved))
    }

    async fn tool_act(&self, args: &Map<String, Value>) -> ToolResult {
        // A value that cannot be sliced fails at `lines[:12]`, inside the turn.
        let lines = match read_lines(args) {
            Ok(Lines::Empty) => return Ok(json!({"ok": false, "error": "no lines"})),
            Ok(Lines::Items(lines)) => Ok(lines),
            Err(e) => Err(e),
        };
        let mut done: Vec<String> = Vec::new();
        let _lock = self.act_lock.lock().await;
        // One turn for the whole batch: a typed request, an instant command or a delegated task cannot start between
        // two lines (while the next target is looked up) and act in the middle.
        let turn = self.s.live_turn();
        if !turn.held() {
            return Ok(json!({
                "ok": false,
                "done": done,
                "error": "busy: another action is running (task stop to cancel it)",
            }));
        }
        for line in &lines? {
            let line = strip(item_str(line)?);
            let resolved = match self.resolve_line(line).await? {
                Ok(r) => r,
                Err(err) => return Ok(json!({"ok": false, "done": done, "error": err})),
            };
            let out = self.s.live_act(vec![resolved]).await?;
            let status = out.last().cloned().unwrap_or_else(|| "no result".to_string());
            done.push(status.clone());
            let now = self.s.now();
            self.state().last_act_t = Some(now);
            if act_failed(&status) {
                return Ok(json!({"ok": false, "done": done, "error": status}));
            }
        }
        drop(turn);
        Ok(json!({"ok": true, "done": done}))
    }

    /// Draw lines only (draw.py), through the same path as act: the brain's draw limits, the client's checks.
    /// @"target" becomes its centre.
    async fn tool_draw(&self, args: &Map<String, Value>) -> ToolResult {
        let Lines::Items(lines) = read_lines(args)? else {
            return Ok(json!({"ok": false, "error": "no lines"}));
        };
        let frame = self.s.newest_frame();
        let mut ready = Vec::new();
        for line in &lines {
            let mut line = strip(item_str(line)?).to_string();
            while let Some((start, end, g1, g2, g3)) = ref_matches(&line).into_iter().next() {
                let desc = g1.or(g2);
                let f = match &desc {
                    Some(d) => self.find(d, 1.5).await?,
                    None => self.state().ref_of(g3.as_deref().unwrap_or("")).cloned(),
                };
                let Some(f) = f else {
                    let what = desc.or(g3).unwrap_or_default();
                    return Ok(json!({"ok": false, "error": format!("could not find {} on screen", repr(&what))}));
                };
                if desc.is_some() {
                    self.add_ref(f.clone());
                }
                line = format!("{}{} {}{}", &line[..start], f.x, f.y, &line[end..]);
            }
            let p = parse_line(
                &line,
                frame.as_ref().map(|f| f.width),
                frame.as_ref().map(|f| f.height),
                0,
                None,
            );
            match p {
                Some(Parsed::Command(c)) if ALL_DRAW_VERBS.contains(&c.verb.as_str()) => ready.push(c.raw),
                other => {
                    let reason = match other {
                        Some(Parsed::Rejected(r)) => r.reason,
                        _ => "not a draw line".to_string(),
                    };
                    return Ok(json!({"ok": false, "error": format!("{}: {}", repr(&line), reason)}));
                }
            }
        }
        let out = {
            let _lock = self.act_lock.lock().await;
            self.s.live_act(ready).await?
        };
        let ok = !out
            .iter()
            .any(|o| o.contains("denied") || o.contains("error") || o.contains("not drawn"));
        Ok(json!({"ok": ok, "done": out}))
    }

    async fn tool_check(&self, args: &Map<String, Value>) -> ToolResult {
        let question = match args.get("question") {
            None => "Is the task done?".to_string(),
            Some(v) if value_is_falsy(v) => "Is the task done?".to_string(),
            Some(v) => value_str(v),
        };
        let last_act_t = self.state().last_act_t;
        if let Some(t) = last_act_t {
            // look at a frame taken after the last action
            self.s.wait_frame(Box::new(move |f: &Frame| f.t > t + 0.15), 1.2).await;
        }
        let Some(frame) = self.s.newest_frame() else {
            return Ok(json!({"ok": false, "error": "no screen frame"}));
        };
        let Some(decider) = self.decider.as_ref() else {
            return Err(PyErr::new(
                "AttributeError",
                "'NoneType' object has no attribute 'decide'",
            ));
        };
        let q = [Question::new("check", "predicate", question)];
        let images = [frame];
        let answers = match tokio::time::timeout(Duration::from_secs(8), decider.decide(&q, "", &images, None)).await {
            Err(_) => return Err(PyErr::new("TimeoutError", "")),
            Ok(Err(e)) => return Err(PyErr::new(e.type_name(), e.message())),
            Ok(Ok(a)) => a,
        };
        self.state().metrics.decisions += 1;
        let Some(p) = answers.first().and_then(|a| a.probability) else {
            return Ok(json!({"ok": false, "error": "no answer"}));
        };
        Ok(json!({"ok": true, "answer": if p >= 0.5 { "yes" } else { "no" }, "probability": round_to(p, 2)}))
    }

    async fn tool_say(&self, args: &Map<String, Value>) -> ToolResult {
        let text = match args.get("text") {
            None => Value::String(String::new()),
            Some(Value::String(s)) => Value::String(prefix(s, 300).to_string()),
            Some(Value::Array(a)) => Value::Array(a.iter().take(300).cloned().collect()),
            Some(Value::Object(_)) => return Err(PyErr::new("KeyError", "slice(None, 300, None)")),
            Some(v) => {
                return Err(PyErr::new(
                    "TypeError",
                    format!("'{}' object is not subscriptable", type_name(v)),
                ));
            }
        };
        self.s.emit("say", json!({"text": text})).await;
        Ok(json!({"ok": true}))
    }

    async fn tool_task(self: &Arc<Self>, args: &Map<String, Value>) -> ToolResult {
        let s = &self.s;
        let op = match args.get("op") {
            None => "status".to_string(),
            Some(Value::String(op)) => op.clone(),
            Some(_) => String::new(), // compares unequal to every op: the status list
        };
        let text = match str_param(args, "text", "") {
            Ok(t) => t.to_string(),
            Err(v) if op == "delegate" => {
                return Err(PyErr::new(
                    "AttributeError",
                    format!("'{}' object has no attribute 'strip'", type_name(v)),
                ));
            }
            Err(v) => value_str(v),
        };
        match op.as_str() {
            "delegate" => {
                if strip(&text).is_empty() {
                    return Ok(json!({"ok": false, "error": "delegate needs text"}));
                }
                // The live model wrote this text: never a user task for memory.
                let t = match s.start(&text, false).await {
                    Ok(t) => t,
                    Err(e) if e.type_name == "ValueError" => return Ok(json!({"ok": false, "error": e.message})),
                    Err(e) => return Err(e),
                };
                let task_id = t.get("task_id").cloned().unwrap_or(Value::Null);
                self.spawn_watcher(task_id.clone());
                Ok(json!({
                    "ok": true,
                    "task_id": task_id,
                    "state": t.get("state").cloned().unwrap_or(Value::Null),
                    "note": "the planner is working; you will get a note when it ends",
                }))
            }
            "add" => {
                let id = s.add_task(&text);
                s.publish_tasks().await;
                Ok(json!({"ok": true, "task_id": id}))
            }
            "stop" => {
                s.stop().await;
                Ok(json!({"ok": true}))
            }
            _ => Ok(json!({"ok": true, "tasks": s.recent_tasks(8)})),
        }
    }

    fn spawn_watcher(self: &Arc<Self>, task_id: Value) {
        let key = self.next_key();
        let cancel = Arc::new(Cancel::default());
        let (done_tx, done_rx) = watch::channel(false);
        self.state().tasks.insert(
            key,
            TaskEntry {
                cancel: cancel.clone(),
                done: done_rx,
            },
        );
        let me = self.clone();
        let fut = async move {
            tokio::select! {
                _ = me.watch_delegate(task_id) => {},
                _ = cancel.cancelled() => {},
            }
            me.state().tasks.remove(&key);
            let _ = done_tx.send(true);
        };
        tokio::spawn(CURRENT.scope(key, fut));
    }

    async fn watch_delegate(&self, task_id: Value) {
        self.s.wait_job().await;
        let d = self.s.describe_task(&task_id);
        let note = match d.get("notes") {
            Some(Value::Array(n)) if !n.is_empty() => value_str(n.last().expect("non-empty")),
            _ => String::new(),
        };
        let state = d.get("state").map(value_str).unwrap_or_else(|| "None".into());
        let text = crate::brand::named(&format!(
            "[Starling note] Delegated task #{} ended ({}): {}",
            value_str(&task_id),
            state,
            note
        ));
        let _ = self.backend.send_text(prefix(&text, 500)).await;
    }

    // ---------------------------------------------------------------------------------------------------- report

    pub fn summary(&self) -> Value {
        let now = self.s.now();
        let st = self.state();
        let m = &st.metrics;
        let mins = ((now - m.started_t) / 60.0).max(1e-6);
        let errors: Vec<&String> = m.errors.iter().skip(m.errors.len().saturating_sub(5)).collect();
        json!({
            "provider": self.backend.name(),
            "frames_sent": m.frames_sent,
            "frames_per_min": round_to(m.frames_sent as f64 / mins, 1),
            "crops_sent": m.crops_sent,
            "audio_s": round_to(m.audio_s, 1),
            "tool_calls": m.tool_calls.len(),
            "usage": m.usage.to_value(),
            "cost_usd": round_to(m.usage.cost(&self.backend.model()), 5),
            "resolver": self.resolver.as_ref().map_or(json!({}), |r| r.stats()),
            "decisions": m.decisions,
            "interrupts": m.interrupts,
            "errors": errors,
        })
    }
}
