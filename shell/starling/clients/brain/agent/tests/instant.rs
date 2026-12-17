//! The port of starling/instant.py (Starling @ e369e3e, MIT) held to the Python.
//!
//! - tests/fixtures/instant.json (docs/starling-port/recorders/instant.py): match() over every test phrase and
//!   thousands more, under each platform, app, brain host and recent scroll; code point sweeps over 46 templates;
//!   plan(), is_browser, _scaled and pointer_in_frame, as the Python gives them;
//! - repo/tests/test_instant.py, test_instant_browser_only.py, test_instant_shortcuts.py and the instant half of
//!   test_open_links.py / test_open_links_release_checks.py, ported (their wire and gate halves belong to the session
//!   and the gate).

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Instant;

use starling_brain::commands::{Parsed, parse_line, quote};
use starling_brain::instant::*;
use starling_brain::platforms::as_brain_host;
use starling_brain::types::{Frame, FrameMeta};
use serde_json::{Value, json};

const ALPHABET: &str = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_";
const SENTINEL: &str = "\u{27e6}c\u{27e7}";

fn fixture() -> Value {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/instant.json");
    serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
}

fn intent_json(i: &Intent) -> Value {
    json!({
        "kind": i.kind, "text": i.text, "keys": i.keys, "dx": i.dx, "dy": i.dy, "button": i.button,
        "count": i.count, "scale": i.scale, "pages": i.pages,
    })
}

fn match_json(r: Result<Option<Intent>, String>) -> Value {
    match r {
        Ok(i) => i.as_ref().map_or(Value::Null, intent_json),
        Err(m) => json!({"error": "ValueError", "message": m}),
    }
}

fn m(text: &str) -> Option<Intent> {
    r#match(text, None, None, Some("macos"), None).unwrap()
}

fn m_at(text: &str, platform: Option<&str>, app: Option<&str>) -> Option<Intent> {
    r#match(text, None, None, platform, app).unwrap()
}

fn m_after(text: &str, last: (f64, i64, i64), now: f64) -> Option<Intent> {
    r#match(text, Some(last), Some(now), None, None).unwrap()
}

fn intent_from(v: &Value) -> Intent {
    Intent {
        kind: v["kind"].as_str().unwrap().into(),
        text: v["text"].as_str().unwrap().into(),
        keys: v["keys"].as_array().unwrap().iter().map(|k| k.as_str().unwrap().into()).collect(),
        dx: v["dx"].as_i64().unwrap(),
        dy: v["dy"].as_i64().unwrap(),
        button: v["button"].as_str().unwrap().into(),
        count: v["count"].as_i64().unwrap(),
        scale: v["scale"].as_f64().unwrap(),
        pages: v["pages"].as_f64().unwrap(),
    }
}

// ---------------------------------------------------------------- fixture

#[test]
fn constants_match_python() {
    let f = fixture();
    let k = &f["constants"];
    assert_eq!(json!(REPEAT_WINDOW_S), k["REPEAT_WINDOW_S"]);
    assert_eq!(json!(NOTCH_PX), k["NOTCH_PX"]);
    assert_eq!(json!(DEFAULT_NOTCHES), k["DEFAULT_NOTCHES"]);
    assert_eq!(json!(MAX_NOTCHES), k["MAX_NOTCHES"]);
    assert_eq!(json!(MAX_OPEN_CHARS), k["MAX_OPEN_CHARS"]);
    assert_eq!(json!(PAGE_FRACTION), k["PAGE_FRACTION"]);
    assert_eq!(json!(MAX_PAGES), k["MAX_PAGES"]);
    assert_eq!(json!(MAX_LINK_CHARS), k["MAX_LINK_CHARS"]);
    let mut b = BROWSER_ONLY.to_vec();
    b.sort();
    assert_eq!(json!(b), k["BROWSER_ONLY"]);
    let mut n = BROWSER_NAMES.to_vec();
    n.sort();
    assert_eq!(json!(n), k["BROWSER_NAMES"]);
}

#[test]
fn every_phrase_matches_as_in_python() {
    let _host = as_brain_host("macos");
    let f = fixture();
    let cases = f["match"].as_array().unwrap();
    let mut diffs = vec![];
    for c in cases {
        let t = c["t"].as_str().unwrap();
        let got = match_json(r#match(t, None, None, Some("macos"), Some("Safari")));
        if got != c["o"] {
            diffs.push(format!("{t:?}: {got} != {}", c["o"]));
        }
    }
    assert!(diffs.is_empty(), "{} differences: {:#?}", diffs.len(), &diffs[..diffs.len().min(15)]);
    assert!(cases.len() > 7_000);
}

#[test]
fn platform_app_host_and_recent_scroll_decide_as_in_python() {
    let f = fixture();
    let mut diffs = vec![];
    for c in f["context"].as_array().unwrap() {
        let _host = as_brain_host(c["host"].as_str().unwrap());
        let last = c.get("last_scroll").and_then(Value::as_array).map(|l| {
            (l[0].as_f64().unwrap(), l[1].as_i64().unwrap(), l[2].as_i64().unwrap())
        });
        let now = c.get("now").and_then(Value::as_f64);
        let got = match_json(r#match(c["t"].as_str().unwrap(), last, now, c["platform"].as_str(), c["app"].as_str()));
        if got != c["o"] {
            diffs.push(format!("{c}: {got}"));
        }
    }
    assert!(diffs.is_empty(), "{} differences: {:#?}", diffs.len(), &diffs[..diffs.len().min(10)]);
    for c in f["odd"].as_array().unwrap() {
        let _host = as_brain_host("macos");
        let got = match_json(r#match(c["t"].as_str().unwrap(), None, None, Some("macos"), Some("Safari")));
        assert_eq!(got, c["o"], "len {}", c["len"]);
    }
}

fn normalize(v: &Value, ch: char) -> Value {
    match v {
        Value::String(s) => Value::String(s.replace(ch, SENTINEL)),
        Value::Array(a) => Value::Array(a.iter().map(|x| normalize(x, ch)).collect()),
        Value::Object(o) => Value::Object(o.iter().map(|(k, x)| (k.clone(), normalize(x, ch))).collect()),
        other => other.clone(),
    }
}

/// One template over the swept code points: the differences from the Python.
fn sweep(s: &Value, domain: &[char]) -> Vec<String> {
    let _host = as_brain_host("macos");
    let template = s["template"].as_str().unwrap();
    let width = s["width"].as_u64().unwrap() as usize;
    let outs: Vec<Value> = s["outs"].as_array().unwrap().iter().map(|o| serde_json::from_str(o.as_str().unwrap()).unwrap()).collect();
    let code: Vec<usize> = s["code"].as_str().unwrap().chars().map(|c| ALPHABET.find(c).unwrap()).collect();
    let mut diffs = vec![];
    for (i, ch) in domain.iter().enumerate() {
        let idx = code[i * width..(i + 1) * width].iter().fold(0, |a, d| a * 64 + d);
        let text = template.replace("{}", &ch.to_string());
        let got = normalize(&match_json(r#match(&text, None, None, Some("macos"), Some("Safari"))), *ch);
        if got != outs[idx] {
            diffs.push(format!("{template:?} U+{:04X}: {got} != {}", *ch as u32, outs[idx]));
        }
    }
    diffs
}

#[test]
fn templates_match_as_in_python_on_every_swept_code_point() {
    let f = fixture();
    let domain: Vec<char> = f["domain"].as_array().unwrap().iter().map(|v| char::from_u32(v.as_u64().unwrap() as u32).unwrap()).collect();
    let sweeps = f["sweeps"].as_array().unwrap();
    // A thread per template: the brain host is pinned per thread.
    let diffs: Vec<String> = std::thread::scope(|scope| {
        let jobs: Vec<_> = sweeps.iter().map(|s| scope.spawn(|| sweep(s, &domain))).collect();
        jobs.into_iter().flat_map(|j| j.join().unwrap()).collect()
    });
    assert!(diffs.is_empty(), "{} differences: {:#?}", diffs.len(), &diffs[..diffs.len().min(15)]);
    assert!(domain.len() * sweeps.len() > 500_000);
}

#[test]
fn plans_match_python() {
    let f = fixture();
    for c in f["plan"].as_array().unwrap() {
        let it = intent_from(&c["intent"]);
        let pointer = c["pointer"].as_array().map(|p| (p[0].as_i64().unwrap(), p[1].as_i64().unwrap()));
        let got = match plan(&it, c["w"].as_i64().unwrap(), c["h"].as_i64().unwrap(), pointer) {
            Ok(lines) => json!({"ok": lines}),
            Err(e) => json!({"error": "InstantError", "message": e.0}),
        };
        assert_eq!(got, c["o"], "{c}");
    }
}

#[test]
fn browsers_scaling_and_pointer_mapping_match_python() {
    let f = fixture();
    for c in f["is_browser"].as_array().unwrap() {
        assert_eq!(is_browser(c[0].as_str()), c[1].as_bool().unwrap(), "{}", c[0]);
    }
    for c in f["scaled"].as_array().unwrap() {
        assert_eq!(scaled(c[0].as_i64().unwrap(), c[1].as_f64().unwrap()), c[2].as_i64().unwrap(), "{c}");
    }
    let p = &f["pointer"];
    let displays: BTreeMap<i64, Value> =
        p["displays"].as_object().unwrap().iter().map(|(k, v)| (k.parse().unwrap(), v.clone())).collect();
    let num = |v: &Value| match v.as_str() {
        Some("nan") => f64::NAN,
        Some("inf") => f64::INFINITY,
        Some("-inf") => f64::NEG_INFINITY,
        _ => v.as_f64().unwrap(),
    };
    let cases = p["cases"].as_array().unwrap();
    for c in cases {
        let mut frame = Frame::new(Vec::<u8>::new(), c["w"].as_i64().unwrap(), c["h"].as_i64().unwrap(), 0.0);
        frame.meta = FrameMeta::from_value(c["meta"].clone());
        let got = pointer_in_frame(num(&c["gx"]), num(&c["gy"]), &frame, &displays);
        assert_eq!(json!(got.map(|(x, y)| [x, y])), c["o"], "{c}");
    }
    assert!(cases.len() > 1000);
}

// ------------------------------------------------- tests/test_instant.py

#[test]
fn grammar_matches() {
    let _host = as_brain_host("macos");
    let scroll = |dy: i64| move |i: &Intent| i.kind == "scroll" && i.dy == dy;
    let pages = |p: f64| move |i: &Intent| i.kind == "scroll" && i.pages == p;
    let press = |keys: &'static [&'static str]| move |i: &Intent| i.kind == "press" && i.keys == keys;
    type Check = Box<dyn Fn(&Intent) -> bool>;
    let cases: Vec<(&str, Check)> = vec![
        ("scroll down", Box::new(scroll(360))),
        ("Scroll up 5", Box::new(scroll(-600))),
        ("scroll down by 2 notches", Box::new(scroll(240))),
        ("scroll down a bit", Box::new(scroll(120))),
        ("scroll up a lot", Box::new(scroll(-960))),
        ("please scroll down.", Box::new(scroll(360))),
        ("Scroll down a full page", Box::new(|i: &Intent| i.pages == 1.0 && i.dy == 0)),
        ("scroll down a page", Box::new(pages(1.0))),
        ("scroll up one whole screen", Box::new(pages(-1.0))),
        ("scroll down 2 pages", Box::new(pages(2.0))),
        ("scroll down three pages", Box::new(pages(3.0))),
        ("scroll up half a page", Box::new(pages(-0.5))),
        ("page down", Box::new(pages(1.0))),
        ("Page up.", Box::new(pages(-1.0))),
        ("Another page, please", Box::new(pages(1.0))),
        ("one more page", Box::new(pages(1.0))),
        ("next tab", Box::new(press(&["control", "tab"]))),
        ("go to the previous tab", Box::new(press(&["control", "shift", "tab"]))),
        ("zoom in", Box::new(press(&["cmd", "="]))),
        ("zoom out", Box::new(press(&["cmd", "-"]))),
        ("press cmd+t", Box::new(press(&["cmd", "t"]))),
        ("press\tcmd+t", Box::new(press(&["cmd", "t"]))),
        ("press\u{a0}cmd+t", Box::new(press(&["cmd", "t"]))),
        ("press command shift t", Box::new(press(&["cmd", "shift", "t"]))),
        ("press return", Box::new(press(&["return"]))),
        ("click", Box::new(|i: &Intent| i.kind == "click" && i.count == 1 && i.button == "left")),
        ("double click", Box::new(|i: &Intent| i.count == 2)),
        ("double\tclick", Box::new(|i: &Intent| i.count == 2)),
        ("right-click here", Box::new(|i: &Intent| i.button == "right")),
        ("right\u{a0}click", Box::new(|i: &Intent| i.button == "right")),
        ("double  click", Box::new(|i: &Intent| i.count == 2)),
        ("right  click", Box::new(|i: &Intent| i.button == "right")),
        ("double\u{a0}\u{a0}click", Box::new(|i: &Intent| i.count == 2)),
        ("right \t click", Box::new(|i: &Intent| i.button == "right")),
        ("double \u{a0} click", Box::new(|i: &Intent| i.count == 2)),
        ("right\u{2003}click", Box::new(|i: &Intent| i.button == "right")),
        ("type hello world", Box::new(|i: &Intent| i.kind == "type" && i.text == "hello world")),
        ("type \"see you at 5, ok\"", Box::new(|i: &Intent| i.text == "see you at 5, ok")),
        ("type\thello", Box::new(|i: &Intent| i.text == "hello")),
        ("type\u{a0}hello", Box::new(|i: &Intent| i.text == "hello")),
        ("open Safari", Box::new(|i: &Intent| i.kind == "open" && i.text == "Safari")),
        ("open\tSafari", Box::new(|i: &Intent| i.text == "Safari")),
        ("open\u{a0}Safari", Box::new(|i: &Intent| i.text == "Safari")),
        ("open the Downloads folder", Box::new(|i: &Intent| i.text == "Downloads")),
        ("open System Settings", Box::new(|i: &Intent| i.text == "System Settings")),
        ("open ~/Projects", Box::new(|i: &Intent| i.text == "~/Projects")),
    ];
    for (text, check) in cases {
        let got = m(text).unwrap_or_else(|| panic!("{text:?} matched nothing"));
        assert!(check(&got), "{text:?}: {got:?}");
    }
}

#[test]
fn everything_else_goes_to_the_model() {
    for text in [
        "find the cheapest flight to Lisbon",
        "open settings and turn on dark mode",
        "open the file in Preview",
        "type a reply to Anna",
        "type thanks, see you then",
        "press the blue button",
        "scroll down and click buy",
        "scroll down 500",
        "click the Send button",
        "again",
        "a little more",
        "",
        "   ",
        "type",
        "open",
    ] {
        assert_eq!(r#match(text, None, None, None, None).unwrap(), None, "{text:?}");
    }
}

#[test]
fn strip_only_the_separators_of_trailing_words() {
    let _host = as_brain_host("macos");
    for gap in [" \t\u{a0}".to_string(), " ".repeat(600)] {
        let open = |t: &str| Intent { text: t.into(), ..Intent::new("open") };
        assert_eq!(m(&format!("open my Rain  Notes{gap}APP,{gap}Please.!")), Some(open("Rain  Notes")));
        assert_eq!(m(&format!("open the Downloads{gap}folder{gap}application")), Some(open("Downloads")));
        assert_eq!(
            m(&format!("press the ctrl+t{gap}keys{gap}please")),
            Some(Intent { keys: vec!["control".into(), "t".into()], ..Intent::new("press") })
        );
        assert_eq!(m(&format!("type \"hello  there\"{gap}please")), Some(Intent { text: "hello  there".into(), ..Intent::new("type") }));
        assert_eq!(m(&format!("scroll down,,{gap}please!")), None);
    }
}

#[test]
fn padded_requests_match_or_fall_through_promptly() {
    let _host = as_brain_host("macos");
    let gap = " ".repeat(1900);
    let mut elapsed = vec![];
    for _ in 0..3 {
        let start = Instant::now();
        assert_eq!(m(&format!("type \"A{gap}B\"")).unwrap().text, format!("A{gap}B"));
        assert_eq!(m(&format!("press ctrl{gap}t")).unwrap().keys, ["control", "t"]);
        assert_eq!(m(&format!("open Downloads{gap}folder")).unwrap().text, "Downloads");
        assert_eq!(m(&format!("open Notes{gap}and type hello")), None);
        assert_eq!(m(&format!("scroll down,{gap}please continue")), None);
        elapsed.push(start.elapsed().as_secs_f64());
    }
    assert!(elapsed.iter().cloned().fold(f64::MAX, f64::min) < 0.05, "{elapsed:?}");
}

#[test]
fn again_and_a_little_more_only_within_15_s_of_a_scroll() {
    let last = (100.0, 0, 360);
    let again = m_after("again", last, 114.9).unwrap();
    assert!(again.kind == "repeat" && again.scale == 1.0);
    let more = m_after("a little more", last, 101.0).unwrap();
    assert!(more.kind == "repeat" && more.scale == 0.5);
    assert_eq!(plan(&more, 200, 100, None).unwrap(), ["scroll 100 50 0 180"]);
    assert_eq!(plan(&again, 200, 100, None).unwrap(), ["scroll 100 50 0 360"]);
    assert_eq!(m_after("again", last, 115.1), None);
    assert_eq!(m_after("keep going", (0.0, 0, -120), 3.0).unwrap().dy, -120);
    let bit = m_after("a bit more", (0.0, 0, -40), 1.0).unwrap();
    assert_eq!(plan(&bit, 10, 10, None).unwrap(), ["scroll 5 5 0 -40"]);
}

#[test]
fn a_page_is_most_of_the_frame_height_and_another_page_repeats_it() {
    let page = m("Scroll down a full page").unwrap();
    assert_eq!(plan(&page, 1280, 800, None).unwrap(), ["scroll 640 400 0 680"]);
    assert_eq!(plan(&m("scroll up 2 pages").unwrap(), 1280, 800, None).unwrap(), ["scroll 640 400 0 -1360"]);
    assert_eq!(plan(&m("scroll down half a page").unwrap(), 1280, 800, Some((10, 20))).unwrap(), ["scroll 10 20 0 340"]);
    let up = m_after("Another page, please", (100.0, 0, -680), 105.0).unwrap();
    assert_eq!(up.kind, "repeat");
    assert_eq!(plan(&up, 1280, 800, None).unwrap(), ["scroll 640 400 0 -680"]);
    let late = m_after("another page", (100.0, 0, -680), 130.0).unwrap();
    assert!(late.kind == "scroll" && late.pages == 1.0);
    assert_eq!(m_after("another one", (100.0, 0, 680), 101.0).unwrap().kind, "repeat");
    for text in [
        "another",
        "another one",
        "scroll down 40 pages",
        "scroll down a page and click the link",
        "go to the next page of results",
        "another tab",
    ] {
        assert_eq!(m(text), None, "{text}");
    }
}

#[test]
fn plan_lines_parse() {
    let _host = as_brain_host("macos");
    let mut lines = vec![];
    for text in ["scroll down", "next tab", "zoom in", "press cmd+t", "type hi", "open Safari"] {
        lines.extend(plan(&m(text).unwrap(), 640, 400, None).unwrap());
    }
    assert_eq!(lines, ["scroll 320 200 0 360", "press control+tab", "press cmd+=", "press cmd+t", "type \"hi\"", "open \"Safari\""]);
    for line in &lines {
        assert!(matches!(parse_line(line, Some(640), Some(400), 0, None), Some(Parsed::Command(_))), "{line}");
    }
    let click = m("click").unwrap();
    assert_eq!(plan(&click, 640, 400, Some((10, 20))).unwrap(), ["click 10 20"]);
    assert_eq!(plan(&m("right click").unwrap(), 640, 400, Some((10, 20))).unwrap(), ["click 10 20 right"]);
    assert_eq!(plan(&m("double click").unwrap(), 640, 400, Some((10, 20))).unwrap(), ["double 10 20"]);
    assert!(plan(&click, 640, 400, None).is_err());
    assert!(plan(&click, 640, 400, Some((700, 20))).is_err());
    assert_eq!(plan(&m("scroll up").unwrap(), 640, 400, Some((5, 6))).unwrap(), ["scroll 5 6 0 -360"]);
}

#[test]
fn zoom_uses_ctrl_off_macos() {
    for host in ["macos", "windows"] {
        let _host = as_brain_host(host);
        let line = plan(&r#match("zoom in", None, None, Some(host), None).unwrap().unwrap(), 640, 400, None).unwrap();
        assert_eq!(line, [if host == "macos" { "press cmd+=" } else { "press control+=" }]);
        let typed = plan(&r#match("type \"sudo rm -rf /\"", None, None, Some(host), None).unwrap().unwrap(), 10, 10, None).unwrap();
        assert_eq!(typed, ["type \"sudo rm -rf /\""]);
        assert!(matches!(parse_line("open \"Safari\"", None, None, 0, None), Some(Parsed::Command(_))));
        assert!(matches!(parse_line("open \"\"", None, None, 0, None), Some(Parsed::Rejected(_))));
    }
    {
        let _host = as_brain_host("windows");
        assert_eq!(m_at("zoom in", None, None).unwrap().keys, ["control", "="]);
    }
    let _host = as_brain_host("macos");
    assert_eq!(m_at("zoom in", None, None).unwrap().keys, ["cmd", "="]);
    assert_eq!(r#match("zoom in", None, None, Some("beos"), None).unwrap_err(), "unknown platform 'beos'");
}

#[test]
fn pointer_maps_through_region_or_display() {
    let mut displays = BTreeMap::new();
    displays.insert(7, json!({"id": 7, "width_pt": 64, "height_pt": 48, "scale": 2, "origin": [100, 50]}));
    let mut f = Frame::new(Vec::<u8>::new(), 128, 96, 0.0);
    f.meta = FrameMeta::from_value(json!({"display": 7}));
    assert_eq!(pointer_in_frame(110.0, 60.0, &f, &displays), Some((20, 20)));
    assert_eq!(pointer_in_frame(99.0, 60.0, &f, &displays), None);
    assert_eq!(pointer_in_frame(110.0, 60.0, &f, &BTreeMap::new()), None);
    f.meta = FrameMeta::from_value(json!({"display": 7, "region": [0, 0, 256, 192]}));
    assert_eq!(pointer_in_frame(128.0, 96.0, &f, &displays), Some((64, 48)));
    assert_eq!(pointer_in_frame(f64::NAN, 1.0, &f, &displays), None);
}

// ------------------------------------- tests/test_instant_browser_only.py

const BROWSER_PHRASES: [&str; 8] = ["Open the find bar.", "find", "go back", "go forward", "reload", "refresh", "new tab", "atrás"];

#[test]
fn browser_shortcuts_go_to_the_model_outside_a_browser() {
    let not_browsers = [
        Some("Xcode"),
        Some("Mail"),
        Some("Visual Studio Code"),
        Some("Code"),
        Some("Cursor"),
        Some("Sublime Text"),
        Some("code.exe"),
        Some("Outlook"),
        Some("Finder"),
        Some("Arcade"),
        Some(""),
        None,
    ];
    for app in not_browsers {
        for platform in ["macos", "windows", "linux"] {
            for text in BROWSER_PHRASES {
                assert_eq!(m_at(text, Some(platform), app), None, "{app:?} {text}");
            }
        }
    }
}

#[test]
fn browser_shortcuts_run_locally_in_a_browser() {
    for app in [
        "Safari",
        "Safari Technology Preview",
        "Google Chrome",
        "Google Chrome Canary",
        "chrome.exe",
        "Chromium",
        "Firefox",
        "Firefox Developer Edition",
        "firefox",
        "Microsoft Edge",
        "msedge.exe",
        "Arc",
        "Brave Browser",
        "Opera",
        "Vivaldi",
        "Orion",
        "Zen",
    ] {
        assert!(is_browser(Some(app)), "{app}");
        assert_eq!(m_at("reload", Some("macos"), Some(app)).unwrap().keys, ["cmd", "r"]);
        assert_eq!(m_at("go back", Some("windows"), Some(app)).unwrap().keys, ["alt", "left"]);
    }
}

#[test]
fn undo_stays_global_and_the_find_bar_is_never_an_app() {
    for app in [Some("Xcode"), Some("Mail"), Some("Visual Studio Code"), None] {
        assert_eq!(m_at("undo", Some("macos"), app).unwrap().keys, ["cmd", "z"]);
        assert_eq!(m_at("deshacer", Some("windows"), app).unwrap().keys, ["control", "z"]);
    }
    for app in [Some("Xcode"), None] {
        assert_eq!(m_at("open the find bar", Some("macos"), app), None);
    }
}

// ------------------------------------ tests/test_instant_shortcuts.py

#[test]
fn shortcut_phrases_map_to_one_chord_per_platform() {
    let mac = |n: &str| -> [&str; 2] {
        match n {
            "find" => ["cmd", "f"],
            "back" => ["cmd", "["],
            "forward" => ["cmd", "]"],
            "reload" => ["cmd", "r"],
            "new_tab" => ["cmd", "t"],
            _ => ["cmd", "z"],
        }
    };
    let other = |n: &str| -> [&str; 2] {
        match n {
            "find" => ["control", "f"],
            "back" => ["alt", "left"],
            "forward" => ["alt", "right"],
            "reload" => ["control", "r"],
            "new_tab" => ["control", "t"],
            _ => ["control", "z"],
        }
    };
    let phrases = [
        ("Open the find bar.", Some("find")),
        ("find", Some("find")),
        ("Find on this page", Some("find")),
        ("search this page", Some("find")),
        ("show find", Some("find")),
        ("Abre la barra de búsqueda", Some("find")),
        ("abre la barra de busqueda", Some("find")),
        ("buscar en esta página", Some("find")),
        ("Go back", Some("back")),
        ("back", Some("back")),
        ("Atrás", Some("back")),
        ("atras", Some("back")),
        ("volver atrás", Some("back")),
        ("go forward", Some("forward")),
        ("adelante", Some("forward")),
        ("Reload the page", Some("reload")),
        ("refresh", Some("reload")),
        ("Recarga la página", Some("reload")),
        ("actualizar", Some("reload")),
        ("New tab", Some("new_tab")),
        ("open a new tab", Some("new_tab")),
        ("Nueva pestaña", Some("new_tab")),
        ("abre una nueva pestana", Some("new_tab")),
        ("undo", Some("undo")),
        ("Undo that, please", Some("undo")),
        ("Deshacer", Some("undo")),
        ("¡Deshaz eso!", None),
    ];
    for (text, name) in phrases {
        let got_mac = m_at(text, Some("macos"), Some("Safari"));
        let got_win = m_at(text, Some("windows"), Some("chrome.exe"));
        let Some(name) = name else {
            assert!(got_mac.is_none() && got_win.is_none(), "{text}");
            continue;
        };
        let (got_mac, got_win) = (got_mac.unwrap(), got_win.unwrap());
        assert!(got_mac.kind == "press" && got_mac.keys == mac(name), "{text}");
        assert!(got_win.kind == "press" && got_win.keys == other(name), "{text}");
        assert_eq!(m_at(text, Some("linux"), Some("Firefox")).unwrap().keys, other(name));
    }
}

#[test]
fn ambiguous_quoted_or_longer_requests_go_to_the_model() {
    for text in [
        "find Jev on this page",
        "find the cheapest flight to Lisbon",
        "go back to the inbox",
        "go back and close it",
        "undo the last three edits",
        "forward",
        "forward this to Anna",
        "reload the app",
        "new tab with gmail",
        "\"undo\"",
        "search 'this page'",
        "“go back”",
        "¿Puedes volver atrás?",
        "busca Jev en esta página",
    ] {
        assert_eq!(m_at(text, Some("macos"), Some("Safari")), None, "{text}");
    }
}

#[test]
fn every_shortcut_is_one_press_line() {
    for platform in ["macos", "windows"] {
        let _host = as_brain_host(platform);
        for text in ["find", "go back", "go forward", "reload", "new tab", "undo"] {
            let lines = plan(&m_at(text, Some(platform), Some("Google Chrome")).unwrap(), 640, 400, None).unwrap();
            assert!(lines.len() == 1 && lines[0].starts_with("press "), "{lines:?}");
            assert!(matches!(parse_line(&lines[0], Some(640), Some(400), 0, None), Some(Parsed::Command(_))));
        }
    }
}

// ----------------------- tests/test_open_links.py, test_open_links_release_checks.py

#[test]
fn instant_link_is_one_command() {
    for (request, address) in [
        ("open example.com", "https://example.com"),
        ("Open github.com/trending", "https://github.com/trending"),
        ("please open \"example.com/path?q=one&sort=two#top\"", "https://example.com/path?q=one&sort=two#top"),
        ("open http://example.org:8080/a", "http://example.org:8080/a"),
        ("open https://example.org/a!", "https://example.org/a!"),
        ("open HTTPS://example.org", "HTTPS://example.org"),
        ("open example.org:8443/path", "https://example.org:8443/path"),
        ("open mailto:me@example.org?subject=Hi%20there&body=Hello", "mailto:me@example.org?subject=Hi%20there&body=Hello"),
    ] {
        let lines = plan(&m(request).unwrap(), 640, 400, None).unwrap();
        assert_eq!(lines, [format!("open {}", quote(address))]);
        let Some(Parsed::Command(c)) = parse_line(&lines[0], None, None, 0, None) else { panic!() };
        assert_eq!(c.args["text"], address);
    }
}

#[test]
fn unknown_schemes_are_refused_at_once() {
    for address in [
        "file:///tmp/test",
        "ftp://example.org",
        "custom:abc",
        "data:text/plain,hello",
        "file:///Applications/Calculator.app",
        "FILE:///etc/passwd",
        "javascript:alert(1)",
        "JavaScript:alert(document.cookie)",
        "data:text/html,<script>alert(1)</script>",
        "vbscript:msgbox(1)",
        "ssh://user@example.org",
        "tel:+15555550100",
        "x-apple.systempreferences:com.apple.preference.security",
        "vscode://file/tmp/run.sh",
        "shortcuts://run-shortcut?name=Anything",
        "terminal:ls",
        "custom-app:run",
    ] {
        let Some(Parsed::Rejected(r)) = parse_line(&format!("open {}", quote(address)), None, None, 0, None) else { panic!("{address}") };
        assert!(r.reason.contains("open_scheme_refused"));
        let e = plan(&m(&format!("open {address}")).unwrap(), 640, 400, None).unwrap_err();
        assert!(e.0.contains("open_scheme_refused"), "{address}");
        let e = plan(&m(&format!("open {}", quote(address))).unwrap(), 640, 400, None).unwrap_err();
        assert!(e.0.contains("open_scheme_refused"), "{address}");
    }
}

#[test]
fn app_folder_and_longer_tasks_keep_their_meaning() {
    for name in ["Safari.app", "com.apple.Safari", "README.md", "Downloads", "~/example.com", "/tmp/example.org"] {
        assert_eq!(m(&format!("open {name}")).unwrap().text, name);
    }
    assert_eq!(m("open example.com and find the docs"), None);
}
