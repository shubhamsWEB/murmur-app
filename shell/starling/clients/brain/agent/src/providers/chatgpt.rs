//! Port of src/starling/providers/chatgpt.py (Starling, MIT).
//!
//! ChatGPT plan provider: plans through the user's own Codex CLI.
//!
//! `chatgpt:` runs the Codex CLI the user already installed and signed in with (`codex login`), in app-server mode
//! over stdio (JSON-RPC, one JSON object per line). People with a ChatGPT plan can then run the brain without an API
//! key. What it does and does not do (the Python's docstring holds the whole list): it finds `codex` in the usual
//! install folders, then absolute PATH folders, or takes an absolute `codex_bin` / STARLING_CODEX_BIN, and trusts
//! only a file and folder owned by root or the user and not writable by others; it never installs anything; every
//! Codex command runs with that one path, a trimmed environment (no API keys) and the home or an empty folder as its
//! working folder; it never reads the user's Codex credentials; Codex runs locked down (tools, apps, plugins, web
//! search and every MCP server off, read-only sandbox, approvals never granted, ephemeral threads), and the model gets
//! exactly one tool, `starling_commands`, whose lines are yielded as text for the brain's parser and safety gate. Any
//! other tool fails the step closed.
//!
//! Each `stream()` is one ephemeral thread with one turn. One app-server process is shared per command line.
//!
//! Rust shape: the JSON-RPC peer is a [`Transport`] (the child process, or a test's); the client's reader is a tokio
//! task; the provider's stream is a generator whose `finally` (unsubscribe, interrupt an unfinished turn, timing) runs
//! when it ends or is dropped (a cancelled turn). On Windows no Codex is trusted (no POSIX ownership checks), as in
//! the Python.

use std::collections::{BTreeSet, HashMap};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use starling_pycompat::text::{prefix, repr, strip};
use serde_json::{Map, Value, json};
use tokio::sync::{mpsc, oneshot};

use super::base::{
    Delta, Frame, Message, Provider, ProviderError, StreamChunk, StreamError, StreamTiming, TextStream, TimingCell,
    ToolSpec, text_stream,
};
use crate::config::{Config, Env};

pub const TOOL_NAME: &str = "starling_commands";
pub const MAX_LINES_PER_CALL: usize = 24;
pub const MAX_LINE_CHARS: usize = 2000;

pub const TOOL_DESCRIPTION: &str = "Hand Starling the next command lines to run on the user's Mac. Each string is one \
command in the Starling grammar from your instructions (for example: press cmd+t, click 412 230, type \"hello\", done \
\"summary\"). Starling checks every line with its safety gate before anything happens.";

/// The one dynamic tool Codex gets.
pub fn tool_spec() -> Value {
    json!({
        "type": "function",
        "name": TOOL_NAME,
        "description": TOOL_DESCRIPTION,
        "inputSchema": {
            "type": "object",
            "properties": {
                "lines": {
                    "type": "array",
                    "items": {"type": "string"},
                    "minItems": 1,
                    "maxItems": MAX_LINES_PER_CALL,
                    "description": "Command lines, in order, one command per string.",
                }
            },
            "required": ["lines"],
            "additionalProperties": false,
        },
    })
}

pub static TOOL_PREAMBLE: LazyLock<String> = LazyLock::new(|| {
    format!(
        "You are running inside Starling through the Codex CLI. You have exactly one tool, {TOOL_NAME}. Deliver this \
         turn's command lines by calling {TOOL_NAME} once with all of them, then end your turn. Do not write the \
         commands as chat text and do not use any other tool.\n\n"
    )
});

/// Codex features turned off for this process, when this Codex version has them (an unknown `--disable` name makes
/// Codex refuse to start).
pub const DISABLE_FEATURES: &[&str] = &[
    "shell_tool",
    "unified_exec",
    "apps",
    "plugins",
    "browser_use",
    "browser_use_external",
    "computer_use",
    "in_app_browser",
    "image_generation",
    "view_image",
    "multi_agent",
    "multi_agent_v2",
    "memories",
    "hooks",
    "goals",
    "sleep_tool",
    "tool_suggest",
    "web_search_request",
    "web_search_cached",
    "standalone_web_search",
    "skill_mcp_dependency_install",
    "request_permissions_tool",
];
/// Fail closed: refuse to run a Codex that cannot turn these off.
pub const REQUIRED_DISABLED: &[&str] = &["shell_tool"];
/// Thread items a turn may contain. Anything else means Codex used a tool it should not have.
pub const ALLOWED_ITEMS: &[&str] = &[
    "userMessage",
    "agentMessage",
    "reasoning",
    "plan",
    "dynamicToolCall",
    "contextCompaction",
];
const V1_APPROVALS: &[&str] = &["execCommandApproval", "applyPatchApproval"];
const V2_APPROVALS: &[&str] = &[
    "item/commandExecution/requestApproval",
    "item/fileChange/requestApproval",
];

pub const SIGN_IN_HINT: &str = "Run `codex login` in Terminal and choose Sign in with ChatGPT.";
pub const INSTALL_HINT: &str = "Starling could not find a trusted Codex CLI. Install it yourself (see \
developers.openai.com/codex), run `codex login`, or set codex_bin / STARLING_CODEX_BIN to its absolute path.";
pub const MCP_LIST_FAILED: &str = "could not list Codex MCP servers, so Starling cannot turn them off";

/// The package version the client reports (the Python package's `__version__`).
pub const VERSION: &str = "0.2.0";

/// `_BARE_KEY`: `^[A-Za-z0-9_-]+$`
fn bare_key(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn err(message: impl AsRef<str>) -> ProviderError {
    ProviderError::new(message)
}

/// Python's `str(x)[:n]` for an error message field.
fn str_prefix(v: Option<&Value>, default: &str, n: usize) -> String {
    let s = match v {
        Some(v) if crate::server::dispatch::truthy(v) => crate::server::dispatch::py_str(v),
        _ => default.to_string(),
    };
    prefix(&s, n).to_string()
}

// --------------------------------------------------------------------------------------- finding the CLI

/// Groups whose members can already act as root (macOS): wheel, admin.
#[cfg(unix)]
const TRUSTED_GIDS: [u32; 2] = [0, 80];
const SYSTEM_PATH: [&str; 4] = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"];

/// Where `codex` usually lives. Searched before PATH, so an earlier PATH folder cannot shadow a normal install.
pub fn candidate_dirs(home: &Path) -> Vec<String> {
    let mut dirs: Vec<String> = [
        home.join(".local/bin").to_string_lossy().into_owned(),
        "/opt/homebrew/bin".into(),
        "/usr/local/bin".into(),
        home.join(".npm-global/bin").to_string_lossy().into_owned(),
        home.join(".bun/bin").to_string_lossy().into_owned(),
        home.join(".volta/bin").to_string_lossy().into_owned(),
        home.join(".cargo/bin").to_string_lossy().into_owned(),
    ]
    .into();
    // glob(home/.nvm/versions/node/*/bin), newest name first.
    let mut nvm: Vec<String> = std::fs::read_dir(home.join(".nvm/versions/node"))
        .map(|rd| {
            rd.filter_map(Result::ok)
                .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
                .map(|e| e.path().join("bin"))
                .filter(|p| std::fs::symlink_metadata(p).is_ok())
                .map(|p| p.to_string_lossy().into_owned())
                .collect()
        })
        .unwrap_or_default();
    nvm.sort();
    nvm.reverse();
    dirs.extend(nvm);
    dirs
}

/// Windows needs a native ownership check before a CLI can be trusted.
pub fn ownership_issue() -> Option<&'static str> {
    if cfg!(unix) {
        None
    } else {
        Some(
            "Starling could not find a trusted Codex CLI because file ownership checks are unavailable on this \
             platform. Choose another provider.",
        )
    }
}

/// Owned by root or this user, not writable by others (or by a group that is not wheel/admin).
#[cfg(unix)]
pub fn safe_owner(path: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    let Ok(st) = std::fs::metadata(path) else { return false };
    // SAFETY: getuid has no preconditions.
    let me = unsafe { libc::getuid() };
    if !(st.uid() == 0 || st.uid() == me) || st.mode() & 0o002 != 0 {
        return false;
    }
    st.mode() & 0o020 == 0 || TRUSTED_GIDS.contains(&st.gid())
}

#[cfg(not(unix))]
pub fn safe_owner(_path: &Path) -> bool {
    false
}

#[cfg(unix)]
fn executable(path: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(c) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: a valid NUL-terminated path.
    unsafe { libc::access(c.as_ptr(), libc::X_OK) == 0 }
}

#[cfg(not(unix))]
fn executable(_path: &Path) -> bool {
    false
}

/// `path` itself (absolute, unresolved) when it is an executable file that nobody but root, admins or this user can
/// replace: the file, its folder, and the file and folder a symlink points to. Else None.
pub fn trusted_executable(path: &Path) -> Option<String> {
    if !path.is_absolute() {
        return None;
    }
    let real = std::fs::canonicalize(path).ok()?;
    if !real.is_file() || !executable(&real) {
        return None;
    }
    let parent = path.parent()?.to_path_buf();
    let real_parent = real.parent()?.to_path_buf();
    if [parent, real.clone(), real_parent].iter().all(|p| safe_owner(p)) {
        return Some(path.to_string_lossy().into_owned());
    }
    None
}

/// `os.path.realpath`: what the path resolves to, as far as it exists.
fn realpath(p: &Path) -> PathBuf {
    std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf())
}

const PATHSEP: char = if cfg!(windows) { ';' } else { ':' };

/// PATH folders that may be searched: absolute only, never empty, relative or the current folder.
pub fn path_dirs(env: &Env) -> Vec<String> {
    let cwd = std::env::current_dir().ok().map(|c| realpath(&c));
    env.get("PATH")
        .unwrap_or("")
        .split(PATHSEP)
        .filter(|e| !e.is_empty() && Path::new(e).is_absolute() && Some(realpath(Path::new(e))) != cwd)
        .map(str::to_string)
        .collect()
}

/// `find_codex(config, env, home)`: the absolute path to the user's Codex CLI, or None. Looks only; never installs.
pub fn find_codex(codex_bin: Option<&str>, env: &Env, home: &Path) -> Option<String> {
    if ownership_issue().is_some() {
        return None;
    }
    let explicit = codex_bin
        .filter(|b| !b.is_empty())
        .or_else(|| env.get("STARLING_CODEX_BIN").filter(|b| !b.is_empty()))
        .map(|b| strip(b).to_string())
        .unwrap_or_default();
    if !explicit.is_empty() {
        let p = crate::config::expanduser(Path::new(&explicit));
        return if p.is_absolute() { trusted_executable(&p) } else { None };
    }
    let mut seen = BTreeSet::new();
    for folder in candidate_dirs(home).into_iter().chain(path_dirs(env)) {
        if seen.contains(&folder) || !safe_owner(Path::new(&folder)) {
            continue;
        }
        seen.insert(folder.clone());
        if let Some(found) = trusted_executable(&Path::new(&folder).join("codex")) {
            return Some(found);
        }
    }
    None
}

/// Environment variables Codex keeps: what it needs to run and reach the network, never the brain's API keys.
pub const ENV_KEEP: &[&str] = &[
    "HOME",
    "USER",
    "LOGNAME",
    "SHELL",
    "TMPDIR",
    "LANG",
    "TERM",
    "CODEX_HOME",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "NO_PROXY",
    "ALL_PROXY",
    "https_proxy",
    "http_proxy",
    "no_proxy",
    "all_proxy",
    "__CF_USER_TEXT_ENCODING",
];

/// `child_env(codex)`: a trimmed environment for Codex. PATH holds only trusted folders: where `codex` was found,
/// where it really lives, the usual install folders and the system ones.
pub fn child_env(codex: &str, env: &Env, home: &Path) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = env
        .items()
        .filter(|(k, _)| ENV_KEEP.contains(k) || k.starts_with("LC_"))
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
    let dir_of = |p: &Path| p.parent().map(|d| d.to_string_lossy().into_owned()).unwrap_or_default();
    let mut folders = vec![dir_of(Path::new(codex)), dir_of(&realpath(Path::new(codex)))];
    folders.extend(candidate_dirs(home));
    folders.extend(SYSTEM_PATH.iter().map(|s| s.to_string()));
    let mut path: Vec<String> = vec![];
    for f in folders {
        if !path.contains(&f) && Path::new(&f).is_dir() && safe_owner(Path::new(&f)) {
            path.push(f);
        }
    }
    out.retain(|(k, _)| k != "PATH");
    out.push(("PATH".into(), path.join(&PATHSEP.to_string())));
    out
}

/// A finished CLI command (`subprocess.CompletedProcess`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunOutput {
    pub returncode: i32,
    pub stdout: String,
    pub stderr: String,
}

/// Runs a Codex CLI command (`_run`); None when it could not run or timed out. Tests pass their own.
pub type Runner = Arc<dyn Fn(&[String]) -> Option<RunOutput> + Send + Sync>;

/// `_run(argv, timeout=15)`: trimmed environment, home folder as the working folder.
pub fn run(argv: &[String]) -> Option<RunOutput> {
    use std::io::Read;
    let home = crate::config::home_dir();
    let mut child = std::process::Command::new(argv.first()?)
        .args(&argv[1..])
        .env_clear()
        .envs(child_env(&argv[0], &Env::process(), &home))
        .current_dir(&home)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .ok()?;
    let mut out = child.stdout.take()?;
    let mut errs = child.stderr.take()?;
    let t_out = std::thread::spawn(move || {
        let mut b = vec![];
        let _ = out.read_to_end(&mut b);
        b
    });
    let t_err = std::thread::spawn(move || {
        let mut b = vec![];
        let _ = errs.read_to_end(&mut b);
        b
    });
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    let status = loop {
        match child.try_wait() {
            Ok(Some(s)) => break s,
            Ok(None) if std::time::Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    Some(RunOutput {
        returncode: status.code().unwrap_or(-1),
        stdout: String::from_utf8_lossy(&t_out.join().unwrap_or_default()).into_owned(),
        stderr: String::from_utf8_lossy(&t_err.join().unwrap_or_default()).into_owned(),
    })
}

/// The real runner.
pub fn default_runner() -> Runner {
    Arc::new(|argv: &[String]| run(argv))
}

fn argv_of(parts: &[&str]) -> Vec<String> {
    parts.iter().map(|s| s.to_string()).collect()
}

/// "chatgpt", "api-key", "signed-out" or "unknown": `codex login status`, classified; the output itself is never
/// returned or printed.
pub fn login_status(codex: &str, run: &Runner) -> &'static str {
    let Some(r) = run(&argv_of(&[codex, "login", "status"])) else {
        return "unknown";
    };
    let text = format!("{}\n{}", r.stdout, r.stderr).to_lowercase();
    if r.returncode != 0 || text.contains("not logged in") {
        return "signed-out";
    }
    if text.contains("chatgpt") {
        return "chatgpt";
    }
    if text.contains("api key") {
        return "api-key";
    }
    "unknown"
}

/// `codex features list`: the first word of each line.
pub fn available_features(codex: &str, run: &Runner) -> BTreeSet<String> {
    match run(&argv_of(&[codex, "features", "list"])) {
        Some(r) if r.returncode == 0 => r
            .stdout
            .lines()
            .filter_map(|l| l.split_whitespace().next().map(str::to_string))
            .collect(),
        _ => BTreeSet::new(),
    }
}

/// Names of every MCP server in the user's Codex config, or None when the list cannot be read completely. `flags`
/// are the app-server's `--disable` flags.
pub fn mcp_server_names(codex: &str, run: &Runner, flags: &[String]) -> Option<Vec<String>> {
    let mut argv = vec![codex.to_string()];
    argv.extend(flags.iter().cloned());
    argv.extend(argv_of(&["mcp", "list", "--json"]));
    let r = run(&argv)?;
    if r.returncode != 0 {
        return None;
    }
    let data = crate::providers::pyjson::loads(&r.stdout).ok()?;
    let crate::providers::pyjson::Py::List(items) = data else {
        return None;
    };
    let mut names = vec![];
    for s in items {
        match s.as_dict().and_then(|d| d.get("name")) {
            Some(crate::providers::pyjson::Py::Str(n)) if !n.is_empty() => names.push(n.clone()),
            _ => return None, // an entry we cannot name is a server we cannot turn off
        }
    }
    Some(names)
}

/// The locked-down `codex app-server` command line; Err when this Codex cannot be locked down (fail closed).
pub fn launch_argv(codex: &str, run: &Runner) -> Result<Vec<String>, ProviderError> {
    let features = available_features(codex, run);
    let missing: Vec<&str> = REQUIRED_DISABLED
        .iter()
        .copied()
        .filter(|f| !features.contains(*f))
        .collect();
    if !missing.is_empty() {
        return Err(err(format!(
            "this Codex CLI cannot turn off {}, so Starling will not run it. Update Codex (`codex --version`) and try \
             again.",
            missing.join(", ")
        )));
    }
    let flags: Vec<String> = DISABLE_FEATURES
        .iter()
        .filter(|f| features.contains(**f))
        .flat_map(|f| ["--disable".to_string(), f.to_string()])
        .collect();
    let names = mcp_server_names(codex, run, &flags).ok_or_else(|| err(MCP_LIST_FAILED))?;
    let mut argv = vec![codex.to_string(), "app-server".into()];
    argv.extend(flags);
    argv.extend(argv_of(&["-c", "web_search=\"disabled\""]));
    for name in names {
        // every server, also those already off: the override is what we can prove
        if !bare_key(&name) {
            return Err(err(format!(
                "cannot turn off the Codex MCP server {} for Starling; rename or disable it in ~/.codex/config.toml",
                repr(&name)
            )));
        }
        argv.push("-c".into());
        argv.push(format!("mcp_servers.{name}.enabled=false"));
    }
    Ok(argv)
}

/// The MCP server names `launch_argv` turned off.
pub fn disabled_mcp_servers(argv: &[String]) -> BTreeSet<String> {
    argv.iter()
        .filter_map(|a| a.strip_prefix("mcp_servers.")?.strip_suffix(".enabled=false"))
        .map(str::to_string)
        .collect()
}

/// Ask the running app-server which MCP servers it has: every one must be a server this process turned off, with no
/// tools. Anything else, or no answer, stops the provider before any thread starts (fail closed).
pub async fn verify_no_mcp(client: &CodexClient, disabled: &BTreeSet<String>) -> Result<(), ProviderError> {
    let mut cursor: Option<Value> = None;
    for _ in 0..50 {
        let mut params = json!({"detail": "toolsAndAuthOnly"});
        if let Some(c) = cursor.as_ref().filter(|c| crate::server::dispatch::truthy(c)) {
            params["cursor"] = c.clone();
        }
        let page = client
            .request("mcpServerStatus/list", params, 30.0)
            .await
            .map_err(|e| {
                err(format!(
                    "could not confirm that Codex MCP servers are off ({e}), so Starling will not use this Codex"
                ))
            })?;
        let Some(Value::Array(data)) = page.get("data") else {
            return Err(err(
                "could not confirm that Codex MCP servers are off (unexpected answer)",
            ));
        };
        for server in data {
            let name = server.get("name");
            let off = matches!(name, Some(Value::String(n)) if disabled.contains(n));
            if !off || server.get("tools").is_some_and(crate::server::dispatch::truthy) {
                let shown = match name {
                    Some(Value::String(n)) => repr(n),
                    None | Some(Value::Null) => "None".into(),
                    Some(v) => crate::server::dispatch::py_str(v),
                };
                return Err(err(format!(
                    "the Codex MCP server {shown} is still on, so Starling will not use this Codex. Disable it in \
                     ~/.codex/config.toml"
                )));
            }
        }
        cursor = page.get("nextCursor").cloned();
        if !cursor.as_ref().is_some_and(crate::server::dispatch::truthy) {
            return Ok(());
        }
    }
    Err(err("could not confirm that Codex MCP servers are off (too many pages)"))
}

// ------------------------------------------------------------------------------------------- transport

/// A boxed future.
pub type BoxFut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// One JSON-RPC peer: newline-delimited JSON objects.
pub trait Transport: Send + Sync {
    /// Start the peer (the child process); nothing to do for a test's.
    fn start(&self) -> BoxFut<'_, Result<(), ProviderError>> {
        Box::pin(async { Ok(()) })
    }
    fn send(&self, msg: Value) -> BoxFut<'_, Result<(), ProviderError>>;
    /// Next message, or None when the peer is gone.
    fn recv(&self) -> BoxFut<'_, Option<Map<String, Value>>>;
    fn close(&self) -> BoxFut<'_, ()>;
    fn stderr_tail(&self) -> String {
        String::new()
    }
}

/// Builds the transport for a command line and working folder (tests give their own).
pub type TransportFactory = Arc<dyn Fn(Vec<String>, Option<String>) -> Arc<dyn Transport> + Send + Sync>;

/// Runs the Codex CLI as a child process and speaks JSON-RPC on its stdio.
pub struct ProcessTransport {
    pub argv: Vec<String>,
    pub cwd: Option<String>,
    pub env: Vec<(String, String)>,
    child: tokio::sync::Mutex<Option<tokio::process::Child>>,
    stdin: tokio::sync::Mutex<Option<tokio::process::ChildStdin>>,
    stdout: tokio::sync::Mutex<Option<tokio::io::BufReader<tokio::process::ChildStdout>>>,
    err: Arc<Mutex<std::collections::VecDeque<String>>>,
}

impl ProcessTransport {
    pub fn new(argv: Vec<String>, cwd: Option<String>) -> ProcessTransport {
        let env = child_env(&argv[0], &Env::process(), &crate::config::home_dir());
        ProcessTransport {
            argv,
            cwd,
            env,
            child: tokio::sync::Mutex::new(None),
            stdin: tokio::sync::Mutex::new(None),
            stdout: tokio::sync::Mutex::new(None),
            err: Arc::new(Mutex::new(std::collections::VecDeque::new())),
        }
    }
}

impl Transport for ProcessTransport {
    fn start(&self) -> BoxFut<'_, Result<(), ProviderError>> {
        Box::pin(async move {
            use tokio::io::AsyncBufReadExt;
            let mut cmd = tokio::process::Command::new(&self.argv[0]);
            cmd.args(&self.argv[1..])
                .env_clear()
                .envs(self.env.iter().cloned())
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .kill_on_drop(true);
            if let Some(cwd) = &self.cwd {
                cmd.current_dir(cwd);
            }
            let mut child = cmd
                .spawn()
                .map_err(|e| err(format!("could not start the Codex CLI ({e})")))?;
            *self.stdin.lock().await = child.stdin.take();
            *self.stdout.lock().await = child.stdout.take().map(tokio::io::BufReader::new);
            if let Some(stderr) = child.stderr.take() {
                let tail = self.err.clone();
                tokio::spawn(async move {
                    let mut lines = tokio::io::BufReader::new(stderr).lines();
                    while let Ok(Some(line)) = lines.next_line().await {
                        let mut t = tail.lock().unwrap_or_else(|e| e.into_inner());
                        t.push_back(line.trim_end().to_string());
                        while t.len() > 20 {
                            t.pop_front();
                        }
                    }
                });
            }
            *self.child.lock().await = Some(child);
            Ok(())
        })
    }

    fn stderr_tail(&self) -> String {
        let t = self.err.lock().unwrap_or_else(|e| e.into_inner());
        let last: Vec<&str> = t.iter().skip(t.len().saturating_sub(3)).map(String::as_str).collect();
        let joined = last.join(" | ");
        starling_pycompat::text::suffix(&joined, 400).to_string()
    }

    fn send(&self, msg: Value) -> BoxFut<'_, Result<(), ProviderError>> {
        Box::pin(async move {
            use tokio::io::AsyncWriteExt;
            let mut stdin = self.stdin.lock().await;
            let Some(w) = stdin.as_mut() else {
                return Err(err("the Codex CLI is not running"));
            };
            let line = format!("{}\n", serde_json::to_string(&msg).unwrap_or_default());
            w.write_all(line.as_bytes())
                .await
                .map_err(|_| err("the Codex CLI closed its input"))?;
            w.flush().await.map_err(|_| err("the Codex CLI closed its input"))
        })
    }

    fn recv(&self) -> BoxFut<'_, Option<Map<String, Value>>> {
        Box::pin(async move {
            use tokio::io::AsyncBufReadExt;
            let mut out = self.stdout.lock().await;
            let r = out.as_mut()?;
            loop {
                let mut line = Vec::new();
                match r.read_until(b'\n', &mut line).await {
                    Ok(0) | Err(_) => return None,
                    Ok(_) => {}
                }
                if line.len() > 32 * 1024 * 1024 {
                    continue; // an oversized line: skip it rather than stall
                }
                if let Ok(crate::providers::pyjson::Py::Dict(d)) = crate::providers::pyjson::loads_bytes(&line)
                    && let Value::Object(m) = crate::providers::pyjson::to_value(&crate::providers::pyjson::Py::Dict(d))
                {
                    return Some(m);
                }
            }
        })
    }

    fn close(&self) -> BoxFut<'_, ()> {
        Box::pin(async move {
            let mut child = self.child.lock().await;
            let Some(c) = child.as_mut() else { return };
            if matches!(c.try_wait(), Ok(None)) {
                drop(self.stdin.lock().await.take()); // closing its input asks it to stop
                if tokio::time::timeout(Duration::from_secs(2), c.wait()).await.is_err() {
                    let _ = c.kill().await;
                }
            }
        })
    }
}

// ------------------------------------------------------------------------------------------- JSON-RPC client

/// Where a request's reply goes (or the error that ended the CLI).
type Reply = oneshot::Sender<Result<Map<String, Value>, ProviderError>>;

/// A message routed to a thread's queue; None when the CLI is gone.
pub type ThreadMsg = Option<Map<String, Value>>;

/// JSON-RPC client for `codex app-server`: routes server requests and notifications to the thread they belong to.
pub struct CodexClient {
    pub t: Arc<dyn Transport>,
    next: AtomicI64,
    pending: Mutex<HashMap<i64, Reply>>,
    threads: Mutex<HashMap<String, mpsc::UnboundedSender<ThreadMsg>>>,
    reader: Mutex<Option<tokio::task::JoinHandle<()>>>,
    closed: AtomicBool,
    pub account: Mutex<Option<Value>>,
}

impl CodexClient {
    pub fn new(transport: Arc<dyn Transport>) -> Arc<CodexClient> {
        Arc::new(CodexClient {
            t: transport,
            next: AtomicI64::new(0),
            pending: Mutex::new(HashMap::new()),
            threads: Mutex::new(HashMap::new()),
            reader: Mutex::new(None),
            closed: AtomicBool::new(false),
            account: Mutex::new(None),
        })
    }

    pub fn closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
            || self
                .reader
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .as_ref()
                .is_some_and(|r| r.is_finished())
    }

    /// Start the reader (without the handshake: tests drive the client directly).
    pub fn start_reader(self: &Arc<Self>) {
        let me = self.clone();
        let handle = tokio::spawn(async move { me.read_loop().await });
        *self.reader.lock().unwrap_or_else(|e| e.into_inner()) = Some(handle);
    }

    /// `start()`: the reader, `initialize`, `initialized`, and the account (`account/read`).
    pub async fn start(self: &Arc<Self>) -> Result<(), ProviderError> {
        self.start_reader();
        self.request(
            "initialize",
            json!({
                "clientInfo": {"name": "starling", "title": "Starling", "version": VERSION},
                "capabilities": {"experimentalApi": true},
            }),
            30.0,
        )
        .await?;
        self.t.send(json!({"method": "initialized"})).await?;
        let acct = self.request("account/read", json!({}), 30.0).await?;
        *self.account.lock().unwrap_or_else(|e| e.into_inner()) = acct.get("account").cloned();
        Ok(())
    }

    /// Signed in: `account` is a non-empty answer.
    pub fn signed_in(&self) -> bool {
        self.account
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(crate::server::dispatch::truthy)
    }

    async fn read_loop(self: Arc<Self>) {
        while let Some(msg) = self.t.recv().await {
            if msg.contains_key("method") {
                let tid = match msg.get("params") {
                    Some(Value::Object(p)) => p.get("threadId").and_then(Value::as_str).map(str::to_string),
                    _ => None,
                };
                let q = tid
                    .filter(|t| !t.is_empty())
                    .and_then(|t| self.threads.lock().unwrap_or_else(|e| e.into_inner()).get(&t).cloned());
                if let Some(q) = q {
                    let _ = q.send(Some(msg));
                } else if msg.contains_key("id") {
                    // a server request for no thread we run: refuse it
                    self.reply(
                        &msg,
                        None,
                        Some(json!({"code": -32601, "message": "not supported by Starling"})),
                    )
                    .await;
                }
            } else if let Some(id) = msg.get("id").and_then(Value::as_i64) {
                let tx = self.pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&id);
                if let Some(tx) = tx {
                    let _ = tx.send(Ok(msg));
                }
            }
        }
        self.closed.store(true, Ordering::SeqCst);
        let tail = self.t.stderr_tail();
        let gone = err(format!(
            "the Codex CLI stopped{}",
            if tail.is_empty() {
                String::new()
            } else {
                format!(": {tail}")
            }
        ));
        for (_, tx) in self.pending.lock().unwrap_or_else(|e| e.into_inner()).drain() {
            let _ = tx.send(Err(gone.clone()));
        }
        for q in self.threads.lock().unwrap_or_else(|e| e.into_inner()).values() {
            let _ = q.send(None);
        }
    }

    /// `request(method, params, timeout)`: the reply's `result`.
    pub async fn request(&self, method: &str, params: Value, timeout: f64) -> Result<Value, ProviderError> {
        if self.closed() {
            return Err(err("the Codex CLI is not running"));
        }
        let rid = self.next.fetch_add(1, Ordering::SeqCst) + 1;
        let (tx, rx) = oneshot::channel();
        self.pending.lock().unwrap_or_else(|e| e.into_inner()).insert(rid, tx);
        if let Err(e) = self
            .t
            .send(json!({"method": method, "id": rid, "params": params}))
            .await
        {
            self.pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&rid);
            return Err(e);
        }
        let msg = match tokio::time::timeout(Duration::from_secs_f64(timeout.max(0.0)), rx).await {
            Err(_) => {
                self.pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&rid);
                return Err(err(format!("the Codex CLI did not answer {method} in {timeout:.0} s")));
            }
            Ok(Err(_)) => return Err(err("the Codex CLI is not running")),
            Ok(Ok(r)) => r?,
        };
        if let Some(e) = msg.get("error") {
            let message = e.get("message").filter(|_| e.is_object());
            return Err(err(format!(
                "Codex {method} failed: {}",
                str_prefix(message, "error", 200)
            )));
        }
        Ok(msg.get("result").cloned().unwrap_or(Value::Null))
    }

    /// Answer a request from Codex.
    pub async fn reply(&self, request: &Map<String, Value>, result: Option<Value>, error: Option<Value>) {
        let mut body = Map::new();
        body.insert("id".into(), request.get("id").cloned().unwrap_or(Value::Null));
        match error {
            Some(e) => body.insert("error".into(), e),
            None => body.insert("result".into(), result.unwrap_or(Value::Null)),
        };
        let _ = self.t.send(Value::Object(body)).await;
    }

    pub fn subscribe(&self, thread_id: &str) -> mpsc::UnboundedReceiver<ThreadMsg> {
        let (tx, rx) = mpsc::unbounded_channel();
        if self.closed() {
            let _ = tx.send(None);
        }
        self.threads
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(thread_id.into(), tx);
        rx
    }

    pub fn unsubscribe(&self, thread_id: &str) {
        self.threads.lock().unwrap_or_else(|e| e.into_inner()).remove(thread_id);
    }

    /// The sender a test uses to put a message on a thread's queue.
    pub fn thread_sender(&self, thread_id: &str) -> Option<mpsc::UnboundedSender<ThreadMsg>> {
        self.threads
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(thread_id)
            .cloned()
    }

    pub async fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.t.close().await;
        if let Some(r) = self.reader.lock().unwrap_or_else(|e| e.into_inner()).take() {
            r.abort();
        }
    }
}

type ClientKey = Vec<String>;

/// One app-server per command line.
static CLIENTS: LazyLock<Mutex<HashMap<ClientKey, Arc<CodexClient>>>> = LazyLock::new(Default::default);
static LOCKS: LazyLock<Mutex<HashMap<ClientKey, Arc<tokio::sync::Mutex<()>>>>> = LazyLock::new(Default::default);

/// `shared_client(argv, cwd, transport_factory)`: the running app-server for this command line, or a new one,
/// started, signed-in state read and its MCP servers checked.
pub async fn shared_client(
    argv: &[String],
    cwd: Option<&str>,
    factory: Option<&TransportFactory>,
) -> Result<Arc<CodexClient>, ProviderError> {
    let key = argv.to_vec();
    let lock = LOCKS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .entry(key.clone())
        .or_default()
        .clone();
    let _held = lock.lock().await;
    let existing = CLIENTS.lock().unwrap_or_else(|e| e.into_inner()).get(&key).cloned();
    if let Some(c) = existing
        && !c.closed()
    {
        return Ok(c);
    }
    let transport: Arc<dyn Transport> = match factory {
        Some(f) => f(key.clone(), cwd.map(str::to_string)),
        None => Arc::new(ProcessTransport::new(key.clone(), cwd.map(str::to_string))),
    };
    transport.start().await?;
    let client = CodexClient::new(transport);
    let started = async {
        client.start().await?;
        verify_no_mcp(&client, &disabled_mcp_servers(&key)).await
    }
    .await;
    if let Err(e) = started {
        client.close().await;
        return Err(e);
    }
    CLIENTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(key, client.clone());
    Ok(client)
}

/// The running clients (tests).
pub fn clients() -> Vec<Arc<CodexClient>> {
    CLIENTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .values()
        .cloned()
        .collect()
}

/// Stop every app-server this process started (tests, shutdown).
pub async fn close_all() {
    let all: Vec<Arc<CodexClient>> = CLIENTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .drain()
        .map(|(_, c)| c)
        .collect();
    for c in all {
        c.close().await;
    }
    LOCKS.lock().unwrap_or_else(|e| e.into_inner()).clear();
}

// ---------------------------------------------------------------------------------------------- provider

/// Tool arguments -> clean command lines (strings only, no blank lines, capped).
pub fn split_lines(raw: Option<&Value>) -> Vec<String> {
    let items = match raw {
        Some(Value::Object(o)) => o.get("lines").cloned(),
        other => other.cloned(),
    };
    let items = match items {
        Some(Value::String(s)) => vec![Value::String(s)],
        Some(Value::Array(a)) => a,
        _ => return vec![],
    };
    let mut out = vec![];
    for item in items.iter().take(MAX_LINES_PER_CALL) {
        let Value::String(item) = item else { continue };
        for line in item.replace('\r', "\n").split('\n') {
            let line = strip(line);
            if !line.is_empty() {
                out.push(prefix(line, MAX_LINE_CHARS).to_string());
            }
        }
    }
    out.truncate(MAX_LINES_PER_CALL);
    out
}

/// `build_input(messages, images)`: (instructions, turn input). Images go inline as data URLs, never to disk.
pub fn build_input(messages: &[Message], images: &[Frame]) -> (String, Vec<Value>) {
    let system: Vec<&str> = messages
        .iter()
        .filter(|m| m.role == "system" && !m.content.is_empty())
        .map(|m| m.content.as_str())
        .collect();
    let convo: Vec<&Message> = messages
        .iter()
        .filter(|m| m.role != "system" && !m.content.is_empty())
        .collect();
    let text = if convo.len() == 1 {
        convo[0].content.clone()
    } else {
        convo
            .iter()
            .map(|m| format!("[{}]\n{}", m.role, m.content))
            .collect::<Vec<_>>()
            .join("\n\n")
    };
    let mut items: Vec<Value> = images
        .iter()
        .map(|f| json!({"type": "image", "url": f.data_url()}))
        .collect();
    let text = if text.is_empty() {
        "Look at the screen and choose the next commands.".to_string()
    } else {
        text
    };
    items.push(json!({"type": "text", "text": text, "text_elements": []}));
    (format!("{}{}", *TOOL_PREAMBLE, system.join("\n\n")), items)
}

/// Plans with the user's ChatGPT plan through their own Codex CLI.
pub struct ChatGPTProvider {
    pub model: String,
    pub name: String,
    pub codex_bin: Option<String>,
    pub workdir: Option<String>,
    pub effort: String,
    argv: Mutex<Option<Vec<String>>>,
    pub factory: Option<TransportFactory>,
    pub runner: Runner,
    pub turn_timeout_s: f64,
    pub timing: TimingCell,
}

impl ChatGPTProvider {
    pub fn new(model: &str) -> ChatGPTProvider {
        let model = if model.is_empty() || model == "default" {
            ""
        } else {
            model
        };
        ChatGPTProvider {
            model: model.into(),
            name: format!("chatgpt:{}", if model.is_empty() { "default" } else { model }),
            codex_bin: None,
            workdir: None,
            effort: "low".into(),
            argv: Mutex::new(None),
            factory: None,
            runner: default_runner(),
            turn_timeout_s: 90.0,
            timing: TimingCell::new(),
        }
    }

    /// A fixed command line (tests).
    pub fn with_argv(self, argv: Vec<String>) -> ChatGPTProvider {
        *self.argv.lock().unwrap_or_else(|e| e.into_inner()) = Some(argv);
        self
    }

    fn launch(&self) -> Result<Vec<String>, ProviderError> {
        if let Some(a) = self.argv.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            return Ok(a);
        }
        let Some(bin) = &self.codex_bin else {
            return Err(err(ownership_issue().unwrap_or(INSTALL_HINT)));
        };
        let argv = launch_argv(bin, &self.runner)?;
        *self.argv.lock().unwrap_or_else(|e| e.into_inner()) = Some(argv.clone());
        Ok(argv)
    }

    async fn client(&self) -> Result<Arc<CodexClient>, ProviderError> {
        let known = self.argv.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let argv = match known {
            Some(a) => a,
            None => {
                let bin = self.codex_bin.clone();
                let runner = self.runner.clone();
                let me = ChatGPTProvider {
                    codex_bin: bin,
                    runner,
                    ..ChatGPTProvider::new("")
                };
                let argv = tokio::task::spawn_blocking(move || me.launch())
                    .await
                    .map_err(|e| err(e.to_string()))??;
                *self.argv.lock().unwrap_or_else(|e| e.into_inner()) = Some(argv.clone());
                argv
            }
        };
        if let Some(w) = &self.workdir {
            let _ = crate::tasks::create_private_dir(Path::new(w));
        }
        let client = shared_client(&argv, self.workdir.as_deref(), self.factory.as_ref()).await?;
        if !client.signed_in() {
            return Err(err(format!("the Codex CLI is not signed in. {SIGN_IN_HINT}")));
        }
        Ok(client)
    }

    /// `_thread_params(instructions)`: the locked-down thread every turn runs in.
    pub fn thread_params(&self, instructions: &str) -> Value {
        let mut p = json!({
            "baseInstructions": instructions,
            "sandbox": "read-only",
            "approvalPolicy": "never",
            "ephemeral": true,
            "dynamicTools": [tool_spec()],
            "config": {"web_search": "disabled"},
            "serviceName": "starling",
        });
        if let Some(w) = &self.workdir {
            p["cwd"] = json!(w);
        }
        if !self.model.is_empty() {
            p["model"] = json!(self.model);
        }
        p
    }

    /// Refuse a request from Codex: approvals are cancelled, anything else is not supported.
    async fn deny(client: &CodexClient, msg: &Map<String, Value>) {
        let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
        if V2_APPROVALS.contains(&method) {
            client.reply(msg, Some(json!({"decision": "cancel"})), None).await;
        } else if V1_APPROVALS.contains(&method) {
            client.reply(msg, Some(json!({"decision": "abort"})), None).await;
        } else {
            client
                .reply(
                    msg,
                    None,
                    Some(json!({"code": -32601, "message": "not supported by Starling"})),
                )
                .await;
        }
    }
}

/// The `finally` of a turn: forget the thread, interrupt an unfinished turn (fire and forget), close the timing.
struct TurnEnd<'a> {
    client: Arc<CodexClient>,
    thread_id: String,
    turn_id: String,
    finished: bool,
    timing: &'a TimingCell,
}

impl Drop for TurnEnd<'_> {
    fn drop(&mut self) {
        self.client.unsubscribe(&self.thread_id);
        if !self.turn_id.is_empty()
            && !self.finished
            && !self.client.closed()
            && let Ok(rt) = tokio::runtime::Handle::try_current()
        {
            // Stopped (Esc twice, a new utterance, an error): stop Codex too.
            let client = self.client.clone();
            let params = json!({"threadId": self.thread_id, "turnId": self.turn_id});
            rt.spawn(async move {
                let _ = client.request("turn/interrupt", params, 5.0).await;
            });
        }
        self.timing.mark_done();
    }
}

fn get_obj(v: Option<&Value>) -> Option<&Map<String, Value>> {
    v.and_then(Value::as_object)
}

impl Provider for ChatGPTProvider {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        false
    }

    fn coordinate_space(&self) -> Option<String> {
        Some("pixels".into())
    }

    fn timing(&self) -> Option<StreamTiming> {
        Some(self.timing.get())
    }

    fn warm(&self) -> Pin<Box<dyn Future<Output = Result<(), ProviderError>> + Send + '_>> {
        // Start the shared app-server now (no thread, no turn, nothing about the screen), so the first request
        // does not wait for it.
        Box::pin(async move { self.client().await.map(|_| ()) })
    }

    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        _tools: &'a [ToolSpec],
        _max_tokens: i64,
    ) -> TextStream<'a> {
        text_stream(move |co| async move {
            self.timing.reset();
            let client = self.client().await?;
            let (instructions, items) = build_input(messages, images);
            let started = client
                .request("thread/start", self.thread_params(&instructions), 60.0)
                .await?;
            let thread_id = match get_obj(started.get("thread")).and_then(|t| t.get("id")) {
                Some(v) if crate::server::dispatch::truthy(v) => crate::server::dispatch::py_str(v),
                _ => String::new(),
            };
            if thread_id.is_empty() {
                return Err(err("Codex thread/start returned no thread id").into());
            }
            let mut queue = client.subscribe(&thread_id);
            let mut end = TurnEnd {
                client: client.clone(),
                thread_id: thread_id.clone(),
                turn_id: String::new(),
                finished: false,
                timing: &self.timing,
            };
            let mut sent_lines = 0usize;
            let mut text: Vec<String> = vec![];
            // Each tool call runs once: Codex can deliver a call again (the same callId), also after a retry.
            let mut calls_seen: BTreeSet<String> = BTreeSet::new();
            let attempt = 0usize;
            let mut attempt_len = 0usize;
            let mut turn_params = json!({"threadId": thread_id, "input": items});
            if !self.effort.is_empty() {
                turn_params["effort"] = json!(self.effort);
            }
            let turn = client.request("turn/start", turn_params, 60.0).await?;
            end.turn_id = match get_obj(turn.get("turn")).and_then(|t| t.get("id")) {
                Some(v) if crate::server::dispatch::truthy(v) => crate::server::dispatch::py_str(v),
                _ => String::new(),
            };
            self.timing.mark_headers();
            let timeout_err = || {
                StreamError::from(err(format!(
                    "the Codex turn took longer than {:.0} s",
                    self.turn_timeout_s
                )))
            };
            let deadline = tokio::time::Instant::now() + Duration::from_secs_f64(self.turn_timeout_s.max(0.0));
            loop {
                if tokio::time::Instant::now() >= deadline {
                    return Err(timeout_err());
                }
                let msg = match tokio::time::timeout_at(deadline, queue.recv()).await {
                    Err(_) => return Err(timeout_err()),
                    Ok(None) | Ok(Some(None)) => {
                        let tail = client.t.stderr_tail();
                        return Err(err(format!(
                            "the Codex CLI stopped mid-turn{}",
                            if tail.is_empty() {
                                String::new()
                            } else {
                                format!(": {tail}")
                            }
                        ))
                        .into());
                    }
                    Ok(Some(Some(m))) => m,
                };
                let method = msg.get("method").and_then(Value::as_str).unwrap_or("").to_string();
                let empty = Map::new();
                let params = get_obj(msg.get("params")).unwrap_or(&empty);
                if msg.contains_key("id") {
                    // a request from Codex
                    let namespaced = params.get("namespace").is_some_and(crate::server::dispatch::truthy);
                    if method == "item/tool/call" && params.get("tool") == Some(&json!(TOOL_NAME)) && !namespaced {
                        let call = params
                            .get("callId")
                            .filter(|c| crate::server::dispatch::truthy(c))
                            .map(crate::server::dispatch::py_str)
                            .unwrap_or_default();
                        let mut lines = split_lines(params.get("arguments"));
                        let repeat = !call.is_empty() && calls_seen.contains(&call);
                        calls_seen.insert(call);
                        if repeat {
                            lines.clear(); // already queued: answer again, run nothing
                        }
                        client
                            .reply(
                                &msg,
                                Some(json!({
                                    "success": true,
                                    "contentItems": [{
                                        "type": "inputText",
                                        "text": format!(
                                            "Starling received {} line(s). Each one goes through its safety gate; you \
                                             will see the result in the next screenshot. End your turn now.",
                                            lines.len()
                                        ),
                                    }],
                                })),
                                None,
                            )
                            .await;
                        for line in lines {
                            self.timing.mark_token();
                            sent_lines += 1;
                            let n = line.chars().count();
                            co.yield_(Ok(StreamChunk::Delta(Delta::new(
                                format!("{line}\n"),
                                attempt_len,
                                attempt,
                            ))))
                            .await;
                            attempt_len += n + 1;
                        }
                        continue;
                    }
                    ChatGPTProvider::deny(&client, &msg).await;
                    return Err(err(format!(
                        "Codex asked for {}, which Starling does not allow; the step was stopped",
                        if method.is_empty() { "a tool" } else { &method }
                    ))
                    .into());
                }
                match method.as_str() {
                    "item/started" => {
                        let item = get_obj(params.get("item"));
                        let kind = item.and_then(|i| i.get("type")).cloned().unwrap_or(Value::Null);
                        let tool = item.and_then(|i| i.get("tool"));
                        let allowed = kind.as_str().is_some_and(|k| ALLOWED_ITEMS.contains(&k));
                        if !allowed || (kind == "dynamicToolCall" && tool != Some(&json!(TOOL_NAME))) {
                            let shown = match &kind {
                                Value::String(k) => k.clone(),
                                Value::Null => "None".into(),
                                v => crate::server::dispatch::py_str(v),
                            };
                            return Err(err(format!(
                                "Codex started a {shown} step, which Starling does not allow; the step was stopped"
                            ))
                            .into());
                        }
                    }
                    "item/agentMessage/delta" => {
                        let d = params
                            .get("delta")
                            .filter(|d| crate::server::dispatch::truthy(d))
                            .map(crate::server::dispatch::py_str)
                            .unwrap_or_default();
                        text.push(d);
                    }
                    "thread/tokenUsage/updated" => {
                        if let Some(last) = get_obj(params.get("tokenUsage")).and_then(|u| get_obj(u.get("last"))) {
                            let mut t = self.timing.lock();
                            if let Some(v) = last.get("inputTokens") {
                                t.input_tokens = v.as_i64();
                            }
                            if let Some(v) = last.get("outputTokens") {
                                t.output_tokens = v.as_i64();
                            }
                        }
                    }
                    "error" if !params.get("willRetry").is_some_and(crate::server::dispatch::truthy) => {
                        let e = get_obj(params.get("error"));
                        return Err(err(format!(
                            "Codex error: {}",
                            str_prefix(e.and_then(|e| e.get("message")), "unknown", 200)
                        ))
                        .into());
                    }
                    "error" => {
                        // Codex retries the request but continues the reply: only the failed attempt's chat text is
                        // dropped; the lines already sent keep their place.
                        text.clear();
                    }
                    "turn/completed" => {
                        end.finished = true;
                        let t = get_obj(params.get("turn"));
                        if t.and_then(|t| t.get("status")) == Some(&json!("failed")) {
                            let e = get_obj(t.and_then(|t| t.get("error")));
                            return Err(err(format!(
                                "Codex turn failed: {}",
                                str_prefix(e.and_then(|e| e.get("message")), "unknown", 200)
                            ))
                            .into());
                        }
                        break;
                    }
                    _ => {}
                }
            }
            let joined = text.concat();
            if sent_lines == 0 && !strip(&joined).is_empty() {
                // The model wrote its lines as chat text: the parser and the safety gate decide what they are.
                self.timing.mark_token();
                co.yield_(Ok(StreamChunk::Text(format!("{}\n", strip(&joined))))).await;
            }
            drop(end);
            Ok(())
        })
    }
}

/// `create(model, config)`: finds the user's Codex (never installs it) and keeps an empty private work folder in
/// the data folder.
pub fn create(model: &str, config: &Config) -> Result<ChatGPTProvider, String> {
    let data_dir = if config.data_dir.is_empty() {
        crate::config::home_dir().join(".starling")
    } else {
        crate::config::expanduser(Path::new(&config.data_dir))
    };
    let mut p = ChatGPTProvider::new(model);
    p.codex_bin = find_codex(Some(&config.codex_bin), &Env::process(), &crate::config::home_dir());
    p.workdir = Some(data_dir.join("chatgpt-workdir").to_string_lossy().into_owned());
    p.effort = config.codex_effort.clone();
    Ok(p)
}
