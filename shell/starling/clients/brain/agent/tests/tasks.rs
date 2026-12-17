//! tasks/mod.rs held to tests/fixtures/tasks.json (foundations-swift's recorder of Starling's
//! starling/tasks/__init__.py, docs/starling-port/recorders/tasks.py), plus tests/test_task_queries.py and
//! tests/test_safety_tasks_capture.py's task test.

use starling_brain::tasks::{SCHEMA, Task, TaskStore};
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/tasks.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn task(t: Option<Task>) -> Value {
    t.map_or(
        Value::Null,
        |t| json!({"id": t.id, "title": t.title, "status": t.status}),
    )
}

fn tasks(ts: Vec<Task>) -> Value {
    Value::Array(ts.into_iter().map(|t| task(Some(t))).collect())
}

fn opt_id(v: Option<&Value>) -> Option<i64> {
    v.and_then(Value::as_i64)
}

fn call(store: &TaskStore, step: &[Value]) -> Value {
    let s = |i: usize| step[i].as_str().unwrap();
    let n = |i: usize| step[i].as_i64().unwrap();
    match step[0].as_str().unwrap() {
        "add" => task(Some(
            store.add(s(1), step.get(2).and_then(Value::as_bool).unwrap_or(false)),
        )),
        "activate" => task(store.activate(n(1))),
        "done" => task(store.done(n(1))),
        "get" => task(store.get(n(1))),
        "active" => task(store.active()),
        "list" => tasks(store.list(step.get(1).and_then(Value::as_str))),
        "recent" => tasks(store.recent(n(1))),
        "note" => {
            store.note(s(1), opt_id(step.get(2)));
            Value::Null
        }
        "note_for" => {
            store.note_for(opt_id(step.get(1)), s(2));
            Value::Null
        }
        "notes" => json!(store.notes(opt_id(step.get(1)), step.get(2).and_then(Value::as_i64).unwrap_or(10))),
        "note_targets_since" => Value::Array(
            store
                .note_targets_since(n(1))
                .into_iter()
                .map(|(a, b)| json!([a, b]))
                .collect(),
        ),
        "log" => {
            store.log(s(1), s(2), opt_id(step.get(3)));
            Value::Null
        }
        "summary" => json!(store.summary()),
        other => panic!("{other}"),
    }
}

fn tables(store: &TaskStore) -> Value {
    json!({
        "tasks": store.task_rows().into_iter().map(|t| json!([t.id, t.title, t.status])).collect::<Vec<_>>(),
        "notes": store.note_rows().into_iter().map(|n| json!([n.id, n.task_id, n.text])).collect::<Vec<_>>(),
        "history": store.history().into_iter().map(|h| json!([h.id, h.task_id, h.session, h.kind, h.text])).collect::<Vec<_>>(),
    })
}

fn temp_dir(tag: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("ffb-tasks-{}-{tag}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

#[test]
fn recorded_scripts_match() {
    let f = fixture();
    assert_eq!(f["schema"], json!(SCHEMA));
    for (i, c) in f["cases"].as_array().unwrap().iter().enumerate() {
        let session = c["session"].as_str().unwrap();
        let dir = temp_dir(&i.to_string());
        let store = if c["where"] == "memory" {
            TaskStore::in_memory(session)
        } else {
            TaskStore::open(dir.join("sub").join("tasks.sqlite"), session).unwrap()
        };
        for s in c["steps"].as_array().unwrap() {
            let step = s["call"].as_array().unwrap();
            assert_eq!(call(&store, step), s["out"], "{} {}: {:?}", c["name"], c["where"], step);
        }
        assert_eq!(tables(&store), c["tables"], "{} {}", c["name"], c["where"]);
        store.close();
        if c["where"] == "file" {
            // The file keeps every table: a new store on it reads the same rows.
            let again = TaskStore::open(dir.join("sub").join("tasks.sqlite"), session).unwrap();
            assert_eq!(tables(&again), c["tables"]);
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[test]
fn test_session_notes_skip_unrelated_tasks() {
    let store = TaskStore::new();
    let first = store.add("first", false);
    let second = store.add("second", false);
    store.note_for(Some(first.id), "first");
    for i in 0..2000 {
        store.note_for(Some(second.id), &i.to_string());
    }
    store.note_for(None, "unassigned");
    assert_eq!(store.notes(Some(first.id), 10), ["first"]);
    let want: Vec<String> = (1990..2000).map(|i| i.to_string()).collect();
    assert_eq!(store.notes(Some(second.id), 10), want);
    assert!(store.notes(Some(second.id + 1), 10).is_empty());
    assert_eq!(store.notes(None, 3), ["1998", "1999", "unassigned"]);
}

#[test]
fn test_summary_fetches_only_unfinished_tasks_in_id_order() {
    let dir = temp_dir("summary");
    let store = TaskStore::open(dir.join("tasks.sqlite"), "").unwrap();
    let finished = store.add("finished", false);
    let queued = store.add("waiting", false);
    let active = store.add("current", true);
    store.done(finished.id);
    assert_eq!(
        store.summary(),
        format!("#{} [queued] waiting\n#{} [active] current", queued.id, active.id)
    );
    store.done(queued.id);
    store.done(active.id);
    assert_eq!(store.summary(), "none");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_task_store() {
    let dir = temp_dir("store");
    let s = TaskStore::open(dir.join("t.sqlite"), "").unwrap();
    let a = s.add("first", false);
    let b = s.add("second", false);
    assert!(a.status == "active" && b.status == "queued");
    s.activate(b.id);
    assert!(s.active().unwrap().id == b.id && s.get(a.id).unwrap().status == "queued");
    s.note("remember x", None);
    assert_eq!(s.notes(Some(b.id), 10), ["remember x"]);
    s.done(b.id);
    assert!(s.summary().contains("#1") && !s.summary().contains("#2"));
    assert!(s.activate(99).is_none());
    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn a_new_store_folder_is_private() {
    use std::os::unix::fs::PermissionsExt;
    let dir = temp_dir("private");
    let _s = TaskStore::open(dir.join("data").join("tasks.sqlite"), "").unwrap();
    let mode = std::fs::metadata(dir.join("data")).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o700);
    let _ = std::fs::remove_dir_all(&dir);
}

// tests/test_cli_task_history.py: one-shot requests open the same store file while another has it open; each sees
// what the other committed, and no change is lost.

#[test]
fn test_another_cli_process_cannot_redirect_a_pending_note() {
    let dir = temp_dir("overlap");
    let path = dir.join("tasks.sqlite");
    let mine = TaskStore::open(&path, "").unwrap();
    let job = mine.add("my job", true);
    // Another request starts while this one waits for its model.
    let other = TaskStore::open(&path, "").unwrap();
    other.add("parallel job", true);
    other.note("parallel note", None);
    other.close();
    mine.note_for(Some(job.id), "my note");
    mine.done(job.id);
    mine.close();
    let store = TaskStore::open(&path, "").unwrap();
    assert_eq!(store.notes(Some(1), 10), ["my note"]);
    assert_eq!(store.notes(Some(2), 10), ["parallel note"]);
    assert_eq!(store.get(1).unwrap().status, "done");
    assert_eq!(store.active().unwrap().id, 2);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_a_job_that_runs_during_startup_does_not_duplicate_the_request() {
    let dir = temp_dir("startup");
    let path = dir.join("tasks.sqlite");
    let mine = TaskStore::open(&path, "").unwrap();
    let other = TaskStore::open(&path, "").unwrap();
    let job = other.add("parallel job", true);
    other.done(job.id);
    let me = mine.add("my job", true);
    mine.done(me.id);
    let store = TaskStore::open(&path, "").unwrap();
    let list: Vec<(String, String)> = store.list(None).into_iter().map(|t| (t.title, t.status)).collect();
    assert_eq!(
        list,
        [("parallel job".into(), "done".into()), ("my job".into(), "done".into())]
    );
    let done: Vec<Option<i64>> = store
        .history()
        .into_iter()
        .filter(|h| h.kind == "task_done")
        .map(|h| h.task_id)
        .collect();
    assert_eq!(done, [Some(1), Some(2)]);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn stores_on_one_file_in_parallel_keep_every_row() {
    let dir = temp_dir("parallel");
    let path = dir.join("tasks.sqlite");
    TaskStore::open(&path, "").unwrap();
    let threads: Vec<_> = (0..8)
        .map(|i| {
            let path = path.clone();
            std::thread::spawn(move || {
                let store = TaskStore::open(&path, &format!("s{i}")).unwrap();
                for j in 0..10 {
                    let t = store.add(&format!("{i}-{j}"), false);
                    store.note_for(Some(t.id), &format!("note {i}-{j}"));
                }
            })
        })
        .collect();
    for t in threads {
        t.join().unwrap();
    }
    let store = TaskStore::open(&path, "").unwrap();
    let ids: Vec<i64> = store.task_rows().iter().map(|t| t.id).collect();
    assert_eq!(ids, (1..=80).collect::<Vec<_>>());
    assert_eq!(store.note_rows().len(), 80);
    assert_eq!(store.history().len(), 80);
    for t in store.list(None) {
        assert_eq!(store.notes(Some(t.id), 10), [format!("note {}", t.title)]);
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_store_file_that_breaks_is_left_alone() {
    let dir = temp_dir("broken");
    let path = dir.join("tasks.sqlite");
    let store = TaskStore::open(&path, "").unwrap();
    store.add("kept", false);
    std::fs::write(&path, "not a store").unwrap();
    // As an SQLite file that went bad: opening it again fails, and this store does not overwrite it.
    assert!(
        TaskStore::open(&path, "")
            .unwrap_err()
            .starts_with("file is not a database")
    );
    store.add("in memory only", false);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "not a store");
    assert_eq!(store.list(None).len(), 2);
    let _ = std::fs::remove_dir_all(&dir);
}
