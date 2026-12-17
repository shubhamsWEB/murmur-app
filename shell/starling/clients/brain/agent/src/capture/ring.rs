//! Port of src/starling/capture/ring.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Thread-safe ring buffer of timestamped frames with async waiting.
//!
//! Share it as `Arc<FrameRing>`: every method takes `&self`, a push from any thread wakes every reader, and a
//! reader registers for the wake-up under the same lock it scans with, so no frame can arrive in the gap. The
//! frames handed out are clones sharing the ring's `meta` tables (Python hands out the same objects), so an
//! in-place meta update followed by [`FrameRing::notify`] is seen by every holder.

use std::collections::VecDeque;
use std::sync::{Mutex, MutexGuard};
use std::time::Duration;

use serde_json::Value;
use tokio::sync::Notify;
use tokio::time::Instant;

use crate::types::Frame;

#[derive(Debug)]
struct Inner {
    frames: VecDeque<Frame>,
    maxlen: usize,
    seq: i64,
    last_changed_t: Option<f64>,
    // Counts frames marked changed. Unlike last_changed_t it never ties
    // with a clock reading taken just before (coarse clocks on Windows).
    changes: i64,
}

#[derive(Debug)]
pub struct FrameRing {
    inner: Mutex<Inner>,
    waiters: Notify,
}

impl Default for FrameRing {
    fn default() -> Self {
        FrameRing::new(8)
    }
}

impl FrameRing {
    pub fn new(size: usize) -> FrameRing {
        FrameRing {
            inner: Mutex::new(Inner {
                frames: VecDeque::with_capacity(size.min(64)),
                maxlen: size,
                seq: 0,
                last_changed_t: None,
                changes: 0,
            }),
            waiters: Notify::new(),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Keep `frame` (the oldest falls out when full) with the next sequence number, or `seq`; returns it as kept.
    pub fn push(&self, mut frame: Frame, seq: Option<i64>) -> Frame {
        {
            let mut g = self.lock();
            g.seq = seq.unwrap_or(g.seq + 1);
            frame.seq = g.seq;
            if g.maxlen > 0 {
                if g.frames.len() == g.maxlen {
                    g.frames.pop_front();
                }
                g.frames.push_back(frame.clone());
            }
            if frame.changed {
                g.last_changed_t = Some(frame.t);
                g.changes += 1;
            }
        }
        // Coalesce a burst until each reader has rescanned the ring.
        self.waiters.notify_waiters();
        frame
    }

    /// Wake readers after a kept frame changed in place (its metadata arrived
    /// after the pixels): a predicate may match it now without a new push.
    pub fn notify(&self) {
        // Under the lock, as the Python takes its waiters: a reader between its scan and its registration
        // finishes both before this wakes it.
        drop(self.lock());
        self.waiters.notify_waiters();
    }

    /// The last `n` frames, oldest first (none for n <= 0).
    pub fn latest(&self, n: i64) -> Vec<Frame> {
        let g = self.lock();
        if n <= 0 {
            return vec![];
        }
        let n = usize::try_from(n).unwrap_or(usize::MAX).min(g.frames.len());
        g.frames.iter().skip(g.frames.len() - n).cloned().collect()
    }

    pub fn newest(&self) -> Option<Frame> {
        self.lock().frames.back().cloned()
    }

    pub fn seq(&self) -> i64 {
        self.lock().seq
    }

    pub fn last_changed_t(&self) -> Option<f64> {
        self.lock().last_changed_t
    }

    /// Frames marked changed so far.
    pub fn changes(&self) -> i64 {
        self.lock().changes
    }

    /// First kept frame marked changed with capture time > t.
    pub fn changed_after(&self, t: f64) -> Option<Frame> {
        self.lock().frames.iter().find(|f| f.changed && f.t > t).cloned()
    }

    /// Wait for a matching frame, up to `timeout` seconds. Pass `poll` for predicates that can change without a
    /// push.
    pub async fn wait_for(&self, predicate: impl Fn(&Frame) -> bool, timeout: f64, poll: Option<f64>) -> Option<Frame> {
        enum Next<'a> {
            Found(Frame),
            TimedOut,
            Sleep(f64),
            Wait(tokio::sync::futures::Notified<'a>),
        }
        let deadline = Instant::now() + Duration::from_secs_f64(timeout.max(0.0));
        loop {
            let next = {
                let g = self.lock();
                let now = Instant::now();
                if let Some(f) = g.frames.iter().find(|f| predicate(f)) {
                    Next::Found(f.clone())
                } else if now >= deadline {
                    Next::TimedOut
                } else {
                    let remaining = (deadline - now).as_secs_f64();
                    match poll {
                        Some(p) => Next::Sleep(p.min(remaining)),
                        // Register under the scan lock so a frame cannot arrive in the gap.
                        None => Next::Wait(self.waiters.notified()),
                    }
                }
            };
            match next {
                Next::Found(f) => return Some(f),
                Next::TimedOut => return None,
                Next::Sleep(s) => tokio::time::sleep(Duration::from_secs_f64(s.max(0.0))).await,
                // A push may have won the lock just before the timeout: scan once more against the same deadline.
                Next::Wait(notified) => {
                    let _ = tokio::time::timeout_at(deadline, notified).await;
                }
            }
        }
    }

    pub async fn wait_first(&self, timeout: f64) -> Option<Frame> {
        self.wait_for(|_| true, timeout, None).await
    }

    /// First frame marked changed that shows the screen after an action.
    ///
    /// `t` is session time (for a client, when its acknowledgement arrived).
    /// With `client_t`, when the client posted the input on its own clock, a
    /// frame whose meta carries `captured` (when its pixels were captured, same
    /// clock) is judged by that instead: such a frame can reach the brain
    /// before the acknowledgement does, and one captured before the input
    /// never counts, however late it arrives.
    pub async fn wait_change_after(&self, t: f64, timeout: f64, client_t: Option<f64>) -> Option<Frame> {
        self.wait_for(|f| f.changed && shows_after(f, t, client_t), timeout, None)
            .await
    }
}

pub fn shows_after(f: &Frame, t: f64, client_t: Option<f64>) -> bool {
    let captured = f.meta.get("captured");
    if let (Some(client_t), Some(Value::Number(n))) = (client_t, captured.as_ref())
        && let Some(captured) = n.as_f64()
    {
        return captured > client_t;
    }
    f.t > t
}
