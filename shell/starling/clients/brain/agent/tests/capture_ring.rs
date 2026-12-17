//! capture/ring.rs held to tests/fixtures/capture_ring.json (docs/starling-port/recorders/capture_ring.py, from
//! Starling's starling/capture/ring.py), plus tests/test_frame_notifications.py, test_frame_wait_budget.py,
//! test_settle_race.py's shows_after rules and test_safety_tasks_capture.py's ring test.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use starling_brain::capture::ring::{FrameRing, shows_after};
use starling_brain::types::Frame;
use serde_json::{Map, Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/capture_ring.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn frame(t: f64) -> Frame {
    Frame::new(Vec::new(), 1, 1, t)
}

#[test]
fn shows_after_matches() {
    for c in fixture()["shows_after"].as_array().unwrap() {
        let f =
            frame(c["frame_t"].as_f64().unwrap()).with_meta(c["meta"].as_object().cloned().unwrap_or_else(Map::new));
        let got = shows_after(&f, c["t"].as_f64().unwrap(), c["client_t"].as_f64());
        assert_eq!(json!(got), c["out"], "{c}");
    }
}

#[test]
fn ring_scripts_match() {
    for s in fixture()["scripts"].as_array().unwrap() {
        let ring = FrameRing::new(s["size"].as_u64().unwrap() as usize);
        for st in s["steps"].as_array().unwrap() {
            let p = &st["push"];
            let f = ring.push(
                frame(p[0].as_f64().unwrap()).with_changed(p[1].as_bool().unwrap()),
                p[2].as_i64(),
            );
            assert_eq!(json!(f.seq), st["pushed_seq"]);
            let frames: Vec<Value> = ring
                .latest(1 << 16)
                .iter()
                .map(|f| json!([f.seq, f.t, f.changed]))
                .collect();
            let state = json!({
                "seq": ring.seq(), "changes": ring.changes(), "last_changed_t": ring.last_changed_t(),
                "frames": frames, "newest": ring.newest().map(|f| f.seq),
            });
            assert_eq!(state, st["state"], "{s}");
            for (n, want) in st["latest"].as_object().unwrap() {
                let got: Vec<i64> = ring.latest(n.parse().unwrap()).iter().map(|f| f.seq).collect();
                assert_eq!(json!(got), *want, "latest({n})");
            }
            for (a, want) in st["changed_after"].as_object().unwrap() {
                let got = ring.changed_after(a.parse().unwrap()).map(|f| f.seq);
                assert_eq!(json!(got), *want, "changed_after({a})");
            }
        }
    }
}

#[tokio::test]
async fn test_ring_wait_for_change() {
    let ring = Arc::new(FrameRing::new(4));
    ring.push(frame(1.0), None);
    assert!(ring.wait_change_after(1.0, 0.05, None).await.is_none());
    let r = ring.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(30)).await;
        r.push(frame(2.0), None);
    });
    let f = ring.wait_change_after(1.0, 1.0, None).await.unwrap();
    assert!(f.t == 2.0 && f.seq == 2);
}

#[tokio::test(start_paused = true)]
async fn test_default_wait_wakes_on_push_without_a_poll_timer() {
    let ring = Arc::new(FrameRing::default());
    let r = ring.clone();
    let reader = tokio::spawn(async move { r.wait_first(60.0).await });
    tokio::task::yield_now().await;
    let pushed = ring.push(frame(1.0), None);
    let start = tokio::time::Instant::now();
    let got = tokio::time::timeout(Duration::from_secs(5), reader)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    // Woken by the push, not by a timer: no virtual time passed.
    assert_eq!(start.elapsed(), Duration::ZERO);
    assert_eq!(got, pushed);
    assert_eq!(ring.wait_first(0.0).await.unwrap(), pushed);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn test_capture_thread_wakes_readers_and_each_rechecks_its_predicate() {
    let ring = Arc::new(FrameRing::default());
    let seen = Arc::new(AtomicBool::new(false));
    let (r1, r2, s) = (ring.clone(), ring.clone(), seen.clone());
    let first = tokio::spawn(async move { r1.wait_first(60.0).await });
    let change = tokio::spawn(async move {
        r2.wait_for(
            |f| {
                s.store(true, Ordering::SeqCst);
                f.changed
            },
            60.0,
            None,
        )
        .await
    });
    tokio::time::sleep(Duration::from_millis(20)).await;
    let r = ring.clone();
    let heartbeat = std::thread::spawn(move || r.push(frame(1.0).with_changed(false), None))
        .join()
        .unwrap();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(5), first)
            .await
            .unwrap()
            .unwrap()
            .unwrap(),
        heartbeat
    );
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert!(seen.load(Ordering::SeqCst));
    assert!(!change.is_finished());
    let r = ring.clone();
    let new = std::thread::spawn(move || r.push(frame(2.0), None)).join().unwrap();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(5), change)
            .await
            .unwrap()
            .unwrap()
            .unwrap(),
        new
    );
    assert_eq!(ring.changes(), 1);
}

#[tokio::test]
async fn test_cancel_and_timeout_detach_waiters() {
    let ring = Arc::new(FrameRing::default());
    assert!(ring.wait_first(0.01).await.is_none());
    let r = ring.clone();
    let pending = tokio::spawn(async move { r.wait_first(60.0).await });
    tokio::task::yield_now().await;
    pending.abort();
    assert!(pending.await.unwrap_err().is_cancelled());
    assert!(ring.wait_first(0.0).await.is_none());
    ring.push(frame(1.0), None); // no stale reader to wake
}

#[test]
fn test_push_wakes_waiters_on_separate_event_loops() {
    let ring = Arc::new(FrameRing::default());
    let barrier = Arc::new(std::sync::Barrier::new(3));
    let readers: Vec<_> = (0..2)
        .map(|_| {
            let (r, b) = (ring.clone(), barrier.clone());
            std::thread::spawn(move || {
                let rt = tokio::runtime::Builder::new_current_thread()
                    .enable_time()
                    .build()
                    .unwrap();
                rt.block_on(async move {
                    let wait = r.wait_first(60.0);
                    tokio::pin!(wait);
                    // Poll once so the reader is registered, then let the pusher go.
                    assert!(futures_poll_once(wait.as_mut()).await.is_none());
                    b.wait();
                    wait.await
                })
            })
        })
        .collect();
    barrier.wait();
    let f = ring.push(frame(1.0), None);
    for r in readers {
        assert_eq!(r.join().unwrap().unwrap(), f);
    }
}

/// Poll a future once: Some(output) when it finished.
async fn futures_poll_once<F: std::future::Future + Unpin>(f: F) -> Option<F::Output> {
    let mut f = f;
    std::future::poll_fn(|cx| match std::pin::Pin::new(&mut f).poll(cx) {
        std::task::Poll::Ready(v) => std::task::Poll::Ready(Some(v)),
        std::task::Poll::Pending => std::task::Poll::Ready(None),
    })
    .await
}

#[tokio::test]
async fn test_explicit_poll_rechecks_a_predicate_that_changes_without_a_push() {
    let ring = FrameRing::default();
    let f = ring.push(frame(1.0), None);
    let ready = Arc::new(AtomicBool::new(false));
    let r = ready.clone();
    tokio::spawn(async move { r.store(true, Ordering::SeqCst) });
    let got = ring.wait_for(|_| ready.load(Ordering::SeqCst), 1.0, Some(0.001)).await;
    assert_eq!(got.unwrap(), f);
}

#[tokio::test(start_paused = true)]
async fn test_notify_wakes_a_reader_whose_frame_changed_in_place() {
    let ring = Arc::new(FrameRing::default());
    let frame = ring.push(frame(1.0), None);
    let scanned = Arc::new(AtomicBool::new(false));
    let (r, s) = (ring.clone(), scanned.clone());
    let reader = tokio::spawn(async move {
        r.wait_for(
            |f| {
                s.store(true, Ordering::SeqCst);
                f.meta.get("captured") == Some(json!(2.0))
            },
            60.0,
            None,
        )
        .await
    });
    while !scanned.load(Ordering::SeqCst) {
        tokio::task::yield_now().await;
    }
    assert!(!reader.is_finished());
    frame.meta.insert("captured", json!(2.0)); // the same table the ring holds
    ring.notify();
    let start = tokio::time::Instant::now();
    let got = tokio::time::timeout(Duration::from_secs(5), reader)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(start.elapsed(), Duration::ZERO);
    assert_eq!(got.meta.get("captured"), Some(json!(2.0)));
}

#[tokio::test(start_paused = true)]
async fn test_frame_wait_uses_the_remaining_deadline_instead_of_a_full_poll() {
    let ring = FrameRing::default();
    let start = tokio::time::Instant::now();
    assert!(ring.wait_for(|_| true, 0.25, Some(1.0)).await.is_none());
    assert_eq!(start.elapsed(), Duration::from_millis(250));
}

#[test]
fn test_shows_after_rules() {
    let (ack_t, at) = (10.0, Some(1.5));
    let f = |t: f64, captured: Option<Value>| {
        let mut m = Map::new();
        if let Some(c) = captured {
            m.insert("captured".into(), c);
        }
        frame(t).with_meta(m)
    };
    assert!(shows_after(&f(9.9, Some(json!(1.6))), ack_t, at)); // beat the ack, captured after the input
    assert!(!shows_after(&f(10.5, Some(json!(1.4))), ack_t, at)); // late, but captured before the input
    assert!(shows_after(&f(10.5, None), ack_t, at) && !shows_after(&f(9.9, None), ack_t, at)); // no `captured`
    assert!(!shows_after(&f(9.9, Some(json!(1.6))), ack_t, None)); // no `at`: the ack rule
    assert!(!shows_after(&f(9.9, Some(json!(true))), ack_t, at)); // not a time
}
