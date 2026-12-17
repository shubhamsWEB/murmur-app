//! app_notes.rs: the store tests of Starling's tests/test_app_notes.py (the prompt and session parts belong to
//! brain/prompt and server/session).

use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use starling_brain::app_notes::{
    AppNotes, ByteLock, MAX_APPS, MAX_CHARS, MAX_LINES, SharingViolation, app_key, shown_name_hint,
};
use serde_json::{Value, json};

const MAIL_NOTE: &str = "Sign emails with 'Best, Sam'";

fn temp_dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("ffb-notes-{}-{tag}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn store(tag: &str) -> AppNotes {
    AppNotes::in_data_dir(temp_dir(tag).join("data"))
}

fn notes(pairs: &[(&str, &[&str])]) -> Vec<(String, Vec<String>)> {
    pairs
        .iter()
        .map(|(a, l)| (a.to_string(), l.iter().map(|s| s.to_string()).collect()))
        .collect()
}

#[test]
fn test_notes_are_saved_per_app_and_found_by_name() {
    let s = store("saved");
    assert_eq!(
        s.add("Mail", MAIL_NOTE).unwrap(),
        ("Mail".to_string(), vec![MAIL_NOTE.to_string()])
    );
    assert_eq!(s.add("mail.app", "Never send without asking").unwrap().0, "Mail");
    s.add("Slack", "Reply in the thread").unwrap();
    assert_eq!(
        s.for_app(Some("MAIL")).unwrap(),
        (
            "Mail".to_string(),
            vec![MAIL_NOTE.to_string(), "Never send without asking".to_string()]
        )
    );
    assert_eq!(s.for_app(Some("Mail.exe")).unwrap().0, "Mail");
    assert_eq!(
        s.for_app(Some("Slack")).unwrap(),
        ("Slack".to_string(), vec!["Reply in the thread".to_string()])
    );
    assert_eq!(
        AppNotes::new(&s.path).all().unwrap(),
        notes(&[
            ("Mail", &[MAIL_NOTE, "Never send without asking"]),
            ("Slack", &["Reply in the thread"])
        ])
    );
}

#[test]
fn test_notes_never_reach_a_different_app_with_a_similar_name() {
    let s = store("similar");
    s.add("Mail", MAIL_NOTE).unwrap();
    for other in [Some("Mailspring"), Some("Gmail"), Some("Mai"), Some(""), None] {
        assert!(s.for_app(other).is_none(), "{other:?}");
    }
    assert_eq!(app_key(" Notes.app "), "notes");
}

#[test]
fn test_remove_and_clear() {
    let s = store("remove");
    s.add("Mail", MAIL_NOTE).unwrap();
    s.add("Slack", "Reply in the thread").unwrap();
    assert!(s.remove("mail").unwrap().is_some() && s.remove("Mail").unwrap().is_none());
    assert!(s.for_app(Some("Mail")).is_none() && s.for_app(Some("Slack")).is_some());
    s.clear().unwrap();
    assert!(!s.path.exists() && s.all().unwrap().is_empty());
    s.clear().unwrap(); // nothing to clear is fine
}

#[test]
fn test_removing_the_last_app_deletes_the_file() {
    let s = store("last");
    s.add("Mail", MAIL_NOTE).unwrap();
    s.remove("Mail").unwrap();
    assert!(!s.path.exists());
}

#[test]
fn test_caps_on_apps_lines_and_length() {
    let s = store("caps");
    for i in 0..MAX_APPS {
        s.add(&format!("App {i}"), "note").unwrap();
    }
    assert!(s.add("One too many", "note").unwrap_err().message.contains("at most"));
    for i in 0..MAX_LINES - 1 {
        s.add("App 0", &format!("another {i}")).unwrap();
    }
    assert!(
        s.add("App 0", "one more")
            .unwrap_err()
            .message
            .contains(&format!("already has {MAX_LINES} notes"))
    );
    s.add("App 1", &"x".repeat(MAX_CHARS)).unwrap();
    assert!(
        s.add("App 1", &"x".repeat(MAX_CHARS + 1))
            .unwrap_err()
            .message
            .contains("characters")
    );
}

#[test]
fn test_empty_or_multiline_notes_and_bad_app_names_are_refused() {
    for (i, (app, text)) in [
        ("Mail", ""),
        ("Mail", "   "),
        ("Mail", "line one\nline two"),
        ("", "note"),
        ("   ", "note"),
        (".app", "note"),
        ("Ma\x00il", "note"),
    ]
    .into_iter()
    .enumerate()
    {
        let s = store(&format!("refused{i}"));
        assert!(s.add(app, text).is_err(), "{app:?} {text:?}");
        assert!(!s.path.exists());
    }
}

#[test]
fn test_a_hand_edited_file_is_trimmed_to_the_caps() {
    let s = store("trim");
    std::fs::create_dir_all(s.path.parent().unwrap()).unwrap();
    let mut apps = serde_json::Map::new();
    for i in 0..MAX_APPS + 3 {
        apps.insert(format!("App {i}"), json!(["ok"]));
    }
    apps.insert(
        "App 0".into(),
        json!(["a", "b\nc", "x".repeat(MAX_CHARS + 1), 7, "d", "e", "f", "g", "h"]),
    );
    std::fs::write(&s.path, json!({"version": 1, "apps": apps}).to_string()).unwrap();
    let got = s.all().unwrap();
    assert_eq!(got.len(), MAX_APPS);
    assert_eq!(
        got.iter().find(|(a, _)| a == "App 0").unwrap().1,
        ["a", "d", "e", "f", "g"]
    );
}

#[test]
fn hand_edited_apps_keep_the_files_order() {
    let s = store("order");
    std::fs::create_dir_all(s.path.parent().unwrap()).unwrap();
    std::fs::write(
        &s.path,
        r#"{"apps": {"Zed": ["z"], "Alpha": ["a"], "Mid": ["m"], "Zed": ["z2"]}}"#,
    )
    .unwrap();
    let apps: Vec<String> = s.all().unwrap().into_iter().map(|(a, _)| a).collect();
    assert_eq!(apps, ["Zed", "Alpha", "Mid"]);
    assert_eq!(s.for_app(Some("zed")).unwrap().1, ["z2"]);
}

#[test]
fn test_a_broken_file_means_no_notes_and_is_never_overwritten() {
    let s = store("broken");
    std::fs::create_dir_all(s.path.parent().unwrap()).unwrap();
    std::fs::write(&s.path, "{not json").unwrap();
    assert!(s.for_app(Some("Mail")).is_none());
    assert!(s.add("Mail", MAIL_NOTE).unwrap_err().message.contains("cannot read"));
    assert_eq!(std::fs::read_to_string(&s.path).unwrap(), "{not json");
}

#[cfg(unix)]
#[test]
fn test_the_notes_file_is_owner_only() {
    use std::os::unix::fs::PermissionsExt;
    let s = store("owner");
    s.add("Mail", MAIL_NOTE).unwrap();
    let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&s.path), 0o600);
    assert_eq!(mode(s.path.parent().unwrap()), 0o700);
}

#[test]
fn the_file_is_written_as_pythons_json_dump() {
    let s = store("format");
    s.add("Mail", MAIL_NOTE).unwrap();
    s.add("Café", "Réponds en français \"vite\"").unwrap();
    let want = "{\n  \"version\": 1,\n  \"apps\": {\n    \"Mail\": [\n      \"Sign emails with 'Best, Sam'\"\n    ],\n    \"Café\": [\n      \"Réponds en français \\\"vite\\\"\"\n    ]\n  }\n}";
    let want = if cfg!(windows) {
        want.replace('\n', "\r\n")
    } else {
        want.to_string()
    };
    assert_eq!(std::fs::read_to_string(&s.path).unwrap(), want);
}

#[test]
fn test_an_exact_duplicate_note_is_refused_but_other_case_is_a_new_note() {
    let s = store("dup");
    s.add("Mail", MAIL_NOTE).unwrap();
    assert!(
        s.add("mail.app", MAIL_NOTE)
            .unwrap_err()
            .message
            .contains("already has that note")
    );
    assert_eq!(
        s.add("Mail", &MAIL_NOTE.to_uppercase()).unwrap().1,
        [MAIL_NOTE.to_string(), MAIL_NOTE.to_uppercase()]
    );
}

fn parallel_writers(path: &Path, lock: Option<Arc<dyn ByteLock>>) {
    let apps: Vec<String> = (0..MAX_APPS).map(|i| format!("App{i}")).collect();
    std::thread::scope(|scope| {
        for worker in 0..8 {
            let (apps, lock) = (&apps, lock.clone());
            scope.spawn(move || {
                for i in (worker..MAX_APPS * 3).step_by(8) {
                    // Each writer uses its own store object, like the app and a terminal.
                    let mut s = AppNotes::in_data_dir(path);
                    s.byte_lock = lock.clone();
                    s.add(&apps[i % MAX_APPS], &format!("note {i}")).unwrap();
                }
            });
        }
    });
    let text = std::fs::read_to_string(path.join("app-notes.json")).unwrap();
    let saved: Value = serde_json::from_str(&text).unwrap();
    let saved = saved["apps"].as_object().unwrap();
    let mut names: Vec<&String> = saved.keys().collect();
    names.sort();
    let mut want: Vec<&String> = apps.iter().collect();
    want.sort();
    assert_eq!(names, want);
    assert_eq!(
        saved.values().map(|l| l.as_array().unwrap().len()).sum::<usize>(),
        MAX_APPS * 3
    );
    let tmp = std::fs::read_dir(path)
        .unwrap()
        .filter(|e| e.as_ref().unwrap().path().extension() == Some("tmp".as_ref()));
    assert_eq!(tmp.count(), 0); // every temp file was renamed into place
}

#[test]
fn test_parallel_writers_keep_every_note_and_a_whole_file() {
    parallel_writers(&temp_dir("parallel").join("data"), None);
}

/// msvcrt.locking as Windows behaves: a byte lock held per file handle, so two handles in one process exclude
/// each other like two processes.
#[derive(Default)]
struct FakeByteLock {
    owner: Mutex<Option<u64>>,
    unlocks: Mutex<usize>,
}

fn handle(f: &File) -> u64 {
    f as *const File as u64
}

impl ByteLock for FakeByteLock {
    fn try_lock(&self, file: &File) -> std::io::Result<()> {
        let mut o = self.owner.lock().unwrap();
        if o.is_some() {
            return Err(std::io::Error::other("Resource deadlock avoided"));
        }
        *o = Some(handle(file));
        Ok(())
    }

    fn unlock(&self, file: &File) -> std::io::Result<()> {
        let mut o = self.owner.lock().unwrap();
        assert_eq!(
            *o,
            Some(handle(file)),
            "unlocked by a handle that does not hold the lock"
        );
        *o = None;
        *self.unlocks.lock().unwrap() += 1;
        Ok(())
    }
}

#[test]
fn test_parallel_writers_on_windows_wait_for_the_lock() {
    let fake = Arc::new(FakeByteLock::default());
    parallel_writers(&temp_dir("winlock").join("data"), Some(fake.clone()));
    assert!(fake.owner.lock().unwrap().is_none());
    assert_eq!(*fake.unlocks.lock().unwrap(), MAX_APPS * 3); // no change lost
}

#[test]
fn test_a_windows_lock_held_too_long_is_a_plain_error() {
    let fake = Arc::new(FakeByteLock::default());
    *fake.owner.lock().unwrap() = Some(u64::MAX); // another program holds it and never lets go
    let mut s = AppNotes::in_data_dir(temp_dir("held"));
    s.byte_lock = Some(fake);
    s.lock_wait_s = 0.05;
    assert!(
        s.add("Mail", "Sign with Sam")
            .unwrap_err()
            .message
            .contains("kept the per-app notes locked")
    );
}

#[test]
fn test_a_notes_file_another_program_has_open_is_replaced_after_a_retry() {
    for code in [5, 32] {
        let failures = Arc::new(Mutex::new(2));
        let f = failures.clone();
        let mut s = AppNotes::in_data_dir(temp_dir(&format!("share{code}")));
        s.sharing_retry_s = vec![0.0, 0.0, 0.0];
        s.replace = Some(Arc::new(move |src: &Path, dst: &Path| {
            let mut left = f.lock().unwrap();
            if *left > 0 {
                *left -= 1;
                return Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    SharingViolation(code),
                ));
            }
            std::fs::rename(src, dst)
        }));
        s.add("Mail", "Sign with Sam").unwrap();
        assert_eq!(*failures.lock().unwrap(), 0);
        assert_eq!(s.all().unwrap(), notes(&[("Mail", &["Sign with Sam"])]));
    }
}

#[test]
fn test_other_permission_errors_are_not_retried() {
    let calls = Arc::new(Mutex::new(0));
    let c = calls.clone();
    let dir = temp_dir("denied");
    let mut s = AppNotes::in_data_dir(&dir);
    s.replace = Some(Arc::new(move |_: &Path, _: &Path| {
        *c.lock().unwrap() += 1;
        Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "Permission denied",
        ))
    }));
    let e = s.add("Mail", "Sign with Sam").unwrap_err();
    assert!(e.os_error);
    assert_eq!(*calls.lock().unwrap(), 1);
    let tmp = std::fs::read_dir(&dir)
        .unwrap()
        .filter(|e| e.as_ref().unwrap().path().extension() == Some("tmp".as_ref()));
    assert_eq!(tmp.count(), 0);
}

#[test]
fn test_app_notes_will_not_overwrite_a_newer_format() {
    let s = store("newer");
    std::fs::create_dir_all(s.path.parent().unwrap()).unwrap();
    let content = json!({"version": 2, "apps": {"Mail": ["First"]}, "new_field": "keep me"}).to_string();
    std::fs::write(&s.path, &content).unwrap();
    assert!(
        s.add("Mail", "Second")
            .unwrap_err()
            .message
            .contains("unsupported app-notes version")
    );
    assert_eq!(std::fs::read_to_string(&s.path).unwrap(), content);
    for version in ["1.0", "true", "\"1\""] {
        std::fs::write(&s.path, format!(r#"{{"version": {version}, "apps": {{}}}}"#)).unwrap();
        assert!(
            s.all().unwrap_err().message.contains("unsupported app-notes version"),
            "{version}"
        );
    }
}

#[test]
fn test_versionless_app_notes_can_still_be_edited() {
    let s = store("versionless");
    std::fs::create_dir_all(s.path.parent().unwrap()).unwrap();
    std::fs::write(&s.path, json!({"apps": {"Mail": ["First"]}}).to_string()).unwrap();
    assert_eq!(
        s.add("Mail", "Second").unwrap(),
        ("Mail".to_string(), vec!["First".to_string(), "Second".to_string()])
    );
}

#[test]
fn test_shown_name_hint_matches_the_bundle_name_only() {
    let running = [("Mail.app", "Courrier"), ("Notes.app", "Notes")];
    assert_eq!(shown_name_hint("mail", &running).as_deref(), Some("Courrier"));
    assert_eq!(shown_name_hint("Courrier", &running), None);
    assert_eq!(shown_name_hint("Notes", &running), None);
    assert_eq!(shown_name_hint("Mailspring", &running), None);
}
