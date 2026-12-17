//! Port of src/starling/audio/sources.py (Starling @ e369e3e, MIT).
//!
//! Audio sources yielding mono PCM16 chunks: WAV files (real-time paced or fast) and the live microphone.
//!
//! `read_wav` reads WAV files as Python's `wave` module does (its chunk reader, alignment, errors and their texts);
//! the microphone is the app's: Murmur gives it through `Microphone`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use futures_util::Stream;
use futures_util::stream::{self, BoxStream};
use tokio::sync::mpsc;

use super::vad::int_true_div;

pub const CHUNK_MS: i64 = 30;

/// What reading or writing a WAV file raised, as Python names it: `OSError` (and its subclasses such as
/// `FileNotFoundError`), `ValueError`, `wave.Error`, `EOFError`, `RuntimeError`, `struct.error`.
#[derive(Debug, Clone, PartialEq)]
pub struct WavError {
    /// `type(exc).__name__`: "FileNotFoundError", "ValueError", "Error" (wave.Error), "EOFError", ...
    pub type_name: String,
    /// `str(exc)`.
    pub message: String,
    /// `exc.filename` for an OSError.
    pub filename: Option<String>,
}

impl WavError {
    fn new(type_name: &str, message: impl Into<String>) -> WavError {
        WavError {
            type_name: type_name.into(),
            message: message.into(),
            filename: None,
        }
    }

    fn wave(message: &str) -> WavError {
        WavError::new("Error", message)
    }

    fn eof() -> WavError {
        WavError::new("EOFError", "")
    }

    fn os(err: &std::io::Error, filename: &str) -> WavError {
        let errno = err.raw_os_error().unwrap_or(0);
        let type_name = match err.kind() {
            std::io::ErrorKind::NotFound => "FileNotFoundError",
            std::io::ErrorKind::PermissionDenied => "PermissionError",
            std::io::ErrorKind::IsADirectory => "IsADirectoryError",
            _ => "OSError",
        };
        let strerror = strerror(err);
        let message = format!(
            "[Errno {errno}] {strerror}: {}",
            starling_pycompat::text::repr(filename)
        );
        WavError {
            type_name: type_name.into(),
            message,
            filename: Some(filename.into()),
        }
    }

    /// The OSError's text with another file name (`exc.filename = ...` changes what `str(exc)` shows).
    fn with_filename(mut self, filename: &str) -> WavError {
        if let Some(old) = &self.filename {
            let old_repr = starling_pycompat::text::repr(old);
            if let Some(i) = self.message.rfind(&old_repr) {
                self.message = format!("{}{}", &self.message[..i], starling_pycompat::text::repr(filename));
            }
            self.filename = Some(filename.into());
        }
        self
    }
}

/// The C library's text for an OS error (Python's `strerror`), without Rust's " (os error N)".
fn strerror(err: &std::io::Error) -> String {
    let s = err.to_string();
    match s.rfind(" (os error ") {
        Some(i) => s[..i].to_string(),
        None => s,
    }
}

impl std::fmt::Display for WavError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for WavError {}

/// The file as `wave`'s reader sees it: bytes and a position.
struct File<'a> {
    data: &'a [u8],
    pos: usize,
}

impl File<'_> {
    fn read(&mut self, n: usize) -> &[u8] {
        let start = self.pos.min(self.data.len());
        let end = start.saturating_add(n).min(self.data.len());
        self.pos = start.max(self.pos).max(end);
        if end > start {
            self.pos = end;
        }
        &self.data[start..end]
    }
}

/// `wave._Chunk` over the file (the RIFF chunk) or over the RIFF chunk (a chunk inside it).
struct Chunk {
    name: Vec<u8>,
    size: u64,
    size_read: u64,
    /// Where the chunk's data starts in the file.
    offset: usize,
}

/// Python's `wave._Chunk(file)`: the outer RIFF chunk read straight from the file.
fn riff_chunk(f: &mut File<'_>) -> Result<Chunk, WavError> {
    let name = f.read(4).to_vec();
    if name.len() < 4 {
        return Err(WavError::eof());
    }
    let s = f.read(4);
    if s.len() < 4 {
        return Err(WavError::eof());
    }
    let size = u32::from_le_bytes([s[0], s[1], s[2], s[3]]) as u64;
    Ok(Chunk {
        name,
        size,
        size_read: 0,
        offset: f.pos,
    })
}

/// `outer.read(size)`: at most `size` bytes of the chunk, with the pad byte read after an odd-sized chunk ends.
fn chunk_read(c: &mut Chunk, f: &mut File<'_>, size: u64) -> Vec<u8> {
    if c.size_read >= c.size {
        return Vec::new();
    }
    let size = size.min(c.size - c.size_read);
    let data = f.read(size as usize).to_vec();
    c.size_read += data.len() as u64;
    if c.size_read == c.size && c.size & 1 == 1 {
        let dummy = f.read(1).len();
        c.size_read += dummy as u64;
    }
    data
}

/// `wave._Chunk(riff)`: a chunk inside the RIFF chunk, read through it.
fn inner_chunk(riff: &mut Chunk, f: &mut File<'_>) -> Result<Chunk, WavError> {
    let name = chunk_read(riff, f, 4);
    if name.len() < 4 {
        return Err(WavError::eof());
    }
    let s = chunk_read(riff, f, 4);
    if s.len() < 4 {
        return Err(WavError::eof());
    }
    let size = u32::from_le_bytes([s[0], s[1], s[2], s[3]]) as u64;
    Ok(Chunk {
        name,
        size,
        size_read: 0,
        offset: riff.size_read as usize,
    })
}

/// `inner.read(size)`: through the RIFF chunk.
fn inner_read(c: &mut Chunk, riff: &mut Chunk, f: &mut File<'_>, size: u64) -> Vec<u8> {
    if c.size_read >= c.size {
        return Vec::new();
    }
    let size = size.min(c.size - c.size_read);
    let data = chunk_read(riff, f, size);
    c.size_read += data.len() as u64;
    if c.size_read == c.size && c.size & 1 == 1 {
        let dummy = chunk_read(riff, f, 1).len();
        c.size_read += dummy as u64;
    }
    data
}

/// `inner.skip()`: seeks the RIFF chunk past the inner one (RuntimeError when that is outside the RIFF chunk).
fn inner_skip(c: &mut Chunk, riff: &mut Chunk, f: &mut File<'_>) -> Result<(), WavError> {
    let mut n = c.size - c.size_read;
    if c.size & 1 == 1 {
        n += 1;
    }
    // riff.seek(n, 1): pos = n + riff.size_read, refused outside 0..=riff.size.
    let pos = n + riff.size_read;
    if pos > riff.size {
        return Err(WavError::new("RuntimeError", ""));
    }
    f.pos = riff.offset + pos as usize;
    riff.size_read = pos;
    c.size_read += n;
    Ok(())
}

/// The fmt chunk's fields `read_wav` uses.
struct Format {
    nchannels: u64,
    framerate: u64,
    sampwidth: u64,
}

const KSDATAFORMAT_SUBTYPE_PCM: &[u8; 16] = b"\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x008\x9bq";

/// `uuid.UUID(bytes_le=b)` as text.
fn uuid_le(b: &[u8]) -> String {
    let mut x = [0u8; 16];
    x[..4].copy_from_slice(&[b[3], b[2], b[1], b[0]]);
    x[4..6].copy_from_slice(&[b[5], b[4]]);
    x[6..8].copy_from_slice(&[b[7], b[6]]);
    x[8..].copy_from_slice(&b[8..16]);
    let h: String = x.iter().map(|v| format!("{v:02x}")).collect();
    format!("{}-{}-{}-{}-{}", &h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
}

fn read_fmt(c: &mut Chunk, riff: &mut Chunk, f: &mut File<'_>) -> Result<Format, WavError> {
    let b = inner_read(c, riff, f, 14);
    if b.len() < 14 {
        return Err(WavError::eof());
    }
    let tag = u16::from_le_bytes([b[0], b[1]]);
    let nchannels = u16::from_le_bytes([b[2], b[3]]) as u64;
    let framerate = u32::from_le_bytes([b[4], b[5], b[6], b[7]]) as u64;
    if tag != 0x0001 && tag != 0xFFFE {
        return Err(WavError::wave(&format!("unknown format: {tag}")));
    }
    let s = inner_read(c, riff, f, 2);
    if s.len() < 2 {
        return Err(WavError::eof());
    }
    let bits = u16::from_le_bytes([s[0], s[1]]) as u64;
    if tag == 0xFFFE {
        let ext = inner_read(c, riff, f, 8);
        if ext.len() < 8 {
            return Err(WavError::eof());
        }
        let sub = inner_read(c, riff, f, 16);
        if sub.len() < 16 {
            return Err(WavError::eof());
        }
        if sub.as_slice() != KSDATAFORMAT_SUBTYPE_PCM {
            return Err(WavError::wave(&format!("unknown extended format: {}", uuid_le(&sub))));
        }
    }
    let sampwidth = bits.div_ceil(8);
    if sampwidth == 0 {
        return Err(WavError::wave("bad sample width"));
    }
    if nchannels == 0 {
        return Err(WavError::wave("bad # of channels"));
    }
    Ok(Format {
        nchannels,
        framerate,
        sampwidth,
    })
}

/// `read_wav` on the file's bytes.
pub fn read_wav_bytes(bytes: &[u8]) -> Result<(Vec<u8>, i64), WavError> {
    let mut f = File { data: bytes, pos: 0 };
    let mut riff = riff_chunk(&mut f)?;
    if riff.name != b"RIFF" {
        return Err(WavError::wave("file does not start with RIFF id"));
    }
    if chunk_read(&mut riff, &mut f, 4) != b"WAVE" {
        return Err(WavError::wave("not a WAVE file"));
    }
    let mut fmt: Option<Format> = None;
    let mut data: Option<Chunk> = None;
    while let Ok(mut chunk) = inner_chunk(&mut riff, &mut f) {
        if chunk.name == b"fmt " {
            fmt = Some(read_fmt(&mut chunk, &mut riff, &mut f)?);
        } else if chunk.name == b"data" {
            if fmt.is_none() {
                return Err(WavError::wave("data chunk before fmt chunk"));
            }
            data = Some(chunk);
            break;
        }
        inner_skip(&mut chunk, &mut riff, &mut f)?;
    }
    let (Some(fmt), Some(mut data)) = (fmt, data) else {
        return Err(WavError::wave("fmt chunk and/or data chunk missing"));
    };
    let framesize = fmt.nchannels * fmt.sampwidth;
    let frames = data.size / framesize;
    if fmt.sampwidth != 2 {
        return Err(WavError::new("ValueError", "only 16-bit PCM WAV is supported"));
    }
    let pcm = if frames == 0 {
        Vec::new()
    } else {
        inner_read(&mut data, &mut riff, &mut f, frames * framesize)
    };
    if pcm.len() as u64 != frames * fmt.nchannels * 2 {
        return Err(WavError::new(
            "ValueError",
            "truncated PCM WAV: audio ends before the declared frame count",
        ));
    }
    // getnframes() rounds down. A further read stays inside the WAV data chunk.
    if !inner_read(&mut data, &mut riff, &mut f, framesize).is_empty() {
        return Err(WavError::new("ValueError", "truncated PCM WAV: incomplete final frame"));
    }
    let rate = fmt.framerate as i64;
    if fmt.nchannels == 1 {
        return Ok((pcm, rate));
    }
    let ch = fmt.nchannels as usize;
    let samples: Vec<i64> = pcm
        .chunks_exact(2)
        .map(|s| i16::from_le_bytes([s[0], s[1]]) as i64)
        .collect();
    let mut mono = Vec::with_capacity(pcm.len() / ch);
    for frame in samples.chunks(ch) {
        let sum: i64 = frame.iter().sum();
        mono.extend_from_slice(&(sum.div_euclid(ch as i64) as i16).to_le_bytes());
    }
    Ok((mono, rate))
}

/// `read_wav(path)`: (mono PCM16LE bytes, sample rate). Rejects incomplete frames before transcription.
pub fn read_wav(path: &Path) -> Result<(Vec<u8>, i64), WavError> {
    let bytes = std::fs::read(path).map_err(|e| WavError::os(&e, &path.to_string_lossy()))?;
    read_wav_bytes(&bytes)
}

/// The bytes `write_wav` writes (Python's `wave` writer: a 44-byte header, then the samples).
pub fn wav_bytes(pcm: &[u8], rate: i64) -> Result<Vec<u8>, WavError> {
    if rate <= 0 {
        return Err(WavError::new("ValueError", "WAV sample rate must be positive"));
    }
    if pcm.len() % 2 != 0 {
        return Err(WavError::new("ValueError", "PCM16 audio must contain whole samples"));
    }
    let too_big = || WavError::new("error", "'L' format requires 0 <= number <= 4294967295");
    let rate32 = u32::try_from(rate).map_err(|_| too_big())?;
    let avg = u32::try_from(rate * 2).map_err(|_| too_big())?;
    let len = u32::try_from(pcm.len()).map_err(|_| too_big())?;
    let riff = len.checked_add(36).ok_or_else(too_big)?;
    let mut out = Vec::with_capacity(44 + pcm.len());
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&riff.to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&rate32.to_le_bytes());
    out.extend_from_slice(&avg.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(pcm);
    Ok(out)
}

/// `write_wav(path, pcm, rate)`.
pub fn write_wav(path: &Path, pcm: &[u8], rate: i64) -> Result<(), WavError> {
    let bytes = wav_bytes(pcm, rate)?;
    std::fs::write(path, bytes).map_err(|e| WavError::os(&e, &path.to_string_lossy()))
}

/// Python's `int(a * b / c)` for ints: the quotient correctly rounded, then truncated toward zero.
fn int_of_ratio(a: i64, b: i64, c: i64) -> i64 {
    let num = a as i128 * b as i128;
    let neg = (num < 0) != (c < 0);
    let q = int_true_div(num.unsigned_abs(), c.unsigned_abs() as u128);
    let q = q.trunc() as i64;
    if neg { -q } else { q }
}

/// Python's `i * src / dst` as a float.
fn ratio(a: i64, b: i64, c: i64) -> f64 {
    let num = a as i128 * b as i128;
    let neg = (num < 0) != (c < 0);
    let q = int_true_div(num.unsigned_abs(), c.unsigned_abs() as u128);
    if neg { -q } else { q }
}

/// `resample(pcm, src, dst)`: linear resampling of mono PCM16, good enough for speech. `src` and `dst` are positive
/// (Python raises ZeroDivisionError for a zero `src`; this panics on it).
pub fn resample(pcm: &[u8], src: i64, dst: i64) -> Vec<u8> {
    if src == dst {
        return pcm.to_vec();
    }
    assert!(src != 0, "resample from a 0 Hz rate");
    let s: Vec<i64> = pcm
        .chunks_exact(2)
        .map(|x| i16::from_le_bytes([x[0], x[1]]) as i64)
        .collect();
    let len = s.len() as i64;
    let n = int_of_ratio(len, dst, src).max(0) as usize;
    let to_bytes = |v: &[i64]| -> Vec<u8> { v.iter().flat_map(|&x| (x as i16).to_le_bytes()).collect() };
    if src > dst && dst > 0 && src % dst == 0 {
        // Every output lands on an input sample. Keep the same floor length.
        let step = (src / dst) as usize;
        let stop = (n * step).min(s.len());
        return to_bytes(&s[..stop].iter().step_by(step).copied().collect::<Vec<_>>());
    }
    let mut out = vec![0i64; n];
    if 2 * src == 3 * dst {
        // 24 kHz to 16 kHz: each triple yields its first sample and the midpoint of the other two. A trailing pair
        // contributes only its first sample.
        let firsts: Vec<i64> = if s.is_empty() {
            vec![]
        } else {
            s[..s.len() - 1].iter().step_by(3).copied().collect()
        };
        for (k, v) in firsts.into_iter().enumerate() {
            out[2 * k] = v;
        }
        let mids = s.iter().skip(1).step_by(3).zip(s.iter().skip(2).step_by(3));
        for (i, (a, b)) in (1..n).step_by(2).zip(mids) {
            out[i] = ((a + b) as f64 / 2.0).trunc() as i64; // truncate toward zero, including negative halves
        }
        return to_bytes(&out);
    }
    for (i, o) in out.iter_mut().enumerate() {
        let pos = ratio(i as i64, src, dst);
        let j = pos.trunc() as i64;
        let frac = pos - j as f64;
        let a = if j < len { s[j as usize] } else { 0 };
        let b = if j + 1 < len { s[(j + 1) as usize] } else { a };
        *o = (a as f64 + (b - a) as f64 * frac).trunc() as i64;
    }
    to_bytes(&out)
}

/// What `wav_chunks` and `mic_chunks` yield: (PCM16 chunk, rate), or the error that ended the source.
pub type ChunkStream = BoxStream<'static, Result<(Vec<u8>, i64), super::voice::SourceError>>;

/// The path `wav_chunks` opens: `~/` (or `~` and the OS separator) is the home folder; `./~/` stays literal.
pub fn voice_file_path(path: &str) -> PathBuf {
    let sep = std::path::MAIN_SEPARATOR;
    if path.starts_with("~/") || path.starts_with(&format!("~{sep}")) {
        crate::config::expanduser(Path::new(path))
    } else {
        PathBuf::from(path)
    }
}

/// `wav_chunks(path, realtime, chunk_ms)`: the file's PCM in `chunk_ms` pieces, paced in real time or not. An error
/// keeps the user's spelling of the path (so a profile name cannot break redirected output).
pub fn wav_chunks(path: &str, realtime: bool, chunk_ms: i64) -> ChunkStream {
    let source = voice_file_path(path);
    let read = read_wav(&source).map_err(|e| {
        if e.filename.as_deref() == Some(&*source.to_string_lossy()) {
            e.with_filename(path)
        } else {
            e
        }
    });
    let (pcm, rate) = match read {
        Ok(x) => x,
        Err(e) => return Box::pin(stream::iter([Err(Box::new(e) as super::voice::SourceError)])),
    };
    let step = rate * chunk_ms / 1000 * 2;
    if step <= 0 {
        // Python: range(0, len(pcm), 0).
        let e = WavError::new("ValueError", "range() arg 3 must not be zero");
        return Box::pin(stream::iter([Err(Box::new(e) as super::voice::SourceError)]));
    }
    let parts: Vec<Vec<u8>> = pcm.chunks(step as usize).map(|c| c.to_vec()).collect();
    Box::pin(stream::unfold(parts.into_iter(), move |mut it| async move {
        let c = it.next()?;
        if realtime {
            tokio::time::sleep(Duration::from_secs_f64(chunk_ms as f64 / 1000.0)).await;
        }
        Some((Ok((c, rate)), it))
    }))
}

/// The live microphone, given by the app: `start` delivers PCM16 mono blocks of `blocksize` samples at `rate` to
/// `sink` (from any thread) until the returned guard is dropped. Python opens a sounddevice input stream here.
pub trait Microphone: Send + Sync {
    fn start(&self, rate: i64, blocksize: i64, sink: MicSink) -> Result<Box<dyn Send>, String>;
}

/// Where a microphone delivers its blocks.
pub type MicSink = Box<dyn Fn(Vec<u8>) + Send + Sync>;

/// `mic_chunks(rate, chunk_ms)`: the microphone's blocks, as they arrive. Err (Python's RuntimeError) when it cannot
/// start.
pub fn mic_chunks(mic: Arc<dyn Microphone>, rate: i64, chunk_ms: i64) -> Result<ChunkStream, String> {
    let (tx, rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let blocksize = rate * chunk_ms / 1000;
    let guard = mic.start(
        rate,
        blocksize,
        Box::new(move |b| {
            let _ = tx.send(b);
        }),
    )?;
    Ok(Box::pin(stream::unfold(
        (rx, guard),
        move |(mut rx, guard)| async move {
            let b = rx.recv().await?;
            Some((Ok((b, rate)), (rx, guard)))
        },
    )))
}

/// A stream of already-read chunks (tests, replays).
pub fn chunks_of(
    pcm: Vec<u8>,
    rate: i64,
    chunk_ms: i64,
) -> impl Stream<Item = Result<(Vec<u8>, i64), super::voice::SourceError>> {
    let step = (rate * chunk_ms / 1000 * 2).max(1) as usize;
    let parts: Vec<_> = pcm.chunks(step).map(|c| Ok((c.to_vec(), rate))).collect();
    stream::iter(parts)
}
