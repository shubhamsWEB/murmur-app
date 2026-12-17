//! Murmur's app lines (`murmur "<request>"`: `AppLines`, `set_app_verbs`): the grammar is Starling's until the app adds
//! a verb; a brain with app lines gates the line, hands the request to the app and reads its answer back as feedback;
//! a risky request asks first; a dry run hands nothing over. The app here is a fake Murmur agent.

mod brain_support;

use std::sync::{Arc, Mutex};

use brain_support::*;
use starling_brain::brain::r#loop::{AppLines, BoxFuture};
use starling_brain::commands::{Parsed, parse_line, set_app_verbs};

/// The app verbs are process-wide: one test at a time here.
static SERIAL: Mutex<()> = Mutex::new(());

struct FakeMurmur {
    asked: Mutex<Vec<String>>,
    result: Result<String, String>,
}

impl FakeMurmur {
    fn new(result: Result<&str, &str>) -> Arc<FakeMurmur> {
        Arc::new(FakeMurmur {
            asked: Mutex::new(vec![]),
            result: result.map(String::from).map_err(String::from),
        })
    }
    fn asked(&self) -> Vec<String> {
        self.asked.lock().unwrap().clone()
    }
}

impl AppLines for FakeMurmur {
    fn verbs(&self) -> Vec<String> {
        vec!["murmur".into()]
    }
    fn hint(&self) -> String {
        "[Murmur: one more line] test hint".into()
    }
    fn run<'a>(
        &'a self,
        _verb: &'a str,
        text: &'a str,
        _should_stop: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> BoxFuture<'a, Result<String, String>> {
        self.asked.lock().unwrap().push(text.to_string());
        let r = self.result.clone();
        Box::pin(async move { r })
    }
}

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
}

fn with_murmur(spec: Spec, fake: &Arc<FakeMurmur>) -> Made {
    let m = make(spec);
    m.brain.state().app_lines = Some(fake.clone() as Arc<dyn AppLines>);
    m
}

#[test]
fn the_grammar_is_starlings_unless_the_app_adds_a_verb() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    set_app_verbs(&[]);
    assert!(parse_line("murmur \"find my tax file\"", None, None, 0, None).is_none());
    set_app_verbs(&["murmur"]);
    match parse_line("murmur \"find my tax file\"", None, None, 0, None) {
        Some(Parsed::Command(c)) => {
            assert_eq!(c.verb, "murmur");
            assert_eq!(c.args.get("text").and_then(|v| v.as_str()), Some("find my tax file"));
        }
        other => panic!("not parsed: {other:?}"),
    }
    assert!(matches!(
        parse_line("murmur \"\"", None, None, 0, None),
        Some(Parsed::Rejected(_))
    ));
    assert!(matches!(parse_line("say \"hi\"", None, None, 0, None), Some(Parsed::Command(c)) if c.verb == "say"));
    set_app_verbs(&[]);
}

#[test]
fn the_request_goes_to_murmur_and_its_answer_is_the_next_turns_feedback() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    set_app_verbs(&["murmur"]);
    let fake = FakeMurmur::new(Ok("tax-2026.pdf in Documents"));
    let m = with_murmur(
        Spec::live(&["murmur \"find my tax file\"\n", "done \"found it\"\n"]),
        &fake,
    );
    rt().block_on(m.brain.run("open my tax file")).unwrap();
    assert_eq!(fake.asked(), ["find my tax file"]);
    let ctx = m.context(1);
    assert!(
        ctx.contains("murmur \"find my tax file\" answered: 'tax-2026.pdf in Documents'"),
        "{ctx}"
    );
    assert!(m.posted().is_empty(), "a murmur line posts no input of the brain's own");
    set_app_verbs(&[]);
}

#[test]
fn a_risky_request_asks_first_and_a_declined_one_is_never_handed_over() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    set_app_verbs(&["murmur"]);
    let fake = FakeMurmur::new(Ok("sent"));
    let mut s = Spec::live(&["murmur \"send the report to Priya\"\n", "done \"stopped\"\n"]);
    s.gate_live = true;
    s.confirm = Some(false);
    let m = with_murmur(s, &fake);
    rt().block_on(m.brain.run("send the report")).unwrap();
    assert_eq!(*m.asked.lock().unwrap(), ["murmur \"send the report to Priya\""]);
    assert!(fake.asked().is_empty());
    let ctx = m.context(1);
    assert!(ctx.contains("murmur \"send the report to Priya\" refused:"), "{ctx}");
    set_app_verbs(&[]);
}

#[test]
fn a_confirmed_risky_request_is_handed_over() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    set_app_verbs(&["murmur"]);
    let fake = FakeMurmur::new(Ok("Sent."));
    let mut s = Spec::live(&["murmur \"send the report to Priya\"\n", "done \"sent\"\n"]);
    s.gate_live = true;
    s.confirm = Some(true);
    let m = with_murmur(s, &fake);
    rt().block_on(m.brain.run("send the report")).unwrap();
    assert_eq!(m.asked.lock().unwrap().len(), 1);
    assert_eq!(fake.asked(), ["send the report to Priya"]);
    set_app_verbs(&[]);
}

#[test]
fn a_dry_run_hands_nothing_over() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    set_app_verbs(&["murmur"]);
    let fake = FakeMurmur::new(Ok("x"));
    let m = with_murmur(Spec::new(&["murmur \"find my tax file\"\n", "done \"ok\"\n"]), &fake);
    rt().block_on(m.brain.run("t")).unwrap();
    assert!(fake.asked().is_empty());
    let ctx = m.context(1);
    assert!(ctx.contains("not handed over: this is a dry run"), "{ctx}");
    set_app_verbs(&[]);
}

#[test]
fn what_murmur_could_not_do_is_the_lines_feedback() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    set_app_verbs(&["murmur"]);
    let fake = FakeMurmur::new(Err("no permission to lock"));
    let m = with_murmur(Spec::live(&["murmur \"lock the screen\"\n", "done \"ok\"\n"]), &fake);
    rt().block_on(m.brain.run("lock it")).unwrap();
    let ctx = m.context(1);
    assert!(
        ctx.contains("murmur \"lock the screen\" failed: no permission to lock"),
        "{ctx}"
    );
    set_app_verbs(&[]);
}

/// A Murmur agent that works until it is told to stop (or 3 s pass).
struct SlowMurmur {
    started: std::sync::atomic::AtomicBool,
    saw_stop: std::sync::atomic::AtomicBool,
}

impl AppLines for SlowMurmur {
    fn verbs(&self) -> Vec<String> {
        vec!["murmur".into()]
    }
    fn hint(&self) -> String {
        String::new()
    }
    fn run<'a>(
        &'a self,
        _verb: &'a str,
        _text: &'a str,
        should_stop: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> BoxFuture<'a, Result<String, String>> {
        Box::pin(async move {
            self.started.store(true, std::sync::atomic::Ordering::SeqCst);
            for _ in 0..300 {
                if should_stop() {
                    self.saw_stop.store(true, std::sync::atomic::Ordering::SeqCst);
                    return Err("stopped by the user".into());
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            Ok("finished anyway".into())
        })
    }
}

#[test]
fn the_brains_stop_reaches_a_murmur_run_under_way() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    set_app_verbs(&["murmur"]);
    let slow = Arc::new(SlowMurmur {
        started: Default::default(),
        saw_stop: Default::default(),
    });
    let m = make(Spec::live(&["murmur \"find my tax file\"\n", "done \"ok\"\n"]));
    m.brain.state().app_lines = Some(slow.clone() as Arc<dyn AppLines>);
    rt().block_on(async {
        let b = m.brain.clone();
        let run = tokio::spawn(async move { b.run("find it").await });
        for _ in 0..300 {
            if slow.started.load(std::sync::atomic::Ordering::SeqCst) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        assert!(slow.started.load(std::sync::atomic::Ordering::SeqCst));
        m.killswitch.trigger("Esc pressed twice");
        let _ = run.await;
    });
    assert!(
        slow.saw_stop.load(std::sync::atomic::Ordering::SeqCst),
        "the stop never reached Murmur's agent"
    );
    set_app_verbs(&[]);
}

#[test]
fn a_request_with_dangerous_shell_text_is_denied_and_never_handed_over() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    set_app_verbs(&["murmur"]);
    let fake = FakeMurmur::new(Ok("done"));
    let m = with_murmur(
        Spec::live(&["murmur \"run dd if=/dev/zero of=/dev/disk0\"\n", "done \"ok\"\n"]),
        &fake,
    );
    rt().block_on(m.brain.run("wipe it")).unwrap();
    assert!(fake.asked().is_empty());
    let ctx = m.context(1);
    assert!(ctx.contains("refused: dangerous shell text"), "{ctx}");
    set_app_verbs(&[]);
}

#[test]
fn the_assistants_name_is_murmurs_when_set() {
    let _one = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
    use starling_brain::brain::prompt::{PromptOptions, system_prompt};
    let o = PromptOptions {
        platform: Some("windows".into()),
        ..Default::default()
    };
    assert!(system_prompt("pixels", &o).unwrap().starts_with("You are Starling,"));
    starling_brain::brand::set_name("Murmur");
    let named = system_prompt("pixels", &o).unwrap();
    let live = starling_brain::brand::named(&starling_brain::live::agent::LIVE_PROMPT);
    let act = starling_brain::live::agent::tools()
        .into_iter()
        .map(|t| starling_brain::brand::named(&t.description))
        .collect::<Vec<_>>()
        .join("\n");
    let secret = parse_line("label 10 10 \"enter your password here\"", Some(100), Some(100), 0, None);
    starling_brain::brand::set_name("");
    assert!(!act.contains("Starling") && act.contains("Murmur command lines"), "{act}");
    match secret {
        Some(Parsed::Rejected(r)) => assert!(r.reason.contains("Murmur never asks"), "{}", r.reason),
        other => panic!("not rejected: {other:?}"),
    }
    assert!(named.starts_with("You are Murmur,"), "{named}");
    assert!(live.starts_with("You are Murmur,"));
    assert!(!live.contains("Starling"));
}
