//! JSON as Python reads it, for the model adapters (src/starling/providers/, Starling @ e369e3e, MIT, Copyright (c)
//! 2026 Starling contributors). Not a Python module of its own: the adapters lean on `json.loads`, on `str()` of what
//! it returns and on how Python's dicts, lists and errors behave, and this is that, so a server's reply is read the
//! same way here as in the Python.
//!
//! - [`loads`] is `json.loads(text)` (CPython 3.13's scanner): ints and floats kept apart, `NaN` and `Infinity`
//!   accepted, a repeated key keeps its first place and its last value, and the error is Python's message and
//!   position ("Expecting ',' delimiter", char 6). The SSE reader keeps an incomplete first line only when the error is
//!   at the end of the text (`exc.pos == len(raw)`), so the position matters.
//! - [`Py`] is what it returns; [`py_str`] and [`py_repr`] are Python's `str()` and `repr()` of it (an error body with
//!   no message shows as `{'code': 500}`).
//! - [`PyErr`] is a Python exception raised while reading a malformed event (`'str' object has no attribute 'get'`):
//!   the adapters raise the same ones the Python raises.
//!
//! Differences: a lone surrogate from a `\ud800` escape is read as U+FFFD (Rust strings cannot hold one); nesting
//! deeper than Python's limit (9998 here) is a `RecursionError` as in Python, without the stack depth it would take.

use std::fmt;

use starling_pycompat::text::{digit_value, is_space, repr as str_repr, strip};
use serde_json::{Map, Number, Value};

/// A value as `json.loads` gives it.
#[derive(Clone, Debug, PartialEq)]
pub enum Py {
    None,
    Bool(bool),
    Int(i64),
    /// An int beyond i64, as its decimal digits (Python's ints have no limit).
    BigInt(String),
    Float(f64),
    Str(String),
    List(Vec<Py>),
    Dict(PyDict),
}

/// A dict of str keys in insertion order; setting a key that is there keeps its place (as a Python dict).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PyDict(pub Vec<(String, Py)>);

impl PyDict {
    pub fn new() -> PyDict {
        PyDict(Vec::new())
    }

    pub fn get(&self, key: &str) -> Option<&Py> {
        self.0.iter().find(|(k, _)| k == key).map(|(_, v)| v)
    }

    pub fn contains_key(&self, key: &str) -> bool {
        self.0.iter().any(|(k, _)| k == key)
    }

    /// `d[key] = value`.
    pub fn insert(&mut self, key: impl Into<String>, value: Py) {
        let key = key.into();
        match self.0.iter_mut().find(|(k, _)| *k == key) {
            Some(slot) => slot.1 = value,
            None => self.0.push((key, value)),
        }
    }

    pub fn len(&self) -> usize {
        self.0.len()
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

/// A Python exception: its class name and `str()`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PyErr {
    pub type_name: String,
    pub message: String,
}

impl PyErr {
    pub fn new(type_name: &str, message: impl Into<String>) -> PyErr {
        PyErr {
            type_name: type_name.to_string(),
            message: message.into(),
        }
    }

    /// `'str' object has no attribute 'get'`
    pub fn no_attribute(v: &Py, attr: &str) -> PyErr {
        PyErr::new(
            "AttributeError",
            format!("'{}' object has no attribute '{attr}'", v.type_name()),
        )
    }
}

impl fmt::Display for PyErr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for PyErr {}

impl Py {
    /// `type(v).__name__`
    pub fn type_name(&self) -> &'static str {
        match self {
            Py::None => "NoneType",
            Py::Bool(_) => "bool",
            Py::Int(_) | Py::BigInt(_) => "int",
            Py::Float(_) => "float",
            Py::Str(_) => "str",
            Py::List(_) => "list",
            Py::Dict(_) => "dict",
        }
    }

    /// `bool(v)`
    pub fn truthy(&self) -> bool {
        match self {
            Py::None => false,
            Py::Bool(b) => *b,
            Py::Int(i) => *i != 0,
            Py::BigInt(_) => true,
            Py::Float(f) => *f != 0.0,
            Py::Str(s) => !s.is_empty(),
            Py::List(l) => !l.is_empty(),
            Py::Dict(d) => !d.is_empty(),
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Py::Str(s) => Some(s),
            _ => None,
        }
    }

    pub fn as_dict(&self) -> Option<&PyDict> {
        match self {
            Py::Dict(d) => Some(d),
            _ => None,
        }
    }

    pub fn as_list(&self) -> Option<&[Py]> {
        match self {
            Py::List(l) => Some(l),
            _ => None,
        }
    }

    /// `isinstance(v, int)` (bool is an int in Python) as an i64, when it fits.
    pub fn as_int(&self) -> Option<i64> {
        match self {
            Py::Int(i) => Some(*i),
            Py::Bool(b) => Some(*b as i64),
            _ => None,
        }
    }

    /// `v.get(key)` on a dict; AttributeError on anything else, as in Python.
    pub fn get(&self, key: &str) -> Result<Option<&Py>, PyErr> {
        match self {
            Py::Dict(d) => Ok(d.get(key)),
            other => Err(PyErr::no_attribute(other, "get")),
        }
    }

    /// `v.get(key, default)`, owned.
    pub fn get_or(&self, key: &str, default: Py) -> Result<Py, PyErr> {
        Ok(self.get(key)?.cloned().unwrap_or(default))
    }

    /// `key in v` for a dict (the adapters only ask dicts).
    pub fn has(&self, key: &str) -> bool {
        matches!(self, Py::Dict(d) if d.contains_key(key))
    }

    /// `list(v)`: what a `for` loop over `v` sees. A dict gives its keys, a str its characters; anything else is a
    /// TypeError, as in Python.
    pub fn iter(&self) -> Result<Vec<Py>, PyErr> {
        match self {
            Py::List(l) => Ok(l.clone()),
            Py::Dict(d) => Ok(d.0.iter().map(|(k, _)| Py::Str(k.clone())).collect()),
            Py::Str(s) => Ok(s.chars().map(|c| Py::Str(c.to_string())).collect()),
            other => Err(PyErr::new(
                "TypeError",
                format!("'{}' object is not iterable", other.type_name()),
            )),
        }
    }

    /// `v or default`
    pub fn or(&self, default: Py) -> Py {
        if self.truthy() { self.clone() } else { default }
    }

    /// `str(v)`
    pub fn to_py_str(&self) -> String {
        py_str(self)
    }
}

/// `x or default` for an optional value (a missing key reads as None).
pub fn or(v: Option<&Py>, default: Py) -> Py {
    match v {
        Some(v) if v.truthy() => v.clone(),
        _ => default,
    }
}

/// `str(v)`
pub fn py_str(v: &Py) -> String {
    match v {
        Py::Str(s) => s.clone(),
        other => py_repr(other),
    }
}

/// `repr(v)`
pub fn py_repr(v: &Py) -> String {
    let mut out = String::new();
    write_repr(v, &mut out);
    out
}

fn write_repr(v: &Py, out: &mut String) {
    match v {
        Py::None => out.push_str("None"),
        Py::Bool(true) => out.push_str("True"),
        Py::Bool(false) => out.push_str("False"),
        Py::Int(i) => out.push_str(&i.to_string()),
        Py::BigInt(s) => out.push_str(s),
        Py::Float(f) => out.push_str(&float_repr(*f)),
        Py::Str(s) => out.push_str(&str_repr(s)),
        Py::List(l) => {
            out.push('[');
            for (i, x) in l.iter().enumerate() {
                if i > 0 {
                    out.push_str(", ");
                }
                write_repr(x, out);
            }
            out.push(']');
        }
        Py::Dict(d) => {
            out.push('{');
            for (i, (k, x)) in d.0.iter().enumerate() {
                if i > 0 {
                    out.push_str(", ");
                }
                out.push_str(&str_repr(k));
                out.push_str(": ");
                write_repr(x, out);
            }
            out.push('}');
        }
    }
}

/// `repr(x)` of a float: the shortest digits that read back as `x`, written out in full from 1e-4 up to 1e16
/// ("0.0001", "1000000000000000.0") and as an exponent of at least two digits beyond ("1e-05", "1e+16").
pub fn float_repr(x: f64) -> String {
    if x.is_nan() {
        return "nan".into();
    }
    if x.is_infinite() {
        return if x > 0.0 { "inf".into() } else { "-inf".into() };
    }
    let sci = format!("{:e}", x); // shortest round-trip digits: "-1.2345e-7"
    let (mant, exp) = sci.split_once('e').unwrap_or((&sci, "0"));
    let exp: i32 = exp.parse().unwrap_or(0);
    let (neg, mant) = match mant.strip_prefix('-') {
        Some(m) => (true, m),
        None => (false, mant),
    };
    let digits: String = mant.chars().filter(|c| *c != '.').collect();
    let mut out = String::new();
    if neg {
        out.push('-');
    }
    if (-4..16).contains(&exp) {
        let n = digits.len() as i32;
        if exp >= 0 {
            let int_len = exp + 1;
            if n <= int_len {
                out.push_str(&digits);
                out.push_str(&"0".repeat((int_len - n) as usize));
                out.push_str(".0");
            } else {
                out.push_str(&digits[..int_len as usize]);
                out.push('.');
                out.push_str(&digits[int_len as usize..]);
            }
        } else {
            out.push_str("0.");
            out.push_str(&"0".repeat((-exp - 1) as usize));
            out.push_str(&digits);
        }
    } else {
        out.push_str(&digits[..1]);
        if digits.len() > 1 {
            out.push('.');
            out.push_str(&digits[1..]);
        }
        out.push('e');
        out.push(if exp < 0 { '-' } else { '+' });
        out.push_str(&format!("{:02}", exp.abs()));
    }
    out
}

/// `int(v)` for what a reply can hold: an int, a float (truncated), a bool, or a str in Python's `int()` syntax.
pub fn py_int(v: &Py) -> Result<i128, PyErr> {
    match v {
        Py::Int(i) => Ok(*i as i128),
        Py::BigInt(s) => Ok(s
            .parse::<i128>()
            .unwrap_or(if s.starts_with('-') { i128::MIN } else { i128::MAX })),
        Py::Bool(b) => Ok(*b as i128),
        Py::Float(f) if f.is_nan() => Err(PyErr::new("ValueError", "cannot convert float NaN to integer")),
        Py::Float(f) if f.is_infinite() => Err(PyErr::new("OverflowError", "cannot convert float infinity to integer")),
        Py::Float(f) => Ok(f.trunc() as i128),
        Py::Str(s) => int_of_str(s).ok_or_else(|| {
            PyErr::new(
                "ValueError",
                format!("invalid literal for int() with base 10: {}", str_repr(s)),
            )
        }),
        other => Err(PyErr::new(
            "TypeError",
            format!(
                "int() argument must be a string, a bytes-like object or a real number, not '{}'",
                other.type_name()
            ),
        )),
    }
}

/// `int(text)`: surrounding whitespace, a sign, `_` between digits, decimal digits of any script.
pub fn int_of_str(text: &str) -> Option<i128> {
    let s = strip(text);
    let (neg, body) = match s.chars().next() {
        Some('-') => (true, &s[1..]),
        Some('+') => (false, &s[1..]),
        _ => (false, s),
    };
    if body.is_empty() || body.starts_with('_') || body.ends_with('_') || body.contains("__") {
        return None;
    }
    let mut v: i128 = 0;
    for c in body.chars() {
        if c == '_' {
            continue;
        }
        let d = digit_value(c)? as i128;
        v = v.saturating_mul(10).saturating_add(d);
    }
    Some(if neg { -v } else { v })
}

/// `json.JSONDecodeError` (or the RecursionError of a reply nested too deep).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JsonError {
    pub msg: String,
    /// Position in code points, as Python counts.
    pub pos: usize,
    pub lineno: usize,
    pub colno: usize,
    /// A RecursionError, not a JSONDecodeError.
    pub recursion: bool,
}

impl JsonError {
    fn new(msg: &str, text: &[char], pos: usize) -> JsonError {
        let before = &text[..pos.min(text.len())];
        let lineno = before.iter().filter(|c| **c == '\n').count() + 1;
        let colno = match before.iter().rposition(|c| *c == '\n') {
            Some(i) => pos - i,
            None => pos + 1,
        };
        JsonError {
            msg: msg.to_string(),
            pos,
            lineno,
            colno,
            recursion: false,
        }
    }

    /// `type(exc).__name__`
    pub fn type_name(&self) -> &'static str {
        if self.recursion {
            "RecursionError"
        } else {
            "JSONDecodeError"
        }
    }
}

impl fmt::Display for JsonError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.recursion {
            f.write_str(&self.msg)
        } else {
            write!(
                f,
                "{}: line {} column {} (char {})",
                self.msg, self.lineno, self.colno, self.pos
            )
        }
    }
}

impl std::error::Error for JsonError {}

/// Python's nesting limit for `json.loads` (3.13, from a shallow stack).
pub const MAX_DEPTH: usize = 9998;

/// `json.loads(text)` for a str.
pub fn loads(text: &str) -> Result<Py, JsonError> {
    let s: Vec<char> = text.chars().collect();
    if s.first() == Some(&'\u{feff}') {
        return Err(JsonError::new("Unexpected UTF-8 BOM (decode using utf-8-sig)", &s, 0));
    }
    let idx = skip_ws(&s, 0);
    let (v, end) = Scanner { s: &s }.scan(idx)?;
    let end = skip_ws(&s, end);
    if end != s.len() {
        return Err(JsonError::new("Extra data", &s, end));
    }
    Ok(v)
}

/// `json.loads(body)` for bytes, as httpx's `response.json()` calls it: UTF-8 with or without a BOM (an invalid
/// byte reads as U+FFFD here, where Python raises UnicodeDecodeError).
pub fn loads_bytes(body: &[u8]) -> Result<Py, JsonError> {
    let body = body.strip_prefix(b"\xef\xbb\xbf".as_slice()).unwrap_or(body);
    loads(&String::from_utf8_lossy(body))
}

fn is_ws(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r')
}

fn skip_ws(s: &[char], mut i: usize) -> usize {
    while i < s.len() && is_ws(s[i]) {
        i += 1;
    }
    i
}

enum Frame {
    List(Vec<Py>),
    Dict(PyDict, String),
}

struct Scanner<'a> {
    s: &'a [char],
}

/// What one step of the scanner found at a value position.
enum Found {
    Value(Py, usize),
    Open(Frame, usize),
}

impl Scanner<'_> {
    fn err(&self, msg: &str, pos: usize) -> JsonError {
        JsonError::new(msg, self.s, pos)
    }

    fn expecting_value(&self, pos: usize) -> JsonError {
        self.err("Expecting value", pos)
    }

    fn at(&self, i: usize) -> Option<char> {
        self.s.get(i).copied()
    }

    /// `scan_once(s, idx)`, iterative so that a deep reply cannot overflow the stack.
    fn scan(&self, idx: usize) -> Result<(Py, usize), JsonError> {
        let mut stack: Vec<Frame> = Vec::new();
        let mut found = self.value_at(idx)?;
        loop {
            let (mut value, mut i) = match found {
                Found::Open(frame, i) => {
                    if stack.len() + 1 > MAX_DEPTH {
                        let what = match frame {
                            Frame::List(_) => "array",
                            Frame::Dict(..) => "object",
                        };
                        return Err(JsonError {
                            msg: format!(
                                "maximum recursion depth exceeded while decoding a JSON {what} from a unicode string"
                            ),
                            pos: i,
                            lineno: 0,
                            colno: 0,
                            recursion: true,
                        });
                    }
                    // Right after "[" or `{"key":`, maybe a closing bracket.
                    match frame {
                        Frame::List(items) => {
                            let j = skip_ws(self.s, i);
                            if self.at(j) == Some(']') {
                                (Py::List(items), j + 1)
                            } else {
                                stack.push(Frame::List(items));
                                found = self.value_at(j)?;
                                continue;
                            }
                        }
                        Frame::Dict(d, _) => {
                            let j = skip_ws(self.s, i);
                            if self.at(j) == Some('}') {
                                (Py::Dict(d), j + 1)
                            } else {
                                let (key, after) = self.key_at(j)?;
                                stack.push(Frame::Dict(d, key));
                                found = self.value_at(after)?;
                                continue;
                            }
                        }
                    }
                }
                Found::Value(v, i) => (v, i),
            };
            // A complete value: hand it to the container it belongs to.
            loop {
                let Some(top) = stack.pop() else {
                    return Ok((value, i));
                };
                match top {
                    Frame::List(mut items) => {
                        items.push(value);
                        let j = skip_ws(self.s, i);
                        match self.at(j) {
                            Some(']') => {
                                value = Py::List(items);
                                i = j + 1;
                                continue;
                            }
                            Some(',') => {
                                let k = skip_ws(self.s, j + 1);
                                if self.at(k) == Some(']') {
                                    return Err(self.err("Illegal trailing comma before end of array", j));
                                }
                                stack.push(Frame::List(items));
                                found = self.value_at(k)?;
                                break;
                            }
                            _ => return Err(self.err("Expecting ',' delimiter", j)),
                        }
                    }
                    Frame::Dict(mut d, key) => {
                        d.insert(key, value);
                        let j = skip_ws(self.s, i);
                        match self.at(j) {
                            Some('}') => {
                                value = Py::Dict(d);
                                i = j + 1;
                                continue;
                            }
                            Some(',') => {
                                let k = skip_ws(self.s, j + 1);
                                if self.at(k) == Some('}') {
                                    return Err(self.err("Illegal trailing comma before end of object", j));
                                }
                                let (key, after) = self.key_at(k)?;
                                stack.push(Frame::Dict(d, key));
                                found = self.value_at(after)?;
                                break;
                            }
                            _ => return Err(self.err("Expecting ',' delimiter", j)),
                        }
                    }
                }
            }
        }
    }

    /// A key and its ":" at `j`; returns the key and where its value starts.
    fn key_at(&self, j: usize) -> Result<(String, usize), JsonError> {
        if self.at(j) != Some('"') {
            return Err(self.err("Expecting property name enclosed in double quotes", j));
        }
        let (key, after) = self.string(j + 1)?;
        let k = skip_ws(self.s, after);
        if self.at(k) != Some(':') {
            return Err(self.err("Expecting ':' delimiter", k));
        }
        Ok((key, skip_ws(self.s, k + 1)))
    }

    fn word(&self, idx: usize, w: &str) -> bool {
        let n = w.chars().count();
        idx + n <= self.s.len() && self.s[idx..idx + n].iter().copied().eq(w.chars())
    }

    fn value_at(&self, idx: usize) -> Result<Found, JsonError> {
        let Some(c) = self.at(idx) else {
            return Err(self.expecting_value(idx));
        };
        match c {
            '"' => {
                let (s, end) = self.string(idx + 1)?;
                return Ok(Found::Value(Py::Str(s), end));
            }
            '{' => {
                let j = skip_ws(self.s, idx + 1);
                return Ok(Found::Open(Frame::Dict(PyDict::new(), String::new()), j));
            }
            '[' => return Ok(Found::Open(Frame::List(Vec::new()), idx + 1)),
            'n' if self.word(idx, "null") => return Ok(Found::Value(Py::None, idx + 4)),
            't' if self.word(idx, "true") => return Ok(Found::Value(Py::Bool(true), idx + 4)),
            'f' if self.word(idx, "false") => return Ok(Found::Value(Py::Bool(false), idx + 5)),
            'N' if self.word(idx, "NaN") => return Ok(Found::Value(Py::Float(f64::NAN), idx + 3)),
            'I' if self.word(idx, "Infinity") => return Ok(Found::Value(Py::Float(f64::INFINITY), idx + 8)),
            '-' if self.word(idx, "-Infinity") => {
                return Ok(Found::Value(Py::Float(f64::NEG_INFINITY), idx + 9));
            }
            _ => {}
        }
        self.number(idx)
    }

    /// `_match_number_unicode`
    fn number(&self, start: usize) -> Result<Found, JsonError> {
        let s = self.s;
        let digit = |i: usize| s.get(i).is_some_and(|c| c.is_ascii_digit());
        let mut idx = start;
        if s[idx] == '-' {
            idx += 1;
            if idx >= s.len() {
                return Err(self.expecting_value(start));
            }
        }
        match s[idx] {
            '1'..='9' => {
                idx += 1;
                while digit(idx) {
                    idx += 1;
                }
            }
            '0' => idx += 1,
            _ => return Err(self.expecting_value(start)),
        }
        let mut is_float = false;
        if idx + 1 < s.len() && s[idx] == '.' && digit(idx + 1) {
            is_float = true;
            idx += 2;
            while digit(idx) {
                idx += 1;
            }
        }
        if idx + 1 < s.len() && (s[idx] == 'e' || s[idx] == 'E') {
            let e_start = idx;
            idx += 1;
            if idx + 1 < s.len() && (s[idx] == '-' || s[idx] == '+') {
                idx += 1;
            }
            while digit(idx) {
                idx += 1;
            }
            if s[idx - 1].is_ascii_digit() {
                is_float = true;
            } else {
                idx = e_start;
            }
        }
        let text: String = s[start..idx].iter().collect();
        let v = if is_float {
            Py::Float(text.parse::<f64>().unwrap_or(f64::NAN))
        } else {
            match text.parse::<i64>() {
                Ok(0) => Py::Int(0),
                Ok(i) => Py::Int(i),
                Err(_) => Py::BigInt(text),
            }
        };
        Ok(Found::Value(v, idx))
    }

    /// `scanstring_unicode(s, end)`: the string whose opening quote is at `end - 1`.
    fn string(&self, end: usize) -> Result<(String, usize), JsonError> {
        let s = self.s;
        let begin = end - 1;
        let mut out = String::new();
        let mut end = end;
        loop {
            let mut next = end;
            let mut c = '\0';
            while next < s.len() {
                c = s[next];
                if c == '"' || c == '\\' {
                    break;
                }
                if (c as u32) <= 0x1f {
                    return Err(self.err("Invalid control character at", next));
                }
                next += 1;
            }
            if next >= s.len() || (c != '"' && c != '\\') {
                return Err(self.err("Unterminated string starting at", begin));
            }
            out.extend(&s[end..next]);
            next += 1;
            if c == '"' {
                return Ok((out, next));
            }
            if next == s.len() {
                return Err(self.err("Unterminated string starting at", begin));
            }
            let esc = s[next];
            if esc != 'u' {
                end = next + 1;
                let ch = match esc {
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    'b' => '\u{8}',
                    'f' => '\u{c}',
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    _ => return Err(self.err("Invalid \\escape", end - 2)),
                };
                out.push(ch);
                continue;
            }
            next += 1;
            end = next + 4;
            // Fewer than four characters left (CPython 3.13 reads `"\u0041` as unterminated, `"\u004` as a bad escape).
            if end > s.len() {
                return Err(self.err("Invalid \\uXXXX escape", next - 1));
            }
            let Some(mut cp) = hex4(&s[next..end]) else {
                return Err(self.err("Invalid \\uXXXX escape", end - 5));
            };
            if (0xd800..=0xdbff).contains(&cp) && end + 6 < s.len() && s[end] == '\\' && s[end + 1] == 'u' {
                let Some(c2) = hex4(&s[end + 2..end + 6]) else {
                    return Err(self.err("Invalid \\uXXXX escape", end + 1));
                };
                if (0xdc00..=0xdfff).contains(&c2) {
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (c2 - 0xdc00);
                    end += 6;
                }
            }
            out.push(char::from_u32(cp).unwrap_or('\u{fffd}'));
        }
    }
}

fn hex4(cs: &[char]) -> Option<u32> {
    let mut v = 0u32;
    for c in cs {
        v = v * 16 + c.to_digit(16)?;
    }
    Some(v)
}

/// The value as serde_json holds it: NaN and the infinities become null, an int beyond i64 a float.
pub fn to_value(v: &Py) -> Value {
    match v {
        Py::None => Value::Null,
        Py::Bool(b) => Value::Bool(*b),
        Py::Int(i) => Value::Number((*i).into()),
        Py::BigInt(s) => s
            .parse::<u64>()
            .map(|u| Value::Number(u.into()))
            .ok()
            .or_else(|| s.parse::<f64>().ok().and_then(Number::from_f64).map(Value::Number))
            .unwrap_or(Value::Null),
        Py::Float(f) => Number::from_f64(*f).map_or(Value::Null, Value::Number),
        Py::Str(s) => Value::String(s.clone()),
        Py::List(l) => Value::Array(l.iter().map(to_value).collect()),
        Py::Dict(d) => {
            let mut m = Map::new();
            for (k, x) in &d.0 {
                m.insert(k.clone(), to_value(x));
            }
            Value::Object(m)
        }
    }
}

/// From a serde_json value (integers stay ints, other numbers floats).
pub fn from_value(v: &Value) -> Py {
    match v {
        Value::Null => Py::None,
        Value::Bool(b) => Py::Bool(*b),
        Value::Number(n) => match (n.as_i64(), n.as_u64()) {
            (Some(i), _) => Py::Int(i),
            (None, Some(u)) => Py::BigInt(u.to_string()),
            _ => Py::Float(n.as_f64().unwrap_or(f64::NAN)),
        },
        Value::String(s) => Py::Str(s.clone()),
        Value::Array(a) => Py::List(a.iter().map(from_value).collect()),
        Value::Object(o) => Py::Dict(PyDict(o.iter().map(|(k, x)| (k.clone(), from_value(x))).collect())),
    }
}

/// True for the whitespace `str.isspace()` sees (for `text.isspace()` on a reply).
pub fn is_space_str(s: &str) -> bool {
    !s.is_empty() && s.chars().all(is_space)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn floats_repr_like_python() {
        for (x, want) in [
            (1e16, "1e+16"),
            (1e15, "1000000000000000.0"),
            (1.5e-7, "1.5e-07"),
            (0.0001, "0.0001"),
            (1e-5, "1e-05"),
            (-0.0, "-0.0"),
            (123456789012345678.0, "1.2345678901234568e+17"),
            (5e-324, "5e-324"),
            (1e22, "1e+22"),
            (1.7976931348623157e308, "1.7976931348623157e+308"),
            (0.1 + 0.2, "0.30000000000000004"),
            (100.0, "100.0"),
            (1.25, "1.25"),
        ] {
            assert_eq!(float_repr(x), want);
        }
    }

    #[test]
    fn errors_like_python() {
        let e = loads("{\"a\":1,}").unwrap_err();
        assert_eq!(
            (e.msg.as_str(), e.pos),
            ("Illegal trailing comma before end of object", 6)
        );
        assert_eq!(loads("[1 2]").unwrap_err().pos, 3);
        assert_eq!(loads("\"\\u0041").unwrap_err().msg, "Unterminated string starting at");
        assert_eq!(py_str(&loads("{\"code\": 500}").unwrap()), "{'code': 500}");
    }
}
