//! Port of src/starling/privacy.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Frame privacy guard for tests and benchmarks against one target app.
//!
//! In Private mode (`--target-app NAME --capture app`), the client must send only that app's windows at their
//! screen positions, everything else black. `lit_outside` measures how much of a
//! frame is lit outside a box around the app, so a run can refuse to continue
//! when capture is not limited to the target. This is a heuristic check on one
//! observed frame (a padded box, 2% tolerance), not proof that every frame is
//! isolated; the enforcement is the client's per-frame window mask.
//!
//! The Python opens the JPEG with Pillow (libjpeg-turbo) and converts it to gray. Here [`decode_gray`] decodes as
//! libjpeg-turbo does ([`crate::capture::jpeg`]) and converts with Pillow's formula; the `*_gray` functions take an
//! already decoded frame.

use std::collections::HashMap;

use serde_json::Value;

use crate::capture::gate::{Image, Mode};
use crate::clock::{monotonic, round_to};

/// Gray level above which a pixel counts as content.
pub const LIT: u8 = 24;
pub const MAX_LIT_OUTSIDE: f64 = 0.02;

/// `Image.open(BytesIO(jpeg)).convert("L")`: decoded as libjpeg-turbo decodes it ([`crate::capture::jpeg`]), or,
/// for a JPEG that decoder does not take (progressive, CMYK), by the `zune-jpeg` crate.
pub fn decode_gray(jpeg: &[u8]) -> Result<Image, String> {
    if let Ok(d) = crate::capture::jpeg::decode(jpeg) {
        let mode = if d.bands == 1 { Mode::L } else { Mode::Rgb };
        return Ok(Image::from_raw(mode, d.width as u32, d.height as u32, d.data)?.convert(Mode::L));
    }
    use zune_jpeg::zune_core::colorspace::ColorSpace;
    use zune_jpeg::zune_core::options::DecoderOptions;
    let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::RGB);
    let mut decoder = zune_jpeg::JpegDecoder::new_with_options(jpeg, options);
    let pixels = decoder
        .decode()
        .map_err(|e| format!("cannot identify image file: {e:?}"))?;
    let (w, h) = decoder.dimensions().ok_or("cannot identify image file")?;
    // A grayscale JPEG decodes to one band (Pillow opens it as "L"), a color one to RGB.
    let mode = match pixels.len() / (w * h).max(1) {
        1 => Mode::L,
        4 => Mode::Rgba,
        _ => Mode::Rgb,
    };
    Ok(Image::from_raw(mode, w as u32, h as u32, pixels)?.convert(Mode::L))
}

/// ImageDraw's rectangle: Pillow refuses a rectangle drawn backwards.
fn check_rect(x0: i64, y0: i64, x1: i64, y1: i64) -> Result<(), String> {
    if x1 < x0 {
        return Err("x1 must be greater than or equal to x0".into());
    }
    if y1 < y0 {
        return Err("y1 must be greater than or equal to y0".into());
    }
    Ok(())
}

fn lit(v: u8) -> bool {
    v > LIT
}

/// Share of lit pixels outside `bx` (x0, y0, x1, y1) in frame pixels.
pub fn lit_outside(jpeg: &[u8], bx: (i64, i64, i64, i64)) -> Result<f64, String> {
    lit_outside_gray(&decode_gray(jpeg)?, bx)
}

/// [`lit_outside`] of a gray (`L`) frame.
pub fn lit_outside_gray(g: &Image, bx: (i64, i64, i64, i64)) -> Result<f64, String> {
    let (x0, y0, x1, y1) = bx;
    check_rect(x0, y0, x1, y1)?;
    let (w, h) = (g.width as i64, g.height as i64);
    let mut hits: u64 = 0;
    for y in 0..h {
        for x in 0..w {
            let inside = x0 <= x && x <= x1 && y0 <= y && y <= y1;
            if !inside && lit(g.data[(y * w + x) as usize]) {
                hits += 1;
            }
        }
    }
    // The mask rectangle is inclusive (x0..x1, y0..y1), clipped to the image.
    let inside = (x1.min(w - 1) - x0.max(0) + 1).max(0) * (y1.min(h - 1) - y0.max(0) + 1).max(0);
    Ok(hits as f64 / (w * h - inside).max(1) as f64)
}

/// Box around element rects (x, y, w, h) plus margins for window chrome (60 and 80 in the Python's defaults).
pub fn box_around(points: &[(i64, i64, i64, i64)], margin_x: i64, margin_y: i64) -> (i64, i64, i64, i64) {
    (
        points.iter().map(|p| p.0).min().unwrap_or(0) - margin_x,
        points.iter().map(|p| p.1).min().unwrap_or(0) - margin_y,
        points.iter().map(|p| p.0 + p.2).max().unwrap_or(0) + margin_x,
        points.iter().map(|p| p.1 + p.3).max().unwrap_or(0) + margin_y,
    )
}

pub const DEFAULT_PAD: i64 = 6;

/// Share of lit pixels outside the union of window rects [x, y, w, h]
/// (each grown by `pad` px for JPEG bleed at the mask edge).
pub fn lit_outside_rects(jpeg: &[u8], rects: &[[i64; 4]], pad: i64) -> Result<f64, String> {
    lit_outside_rects_gray(&decode_gray(jpeg)?, rects, pad)
}

/// `_lit_outside_rects` of a gray frame.
pub fn lit_outside_rects_gray(g: &Image, rects: &[[i64; 4]], pad: i64) -> Result<f64, String> {
    let (w, h) = (g.width as i64, g.height as i64);
    let mut keep = vec![true; (w * h).max(0) as usize];
    for &[x, y, rw, rh] in rects {
        let (x0, y0, x1, y1) = (x - pad, y - pad, x + rw + pad, y + rh + pad);
        check_rect(x0, y0, x1, y1)?;
        for yy in y0.max(0)..=y1.min(h - 1) {
            for xx in x0.max(0)..=x1.min(w - 1) {
                keep[(yy * w + xx) as usize] = false;
            }
        }
    }
    let outside = keep.iter().filter(|k| **k).count();
    let hits = keep.iter().zip(&g.data).filter(|(k, v)| **k && lit(**v)).count();
    Ok(hits as f64 / outside.max(1) as f64)
}

/// `_rects`: the [x, y, w, h] rows of positive size, as ints (floats truncated).
pub fn rects_of(rects: &[Value]) -> Vec<[i64; 4]> {
    let num = |v: &Value| -> Option<f64> {
        match v {
            Value::Bool(b) => Some(*b as i64 as f64),
            Value::Number(n) => n.as_f64(),
            _ => None,
        }
    };
    rects
        .iter()
        .filter_map(|r| {
            let a = r.as_array().filter(|a| a.len() == 4)?;
            let v: Vec<f64> = a.iter().map(num).collect::<Option<_>>()?;
            (v[2] > 0.0 && v[3] > 0.0).then(|| [v[0] as i64, v[1] as i64, v[2] as i64, v[3] as i64])
        })
        .collect()
}

/// Python's `format(x, "g")`: six significant digits, trailing zeros dropped.
pub fn format_g(x: f64) -> String {
    if x.is_nan() {
        return "nan".into();
    }
    if x.is_infinite() {
        return if x > 0.0 { "inf".into() } else { "-inf".into() };
    }
    if x == 0.0 {
        return if x.is_sign_negative() { "-0".into() } else { "0".into() };
    }
    let sci = format!("{x:.5e}");
    let (m, e) = sci.split_once('e').unwrap_or((&sci, "0"));
    let exp: i32 = e.parse().unwrap_or(0);
    if (-4..6).contains(&exp) {
        let s = format!("{x:.prec$}", prec = (5 - exp).max(0) as usize);
        if s.contains('.') {
            s.trim_end_matches('0').trim_end_matches('.').to_string()
        } else {
            s
        }
    } else {
        let m = if m.contains('.') {
            m.trim_end_matches('0').trim_end_matches('.')
        } else {
            m
        };
        let (sign, e) = if exp < 0 { ('-', -exp) } else { ('+', exp) };
        format!("{m}e{sign}{e:02}")
    }
}

/// Per-frame check installed on a Session: a frame passes only when it
/// shows nothing lit outside the target's window rects, which the client's
/// AX answer gives in the pixels of one frame size. The capture crop can
/// change size (a region switch), so rects are kept per frame size; a frame
/// of a size not learned yet is held back (dropped, `unknown` set so the
/// session can ask AX again); held frames for more than `max_held_s` in a
/// row trip the guard (also checked by `held_too_long`, since held frames
/// may stop arriving). A frame that fails the check against known
/// rects trips the guard: it and every later frame are refused, and the
/// owner (the bench) stops the whole run. Fails closed: no rects means
/// nothing passes.
#[derive(Debug, Clone)]
pub struct FrameGuard {
    pub by_size: HashMap<(i64, i64), Vec<[i64; 4]>>,
    pub unknown: Option<(i64, i64)>,
    /// Rects valid for every size (tests).
    pub any_size: Vec<[i64; 4]>,
    pub limit: f64,
    pub passed: i64,
    /// Failed the check against known rects (trips the guard).
    pub blocked: i64,
    /// Unknown frame size, waiting for rects.
    pub held: i64,
    /// Start of the current run of held frames ([`monotonic`] seconds).
    pub held_since: Option<f64>,
    /// Held longer than this in a row trips the guard.
    pub max_held_s: f64,
    pub tripped: Option<String>,
    pub worst: f64,
    /// (w, h, lit outside, passed), first 64 frames.
    pub log: Vec<(i64, i64, f64, bool)>,
}

impl FrameGuard {
    /// `FrameGuard(rects, size, limit)` (the Python's default limit is 0.005).
    pub fn new(rects: Option<&[Value]>, size: Option<(i64, i64)>, limit: f64) -> FrameGuard {
        let mut g = FrameGuard {
            by_size: HashMap::new(),
            unknown: None,
            any_size: if size.is_none() {
                rects_of(rects.unwrap_or(&[]))
            } else {
                vec![]
            },
            limit,
            passed: 0,
            blocked: 0,
            held: 0,
            held_since: None,
            max_held_s: 2.0,
            tripped: None,
            worst: 0.0,
            log: vec![],
        };
        if let Some(size) = size {
            g.learn(size, rects.unwrap_or(&[]));
        }
        g
    }

    /// Trip if the current run of held frames is older than the limit,
    /// even when no new frame has arrived to notice it.
    pub fn held_too_long(&mut self) -> bool {
        if self.tripped.is_none()
            && let Some(since) = self.held_since
            && monotonic() - since > self.max_held_s
        {
            self.tripped = Some(format!(
                "frames held (unknown size) for over {} s",
                format_g(self.max_held_s)
            ));
        }
        self.tripped.is_some()
    }

    pub fn learn(&mut self, size: (i64, i64), rects: &[Value]) {
        let r = rects_of(rects);
        if !r.is_empty() {
            self.by_size.insert(size, r);
            if self.unknown == Some(size) {
                self.unknown = None;
            }
        }
    }

    /// `guard(jpeg)`: does this frame pass?
    pub fn call(&mut self, jpeg: &[u8]) -> Result<bool, String> {
        if self.tripped.is_some() {
            self.blocked += 1;
            return Ok(false);
        }
        let g = decode_gray(jpeg)?;
        self.check_gray(&g)
    }

    /// `guard(jpeg)` for a frame already decoded to gray.
    pub fn check_gray(&mut self, g: &Image) -> Result<bool, String> {
        if self.tripped.is_some() {
            self.blocked += 1;
            return Ok(false);
        }
        let size = (g.width as i64, g.height as i64);
        let rects = match self.by_size.get(&size).filter(|r| !r.is_empty()) {
            Some(r) => r.clone(),
            None => self.any_size.clone(),
        };
        let frac = if rects.is_empty() {
            1.0
        } else {
            lit_outside_rects_gray(g, &rects, DEFAULT_PAD)?
        };
        let ok = !rects.is_empty() && frac <= self.limit;
        if self.log.len() < 64 {
            self.log.push((size.0, size.1, round_to(frac, 4), ok));
        }
        let now = monotonic();
        if rects.is_empty() {
            self.unknown = Some(size);
            self.held += 1;
            match self.held_since {
                None => self.held_since = Some(now),
                Some(since) if now - since > self.max_held_s => {
                    self.tripped = Some(format!(
                        "frames held (unknown size {}x{}) for over {} s",
                        size.0,
                        size.1,
                        format_g(self.max_held_s)
                    ));
                }
                Some(_) => {}
            }
            return Ok(false);
        }
        self.held_since = None;
        self.worst = self.worst.max(frac);
        if ok {
            self.passed += 1;
        } else {
            self.blocked += 1;
            self.tripped = Some(format!(
                "{}x{} frame {:.2}% lit outside the target's windows",
                size.0,
                size.1,
                frac * 100.0
            ));
        }
        Ok(ok)
    }
}

/// Err (Python's RuntimeError) when the frame shows content outside the target app.
pub fn check(jpeg: &[u8], bx: (i64, i64, i64, i64), limit: f64) -> Result<(), String> {
    check_gray(&decode_gray(jpeg)?, bx, limit)
}

/// [`check`] of a gray frame.
pub fn check_gray(g: &Image, bx: (i64, i64, i64, i64), limit: f64) -> Result<(), String> {
    let frac = lit_outside_gray(g, bx)?;
    if frac > limit {
        return Err(format!(
            "frame shows content outside the target app ({:.1}% lit); refusing to continue",
            frac * 100.0
        ));
    }
    Ok(())
}
