//! Port of src/starling/live/qwen.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Qwen Omni realtime backend (Alibaba Model Studio, qwen3.8-omni-flash-realtime).
//!
//! EXPERIMENTAL and UNTESTED against the live API: no DashScope key was available when this was written. The app
//! never offers or starts it; only the CLI can select it with `live_provider = "qwen:..."`.
//!
//! The DashScope realtime endpoint follows the OpenAI Realtime event shape (session.update,
//! input_audio_buffer.append, response.*), with two documented differences handled here:
//!
//! - images go in with `input_image_buffer.append` (raw base64 JPEG, at most 2 per second, only after some audio has
//!   been appended), not as conversation items;
//! - auth is `Authorization: Bearer $DASHSCOPE_API_KEY` against wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime
//!   (Singapore; use dashscope.aliyuncs.com for mainland China via `base_urls.dashscope`).
//!
//! Function calling on the realtime Omni models was not confirmed in the docs we read. If the model never calls
//! tools, use Gemini Live or OpenAI Realtime. See the Live mode section of the README.
//!
//! The Python subclasses `OpenAIRealtimeBackend`; here the same backend runs with [`Flavor::Qwen`], and this module
//! holds what the subclass overrides.

use super::base::{Frame, PyErr, ToolSpec};
use super::openai::{Flavor, OpenAIRealtimeBackend, RealtimeOptions, dict, s};
use crate::providers::pyjson::Py;

pub const DEFAULT_BASE_URL: &str = "https://dashscope-intl.aliyuncs.com/api-ws/v1";
pub const MAX_FPS: f64 = 1.0;
pub const AUDIO_RATE: i64 = 16_000;
pub const PREFERS_CROPS: bool = false;
pub const VENDOR: &str = "qwen";
pub const FUNCTION_CALL_EVENT: &str = "response.function_call_arguments.done";

/// `QwenOmniBackend(model, api_key=, base_url=, ...)`: the realtime backend in its Qwen flavor.
pub struct QwenOmniBackend;

impl QwenOmniBackend {
    #[allow(clippy::new_ret_no_self)]
    pub fn new(
        model: &str,
        api_key: Option<&str>,
        base_url: &str,
        opts: RealtimeOptions,
    ) -> Result<OpenAIRealtimeBackend, PyErr> {
        OpenAIRealtimeBackend::with_flavor(Flavor::Qwen, model, api_key, base_url, opts)
    }
}

/// `QwenOmniBackend.session_update(system, tools)`
pub fn session_update(b: &OpenAIRealtimeBackend, system: &str, tools: &[ToolSpec]) -> Py {
    let modalities = if b.speak {
        vec![s("text"), s("audio")]
    } else {
        vec![s("text")]
    };
    let mut session = vec![
        ("modalities", Py::List(modalities)),
        ("instructions", s(system)),
        ("input_audio_format", s("pcm16")),
        (
            "turn_detection",
            dict(vec![
                ("type", s("server_vad")),
                ("silence_duration_ms", Py::Int(b.silence_ms)),
            ]),
        ),
        (
            "input_audio_transcription",
            dict(vec![("model", s("gummy-realtime-v1"))]),
        ),
    ];
    if !tools.is_empty() {
        session.push(("tools", OpenAIRealtimeBackend::tool_items(tools)));
    }
    dict(vec![("type", s("session.update")), ("session", dict(session))])
}

/// `QwenOmniBackend.send_frame(frame, note="")`: the raw JPEG into the image buffer.
pub async fn send_frame(b: &OpenAIRealtimeBackend, frame: &Frame) -> Result<bool, PyErr> {
    b.send(&dict(vec![
        ("type", s("input_image_buffer.append")),
        ("image", s(&frame.b64())),
    ]))
    .await?;
    b.state().frames_sent += 1;
    Ok(true)
}

/// `create(model, config, **kw)`
pub fn create(
    model: &str,
    api_key: Option<&str>,
    base_url: Option<&str>,
    opts: RealtimeOptions,
) -> Result<OpenAIRealtimeBackend, PyErr> {
    let model = if model.is_empty() {
        "qwen3.8-omni-flash-realtime"
    } else {
        model
    };
    QwenOmniBackend::new(
        model,
        api_key,
        base_url.filter(|u| !u.is_empty()).unwrap_or(DEFAULT_BASE_URL),
        opts,
    )
}
