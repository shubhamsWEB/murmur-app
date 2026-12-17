//! src/audio/stt.rs held to tests/fixtures/audio_stt.json (recorded from the Python's audio/stt.py by
//! docs/starling-port/recorders/audio_stt.py): language codes, error texts, pcm_to_wav, loopback_url, FakeSTT,
//! make_stt, probe_local, and every HTTP engine's request and reading of each response, over a fake transport.

mod audio_support;

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};

use audio_support::{b64, fixture, fnv};
use starling_brain::audio::local_speech::LocalTranscription;
use starling_brain::audio::stt::*;
use starling_brain::config::Config;
use starling_brain::providers::http::{HttpError, HttpErrorKind, Request, Response, Transport};
use futures_util::stream;
use serde_json::{Map, Value, json};

fn err_json(e: &(dyn std::error::Error + 'static)) -> Value {
    if let Some(h) = e.downcast_ref::<HttpError>() {
        return json!({"error": [h.kind.name(), h.message]});
    }
    if let Some(f) = e.downcast_ref::<SttFailure>() {
        return json!({"error": [f.type_name, f.message]});
    }
    json!({"error": ["?", e.to_string()]})
}

/// Answers from a list, and records each request as the recorder describes it.
struct Fake {
    answers: Mutex<Vec<Value>>,
    seen: Mutex<Vec<Value>>,
    urls: Mutex<Vec<String>>,
}

fn parts(body: &[u8], ctype: &str) -> Option<Value> {
    let b = ctype.split("boundary=").nth(1)?;
    let sep = format!("--{b}").into_bytes();
    let mut out = vec![];
    let mut chunks = vec![];
    let mut i = 0;
    while let Some(p) = find(&body[i..], &sep) {
        chunks.push(i + p);
        i += p + sep.len();
    }
    for w in chunks.windows(2) {
        let raw = &body[w[0] + sep.len()..w[1]];
        let raw = &raw[2..raw.len() - 2];
        let split = find(raw, b"\r\n\r\n").unwrap();
        let head = String::from_utf8_lossy(&raw[..split]).to_string();
        let value = &raw[split + 4..];
        let name = head
            .split("name=\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap()
            .to_string();
        if let Some(f) = head.split("filename=\"").nth(1) {
            let fname = f.split('"').next().unwrap();
            let ct = head.split("Content-Type: ").nth(1).map(|s| s.trim().to_string());
            out.push(json!([name, fname, ct, value.len(), fnv(value)]));
        } else {
            out.push(json!([name, String::from_utf8_lossy(value)]));
        }
    }
    Some(Value::Array(out))
}

fn find(h: &[u8], n: &[u8]) -> Option<usize> {
    h.windows(n.len()).position(|w| w == n)
}

fn describe(r: &Request) -> Value {
    let mut headers = Map::new();
    for (k, v) in &r.headers {
        let k = k.to_ascii_lowercase();
        if ["authorization", "x-goog-api-key", "content-type"].contains(&k.as_str()) {
            let v = if k == "content-type" {
                v.split(';').next().unwrap().to_string()
            } else {
                v.clone()
            };
            headers.insert(k, json!(v));
        }
    }
    let mut d = json!({"method": r.method, "url": r.url, "headers": headers});
    let ctype = r.header("content-type").unwrap_or("").to_string();
    if let Some(p) = parts(&r.body, &ctype) {
        d["parts"] = p;
    } else if !r.body.is_empty() {
        let mut body: Value = serde_json::from_slice(&r.body).unwrap();
        for c in body["contents"].as_array_mut().into_iter().flatten() {
            for part in c["parts"].as_array_mut().into_iter().flatten() {
                if let Some(data) = part
                    .pointer("/inline_data/data")
                    .and_then(|v| v.as_str())
                    .map(String::from)
                {
                    let raw = b64(&data);
                    part["inline_data"]["data"] = json!([raw.len(), fnv(&raw)]);
                }
            }
        }
        d["json"] = body;
    }
    d
}

impl Transport for Fake {
    fn send(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send>> {
        self.seen.lock().unwrap().push(describe(&request));
        self.urls.lock().unwrap().push(request.url.clone());
        let answer = self.answers.lock().unwrap().remove(0);
        let url = request.url.clone();
        Box::pin(async move {
            if let Some(kind) = answer.as_str() {
                let k = match kind {
                    "connect" => HttpErrorKind::ConnectError,
                    "read_timeout" => HttpErrorKind::ReadTimeout,
                    "connect_timeout" => HttpErrorKind::ConnectTimeout,
                    _ => HttpErrorKind::RemoteProtocolError,
                };
                return Err(HttpError::new(k, "boom", &url));
            }
            let body = answer[1].as_str().unwrap().as_bytes().to_vec();
            let headers: Vec<(String, String)> = answer[2]
                .as_object()
                .map(|o| {
                    o.iter()
                        .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_string()))
                        .collect()
                })
                .unwrap_or_default();
            Ok(Response {
                status_code: answer[0].as_u64().unwrap() as u16,
                headers,
                url,
                body: Box::pin(stream::iter([Ok(body)])),
            })
        })
    }
}

fn fake(answers: Vec<Value>) -> Arc<Fake> {
    Arc::new(Fake {
        answers: Mutex::new(answers),
        seen: Mutex::default(),
        urls: Mutex::default(),
    })
}

#[test]
fn helpers_match_python() {
    let f = fixture("audio_stt");
    for l in f["languages"].as_array().unwrap() {
        let v = l[0].as_str();
        match normalize_language(v) {
            Ok(code) => {
                assert_eq!(json!(code), l[1], "{v:?}");
                assert_eq!(json!(language_name(v).unwrap()), l[2]);
            }
            Err(e) => assert_eq!(json!(e), l[3], "{v:?}"),
        }
    }
    for m in f["missing"].as_array().unwrap() {
        let n = m[0].as_str().unwrap();
        assert_eq!(
            json!([missing_stt_key(n).message, missing_key_vendor_label(n)]),
            json!([m[1], m[2]])
        );
    }
    for t in f["too_long"].as_array().unwrap() {
        let e = audio_too_long(t[0].as_str().unwrap(), t[1].as_f64().unwrap(), t[2].as_f64().unwrap());
        assert_eq!(json!(e.message), t[3]);
    }
    for s in f["seconds"].as_array().unwrap() {
        assert_eq!(
            pcm_seconds(s[0].as_u64().unwrap() as usize, s[1].as_i64().unwrap()),
            s[2].as_f64().unwrap()
        );
    }
    for w in f["wavs"].as_array().unwrap() {
        let got = match pcm_to_wav(&b64(w[0].as_str().unwrap()), w[1].as_i64().unwrap()) {
            Ok(b) => json!({"len": b.len(), "hash": fnv(&b)}),
            Err(e) => json!({"error": [e.type_name, e.message]}),
        };
        assert_eq!(got, w[2], "{}", w[1]);
    }
    for u in f["loopback"].as_array().unwrap() {
        let got = loopback_url(u[0].as_str().unwrap());
        assert_eq!(
            json!([got.as_ref().ok(), got.as_ref().err().map(|e| e.message.clone())]),
            json!([u[1], u[2]]),
            "{}",
            u[0]
        );
    }
    assert_eq!(json!(LOCAL_RATE), f["LOCAL_RATE"]);
    assert_eq!(json!(LOCAL_DEFAULT_MODEL), f["LOCAL_DEFAULT_MODEL"]);
    assert_eq!(json!(GEMINI_PROMPT), f["gemini_prompt"]);
    let langs: Map<String, Value> = LANGUAGES.iter().map(|(k, v)| (k.to_string(), json!(v))).collect();
    assert_eq!(Value::Object(langs), f["LANGUAGES"]);
}

#[tokio::test]
async fn fake_stt_and_make_stt_match_python() {
    let f = fixture("audio_stt");
    for c in f["fake"].as_array().unwrap() {
        let s = FakeSTT::new(c[0].as_str().unwrap());
        let out = s
            .transcribe(&vec![0; c[1].as_u64().unwrap() as usize], c[2].as_i64().unwrap())
            .await
            .unwrap();
        assert_eq!(json!([out, *s.calls.lock().unwrap()]), json!([c[3], c[4]]));
    }
    for m in f["make"].as_array().unwrap() {
        let (spec, lang, want) = (m[0].as_str().unwrap(), m[1].as_str().unwrap(), &m[2]);
        let cfg = Config {
            stt: spec.into(),
            stt_language: lang.into(),
            ..Config::default()
        };
        let got = match make_stt(spec, &cfg) {
            Err(e) => json!({"error": [e.type_name, e.message]}),
            Ok(e) => {
                let any = e.as_any().unwrap();
                let mut d = json!({"name": e.name(), "missing_key": missing_key(e.as_ref())});
                if let Some(x) = any.downcast_ref::<FakeSTT>() {
                    d["type"] = json!("FakeSTT");
                    d["text"] = json!(x.text);
                } else if let Some(x) = any.downcast_ref::<LocalWhisper>() {
                    d["type"] = json!("LocalWhisper");
                    let i = &x.inner;
                    d["model"] = json!(i.model);
                    d["base_url"] = json!(i.base_url);
                    d["language"] = json!(i.language);
                    d["vendor"] = json!(i.vendor);
                    d["key_missing"] = json!(false);
                } else if let Some(x) = any.downcast_ref::<OpenAITranscription>() {
                    d["type"] = json!("OpenAITranscription");
                    d["model"] = json!(x.model);
                    d["base_url"] = json!(x.base_url);
                    d["language"] = json!(x.language);
                    d["vendor"] = json!(x.vendor);
                    d["key_missing"] = json!(x.key_missing());
                } else if let Some(x) = any.downcast_ref::<DeepSeekTranscription>() {
                    d["type"] = json!("DeepSeekTranscription");
                    d["base_url"] = json!(x.base_url);
                    d["key_missing"] = json!(x.key_missing());
                } else if let Some(x) = any.downcast_ref::<GeminiTranscription>() {
                    d["type"] = json!("GeminiTranscription");
                    d["model"] = json!(x.model);
                    d["base_url"] = json!(x.base_url);
                    d["language"] = json!(x.language);
                    d["key_missing"] = json!(x.key_missing());
                } else if let Some(x) = any.downcast_ref::<LocalTranscription>() {
                    d["type"] = json!("LocalTranscription");
                    d["language_hint"] = json!(x.language_hint);
                }
                d
            }
        };
        assert_eq!(got, *want, "{spec}");
    }
}

fn engine(kind: &str, a: &Value, t: Arc<Fake>) -> Box<dyn STT> {
    let s = |i: usize| a[i].as_str().unwrap_or("").to_string();
    let o = |i: usize| a[i].as_str().map(String::from);
    match kind {
        "openai" => {
            let mut e = OpenAITranscription::new(&s(0), o(1).as_deref(), &s(2), &s(3), &s(4)).unwrap();
            e.transport = Some(t);
            Box::new(e)
        }
        "local" => {
            let mut e = LocalWhisper::new(&s(0), &s(1), &s(2)).unwrap();
            e.inner.transport = Some(t);
            Box::new(e)
        }
        "deepseek" => {
            let mut e = DeepSeekTranscription::new(o(0).as_deref(), &s(1));
            e.transport = Some(t);
            Box::new(e)
        }
        _ => {
            let mut e = GeminiTranscription::new(&s(0), o(1).as_deref(), &s(2), &s(3)).unwrap();
            e.transport = Some(t);
            Box::new(e)
        }
    }
}

#[tokio::test]
async fn engines_match_python() {
    let f = fixture("audio_stt");
    let cases = f["engines"].as_array().unwrap();
    assert!(cases.len() > 100);
    for c in cases {
        let kind = c[0].as_str().unwrap();
        let t = fake(vec![c[4].clone()]);
        let e = engine(kind, &c[1], t.clone());
        let pcm = c[3].as_str().map(b64).unwrap_or_else(|| vec![0; 2 * 16000 * 121]);
        let mut got = match e.transcribe(&pcm, c[2].as_i64().unwrap()).await {
            Ok(text) => json!({"text": text}),
            Err(err) => err_json(err.as_ref()),
        };
        got["requests"] = Value::Array(t.seen.lock().unwrap().clone());
        let any = e.as_any().unwrap();
        let last = any
            .downcast_ref::<OpenAITranscription>()
            .or_else(|| any.downcast_ref::<LocalWhisper>().map(|l| &l.inner))
            .map(|x| x.last_request.lock().unwrap().clone());
        if let Some(last) = last {
            got["last_request"] = Value::Object(last.into_iter().map(|(k, v)| (k, json!(v))).collect());
        }
        assert_eq!(got, c[5], "{kind} {} {}", c[1], c[4]);
    }
}

#[tokio::test]
async fn probe_local_matches_python() {
    let f = fixture("audio_stt");
    for p in f["probes"].as_array().unwrap() {
        let t = fake(p[1].as_array().unwrap().clone());
        let out = probe_local(p[0].as_str().unwrap(), 1.0, Some(t.clone())).await;
        assert_eq!(json!([out, *t.urls.lock().unwrap()]), json!([p[2], p[3]]), "{}", p[0]);
    }
}
