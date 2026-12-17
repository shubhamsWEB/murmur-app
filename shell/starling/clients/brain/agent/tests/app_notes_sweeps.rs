//! app_notes.rs held to tests/fixtures/app_notes_sweeps.json (docs/starling-port/recorders/app_notes_sweeps.py, from
//! Starling's starling/app_notes.py, MIT): app_key, shown_name_hint, add() checks, add/remove/clear scenarios with
//! the file written after each step, and hand-written notes files read back (or refused with Python's error text).

use std::path::{Path, PathBuf};

use starling_brain::app_notes::{AppNotes, AppNotesError, FILE_NAME, app_key, shown_name_hint};
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = format!("{}/tests/fixtures/app_notes_sweeps.json", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn temp_dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("ffb-notes-sweeps-{}-{tag}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn s(v: &Value) -> &str {
    v.as_str().unwrap()
}

fn err(e: &AppNotesError, path: &Path) -> Value {
    let shown = path.display().to_string();
    json!({"error": "AppNotesError", "message": e.message.replace(&shown, "{path}")})
}

fn pairs(notes: &[(String, Vec<String>)]) -> Value {
    notes.iter().map(|(a, l)| json!([a, l])).collect()
}

/// The notes file as Python's `read_text` gives it (text mode: CRLF reads as LF).
fn file_text(path: &Path) -> Value {
    match std::fs::read_to_string(path) {
        Ok(t) => json!(t.replace("\r\n", "\n")),
        Err(_) => Value::Null,
    }
}

fn run_step(store: &AppNotes, step: &Value) -> Value {
    let step = step.as_array().unwrap();
    let arg = |i: usize| step.get(i).and_then(Value::as_str);
    let res = match s(&step[0]) {
        "add" => store.add(arg(1).unwrap(), arg(2).unwrap()).map(|(a, l)| json!([a, l])),
        "remove" => store.remove(arg(1).unwrap()).map(|r| json!(r)),
        "clear" => store.clear().map(|()| Value::Null),
        "all" => store.all().map(|n| pairs(&n)),
        "for_app" => Ok(store.for_app(arg(1)).map_or(Value::Null, |(a, l)| json!([a, l]))),
        op => panic!("{op}"),
    };
    let mut out = match res {
        Ok(v) => json!({"step": step, "result": v}),
        Err(e) => {
            let mut o = err(&e, &store.path);
            o["step"] = json!(step);
            o
        }
    };
    out["file"] = file_text(&store.path);
    out
}

#[test]
fn app_key_and_shown_name_hint() {
    let f = fixture();
    for case in f["app_key"].as_array().unwrap() {
        assert_eq!(app_key(s(&case[0])), s(&case[1]), "{case}");
    }
    for case in f["shown_name_hint"].as_array().unwrap() {
        let running: Vec<(String, String)> = case[1]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| (s(&p[0]).to_string(), s(&p[1]).to_string()))
            .collect();
        assert_eq!(json!(shown_name_hint(s(&case[0]), &running)), case[2], "{case}");
    }
}

#[test]
fn add_checks_names_and_notes() {
    let f = fixture();
    for (i, case) in f["add"].as_array().unwrap().iter().enumerate() {
        let store = AppNotes::new(temp_dir(&format!("add{i}")).join("sub").join(FILE_NAME));
        assert_eq!(run_step(&store, &case["step"]), *case, "add case {i}");
    }
}

#[test]
fn scenarios_write_the_file_python_writes() {
    let f = fixture();
    for (i, steps) in f["scenarios"].as_array().unwrap().iter().enumerate() {
        let store = AppNotes::new(temp_dir(&format!("scenario{i}")).join(FILE_NAME));
        for (j, want) in steps.as_array().unwrap().iter().enumerate() {
            assert_eq!(run_step(&store, &want["step"]), *want, "scenario {i} step {j}");
        }
    }
}

fn unhex(h: &str) -> Vec<u8> {
    (0..h.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&h[i..i + 2], 16).unwrap())
        .collect()
}

#[test]
fn hand_written_files_read_as_python_reads_them() {
    let f = fixture();
    let mut differences = 0;
    for (i, case) in f["files"].as_array().unwrap().iter().enumerate() {
        let path = temp_dir(&format!("file{i}")).join(FILE_NAME);
        match case["hex"].as_str() {
            Some(h) => std::fs::write(&path, unhex(h)).unwrap(),
            None => std::fs::create_dir(&path).unwrap(),
        }
        let store = AppNotes::new(&path);
        let all = match store.all() {
            Ok(n) => pairs(&n),
            Err(e) => err(&e, &path),
        };
        let mut for_app = serde_json::Map::new();
        for name in ["Mail", "mail.app", "Notes", "Ⅻ"] {
            for_app.insert(
                name.into(),
                store.for_app(Some(name)).map_or(Value::Null, |(a, l)| json!([a, l])),
            );
        }
        let for_app = Value::Object(for_app);
        if case["all"]["error"] == "RecursionError" {
            // Python lets the RecursionError of a file nested thousands deep out of all() and for_app(); here it is
            // an AppNotesError, and for_app finds no notes.
            assert_eq!(all["error"], "AppNotesError", "file {i}");
            assert!(for_app.as_object().unwrap().values().all(Value::is_null), "file {i}");
            differences += 1;
            continue;
        }
        let raw = case["hex"].as_str().map(unhex).unwrap_or_default();
        if String::from_utf8_lossy(&raw).contains("\\ud800") {
            // A lone surrogate escape reads as U+FFFD here (a Rust string cannot hold one): Python drops that note
            // as unprintable, this keeps it with U+FFFD.
            assert_eq!(all, json!([["Mail", ["lone \u{fffd} surrogate", "ok"]]]), "file {i}");
            differences += 1;
            continue;
        }
        assert_eq!(all, case["all"], "file {i}: {}", String::from_utf8_lossy(&raw));
        assert_eq!(for_app, case["for_app"], "file {i}");
    }
    assert_eq!(differences, 2);
}
