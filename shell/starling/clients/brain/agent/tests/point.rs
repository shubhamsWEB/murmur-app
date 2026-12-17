//! point/ (wire.rs, gestures.rs, dexter.rs, mod.rs) held to tests/fixtures/point.json
//! (docs/starling-port/recorders/point.py, from Starling's starling/point/, MIT). The session itself is checked by
//! tests/point_session.rs (the port of tests/test_pointer.py).

use base64::Engine as _;
use starling_brain::capture::gate::{Image, Mode};
use starling_brain::config::Config;
use starling_brain::point::dexter::{
    self, CURSOR_PIXELS, PointResult, Steps, crop_with_cursor, decode_rgb, is_loopback, lit_bbox,
};
use starling_brain::point::gestures::{Gesture, Lane, classify, presses_twice, to_px};
use starling_brain::point::wire::{self, Actions, Decoded, Rect};
use starling_brain::point::{check_url, cleartext_remote, get_pointer, guard_box, pointer_url, py_int_text};
use serde_json::{Value, json};

fn fixture() -> &'static Value {
    static F: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    F.get_or_init(|| {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/point.json");
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
    })
}

fn hex(s: &str) -> Vec<u8> {
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
        .collect()
}

fn to_hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn b64(s: &str) -> Vec<u8> {
    base64::engine::general_purpose::STANDARD.decode(s).unwrap()
}

fn f(v: &Value) -> f64 {
    v.as_f64().unwrap()
}

fn i(v: &Value) -> i64 {
    v.as_i64().unwrap()
}

fn rect(v: &Value) -> Rect {
    Rect::new(i(&v[0]), i(&v[1]), i(&v[2]), i(&v[3]))
}

fn rows(v: &Value) -> Vec<[f64; 5]> {
    v.as_array()
        .unwrap()
        .iter()
        .map(|r| {
            let r = r.as_array().unwrap();
            [f(&r[0]), f(&r[1]), f(&r[2]), f(&r[3]), f(&r[4])]
        })
        .collect()
}

#[test]
fn constants_match() {
    let c = &fixture()["consts"];
    assert_eq!(i(&c["PROTOCOL_VERSION"]), wire::PROTOCOL_VERSION);
    assert_eq!(c["STATE_WIDTH"], json!(wire::STATE_WIDTH));
    assert_eq!(c["MAX_ROWS"], json!(wire::MAX_ROWS));
    assert_eq!(c["MOVE_MIN_PX"], json!(starling_brain::point::gestures::MOVE_MIN_PX));
    assert_eq!(c["DRAG_MIN_PX"], json!(starling_brain::point::gestures::DRAG_MIN_PX));
    assert_eq!(c["SCROLL_PX"], json!(starling_brain::point::gestures::SCROLL_PX));
    assert_eq!(c["JPEG_QUALITY"], json!(dexter::JPEG_QUALITY));
    assert_eq!(c["LIT"], json!(dexter::LIT));
    assert_eq!(f(&c["WARMUP_TIMEOUT_S"]), dexter::WARMUP_TIMEOUT_S);
    assert_eq!(f(&c["STEP_TIMEOUT_S"]), dexter::STEP_TIMEOUT_S);
    assert_eq!(f(&c["OPEN_TIMEOUT_S"]), dexter::OPEN_TIMEOUT_S);
    assert_eq!(
        c["CURSOR"],
        json!(dexter::CURSOR.iter().map(|(a, b)| [a, b]).collect::<Vec<_>>())
    );
    assert_eq!(c["PRESSES"], json!(dexter::PRESSES));
}

#[test]
fn wire_encoders_match() {
    let cases = fixture()["wire_encode"].as_array().unwrap();
    for c in cases {
        let a = &c["args"];
        let s = |v: &Value| v.as_str().unwrap().to_string();
        let got: Result<Vec<u8>, String> = match c["fn"].as_str().unwrap() {
            "config" => Ok(wire::config(&s(&a[0]))),
            "view" => Ok(wire::view(&rect(&a[0]), &rect(&a[1]))),
            "warmup" => Ok(wire::warmup(&b64(a[0].as_str().unwrap()))),
            "session" => wire::session(&s(&a[0]), &s(&a[1])),
            "instruction" => wire::instruction(&s(&a[0]), &s(&a[1]), i(&a[2])),
            "obs" => {
                let state: Vec<f64> = a[2].as_array().unwrap().iter().map(f).collect();
                let req = a[5].as_bool().unwrap_or_else(|| a[5].as_i64().unwrap() != 0);
                wire::obs(&s(&a[0]), &b64(a[1].as_str().unwrap()), &state, i(&a[3]), f(&a[4]), req)
            }
            "keepalive" => Ok(wire::keepalive()),
            other => panic!("{other}"),
        };
        match (got, c.get("out")) {
            (Ok(bytes), Some(out)) => assert_eq!(to_hex(&bytes), out.as_str().unwrap(), "{}", c["fn"]),
            (Err(e), None) => assert_eq!(format!("ValueError: {e}"), c["error"].as_str().unwrap()),
            (got, _) => panic!("{c}: {got:?}"),
        }
    }
    assert!(cases.len() > 200);
}

fn decoded_json(kind: &str, v: &Decoded) -> Value {
    match v {
        Decoded::ServerConfig(c) => json!({"server_config": {
            "control_hz": c.control_hz, "request_stride": c.request_stride,
            "images_per_request": c.images_per_request, "image_stride": c.image_stride,
            "image_on_every_capture": c.image_on_every_capture, "button_threshold": c.button_threshold,
            "cursor_deadzone": c.cursor_deadzone, "scroll_threshold": c.scroll_threshold,
            "scroll_gain": c.scroll_gain, "combine": c.combine, "model": c.model}}),
        Decoded::Rect(r) => json!({"rect": [r.x, r.y, r.w, r.h]}),
        Decoded::Reason(s) | Decoded::SessionId(s) => json!(s),
        Decoded::None => {
            assert!(matches!(kind, "warmup_done" | "keepalive"));
            Value::Null
        }
        Decoded::ObsAck(s, n) => json!({"pair": [s, n]}),
        Decoded::Actions(a) => json!({"actions": {
            "session_id": a.session_id, "rows": a.rows, "first_frame_id": a.first_frame_id,
            "read_frame_id": a.read_frame_id, "inference_ms": a.inference_ms, "step_status": a.step_status}}),
    }
}

/// Floats compared by value (-0.0 and 0.0 alike, as JSON reads them), everything else exactly.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => x.as_f64() == y.as_f64() && x.is_f64() == y.is_f64() || x == y,
        (Value::Array(x), Value::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(p, q)| same(p, q)),
        (Value::Object(x), Value::Object(y)) => {
            x.len() == y.len() && x.iter().all(|(k, v)| y.get(k).is_some_and(|w| same(v, w)))
        }
        _ => a == b,
    }
}

#[test]
fn wire_decode_matches() {
    let cases = fixture()["wire_decode"].as_array().unwrap();
    let mut errors = 0;
    for c in cases {
        let got = wire::decode(&hex(c["in"].as_str().unwrap()));
        match (got, c.get("error")) {
            (Ok((kind, v)), None) => {
                assert_eq!(kind, c["kind"].as_str().unwrap(), "{c}");
                let j = decoded_json(&kind, &v);
                assert!(same(&j, &c["value"]), "{}: {j} != {}", c["note"], c["value"]);
            }
            (Err(e), Some(want)) => {
                errors += 1;
                assert_eq!(e.0, want.as_str().unwrap(), "{}", c["note"]);
            }
            (got, _) => panic!("{}: {got:?} != {c}", c["note"]),
        }
    }
    assert!(cases.len() > 4000 && errors > 2000, "{} {errors}", cases.len());
}

#[test]
fn decode_message_refuses_text() {
    let e = wire::decode_message(&wire::WsMessage::Text("{}".into())).unwrap_err();
    assert_eq!(e.0, "expected a binary message");
}

#[test]
fn unpack_and_repack_round_trip() {
    // Every message the encoders write decodes back to the same msgpack bytes.
    for c in fixture()["wire_encode"].as_array().unwrap() {
        if let Some(out) = c.get("out") {
            let bytes = hex(out.as_str().unwrap());
            let v = wire::unpackb(&bytes).unwrap();
            assert_eq!(wire::packb(&v), bytes);
        }
    }
}

fn gesture_json(g: &Gesture) -> Value {
    json!([g.kind, g.x, g.y, starling_brain::point::gestures::int_text(g.ticks)])
}

#[test]
fn classify_matches() {
    for c in fixture()["classify"].as_array().unwrap() {
        let r = rows(&c["rows"]);
        let thr: Vec<f64> = c["thr"].as_array().unwrap().iter().map(f).collect();
        let (bt, st, sg) = (
            thr.first().copied().unwrap_or(0.5),
            thr.get(1).copied().unwrap_or(0.5),
            thr.get(2).copied().unwrap_or(1.0),
        );
        match (classify(&r, c["held"].as_bool().unwrap(), bt, st, sg), c.get("out")) {
            (Ok(g), Some(out)) => assert!(same(&gesture_json(&g), out), "{c}: {g:?}"),
            (Err(e), None) => assert_eq!(e, c["error"].as_str().unwrap()),
            (got, _) => panic!("{c}: {got:?}"),
        }
    }
}

#[test]
fn to_px_matches() {
    for c in fixture()["to_px"].as_array().unwrap() {
        let (x, y) = to_px(f(&c["x"]), f(&c["y"]), &rect(&c["cap"]));
        assert_eq!(json!([x, y]), c["out"], "{c}");
    }
}

#[test]
fn presses_twice_matches() {
    for c in fixture()["presses_twice"].as_array().unwrap() {
        let r = rows(&c["rows"]);
        let thr = c["thr"].as_f64().unwrap_or(0.5);
        assert_eq!(json!(presses_twice(&r, thr)), c["out"], "{c}");
    }
}

#[test]
fn lanes_match() {
    for c in fixture()["lanes"].as_array().unwrap() {
        let cursor = c["cursor"].as_array().map(|v| (i(&v[0]), i(&v[1])));
        let mut lane = Lane::new(rect(&c["cap"])).with_cursor(cursor);
        for st in c["steps"].as_array().unwrap() {
            let g = &st["g"];
            let ticks: f64 = g[3].as_str().unwrap().parse().unwrap();
            let out = lane.lines(&Gesture::new(g[0].as_str().unwrap(), f(&g[1]), f(&g[2])).with_ticks(ticks));
            assert_eq!(json!(out), st["out"], "{st}");
            assert_eq!(json!(lane.cursor.map(|(a, b)| [a, b])), st["cursor"], "{st}");
            assert_eq!(json!(lane.hold_from.map(|(a, b)| [a, b])), st["hold_from"], "{st}");
            assert_eq!(json!(lane.held()), st["held"]);
        }
        assert_eq!(json!(lane.sent), c["sent"]);
    }
}

#[test]
fn steps_scripts_match() {
    for s in fixture()["steps"].as_array().unwrap() {
        let mut st = Steps::new(i(&s["stride"]));
        for op in s["ops"].as_array().unwrap() {
            let frame = i(&op["frame"]);
            match op["op"].as_str().unwrap() {
                "due" => assert_eq!(json!(st.due(frame)), op["out"], "{op}"),
                "requested" => st.requested(frame),
                "drain" => {
                    while st.rows.front().is_some_and(|(f, _)| *f <= frame) {
                        st.rows.pop_front();
                    }
                }
                "take" => {
                    let n = i(&op["n"]) as usize;
                    let mut rows = vec![[0.5, 0.5, 0.0, 0.0, 0.0]; n];
                    if op["double"].as_bool().unwrap() && n >= 3 {
                        rows[0][2] = 1.0;
                        rows[2][2] = 1.0;
                    }
                    let a = Actions {
                        session_id: "s".into(),
                        rows,
                        first_frame_id: 10 + i(&op["offset"]),
                        read_frame_id: 10,
                        inference_ms: 1.0,
                        step_status: None,
                    };
                    st.take(&a, frame);
                }
                other => panic!("{other}"),
            }
            let want = &op["state"];
            assert_eq!(json!(st.last_request), want["last_request"], "{op}");
            assert_eq!(json!(st.awaiting), want["awaiting"]);
            assert_eq!(json!(st.request_after), want["request_after"]);
            assert_eq!(json!(st.steps_end), want["steps_end"]);
            assert_eq!(json!(st.rows.iter().map(|(f, _)| *f).collect::<Vec<_>>()), want["rows"]);
        }
    }
}

#[test]
fn summaries_match() {
    for c in fixture()["summary"].as_array().unwrap() {
        let mut r = PointResult::with_detail(c["status"].as_str().unwrap(), c["detail"].as_str().unwrap());
        r.steps = i(&c["steps"]);
        r.step_ms = c["step_ms"].as_array().unwrap().iter().map(f).collect();
        r.inference_ms = c["inference_ms"].as_array().unwrap().iter().map(f).collect();
        r.setup_ms = f(&c["setup_ms"]);
        r.first_press_ms = c["first_press_ms"].as_f64();
        assert_eq!(r.summary(), c["out"].as_str().unwrap(), "{c}");
    }
}

#[test]
fn urls_match() {
    for c in fixture()["urls"].as_array().unwrap() {
        let u = c["url"].as_str().unwrap();
        match (check_url(u), c.get("check_url")) {
            (Ok(v), Some(want)) => assert_eq!(v, want.as_str().unwrap()),
            (Err(e), None) => assert_eq!(e.0, c["check_url_error"].as_str().unwrap(), "{u}"),
            (got, _) => panic!("{u}: {got:?}"),
        }
        match (cleartext_remote(u), c.get("cleartext_remote")) {
            (Ok(v), Some(want)) => assert_eq!(json!(v), *want, "{u}"),
            (Err(e), None) => assert_eq!(e, c["cleartext_remote_error"].as_str().unwrap(), "{u}"),
            (got, _) => panic!("{u}: {got:?}"),
        }
    }
    for c in fixture()["hosts"].as_array().unwrap() {
        assert_eq!(json!(is_loopback(c["host"].as_str())), c["out"], "{c}");
    }
}

#[test]
fn configs_match() {
    for c in fixture()["configs"].as_array().unwrap() {
        let cfg = Config {
            dexter_url: c["dexter_url"].as_str().unwrap().into(),
            dexter_allow_cleartext: c["allow"].as_bool().unwrap(),
            pointer_max_seconds: 7.5,
            pointer_max_presses: 3,
            ..Config::default()
        };
        let spec = c["spec"].as_str().unwrap();
        match (pointer_url(spec, &cfg), c.get("pointer_url")) {
            (Ok(v), Some(want)) => assert_eq!(v, want.as_str().unwrap()),
            (Err(e), None) => assert_eq!(e.0, c["pointer_url_error"].as_str().unwrap(), "{c}"),
            (got, _) => panic!("{c}: {got:?}"),
        }
        match (get_pointer(spec, &cfg, None), c.get("get_pointer")) {
            (Ok(None), Some(Value::Null)) => {}
            (Ok(Some(p)), Some(want)) => {
                assert_eq!(
                    json!({"url": p.url, "max_seconds": p.max_seconds, "max_presses": p.max_presses,
                           "max_scrolls": p.max_scrolls, "package_version": p.package_version,
                           "guard": p.guard.is_some(), "draw_cursor": p.draw_cursor, "name": "dexter"}),
                    *want
                );
            }
            (Err(e), None) => assert_eq!(e.0, c["get_pointer_error"].as_str().unwrap(), "{c}"),
            (got, _) => panic!("{c}: {got:?}"),
        }
    }
}

#[test]
fn guard_boxes_match() {
    for c in fixture()["guards"].as_array().unwrap() {
        let b = c["box"].as_str().unwrap();
        let cfg = Config {
            pointer_guard_box: b.into(),
            ..Config::default()
        };
        match (guard_box(&cfg), c.get("error")) {
            (Ok(got), None) => {
                assert_eq!(json!(got.is_some()), c["guard"], "{b:?}");
                if let Some(parsed) = c.get("parsed") {
                    let texts: Vec<String> = b
                        .split(',')
                        .map(|p| {
                            let (neg, d) = py_int_text(p).unwrap();
                            if neg { format!("-{d}") } else { d }
                        })
                        .collect();
                    assert_eq!(json!(texts), *parsed);
                }
            }
            (Err(e), Some(want)) => assert_eq!(e.0, want.as_str().unwrap()),
            (got, _) => panic!("{b:?}: {got:?}"),
        }
    }
}

fn rgb(w: i64, h: i64, data: &str) -> Image {
    Image::from_raw(Mode::Rgb, w as u32, h as u32, b64(data)).unwrap()
}

#[test]
fn lit_bbox_matches() {
    let im = &fixture()["images"];
    for c in im["lit_bbox"].as_array().unwrap() {
        let img = rgb(i(&c["w"]), i(&c["h"]), c["rgb"].as_str().unwrap());
        assert_eq!(json!(lit_bbox(&img).map(|b| [b.0, b.1, b.2, b.3])), c["out"]);
    }
    for c in im["jpeg_bbox"].as_array().unwrap() {
        let img = decode_rgb(&b64(c["jpeg"].as_str().unwrap())).unwrap();
        assert_eq!(
            json!(lit_bbox(&img).map(|b| [b.0, b.1, b.2, b.3])),
            c["out"],
            "{}",
            c["args"]
        );
    }
}

#[test]
fn cursor_is_what_pillow_draws() {
    let want = fixture()["images"]["cursor"].as_array().unwrap();
    assert_eq!(want.len(), CURSOR_PIXELS.len());
    for (w, (dx, dy, level)) in want.iter().zip(CURSOR_PIXELS.iter()) {
        assert_eq!(*w, json!([dx, dy, level]));
    }
}

#[test]
fn crops_with_the_cursor_match() {
    for c in fixture()["images"]["encode"].as_array().unwrap() {
        let img = rgb(i(&c["w"]), i(&c["h"]), c["rgb"].as_str().unwrap());
        let cursor = c["cursor"].as_array().map(|v| (i(&v[0]), i(&v[1])));
        let cap = rect(&c["cap"]);
        let out = crop_with_cursor(&img, &cap, cursor, c["draw"].as_bool().unwrap());
        assert_eq!((out.width as i64, out.height as i64), (cap.w, cap.h));
        assert!(out.data == b64(c["out"].as_str().unwrap()), "{}", c["cap"]);
        // And the JPEG the pointer sends is that picture at the capture's size.
        let p = dexter::DexterPointer::new("ws://127.0.0.1:8770/ws").unwrap();
        let jpeg = p.encode(&img, &cap, cursor).unwrap();
        let back = decode_rgb(&jpeg).unwrap();
        assert_eq!((back.width as i64, back.height as i64), (cap.w, cap.h));
    }
}

// ------------------------------------------------------------------ tests/test_gestures.py

#[test]
fn test_small_moves_accumulate_instead_of_being_lost() {
    let mut lane = Lane::new(Rect::new(0, 0, 300, 200));
    let mut sent = Vec::new();
    for i in 0..11 {
        // eleven 2-px steps: 20 px of real motion
        sent.extend(lane.lines(&Gesture::new("move", i as f64 * 2.0 / 300.0, 0.5)));
    }
    assert_eq!(
        sent,
        [
            "move 0 100",
            "move 4 100",
            "move 8 100",
            "move 12 100",
            "move 16 100",
            "move 20 100"
        ]
    );
    assert_eq!(lane.cursor, Some((20, 100)));
}

#[test]
fn test_jitter_around_the_last_sent_point_is_still_dropped() {
    let mut lane = Lane::new(Rect::new(0, 0, 300, 200));
    assert_eq!(lane.lines(&Gesture::new("move", 0.5, 0.5)), ["move 150 100"]);
    assert!(lane.lines(&Gesture::new("move", 0.5033, 0.5)).is_empty()); // 1 px
    assert!(lane.lines(&Gesture::new("move", 0.5, 0.5)).is_empty()); // back to the sent point
    assert_eq!(lane.cursor, Some((150, 100)));
}
