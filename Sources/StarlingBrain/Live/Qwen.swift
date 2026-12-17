// Port of starling/live/qwen.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt): Qwen Omni realtime backend (Alibaba Model Studio,
// qwen3.8-omni-flash-realtime).
//
// EXPERIMENTAL and UNTESTED against the live API: no DashScope key was available when this was written. The app
// never offers or starts it; only the CLI can select it with `live_provider = "qwen:..."`.
//
// The DashScope realtime endpoint follows the OpenAI Realtime event shape (session.update, input_audio_buffer.append,
// response.*), with two documented differences handled here:
//
// - images go in with `input_image_buffer.append` (raw base64 JPEG, at most 2 per second, only after some audio has
//   been appended), not as conversation items;
// - auth is `Authorization: Bearer $DASHSCOPE_API_KEY` against wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime
//   (Singapore; use dashscope.aliyuncs.com for mainland China via `base_urls.dashscope`).
//
// Function calling on the realtime Omni models was not confirmed in the docs we read. If the model never calls tools,
// use Gemini Live or OpenAI Realtime. See the Live mode section of the README.

import Foundation
import StarlingCore

/// Module-level names of starling/live/qwen.py.
public enum STLiveQwen {
    public static let defaultBaseUrl = "https://dashscope-intl.aliyuncs.com/api-ws/v1"

    /// `create(model, config, **kw)`
    public static func create(_ model: String, apiKey: String?, baseUrl: String?, silenceMs: Int = 300) throws
        -> QwenOmniBackend
    {
        try QwenOmniBackend(model.isEmpty ? "qwen3.8-omni-flash-realtime" : model, apiKey: apiKey,
                            baseUrl: (baseUrl ?? "").isEmpty ? defaultBaseUrl : baseUrl!, silenceMs: silenceMs)
    }
}

public final class QwenOmniBackend: OpenAIRealtimeBackend, @unchecked Sendable {
    override public class var defaultMaxFps: Double { 1.0 }
    override public class var defaultAudioRate: Int { 16_000 }
    override public class var defaultPrefersCrops: Bool { false }
    override public class var vendor: String { "qwen" }
    override public class var functionCallEvent: String { "response.function_call_arguments.done" }

    override public func url() -> String {
        STPy.replace1(baseUrl, "https://", "wss://") + "/realtime?model=\(model)"
    }

    override public func sessionUpdate(_ system: String, _ tools: [ToolSpec]) -> PyValue {
        var session: PyValueDict = [
            "modalities": speak ? ["text", "audio"] : ["text"],
            "instructions": .str(system),
            "input_audio_format": "pcm16",
            "turn_detection": ["type": "server_vad", "silence_duration_ms": .int(silenceMs)],
            "input_audio_transcription": ["model": "gummy-realtime-v1"],
        ]
        if !tools.isEmpty { session["tools"] = STLiveOpenAI.toolItems(tools) }
        return ["type": "session.update", "session": .dict(session)]
    }

    override public func sendFrame(_ frame: Frame, _ note: String) async throws -> Bool {
        try await send(["type": "input_image_buffer.append", "image": .str(frame.b64())])
        locked { _framesSent += 1 }
        return true
    }
}
