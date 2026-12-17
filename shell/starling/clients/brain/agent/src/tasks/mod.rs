//! Port of src/starling/tasks/__init__.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Task store: active / queued / done tasks, notes and history.
//!
//! The Python keeps them in SQLite (three AUTOINCREMENT tables, [`SCHEMA`]). The brain and the session use the
//! in-memory store (`TaskStore()`), which is plain tables here with the same queries: ids that start at 1 and are
//! never reused, `ORDER BY id`, `LIMIT` with SQLite's meaning (a negative limit is no limit). The only file-backed
//! store in Starling is the CLI's (`data_dir/tasks.sqlite`, cli.py, not ported); [`TaskStore::open`] with a path
//! keeps the same tables in a JSON file instead of SQLite (written whole, through a temp file, after each change),
//! in a folder made private (0o700) like the Python's. Several stores (in one process or several) can share the file
//! as SQLite connections share a database: each read sees what the others committed, and a change holds an exclusive
//! lock on `<file>.lock` from reading the tables to writing them back, so no writer loses another's rows.
//!
//! Shared like the Python object (the session hands its store to the brain): `Arc<TaskStore>`, every method `&self`.

pub mod routines;

use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use serde_json::{Value, json};

use crate::clock::wall_now;

/// The Python's SQLite schema, for reference: the tables kept here.
pub const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS tasks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  title TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('active','queued','done')),
  created REAL NOT NULL,
  updated REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id INTEGER,
  text TEXT NOT NULL,
  created REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS history (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id INTEGER,
  session TEXT,
  kind TEXT NOT NULL,
  text TEXT NOT NULL,
  created REAL NOT NULL
);
";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Task {
    pub id: i64,
    pub title: String,
    pub status: String,
}

/// One row of `tasks`.
#[derive(Debug, Clone, PartialEq)]
pub struct TaskRow {
    pub id: i64,
    pub title: String,
    pub status: String,
    pub created: f64,
    pub updated: f64,
}

/// One row of `notes`.
#[derive(Debug, Clone, PartialEq)]
pub struct NoteRow {
    pub id: i64,
    pub task_id: Option<i64>,
    pub text: String,
    pub created: f64,
}

/// One row of `history`.
#[derive(Debug, Clone, PartialEq)]
pub struct HistoryRow {
    pub id: i64,
    pub task_id: Option<i64>,
    pub session: String,
    pub kind: String,
    pub text: String,
    pub created: f64,
}

#[derive(Debug, Default)]
struct Db {
    tasks: Vec<TaskRow>,
    notes: Vec<NoteRow>,
    history: Vec<HistoryRow>,
    // sqlite_sequence: the highest id each table ever handed out.
    task_seq: i64,
    note_seq: i64,
    history_seq: i64,
}

/// SQLite's `LIMIT n`: a negative limit is no limit.
fn limit_of(limit: i64) -> usize {
    usize::try_from(limit).unwrap_or(usize::MAX)
}

impl Db {
    fn to_json(&self) -> Value {
        json!({
            "version": 1,
            "seq": {"tasks": self.task_seq, "notes": self.note_seq, "history": self.history_seq},
            "tasks": self.tasks.iter().map(|t| json!({
                "id": t.id, "title": t.title, "status": t.status, "created": t.created, "updated": t.updated,
            })).collect::<Vec<_>>(),
            "notes": self.notes.iter().map(|n| json!({
                "id": n.id, "task_id": n.task_id, "text": n.text, "created": n.created,
            })).collect::<Vec<_>>(),
            "history": self.history.iter().map(|h| json!({
                "id": h.id, "task_id": h.task_id, "session": h.session, "kind": h.kind, "text": h.text,
                "created": h.created,
            })).collect::<Vec<_>>(),
        })
    }

    fn from_json(v: &Value) -> Option<Db> {
        let int = |v: &Value, k: &str| v.get(k).and_then(Value::as_i64);
        let float = |v: &Value, k: &str| v.get(k).and_then(Value::as_f64);
        let text = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).map(str::to_string);
        let opt_int = |v: &Value, k: &str| -> Option<Option<i64>> {
            match v.get(k) {
                None | Some(Value::Null) => Some(None),
                Some(x) => x.as_i64().map(Some),
            }
        };
        let mut db = Db::default();
        for t in v.get("tasks")?.as_array()? {
            db.tasks.push(TaskRow {
                id: int(t, "id")?,
                title: text(t, "title")?,
                status: text(t, "status").filter(|s| ["active", "queued", "done"].contains(&s.as_str()))?,
                created: float(t, "created")?,
                updated: float(t, "updated")?,
            });
        }
        for n in v.get("notes")?.as_array()? {
            db.notes.push(NoteRow {
                id: int(n, "id")?,
                task_id: opt_int(n, "task_id")?,
                text: text(n, "text")?,
                created: float(n, "created")?,
            });
        }
        for h in v.get("history")?.as_array()? {
            db.history.push(HistoryRow {
                id: int(h, "id")?,
                task_id: opt_int(h, "task_id")?,
                session: text(h, "session").unwrap_or_default(),
                kind: text(h, "kind")?,
                text: text(h, "text")?,
                created: float(h, "created")?,
            });
        }
        let seq = v.get("seq");
        let max = |rows: &mut dyn Iterator<Item = i64>| rows.max().unwrap_or(0);
        db.task_seq = seq
            .and_then(|s| int(s, "tasks"))
            .unwrap_or(0)
            .max(max(&mut db.tasks.iter().map(|t| t.id)));
        db.note_seq = seq
            .and_then(|s| int(s, "notes"))
            .unwrap_or(0)
            .max(max(&mut db.notes.iter().map(|n| n.id)));
        db.history_seq = seq
            .and_then(|s| int(s, "history"))
            .unwrap_or(0)
            .max(max(&mut db.history.iter().map(|h| h.id)));
        Some(db)
    }

    fn row(t: &TaskRow) -> Task {
        Task {
            id: t.id,
            title: t.title.clone(),
            status: t.status.clone(),
        }
    }

    fn get(&self, task_id: i64) -> Option<Task> {
        self.tasks.iter().find(|t| t.id == task_id).map(Db::row)
    }

    /// `WHERE status='active' ORDER BY updated DESC`, first row.
    fn active(&self) -> Option<Task> {
        let mut best: Option<&TaskRow> = None;
        for t in self.tasks.iter().filter(|t| t.status == "active") {
            if best.is_none_or(|b| t.updated > b.updated) {
                best = Some(t);
            }
        }
        best.map(Db::row)
    }

    fn deactivate(&mut self) {
        let now = wall_now();
        for t in self.tasks.iter_mut().filter(|t| t.status == "active") {
            t.status = "queued".into();
            t.updated = now;
        }
    }

    fn set_status(&mut self, task_id: i64, status: &str) {
        let now = wall_now();
        for t in self.tasks.iter_mut().filter(|t| t.id == task_id) {
            t.status = status.into();
            t.updated = now;
        }
    }

    fn log(&mut self, session: &str, kind: &str, text: &str, task_id: Option<i64>) {
        self.history_seq += 1;
        self.history.push(HistoryRow {
            id: self.history_seq,
            task_id,
            session: session.into(),
            kind: kind.into(),
            text: text.into(),
            created: wall_now(),
        });
    }
}

#[derive(Debug)]
pub struct TaskStore {
    db: Mutex<Db>,
    pub session: String,
    path: Option<PathBuf>,
}

impl Default for TaskStore {
    fn default() -> Self {
        TaskStore::new()
    }
}

impl TaskStore {
    /// `TaskStore()`: in memory, no session name.
    pub fn new() -> TaskStore {
        TaskStore::in_memory("")
    }

    /// `TaskStore(":memory:", session=session)`.
    pub fn in_memory(session: &str) -> TaskStore {
        TaskStore {
            db: Mutex::new(Db::default()),
            session: session.to_string(),
            path: None,
        }
    }

    /// `TaskStore(path, session)`: ":memory:" keeps the tables in memory; any other path keeps them in that file
    /// (created with a private parent folder).
    pub fn open(path: impl AsRef<Path>, session: &str) -> Result<TaskStore, String> {
        let path = path.as_ref();
        if path.as_os_str() == ":memory:" {
            return Ok(TaskStore::in_memory(session));
        }
        if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            // Private like the brain's control socket, which shares this folder.
            create_private_dir(parent).map_err(|e| format!("cannot create {}: {e}", parent.display()))?;
        }
        let store = TaskStore {
            db: Mutex::new(Db::default()),
            session: session.to_string(),
            path: Some(path.to_path_buf()),
        };
        // `sqlite3.connect` + the schema: the file is made when it is missing, and one that is not a store is an
        // error.
        let _lock = FileLock::acquire(path).map_err(|e| format!("unable to open database file: {e}"))?;
        let mut db = store.lock();
        match read_file(path)? {
            Some(found) => *db = found,
            None => store.commit(&db)?,
        }
        drop(db);
        Ok(store)
    }

    /// The file this store keeps its tables in (None in memory).
    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    fn lock(&self) -> MutexGuard<'_, Db> {
        self.db.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The tables to read: a file store first takes what the file holds now, so it sees what other stores on the
    /// file committed (a file it cannot read leaves the last tables it read).
    fn read(&self) -> MutexGuard<'_, Db> {
        let mut db = self.lock();
        if let Some(path) = &self.path
            && let Ok(Some(found)) = read_file(path)
        {
            *db = found;
        }
        db
    }

    /// A change: on a file store, under the file's lock from reading the tables to writing them back (one writer at
    /// a time, as SQLite's write lock). A file that has become unreadable is left alone, and the change is kept in
    /// memory only.
    fn change<T>(&self, f: impl FnOnce(&mut Db) -> T) -> T {
        let mut db = self.lock();
        let Some(path) = &self.path else { return f(&mut db) };
        let lock = FileLock::acquire(path);
        let writable = match read_file(path) {
            Ok(Some(found)) => {
                *db = found;
                true
            }
            Ok(None) => true,
            Err(_) => false,
        };
        let out = f(&mut db);
        if writable && lock.is_ok() {
            self.save(&db);
        }
        out
    }

    /// `db.commit()`: write the tables to the file, if any.
    fn commit(&self, db: &Db) -> Result<(), String> {
        let Some(path) = &self.path else { return Ok(()) };
        let text = serde_json::to_string(&db.to_json()).map_err(|e| e.to_string())?;
        let tmp = path.with_extension(format!("tmp{}", std::process::id()));
        std::fs::write(&tmp, text).map_err(|e| format!("disk I/O error: {e}"))?;
        std::fs::rename(&tmp, path).map_err(|e| {
            let _ = std::fs::remove_file(&tmp);
            format!("disk I/O error: {e}")
        })
    }

    fn save(&self, db: &Db) {
        // The Python raises sqlite3 errors from a failed commit; a file store that cannot be written keeps working
        // in memory (the brain's store is never a file).
        let _ = self.commit(db);
    }

    /// Every change is written when it is made; nothing is left to write.
    pub fn close(&self) {}

    pub fn add(&self, title: &str, activate: bool) -> Task {
        self.change(|db| {
            let now = wall_now();
            let mut status = "queued";
            if activate || db.active().is_none() {
                db.deactivate();
                status = "active";
            }
            db.task_seq += 1;
            let id = db.task_seq;
            db.tasks.push(TaskRow {
                id,
                title: title.into(),
                status: status.into(),
                created: now,
                updated: now,
            });
            db.log(&self.session, "task_add", title, Some(id));
            Task {
                id,
                title: title.into(),
                status: status.into(),
            }
        })
    }

    pub fn activate(&self, task_id: i64) -> Option<Task> {
        self.change(|db| {
            db.get(task_id)?;
            db.deactivate();
            db.set_status(task_id, "active");
            db.log(&self.session, "task_activate", "", Some(task_id));
            db.get(task_id)
        })
    }

    pub fn done(&self, task_id: i64) -> Option<Task> {
        self.change(|db| {
            db.get(task_id)?;
            db.set_status(task_id, "done");
            db.log(&self.session, "task_done", "", Some(task_id));
            db.get(task_id)
        })
    }

    pub fn get(&self, task_id: i64) -> Option<Task> {
        self.read().get(task_id)
    }

    pub fn active(&self) -> Option<Task> {
        self.read().active()
    }

    /// `list(status)`: every task (or those with `status`, when it is not empty), by id.
    pub fn list(&self, status: Option<&str>) -> Vec<Task> {
        let db = self.read();
        let mut rows: Vec<&TaskRow> = match status.filter(|s| !s.is_empty()) {
            Some(s) => db.tasks.iter().filter(|t| t.status == s).collect(),
            None => db.tasks.iter().collect(),
        };
        rows.sort_by_key(|t| t.id);
        rows.into_iter().map(Db::row).collect()
    }

    /// The last tasks, in the same order as list().
    pub fn recent(&self, limit: i64) -> Vec<Task> {
        let db = self.read();
        let mut rows: Vec<&TaskRow> = db.tasks.iter().collect();
        rows.sort_by_key(|t| std::cmp::Reverse(t.id));
        let mut out: Vec<Task> = rows.into_iter().take(limit_of(limit)).map(Db::row).collect();
        out.reverse();
        out
    }

    /// Notes are append-only. Return new note ids and their targets without loading the text.
    pub fn note_targets_since(&self, note_id: i64) -> Vec<(i64, Option<i64>)> {
        let db = self.read();
        let mut rows: Vec<(i64, Option<i64>)> = db
            .notes
            .iter()
            .filter(|n| n.id > note_id)
            .map(|n| (n.id, n.task_id))
            .collect();
        rows.sort_by_key(|r| r.0);
        rows
    }

    /// Save a note for `task_id`, or for the active task when None.
    pub fn note(&self, text: &str, task_id: Option<i64>) {
        let task_id = match task_id {
            Some(id) => Some(id),
            None => self.active().map(|a| a.id),
        };
        self.note_for(task_id, text);
    }

    /// Save to the chosen task. An unassigned note stays unassigned.
    pub fn note_for(&self, task_id: Option<i64>, text: &str) {
        self.change(|db| {
            db.note_seq += 1;
            let id = db.note_seq;
            db.notes.push(NoteRow {
                id,
                task_id,
                text: text.into(),
                created: wall_now(),
            });
        });
    }

    /// The last `limit` notes (of `task_id`, or of every task when None), oldest first.
    pub fn notes(&self, task_id: Option<i64>, limit: i64) -> Vec<String> {
        let db = self.read();
        let mut rows: Vec<&NoteRow> = match task_id {
            None => db.notes.iter().collect(),
            Some(id) => db.notes.iter().filter(|n| n.task_id == Some(id)).collect(),
        };
        rows.sort_by_key(|n| std::cmp::Reverse(n.id));
        let mut out: Vec<String> = rows.into_iter().take(limit_of(limit)).map(|n| n.text.clone()).collect();
        out.reverse();
        out
    }

    pub fn log(&self, kind: &str, text: &str, task_id: Option<i64>) {
        self.change(|db| db.log(&self.session, kind, text, task_id));
    }

    /// Unfinished tasks, one per line: `#id [status] title`, or "none".
    pub fn summary(&self) -> String {
        let db = self.read();
        let mut rows: Vec<&TaskRow> = db.tasks.iter().filter(|t| t.status != "done").collect();
        rows.sort_by_key(|t| t.id);
        let s = rows
            .iter()
            .map(|t| format!("#{} [{}] {}", t.id, t.status, t.title))
            .collect::<Vec<_>>()
            .join("\n");
        if s.is_empty() { "none".into() } else { s }
    }

    /// `SELECT * FROM tasks ORDER BY id`.
    pub fn task_rows(&self) -> Vec<TaskRow> {
        let mut rows = self.read().tasks.clone();
        rows.sort_by_key(|t| t.id);
        rows
    }

    /// `SELECT * FROM notes ORDER BY id`.
    pub fn note_rows(&self) -> Vec<NoteRow> {
        let mut rows = self.read().notes.clone();
        rows.sort_by_key(|n| n.id);
        rows
    }

    /// `SELECT * FROM history ORDER BY id`.
    pub fn history(&self) -> Vec<HistoryRow> {
        let mut rows = self.read().history.clone();
        rows.sort_by_key(|h| h.id);
        rows
    }
}

/// The tables a store file holds: None when there is no file (or an empty one, as SQLite reads an empty file as an
/// empty database), Err when it is not a store.
fn read_file(path: &Path) -> Result<Option<Db>, String> {
    match std::fs::read(path) {
        Ok(bytes) if bytes.is_empty() => Ok(None),
        Ok(bytes) => serde_json::from_slice::<Value>(&bytes)
            .ok()
            .as_ref()
            .and_then(Db::from_json)
            .map(Some)
            .ok_or_else(|| format!("file is not a database: {}", path.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("unable to open database file: {e}")),
    }
}

/// An exclusive lock on `<store file>.lock` while it lives: flock on macOS and Linux, LockFileEx on Windows. Both
/// wait for another holder, in this process or another; dropping it lets go.
struct FileLock {
    // Kept open while the lock lives: closing it is what lets go on macOS and Linux.
    #[cfg_attr(not(windows), allow(dead_code))]
    file: std::fs::File,
}

impl FileLock {
    fn acquire(path: &Path) -> std::io::Result<FileLock> {
        let mut name = path.file_name().unwrap_or_default().to_os_string();
        name.push(".lock");
        let mut o = std::fs::OpenOptions::new();
        o.create(true).read(true).write(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            o.mode(0o600);
        }
        let file = o.open(path.with_file_name(name))?;
        lock_exclusive(&file)?;
        Ok(FileLock { file })
    }
}

#[cfg(unix)]
fn lock_exclusive(file: &std::fs::File) -> std::io::Result<()> {
    use std::os::unix::io::AsRawFd;
    loop {
        // SAFETY: flock on a descriptor the caller keeps open; closing it releases the lock.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } == 0 {
            return Ok(());
        }
        let e = std::io::Error::last_os_error();
        if e.kind() != std::io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
}

#[cfg(windows)]
fn lock_exclusive(file: &std::fs::File) -> std::io::Result<()> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{LOCKFILE_EXCLUSIVE_LOCK, LockFileEx};
    // SAFETY: an OVERLAPPED of zeros locks the first byte; the handle stays open for the call.
    let ok = unsafe {
        let mut ov: windows_sys::Win32::System::IO::OVERLAPPED = std::mem::zeroed();
        LockFileEx(file.as_raw_handle() as _, LOCKFILE_EXCLUSIVE_LOCK, 0, 1, 0, &mut ov)
    };
    if ok == 0 {
        Err(std::io::Error::last_os_error())
    } else {
        Ok(())
    }
}

#[cfg(not(any(unix, windows)))]
fn lock_exclusive(_file: &std::fs::File) -> std::io::Result<()> {
    // No lock call here: each write still replaces the file whole.
    Ok(())
}

#[cfg(windows)]
impl Drop for FileLock {
    fn drop(&mut self) {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::UnlockFileEx;
        // SAFETY: as in lock_exclusive; unlock before the handle closes.
        unsafe {
            let mut ov: windows_sys::Win32::System::IO::OVERLAPPED = std::mem::zeroed();
            UnlockFileEx(self.file.as_raw_handle() as _, 0, 1, 0, &mut ov);
        }
    }
}

/// `Path(dir).mkdir(mode=0o700, parents=True, exist_ok=True)`: new folders are owner-only; an existing one keeps
/// the mode its owner gave it.
/// Missing parents get the default mode (as `mkdir -p`), only `dir` itself 0o700.
pub(crate) fn create_private_dir(dir: &Path) -> std::io::Result<()> {
    if let Some(parent) = dir.parent().filter(|p| !p.as_os_str().is_empty()) {
        std::fs::create_dir_all(parent)?;
    }
    #[cfg(unix)]
    let b = {
        use std::os::unix::fs::DirBuilderExt;
        let mut b = std::fs::DirBuilder::new();
        b.mode(0o700);
        b
    };
    #[cfg(not(unix))]
    let b = std::fs::DirBuilder::new();
    match b.create(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists && dir.is_dir() => Ok(()),
        r => r,
    }
}
