//! Commands & AI on Windows, as the Mac app's AgentKit: one key both types and gives commands. What you said is
//! decided to be a command or dictation (intent.rs); a command is carried out (agent.rs, with Windows' tools in
//! actions.rs); dictation can be tidied by the model first (ai/cleanup.rs). The model is the one chosen in Settings →
//! Commands & AI: Ollama on this PC, or Claude, OpenAI or Sarvam with your key.
//!
//! The screen is read and worked through UI Automation (screen.rs): reading the window in front, clicking by words,
//! browser tabs, screenshots as files and attaching them, with every action checked for what it changed.

pub mod actions;
pub mod agent;
pub mod answer;
pub mod cover;
pub mod improve;
pub mod intent;
pub mod memory;
pub mod outline;
pub mod own_settings;
pub mod places;
pub mod quick;
pub mod screen;
pub mod shell;
pub mod tools;
pub mod wake;

use crate::ai::{self, cleanup, Call, Turn};
use crate::dictation::cursor::Spot;
use agent::{FileHit, Outcome};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tauri::{AppHandle, Manager};

/// What's chosen in Settings → Commands & AI.
#[derive(Clone, Debug, Default)]
pub struct Choices {
    pub ai: ai::Config,
    /// AI clean-up of dictation (off by default, as on the Mac), and the style for each kind of app.
    pub cleanup: bool,
    /// Grammar fixing of dictation (off by default, as on the Mac): grammar mistakes corrected and nothing else, on
    /// clean-up's model; with clean-up on too, one reply does both.
    pub grammar: bool,
    /// Clean-up uses Murmur Cleanup when it's in Ollama (on unless "Same as commands" is chosen).
    pub own_cleanup: bool,
    pub styles: BTreeMap<String, String>,
    /// Commands told apart from dictation without Alt (on by default).
    pub detect: bool,
    /// Learn from mistakes (improve.rs; on by default).
    pub learn: bool,
    /// "Use the new agent brain" (on by default): every command goes to the ported planner (screen_agent.rs) instead
    /// of agent.rs. Dictation is unchanged either way.
    pub new_brain: bool,
}

/// What a command needs from the rest of Murmur.
pub struct Hooks {
    /// The best files for a description (the search service).
    pub find: Box<dyn Fn(&str) -> Vec<FileHit> + Send + Sync>,
    /// Murmur's window, searching for this.
    pub search: Box<dyn Fn(&str) + Send + Sync>,
    /// Settings → Commands & AI.
    pub settings: Box<dyn Fn() + Send + Sync>,
}

pub struct Assistant {
    app: AppHandle,
    pub memory: memory::Memory,
    choices: Mutex<Choices>,
    hooks: Hooks,
    /// One command at a time.
    running: Mutex<()>,
    /// When the local model was last woken (it unloads after a while idle, and loading it takes seconds).
    warmed: Mutex<Option<Instant>>,
    /// Said once per launch: the cloud key was rejected.
    warned_about_key: Mutex<bool>,
    /// Each command's number: a new command, Esc or Stop Command moves it on, and the one running stops after the step
    /// it's on (agent.rs asks `stopped`).
    generation: AtomicU64,
    /// A command is running.
    busy: AtomicBool,
    /// The last command stopped to ask something; what you say next (for three minutes) answers it.
    question: Mutex<Option<Question>>,
    /// Murmur Cleanup: whether it's in Ollama (and when that was looked at), and its download.
    own_cleanup: Mutex<(Option<bool>, Option<Instant>)>,
    cleanup_download: Mutex<Download>,
    /// What commands learned from their mistakes, the last command as it went (what you say next may correct it),
    /// and whether a run is being reflected on (one at a time).
    pub improve: std::sync::Arc<improve::Improvement>,
    last_run: Mutex<Option<(improve::Run, Instant)>>,
    reflecting: std::sync::Arc<AtomicBool>,
    /// Final transcripts of commands started early on a partial one, by run.
    finals: Finals,
    /// The last run id handed out (`new_run`).
    runs: AtomicU64,
    /// A run stopped by id (`stop_run`), maybe before it began.
    stopped_run: AtomicU64,
}

/// The new agent brain's confirm dialog's title (also how a question out of time finds its dialog to close it).
pub(crate) const CONFIRM_TITLE: &str = "Go ahead?";

/// Closes Murmur's own dialog titled `title` (a confirm question whose time ran out, or that the task no longer waits
/// for): WM_CLOSE answers it as Cancel, which nobody waits for any more. Windows only; on Linux the dialog stays until
/// it is dismissed, and its answer is ignored.
pub(crate) fn close_dialog(title: &str) {
    #[cfg(windows)]
    {
        use windows_sys::Win32::Foundation::{HWND, LPARAM, WPARAM};
        use windows_sys::Win32::System::Threading::GetCurrentProcessId;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            EnumWindows, GetWindowTextW, GetWindowThreadProcessId, PostMessageW, WM_CLOSE,
        };
        struct Look {
            title: Vec<u16>,
            process: u32,
            found: Vec<HWND>,
        }
        unsafe extern "system" fn each(hwnd: HWND, look: isize) -> i32 {
            let look = &mut *(look as *mut Look);
            let mut process = 0u32;
            GetWindowThreadProcessId(hwnd, &mut process);
            if process == look.process {
                let mut text = [0u16; 128];
                let n = GetWindowTextW(hwnd, text.as_mut_ptr(), text.len() as i32);
                if n > 0 && text[..n as usize] == look.title[..] {
                    look.found.push(hwnd);
                }
            }
            1
        }
        let mut look = Look { title: title.encode_utf16().collect(), process: unsafe { GetCurrentProcessId() }, found: vec![] };
        unsafe { EnumWindows(Some(each), &mut look as *mut Look as isize) };
        for hwnd in look.found {
            unsafe { PostMessageW(hwnd, WM_CLOSE, 0 as WPARAM, 0 as LPARAM) };
        }
    }
    #[cfg(not(windows))]
    let _ = title;
}

/// `stop_run`'s half of the race with `run_as`: the run is marked stopped (a run that hasn't checked yet skips) and
/// the generation always moves on (a run that already checked, busy or not yet, sees itself stopped at its next step).
pub fn stop_run_on(generation: &AtomicU64, stopped_run: &AtomicU64, run: RunId) {
    stopped_run.store(run.0, Ordering::SeqCst);
    generation.fetch_add(1, Ordering::SeqCst);
}

/// `run_as`'s check: `run` was stopped before it began.
pub fn run_stopped(stopped_run: &AtomicU64, run: RunId) -> bool {
    stopped_run.load(Ordering::SeqCst) == run.0
}

/// One command's id, reserved before it runs (`Assistant::new_run`), so its final transcript pairs with it whatever
/// order the two arrive in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RunId(pub(crate) u64);

/// The latest final transcript and the run it belongs to. One given before its run has started waits for it; one for
/// another run is not taken.
#[derive(Default)]
pub struct Finals(Mutex<Option<(RunId, String)>>);

impl Finals {
    pub fn give(&self, run: RunId, text: &str) {
        *self.0.lock().unwrap_or_else(|p| p.into_inner()) = Some((run, text.to_string()));
    }

    /// The final transcript for `run`, once.
    pub fn take(&self, run: RunId) -> Option<String> {
        let mut slot = self.0.lock().unwrap_or_else(|p| p.into_inner());
        if slot.as_ref().is_some_and(|(of, _)| *of == run) { slot.take().map(|(_, text)| text) } else { None }
    }
}

/// A question a command ended on.
#[derive(Clone, Debug)]
struct Question {
    request: String,
    asked: String,
    at: Instant,
}

/// How long a question waits for its answer.
const ANSWER_WAITS: Duration = Duration::from_secs(180);

/// Murmur Cleanup's download, for Settings.
#[derive(Clone, Debug, Default, PartialEq)]
pub enum Download {
    #[default]
    Idle,
    /// 0 to 1.
    Running(f64),
    Failed(String),
}

/// The search service's answer as files: one per path, the strong matches (or the first few).
pub fn hits(answer: &Value) -> Vec<FileHit> {
    let strong = answer["strong"].as_u64().unwrap_or(0) as usize;
    let all = answer["hits"].as_array().cloned().unwrap_or_default();
    let take = if strong > 0 { strong } else { 5 };
    let mut out: Vec<FileHit> = Vec::new();
    for hit in all.iter().take(take.max(1)) {
        let Some(path) = hit["path"].as_str() else { continue };
        if out.iter().any(|h| h.path == path) {
            continue;
        }
        out.push(FileHit {
            path: path.to_string(),
            kind: hit["kind"].as_str().unwrap_or("file").to_string(),
            modified: hit["modified"].as_f64().unwrap_or(0.0),
            score: hit["score"].as_f64().unwrap_or(0.0),
            excerpt: hit["excerpt"].as_str().map(String::from),
        });
    }
    out.truncate(8);
    out
}

impl Assistant {
    pub fn new(app: &AppHandle, memory_file: Option<PathBuf>, choices: Choices, hooks: Hooks) -> Assistant {
        #[cfg(windows)]
        actions::warm();
        // The new agent brain keeps its tasks and notes in Murmur's own app data folder.
        if let Ok(folder) = app.path().app_data_dir() {
            crate::screen_agent::set_data_dir(&folder);
        }
        let improve_file = memory_file.as_ref().and_then(|f| f.parent()).map(|folder| folder.join("self-improvement.json"));
        let assistant = Assistant {
            app: app.clone(),
            memory: memory::Memory::open(memory_file),
            choices: Mutex::new(choices),
            hooks,
            running: Mutex::new(()),
            warmed: Mutex::new(None),
            warned_about_key: Mutex::new(false),
            generation: AtomicU64::new(0),
            busy: AtomicBool::new(false),
            question: Mutex::new(None),
            own_cleanup: Mutex::new((None, None)),
            cleanup_download: Mutex::new(Download::Idle),
            improve: std::sync::Arc::new(improve::Improvement::open(improve_file)),
            last_run: Mutex::new(None),
            reflecting: std::sync::Arc::new(AtomicBool::new(false)),
            finals: Finals::default(),
            runs: AtomicU64::new(0),
            stopped_run: AtomicU64::new(0),
        };
        assistant.warm_up_ahead();
        assistant
    }

    pub fn choices(&self) -> Choices {
        self.choices.lock().unwrap().clone()
    }

    pub fn set_choices(&self, choices: Choices) {
        *self.choices.lock().unwrap() = choices;
        *self.warmed.lock().unwrap() = None;
        self.warm_up_ahead();
    }

    pub fn router(&self) -> ai::Router {
        ai::current(&self.choices().ai)
    }

    /// The style for a kind of app: the one chosen, else its default.
    pub fn style(&self, category: cleanup::Category) -> cleanup::Style {
        self.choices().styles.get(category.name()).and_then(|name| cleanup::Style::from_name(name))
            .filter(|style| category.styles().contains(style))
            .unwrap_or_else(|| category.default_style())
    }

    /// Wakes the local model ahead of use (it unloads after a while idle): at most every five minutes, when it's the
    /// one that will answer and clean-up or commands may need it.
    pub fn warm_up(&self) {
        let router = self.router();
        if !matches!(router, ai::Router::Ollama { .. } | ai::Router::BuiltIn) {
            return;
        }
        let mut warmed = self.warmed.lock().unwrap();
        if warmed.is_some_and(|at| at.elapsed() < Duration::from_secs(300)) {
            return;
        }
        *warmed = Some(Instant::now());
        drop(warmed);
        match router {
            // Murmur's own: loaded, and the commands' rules read (once: their state is saved for every later command).
            ai::Router::BuiltIn => ai::builtin::warm_for_commands(),
            ai::Router::Ollama { model } if ai::ollama_installed() => {
                std::thread::spawn(move || ai::blocking(ai::ollama_warm_up(&model)));
            }
            _ => {}
        }
    }

    /// As Murmur starts, or a setting changed: Ollama's model is woken (Ollama holds it). Murmur's own waits until
    /// you start speaking, so Murmur doesn't take its memory just by being open.
    fn warm_up_ahead(&self) {
        if !matches!(self.router(), ai::Router::BuiltIn) {
            self.warm_up();
        }
    }

    // MARK: Murmur Cleanup

    /// Whether Murmur Cleanup is in Ollama: looked at again when it wasn't, a minute or more ago (Ollama opened since,
    /// or the model was built), and every ten minutes when it was.
    fn own_cleanup_ready(&self) -> bool {
        let (known, at) = *self.own_cleanup.lock().unwrap();
        let stale = match (known, at) {
            (Some(true), Some(at)) => at.elapsed() > Duration::from_secs(600),
            (Some(false), Some(at)) => at.elapsed() > Duration::from_secs(60),
            _ => true,
        };
        if !stale {
            return known == Some(true);
        }
        let has = ai::blocking(ai::ollama_has(ai::CLEANUP_MODEL)).unwrap_or(false);
        *self.own_cleanup.lock().unwrap() = (Some(has), Some(Instant::now()));
        has
    }

    /// The model clean-up uses now: Murmur Cleanup when it's chosen and in Ollama, else the commands' model.
    fn cleanup_router(&self) -> ai::Router {
        if self.choices().own_cleanup && self.own_cleanup_ready() {
            return ai::Router::Ollama { model: ai::CLEANUP_MODEL.into() };
        }
        self.router()
    }

    /// Murmur Cleanup loads while you speak: unloaded (Ollama lets it go after 30 idle minutes, or for the commands'
    /// model), loading it took most of clean-up's four seconds and the words went in untidied. Called when listening
    /// starts.
    pub fn warm_cleanup(&self) {
        let choices = self.choices();
        if !(choices.cleanup || choices.grammar) || !choices.own_cleanup {
            return;
        }
        let known = self.own_cleanup.lock().unwrap().0;
        if known == Some(true) {
            std::thread::spawn(|| ai::blocking(ai::ollama_warm_up(ai::CLEANUP_MODEL)));
        }
    }

    /// Downloads Murmur Cleanup through Ollama (opening it if it's closed), then names it `murmur-cleanup`. Progress
    /// is in `info()`'s "ownCleanup".
    pub fn download_cleanup(self: &std::sync::Arc<Self>) {
        {
            let mut download = self.cleanup_download.lock().unwrap();
            if matches!(*download, Download::Running(_)) {
                return;
            }
            *download = Download::Running(0.0);
        }
        let assistant = self.clone();
        std::thread::spawn(move || {
            let result = ai::blocking(async {
                if ai::ollama_has(ai::CLEANUP_MODEL).await == Some(true) {
                    return None;
                }
                if !ai::ollama_installed() {
                    return Some("Install Ollama first (ollama.com), then download Murmur Cleanup.".to_string());
                }
                if !ai::ollama_start().await {
                    return Some("Ollama didn't start. Open the Ollama app, then try again.".to_string());
                }
                let progress = |part: f64| *assistant.cleanup_download.lock().unwrap() = Download::Running(part);
                if let Some(error) = ai::ollama_pull(ai::CLEANUP_SOURCE, &progress).await {
                    return Some(error);
                }
                if let Some(error) = ai::ollama_copy(ai::CLEANUP_SOURCE, ai::CLEANUP_MODEL).await {
                    return Some(error);
                }
                match ai::ollama_has(ai::CLEANUP_MODEL).await {
                    Some(true) => None,
                    _ => Some("The download didn't finish. Try again.".to_string()),
                }
            });
            *assistant.own_cleanup.lock().unwrap() = (Some(result.is_none()), Some(Instant::now()));
            *assistant.cleanup_download.lock().unwrap() = match result {
                None => Download::Idle,
                Some(error) => Download::Failed(error),
            };
        });
    }

    /// For Settings: "ready", "missing", "noOllama", "downloading" (with progress) or "failed" (with why).
    fn own_cleanup_info(&self) -> Value {
        match self.cleanup_download.lock().unwrap().clone() {
            Download::Running(part) => return json!({"state": "downloading", "progress": part}),
            Download::Failed(error) => return json!({"state": "failed", "message": error}),
            Download::Idle => {}
        }
        if self.own_cleanup_ready() {
            json!({"state": "ready"})
        } else if ai::ollama_installed() {
            json!({"state": "missing"})
        } else {
            json!({"state": "noOllama"})
        }
    }

    // MARK: Dictation, tidied

    /// AI clean-up and grammar fixing of what was heard, one or both in one reply. None (typed as heard) when they're
    /// off, it's too short to bother, slow (over four seconds), failed, or the reply is anything but a tidied or
    /// grammar-fixed version of it.
    pub fn clean_up(&self, text: &str, program: Option<&str>, title: Option<&str>, log: &dyn Fn(&str)) -> Option<String> {
        let choices = self.choices();
        // AI clean-up writes numbers as digits, whatever the model does: "version one point three" → "version 1.3"
        // (Sarvam writes them out in words, and the model is told to leave them).
        let numbered = if choices.cleanup { ai::numbers::digits(text) } else { text.to_string() };
        let as_heard = (numbered != text).then(|| {
            log("dictation: numbers written as digits");
            numbered.clone()
        });
        let text = numbered.as_str();
        let tidy = choices.cleanup && cleanup::worth_cleaning(text);
        let grammar = choices.grammar && cleanup::worth_fixing(text);
        if !tidy && !grammar {
            return as_heard;
        }
        let category = cleanup::category(program, title);
        let style = self.style(category);
        let router = self.cleanup_router();
        let own = matches!(&router, ai::Router::Ollama { model } if model == ai::CLEANUP_MODEL);
        let model = if own { "Murmur Cleanup" } else { router.name() };
        let what = if tidy { format!("{model}, {}, {}", category.name(), style.name()) } else { model.to_string() };
        let job = match (tidy, grammar) { (true, true) => "AI clean-up + grammar", (true, false) => "AI clean-up", _ => "grammar fix" };
        crate::dictation::pill_show(&self.app, "working", if tidy { "Tidying up" } else { "Fixing grammar" });
        let started = Instant::now();
        let system = if tidy { cleanup::system(style, category, grammar) } else { cleanup::grammar_system() };
        // Grammar fixing on its own: worked examples first, as earlier turns.
        let mut turns: Vec<Turn> = Vec::new();
        if !tidy {
            for (heard, fixed) in cleanup::GRAMMAR_EXAMPLES {
                turns.push(Turn::User(cleanup::user(heard)));
                turns.push(Turn::Assistant { text: fixed.to_string(), calls: Vec::new() });
            }
        }
        turns.push(Turn::User(cleanup::user(text)));
        let reply = ai::blocking(router.chat(&system, &turns, &[], Duration::from_secs(4)));
        let took = started.elapsed().as_secs_f64();
        match reply {
            Err(error) => {
                log(&format!("{job} ({what}) gave nothing in {took:.1} s ({error}): typed as heard"));
                // Murmur Cleanup may have been removed, or Ollama closed: looked at again before the next dictation.
                if own {
                    *self.own_cleanup.lock().unwrap() = (None, None);
                }
                as_heard
            }
            Ok(reply) => match cleanup::accept(text, &ai::output::answer(&reply.text), tidy, grammar) {
                None => {
                    log(&format!("{job} ({what}) changed more than it may in {took:.1} s: typed as heard"));
                    as_heard
                }
                Some(cleaned) => {
                    log(&format!("{job} ({what}) in {took:.1} s{}", if cleaned == text { ", nothing to change" } else { "" }));
                    Some(cleaned)
                }
            },
        }
    }

    // MARK: Command or dictation

    pub fn decide(&self, text: &str, spot: &Spot, front_app: Option<&str>, window_title: Option<&str>, forced: bool) -> intent::Decision {
        let choices = self.choices();
        if !choices.detect {
            return if forced {
                intent::Decision { intent: intent::Intent::Command, reason: "Alt held".into(), explicit: true }
            } else {
                intent::Decision { intent: intent::Intent::Dictation, reason: "detection off".into(), explicit: true }
            };
        }
        // The last command asked something, and this is short: it's the answer, so it goes back to that command.
        if self.awaiting_answer().is_some() && text.split_whitespace().count() <= 12 {
            return intent::Decision { intent: intent::Intent::Command, reason: "answers Murmur's question".into(), explicit: true };
        }
        let focus = match spot.text_field {
            Some(true) => intent::Focus::TextField,
            Some(false) => intent::Focus::NotText,
            None => intent::Focus::Unknown,
        };
        let situation = intent::Situation {
            forced_command: forced,
            focus,
            front_app,
            window_title,
            has_selection: spot.selection.is_some(),
            since_last: self.memory.since_last(),
        };
        let router = self.router();
        // The model is asked only when it can answer: Ollama there, or a cloud key.
        let usable = router.usable();
        let decision = ai::blocking(intent::decide(text, &situation, &PcApps, usable.then_some(&router)));
        if ai::is_key_problem(ai::last_error().as_deref()) {
            let mut warned = self.warned_about_key.lock().unwrap();
            if !*warned {
                *warned = true;
                let provider = self.choices().ai.provider.company();
                crate::dictation::pill_flash(&self.app, &format!("{provider} rejected the API key · change it in Settings → Commands & AI"), "problem", 4.0);
                std::thread::sleep(Duration::from_millis(1200));
            }
        }
        decision
    }

    // MARK: A command

    /// Carries out a command (on dictation's thread; one at a time). `target`: the window you were in when you spoke,
    /// for typing back into it.
    pub fn run(&self, text: &str, spot: &Spot, front: Option<(isize, String, String)>, explicit: bool, log: &(dyn Fn(&str) + Sync)) {
        self.run_as(self.new_run(), text, spot, front, explicit, log);
    }

    /// An id for a command about to run: give it to `run_as`, and to `final_transcript` for its final transcript.
    pub fn new_run(&self) -> RunId {
        RunId(self.runs.fetch_add(1, Ordering::SeqCst) + 1)
    }

    /// `run` with the id `new_run` gave.
    pub fn run_as(&self, run: RunId, text: &str, spot: &Spot, front: Option<(isize, String, String)>, explicit: bool,
                  log: &(dyn Fn(&str) + Sync)) {
        // A new command stops the one before it (after the step it's on), so two never run at once.
        let me = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
        crate::voice::stop(); // the last answer, still being said
        if self.busy.load(Ordering::SeqCst) {
            log("command: a new command; stopping the one before it");
        }
        let _one = self.running.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if self.generation.load(Ordering::SeqCst) != me {
            log("command: another came in while this one waited; skipped");
            return;
        }
        if run_stopped(&self.stopped_run, run) {
            log("command: stopped (Esc) before it began; skipped");
            return;
        }
        self.busy.store(true, Ordering::SeqCst);
        // "Don't speak from now on", "turn on grammar fixing": Murmur's own settings, and then what else was asked.
        let left = own_settings::handle(&self.app, text, log);
        if left.as_deref() == Some("") {
            crate::dictation::pill_hide(&self.app);
            self.busy.store(false, Ordering::SeqCst);
            return;
        }
        let text = left.as_deref().unwrap_or(text);
        let question = self.take_question();
        let (target, program, title) = match &front {
            Some((hwnd, program, title)) => (Some(*hwnd), Some(program.clone()), Some(title.clone())),
            None => (None, None, None),
        };
        let front_app = program.as_deref().map(|p| p.trim_end_matches(".exe").trim_end_matches(".EXE").to_string());
        let context = agent::Context {
            now: now_text(),
            front_app: front_app.clone(),
            window_title: title,
            selection: spot.selection.clone(),
            editable: spot.text_field == Some(true),
            explicit,
        };
        crate::dictation::pill_show(&self.app, "working", &format!("“{}”", ai::cut(text, 60)));
        let choices = self.choices();
        let model = ai::current(&choices.ai);
        if choices.new_brain {
            self.run_on_new_brain(text, &choices, me, run, log);
            self.busy.store(false, Ordering::SeqCst);
            return;
        }
        let local = ai::local(&choices.ai);
        // You correcting the last command straight after ("no, I meant the other one"): a mistake to learn from. Not
        // "no" to a question it asked you.
        let previous = self.last_run.lock().unwrap().take();
        if let (true, Some((previous, at))) = (choices.learn, previous) {
            let asked = previous.answer.as_deref().is_some_and(|a| a.trim_end().ends_with('?'));
            if at.elapsed() < Duration::from_secs(120) && improve::is_correction(text) && !asked {
                let mut corrected = previous;
                corrected.correction = Some(text.to_string());
                for change in self.improve.correct(&corrected.lessons, &corrected.model, &corrected.request) {
                    log(&format!("self-improvement: {change}"));
                }
                self.reflect(corrected, log);
            }
        }
        // Rules learned from earlier mistakes on commands like this one, unless they didn't help with this model.
        let model_id = model.model().to_string();
        // Rules learned from your earlier commands are kept on this PC: commands on Murmur Cloud don't get them.
        let lessons = if choices.learn && !matches!(model, ai::Router::Cloud { .. }) {
            self.improve.lessons(text, front_app.as_deref(), &model_id, 6)
        } else {
            vec![]
        };
        if !lessons.is_empty() {
            log(&format!("command: learned rules given: {}", lessons.iter().map(|l| format!("[{}] {}", l.attempt, l.rule)).collect::<Vec<_>>().join(" | ")));
        }
        let mut host = Pc { app: &self.app, hooks: &self.hooks, log, target, editable: context.editable, answered: false,
                            takeover: screen::Takeover::start(),
                            #[cfg(windows)]
                            aimed: None,
                            generation: &self.generation, me, quiet: false, also_stops: None };
        let mut agent = agent::Agent::new(&mut host, &self.memory, &model, &local);
        agent.set_lessons(improve::Improvement::prompt(&lessons));
        let request = match &question {
            Some(asked) => {
                agent.run_answer(&asked.request, &asked.asked, text, &context);
                asked.request.clone()
            }
            _ => {
                agent.run(text, &context);
                text.to_string()
            }
        };
        let stopped = agent.was_stopped();
        let ended_on = agent.answer().and_then(agent::question_in).map(String::from);
        let shown = agent.answer().map(String::from);
        let (steps, sent_back) = agent.trace();
        let used_model = agent.used_model();
        drop(agent);
        self.busy.store(false, Ordering::SeqCst);
        // Whether each learned rule it was given helped, and, when it went wrong, what to learn from it.
        if choices.learn && used_model {
            let run = improve::Run {
                request: text.to_string(), app: front_app.clone(), window: context.window_title.clone(), model: model_id.clone(),
                steps, sent_back, stopped, answer: shown, correction: None, lessons: lessons.clone(),
            };
            for change in self.improve.observe(&lessons, !run.went_wrong(), &model_id, text, memory::now()) {
                log(&format!("self-improvement: {change}"));
            }
            if run.went_wrong() {
                self.reflect(run.clone(), log);
            }
            *self.last_run.lock().unwrap() = Some((run, Instant::now()));
        }
        if stopped {
            crate::dictation::pill_flash(&self.app, "Stopped", "info", 1.5);
            return;
        }
        if let Some(asked) = ended_on {
            log("command: ended on a question; what's said next answers it");
            *self.question.lock().unwrap() = Some(Question { request, asked, at: Instant::now() });
        }
        if !host.answered {
            // The pill's last word (what was done) for a moment, then it closes.
            std::thread::sleep(Duration::from_millis(1200));
            crate::dictation::pill_hide(&self.app);
        }
    }

    /// A command on the new agent brain: the ported planner looks at the screen and acts, a status line per step in
    /// the pill, its answer in the answer card, Murmur's memory (what you told it) going with it.
    /// `MURMUR_NEW_BRAIN_DRY_RUN=1`: plan and gate every step, post no input.
    fn run_on_new_brain(&self, text: &str, choices: &Choices, me: u64, run: RunId, log: &(dyn Fn(&str) + Sync)) {
        // Murmur Cloud never gets screen pictures: the brain on Sarvam's text model reads the screen's element list as
        // text, never a screenshot, and never Murmur's memory. With Murmur Cloud chosen for commands (or Murmur Agent,
        // which the brain can't drive, and no Ollama) and a sign-in, it runs there, so a fresh install works at once.
        let chosen = match ai::current(&choices.ai) {
            ai::Router::Cloud { .. } => ai::local(&choices.ai),
            chosen => chosen,
        };
        let signed_in = ai::cloud::signed_in();
        let via_cloud = signed_in && matches!(chosen, ai::Router::BuiltIn);
        let model = if via_cloud { ai::Router::Cloud { model: ai::DEFAULT_SARVAM_MODEL.into() } } else { chosen };
        let spec = match &model {
            ai::Router::Ollama { model } => format!("ollama:{model}"),
            ai::Router::Anthropic { model, .. } => format!("anthropic:{model}"),
            ai::Router::OpenAI { model } => format!("openai:{model}"),
            ai::Router::Sarvam { model } | ai::Router::Cloud { model } => format!("sarvam:{model}"),
            ai::Router::BuiltIn => {
                // Murmur Agent talks to Murmur's engine over its own pipe, not a chat API the brain can call.
                crate::dictation::pill_hide(&self.app);
                answer::show(&self.app, "Commands need a model: sign in to Murmur Cloud (free) in Murmur's settings, or \
                                         choose Claude, OpenAI, Sarvam or an Ollama model for commands.");
                return;
            }
        };
        let brain = crate::screen_agent::BrainModel {
            spec,
            sarvam_base: if via_cloud {
                ai::cloud::chat_url().trim_end_matches("/chat/completions").to_string()
            } else {
                ai::SARVAM.trim_end_matches("/chat/completions").to_string()
            },
        };
        let keys: crate::screen_agent::KeyLookup = std::sync::Arc::new(move |vendor: &str| match vendor {
            "sarvam" if via_cloud => ai::cloud::token(),
            "anthropic" | "openai" | "sarvam" => ai::keys::get(vendor).filter(|k| !k.trim().is_empty()),
            _ => None,
        });
        let facts: Vec<String> = self.memory.facts().iter().map(|f| format!("- {}: {}", f.subject, f.text)).collect();
        // Memory never goes to Murmur Cloud.
        let memory = (!facts.is_empty() && !via_cloud).then(|| facts.join("\n"));
        let dry_run = std::env::var_os("MURMUR_NEW_BRAIN_DRY_RUN").is_some_and(|v| v == "1");
        log(&format!("command: on the new agent brain ({}{})", brain.spec, if dry_run { ", dry run" } else { "" }));
        let app = self.app.clone();
        let progress = move |line: &str| {
            if !line.trim().is_empty() {
                crate::dictation::pill_show(&app, "working", &ai::cut(line.trim(), 90));
            }
        };
        let stopped = || self.generation.load(Ordering::SeqCst) != me;
        let final_request = || self.finals.take(run);
        // `murmur "<request>"`: agent.rs carries out what the brain has no line for (files, memory, quick commands,
        // system actions, browser tools, messages, coding helpers). Its log lines are written once the task ends.
        let delegated: std::sync::Arc<Mutex<Vec<String>>> = Default::default();
        let delegate: Option<crate::screen_agent::MurmurDelegate> =
            self.app.try_state::<std::sync::Arc<Assistant>>().map(|state| {
                let this = state.inner().clone();
                let lines = delegated.clone();
                std::sync::Arc::new(move |request: &str, should_stop: &dyn Fn() -> bool| {
                    let log = |line: &str| lines.lock().unwrap().push(line.to_string());
                    this.run_for_brain(request, me, via_cloud, should_stop, &log)
                }) as crate::screen_agent::MurmurDelegate
            });
        // The safety gate's questions, `murmur` lines included: the same Yes / Cancel dialog agent.rs asks with. It
        // doesn't block (the task's loop keeps watching Esc); no answer within its wait is a no.
        let dialog = self.app.clone();
        let confirm: crate::screen_agent::ConfirmUi =
            std::sync::Arc::new(move |summary: &str, answer: Box<dyn FnOnce(bool) + Send>| {
                use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
                dialog.dialog().message(summary).title(CONFIRM_TITLE).kind(MessageDialogKind::Warning)
                    .buttons(MessageDialogButtons::OkCancelCustom("Yes".into(), "Cancel".into()))
                    .show(move |ok| answer(ok));
                Box::new(|| close_dialog(CONFIRM_TITLE)) as crate::screen_agent::DialogCloser
            });
        let shown = crate::screen_agent::run(text, &brain, keys, memory.as_deref(), dry_run, &stopped, &final_request,
                                             delegate, Some(confirm), &progress, log);
        for line in delegated.lock().unwrap().drain(..) {
            log(&line);
        }
        crate::dictation::pill_hide(&self.app);
        if stopped() {
            crate::dictation::pill_flash(&self.app, "Stopped", "info", 1.5);
            return;
        }
        answer::show(&self.app, &shown);
    }

    /// `murmur "<request>"` from the new agent brain: agent.rs carries the request out with the commands' AI and all its
    /// tools (and its own confirmations), as the command `me`: Esc and Stop Command end it, and so does the brain's own
    /// stop (`should_stop`: its kill switch, a takeover). Its answer goes back to the brain, not to the answer card.
    fn run_for_brain(&self, request: &str, me: u64, via_cloud: bool, should_stop: &dyn Fn() -> bool,
                     log: &(dyn Fn(&str) + Sync))
        -> Result<String, String> {
        let choices = self.choices();
        // Never Murmur Cloud: the request was written by an agent that looked at the screen, and agent.rs would add
        // memory to it. With Murmur Cloud chosen for commands, the model on this PC does it.
        let model = match ai::current(&choices.ai) {
            ai::Router::Cloud { .. } => ai::local(&choices.ai),
            chosen => chosen,
        };
        let local = ai::local(&choices.ai);
        log(&format!("command: the new agent brain asked Murmur: \"{}\"", ai::cut(request, 120)));
        crate::dictation::pill_show(&self.app, "working", &format!("Murmur: {}", ai::cut(request, 60)));
        let context = agent::Context {
            now: now_text(),
            front_app: None,
            window_title: None,
            selection: None,
            editable: false,
            explicit: true,
        };
        let mut host = Pc { app: &self.app, hooks: &self.hooks, log, target: None, editable: false, answered: false,
                            takeover: screen::Takeover::start(),
                            #[cfg(windows)]
                            aimed: None,
                            generation: &self.generation, me, quiet: true,
                            also_stops: Some(should_stop) };
        let mut agent = agent::Agent::new(&mut host, &self.memory, &model, &local);
        // The request comes from an agent that read the screen: what could carry it off the PC asks first.
        agent.set_screen_text(true);
        // The brain on Murmur Cloud gets the answer: nothing from memory or the files' names goes into it.
        agent.set_answers_cloud(via_cloud);
        agent.run(request, &context);
        if agent.was_stopped() {
            return Err("stopped by the user".into());
        }
        Ok(agent.answer().map(String::from).unwrap_or_else(|| "Done.".into()))
    }

    /// The paper's proposer: the commands' AI reads the run and the whole self-improvement memory, and names the root
    /// cause and a rule (or nothing). In the background, with a cloud model only (`MURMUR_LEARN_LOCAL=1` for the local
    /// one too: a small model's diagnoses are rarely worth keeping). What it learns goes to improve.log.
    fn reflect(&self, run: improve::Run, log: &(dyn Fn(&str) + Sync)) {
        let router = self.router();
        // Reflecting sends the run with everything learned so far: not to Murmur Cloud, which gets dictation and
        // commands only.
        if matches!(router, ai::Router::Cloud { .. }) {
            log(&format!("self-improvement: \"{}\" went wrong; not reflecting on Murmur Cloud", ai::cut(&run.request, 60)));
            return;
        }
        if router.is_local() && std::env::var_os("MURMUR_LEARN_LOCAL").is_none() {
            log(&format!("self-improvement: \"{}\" went wrong; not reflecting with a local model", ai::cut(&run.request, 60)));
            return;
        }
        if self.reflecting.swap(true, Ordering::SeqCst) {
            return;
        }
        log(&format!("self-improvement: reflecting on \"{}\"", ai::cut(&run.request, 60)));
        let learned = self.improve.clone();
        let reflecting = self.reflecting.clone();
        let file = self.app.path().app_log_dir().ok().map(|folder| folder.join("improve.log"));
        std::thread::spawn(move || {
            let note = |line: &str| {
                use std::io::Write;
                if let Some(mut out) = file.as_ref().and_then(|f| std::fs::OpenOptions::new().create(true).append(true).open(f).ok()) {
                    let _ = writeln!(out, "{} {line}", memory::now() as u64);
                }
            };
            let prompt = learned.reflection(&run, memory::now());
            let reply = ai::blocking(router.write(improve::REFLECT_SYSTEM, &prompt, None, 900, true, &mut |_| {}, &|| false));
            match reply.map(|reply| improve::proposal(&reply)) {
                Ok(Some(proposal)) => {
                    let changes = learned.learn(&proposal, &run.request, run.app.as_deref(), &run.model, memory::now());
                    if changes.is_empty() {
                        note(&format!("nothing new to learn from \"{}\" ({})", ai::cut(&run.request, 60), ai::cut(&proposal.root_cause, 80)));
                    }
                    for change in changes {
                        note(&change);
                    }
                }
                Ok(None) => note("couldn't read the reflection"),
                Err(error) => note(&format!("couldn't reflect: {error}")),
            }
            reflecting.store(false, Ordering::SeqCst);
        });
    }

    /// The final transcript of command `run`, started early on a partial one (the voice pipeline's final result). It
    /// may come before that command has begun: it waits for it. On the new agent brain the task goes on, starts again
    /// with these words, or goes on unchanged, as `screen_agent::Correction` says (the log names which). agent.rs
    /// doesn't take it: it was given the partial words.
    pub fn final_transcript(&self, run: RunId, text: &str) {
        self.finals.give(run, text);
    }

    /// Stops command `run`, whether it has begun or not yet (Esc while the key is still held, after the first words
    /// already started it): a run that hasn't begun never does.
    pub fn stop_run(&self, run: RunId) {
        stop_run_on(&self.generation, &self.stopped_run, run);
        crate::dictation::pill_show(&self.app, "working", "Stopping…");
    }

    /// Stops the command that's running, after the step it's on (Esc, or Stop Command in the tray). False when none
    /// is running.
    pub fn stop(&self) -> bool {
        if !self.busy.load(Ordering::SeqCst) {
            return false;
        }
        self.generation.fetch_add(1, Ordering::SeqCst);
        crate::dictation::pill_show(&self.app, "working", "Stopping…");
        true
    }

    /// The question the last command ended on, while it's still waiting for an answer.
    pub fn awaiting_answer(&self) -> Option<String> {
        let question = self.question.lock().unwrap();
        question.as_ref().filter(|q| q.at.elapsed() < ANSWER_WAITS).map(|q| q.asked.clone())
    }

    fn take_question(&self) -> Option<Question> {
        self.question.lock().unwrap().take().filter(|q| q.at.elapsed() < ANSWER_WAITS)
    }

    // MARK: Settings → Commands & AI

    /// What the page shows.
    pub fn info(&self) -> Value {
        let choices = self.choices();
        let key = |provider: ai::Provider| provider.key_account().and_then(ai::keys::get).map(|k| ai::keys::masked(&k));
        let categories: Vec<Value> = cleanup::Category::ALL.iter().map(|category| json!({
            "id": category.name(), "title": category.display(), "examples": category.examples(),
            "style": self.style(*category).name(),
            "styles": category.styles().iter().map(|s| json!({"id": s.name(), "title": s.display()})).collect::<Vec<_>>(),
        })).collect();
        let facts: Vec<Value> = self.memory.facts().iter().enumerate()
            .map(|(i, f)| json!({"id": format!("fact:{i}"), "text": f.text})).collect();
        json!({
            "provider": choices.ai.provider.name(),
            "localModel": choices.ai.local_model,
            "anthropicModel": choices.ai.anthropic_model,
            "openaiModel": choices.ai.openai_model,
            "sarvamModel": choices.ai.sarvam_model,
            "workspace": choices.ai.anthropic_workspace,
            "defaults": {"local": ai::DEFAULT_LOCAL_MODEL, "anthropic": ai::DEFAULT_ANTHROPIC_MODEL, "openai": ai::DEFAULT_OPENAI_MODEL,
                         "sarvam": ai::DEFAULT_SARVAM_MODEL},
            "keys": {"anthropic": key(ai::Provider::Anthropic), "openai": key(ai::Provider::OpenAI),
                     "sarvam": key(ai::Provider::Sarvam)},
            "cloud": {"signedIn": ai::cloud::signed_in(), "email": ai::cloud::email()},
            "cleanup": choices.cleanup,
            "grammar": choices.grammar,
            "cleanupModel": if choices.own_cleanup { "murmur" } else { "commands" },
            "ownCleanup": self.own_cleanup_info(),
            "ownCleanupSize": ai::CLEANUP_SIZE,
            "categories": categories,
            "detect": choices.detect,
            "ollamaInstalled": ai::ollama_installed(),
            "builtIn": ai::builtin::info(),
            "builtInModel": ai::builtin::MODEL,
            "usingBuiltIn": matches!(ai::local(&choices.ai), ai::Router::BuiltIn),
            "using": self.router().name(),
            "lastError": ai::last_error(),
            "facts": facts,
            "commands": self.memory.recent(400).len(),
            "learn": choices.learn,
            "learned": self.learned(),
            "newBrain": choices.new_brain,
        })
    }

    /// What commands learned, newest first, for Settings: each problem's rule in use, why, what it should fix, how
    /// it's done (by model), and the rules tried before.
    fn learned(&self) -> Vec<Value> {
        self.improve.problems().iter().rev().map(|problem| {
            let attempts: Vec<Value> = problem.attempts.iter().rev().map(|a| {
                let (worked, of) = a.tally(None);
                json!({"id": a.id, "rule": a.rule, "rationale": a.rationale, "prediction": a.prediction, "retired": a.retired,
                       "notFor": a.not_for, "worked": worked, "of": of, "trigger": a.trigger, "model": a.model})
            }).collect();
            json!({"id": problem.id, "rootCause": problem.root_cause, "current": problem.current().map(|a| a.rule.clone()),
                   "attempts": attempts})
        }).collect()
    }

    /// Checks a provider's saved key (or that Ollama answers): None when it works, else what's wrong. Awaited from
    /// Settings' commands, which run on the async runtime (where waiting with `ai::blocking` isn't allowed).
    pub async fn check(&self, provider: ai::Provider) -> Option<String> {
        let config = self.choices().ai;
        if provider == ai::Provider::Local {
            let router = ai::local(&config);
            return match router.chat("Reply with OK.", &[Turn::User("OK?".into())], &[], Duration::from_secs(60)).await {
                Ok(_) => None,
                Err(error) => Some(error.to_string()),
            };
        }
        ai::verify(provider, &config).await
    }
}

/// The window in front: its handle, its program's file name and its title.
pub fn front_window() -> Option<(isize, String, String)> {
    #[cfg(windows)]
    return actions::front().map(|w| (w.hwnd, w.program, w.title));
    #[cfg(not(windows))]
    None
}

/// "Thursday, 22 October 2026, 14:05", in the PC's time.
fn now_text() -> String {
    #[cfg(windows)]
    {
        let time = unsafe {
            let mut time = std::mem::zeroed::<windows_sys::Win32::Foundation::SYSTEMTIME>();
            windows_sys::Win32::System::SystemInformation::GetLocalTime(&mut time);
            time
        };
        const DAYS: [&str; 7] = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
        const MONTHS: [&str; 12] = ["January", "February", "March", "April", "May", "June", "July", "August", "September",
                                    "October", "November", "December"];
        return format!("{}, {} {} {}, {:02}:{:02}", DAYS[time.wDayOfWeek as usize % 7], time.wDay,
                       MONTHS[(time.wMonth as usize).saturating_sub(1) % 12], time.wYear, time.wHour, time.wMinute);
    }
    #[cfg(not(windows))]
    format!("{} seconds since 1970 (UTC)", memory::now() as u64)
}

/// Installed apps, for the quick path.
struct PcApps;

impl quick::Apps for PcApps {
    fn resolves(&self, name: &str) -> bool {
        #[cfg(windows)]
        return actions::resolves(name);
        #[cfg(not(windows))]
        {
            let _ = name;
            false
        }
    }
}

/// A command's host on this PC.
struct Pc<'a> {
    app: &'a AppHandle,
    hooks: &'a Hooks,
    log: &'a (dyn Fn(&str) + Sync),
    /// The window you were in when you spoke.
    #[cfg_attr(not(windows), allow(dead_code))]
    target: Option<isize>,
    editable: bool,
    answered: bool,
    /// This command's number, and the one now: when they differ, it was stopped.
    generation: &'a AtomicU64,
    me: u64,
    /// The user's own clicks and keys while it runs: they take over.
    takeover: screen::Takeover,
    /// The click the user is being asked about, and what it would press.
    #[cfg(windows)]
    aimed: Option<(Call, screen::Target)>,
    /// Run for the new agent brain (`murmur "<request>"`): the answer goes back to the brain, not to the answer card.
    quiet: bool,
    /// Run for the new agent brain: its stop ends this run too.
    also_stops: Option<&'a dyn Fn() -> bool>,
}

impl Pc<'_> {
    /// Back to the window you were typing in, if a command went elsewhere.
    fn back_to_target(&self) {
        #[cfg(windows)]
        if let Some(hwnd) = self.target {
            if actions::front().map(|w| w.hwnd) != Some(hwnd) {
                actions::bring_to_front(hwnd);
                std::thread::sleep(Duration::from_millis(250));
            }
        }
    }
}

impl agent::Host for Pc<'_> {
    fn log(&mut self, line: &str) {
        (self.log)(line);
    }

    fn stopped(&self) -> bool {
        self.generation.load(Ordering::SeqCst) != self.me || self.also_stops.is_some_and(|stop| stop())
    }

    fn progress(&mut self, text: &str) {
        if !text.trim().is_empty() {
            crate::dictation::pill_show(self.app, "working", &ai::cut(text.trim(), 90));
        }
    }

    fn show_answer(&mut self, text: &str) {
        self.answered = true;
        if self.quiet {
            return; // the agent keeps it as its answer, for the brain
        }
        crate::dictation::pill_hide(self.app);
        answer::show(self.app, text);
    }

    fn insert(&mut self, text: &str) -> bool {
        self.back_to_target();
        crate::dictation::pill_hide(self.app);
        match crate::dictation::paste::insert(text) {
            Ok(()) => {
                self.answered = true;
                true
            }
            Err(error) => {
                (self.log)(&format!("command: couldn't type it: {error}"));
                false
            }
        }
    }

    fn replace_selection(&mut self, text: &str) -> bool {
        // Pasting over a selection replaces it, where the selection is in something you can type in.
        self.editable && self.insert(text)
    }

    fn find_files(&mut self, query: &str) -> Vec<FileHit> {
        (self.hooks.find)(query)
    }

    fn open_path(&mut self, path: &str) -> Result<(), String> {
        #[cfg(windows)]
        return actions::open_path(path);
        #[cfg(not(windows))]
        {
            let _ = path;
            Err("opening files from a command works on Windows for now".into())
        }
    }

    fn show_search(&mut self, query: &str) {
        crate::dictation::pill_hide(self.app);
        self.answered = true;
        (self.hooks.search)(query);
    }

    fn confirm(&mut self, title: &str, detail: &str) -> bool {
        use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
        self.app.dialog().message(detail).title(title).kind(MessageDialogKind::Warning)
            .buttons(MessageDialogButtons::OkCancelCustom("Yes".into(), "Cancel".into()))
            .blocking_show()
    }

    fn open_model_settings(&mut self) {
        (self.hooks.settings)();
    }

    fn resolves_app(&self, name: &str) -> bool {
        quick::Apps::resolves(&PcApps, name)
    }

    fn is_browser(&self, app: &str) -> bool {
        places::browser_program(app).is_some()
    }

    fn click_target(&mut self, call: &Call) -> Option<Result<String, String>> {
        #[cfg(windows)]
        return Some(aimed(call).map(|target| {
            let what = target.what.clone();
            self.aimed = Some((call.clone(), target));
            what
        }));
        #[cfg(not(windows))]
        {
            let _ = call;
            None
        }
    }

    fn screen_mark(&mut self) -> Option<String> {
        #[cfg(windows)]
        return screen::mark();
        #[cfg(not(windows))]
        None
    }

    fn dialog_note(&mut self) -> Option<String> {
        #[cfg(windows)]
        return screen::dialog().map(|d| screen::dialog_note(&d));
        #[cfg(not(windows))]
        None
    }

    fn user_took_over(&self) -> bool {
        self.takeover.taken()
    }

    fn act(&mut self, tool: &str, call: &Call, browser: Option<&str>) -> Outcome {
        #[cfg(windows)]
        return act(self, tool, call, browser);
        #[cfg(not(windows))]
        {
            let _ = (tool, call, browser);
            Outcome::said("That works on Windows for now.")
        }
    }
}

/// What a click call means, in the window in front.
#[cfg(windows)]
fn aimed(call: &Call) -> Result<screen::Target, String> {
    screen::aim(&call.text("label"), &call.text("near"), call.number("number").map(|n| n as usize))
}

/// The PC's own tools.
#[cfg(windows)]
fn act(pc: &mut Pc, tool: &str, call: &Call, browser: Option<&str>) -> Outcome {
    let text = |key: &str| call.text(key);
    let said = |result: String| Outcome::said(result);
    match tool {
        "open_app" => said(actions::open_app(&text("name"))),
        "quit_app" => said(actions::quit_app(&text("name"))),
        "hide_app" => said(actions::hide_app(&text("name"))),
        "find_apps" => said(actions::find_apps(&text("query"))),
        "list_running_apps" => said(actions::running_apps()),
        "open_folder" => said(actions::open_folder(&text("name"))),
        "open_settings" => said(actions::open_settings(&text("page"))),
        "open_url" => said(actions::open_url(&text("url"), browser)),
        "web_search" => said(actions::web_search(&text("query"), browser)),
        "site_search" => said(actions::site_search(&text("site"), &text("query"), browser)),
        "set_volume" => said(actions::set_volume(call.number("percent").unwrap_or(50.0))),
        "change_volume" => said(actions::change_volume(text("direction") != "down")),
        "mute" => said(actions::mute(call.flag("on") != Some(false))),
        "media_control" => said(actions::media(&text("action"))),
        "set_brightness" => said(actions::set_brightness(Some(call.number("percent").unwrap_or(50.0)), 0)),
        "brightness" => said(actions::set_brightness(None, if text("direction") == "down" { -15 } else { 15 })),
        "lock_screen" => said(actions::lock_screen()),
        "screenshot" => {
            // Murmur's own pill isn't in the picture.
            crate::dictation::pill_hide(pc.app);
            said(screen::screenshot(text("of") == "screen", &text("app"), &call.text("hide")))
        }
        "read_screen" => {
            crate::dictation::pill_hide(pc.app);
            said(screen::read_screen())
        }
        "click" => {
            // The one the user was just asked about is the one pressed, even if the page has moved on since.
            let asked = pc.aimed.take().filter(|(about, _)| about.id == call.id && about.arguments == call.arguments);
            said(match asked.map_or_else(|| aimed(call), |(_, target)| Ok(target)) {
                Ok(target) => screen::click(&target),
                Err(refusal) => refusal,
            })
        }
        "list_tabs" => said(screen::tabs()),
        "switch_tab" => said(screen::switch_tab(&text("title"))),
        "attach_file" => said(screen::attach(text("path").trim().trim_matches('"'), &text("button"), text("way") == "paste")),
        "write_in_app" => {
            let (result, written) = actions::write_in_app(&text("app"), call.text("text").trim(), call.flag("new_document") != Some(false));
            Outcome { result, finished: written }
        }
        "type_text" => {
            crate::dictation::pill_hide(pc.app);
            let words = call.text("text");
            let submit = call.flag("submit") == Some(true);
            // A mention is typed key by key up to its name, and stops there for the list it brings up.
            if let Some((typed, rest)) = screen::mention_split(&words) {
                screen::type_keys(&typed);
                std::thread::sleep(Duration::from_millis(1200));
                return said(screen::mention_note(&rest, submit));
            }
            said(actions::type_text(&words, submit))
        }
        "press_keys" => said(actions::press_keys(&text("keys"))),
        "read_clipboard" => said(match actions::clipboard_text() {
            Some(copied) if !copied.is_empty() => format!("Clipboard ({} characters):\n{}", copied.chars().count(), ai::cut(&copied, 8000)),
            _ => "The clipboard has no text.".into(),
        }),
        "copy_text" => said(if actions::copy_text(&call.text("text")) {
            format!("Copied {} characters to the clipboard.", call.text("text").chars().count())
        } else {
            "Couldn't use the clipboard (another app has it open).".into()
        }),
        "paste_clipboard" => {
            pc.back_to_target();
            crate::dictation::pill_hide(pc.app);
            actions::paste();
            pc.answered = true;
            Outcome::ended("Pasted the clipboard where you were.")
        }
        "run_command" => {
            let command = call.text("command");
            let ran = shell::run(&command, Duration::from_secs(60), 8000);
            (pc.log)(&format!("command: ran `{}` → exit {:?}, {} characters", ai::cut(&command, 200), ran.status,
                              ran.output.chars().count()));
            let mut summary = if ran.timed_out {
                "Stopped after 60 s.".to_string()
            } else {
                format!("Exit status {}.", ran.status.map_or("unknown".to_string(), |s| s.to_string()))
            };
            summary += &if ran.output.is_empty() { " No output.".to_string() } else { format!("\nOutput:\n{}", ran.output) };
            said(summary)
        }
        "wait" => {
            let seconds = call.number("seconds").unwrap_or(1.0).clamp(0.2, 6.0);
            std::thread::sleep(Duration::from_secs_f64(seconds));
            said(format!("Waited {seconds} s."))
        }
        // What the Mac can do and Windows can't yet: said plainly, so the model tells you rather than tries.
        "browser_read" | "browser_click" | "browser_type" | "send_message" =>
            said("That isn't available on Windows yet. Reply saying so, and what the user can do instead.".into()),
        other => said(format!("Unknown tool {other}.")),
    }
}
