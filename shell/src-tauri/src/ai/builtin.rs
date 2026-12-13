//! Murmur Agent run by Murmur itself (`murmur-engine agent-service --stdio`: llama.cpp in Murmur's engine), so
//! commands work with nothing else installed. As the Mac's BuiltInAgent: it takes Ollama's chat request and gives
//! Ollama's reply, made the way Ollama makes them, so everything above `Router` is unchanged.
//!
//! The service is Murmur's own child process, spoken to on its standard input and output: no port, nothing another
//! program can reach. It's started by the first request, keeps the model loaded while commands come, frees it after a
//! quiet spell (sooner on a PC with 8 GB or less) and then exits; the next request starts it again.

use super::AiError;
use crate::helper::{AskError, Launch, ModelDownload, SearchService};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

/// The model's name in Settings and in the settings file (as Ollama names it: `shubhama664/murmur-agent:v1` is this
/// very file).
pub const MODEL: &str = "murmur-agent";
/// The same name as the engine's `AgentModelFiles`.
pub const FILE: &str = "murmur-agent-v1-Q4_K_M.gguf";
pub const SIZE: &str = "2.8 GB";

struct BuiltIn {
    service: SearchService,
    models: PathBuf,
    /// `murmur-engine download-agent-model`, and how it's run.
    download: ModelDownload,
    download_launch: Launch,
    /// The download as Settings shows it: None when none is running or failed.
    downloading: Mutex<Option<Value>>,
    /// A download that ended without a word was started once more already.
    rerun: AtomicBool,
}

static BUILT_IN: OnceLock<BuiltIn> = OnceLock::new();

/// Once, as Murmur starts: how the engine is run (`launch`, its arguments and log replaced here) and where the models
/// are.
pub fn set_up(launch: Launch, models: PathBuf) {
    let mut service = launch.clone();
    service.args = vec!["agent-service".into(), "--stdio".into(), "--agent-model".into(),
                        models.join(FILE).display().to_string()];
    service.log = launch.log.as_ref().map(|log| log.with_file_name("agent.log"));
    // A person is waiting on its answers: not below their other programs, as indexing is.
    service.background = false;
    let mut download_launch = launch;
    download_launch.args = vec!["download-agent-model".into(), "--to".into(), models.display().to_string()];
    download_launch.log = download_launch.log.as_ref().map(|log| log.with_file_name("agent-model.log"));
    download_launch.background = true;
    let _ = BUILT_IN.set(BuiltIn {
        service: SearchService::new(service, |_| {}),
        models,
        download: ModelDownload::new(download_event),
        download_launch,
        downloading: Mutex::new(None),
        rerun: AtomicBool::new(false),
    });
}

// MARK: The download

/// Downloads the model (2.8 GB, with resume, checked against its SHA-256 before it gets its name; copied from
/// Ollama's own files instead when Ollama already has it). Again while it runs does nothing.
pub fn download() -> Result<(), String> {
    let built_in = BUILT_IN.get().ok_or("Murmur's engine isn't set up")?;
    if installed() {
        return Ok(());
    }
    built_in.rerun.store(false, Ordering::SeqCst);
    start_download(built_in)
}

fn start_download(built_in: &BuiltIn) -> Result<(), String> {
    match built_in.download.run(&built_in.download_launch) {
        Ok(()) => {
            let mut state = built_in.downloading.lock().unwrap();
            if !state.as_ref().is_some_and(|state| state["state"] == "downloading") {
                *state = Some(json!({"state": "checking"}));
            }
            Ok(())
        }
        Err(error) => {
            *built_in.downloading.lock().unwrap() = Some(json!({"state": "failed", "message": error}));
            Err(error)
        }
    }
}

/// The helper's download events, as the speech model's are handled.
fn download_event(event: Value) {
    let Some(built_in) = BUILT_IN.get() else { return };
    let before = built_in.downloading.lock().unwrap().clone().unwrap_or(Value::Null);
    let state = match event["event"].as_str().unwrap_or_default() {
        "progress" => Some(json!({"state": "downloading", "bytes": event["all_bytes"], "total": event["all_total"]})),
        // Ollama already has this very file: copied from there, then checked.
        "file" if event["from"] == "ollama" => Some(json!({"state": "copying"})),
        "file" => Some(json!({"state": "downloading", "bytes": before["bytes"], "total": before["total"]})),
        "verifying" => Some(json!({"state": "checking"})),
        "waiting" => Some(json!({"state": "waiting"})),
        "retry" => Some(json!({"state": "downloading", "bytes": before["bytes"], "total": before["total"],
                               "problem": event["message"]})),
        "done" => {
            // Read the commands' rules now, in the background (saved: no command reads them again), so the first
            // command doesn't wait for it.
            warm_for_commands();
            None
        }
        "error" => Some(json!({"state": "failed", "message": event["message"]})),
        // Ended without a word: once more, which checks what's there and finishes or goes on.
        "stopped" if !installed() && !built_in.rerun.swap(true, Ordering::SeqCst) => {
            let _ = start_download(built_in);
            return;
        }
        "stopped" if installed() => None,
        "stopped" => Some(json!({"state": "failed", "message": "The download stopped. Try again."})),
        _ => return,
    };
    *built_in.downloading.lock().unwrap() = state;
}

/// For Settings: {"state": "ready" | "missing" | "downloading" (bytes, total) | "copying" | "checking" | "waiting" |
/// "failed" (message), "size": "2.8 GB"}.
pub fn info() -> Value {
    let mut info = match BUILT_IN.get().and_then(|built_in| built_in.downloading.lock().unwrap().clone()) {
        Some(state) => state,
        None if installed() => json!({"state": "ready"}),
        None => json!({"state": "missing"}),
    };
    info["size"] = json!(SIZE);
    info
}

// MARK: Asking

/// Whether the model is downloaded (only a verified file gets its final name).
pub fn installed() -> bool {
    BUILT_IN.get().is_some_and(|built_in| built_in.models.join(FILE).is_file())
}

/// The local models it runs: Murmur Agent as Ollama names it (`murmur-agent`, `…:v1`, `shubhama664/murmur-agent:v1`).
pub fn serves(model: &str) -> bool {
    let model = model.trim().to_lowercase();
    let (name, tag) = model.split_once(':').unwrap_or((model.as_str(), ""));
    (name == MODEL || name.ends_with(&format!("/{MODEL}"))) && matches!(tag, "" | "v1" | "latest")
}

/// Ends the service and any download (Murmur is quitting).
pub fn stop() {
    if let Some(built_in) = BUILT_IN.get() {
        built_in.service.stop();
        built_in.download.stop();
    }
}

static LAST_STATS: Mutex<Option<Value>> = Mutex::new(None);

/// The last request's timings (prompt tokens, how many were reused, milliseconds), for the log: given once.
pub fn take_stats() -> Option<Value> {
    LAST_STATS.lock().unwrap().take()
}

/// One request; its reply as the service gave it ({"message": …}, {"choice": …}, {"ok": true}, or {"error": …}).
async fn ask(body: Value, timeout: Duration, stop: &(dyn Fn() -> bool + Sync)) -> Result<Value, AiError> {
    let Some(built_in) = BUILT_IN.get().filter(|_| installed()) else {
        return Err(AiError::BuiltIn("Murmur's own model isn't downloaded yet.".into()));
    };
    match built_in.service.ask_within(body, timeout, stop).await {
        Ok(reply) => {
            if reply["stats"].is_object() {
                *LAST_STATS.lock().unwrap() = Some(reply["stats"].clone());
            }
            Ok(reply)
        }
        Err(AskError::TimedOut) => Err(AiError::BuiltIn("Murmur's own model took too long to answer.".into())),
        Err(AskError::Stopped) => Err(AiError::BuiltIn("Stopped.".into())),
        Err(AskError::Failed(why)) => Err(AiError::BuiltIn(format!("Murmur's own model isn't answering: {why}"))),
    }
}

/// One chat turn: `body` is Ollama's /api/chat request (`ollama::body`), the reply is Ollama's ({"message": …}). A
/// tool call the model wrote badly is asked for again, sampling a little (0.4, then 0.7), as `ollama_post` does: at
/// temperature 0 the same reply would come back.
pub async fn chat(body: &mut Value, timeout: Duration, stop: &(dyn Fn() -> bool + Sync)) -> Result<Value, AiError> {
    body["op"] = json!("chat");
    if let Some(stable) = body["messages"][0]["content"].as_str().and_then(stable_part) {
        body["stable_system"] = json!(stable);
    }
    let mut attempt = 0;
    loop {
        let reply = ask(body.clone(), timeout, stop).await?;
        match reply["error"].as_str() {
            None => return Ok(reply),
            Some(error) if attempt < 2 && super::is_malformed_tool_call(error) => {
                attempt += 1;
                body["options"]["temperature"] = json!([0.0, 0.4, 0.7][attempt]);
            }
            Some(error) => return Err(AiError::BuiltIn(super::cut(error, 200))),
        }
    }
}

/// One of `options` for `field`, as a short constrained answer (Ollama's `format` with an enum).
pub async fn decide(system: &str, user: &str, field: &str, options: &[&str], timeout: Duration) -> Option<String> {
    let body = json!({"op": "decide", "system": system, "user": user, "field": field, "options": options, "max": 24});
    let reply = ask(body, timeout, &|| false).await.ok()?;
    reply["choice"].as_str().map(String::from)
}

/// Loads the model ahead of a command and reads these rules (saved, so no later command reads them again), on a
/// thread of its own. Nothing when the model isn't downloaded.
pub fn warm(system: Option<String>, tools: Value) {
    if !installed() {
        return;
    }
    std::thread::spawn(move || {
        let mut body = json!({"op": "warm"});
        if let Some(system) = system {
            if let Some(stable) = stable_part(&system) {
                body["stable_system"] = json!(stable);
            }
            body["system"] = json!(system);
            body["tools"] = tools;
        }
        let _ = super::blocking(ask(body, Duration::from_secs(600), &|| false));
    });
}

/// `warm` with the commands' rules and tools, as agent.rs sends them.
pub fn warm_for_commands() {
    use crate::commands::tools;
    warm(Some(format!("{}\n\nNow: .", tools::system_prompt())), json!(super::openai::tool_list(&tools::all())));
}

/// How much of Murmur's system message is the same every command: its rules, before the context it adds
/// (agent.rs: the rules, then "Now: …"), in characters. Their model state is then saved once and reused.
fn stable_part(system: &str) -> Option<usize> {
    system.find("\n\nNow: ").map(|bytes| system[..bytes].chars().count())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        for name in ["murmur-agent", "murmur-agent:v1", "murmur-agent:latest", "shubhama664/murmur-agent:v1", "Murmur-Agent"] {
            assert!(serves(name), "{name}");
        }
        for name in ["qwen3:4b", "murmur-agent:v2", "murmur-cleanup", "murmur-agent-x", ""] {
            assert!(!serves(name), "{name}");
        }
    }

    /// The engine counts the rules' length in characters as people see them (Swift's), this in Unicode scalars: the
    /// same number as long as the rules have no combining marks, joined emoji or Windows line endings.
    #[test]
    fn rules_count_the_same_in_swift() {
        let rules = crate::commands::tools::system_prompt();
        for c in rules.chars() {
            let code = c as u32;
            assert!(c != '\r' && code != 0x200D && !(0x0300..=0x036F).contains(&code) && !(0xFE00..=0xFE0F).contains(&code)
                    && !(0x1F3FB..=0x1F3FF).contains(&code) && !(0x1F1E6..=0x1F1FF).contains(&code),
                    "U+{code:04X} in the rules would be counted differently by the engine");
        }
    }

    /// With the real engine and model: `MURMUR_TEST_ENGINE` (murmur-engine) and `MURMUR_TEST_MODELS` (a folder holding
    /// the model under its name), and for the comparison Ollama running with `murmur-agent` (the same file). Real
    /// commands, with the rules and tools as agent.rs sends them, to Murmur's own model and to Ollama: the same tool
    /// calls must come back. `cargo test real_engine -- --ignored --nocapture`.
    #[test]
    #[ignore]
    fn real_engine_matches_ollama() {
        use crate::ai::{ollama, openai, Router, Turn};
        use crate::commands::tools;
        let engine = std::env::var("MURMUR_TEST_ENGINE").expect("MURMUR_TEST_ENGINE");
        let models = PathBuf::from(std::env::var("MURMUR_TEST_MODELS").expect("MURMUR_TEST_MODELS"));
        let log = std::env::temp_dir().join("murmur-agent-test.log");
        set_up(Launch { program: engine.into(), args: Vec::new(), env: Vec::new(), log: Some(log), background: false }, models);
        assert!(installed());
        let long = Duration::from_secs(1800);

        // A plain answer, and a choice.
        let reply = crate::ai::blocking(Router::BuiltIn.chat("Reply with OK.", &[Turn::User("OK?".into())], &[], long)).unwrap();
        println!("plain: {:?} {:?}", reply.text, take_stats());
        assert!(!reply.text.is_empty());
        let choice = crate::ai::blocking(Router::BuiltIn.choose(
            "Is this a command for the computer or text to type? Answer command or dictation.",
            "open notepad", "kind", &["command", "dictation"], long));
        println!("choice: {choice:?}");
        assert_eq!(choice.as_deref(), Some("command"));

        let rules = tools::system_prompt();
        let all = tools::all();
        let cases = [
            ("open notepad", "explorer"),
            ("set the volume to 30 percent", "chrome"),
            ("search the web for the weather in Bangalore tomorrow", "chrome"),
            ("take a screenshot", "Code"),
            ("open youtube and play lofi music", "explorer"),
            ("remember that my manager is Priya", "slack"),
        ];
        let compare = std::env::var("MURMUR_TEST_OLLAMA").is_ok();
        let mut different = 0;
        let mut stats = Value::Null;
        let count = std::env::var("MURMUR_TEST_CASES").ok().and_then(|n| n.parse().ok()).unwrap_or(cases.len());
        for (index, (say, front)) in cases.iter().take(count).enumerate() {
            let system = format!("{rules}\n\nNow: Monday, 14 December 2026, 10:{index:02}.\nFront app (where the user is): {front}.");
            let turns = [Turn::User(say.to_string())];
            let mut body = ollama::body(MODEL, &system, &turns, &all, Some(200));
            let started = std::time::Instant::now();
            let own = crate::ai::blocking(chat(&mut body.clone(), long, &|| false)).unwrap();
            // Name and arguments only (each also numbers its calls).
            let calls = |reply: &Value| -> Value {
                json!(reply["message"]["tool_calls"].as_array().cloned().unwrap_or_default().iter()
                    .map(|call| json!({"name": call["function"]["name"], "arguments": call["function"]["arguments"]}))
                    .collect::<Vec<_>>())
            };
            let own_calls = calls(&own);
            stats = take_stats().unwrap_or_default();
            println!("{say:?} → own {} s {} {}", started.elapsed().as_secs(), own_calls, stats);
            assert!(own_calls.as_array().is_some_and(|calls| !calls.is_empty()), "no tool call for {say:?}: {own}");
            let parsed = ollama::parse(&own);
            assert!(all.iter().any(|tool| tool.name == parsed.reply.calls[0].name), "a tool that isn't Murmur's");
            if compare {
                body["model"] = json!("murmur-agent:v1");
                let started = std::time::Instant::now();
                let theirs = crate::ai::blocking(crate::ai::post("http://127.0.0.1:11434/api/chat", &[], &body, long, "Ollama")).unwrap();
                let their_calls = calls(&theirs);
                let same = their_calls == own_calls;
                println!("    Ollama {} s {} {}", started.elapsed().as_secs(), their_calls, if same { "same" } else { "DIFFERENT" });
                different += usize::from(!same);
            }
        }
        // The rules were read once: the second command on reused them.
        assert!(stats["reused"].as_u64().unwrap_or(0) > 1000 || !stats["restored_from"].as_str().unwrap_or("").is_empty(), "{stats}");
        let _ = openai::tool_list(&all);
        stop();
        assert_eq!(different, 0, "Murmur's own model and Ollama chose differently");
    }

    #[test]
    fn stable() {
        assert_eq!(stable_part("Rules é\n\nNow: Monday."), Some(7));
        assert_eq!(stable_part("Rules only"), None);
    }
}
