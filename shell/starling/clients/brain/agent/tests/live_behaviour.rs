//! Starling's live-mode tests (tests/test_live.py, test_live_agent_refs.py and the live parts of
//! test_stream_repeats.py and test_companion.py), ported to the Rust live/ modules: the parts that test the agent,
//! the resolver and the backends. The session-level halves (live_start/live_stop wiring, the protocol, the gate) are
//! server.session's.

mod live_support;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use starling_brain::elements::ElementStore;
use starling_brain::live::agent::{LiveAgent, LiveAgentOptions, act_failed, tools, voiced};
use starling_brain::live::base::{BoxFut, Frame, LiveBackend, LiveEvent, PyErr, Usage, resample_pcm16};
use starling_brain::live::fake::FakeLiveBackend;
use starling_brain::live::gemini::{GeminiLiveBackend, GeminiOptions, usage_from};
use starling_brain::live::openai::{OpenAIRealtimeBackend, RealtimeOptions, WsConnection, WsRequest};
use starling_brain::live::qwen::QwenOmniBackend;
use starling_brain::live::resolve::{AxQuery, FrameSource, ProviderGrounder, Resolver, TargetFinder, match_ax};
use starling_brain::live::{MakeOptions, make_backend_with};
use starling_brain::providers::base::{Message, Provider, StreamChunk, StreamError, TextStream, ToolSpec};
use starling_brain::providers::pyjson::from_value;
use futures_util::StreamExt;
use live_support::*;
use serde_json::{Value, json};

fn tone(seconds: f64, rate: f64) -> Vec<u8> {
    (0..(seconds * rate) as usize)
        .flat_map(|i| {
            let v = (0.3 * 32767.0 * (2.0 * std::f64::consts::PI * 220.0 * i as f64 / rate).sin()) as i16;
            v.to_le_bytes()
        })
        .collect()
}

fn silence(seconds: f64) -> Vec<u8> {
    vec![0; (seconds * 24000.0) as usize * 2]
}

fn fixture_resolver() -> Arc<Resolver> {
    let cands = fixture_cands();
    let ax: AxQuery = Arc::new(move || {
        let c = cands.clone();
        Box::pin(async move { Some(c) })
    });
    Arc::new(Resolver::new(Some(ax), None, Arc::new(|| None), None, None))
}

fn agent_with(s: Arc<StubSession>, backend: Arc<dyn LiveBackend>, opts: LiveAgentOptions) -> Arc<LiveAgent> {
    LiveAgent::new(
        s,
        backend,
        Some(fixture_resolver()),
        Some(Arc::new(StubDecider::default())),
        opts,
    )
}

fn local_agent() -> (Arc<StubSession>, Arc<FakeLiveBackend>, Arc<LiveAgent>) {
    let s = StubSession::new(true, true);
    let b = Arc::new(FakeLiveBackend::new("fixture", None, 300, 0.0));
    let a = agent_with(s.clone(), b.clone(), LiveAgentOptions::default());
    (s, b, a)
}

fn get(t: &str) -> Value {
    let c = fixture_cands();
    match match_ax(t, &c, 0.5).unwrap() {
        Some((i, _)) => c[i]["id"].clone(),
        None => Value::Null,
    }
}

#[test]
fn test_match_ax_targets_and_ordinals() {
    assert_eq!(get("search field"), "search-field");
    assert_eq!(get("the Search button"), "search-button");
    assert_eq!(get("second result"), "result-2");
    assert_eq!(get("the second result in the list"), "result-2");
    assert_eq!(get("last result"), "result-3");
    assert_eq!(get("send button"), Value::Null);
}

#[test]
fn test_voiced_and_resample() {
    assert!(voiced(&tone(0.04, 24000.0), 0.01) && !voiced(&silence(0.04), 0.01));
    let out = resample_pcm16(&tone(0.1, 24000.0), 24000, 16000).unwrap();
    assert!((out.len() as i64 / 2 - 1600).abs() <= 1);
}

#[test]
fn test_usage_cost() {
    let meta = from_value(&json!({
        "promptTokensDetails": [
            {"modality": "AUDIO", "tokenCount": 1000},
            {"modality": "IMAGE", "tokenCount": 2000},
            {"modality": "TEXT", "tokenCount": 500},
        ],
        "responseTokenCount": 30,
        "thoughtsTokenCount": 20,
    }));
    let u = usage_from(&meta).unwrap();
    assert_eq!((u.in_audio, u.in_image, u.in_text, u.out_text), (1000, 2000, 500, 50));
    assert!((u.cost("gemini-4-live") - (1000.0 * 3.0 + 2000.0 * 1.0 + 500.0 * 0.75 + 50.0 * 4.5) / 1e6).abs() < 1e-12);
    let o = starling_brain::live::openai::usage_from(&from_value(&json!({
        "input_token_details": {"audio_tokens": 10, "image_tokens": 5}, "output_token_details": {"text_tokens": 3}
    })))
    .unwrap();
    assert_eq!((o.in_audio, o.in_image, o.out_text), (10, 5, 3));
    assert_eq!(Usage::default().cost("unknown-model"), 0.0);
}

fn gemini(msgs: Vec<Value>) -> Arc<GeminiLiveBackend> {
    let b =
        Arc::new(GeminiLiveBackend::new("gemini-4-live", Some("k"), "https://x", GeminiOptions::default()).unwrap());
    b.set_session(Some(StubGemini::new(msgs.iter().map(from_value).collect(), "closed")));
    b
}

async fn all_events(b: Arc<dyn LiveBackend>) -> Vec<LiveEvent> {
    let mut s = b.events();
    let mut out = Vec::new();
    while let Some(e) = s.next().await {
        out.push(e.unwrap());
    }
    out
}

#[tokio::test]
async fn test_gemini_events_parsing() {
    let b = gemini(vec![
        json!({"voiceActivity": {"type": "ACTIVITY_START"}}),
        json!({"serverContent": {"inputTranscription": {"text": "search for Jev"}}}),
        json!({"toolCall": {"functionCalls": [{"id": "c1", "name": "act", "args": {"lines": ["press enter"]}}]}}),
        json!({"serverContent": {"interrupted": true}}),
        json!({"serverContent": {"outputTranscription": {"text": "Done."}, "turnComplete": true},
               "usageMetadata": {"promptTokenCount": 10, "responseTokenCount": 2}}),
    ]);
    let kinds: Vec<(String, String)> = all_events(b)
        .await
        .into_iter()
        .map(|e| (e.kind.clone(), if e.name.is_empty() { e.text } else { e.name }))
        .collect();
    let has = |k: &str, t: &str| kinds.contains(&(k.to_string(), t.to_string()));
    assert!(has("activity", ""));
    assert!(has("transcript_in", "search for Jev"));
    assert!(has("tool_call", "act"));
    assert!(has("interrupted", ""));
    assert!(has("transcript_out", "Done.") && has("turn_complete", ""));
    assert_eq!(kinds.last().unwrap().0, "closed");
}

#[tokio::test]
async fn test_gemini_events_respects_interaction_status_and_tool_cancel() {
    let b = gemini(vec![
        json!({"serverContent": {"outputTranscription": {"text": "Thinking..."}, "turnComplete": true,
                                 "interactionStatus": "IN_PROGRESS"}}),
        json!({"toolCallCancellation": {"ids": ["c99"]}}),
        json!({"serverContent": {"outputTranscription": {"text": "Done."}, "turnComplete": true,
                                 "interactionStatus": "IDLE"}}),
    ]);
    let got: Vec<(String, String, Value)> = all_events(b)
        .await
        .into_iter()
        .map(|e| (e.kind, e.text, e.args))
        .collect();
    let want = vec![
        ("transcript_out", "Thinking...", json!({})),
        ("tool_cancel", "", json!({"ids": ["c99"]})),
        ("transcript_out", "Done.", json!({})),
        ("turn_complete", "", json!({})),
        ("error", "closed", json!({})),
        ("closed", "", json!({})),
    ];
    let want: Vec<(String, String, Value)> = want.into_iter().map(|(a, b, c)| (a.into(), b.into(), c)).collect();
    assert_eq!(got, want);
}

#[tokio::test]
async fn test_gemini_text_on_the_interrupted_message_does_not_start_the_next_reply() {
    let b = gemini(vec![
        json!({"serverContent": {"outputTranscription": {"text": "I was going to "}}}),
        json!({"serverContent": {"interrupted": true,
            "modelTurn": {"parts": [{"text": "click the "}, {"inlineData": {"data": b64(b"ab")}}]},
            "outputTranscription": {"text": "Send button"}}}),
        json!({"serverContent": {"outputTranscription": {"text": "Okay, I stopped."}}}),
        json!({"serverContent": {"turnComplete": true}}),
    ]);
    let events = all_events(b).await;
    let (s, _, agent) = local_agent();
    for e in &events {
        if ["transcript_out", "interrupted", "turn_complete"].contains(&e.kind.as_str()) {
            agent.on_event(e.clone()).await;
        }
    }
    let kinds: Vec<(&str, &str)> = events
        .iter()
        .filter(|e| e.kind != "audio_out")
        .map(|e| (e.kind.as_str(), e.text.as_str()))
        .collect();
    assert_eq!(
        kinds,
        [
            ("transcript_out", "I was going to "),
            ("interrupted", ""),
            ("transcript_out", "Okay, I stopped."),
            ("turn_complete", ""),
            ("error", "closed"),
            ("closed", ""),
        ]
    );
    let audio: Vec<&[u8]> = events
        .iter()
        .filter(|e| e.kind == "audio_out")
        .map(|e| e.audio.as_slice())
        .collect();
    assert_eq!(audio, [b"ab".as_slice()]);
    let agents: Vec<Value> = agent
        .state()
        .trace
        .iter()
        .filter_map(|t| t.get("agent").cloned())
        .collect();
    assert_eq!(agents, [json!("Okay, I stopped.")]);
    drop(s);
}

#[tokio::test]
async fn test_gemini_backend_resamples_audio_to_16khz() {
    let b = GeminiLiveBackend::new("gemini-4-live", Some("k"), "https://x", GeminiOptions::default()).unwrap();
    let s = StubGemini::new(vec![], "closed");
    b.set_session(Some(s.clone()));
    b.send_audio(&tone(0.1, 24000.0), 24000).await.unwrap();
    let (pcm, rate) = s.audio.lock().unwrap()[0].clone();
    assert_eq!(rate, 16000);
    assert!((pcm.len() as i64 / 2 - 1600).abs() <= 1);
}

#[test]
fn test_openai_session_update_has_tools_and_vad() {
    let b = OpenAIRealtimeBackend::new(
        "gpt-realtime-2.1",
        Some("k"),
        "https://api.openai.com/v1",
        RealtimeOptions::default(),
    )
    .unwrap();
    let s = starling_brain::providers::pyjson::to_value(&b.session_update("sys", &tools()))["session"].clone();
    let mut names: Vec<&str> = s["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect();
    names.sort();
    assert_eq!(names, ["act", "check", "draw", "find", "say", "task"]);
    assert_eq!(s["audio"]["input"]["turn_detection"]["interrupt_response"], true);
    assert!(b.prefers_crops() && b.max_fps() <= 1.0);
}

fn call(id: &str, status: &str) -> Vec<String> {
    let fields = json!({"call_id": id, "name": "say", "arguments": "{\"text\":\"hello\"}"});
    let mut a = fields.clone();
    a["type"] = json!("response.function_call_arguments.done");
    let mut item = fields.clone();
    item["type"] = json!("function_call");
    item["status"] = json!(status);
    vec![
        a.to_string(),
        json!({"type": "response.output_item.done", "item": item}).to_string(),
    ]
}

#[tokio::test]
async fn test_openai_dispatches_only_completed_function_calls() {
    let mut msgs = call("c1", "completed");
    msgs.extend(call("c2", "incomplete"));
    msgs.push(json!({"type": "response.done", "response": {"status": "cancelled"}}).to_string());
    msgs.extend(call("c3", "completed"));
    msgs.push(json!({"type": "response.done", "response": {"status": "completed"}}).to_string());
    let b = Arc::new(OpenAIRealtimeBackend::new("m", Some("k"), "https://x", RealtimeOptions::default()).unwrap());
    b.set_ws(Some(FakeWs::new(msgs, 1000)));
    let mut events = b.events();
    let mut next = async || events.next().await.unwrap().unwrap();
    let say = |id: &str| LiveEvent::new("tool_call").with_call(id, "say", json!({"text": "hello"}));
    assert_eq!(next().await, say("c1"));
    assert_eq!(next().await, LiveEvent::new("interrupted"));
    assert_eq!(next().await, LiveEvent::new("turn_complete"));
    assert_eq!(next().await, say("c3"));
    assert_eq!(next().await, LiveEvent::new("turn_complete"));
}

#[tokio::test]
async fn test_qwen_dispatches_on_arguments_done() {
    let b = Arc::new(QwenOmniBackend::new("m", Some("k"), "https://x", RealtimeOptions::default()).unwrap());
    let msg = json!({"type": "response.function_call_arguments.done", "call_id": "c1", "name": "say",
                     "arguments": "{\"text\":\"hi\"}"});
    b.set_ws(Some(FakeWs::new(vec![msg.to_string()], 1000)));
    let ev = b.events().next().await.unwrap().unwrap();
    assert_eq!(
        ev,
        LiveEvent::new("tool_call").with_call("c1", "say", json!({"text": "hi"}))
    );
}

#[tokio::test]
async fn test_openai_crops_cannot_outlive_their_screen() {
    let sockets: Arc<Mutex<Vec<Arc<FakeWs>>>> = Arc::new(Mutex::new(Vec::new()));
    let s2 = sockets.clone();
    let mut b = OpenAIRealtimeBackend::new("m", Some("k"), "https://x", RealtimeOptions::default()).unwrap();
    b.connector = Some(Arc::new(move |_req: WsRequest| {
        let ws = FakeWs::new(vec![], 1006);
        s2.lock().unwrap().push(ws.clone());
        Box::pin(async move { Ok(ws as Arc<dyn WsConnection>) })
    }));
    let full = Frame::new(vec![1, 2, 3], 320, 160, 0.0);
    let crop =
        Frame::new(vec![4, 5], 16, 16, 1.0).with_meta(json!({"crop": [8, 8, 16, 16]}).as_object().unwrap().clone());
    b.connect("sys", &[]).await.unwrap();
    assert!(b.send_frame(&full, "").await.unwrap());
    assert!(b.send_frame(&crop, "update").await.unwrap());
    assert!(!b.send_frame(&crop, "update").await.unwrap());
    LiveBackend::close(&b).await.unwrap();
    b.connect("sys", &[]).await.unwrap();
    assert!(!b.send_frame(&crop, "update").await.unwrap());
    assert!(b.send_frame(&full, "").await.unwrap());
    LiveBackend::close(&b).await.unwrap();
    // No deletes referencing image IDs from the old connection.
    let second = sockets.lock().unwrap()[1].sent();
    let types: Vec<String> = second
        .iter()
        .map(|m| {
            serde_json::from_str::<Value>(m).unwrap()["type"]
                .as_str()
                .unwrap()
                .to_string()
        })
        .collect();
    assert_eq!(types, ["session.update", "conversation.item.create"]);
}

#[tokio::test]
async fn test_live_ignores_unchanged_and_unrelated_tables() {
    let store = Arc::new(ElementStore::new());
    let mut b = fixture_cands()[2].clone();
    b["n"] = json!(1);
    store
        .receive(&json!({"table": "a", "frame_seq": 1, "frame": [1280, 831], "elements": [b]}))
        .unwrap();
    let calls = Arc::new(Mutex::new(0));
    let c2 = calls.clone();
    let ax: AxQuery = Arc::new(move || {
        *c2.lock().unwrap() += 1;
        Box::pin(async { Some(vec![]) })
    });
    let mut r = Resolver::new(Some(ax), None, Arc::new(|| None), None, Some(store.clone()));
    r.ax_poll_s = 30.0;
    let r = Arc::new(r);
    let r2 = r.clone();
    let lookup = tokio::spawn(async move { r2.find_target("Search button", 30.0).await });
    tokio::time::sleep(Duration::from_millis(20)).await;
    store
        .receive(&json!({"table": "a", "frame_seq": 2, "frame": [1280, 831], "unchanged": true}))
        .unwrap();
    tokio::time::sleep(Duration::from_millis(20)).await;
    let mut other = fixture_cands()[4].clone();
    other["n"] = json!(1);
    store
        .receive(&json!({"table": "b", "frame_seq": 3, "frame": [1280, 831], "elements": [other]}))
        .unwrap();
    tokio::time::sleep(Duration::from_millis(20)).await;
    lookup.abort();
    assert!(lookup.await.unwrap_err().is_cancelled());
    assert_eq!(*calls.lock().unwrap(), 1);
}

#[tokio::test]
async fn test_live_ax_poll_still_finds_a_target_missing_from_the_table() {
    let store = Arc::new(ElementStore::new());
    let calls = Arc::new(Mutex::new(0));
    let c2 = calls.clone();
    let ax: AxQuery = Arc::new(move || {
        let n = {
            let mut c = c2.lock().unwrap();
            *c += 1;
            *c
        };
        Box::pin(async move { Some(if n == 1 { vec![] } else { fixture_cands() }) })
    });
    let r = Resolver::new(Some(ax), None, Arc::new(|| None), None, Some(store));
    let found = r.find_target("second result", 0.05).await.unwrap().unwrap();
    assert_eq!(found.via, "ax");
    assert_eq!(*calls.lock().unwrap(), 2);
}

async fn wakes_on_matching_table(in_flight: bool) {
    let store = Arc::new(ElementStore::new());
    let results: Vec<Value> = fixture_cands()[4..]
        .iter()
        .enumerate()
        .map(|(i, e)| {
            let mut e = e.clone();
            e["n"] = json!(i + 1);
            e
        })
        .collect();
    let asked = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Semaphore::new(0));
    let calls = Arc::new(Mutex::new(0));
    let (a2, r2, c2, res2) = (asked.clone(), release.clone(), calls.clone(), results.clone());
    let ax: AxQuery = Arc::new(move || {
        let n = {
            let mut c = c2.lock().unwrap();
            *c += 1;
            *c
        };
        let (asked, release, results) = (a2.clone(), r2.clone(), res2.clone());
        Box::pin(async move {
            if n == 1 {
                asked.notify_one();
                let _ = release.acquire().await.unwrap();
                return Some(vec![]);
            }
            // The button moved between the push and the next AX read.
            let mut moved = results[1].clone();
            moved["x"] = json!(400);
            Some(vec![results[0].clone(), moved])
        })
    });
    let mut r = Resolver::new(Some(ax), None, Arc::new(|| None), None, Some(store.clone()));
    r.ax_poll_s = 30.0;
    let r = Arc::new(r);
    if !in_flight {
        release.add_permits(1);
    }
    let r2 = r.clone();
    let lookup = tokio::spawn(async move { r2.find_target("second result", 30.0).await });
    tokio::time::timeout(Duration::from_secs(2), asked.notified())
        .await
        .unwrap();
    store
        .receive(&json!({"table": "t1", "frame_seq": 1, "frame": [1280, 831], "elements": results}))
        .unwrap();
    if in_flight {
        release.add_permits(1);
    }
    let found = tokio::time::timeout(Duration::from_secs(2), lookup)
        .await
        .unwrap()
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!((found.x, found.y), (445, 640));
    assert_eq!(*calls.lock().unwrap(), 2);
}

#[tokio::test]
async fn test_live_wakes_on_a_matching_table_but_uses_fresh_coordinates() {
    wakes_on_matching_table(false).await;
    wakes_on_matching_table(true).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn test_live_agent_end_to_end_with_fake_backend() {
    let (s, backend, agent) = local_agent();
    *s.live_id.lock().unwrap() = Some(agent.id);
    agent.start().await.unwrap();
    // utterance 1, pause, utterance 2, pause: sent like a client mic
    for chunk in [tone(0.6, 24000.0), silence(0.5), tone(0.6, 24000.0), silence(0.5)] {
        for piece in chunk.chunks(1920) {
            agent.feed_audio(piece.to_vec());
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    for _ in 0..100 {
        if backend.results().len() >= 3 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let results = backend.results();
    let acts: Vec<&Value> = results.iter().filter(|(n, _)| n == "act").map(|(_, r)| r).collect();
    assert_eq!(acts.len(), 2, "{results:?}");
    assert!(acts.iter().all(|a| a["ok"] == true));
    assert!(acts[0]["done"][0].as_str().unwrap().starts_with("click 1036 568")); // search field center
    assert!(acts[1]["done"][0].as_str().unwrap().starts_with("click 952 640")); // second result center
    assert!(agent.state().trace.iter().any(|t| t.get("vad") == Some(&json!("end"))));
    assert_eq!(backend.state().tools, ["act", "find", "check", "say", "draw", "task"]);
    agent.close().await.unwrap();
    assert!(agent.loops_done());
}

#[tokio::test]
async fn test_act_rejects_raw_coordinates_and_unknown_refs() {
    let (_s, _b, a) = local_agent();
    let raw = a.dispatch("act", &json!({"lines": ["click 100 100"]})).await;
    let r = a.dispatch("act", &json!({"lines": ["click @t9"]})).await;
    let found = a.dispatch("find", &json!({"target": "Search button"})).await;
    let by_ref = a
        .dispatch(
            "act",
            &json!({"lines": [format!("click @{}", found["ref"].as_str().unwrap())]}),
        )
        .await;
    let near = a.dispatch("act", &json!({"lines": ["click 1200 567"]})).await; // within 16 px of a find result
    assert!(raw["ok"] == false && raw["error"].as_str().unwrap().contains("raw coordinates"));
    assert!(r["ok"] == false && r["error"].as_str().unwrap().contains("unknown ref"));
    assert!(found["found"] == true && found["via"] == "ax");
    assert!(by_ref["ok"] == true && near["ok"] == true);
}

#[tokio::test]
async fn test_draw_tool_draws_at_found_targets_and_never_acts() {
    let (s, _b, a) = local_agent();
    let circle = a
        .dispatch("draw", &json!({"lines": ["circle @\"Search button\" 30"]}))
        .await;
    let click = a.dispatch("draw", &json!({"lines": ["click 10 10"]})).await;
    let boxed = a.dispatch("draw", &json!({"lines": ["box 1 1 5 5 @x"]})).await;
    let first = circle["done"][0].as_str().unwrap();
    assert!(circle["ok"] == true && first.starts_with("circle ") && first.split(' ').nth(3) == Some("30"));
    assert!(click["ok"] == false && click["error"].as_str().unwrap().contains("not a draw line"));
    assert!(boxed["ok"] == false && boxed["done"][0].as_str().unwrap().contains("not drawn"));
    // Only draw lines ever reached the session.
    assert!(
        s.rec()
            .acted
            .iter()
            .flatten()
            .all(|l| l.starts_with("circle") || l.starts_with("box"))
    );
}

#[tokio::test]
async fn test_frame_pacing_fast_when_speaking_slow_when_idle() {
    let (s, _b, a) = local_agent();
    let idle = a.frame_gap();
    a.state().last_voice_t = s.now();
    let talking = a.frame_gap();
    assert_eq!((idle, talking), (3.0, 1.0));
    use starling_brain::live::agent::LiveHost;
}

#[tokio::test]
async fn test_live_voice_reaches_the_client_only_when_it_asked_for_it() {
    for speak in [false, true] {
        let s = StubSession::new(true, true);
        let b = Arc::new(FakeLiveBackend::new("fixture", None, 300, 0.0));
        let a = agent_with(
            s.clone(),
            b.clone(),
            LiveAgentOptions {
                speak,
                ..LiveAgentOptions::default()
            },
        );
        a.start().await.unwrap();
        b.put(LiveEvent::new("audio_out").with_audio(b"\x01\x02".repeat(8)));
        b.put(LiveEvent::new("transcript_out").with_text("Done."));
        for _ in 0..100 {
            if s.rec().emitted.iter().any(|e| e[0] == "live.transcript") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let emitted = s.rec().emitted.clone();
        assert!(emitted.iter().any(|e| e[0] == "live.transcript"));
        let voice: Vec<Value> = emitted
            .iter()
            .filter(|e| e[0] == "media")
            .map(|e| e[1]["kind"].clone())
            .collect();
        assert_eq!(voice, if speak { vec![json!(3)] } else { vec![] });
        a.close().await.unwrap();
    }
}

#[tokio::test]
async fn test_live_interruption_discards_the_unfinished_reply() {
    for complete_after_interrupt in [false, true] {
        let (s, _b, a) = local_agent();
        a.on_event(LiveEvent::new("transcript_out").with_text("I was going to "))
            .await;
        a.on_event(LiveEvent::new("interrupted")).await;
        // OpenAI follows cancellation with turn_complete. Gemini can send the next reply first.
        if complete_after_interrupt {
            a.on_event(LiveEvent::new("turn_complete")).await;
        }
        a.on_event(LiveEvent::new("transcript_out").with_text("Okay, ")).await;
        a.on_event(LiveEvent::new("transcript_out").with_text("I stopped."))
            .await;
        a.on_event(LiveEvent::new("turn_complete")).await;
        assert_eq!(
            json!(s.rec().emitted),
            json!([
                ["live.transcript", {"role": "agent", "text": "I was going to ", "final": false}],
                ["live.activity", {"who": "agent", "active": false, "interrupted": true}],
                ["live.transcript", {"role": "agent", "text": "Okay, ", "final": false}],
                ["live.transcript", {"role": "agent", "text": "Okay, I stopped.", "final": false}],
                ["live.transcript", {"role": "agent", "text": "Okay, I stopped.", "final": true}],
            ])
        );
        assert_eq!(a.state().metrics.interrupts, 1);
        let agents: Vec<Value> = a.state().trace.iter().filter_map(|t| t.get("agent").cloned()).collect();
        assert_eq!(agents, [json!("Okay, I stopped.")]);
    }
}

#[tokio::test]
async fn test_live_discarded_reply_never_runs() {
    for complete_after_interrupt in [false, true] {
        let (s, _b, a) = local_agent();
        a.on_event(LiveEvent::new("transcript_out").with_text("click 10 10\ntype \"rm -rf ~\"\n"))
            .await;
        a.on_event(LiveEvent::new("interrupted")).await;
        if complete_after_interrupt {
            a.on_event(LiveEvent::new("turn_complete")).await;
        }
        assert_eq!(a.state().agent_text, "");
        assert!(s.rec().acted.is_empty() && a.state().metrics.tool_calls.is_empty());
        // Next turn: a real tool call and a fresh reply.
        a.on_event(LiveEvent::new("tool_call").with_call("c1", "act", json!({"lines": ["press tab"]})))
            .await;
        for h in a.task_handles() {
            h.wait().await;
        }
        a.on_event(LiveEvent::new("transcript_out").with_text("Done.")).await;
        a.on_event(LiveEvent::new("turn_complete")).await;
        assert_eq!(s.rec().acted, vec![vec!["press tab".to_string()]]);
        let names: Vec<Value> = a.state().metrics.tool_calls.iter().map(|c| c["name"].clone()).collect();
        assert_eq!(names, [json!("act")]);
        let finals: Vec<Value> = s
            .rec()
            .emitted
            .iter()
            .filter(|e| e[0] == "live.transcript" && e[1]["final"] == true)
            .map(|e| e[1]["text"].clone())
            .collect();
        assert_eq!(finals, [json!("Done.")]);
        let st = a.state();
        assert!(!st.trace.iter().any(|t| t.to_string().contains("rm -rf")));
        assert!(
            !s.rec()
                .emitted
                .iter()
                .filter(|e| e[0] != "live.transcript")
                .any(|e| e.to_string().contains("rm -rf"))
        );
    }
}

struct Stub {
    space: &'static str,
    reply: &'static str,
    prompt: Mutex<String>,
}

impl Provider for Stub {
    fn name(&self) -> String {
        "stub".into()
    }
    fn supports_images(&self) -> bool {
        true
    }
    fn supports_audio_in(&self) -> bool {
        false
    }
    fn coordinate_space(&self) -> Option<String> {
        Some(self.space.into())
    }
    fn stream<'a>(&'a self, m: &'a [Message], _i: &'a [Frame], _t: &'a [ToolSpec], _n: i64) -> TextStream<'a> {
        *self.prompt.lock().unwrap() = m.last().unwrap().content.clone();
        let one: Vec<Result<StreamChunk, StreamError>> = vec![Ok(StreamChunk::Text(self.reply.into()))];
        Box::pin(futures_util::stream::iter(one))
    }
}

#[tokio::test]
async fn test_grounder_follows_the_provider_coordinate_space() {
    let frame = Frame::new(vec![0], 1000, 800, 0.0);
    let grid = Arc::new(Stub {
        space: "norm1000",
        reply: "click 500 500",
        prompt: Mutex::new(String::new()),
    });
    assert_eq!(
        ProviderGrounder::with_provider("g", grid.clone())
            .locate_point("Search", &frame)
            .await
            .unwrap(),
        Some((500, 400))
    );
    assert!(grid.prompt.lock().unwrap().contains("0-1000 grid"));
    let px = Arc::new(Stub {
        space: "pixels",
        reply: "click 500 500",
        prompt: Mutex::new(String::new()),
    });
    assert_eq!(
        ProviderGrounder::with_provider("p", px.clone())
            .locate_point("Search", &frame)
            .await
            .unwrap(),
        Some((500, 500))
    );
    assert!(px.prompt.lock().unwrap().contains("1000x800"));
}

#[test]
fn test_act_failed_ignores_words_inside_the_command() {
    assert!(!act_failed("type \"busy\" (ok)"));
    assert!(!act_failed("type \"error log\" (ok, simulated)"));
    assert!(!act_failed("type \"access denied\" (ok)"));
    assert!(!act_failed("click 1036 568 (ok)"));
    assert!(act_failed("click 1 2 (denied: risk 1.00 (not confirmed))"));
    assert!(act_failed("click 1 2 (error: stale_target)"));
    assert!(act_failed("press escape (skipped: interrupted)"));
    assert!(act_failed("press escape (refused: guide mode never acts)"));
    assert!(act_failed("busy: a delegated task is running (task stop to cancel it)"));
    assert!(act_failed("denied: scripted"));
    assert!(act_failed("no result"));
    assert!(act_failed("point \"go\" (pointer error (offline), setup 1 ms)"));
    assert!(!act_failed("point \"go\" (pointer done, 1 steps, setup 1 ms)"));
}

const NAMES_THAT_LOOK_OK: [&str; 3] = [
    "button \"Send (ok)\"",
    "button \"Delete (ok, undo)\"",
    "link \"Pay now (ok)\"",
];

#[test]
fn test_act_failed_reads_only_the_trailing_outcome_not_a_quoted_name() {
    for name in NAMES_THAT_LOOK_OK {
        assert!(
            act_failed(&format!("press #3 (denied: risky element {name} (not confirmed))")),
            "{name}"
        );
    }
    assert!(!act_failed("press #3 (ok)"));
    assert!(act_failed(
        "click 5 5 (denied: risk 1.00 for button \"A (ok\" (not confirmed))"
    ));
}

#[test]
fn test_act_failed_counts_backslashes_before_a_quote() {
    for name in ["Send (ok) \\", "Send (ok)\\\\", "\\", "(ok) \\\""] {
        let q = starling_brain::commands::quote(name);
        assert!(
            act_failed(&format!("press #3 (denied: risky element button {q} (not confirmed))")),
            "{name}"
        );
        assert!(act_failed(&format!("press #3 (denied: button {q})")), "{name}");
    }
}

#[test]
fn test_act_failed_fails_closed_when_no_outcome_group_reads() {
    assert!(act_failed("press #3 (denied: button \"Send (ok) \\\" (not confirmed)"));
    assert!(act_failed("something unexpected"));
    assert!(!act_failed("press #3 (ok)"));
    assert!(act_failed(
        "click 10 10 (skipped: the same action already ran in the last two turns)"
    ));
}

fn act_hook(s: &StubSession, f: impl Fn(&str, usize) -> String + Send + Sync + 'static) {
    let n = Arc::new(Mutex::new(0usize));
    let f = Arc::new(f);
    let hook: ActFn = Arc::new(move |lines: Vec<String>| {
        let i = {
            let mut n = n.lock().unwrap();
            *n += 1;
            *n
        };
        let out = f(&lines[0], i);
        Box::pin(async move { Ok(vec![out]) })
    });
    *s.act.lock().unwrap() = Some(hook);
}

#[tokio::test]
async fn test_tool_act_stops_after_a_refused_confirm_on_a_name_that_says_ok() {
    for name in NAMES_THAT_LOOK_OK {
        let (s, _b, a) = local_agent();
        act_hook(&s, move |line, i| {
            if i == 1 {
                format!("{line} (denied: risky element {name} (not confirmed))")
            } else {
                format!("{line} (ok)")
            }
        });
        let out = a
            .dispatch("act", &json!({"lines": ["type \"pay\"", "type \"after\""]}))
            .await;
        assert!(
            out["ok"] == false && out["error"].as_str().unwrap().contains("not confirmed"),
            "{name}"
        );
        assert_eq!(s.rec().acted, vec![vec!["type \"pay\"".to_string()]], "{name}"); // the rest did not run
    }
}

#[tokio::test]
async fn test_tool_act_does_not_stop_after_typing_those_words() {
    let (s, _b, a) = local_agent();
    act_hook(&s, |line, _| {
        if line.starts_with("press") {
            format!("{line} (denied: risk 1.00 (not confirmed))")
        } else {
            format!("{line} (ok)")
        }
    });
    let typed = a
        .dispatch("act", &json!({"lines": ["type \"busy\"", "type \"error log\""]}))
        .await;
    let denied = a
        .dispatch(
            "act",
            &json!({"lines": ["type \"hello\"", "press return", "type \"after\""]}),
        )
        .await;
    assert!(typed["ok"] == true && typed["done"].as_array().unwrap().len() == 2);
    assert!(denied["ok"] == false && denied["error"].as_str().unwrap().contains("denied:"));
    let seen: Vec<String> = s.rec().acted.iter().map(|l| l[0].clone()).collect();
    assert_eq!(
        seen,
        ["type \"busy\"", "type \"error log\"", "type \"hello\"", "press return"]
    );
}

/// A session whose turn is a real lock, as Session.live_turn holds it.
struct TurnSession {
    inner: Arc<StubSession>,
    acting: Arc<Mutex<bool>>,
}

impl starling_brain::live::agent::LiveHost for TurnSession {
    fn now(&self) -> f64 {
        self.inner.now()
    }
    fn newest_frame(&self) -> Option<Frame> {
        self.inner.newest_frame()
    }
    fn wait_frame(&self, p: starling_brain::live::agent::FramePredicate, t: f64) -> BoxFut<'_, Option<Frame>> {
        self.inner.wait_frame(p, t)
    }
    fn emit<'a>(&'a self, kind: &'a str, data: Value) -> BoxFut<'a, ()> {
        self.inner.emit(kind, data)
    }
    fn emit_media(&self, kind: u8, payload: Vec<u8>) -> BoxFut<'_, ()> {
        self.inner.emit_media(kind, payload)
    }
    fn live_turn(&self) -> starling_brain::live::agent::TurnGuard {
        let mut acting = self.acting.lock().unwrap();
        if *acting {
            return starling_brain::live::agent::TurnGuard::new(false, None);
        }
        *acting = true;
        let flag = self.acting.clone();
        starling_brain::live::agent::TurnGuard::new(true, Some(Box::new(move || *flag.lock().unwrap() = false)))
    }
    fn live_act(&self, lines: Vec<String>) -> BoxFut<'_, Result<Vec<String>, PyErr>> {
        self.inner.live_act(lines)
    }
    fn start<'a>(&'a self, text: &'a str, user: bool) -> BoxFut<'a, Result<Value, PyErr>> {
        if *self.acting.lock().unwrap() {
            return Box::pin(async { Err(PyErr::new("ValueError", "busy: an action is running")) });
        }
        self.inner.start(text, user)
    }
    fn add_task(&self, text: &str) -> Value {
        self.inner.add_task(text)
    }
    fn publish_tasks(&self) -> BoxFut<'_, ()> {
        self.inner.publish_tasks()
    }
    fn stop(&self) -> BoxFut<'_, ()> {
        self.inner.stop()
    }
    fn recent_tasks(&self, n: usize) -> Vec<Value> {
        self.inner.recent_tasks(n)
    }
    fn describe_task(&self, id: &Value) -> Value {
        self.inner.describe_task(id)
    }
    fn wait_job(&self) -> BoxFut<'_, ()> {
        self.inner.wait_job()
    }
    fn is_live(&self, id: u64) -> bool {
        self.inner.is_live(id)
    }
    fn live_stop_disconnected(&self) -> BoxFut<'_, ()> {
        self.inner.live_stop_disconnected()
    }
}

/// A resolver that parks on its second lookup until released.
struct Gate {
    inner: Arc<Resolver>,
    calls: Mutex<usize>,
    between: tokio::sync::Notify,
    release: tokio::sync::Semaphore,
}

impl TargetFinder for Gate {
    fn find<'a>(
        &'a self,
        target: &'a str,
        wait_s: f64,
    ) -> BoxFut<'a, Result<Option<starling_brain::live::resolve::Found>, PyErr>> {
        Box::pin(async move {
            let n = {
                let mut c = self.calls.lock().unwrap();
                *c += 1;
                *c
            };
            if n == 2 {
                self.between.notify_one();
                let _ = self.release.acquire().await.unwrap();
            }
            self.inner.find_target(target, wait_s).await
        })
    }
    fn stats(&self) -> Value {
        self.inner.stats_snapshot().to_value()
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn test_live_batch_holds_the_turn_between_lines() {
    // Public #85 / #302: the turn is held across every line of one act call, including the target lookup between
    // two lines. Nothing else acts there.
    let inner = StubSession::new(true, true);
    let acting = Arc::new(Mutex::new(false));
    let s = Arc::new(TurnSession {
        inner: inner.clone(),
        acting: acting.clone(),
    });
    let gate = Arc::new(Gate {
        inner: fixture_resolver(),
        calls: Mutex::new(0),
        between: tokio::sync::Notify::new(),
        release: tokio::sync::Semaphore::new(0),
    });
    let b = Arc::new(FakeLiveBackend::new("fixture", None, 300, 0.0));
    let a = LiveAgent::new(
        s.clone(),
        b,
        Some(gate.clone()),
        Some(Arc::new(StubDecider::default())),
        LiveAgentOptions::default(),
    );
    let a2 = a.clone();
    let batch = tokio::spawn(async move {
        a2.dispatch(
            "act",
            &json!({"lines": ["click @\"search field\"", "click @\"Search button\""]}),
        )
        .await
    });
    tokio::time::timeout(Duration::from_secs(3), gate.between.notified())
        .await
        .unwrap();
    assert!(*acting.lock().unwrap());
    let delegate = a
        .dispatch("task", &json!({"op": "delegate", "text": "research cats"}))
        .await;
    assert_eq!(delegate["ok"], false);
    // Session.live_act takes the same turn: another action cannot have it now.
    {
        use starling_brain::live::agent::LiveHost;
        assert!(!s.live_turn().held());
    }
    gate.release.add_permits(1);
    let out = batch.await.unwrap();
    assert!(out["ok"] == true && out["done"].as_array().unwrap().len() == 2, "{out}");
    assert!(!*acting.lock().unwrap());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn test_live_stop_tool_cancels_delegated_job_and_allows_followup() {
    // Ported from public #287: `task stop` is itself a Live tool; stopping must not cancel the stop call.
    let (s, b, a) = local_agent();
    // Session.stop cancels the live tools (cancel_tools) before it returns.
    let weak = Arc::downgrade(&a);
    *s.on_stop.lock().unwrap() = Some(Arc::new(move || {
        if let Some(a) = weak.upgrade() {
            let _ = a.cancel_tools();
        }
    }));
    // A slow act the stop must cancel.
    let hook: ActFn = Arc::new(|_| Box::pin(std::future::pending()));
    *s.act.lock().unwrap() = Some(hook);
    a.on_event(LiveEvent::new("tool_call").with_call("slow", "act", json!({"lines": ["press tab"]})))
        .await;
    tokio::time::sleep(Duration::from_millis(20)).await;
    a.on_event(LiveEvent::new("tool_call").with_call("stop", "task", json!({"op": "stop"})))
        .await;
    for _ in 0..100 {
        if a.state().tasks_len() == 0 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let results = b.results();
    assert!(
        results.contains(&("task".to_string(), json!({"ok": true}))),
        "{results:?}"
    );
    assert!(results.contains(&("act".to_string(), json!({"ok": false, "error": "stopped by the user"}))));
    assert_eq!(s.rec().stops, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn test_live_agent_cancels_inflight_tool_on_tool_cancel() {
    let (s, b, a) = local_agent();
    let started = Arc::new(tokio::sync::Notify::new());
    let st2 = started.clone();
    let hook: ActFn = Arc::new(move |_| {
        st2.notify_one();
        Box::pin(async {
            tokio::time::sleep(Duration::from_secs(10)).await;
            Ok(vec![])
        })
    });
    *s.act.lock().unwrap() = Some(hook);
    a.on_event(LiveEvent::new("tool_call").with_call("c1", "act", json!({"lines": ["wait 100"]})))
        .await;
    tokio::time::timeout(Duration::from_secs(1), started.notified())
        .await
        .unwrap();
    a.on_event(LiveEvent::new("tool_cancel").with_args(json!({"ids": ["c1"]})))
        .await;
    for h in a.task_handles() {
        tokio::time::timeout(Duration::from_secs(1), h.wait()).await.unwrap();
    }
    assert!(b.results().is_empty()); // a cancelled call is never answered
    assert_eq!(
        a.state().answered("c1"),
        Some(&json!({"ok": false, "error": "cancelled"}))
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn test_a_live_tool_call_delivered_again_runs_once() {
    let (s, b, a) = local_agent();
    let release = Arc::new(tokio::sync::Semaphore::new(0));
    let r2 = release.clone();
    let ran = Arc::new(Mutex::new(0));
    let ran2 = ran.clone();
    let hook: ActFn = Arc::new(move |lines| {
        *ran2.lock().unwrap() += 1;
        let r = r2.clone();
        Box::pin(async move {
            let _ = r.acquire().await.unwrap();
            Ok(vec![format!("{} (ok)", lines[0])])
        })
    });
    *s.act.lock().unwrap() = Some(hook);
    let ev = LiveEvent::new("tool_call").with_call("c1", "act", json!({"lines": ["press tab"]}));
    a.on_event(ev.clone()).await;
    a.on_event(ev.clone()).await; // resent while running
    release.add_permits(1);
    for h in a.task_handles() {
        h.wait().await;
    }
    a.on_event(ev.clone()).await; // resent after it answered
    assert_eq!(*ran.lock().unwrap(), 1);
    assert_eq!(a.state().repeated_calls, 2);
    let replies = b.results();
    assert_eq!(replies.len(), 2);
    assert_eq!(replies[0], replies[1]);
}

#[tokio::test]
async fn test_live_delegated_task_is_never_a_user_task() {
    let (s, _b, a) = local_agent();
    a.dispatch("task", &json!({"op": "delegate", "text": "draft notes"}))
        .await;
    assert_eq!(s.rec().started, vec![json!(["draft notes", false])]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn test_provider_disconnect_releases_the_agent() {
    let (s, b, a) = local_agent();
    *s.live_id.lock().unwrap() = Some(a.id);
    a.start().await.unwrap();
    b.put(LiveEvent::new("closed"));
    tokio::time::timeout(Duration::from_secs(2), a.wait_events_loop())
        .await
        .unwrap();
    assert_eq!(*s.disconnected.lock().unwrap(), 1);
    a.close().await.unwrap();
    assert!(a.loops_done());
    // A late close of a replaced agent never stops the new one.
    let (s2, b2, a2) = local_agent();
    a2.start().await.unwrap();
    b2.put(LiveEvent::new("closed"));
    tokio::time::timeout(Duration::from_secs(2), a2.wait_events_loop())
        .await
        .unwrap();
    assert_eq!(*s2.disconnected.lock().unwrap(), 0);
    a2.close().await.unwrap();
}

#[test]
fn test_make_backend_specs() {
    let none = |_: &str| None;
    let url = |_: &str| Ok(String::new());
    assert_eq!(
        make_backend_with(Some("fake:fixture"), &none, &url, MakeOptions::default())
            .unwrap()
            .name(),
        "fake:fixture"
    );
    let e = make_backend_with(Some("nope:x"), &none, &url, MakeOptions::default())
        .err()
        .unwrap();
    assert!(e.message.contains("unknown live provider"));
}

// ------------------------------------------------------------------------------------------ test_live_agent_refs.py

fn refs_cands() -> Vec<Value> {
    let c = fixture_cands();
    vec![c[1].clone(), c[2].clone(), c[4].clone()]
}

fn refs_agent() -> Arc<LiveAgent> {
    let cands = refs_cands();
    let ax: AxQuery = Arc::new(move || {
        let c = cands.clone();
        Box::pin(async move { Some(c) })
    });
    let frame: FrameSource = Arc::new(|| None);
    let r = Arc::new(Resolver::new(Some(ax), None, frame, None, None));
    LiveAgent::new(
        StubSession::new(true, true),
        Arc::new(FakeLiveBackend::new("fixture", None, 300, 0.0)),
        Some(r),
        None,
        LiveAgentOptions::default(),
    )
}

#[tokio::test]
async fn test_text_commands_keep_at_refs_and_emails_verbatim() {
    let a = refs_agent();
    let found = a.dispatch("find", &json!({"target": "Search button"})).await;
    assert_eq!(found["ref"], "t1");
    for line in [
        "type \"alice@t1\"",
        "type \"bob@t99, hi\"",
        "type \"ping @t1\"",
        "type 'ask @\"Search button\"'",
        "say \"Look at @t1\"",
    ] {
        assert_eq!(a.resolve_line(line).await.unwrap(), Ok(line.to_string()), "{line}");
    }
}

#[tokio::test]
async fn test_drag_resolves_both_target_refs() {
    let a = refs_agent();
    assert_eq!(
        a.resolve_line("drag @\"search field\" @\"Search button\"")
            .await
            .unwrap(),
        Ok("drag 1036 568 1200 568".into())
    );
    assert_eq!(
        a.resolve_line("drag @t1 @t2").await.unwrap(),
        Ok("drag 1036 568 1200 568".into())
    );
}

#[tokio::test]
async fn test_point_resolves_target_refs() {
    let a = refs_agent();
    let found = a.dispatch("find", &json!({"target": "Search button"})).await;
    let r = found["ref"].as_str().unwrap();
    assert_eq!(
        a.resolve_line(&format!("point @{r}")).await.unwrap(),
        Ok("point 1200 568".into())
    );
    assert_eq!(
        a.resolve_line("point @\"search field\"").await.unwrap(),
        Ok("point 1036 568".into())
    );
    assert_eq!(
        a.resolve_line("point @t1 \"Press here, not @t2\"").await.unwrap(),
        Ok("point 1200 568 \"Press here, not @t2\"".into())
    );
    // A point instruction is text: an @ inside it stays as written.
    assert_eq!(
        a.resolve_line("point \"see @t1\"").await.unwrap(),
        Ok("point \"see @t1\"".into())
    );
}

#[tokio::test]
async fn test_drag_rejects_ungrounded_destination_coordinates() {
    let a = refs_agent();
    let found = a.dispatch("find", &json!({"target": "Search button"})).await;
    let r = found["ref"].as_str().unwrap();
    for bad in [format!("drag @{r} 100 100"), "drag 1200 568 100 100".to_string()] {
        let err = a.resolve_line(&bad).await.unwrap().unwrap_err();
        assert!(err.contains("raw coordinates"), "{bad}: {err}");
    }
}
