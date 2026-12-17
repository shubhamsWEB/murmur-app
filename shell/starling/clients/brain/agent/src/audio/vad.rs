//! Port of src/starling/audio/vad.py (Starling @ e369e3e, MIT).
//!
//! Energy VAD with adaptive noise floor and hangover.
//!
//! The utterance ends after `hangover_ms` of silence. A steady sound below the speech level (a fan or a hum close to
//! the mic) is not silence to an energy gate, so on its own it would keep the utterance open until it stops or
//! `max_utterance_s`. Noise escape: once the sound after the speech has stayed at least `noise_escape_db` under its
//! loudest part and within `noise_steady_db` of one level for `noise_escape_ms`, the utterance ends anyway. Speech
//! rises and falls by more than that from syllable to syllable, so it is never taken for that noise.
//!
//! PCM is 16-bit little-endian mono (Python's `array("h")` reads the host's order; every host Murmur runs on is
//! little-endian). Python's ints are `i64` here.

/// Python's `max(a, b)`: `b` only when `b > a`.
fn py_max(a: f64, b: f64) -> f64 {
    if b > a { b } else { a }
}

/// Python's `min(a, b)`: `b` only when `b < a`.
fn py_min(a: f64, b: f64) -> f64 {
    if b < a { b } else { a }
}

fn bit_len(x: u128) -> i32 {
    128 - x.leading_zeros() as i32
}

/// Python's `a / b` for ints (`b > 0`): the quotient correctly rounded to a float, also past 2**53 where converting
/// each side to `f64` first would round twice.
pub fn int_true_div(a: u128, b: u128) -> f64 {
    const LIMIT: u128 = 1 << 53;
    if a < LIMIT && b < LIMIT {
        return a as f64 / b as f64;
    }
    if a == 0 {
        return 0.0;
    }
    // Scale so the integer quotient has 55 to 57 bits, then round to 53 (half to even, remainder as sticky bit).
    let k = 56 + bit_len(b) - bit_len(a);
    let (num, den) = if k >= 0 { (a << k, b) } else { (a, b << -k) };
    let q = num / den;
    let sticky = num % den != 0;
    let d = bit_len(q) - 53;
    let (m, e) = if d > 0 {
        let m = q >> d;
        let rest = q & ((1u128 << d) - 1);
        let half = 1u128 << (d - 1);
        let up = rest > half || (rest == half && (sticky || m & 1 == 1));
        (m + up as u128, d - k)
    } else {
        (q, -k)
    };
    m as f64 * 2f64.powi(e)
}

/// `rms_dbfs(pcm)`: the level of 16-bit PCM in dBFS; -120.0 for no samples or digital silence. A trailing odd byte
/// is ignored.
pub fn rms_dbfs(pcm: &[u8]) -> f64 {
    let n = pcm.len() / 2;
    if n == 0 {
        return -120.0;
    }
    let mut sum: u128 = 0;
    for s in pcm[..n * 2].chunks_exact(2) {
        let x = i16::from_le_bytes([s[0], s[1]]) as i64;
        sum += (x * x) as u128;
    }
    let acc = int_true_div(sum, n as u128);
    if acc <= 0.0 {
        return -120.0;
    }
    20.0 * (acc.sqrt() / 32768.0).log10()
}

/// `VADEvent`: `kind` is "start", "speech" (the whole utterance so far) or "end" (the final utterance); `t` is
/// seconds since the stream started.
#[derive(Debug, Clone, PartialEq)]
pub struct VADEvent {
    pub kind: String,
    pub pcm: Vec<u8>,
    pub t: f64,
}

impl VADEvent {
    pub fn new(kind: &str, pcm: Vec<u8>, t: f64) -> VADEvent {
        VADEvent {
            kind: kind.to_string(),
            pcm,
            t,
        }
    }
}

/// `EnergyVAD`. Every field is public as in the Python dataclass (its `_x` state fields are `x` here); build one with
/// `EnergyVAD { rate: 24000, ..EnergyVAD::default() }` or `EnergyVAD::new(rate)`.
#[derive(Debug, Clone, PartialEq)]
pub struct EnergyVAD {
    pub rate: i64,
    /// Above the noise floor.
    pub margin_db: f64,
    /// Absolute floor for speech.
    pub min_db: f64,
    /// Speech needed to open.
    pub start_ms: i64,
    /// Silence needed to close.
    pub hangover_ms: i64,
    /// Steady noise this long after speech closes too (0: off).
    pub noise_escape_ms: i64,
    /// At least this far below the loudest speech ...
    pub noise_escape_db: f64,
    /// ... and within this range of levels the whole time.
    pub noise_steady_db: f64,
    pub max_utterance_s: f64,
    pub noise_db: f64,
    pub voiced_samples: i64,
    pub silent_samples: i64,
    /// How long the sound has been steady and quiet.
    pub steady_samples: i64,
    /// The range of levels in that run.
    pub steady_lo: f64,
    pub steady_hi: f64,
    /// Loudest chunk of this utterance.
    pub peak_db: f64,
    pub active: bool,
    pub buf: Vec<u8>,
    pub pre: Vec<Vec<u8>>,
    pub total_samples: i64,
}

impl Default for EnergyVAD {
    fn default() -> Self {
        EnergyVAD {
            rate: 16000,
            margin_db: 12.0,
            min_db: -45.0,
            start_ms: 90,
            hangover_ms: 500,
            noise_escape_ms: 750,
            noise_escape_db: 10.0,
            noise_steady_db: 6.0,
            max_utterance_s: 20.0,
            noise_db: -60.0,
            voiced_samples: 0,
            silent_samples: 0,
            steady_samples: 0,
            steady_lo: 0.0,
            steady_hi: 0.0,
            peak_db: -120.0,
            active: false,
            buf: Vec::new(),
            pre: Vec::new(),
            total_samples: 0,
        }
    }
}

impl EnergyVAD {
    pub fn new(rate: i64) -> EnergyVAD {
        EnergyVAD {
            rate,
            ..EnergyVAD::default()
        }
    }

    /// `_t`: seconds since the stream started.
    pub fn t(&self) -> f64 {
        self.total_samples as f64 / self.rate as f64
    }

    /// `feed(pcm)`: every sample is processed; a "speech" event carries the utterance so far.
    pub fn feed(&mut self, pcm: &[u8]) -> Vec<VADEvent> {
        self.feed_speech(pcm, true)
    }

    /// `feed(pcm, emit_speech=...)`: callers can skip the growing speech snapshot between partials.
    pub fn feed_speech(&mut self, pcm: &[u8], emit_speech: bool) -> Vec<VADEvent> {
        // Count PCM16 samples so fractional milliseconds survive across chunks.
        if pcm.is_empty() {
            return Vec::new();
        }
        let samples = (pcm.len() / 2) as i64;
        self.total_samples += samples;
        let db = rms_dbfs(pcm);
        let voiced = db > py_max(self.min_db, self.noise_db + self.margin_db);
        if !voiced && !self.active {
            self.noise_db = 0.95 * self.noise_db + 0.05 * db;
        }
        let mut out = Vec::new();
        if !self.active {
            self.pre.push(pcm.to_vec());
            if self.pre.len() > 10 {
                let extra = self.pre.len() - 10;
                self.pre.drain(..extra);
            }
            self.voiced_samples = if voiced { self.voiced_samples + samples } else { 0 };
            self.peak_db = if voiced { py_max(self.peak_db, db) } else { -120.0 };
            if self.voiced_samples * 1000 >= self.start_ms * self.rate {
                self.active = true;
                self.silent_samples = 0;
                self.steady_samples = 0;
                self.buf = self.pre.concat();
                out.push(VADEvent::new("start", Vec::new(), self.t()));
            }
            return out;
        }
        self.buf.extend_from_slice(pcm);
        if voiced {
            self.peak_db = py_max(self.peak_db, db);
        }
        self.silent_samples = if voiced { 0 } else { self.silent_samples + samples };
        self.steady(db, voiced, samples);
        if emit_speech {
            out.push(VADEvent::new("speech", self.buf.clone(), self.t()));
        }
        let escaped = self.noise_escape_ms > 0 && self.steady_samples * 1000 >= self.noise_escape_ms * self.rate;
        if escaped {
            // That steady sound is the room now: the next request has to rise above it, and the noise alone opens
            // nothing.
            self.noise_db = py_max(self.noise_db, self.steady_hi);
        }
        if self.silent_samples * 1000 >= self.hangover_ms * self.rate
            || escaped
            || self.buf.len() as f64 / 2.0 / self.rate as f64 >= self.max_utterance_s
        {
            out.push(VADEvent::new("end", self.buf.clone(), self.t()));
            self.active = false;
            self.voiced_samples = 0;
            self.peak_db = -120.0;
            self.buf = Vec::new();
            self.pre = Vec::new();
        }
        out
    }

    /// `utterance()`: the open utterance so far (pre-roll included), or empty between utterances.
    pub fn utterance(&self) -> Vec<u8> {
        if self.active { self.buf.clone() } else { Vec::new() }
    }

    /// `_steady`: track the run of quiet, steady sound (see the module doc). Silence neither extends nor breaks it:
    /// the hangover handles silence.
    fn steady(&mut self, db: f64, voiced: bool, samples: i64) {
        if !voiced {
            return;
        }
        if db > self.peak_db - self.noise_escape_db {
            self.steady_samples = 0; // speech-loud: not noise
            return;
        }
        let (lo, hi) = (py_min(self.steady_lo, db), py_max(self.steady_hi, db));
        if self.steady_samples != 0 && hi - lo <= self.noise_steady_db {
            self.steady_lo = lo;
            self.steady_hi = hi;
            self.steady_samples += samples;
        } else {
            // The first quiet chunk, or the level moved: a new run starts here.
            self.steady_lo = db;
            self.steady_hi = db;
            self.steady_samples = samples;
        }
    }

    /// `flush()`: end an open utterance (the stream ended).
    pub fn flush(&mut self) -> Vec<VADEvent> {
        if self.active && !self.buf.is_empty() {
            self.active = false;
            let pcm = std::mem::take(&mut self.buf);
            return vec![VADEvent::new("end", pcm, self.t())];
        }
        Vec::new()
    }
}
