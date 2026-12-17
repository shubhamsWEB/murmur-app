//! Shared by the audio tests: the PCM specs, hashes and float bits of the audio fixtures (recorded by
//! docs/starling-port/recorders/audio_*.py; the format is described in audio_pcm.py there).
#![allow(dead_code)]

use base64::Engine;
use serde_json::Value;

pub fn fixture(name: &str) -> Value {
    let path = format!("{}/tests/fixtures/{name}.json", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

pub fn b64(s: &str) -> Vec<u8> {
    base64::engine::general_purpose::STANDARD.decode(s).unwrap()
}

const LCG_MUL: u64 = 6364136223846793005;
const LCG_ADD: u64 = 1442695040888963407;

fn push(out: &mut Vec<u8>, v: i64) {
    out.extend_from_slice(&(v as i16).to_le_bytes());
}

/// The bytes a spec describes; `signals` is the fixture's `signals` object (or Null).
pub fn build(spec: &Value, signals: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    for s in spec.as_array().unwrap() {
        let n = |k: &str| s[k].as_u64().unwrap() as usize;
        if s.get("z").is_some() {
            out.resize(out.len() + n("z"), 0);
        } else if let Some(b) = s.get("b") {
            out.extend(b64(b.as_str().unwrap()));
        } else if let Some(r) = s.get("r") {
            out.extend(b64(r.as_str().unwrap()).repeat(n("n")));
        } else if let Some(seed) = s.get("lcg") {
            let mut st = seed.as_u64().unwrap();
            let a = s["a"].as_i64().unwrap();
            for _ in 0..n("n") {
                st = st.wrapping_mul(LCG_MUL).wrapping_add(LCG_ADD);
                push(&mut out, ((st >> 33) % (2 * a as u64 + 1)) as i64 - a);
            }
        } else if s.get("sq").is_some() {
            let (a, p) = (s["a"].as_i64().unwrap(), n("p"));
            for i in 0..n("sq") {
                push(&mut out, if i % p < p / 2 { a } else { -a });
            }
        } else if let Some(name) = s.get("ref") {
            let sig = b64(signals[name.as_str().unwrap()].as_str().unwrap());
            out.extend_from_slice(&sig[..n("n")]);
        } else {
            panic!("unknown segment {s}");
        }
    }
    out
}

pub fn fnv(b: &[u8]) -> String {
    let mut h: u64 = 0xcbf29ce484222325;
    for &x in b {
        h = (h ^ x as u64).wrapping_mul(0x100000001b3);
    }
    format!("{h:016x}")
}

pub fn bits(x: f64) -> String {
    format!("{:016x}", x.to_bits())
}

pub fn unbits(s: &Value) -> f64 {
    f64::from_bits(u64::from_str_radix(s.as_str().unwrap(), 16).unwrap())
}

/// Python's `math.log10` is the C library's: exact where the fixture was recorded (Linux, glibc); elsewhere a
/// different libm may round the last bit the other way.
pub fn same_db(got: f64, want: f64) -> bool {
    if cfg!(target_os = "linux") {
        got.to_bits() == want.to_bits()
    } else {
        got.to_bits() == want.to_bits() || (got.to_bits() as i64 - want.to_bits() as i64).abs() <= 1
    }
}
