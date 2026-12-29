//! Murmur says the answers to commands aloud (Settings → Commands & AI → "Speak answers"). English in Murmur's own voice,
//! made on this PC by the helper (`murmur-engine voice-service`, Sources/MurmurEngine/VoiceService.swift, which also
//! makes text for the ear of an answer); Hindi, Hinglish and other Indian languages in Sarvam's voice with your Sarvam key,
//! the sound played as it arrives. Without a key those are only shown.

use crate::ai;
use crate::helper::{AskError, Launch, SearchService};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

/// Both voices' samples a second, one channel.
const RATE: u32 = 24_000;
const SARVAM: &str = "https://api.sarvam.ai/text-to-speech/stream";

struct Voice {
    service: SearchService,
    log: Option<PathBuf>,
}

static VOICE: OnceLock<Voice> = OnceLock::new();
static ON: AtomicBool = AtomicBool::new(false);
static NEXT: AtomicBool = AtomicBool::new(false);
/// The answer being said: each has a number, and a new one (or `stop`) ends those before it.
static NOW: AtomicU64 = AtomicU64::new(0);
static PLAYING: Mutex<Option<(u64, Player)>> = Mutex::new(None);

/// Once, as Murmur starts. `launch`: how the helper is run (its arguments are replaced here).
pub fn set_up(mut launch: Launch, on: bool) {
    let folder = launch.program.parent().map(|folder| folder.join("Voice")).unwrap_or_else(|| PathBuf::from("Voice"));
    launch.args = vec!["voice-service".into(), "--voice".into(), folder.display().to_string()];
    launch.background = false;
    let log = launch.log.as_ref().map(|log| log.with_file_name("voice.log"));
    launch.log = log.clone();
    ON.store(on, Ordering::SeqCst);
    let _ = VOICE.set(Voice { service: SearchService::new(launch, event), log });
}

/// Settings' switch: turned on, it says so.
pub fn turn(on: bool) {
    ON.store(on, Ordering::SeqCst);
    if on {
        say("Hi, I'm Murmur. This is how I'll tell you what I found.");
    } else {
        stop();
    }
}

fn note(line: &str) {
    let Some(path) = VOICE.get().and_then(|voice| voice.log.as_ref()) else { return };
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(path) {
        let _ = writeln!(file, "voice: {line}");
    }
}

/// On or off from now on, without a word.
pub fn set(on: bool) {
    ON.store(on, Ordering::SeqCst);
    if !on {
        stop();
    }
}

/// "… and speak the answer": the next one is said, also with the setting off.
pub fn say_next() {
    NEXT.store(true, Ordering::SeqCst);
}

/// Says an answer, as Settings has it. Returns at once.
pub fn say(text: &str) {
    if NEXT.swap(false, Ordering::SeqCst) || ON.load(Ordering::SeqCst) {
        say_now(text);
    } else {
        stop();
    }
}

/// Says it, whatever the setting.
pub fn say_now(text: &str) {
    stop();
    let text = text.trim();
    if text.is_empty() || VOICE.get().is_none() {
        return;
    }
    let number = NOW.load(Ordering::SeqCst);
    let request = json!({"op": "say", "say": number, "text": text});
    tauri::async_runtime::spawn(async move {
        let Some(voice) = VOICE.get() else { return };
        let other = || NOW.load(Ordering::SeqCst) != number;
        match voice.service.ask_within(request, Duration::from_secs(300), &other).await {
            Ok(reply) if reply["error"].is_string() => note(reply["error"].as_str().unwrap_or_default()),
            Ok(reply) => match (reply["language"].as_str(), reply["parts"].as_array()) {
                (Some("en"), _) => end(number),
                (Some(language), Some(parts)) => {
                    for words in parts.iter().filter_map(Value::as_str) {
                        if other() {
                            break;
                        }
                        if let Err(problem) = sarvam(number, words, language).await {
                            note(&problem);
                            break;
                        }
                    }
                    end(number);
                }
                _ => {}
            },
            Err(AskError::Failed(problem)) => note(&problem),
            Err(AskError::TimedOut) => note("the voice took too long"),
            Err(AskError::Stopped) => {}
        }
    });
}

/// Quiet, at once.
pub fn stop() {
    NOW.fetch_add(1, Ordering::SeqCst);
    let was = PLAYING.lock().unwrap().take();
    if was.is_some() {
        if let Some(voice) = VOICE.get() {
            voice.service.tell(&json!({"op": "hush"}));
        }
    }
}

/// Murmur closes.
pub fn quit() {
    stop();
    if let Some(voice) = VOICE.get() {
        voice.service.stop();
    }
}

/// The helper's sound, as it's made.
fn event(event: Value) {
    if event["event"] != "sound" {
        return;
    }
    let (Some(number), Some(pcm)) = (event["say"].as_u64(), event["pcm"].as_str()) else { return };
    match base64(pcm) {
        Some(bytes) => play(number, &samples(&bytes)),
        None => note("the helper's sound couldn't be read"),
    }
}

/// Plays samples of answer `number`, after those before them. The first start the sound.
fn play(number: u64, samples: &[f32]) {
    let mut playing = PLAYING.lock().unwrap();
    if NOW.load(Ordering::SeqCst) != number || samples.is_empty() {
        return;
    }
    if playing.as_ref().is_none_or(|(which, _)| *which != number) {
        match Player::start() {
            Ok(player) => *playing = Some((number, player)),
            Err(problem) => {
                note(&problem);
                NOW.fetch_add(1, Ordering::SeqCst); // no speakers: the rest isn't tried
                return;
            }
        }
    }
    if let Some((_, player)) = playing.as_ref() {
        player.add(samples);
    }
}

/// All of answer `number` was handed over: the speakers are let go once it's been heard.
fn end(number: u64) {
    let left = match PLAYING.lock().unwrap().as_ref() {
        Some((which, player)) if *which == number => player.left(),
        _ => return,
    };
    std::thread::spawn(move || {
        std::thread::sleep(left + Duration::from_millis(400));
        let mut playing = PLAYING.lock().unwrap();
        if playing.as_ref().is_some_and(|(which, _)| *which == number) {
            *playing = None;
        }
    });
}

/// Sarvam's voice (Bulbul) with your key, played from the first piece on. Hindi in English letters goes as it is.
async fn sarvam(number: u64, words: &str, language: &str) -> Result<(), String> {
    let key = ai::keys::get("sarvam").filter(|key| !key.trim().is_empty())
        .ok_or("no Sarvam key, so an answer in an Indian language is only shown")?;
    let body = json!({
        "text": words, "language_code": format!("{language}-IN"), "model": "bulbul:v3",
        "speaker": "priya", "speech_sample_rate": RATE, "output_audio_codec": "linear16", "enable_preprocessing": true,
    });
    let mut response = ai::client().post(SARVAM).header("api-subscription-key", key.trim()).json(&body)
        .timeout(Duration::from_secs(300)).send().await.map_err(|_| "couldn't reach Sarvam's voice".to_string())?;
    if !response.status().is_success() {
        return Err(format!("Sarvam's voice answered {}", response.status().as_u16()));
    }
    let (mut waiting, mut first): (Vec<u8>, bool) = (Vec::new(), true);
    while let Some(piece) = response.chunk().await.map_err(|_| "Sarvam's voice stopped partway".to_string())? {
        if NOW.load(Ordering::SeqCst) != number {
            return Ok(());
        }
        waiting.extend_from_slice(&piece);
        // A quarter of a second first, so the next piece is there in time.
        if first && waiting.len() < RATE as usize / 2 {
            continue;
        }
        if first {
            first = false;
            without_header(&mut waiting);
        }
        let whole = waiting.len() / 2 * 2;
        play(number, &samples(&waiting[..whole]));
        waiting.drain(..whole);
    }
    if first {
        without_header(&mut waiting);
    }
    play(number, &samples(&waiting));
    Ok(())
}

/// A WAV's header, should there be one, is no sound.
fn without_header(bytes: &mut Vec<u8>) {
    if bytes.starts_with(b"RIFF") && bytes.len() > 44 {
        bytes.drain(..44);
    }
}

fn samples(bytes: &[u8]) -> Vec<f32> {
    bytes.chunks_exact(2).map(|b| f32::from(i16::from_le_bytes([b[0], b[1]])) / 32_768.0).collect()
}

fn base64(text: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(text.len() / 4 * 3);
    let (mut bits, mut count) = (0u32, 0);
    for byte in text.bytes().filter(|b| *b != b'=') {
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        bits = bits << 6 | u32::from(value);
        count += 6;
        if count >= 8 {
            count -= 8;
            out.push((bits >> count) as u8);
        }
    }
    Some(out)
}

/// The speakers while an answer is said, on a thread of their own (cpal's streams aren't sent between threads on every
/// system). Dropped, they're let go.
struct Player {
    queue: Arc<Mutex<VecDeque<f32>>>,
    fit: Mutex<Fit>,
    rate: u32,
    _stop: std::sync::mpsc::Sender<()>,
}

impl Player {
    fn start() -> Result<Player, String> {
        let queue: Arc<Mutex<VecDeque<f32>>> = Arc::default();
        let (stop, stopped) = std::sync::mpsc::channel::<()>();
        let (ready, opened) = std::sync::mpsc::channel::<Result<u32, String>>();
        let plays = queue.clone();
        std::thread::Builder::new().name("murmur-voice".into()).spawn(move || {
            let stream = match open(plays) {
                Ok((stream, rate)) => {
                    let _ = ready.send(Ok(rate));
                    stream
                }
                Err(error) => {
                    let _ = ready.send(Err(error));
                    return;
                }
            };
            let _ = stopped.recv(); // until the Player is dropped
            drop(stream);
        }).map_err(|error| format!("can't start the voice's thread: {error}"))?;
        let rate = opened.recv_timeout(Duration::from_secs(3)).map_err(|_| "the speakers didn't answer".to_string())??;
        Ok(Player { queue, fit: Mutex::new(Fit::new(RATE, rate)), rate, _stop: stop })
    }

    fn add(&self, samples: &[f32]) {
        let fitted = self.fit.lock().unwrap().add(samples);
        self.queue.lock().unwrap().extend(fitted);
    }

    fn left(&self) -> Duration {
        Duration::from_secs_f64(self.queue.lock().unwrap().len() as f64 / f64::from(self.rate))
    }
}

fn open(queue: Arc<Mutex<VecDeque<f32>>>) -> Result<(cpal::Stream, u32), String> {
    let device = cpal::default_host().default_output_device().ok_or("there are no speakers")?;
    let config = device.default_output_config().map_err(|error| format!("the speakers can't be used: {error}"))?;
    let (channels, rate, format) = (config.channels() as usize, config.sample_rate(), config.sample_format());
    let config: cpal::StreamConfig = config.into();
    let failed = |error: cpal::Error| note(&format!("the speakers: {error}"));
    // One value a frame, the same on every channel; silence when nothing is waiting.
    let next = move |frames: usize| -> Vec<f32> {
        let mut queue = queue.lock().unwrap();
        (0..frames).map(|_| queue.pop_front().unwrap_or(0.0)).collect()
    };
    macro_rules! stream {
        ($kind:ty, $make:expr) => {
            device.build_output_stream(config.clone(), move |data: &mut [$kind], _: &_| {
                let values = next(data.len() / channels.max(1));
                for (frame, value) in data.chunks_mut(channels.max(1)).zip(values) {
                    frame.fill($make(value.clamp(-1.0, 1.0)));
                }
            }, failed, None)
        };
    }
    let stream = match format {
        cpal::SampleFormat::F32 => stream!(f32, |v: f32| v),
        cpal::SampleFormat::I16 => stream!(i16, |v: f32| (v * 32_767.0) as i16),
        cpal::SampleFormat::U16 => stream!(u16, |v: f32| ((v + 1.0) * 32_767.5) as u16),
        cpal::SampleFormat::I32 => stream!(i32, |v: f32| (f64::from(v) * 2_147_483_647.0) as i32),
        other => return Err(format!("the speakers play in a format Murmur doesn't write ({other})")),
    }.map_err(|error| format!("can't open the speakers: {error}"))?;
    stream.play().map_err(|error| format!("can't start the speakers: {error}"))?;
    Ok((stream, rate))
}

/// Samples of one rate as samples of another, piece by piece without a seam: a curve through the four around each point.
struct Fit {
    step: f64,
    /// The last three samples of the piece before, then this one's.
    held: Vec<f32>,
    /// Where the next output lies in `held`, from its second sample on.
    at: f64,
}

impl Fit {
    fn new(from: u32, to: u32) -> Fit {
        Fit { step: f64::from(from) / f64::from(to.max(1)), held: vec![0.0; 3], at: 1.0 }
    }

    fn add(&mut self, samples: &[f32]) -> Vec<f32> {
        self.held.extend_from_slice(samples);
        let mut out = Vec::with_capacity((samples.len() as f64 / self.step) as usize + 2);
        while (self.at as usize) + 2 < self.held.len() {
            let i = self.at as usize;
            let t = (self.at - i as f64) as f32;
            let (a, b, c, d) = (self.held[i - 1], self.held[i], self.held[i + 1], self.held[i + 2]);
            out.push(b + 0.5 * t * (c - a + t * (2.0 * a - 5.0 * b + 4.0 * c - d + t * (3.0 * (b - c) + d - a))));
            self.at += self.step;
        }
        let gone = (self.at as usize - 1).min(self.held.len());
        self.held.drain(..gone);
        self.at -= gone as f64;
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sound_arrives_whole() {
        assert_eq!(base64("AAD/f/+A").unwrap(), [0, 0, 0xFF, 0x7F, 0xFF, 0x80]);
        assert_eq!(base64("AA==").unwrap(), [0]);
        assert!(base64("a b").is_none());
        let heard = samples(&[0, 0, 0xFF, 0x7F, 0, 0x80]);
        assert!(heard[0] == 0.0 && heard[1] > 0.999 && heard[2] == -1.0);
        let mut wav = b"RIFF".to_vec();
        wav.resize(46, 1);
        without_header(&mut wav);
        assert_eq!(wav, [1, 1]);
    }

    #[test]
    fn another_rate_keeps_length_and_shape_across_pieces() {
        let wave = |i: usize, rate: f64| (i as f64 / rate * 440.0 * std::f64::consts::TAU).sin() as f32;
        for rate in [48_000u32, 44_100, 16_000, 24_000] {
            let input: Vec<f32> = (0..24_000).map(|i| wave(i, 24_000.0)).collect();
            let mut fit = Fit::new(24_000, rate);
            let out: Vec<f32> = input.chunks(777).flat_map(|piece| fit.add(piece)).collect();
            assert!((out.len() as i64 - i64::from(rate)).abs() < 8, "{rate}: {}", out.len());
            // Two samples late: the curve needs what comes after.
            let late = 2.0 * f64::from(rate) / 24_000.0;
            let worst = (200..out.len()).map(|i| {
                let expected = ((i as f64 - late) / f64::from(rate) * 440.0 * std::f64::consts::TAU).sin() as f32;
                (out[i] - expected).abs()
            }).fold(0.0, f32::max);
            assert!(worst < 0.01, "{rate}: {worst}");
        }
    }
}
