//! privacy.rs held to tests/fixtures/privacy.json (docs/starling-port/recorders/privacy.py, from Starling's
//! starling/privacy.py on Pillow), plus tests/test_privacy.py. Frames decode as Pillow's libjpeg-turbo decodes
//! them (capture/jpeg.rs), so the shares of lit pixels are the Python's exactly; a progressive JPEG goes to the
//! fallback decoder, which may round a few levels apart.

use starling_brain::privacy::{
    FrameGuard, LIT, MAX_LIT_OUTSIDE, box_around, check, decode_gray, format_g, lit_outside, lit_outside_rects,
    rects_of,
};
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/privacy.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn hex(s: &str) -> Vec<u8> {
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
        .collect()
}

fn bx(v: &Value) -> (i64, i64, i64, i64) {
    let a: Vec<i64> = v.as_array().unwrap().iter().map(|x| x.as_i64().unwrap()).collect();
    (a[0], a[1], a[2], a[3])
}

fn rects(v: &Value) -> Vec<[i64; 4]> {
    rects_of(v.as_array().unwrap())
}

fn exact(fr: &Value) -> bool {
    !fr["progressive"].as_bool().unwrap_or(false)
}

#[test]
fn decoding_matches_libjpeg() {
    let f = fixture();
    let mut frames = 0;
    for fr in f["frames"].as_array().unwrap() {
        let jpeg = hex(fr["jpeg"].as_str().unwrap());
        let g = decode_gray(&jpeg).unwrap();
        assert_eq!(json!([g.width, g.height]), fr["size"]);
        let want = hex(fr["gray"].as_str().unwrap());
        if exact(fr) {
            let differ = g.data.iter().zip(&want).filter(|(a, b)| a != b).count();
            assert_eq!(differ, 0, "{}: {differ} pixels differ", fr["name"]);
            frames += 1;
        } else {
            assert!(starling_brain::capture::jpeg::decode(&jpeg).is_err(), "{}", fr["name"]);
            let worst = g
                .data
                .iter()
                .zip(&want)
                .map(|(a, b)| (*a as i32 - *b as i32).abs())
                .max()
                .unwrap();
            assert!(worst <= 4, "{}: {worst}", fr["name"]);
        }
    }
    assert!(frames >= 17);
}

#[test]
fn lit_outside_and_check_match() {
    let f = fixture();
    assert_eq!(f["lit"], json!(LIT));
    assert_eq!(f["max_lit_outside"], json!(MAX_LIT_OUTSIDE));
    for fr in f["frames"].as_array().unwrap().iter().filter(|fr| exact(fr)) {
        let jpeg = hex(fr["jpeg"].as_str().unwrap());
        let name = fr["name"].as_str().unwrap();
        for c in fr["lit_outside"].as_array().unwrap() {
            match lit_outside(&jpeg, bx(&c["box"])) {
                Ok(v) => assert_eq!(json!(v), c["out"], "{name} {}", c["box"]),
                Err(e) => assert_eq!(json!(e), c["error"], "{name} {}", c["box"]),
            }
        }
        for c in fr["lit_outside_rects"].as_array().unwrap() {
            let got = lit_outside_rects(&jpeg, &rects(&c["rects"]), c["pad"].as_i64().unwrap()).unwrap();
            assert_eq!(json!(got), c["out"], "{name} {} pad {}", c["rects"], c["pad"]);
        }
        for c in fr["check"].as_array().unwrap() {
            let got = check(&jpeg, bx(&c["box"]), c["limit"].as_f64().unwrap()).err();
            assert_eq!(json!(got), c["error"], "{name} {} {}", c["box"], c["limit"]);
        }
    }
}

#[test]
fn box_around_and_formats_match() {
    let f = fixture();
    for c in f["box_around"].as_array().unwrap() {
        let pts: Vec<(i64, i64, i64, i64)> = c["points"].as_array().unwrap().iter().map(bx).collect();
        let got = box_around(&pts, c["margin_x"].as_i64().unwrap(), c["margin_y"].as_i64().unwrap());
        assert_eq!(json!([got.0, got.1, got.2, got.3]), c["out"]);
    }
    for c in f["formats"].as_array().unwrap() {
        let x = c[0].as_f64().unwrap();
        assert_eq!(json!(format_g(x)), c[1], "{x}");
        assert_eq!(json!(format!("{:.2}%", x * 100.0)), c[2], "{x}");
        assert_eq!(json!(format!("{:.1}%", x * 100.0)), c[3], "{x}");
    }
}

#[test]
fn frame_guard_sequences_match() {
    let f = fixture();
    let jpegs: Vec<(String, Vec<u8>)> = f["frames"]
        .as_array()
        .unwrap()
        .iter()
        .map(|fr| {
            (
                fr["name"].as_str().unwrap().to_string(),
                hex(fr["jpeg"].as_str().unwrap()),
            )
        })
        .collect();
    let jpeg = |name: &str| jpegs.iter().find(|(n, _)| n == name).unwrap().1.clone();
    for c in f["guards"].as_array().unwrap() {
        let size = c["size"]
            .as_array()
            .map(|s| (s[0].as_i64().unwrap(), s[1].as_i64().unwrap()));
        let mut g = FrameGuard::new(Some(c["rects"].as_array().unwrap()), size, c["limit"].as_f64().unwrap());
        for feed in c["feeds"].as_array().unwrap() {
            if let Some(l) = feed.get("learn") {
                g.learn(
                    (l[0][0].as_i64().unwrap(), l[0][1].as_i64().unwrap()),
                    l[1].as_array().unwrap(),
                );
                assert_eq!(json!(g.unknown.map(|(w, h)| [w, h])), feed["unknown"]);
                continue;
            }
            let ok = g.call(&jpeg(feed["frame"].as_str().unwrap())).unwrap();
            let state = json!({
                "frame": feed["frame"], "ok": ok, "passed": g.passed, "blocked": g.blocked, "held": g.held,
                "tripped": g.tripped, "worst": g.worst, "unknown": g.unknown.map(|(w, h)| [w, h]),
            });
            assert_eq!(state, *feed, "{c}");
        }
        let log: Vec<Value> = g.log.iter().map(|(w, h, f, ok)| json!([w, h, f, ok])).collect();
        assert_eq!(Value::Array(log), c["log"]);
    }
}

#[test]
fn a_guard_held_too_long_trips() {
    // FrameGuard.held_too_long: held frames for more than max_held_s in a row trip the guard.
    let mut g = FrameGuard::new(None, None, 0.005);
    g.max_held_s = 0.0;
    g.held_since = Some(starling_brain::clock::monotonic() - 1.0);
    assert!(g.held_too_long());
    assert_eq!(g.tripped.as_deref(), Some("frames held (unknown size) for over 0 s"));
}

// ---- tests/test_privacy.py (frames drawn and encoded here, at quality 90)

use starling_brain::capture::gate::{Image, Mode, encode_jpeg};

fn draw(rects: &[(u32, u32, u32, u32, [u8; 3])]) -> Vec<u8> {
    let mut im = Image::new(Mode::Rgb, 400, 300, &[0, 0, 0]);
    for &(x0, y0, x1, y1, c) in rects {
        for y in y0..=y1 {
            for x in x0..=x1 {
                let i = ((y * 400 + x) * 3) as usize;
                im.data[i..i + 3].copy_from_slice(&c);
            }
        }
    }
    encode_jpeg(&im, 90).unwrap()
}

fn app_only() -> Vec<u8> {
    draw(&[(250, 150, 380, 280, [255, 255, 255])]) // the target app's window
}

fn whole_screen() -> Vec<u8> {
    draw(&[
        (250, 150, 380, 280, [255, 255, 255]),
        (0, 0, 200, 120, [0x33, 0x66, 0xcc]),
    ]) // and another app
}

fn win() -> Vec<Value> {
    vec![json!([250, 150, 130, 130])]
}

#[test]
fn test_target_app_only_passes() {
    let bx = box_around(&[(260, 160, 100, 20), (260, 240, 40, 20)], 20, 20);
    assert!(lit_outside(&app_only(), bx).unwrap() < 0.01);
    check(&app_only(), bx, MAX_LIT_OUTSIDE).unwrap();
}

#[test]
fn test_other_apps_in_frame_fail() {
    let bx = box_around(&[(260, 160, 100, 20), (260, 240, 40, 20)], 20, 20);
    assert!(lit_outside(&whole_screen(), bx).unwrap() > 0.1);
    assert!(check(&whole_screen(), bx, MAX_LIT_OUTSIDE).is_err());
}

#[test]
fn test_frame_guard_checks_window_rects_and_fails_closed() {
    let mut g = FrameGuard::new(Some(&win()), None, 0.005);
    assert!(g.call(&app_only()).unwrap() && !g.call(&whole_screen()).unwrap());
    assert!((g.passed, g.blocked) == (1, 1) && g.tripped.is_some());
    assert!(!g.call(&app_only()).unwrap()); // tripped: every later frame is refused too
    assert!(!FrameGuard::new(Some(&[]), None, 0.005).call(&app_only()).unwrap()); // no rects: nothing passes
}

#[test]
fn test_frame_guard_drops_new_sizes_until_it_learns_their_rects() {
    let mut g = FrameGuard::new(Some(&win()), Some((800, 600)), 0.005);
    assert!(!g.call(&app_only()).unwrap() && g.unknown == Some((400, 300)) && g.held == 1 && g.tripped.is_none());
    g.learn((400, 300), &win());
    assert!(g.unknown.is_none() && g.call(&app_only()).unwrap() && !g.call(&whole_screen()).unwrap());
}

#[tokio::test(start_paused = true)]
async fn test_frames_held_over_two_seconds_trip_the_guard() {
    let mut g = FrameGuard::new(Some(&win()), Some((800, 600)), 0.005);
    assert!(!g.call(&app_only()).unwrap() && g.tripped.is_none()); // held, streak starts
    tokio::time::advance(std::time::Duration::from_millis(1500)).await;
    assert!(!g.call(&app_only()).unwrap() && g.tripped.is_none() && !g.held_too_long());
    tokio::time::advance(std::time::Duration::from_millis(1000)).await; // 2.5 s held, no new frame needed
    assert!(g.held_too_long() && g.tripped.as_deref().unwrap().contains("held") && g.held == 2);
}

#[tokio::test(start_paused = true)]
async fn test_a_passing_frame_resets_the_held_streak() {
    let mut g = FrameGuard::new(Some(&win()), Some((800, 600)), 0.005);
    g.call(&app_only()).unwrap();
    tokio::time::advance(std::time::Duration::from_millis(1500)).await;
    g.learn((400, 300), &win());
    assert!(g.call(&app_only()).unwrap()); // learned: passes, streak over
    tokio::time::advance(std::time::Duration::from_millis(1500)).await;
    assert!(!g.held_too_long());
}

#[test]
fn test_lit_outside_share_uses_only_pixels_outside_the_box() {
    // One pixel is inside the (inclusive) box; the other three are all lit.
    let jpeg = encode_jpeg(&Image::new(Mode::Rgb, 2, 2, &[255, 255, 255]), 100).unwrap();
    assert!((lit_outside(&jpeg, (0, 0, 0, 0)).unwrap() - 1.0).abs() <= 0.05);
}
