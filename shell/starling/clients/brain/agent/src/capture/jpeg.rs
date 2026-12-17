//! A baseline JPEG decoder that decodes as libjpeg-turbo does, for the brain's port of Starling (MIT).
//!
//! Starling's privacy check (privacy.py) opens frames with Pillow, which decodes with libjpeg-turbo: the integer
//! "islow" IDCT, fancy (triangle) chroma upsampling, and its YCbCr to RGB tables. Another decoder rounds some pixels
//! a level or two apart, which can move a pixel across the check's lit threshold. This one follows libjpeg-turbo
//! step for step (jidctint.c, jdsample.c, jdcolor.c, jdmainct.c's edge rows), so the gray frame is Pillow's
//! (tests/privacy.rs holds it to frames Pillow decoded).
//!
//! Baseline and extended sequential 8-bit JPEGs with Huffman coding, one or three components, sampling 4:4:4,
//! 4:2:2 and 4:2:0 (and 4:4:0 by libjpeg's generic rule). Anything else (progressive, arithmetic coding, CMYK,
//! 12-bit) returns Err, and the caller falls back to a general decoder.

/// A decoded image: `bands` is 1 (gray) or 3 (RGB).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decoded {
    pub width: usize,
    pub height: usize,
    pub bands: usize,
    pub data: Vec<u8>,
}

const ZIGZAG: [usize; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21,
    28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54,
    47, 55, 62, 63,
];

#[derive(Clone, Default)]
struct Huffman {
    /// (length, code) -> symbol, by length.
    maxcode: [i32; 18],
    valoffset: [i32; 18],
    symbols: Vec<u8>,
}

impl Huffman {
    fn new(counts: &[u8; 16], symbols: Vec<u8>) -> Huffman {
        let mut h = Huffman {
            maxcode: [-1; 18],
            valoffset: [0; 18],
            symbols,
        };
        let mut code = 0i32;
        let mut k = 0i32;
        for l in 1..=16 {
            let n = counts[l - 1] as i32;
            if n > 0 {
                h.valoffset[l] = k - code;
                code += n;
                k += n;
                h.maxcode[l] = code - 1;
            } else {
                h.maxcode[l] = -1;
            }
            code <<= 1;
        }
        h.maxcode[17] = i32::MAX;
        h
    }
}

#[derive(Clone)]
struct Component {
    id: u8,
    h: usize,
    v: usize,
    tq: usize,
    /// Blocks across and down in this component's plane (whole MCUs).
    bw: usize,
    bh: usize,
    /// Decoded samples, bw*8 by bh*8.
    plane: Vec<u8>,
    /// downsampled_width / height (libjpeg).
    dw: usize,
    dh: usize,
    dc_pred: i32,
}

struct Bits<'a> {
    data: &'a [u8],
    pos: usize,
    acc: u32,
    n: u32,
    /// A marker was reached: zeros from here on, as libjpeg pads.
    hit_marker: bool,
}

impl<'a> Bits<'a> {
    fn fill(&mut self) {
        while self.n <= 24 {
            let mut byte = 0u8;
            if !self.hit_marker && self.pos < self.data.len() {
                let b = self.data[self.pos];
                if b == 0xFF {
                    let next = self.data.get(self.pos + 1).copied().unwrap_or(0);
                    if next == 0x00 {
                        self.pos += 2;
                        byte = 0xFF;
                    } else {
                        self.hit_marker = true;
                    }
                } else {
                    self.pos += 1;
                    byte = b;
                }
            }
            self.acc |= (byte as u32) << (24 - self.n);
            self.n += 8;
        }
    }

    fn bit(&mut self) -> u32 {
        self.fill();
        let b = self.acc >> 31;
        self.acc <<= 1;
        self.n -= 1;
        b
    }

    fn bits(&mut self, k: u32) -> u32 {
        if k == 0 {
            return 0;
        }
        self.fill();
        let v = self.acc >> (32 - k);
        self.acc <<= k;
        self.n -= k;
        v
    }

    fn decode(&mut self, h: &Huffman) -> Result<u8, String> {
        let mut code = 0i32;
        for l in 1..=16 {
            code = (code << 1) | self.bit() as i32;
            if code <= h.maxcode[l] {
                let i = (code + h.valoffset[l]) as usize;
                return h.symbols.get(i).copied().ok_or_else(|| "bad Huffman code".to_string());
            }
        }
        Err("bad Huffman code".into())
    }

    /// Skip to the next byte and past an RSTn marker.
    fn restart(&mut self) -> Result<(), String> {
        self.acc = 0;
        self.n = 0;
        self.hit_marker = false;
        while self.pos + 1 < self.data.len() {
            if self.data[self.pos] == 0xFF && (0xD0..=0xD7).contains(&self.data[self.pos + 1]) {
                self.pos += 2;
                return Ok(());
            }
            self.pos += 1;
        }
        Err("missing restart marker".into())
    }
}

/// `HUFF_EXTEND`.
fn extend(v: u32, s: u32) -> i32 {
    if s == 0 {
        return 0;
    }
    let v = v as i32;
    if v < (1 << (s - 1)) { v - (1 << s) + 1 } else { v }
}

const CONST_BITS: i32 = 13;
const PASS1_BITS: i32 = 2;
const FIX_0_298631336: i64 = 2446;
const FIX_0_390180644: i64 = 3196;
const FIX_0_541196100: i64 = 4433;
const FIX_0_765366865: i64 = 6270;
const FIX_0_899976223: i64 = 7373;
const FIX_1_175875602: i64 = 9633;
const FIX_1_501321110: i64 = 12299;
const FIX_1_847759065: i64 = 15137;
const FIX_1_961570560: i64 = 16069;
const FIX_2_053119869: i64 = 16819;
const FIX_2_562915447: i64 = 20995;
const FIX_3_072711026: i64 = 25172;

fn descale(x: i64, n: i32) -> i64 {
    (x + (1i64 << (n - 1))) >> n
}

/// libjpeg's post-IDCT range limit (`range_limit[x & RANGE_MASK]`, centered).
fn range_limit(x: i64) -> u8 {
    let i = (x & 1023) as usize;
    match i {
        0..=127 => (i + 128) as u8,
        128..=511 => 255,
        512..=895 => 0,
        _ => (i - 896) as u8,
    }
}

/// jpeg_idct_islow: `coef` in natural order, `quant` in natural order; writes 8x8 samples.
fn idct_islow(coef: &[i32; 64], quant: &[u16; 64], out: &mut [u8], stride: usize) {
    let mut ws = [0i64; 64];
    for col in 0..8 {
        let c = |r: usize| coef[r * 8 + col] as i64 * quant[r * 8 + col] as i64;
        // Even part.
        let z2 = c(2);
        let z3 = c(6);
        let z1 = (z2 + z3) * FIX_0_541196100;
        let tmp2 = z1 + z3 * -FIX_1_847759065;
        let tmp3 = z1 + z2 * FIX_0_765366865;
        let z2 = c(0);
        let z3 = c(4);
        let tmp0 = (z2 + z3) << CONST_BITS;
        let tmp1 = (z2 - z3) << CONST_BITS;
        let tmp10 = tmp0 + tmp3;
        let tmp13 = tmp0 - tmp3;
        let tmp11 = tmp1 + tmp2;
        let tmp12 = tmp1 - tmp2;
        // Odd part.
        let (mut t0, mut t1, mut t2, mut t3) = (c(7), c(5), c(3), c(1));
        let z1 = t0 + t3;
        let z2 = t1 + t2;
        let z3 = t0 + t2;
        let z4 = t1 + t3;
        let z5 = (z3 + z4) * FIX_1_175875602;
        t0 *= FIX_0_298631336;
        t1 *= FIX_2_053119869;
        t2 *= FIX_3_072711026;
        t3 *= FIX_1_501321110;
        let z1 = z1 * -FIX_0_899976223;
        let z2 = z2 * -FIX_2_562915447;
        let z3 = z3 * -FIX_1_961570560 + z5;
        let z4 = z4 * -FIX_0_390180644 + z5;
        t0 += z1 + z3;
        t1 += z2 + z4;
        t2 += z2 + z3;
        t3 += z1 + z4;
        let d = CONST_BITS - PASS1_BITS;
        ws[col] = descale(tmp10 + t3, d);
        ws[56 + col] = descale(tmp10 - t3, d);
        ws[8 + col] = descale(tmp11 + t2, d);
        ws[48 + col] = descale(tmp11 - t2, d);
        ws[16 + col] = descale(tmp12 + t1, d);
        ws[40 + col] = descale(tmp12 - t1, d);
        ws[24 + col] = descale(tmp13 + t0, d);
        ws[32 + col] = descale(tmp13 - t0, d);
    }
    for row in 0..8 {
        let w = |i: usize| ws[row * 8 + i];
        let z2 = w(2);
        let z3 = w(6);
        let z1 = (z2 + z3) * FIX_0_541196100;
        let tmp2 = z1 + z3 * -FIX_1_847759065;
        let tmp3 = z1 + z2 * FIX_0_765366865;
        let tmp0 = (w(0) + w(4)) << CONST_BITS;
        let tmp1 = (w(0) - w(4)) << CONST_BITS;
        let tmp10 = tmp0 + tmp3;
        let tmp13 = tmp0 - tmp3;
        let tmp11 = tmp1 + tmp2;
        let tmp12 = tmp1 - tmp2;
        let (mut t0, mut t1, mut t2, mut t3) = (w(7), w(5), w(3), w(1));
        let z1 = t0 + t3;
        let z2 = t1 + t2;
        let z3 = t0 + t2;
        let z4 = t1 + t3;
        let z5 = (z3 + z4) * FIX_1_175875602;
        t0 *= FIX_0_298631336;
        t1 *= FIX_2_053119869;
        t2 *= FIX_3_072711026;
        t3 *= FIX_1_501321110;
        let z1 = z1 * -FIX_0_899976223;
        let z2 = z2 * -FIX_2_562915447;
        let z3 = z3 * -FIX_1_961570560 + z5;
        let z4 = z4 * -FIX_0_390180644 + z5;
        t0 += z1 + z3;
        t1 += z2 + z4;
        t2 += z2 + z3;
        t3 += z1 + z4;
        let d = CONST_BITS + PASS1_BITS + 3;
        let o = &mut out[row * stride..row * stride + 8];
        o[0] = range_limit(descale(tmp10 + t3, d));
        o[7] = range_limit(descale(tmp10 - t3, d));
        o[1] = range_limit(descale(tmp11 + t2, d));
        o[6] = range_limit(descale(tmp11 - t2, d));
        o[2] = range_limit(descale(tmp12 + t1, d));
        o[5] = range_limit(descale(tmp12 - t1, d));
        o[3] = range_limit(descale(tmp13 + t0, d));
        o[4] = range_limit(descale(tmp13 - t0, d));
    }
}

fn be16(d: &[u8], i: usize) -> Result<usize, String> {
    Ok(((*d.get(i).ok_or("truncated")? as usize) << 8) | *d.get(i + 1).ok_or("truncated")? as usize)
}

/// Decode `data` as libjpeg-turbo with Pillow's settings (islow IDCT, fancy upsampling) to gray or RGB.
pub fn decode(data: &[u8]) -> Result<Decoded, String> {
    if data.get(..2) != Some(&[0xFF, 0xD8]) {
        return Err("not a JPEG".into());
    }
    let mut qt = [[0u16; 64]; 4];
    let mut dc_tables: [Option<Huffman>; 4] = Default::default();
    let mut ac_tables: [Option<Huffman>; 4] = Default::default();
    let mut comps: Vec<Component> = vec![];
    let (mut width, mut height) = (0usize, 0usize);
    let (mut hmax, mut vmax) = (1usize, 1usize);
    let mut restart_interval = 0usize;
    let mut adobe_transform: Option<u8> = None;
    let mut jfif = false;
    let mut i = 2;
    let mut frame_seen = false;
    loop {
        // Find the next marker.
        while i < data.len() && data[i] != 0xFF {
            i += 1;
        }
        while i < data.len() && data[i] == 0xFF {
            i += 1;
        }
        let Some(&marker) = data.get(i) else {
            return Err("no end of image".into());
        };
        i += 1;
        match marker {
            0xD8 | 0x01 | 0xD0..=0xD7 => continue,
            0xD9 => break,
            _ => {}
        }
        let len = be16(data, i)?;
        let seg = data.get(i + 2..i + len).ok_or("truncated segment")?;
        match marker {
            0xDB => {
                let mut p = 0;
                while p < seg.len() {
                    let (pq, tq) = (seg[p] >> 4, (seg[p] & 15) as usize);
                    if tq > 3 {
                        return Err("bad quantization table".into());
                    }
                    p += 1;
                    for k in 0..64 {
                        let v = if pq == 0 {
                            p += 1;
                            *seg.get(p - 1).ok_or("truncated DQT")? as u16
                        } else {
                            p += 2;
                            be16(seg, p - 2)? as u16
                        };
                        qt[tq][ZIGZAG[k]] = v;
                    }
                }
            }
            0xC4 => {
                let mut p = 0;
                while p < seg.len() {
                    let (tc, th) = (seg[p] >> 4, (seg[p] & 15) as usize);
                    if th > 3 || tc > 1 {
                        return Err("bad Huffman table".into());
                    }
                    let counts: [u8; 16] = seg.get(p + 1..p + 17).ok_or("truncated DHT")?.try_into().unwrap();
                    let n: usize = counts.iter().map(|c| *c as usize).sum();
                    let symbols = seg.get(p + 17..p + 17 + n).ok_or("truncated DHT")?.to_vec();
                    p += 17 + n;
                    let h = Huffman::new(&counts, symbols);
                    if tc == 0 {
                        dc_tables[th] = Some(h);
                    } else {
                        ac_tables[th] = Some(h);
                    }
                }
            }
            0xC0 | 0xC1 => {
                if *seg.first().ok_or("truncated SOF")? != 8 {
                    return Err("not 8-bit".into());
                }
                height = be16(seg, 1)?;
                width = be16(seg, 3)?;
                let n = *seg.get(5).ok_or("truncated SOF")? as usize;
                if !(n == 1 || n == 3) || width == 0 || height == 0 {
                    return Err("unsupported components".into());
                }
                for c in 0..n {
                    let b = seg.get(6 + c * 3..9 + c * 3).ok_or("truncated SOF")?;
                    let (h, v) = ((b[1] >> 4) as usize, (b[1] & 15) as usize);
                    if !(1..=4).contains(&h) || !(1..=4).contains(&v) || b[2] > 3 {
                        return Err("bad sampling".into());
                    }
                    comps.push(Component {
                        id: b[0],
                        h,
                        v,
                        tq: b[2] as usize,
                        bw: 0,
                        bh: 0,
                        plane: vec![],
                        dw: 0,
                        dh: 0,
                        dc_pred: 0,
                    });
                }
                hmax = comps.iter().map(|c| c.h).max().unwrap_or(1);
                vmax = comps.iter().map(|c| c.v).max().unwrap_or(1);
                let mcux = width.div_ceil(8 * hmax);
                let mcuy = height.div_ceil(8 * vmax);
                for c in comps.iter_mut() {
                    c.bw = mcux * c.h;
                    c.bh = mcuy * c.v;
                    c.plane = vec![0; c.bw * 8 * c.bh * 8];
                    c.dw = (width * c.h).div_ceil(hmax);
                    c.dh = (height * c.v).div_ceil(vmax);
                }
                frame_seen = true;
            }
            0xC2 | 0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF => return Err("not a baseline JPEG".into()),
            0xDD => restart_interval = be16(seg, 0)?,
            0xE0 => jfif |= seg.starts_with(b"JFIF\0"),
            0xEE => {
                if seg.starts_with(b"Adobe") && seg.len() >= 12 {
                    adobe_transform = Some(seg[11]);
                }
            }
            0xDA => {
                if !frame_seen {
                    return Err("scan before frame".into());
                }
                let ns = *seg.first().ok_or("truncated SOS")? as usize;
                let mut scan: Vec<(usize, usize, usize)> = vec![];
                for k in 0..ns {
                    let b = seg.get(1 + k * 2..3 + k * 2).ok_or("truncated SOS")?;
                    let ci = comps.iter().position(|c| c.id == b[0]).ok_or("unknown component")?;
                    scan.push((ci, (b[1] >> 4) as usize, (b[1] & 15) as usize));
                }
                let tail = seg.get(1 + ns * 2..4 + ns * 2).ok_or("truncated SOS")?;
                if tail != [0, 63, 0] {
                    return Err("not a sequential scan".into());
                }
                let end = decode_scan(
                    &data[i + len..],
                    &mut comps,
                    &scan,
                    &qt,
                    &dc_tables,
                    &ac_tables,
                    restart_interval,
                    (width, height, hmax, vmax),
                )?;
                i = i + len + end;
                continue;
            }
            _ => {}
        }
        i += len;
    }
    if !frame_seen {
        return Err("no frame".into());
    }
    if comps.len() == 1 {
        let c = &comps[0];
        let stride = c.bw * 8;
        let mut out = Vec::with_capacity(width * height);
        for y in 0..height {
            out.extend_from_slice(&c.plane[y * stride..y * stride + width]);
        }
        return Ok(Decoded {
            width,
            height,
            bands: 1,
            data: out,
        });
    }
    let planes: Vec<Vec<u8>> = comps
        .iter()
        .map(|c| upsample(c, width, height, hmax, vmax))
        .collect::<Result<_, _>>()?;
    // libjpeg's default color space: an Adobe marker that says "no transform", or components named R, G, B, mean
    // RGB; everything else is YCbCr.
    let ids: Vec<u8> = comps.iter().map(|c| c.id).collect();
    let rgb = !jfif && (adobe_transform == Some(0) || (adobe_transform.is_none() && ids == *b"RGB"));
    let mut out = Vec::with_capacity(width * height * 3);
    for ((&y, &cb), &cr) in planes[0].iter().zip(&planes[1]).zip(&planes[2]) {
        if rgb {
            out.extend_from_slice(&[y, cb, cr]);
        } else {
            out.extend_from_slice(&ycc_to_rgb(y, cb, cr));
        }
    }
    Ok(Decoded {
        width,
        height,
        bands: 3,
        data: out,
    })
}

/// jdcolor.c's ycc_rgb_convert with its tables.
fn ycc_to_rgb(y: u8, cb: u8, cr: u8) -> [u8; 3] {
    const SCALEBITS: i64 = 16;
    const ONE_HALF: i64 = 1 << (SCALEBITS - 1);
    let fix = |x: f64| (x * (1i64 << SCALEBITS) as f64 + 0.5) as i64;
    let (x_cb, x_cr) = (cb as i64 - 128, cr as i64 - 128);
    let cr_r = (fix(1.40200) * x_cr + ONE_HALF) >> SCALEBITS;
    let cb_b = (fix(1.77200) * x_cb + ONE_HALF) >> SCALEBITS;
    let cr_g = -fix(0.71414) * x_cr;
    let cb_g = -fix(0.34414) * x_cb + ONE_HALF;
    let lim = |v: i64| v.clamp(0, 255) as u8;
    let y = y as i64;
    [lim(y + cr_r), lim(y + ((cb_g + cr_g) >> SCALEBITS)), lim(y + cb_b)]
}

/// One scan: its entropy-coded data starts at `data`; returns the bytes it used.
#[allow(clippy::too_many_arguments)]
fn decode_scan(
    data: &[u8],
    comps: &mut [Component],
    scan: &[(usize, usize, usize)],
    qt: &[[u16; 64]; 4],
    dc_tables: &[Option<Huffman>; 4],
    ac_tables: &[Option<Huffman>; 4],
    restart_interval: usize,
    (width, height, hmax, vmax): (usize, usize, usize, usize),
) -> Result<usize, String> {
    let mut bits = Bits {
        data,
        pos: 0,
        acc: 0,
        n: 0,
        hit_marker: false,
    };
    for (ci, _, _) in scan {
        comps[*ci].dc_pred = 0;
    }
    // MCUs: interleaved scans cover whole MCUs; a single-component scan covers that component's own blocks.
    let (mcus_x, mcus_y) = if scan.len() == 1 {
        let c = &comps[scan[0].0];
        (
            (width * c.h).div_ceil(hmax).div_ceil(8),
            (height * c.v).div_ceil(vmax).div_ceil(8),
        )
    } else {
        (width.div_ceil(8 * hmax), height.div_ceil(8 * vmax))
    };
    let mut coef = [0i32; 64];
    let mut count = 0usize;
    for my in 0..mcus_y {
        for mx in 0..mcus_x {
            if restart_interval > 0 && count > 0 && count % restart_interval == 0 {
                bits.restart()?;
                for (ci, _, _) in scan {
                    comps[*ci].dc_pred = 0;
                }
            }
            count += 1;
            for &(ci, td, ta) in scan {
                let dc = dc_tables.get(td).and_then(Option::as_ref).ok_or("missing DC table")?;
                let ac = ac_tables.get(ta).and_then(Option::as_ref).ok_or("missing AC table")?;
                let (bh, bv) = if scan.len() == 1 {
                    (1, 1)
                } else {
                    (comps[ci].h, comps[ci].v)
                };
                for by in 0..bv {
                    for bx in 0..bh {
                        coef.fill(0);
                        let s = bits.decode(dc)? as u32;
                        if s > 16 {
                            return Err("bad DC size".into());
                        }
                        let diff = extend(bits.bits(s), s);
                        let c = &mut comps[ci];
                        c.dc_pred += diff;
                        coef[0] = c.dc_pred;
                        let mut k = 1;
                        while k < 64 {
                            let rs = bits.decode(ac)?;
                            let (r, s) = ((rs >> 4) as usize, (rs & 15) as u32);
                            if s == 0 {
                                if r == 15 {
                                    k += 16;
                                    continue;
                                }
                                break;
                            }
                            k += r;
                            if k > 63 {
                                return Err("bad AC run".into());
                            }
                            coef[ZIGZAG[k]] = extend(bits.bits(s), s);
                            k += 1;
                        }
                        let (x, y) = (mx * bh + bx, my * bv + by);
                        if x < c.bw && y < c.bh {
                            let stride = c.bw * 8;
                            let off = y * 8 * stride + x * 8;
                            idct_islow(&coef, &qt[c.tq], &mut c.plane[off..], stride);
                        }
                    }
                }
            }
        }
    }
    // Past the scan's data: to the next marker that is not a restart.
    let mut p = bits.pos;
    while p + 1 < data.len() && !(data[p] == 0xFF && data[p + 1] != 0 && !(0xD0..=0xD7).contains(&data[p + 1])) {
        p += 1;
    }
    Ok(p)
}

/// The component at full size, as libjpeg-turbo's upsampler (jdsample.c) makes it, `width` by `height`.
fn upsample(c: &Component, width: usize, height: usize, hmax: usize, vmax: usize) -> Result<Vec<u8>, String> {
    let stride = c.bw * 8;
    let at = |x: usize, y: usize| c.plane[y * stride + x] as i32;
    let (hf, vf) = (hmax / c.h, vmax / c.v);
    if hmax % c.h != 0 || vmax % c.v != 0 {
        return Err("fractional sampling".into());
    }
    let mut out = vec![0u8; width * height];
    // The rows above the first and below the last are those rows again (jdmainct.c).
    let row = |y: isize| y.clamp(0, c.dh as isize - 1) as usize;
    let fancy_h = c.dw > 2;
    for oy in 0..height {
        for ox in 0..width {
            let v = match (hf, vf) {
                (1, 1) => at(ox, oy),
                (2, 1) if fancy_h => {
                    // h2v1_fancy_upsample
                    let (x, right) = (ox / 2, ox % 2 == 1);
                    let this = at(x, oy) * 3;
                    if !right {
                        if x == 0 {
                            at(0, oy)
                        } else {
                            (this + at(x - 1, oy) + 1) >> 2
                        }
                    } else if x + 1 >= c.dw {
                        at(x, oy)
                    } else {
                        (this + at(x + 1, oy) + 2) >> 2
                    }
                }
                (2, 2) if fancy_h => {
                    // h2v2_fancy_upsample: column sums of the nearer row (x3) and the next nearer.
                    let (x, y) = (ox / 2, oy / 2);
                    let other = if oy % 2 == 0 {
                        row(y as isize - 1)
                    } else {
                        row(y as isize + 1)
                    };
                    let colsum = |cx: usize| at(cx, y) * 3 + at(cx, other);
                    let this = colsum(x);
                    if ox % 2 == 0 {
                        if x == 0 {
                            (this * 4 + 8) >> 4
                        } else {
                            (this * 3 + colsum(x - 1) + 8) >> 4
                        }
                    } else if x + 1 >= c.dw {
                        (this * 4 + 7) >> 4
                    } else {
                        (this * 3 + colsum(x + 1) + 7) >> 4
                    }
                }
                (1, 2) => {
                    // h1v2_fancy_upsample
                    let y = oy / 2;
                    let (other, bias) = if oy % 2 == 0 {
                        (row(y as isize - 1), 1)
                    } else {
                        (row(y as isize + 1), 2)
                    };
                    (at(ox, y) * 3 + at(ox, other) + bias) >> 2
                }
                // Box upsampling (int_upsample, h2v1_upsample, h2v2_upsample): each sample repeated.
                _ => at(ox / hf, oy / vf),
            };
            out[oy * width + ox] = v as u8;
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn broken_input_is_an_error_not_a_panic() {
        let img = crate::capture::gate::Image::new(crate::capture::gate::Mode::Rgb, 37, 21, &[200, 30, 90]);
        let jpeg = crate::capture::gate::encode_jpeg(&img, 80).unwrap();
        assert!(decode(&jpeg).is_ok());
        for cut in [0, 1, 2, 20, 100, jpeg.len() / 2, jpeg.len() - 3] {
            let _ = decode(&jpeg[..cut]);
        }
        let mut seed = 7u32;
        for _ in 0..200 {
            let mut bad = jpeg.clone();
            for _ in 0..4 {
                seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12345);
                let i = (seed as usize >> 8) % bad.len();
                bad[i] = (seed >> 3) as u8;
            }
            let _ = decode(&bad);
        }
        assert!(decode(b"not a jpeg").is_err());
    }
}
