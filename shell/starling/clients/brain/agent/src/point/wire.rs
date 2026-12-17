//! Port of src/starling/point/wire.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
//! shell/starling/LICENSE).
//!
//! dexter-server wire format (protocol 106): msgpack maps over one WebSocket.
//!
//! Client to server: config, view, warmup, session_begin, instruction, obs,
//! session_end, keepalive. Server to client: server_config, view_set,
//! view_refused, warmup_done, session_ready, obs_ack, actions, session_ended.
//! Every map carries "type". Decoding is strict: anything malformed raises
//! WireError, so a bad or hostile server cannot inject odd values.
//!
//! The Python packs and unpacks with the `msgpack` package (`packb(use_bin_type=True)`,
//! `unpackb(raw=False, strict_map_key=True)`). This crate has no msgpack dependency, so [`MsgValue`], [`packb`] and
//! [`unpackb`] do what that package does for these messages: the smallest encoding of each value, float64 floats,
//! str/bin kept apart, UTF-8 checked, map keys only str or bytes, duplicate keys (the last value wins, at the first
//! key's place), ExtType codes 0..127 and the timestamp type (-1), trailing bytes refused, and the unpacker's stack of
//! 1024 open containers. [`MsgValue::py_repr`] is Python's `repr` of what `unpackb` returns, for the error texts that
//! quote a server value.

use std::fmt::Write as _;

use starling_pycompat::text;

pub const PROTOCOL_VERSION: i64 = 106;
/// x, y (0..1 of the capture), left, right, scroll
pub const STATE_WIDTH: usize = 5;
pub const ROW_WIDTH: usize = 5;
pub const STEP_STATUSES: [&str; 3] = ["none", "complete", "impossible"];
pub const MAX_ROWS: usize = 64;

/// The server sent something this client does not accept (Python's `WireError(ValueError)`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WireError(pub String);

impl std::fmt::Display for WireError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for WireError {}

fn err<T>(msg: impl Into<String>) -> Result<T, WireError> {
    Err(WireError(msg.into()))
}

/// `SESSION_ID = re.compile(r"^[A-Za-z0-9_-]{1,64}$")` with `.match`: `$` also matches before one final newline.
pub fn session_id_ok(sid: &str) -> bool {
    let body = sid.strip_suffix('\n').unwrap_or(sid);
    (1..=64).contains(&body.len())
        && body
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Rect {
    pub x: i64,
    pub y: i64,
    pub w: i64,
    pub h: i64,
}

impl Rect {
    pub const fn new(x: i64, y: i64, w: i64, h: i64) -> Rect {
        Rect { x, y, w, h }
    }

    pub fn to_map(&self) -> MsgValue {
        MsgValue::map([
            ("x", MsgValue::Int(self.x as i128)),
            ("y", MsgValue::Int(self.y as i128)),
            ("w", MsgValue::Int(self.w as i128)),
            ("h", MsgValue::Int(self.h as i128)),
        ])
    }
}

impl std::fmt::Display for Rect {
    /// The dataclass repr: `Rect(x=1, y=2, w=3, h=4)`.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Rect(x={}, y={}, w={}, h={})", self.x, self.y, self.w, self.h)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ServerConfig {
    pub control_hz: i64,
    pub request_stride: i64,
    pub images_per_request: i64,
    pub image_stride: i64,
    pub image_on_every_capture: bool,
    pub button_threshold: f64,
    pub cursor_deadzone: f64,
    pub scroll_threshold: f64,
    pub scroll_gain: f64,
    pub combine: String,
    pub model: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Actions {
    pub session_id: String,
    pub rows: Vec<[f64; 5]>,
    pub first_frame_id: i64,
    pub read_frame_id: i64,
    pub inference_ms: f64,
    pub step_status: Option<String>,
}

/// What `decode` returns beside the message type.
#[derive(Debug, Clone, PartialEq)]
pub enum Decoded {
    ServerConfig(ServerConfig),
    /// view_set
    Rect(Rect),
    /// view_refused: the reason, cut to 300 characters
    Reason(String),
    /// warmup_done, keepalive
    None,
    /// session_ready, session_ended
    SessionId(String),
    /// obs_ack: (session_id, frame_id)
    ObsAck(String, i64),
    Actions(Actions),
}

// ------------------------------------------------------------------- msgpack values

/// A value as Python's `msgpack.unpackb(raw=False)` returns it (and as `packb` takes it).
#[derive(Debug, Clone, PartialEq)]
pub enum MsgValue {
    Nil,
    Bool(bool),
    /// Python int: msgpack ints run from -2**63 to 2**64-1.
    Int(i128),
    Float(f64),
    Str(String),
    Bin(Vec<u8>),
    Array(Vec<MsgValue>),
    /// A dict in insertion order; keys are Str or Bin after unpacking.
    Map(Vec<(MsgValue, MsgValue)>),
    /// `msgpack.ExtType(code, data)`, code 0..127.
    Ext(i8, Vec<u8>),
    /// `msgpack.Timestamp(seconds, nanoseconds)` (ext type -1).
    Timestamp(i64, u32),
}

impl MsgValue {
    pub fn str(s: impl Into<String>) -> MsgValue {
        MsgValue::Str(s.into())
    }

    /// A map with str keys, in this order.
    pub fn map<'a>(items: impl IntoIterator<Item = (&'a str, MsgValue)>) -> MsgValue {
        MsgValue::Map(items.into_iter().map(|(k, v)| (MsgValue::str(k), v)).collect())
    }

    /// `raw.get(name)` for a str key (None for anything not a map).
    pub fn get(&self, name: &str) -> Option<&MsgValue> {
        match self {
            MsgValue::Map(items) => items
                .iter()
                .find(|(k, _)| matches!(k, MsgValue::Str(s) if s == name))
                .map(|(_, v)| v),
            _ => None,
        }
    }

    /// Python's `repr` of the unpacked value.
    pub fn py_repr(&self) -> String {
        let mut out = String::new();
        self.write_repr(&mut out);
        out
    }

    fn write_repr(&self, out: &mut String) {
        match self {
            MsgValue::Nil => out.push_str("None"),
            MsgValue::Bool(true) => out.push_str("True"),
            MsgValue::Bool(false) => out.push_str("False"),
            MsgValue::Int(i) => {
                let _ = write!(out, "{i}");
            }
            MsgValue::Float(f) => out.push_str(&crate::telemetry::float_repr(*f)),
            MsgValue::Str(s) => out.push_str(&text::repr(s)),
            MsgValue::Bin(b) => out.push_str(&bytes_repr(b)),
            MsgValue::Array(items) => {
                out.push('[');
                for (i, v) in items.iter().enumerate() {
                    if i > 0 {
                        out.push_str(", ");
                    }
                    v.write_repr(out);
                }
                out.push(']');
            }
            MsgValue::Map(items) => {
                out.push('{');
                for (i, (k, v)) in items.iter().enumerate() {
                    if i > 0 {
                        out.push_str(", ");
                    }
                    k.write_repr(out);
                    out.push_str(": ");
                    v.write_repr(out);
                }
                out.push('}');
            }
            MsgValue::Ext(code, data) => {
                let _ = write!(out, "ExtType(code={code}, data={})", bytes_repr(data));
            }
            MsgValue::Timestamp(s, ns) => {
                let _ = write!(out, "Timestamp(seconds={s}, nanoseconds={ns})");
            }
        }
    }
}

/// `repr(b)` for bytes.
pub fn bytes_repr(b: &[u8]) -> String {
    let quote = if b.contains(&b'\'') && !b.contains(&b'"') {
        b'"'
    } else {
        b'\''
    };
    let mut out = String::from("b");
    out.push(quote as char);
    for &c in b {
        match c {
            _ if c == quote || c == b'\\' => {
                out.push('\\');
                out.push(c as char);
            }
            b'\t' => out.push_str("\\t"),
            b'\n' => out.push_str("\\n"),
            b'\r' => out.push_str("\\r"),
            0x20..=0x7e => out.push(c as char),
            _ => {
                let _ = write!(out, "\\x{c:02x}");
            }
        }
    }
    out.push(quote as char);
    out
}

// ------------------------------------------------------------------- packb

/// `msgpack.packb(value, use_bin_type=True)`. Ints outside -2**63..2**64-1 (Python's OverflowError) are clamped.
pub fn packb(v: &MsgValue) -> Vec<u8> {
    let mut out = Vec::new();
    pack_into(v, &mut out);
    out
}

fn pack_len(out: &mut Vec<u8>, n: usize, fix: u8, fix_max: usize, codes: [u8; 3], with8: bool) {
    if n <= fix_max {
        out.push(fix | n as u8);
    } else if with8 && n <= 0xff {
        out.push(codes[0]);
        out.push(n as u8);
    } else if n <= 0xffff {
        out.push(codes[1]);
        out.extend_from_slice(&(n as u16).to_be_bytes());
    } else {
        out.push(codes[2]);
        out.extend_from_slice(&(n as u32).to_be_bytes());
    }
}

fn pack_into(v: &MsgValue, out: &mut Vec<u8>) {
    match v {
        MsgValue::Nil => out.push(0xc0),
        MsgValue::Bool(b) => out.push(if *b { 0xc3 } else { 0xc2 }),
        MsgValue::Int(i) => {
            let d = (*i).clamp(i64::MIN as i128, u64::MAX as i128);
            if d < -(1 << 5) {
                if d < -(1 << 15) {
                    if d < -(1i128 << 31) {
                        out.push(0xd3);
                        out.extend_from_slice(&(d as i64).to_be_bytes());
                    } else {
                        out.push(0xd2);
                        out.extend_from_slice(&(d as i32).to_be_bytes());
                    }
                } else if d < -(1 << 7) {
                    out.push(0xd1);
                    out.extend_from_slice(&(d as i16).to_be_bytes());
                } else {
                    out.push(0xd0);
                    out.push(d as i8 as u8);
                }
            } else if d < (1 << 7) {
                out.push(d as i8 as u8);
            } else if d < (1 << 8) {
                out.push(0xcc);
                out.push(d as u8);
            } else if d < (1 << 16) {
                out.push(0xcd);
                out.extend_from_slice(&(d as u16).to_be_bytes());
            } else if d < (1i128 << 32) {
                out.push(0xce);
                out.extend_from_slice(&(d as u32).to_be_bytes());
            } else {
                out.push(0xcf);
                out.extend_from_slice(&(d as u64).to_be_bytes());
            }
        }
        MsgValue::Float(f) => {
            out.push(0xcb);
            out.extend_from_slice(&f.to_bits().to_be_bytes());
        }
        MsgValue::Str(s) => {
            pack_len(out, s.len(), 0xa0, 31, [0xd9, 0xda, 0xdb], true);
            out.extend_from_slice(s.as_bytes());
        }
        MsgValue::Bin(b) => {
            pack_len(out, b.len(), 0, 0, [0xc4, 0xc5, 0xc6], true);
            // pack_len wrote a "fixbin" for an empty buffer; msgpack has none, so redo it as bin8.
            if b.is_empty() {
                out.pop();
                out.extend_from_slice(&[0xc4, 0]);
            }
            out.extend_from_slice(b);
        }
        MsgValue::Array(items) => {
            pack_len(out, items.len(), 0x90, 15, [0, 0xdc, 0xdd], false);
            for item in items {
                pack_into(item, out);
            }
        }
        MsgValue::Map(items) => {
            pack_len(out, items.len(), 0x80, 15, [0, 0xde, 0xdf], false);
            for (k, item) in items {
                pack_into(k, out);
                pack_into(item, out);
            }
        }
        MsgValue::Ext(code, data) => {
            let n = data.len();
            match n {
                1 => out.push(0xd4),
                2 => out.push(0xd5),
                4 => out.push(0xd6),
                8 => out.push(0xd7),
                16 => out.push(0xd8),
                _ if n <= 0xff => out.extend_from_slice(&[0xc7, n as u8]),
                _ if n <= 0xffff => {
                    out.push(0xc8);
                    out.extend_from_slice(&(n as u16).to_be_bytes());
                }
                _ => {
                    out.push(0xc9);
                    out.extend_from_slice(&(n as u32).to_be_bytes());
                }
            }
            out.push(*code as u8);
            out.extend_from_slice(data);
        }
        MsgValue::Timestamp(s, ns) => {
            let (s, ns) = (*s, *ns);
            if s >> 34 == 0 {
                let data64 = ((ns as u64) << 34) | s as u64;
                if data64 & 0xffff_ffff_0000_0000 == 0 {
                    out.extend_from_slice(&[0xd6, 0xff]);
                    out.extend_from_slice(&(data64 as u32).to_be_bytes());
                } else {
                    out.extend_from_slice(&[0xd7, 0xff]);
                    out.extend_from_slice(&data64.to_be_bytes());
                }
            } else {
                out.extend_from_slice(&[0xc7, 12, 0xff]);
                out.extend_from_slice(&ns.to_be_bytes());
                out.extend_from_slice(&s.to_be_bytes());
            }
        }
    }
}

// ------------------------------------------------------------------- unpackb

/// The C unpacker's stack: at most this many containers open at once.
const STACK_SIZE: usize = 1024;

struct Reader<'a> {
    data: &'a [u8],
    pos: usize,
    open: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], ()> {
        let end = self.pos.checked_add(n).ok_or(())?;
        let s = self.data.get(self.pos..end).ok_or(())?;
        self.pos = end;
        Ok(s)
    }

    fn byte(&mut self) -> Result<u8, ()> {
        Ok(self.take(1)?[0])
    }

    fn be(&mut self, n: usize) -> Result<u64, ()> {
        Ok(self.take(n)?.iter().fold(0u64, |a, &b| (a << 8) | b as u64))
    }

    fn string(&mut self, n: usize) -> Result<MsgValue, ()> {
        let raw = self.take(n)?;
        Ok(MsgValue::Str(std::str::from_utf8(raw).map_err(|_| ())?.to_string()))
    }

    fn ext(&mut self, n: usize) -> Result<MsgValue, ()> {
        let code = self.byte()? as i8;
        let data = self.take(n)?;
        if code == -1 {
            return match data.len() {
                4 => Ok(MsgValue::Timestamp(
                    u32::from_be_bytes(data.try_into().unwrap()) as i64,
                    0,
                )),
                8 => {
                    let d = u64::from_be_bytes(data.try_into().unwrap());
                    let ns = (d >> 34) as u32;
                    if ns >= 1_000_000_000 {
                        return Err(());
                    }
                    Ok(MsgValue::Timestamp((d & 0x3_ffff_ffff) as i64, ns))
                }
                12 => {
                    let ns = u32::from_be_bytes(data[..4].try_into().unwrap());
                    if ns >= 1_000_000_000 {
                        return Err(());
                    }
                    Ok(MsgValue::Timestamp(
                        i64::from_be_bytes(data[4..].try_into().unwrap()),
                        ns,
                    ))
                }
                _ => Err(()),
            };
        }
        if code < 0 {
            return Err(()); // ExtType: "code must be 0~127"
        }
        Ok(MsgValue::Ext(code, data.to_vec()))
    }

    fn container(&mut self, n: usize, map: bool) -> Result<MsgValue, ()> {
        if n == 0 {
            return Ok(if map {
                MsgValue::Map(Vec::new())
            } else {
                MsgValue::Array(Vec::new())
            });
        }
        if self.open >= STACK_SIZE {
            return Err(());
        }
        self.open += 1;
        let out = if map {
            let mut items: Vec<(MsgValue, MsgValue)> = Vec::new();
            for _ in 0..n {
                let k = self.value()?;
                if !matches!(k, MsgValue::Str(_) | MsgValue::Bin(_)) {
                    return Err(()); // strict_map_key
                }
                let v = self.value()?;
                match items.iter_mut().find(|(old, _)| *old == k) {
                    Some(slot) => slot.1 = v,
                    None => items.push((k, v)),
                }
            }
            MsgValue::Map(items)
        } else {
            let mut items = Vec::new();
            for _ in 0..n {
                items.push(self.value()?);
            }
            MsgValue::Array(items)
        };
        self.open -= 1;
        Ok(out)
    }

    fn value(&mut self) -> Result<MsgValue, ()> {
        let b = self.byte()?;
        Ok(match b {
            0x00..=0x7f => MsgValue::Int(b as i128),
            0x80..=0x8f => return self.container((b & 0x0f) as usize, true),
            0x90..=0x9f => return self.container((b & 0x0f) as usize, false),
            0xa0..=0xbf => return self.string((b & 0x1f) as usize),
            0xc0 => MsgValue::Nil,
            0xc1 => return Err(()),
            0xc2 => MsgValue::Bool(false),
            0xc3 => MsgValue::Bool(true),
            0xc4..=0xc6 => {
                let n = self.be(1 << (b - 0xc4))? as usize;
                MsgValue::Bin(self.take(n)?.to_vec())
            }
            0xc7..=0xc9 => {
                let n = self.be(1 << (b - 0xc7))? as usize;
                return self.ext(n);
            }
            0xca => MsgValue::Float(f32::from_bits(self.be(4)? as u32) as f64),
            0xcb => MsgValue::Float(f64::from_bits(self.be(8)?)),
            0xcc..=0xcf => MsgValue::Int(self.be(1 << (b - 0xcc))? as i128),
            0xd0 => MsgValue::Int(self.be(1)? as u8 as i8 as i128),
            0xd1 => MsgValue::Int(self.be(2)? as u16 as i16 as i128),
            0xd2 => MsgValue::Int(self.be(4)? as u32 as i32 as i128),
            0xd3 => MsgValue::Int(self.be(8)? as i64 as i128),
            0xd4..=0xd8 => return self.ext(1 << (b - 0xd4)),
            0xd9..=0xdb => {
                let n = self.be(1 << (b - 0xd9))? as usize;
                return self.string(n);
            }
            0xdc | 0xdd => {
                let n = self.be(if b == 0xdc { 2 } else { 4 })? as usize;
                return self.container(n, false);
            }
            0xde | 0xdf => {
                let n = self.be(if b == 0xde { 2 } else { 4 })? as usize;
                return self.container(n, true);
            }
            0xe0..=0xff => MsgValue::Int(b as i8 as i128),
        })
    }
}

/// What `msgpack.unpackb` raised on (the decoder reports every such error as "not msgpack").
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UnpackError;

/// `msgpack.unpackb(data, raw=False, strict_map_key=True)`; Err for anything it raises on.
pub fn unpackb(data: &[u8]) -> Result<MsgValue, UnpackError> {
    let mut r = Reader { data, pos: 0, open: 0 };
    let v = r.value().map_err(|_| UnpackError)?;
    if r.pos != data.len() {
        return Err(UnpackError); // ExtraData
    }
    Ok(v)
}

// ------------------------------------------------------------------- encode

/// `pack(kind, **fields)`: `{"type": kind, **fields}`.
pub fn pack(kind: &str, fields: Vec<(&str, MsgValue)>) -> Vec<u8> {
    let mut items = vec![("type", MsgValue::str(kind))];
    items.extend(fields);
    packb(&MsgValue::map(items))
}

pub fn config(package_version: &str) -> Vec<u8> {
    pack(
        "config",
        vec![
            ("protocol_version", MsgValue::Int(PROTOCOL_VERSION as i128)),
            ("package_version", MsgValue::str(package_version)),
            ("platform", MsgValue::str("macos")),
            ("features", MsgValue::Array(Vec::new())),
        ],
    )
}

pub fn view(display: &Rect, wanted: &Rect) -> Vec<u8> {
    pack("view", vec![("display", display.to_map()), ("wanted", wanted.to_map())])
}

pub fn warmup(jpeg: &[u8]) -> Vec<u8> {
    pack("warmup", vec![("frame", MsgValue::Bin(jpeg.to_vec()))])
}

/// Err: the ValueError's text.
pub fn session(kind: &str, session_id: &str) -> Result<Vec<u8>, String> {
    if !matches!(kind, "session_begin" | "session_end") || !session_id_ok(session_id) {
        return Err("bad session message".into());
    }
    Ok(pack(kind, vec![("session_id", MsgValue::str(session_id))]))
}

pub fn instruction(session_id: &str, text_: &str, frame_id: i64) -> Result<Vec<u8>, String> {
    if text::strip(text_).is_empty() {
        return Err("blank instruction".into());
    }
    Ok(pack(
        "instruction",
        vec![
            ("session_id", MsgValue::str(session_id)),
            ("text", MsgValue::str(text_)),
            ("frame_id", MsgValue::Int(frame_id as i128)),
        ],
    ))
}

pub fn obs(
    session_id: &str,
    jpeg: &[u8],
    state: &[f64],
    frame_id: i64,
    t: f64,
    request: bool,
) -> Result<Vec<u8>, String> {
    if state.len() != STATE_WIDTH {
        return Err("state needs 5 values".into());
    }
    Ok(pack(
        "obs",
        vec![
            ("session_id", MsgValue::str(session_id)),
            ("frame", MsgValue::Bin(jpeg.to_vec())),
            (
                "state",
                MsgValue::Array(state.iter().map(|v| MsgValue::Float(*v)).collect()),
            ),
            ("frame_id", MsgValue::Int(frame_id as i128)),
            ("t", MsgValue::Float(t)),
            ("request", MsgValue::Bool(request)),
        ],
    ))
}

pub fn keepalive() -> Vec<u8> {
    pack("keepalive", Vec::new())
}

// ------------------------------------------------------------------- decode

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    Int,
    Str,
    Dict,
    List,
    Bool,
    Num,
}

fn field<'v>(raw: &'v MsgValue, name: &str, kind: Kind) -> Result<&'v MsgValue, WireError> {
    let Some(value) = (if matches!(raw, MsgValue::Map(_)) {
        raw.get(name)
    } else {
        None
    }) else {
        return err(format!("missing field {}", text::repr(name)));
    };
    let ok = match kind {
        Kind::Int => matches!(value, MsgValue::Int(_)),
        Kind::Str => matches!(value, MsgValue::Str(_)),
        Kind::Dict => matches!(value, MsgValue::Map(_)),
        Kind::List => matches!(value, MsgValue::Array(_)),
        Kind::Bool => matches!(value, MsgValue::Bool(_)),
        // isinstance(value, (int, float)): a bool is an int there.
        Kind::Num => matches!(value, MsgValue::Int(_) | MsgValue::Float(_) | MsgValue::Bool(_)),
    };
    if !ok {
        return err(format!("field {} has the wrong type", text::repr(name)));
    }
    Ok(value)
}

fn int_in(raw: &MsgValue, name: &str, low: i128, high: i128) -> Result<i64, WireError> {
    let MsgValue::Int(value) = field(raw, name, Kind::Int)? else {
        unreachable!()
    };
    if !(low <= *value && *value <= high) {
        return err(format!("field {} out of range", text::repr(name)));
    }
    Ok(*value as i64)
}

fn int(raw: &MsgValue, name: &str) -> Result<i64, WireError> {
    int_in(raw, name, -(1i128 << 53), 1i128 << 53)
}

fn num_of(value: &MsgValue, name: &str) -> Result<f64, WireError> {
    let f = match value {
        MsgValue::Int(i) => *i as f64,
        MsgValue::Float(f) => *f,
        _ => return err(format!("field {} must be a finite number", text::repr(name))),
    };
    if !f.is_finite() {
        return err(format!("field {} must be a finite number", text::repr(name)));
    }
    Ok(f)
}

fn num(raw: &MsgValue, name: &str) -> Result<f64, WireError> {
    num_of(field(raw, name, Kind::Num)?, name)
}

fn rect(raw: &MsgValue) -> Result<Rect, WireError> {
    let lim = 1i128 << 20;
    let r = Rect::new(
        int_in(raw, "x", -lim, lim)?,
        int_in(raw, "y", -lim, lim)?,
        int_in(raw, "w", -lim, lim)?,
        int_in(raw, "h", -lim, lim)?,
    );
    if r.w < 1 || r.h < 1 {
        return err("rect needs a positive size");
    }
    Ok(r)
}

fn session_id(raw: &MsgValue) -> Result<String, WireError> {
    let MsgValue::Str(sid) = field(raw, "session_id", Kind::Str)? else {
        unreachable!()
    };
    if !session_id_ok(sid) {
        return err("bad session id");
    }
    Ok(sid.clone())
}

fn string(raw: &MsgValue, name: &str) -> Result<String, WireError> {
    let MsgValue::Str(s) = field(raw, name, Kind::Str)? else {
        unreachable!()
    };
    Ok(s.clone())
}

/// A WebSocket message as the socket hands it over.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WsMessage {
    Binary(Vec<u8>),
    Text(String),
}

/// `decode(data)` of a WebSocket message: a text message is "expected a binary message".
pub fn decode_message(msg: &WsMessage) -> Result<(String, Decoded), WireError> {
    match msg {
        WsMessage::Binary(data) => decode(data),
        WsMessage::Text(_) => err("expected a binary message"),
    }
}

/// (type, value) for one server message. Err: WireError.
pub fn decode(data: &[u8]) -> Result<(String, Decoded), WireError> {
    let raw = unpackb(data).map_err(|_| WireError("not msgpack".into()))?;
    let kind = string(&raw, "type")?;
    let value = match kind.as_str() {
        "server_config" => {
            let pv = raw.get("protocol_version");
            let speaks = match pv {
                Some(MsgValue::Int(i)) => *i == PROTOCOL_VERSION as i128,
                Some(MsgValue::Float(f)) => *f == PROTOCOL_VERSION as f64,
                _ => false,
            };
            if !speaks {
                let shown = pv.map(MsgValue::py_repr).unwrap_or_else(|| "None".into());
                return err(format!(
                    "server speaks protocol {shown}, this client {PROTOCOL_VERSION}"
                ));
            }
            let sched = field(&raw, "image_schedule", Kind::Dict)?;
            let play = field(&raw, "play", Kind::Dict)?;
            let combine = field(&raw, "combine", Kind::Dict)?;
            let model = match raw.get("model") {
                Some(MsgValue::Str(s)) => Some(s.clone()),
                _ => None,
            };
            Decoded::ServerConfig(ServerConfig {
                control_hz: int_in(&raw, "control_hz", 1, 240)?,
                request_stride: int_in(sched, "request_stride", 1, 1000)?,
                images_per_request: int_in(sched, "images_per_request", 1, 1000)?,
                image_stride: int_in(sched, "image_stride", 1, 1000)?,
                image_on_every_capture: matches!(
                    field(sched, "image_on_every_capture", Kind::Bool)?,
                    MsgValue::Bool(true)
                ),
                button_threshold: num(play, "button_threshold")?,
                cursor_deadzone: num(play, "cursor_deadzone")?,
                scroll_threshold: num(play, "scroll_threshold")?,
                scroll_gain: num(play, "scroll_gain")?,
                combine: string(combine, "name")?,
                model,
            })
        }
        "view_set" => Decoded::Rect(rect(field(&raw, "capture", Kind::Dict)?)?),
        "view_refused" => Decoded::Reason(text::prefix(&string(&raw, "reason")?, 300).to_string()),
        "warmup_done" | "keepalive" => Decoded::None,
        "session_ready" | "session_ended" => Decoded::SessionId(session_id(&raw)?),
        "obs_ack" => Decoded::ObsAck(session_id(&raw)?, int(&raw, "frame_id")?),
        "actions" => {
            let MsgValue::Array(rows) = field(&raw, "rows", Kind::List)? else {
                unreachable!()
            };
            if !(1..=MAX_ROWS).contains(&rows.len()) {
                return err("actions need 1 to 64 rows");
            }
            let mut parsed = Vec::with_capacity(rows.len());
            for row in rows {
                let MsgValue::Array(vals) = row else {
                    return err("an action row needs 5 values");
                };
                if vals.len() != ROW_WIDTH {
                    return err("an action row needs 5 values");
                }
                let mut out = [0.0; 5];
                for (slot, v) in out.iter_mut().zip(vals) {
                    if !matches!(v, MsgValue::Int(_) | MsgValue::Float(_) | MsgValue::Bool(_)) {
                        return err("field 'v' has the wrong type");
                    }
                    *slot = num_of(v, "v")?;
                }
                parsed.push(out);
            }
            let status = match raw.get("step_status") {
                None | Some(MsgValue::Nil) => None,
                Some(MsgValue::Str(s)) if STEP_STATUSES.contains(&s.as_str()) => Some(s.clone()),
                Some(other) => return err(format!("unknown step_status {}", other.py_repr())),
            };
            let out = Actions {
                session_id: session_id(&raw)?,
                rows: parsed,
                first_frame_id: int(&raw, "first_frame_id")?,
                read_frame_id: int(&raw, "read_frame_id")?,
                inference_ms: num(&raw, "inference_ms")?,
                step_status: status,
            };
            if out.first_frame_id <= out.read_frame_id {
                return err("first_frame_id must be after read_frame_id");
            }
            Decoded::Actions(out)
        }
        _ => return err(format!("unexpected message {}", text::repr(&kind))),
    };
    Ok((kind, value))
}
