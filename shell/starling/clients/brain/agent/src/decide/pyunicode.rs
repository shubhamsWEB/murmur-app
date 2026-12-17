//! Python's `unicodedata.normalize`, `str.casefold` and `unicodedata.category` (Python 3.13, Unicode 15.1), for the
//! port of src/starling/decide/local.py (Starling, MIT). The offline decider reads text the way Python does: NFKC, then
//! casefold, then (for one of its readings) NFD without combining marks and NFC again. Rust's std has none of these and
//! a crate would read a newer Unicode than the brain's Python, so the tables are generated from that Python
//! (`docs/starling-port/recorders/decide_unicode.py`, which also checks them against `unicodedata` on every code point)
//! and the algorithm is the one CPython's `unicodedata` runs.

use super::pyunicode_tables as t;

const S_BASE: u32 = 0xAC00;
const L_BASE: u32 = 0x1100;
const V_BASE: u32 = 0x1161;
const T_BASE: u32 = 0x11A7;
const L_COUNT: u32 = 19;
const V_COUNT: u32 = 21;
const T_COUNT: u32 = 28;
const N_COUNT: u32 = V_COUNT * T_COUNT;
const S_COUNT: u32 = L_COUNT * N_COUNT;

pub use super::pyunicode_tables::UNIDATA;

fn is_hangul(cp: u32) -> bool {
    (S_BASE..S_BASE + S_COUNT).contains(&cp)
}

/// `unicodedata.combining(c)`: the canonical combining class.
pub fn combining(c: char) -> u8 {
    ccc(c as u32)
}

fn ccc(cp: u32) -> u8 {
    let i = t::CCC.partition_point(|&(_, b, _)| b < cp);
    match t::CCC.get(i) {
        Some(&(a, _, v)) if cp >= a => v,
        _ => 0,
    }
}

fn lookup(table: &'static [(u32, &'static [u32])], cp: u32) -> Option<&'static [u32]> {
    table.binary_search_by_key(&cp, |&(k, _)| k).ok().map(|i| table[i].1)
}

fn decompose(text: &str, compat: bool) -> Vec<u32> {
    let mut out: Vec<u32> = Vec::with_capacity(text.len());
    for ch in text.chars() {
        let cp = ch as u32;
        if is_hangul(cp) {
            let s = cp - S_BASE;
            out.push(L_BASE + s / N_COUNT);
            out.push(V_BASE + (s % N_COUNT) / T_COUNT);
            if s % T_COUNT != 0 {
                out.push(T_BASE + s % T_COUNT);
            }
        } else if let Some(d) = compat
            .then(|| lookup(t::NFKD, cp))
            .flatten()
            .or_else(|| lookup(t::NFD, cp))
        {
            out.extend_from_slice(d);
        } else {
            out.push(cp);
        }
    }
    // Canonical order: each run of non-starters sorted by class, stably.
    let mut i = 0;
    while i < out.len() {
        if ccc(out[i]) == 0 {
            i += 1;
            continue;
        }
        let mut j = i;
        while j < out.len() && ccc(out[j]) != 0 {
            j += 1;
        }
        out[i..j].sort_by_key(|&cp| ccc(cp));
        i = j;
    }
    out
}

fn compose_pair(a: u32, b: u32) -> Option<u32> {
    if (L_BASE..L_BASE + L_COUNT).contains(&a) && (V_BASE..V_BASE + V_COUNT).contains(&b) {
        return Some(S_BASE + ((a - L_BASE) * V_COUNT + (b - V_BASE)) * T_COUNT);
    }
    if is_hangul(a) && (a - S_BASE) % T_COUNT == 0 && b > T_BASE && b < T_BASE + T_COUNT {
        return Some(a + (b - T_BASE));
    }
    t::COMPOSE
        .binary_search_by(|&(x, y, _)| (x, y).cmp(&(a, b)))
        .ok()
        .map(|i| t::COMPOSE[i].2)
}

fn compose(cps: Vec<u32>) -> Vec<u32> {
    let mut out: Vec<u32> = Vec::with_capacity(cps.len());
    let mut starter: Option<usize> = None;
    // Class of the last character kept after the starter; -1: none.
    let mut last: i32 = -1;
    for cp in cps {
        let c = ccc(cp) as i32;
        let unblocked = last == -1 || (last != 0 && last < c);
        if let Some(s) = starter.filter(|_| unblocked) {
            if let Some(comp) = compose_pair(out[s], cp) {
                out[s] = comp;
                continue;
            }
        }
        if c == 0 {
            starter = Some(out.len());
            last = -1;
        } else {
            last = c;
        }
        out.push(cp);
    }
    out
}

fn string(cps: &[u32]) -> String {
    cps.iter()
        .map(|&cp| char::from_u32(cp).expect("a code point from the tables"))
        .collect()
}

/// `unicodedata.normalize("NFD", text)`.
pub fn nfd(text: &str) -> String {
    // ASCII is in every normal form.
    if text.is_ascii() {
        return text.to_string();
    }
    string(&decompose(text, false))
}

/// `unicodedata.normalize("NFKD", text)`.
pub fn nfkd(text: &str) -> String {
    // ASCII is in every normal form.
    if text.is_ascii() {
        return text.to_string();
    }
    string(&decompose(text, true))
}

/// `unicodedata.normalize("NFC", text)`.
pub fn nfc(text: &str) -> String {
    // ASCII is in every normal form.
    if text.is_ascii() {
        return text.to_string();
    }
    string(&compose(decompose(text, false)))
}

/// `unicodedata.normalize("NFKC", text)`.
pub fn nfkc(text: &str) -> String {
    // ASCII is in every normal form.
    if text.is_ascii() {
        return text.to_string();
    }
    string(&compose(decompose(text, true)))
}

/// `text.casefold()`: full case folding, one code point at a time (no final-sigma context, unlike `lower()`).
pub fn casefold(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match lookup(t::CASEFOLD, ch as u32) {
            Some(f) => out.extend(
                f.iter()
                    .map(|&cp| char::from_u32(cp).expect("a code point from the tables")),
            ),
            None => out.push(ch),
        }
    }
    out
}

/// `unicodedata.category(c)`: two letters, "Cn" for an unassigned code point.
pub fn category(c: char) -> &'static str {
    let cp = c as u32;
    let i = t::CATEGORY.partition_point(|&(_, b, _)| b < cp);
    match t::CATEGORY.get(i) {
        Some(&(a, _, v)) if cp >= a => v,
        _ => "Cn",
    }
}
