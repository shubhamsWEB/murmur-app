//! Port of src/starling/providers/openai_realtime.py (Starling, MIT).
//!
//! One explicit turn per WebSocket. Audio chunks are raw mono PCM16LE at 24 kHz.
//!
//! The socket is the live module's (`live::openai::WsConnection`): the provider's own connector when set (tests),
//! else the app's (`live::openai::set_ws_connector`), else `live::ws` (tokio-tungstenite with rustls). Frames are
//! written as Python's `json.dumps` writes them.

use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use crate::config::Env;
use crate::decide::structured::dumps;
use crate::live::openai::{WsConnection, WsConnector, WsError, WsRequest, b64encode, quote_plus, ws_connector};
use crate::providers::base::{
    Frame, Message, Provider, ProviderError, StreamError, StreamTiming, TextStream, TimingCell, ToolSpec, api_key,
    text_stream,
};
use crate::providers::pyjson::{self, Py, PyDict, PyErr, py_str};
use futures_util::{Stream, StreamExt};

pub const DEFAULT_MODEL: &str = "gpt-realtime-2.1";
pub const DEFAULT_BASE_URL: &str = "https://api.openai.com/v1";
/// `asyncio.timeout(60)` around each read.
pub const READ_TIMEOUT_S: f64 = 60.0;

/// The utterance: a finite stream of PCM chunks.
pub type AudioChunks<'a> = Pin<Box<dyn Stream<Item = Vec<u8>> + Send + 'a>>;

pub struct OpenAIRealtime {
    pub model: String,
    pub name: String,
    pub api_key: Option<String>,
    pub base_url: String,
    pub timing: TimingCell,
    /// Opens the socket; None: the app's, else `live::ws`.
    pub connector: Option<WsConnector>,
    /// Where a missing key is read (`os.environ`); None: this process's environment, read at stream time.
    pub env: Option<Env>,
}

fn dict(items: Vec<(&str, Py)>) -> Py {
    Py::Dict(PyDict(items.into_iter().map(|(k, v)| (k.to_string(), v)).collect()))
}

fn s(text: &str) -> Py {
    Py::Str(text.to_string())
}

/// `v[key]` on a value `json.loads` gave, with Python's errors.
pub fn getitem<'a>(v: &'a Py, key: &str) -> Result<&'a Py, PyErr> {
    match v {
        Py::Dict(d) => d
            .get(key)
            .ok_or_else(|| PyErr::new("KeyError", starling_pycompat::text::repr(key))),
        Py::List(_) => Err(PyErr::new(
            "TypeError",
            "list indices must be integers or slices, not str",
        )),
        Py::Str(_) => Err(PyErr::new("TypeError", "string indices must be integers, not 'str'")),
        other => Err(PyErr::new(
            "TypeError",
            format!("'{}' object is not subscriptable", other.type_name()),
        )),
    }
}

/// `urlencode({"model": model})`.
pub fn urlencode_model(model: &str) -> String {
    format!("model={}", quote_plus(model))
}

/// `websockets`' `ConnectionClosed` as the exception it is (close codes 1000 and 1001 are the OK kind).
fn closed_error(code: u16, reason: &str) -> StreamError {
    let type_name = if code == 1000 || code == 1001 {
        "ConnectionClosedOK"
    } else {
        "ConnectionClosedError"
    };
    let message = if code == 1006 {
        "no close frame received or sent".to_string()
    } else if reason.is_empty() {
        format!("received {code}; then sent {code}")
    } else {
        format!("received {code} ({reason}); then sent {code}")
    };
    StreamError::Python {
        type_name: type_name.into(),
        message,
    }
}

impl OpenAIRealtime {
    /// `OpenAIRealtime(model="gpt-realtime-2.1", api_key=None, base_url="https://api.openai.com/v1")`.
    pub fn new(model: &str, api_key: Option<String>, base_url: &str) -> OpenAIRealtime {
        OpenAIRealtime {
            model: model.to_string(),
            name: format!("openai-realtime:{model}"),
            api_key,
            base_url: base_url.trim_end_matches('/').to_string(),
            timing: TimingCell::new(),
            connector: None,
            env: None,
        }
    }

    /// `base_url.replace("https://", "wss://", 1) + "/realtime?" + urlencode({"model": model})`.
    pub fn url(&self) -> String {
        format!(
            "{}/realtime?{}",
            self.base_url.replacen("https://", "wss://", 1),
            urlencode_model(&self.model)
        )
    }

    /// The `session` of the first `session.update`.
    pub fn session(&self, messages: &[Message], tools: &[ToolSpec], max_tokens: i64) -> Py {
        let mut session = vec![
            ("type", s("realtime")),
            ("output_modalities", Py::List(vec![s("text")])),
            ("max_output_tokens", Py::Int(max_tokens)),
            (
                "audio",
                dict(vec![(
                    "input",
                    dict(vec![
                        ("turn_detection", Py::None),
                        ("format", dict(vec![("type", s("audio/pcm")), ("rate", Py::Int(24000))])),
                    ]),
                )]),
            ),
        ];
        if !tools.is_empty() {
            session.push((
                "tools",
                Py::List(
                    tools
                        .iter()
                        .map(|t| {
                            dict(vec![
                                ("type", s("function")),
                                ("name", s(&t.name)),
                                ("description", s(&t.description)),
                                ("parameters", pyjson::from_value(&t.parameters)),
                            ])
                        })
                        .collect(),
                ),
            ));
        }
        let instructions: Vec<&str> = messages
            .iter()
            .filter(|m| m.role == "system" || m.role == "developer")
            .map(|m| m.content.as_str())
            .collect();
        if !instructions.is_empty() {
            session.push(("instructions", s(&instructions.join("\n"))));
        }
        dict(session)
    }

    /// Every text frame before the audio: the session, the conversation, the frames.
    pub fn opening(&self, messages: &[Message], images: &[Frame], tools: &[ToolSpec], max_tokens: i64) -> Vec<String> {
        let mut out = vec![dumps(&dict(vec![
            ("type", s("session.update")),
            ("session", self.session(messages, tools, max_tokens)),
        ]))];
        for m in messages {
            if m.role == "system" || m.role == "developer" {
                continue;
            }
            let kind = if m.role == "assistant" {
                "output_text"
            } else {
                "input_text"
            };
            out.push(dumps(&dict(vec![
                ("type", s("conversation.item.create")),
                (
                    "item",
                    dict(vec![
                        ("type", s("message")),
                        ("role", s(&m.role)),
                        (
                            "content",
                            Py::List(vec![dict(vec![("type", s(kind)), ("text", s(&m.content))])]),
                        ),
                    ]),
                ),
            ])));
        }
        for f in images {
            out.push(dumps(&dict(vec![
                ("type", s("conversation.item.create")),
                (
                    "item",
                    dict(vec![
                        ("type", s("message")),
                        ("role", s("user")),
                        (
                            "content",
                            Py::List(vec![dict(vec![
                                ("type", s("input_image")),
                                (
                                    "image_url",
                                    s(&format!("data:image/jpeg;base64,{}", b64encode(&f.jpeg))),
                                ),
                            ])]),
                        ),
                    ]),
                ),
            ])));
        }
        out
    }

    fn key(&self) -> Result<String, StreamError> {
        if let Some(k) = self.api_key.as_deref().filter(|k| !k.is_empty()) {
            return Ok(k.to_string());
        }
        let env = self.env.clone().unwrap_or_else(Env::process);
        // os.environ["OPENAI_API_KEY"]: set but empty is still a key.
        env.get("OPENAI_API_KEY")
            .map(str::to_string)
            .ok_or_else(|| StreamError::Python {
                type_name: "KeyError".into(),
                message: "'OPENAI_API_KEY'".into(),
            })
    }

    /// `stream(messages, images=..., tools=..., max_tokens=..., audio=...)`: `audio` is the utterance, sent and
    /// committed before the response is asked for.
    pub fn stream_audio<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        tools: &'a [ToolSpec],
        max_tokens: i64,
        audio: Option<AudioChunks<'a>>,
    ) -> TextStream<'a> {
        text_stream(move |co| async move {
            self.timing.reset();
            let key = self.key()?;
            let url = self.url();
            let proxy = crate::config::ws_proxy(&url).map_err(|e| StreamError::Python {
                type_name: "ValueError".into(),
                message: e,
            })?;
            let request = WsRequest {
                url,
                headers: vec![("Authorization".into(), format!("Bearer {key}"))],
                max_size: 1 << 20,
                proxy,
            };
            let connector = self
                .connector
                .clone()
                .or_else(ws_connector)
                .unwrap_or_else(crate::live::ws::connector);
            let ws: Arc<dyn WsConnection> = connector(request).await.map_err(StreamError::from)?;
            let result = async {
                self.timing.mark_headers();
                for frame in self.opening(messages, images, tools, max_tokens) {
                    ws.send(frame).await?;
                }
                let mut size = 0usize;
                if let Some(mut audio) = audio {
                    while let Some(chunk) = audio.next().await {
                        if !chunk.is_empty() {
                            size += chunk.len();
                            ws.send(dumps(&dict(vec![
                                ("type", s("input_audio_buffer.append")),
                                ("audio", s(&b64encode(&chunk))),
                            ])))
                            .await?;
                        }
                    }
                }
                if size > 0 {
                    ws.send(dumps(&dict(vec![("type", s("input_audio_buffer.commit"))])))
                        .await?;
                }
                ws.send(dumps(&dict(vec![("type", s("response.create"))]))).await?;
                Ok::<(), PyErr>(())
            }
            .await;
            if let Err(e) = result {
                let _ = ws.close().await;
                return Err(e.into());
            }
            let outcome: Result<(), StreamError> = async {
                loop {
                    let raw = match tokio::time::timeout(Duration::from_secs_f64(READ_TIMEOUT_S), ws.recv()).await {
                        Err(_) => {
                            return Err(StreamError::Python {
                                type_name: "TimeoutError".into(),
                                message: String::new(),
                            });
                        }
                        Ok(Err(WsError::Closed(code, reason))) => return Err(closed_error(code, &reason)),
                        Ok(Err(WsError::Other(e))) => return Err(e.into()),
                        Ok(Ok(raw)) => raw,
                    };
                    let event = pyjson::loads(&raw).map_err(|e| StreamError::Python {
                        type_name: e.type_name().into(),
                        message: e.to_string(),
                    })?;
                    let kind = getitem(&event, "type")?;
                    if kind.as_str() == Some("response.output_text.delta") {
                        self.timing.mark_token();
                        let delta = getitem(&event, "delta")?;
                        co.yield_(Ok(py_str(delta).into())).await;
                    } else if kind.as_str() == Some("error") {
                        let code = getitem(&event, "error")?.get("code")?.cloned().unwrap_or(Py::None);
                        return Err(ProviderError::new(format!("Realtime error: {}", py_str(&code))).into());
                    } else if kind.as_str() == Some("response.done") {
                        self.timing.mark_done();
                        let status = getitem(getitem(&event, "response")?, "status")?;
                        if status.as_str() != Some("completed") {
                            return Err(ProviderError::new(format!("Realtime response: {}", py_str(status))).into());
                        }
                        return Ok(());
                    }
                }
            }
            .await;
            let _ = ws.close().await;
            outcome
        })
    }
}

impl Provider for OpenAIRealtime {
    fn name(&self) -> String {
        self.name.clone()
    }

    fn supports_images(&self) -> bool {
        true
    }

    fn supports_audio_in(&self) -> bool {
        true
    }

    fn timing(&self) -> Option<StreamTiming> {
        Some(self.timing.get())
    }

    fn stream<'a>(
        &'a self,
        messages: &'a [Message],
        images: &'a [Frame],
        tools: &'a [ToolSpec],
        max_tokens: i64,
    ) -> TextStream<'a> {
        self.stream_audio(messages, images, tools, max_tokens, None)
    }
}

/// `create(model, config)`; Err is a bad base URL.
pub fn create(model: &str, config: &crate::config::Config) -> Result<OpenAIRealtime, String> {
    let base = config.base_url("openai")?;
    Ok(OpenAIRealtime::new(
        model,
        api_key(config, "openai"),
        if base.is_empty() { DEFAULT_BASE_URL } else { &base },
    ))
}
