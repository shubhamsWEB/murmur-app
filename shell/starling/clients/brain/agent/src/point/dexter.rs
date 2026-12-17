//! Port of src/starling/point/dexter.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
//! shell/starling/LICENSE).
//!
//! DexterPointer: a fast pointer lane backed by a dexter-server.
//!
//! The planner hands over one short instruction (`Click the "Apply" button`).
//! This client streams the target app's frames and a virtual cursor to a
//! dexter-server (local MLX on a Mac, or a GPU box) at the server's control rate,
//! asks for a step every few frames, and turns each step into Starling command
//! lines that the caller dispatches through the safety gate and the client.
//!
//! Privacy: frames come only from the session ring, which the client fills with
//! target-app frames masked to that app's windows. The session never builds a
//! pointer outside Private mode (whole-screen capture). An optional guard box refuses any frame lit
//! outside it before it leaves the brain.
//!
//! The cursor Dexter sees is virtual: the last point this lane commanded. In
//! background mode the real pointer never moves, so a small arrow is drawn at the
//! virtual point on each frame sent, like the cursor Dexter was trained to see.
//!
//! Port notes:
//! - The socket is [`DexterSocket`], opened by a [`DexterConnect`] (Python's `connect` argument). The Python's
//!   default is the `websockets` package; this crate has no WebSocket client, so the embedding app supplies the
//!   connector (with `Authorization: Bearer <key>` when `key` is set, no compression, 1 MiB messages, no proxy, a
//!   10 s open timeout, as the Python opens it). Without one, `point` ends with "cannot reach dexter-server".
//! - Frames decode as Pillow decodes them ([`crate::capture::jpeg`], libjpeg-turbo's arithmetic) and the cursor is
//!   the pixels Pillow's `ImageDraw.polygon(CURSOR, fill=white, outline=black)` draws ([`CURSOR_PIXELS`], recorded
//!   from Pillow). The JPEG sent is encoded by `capture::gate::encode_jpeg` at quality 50: the same picture, not the
//!   same bytes as libjpeg's.
//! - Times are tokio's clock (`time.perf_counter()` and `time.monotonic()` in the Python), so tests can pause it.
//! - `STEP_TIMEOUT_S` is also a field (`step_timeout_s`), for the test that shortens it (Python monkeypatches it).

use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};

use tokio::sync::Notify;
use tokio::time::{Duration, Instant};

use super::gestures::{Lane, classify, presses_twice, to_px};
use super::wire::{self, Actions, Decoded, Rect, ServerConfig, WsMessage};
use crate::capture::gate::{Image, Mode, encode_jpeg};
use crate::capture::ring::FrameRing;
use crate::types::Frame;
use starling_pycompat::text;

/// what Dexter's own client sends
pub const JPEG_QUALITY: u8 = 50;
pub const LIT: u8 = 24;
/// first MLX forward pass compiles kernels
pub const WARMUP_TIMEOUT_S: f64 = 240.0;
pub const STEP_TIMEOUT_S: f64 = 10.0;
pub const OPEN_TIMEOUT_S: f64 = 10.0;
pub const CURSOR: [(i64, i64); 7] = [(0, 0), (0, 17), (4, 13), (7, 20), (10, 19), (7, 12), (12, 12)];
pub const PRESSES: [&str; 4] = ["click", "double", "drag", "scroll"];

/// What Pillow's `ImageDraw.Draw(img).polygon(CURSOR, fill=(255, 255, 255), outline=(0, 0, 0))` paints, as
/// (dx, dy, level) from the cursor point: level 255 (fill) or 0 (outline), every band. Recorded from Pillow 13
/// (tests/fixtures/point.json `images.cursor` holds the recording; tests/point.rs checks it).
pub const CURSOR_PIXELS: [(i64, i64, u8); 138] = [
    (0, 0, 0),
    (0, 1, 0),
    (1, 1, 0),
    (0, 2, 0),
    (1, 2, 255),
    (2, 2, 0),
    (0, 3, 0),
    (1, 3, 255),
    (2, 3, 255),
    (3, 3, 0),
    (0, 4, 0),
    (1, 4, 255),
    (2, 4, 255),
    (3, 4, 255),
    (4, 4, 0),
    (0, 5, 0),
    (1, 5, 255),
    (2, 5, 255),
    (3, 5, 255),
    (4, 5, 255),
    (5, 5, 0),
    (0, 6, 0),
    (1, 6, 255),
    (2, 6, 255),
    (3, 6, 255),
    (4, 6, 255),
    (5, 6, 255),
    (6, 6, 0),
    (0, 7, 0),
    (1, 7, 255),
    (2, 7, 255),
    (3, 7, 255),
    (4, 7, 255),
    (5, 7, 255),
    (6, 7, 255),
    (7, 7, 0),
    (0, 8, 0),
    (1, 8, 255),
    (2, 8, 255),
    (3, 8, 255),
    (4, 8, 255),
    (5, 8, 255),
    (6, 8, 255),
    (7, 8, 255),
    (8, 8, 0),
    (0, 9, 0),
    (1, 9, 255),
    (2, 9, 255),
    (3, 9, 255),
    (4, 9, 255),
    (5, 9, 255),
    (6, 9, 255),
    (7, 9, 255),
    (8, 9, 255),
    (9, 9, 0),
    (0, 10, 0),
    (1, 10, 255),
    (2, 10, 255),
    (3, 10, 255),
    (4, 10, 255),
    (5, 10, 255),
    (6, 10, 255),
    (7, 10, 255),
    (8, 10, 255),
    (9, 10, 255),
    (10, 10, 0),
    (0, 11, 0),
    (1, 11, 255),
    (2, 11, 255),
    (3, 11, 255),
    (4, 11, 255),
    (5, 11, 255),
    (6, 11, 255),
    (7, 11, 255),
    (8, 11, 255),
    (9, 11, 255),
    (10, 11, 255),
    (11, 11, 0),
    (0, 12, 0),
    (1, 12, 255),
    (2, 12, 255),
    (3, 12, 255),
    (4, 12, 255),
    (5, 12, 255),
    (6, 12, 255),
    (7, 12, 0),
    (8, 12, 0),
    (9, 12, 0),
    (10, 12, 0),
    (11, 12, 0),
    (12, 12, 0),
    (0, 13, 0),
    (1, 13, 255),
    (2, 13, 255),
    (3, 13, 255),
    (4, 13, 0),
    (5, 13, 255),
    (6, 13, 255),
    (7, 13, 0),
    (0, 14, 0),
    (1, 14, 255),
    (2, 14, 255),
    (3, 14, 0),
    (4, 14, 0),
    (5, 14, 255),
    (6, 14, 255),
    (7, 14, 255),
    (8, 14, 0),
    (0, 15, 0),
    (1, 15, 255),
    (2, 15, 0),
    (5, 15, 0),
    (6, 15, 255),
    (7, 15, 255),
    (8, 15, 0),
    (0, 16, 0),
    (1, 16, 0),
    (5, 16, 0),
    (6, 16, 255),
    (7, 16, 255),
    (8, 16, 255),
    (9, 16, 0),
    (0, 17, 0),
    (6, 17, 0),
    (7, 17, 255),
    (8, 17, 255),
    (9, 17, 0),
    (6, 18, 0),
    (7, 18, 255),
    (8, 18, 255),
    (9, 18, 255),
    (10, 18, 0),
    (7, 19, 0),
    (8, 19, 255),
    (9, 19, 0),
    (10, 19, 0),
    (7, 20, 0),
    (8, 20, 0),
];

/// Bad pointer config or a dexter-server this client cannot use (Python's `PointerError(ValueError)`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PointerError(pub String);

impl std::fmt::Display for PointerError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for PointerError {}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct PointResult {
    /// done | pressed (dry-run) | impossible | timeout | stopped | error
    pub status: String,
    pub detail: String,
    pub steps: i64,
    /// request sent -> step received
    pub step_ms: Vec<f64>,
    /// as the server reports it
    pub inference_ms: Vec<f64>,
    pub lines: Vec<String>,
    /// connect + view + warmup + session
    pub setup_ms: f64,
    /// instruction -> first click-like line
    pub first_press_ms: Option<f64>,
    pub capture: Option<Rect>,
}

/// Python's `f"{x:.0f}"`.
pub fn f0(x: f64) -> String {
    if x.is_nan() {
        return "nan".into();
    }
    if x.is_infinite() {
        return if x > 0.0 { "inf".into() } else { "-inf".into() };
    }
    format!("{x:.0}")
}

impl PointResult {
    pub fn new(status: &str) -> PointResult {
        PointResult {
            status: status.into(),
            ..PointResult::default()
        }
    }

    pub fn with_detail(status: &str, detail: impl Into<String>) -> PointResult {
        PointResult {
            status: status.into(),
            detail: detail.into(),
            ..PointResult::default()
        }
    }

    pub fn summary(&self) -> String {
        let mut s = format!("pointer {}", self.status);
        if !self.detail.is_empty() {
            s += &format!(" ({})", self.detail);
        }
        let sorted = |v: &[f64]| {
            let mut o = v.to_vec();
            o.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
            o
        };
        if !self.step_ms.is_empty() {
            let o = sorted(&self.step_ms);
            s += &format!(
                ", {} steps, step median {} ms, max {} ms",
                self.steps,
                f0(o[o.len() / 2]),
                f0(o[o.len() - 1])
            );
        }
        if !self.inference_ms.is_empty() {
            let o = sorted(&self.inference_ms);
            s += &format!(", inference median {} ms", f0(o[o.len() / 2]));
        }
        s += &format!(", setup {} ms", f0(self.setup_ms));
        if let Some(fp) = self.first_press_ms {
            s += &format!(", first press {} ms", f0(fp));
        }
        s
    }
}

/// Validate a dexter-server URL. Errors never echo the URL: it may hold a secret.
pub fn check_url(url: &str) -> Result<String, PointerError> {
    use crate::open_links::urlparse::urlsplit;
    let Ok(parts) = urlsplit(url) else {
        return Err(PointerError("dexter url is not a valid URL".into()));
    };
    let has_userinfo = parts.username().is_some() || parts.password().is_some() || parts.netloc.contains('@');
    // First, so no later error can print a URL that carries a key.
    let head = url.split_once("/ws").map_or(url, |(a, _)| a);
    if has_userinfo || head.contains('@') {
        return Err(PointerError(
            "dexter url must not carry a user or password; set STARLING_DEXTER_KEY instead".into(),
        ));
    }
    if !matches!(parts.scheme.as_str(), "ws" | "wss") || parts.hostname().is_none() {
        let scheme = if parts.scheme.is_empty() {
            "none"
        } else {
            parts.scheme.as_str()
        };
        return Err(PointerError(format!(
            "dexter url must be ws:// or wss://host:port/ws (got scheme {})",
            text::repr(scheme)
        )));
    }
    if parts.path != "/ws" || !parts.query.is_empty() || !parts.fragment.is_empty() {
        return Err(PointerError("dexter-server speaks on the /ws path only".into()));
    }
    Ok(url.to_string())
}

pub fn is_loopback(host: Option<&str>) -> bool {
    let Some(host) = host.filter(|h| !h.is_empty()) else {
        return false;
    };
    if text::lower(host) == "localhost" {
        return true;
    }
    // any other name may resolve off this Mac
    crate::open_links::urlparse::ip_address(host).is_ok_and(|ip| ip.is_loopback())
}

/// ws:// to a host other than this Mac: frames would cross the network unencrypted. Err: urlsplit's ValueError.
pub fn cleartext_remote(url: &str) -> Result<bool, String> {
    let parts = crate::open_links::urlparse::urlsplit(url)?;
    Ok(parts.scheme == "ws" && !is_loopback(parts.hostname().as_deref()))
}

/// `img.convert("L").point(lambda v: 255 if v > LIT else 0).getbbox()`: (x0, y0, x1, y1), x1 and y1 exclusive.
pub fn lit_bbox(img: &Image) -> Option<(i64, i64, i64, i64)> {
    let g = img.convert(Mode::L);
    let (w, h) = (g.width as usize, g.height as usize);
    let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0usize, 0usize);
    for y in 0..h {
        let row = &g.data[y * w..(y + 1) * w];
        let Some(first) = row.iter().position(|v| *v > LIT) else {
            continue;
        };
        let last = row.iter().rposition(|v| *v > LIT).unwrap();
        x0 = x0.min(first);
        x1 = x1.max(last + 1);
        y0 = y0.min(y);
        y1 = y + 1;
    }
    (x0 != usize::MAX).then_some((x0 as i64, y0 as i64, x1 as i64, y1 as i64))
}

/// `Image.open(BytesIO(jpeg), formats=["JPEG"]).convert("RGB")`, decoded as Pillow (libjpeg-turbo) decodes it, or
/// by `zune-jpeg` for what that decoder does not take (progressive, CMYK).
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

/// `_encode` before the JPEG step: `img.crop(capture)` (black past the image's edges, as Pillow pads), and the
/// cursor drawn at `cursor` (frame px) when `draw_cursor`.
pub fn crop_with_cursor(img: &Image, capture: &Rect, cursor: Option<(i64, i64)>, draw_cursor: bool) -> Image {
    let rgb = img.convert(Mode::Rgb);
    let (cw, ch) = (capture.w.max(0) as usize, capture.h.max(0) as usize);
    let mut data = vec![0u8; cw * ch * 3];
    for y in 0..ch {
        let sy = capture.y + y as i64;
        if sy < 0 || sy >= rgb.height as i64 {
            continue;
        }
        for x in 0..cw {
            let sx = capture.x + x as i64;
            if sx < 0 || sx >= rgb.width as i64 {
                continue;
            }
            let si = (sy as usize * rgb.width as usize + sx as usize) * 3;
            data[(y * cw + x) * 3..(y * cw + x) * 3 + 3].copy_from_slice(&rgb.data[si..si + 3]);
        }
    }
    if draw_cursor && let Some((px, py)) = cursor {
        let (cx, cy) = (px - capture.x, py - capture.y);
        for &(dx, dy, level) in CURSOR_PIXELS.iter() {
            let (x, y) = (cx + dx, cy + dy);
            if x >= 0 && y >= 0 && (x as usize) < cw && (y as usize) < ch {
                let i = (y as usize * cw + x as usize) * 3;
                data[i..i + 3].fill(level);
            }
        }
    }
    Image {
        mode: Mode::Rgb,
        width: cw as u32,
        height: ch as u32,
        data,
    }
}

/// Request pacing, ported from Dexter's step player (Python's `_Steps`).
#[derive(Debug, Clone, PartialEq)]
pub struct Steps {
    pub stride: i64,
    pub last_request: Option<i64>,
    pub awaiting: bool,
    pub request_after: i64,
    pub steps_end: i64,
    /// (frame_id, row) to report as state
    pub rows: VecDeque<(i64, [f64; 5])>,
}

impl Steps {
    pub fn new(stride: i64) -> Steps {
        Steps {
            stride,
            last_request: None,
            awaiting: false,
            request_after: 0,
            steps_end: 0,
            rows: VecDeque::new(),
        }
    }

    pub fn due(&self, frame: i64) -> bool {
        let Some(last) = self.last_request else { return true };
        !self.awaiting && frame >= self.request_after && frame - last >= self.stride
    }

    pub fn requested(&mut self, frame: i64) {
        self.last_request = Some(frame);
        self.awaiting = true;
    }

    pub fn take(&mut self, actions: &Actions, frame: i64) {
        let start = frame.max(self.steps_end);
        let n = actions.rows.len() as i64;
        let end = start + n;
        self.steps_end = end;
        self.awaiting = false;
        let offset = actions.first_frame_id - actions.read_frame_id;
        self.request_after = if presses_twice(&actions.rows, 0.5) {
            end
        } else {
            start + 1.max(n - offset)
        };
        self.rows
            .extend(actions.rows.iter().enumerate().map(|(i, row)| (start + i as i64, *row)));
    }
}

// ------------------------------------------------------------------ socket

pub type BoxFut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// An exception from the socket: `kind` is the Python exception class name it stands for ("ConnectionClosedError",
/// "ConnectionRefusedError", ...); `os` marks an OSError (one of its subclasses).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SocketError {
    pub kind: String,
    pub message: String,
    pub os: bool,
}

impl SocketError {
    pub fn new(kind: &str, message: &str, os: bool) -> SocketError {
        SocketError {
            kind: kind.into(),
            message: message.into(),
            os,
        }
    }
}

/// One open WebSocket to a dexter-server. `send` and `recv` may run at the same time (the session sends frames while
/// a task waits for steps).
pub trait DexterSocket: Send + Sync {
    fn send(&self, data: Vec<u8>) -> BoxFut<'_, Result<(), SocketError>>;
    fn recv(&self) -> BoxFut<'_, Result<WsMessage, SocketError>>;
    fn close(&self) -> BoxFut<'_, Result<(), SocketError>>;
}

/// Opens a socket to `url`, sending `Authorization: Bearer <key>` when a key is given.
pub trait DexterConnect: Send + Sync {
    fn connect<'a>(
        &'a self,
        url: &'a str,
        key: Option<&'a str>,
    ) -> BoxFut<'a, Result<Arc<dyn DexterSocket>, SocketError>>;
}

/// The frame check run on every frame before it leaves the brain (privacy.check against a box); Err is the
/// exception's text.
pub type Guard = Arc<dyn Fn(&[u8]) -> Result<(), String> + Send + Sync>;
/// Runs one command line through the gate and the client: Ok(ran), or Err(the exception's class name).
pub type Dispatch = Arc<dyn Fn(String) -> BoxFut<'static, Result<bool, String>> + Send + Sync>;
pub type ShouldStop = Arc<dyn Fn() -> bool + Send + Sync>;

/// What can end a session early: the exceptions `point` turns into an error result.
#[derive(Debug, Clone, PartialEq)]
pub enum Fail {
    Pointer(String),
    Wire(String),
    /// OSError or TimeoutError: the class name
    Os(String),
    /// any other exception: class name and text
    Other(String, String),
}

impl From<wire::WireError> for Fail {
    fn from(e: wire::WireError) -> Fail {
        Fail::Wire(e.0)
    }
}

impl From<PointerError> for Fail {
    fn from(e: PointerError) -> Fail {
        Fail::Pointer(e.0)
    }
}

impl From<SocketError> for Fail {
    fn from(e: SocketError) -> Fail {
        if e.os {
            Fail::Os(e.kind)
        } else {
            Fail::Other(e.kind, e.message)
        }
    }
}

impl Fail {
    /// The class name and text, for messages that quote them.
    fn name_and_text(&self) -> (String, String) {
        match self {
            Fail::Pointer(m) => ("PointerError".into(), m.clone()),
            Fail::Wire(m) => ("WireError".into(), m.clone()),
            Fail::Os(k) => (k.clone(), String::new()),
            Fail::Other(k, m) => (k.clone(), m.clone()),
        }
    }
}

fn since_ms(t: Instant) -> f64 {
    Instant::now().saturating_duration_since(t).as_secs_f64() * 1000.0
}

fn since_s(t: Instant) -> f64 {
    Instant::now().saturating_duration_since(t).as_secs_f64()
}

/// `asyncio.timeout(seconds)` around a future: Err(TimeoutError) when it runs out.
async fn within<T>(seconds: f64, fut: impl Future<Output = T>) -> Result<T, Fail> {
    let d = Duration::try_from_secs_f64(seconds.max(0.0)).unwrap_or(Duration::MAX);
    tokio::time::timeout(d, fut)
        .await
        .map_err(|_| Fail::Os("TimeoutError".into()))
}

/// The pointer lane's interface (Python's `Pointer` protocol).
pub trait Pointer: Send + Sync {
    fn name(&self) -> &str;
    fn point<'a>(
        &'a self,
        instruction: &'a str,
        frames: &'a FrameRing,
        dispatch: Dispatch,
        should_stop: ShouldStop,
        stop_after_press: bool,
    ) -> BoxFut<'a, PointResult>;
}

#[derive(Clone)]
pub struct DexterPointer {
    pub url: String,
    pub key: Option<String>,
    pub max_seconds: f64,
    /// clicks, double clicks, right clicks, drags per instruction
    pub max_presses: i64,
    pub max_scrolls: i64,
    pub guard: Option<Guard>,
    pub draw_cursor: bool,
    pub package_version: String,
    pub connect: Option<Arc<dyn DexterConnect>>,
    /// STEP_TIMEOUT_S (a module constant in the Python)
    pub step_timeout_s: f64,
}

impl std::fmt::Debug for DexterPointer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DexterPointer")
            .field("max_seconds", &self.max_seconds)
            .field("max_presses", &self.max_presses)
            .field("max_scrolls", &self.max_scrolls)
            .field("guard", &self.guard.is_some())
            .field("draw_cursor", &self.draw_cursor)
            .field("package_version", &self.package_version)
            .finish_non_exhaustive()
    }
}

/// Shared between the session loop, its sender and its receiver (one asyncio loop in the Python).
struct Shared {
    result: PointResult,
    lane: Lane,
    steps: Steps,
    queue: VecDeque<Option<String>>,
    failed: Vec<String>,
    requested_at: HashMap<i64, Instant>,
    ending: Vec<String>,
    /// click-like presses, scrolls
    used: [i64; 2],
    dropped: Vec<String>,
}

type SharedBox = Arc<Mutex<Shared>>;
/// (frame seq, cursor px): the frame sent is encoded again only when this changes.
type CacheKey = (i64, (i64, i64));

fn lock(s: &SharedBox) -> std::sync::MutexGuard<'_, Shared> {
    s.lock().unwrap_or_else(|e| e.into_inner())
}

fn verb_of(line: &str) -> &str {
    line.split_whitespace().next().unwrap_or("")
}

impl DexterPointer {
    /// `DexterPointer(url)` with the Python defaults. Err: check_url's PointerError.
    pub fn new(url: &str) -> Result<DexterPointer, PointerError> {
        Ok(DexterPointer {
            url: check_url(url)?,
            key: None,
            max_seconds: 20.0,
            max_presses: 2,
            max_scrolls: 10,
            guard: None,
            draw_cursor: true,
            package_version: "starling".into(),
            connect: None,
            step_timeout_s: STEP_TIMEOUT_S,
        })
    }

    pub fn with_connect(mut self, connect: Arc<dyn DexterConnect>) -> DexterPointer {
        self.connect = Some(connect);
        self
    }

    // ------------------------------------------------------------ frames
    /// Decode one ring frame after the guard passed it.
    pub fn source(&self, frame: &Frame) -> Result<Image, String> {
        if let Some(guard) = &self.guard {
            guard(&frame.jpeg)?;
        }
        decode_rgb(&frame.jpeg)
    }

    /// The capture with the cursor, as a JPEG at quality 50.
    pub fn encode(&self, img: &Image, capture: &Rect, cursor: Option<(i64, i64)>) -> Result<Vec<u8>, String> {
        encode_jpeg(&crop_with_cursor(img, capture, cursor, self.draw_cursor), JPEG_QUALITY)
    }

    // ------------------------------------------------------------ socket
    async fn open(&self) -> Result<Arc<dyn DexterSocket>, SocketError> {
        match &self.connect {
            Some(c) => c.connect(&self.url, self.key.as_deref()).await,
            None => Err(SocketError::new("NotImplementedError", "no WebSocket connector", false)),
        }
    }

    pub async fn expect(ws: &dyn DexterSocket, kinds: &[&str], timeout: f64) -> Result<(String, Decoded), Fail> {
        let deadline = Instant::now() + Duration::from_secs_f64(timeout.max(0.0));
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                let mut names: Vec<&str> = kinds.to_vec();
                names.sort();
                return Err(Fail::Pointer(format!(
                    "no {} from dexter-server in {} s",
                    names.join("/"),
                    f0(timeout)
                )));
            }
            let raw = within(left.as_secs_f64(), ws.recv()).await??;
            let (kind, value) = wire::decode_message(&raw)?;
            if kinds.contains(&kind.as_str()) {
                return Ok((kind, value));
            }
            if !matches!(kind.as_str(), "obs_ack" | "keepalive" | "actions") {
                return Err(Fail::Pointer(format!("unexpected {kind} from dexter-server")));
            }
        }
    }

    // ------------------------------------------------------------ run
    /// Run one instruction to done, impossible, timeout or a stop.
    ///
    /// stop_after_press: end with status "pressed" once the first click,
    /// double click, right click, drag or scroll line ran. Dry-run uses it:
    /// nothing changes on screen there, so Dexter would never see "done".
    pub async fn run(
        &self,
        instruction: &str,
        frames: &FrameRing,
        dispatch: Dispatch,
        should_stop: ShouldStop,
        stop_after_press: bool,
    ) -> PointResult {
        if text::strip(instruction).is_empty() {
            return PointResult::with_detail("error", "empty instruction");
        }
        let t_start = Instant::now();
        let Some(frame) = frames.newest() else {
            return PointResult::with_detail("error", "no frame");
        };
        let img = match self.source(&frame) {
            Ok(img) => img,
            Err(e) => return PointResult::with_detail("error", format!("frame guard: {e}")),
        };
        let ws = match self.open().await {
            Ok(ws) => ws,
            Err(e) => {
                return PointResult::with_detail(
                    "error",
                    format!("cannot reach dexter-server at {}: {}", self.url, e.kind),
                );
            }
        };
        let out = self
            .session(
                &ws,
                instruction,
                frames,
                &frame,
                img,
                dispatch,
                should_stop,
                t_start,
                stop_after_press,
            )
            .await;
        let _ = ws.close().await;
        match out {
            Ok(result) => result,
            Err(Fail::Pointer(m) | Fail::Wire(m)) => PointResult::with_detail("error", text::prefix(&m, 300)),
            Err(Fail::Os(kind)) => PointResult::with_detail("error", format!("dexter-server connection: {kind}")),
            Err(Fail::Other(kind, m)) => {
                PointResult::with_detail("error", format!("dexter-server: {kind}: {}", text::prefix(&m, 200)))
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn session(
        &self,
        ws: &Arc<dyn DexterSocket>,
        instruction: &str,
        frames: &FrameRing,
        frame: &Frame,
        img: Image,
        dispatch: Dispatch,
        should_stop: ShouldStop,
        t_start: Instant,
        stop_after_press: bool,
    ) -> Result<PointResult, Fail> {
        ws.send(wire::config(&self.package_version)).await?;
        let (_, cfg) = Self::expect(ws.as_ref(), &["server_config"], OPEN_TIMEOUT_S).await?;
        let Decoded::ServerConfig(cfg) = cfg else {
            unreachable!()
        };
        if !cfg.image_on_every_capture || cfg.combine != "play_steps" {
            return Err(Fail::Pointer("this dexter-server does not serve a step model".into()));
        }
        let size = (frame.width, frame.height);
        let display = Rect::new(0, 0, size.0, size.1);
        let wanted = match lit_bbox(&img) {
            Some((x0, y0, x1, y1)) => Rect::new(x0, y0, x1 - x0, y1 - y0),
            None => display,
        };
        ws.send(wire::view(&display, &wanted)).await?;
        let (mut kind, mut value) = Self::expect(ws.as_ref(), &["view_set", "view_refused"], OPEN_TIMEOUT_S).await?;
        if kind == "view_refused" && wanted != display {
            ws.send(wire::view(&display, &display)).await?;
            (kind, value) = Self::expect(ws.as_ref(), &["view_set", "view_refused"], OPEN_TIMEOUT_S).await?;
        }
        let capture = match value {
            Decoded::Rect(r) if kind == "view_set" => r,
            Decoded::Reason(reason) => {
                return Err(Fail::Pointer(format!(
                    "dexter-server refused the {}x{} frame: {reason}",
                    size.0, size.1
                )));
            }
            _ => unreachable!(),
        };
        if capture.x < 0 || capture.y < 0 || capture.x + capture.w > size.0 || capture.y + capture.h > size.1 {
            return Err(Fail::Pointer(format!(
                "dexter-server set a view {capture} outside the {}x{} frame",
                size.0, size.1
            )));
        }
        let lane = Lane::new(capture).with_cursor(Some((capture.x + capture.w / 2, capture.y + capture.h / 2)));
        let warm = self
            .encode(&img, &capture, lane.cursor)
            .map_err(|e| Fail::Other("OSError".into(), e))?;
        ws.send(wire::warmup(&warm)).await?;
        Self::expect(ws.as_ref(), &["warmup_done"], WARMUP_TIMEOUT_S).await?;
        let sid = format!("ff_{}", random_hex20());
        ws.send(wire::session("session_begin", &sid).map_err(Fail::Pointer)?)
            .await?;
        Self::expect(ws.as_ref(), &["session_ready"], OPEN_TIMEOUT_S).await?;
        let mut result = PointResult::new("timeout");
        result.capture = Some(capture);
        result.setup_ms = since_ms(t_start);
        let shared: SharedBox = Arc::new(Mutex::new(Shared {
            result,
            lane,
            steps: Steps::new(cfg.request_stride),
            queue: VecDeque::new(),
            failed: Vec::new(),
            requested_at: HashMap::new(),
            ending: Vec::new(),
            used: [0, 0],
            dropped: Vec::new(),
        }));
        let played = self
            .play(
                ws,
                &sid,
                &cfg,
                instruction,
                frames,
                frame,
                img,
                &shared,
                dispatch,
                should_stop,
                stop_after_press,
            )
            .await;
        let result = {
            let mut s = lock(&shared);
            s.result.lines = s.lane.sent.clone();
            s.result.clone()
        };
        if let Ok(end) = wire::session("session_end", &sid) {
            if ws.send(end).await.is_ok() {
                let _ = Self::expect(ws.as_ref(), &["session_ended"], 2.0).await;
            }
        }
        played.map(|_| result)
    }

    #[allow(clippy::too_many_arguments)]
    async fn play(
        &self,
        ws: &Arc<dyn DexterSocket>,
        sid: &str,
        cfg: &ServerConfig,
        instruction: &str,
        frames: &FrameRing,
        frame: &Frame,
        mut img: Image,
        shared: &SharedBox,
        dispatch: Dispatch,
        should_stop: ShouldStop,
        stop_after_press: bool,
    ) -> Result<(), Fail> {
        let hz = cfg.control_hz;
        let notify = Arc::new(Notify::new());
        let capture = lock(shared).lane.capture;
        let mut state = [0.5, 0.5, 0.0, 0.0, 0.0];
        {
            let (cx, cy) = lock(shared).lane.cursor.unwrap_or((0, 0));
            state[0] = (cx - capture.x) as f64 / capture.w as f64;
            state[1] = (cy - capture.y) as f64 / capture.h as f64;
        }
        let t0 = Instant::now();
        let frame_now = move || (since_s(t0) * hz as f64) as i64;

        ws.send(wire::instruction(sid, instruction, 0).map_err(Fail::Pointer)?)
            .await?;

        // In order, one at a time: each line waits for the gate and the client.
        let send_task = {
            let shared = shared.clone();
            let notify = notify.clone();
            tokio::spawn(async move {
                loop {
                    let line = loop {
                        let next = lock(&shared).queue.pop_front();
                        match next {
                            Some(item) => break item,
                            None => notify.notified().await,
                        }
                    };
                    let Some(line) = line else { return };
                    if !lock(&shared).dropped.is_empty() {
                        return;
                    }
                    let ok = match dispatch(line.clone()).await {
                        Ok(ok) => ok,
                        Err(name) => {
                            lock(&shared).failed.push(format!("{line}: {name}"));
                            false
                        }
                    };
                    let mut s = lock(&shared);
                    if !ok {
                        s.failed.push(line);
                        return;
                    }
                    if s.result.first_press_ms.is_none() && PRESSES.contains(&verb_of(&line)) {
                        s.result.first_press_ms = Some(since_ms(t0));
                        if stop_after_press {
                            s.ending.push("pressed".into());
                            return;
                        }
                    }
                }
            })
        };

        let recv_task = {
            let shared = shared.clone();
            let notify = notify.clone();
            let ws = ws.clone();
            let sid = sid.to_string();
            let cfg = cfg.clone();
            let (max_presses, max_scrolls) = (self.max_presses, self.max_scrolls);
            tokio::spawn(async move {
                loop {
                    let raw = ws.recv().await?;
                    let (kind, value) = wire::decode_message(&raw)?;
                    let Decoded::Actions(value) = value else {
                        if matches!(kind.as_str(), "obs_ack" | "keepalive") {
                            continue;
                        }
                        return Err(Fail::Pointer(format!("unexpected {kind} during a session")));
                    };
                    if value.session_id != sid {
                        return Err(Fail::Pointer("actions for another session".into()));
                    }
                    let mut s = lock(&shared);
                    if let Some(sent) = s.requested_at.remove(&value.read_frame_id) {
                        s.result.step_ms.push(since_ms(sent));
                    }
                    s.result.inference_ms.push(value.inference_ms);
                    s.result.steps += 1;
                    let now = frame_now();
                    s.steps.take(&value, now);
                    if let Some(status) = value.step_status.as_deref().filter(|st| *st != "none") {
                        s.ending.push(if status == "complete" {
                            "done".into()
                        } else {
                            "impossible".into()
                        });
                        return Ok(());
                    }
                    let held = s.lane.held();
                    let g = classify(
                        &value.rows,
                        held,
                        cfg.button_threshold,
                        cfg.scroll_threshold,
                        cfg.scroll_gain,
                    )
                    .map_err(|e| {
                        let (k, m) = e.split_once(": ").unwrap_or(("ValueError", &e));
                        Fail::Other(k.into(), m.into())
                    })?;
                    for line in s.lane.lines(&g) {
                        let verb = verb_of(&line).to_string();
                        let is_press = PRESSES.contains(&verb.as_str()) as i64;
                        s.used[(verb == "scroll") as usize] += is_press;
                        if s.used[0] > max_presses || s.used[1] > max_scrolls {
                            // The screen did not show the effect Dexter wanted, so it
                            // presses again. Never repeat a click without limit.
                            s.result.detail =
                                format!("press limit ({max_presses} clicks, {max_scrolls} scrolls) reached");
                            s.ending.push("stopped".into());
                            return Ok(());
                        }
                        s.queue.push_back(Some(line));
                        notify.notify_one();
                    }
                }
            })
        };

        let mut seq = frame.seq;
        let mut cached: (Option<CacheKey>, Vec<u8>) = (None, Vec::new());
        let mut last_frame_id: i64 = -1;
        let drop_lines = |reason: String| {
            let mut s = lock(shared);
            s.dropped.push(reason.clone());
            s.result.status = "error".into();
            s.result.detail = reason;
            s.queue.clear();
        };
        let mut recv_task = Some(recv_task);
        // Ok(true): the receiver ended the loop by finishing.
        let outcome: Result<bool, Fail> = async {
            loop {
                {
                    let mut s = lock(shared);
                    if let Some(first) = s.ending.first().cloned() {
                        s.result.status = first;
                        return Ok(false);
                    }
                }
                if recv_task.as_ref().is_some_and(|t| t.is_finished()) {
                    return Ok(true);
                }
                {
                    let mut s = lock(shared);
                    if !s.failed.is_empty() || send_task.is_finished() {
                        s.result.status = "stopped".into();
                        let first = s.failed.first().cloned().unwrap_or_else(|| "?".into());
                        s.result.detail = format!("command not run: {first}");
                        return Ok(false);
                    }
                }
                tokio::task::yield_now().await; // let the sender and receiver run between ticks
                if should_stop() {
                    let mut s = lock(shared);
                    s.result.status = "stopped".into();
                    s.result.detail = "interrupted".into();
                    return Ok(false);
                }
                if since_s(t0) > self.max_seconds {
                    let mut s = lock(shared);
                    s.result.status = "timeout".into();
                    s.result.detail = format!("no done after {} s", f0(self.max_seconds));
                    return Ok(false);
                }
                let fid = frame_now();
                if fid <= last_frame_id {
                    let wait = (last_frame_id + 1) as f64 / hz as f64 - since_s(t0);
                    if wait > 0.0 {
                        tokio::time::sleep(Duration::from_secs_f64(wait)).await;
                    } else {
                        tokio::task::yield_now().await;
                    }
                    continue;
                }
                last_frame_id = fid;
                if let Some(newest) = frames.newest()
                    && newest.seq != seq
                {
                    if (newest.width, newest.height) != (frame.width, frame.height) {
                        // The app crop changed (window resized or moved to
                        // another display): pending points are in the old frame.
                        drop_lines("frame size changed".into());
                        return Ok(false);
                    }
                    match self.source(&newest) {
                        // guard every new frame
                        Ok(i) => img = i,
                        Err(e) => {
                            drop_lines(format!(
                                "frame guard refused a frame mid-run: {}",
                                text::prefix(&e, 200)
                            ));
                            return Ok(false);
                        }
                    }
                    seq = newest.seq;
                }
                let request = {
                    let mut s = lock(shared);
                    while s.steps.rows.front().is_some_and(|(f, _)| *f <= fid) {
                        let (_, row) = s.steps.rows.pop_front().unwrap();
                        state = [
                            row[0],
                            row[1],
                            if row[2] > cfg.button_threshold { 1.0 } else { 0.0 },
                            if row[3] > cfg.button_threshold { 1.0 } else { 0.0 },
                            if row[4].abs() >= cfg.scroll_threshold {
                                row[4]
                            } else {
                                0.0
                            },
                        ];
                    }
                    let request = s.steps.due(fid);
                    if request {
                        s.steps.requested(fid);
                        s.requested_at.insert(fid, Instant::now());
                    }
                    request
                };
                let key = (seq, to_px(state[0], state[1], &capture));
                if cached.0 != Some(key) {
                    let jpeg = self
                        .encode(&img, &capture, Some(key.1))
                        .map_err(|e| Fail::Other("OSError".into(), e))?;
                    cached = (Some(key), jpeg);
                }
                let msg = wire::obs(sid, &cached.1, &state, fid, fid as f64 / hz as f64, request)
                    .map_err(|e| Fail::Other("ValueError".into(), e))?;
                ws.send(msg).await?;
                state[4] = 0.0; // a scroll is reported once
            }
        }
        .await;

        // recv_task.result(): raises what broke the stream.
        let outcome = match outcome {
            Ok(true) => match join(recv_task.take().unwrap()).await {
                Err(e) => Err(e),
                Ok(()) => {
                    let mut s = lock(shared);
                    s.result.status = s.ending.first().cloned().unwrap_or_else(|| "error".into());
                    Ok(())
                }
            },
            Ok(false) => Ok(()),
            Err(e) => Err(e),
        };
        // finally:
        if let Some(task) = recv_task.take() {
            task.abort();
            let _ = task.await;
        }
        lock(shared).queue.push_back(None);
        notify.notify_one();
        // Let lines already decided finish: they are short and gated.
        let mut send_task = send_task;
        let waited = tokio::time::timeout(
            Duration::try_from_secs_f64(self.step_timeout_s.max(0.0)).unwrap_or(Duration::MAX),
            &mut send_task,
        )
        .await;
        if waited.is_err() {
            send_task.abort();
            let mut s = lock(shared);
            if s.result.status == "done" {
                s.result.status = "timeout".into();
                s.result.detail = "waiting for command acknowledgement".into();
            }
        }
        {
            let mut s = lock(shared);
            if !s.failed.is_empty() && !matches!(s.result.status.as_str(), "stopped" | "error") {
                s.result.status = "stopped".into();
                s.result.detail = format!("command not run: {}", s.failed[0]);
            }
        }
        outcome
    }
}

/// The receiver's outcome (a panic counts as an exception).
async fn join(task: tokio::task::JoinHandle<Result<(), Fail>>) -> Result<(), Fail> {
    match task.await {
        Ok(out) => out,
        Err(e) if e.is_cancelled() => Ok(()),
        Err(_) => Err(Fail::Other("RuntimeError".into(), "pointer receiver panicked".into())),
    }
}

/// `uuid.uuid4().hex[:20]`: 20 random hex digits.
fn random_hex20() -> String {
    use std::collections::hash_map::RandomState;
    use std::hash::{BuildHasher, Hasher};
    let mut out = String::new();
    while out.len() < 20 {
        let mut h = RandomState::new().build_hasher();
        h.write_usize(out.len());
        out += &format!("{:016x}", h.finish());
    }
    out.truncate(20);
    out
}

impl Pointer for DexterPointer {
    fn name(&self) -> &str {
        "dexter"
    }

    fn point<'a>(
        &'a self,
        instruction: &'a str,
        frames: &'a FrameRing,
        dispatch: Dispatch,
        should_stop: ShouldStop,
        stop_after_press: bool,
    ) -> BoxFut<'a, PointResult> {
        Box::pin(self.run(instruction, frames, dispatch, should_stop, stop_after_press))
    }
}

/// One config handshake, no frames. Returns a plain status line.
pub async fn probe(
    url: &str,
    key: Option<&str>,
    timeout: f64,
    connect: Option<Arc<dyn DexterConnect>>,
) -> Result<String, PointerError> {
    let mut pointer = DexterPointer::new(url)?;
    pointer.key = key.map(str::to_string);
    pointer.connect = connect;
    let t0 = Instant::now();
    let ws = match within(timeout, pointer.open()).await {
        Ok(Ok(ws)) => ws,
        Ok(Err(e)) => return Err(PointerError(format!("cannot reach {url} ({})", e.kind))),
        Err(_) => return Err(PointerError(format!("cannot reach {url} (TimeoutError)"))),
    };
    let shake = async {
        ws.send(wire::config(&pointer.package_version)).await?;
        DexterPointer::expect(ws.as_ref(), &["server_config"], timeout).await
    }
    .await;
    let _ = ws.close().await;
    let cfg = match shake {
        Ok((_, Decoded::ServerConfig(cfg))) => cfg,
        Ok(_) => unreachable!(),
        Err(Fail::Pointer(m)) => return Err(PointerError(m)),
        Err(other) => {
            let (kind, m) = other.name_and_text();
            return Err(PointerError(format!(
                "{url} answered but not as a dexter-server ({kind}: {})",
                text::prefix(&m, 120)
            )));
        }
    };
    let ms = since_ms(t0);
    Ok(format!(
        "model {}, {} Hz, handshake {} ms",
        cfg.model.as_deref().filter(|m| !m.is_empty()).unwrap_or("unnamed"),
        cfg.control_hz,
        f0(ms)
    ))
}
