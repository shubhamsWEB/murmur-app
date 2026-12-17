//! Port of src/starling/brain/stream_guard.py (Starling @ e369e3e, MIT): run each streamed line once.
//!
//! A planner's reply reaches the brain as text deltas, and the brain runs each command line as soon as it is
//! complete. Transports can hand over the same text twice: a chunk delivered again, chunks out of order, a reconnect
//! or a retried turn that starts the reply over. Without a guard the parser would see `click 10 20` twice and click
//! twice.
//!
//! Providers that can see repeats yield `Delta`s (text plus its offset in the reply and the attempt it belongs to).
//! `StreamGuard` turns them back into the reply's text, in order and once:
//!
//! - a chunk the brain already has (same offset, same text) is dropped;
//! - a chunk that arrives ahead of a gap waits until the gap is filled;
//! - a new attempt passes on only the text beyond what already ran, after checking that it starts with that text. A
//!   new attempt that disagrees with lines that already ran is a different plan: the guard says so (`diverged`) and
//!   the turn stops, so the planner looks at the screen again instead of running half of two plans.
//!
//! Plain text deltas carry no position and pass through unchanged: the model may write the same line twice on
//! purpose (scroll down, then scroll down).
//!
//! Offsets and lengths are counted in code points, as Python counts a `str`.

use std::collections::BTreeMap;

use crate::providers::base::StreamChunk;

/// Chunks waiting for a gap; beyond this the stream is broken.
pub const MAX_PENDING: usize = 256;

const DIFFERENT_TEXT: &str = "the same part of the reply arrived with different text";
const STARTED_OVER: &str = "the model started its reply over with different lines";

#[derive(Debug, Clone, Default)]
pub struct StreamGuard {
    /// What was passed on: the reply as the parser sees it (code points).
    text: Vec<char>,
    pub attempt: usize,
    /// This attempt's text, contiguous from offset 0.
    got: Vec<char>,
    /// offset -> text, ahead of a gap (Python's dict keeps insertion order; only `sorted` reads it).
    pending: BTreeMap<usize, Vec<char>>,
    /// Chunks dropped as already seen.
    pub repeats: usize,
    /// Chunks that waited for an earlier one.
    pub reordered: usize,
    /// Attempts after the first.
    pub restarts: usize,
    /// Why the stream cannot be trusted.
    pub diverged: Option<String>,
}

impl StreamGuard {
    pub fn new() -> StreamGuard {
        StreamGuard::default()
    }

    /// `text`: what was passed on so far.
    pub fn text(&self) -> String {
        self.text.iter().collect()
    }

    /// Chunks still waiting for a gap that was never filled.
    pub fn missing(&self) -> usize {
        self.pending.len()
    }

    /// The new text to pass on ("" when the chunk adds nothing yet).
    pub fn feed(&mut self, chunk: &StreamChunk) -> String {
        if self.diverged.is_some() {
            return String::new();
        }
        let d = match chunk {
            StreamChunk::Text(t) => {
                self.got.extend(t.chars());
                return self.emit();
            }
            StreamChunk::Delta(d) => d,
        };
        self.feed_at(&d.text, d.offset as i64, d.attempt)
    }

    /// `feed(Delta(text, offset, attempt))`, with Python's signed offset (a negative one stops the stream).
    pub fn feed_at(&mut self, text: &str, offset: i64, attempt: usize) -> String {
        if self.diverged.is_some() {
            return String::new();
        }
        if attempt < self.attempt {
            self.repeats += 1; // a late chunk from an attempt that was replaced
            return String::new();
        }
        if attempt > self.attempt {
            self.attempt = attempt;
            self.restarts += 1;
            self.got.clear();
            self.pending.clear();
        }
        if offset < 0 {
            return self.stop("a chunk with a negative offset");
        }
        let o = offset as usize;
        let s: Vec<char> = text.chars().collect();
        let end = o + s.len();
        let have = self.got.len();
        if end <= have {
            if self.got[o..end] != s[..] {
                return self.stop(DIFFERENT_TEXT);
            }
            self.repeats += 1;
            return String::new();
        }
        if o > have {
            if let Some(p) = self.pending.get(&o) {
                if *p != s {
                    return self.stop(DIFFERENT_TEXT);
                }
                self.repeats += 1;
                return String::new();
            }
            if self.pending.len() >= MAX_PENDING {
                return self.stop("too many chunks out of order");
            }
            self.pending.insert(o, s);
            self.reordered += 1;
            return String::new();
        }
        if self.got[o..] != s[..have - o] {
            return self.stop(DIFFERENT_TEXT);
        }
        self.got.extend_from_slice(&s[have - o..]);
        self.drain();
        self.emit()
    }

    fn drain(&mut self) {
        while !self.pending.is_empty() {
            let have = self.got.len();
            let ready: Vec<usize> = self.pending.keys().copied().filter(|&o| o <= have).collect();
            if ready.is_empty() {
                return;
            }
            for o in ready {
                let s = self.pending.remove(&o).unwrap_or_default();
                let n = self.got.len();
                if o + s.len() <= n {
                    if self.got[o..o + s.len()] != s[..] {
                        self.stop(DIFFERENT_TEXT);
                        return;
                    }
                    continue;
                }
                if self.got[o..] != s[..n - o] {
                    self.stop(DIFFERENT_TEXT);
                    return;
                }
                self.got.extend_from_slice(&s[n - o..]);
            }
        }
    }

    /// The part of this attempt beyond what already ran, once this attempt agrees with everything that ran.
    fn emit(&mut self) -> String {
        if self.diverged.is_some() {
            return String::new();
        }
        let n = self.text.len();
        if self.got.len() <= n {
            if self.text[..self.got.len()] != self.got[..] {
                return self.stop(STARTED_OVER);
            }
            return String::new();
        }
        if self.got[..n] != self.text[..] {
            return self.stop(STARTED_OVER);
        }
        let new: String = self.got[n..].iter().collect();
        self.text = self.got.clone();
        new
    }

    fn stop(&mut self, why: &str) -> String {
        self.diverged = Some(why.to_string());
        self.pending.clear();
        String::new()
    }
}
