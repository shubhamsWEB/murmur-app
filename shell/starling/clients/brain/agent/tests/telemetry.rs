//! telemetry.rs held to tests/fixtures/telemetry.json (foundations-swift's recorder of Starling's
//! starling/telemetry.py, docs/starling-port/recorders/telemetry.py), plus tests/test_safety_tasks_capture.py's run
//! log test and tests/test_replay*.py's reads.

use std::sync::Arc;

use starling_brain::clock::SessionClock;
use starling_brain::telemetry::{Telemetry, dumps, float_repr, read_run};
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/telemetry.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn temp_dir(tag: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("ffb-telemetry-{}-{tag}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

fn hex(s: &str) -> Vec<u8> {
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
        .collect()
}

#[test]
fn event_lines_match() {
    let d = temp_dir("events");
    let tele = Telemetry::new(d.join("runs"), Arc::new(SessionClock::new()), Some("fixed"), true).unwrap();
    let mut want = vec![];
    for e in fixture()["events"].as_array().unwrap() {
        let fields: Vec<(String, Value)> = e["fields"]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| (p[0].as_str().unwrap().to_string(), p[1].clone()))
            .collect();
        // NaN and infinities have no JSON value to hand the port (the recorder wrote them as their repr).
        if fields.iter().any(|(_, v)| matches!(v.as_str(), Some("nan" | "inf"))) {
            continue;
        }
        let refs: Vec<(&str, Value)> = fields.iter().map(|(k, v)| (k.as_str(), v.clone())).collect();
        tele.event_at(e["t"].as_f64().unwrap(), e["type"].as_str().unwrap(), &refs);
        want.push(e["line"].as_str().unwrap().to_string());
    }
    tele.close();
    let text = std::fs::read_to_string(d.join("runs").join("fixed.jsonl")).unwrap();
    let got: Vec<&str> = text.lines().collect();
    assert_eq!(got.len(), want.len());
    for (g, w) in got.iter().zip(&want) {
        if g != w {
            // Objects nested in a field keep serde_json's (sorted) key order, Python's keep insertion order:
            // the same values, and the top-level order (t, type, fields) is the Python's.
            let (gv, wv): (Value, Value) = (serde_json::from_str(g).unwrap(), serde_json::from_str(w).unwrap());
            assert_eq!(gv, wv, "{g}");
            assert!(wv.as_object().unwrap().values().any(|v| v.is_object()), "{g} vs {w}");
        }
    }
    assert!(want.len() >= 7);
    let _ = std::fs::remove_dir_all(&d);
}

/// Python's json reads NaN, and so does the port; a serde_json value has no NaN, so it is held as null.
const NAN_RUN: &str = "{\"type\": \"\\u00e9\", \"v\": NaN}\n";

/// A record as Python's json reads it, held as the port holds it (NaN as null).
fn py_record(text: &str) -> Value {
    starling_brain::providers::pyjson::to_value(&starling_brain::providers::pyjson::loads(text).unwrap())
}

#[test]
fn read_run_matches() {
    let d = temp_dir("reads");
    std::fs::create_dir_all(&d).unwrap();
    let mut nan_runs = 0;
    for (i, c) in fixture()["read_run"].as_array().unwrap().iter().enumerate() {
        let raw = hex(c["hex"].as_str().unwrap());
        let p = d.join(format!("run{i}.jsonl"));
        std::fs::write(&p, &raw).unwrap();
        let got = read_run(&p);
        if String::from_utf8_lossy(&raw) == NAN_RUN {
            let got: Vec<Value> = got.unwrap().into_iter().map(Value::Object).collect();
            assert_eq!(got, vec![json!({"type": "\u{e9}", "v": null})]);
            nan_runs += 1;
            continue;
        }
        match (got, c.get("records")) {
            (Ok(recs), Some(want)) => {
                let want: Vec<Value> = want
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|r| py_record(r.as_str().unwrap()))
                    .collect();
                let got: Vec<Value> = recs.into_iter().map(Value::Object).collect();
                assert_eq!(got, want, "{:?}", String::from_utf8_lossy(&raw));
            }
            (Err(starling_brain::telemetry::ReadRunError::Record(e)), None) => {
                assert_eq!(json!(e.to_string()), c["error"], "{:?}", String::from_utf8_lossy(&raw));
                assert_eq!(
                    json!(e.unterminated),
                    c["unterminated"],
                    "{:?}",
                    String::from_utf8_lossy(&raw)
                );
            }
            (got, _) => panic!("{:?}: {got:?} vs {c}", String::from_utf8_lossy(&raw)),
        }
    }
    assert_eq!(nan_runs, 1);
    let _ = std::fs::remove_dir_all(&d);
}

#[cfg(unix)]
#[test]
fn test_run_logs_are_owner_only() {
    use std::os::unix::fs::PermissionsExt;
    let d = temp_dir("owner");
    let t = Telemetry::new(d.join("runs"), Arc::new(SessionClock::new()), None, true).unwrap();
    t.event("x", &[("text", json!("typed secret"))]);
    t.close();
    let mode = |p: &std::path::Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&d.join("runs")), 0o700);
    let path = t.path.clone().unwrap();
    assert_eq!(mode(&path), 0o600);
    assert_eq!(read_run(&path).unwrap()[0]["text"], json!("typed secret"));
    // session ids: %Y%m%d-%H%M%S- and six hex digits
    let id = &t.session_id;
    assert!(
        id.len() == 22 && id.as_bytes()[8] == b'-' && id.as_bytes()[15] == b'-',
        "{id}"
    );
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn disabled_telemetry_writes_nothing() {
    let t = Telemetry::new(temp_dir("off"), Arc::new(SessionClock::new()), Some("x"), false).unwrap();
    t.event("x", &[]);
    assert!(t.path.is_none());
    assert!(!temp_dir("off").exists());
}

#[test]
fn python_float_and_json_text() {
    for (x, want) in [
        (0.0, "0.0"),
        (-0.0, "-0.0"),
        (1.0, "1.0"),
        (0.1, "0.1"),
        (1e16, "1e+16"),
        (1e15, "1000000000000000.0"),
        (123456.789, "123456.789"),
        (0.0001, "0.0001"),
        (0.00001, "1e-05"),
        (1.5e-7, "1.5e-07"),
        (2.5e300, "2.5e+300"),
        (f64::INFINITY, "inf"),
    ] {
        assert_eq!(float_repr(x), want);
    }
    assert_eq!(
        dumps(&json!({"a": [1, 2.5, "é😀\u{7f}\n"], "b": null, "c": {}})),
        "{\"a\": [1, 2.5, \"\\u00e9\\ud83d\\ude00\\u007f\\n\"], \"b\": null, \"c\": {}}"
    );
}

// tests/test_replay_bom.py, tests/test_replay_tail.py: what read_run and iter_run give the replay command (the
// command's own output belongs to the CLI).

const BOM: &[u8] = b"\xef\xbb\xbf";

fn write_run(tag: &str, bytes: &[u8]) -> std::path::PathBuf {
    let d = temp_dir(tag);
    std::fs::create_dir_all(&d).unwrap();
    let p = d.join("run.jsonl");
    std::fs::write(&p, bytes).unwrap();
    p
}

/// iter_run's records, then its error (line, text, unterminated) if it stops at one.
#[allow(clippy::type_complexity)]
fn iterate(p: &std::path::Path) -> (Vec<Value>, Option<(String, bool)>) {
    let mut records = vec![];
    for item in starling_brain::telemetry::iter_run(p).unwrap() {
        match item {
            Ok(m) => records.push(Value::Object(m)),
            Err(e) => return (records, Some((e.to_string(), e.unterminated))),
        }
    }
    (records, None)
}

#[test]
fn test_replay_accepts_powershell_utf8_without_changing_event_text() {
    let log = "{\"type\":\"session\",\"provider\":\"fake:demo\"}\r\n{\"type\":\"run_done\",\"t\":1,\"status\":\"done\",\"summary\":\"caf\u{e9}\u{feff}!\"}";
    for prefix in [&b""[..], BOM] {
        let p = write_run("bom-ok", &[prefix, log.as_bytes()].concat());
        let events = read_run(&p).unwrap();
        assert_eq!(events[1]["summary"], "caf\u{e9}\u{feff}!");
    }
}

#[test]
fn test_replay_rejects_a_bom_anywhere_but_byte_zero() {
    for (prefix, line) in [(BOM, 1), (&b" "[..], 1), (&b"\n"[..], 2)] {
        let p = write_run("bom-bad", &[prefix, BOM, b"{\"type\":\"session\"}\n"].concat());
        let (records, error) = iterate(&p);
        assert!(records.is_empty());
        assert_eq!(error, Some((format!("line {line}: invalid JSON record"), false)));
    }
}

#[test]
fn test_replay_bom_before_blank_line_preserves_partial_tail_diagnostic() {
    let p = write_run(
        "bom-tail",
        &[
            BOM,
            b"\r\n{\"type\":\"session\",\"provider\":\"fake:demo\"}\r\n{\"type\":\"\xe2\x82",
        ]
        .concat(),
    );
    let (records, error) = iterate(&p);
    assert_eq!(records, vec![json!({"type": "session", "provider": "fake:demo"})]);
    // unterminated: the replay command shows the complete records only.
    assert_eq!(error, Some(("line 3: invalid UTF-8".to_string(), true)));
}

fn log_lines(events: &[Value]) -> Vec<u8> {
    events
        .iter()
        .map(|e| format!("{}\n", dumps(e)))
        .collect::<String>()
        .into_bytes()
}

#[test]
fn test_replay_shows_timings_before_an_incomplete_final_record() {
    let timing = starling_brain::clock::ActionTiming {
        frame_t: Some(0.0),
        dispatched_t: Some(0.4),
        ..starling_brain::clock::ActionTiming::new(1, 1, "say \"hello\"")
    };
    let mut timing_event = serde_json::Map::new();
    timing_event.insert("t".into(), json!(0.4));
    timing_event.insert("type".into(), json!("timing"));
    let Value::Object(fields) = timing.to_dict() else {
        panic!()
    };
    timing_event.extend(fields);
    let head = log_lines(&[
        json!({"t": 0, "type": "session", "provider": "fake:offline"}),
        Value::Object(timing_event),
    ]);
    for tail in [
        &b"{\"type\": \"run_done\", \"summary\": \"truncated"[..],
        b"{\"type\": \"run_done\", \"summary\": \"\xe2\x82",
    ] {
        let p = write_run("tail", &[&head[..], tail].concat());
        let (records, error) = iterate(&p);
        assert_eq!(records.len(), 2);
        assert_eq!(records[0]["provider"], "fake:offline");
        assert_eq!(records[1]["command"], "say \"hello\"");
        let (text, unterminated) = error.unwrap();
        assert!(text.starts_with("line 3: "), "{text}");
        assert!(unterminated);
    }
}

#[test]
fn test_replay_reports_other_malformed_records_without_a_traceback() {
    for tail in [
        &b"{\"type\": \"run_done\"\n"[..],
        b"[\"not an event\"]\n",
        b"{\"type\": \"unclosed\"\n{\"type\": \"session\"}\n",
        b"{\"type\": \"run_done\", \"summary\": \"\xe2\x82\n",
        b"\xff",
    ] {
        let p = write_run(
            "malformed",
            &[&log_lines(&[json!({"type": "session"})])[..], tail].concat(),
        );
        let (records, error) = iterate(&p);
        assert_eq!(records.len(), 1);
        let (text, unterminated) = error.unwrap();
        assert!(text.starts_with("line 2: "), "{text}");
        // Not an interrupted final write: the replay command says it cannot replay.
        assert!(!unterminated, "{text}");
    }
}

#[test]
fn test_replay_accepts_a_valid_final_record_without_newline() {
    let p = write_run(
        "no-newline",
        b"{\"t\":1,\"type\":\"run_done\",\"status\":\"done\",\"summary\":\"complete\"}",
    );
    let events = read_run(&p).unwrap();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["summary"], "complete");
}

#[test]
fn test_read_run_remains_strict_for_benchmark_callers() {
    let p = write_run(
        "strict",
        &[&log_lines(&[json!({"type": "session"})])[..], b"{\"type\":"].concat(),
    );
    let err = read_run(&p).unwrap_err();
    assert!(err.to_string().contains("line 2"), "{err}");
}
