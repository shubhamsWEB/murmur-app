//! brain/stream_guard.rs (port of Starling's src/starling/brain/stream_guard.py, MIT) against the Python: every feed
//! of tests/fixtures/brain_stream_guard.json (docs/starling-port/recorders/brain_stream_guard.py), plus the guard tests
//! of Starling's tests/test_stream_repeats.py.

use starling_brain::brain::stream_guard::{MAX_PENDING, StreamGuard};
use starling_brain::providers::base::{Delta, StreamChunk};
use starling_brain::providers::fake::unreliable;
use serde_json::Value;

fn fixture() -> Value {
    let p = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/brain_stream_guard.json");
    serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
}

fn feed(g: &mut StreamGuard, c: &Value) -> String {
    match c {
        Value::String(s) => g.feed(&StreamChunk::Text(s.clone())),
        Value::Array(a) => g.feed_at(
            a[0].as_str().unwrap(),
            a[1].as_i64().unwrap(),
            a[2].as_u64().unwrap() as usize,
        ),
        _ => panic!("chunk {c}"),
    }
}

#[test]
fn every_recorded_feed_matches_the_python() {
    let fx = fixture();
    assert_eq!(fx["max_pending"].as_u64().unwrap() as usize, MAX_PENDING);
    let cases = fx["cases"].as_array().unwrap();
    assert!(cases.len() > 4000);
    for (i, case) in cases.iter().enumerate() {
        let mut g = StreamGuard::new();
        let out: Vec<String> = case["chunks"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| feed(&mut g, c))
            .collect();
        let want: Vec<String> = case["out"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        assert_eq!(out, want, "case {i}: {}", case["chunks"]);
        let s = &case["state"];
        assert_eq!(g.text(), s[0].as_str().unwrap(), "case {i} text");
        assert_eq!(g.attempt as u64, s[1].as_u64().unwrap(), "case {i} attempt");
        assert_eq!(g.repeats as u64, s[2].as_u64().unwrap(), "case {i} repeats");
        assert_eq!(g.reordered as u64, s[3].as_u64().unwrap(), "case {i} reordered");
        assert_eq!(g.restarts as u64, s[4].as_u64().unwrap(), "case {i} restarts");
        assert_eq!(g.missing() as u64, s[5].as_u64().unwrap(), "case {i} missing");
        assert_eq!(g.diverged.as_deref(), s[6].as_str(), "case {i} diverged");
    }
}

const PLAN: &str = "click 100 200\ntype \"cats\"\nclick 300 400\npress return\ndone \"searched\"\n";

fn through(chunks: &[StreamChunk]) -> (String, StreamGuard) {
    let mut g = StreamGuard::new();
    let text = chunks.iter().map(|c| g.feed(c)).collect::<String>();
    (text, g)
}

fn deltas(d: Vec<Delta>) -> Vec<StreamChunk> {
    d.into_iter().map(StreamChunk::Delta).collect()
}

#[test]
fn unreliable_delivery_comes_out_once_and_in_order() {
    for seed in 0..40 {
        let chunks = deltas(unreliable(PLAN, 4, seed, None));
        assert_ne!(chunks.iter().map(|c| c.text()).collect::<String>(), PLAN);
        let (text, g) = through(&chunks);
        assert_eq!(text, PLAN);
        assert!(g.missing() == 0 && g.diverged.is_none() && g.repeats + g.reordered > 0);
    }
}

#[test]
fn a_reply_started_over_runs_only_what_is_new() {
    for seed in 0..20 {
        let (text, g) = through(&deltas(unreliable(PLAN, 4, seed, Some(6))));
        assert_eq!(text, PLAN);
        assert!(g.restarts == 1 && g.diverged.is_none());
    }
}

#[test]
fn a_restart_with_other_lines_is_not_trusted() {
    let (text, g) = through(&deltas(vec![
        Delta::new("click 100 200\n", 0, 0),
        Delta::new("type ", 14, 0),
        Delta::new("click 999 999\n", 0, 1),
    ]));
    assert_eq!(text, "click 100 200\ntype ");
    assert!(g.diverged.unwrap().contains("different lines"));
}

#[test]
fn the_same_offset_with_other_text_is_not_trusted() {
    let (text, g) = through(&deltas(vec![
        Delta::new("click 1 1\n", 0, 0),
        Delta::new("click 2 2\n", 0, 0),
    ]));
    assert!(text == "click 1 1\n" && g.diverged.is_some());
}

#[test]
fn a_gap_that_never_fills_holds_back_what_follows() {
    let (text, g) = through(&deltas(vec![
        Delta::new("click 1 1\n", 0, 0),
        Delta::new("click 3 3\n", 20, 0),
    ]));
    assert!(text == "click 1 1\n" && g.missing() == 1);
}

#[test]
fn late_chunks_from_a_replaced_attempt_are_dropped() {
    let (text, g) = through(&deltas(vec![
        Delta::new("click 1 1\n", 0, 1),
        Delta::new("click 1 1\n", 0, 0),
    ]));
    assert!(text == "click 1 1\n" && g.repeats == 1);
}

#[test]
fn plain_text_passes_through_including_intended_repeats() {
    let (text, _) = through(&[
        StreamChunk::Text("scroll 1 1 0 300\n".into()),
        StreamChunk::Text("scroll 1 1 0 300\n".into()),
    ]);
    assert_eq!(text, "scroll 1 1 0 300\nscroll 1 1 0 300\n");
}

#[test]
fn pending_chunks_are_bounded() {
    let mut g = StreamGuard::new();
    for i in 0..300 {
        g.feed(&StreamChunk::Delta(Delta::new("x", 10 + i, 0)));
    }
    assert_eq!(g.diverged.as_deref(), Some("too many chunks out of order"));
}
