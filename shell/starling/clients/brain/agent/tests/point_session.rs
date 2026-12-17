//! Port of Starling's tests/test_pointer.py (MIT): the pointer lane end to end against a fake dexter-server that
//! speaks protocol 106 over an in-memory socket (the Python's runs over a unix socket), plus the gesture, grammar
//! and config tests. No TCP, no model, no real screen: frames are JPEGs made here, lines go to a recording dispatch.
//!
//! Not ported here: the Brain and Session tests (test_planner_point_line_*, test_point_without_a_pointer_*,
//! test_pointer_lines_cannot_nest_a_point, test_background_point_*, test_session_builds_a_pointer_*) belong to the
//! brain.loop and server.session ports; test_doctor_pointer_check and the CLI half of
//! test_url_errors_never_print_a_secret test cli.py, and test_mcp_point_tool_* tests mcp/, neither ported.

use std::collections::HashSet;
use std::sync::{Arc, Mutex};

use starling_brain::capture::gate::{Image, Mode, encode_jpeg};
use starling_brain::capture::ring::FrameRing;
use starling_brain::commands::{Parsed, parse_line};
use starling_brain::config::{Config, Env, load_config_in};
use starling_brain::point::dexter::{
    BoxFut, DexterConnect, DexterPointer, DexterSocket, Dispatch, PointResult, ShouldStop, SocketError, decode_rgb,
    probe,
};
use starling_brain::point::gestures::{Gesture, Lane, classify_default};
use starling_brain::point::wire::{self, MsgValue, Rect, WsMessage};
use starling_brain::point::{cleartext_remote, get_pointer, guard_for, pointer_url};
use starling_brain::privacy::box_around;
use starling_brain::types::Frame;
use tokio::sync::{Mutex as AsyncMutex, mpsc};

const W: u32 = 400;
const H: u32 = 300;
/// the target app's window in frame px; black elsewhere
const APP: (u32, u32, u32, u32) = (100, 80, 300, 220);

fn paste(img: &mut Image, (x0, y0, x1, y1): (u32, u32, u32, u32), color: [u8; 3]) {
    for y in y0..y1 {
        for x in x0..x1 {
            let i = ((y * img.width + x) * 3) as usize;
            img.data[i..i + 3].copy_from_slice(&color);
        }
    }
}

fn masked_jpeg(outside: bool) -> Vec<u8> {
    let mut im = Image::new(Mode::Rgb, W, H, &[0, 0, 0]);
    paste(&mut im, APP, [200, 200, 200]);
    if outside {
        paste(&mut im, (0, 0, 60, 60), [255, 255, 255]); // something that is not the app
    }
    encode_jpeg(&im, 90).unwrap()
}

fn ring_with(jpeg: Vec<u8>) -> FrameRing {
    let ring = FrameRing::default();
    ring.push(Frame::new(jpeg, W as i64, H as i64, 0.0), Some(1));
    ring
}

fn pack(kind: &str, fields: Vec<(&str, MsgValue)>) -> Vec<u8> {
    wire::pack(kind, fields)
}

fn int(v: i64) -> MsgValue {
    MsgValue::Int(v as i128)
}

fn server_config() -> Vec<(&'static str, MsgValue)> {
    vec![
        ("protocol_version", int(106)),
        ("control_hz", int(30)),
        (
            "image_schedule",
            MsgValue::map([
                ("request_stride", int(4)),
                ("images_per_request", int(1)),
                ("image_stride", int(1)),
                ("image_on_every_capture", MsgValue::Bool(true)),
            ]),
        ),
        (
            "play",
            MsgValue::map([
                ("button_threshold", MsgValue::Float(0.5)),
                ("cursor_deadzone", MsgValue::Float(0.0)),
                ("scroll_threshold", MsgValue::Float(0.5)),
                ("scroll_gain", MsgValue::Float(1.0)),
            ]),
        ),
        (
            "combine",
            MsgValue::map([
                ("name", MsgValue::str("play_steps")),
                ("numbers", MsgValue::Map(vec![])),
            ]),
        ),
        ("model", MsgValue::str("dexter-1-0.8b")),
        ("allowed_features", MsgValue::Array(vec![])),
    ]
}

type Row = [f64; 5];

fn rows(x: f64, y: f64, left: [u8; 4], right: f64, scroll: f64) -> Vec<Row> {
    (0..4)
        .map(|i| {
            [
                x,
                y,
                left[i] as f64,
                if i == 0 { right } else { 0.0 },
                if i == 0 { scroll } else { 0.0 },
            ]
        })
        .collect()
}

fn mv(x: f64, y: f64) -> Vec<Row> {
    rows(x, y, [0, 0, 0, 0], 0.0, 0.0)
}

fn click(x: f64, y: f64) -> Vec<Row> {
    rows(x, y, [1, 0, 0, 0], 0.0, 0.0)
}

type Step = (Vec<Row>, Option<&'static str>);

/// Speaks protocol 106. Answers each requested obs with the next scripted step.
#[derive(Default)]
struct FakeState {
    steps: Vec<Step>,
    capture: Option<Rect>,
    /// (type, the map without its frame)
    seen: Vec<(String, MsgValue)>,
    obs_sizes: HashSet<(u32, u32)>,
}

#[derive(Clone, Default)]
struct FakeDexter(Arc<Mutex<FakeState>>);

impl FakeDexter {
    fn new(steps: Vec<Step>) -> FakeDexter {
        FakeDexter(Arc::new(Mutex::new(FakeState {
            steps,
            ..FakeState::default()
        })))
    }

    fn kinds(&self) -> Vec<String> {
        self.0.lock().unwrap().seen.iter().map(|(k, _)| k.clone()).collect()
    }

    fn seen(&self, kind: &str) -> Vec<MsgValue> {
        self.0
            .lock()
            .unwrap()
            .seen
            .iter()
            .filter(|(k, _)| k == kind)
            .map(|(_, v)| v.clone())
            .collect()
    }

    fn obs_sizes(&self) -> HashSet<(u32, u32)> {
        self.0.lock().unwrap().obs_sizes.clone()
    }

    /// The replies to one client message.
    fn handle(&self, data: &[u8]) -> Vec<Vec<u8>> {
        let raw = wire::unpackb(data).unwrap();
        let MsgValue::Map(items) = &raw else { panic!() };
        let get = |k: &str| raw.get(k).cloned().unwrap();
        let s = |k: &str| match raw.get(k) {
            Some(MsgValue::Str(s)) => s.clone(),
            other => panic!("{other:?}"),
        };
        let kind = s("type");
        let mut st = self.0.lock().unwrap();
        let without_frame = MsgValue::Map(
            items
                .iter()
                .filter(|(k, _)| *k != MsgValue::str("frame"))
                .cloned()
                .collect(),
        );
        st.seen.push((kind.clone(), without_frame));
        let frame_size = |st: &mut FakeState| {
            if let Some(MsgValue::Bin(jpeg)) = raw.get("frame") {
                let im = decode_rgb(jpeg).unwrap();
                st.obs_sizes.insert((im.width, im.height));
            }
        };
        match kind.as_str() {
            "config" => vec![pack("server_config", server_config())],
            "view" => {
                let c = st.capture.unwrap_or(Rect::new(50, 40, 300, 220));
                vec![pack("view_set", vec![("capture", c.to_map())])]
            }
            "warmup" => {
                frame_size(&mut st);
                vec![pack("warmup_done", vec![])]
            }
            "session_begin" => vec![pack("session_ready", vec![("session_id", get("session_id"))])],
            "session_end" => vec![pack("session_ended", vec![("session_id", get("session_id"))])],
            "obs" => {
                frame_size(&mut st);
                let MsgValue::Int(fid) = get("frame_id") else { panic!() };
                let mut out = vec![pack(
                    "obs_ack",
                    vec![("session_id", get("session_id")), ("frame_id", get("frame_id"))],
                )];
                if get("request") == MsgValue::Bool(true) && !st.steps.is_empty() {
                    let (step_rows, status) = st.steps.remove(0);
                    let mut msg = vec![
                        ("session_id", get("session_id")),
                        (
                            "rows",
                            MsgValue::Array(
                                step_rows
                                    .iter()
                                    .map(|r| MsgValue::Array(r.iter().map(|v| MsgValue::Float(*v)).collect()))
                                    .collect(),
                            ),
                        ),
                        ("first_frame_id", MsgValue::Int(fid + 2)),
                        ("read_frame_id", MsgValue::Int(fid)),
                        ("inference_ms", MsgValue::Float(12.5)),
                    ];
                    if let Some(status) = status {
                        msg.push(("step_status", MsgValue::str(status)));
                    }
                    out.push(pack("actions", msg));
                }
                out
            }
            _ => vec![],
        }
    }
}

struct FakeSocket {
    fake: FakeDexter,
    to_client: mpsc::UnboundedSender<Vec<u8>>,
    from_server: AsyncMutex<mpsc::UnboundedReceiver<Vec<u8>>>,
}

impl DexterSocket for FakeSocket {
    fn send(&self, data: Vec<u8>) -> BoxFut<'_, Result<(), SocketError>> {
        Box::pin(async move {
            for reply in self.fake.handle(&data) {
                let _ = self.to_client.send(reply);
            }
            Ok(())
        })
    }

    fn recv(&self) -> BoxFut<'_, Result<WsMessage, SocketError>> {
        Box::pin(async move {
            match self.from_server.lock().await.recv().await {
                Some(data) => Ok(WsMessage::Binary(data)),
                None => Err(SocketError::new("ConnectionClosedOK", "closed", false)),
            }
        })
    }

    fn close(&self) -> BoxFut<'_, Result<(), SocketError>> {
        Box::pin(async { Ok(()) })
    }
}

impl DexterConnect for FakeDexter {
    fn connect<'a>(
        &'a self,
        _url: &'a str,
        _key: Option<&'a str>,
    ) -> BoxFut<'a, Result<Arc<dyn DexterSocket>, SocketError>> {
        Box::pin(async move {
            let (tx, rx) = mpsc::unbounded_channel();
            let s: Arc<dyn DexterSocket> = Arc::new(FakeSocket {
                fake: self.clone(),
                to_client: tx,
                from_server: AsyncMutex::new(rx),
            });
            Ok(s)
        })
    }
}

fn recording(ok: bool) -> (Dispatch, Arc<Mutex<Vec<String>>>) {
    let lines = Arc::new(Mutex::new(Vec::new()));
    let l = lines.clone();
    let d: Dispatch = Arc::new(move |line: String| {
        l.lock().unwrap().push(line);
        Box::pin(async move { Ok(ok) })
    });
    (d, lines)
}

fn never_stop() -> ShouldStop {
    Arc::new(|| false)
}

fn pointer(fake: &FakeDexter) -> DexterPointer {
    let mut p = DexterPointer::new("ws://127.0.0.1:8770/ws")
        .unwrap()
        .with_connect(Arc::new(fake.clone()));
    p.max_seconds = 3.0;
    p
}

async fn run_pointer(
    steps: Vec<Step>,
    guard: Option<starling_brain::point::Guard>,
    jpeg: Option<Vec<u8>>,
    dispatch_ok: bool,
    stop_after_press: bool,
) -> (PointResult, Vec<String>, FakeDexter) {
    let fake = FakeDexter::new(steps);
    let mut p = pointer(&fake);
    p.guard = guard;
    let (dispatch, lines) = recording(dispatch_ok);
    let ring = ring_with(jpeg.unwrap_or_else(|| masked_jpeg(false)));
    let result = p
        .run(
            "Click the \"Search\" button",
            &ring,
            dispatch,
            never_stop(),
            stop_after_press,
        )
        .await;
    let lines = lines.lock().unwrap().clone();
    (result, lines, fake)
}

fn get_int(m: &MsgValue, k: &str) -> i64 {
    match m.get(k) {
        Some(MsgValue::Int(i)) => *i as i64,
        other => panic!("{k}: {other:?}"),
    }
}

// ------------------------------------------------------------------ gestures

#[test]
fn test_classify_reads_each_dexter_gesture() {
    let k = |r: Vec<Row>, held| classify_default(&r, held).unwrap();
    assert_eq!(k(mv(0.2, 0.3), false).kind, "move");
    assert_eq!(k(click(0.2, 0.3), false).kind, "click");
    assert_eq!(k(rows(0.2, 0.3, [1, 0, 1, 0], 0.0, 0.0), false).kind, "double");
    assert_eq!(k(rows(0.2, 0.3, [0, 0, 0, 0], 1.0, 0.0), false).kind, "right");
    let up = k(rows(0.2, 0.3, [0, 0, 0, 0], 0.0, 1.0), false);
    let down = k(rows(0.2, 0.3, [0, 0, 0, 0], 0.0, -1.0), false);
    assert_eq!((up.kind.as_str(), up.ticks, down.ticks), ("scroll", 1.0, -1.0));
    assert_eq!(k(rows(0.2, 0.3, [1, 1, 1, 1], 0.0, 0.0), false).kind, "hold");
    assert_eq!(k(rows(0.2, 0.3, [1, 1, 1, 1], 0.0, 0.0), true).kind, "hold");
    assert_eq!(k(click(0.2, 0.3), true).kind, "release");
}

#[test]
fn test_lane_maps_gestures_to_gated_starling_lines() {
    let mut lane = Lane::new(Rect::new(50, 40, 300, 200));
    let g = Gesture::new;
    assert_eq!(lane.lines(&g("move", 0.5, 0.5)), ["move 200 140"]);
    assert!(lane.lines(&g("move", 0.501, 0.5)).is_empty()); // under 3 px
    assert_eq!(lane.lines(&g("click", 0.0, 0.0)), ["click 50 40"]);
    assert_eq!(lane.lines(&g("double", 1.0, 1.0)), ["double 349 239"]); // clamped inside the capture
    assert_eq!(lane.lines(&g("right", 0.5, 0.5)), ["click 200 140 right"]);
    assert_eq!(
        lane.lines(&g("scroll", 0.5, 0.5).with_ticks(2.0)),
        ["scroll 200 140 0 -80"]
    ); // up
    assert_eq!(
        lane.lines(&g("scroll", 0.5, 0.5).with_ticks(-1.0)),
        ["scroll 200 140 0 40"]
    ); // down
    // A hold presses nothing; the release sends one drag (or a click if it did not move).
    assert!(lane.lines(&g("hold", 0.1, 0.1)).is_empty());
    assert!(lane.lines(&g("hold", 0.5, 0.1)).is_empty());
    assert_eq!(lane.lines(&g("release", 0.9, 0.1)), ["drag 80 60 320 60"]);
    assert!(lane.lines(&g("hold", 0.1, 0.1)).is_empty());
    assert_eq!(lane.lines(&g("release", 0.1, 0.1)), ["click 80 60"]);
    for line in &lane.sent {
        assert!(
            matches!(
                parse_line(line, Some(400), Some(300), 0, None),
                Some(Parsed::Command(_))
            ),
            "{line}"
        );
    }
}

#[test]
fn test_point_line_grammar() {
    let Some(Parsed::Command(p)) = parse_line("point \"Click the \\\"Apply\\\" button\"", None, None, 0, None) else {
        panic!()
    };
    assert_eq!(p.verb, "point");
    assert_eq!(p.args["text"], "Click the \"Apply\" button");
    assert!(matches!(
        parse_line("point \"\"", None, None, 0, None),
        Some(Parsed::Rejected(_))
    ));
    let long = format!("point \"{}\"", "x".repeat(201));
    assert!(matches!(
        parse_line(&long, None, None, 0, None),
        Some(Parsed::Rejected(_))
    ));
    assert!(parse_line("Point the mouse at the button", None, None, 0, None).is_none()); // prose
}

// ------------------------------------------------------------ end to end

#[tokio::test(start_paused = true)]
async fn test_pointer_streams_masked_capture_and_maps_steps_to_lines() {
    let steps = vec![
        (mv(0.5, 0.5), None),    // move toward the button
        (click(0.5, 0.5), None), // click it
        (mv(0.5, 0.5), Some("complete")),
    ];
    let (result, lines, fake) = run_pointer(steps, None, None, true, false).await;
    assert_eq!(result.status, "done", "{result:?}");
    assert_eq!(lines, ["click 200 150"]); // the move is under 3 px from the start point
    assert_eq!(result.steps, 3);
    assert_eq!(result.step_ms.len(), 3);
    assert_eq!(result.inference_ms, vec![12.5; 3]);
    let kinds = fake.kinds();
    assert_eq!(kinds[..5], ["config", "view", "warmup", "session_begin", "instruction"]);
    assert_eq!(kinds.last().unwrap(), "session_end");
    let view = &fake.seen("view")[0];
    assert_eq!(
        view.get("display").unwrap(),
        &Rect::new(0, 0, W as i64, H as i64).to_map()
    );
    // The view asks for the lit (unmasked) app region only.
    let wanted = view.get("wanted").unwrap();
    assert!((get_int(wanted, "x") - APP.0 as i64).abs() <= 2);
    assert!((get_int(wanted, "w") - (APP.2 - APP.0) as i64).abs() <= 3);
    assert_eq!(fake.obs_sizes(), HashSet::from([(300, 220)])); // every frame cropped to the capture the server set
    let instruction = &fake.seen("instruction")[0];
    assert_eq!(
        instruction.get("text"),
        Some(&MsgValue::str("Click the \"Search\" button"))
    );
    let obs = fake.seen("obs");
    for o in &obs {
        let Some(MsgValue::Array(state)) = o.get("state") else {
            panic!()
        };
        assert_eq!(state.len(), 5);
    }
    let ids: Vec<i64> = obs.iter().map(|o| get_int(o, "frame_id")).collect();
    let mut sorted = ids.clone();
    sorted.sort();
    sorted.dedup();
    assert_eq!(ids, sorted);
    assert_eq!(result.lines, ["click 200 150"]);
    assert_eq!(result.capture, Some(Rect::new(50, 40, 300, 220)));
}

#[tokio::test(start_paused = true)]
async fn test_pointer_times_out_without_the_last_command_ack() {
    let steps = vec![(click(0.5, 0.5), None), (mv(0.5, 0.5), Some("complete"))];
    let lines = Arc::new(Mutex::new(Vec::new()));
    let l = lines.clone();
    let dispatch: Dispatch = Arc::new(move |line: String| {
        l.lock().unwrap().push(line);
        Box::pin(std::future::pending())
    });
    let fake = FakeDexter::new(steps);
    let mut p = pointer(&fake);
    p.step_timeout_s = 0.01;
    let result = p
        .run(
            "Click Search",
            &ring_with(masked_jpeg(false)),
            dispatch,
            never_stop(),
            false,
        )
        .await;
    assert_eq!(*lines.lock().unwrap(), ["click 200 150"]);
    assert_eq!((result.steps, result.status.as_str()), (2, "timeout"));
    assert!(result.detail.contains("acknowledgement"), "{result:?}");
}

#[tokio::test(start_paused = true)]
async fn test_dry_run_stops_after_the_first_press() {
    let mut steps = vec![(mv(0.2, 0.2), None), (rows(0.2, 0.2, [1, 0, 1, 0], 0.0, 0.0), None)];
    steps.extend(std::iter::repeat_n((mv(0.2, 0.2), None), 20));
    let (result, lines, _) = run_pointer(steps, None, None, true, true).await;
    assert_eq!(result.status, "pressed");
    assert_eq!(lines, ["move 110 84", "double 110 84"]);
    assert!(result.first_press_ms.is_some());
}

fn app_guard() -> starling_brain::point::Guard {
    let bx = box_around(
        &[(
            APP.0 as i64,
            APP.1 as i64,
            (APP.2 - APP.0) as i64,
            (APP.3 - APP.1) as i64,
        )],
        0,
        0,
    );
    let cfg = Config {
        pointer_guard_box: format!("{},{},{},{}", bx.0, bx.1, bx.2, bx.3),
        ..Config::default()
    };
    guard_for(&cfg).unwrap().unwrap()
}

#[tokio::test(start_paused = true)]
async fn test_frame_guard_refuses_before_anything_is_sent() {
    let (result, lines, fake) = run_pointer(
        vec![(mv(0.5, 0.5), Some("complete"))],
        Some(app_guard()),
        Some(masked_jpeg(true)),
        true,
        false,
    )
    .await;
    assert_eq!(result.status, "error");
    assert!(result.detail.contains("frame guard"), "{result:?}");
    assert!(fake.kinds().is_empty() && lines.is_empty()); // no connection, no frame
    let (ok, _, fake) = run_pointer(
        vec![(mv(0.5, 0.5), Some("complete"))],
        Some(app_guard()),
        None,
        true,
        false,
    )
    .await;
    assert_eq!(ok.status, "done");
    assert!(!fake.obs_sizes().is_empty());
}

#[tokio::test(start_paused = true)]
async fn test_guard_failure_mid_run_has_its_own_error_and_drops_queued_lines() {
    let ring = Arc::new(ring_with(masked_jpeg(false)));
    let lines = Arc::new(Mutex::new(Vec::new()));
    let (l, r) = (lines.clone(), ring.clone());
    let dispatch: Dispatch = Arc::new(move |line: String| {
        let n = {
            let mut v = l.lock().unwrap();
            v.push(line);
            v.len()
        };
        let r = r.clone();
        Box::pin(async move {
            if n == 1 {
                tokio::time::sleep(std::time::Duration::from_millis(400)).await; // the second click gets queued meanwhile
                r.push(Frame::new(masked_jpeg(true), W as i64, H as i64, 1.0), Some(2));
                tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            }
            Ok(true)
        })
    });
    let mut steps = vec![(click(0.3, 0.3), None), (click(0.6, 0.6), None)];
    steps.extend(std::iter::repeat_n((mv(0.6, 0.6), None), 30));
    let fake = FakeDexter::new(steps);
    let mut p = pointer(&fake);
    p.guard = Some(app_guard());
    let result = p.run("Click OK", &ring, dispatch, never_stop(), false).await;
    assert_eq!(result.status, "error");
    assert!(
        result.detail.starts_with("frame guard refused a frame mid-run"),
        "{result:?}"
    );
    assert_eq!(*lines.lock().unwrap(), ["click 140 106"]); // the queued second click was dropped
}

#[tokio::test(start_paused = true)]
async fn test_a_denied_line_stops_the_pointer() {
    let mut steps = vec![(click(0.3, 0.3), None)];
    steps.extend(std::iter::repeat_n((mv(0.3, 0.3), None), 20));
    let (result, lines, _) = run_pointer(steps, None, None, false, false).await;
    assert_eq!(result.status, "stopped");
    assert_eq!(lines, ["click 140 106"]);
}

#[tokio::test(start_paused = true)]
async fn test_repeated_presses_stop_at_the_limit() {
    // The app shows no effect (locked screen, slow app): Dexter keeps clicking.
    let steps = std::iter::repeat_n((click(0.3, 0.3), None), 20).collect();
    let (result, lines, _) = run_pointer(steps, None, None, true, false).await;
    assert_eq!(result.status, "stopped");
    assert!(result.detail.contains("press limit"), "{result:?}");
    assert_eq!(lines, ["click 140 106", "click 140 106"]);
}

struct Refuse;

impl DexterConnect for Refuse {
    fn connect<'a>(
        &'a self,
        _url: &'a str,
        _key: Option<&'a str>,
    ) -> BoxFut<'a, Result<Arc<dyn DexterSocket>, SocketError>> {
        Box::pin(async { Err(SocketError::new("ConnectionRefusedError", "", true)) })
    }
}

#[tokio::test(start_paused = true)]
async fn test_unreachable_server_is_an_error_not_a_crash() {
    let p = DexterPointer::new("ws://127.0.0.1:9/ws")
        .unwrap()
        .with_connect(Arc::new(Refuse));
    let (dispatch, _) = recording(true);
    let result = p
        .run(
            "Click OK",
            &ring_with(masked_jpeg(false)),
            dispatch,
            never_stop(),
            false,
        )
        .await;
    assert_eq!(result.status, "error");
    assert!(result.detail.contains("cannot reach"), "{result:?}");
    // Without a connector the pointer cannot reach anything either.
    let p = DexterPointer::new("ws://127.0.0.1:9/ws").unwrap();
    let (dispatch, _) = recording(true);
    let result = p
        .run(
            "Click OK",
            &ring_with(masked_jpeg(false)),
            dispatch,
            never_stop(),
            false,
        )
        .await;
    assert!(
        result.status == "error" && result.detail.contains("cannot reach"),
        "{result:?}"
    );
}

#[tokio::test(start_paused = true)]
async fn should_stop_and_blank_instructions_end_the_run() {
    let fake = FakeDexter::new(std::iter::repeat_n((mv(0.5, 0.5), None), 50).collect());
    let p = pointer(&fake);
    let (dispatch, _) = recording(true);
    let result = p
        .run(
            "   ",
            &ring_with(masked_jpeg(false)),
            dispatch.clone(),
            never_stop(),
            false,
        )
        .await;
    assert_eq!(
        (result.status.as_str(), result.detail.as_str()),
        ("error", "empty instruction")
    );
    let result = p
        .run("Click OK", &FrameRing::default(), dispatch.clone(), never_stop(), false)
        .await;
    assert_eq!((result.status.as_str(), result.detail.as_str()), ("error", "no frame"));
    let result = p
        .run(
            "Click OK",
            &ring_with(masked_jpeg(false)),
            dispatch,
            Arc::new(|| true),
            false,
        )
        .await;
    assert_eq!(
        (result.status.as_str(), result.detail.as_str()),
        ("stopped", "interrupted")
    );
    assert_eq!(fake.kinds().last().unwrap(), "session_end");
}

#[tokio::test(start_paused = true)]
async fn a_run_without_done_times_out() {
    let fake = FakeDexter::new(Vec::new());
    let mut p = pointer(&fake);
    p.max_seconds = 1.0;
    let (dispatch, _) = recording(true);
    let result = p
        .run(
            "Click OK",
            &ring_with(masked_jpeg(false)),
            dispatch,
            never_stop(),
            false,
        )
        .await;
    assert_eq!(
        (result.status.as_str(), result.detail.as_str()),
        ("timeout", "no done after 1 s")
    );
    // About 30 frames a second went out, each obs with a rising frame id.
    let n = fake.seen("obs").len();
    assert!((25..=35).contains(&n), "{n}");
}

// ------------------------------------------------------ config and session

#[test]
fn test_pointer_config_and_url_rules() {
    let env = Env::from_pairs([
        ("STARLING_POINTER", "dexter"),
        ("STARLING_DEXTER_URL", "ws://127.0.0.1:8770/ws"),
    ]);
    let dir = std::env::temp_dir().join(format!("ff-point-cfg-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let empty = dir.join("empty.toml");
    std::fs::write(&empty, "").unwrap();
    let cfg = load_config_in(Some(&empty), None, &env, &[], &dir.join("none.toml")).unwrap();
    assert_eq!(pointer_url(&cfg.pointer, &cfg).unwrap(), "ws://127.0.0.1:8770/ws");
    assert_eq!(
        pointer_url("dexter:wss://gpu.example:443/ws", &cfg).unwrap(),
        "wss://gpu.example:443/ws"
    );
    for bad in [
        "dexter:http://x/ws",
        "dexter:ws://x/other",
        "dexter:ws://x/ws?a=1",
        "other",
    ] {
        assert!(pointer_url(bad, &cfg).is_err(), "{bad}");
    }
    assert!(pointer_url("dexter", &Config::default()).is_err());
    assert!(get_pointer("", &cfg, None).unwrap().is_none() && get_pointer("off", &cfg, None).unwrap().is_none());
    assert!(cleartext_remote("ws://10.0.0.5:8765/ws").unwrap());
    assert!(!cleartext_remote("ws://127.0.0.1:8770/ws").unwrap());
    assert!(!cleartext_remote("wss://gpu.example/ws").unwrap());
    for local in ["ws://127.0.0.2:8770/ws", "ws://localhost:8770/ws", "ws://[::1]:8770/ws"] {
        assert!(!cleartext_remote(local).unwrap() && pointer_url(&format!("dexter:{local}"), &cfg).is_ok());
    }
    assert!(cleartext_remote("ws://gpu.local:8765/ws").unwrap()); // a name may resolve anywhere
    let e = pointer_url(&format!("dexter:wss://me:secret{}gpu.example/ws", '@'), &cfg).unwrap_err();
    assert!(e.0.contains("user or password"), "{e}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_url_errors_never_print_a_secret() {
    let at = '@';
    let bad = [
        format!("http://user:hunter2{at}gpu.example/ws"), // wrong scheme and a password
        format!("wss://user:hunter2{at}gpu.example/ws"),
        format!("user:hunter2{at}gpu.example/ws"), // no scheme at all
        format!("ftp://hunter2{at}gpu.example"),
        format!("ws://hunter2{at}gpu.example:99999/ws"),
        "ws://[hunter2/ws".to_string(),          // not a URL
        "http://hunter2.example/ws".to_string(), // wrong scheme: the host must not be echoed either
    ];
    for url in bad {
        let e = starling_brain::point::check_url(&url).unwrap_err();
        assert!(!e.0.contains("hunter2"), "{url}: {e}");
        let e = pointer_url(&format!("dexter:{url}"), &Config::default()).unwrap_err();
        assert!(!e.0.contains("hunter2"), "{url}: {e}");
    }
}

#[test]
fn test_remote_cleartext_needs_an_explicit_opt_in() {
    let dir = std::env::temp_dir().join(format!("ff-point-clear-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let empty = dir.join("empty.toml");
    std::fs::write(&empty, "").unwrap();
    let cfg = load_config_in(Some(&empty), None, &Env::default(), &[], &dir.join("x")).unwrap();
    for url in ["dexter:ws://10.0.0.5:8765/ws", "dexter:ws://gpu.example:8765/ws"] {
        assert!(pointer_url(url, &cfg).unwrap_err().0.contains("unencrypted"));
    }
    let env = Env::from_pairs([("STARLING_DEXTER_ALLOW_CLEARTEXT", "1")]);
    let cfg = load_config_in(Some(&empty), None, &env, &[], &dir.join("x")).unwrap();
    assert!(cfg.dexter_allow_cleartext);
    assert_eq!(
        pointer_url("dexter:ws://10.0.0.5:8765/ws", &cfg).unwrap(),
        "ws://10.0.0.5:8765/ws"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(start_paused = true)]
async fn test_probe_handshake_sends_no_frames() {
    let fake = FakeDexter::new(Vec::new());
    let status = probe("ws://127.0.0.1:8770/ws", None, 3.0, Some(Arc::new(fake.clone())))
        .await
        .unwrap();
    assert!(status.contains("dexter-1-0.8b") && status.contains("30 Hz"), "{status}");
    assert_eq!(fake.kinds(), ["config"]);
    let e = probe("ws://127.0.0.1:9/ws", None, 3.0, Some(Arc::new(Refuse)))
        .await
        .unwrap_err();
    assert_eq!(e.0, "cannot reach ws://127.0.0.1:9/ws (ConnectionRefusedError)");
}
