//! capture/gate.rs held to tests/fixtures/capture_gate.json (docs/starling-port/recorders/capture_gate.py, from
//! Starling's starling/capture/gate.py and the Pillow it runs on), plus tests/test_safety_tasks_capture.py.

use starling_brain::capture::gate::{
    ChangeGate, Image, Mode, THUMB, diff_score, downscale, encode_jpeg, fit_size, thumbnail,
};
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/capture_gate.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn hex(s: &str) -> Vec<u8> {
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
        .collect()
}

fn image(v: &Value) -> Image {
    let mode = match v["mode"].as_str().unwrap() {
        "L" => Mode::L,
        "RGB" => Mode::Rgb,
        "RGBA" => Mode::Rgba,
        m => panic!("{m}"),
    };
    let size = v["size"].as_array().unwrap();
    Image::from_raw(
        mode,
        size[0].as_u64().unwrap() as u32,
        size[1].as_u64().unwrap() as u32,
        hex(v["hex"].as_str().unwrap()),
    )
    .unwrap()
}

fn same(got: &Image, want: &Value, what: &str) {
    let want = image(want);
    assert_eq!(
        (got.mode, got.width, got.height),
        (want.mode, want.width, want.height),
        "{what}"
    );
    if got.data != want.data {
        let diff = got.data.iter().zip(&want.data).filter(|(a, b)| a != b).count();
        panic!("{what}: {diff} of {} bytes differ", want.data.len());
    }
}

#[test]
fn fit_size_matches() {
    let f = fixture();
    assert_eq!(f["thumb"], json!([THUMB.0, THUMB.1]));
    for c in f["fit_size"].as_array().unwrap() {
        let a: Vec<i64> = c["args"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_i64().unwrap())
            .collect();
        let (w, h) = fit_size(a[0], a[1], a[2]);
        assert_eq!(json!([w, h]), c["out"], "{a:?}");
    }
}

#[test]
fn convert_and_resize_match_pillow() {
    let f = fixture();
    for c in f["convert"].as_array().unwrap() {
        let src = image(&c["src"]);
        if let Some(l) = c.get("L") {
            same(&src.convert(Mode::L), l, "convert L");
        }
        if let Some(rgb) = c.get("RGB") {
            same(&src.convert(Mode::Rgb), rgb, "convert RGB");
        }
    }
    let cases = f["resize"].as_array().unwrap();
    for (i, c) in cases.iter().enumerate() {
        let src = image(&c["src"]);
        let size = c["size"].as_array().unwrap();
        let out = src.resize_bilinear(size[0].as_u64().unwrap() as u32, size[1].as_u64().unwrap() as u32);
        same(
            &out,
            &c["out"],
            &format!(
                "resize case {i}: {:?} {}x{} -> {size:?}",
                src.mode, src.width, src.height
            ),
        );
    }
    assert!(cases.len() > 40);
}

#[test]
fn thumbnail_downscale_and_diff_match() {
    let f = fixture();
    for c in f["thumbnail"].as_array().unwrap() {
        same(&thumbnail(&image(&c["src"])), &c["thumbnail"], "thumbnail");
    }
    for c in f["downscale"].as_array().unwrap() {
        same(
            &downscale(&image(&c["src"]), c["max_edge"].as_i64().unwrap()),
            &c["out"],
            "downscale",
        );
    }
    for c in f["diff_score"].as_array().unwrap() {
        let a = c["a"].as_object().map(|_| image(&c["a"]));
        assert_eq!(json!(diff_score(a.as_ref(), &image(&c["b"]))), c["out"]);
    }
}

#[test]
fn change_gate_sequences_match() {
    for c in fixture()["change_gate"].as_array().unwrap() {
        let mut gate = ChangeGate::new(c["threshold"].as_f64().unwrap(), c["heartbeat_s"].as_f64().unwrap());
        let get = |name: &str| match name {
            "black" => Image::new(Mode::Rgb, 200, 100, &[0, 0, 0]),
            "white" => Image::new(Mode::Rgb, 200, 100, &[255, 255, 255]),
            other => image(&c["images"][other]),
        };
        for s in c["steps"].as_array().unwrap() {
            let (keep, changed, score) = gate.check(&get(s["image"].as_str().unwrap()), s["t"].as_f64().unwrap());
            assert_eq!(json!([keep, changed, score]), s["out"], "{c}");
        }
    }
}

// ---- tests/test_safety_tasks_capture.py

#[test]
fn test_fit_and_downscale() {
    assert_eq!(fit_size(3024, 1964, 1280), (1280, 831));
    assert_eq!(fit_size(800, 600, 1280), (800, 600));
    let img = downscale(&Image::new(Mode::Rgb, 2560, 1600, &[0, 0, 0]), 1280);
    assert_eq!(img.size(), (1280, 800));
    let jpeg = encode_jpeg(&img, 70).unwrap();
    assert_eq!(&jpeg[..2], b"\xff\xd8");
    assert_eq!(&jpeg[jpeg.len() - 2..], b"\xff\xd9");
    let f = fixture();
    assert_eq!(f["jpeg"], json!({"head": "ffd8", "tail": "ffd9"}));
}

#[test]
fn test_change_gate() {
    let mut g = ChangeGate::new(2.0, 1.0);
    let black = Image::new(Mode::Rgb, 200, 100, &[0, 0, 0]);
    let white = Image::new(Mode::Rgb, 200, 100, &[255, 255, 255]);
    let first = g.check(&black, 0.0);
    assert_eq!((first.0, first.1), (true, true));
    assert_eq!(g.check(&black, 0.2), (false, false, 0.0));
    let (keep, changed, score) = g.check(&white, 0.4);
    assert!(keep && changed && score > 200.0);
    let hb = g.check(&white, 1.5);
    assert_eq!((hb.0, hb.1), (true, false)); // heartbeat
}

#[test]
fn encoded_jpeg_decodes_to_the_image() {
    // The bytes are the jpeg-encoder crate's, not libjpeg's: check that they hold the picture.
    let img = Image::new(Mode::Rgb, 64, 32, &[10, 200, 30]);
    let jpeg = encode_jpeg(&img, 70).unwrap();
    let gray = starling_brain::privacy::decode_gray(&jpeg).unwrap();
    assert_eq!(gray.size(), (64, 32));
    let want = img.convert(Mode::L).data[0] as i32;
    assert!(
        gray.data.iter().all(|v| (*v as i32 - want).abs() <= 3),
        "{want} {:?}",
        &gray.data[..8]
    );
}
