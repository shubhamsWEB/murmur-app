//! Port of src/starling/capture/gate.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Pure image helpers: downscale, JPEG encode and change gating.
//!
//! The Python works on Pillow images. [`Image`] is the part of Pillow these helpers use, with Pillow's own
//! arithmetic: the RGB to gray conversion (`L = (299 R + 587 G + 114 B) / 1000` in Pillow's fixed point) and the
//! BILINEAR resize (Pillow's two-pass convolution with an antialiasing support, 22-bit fixed point coefficients,
//! premultiplied alpha for RGBA, the pass order of Pillow 13), so sizes, thumbnails and change scores are the
//! Python's to the pixel
//! (tests/capture_gate.rs holds them to fixtures recorded from Pillow). `encode_jpeg` writes a baseline JPEG at the
//! same quality and 4:2:0 subsampling with the `jpeg-encoder` crate; its bytes are not libjpeg's.

pub const THUMB: (u32, u32) = (96, 60);

/// Pillow's image modes these helpers use.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    /// 8-bit gray.
    L,
    Rgb,
    Rgba,
}

impl Mode {
    pub fn bands(self) -> usize {
        match self {
            Mode::L => 1,
            Mode::Rgb => 3,
            Mode::Rgba => 4,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Mode::L => "L",
            Mode::Rgb => "RGB",
            Mode::Rgba => "RGBA",
        }
    }
}

/// An 8-bit image: `data` holds `width * height * bands` bytes, row by row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Image {
    pub mode: Mode,
    pub width: u32,
    pub height: u32,
    pub data: Vec<u8>,
}

/// `L24`: Pillow's gray level of an RGB pixel.
fn l24(r: u8, g: u8, b: u8) -> u8 {
    ((r as u32 * 19595 + g as u32 * 38470 + b as u32 * 7471 + 0x8000) >> 16) as u8
}

impl Image {
    /// `Image.new(mode, (w, h), color)`: `color` is one value per band.
    pub fn new(mode: Mode, width: u32, height: u32, color: &[u8]) -> Image {
        let px: Vec<u8> = (0..mode.bands()).map(|i| color.get(i).copied().unwrap_or(0)).collect();
        let data = px.repeat(width as usize * height as usize);
        Image {
            mode,
            width,
            height,
            data,
        }
    }

    /// An image over `data` (`width * height * bands` bytes), or Err when the length is wrong.
    pub fn from_raw(mode: Mode, width: u32, height: u32, data: Vec<u8>) -> Result<Image, String> {
        let want = width as usize * height as usize * mode.bands();
        if data.len() != want {
            return Err(format!(
                "{} image of {width}x{height} needs {want} bytes, got {}",
                mode.name(),
                data.len()
            ));
        }
        Ok(Image {
            mode,
            width,
            height,
            data,
        })
    }

    pub fn size(&self) -> (u32, u32) {
        (self.width, self.height)
    }

    /// The pixel at (x, y), one value per band.
    pub fn pixel(&self, x: u32, y: u32) -> &[u8] {
        let b = self.mode.bands();
        let i = (y as usize * self.width as usize + x as usize) * b;
        &self.data[i..i + b]
    }

    /// `img.convert(mode)`.
    pub fn convert(&self, mode: Mode) -> Image {
        if mode == self.mode {
            return self.clone();
        }
        let src = self.mode.bands();
        let mut data = Vec::with_capacity(self.width as usize * self.height as usize * mode.bands());
        for p in self.data.chunks_exact(src) {
            match (self.mode, mode) {
                (Mode::L, Mode::Rgb) => data.extend_from_slice(&[p[0], p[0], p[0]]),
                (Mode::L, Mode::Rgba) => data.extend_from_slice(&[p[0], p[0], p[0], 255]),
                (Mode::Rgb | Mode::Rgba, Mode::L) => data.push(l24(p[0], p[1], p[2])),
                (Mode::Rgb, Mode::Rgba) => data.extend_from_slice(&[p[0], p[1], p[2], 255]),
                (Mode::Rgba, Mode::Rgb) => data.extend_from_slice(&p[..3]),
                _ => data.extend_from_slice(p),
            }
        }
        Image {
            mode,
            width: self.width,
            height: self.height,
            data,
        }
    }

    /// `img.resize(size, Image.Resampling.BILINEAR)`.
    pub fn resize_bilinear(&self, width: u32, height: u32) -> Image {
        if (width, height) == self.size() {
            return self.clone();
        }
        if self.mode == Mode::Rgba {
            // Pillow resizes RGBA premultiplied (RGBa) and converts back.
            let pre = Image {
                data: self.data.chunks_exact(4).flat_map(premultiply).collect(),
                ..self.clone()
            };
            let mut out = pre.resample(width, height);
            out.data = out.data.chunks_exact(4).flat_map(unpremultiply).collect();
            return out;
        }
        self.resample(width, height)
    }

    /// ImagingResample with the bilinear filter (Pillow 13's ImagingResampleInner): a horizontal pass and a
    /// vertical one, each only when needed, vertical first when the height shrinks by more than twice what the
    /// width does.
    fn resample(&self, width: u32, height: u32) -> Image {
        let bands = self.mode.bands();
        let (in_w, in_h) = (self.width as usize, self.height as usize);
        let (out_w, out_h) = (width as usize, height as usize);
        if out_w == 0 || out_h == 0 || in_w == 0 || in_h == 0 {
            return Image::new(self.mode, width, height, &[0, 0, 0, 0]);
        }
        let need_h = out_w != in_w;
        let need_v = out_h != in_h;
        let (dw, dh) = (in_w as i64 - out_w as i64, in_h as i64 - out_h as i64);
        let horizontal_first = !(dh > 0 && dh > dw * 2);
        let horiz = Coeffs::new(in_w, 0.0, in_w as f32, out_w);
        let mut vert = Coeffs::new(in_h, 0.0, in_h as f32, out_h);
        let mut img = (self.data.clone(), in_w, in_h);
        if horizontal_first {
            if need_h {
                // Only the source rows the vertical pass reads.
                let first = vert.bounds[0].0;
                let last = vert.bounds[out_h - 1].0 + vert.bounds[out_h - 1].1;
                for b in vert.bounds.iter_mut() {
                    b.0 -= first;
                }
                img = horizontal_pass(&img.0, img.1, first, last - first, bands, &horiz);
            }
            if need_v {
                img = vertical_pass(&img.0, img.1, bands, &vert);
            }
        } else {
            if need_v {
                img = vertical_pass(&img.0, img.1, bands, &vert);
            }
            if need_h {
                img = horizontal_pass(&img.0, img.1, 0, img.2, bands, &horiz);
            }
        }
        Image {
            mode: self.mode,
            width: img.1 as u32,
            height: img.2 as u32,
            data: img.0,
        }
    }
}

/// ResampleHorizontal_8bpc over `rows` rows starting at `offset`: (data, width, height).
fn horizontal_pass(
    src: &[u8],
    src_w: usize,
    offset: usize,
    rows: usize,
    bands: usize,
    c: &Coeffs,
) -> (Vec<u8>, usize, usize) {
    let out_w = c.bounds.len();
    let mut out = vec![0u8; out_w * rows * bands];
    for y in 0..rows {
        let row = &src[(y + offset) * src_w * bands..];
        for x in 0..out_w {
            let (xmin, n) = c.bounds[x];
            let k = &c.k[x * c.ksize..];
            for b in 0..bands {
                let mut ss: i32 = 1 << (PRECISION_BITS - 1);
                for i in 0..n {
                    ss = ss.wrapping_add(row[(xmin + i) * bands + b] as i32 * k[i]);
                }
                out[(y * out_w + x) * bands + b] = clip8(ss);
            }
        }
    }
    (out, out_w, rows)
}

/// ResampleVertical_8bpc: (data, width, height).
fn vertical_pass(src: &[u8], w: usize, bands: usize, c: &Coeffs) -> (Vec<u8>, usize, usize) {
    let out_h = c.bounds.len();
    let mut out = vec![0u8; w * out_h * bands];
    for y in 0..out_h {
        let (ymin, n) = c.bounds[y];
        let k = &c.k[y * c.ksize..];
        for x in 0..w {
            for b in 0..bands {
                let mut ss: i32 = 1 << (PRECISION_BITS - 1);
                for i in 0..n {
                    ss = ss.wrapping_add(src[((ymin + i) * w + x) * bands + b] as i32 * k[i]);
                }
                out[(y * w + x) * bands + b] = clip8(ss);
            }
        }
    }
    (out, w, out_h)
}

/// `MULDIV255`: Pillow's rounded a * b / 255.
fn muldiv255(a: u32, b: u32) -> u8 {
    let t = a * b + 128;
    (((t >> 8) + t) >> 8) as u8
}

fn premultiply(p: &[u8]) -> [u8; 4] {
    let a = p[3] as u32;
    [
        muldiv255(p[0] as u32, a),
        muldiv255(p[1] as u32, a),
        muldiv255(p[2] as u32, a),
        p[3],
    ]
}

fn unpremultiply(p: &[u8]) -> [u8; 4] {
    let a = p[3] as u32;
    if a == 0 || a == 255 {
        return [p[0], p[1], p[2], p[3]];
    }
    let c = |v: u8| ((255 * v as u32) / a).min(255) as u8;
    [c(p[0]), c(p[1]), c(p[2]), p[3]]
}

/// 8-bit coefficients: 32 bits minus 8 for the pixel and 2 for overflow.
const PRECISION_BITS: u32 = 32 - 8 - 2;

fn clip8(v: i32) -> u8 {
    (v >> PRECISION_BITS).clamp(0, 255) as u8
}

fn bilinear(x: f64) -> f64 {
    let x = x.abs();
    if x < 1.0 { 1.0 - x } else { 0.0 }
}

/// `precompute_coeffs` + `normalize_coeffs_8bpc` for the bilinear filter (support 1).
struct Coeffs {
    ksize: usize,
    /// (first source pixel, count) per output pixel.
    bounds: Vec<(usize, usize)>,
    k: Vec<i32>,
}

impl Coeffs {
    fn new(in_size: usize, in0: f32, in1: f32, out_size: usize) -> Coeffs {
        if out_size == 0 {
            return Coeffs {
                ksize: 0,
                bounds: vec![],
                k: vec![],
            };
        }
        let scale = (in1 - in0) as f64 / out_size as f64;
        let filterscale = scale.max(1.0);
        let support = filterscale; // bilinear support 1.0
        let ksize = support.ceil() as usize * 2 + 1;
        let mut bounds = Vec::with_capacity(out_size);
        let mut k = vec![0i32; out_size * ksize];
        let mut pre = vec![0f64; ksize];
        for xx in 0..out_size {
            let center = in0 as f64 + (xx as f64 + 0.5) * scale;
            let ss = 1.0 / filterscale;
            let xmin = ((center - support + 0.5) as i64).max(0) as usize;
            let xmax = ((center + support + 0.5) as i64).min(in_size as i64) as usize;
            let n = xmax.saturating_sub(xmin);
            let mut ww = 0.0;
            for (x, slot) in pre.iter_mut().enumerate().take(n) {
                let w = bilinear((x as f64 + xmin as f64 - center + 0.5) * ss);
                *slot = w;
                ww += w;
            }
            for (x, w) in pre.iter().enumerate().take(n) {
                let v = if ww != 0.0 { w / ww } else { *w };
                k[xx * ksize + x] = if v < 0.0 {
                    (-0.5 + v * (1u32 << PRECISION_BITS) as f64) as i32
                } else {
                    (0.5 + v * (1u32 << PRECISION_BITS) as f64) as i32
                };
            }
            bounds.push((xmin, n));
        }
        Coeffs { ksize, bounds, k }
    }
}

/// Size with the long edge capped at max_edge, aspect kept, never upscaled.
pub fn fit_size(width: i64, height: i64, max_edge: i64) -> (i64, i64) {
    let long_edge = width.max(height);
    if long_edge <= max_edge {
        return (width, height);
    }
    let s = max_edge as f64 / long_edge as f64;
    let r = |v: i64| (v as f64 * s).round_ties_even() as i64;
    (r(width).max(1), r(height).max(1))
}

pub fn downscale(img: &Image, max_edge: i64) -> Image {
    let (w, h) = fit_size(img.width as i64, img.height as i64, max_edge);
    if (w as u32, h as u32) == img.size() {
        return img.clone();
    }
    img.resize_bilinear(w as u32, h as u32)
}

/// A baseline JPEG of `img` (converted to RGB) at `quality` (70 by default in the Python), 4:2:0.
pub fn encode_jpeg(img: &Image, quality: u8) -> Result<Vec<u8>, String> {
    let rgb = img.convert(Mode::Rgb);
    let (w, h) = (
        u16::try_from(rgb.width).map_err(|_| "image too wide for JPEG".to_string())?,
        u16::try_from(rgb.height).map_err(|_| "image too tall for JPEG".to_string())?,
    );
    let mut out = Vec::new();
    let mut enc = jpeg_encoder::Encoder::new(&mut out, quality.clamp(1, 100));
    enc.set_sampling_factor(jpeg_encoder::SamplingFactor::F_2_2);
    enc.encode(&rgb.data, w, h, jpeg_encoder::ColorType::Rgb)
        .map_err(|e| e.to_string())?;
    Ok(out)
}

pub fn thumbnail(img: &Image) -> Image {
    img.convert(Mode::L).resize_bilinear(THUMB.0, THUMB.1)
}

/// Mean absolute difference of two gray thumbnails, 0..255. None -> 255.
pub fn diff_score(a: Option<&Image>, b: &Image) -> f64 {
    let Some(a) = a else { return 255.0 };
    let n = a.data.len().min(b.data.len());
    if n == 0 {
        return 0.0;
    }
    let sum: u64 = a.data[..n]
        .iter()
        .zip(&b.data[..n])
        .map(|(x, y)| x.abs_diff(*y) as u64)
        .sum();
    sum as f64 / n as f64
}

/// Keep a frame when it differs enough from the last kept frame, or when
/// `heartbeat_s` has passed so the model never works from a stale view.
#[derive(Debug, Clone)]
pub struct ChangeGate {
    pub threshold: f64,
    pub heartbeat_s: f64,
    pub last_thumb: Option<Image>,
    pub last_kept_t: Option<f64>,
}

impl Default for ChangeGate {
    fn default() -> Self {
        ChangeGate::new(1.5, 2.0)
    }
}

impl ChangeGate {
    pub fn new(threshold: f64, heartbeat_s: f64) -> ChangeGate {
        ChangeGate {
            threshold,
            heartbeat_s,
            last_thumb: None,
            last_kept_t: None,
        }
    }

    /// Return (keep, changed, score).
    pub fn check(&mut self, img: &Image, t: f64) -> (bool, bool, f64) {
        let th = thumbnail(img);
        let score = diff_score(self.last_thumb.as_ref(), &th);
        let changed = score >= self.threshold;
        let heartbeat = self.last_kept_t.is_none_or(|k| t - k >= self.heartbeat_s);
        let keep = changed || heartbeat;
        if keep {
            self.last_thumb = Some(th);
            self.last_kept_t = Some(t);
        }
        (keep, changed, score)
    }
}
