//! Commands on the new agent brain (Settings → Commands & AI → "Use the new agent brain", on by default), and Live mode:
//! the ported planner loop runs the task, each command line acting as soon as the model has written it.
//!
//! The brain's `Session` runs here, in this process, on its own tokio runtime (`server::serve`, through a relay that
//! [`Hangup`] ends at once). The client that captures the screen and posts input is starling-client-core with the
//! PC's own backends (starling-windows on Windows, starling-linux on Linux): the same two halves as the brain and its
//! client, joined by channels instead of a WebSocket.
//!
//! In Murmur the brain is called Murmur, keeps its tasks in Murmur's app data folder, and takes keys and URLs from
//! Murmur only (the Credential Manager / keyring and Murmur's settings; never the environment, never Murmur Cloud).
//! The safety gate's questions go to Murmur's "Go ahead?" dialog ([`ConfirmUi`]; no answer in time is a no and the
//! dialog closes). The planner's `murmur "<request>"` line hands a request to Murmur's own agent ([`MurmurLines`]).
//! The user's final words steer a task started early on a partial transcript ([`Correction`]).
//!
//! Seam left for later: the pointer lane (`point "..."` lines need Dexter's WebSocket; with none they end "cannot reach
//! dexter-server", as the brain says).

use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::sync::Arc;
use std::time::{Duration, Instant};

use starling_brain::config::Config;
use starling_brain::providers::base::set_key_lookup;
use starling_brain::brain::r#loop::{AppLines, BoxFuture};
use starling_brain::server::dispatch::loop_factory_with;
use starling_brain::server::session::{Incoming as BrainIn, Outgoing as BrainOut, Session, SessionEnv};
use starling_client_core::safety::ConfirmPolicy;
use starling_client_core::backend::Backends;
use starling_client_core::protocol::{BrainEvent, Mode};
use starling_client_core::session::{Client, ClientConfig, UserMonitor};
use starling_client_core::transport::{Incoming, Transport};
use tokio::sync::mpsc::UnboundedSender;

/// The model for commands, as the brain names it.
#[derive(Clone, Debug, PartialEq)]
pub struct BrainModel {
    /// "ollama:qwen3:4b", "anthropic:claude-haiku-5-5", "openai:gpt-6-luna", "sarvam:sarvam-105b". Never Murmur
    /// Cloud: the brain plans from screenshots, and Murmur Cloud never gets screen pictures.
    pub spec: String,
    /// Sarvam's chat API without `/chat/completions` ("https://api.sarvam.ai/v2").
    pub sarvam_base: String,
}

/// Murmur's key for a vendor of the brain: "anthropic", "openai", "sarvam".
pub type KeyLookup = Arc<dyn Fn(&str) -> Option<String> + Send + Sync>;

/// Murmur's own agent for the planner's `murmur "<request>"` lines: the request in, its answer (Ok) or why not (Err)
/// out. It blocks (agent.rs); it runs on the brain runtime's blocking pool. `should_stop` turns true on a stop.
pub type MurmurDelegate = Arc<dyn Fn(&str, &dyn Fn() -> bool) -> Result<String, String> + Send + Sync>;

/// The line's verb.
pub const MURMUR_VERB: &str = "murmur";

/// The prompt addition, marked as Murmur's, only on brains that have the line.
pub const MURMUR_HINT: &str = "[Murmur: one more line] This agent runs inside Murmur, the user's voice assistant. \
    Besides the lines above you may write: murmur \"<request>\". It hands the request, in plain words, to Murmur's own \
    agent, which can find files on this computer, answer from the user's memory and meeting notes, run quick commands \
    and system settings (volume, brightness, Wi-Fi, Bluetooth, lock screen, media), read and use browser tabs, search \
    the web, send messages and run coding helpers. Its answer comes back next turn. Use it for those things, not for \
    steps you can do on the screen, and write it as the last line of a turn.";

/// `murmur "<request>"`: the planner hands one request to Murmur's own agent, so Murmur's features the brain has no
/// line for stay reachable. The brain gates the line like any other; Murmur's agent keeps its own confirmations.
pub struct MurmurLines {
    pub delegate: MurmurDelegate,
    /// This session's hand-over gate (see [`HandOver`]).
    pub hand_over: Arc<HandOver>,
}

/// Between a request handed to Murmur's agent and a restart on the user's final words, whichever comes first wins,
/// atomically: once a request is handed over, the task never starts again (it could do it twice); once a restart is
/// decided, no request is handed over any more (the old task is being replaced).
#[derive(Default)]
pub struct HandOver(std::sync::atomic::AtomicU8);

impl HandOver {
    const OPEN: u8 = 0;
    const HANDED: u8 = 1;
    const RESTARTING: u8 = 2;

    /// A request is about to go to Murmur's agent: false when a restart was decided first (then it doesn't go).
    pub fn hand_over(&self) -> bool {
        use std::sync::atomic::Ordering::SeqCst;
        match self.0.compare_exchange(Self::OPEN, Self::HANDED, SeqCst, SeqCst) {
            Ok(_) => true,
            Err(now) => now == Self::HANDED,
        }
    }

    /// The task is to start again: false when a request was handed over first (then it must not).
    pub fn restart(&self) -> bool {
        use std::sync::atomic::Ordering::SeqCst;
        self.0.compare_exchange(Self::OPEN, Self::RESTARTING, SeqCst, SeqCst).is_ok()
    }

    #[cfg(test)]
    pub fn handed(&self) -> bool {
        self.0.load(std::sync::atomic::Ordering::SeqCst) == Self::HANDED
    }
}

impl AppLines for MurmurLines {
    fn verbs(&self) -> Vec<String> {
        vec![MURMUR_VERB.to_string()]
    }

    fn hint(&self) -> String {
        MURMUR_HINT.to_string()
    }

    fn run<'a>(
        &'a self,
        _verb: &'a str,
        text: &'a str,
        should_stop: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> BoxFuture<'a, Result<String, String>> {
        let handed = self.hand_over.hand_over();
        let delegate = self.delegate.clone();
        let text = text.to_string();
        Box::pin(async move {
            if !handed {
                return Err("not handed over: the task is starting again with the user's whole request".into());
            }
            tokio::task::spawn_blocking(move || delegate(&text, &|| should_stop()))
                .await
                .unwrap_or_else(|e| Err(format!("Murmur's agent stopped: {e}")))
        })
    }
}

/// The brain's incoming messages through a relay that [`Hangup::close`] ends at once, even while other senders (the
/// memory and Live side channels, the microphone's sink) are still alive: `server::serve` then returns, so the session
/// stops its task right away instead of waiting for every sender to drop.
pub struct Hangup(Arc<tokio::sync::Notify>);

impl Hangup {
    pub fn close(&self) {
        self.0.notify_one(); // kept as a permit if the relay is busy
    }
}

pub fn closable(
    runtime: &tokio::runtime::Runtime,
    mut from_client: tokio::sync::mpsc::UnboundedReceiver<BrainIn>,
) -> (tokio::sync::mpsc::UnboundedReceiver<BrainIn>, Hangup) {
    let (to_serve, for_serve) = tokio::sync::mpsc::unbounded_channel();
    let hangup = Arc::new(tokio::sync::Notify::new());
    let wait = hangup.clone();
    runtime.spawn(async move {
        loop {
            tokio::select! {
                biased;
                _ = wait.notified() => break,
                m = from_client.recv() => match m {
                    Some(m) => {
                        if to_serve.send(m).is_err() {
                            break;
                        }
                    }
                    None => break,
                },
            }
        }
        // `to_serve` drops here: serve sees the client hang up.
    });
    (for_serve, Hangup(hangup))
}

/// How long one task may run.
const TASK_BUDGET: Duration = Duration::from_secs(300);

/// The brain's config for Murmur: Sarvam through the brain's own `sarvam:` provider (text only: the model gets the
/// element table, never a screenshot) at Murmur's URL, Ollama on this PC, keys from Murmur only (`key_envs` empty,
/// so the app's key lookup answers), and the offline checker for the safety gate's risk questions (no key; nothing
/// leaves the PC for them).
pub fn brain_config(model: &BrainModel) -> Config {
    murmur_brain();
    let mut cfg = Config {
        provider: model.spec.clone(),
        decider: "local".into(),
        data_dir: data_dir(),
        ..Config::default()
    };
    cfg.base_urls.insert("sarvam".into(), model.sarvam_base.clone());
    for vendor in ["anthropic", "openai", "sarvam"] {
        cfg.key_envs.insert(vendor.into(), vec![]);
    }
    cfg.base_urls.insert("ollama".into(), "http://127.0.0.1:11434/v1".into());
    cfg
}

/// What the brain is in Murmur, set before its first session: it is called Murmur in its prompts and messages, and
/// keys and URLs come from Murmur only (the environment's `OPENAI_API_KEY` or `STARLING_*_BASE_URL` change nothing).
fn murmur_brain() {
    starling_brain::brand::set_name("Murmur");
    starling_brain::config::set_app_settings_only(true);
}

static DATA_DIR: std::sync::OnceLock<String> = std::sync::OnceLock::new();

/// Where the brain keeps its tasks, notes and runs: Murmur's own app data folder (the shell sets it at start), not
/// the brain's own `~/.starling`.
pub fn set_data_dir(folder: &std::path::Path) {
    let _ = DATA_DIR.set(folder.join("brain").to_string_lossy().into_owned());
}

fn data_dir() -> String {
    DATA_DIR.get().cloned().unwrap_or_default()
}

/// Murmur's key lookup, with every key it hands over also scrubbed from errors and logs by value.
pub fn scrubbed(keys: KeyLookup) -> Arc<dyn Fn(&str) -> Option<String> + Send + Sync> {
    Arc::new(move |vendor: &str| {
        let key = keys(vendor);
        if let Some(k) = &key {
            starling_brain::redact::remember_secret(k);
        }
        key
    })
}

/// The client's end of the in-process connection.
struct ChannelTransport {
    to_brain: UnboundedSender<BrainIn>,
    from_brain: Receiver<Incoming>,
}

impl Transport for ChannelTransport {
    fn send_text(&mut self, text: String) -> Result<(), String> {
        self.to_brain.send(BrainIn::Text(text)).map_err(|_| "the brain stopped".to_string())
    }
    fn send_binary(&mut self, bytes: Vec<u8>) -> Result<(), String> {
        self.to_brain.send(BrainIn::Binary(bytes)).map_err(|_| "the brain stopped".to_string())
    }
    fn recv(&mut self, timeout: Duration) -> Result<Option<Incoming>, String> {
        match self.from_brain.recv_timeout(timeout) {
            Ok(m) => Ok(Some(m)),
            Err(RecvTimeoutError::Timeout) => Ok(None),
            Err(RecvTimeoutError::Disconnected) => Ok(Some(Incoming::Closed)),
        }
    }
}

/// The PC's capture and input, and the user's input monitor (Esc twice stops everything; other input takes over).
fn os_backends(mode: Mode) -> Result<(Backends, UserMonitor, &'static str), String> {
    #[cfg(windows)]
    {
        let _ = mode;
        starling_windows::win::init()?;
        let backends = starling_windows::win::backends(None, false)?;
        let monitor = starling_windows::win::monitor::Monitor::start()?;
        Ok((backends, Box::new(move || monitor.drain()), starling_windows::CLIENT_NAME))
    }
    #[cfg(target_os = "linux")]
    {
        let real = starling_linux::real_backends(mode, None)?;
        let monitor = starling_linux::require_monitor(mode, real.monitor)?;
        Ok((real.backends, starling_linux::user_monitor(monitor), starling_linux::CLIENT_NAME))
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        let _ = mode;
        Err("the new agent brain runs on Windows and Linux here (the Mac app has its own)".into())
    }
}

/// Run `request` on this PC's screen with `model`. `dry_run`: plan and gate every line, post nothing. `stopped`: true
/// once the task should end (Esc, a new command); held keys and buttons are let go. `final_request`: the final
/// transcript when `request` was a partial one (an early start), asked for while the task runs and taken once: see
/// [`Correction`]. `delegate`: Murmur's own agent for `murmur "<request>"` lines. `confirm`: Murmur's confirm dialog
/// for the safety gate's questions (None: every such line is refused). `progress` gets a line per step as it runs;
/// `log` the details. Returns what to show the user.
#[allow(clippy::too_many_arguments)]
pub fn run(
    request: &str,
    model: &BrainModel,
    keys: KeyLookup,
    memory: Option<&str>,
    dry_run: bool,
    stopped: &dyn Fn() -> bool,
    final_request: &dyn Fn() -> Option<String>,
    delegate: Option<MurmurDelegate>,
    confirm: Option<ConfirmUi>,
    progress: &dyn Fn(&str),
    log: &dyn Fn(&str),
) -> String {
    starling_brain::commands::set_app_verbs(if delegate.is_some() { &[MURMUR_VERB] } else { &[] });
    let runtime = match tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build() {
        Ok(r) => r,
        Err(e) => return format!("The new agent brain couldn't start: {e}"),
    };
    // The brain's HTTPS client, like Murmur's own (ai::client), needs the ring provider chosen once per process.
    if rustls::crypto::CryptoProvider::get_default().is_none() {
        #[allow(deprecated)] // newer rustls points to its post-quantum provider; Murmur uses ring everywhere
        let _ = rustls::crypto::ring::default_provider().install_default();
    }
    set_key_lookup(Some(scrubbed(keys.clone())));
    let mut request = request.to_string();
    let answer = loop {
        match session(&runtime, &request, model, memory, dry_run, stopped, final_request, delegate.clone(),
                      confirm.as_ref(), progress, log) {
            Ok(Ending::Answer(answer)) => break answer,
            Ok(Ending::Restart(text)) => {
                log(&format!("new agent brain: the final transcript differs and nothing was done yet; starting again with \"{}\"",
                             text.chars().take(80).collect::<String>()));
                request = text;
            }
            Err(e) => break e,
        }
    };
    runtime.shutdown_timeout(Duration::from_secs(1));
    set_key_lookup(None);
    starling_brain::commands::set_app_verbs(&[]);
    answer
}

/// What the final transcript did to a task started early on a partial one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Correction {
    /// The same words (case, punctuation and spacing aside): the task goes on.
    Kept,
    /// Different, and no step had been carried out: the task was stopped and started again with the final words.
    Restarted,
    /// Different, after a step was carried out: the running planner gets the final words as a hint for its next
    /// turns (it never starts again, which could repeat what was done).
    Steered,
    /// Different, after a step was carried out, and no planner was running to take them: the task goes on as it was.
    Unchanged,
}

/// The hint that steers a running task with the user's final words.
pub fn steer_hint(heard: &str, full: &str) -> String {
    format!(
        "The user has finished speaking. The task started from their first words ({}); their whole request is: {}. \
         Work toward the whole request from here; do not repeat steps already done.",
        serde_json::json!(heard),
        serde_json::json!(full)
    )
}

/// Murmur's confirm dialog: it shows the summary and calls back with the user's answer (true: go ahead). It must not
/// block: the task keeps running its loop (Esc, frames) while the dialog is up. It returns what closes that dialog,
/// for a question whose time ran out (or that the task no longer waits for).
pub type ConfirmUi = Arc<dyn Fn(&str, Box<dyn FnOnce(bool) + Send>) -> DialogCloser + Send + Sync>;

/// Closes one confirm dialog.
pub type DialogCloser = Box<dyn FnOnce() + Send>;

/// What the pill says when a question's time ran out.
pub const TIMED_OUT: &str = "Timed out, nothing was done";

/// The longest a confirmation waits for the user; no answer by then is a no.
pub const CONFIRM_WAIT: Duration = Duration::from_secs(30);

/// The confirmations the user is being asked, by id: answered by the dialog's callback, or by their deadline as a no,
/// and then that dialog is closed. An answer after the deadline is dropped (the brain has its no already). Dialogs
/// still up when the task ends are closed too.
pub struct Asking {
    tx: std::sync::mpsc::Sender<(String, bool)>,
    rx: Receiver<(String, bool)>,
    deadlines: Vec<(String, Instant, DialogCloser)>,
}

impl Default for Asking {
    fn default() -> Asking {
        let (tx, rx) = std::sync::mpsc::channel();
        Asking { tx, rx, deadlines: vec![] }
    }
}

impl Asking {
    /// Show `summary` in `ui`, waiting at most `wait` for the answer.
    pub fn ask(&mut self, id: &str, summary: &str, wait: Duration, ui: &ConfirmUi) {
        let (tx, key) = (self.tx.clone(), id.to_string());
        let close = ui(summary, Box::new(move |ok| {
            let _ = tx.send((key, ok));
        }));
        self.deadlines.push((id.to_string(), Instant::now() + wait, close));
    }

    /// The answers due at `now`, in order: the user's (Some; their dialog closed itself), then the timed-out ones
    /// (None: a no), whose dialogs are closed here.
    pub fn due(&mut self, now: Instant) -> Vec<(String, Option<bool>)> {
        let mut out = vec![];
        while let Ok((id, ok)) = self.rx.try_recv() {
            if let Some(i) = self.deadlines.iter().position(|(d, _, _)| *d == id) {
                let _answered_dialog_closed_itself = self.deadlines.remove(i);
                out.push((id, Some(ok)));
            }
        }
        let (late, waiting): (Vec<_>, Vec<_>) = self.deadlines.drain(..).partition(|(_, at, _)| *at <= now);
        self.deadlines = waiting;
        for (id, _, close) in late {
            close();
            out.push((id, None));
        }
        out
    }

    #[cfg(test)]
    pub fn waiting(&self) -> usize {
        self.deadlines.len()
    }
}

impl Drop for Asking {
    /// The task ended (done, stopped, Esc) with questions still up: nobody waits for them, so their dialogs close.
    fn drop(&mut self) {
        for (_, _, close) in self.deadlines.drain(..) {
            close();
        }
    }
}

/// The words of a transcript, for comparing a partial one with the final one.
pub fn same_words(a: &str, b: &str) -> bool {
    let words = |s: &str| -> Vec<String> {
        s.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(|w| w.to_lowercase()).collect()
    };
    words(a) == words(b)
}

enum Ending {
    Answer(String),
    Restart(String),
}

/// One session with the brain: a fresh client on this PC's screen and input, the request, and the task to its end.
#[allow(clippy::too_many_arguments)]
fn session(
    runtime: &tokio::runtime::Runtime,
    request: &str,
    model: &BrainModel,
    memory: Option<&str>,
    dry_run: bool,
    stopped: &dyn Fn() -> bool,
    final_request: &dyn Fn() -> Option<String>,
    delegate: Option<MurmurDelegate>,
    confirm: Option<&ConfirmUi>,
    progress: &dyn Fn(&str),
    log: &dyn Fn(&str),
) -> Result<Ending, String> {
    // Each session has its own hand-over gate: a restart's new session starts open.
    let hand_over: Arc<HandOver> = Arc::default();
    let app_lines: Option<Arc<dyn AppLines>> = delegate
        .map(|delegate| Arc::new(MurmurLines { delegate, hand_over: hand_over.clone() }) as Arc<dyn AppLines>);
    let mode = if dry_run { Mode::DryRun } else { Mode::Drive };
    let (backends, monitor, client_name) =
        os_backends(mode).map_err(|e| format!("The new agent brain can't use this screen: {e}"))?;
    let (to_brain, brain_in) = tokio::sync::mpsc::unbounded_channel::<BrainIn>();
    let (brain_out, mut from_brain) = tokio::sync::mpsc::unbounded_channel::<BrainOut>();
    let (client_tx, client_rx) = std::sync::mpsc::channel::<Incoming>();
    let env = SessionEnv { brain: Some(loop_factory_with(None, app_lines)), stt: None, live: None };
    // The session is kept here too, so the user's final words can steer the running task.
    let handle = Session::new(brain_config(model), Some(brain_out), env);
    let (brain_in, hangup) = closable(runtime, brain_in);
    let brain = runtime.spawn(starling_brain::server::serve(handle.clone(), brain_in));
    let steer = move |hint: &str| handle.steer(hint);
    runtime.spawn(async move {
        while let Some(m) = from_brain.recv().await {
            let m = match m {
                BrainOut::Text(t) => Incoming::Text(t),
                BrainOut::Binary(b) => Incoming::Binary(b),
            };
            if client_tx.send(m).is_err() {
                return;
            }
        }
        let _ = client_tx.send(Incoming::Closed);
    });
    let mut cfg = ClientConfig::new(client_name);
    cfg.mode = mode;
    cfg.drive_consent = !dry_run; // turning the setting on is the consent; Esc twice stops it
    // The gate's questions go to Murmur's dialog; with none, they are refused (never run unasked).
    cfg.confirm = if confirm.is_some() { ConfirmPolicy::App } else { ConfirmPolicy::Deny };
    log(&format!("new agent brain: {} ({}), \"{}\"", model.spec, if dry_run { "dry run" } else { "drive" },
                 request.chars().take(80).collect::<String>()));
    // Murmur's memory (what you told it, what it noticed): the session's `memory.set`, which reaches the planner as
    // a private hint (fenced, marked untrusted, never in the run log), as the app client's memory does.
    let memory_event = memory.map(|m| m.chars().take(2000).collect::<String>()).filter(|m| !m.trim().is_empty()).map(|m| {
        starling_client_core::protocol::encode(
            starling_client_core::protocol::ev::MEMORY_SET,
            None,
            0.0,
            1,
            &serde_json::json!({ "text": m }),
        )
    });
    let side = to_brain.clone();
    let transport = ChannelTransport { to_brain, from_brain: client_rx };
    let mut c = Client::new(cfg, transport, backends);
    c.set_user_monitor(monitor);
    let mut last_error: Option<String> = None;
    let send_memory = move || {
        if let Some(e) = memory_event.clone() {
            let _ = side.send(BrainIn::Text(e));
        }
    };
    let outcome = drive(&mut c, request, &send_memory, stopped, final_request, &steer, &hand_over, confirm, progress,
                        log, &mut last_error);
    let released = c.release_input();
    if !released.is_empty() {
        log(&format!("new agent brain: released {}", released.join(", ")));
    }
    let failed: Vec<String> = c
        .results
        .iter()
        .filter(|r| !r.ok)
        .map(|r| r.error.clone().unwrap_or_else(|| "failed".into()))
        .collect();
    let said = c.said.clone();
    let esc = c.stopped();
    drop(c); // closes the connection: the session stops its task and lets go of what it holds
    drop(send_memory);
    hangup.close(); // the brain sees the hang-up now, whatever senders are still about
    let _ = runtime.block_on(async { tokio::time::timeout(Duration::from_secs(5), brain).await });
    let mut answer = match outcome {
        Ok(Ending::Restart(text)) => return Ok(Ending::Restart(text)),
        Ok(_) if esc => "Stopped (Esc pressed twice).".to_string(),
        Ok(Ending::Answer(state)) if state == "done" => said.last().cloned().unwrap_or_else(|| "Done.".into()),
        Ok(Ending::Answer(state)) => match &last_error {
            Some(e) => format!("Stopped: {e}"),
            None => format!("Stopped ({state})."),
        },
        // The brain's text names its own settings page and an environment variable; Murmur keeps keys in its own
        // settings.
        Err(e) if e.starts_with("No key for ") => {
            format!("{}. Add it in Murmur's settings (AI for commands).", e.split(". Add it").next().unwrap_or(&e))
        }
        Err(e) => format!("The task didn't finish: {e}"),
    };
    if let Some(e) = failed.last() {
        answer += &format!("\n(Last problem: {e})");
    }
    Ok(Ending::Answer(answer))
}

/// Start the session, send the request and answer the brain until the task ends (the client runner's loop, with
/// Murmur's stop, the final transcript and a status line per step).
#[allow(clippy::too_many_arguments)]
fn drive<T: Transport>(
    c: &mut Client<T>,
    request: &str,
    before_task: &dyn Fn(),
    stopped: &dyn Fn() -> bool,
    final_request: &dyn Fn() -> Option<String>,
    steer: &dyn Fn(&str) -> bool,
    hand_over: &HandOver,
    confirm: Option<&ConfirmUi>,
    progress: &dyn Fn(&str),
    log: &dyn Fn(&str),
    last_error: &mut Option<String>,
) -> Result<Ending, String> {
    let created = c.start(Duration::from_secs(5))?;
    log(&format!("new agent brain: session {} with {}", created.session, created.brain));
    before_task();
    c.capture_once()?;
    c.send_text(request)?;
    let start = Instant::now();
    let mut last_frame = Instant::now();
    // The request's task (published first; tasks the model adds later are not waited for), and whether a step that
    // acts has been sent.
    let mut task: Option<serde_json::Value> = None;
    let mut acted = false;
    let mut asking = Asking::default();
    loop {
        if stopped() {
            return Ok(Ending::Answer("stopped by the user".into()));
        }
        if let Some(ui) = confirm {
            for r in c.take_confirms() {
                log(&format!("new agent brain: asking the user: {}", r.summary));
                progress("Waiting for you…");
                let wait = Duration::from_secs_f64(r.countdown_s.clamp(1.0, CONFIRM_WAIT.as_secs_f64()));
                asking.ask(&r.confirm_id, &r.summary, wait, ui);
            }
        }
        for (id, answer) in asking.due(Instant::now()) {
            match answer {
                Some(approved) => log(&format!("new agent brain: the user said {}", if approved { "yes" } else { "no" })),
                None => {
                    log("new agent brain: no answer in time: a no, and its dialog closed");
                    progress(TIMED_OUT);
                }
            }
            c.confirm_reply(&id, answer.unwrap_or(false))?;
        }
        if let Some(text) = final_request() {
            // A step counts as acted once it was sent (in flight or done) or a request went to Murmur's agent. The
            // restart claims the hand-over gate first, so a `murmur` line dispatched now can't slip in before the old
            // session closes.
            let correction = if same_words(&text, request) {
                Correction::Kept
            } else if !acted && hand_over.restart() {
                Correction::Restarted
            } else if steer(&steer_hint(request, &text)) {
                Correction::Steered
            } else {
                Correction::Unchanged
            };
            log(&format!("new agent brain: final transcript: {correction:?}"));
            if correction == Correction::Restarted {
                return Ok(Ending::Restart(text));
            }
        }
        if start.elapsed() >= TASK_BUDGET {
            return Err("it ran out of time".into());
        }
        c.poll_user()?;
        if c.stopped() {
            return Ok(Ending::Answer("stopped".into()));
        }
        match c.pump(Duration::from_millis(100))? {
            Some(BrainEvent::Commands(batch)) => {
                for cmd in &batch.cmds {
                    // Bookkeeping lines are not shown (a `say` line arrives as its own Say event).
                    let verb = cmd.line.split_whitespace().next().unwrap_or("");
                    if !matches!(verb, "note" | "say" | "done" | "task" | "wait") {
                        acted = true;
                        progress(&format!("{}…", cmd.line.chars().take(60).collect::<String>()));
                    }
                    log(&format!("new agent brain: {} {}", cmd.cmd_id, cmd.line));
                }
            }
            Some(BrainEvent::Say(s)) => progress(&s.text),
            Some(BrainEvent::Error(e)) => {
                log(&format!("new agent brain: error {}: {}", e.code, e.message));
                *last_error = Some(e.message.clone());
                // The session refused the request itself (no key for the model, a scripted model outside dry run, a
                // busy session): no task will start, so nothing more will come.
                if task.is_none() && matches!(e.code.as_str(), "missing_key" | "dry_run_only" | "bad_event") {
                    return Err(e.message);
                }
            }
            Some(BrainEvent::TaskUpdated(t)) => {
                log(&format!("new agent brain: task {} {}", t.task_id, t.state));
                // The user's own task (as the Mac waits for it); a task the model added is not waited for. A brain
                // that sends no origin publishes the user's task first.
                if task.is_none() && t.origin.as_deref().is_none_or(|o| o == "user") {
                    task = Some(t.task_id.clone());
                }
                if task.as_ref() == Some(&t.task_id) && matches!(t.state.as_str(), "done" | "stopped") {
                    return Ok(Ending::Answer(t.state));
                }
            }
            _ => {}
        }
        if c.stopped() {
            return Ok(Ending::Answer("stopped".into()));
        }
        if last_frame.elapsed() >= Duration::from_secs(1) {
            c.capture_once()?;
            last_frame = Instant::now();
        }
    }
}


// ------------------------------------------------------------------------------------------------------ Live mode

/// Live mode's realtime models (Settings → Commands & AI → Live mode). Murmur Cloud is never one: Live streams the
/// microphone and the screen to the model.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LiveModel {
    OpenAi,
    Gemini,
    Qwen,
}

impl LiveModel {
    pub const ALL: [LiveModel; 3] = [LiveModel::OpenAi, LiveModel::Gemini, LiveModel::Qwen];

    /// "openai", "gemini" or "qwen" (anything else: Gemini Live, the brain's default).
    pub fn from_name(name: &str) -> LiveModel {
        match name {
            "openai" => LiveModel::OpenAi,
            "qwen" => LiveModel::Qwen,
            _ => LiveModel::Gemini,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            LiveModel::OpenAi => "openai",
            LiveModel::Gemini => "gemini",
            LiveModel::Qwen => "qwen",
        }
    }

    pub fn display(self) -> &'static str {
        match self {
            LiveModel::OpenAi => "OpenAI Realtime",
            LiveModel::Gemini => "Gemini Live",
            LiveModel::Qwen => "Qwen Omni",
        }
    }

    /// The brain's live provider spec (each backend's default model).
    pub fn spec(self) -> &'static str {
        match self {
            LiveModel::OpenAi => "openai-realtime",
            LiveModel::Gemini => "gemini-live",
            LiveModel::Qwen => "qwen",
        }
    }

    /// The vendor the live backend asks the key of, and Murmur's credential for it ("Murmur/openai" is the key
    /// commands already use).
    pub fn key_vendor(self) -> &'static str {
        match self {
            LiveModel::OpenAi => "openai",
            LiveModel::Gemini => "gemini",
            LiveModel::Qwen => "dashscope",
        }
    }
}

/// The brain's config for Live mode: keys from Murmur only, the offline checker for the safety gate's risk
/// questions, the live provider. The pixel grounder is Gemini's computer-use model only with Gemini Live (the same key
/// and vendor); with the others no third provider sees the screen.
pub fn live_config(model: LiveModel) -> Config {
    murmur_brain();
    let mut cfg = Config {
        live_provider: model.spec().into(),
        decider: "local".into(),
        data_dir: data_dir(),
        ..Config::default()
    };
    cfg.key_envs.insert(model.key_vendor().into(), vec![]);
    if model != LiveModel::Gemini {
        cfg.grounder = String::new();
    }
    cfg
}

/// What to tell the user when Live ends (`live.state` with `on: false`). None: the user ended it.
pub fn live_end_message(error: Option<&str>, model: LiveModel) -> Option<String> {
    let error = error.filter(|e| !e.is_empty())?;
    if error == "live session closed" {
        return Some(format!("{} ended the session.", model.display()));
    }
    // The provider's "no Gemini API key (set GEMINI_API_KEY)" and the session's "No key for gemini. ... or set
    // GEMINI_API_KEY": Murmur keeps the key in its settings, never an environment variable.
    let lower = error.to_lowercase();
    if lower.contains("api key") || lower.contains("no key for") || lower.contains("_api_key") {
        return Some(format!(
            "Live mode needs a {} key: add it in Settings → Commands & AI → Live mode.",
            model.display()
        ));
    }
    Some(format!("Live mode stopped: {error}"))
}

/// The microphone for Live mode: started with a sink for 24 kHz mono PCM16LE chunks; dropping what it returns stops
/// it.
pub type LiveMic = Box<dyn FnOnce(Box<dyn Fn(Vec<u8>) + Send>) -> Result<Box<dyn Send>, String> + Send>;

/// Mono samples at `rate` to 24 kHz PCM16LE (linear interpolation, as the brain's own resampler).
pub fn to_pcm24k(mono: &[f32], rate: u32) -> Vec<u8> {
    if mono.is_empty() || rate == 0 {
        return Vec::new();
    }
    let n = ((mono.len() as u64 * 24_000) / rate as u64).max(1) as usize;
    let step = rate as f64 / 24_000.0;
    let mut out = Vec::with_capacity(n * 2);
    for i in 0..n {
        let x = i as f64 * step;
        let j = (x as usize).min(mono.len() - 1);
        let k = (j + 1).min(mono.len() - 1);
        let v = mono[j] as f64 + (mono[k] - mono[j]) as f64 * (x - j as f64);
        out.extend_from_slice(&((v.clamp(-1.0, 1.0) * 32767.0) as i16).to_le_bytes());
    }
    out
}

/// Run Live mode with `model` until it ends: `stopped` turns true (the dictation key again, a quit), Esc twice (the
/// client's monitor: the brain's `live_stop`), or the model hanging up. The microphone streams to the brain once the
/// session is on; the screen goes as frames; the safety gate's questions go to `confirm` (None: refused). `speak`:
/// the model's voice is sent (played by nothing here yet: transcripts go to `progress`). Returns what to show the
/// user, or None when the user ended it.
#[allow(clippy::too_many_arguments)]
pub fn run_live(
    model: LiveModel,
    keys: KeyLookup,
    mic: LiveMic,
    confirm: Option<ConfirmUi>,
    speak: bool,
    stopped: &dyn Fn() -> bool,
    progress: &dyn Fn(&str),
    log: &dyn Fn(&str),
) -> Option<String> {
    let (backends, monitor, client_name) = match os_backends(Mode::Drive) {
        Ok(b) => b,
        Err(e) => return Some(format!("Live mode can't use this screen: {e}")),
    };
    run_live_with(model, live_config(model), backends, monitor, client_name, keys, mic, confirm, speak, stopped,
                  progress, log)
}

/// What the brain told the client that Live mode watches.
enum LiveNews {
    State { on: bool, error: Option<String> },
    Said(String),
}

#[allow(clippy::too_many_arguments)]
fn run_live_with(
    model: LiveModel,
    cfg_for: Config,
    backends: Backends,
    monitor: UserMonitor,
    client_name: &str,
    keys: KeyLookup,
    mic: LiveMic,
    confirm: Option<ConfirmUi>,
    speak: bool,
    stopped: &dyn Fn() -> bool,
    progress: &dyn Fn(&str),
    log: &dyn Fn(&str),
) -> Option<String> {
    use starling_client_core::media::{self, MediaKind};
    use starling_client_core::protocol::{encode, ev};
    let runtime = match tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build() {
        Ok(r) => r,
        Err(e) => return Some(format!("Live mode couldn't start: {e}")),
    };
    if rustls::crypto::CryptoProvider::get_default().is_none() {
        #[allow(deprecated)] // newer rustls points to its post-quantum provider; Murmur uses ring everywhere
        let _ = rustls::crypto::ring::default_provider().install_default();
    }
    set_key_lookup(Some(scrubbed(keys.clone())));
    let (to_brain, brain_in) = tokio::sync::mpsc::unbounded_channel::<BrainIn>();
    let (brain_out, mut from_brain) = tokio::sync::mpsc::unbounded_channel::<BrainOut>();
    let (client_tx, client_rx) = std::sync::mpsc::channel::<Incoming>();
    let (news_tx, news) = std::sync::mpsc::channel::<LiveNews>();
    // Live starts the way Session.live_start builds it (live::start::session_factory, the session's default).
    let env = SessionEnv { brain: Some(loop_factory_with(None, None)), stt: None, live: None };
    let spec = cfg_for.live_provider.clone();
    let handle = Session::new(cfg_for, Some(brain_out), env);
    let (brain_in, hangup) = closable(&runtime, brain_in);
    let brain = runtime.spawn(starling_brain::server::serve(handle, brain_in));
    runtime.spawn(async move {
        while let Some(m) = from_brain.recv().await {
            let m = match m {
                BrainOut::Text(t) => {
                    // The client core has no Live events yet: what Live mode needs is read here on the way.
                    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&t) {
                        let data = &v["data"];
                        let news = match v["type"].as_str() {
                            Some("live.state") => Some(LiveNews::State {
                                on: data["on"] == true,
                                error: data["error"].as_str().map(str::to_string),
                            }),
                            Some("live.transcript") => data["text"].as_str().filter(|t| !t.is_empty()).map(|t| {
                                LiveNews::Said(if data["role"] == "user" { format!("You: {t}") } else { t.to_string() })
                            }),
                            _ => None,
                        };
                        if let Some(n) = news {
                            let _ = news_tx.send(n);
                        }
                    }
                    Incoming::Text(t)
                }
                BrainOut::Binary(b) => Incoming::Binary(b),
            };
            if client_tx.send(m).is_err() {
                return;
            }
        }
        let _ = client_tx.send(Incoming::Closed);
    });
    let mut cfg = ClientConfig::new(client_name);
    cfg.mode = Mode::Drive;
    cfg.drive_consent = true; // choosing Live mode and pressing the key is the consent; Esc twice stops it
    cfg.confirm = if confirm.is_some() { ConfirmPolicy::App } else { ConfirmPolicy::Deny };
    let side = to_brain.clone();
    let transport = ChannelTransport { to_brain, from_brain: client_rx };
    let mut c = Client::new(cfg, transport, backends);
    c.set_user_monitor(monitor);
    log(&format!("live: {spec} ({})", model.display()));
    let begun = Instant::now();
    let mut ids = 1_000_000u64; // the side channel's own event ids
    let mut send_side = |kind: &str, data: serde_json::Value| {
        ids += 1;
        let _ = side.send(BrainIn::Text(encode(kind, None, begun.elapsed().as_secs_f64(), ids, &data)));
    };
    let mut microphone: Option<Box<dyn Send>> = None;
    let mut mic = Some(mic);
    let mut asking = Asking::default();
    let outcome: Option<String> = 'live: {
        if let Err(e) = c.start(Duration::from_secs(5)) {
            break 'live Some(format!("Live mode couldn't start: {e}"));
        }
        let _ = c.capture_once();
        send_side(ev::LIVE_START, serde_json::json!({ "provider": spec, "speak": speak }));
        let mut last_frame = Instant::now();
        loop {
            if stopped() {
                send_side(ev::LIVE_STOP, serde_json::json!({}));
                break 'live None;
            }
            if let Some(ui) = confirm.as_ref() {
                for r in c.take_confirms() {
                    log(&format!("live: asking the user: {}", r.summary));
                    let wait = Duration::from_secs_f64(r.countdown_s.clamp(1.0, CONFIRM_WAIT.as_secs_f64()));
                    asking.ask(&r.confirm_id, &r.summary, wait, ui);
                }
            }
            for (id, answer) in asking.due(Instant::now()) {
                if answer.is_none() {
                    progress(TIMED_OUT);
                }
                let _ = c.confirm_reply(&id, answer.unwrap_or(false));
            }
            if let Err(e) = c.poll_user() {
                break 'live Some(format!("Live mode stopped: {e}"));
            }
            if c.stopped() {
                // Esc twice: the client told the brain, which ends Live; nothing to show.
                log("live: Esc twice");
                break 'live None;
            }
            match c.pump(Duration::from_millis(50)) {
                Ok(Some(BrainEvent::Commands(batch))) => {
                    for cmd in &batch.cmds {
                        let verb = cmd.line.split_whitespace().next().unwrap_or("");
                        if !matches!(verb, "note" | "say" | "done" | "task" | "wait") {
                            progress(&format!("{}…", cmd.line.chars().take(60).collect::<String>()));
                        }
                        log(&format!("live: {} {}", cmd.cmd_id, cmd.line));
                    }
                }
                Ok(Some(BrainEvent::Say(s))) => progress(&s.text),
                Ok(Some(BrainEvent::Error(e))) => log(&format!("live: error {}: {}", e.code, e.message)),
                Ok(_) => {}
                Err(e) => break 'live Some(format!("Live mode stopped: {e}")),
            }
            while let Ok(n) = news.try_recv() {
                match n {
                    LiveNews::State { on: true, .. } => {
                        progress(&format!("Live: {} is listening · Esc twice stops", model.display()));
                        if let Some(start) = mic.take() {
                            let audio = side.clone();
                            let seq = std::sync::atomic::AtomicU32::new(0);
                            let sink = Box::new(move |pcm: Vec<u8>| {
                                let n = seq.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
                                let frame = media::encode(MediaKind::AudioIn, begun.elapsed().as_secs_f64(), n, &pcm);
                                let _ = audio.send(BrainIn::Binary(frame));
                            });
                            match start(sink) {
                                Ok(m) => microphone = Some(m),
                                Err(e) => {
                                    send_side(ev::LIVE_STOP, serde_json::json!({}));
                                    break 'live Some(format!("Live mode can't use the microphone: {e}"));
                                }
                            }
                        }
                    }
                    LiveNews::State { on: false, error } => {
                        log(&format!("live: off{}", error.as_deref().map(|e| format!(" ({e})")).unwrap_or_default()));
                        break 'live live_end_message(error.as_deref(), model);
                    }
                    LiveNews::Said(text) => progress(&text.chars().rev().take(90).collect::<Vec<_>>().into_iter().rev().collect::<String>()),
                }
            }
            // The live model sees the screen as it changes (the agent paces what it sends on).
            if last_frame.elapsed() >= Duration::from_millis(500) {
                let _ = c.capture_once();
                last_frame = Instant::now();
            }
        }
    };
    drop(microphone);
    let released = c.release_input();
    if !released.is_empty() {
        log(&format!("live: released {}", released.join(", ")));
    }
    drop(c); // closes the connection: the session ends Live and lets go of what it holds
    hangup.close(); // the brain sees the hang-up now, whatever senders (the side channel) are still about
    let _ = runtime.block_on(async { tokio::time::timeout(Duration::from_secs(5), brain).await });
    runtime.shutdown_timeout(Duration::from_secs(1));
    set_key_lookup(None);
    outcome
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_in_the_environment_never_reach_murmurs_brain() {
        // Variables no other shell test reads; the provider's fallback reads the same filtered Env.
        std::env::set_var("OPENAI_API_KEY", "sk-from-the-environment-not-murmur");
        std::env::set_var("STARLING_OPENAI_BASE_URL", "https://elsewhere.example/v1");
        murmur_brain();
        let env = starling_brain::config::Env::process();
        assert_eq!(env.get("OPENAI_API_KEY"), None);
        assert_eq!(env.get("STARLING_OPENAI_BASE_URL"), None);
    }

    #[test]
    fn every_key_murmur_hands_over_is_scrubbed_by_value() {
        // The voice decider's lookup goes through the same `scrubbed` (dictation/voice.rs).
        let secret = "murmur-voice-key-7f3a9c1e5b2d";
        let lookup = scrubbed(Arc::new(move |v: &str| (v == "openai").then(|| secret.to_string())));
        assert_eq!(lookup("openai").as_deref(), Some(secret));
        let shown = starling_brain::redact::redact(&format!("401 for key {secret}"), &[]);
        assert!(!shown.contains(secret), "{shown}");
        // Scrubbed because it was handed over, not for its shape: one never handed over stays.
        let other = "murmur-voice-key-0a1b2c3d4e5f";
        assert!(starling_brain::redact::redact(&format!("401 for key {other}"), &[]).contains(other));
    }

    type Shown = Arc<std::sync::Mutex<Vec<(String, Box<dyn FnOnce(bool) + Send>)>>>;

    /// A dialog the test answers by hand; `closed` lists the dialogs closed by Murmur.
    fn dialog() -> (ConfirmUi, Shown, Arc<std::sync::Mutex<Vec<String>>>) {
        let shown: Shown = Arc::default();
        let closed: Arc<std::sync::Mutex<Vec<String>>> = Arc::default();
        let (s, c) = (shown.clone(), closed.clone());
        let ui: ConfirmUi = Arc::new(move |summary: &str, answer: Box<dyn FnOnce(bool) + Send>| {
            s.lock().unwrap().push((summary.to_string(), answer));
            let (c, summary) = (c.clone(), summary.to_string());
            Box::new(move || c.lock().unwrap().push(summary)) as DialogCloser
        });
        (ui, shown, closed)
    }

    #[test]
    fn the_users_answer_goes_back_and_a_question_out_of_time_is_a_no_and_its_dialog_closes() {
        let (ui, shown, closed) = dialog();
        let mut asking = Asking::default();
        asking.ask("k1", "murmur \"send the report to Priya\"", Duration::from_secs(30), &ui);
        asking.ask("k2", "press return (send)", Duration::from_millis(0), &ui);
        assert_eq!(shown.lock().unwrap().len(), 2);
        // k2's wait is over: a no (None: nobody answered), and its dialog is closed, not left on screen.
        assert_eq!(asking.due(Instant::now()), vec![("k2".to_string(), None)]);
        assert_eq!(*closed.lock().unwrap(), ["press return (send)"]);
        assert_eq!(asking.waiting(), 1);
        let (_, yes) = shown.lock().unwrap().remove(0);
        yes(true);
        assert_eq!(asking.due(Instant::now()), vec![("k1".to_string(), Some(true))]);
        assert_eq!(asking.waiting(), 0);
        assert_eq!(closed.lock().unwrap().len(), 1, "an answered dialog closed itself");
        // k2 answered after its deadline (a click on a dialog that was being closed): dropped.
        let (_, late) = shown.lock().unwrap().remove(0);
        late(true);
        assert!(asking.due(Instant::now()).is_empty());
    }

    #[test]
    fn questions_still_up_when_the_task_ends_have_their_dialogs_closed() {
        let (ui, _shown, closed) = dialog();
        {
            let mut asking = Asking::default();
            asking.ask("k1", "murmur \"delete the old invoices\"", Duration::from_secs(30), &ui);
        }
        assert_eq!(*closed.lock().unwrap(), ["murmur \"delete the old invoices\""]);
    }

    #[test]
    fn hanging_up_ends_the_brains_session_at_once_with_other_senders_still_alive() {
        let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
        let (to_brain, brain_in) = tokio::sync::mpsc::unbounded_channel::<BrainIn>();
        let (brain_out, _from_brain) = tokio::sync::mpsc::unbounded_channel::<BrainOut>();
        let stray = to_brain.clone(); // what the side channel and the microphone's sink keep
        let session = Session::new(starling_brain::config::Config::default(), Some(brain_out), SessionEnv::default());
        let (brain_in, hangup) = closable(&runtime, brain_in);
        let serving = runtime.spawn(starling_brain::server::serve(session, brain_in));
        let create = serde_json::json!({"type": "session.create", "data": {
            "displays": [{"id": 1, "x": 0, "y": 0, "width_pt": 1280, "height_pt": 800, "scale": 1}],
            "modes": ["dry-run"], "mode": "dry-run"}});
        to_brain.send(BrainIn::Text(create.to_string())).unwrap();
        std::thread::sleep(Duration::from_millis(200));
        assert!(!serving.is_finished(), "the session is open");
        drop(to_brain);
        let start = Instant::now();
        hangup.close();
        let ended = runtime.block_on(async { tokio::time::timeout(Duration::from_secs(5), serving).await });
        assert!(ended.is_ok(), "serve kept running after the hang-up");
        assert!(start.elapsed() < Duration::from_secs(1), "took {:?}", start.elapsed());
        drop(stray);
    }

    #[test]
    fn a_request_handed_to_murmur_counts_as_acted() {
        let hand_over: Arc<HandOver> = Arc::default();
        let lines = MurmurLines {
            delegate: Arc::new(|request: &str, _stop: &dyn Fn() -> bool| Ok(format!("found {request}"))),
            hand_over: hand_over.clone(),
        };
        assert!(!hand_over.handed());
        let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap();
        let answer = runtime.block_on(lines.run("murmur", "the tax file", Arc::new(|| false)));
        assert_eq!(answer.unwrap(), "found the tax file");
        assert!(hand_over.handed());
        assert!(!hand_over.restart(), "a final transcript must not start it again");
    }

    #[test]
    fn once_a_restart_is_decided_no_request_is_handed_over() {
        let hand_over: Arc<HandOver> = Arc::default();
        assert!(hand_over.restart());
        let asked: Arc<std::sync::Mutex<Vec<String>>> = Arc::default();
        let seen = asked.clone();
        let lines = MurmurLines {
            delegate: Arc::new(move |request: &str, _stop: &dyn Fn() -> bool| {
                seen.lock().unwrap().push(request.to_string());
                Ok("done".into())
            }),
            hand_over: hand_over.clone(),
        };
        let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().unwrap();
        let answer = runtime.block_on(lines.run("murmur", "delete the old invoices", Arc::new(|| false)));
        assert!(answer.unwrap_err().starts_with("not handed over"));
        assert!(asked.lock().unwrap().is_empty());
        assert!(!hand_over.handed());
    }

    #[test]
    fn a_missing_live_key_points_to_murmurs_settings_never_an_environment_variable() {
        for error in ["No key for gemini. Add it in Settings > Models, or set GEMINI_API_KEY.",
                      "ProviderError: no Gemini API key (set GEMINI_API_KEY)"] {
            let shown = live_end_message(Some(error), LiveModel::Gemini).unwrap();
            assert!(shown.contains("Settings → Commands & AI"), "{shown}");
            assert!(!shown.contains("GEMINI_API_KEY"), "{shown}");
        }
    }

    #[test]
    fn the_steer_hint_names_both_requests() {
        let h = steer_hint("open the downloads", "open the downloads folder in explorer");
        assert!(h.contains("\"open the downloads\"") && h.contains("\"open the downloads folder in explorer\""), "{h}");
        assert!(h.contains("do not repeat steps already done"));
    }

    // --------------------------------------------------------------------------------------------- Live mode

    use starling_client_core::fakes;
    use starling_client_core::safety::{UserEvent, UserEventKind};

    fn fake_live_config() -> Config {
        Config { live_provider: "fake:fixture".into(), decider: "local".into(), grounder: String::new(), ..Config::default() }
    }

    /// A microphone that sends a tone every 40 ms until dropped; `chunks` counts what went out.
    fn fake_mic(chunks: Arc<std::sync::atomic::AtomicUsize>, started: Arc<std::sync::atomic::AtomicBool>) -> LiveMic {
        Box::new(move |sink: Box<dyn Fn(Vec<u8>) + Send>| {
            started.store(true, std::sync::atomic::Ordering::SeqCst);
            let run = Arc::new(std::sync::atomic::AtomicBool::new(true));
            let r = run.clone();
            std::thread::spawn(move || {
                let tone: Vec<f32> = (0..1920).map(|i| (i as f32 * 0.06).sin() * 0.3).collect();
                while r.load(std::sync::atomic::Ordering::SeqCst) {
                    sink(to_pcm24k(&tone, 48_000));
                    chunks.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    std::thread::sleep(Duration::from_millis(40));
                }
            });
            struct Stop(Arc<std::sync::atomic::AtomicBool>);
            impl Drop for Stop {
                fn drop(&mut self) {
                    self.0.store(false, std::sync::atomic::Ordering::SeqCst);
                }
            }
            Ok(Box::new(Stop(run)) as Box<dyn Send>)
        })
    }

    #[test]
    fn live_models_and_messages() {
        assert_eq!(LiveModel::ALL.map(|m| m.spec()), ["openai-realtime", "gemini-live", "qwen"]);
        assert_eq!(LiveModel::ALL.map(|m| m.key_vendor()), ["openai", "gemini", "dashscope"]);
        assert_eq!(LiveModel::from_name("nonsense"), LiveModel::Gemini);
        for m in LiveModel::ALL {
            assert_eq!(LiveModel::from_name(m.name()), m);
            let cfg = live_config(m);
            assert_eq!(cfg.live_provider, m.spec());
            assert_eq!(cfg.key_envs[m.key_vendor()], Vec::<String>::new());
            assert_eq!(cfg.grounder.is_empty(), m != LiveModel::Gemini);
            // Every model is one the brain knows.
            assert!(starling_brain::live::make_backend_with(Some(m.spec()), &|_| Some("k".into()), &|_| Ok(String::new()),
                                                            Default::default()).is_ok(), "{m:?}");
        }
        assert_eq!(live_end_message(None, LiveModel::Qwen), None);
        assert_eq!(live_end_message(Some("live session closed"), LiveModel::OpenAi).unwrap(), "OpenAI Realtime ended the session.");
        assert!(live_end_message(Some("ProviderError: no Gemini API key (set GEMINI_API_KEY)"), LiveModel::Gemini)
            .unwrap()
            .contains("needs a Gemini Live key"));
        assert_eq!(to_pcm24k(&[0.0; 480], 48_000).len(), 240 * 2);
        assert_eq!(to_pcm24k(&[1.0, -1.0], 24_000), [0xff, 0x7f, 0x01, 0x80]);
    }

    #[test]
    fn live_streams_the_microphone_until_stopped() {
        let (backends, _handles) = fakes::backends(None);
        let chunks = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let started = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let lines = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let (seen, c2) = (lines.clone(), chunks.clone());
        let stop = move || c2.load(std::sync::atomic::Ordering::SeqCst) >= 5;
        let out = run_live_with(LiveModel::Gemini, fake_live_config(), backends, Box::new(Vec::new), "test-client",
                                Arc::new(|_| None), fake_mic(chunks.clone(), started.clone()), None, false, &stop,
                                &|p| seen.lock().unwrap().push(p.to_string()), &|_| {});
        assert_eq!(out, None, "the user ended it");
        assert!(started.load(std::sync::atomic::Ordering::SeqCst));
        assert!(lines.lock().unwrap().iter().any(|l| l.contains("is listening")), "{:?}", lines.lock().unwrap());
        // Dropped: the microphone stopped with the session.
        let n = chunks.load(std::sync::atomic::Ordering::SeqCst);
        std::thread::sleep(Duration::from_millis(150));
        assert!(chunks.load(std::sync::atomic::Ordering::SeqCst) <= n + 1);
    }

    #[test]
    fn live_ends_on_esc_twice() {
        let (backends, _handles) = fakes::backends(None);
        let chunks = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let started = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let c2 = chunks.clone();
        let mut sent = false;
        let monitor: UserMonitor = Box::new(move || {
            if sent || c2.load(std::sync::atomic::Ordering::SeqCst) < 3 {
                return vec![];
            }
            sent = true;
            let esc = |t| UserEvent { kind: UserEventKind::KeyDown { escape: true }, tag: 0, t };
            vec![esc(10.0), esc(10.2)]
        });
        let logs = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let l = logs.clone();
        let out = run_live_with(LiveModel::Gemini, fake_live_config(), backends, monitor, "test-client", Arc::new(|_| None),
                                fake_mic(chunks, started), None, false, &|| false, &|_| {},
                                &|line| l.lock().unwrap().push(line.to_string()));
        assert_eq!(out, None);
        assert!(logs.lock().unwrap().iter().any(|l| l == "live: Esc twice"), "{:?}", logs.lock().unwrap());
    }

    #[test]
    fn live_without_a_key_says_where_to_add_it_and_never_opens_the_microphone() {
        for model in LiveModel::ALL {
            let (backends, _handles) = fakes::backends(None);
            let started = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let out = run_live_with(model, live_config(model), backends, Box::new(Vec::new), "test-client",
                                    Arc::new(|_| None), fake_mic(Arc::default(), started.clone()), None, false,
                                    &|| false, &|_| {}, &|_| {});
            assert_eq!(out.as_deref(), Some(&*format!(
                "Live mode needs a {} key: add it in Settings → Commands & AI → Live mode.", model.display())));
            assert!(!started.load(std::sync::atomic::Ordering::SeqCst));
        }
    }

}
