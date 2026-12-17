//! act/mapping.rs held to tests/fixtures/act_mapping.json, recorded from Starling's starling/act/mapping.py
//! (docs/starling-port/recorders/act_mapping.py), plus the mapping tests of tests/test_act.py.

use starling_brain::act::mapping::Mapping;
use starling_brain::types::{DisplayGeometry, Frame};
use serde_json::{Value, json};

fn fixture() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/act_mapping.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn mapping_of(m: &Value) -> Mapping {
    Mapping {
        shot_w: m["shot_w"].as_i64().unwrap(),
        shot_h: m["shot_h"].as_i64().unwrap(),
        origin_x: m["origin_x"].as_f64().unwrap(),
        origin_y: m["origin_y"].as_f64().unwrap(),
        width_pt: m["width_pt"].as_f64().unwrap(),
        height_pt: m["height_pt"].as_f64().unwrap(),
        display_id: m["display_id"].as_i64().unwrap(),
    }
}

fn f(v: &Value) -> f64 {
    v.as_f64().unwrap()
}

#[test]
fn to_global_to_shot_and_scale_delta_match() {
    let fx = fixture();
    let mut n = 0;
    for c in fx["cases"].as_array().unwrap() {
        let m = mapping_of(&c["mapping"]);
        for p in c["to_global"].as_array().unwrap() {
            let (gx, gy) = m.to_global(f(&p[0]), f(&p[1]));
            assert_eq!(json!([gx, gy]), p[2], "{m:?} to_global {p}");
            n += 1;
        }
        for p in c["to_shot"].as_array().unwrap() {
            let got = m.to_shot(f(&p[0]), f(&p[1])).map(|(x, y)| json!([x, y]));
            assert_eq!(got.unwrap_or(Value::Null), p[2], "{m:?} to_shot {p}");
            n += 1;
        }
        for p in c["scale_delta"].as_array().unwrap() {
            let (dx, dy) = m.scale_delta(f(&p[0]), f(&p[1]));
            assert_eq!(json!([dx, dy]), p[2], "{m:?} scale_delta {p}");
            n += 1;
        }
    }
    assert!(n > 2000);
}

#[test]
fn for_frame_matches() {
    for c in fixture()["for_frame"].as_array().unwrap() {
        let mut frame = Frame::new(
            Vec::new(),
            c["width"].as_i64().unwrap(),
            c["height"].as_i64().unwrap(),
            0.0,
        );
        if let Some(d) = c["display"].as_object() {
            frame.display = Some(DisplayGeometry {
                display_id: d["display_id"].as_i64().unwrap(),
                x: f(&d["x"]),
                y: f(&d["y"]),
                width_pt: f(&d["width_pt"]),
                height_pt: f(&d["height_pt"]),
                scale: f(&d["scale"]),
                is_main: d["is_main"].as_bool().unwrap(),
            });
        }
        let m = Mapping::for_frame(&frame);
        assert_eq!(m, mapping_of(&c["mapping"]));
        let (x, y) = m.to_global(frame.width as f64 / 2.0, frame.height as f64 / 2.0);
        assert_eq!(json!([x, y]), c["center"]);
    }
}

const RETINA: Mapping = Mapping {
    shot_w: 1280,
    shot_h: 831,
    origin_x: 0.0,
    origin_y: 0.0,
    width_pt: 1512.0,
    height_pt: 982.0,
    display_id: 0,
};

#[test]
fn test_retina_mapping_to_points() {
    let (x, y) = RETINA.to_global(640.0, 415.0);
    assert!((x - 756.6).abs() < 1.0 && (y - 491.0).abs() < 1.0);
    assert_eq!(RETINA.to_global(0.0, 0.0), (0.6, 0.6));
    // clamps outside points into the screenshot
    let (gx, gy) = RETINA.to_global(5000.0, -5.0);
    assert!(gx < 1512.0 && gy < 1.0);
}

#[test]
fn test_secondary_display_with_negative_origin() {
    let m = Mapping::new(1280, 720, -1920.0, -200.0, 1920.0, 1080.0);
    let (gx, gy) = m.to_global(0.0, 0.0);
    assert!(gx < -1918.0 && gy < -198.0);
    assert_eq!(m.to_shot(gx, gy), Some((0, 0)));
    assert_eq!(m.to_shot(10.0, 10.0), None); // main display point, not on this one
}

#[test]
fn test_mapping_from_frame() {
    let d = DisplayGeometry::new(7, 100.0, 50.0, 1000.0, 500.0).with_scale(2.0);
    let f = Frame::new(Vec::new(), 500, 250, 0.0).with_display(d);
    assert_eq!(Mapping::for_frame(&f).to_global(250.0, 125.0), (601.0, 301.0));
}
