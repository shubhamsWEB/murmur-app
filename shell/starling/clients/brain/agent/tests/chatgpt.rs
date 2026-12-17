//! providers/chatgpt.rs held to tests/fixtures/chatgpt.json (docs/starling-port/recorders/chatgpt.py): the helpers,
//! and the provider against an in-memory Codex, message for message. Plus ports of tests/test_chatgpt_provider.py:
//! finding a trusted CLI, and runs against tests/chatgpt_support/codex_stub.py (the Python tests' stand-in Codex CLI,
//! a real child process speaking the app-server protocol), including a session that plans through it.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use starling_brain::config::Config;
use starling_brain::providers::base::{Message, Provider, StreamChunk};
use starling_brain::providers::chatgpt::{self, BoxFut, ChatGPTProvider, RunOutput, Runner, Transport};
use starling_brain::types::Frame;
use futures_util::StreamExt;
use serde_json::{Map, Value, json};
use tokio::sync::mpsc;

/// The app-servers are shared process-wide and `close_all` stops every one: tests that run them take turns.
pub static SERIAL: std::sync::LazyLock<tokio::sync::Mutex<()>> = std::sync::LazyLock::new(Default::default);

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/chatgpt.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn msgs() -> Vec<Message> {
    vec![
        Message::system("SYSTEM PROMPT"),
        Message::user("Task: open a new Safari tab"),
    ]
}

fn frame() -> Frame {
    Frame::new(b"\xff\xd8jpeg".to_vec(), 64, 40, 0.0)
}

fn runner_of(rc: i32, stdout: &str, stderr: &str) -> Runner {
    let (o, e) = (stdout.to_string(), stderr.to_string());
    Arc::new(move |_argv: &[String]| {
        Some(RunOutput {
            returncode: rc,
            stdout: o.clone(),
            stderr: e.clone(),
        })
    })
}

#[test]
fn helpers_match_the_python() {
    let f = fixture();
    let h = &f["helpers"];
    for c in h["split_lines"].as_array().unwrap() {
        let raw = if c[0].is_null() { None } else { Some(&c[0]) };
        assert_eq!(json!(chatgpt::split_lines(raw)), c[1], "{}", c[0]);
    }
    assert_eq!(frame().data_url(), h["frame_data_url"].as_str().unwrap());
    for c in h["build_input"].as_array().unwrap() {
        let messages: Vec<Message> = c["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| Message::new(m[0].as_str().unwrap(), m[1].as_str().unwrap()))
            .collect();
        let images: Vec<Frame> = (0..c["images"].as_u64().unwrap()).map(|_| frame()).collect();
        let (ins, items) = chatgpt::build_input(&messages, &images);
        assert_eq!(ins, c["instructions"].as_str().unwrap());
        assert_eq!(Value::Array(items), c["items"]);
    }
    assert_eq!(chatgpt::tool_spec(), h["tool_spec"]);
    assert_eq!(*chatgpt::TOOL_PREAMBLE, h["preamble"].as_str().unwrap());
    for c in h["login_status"].as_array().unwrap() {
        let run: Runner = if c[0].is_null() {
            Arc::new(|_: &[String]| None)
        } else {
            runner_of(
                c[0].as_i64().unwrap() as i32,
                c[1].as_str().unwrap(),
                c[2].as_str().unwrap(),
            )
        };
        assert_eq!(chatgpt::login_status("/x/codex", &run), c[3].as_str().unwrap(), "{c}");
    }
    for c in h["features"].as_array().unwrap() {
        let run = runner_of(c[0].as_i64().unwrap() as i32, c[1].as_str().unwrap(), "");
        let got: Vec<String> = chatgpt::available_features("/x/codex", &run).into_iter().collect();
        assert_eq!(json!(got), c[2], "{c}");
    }
    for c in h["mcp_names"].as_array().unwrap() {
        let run: Runner = match c[0].as_str() {
            // Python's json.loads(None) is a TypeError: no list.
            None => runner_of(c[1].as_i64().unwrap() as i32, "\u{0}", ""),
            Some(out) => runner_of(c[1].as_i64().unwrap() as i32, out, ""),
        };
        let flags = vec!["--disable".to_string(), "plugins".to_string()];
        assert_eq!(json!(chatgpt::mcp_server_names("/x/codex", &run, &flags)), c[2], "{c}");
    }
    for c in h["launch_argv"].as_array().unwrap() {
        let features = c["features"].as_str().unwrap().to_string();
        let mcp = c["mcp"].as_str().map(str::to_string);
        let calls: Arc<Mutex<Vec<Vec<String>>>> = Arc::default();
        let log = calls.clone();
        let run: Runner = Arc::new(move |argv: &[String]| {
            log.lock().unwrap().push(argv.to_vec());
            if argv[1..3] == ["features", "list"] {
                return Some(RunOutput {
                    returncode: 0,
                    stdout: features.clone(),
                    stderr: String::new(),
                });
            }
            mcp.as_ref().map(|m| RunOutput {
                returncode: 0,
                stdout: m.clone(),
                stderr: String::new(),
            })
        });
        match chatgpt::launch_argv("/x/codex", &run) {
            Ok(argv) => {
                assert_eq!(json!(argv), c["argv"], "{c}");
                let disabled: Vec<String> = chatgpt::disabled_mcp_servers(&argv).into_iter().collect();
                assert_eq!(json!(disabled), c["disabled"]);
            }
            Err(e) => assert_eq!(e.message(), c["error"].as_str().unwrap(), "{c}"),
        }
        assert_eq!(json!(*calls.lock().unwrap()), c["calls"], "{c}");
    }
    for c in h["thread_params"].as_array().unwrap() {
        let mut p = ChatGPTProvider::new(c["model"].as_str().unwrap());
        p.workdir = c["workdir"].as_str().map(str::to_string);
        assert_eq!(p.name, c["name"].as_str().unwrap());
        p.effort = String::new();
        assert_eq!(p.thread_params("INS"), c["params"], "{c}");
    }
}

/// Codex on the other end of two channels (the Python tests' MemoryTransport and fake_codex).
struct Memory {
    sent: Mutex<Vec<Value>>,
    to_codex: mpsc::UnboundedSender<Value>,
    from_codex: tokio::sync::Mutex<mpsc::UnboundedReceiver<Option<Map<String, Value>>>>,
    push: mpsc::UnboundedSender<Option<Map<String, Value>>>,
}

impl Transport for Memory {
    fn send(&self, msg: Value) -> BoxFut<'_, Result<(), starling_brain::providers::ProviderError>> {
        self.sent.lock().unwrap().push(msg.clone());
        let _ = self.to_codex.send(msg);
        Box::pin(async { Ok(()) })
    }

    fn recv(&self) -> BoxFut<'_, Option<Map<String, Value>>> {
        Box::pin(async move { self.from_codex.lock().await.recv().await.flatten() })
    }

    fn close(&self) -> BoxFut<'_, ()> {
        let _ = self.push.send(None);
        Box::pin(async {})
    }
}

fn obj(v: &Value) -> Map<String, Value> {
    v.as_object().unwrap().clone()
}

async fn fake_codex(
    mut rx: mpsc::UnboundedReceiver<Value>,
    out: mpsc::UnboundedSender<Option<Map<String, Value>>>,
    turn: Vec<Value>,
    setup: Value,
) {
    let mut mcp_calls = 0usize;
    while let Some(msg) = rx.recv().await {
        let m = msg.get("method").and_then(Value::as_str).unwrap_or("").to_string();
        let rid = msg.get("id").cloned().unwrap_or(Value::Null);
        let reply = |result: Value| Some(obj(&json!({"id": rid, "result": result})));
        match m.as_str() {
            "initialize" => {
                let _ = out.send(reply(json!({})));
            }
            "account/read" => {
                let _ = out.send(reply(
                    setup
                        .get("account")
                        .cloned()
                        .unwrap_or(json!({"account": {"type": "chatgpt"}})),
                ));
            }
            "mcpServerStatus/list" => {
                let pages = setup
                    .get("mcp_pages")
                    .cloned()
                    .unwrap_or(json!([{"data": [], "nextCursor": null}]));
                let pages = pages.as_array().unwrap();
                let page = pages[mcp_calls.min(pages.len() - 1)].clone();
                mcp_calls += 1;
                let _ = out.send(reply(page));
            }
            "thread/start" => {
                let _ = out.send(reply(
                    setup.get("thread").cloned().unwrap_or(json!({"thread": {"id": "T"}})),
                ));
            }
            "turn/start" => {
                let _ = out.send(reply(json!({"turn": {"id": "U", "status": "inProgress", "items": []}})));
                for x in &turn {
                    let _ = out.send(Some(obj(x)));
                }
            }
            "turn/interrupt" => {
                let _ = out.send(reply(json!({})));
            }
            _ => {}
        }
    }
}

#[tokio::test]
async fn conversations_with_an_in_memory_codex_match_the_python() {
    let _serial = SERIAL.lock().await;
    let f = fixture();
    for (i, c) in f["conversations"].as_array().unwrap().iter().enumerate() {
        let (to_tx, to_rx) = mpsc::unbounded_channel();
        let (out_tx, out_rx) = mpsc::unbounded_channel();
        let t = Arc::new(Memory {
            sent: Mutex::default(),
            to_codex: to_tx,
            from_codex: tokio::sync::Mutex::new(out_rx),
            push: out_tx.clone(),
        });
        let peer = tokio::spawn(fake_codex(
            to_rx,
            out_tx,
            c["turn"].as_array().unwrap().clone(),
            c["setup"].clone(),
        ));
        let mut argv = vec!["codex".to_string(), "app-server".to_string(), format!("case-{i}")];
        argv.truncate(2);
        for n in c["disabled"].as_array().unwrap() {
            argv.push("-c".into());
            argv.push(format!("mcp_servers.{}.enabled=false", n.as_str().unwrap()));
        }
        let tt = t.clone();
        let mut p = ChatGPTProvider::new("").with_argv(argv);
        p.factory = Some(Arc::new(move |_argv, _cwd| tt.clone() as Arc<dyn Transport>));
        p.turn_timeout_s = 2.0;
        let messages = msgs();
        let images = vec![frame()];
        let mut chunks = vec![];
        let mut error = Value::Null;
        {
            let mut s = p.stream(&messages, &images, &[], 800);
            while let Some(item) = s.next().await {
                match item {
                    Ok(StreamChunk::Delta(d)) => chunks.push(json!([d.text, d.offset, d.attempt])),
                    Ok(StreamChunk::Text(t)) => chunks.push(json!([t, null, null])),
                    Err(e) => {
                        error = json!(e.message());
                        break;
                    }
                }
            }
        }
        tokio::time::sleep(Duration::from_millis(50)).await; // the fire-and-forget interrupt
        peer.abort();
        chatgpt::close_all().await;
        assert_eq!(json!(chunks), c["chunks"], "case {i}: {}", c["turn"]);
        assert_eq!(error, c["error"], "case {i}");
        let sent = Value::Array(t.sent.lock().unwrap().clone());
        assert_eq!(sent, c["sent"], "case {i}");
        let timing = p.timing().unwrap();
        assert_eq!(
            json!([timing.input_tokens, timing.output_tokens]),
            c["tokens"],
            "case {i}"
        );
    }
}

#[test]
fn chatgpt_needs_no_api_key_and_no_model() {
    use starling_brain::providers::{Built, build};
    assert!(starling_brain::cli::key_vendor("chatgpt:").is_none());
    assert!(starling_brain::cli::key_vendor("codex:gpt-5").is_none());
    let cfg = Config {
        codex_bin: "/nonexistent/codex".into(),
        ..Config::default()
    };
    let Ok(Built::ChatGPT(p)) = build("chatgpt:", Some(&cfg)) else {
        panic!()
    };
    assert_eq!(p.name, "chatgpt:default");
    assert!(p.codex_bin.is_none());
    assert_eq!(p.coordinate_space().as_deref(), Some("pixels"));
    let Ok(Built::ChatGPT(p)) = build("chatgpt:some-model", Some(&Config::default())) else {
        panic!()
    };
    assert_eq!(p.name, "chatgpt:some-model");
}

#[tokio::test]
async fn a_missing_cli_fails_with_plain_words() {
    let cfg = Config {
        codex_bin: "/nonexistent/codex".into(),
        ..Config::default()
    };
    let p = starling_brain::providers::get_provider("chatgpt:", Some(&cfg)).unwrap();
    let messages = msgs();
    let mut s = p.stream(&messages, &[], &[], 800);
    let e = s.next().await.unwrap().unwrap_err();
    let want = if cfg!(unix) {
        "could not find a trusted Codex CLI"
    } else {
        "ownership checks"
    };
    assert!(e.message().contains(want), "{}", e.message());
    // The warm-up fails the same way, quietly for the session.
    assert!(p.warm().await.is_err());
}

#[cfg(unix)]
mod posix {
    use super::*;
    use starling_brain::config::Env;
    use std::os::unix::fs::PermissionsExt;
    use std::path::{Path, PathBuf};

    pub fn temp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("ffb-chatgpt-{}-{tag}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o755)).unwrap();
        d
    }

    pub fn make_exe(path: &Path, mode: u32) -> PathBuf {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::set_permissions(path.parent().unwrap(), std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::write(path, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
        path.to_path_buf()
    }

    fn env(pairs: &[(&str, &str)]) -> Env {
        Env::from_pairs(pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())))
    }

    #[test]
    fn find_codex_uses_trusted_folders_and_never_installs() {
        let tmp = temp("find");
        let home = tmp.join("home");
        let exe = make_exe(&home.join(".local/bin/codex"), 0o755);
        let s = exe.to_string_lossy().to_string();
        assert_eq!(
            chatgpt::find_codex(None, &env(&[("PATH", "/usr/bin:/bin")]), &home),
            Some(s.clone())
        );
        assert_eq!(
            chatgpt::find_codex(None, &env(&[("PATH", "/usr/bin")]), &tmp.join("nobody")),
            None
        );
        assert_eq!(chatgpt::find_codex(Some(&s), &env(&[]), &home), Some(s.clone()));
        let missing = tmp.join("missing").to_string_lossy().to_string();
        assert_eq!(chatgpt::find_codex(Some(&missing), &env(&[]), &home), None);
        assert_eq!(
            chatgpt::find_codex(None, &env(&[("STARLING_CODEX_BIN", &s)]), &tmp.join("x")),
            Some(s.clone())
        );
        // A relative explicit choice is refused.
        assert_eq!(chatgpt::find_codex(Some("codex"), &env(&[]), &tmp.join("nobody")), None);
        assert_eq!(
            chatgpt::find_codex(Some("./codex"), &env(&[]), &tmp.join("nobody")),
            None
        );
        // Usual install folders win over earlier PATH folders.
        let shadow = make_exe(&tmp.join("early/codex"), 0o755);
        let path = shadow.parent().unwrap().to_string_lossy().to_string();
        assert_eq!(chatgpt::find_codex(None, &env(&[("PATH", &path)]), &home), Some(s));
        // Relative, empty and current-folder PATH entries never run.
        let nobody = tmp.join("nobody");
        for p in [".", "", ":", "./", "work", "bin:."] {
            assert_eq!(chatgpt::find_codex(None, &env(&[("PATH", p)]), &nobody), None, "{p}");
        }
        let other = make_exe(&tmp.join("tools/codex"), 0o755);
        let path = format!(".:{}", other.parent().unwrap().display());
        assert_eq!(
            chatgpt::find_codex(None, &env(&[("PATH", &path)]), &nobody),
            Some(other.to_string_lossy().to_string())
        );
    }

    #[test]
    fn a_codex_others_can_replace_is_refused() {
        let tmp = temp("replace");
        let file = make_exe(&tmp.join("a/codex"), 0o757);
        assert_eq!(chatgpt::trusted_executable(&file), None);
        let folder = make_exe(&tmp.join("b/codex"), 0o755);
        std::fs::set_permissions(folder.parent().unwrap(), std::fs::Permissions::from_mode(0o777)).unwrap();
        assert_eq!(chatgpt::trusted_executable(&folder), None);
        let target = make_exe(&tmp.join("shared/codex.js"), 0o755);
        std::fs::set_permissions(target.parent().unwrap(), std::fs::Permissions::from_mode(0o777)).unwrap();
        std::fs::create_dir_all(tmp.join("c")).unwrap();
        std::os::unix::fs::symlink(&target, tmp.join("c/codex")).unwrap();
        assert_eq!(chatgpt::trusted_executable(&tmp.join("c/codex")), None);
        let good = make_exe(&tmp.join("d/codex"), 0o755);
        std::fs::create_dir_all(tmp.join("e")).unwrap();
        std::os::unix::fs::symlink(&good, tmp.join("e/codex")).unwrap();
        // the path found is kept, not its target
        assert_eq!(
            chatgpt::trusted_executable(&tmp.join("e/codex")),
            Some(tmp.join("e/codex").to_string_lossy().to_string())
        );
        for d in ["a", "b", "shared"] {
            let _ = std::fs::set_permissions(tmp.join(d), std::fs::Permissions::from_mode(0o755));
        }
    }

    #[test]
    fn codex_gets_a_trimmed_environment() {
        let tmp = temp("env");
        let exe = make_exe(&tmp.join("bin/codex"), 0o755);
        let e = env(&[
            ("OPENAI_API_KEY", "sk-test"),
            ("STARLING_APP_KEYS", "OPENAI_API_KEY"),
            ("HOME", "/home/x"),
            ("LC_ALL", "C"),
            ("PATH", "/nonsense"),
            ("HTTPS_PROXY", "http://p"),
        ]);
        let out = chatgpt::child_env(&exe.to_string_lossy(), &e, &tmp.join("home"));
        let names: Vec<&str> = out.iter().map(|(k, _)| k.as_str()).collect();
        assert!(names.contains(&"HOME") && names.contains(&"LC_ALL") && names.contains(&"HTTPS_PROXY"));
        assert!(!names.contains(&"OPENAI_API_KEY") && !names.contains(&"STARLING_APP_KEYS"));
        let path = &out.iter().find(|(k, _)| k == "PATH").unwrap().1;
        assert!(path.split(':').all(|d| Path::new(d).is_absolute()), "{path}");
        assert!(
            path.starts_with(&tmp.join("bin").to_string_lossy().to_string()),
            "{path}"
        );
        assert!(!path.contains("/nonsense"));
    }

    /// The stub `codex` (tests/chatgpt_support/codex_stub.py run by python3) and its JSONL log.
    pub struct Stub {
        pub exe: String,
        pub log: PathBuf,
        pub home: PathBuf,
        settings: PathBuf,
    }

    impl Stub {
        pub fn new(tag: &str) -> Option<Stub> {
            let python = [
                "/usr/bin/python3",
                "/usr/local/bin/python3",
                "/opt/homebrew/bin/python3",
            ]
            .into_iter()
            .find(|p| Path::new(p).exists())?;
            let home = temp(tag);
            let stub = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/chatgpt_support/codex_stub.py");
            let settings = home.join("stub-settings.json");
            let log = home.join("codex.jsonl");
            let exe = home.join("bin/codex");
            std::fs::create_dir_all(exe.parent().unwrap()).unwrap();
            std::fs::write(
                &exe,
                format!(
                    "#!{python}\nimport json, os, runpy\nos.environ.update(json.load(open({:?}, encoding='utf-8')))\n\
                     runpy.run_path({:?}, run_name='__main__')\n",
                    settings.to_string_lossy(),
                    stub.to_string_lossy()
                ),
            )
            .unwrap();
            std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).unwrap();
            let s = Stub {
                exe: exe.to_string_lossy().into(),
                log,
                home,
                settings,
            };
            s.mode("lines");
            Some(s)
        }

        pub fn mode(&self, m: &str) {
            let v = json!({"CODEX_STUB_LOG": self.log.to_string_lossy(), "CODEX_STUB_MODE": m});
            std::fs::write(&self.settings, v.to_string()).unwrap();
        }

        pub fn entries(&self) -> Vec<Value> {
            std::fs::read_to_string(&self.log)
                .unwrap_or_default()
                .lines()
                .map(|l| serde_json::from_str(l).unwrap())
                .collect()
        }

        pub fn config(&self) -> Config {
            Config {
                provider: "chatgpt:".into(),
                codex_bin: self.exe.clone(),
                data_dir: self.home.join("data").to_string_lossy().into(),
                ..Config::default()
            }
        }

        pub fn provider(&self) -> Arc<dyn Provider> {
            starling_brain::providers::get_provider("chatgpt:", Some(&self.config())).unwrap()
        }
    }

    pub async fn collect(p: &dyn Provider) -> Result<String, String> {
        let messages = msgs();
        let images = vec![frame()];
        let mut s = p.stream(&messages, &images, &[], 800);
        let mut out = String::new();
        while let Some(item) = s.next().await {
            match item {
                Ok(c) => out.push_str(c.text()),
                Err(e) => return Err(e.message()),
            }
        }
        Ok(out)
    }

    #[tokio::test]
    async fn the_stub_process_round_trip_is_locked_down_on_the_wire() {
        let _serial = SERIAL.lock().await;
        let Some(stub) = Stub::new("round") else { return };
        let p = stub.provider();
        let out = collect(&*p).await;
        chatgpt::close_all().await;
        assert_eq!(out.unwrap(), "press cmd+t\ndone \"opened a new Safari tab\"\n");
        let t = p.timing().unwrap();
        assert_eq!((t.input_tokens, t.output_tokens), (Some(1200), Some(30)));
        let entries = stub.entries();
        let argvs: Vec<Value> = entries.iter().filter_map(|e| e.get("argv").cloned()).collect();
        assert!(argvs.contains(&json!(["features", "list"])));
        assert!(
            !argvs
                .iter()
                .any(|a| a.as_array().unwrap().starts_with(&[json!("login")]))
        );
        let sent: Vec<Value> = entries.iter().filter_map(|e| e.get("in").cloned()).collect();
        let methods: Vec<Value> = sent
            .iter()
            .map(|m| m.get("method").cloned().unwrap_or(Value::Null))
            .collect();
        assert_eq!(
            methods[..6],
            [
                json!("initialize"),
                json!("initialized"),
                json!("account/read"),
                json!("mcpServerStatus/list"),
                json!("mcpServerStatus/list"),
                json!("thread/start")
            ]
        );
        let start = &sent[5]["params"];
        let cwd = stub.home.join("data/chatgpt-workdir");
        assert_eq!(start["cwd"], json!(cwd.to_string_lossy()));
        let mode = std::fs::metadata(&cwd).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o700);
        assert!(std::fs::read_dir(&cwd).unwrap().next().is_none());
        for e in entries.iter().filter(|e| e.get("argv").is_some()) {
            let env: Vec<&str> = e["env"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| v.as_str().unwrap())
                .collect();
            assert!(!env.iter().any(|k| k.ends_with("_API_KEY")), "{env:?}");
        }
    }

    #[tokio::test]
    async fn the_stub_in_its_other_modes() {
        let _serial = SERIAL.lock().await;
        let Some(stub) = Stub::new("modes") else { return };
        for (mode, want) in [
            (
                "signed-out",
                Err("the Codex CLI is not signed in. Run `codex login`".to_string()),
            ),
            ("shell", Err("commandExecution".to_string())),
            ("text", Ok("press cmd+t\ndone \"typed as text\"\n".to_string())),
            ("mcp-list-fails", Err("could not list Codex MCP servers".to_string())),
            ("mcp-list-garbage", Err("could not list Codex MCP servers".to_string())),
            ("mcp-still-on", Err("'plugin-server' is still on".to_string())),
            (
                "mcp-status-unsupported",
                Err("could not confirm that Codex MCP servers are off".to_string()),
            ),
        ] {
            stub.mode(mode);
            let got = collect(&*stub.provider()).await;
            chatgpt::close_all().await;
            match (got, want) {
                (Ok(g), Ok(w)) => assert_eq!(g, w, "{mode}"),
                (Err(g), Err(w)) => assert!(g.contains(&w), "{mode}: {g}"),
                (g, w) => panic!("{mode}: {g:?} vs {w:?}"),
            }
        }
        stub.mode("hang");
        let cfg = stub.config();
        let Ok(starling_brain::providers::Built::ChatGPT(mut p)) =
            starling_brain::providers::build("chatgpt:", Some(&cfg))
        else {
            panic!()
        };
        p.turn_timeout_s = 0.5;
        let e = collect(&p).await.unwrap_err();
        assert!(e.contains("longer than"), "{e}");
        tokio::time::sleep(Duration::from_millis(300)).await;
        chatgpt::close_all().await;
        assert!(stub.entries().iter().any(|e| e["in"]["method"] == "turn/interrupt"));
    }

    #[tokio::test]
    async fn one_codex_process_serves_many_turns_and_the_warm_up_starts_it() {
        let _serial = SERIAL.lock().await;
        let Some(stub) = Stub::new("many") else { return };
        let p = stub.provider();
        p.warm().await.unwrap();
        for _ in 0..3 {
            assert!(collect(&*p).await.is_ok());
        }
        chatgpt::close_all().await;
        let servers = stub
            .entries()
            .iter()
            .filter(|e| e["argv"].get(0) == Some(&json!("app-server")))
            .count();
        assert_eq!(servers, 1);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_session_plans_through_the_stub_to_a_dry_run_action() {
        let _serial = SERIAL.lock().await;
        use starling_brain::server::dispatch::loop_factory;
        use starling_brain::server::session::{Incoming, Outgoing, Session, SessionEnv};
        let Some(stub) = Stub::new("session") else { return };
        let cfg = Config {
            decider: "local".into(),
            ..stub.config()
        };
        let (tx, mut rx) = mpsc::unbounded_channel();
        let s = Session::new(
            cfg,
            Some(tx),
            SessionEnv {
                brain: Some(loop_factory(None)),
                ..SessionEnv::default()
            },
        );
        s.create(
            json!({"mode": "dry-run", "modes": ["dry-run", "background", "drive"], "target_app": "FixtureApp"})
                .as_object()
                .unwrap(),
        )
        .await
        .unwrap();
        let img = starling_brain::capture::gate::Image::new(
            starling_brain::capture::gate::Mode::Rgb,
            1280,
            800,
            &[255, 255, 255],
        );
        let mut msg = vec![1u8];
        msg.extend_from_slice(&0.5f64.to_be_bytes());
        msg.extend_from_slice(&1u32.to_be_bytes());
        msg.extend_from_slice(&starling_brain::capture::gate::encode_jpeg(&img, 75).unwrap());
        s.receive(Incoming::Binary(msg)).await.unwrap();
        s.receive(Incoming::Text(
            json!({"type": "input.text.append", "data": {"text": "open a new Safari tab"}}).to_string(),
        ))
        .await
        .unwrap();
        let mut lines = vec![];
        let mut last = Value::Null;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        while tokio::time::Instant::now() < deadline {
            let Ok(Some(Outgoing::Text(t))) = tokio::time::timeout_at(deadline, rx.recv()).await else {
                break;
            };
            let e: Value = serde_json::from_str(&t).unwrap();
            let d = e["data"].clone();
            match e["type"].as_str().unwrap() {
                "computer.commands" => {
                    for c in d["cmds"].as_array().unwrap() {
                        lines.push(c["line"].clone());
                        let r = json!({"type": "computer.command.results", "data": {"results": [{"cmd_id": c["cmd_id"], "at": 1, "ok": true}]}});
                        s.receive(Incoming::Text(r.to_string())).await.unwrap();
                    }
                }
                "error" => panic!("{d}"),
                "task.updated" if ["done", "stopped"].contains(&d["state"].as_str().unwrap_or("")) => {
                    last = d;
                    break;
                }
                _ => {}
            }
        }
        s.close().await;
        chatgpt::close_all().await;
        assert_eq!(last["state"], "done", "{last}");
        assert_eq!(lines, [json!("press cmd+t"), json!("done \"opened a new Safari tab\"")]);
    }
}
