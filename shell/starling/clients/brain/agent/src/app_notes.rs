//! Port of src/starling/app_notes.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Per-app notes: short instructions the user wants followed in one app only.
//!
//! "In Mail, sign emails with 'Best, Sam'" reaches the model only while Mail is
//! the session's target app or the frontmost app the client reports, and never
//! in any other app. Notes are the user's own words, kept in one owner-only JSON
//! file in the data folder (~/.starling/app-notes.json). They are capped so they
//! cannot crowd the prompt, and they never change the safety rules: the prompt
//! says so, and the gate, confirmations and modes do not read them at all.
//!
//! The file is read as Python reads it (text mode, so CRLF and CR read as LF; `json.loads` with its apps in the
//! file's order, `NaN` accepted and Python's error texts) and written as Python's `json.dump(..., ensure_ascii=False,
//! indent=2)` writes it, so the Python CLI and this port share one file. Writers lock `app-notes.json.lock` as the
//! Python does (flock on macOS and Linux, a one-byte lock on Windows, waited for up to LOCK_WAIT_S).

use std::fmt;
use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use starling_pycompat::text::{is_printable, len, lower, repr, strip};

use crate::config::expanduser;
use crate::providers::pyjson::{self, Py};
use crate::telemetry::json_str;

/// How long a writer waits for another one on Windows.
pub const LOCK_WAIT_S: f64 = 10.0;
/// Windows: another program can hold the notes file open for a moment (a
/// reader, a virus scan); renaming over it or deleting it is retried then.
pub const SHARING_RETRY_S: [f64; 5] = [0.001, 0.004, 0.016, 0.032, 0.064];

pub const FILE_NAME: &str = "app-notes.json";
pub const MAX_APPS: usize = 10;
/// per app
pub const MAX_LINES: usize = 5;
/// per line
pub const MAX_CHARS: usize = 200;
pub const MAX_APP_NAME: usize = 256;

/// A note or app name the store refuses, or a file it will not overwrite (`os_error`: an OSError the Python lets
/// through as such).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppNotesError {
    pub message: String,
    pub os_error: bool,
}

impl AppNotesError {
    fn new(message: impl Into<String>) -> AppNotesError {
        AppNotesError {
            message: message.into(),
            os_error: false,
        }
    }

    fn os(e: &std::io::Error) -> AppNotesError {
        AppNotesError {
            message: e.to_string(),
            os_error: true,
        }
    }
}

impl fmt::Display for AppNotesError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for AppNotesError {}

/// How app names are compared: case, spaces and a trailing .app or .exe
/// do not matter ("Mail", "mail.app"). Matching is exact otherwise, so notes
/// for "Mail" never reach "Mailspring".
pub fn app_key(name: &str) -> String {
    let mut key = lower(strip(name));
    for suffix in [".app", ".exe"] {
        if let Some(k) = key.strip_suffix(suffix) {
            key = k.to_string();
        }
    }
    strip(&key).to_string()
}

/// The name macOS shows for a running app that `app` names only by its
/// bundle ("Mail" typed, "Mail.app" running, shown as "Courrier" on a
/// French Mac), or None. Notes match the name the client reports, which is
/// the shown one, so notes under the bundle name would never be used.
/// `running`: (bundle file name, shown name) pairs.
pub fn shown_name_hint<S: AsRef<str>>(app: &str, running: &[(S, S)]) -> Option<String> {
    let key = app_key(app);
    running
        .iter()
        .find(|(bundle, shown)| !key.is_empty() && app_key(bundle.as_ref()) == key && app_key(shown.as_ref()) != key)
        .map(|(_, shown)| shown.as_ref().to_string())
}

fn check_app(name: &str) -> Result<String, AppNotesError> {
    if app_key(name).is_empty() {
        return Err(AppNotesError::new("app name is empty"));
    }
    let name = strip(name);
    if len(name) > MAX_APP_NAME || !is_printable(name) {
        return Err(AppNotesError::new(format!(
            "app name must be printable and at most {MAX_APP_NAME} characters"
        )));
    }
    Ok(name.to_string())
}

fn check_line(line: &Py) -> Result<String, AppNotesError> {
    let Py::Str(line) = line else {
        return Err(AppNotesError::new("note is empty"));
    };
    check_note(line)
}

fn check_note(line: &str) -> Result<String, AppNotesError> {
    if strip(line).is_empty() {
        return Err(AppNotesError::new("note is empty"));
    }
    let line = strip(line);
    if !is_printable(line) {
        return Err(AppNotesError::new("a note is one line of plain text"));
    }
    if len(line) > MAX_CHARS {
        return Err(AppNotesError::new(format!("a note is at most {MAX_CHARS} characters")));
    }
    Ok(line.to_string())
}

/// `str(exc)` of the UnicodeDecodeError Python's UTF-8 codec raises for `bytes` (`e`: Rust's verdict on the same
/// bytes, which stops at the same place).
fn utf8_error_text(bytes: &[u8], e: &std::str::Utf8Error) -> String {
    let start = e.valid_up_to();
    // Python's ranges: an invalid first byte or a bad second byte is one byte; a bad third or fourth byte takes the
    // bytes before it; a sequence cut off by the end of the data takes the rest.
    let (end, reason) = match e.error_len() {
        None => (bytes.len(), "unexpected end of data"),
        Some(n) => {
            let lead = bytes[start];
            let starts_sequence = matches!(lead, 0xC2..=0xF4);
            if !starts_sequence {
                (start + 1, "invalid start byte")
            } else {
                (start + n.max(1), "invalid continuation byte")
            }
        }
    };
    if end - start == 1 {
        format!(
            "'utf-8' codec can't decode byte 0x{:02x} in position {start}: {reason}",
            bytes[start]
        )
    } else {
        format!(
            "'utf-8' codec can't decode bytes in position {start}-{}: {reason}",
            end - 1
        )
    }
}

/// `str(exc)` of the OSError Python raises when reading `path` fails: `[Errno 13] Permission denied: '/x'`. Rust's
/// text for an error without an errno.
fn os_error_text(e: &std::io::Error, path: &Path) -> String {
    match e.raw_os_error() {
        Some(code) if cfg!(unix) => {
            let text = e.to_string();
            let strerror = text.strip_suffix(&format!(" (os error {code})")).unwrap_or(&text);
            format!("[Errno {code}] {strerror}: {}", repr(&path.to_string_lossy()))
        }
        _ => e.to_string(),
    }
}

/// Text mode's universal newlines: CRLF and a lone CR read as LF.
fn universal_newlines(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n")
}

/// The stored notes: (app, lines) in the file's order.
pub type Notes = Vec<(String, Vec<String>)>;

/// A one-byte lock on the lock file's first byte, as `msvcrt.locking(fd, LK_NBLCK, 1)` (tests fake it).
pub trait ByteLock: Send + Sync {
    /// Lock without waiting; Err while another handle holds it.
    fn try_lock(&self, file: &File) -> std::io::Result<()>;
    fn unlock(&self, file: &File) -> std::io::Result<()>;
}

/// `os.replace(src, dst)` (tests fake it).
pub type Replace = Arc<dyn Fn(&Path, &Path) -> std::io::Result<()> + Send + Sync>;

#[derive(Clone)]
pub struct AppNotes {
    pub path: PathBuf,
    /// LOCK_WAIT_S for this store.
    pub lock_wait_s: f64,
    /// SHARING_RETRY_S for this store.
    pub sharing_retry_s: Vec<f64>,
    /// None: the OS's lock (flock on macOS and Linux, the Windows byte lock). Some: a Windows-style byte lock.
    pub byte_lock: Option<Arc<dyn ByteLock>>,
    /// None: `std::fs::rename` (os.replace).
    pub replace: Option<Replace>,
}

impl fmt::Debug for AppNotes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AppNotes").field("path", &self.path).finish()
    }
}

/// An error that says Windows' winerror 5 or 32 (another program has the file open) on any OS: what a test or a
/// wrapper raises to stand for one (Python tests set `winerror` on a PermissionError).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SharingViolation(pub i32);

impl fmt::Display for SharingViolation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "The process cannot access the file (winerror {})", self.0)
    }
}

impl std::error::Error for SharingViolation {}

/// A sharing violation: winerror 5 or 32 on a PermissionError.
fn sharing_violation(e: &std::io::Error) -> bool {
    if let Some(SharingViolation(code)) = e.get_ref().and_then(|i| i.downcast_ref::<SharingViolation>()) {
        return matches!(code, 5 | 32);
    }
    cfg!(windows) && matches!(e.raw_os_error(), Some(5 | 32))
}

impl AppNotes {
    pub fn new(path: impl AsRef<Path>) -> AppNotes {
        AppNotes {
            path: expanduser(path.as_ref()),
            lock_wait_s: LOCK_WAIT_S,
            sharing_retry_s: SHARING_RETRY_S.to_vec(),
            byte_lock: None,
            replace: None,
        }
    }

    pub fn in_data_dir(data_dir: impl AsRef<Path>) -> AppNotes {
        AppNotes::new(expanduser(data_dir.as_ref()).join(FILE_NAME))
    }

    // ------------------------------------------------------------------ read

    /// The stored notes; Err when the file is unreadable.
    fn read(&self) -> Result<Notes, AppNotesError> {
        let shown = self.path.display();
        let bytes = match std::fs::read(&self.path) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(vec![]),
            Err(e) => {
                return Err(AppNotesError::new(format!(
                    "cannot read {shown}: {}",
                    os_error_text(&e, &self.path)
                )));
            }
        };
        let text = std::str::from_utf8(&bytes)
            .map_err(|e| AppNotesError::new(format!("cannot read {shown}: {}", utf8_error_text(&bytes, &e))))?;
        // A RecursionError (a file nested thousands deep) is not caught in the Python; here it is this error too.
        let raw = pyjson::loads(&universal_newlines(text))
            .map_err(|e| AppNotesError::new(format!("cannot read {shown}: {e}")))?;
        let Py::Dict(raw) = raw else {
            return Err(AppNotesError::new(format!("cannot read {shown}: no apps table")));
        };
        let Some(Py::Dict(apps)) = raw.get("apps") else {
            return Err(AppNotesError::new(format!("cannot read {shown}: no apps table")));
        };
        // `type(version) is not int or version != 1`: only the integer 1 (or no version) reads.
        let version_ok = matches!(raw.get("version"), None | Some(Py::Int(1)));
        if !version_ok {
            return Err(AppNotesError::new(format!(
                "cannot read {shown}: unsupported app-notes version"
            )));
        }
        // The file can be edited by hand: keep only what the caps allow.
        let mut out: Notes = vec![];
        for (name, lines) in &apps.0 {
            let Py::List(lines) = lines else { continue };
            if out.len() >= MAX_APPS {
                continue;
            }
            let Ok(name) = check_app(name) else { continue };
            let kept: Vec<String> = lines.iter().filter_map(|l| check_line(l).ok()).collect();
            if !kept.is_empty() {
                let kept: Vec<String> = kept.into_iter().take(MAX_LINES).collect();
                match out.iter_mut().find(|(n, _)| *n == name) {
                    Some(slot) => slot.1 = kept,
                    None => out.push((name, kept)),
                }
            }
        }
        Ok(out)
    }

    pub fn all(&self) -> Result<Notes, AppNotesError> {
        self.read()
    }

    /// (stored app name, its notes) for `name`, or None. Never fails: a
    /// broken file means no notes, not a failed task.
    pub fn for_app(&self, name: Option<&str>) -> Option<(String, Vec<String>)> {
        let name = name.filter(|n| !n.is_empty())?;
        let key = app_key(name);
        if key.is_empty() {
            return None;
        }
        let notes = self.read().ok()?;
        notes.into_iter().find(|(app, _)| app_key(app) == key)
    }

    // ----------------------------------------------------------------- write

    /// One writer at a time (the app and a terminal can both change notes):
    /// an exclusive lock on a lock file next to the notes for the whole
    /// read-modify-write. Writes go through a unique temp file and an atomic replace,
    /// so a reader never sees half a file.
    fn locked<T>(&self, body: impl FnOnce() -> Result<T, AppNotesError>) -> Result<T, AppNotesError> {
        // Private like the rest of the data folder (tasks, control endpoint).
        if let Some(parent) = self.path.parent().filter(|p| !p.as_os_str().is_empty()) {
            crate::tasks::create_private_dir(parent).map_err(|e| AppNotesError::os(&e))?;
        }
        let mut name = self.path.file_name().unwrap_or_default().to_os_string();
        name.push(".lock");
        let mut o = std::fs::OpenOptions::new();
        o.create(true).read(true).write(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            o.mode(0o600);
        }
        let file = o
            .open(self.path.with_file_name(name))
            .map_err(|e| AppNotesError::os(&e))?;
        match &self.byte_lock {
            Some(lock) => self.with_byte_lock(lock.as_ref(), &file, body),
            None => os_lock(self, &file, body),
        }
        // Closing the file releases a flock.
    }

    /// `_lock_windows`, then the body, then the unlock: wait with short sleeps up to `lock_wait_s`.
    fn with_byte_lock<T>(
        &self,
        lock: &dyn ByteLock,
        file: &File,
        body: impl FnOnce() -> Result<T, AppNotesError>,
    ) -> Result<T, AppNotesError> {
        let deadline = crate::clock::monotonic() + self.lock_wait_s;
        loop {
            match lock.try_lock(file) {
                Ok(()) => break,
                Err(_) if crate::clock::monotonic() >= deadline => {
                    return Err(AppNotesError::new(
                        "another program kept the per-app notes locked; try again",
                    ));
                }
                Err(_) => std::thread::sleep(Duration::from_millis(10)),
            }
        }
        let out = body();
        let _ = lock.unlock(file);
        out
    }

    /// `_while_shared(op)`: retry a sharing violation, raise anything else at once.
    fn while_shared(&self, op: impl Fn() -> std::io::Result<()>) -> std::io::Result<()> {
        for delay in &self.sharing_retry_s {
            match op() {
                Err(e) if sharing_violation(&e) => std::thread::sleep(Duration::from_secs_f64(*delay)),
                r => return r,
            }
        }
        op()
    }

    fn do_replace(&self, src: &Path, dst: &Path) -> std::io::Result<()> {
        match &self.replace {
            Some(f) => f(src, dst),
            None => std::fs::rename(src, dst),
        }
    }

    /// Replace the file atomically. Call with the lock held.
    fn write(&self, notes: &Notes) -> Result<(), AppNotesError> {
        if notes.is_empty() {
            return self.unlink();
        }
        let dir = self.path.parent().unwrap_or(Path::new("."));
        let prefix = format!("{}.", self.path.file_name().unwrap_or_default().to_string_lossy());
        // A unique temp name in the same folder: two writers never share one.
        let (tmp, mut fh) = mkstemp(dir, &prefix, ".tmp").map_err(|e| AppNotesError::os(&e))?;
        let result = (|| -> std::io::Result<()> {
            // Text mode: Windows writes each line break as CRLF.
            let text = render(notes);
            let text = if cfg!(windows) {
                text.replace('\n', "\r\n")
            } else {
                text
            };
            fh.write_all(text.as_bytes())?;
            fh.flush()?;
            drop(fh);
            self.while_shared(|| self.do_replace(&tmp, &self.path))
        })();
        if let Err(e) = result {
            let _ = std::fs::remove_file(&tmp);
            return Err(AppNotesError::os(&e));
        }
        Ok(())
    }

    fn unlink(&self) -> Result<(), AppNotesError> {
        match self.while_shared(|| std::fs::remove_file(&self.path)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(AppNotesError::os(&e)),
            _ => Ok(()),
        }
    }

    /// Append one note for `app`; returns the app's stored name (as first
    /// added, so "mail.app" adds to "Mail") and its notes.
    pub fn add(&self, app: &str, line: &str) -> Result<(String, Vec<String>), AppNotesError> {
        let (app, line) = (check_app(app)?, check_note(line)?);
        self.locked(|| {
            let mut notes = self.read()?;
            let key = app_key(&app);
            let i = match notes.iter().position(|(a, _)| app_key(a) == key) {
                Some(i) => i,
                None => {
                    if notes.len() >= MAX_APPS {
                        return Err(AppNotesError::new(format!(
                            "notes are kept for at most {MAX_APPS} apps; remove one first"
                        )));
                    }
                    notes.push((app.clone(), vec![]));
                    notes.len() - 1
                }
            };
            let stored = notes[i].0.clone();
            if notes[i].1.contains(&line) {
                // Exact text only (case counts). Two equal notes add nothing,
                // and a list that names one note twice confuses the screen.
                return Err(AppNotesError::new(format!("{stored} already has that note")));
            }
            if notes[i].1.len() >= MAX_LINES {
                return Err(AppNotesError::new(format!(
                    "{stored} already has {MAX_LINES} notes; remove some first"
                )));
            }
            notes[i].1.push(line.clone());
            self.write(&notes)?;
            Ok((stored, notes[i].1.clone()))
        })
    }

    /// Forget every note for `app`; returns its stored name, or None when
    /// it had none.
    pub fn remove(&self, app: &str) -> Result<Option<String>, AppNotesError> {
        let key = app_key(app);
        if key.is_empty() {
            return Ok(None);
        }
        self.locked(|| {
            let mut notes = self.read()?;
            let Some(i) = notes.iter().position(|(a, _)| app_key(a) == key) else {
                return Ok(None);
            };
            let (stored, _) = notes.remove(i);
            self.write(&notes)?;
            Ok(Some(stored))
        })
    }

    /// Delete the notes file (all apps).
    pub fn clear(&self) -> Result<(), AppNotesError> {
        self.locked(|| self.unlink())
    }
}

/// `json.dump({"version": 1, "apps": notes}, fh, ensure_ascii=False, indent=2)`.
fn render(notes: &Notes) -> String {
    let mut s = String::from("{\n  \"version\": 1,\n  \"apps\": {");
    for (i, (app, lines)) in notes.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push_str(&format!("\n    {}: [", json_str(app, false)));
        for (j, line) in lines.iter().enumerate() {
            if j > 0 {
                s.push(',');
            }
            s.push_str(&format!("\n      {}", json_str(line, false)));
        }
        s.push_str("\n    ]");
    }
    s.push_str("\n  }\n}");
    s
}

/// `tempfile.mkstemp(dir=dir, prefix=prefix, suffix=suffix)`: a new file only this process opened, mode 0600.
fn mkstemp(dir: &Path, prefix: &str, suffix: &str) -> std::io::Result<(PathBuf, File)> {
    use std::hash::{BuildHasher, Hasher};
    for _ in 0..100 {
        let mut h = std::collections::hash_map::RandomState::new().build_hasher();
        h.write_u32(std::process::id());
        let name: String = format!("{:016x}", h.finish()).chars().take(8).collect();
        let path = dir.join(format!("{prefix}{name}{suffix}"));
        let mut o = std::fs::OpenOptions::new();
        o.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            o.mode(0o600);
        }
        match o.open(&path) {
            Ok(f) => return Ok((path, f)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "No usable temporary file name found",
    ))
}

/// The OS lock: flock(LOCK_EX) on macOS and Linux; on Windows the one-byte lock of `msvcrt.locking`.
#[cfg(unix)]
fn os_lock<T>(
    _notes: &AppNotes,
    file: &File,
    body: impl FnOnce() -> Result<T, AppNotesError>,
) -> Result<T, AppNotesError> {
    use std::os::unix::io::AsRawFd;
    loop {
        // SAFETY: flock on a file descriptor this function's caller keeps open.
        let r = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) };
        if r == 0 {
            break;
        }
        let e = std::io::Error::last_os_error();
        if e.kind() != std::io::ErrorKind::Interrupted {
            return Err(AppNotesError::os(&e));
        }
    }
    body()
}

#[cfg(windows)]
fn os_lock<T>(
    notes: &AppNotes,
    file: &File,
    body: impl FnOnce() -> Result<T, AppNotesError>,
) -> Result<T, AppNotesError> {
    notes.with_byte_lock(&WindowsByteLock, file, body)
}

#[cfg(not(any(unix, windows)))]
fn os_lock<T>(
    _notes: &AppNotes,
    _file: &File,
    body: impl FnOnce() -> Result<T, AppNotesError>,
) -> Result<T, AppNotesError> {
    // No lock call on this system: the atomic replace still keeps the file whole.
    body()
}

/// `msvcrt.locking(fd, LK_NBLCK, 1)` at offset 0: LockFileEx on the first byte, failing at once when held.
#[cfg(windows)]
pub struct WindowsByteLock;

#[cfg(windows)]
impl ByteLock for WindowsByteLock {
    fn try_lock(&self, file: &File) -> std::io::Result<()> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::{LOCKFILE_EXCLUSIVE_LOCK, LOCKFILE_FAIL_IMMEDIATELY, LockFileEx};
        // SAFETY: an OVERLAPPED of zeros locks from offset 0; the handle stays open for the call.
        let ok = unsafe {
            let mut ov: windows_sys::Win32::System::IO::OVERLAPPED = std::mem::zeroed();
            LockFileEx(
                file.as_raw_handle() as _,
                LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
                0,
                1,
                0,
                &mut ov,
            )
        };
        if ok == 0 {
            Err(std::io::Error::last_os_error())
        } else {
            Ok(())
        }
    }

    fn unlock(&self, file: &File) -> std::io::Result<()> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::UnlockFileEx;
        // SAFETY: as above.
        let ok = unsafe {
            let mut ov: windows_sys::Win32::System::IO::OVERLAPPED = std::mem::zeroed();
            UnlockFileEx(file.as_raw_handle() as _, 0, 1, 0, &mut ov)
        };
        if ok == 0 {
            Err(std::io::Error::last_os_error())
        } else {
            Ok(())
        }
    }
}
