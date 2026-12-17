//! Port of src/starling/providers/fake.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Scripted provider for tests and offline demos: streams canned text in small chunks with optional delays, like a
//! real model.
//!
//! `unreliable()` draws from Python's `random.Random(seed)` (the Mersenne Twister, seeded and read as CPython does), so
//! a seed cuts and shuffles a reply here exactly as it does in the Python.

use std::sync::Mutex;
use std::time::Duration;

use crate::providers::base::{
    Delta, Frame, Message, Provider, StreamChunk, StreamError, StreamTiming, TextStream, TimingCell, ToolSpec,
    text_stream,
};

pub const DEFAULT_SCRIPT: &str = "open \"Safari\"\nwait 500\ndone \"opened Safari (scripted)\"\n";

/// Keep the original demo target when it fits, otherwise use the screenshot center.
pub fn _demo_script(frame: Option<&Frame>) -> String {
    let (mut x, mut y) = (640i64, 360i64);
    if let Some(f) = frame
        && (x >= f.width || y >= f.height)
    {
        x = f.width.div_euclid(2);
        y = f.height.div_euclid(2);
    }
    format!(
        "say \"This is a dry run. I plan every click and key, and post nothing.\"\n\
         move {x} {y}\n\
         click {x} {y}\n\
         type \"hello from Starling\"\n\
         done \"dry run finished, nothing was sent to your apps\"\n"
    )
}

/// `DEMO_SCRIPT`
pub fn demo_script() -> String {
    _demo_script(None)
}

/// `SCRIPTS.get(name)`: the named built-in scripts ("demo").
pub fn scripts(name: &str) -> Option<String> {
    (name == "demo").then(demo_script)
}

// ----------------------------------------------------------------------------------------- Python's random.Random

/// `random.Random(seed)`: CPython's Mersenne Twister, its integer seeding (`init_by_array` over the seed's 32-bit
/// words), `random()` and `randrange(n)`.
pub struct PyRandom {
    mt: [u32; 624],
    index: usize,
}

impl PyRandom {
    pub fn new(seed: i128) -> PyRandom {
        let mut n = seed.unsigned_abs();
        let mut key: Vec<u32> = Vec::new();
        while n > 0 {
            key.push(n as u32);
            n >>= 32;
        }
        if key.is_empty() {
            key.push(0);
        }
        let mut r = PyRandom {
            mt: [0; 624],
            index: 624,
        };
        r.init_by_array(&key);
        r
    }

    fn init_genrand(&mut self, s: u32) {
        self.mt[0] = s;
        for i in 1..624 {
            let prev = self.mt[i - 1];
            self.mt[i] = 1812433253u32.wrapping_mul(prev ^ (prev >> 30)).wrapping_add(i as u32);
        }
        self.index = 624;
    }

    fn init_by_array(&mut self, key: &[u32]) {
        self.init_genrand(19650218);
        let (mut i, mut j) = (1usize, 0usize);
        let n = 624usize;
        let mut k = n.max(key.len());
        while k > 0 {
            let prev = self.mt[i - 1];
            self.mt[i] = (self.mt[i] ^ (prev ^ (prev >> 30)).wrapping_mul(1664525))
                .wrapping_add(key[j])
                .wrapping_add(j as u32);
            i += 1;
            j += 1;
            if i >= n {
                self.mt[0] = self.mt[n - 1];
                i = 1;
            }
            if j >= key.len() {
                j = 0;
            }
            k -= 1;
        }
        k = n - 1;
        while k > 0 {
            let prev = self.mt[i - 1];
            self.mt[i] = (self.mt[i] ^ (prev ^ (prev >> 30)).wrapping_mul(1566083941)).wrapping_sub(i as u32);
            i += 1;
            if i >= n {
                self.mt[0] = self.mt[n - 1];
                i = 1;
            }
            k -= 1;
        }
        self.mt[0] = 0x8000_0000;
    }

    fn genrand_u32(&mut self) -> u32 {
        const UPPER: u32 = 0x8000_0000;
        const LOWER: u32 = 0x7fff_ffff;
        if self.index >= 624 {
            for kk in 0..624 {
                let y = (self.mt[kk] & UPPER) | (self.mt[(kk + 1) % 624] & LOWER);
                let mag = if y & 1 == 1 { 0x9908_b0df } else { 0 };
                self.mt[kk] = self.mt[(kk + 397) % 624] ^ (y >> 1) ^ mag;
            }
            self.index = 0;
        }
        let mut y = self.mt[self.index];
        self.index += 1;
        y ^= y >> 11;
        y ^= (y << 7) & 0x9d2c_5680;
        y ^= (y << 15) & 0xefc6_0000;
        y ^= y >> 18;
        y
    }

    /// `random()`: a float in [0, 1) from 53 random bits.
    pub fn random(&mut self) -> f64 {
        let a = (self.genrand_u32() >> 5) as f64;
        let b = (self.genrand_u32() >> 6) as f64;
        (a * 67108864.0 + b) * (1.0 / 9007199254740992.0)
    }

    /// `getrandbits(k)` for k <= 32.
    fn getrandbits(&mut self, k: u32) -> u32 {
        if k == 0 {
            return 0;
        }
        self.genrand_u32() >> (32 - k)
    }

    /// `randrange(n)` for 0 < n < 2**32.
    pub fn randrange(&mut self, n: u32) -> u32 {
        let k = 32 - n.leading_zeros();
        let mut r = self.getrandbits(k);
        while r >= n {
            r = self.getrandbits(k);
        }
        r
    }
}

/// `text[a:b]` by code point.
fn slice(chars: &[char], a: usize, b: usize) -> String {
    chars[a.min(chars.len())..b.min(chars.len())].iter().collect()
}

/// Python's `list[:n]` for an int n (negative counts from the end).
fn head<T: Clone>(v: &[T], n: i64) -> Vec<T> {
    let len = v.len() as i64;
    let end = if n < 0 { (len + n).max(0) } else { n.min(len) };
    v[..end as usize].to_vec()
}

/// `text` cut into `Delta` chunks the way a bad transport hands them over: about one chunk in four delivered twice,
/// neighbours swapped, a late copy of an early chunk, and with `restart_after` the reply started over from the top
/// (attempt 1) after that many chunks, like a reconnect or a retried turn. Seeded, so a test sees the same order every
/// run.
pub fn unreliable(text: &str, chunk: usize, seed: i128, restart_after: Option<i64>) -> Vec<Delta> {
    let mut rng = PyRandom::new(seed);
    let chars: Vec<char> = text.chars().collect();
    let chunk = chunk.max(1);
    let parts: Vec<Delta> = (0..chars.len())
        .step_by(chunk)
        .map(|i| Delta::new(slice(&chars, i, i + chunk), i, 0))
        .collect();
    let mut out: Vec<Delta> = Vec::new();
    for p in &parts {
        out.push(p.clone());
        if rng.random() < 0.25 {
            out.push(p.clone());
        }
    }
    let mut i = 0;
    while i + 1 < out.len() {
        if rng.random() < 0.5 {
            out.swap(i, i + 1);
        }
        i += 3;
    }
    if parts.len() > 2 {
        let early = parts[rng.randrange((parts.len() / 2) as u32) as usize].clone();
        let at = out.len() - 1;
        out.insert(at, early);
    }
    if let Some(n) = restart_after {
        let again: Vec<Delta> = parts.iter().map(|p| Delta::new(p.text.clone(), p.offset, 1)).collect();
        out = head(&out, n);
        out.extend(again);
    }
    out
}

/// One `stream()` call as the fake saw it (`calls`).
#[derive(Clone, Debug, PartialEq)]
pub struct FakeCall {
    pub messages: Vec<Message>,
    pub images: usize,
}

pub struct FakeProvider {
    pub model: String,
    pub name: String,
    /// One reply per turn; the last one repeats.
    pub scripts: Vec<String>,
    pub chunk: usize,
    pub delay_s: f64,
    /// Simulated prefill: request -> headers and first token.
    pub first_token_s: f64,
    /// Deliver the reply through `unreliable()` (repeated, reordered and late chunks; with `restart_after`, started
    /// over too).
    pub unreliable_seed: Option<i128>,
    pub restart_after: Option<i64>,
    pub calls: Mutex<Vec<FakeCall>>,
    pub timing: TimingCell,
}

impl FakeProvider {
    /// `FakeProvider(model, script)`: `script` None plays DEFAULT_SCRIPT; chunk 7, no delays.
    pub fn new(model: &str, script: Option<Vec<String>>) -> FakeProvider {
        let model = if model.is_empty() {
            "scripted".to_string()
        } else {
            model.to_string()
        };
        let scripts = match script {
            Some(s) if !s.is_empty() => s,
            _ => vec![DEFAULT_SCRIPT.to_string()],
        };
        FakeProvider {
            name: format!("fake:{model}"),
            model,
            scripts,
            chunk: 7,
            delay_s: 0.0,
            first_token_s: 0.0,
            unreliable_seed: None,
            restart_after: None,
            calls: Mutex::new(Vec::new()),
            timing: TimingCell::new(),
        }
    }

    /// One script for every turn (`script="..."`).
    pub fn scripted(model: &str, script: &str) -> FakeProvider {
        FakeProvider::new(model, Some(vec![script.to_string()]))
    }

    pub fn with_chunk(mut self, chunk: usize) -> FakeProvider {
        self.chunk = chunk;
        self
    }

    pub fn with_delays(mut self, delay_s: f64, first_token_s: f64) -> FakeProvider {
        self.delay_s = delay_s;
        self.first_token_s = first_token_s;
        self
    }

    pub fn with_unreliable(mut self, seed: Option<i128>, restart_after: Option<i64>) -> FakeProvider {
        self.unreliable_seed = seed;
        self.restart_after = restart_after;
        self
    }

    /// A copy of `calls`.
    pub fn calls(&self) -> Vec<FakeCall> {
        self.calls.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

async fn sleep_s(s: f64) {
    if s > 0.0 && s.is_finite() {
        tokio::time::sleep(Duration::from_secs_f64(s)).await;
    }
}

impl Provider for FakeProvider {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        false
    }

    fn timing(&self) -> Option<StreamTiming> {
        Some(self.timing.get())
    }

    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        _tools: &'a [ToolSpec],
        _max_tokens: i64,
    ) -> TextStream<'a> {
        text_stream(move |co| async move {
            self.timing.reset();
            let n_calls = {
                let mut calls = self.calls.lock().unwrap_or_else(|e| e.into_inner());
                calls.push(FakeCall {
                    messages: messages.to_vec(),
                    images: images.len(),
                });
                calls.len()
            };
            let idx = (n_calls - 1).min(self.scripts.len().saturating_sub(1));
            let mut text = self.scripts.get(idx).cloned().unwrap_or_default();
            if self.model == "demo" && text == demo_script() && !images.is_empty() {
                // The size comes from the last image sent. That is the screenshot on the demo's first turn; after an
                // inspect it would be the zoom crop, so the fallback point is the crop's centre, not the screen's.
                text = _demo_script(images.last());
            }
            if self.first_token_s != 0.0 {
                sleep_s(self.first_token_s).await;
            }
            self.timing.mark_headers();
            if self.chunk == 0 {
                return Err(StreamError::Python {
                    type_name: "ValueError".into(),
                    message: "range() arg 3 must not be zero".into(),
                });
            }
            let pieces: Vec<StreamChunk> = match self.unreliable_seed {
                Some(seed) => unreliable(&text, self.chunk, seed + n_calls as i128 - 1, self.restart_after)
                    .into_iter()
                    .map(StreamChunk::Delta)
                    .collect(),
                None => {
                    let chars: Vec<char> = text.chars().collect();
                    (0..chars.len())
                        .step_by(self.chunk)
                        .map(|i| StreamChunk::Text(slice(&chars, i, i + self.chunk)))
                        .collect()
                }
            };
            for piece in pieces {
                if self.delay_s != 0.0 {
                    sleep_s(self.delay_s).await;
                }
                self.timing.mark_token();
                co.yield_(Ok(piece)).await;
            }
            self.timing.mark_done();
            Ok(())
        })
    }
}

/// Python's `float(text)`: surrounding whitespace, a sign, `inf`/`infinity`/`nan` in any case, `_` between digits,
/// decimal digits of any script. Err is the ValueError's message.
pub fn py_float(text: &str) -> Result<f64, String> {
    let fail = || {
        format!(
            "could not convert string to float: {}",
            starling_pycompat::text::repr(text)
        )
    };
    let mut ascii = String::new();
    for c in text.chars() {
        if c.is_ascii() {
            ascii.push(c);
        } else if starling_pycompat::text::is_space(c) {
            ascii.push(' ');
        } else if let Some(d) = starling_pycompat::text::digit_value(c) {
            ascii.push(char::from_digit(d, 10).unwrap_or('0'));
        } else {
            return Err(fail());
        }
    }
    let s = starling_pycompat::text::strip(&ascii).to_ascii_lowercase();
    let (sign, body) = match s.strip_prefix('-') {
        Some(b) => (-1.0, b),
        None => (1.0, s.strip_prefix('+').unwrap_or(&s)),
    };
    if body.starts_with(['+', '-']) {
        return Err(fail());
    }
    match body {
        "inf" | "infinity" => return Ok(sign * f64::INFINITY),
        "nan" => return Ok(f64::NAN),
        _ => {}
    }
    // Underscores only between digits.
    let b = body.as_bytes();
    for (i, ch) in b.iter().enumerate() {
        if *ch == b'_' && !(i > 0 && b[i - 1].is_ascii_digit() && b.get(i + 1).is_some_and(u8::is_ascii_digit)) {
            return Err(fail());
        }
    }
    let clean: String = body.chars().filter(|c| *c != '_').collect();
    let ok = !clean.is_empty()
        && clean
            .chars()
            .all(|c| c.is_ascii_digit() || matches!(c, '.' | 'e' | '+' | '-'))
        && clean.chars().any(|c| c.is_ascii_digit());
    if !ok {
        return Err(fail());
    }
    clean.parse::<f64>().map(|v| sign * v).map_err(|_| fail())
}

/// `int(text)` for text `str.isdigit()` accepted.
fn digits_int(text: &str) -> Option<i128> {
    crate::providers::pyjson::int_of_str(text)
}

/// The strerror part of an OS error ("No such file or directory").
fn strerror(e: &std::io::Error) -> String {
    let s = e.to_string();
    match s.rfind(" (os error ") {
        Some(i) => s[..i].to_string(),
        None => s,
    }
}

/// An environment variable as `os.environ.get` reads it (unset, or not Unicode: None).
fn env(name: &str) -> Option<String> {
    std::env::var(name).ok()
}

/// `fake:demo` plays the first-run dry run. Offline benchmarks can script replies without code:
/// STARLING_FAKE_SCRIPT_FILE names a text file with one reply per turn, separated by a line `---` (the last reply
/// repeats; read when the provider is created, so once per task), STARLING_FAKE_TTFT_MS simulates the model's time to
/// first token and STARLING_FAKE_CHUNK_MS the gap between streamed chunks. STARLING_FAKE_UNRELIABLE=<seed> delivers
/// each reply with repeated, reordered and late chunks (`unreliable()`). Err is the ValueError's message.
pub fn create(model: &str, _config: Option<&crate::config::Config>) -> Result<FakeProvider, String> {
    let mut raw = String::new();
    if let Some(path) = env("STARLING_FAKE_SCRIPT_FILE").filter(|p| !p.is_empty()) {
        let bytes = std::fs::read(&path)
            .map_err(|e| format!("STARLING_FAKE_SCRIPT_FILE: cannot read {path} ({})", strerror(&e)))?;
        let text =
            String::from_utf8(bytes).map_err(|_| format!("STARLING_FAKE_SCRIPT_FILE: {path} is not UTF-8 text"))?;
        // Path.read_text reads with universal newlines.
        raw = text.replace("\r\n", "\n").replace('\r', "\n");
    }
    let script = if starling_pycompat::text::strip(&raw).is_empty() {
        None
    } else {
        Some(
            raw.split("\n---\n")
                .map(|part| format!("{}\n", part.trim_matches('\n')))
                .collect::<Vec<_>>(),
        )
    };
    let ms = |name: &str| -> Result<f64, String> {
        match env(name).filter(|v| !v.is_empty()) {
            Some(v) => Ok(py_float(&v)? / 1000.0),
            None => Ok(0.0),
        }
    };
    let delay_s = ms("STARLING_FAKE_CHUNK_MS")?;
    let first_token_s = ms("STARLING_FAKE_TTFT_MS")?;
    let seed = env("STARLING_FAKE_UNRELIABLE"); // a seed: repeat and reorder chunks
    let unreliable_seed = match seed {
        Some(s) if !s.is_empty() => {
            let t = starling_pycompat::text::strip(&s);
            if !t.is_empty() && t.chars().all(|c| starling_pycompat::text::digit_value(c).is_some()) {
                digits_int(&s)
            } else {
                None
            }
        }
        _ => None,
    };
    let mut p = FakeProvider::new(model, scripts(model).map(|s| vec![s]).or(script));
    p.delay_s = delay_s;
    p.first_token_s = first_token_s;
    p.unreliable_seed = unreliable_seed;
    Ok(p)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn python_random_sequence() {
        // random.Random(0).random(), .random(), randrange(10) in CPython.
        let mut r = PyRandom::new(0);
        assert_eq!(r.random(), 0.8444218515250481);
        assert_eq!(r.random(), 0.7579544029403025);
        let mut r = PyRandom::new(42);
        assert_eq!(r.random(), 0.6394267984578837);
    }

    #[test]
    fn floats_like_python() {
        assert_eq!(py_float(" 2 "), Ok(2.0));
        assert_eq!(py_float("1e3"), Ok(1000.0));
        assert_eq!(py_float("1_000"), Ok(1000.0));
        assert!(py_float("abc").is_err());
        assert!(py_float("1__0").is_err());
    }
}
