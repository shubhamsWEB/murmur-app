//! The session-level tests of Starling's tests/test_live.py (Starling @ e369e3e, MIT): a real `server::session::Session`
//! with Live started by `live::start::session_factory` (the Python's `live_start`) over the fake backend. live.start
//! and Esc twice through the protocol with mic audio routed to the agent, a provider disconnect releasing the session
//! for a restart, a late disconnect cleanup that must not turn off the replacement, scripted models' dry-run rule, a
//! missing key keeping the session available, and startup errors closing the backend and hiding secrets and proxy
//! passwords.

use std::sync::{Arc, Mutex};

use starling_brain::config::Config;
use starling_brain::live::agent::{LiveAgent, LiveHost};
use starling_brain::live::base::{BoxFut, Frame as LiveFrame, LiveBackend, LiveEvent, LiveEvents, PyErr, ToolSpec};
use starling_brain::live::fake::FakeLiveBackend;
use starling_brain::live::start::{BackendMaker, default_backend_maker, session_factory_observed};
use starling_brain::server::session::{Incoming, Outgoing, Session, SessionEnv};
use starling_brain::types::Frame;
use serde_json::{Value, json};
use tokio::sync::{Notify, mpsc};

fn tone(seconds: f64) -> Vec<u8> {
    let n = (seconds * 24000.0) as usize;
    (0..n)
        .flat_map(|i| {
            let v = (0.3 * 32767.0 * (2.0 * std::f64::consts::PI * 440.0 * i as f64 / 24000.0).sin()) as i16;
            v.to_le_bytes()
        })
        .collect()
}

/// A backend around the fake one: counts closes, and can fail connect / close or hold close until released.
struct Wrapped {
    inner: Arc<FakeLiveBackend>,
    connect_error: Option<PyErr>,
    close_error: Option<PyErr>,
    hold_close: Option<Arc<(Notify, Notify)>>,
    closes: Arc<Mutex<u32>>,
}

impl LiveBackend for Wrapped {
    fn name(&self) -> String {
        self.inner.name()
    }
    fn model(&self) -> String {
        self.inner.model()
    }
    fn max_fps(&self) -> f64 {
        self.inner.max_fps()
    }
    fn audio_rate(&self) -> i64 {
        self.inner.audio_rate()
    }
    fn prefers_crops(&self) -> bool {
        self.inner.prefers_crops()
    }
    fn frames_sent(&self) -> i64 {
        self.inner.frames_sent()
    }
    fn reconnects(&self) -> i64 {
        self.inner.reconnects()
    }
    fn connect<'a>(&'a self, system: &'a str, tools: &'a [ToolSpec]) -> BoxFut<'a, Result<(), PyErr>> {
        match &self.connect_error {
            Some(e) => {
                let e = e.clone();
                Box::pin(async move { Err(e) })
            }
            None => self.inner.connect(system, tools),
        }
    }
    fn send_audio<'a>(&'a self, pcm: &'a [u8], rate: i64) -> BoxFut<'a, Result<(), PyErr>> {
        self.inner.send_audio(pcm, rate)
    }
    fn send_frame<'a>(&'a self, frame: &'a LiveFrame, note: &'a str) -> BoxFut<'a, Result<bool, PyErr>> {
        self.inner.send_frame(frame, note)
    }
    fn send_text<'a>(&'a self, text: &'a str) -> BoxFut<'a, Result<(), PyErr>> {
        self.inner.send_text(text)
    }
    fn send_tool_result<'a>(
        &'a self,
        call_id: &'a str,
        name: &'a str,
        result: &'a Value,
    ) -> BoxFut<'a, Result<(), PyErr>> {
        self.inner.send_tool_result(call_id, name, result)
    }
    fn events(self: Arc<Self>) -> LiveEvents {
        self.inner.clone().events()
    }
    fn close(&self) -> BoxFut<'_, Result<(), PyErr>> {
        Box::pin(async move {
            *self.closes.lock().unwrap() += 1;
            if let Some(h) = &self.hold_close {
                h.0.notify_one(); // closing
                h.1.notified().await; // release
            }
            match &self.close_error {
                Some(e) => Err(e.clone()),
                None => self.inner.close().await,
            }
        })
    }
}

#[derive(Default)]
struct Made {
    agents: Vec<Arc<LiveAgent>>,
    backends: Vec<Arc<FakeLiveBackend>>,
    closes: Vec<Arc<Mutex<u32>>>,
}

#[derive(Clone, Default)]
struct Opts {
    connect_error: Option<PyErr>,
    close_error: Option<PyErr>,
    hold_first_close: Option<Arc<(Notify, Notify)>>,
}

/// `local_session()`: the Python's test config, a frame in the ring, Live made by the session factory; every
/// backend and agent it makes is kept.
fn session(opts: Opts) -> (Session, mpsc::UnboundedReceiver<Outgoing>, Arc<Mutex<Made>>) {
    let cfg = Config {
        provider: "fake:scripted".into(),
        decider: "local".into(),
        grounder: String::new(),
        live_provider: "fake:fixture".into(),
        ..Config::default()
    };
    let made = Arc::new(Mutex::new(Made::default()));
    let m = made.clone();
    let make: BackendMaker = Arc::new(move |spec, cfg| {
        let real = default_backend_maker()(spec, cfg)?;
        if !spec.starts_with("fake") {
            return Ok(real);
        }
        let inner = Arc::new(starling_brain::live::fake::create(
            spec.split_once(':').map_or("", |s| s.1),
            cfg.live_silence_ms,
        ));
        let closes = Arc::new(Mutex::new(0));
        let mut made = m.lock().unwrap();
        let hold = if made.backends.is_empty() {
            opts.hold_first_close.clone()
        } else {
            None
        };
        made.backends.push(inner.clone());
        made.closes.push(closes.clone());
        Ok(Arc::new(Wrapped {
            inner,
            connect_error: opts.connect_error.clone(),
            close_error: opts.close_error.clone(),
            hold_close: hold,
            closes,
        }) as Arc<dyn LiveBackend>)
    });
    let m = made.clone();
    let factory = session_factory_observed(
        make,
        Arc::new(move |a: &Arc<LiveAgent>| m.lock().unwrap().agents.push(a.clone())),
    );
    let env = SessionEnv {
        live: Some(factory),
        ..SessionEnv::default()
    };
    let (tx, rx) = mpsc::unbounded_channel();
    let s = Session::new(cfg, Some(tx), env);
    s.ring().push(
        Frame::new(vec![0xff, 0xd8, 0xff, 0xd9], 1280, 831, s.clock().now()),
        None,
    );
    (s, rx, made)
}

fn events(rx: &mut mpsc::UnboundedReceiver<Outgoing>) -> Vec<(String, Value)> {
    let mut out = vec![];
    while let Ok(m) = rx.try_recv() {
        if let Outgoing::Text(t) = m {
            let v: Value = serde_json::from_str(&t).unwrap();
            out.push((v["type"].as_str().unwrap().to_string(), v["data"].clone()));
        }
    }
    out
}

fn states(ev: &[(String, Value)]) -> Vec<Value> {
    ev.iter()
        .filter(|(k, _)| k == "live.state")
        .map(|(_, d)| d.clone())
        .collect()
}

async fn receive(s: &Session, kind: &str, data: Value) {
    s.receive(Incoming::Text(json!({"type": kind, "data": data}).to_string()))
        .await
        .unwrap();
}

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap()
}

fn live_now(s: &Session, made: &Arc<Mutex<Made>>) -> Option<Arc<LiveAgent>> {
    made.lock()
        .unwrap()
        .agents
        .iter()
        .rev()
        .find(|a| s.is_live(a.id))
        .cloned()
}

#[test]
fn test_live_protocol_events_route_audio_and_stop() {
    rt().block_on(async {
        let (s, mut rx, made) = session(Opts::default());
        receive(&s, "live.start", json!({})).await;
        let agent = live_now(&s, &made).expect("live");
        let mut media = vec![2u8];
        media.extend([0u8; 12]);
        media.extend(tone(0.04));
        s.media(&media).unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        let heard = agent.state().metrics.audio_s;
        receive(
            &s,
            "computer.input.nack",
            json!({"scope": "escape", "cmd_ids": [], "released": []}),
        )
        .await;
        assert!(heard > 0.0);
        assert_eq!(s.with_state(|st| st.audio.len()), 0); // live audio is not buffered for push-to-talk
        assert!(live_now(&s, &made).is_none()); // Esc twice ends the live session
        assert_eq!(states(&events(&mut rx)).len(), 2);
        s.close().await;
    });
}

#[test]
fn test_provider_disconnect_releases_live_session_for_restart() {
    rt().block_on(async {
        let (s, mut rx, made) = session(Opts::default());
        s.live_start(None, false).await.unwrap();
        let old = live_now(&s, &made).unwrap();
        made.lock().unwrap().backends[0].put(LiveEvent::new("closed"));
        tokio::time::timeout(std::time::Duration::from_secs(2), old.wait_events_loop())
            .await
            .unwrap();
        assert!(live_now(&s, &made).is_none());
        assert!(old.loops_done());
        assert_eq!(*made.lock().unwrap().closes[0].lock().unwrap(), 1);
        s.live_stop(true, false).await; // A late client stop must not notify twice.
        s.live_start(None, false).await.unwrap();
        let new = live_now(&s, &made).unwrap();
        assert!(!Arc::ptr_eq(&new, &old));
        let st = states(&events(&mut rx));
        assert_eq!(
            st.iter().map(|d| d["on"].clone()).collect::<Vec<_>>(),
            [json!(true), json!(false), json!(true)]
        );
        assert_eq!(st[1]["error"], "live session closed");
        s.live_stop(true, false).await;
    });
}

#[test]
fn test_late_disconnect_cleanup_does_not_turn_off_replacement() {
    rt().block_on(async {
        let hold = Arc::new((Notify::new(), Notify::new()));
        let (s, mut rx, made) = session(Opts {
            hold_first_close: Some(hold.clone()),
            ..Opts::default()
        });
        s.live_start(None, false).await.unwrap();
        let old = live_now(&s, &made).unwrap();
        made.lock().unwrap().backends[0].put(LiveEvent::new("closed"));
        tokio::time::timeout(std::time::Duration::from_secs(2), hold.0.notified())
            .await
            .unwrap();
        s.live_stop(true, false).await;
        s.live_start(None, false).await.unwrap();
        let replacement = live_now(&s, &made).unwrap();
        hold.1.notify_one();
        tokio::time::timeout(std::time::Duration::from_secs(2), old.wait_events_loop())
            .await
            .unwrap();
        assert!(!Arc::ptr_eq(&replacement, &old));
        assert!(s.is_live(replacement.id));
        let on: Vec<Value> = states(&events(&mut rx)).iter().map(|d| d["on"].clone()).collect();
        assert_eq!(on.last(), Some(&json!(true)));
        assert!(on.iter().filter(|v| **v == json!(false)).count() <= 1, "{on:?}");
        s.live_stop(true, false).await;
    });
}

#[test]
fn test_scripted_models_need_dry_run_or_a_declared_target_app() {
    rt().block_on(async {
        let (s, _rx, _made) = session(Opts::default());
        s.with_state(|st| {
            st.modes = ["dry-run", "background", "drive"]
                .iter()
                .map(|m| m.to_string())
                .collect();
            st.mode = "background".into();
        });
        let dry = s.scripted_ok("dry-run");
        let bg_no_target = s.scripted_ok("background");
        s.live_start(None, false).await.unwrap();
        let act = s.live_act(vec!["press enter".into()]).await.unwrap();
        s.with_state(|st| st.target_app = Some("FixtureApp".into()));
        let bg_target = s.scripted_ok("background");
        s.with_state(|st| st.consent = true);
        let drive_target = s.scripted_ok("drive");
        s.live_stop(true, false).await;
        assert!(dry && !bg_no_target && bg_target && !drive_target);
        assert!(act[0].starts_with("denied"), "{act:?}");
    });
}

#[test]
fn test_live_missing_key_keeps_session_available_for_retry() {
    if ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
        .iter()
        .any(|k| std::env::var_os(k).is_some())
    {
        return; // the test needs neither key set
    }
    rt().block_on(async {
        let (s, mut rx, made) = session(Opts::default());
        let spec = "gemini-live:gemini-4-live";
        receive(&s, "live.start", json!({"provider": spec})).await;
        assert!(live_now(&s, &made).is_none());
        let st = states(&events(&mut rx));
        let last = st.last().unwrap();
        assert_eq!(last["on"], json!(false));
        assert_eq!(last["provider"], spec);
        assert!(last["error"].as_str().unwrap().contains("GEMINI_API_KEY"), "{last}");
        receive(&s, "live.start", json!({})).await;
        assert!(live_now(&s, &made).is_some());
        s.close().await;
    });
}

/// test_live_connection_failure_closes_backend_and_redacts_error and
/// test_live_start_error_hides_proxy_passwords_with_slash_or_at (one test: they set environment variables).
#[test]
fn test_live_start_errors_close_the_backend_and_hide_secrets() {
    let secret = "synthetic-proxy-token";
    // SAFETY: this test binary's other tests read none of these variables.
    unsafe { std::env::set_var("TEST_PROXY_TOKEN", secret) };
    rt().block_on(async {
        let error = PyErr::new(
            "ImportError",
            format!("python-socks required for socks5://user:proxy-pass@localhost\n{secret}"),
        );
        let (s, mut rx, made) = session(Opts {
            connect_error: Some(error),
            close_error: Some(PyErr::new("RuntimeError", "cleanup failed")),
            ..Opts::default()
        });
        receive(&s, "live.start", json!({})).await;
        assert_eq!(*made.lock().unwrap().closes[0].lock().unwrap(), 1);
        assert!(live_now(&s, &made).is_none());
        let shown = states(&events(&mut rx)).last().unwrap()["error"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(
            shown.contains("python-socks") && !shown.contains(secret) && !shown.contains("proxy-pass"),
            "{shown}"
        );
        s.close().await;
    });
    unsafe { std::env::remove_var("TEST_PROXY_TOKEN") };

    for password in ["ab/Pr0xyS3cretPw", "ab@Pr0xyS3cretPw", "ab/c@Pr0xy:S3cret"] {
        let quoted: String = password
            .bytes()
            .map(|b| {
                if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
                    (b as char).to_string()
                } else {
                    format!("%{b:02X}")
                }
            })
            .collect();
        unsafe { std::env::set_var("SOCKS_PROXY", format!("socks5://user:{quoted}@127.0.0.1:9")) };
        let url = format!("socks5://user:{password}@127.0.0.1:9");
        let error = PyErr::new(
            "ValueError",
            format!("InvalidProxy: {url} (password {password} rejected)"),
        );
        let shown = rt().block_on(async {
            let (s, mut rx, made) = session(Opts {
                connect_error: Some(error),
                ..Opts::default()
            });
            receive(&s, "live.start", json!({})).await;
            assert!(live_now(&s, &made).is_none());
            let shown = states(&events(&mut rx)).last().unwrap()["error"]
                .as_str()
                .unwrap()
                .to_string();
            s.close().await;
            shown
        });
        unsafe { std::env::remove_var("SOCKS_PROXY") };
        assert!(
            shown.contains("InvalidProxy") && shown.contains("127.0.0.1:9"),
            "{shown}"
        );
        assert!(!shown.contains("Pr0xy") && !shown.contains("S3cret"), "{shown}");
    }
}

#[test]
fn live_starts_without_an_app_factory() {
    // SessionEnv.live unset: the session builds the agent itself (live::start::session_factory), as the Python does.
    rt().block_on(async {
        let cfg = Config {
            provider: "fake:scripted".into(),
            decider: "local".into(),
            grounder: String::new(),
            live_provider: "fake:fixture".into(),
            ..Config::default()
        };
        let (tx, mut rx) = mpsc::unbounded_channel();
        let s = Session::new(cfg, Some(tx), SessionEnv::default());
        receive(&s, "live.start", json!({})).await;
        let st = states(&events(&mut rx));
        assert_eq!(st.len(), 1);
        assert_eq!(st[0]["on"], json!(true), "{st:?}");
        assert_eq!(st[0]["provider"], "fake:fixture");
        s.close().await;
    });
}
