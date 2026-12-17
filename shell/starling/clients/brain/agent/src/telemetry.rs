//! Port of src/starling/telemetry.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Local-only JSONL log of timings and events. Nothing ever leaves the machine.
//!
//! One file per session under `runs/`. Each line is a JSON object with `t`
//! (session seconds), `type` and fields. Frames are not stored, only their
//! sizes and timestamps. Typed text is stored, so treat runs/ as private.
//!
//! Lines are written as Python's `json.dumps` writes them ([`dumps`]: `", "` and `": "`, ASCII only, floats as
//! `repr`), so a run log reads the same whichever brain wrote it. Objects nested in a field keep serde_json's key
//! order (sorted); the top level keeps the order of the call (`t`, `type`, then the fields).

use std::fs::File;
use std::hash::{BuildHasher, Hasher};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde_json::{Map, Value};

use crate::clock::{SessionClock, round_to};
use crate::providers::pyjson::{self, Py};

// ------------------------------------------------------------ Python's JSON

/// `repr(x)` for a float: the shortest digits that read back as `x`, in fixed notation from 1e-4 up to 1e16,
/// otherwise as `1e+16`, `1.5e-05`; `nan`, `inf`, `-inf`.
pub fn float_repr(x: f64) -> String {
    if x.is_nan() {
        return "nan".into();
    }
    if x.is_infinite() {
        return if x > 0.0 { "inf".into() } else { "-inf".into() };
    }
    let sci = format!("{x:e}");
    let (mantissa, exp) = sci.split_once('e').unwrap_or((&sci, "0"));
    let exp: i32 = exp.parse().unwrap_or(0);
    let (sign, mantissa) = match mantissa.strip_prefix('-') {
        Some(m) => ("-", m),
        None => ("", mantissa),
    };
    let digits: String = mantissa.chars().filter(|c| *c != '.').collect();
    let decpt = exp + 1;
    if -4 < decpt && decpt <= 16 {
        let n = digits.len() as i32;
        let body = if decpt <= 0 {
            format!("0.{}{digits}", "0".repeat((-decpt) as usize))
        } else if decpt >= n {
            format!("{digits}{}.0", "0".repeat((decpt - n) as usize))
        } else {
            format!("{}.{}", &digits[..decpt as usize], &digits[decpt as usize..])
        };
        format!("{sign}{body}")
    } else {
        let m = if digits.len() > 1 {
            format!("{}.{}", &digits[..1], &digits[1..])
        } else {
            digits
        };
        let (esign, e) = if exp < 0 { ('-', -exp) } else { ('+', exp) };
        format!("{sign}{m}e{esign}{e:02}")
    }
}

fn push_str_json(out: &mut String, s: &str, ensure_ascii: bool) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c if ensure_ascii && !(' '..='~').contains(&c) => {
                let mut buf = [0u16; 2];
                for unit in c.encode_utf16(&mut buf) {
                    out.push_str(&format!("\\u{unit:04x}"));
                }
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

fn push_number(out: &mut String, n: &serde_json::Number) {
    if let Some(i) = n.as_i64() {
        out.push_str(&i.to_string());
    } else if let Some(u) = n.as_u64() {
        out.push_str(&u.to_string());
    } else {
        let f = n.as_f64().unwrap_or(f64::NAN);
        out.push_str(&match f {
            f if f.is_nan() => "NaN".to_string(),
            f if f.is_infinite() && f > 0.0 => "Infinity".to_string(),
            f if f.is_infinite() => "-Infinity".to_string(),
            f => float_repr(f),
        });
    }
}

fn write_value(out: &mut String, v: &Value, ensure_ascii: bool, indent: Option<usize>, level: usize) {
    let (item_sep, newline) = match indent {
        Some(_) => (",", true),
        None => (", ", false),
    };
    let pad = |out: &mut String, level: usize| {
        if let Some(n) = indent {
            out.push('\n');
            out.push_str(&" ".repeat(n * level));
        }
    };
    match v {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => push_number(out, n),
        Value::String(s) => push_str_json(out, s, ensure_ascii),
        Value::Array(a) => {
            if a.is_empty() {
                out.push_str("[]");
                return;
            }
            out.push('[');
            for (i, item) in a.iter().enumerate() {
                if i > 0 {
                    out.push_str(item_sep);
                }
                pad(out, level + 1);
                write_value(out, item, ensure_ascii, indent, level + 1);
            }
            if newline {
                pad(out, level);
            }
            out.push(']');
        }
        Value::Object(o) => write_object(out, o.iter(), o.is_empty(), ensure_ascii, indent, level),
    }
}

fn write_object<'a>(
    out: &mut String,
    items: impl Iterator<Item = (&'a String, &'a Value)>,
    empty: bool,
    ensure_ascii: bool,
    indent: Option<usize>,
    level: usize,
) {
    if empty {
        out.push_str("{}");
        return;
    }
    let item_sep = if indent.is_some() { "," } else { ", " };
    out.push('{');
    for (i, (k, item)) in items.enumerate() {
        if i > 0 {
            out.push_str(item_sep);
        }
        if let Some(n) = indent {
            out.push('\n');
            out.push_str(&" ".repeat(n * (level + 1)));
        }
        push_str_json(out, k, ensure_ascii);
        out.push_str(": ");
        write_value(out, item, ensure_ascii, indent, level + 1);
    }
    if let Some(n) = indent {
        out.push('\n');
        out.push_str(&" ".repeat(n * level));
    }
    out.push('}');
}

/// A JSON string literal as Python's json module writes it (`ensure_ascii`: non-ASCII as \uXXXX).
pub fn json_str(s: &str, ensure_ascii: bool) -> String {
    let mut out = String::new();
    push_str_json(&mut out, s, ensure_ascii);
    out
}

/// `json.dumps(value)`: `", "` and `": "` separators, non-ASCII as `\uXXXX`, floats as Python writes them.
pub fn dumps(value: &Value) -> String {
    let mut out = String::new();
    write_value(&mut out, value, true, None, 0);
    out
}

/// `json.dumps(value, ensure_ascii=..., indent=...)`.
pub fn dumps_with(value: &Value, ensure_ascii: bool, indent: Option<usize>) -> String {
    let mut out = String::new();
    write_value(&mut out, value, ensure_ascii, indent, 0);
    out
}

/// `json.dumps` of an object whose keys keep the given order.
pub fn dumps_ordered(items: &[(String, Value)]) -> String {
    let mut out = String::new();
    write_object(
        &mut out,
        items.iter().map(|(k, v)| (k, v)),
        items.is_empty(),
        true,
        None,
        0,
    );
    out
}

// ---------------------------------------------------------------- Telemetry

/// Six random hex digits (`uuid.uuid4().hex[:6]`).
fn random_hex6() -> String {
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u128(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos()),
    );
    format!("{:06x}", h.finish() & 0xFF_FFFF)
}

/// Local time as `time.strftime("%Y%m%d-%H%M%S-")`.
fn local_stamp() -> String {
    let (y, mo, d, h, mi, s) = local_time();
    format!("{y:04}{mo:02}{d:02}-{h:02}{mi:02}{s:02}-")
}

#[cfg(unix)]
fn local_time() -> (i32, u32, u32, u32, u32, u32) {
    // SAFETY: localtime_r writes the broken-down time of `t` into `tm`, a plain C struct we own.
    unsafe {
        let t = libc::time(std::ptr::null_mut());
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&t, &mut tm).is_null() {
            return (1970, 1, 1, 0, 0, 0);
        }
        (
            tm.tm_year + 1900,
            (tm.tm_mon + 1) as u32,
            tm.tm_mday as u32,
            tm.tm_hour as u32,
            tm.tm_min as u32,
            tm.tm_sec as u32,
        )
    }
}

#[cfg(windows)]
fn local_time() -> (i32, u32, u32, u32, u32, u32) {
    // SAFETY: GetLocalTime fills the SYSTEMTIME we pass.
    let st = unsafe {
        let mut st: windows_sys::Win32::Foundation::SYSTEMTIME = std::mem::zeroed();
        windows_sys::Win32::System::SystemInformation::GetLocalTime(&mut st);
        st
    };
    (
        st.wYear as i32,
        st.wMonth as u32,
        st.wDay as u32,
        st.wHour as u32,
        st.wMinute as u32,
        st.wSecond as u32,
    )
}

#[cfg(not(any(unix, windows)))]
fn local_time() -> (i32, u32, u32, u32, u32, u32) {
    (1970, 1, 1, 0, 0, 0)
}

/// One session's JSONL log. Shared like the Python object (`Arc<Telemetry>`): every method takes `&self`.
#[derive(Debug)]
pub struct Telemetry {
    pub clock: Arc<SessionClock>,
    pub session_id: String,
    pub enabled: bool,
    pub path: Option<PathBuf>,
    fh: Mutex<Option<File>>,
}

impl Telemetry {
    /// `Telemetry(runs_dir, clock, session_id, enabled)`. With `enabled`, makes `runs_dir` (owner-only when new)
    /// and opens `<session_id>.jsonl` there for appending (owner-only).
    pub fn new(
        runs_dir: impl AsRef<Path>,
        clock: Arc<SessionClock>,
        session_id: Option<&str>,
        enabled: bool,
    ) -> std::io::Result<Telemetry> {
        let session_id = match session_id.filter(|s| !s.is_empty()) {
            Some(s) => s.to_string(),
            None => local_stamp() + &random_hex6(),
        };
        let mut t = Telemetry {
            clock,
            session_id,
            enabled,
            path: None,
            fh: Mutex::new(None),
        };
        if enabled {
            let d = runs_dir.as_ref();
            // Typed text lands here: a new runs dir and every log are owner-only.
            // An existing dir keeps the mode its owner gave it.
            crate::tasks::create_private_dir(d)?;
            let path = d.join(format!("{}.jsonl", t.session_id));
            let mut o = std::fs::OpenOptions::new();
            o.create(true).append(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                o.mode(0o600);
            }
            *t.fh.get_mut().unwrap_or_else(|e| e.into_inner()) = Some(o.open(&path)?);
            t.path = Some(path);
        }
        Ok(t)
    }

    /// A telemetry that writes nothing (`enabled=False`).
    pub fn disabled(clock: Arc<SessionClock>) -> Telemetry {
        Telemetry {
            clock,
            session_id: local_stamp() + &random_hex6(),
            enabled: false,
            path: None,
            fh: Mutex::new(None),
        }
    }

    /// `event(type_, **fields)`: one line `{"t": ..., "type": ..., fields...}`.
    pub fn event(&self, type_: &str, fields: &[(&str, Value)]) {
        if self.fh.lock().unwrap_or_else(|e| e.into_inner()).is_none() {
            return;
        }
        self.event_at(self.clock.now(), type_, fields);
    }

    /// [`Telemetry::event`] at session time `t` (what the clock read; tests use a fixed clock).
    pub fn event_at(&self, t: f64, type_: &str, fields: &[(&str, Value)]) {
        let mut guard = self.fh.lock().unwrap_or_else(|e| e.into_inner());
        let Some(fh) = guard.as_mut() else { return };
        let mut rec: Vec<(String, Value)> = vec![
            ("t".into(), Value::from(round_to(t, 4))),
            ("type".into(), Value::from(type_)),
        ];
        for (k, v) in fields {
            match rec.iter_mut().find(|(n, _)| n == k) {
                Some(slot) => slot.1 = v.clone(),
                None => rec.push((k.to_string(), v.clone())),
            }
        }
        // Text mode: Windows ends each line with CRLF.
        let line = dumps_ordered(&rec) + if cfg!(windows) { "\r\n" } else { "\n" };
        let _ = fh.write_all(line.as_bytes());
        let _ = fh.flush();
    }

    /// [`Telemetry::event`] with the fields as a JSON object.
    pub fn event_map(&self, type_: &str, fields: &Map<String, Value>) {
        let f: Vec<(&str, Value)> = fields.iter().map(|(k, v)| (k.as_str(), v.clone())).collect();
        self.event(type_, &f);
    }

    pub fn close(&self) {
        *self.fh.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

/// A run log line that is not an event (`RunRecordError`, a ValueError).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunRecordError {
    pub line: usize,
    pub message: String,
    /// The line is the last one, cut short by an interrupted write.
    pub unterminated: bool,
}

impl std::fmt::Display for RunRecordError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "line {}: {}", self.line, self.message)
    }
}

impl std::error::Error for RunRecordError {}

/// Why a run log could not be read: the file (OSError) or a record.
#[derive(Debug)]
pub enum ReadRunError {
    Io(std::io::Error),
    Record(RunRecordError),
}

impl std::fmt::Display for ReadRunError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ReadRunError::Io(e) => e.fmt(f),
            ReadRunError::Record(e) => e.fmt(f),
        }
    }
}

impl std::error::Error for ReadRunError {}

/// Python's `bytes.strip()` emptiness: only ASCII whitespace.
fn blank(row: &[u8]) -> bool {
    row.iter()
        .all(|b| matches!(b, b' ' | b'\t' | b'\n' | b'\r' | b'\x0b' | b'\x0c'))
}

/// Read events in order, identifying a possibly interrupted final write. Yields each event, or the first bad
/// record's error (after which it stops, as the Python generator raises).
pub fn iter_run(
    path: impl AsRef<Path>,
) -> std::io::Result<impl Iterator<Item = Result<Map<String, Value>, RunRecordError>>> {
    let data = std::fs::read(path)?;
    let mut rows: Vec<Vec<u8>> = data.split_inclusive(|b| *b == b'\n').map(<[u8]>::to_vec).collect();
    // Windows PowerShell may prepend a BOM to the file, never to each record.
    if let Some(first) = rows.first_mut()
        && first.starts_with(b"\xef\xbb\xbf")
    {
        first.drain(..3);
    }
    let mut failed = false;
    Ok(rows.into_iter().enumerate().filter_map(move |(i, row)| {
        if failed {
            return None;
        }
        let lineno = i + 1;
        if blank(&row) {
            return None;
        }
        let unterminated = !row.ends_with(b"\n");
        let err = |message: &str, unterminated: bool| RunRecordError {
            line: lineno,
            message: message.into(),
            unterminated,
        };
        // Decode each record separately so a partial UTF-8 sequence at EOF
        // does not prevent earlier records from being read.
        let line = match std::str::from_utf8(&row) {
            Ok(l) => l,
            Err(e) => {
                failed = true;
                return Some(Err(err("invalid UTF-8", unterminated && e.error_len().is_none())));
            }
        };
        // json.loads as Python reads it (NaN and the infinities are read, and held here as null). A record nested
        // thousands deep is a RecursionError the Python does not catch; here it is an invalid record.
        let record = match pyjson::loads(line) {
            Ok(v) => v,
            Err(_) => {
                failed = true;
                return Some(Err(err("invalid JSON record", unterminated)));
            }
        };
        match record {
            Py::Dict(d) if matches!(d.get("type"), Some(Py::Str(_))) => match pyjson::to_value(&Py::Dict(d)) {
                Value::Object(m) => Some(Ok(m)),
                _ => unreachable!("a dict is an object"),
            },
            _ => {
                failed = true;
                Some(Err(err("expected an event object with a string type", false)))
            }
        }
    }))
}

pub fn read_run(path: impl AsRef<Path>) -> Result<Vec<Map<String, Value>>, ReadRunError> {
    iter_run(path)
        .map_err(ReadRunError::Io)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(ReadRunError::Record)
}
