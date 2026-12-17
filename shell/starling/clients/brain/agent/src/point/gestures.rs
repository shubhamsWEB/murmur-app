//! Port of src/starling/point/gestures.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
//! shell/starling/LICENSE).
//!
//! Dexter step rows to Starling command lines (pure, no I/O).
//!
//! A Dexter step is a few mouse rows 33 ms apart, all aimed at one cursor
//! target: (x, y) in 0..1 of the capture, left and right button levels, and a
//! scroll level. The model picks one gesture per step (move, hold, click, double
//! click, right click, scroll up, scroll down); `classify` reads it back from the
//! rows. `Lane` turns gestures into ordinary Starling lines (`move`, `click`,
//! `double`, `click X Y right`, `scroll`, `drag`), so they go through the same
//! safety gate, modes and client executor as any planner line.
//!
//! A hold is never sent as a raw button press. It is remembered and sent as one
//! `drag X1 Y1 X2 Y2` when Dexter lets go (or a `click` when it did not move), so
//! a run that stops mid-hold leaves no button down in the target app.

use super::wire::Rect;

/// smaller moves are not worth a command
pub const MOVE_MIN_PX: i64 = 3;
/// a hold released closer than this is a click
pub const DRAG_MIN_PX: i64 = 4;
/// one wheel line in Starling's scroll grammar (EventPlan.scrollPxPerLine)
pub const SCROLL_PX: i64 = 40;

#[derive(Debug, Clone, PartialEq)]
pub struct Gesture {
    /// move | hold | release | click | double | right | scroll
    pub kind: String,
    /// 0..1 of the capture
    pub x: f64,
    pub y: f64,
    /// scroll: + up, - down (wheel lines). A Python int: here an integral f64 (`int(scroll)` of a float is exactly
    /// that float's integer part, however large).
    pub ticks: f64,
}

impl Gesture {
    pub fn new(kind: &str, x: f64, y: f64) -> Gesture {
        Gesture {
            kind: kind.to_string(),
            x,
            y,
            ticks: 0.0,
        }
    }

    pub fn with_ticks(mut self, ticks: f64) -> Gesture {
        self.ticks = ticks;
        self
    }
}

/// Python's builtin `sum()` of floats (3.12+): Neumaier's compensated sum, the compensation added at the end unless
/// it is zero or not finite.
pub fn py_sum(values: impl IntoIterator<Item = f64>) -> f64 {
    let mut values = values.into_iter();
    let Some(first) = values.next() else { return 0.0 };
    let mut f = 0.0 + first; // 0 + item: int 0 plus a float (-0.0 becomes 0.0)
    let mut c = 0.0f64;
    for x in values {
        let t = f + x;
        if f.abs() >= x.abs() {
            c += (f - t) + x;
        } else {
            c += (x - t) + f;
        }
        f = t;
    }
    if c != 0.0 && c.is_finite() {
        f += c;
    }
    f
}

/// The gesture one step's rows perform, given whether left was held before (defaults: 0.5, 0.5, 1.0).
/// Err: the Python exception (`OverflowError: cannot convert float infinity to integer` for an infinite scroll,
/// `ValueError: cannot convert float NaN to integer`).
pub fn classify(
    rows: &[[f64; 5]],
    held: bool,
    button_threshold: f64,
    scroll_threshold: f64,
    scroll_gain: f64,
) -> Result<Gesture, String> {
    let Some(last) = rows.last() else {
        return Err("IndexError: list index out of range".into());
    };
    let (x, y) = (last[0], last[1]);
    let left: Vec<bool> = rows.iter().map(|r| r[2] > button_threshold).collect();
    if rows.iter().any(|r| r[3] > button_threshold) {
        return Ok(Gesture::new("right", x, y));
    }
    let scroll = py_sum(rows.iter().filter(|r| r[4].abs() >= scroll_threshold).map(|r| r[4])) * scroll_gain;
    if scroll != 0.0 {
        if scroll.is_nan() {
            return Err("ValueError: cannot convert float NaN to integer".into());
        }
        if scroll.is_infinite() {
            return Err("OverflowError: cannot convert float infinity to integer".into());
        }
        let whole = scroll.trunc();
        let ticks = if whole != 0.0 {
            whole
        } else if scroll > 0.0 {
            1.0
        } else {
            -1.0
        };
        return Ok(Gesture::new("scroll", x, y).with_ticks(ticks));
    }
    let befores = std::iter::once(held).chain(left[..left.len() - 1].iter().copied());
    let presses = befores.zip(&left).filter(|(before, now)| **now && !before).count();
    if presses >= 2 {
        return Ok(Gesture::new("double", x, y));
    }
    if left.iter().all(|l| *l) {
        return Ok(Gesture::new("hold", x, y));
    }
    if held {
        return Ok(Gesture::new("release", x, y));
    }
    if left[0] || presses > 0 {
        return Ok(Gesture::new("click", x, y));
    }
    Ok(Gesture::new("move", x, y))
}

/// `classify` with the default thresholds (0.5, 0.5) and gain (1.0).
pub fn classify_default(rows: &[[f64; 5]], held: bool) -> Result<Gesture, String> {
    classify(rows, held, 0.5, 0.5, 1.0)
}

/// Python's `max(v, 0.0)` then `min(.., 1.0)`: NaN stays NaN, -0.0 stays -0.0.
fn clamp01(v: f64) -> f64 {
    let v = if 0.0 > v { 0.0 } else { v };
    if 1.0 < v { 1.0 } else { v }
}

/// 0..1 of the capture to frame pixels (same rule as Dexter's own client).
pub fn to_px(x: f64, y: f64, capture: &Rect) -> (i64, i64) {
    let px = (capture.x as f64 + clamp01(x) * capture.w as f64).round_ties_even() as i64;
    let py = (capture.y as f64 + clamp01(y) * capture.h as f64).round_ties_even() as i64;
    (px.min(capture.x + capture.w - 1), py.min(capture.y + capture.h - 1))
}

/// `str(int(v))` for an integral `v`: its exact decimal value, however large (Rust's `{}` prints the shortest
/// round-trip digits instead).
pub fn int_text(v: f64) -> String {
    let v = v.trunc();
    if v.abs() < 9_007_199_254_740_992.0 {
        return format!("{}", v as i64);
    }
    let bits = v.abs().to_bits();
    let exp = ((bits >> 52) & 0x7ff) as i64 - 1075;
    let mant = (bits & ((1u64 << 52) - 1)) | (1u64 << 52);
    // Little-endian base-1e9 limbs of mant * 2**exp (exp > 0 here).
    let mut limbs: Vec<u64> = vec![
        mant % 1_000_000_000,
        (mant / 1_000_000_000) % 1_000_000_000,
        mant / 1_000_000_000_000_000_000,
    ];
    for _ in 0..exp {
        let mut carry = 0u64;
        for l in limbs.iter_mut() {
            let x = *l * 2 + carry;
            *l = x % 1_000_000_000;
            carry = x / 1_000_000_000;
        }
        if carry > 0 {
            limbs.push(carry);
        }
    }
    while limbs.len() > 1 && *limbs.last().unwrap() == 0 {
        limbs.pop();
    }
    let mut out = if v < 0.0 { String::from("-") } else { String::new() };
    out += &limbs.last().unwrap().to_string();
    for l in limbs.iter().rev().skip(1) {
        out += &format!("{l:09}");
    }
    out
}

/// The decimal text of Python's `-ticks * SCROLL_PX` for an integral `ticks` (exact, however large).
pub fn scroll_dy_text(ticks: f64) -> String {
    if ticks.abs() < (1u64 << 47) as f64 {
        return format!("{}", -(ticks as i64) * SCROLL_PX);
    }
    // ticks is an exact integer; multiply its decimal digits by 40 by hand.
    let digits = int_text(ticks.abs());
    let mut out: Vec<u8> = Vec::with_capacity(digits.len() + 2);
    let mut carry = 0u32;
    for d in digits.bytes().rev() {
        let v = (d - b'0') as u32 * SCROLL_PX as u32 + carry;
        out.push(b'0' + (v % 10) as u8);
        carry = v / 10;
    }
    while carry > 0 {
        out.push(b'0' + (carry % 10) as u8);
        carry /= 10;
    }
    while out.len() > 1 && *out.last().unwrap() == b'0' {
        out.pop();
    }
    out.reverse();
    let text = String::from_utf8(out).unwrap();
    if ticks > 0.0 { format!("-{text}") } else { text }
}

/// Gesture to command lines, with the hold and last-commanded-point state.
#[derive(Debug, Clone, PartialEq)]
pub struct Lane {
    pub capture: Rect,
    /// last commanded point, frame px
    pub cursor: Option<(i64, i64)>,
    pub hold_from: Option<(i64, i64)>,
    pub sent: Vec<String>,
}

impl Lane {
    pub fn new(capture: Rect) -> Lane {
        Lane {
            capture,
            cursor: None,
            hold_from: None,
            sent: Vec::new(),
        }
    }

    pub fn with_cursor(mut self, cursor: Option<(i64, i64)>) -> Lane {
        self.cursor = cursor;
        self
    }

    pub fn held(&self) -> bool {
        self.hold_from.is_some()
    }

    pub fn lines(&mut self, g: &Gesture) -> Vec<String> {
        let (x, y) = to_px(g.x, g.y, &self.capture);
        let mut out: Vec<String> = Vec::new();
        if g.kind == "hold" {
            if self.hold_from.is_none() {
                self.hold_from = Some((x, y));
            }
        } else if g.kind == "release" {
            let (sx, sy) = self.hold_from.unwrap_or((x, y));
            self.hold_from = None;
            if (sx - x).abs() + (sy - y).abs() < DRAG_MIN_PX {
                out.push(format!("click {sx} {sy}"));
            } else {
                out.push(format!("drag {sx} {sy} {x} {y}"));
            }
        } else if self.held() {
            // Any other gesture while a hold is pending: Dexter changed its
            // mind. Drop the hold (nothing was pressed) and do the gesture.
            self.hold_from = None;
        }
        match g.kind.as_str() {
            "click" => out.push(format!("click {x} {y}")),
            "double" => out.push(format!("double {x} {y}")),
            "right" => out.push(format!("click {x} {y} right")),
            "scroll" => out.push(format!("scroll {x} {y} 0 {}", scroll_dy_text(g.ticks))),
            "move" => {
                let last = self.cursor;
                if last.is_none_or(|(lx, ly)| (lx - x).abs() + (ly - y).abs() >= MOVE_MIN_PX) {
                    out.push(format!("move {x} {y}"));
                    // Only a sent move changes where the pointer really is; a
                    // dropped step must stay measured from the last one sent.
                    self.cursor = Some((x, y));
                }
            }
            _ => self.cursor = Some((x, y)),
        }
        self.sent.extend(out.iter().cloned());
        out
    }
}

/// A double click: wait for the whole step before asking again (threshold 0.5 by default).
pub fn presses_twice(rows: &[[f64; 5]], threshold: f64) -> bool {
    for column in [2, 3] {
        let down: Vec<bool> = rows.iter().map(|r| r[column] >= threshold).collect();
        let befores = std::iter::once(false).chain(down.iter().copied());
        if befores.zip(&down).filter(|(before, now)| **now && !before).count() >= 2 {
            return true;
        }
    }
    false
}
