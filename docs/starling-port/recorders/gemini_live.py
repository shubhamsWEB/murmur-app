"""Records what starling/providers/gemini_live.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/gemini_live.json:

- build_ws_url over base URLs (schemes, versions, ports, paths, an already-built Bidi URL);
- build_setup_message over configs x tools x thinking levels x max_tokens x system text x resumption handles;
- _decode_ws_message (str, UTF-8 bytes, non-objects, bad JSON);
- session scripts: a GeminiLiveSession over scripted sockets (setup, control fields, goAway rotation, drops with and
  without a resumption handle, errors, closes with reasons the key appears in, a setup that blocks past
  recv_timeout_s) and a sequence of calls (recv_message, send_audio/frame/text/client_content/tool_response,
  audio_end, cancel, receive_turn, reconnect, close, the clock moving). Each call's result or exception, every text
  frame each socket was sent, the connect arguments, the state, the timing and the callbacks;
- provider scripts: GeminiLiveProvider.stream with images (paced or not), messages, mic audio and live frames.

The sockets are the ports' stand-ins for `websockets.connect`; `asyncio.sleep` moves the fake clock (as the Python
tests patch it), so the 1 fps cap and the rotation wait run instantly.

Run with the venv's Python, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/gemini_live.py
"""

from __future__ import annotations

import asyncio
import base64
import dataclasses
import json
from pathlib import Path
from unittest.mock import patch

from websockets.exceptions import ConnectionClosedError, ConnectionClosedOK
from websockets.frames import Close

from starling.providers import gemini_live as gl
from starling.providers.base import Frame, Message, StreamTiming, ToolSpec

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/gemini_live.json"
REAL_SLEEP = asyncio.sleep


def exc(e: BaseException) -> dict:
    return {"error": type(e).__name__, "message": str(e)}


urls = []
for base in ["https://generativelanguage.googleapis.com/v1beta", "https://generativelanguage.googleapis.com/v1alpha",
             "wss://proxy.example/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent",
             "ws://proxy.example/ws/x.BidiGenerateContent", "ws://127.0.0.1:9000/v1beta", "http://localhost:8080/v1",
             "http://localhost:8080", "https://example.com/", "https://example.com/api/v1beta", "https://h:443/v2/x/y",
             "", "example.com/v1beta", "wss://proxy.example/other", "HTTPS://Host/V1", "https://user:pw@host/v1beta",
             "ftp://host/v1", "https://host/vNext/models", "https://[::1]:9/v1beta"]:
    try:
        urls.append({"base": base, "out": gl.build_ws_url(base)})
    except Exception as e:  # noqa: BLE001
        urls.append({"base": base, **exc(e)})

TOOLS = {
    "none": [],
    "one": [ToolSpec("act", "Execute an action")],
    "params": [ToolSpec("act", "Run lines", {"type": "object", "properties": {"lines": {"type": "array"}}, "required": ["lines"]}),
               ToolSpec("find", "Find", {"type": "object"})],
}
CONFIGS = {
    "default": {},
    "full": dict(compression_trigger_tokens=7000, compression_target_tokens=4000, silence_duration_ms=400, proactive_video=True),
    "audio-in": dict(input_audio_transcription=True, output_audio_transcription=False, response_modalities=("TEXT",)),
    "vad": dict(disable_automatic_vad=True, prefix_padding_ms=20, turn_coverage="TURN_INCLUDES_ALL_INPUT",
                activity_handling="NO_INTERRUPTION", media_resolution="MEDIA_RESOLUTION_LOW"),
    "bare": dict(enable_context_compression=False, enable_session_resumption=False, silence_duration_ms=0),
    "target-only": dict(compression_target_tokens=0, compression_trigger_tokens=None),
}
setups = []
for cname, ckw in CONFIGS.items():
    for level in (None, "", "low", " High ", "MEDIUM", "MINIMAL"):
        for tname, tools in TOOLS.items():
            for max_tokens, system, handle in ((None, "", None), (400, "Be brief.", "resume-tok-1"), (0, "", ""), (-5, "x", None)):
                if tname != "params" and level not in (None, " High ") and max_tokens is not None:
                    continue
                cfg = gl.LiveSessionConfig(**ckw, thinking_level=level)
                for model in ("gemini-4-live", "models/gemini-4-live"):
                    if model.startswith("models/") and (cname != "default" or tname != "one"):
                        continue
                    setups.append({
                        "model": model, "config": {**ckw, "thinking_level": level,
                                                   "response_modalities": list(ckw.get("response_modalities", ("AUDIO",)))},
                        "tools": tname, "max_tokens": max_tokens, "system": system, "handle": handle,
                        "out": json.dumps(gl.build_setup_message(model, cfg, system_instruction=system, tools=tools,
                                                                 max_tokens=max_tokens, resumption_handle=handle)),
                    })

decodes = []
for raw in ['{"a": 1}', b'{"b": [1, 2]}', "[1]", "null", "not json", b"\xff", '"s"', "{}", '{"x": NaN}']:
    try:
        decodes.append({"raw": raw if isinstance(raw, str) else {"b64": base64.b64encode(raw).decode()},
                        "out": json.dumps(gl._decode_ws_message(raw))})
    except Exception as e:  # noqa: BLE001
        decodes.append({"raw": raw if isinstance(raw, str) else {"b64": base64.b64encode(raw).decode()}, **exc(e)})


# ------------------------------------------------------------------------------------------------- scripted sockets
class Clock:
    def __init__(self, t):
        self.t = t

    def __call__(self):
        return self.t


class FakeWS:
    def __init__(self, items, log):
        self.items, self.sent, self.log = list(items), [], log

    async def send(self, text):
        self.sent.append(text)

    async def recv(self):
        if not self.items:
            await asyncio.Future()  # nothing more: blocks, as a quiet server does
        item = self.items.pop(0)
        if "msg" in item:
            return item["msg"]
        if "bytes" in item:
            return item["bytes"].encode()
        if "close" in item:
            code, reason = item["close"]
            cls = ConnectionClosedOK if code in (1000, 1001) else ConnectionClosedError
            raise cls(Close(code, reason) if code is not None else None, None)
        if "block" in item:
            await asyncio.Future()
        raise AssertionError(item)


class FakeCM:
    def __init__(self, ws, log):
        self.ws, self.log = ws, log

    async def __aenter__(self):
        return self.ws

    async def __aexit__(self, *a):
        self.log.append(["closed", self.log_index])


def run_scenario(sc):
    clock = Clock(sc.get("clock", 100.0))
    log, sockets, connects = [], [], []
    callbacks = []
    scripts = list(sc["sockets"])

    def fake_connect(url, **kw):
        connects.append({"url": url, "headers": kw.get("additional_headers"), "proxy": kw.get("proxy"),
                         "tls": kw.get("ssl") is not None})
        item = scripts.pop(0) if scripts else {"items": []}
        if "connect_error" in item:
            raise OSError(item["connect_error"])
        ws = FakeWS(item["items"], log)
        sockets.append(ws)
        cm = FakeCM(ws, log)
        cm.log_index = len(sockets) - 1
        return cm

    async def fake_sleep(dt, *a, **k):
        clock.t += dt
        await REAL_SLEEP(0)

    cfg = gl.LiveSessionConfig(**sc.get("config", {}))
    session = gl.GeminiLiveSession(
        model=sc.get("model", "gemini-4-live"), api_key=sc.get("key", "k"), base_url=sc.get("base_url", gl.DEFAULT_BASE_URL),
        config=cfg, system_instruction=sc.get("system", ""), tools=TOOLS[sc.get("tools", "none")],
        max_tokens=sc.get("max_tokens"),
        on_audio=lambda b: callbacks.append(["audio", base64.b64encode(b).decode()]),
        on_input_transcription=lambda t: callbacks.append(["input", t]),
        on_interrupt=lambda: callbacks.append(["interrupt"]), clock=clock)
    steps = []

    async def go():
        for op in sc["ops"]:
            name = op[0]
            timing = StreamTiming()
            try:
                if name == "connect":
                    await session.connect(timing=timing)
                    r = None
                elif name == "recv":
                    r = json.dumps(await asyncio.wait_for(session.recv_message(), 2))
                elif name == "audio":
                    await session.send_audio(base64.b64decode(op[1]), sample_rate=op[2])
                    r = None
                elif name == "audio_end":
                    await session.send_audio_end()
                    r = None
                elif name == "frame":
                    r = await session.send_frame(Frame(base64.b64decode(op[1]), 4, 4, 0.0), wait=op[2])
                elif name == "text":
                    await session.send_text(op[1])
                    r = None
                elif name == "client_content":
                    await session.send_client_content([Message(m[0], m[1]) for m in op[1]], turn_complete=op[2])
                    r = None
                elif name == "tool_response":
                    await session.send_tool_response(op[1])
                    r = None
                elif name == "cancel":
                    await session.cancel()
                    r = None
                elif name == "reset_cancel":
                    session.reset_cancel()
                    r = None
                elif name == "turn":
                    out = []
                    async for d in session.receive_turn(timing=timing):
                        out.append(d)
                        if len(op) > 1 and op[1] == "cancel_after_first":
                            await session.cancel()
                    r = out
                elif name == "reconnect":
                    r = await session.reconnect()
                elif name == "close":
                    await session.close()
                    r = None
                elif name == "advance":
                    clock.t += op[1]
                    r = None
                else:
                    raise AssertionError(name)
                res = {"out": r}
            except Exception as e:  # noqa: BLE001
                res = exc(e)
            steps.append({"op": op, **res, "state": dataclasses.asdict(session.state), "connected": session._ws is not None,
                          "last_send_at": session.last_send_at, "clock": clock.t,
                          "timing": [timing.input_tokens, timing.output_tokens, timing.first_token_at is not None,
                                     timing.done_at is not None, timing.headers_at is not None]})

    with patch.object(gl, "connect", fake_connect), patch.object(gl.asyncio, "sleep", fake_sleep):
        asyncio.run(go())
    return {**sc, "steps": steps, "sent": [ws.sent for ws in sockets], "connects": connects, "callbacks": callbacks,
            "closes": log}


def m(obj):
    return {"msg": json.dumps(obj)}


SETUP = m({"setupComplete": {}})
F1 = base64.b64encode(b"\xff\xd8\xff\xd9").decode()
PCM = base64.b64encode(b"\x00\x01" * 160).decode()
SCENARIOS = [
    {"name": "connect and send", "sockets": [{"items": [SETUP]}], "system": "Be brief.", "tools": "params",
     "ops": [["connect"], ["audio", PCM, None], ["audio", PCM, 24000], ["audio", "", None], ["audio_end"],
             ["frame", F1, False], ["frame", F1, False], ["advance", 0.4], ["frame", F1, False], ["advance", 0.6],
             ["frame", F1, False], ["frame", F1, True], ["text", "hello \"you\" é"], ["text", ""],
             ["client_content", [["system", "s"], ["user", "u"], ["assistant", "a"]], True],
             ["client_content", [], False], ["client_content", [], True],
             ["tool_response", [{"id": "c1", "name": "act", "response": {"ok": True, "done": ["x"]}}]],
             ["cancel"], ["reset_cancel"], ["close"], ["text", "after close"]]},
    {"name": "fps config", "config": {"max_fps": 0.25}, "sockets": [{"items": [SETUP]}],
     "ops": [["connect"], ["frame", F1, False], ["advance", 2.0], ["frame", F1, False], ["advance", 2.0],
             ["frame", F1, False], ["frame", F1, True]]},
    {"name": "fps over cap", "config": {"max_fps": 5.0}, "sockets": [{"items": [SETUP]}],
     "ops": [["connect"], ["frame", F1, False], ["advance", 0.5], ["frame", F1, False]]},
    {"name": "control fields", "sockets": [{"items": [
        m({"sessionResumptionUpdate": {"newHandle": "h1", "resumable": True}}), SETUP,
        m({"session_resumption_update": {"new_handle": "h2"}}),
        m({"sessionResumptionUpdate": {"newHandle": "", "resumable": 1}}),
        m({"sessionResumptionUpdate": {"newHandle": 5}}),
        m({"toolCallCancellation": {"ids": ["a", 2, None]}}), m({"tool_call_cancellation": {"ids": "x"}}),
        m({"usageMetadata": {"promptTokenCount": 3}}), {"bytes": json.dumps({"b": 1})}, m({"goAway": {"timeLeft": "45s"}})]},
        {"items": [SETUP, m({"after": "rotation"})]}],
     "ops": [["connect"], ["recv"], ["recv"], ["recv"], ["recv"], ["recv"], ["recv"], ["recv"], ["recv"], ["recv"],
             ["advance", 7300], ["reconnect"]]},
    {"name": "goaway rotation", "sockets": [
        {"items": [SETUP, m({"sessionResumptionUpdate": {"newHandle": "h1", "resumable": True}}), m({"goAway": {"time_left": 30}})]},
        {"items": [SETUP, m({"serverContent": {"turnComplete": True}})]}],
     "ops": [["connect"], ["recv"], ["recv"], ["recv"], ["text", "x"]]},
    {"name": "goaway rotation fails", "sockets": [
        {"items": [SETUP, m({"sessionResumptionUpdate": {"newHandle": "h1", "resumable": True}}), m({"goAway": {"timeLeft": "30s"}})]},
        {"items": [m({"error": {"status": "INVALID_ARGUMENT"}})]}],
     "ops": [["connect"], ["recv"], ["recv"], ["recv"]]},
    {"name": "drop with handle", "sockets": [
        {"items": [SETUP, m({"sessionResumptionUpdate": {"newHandle": "h1", "resumable": True}}), {"close": [1011, "internal"]}]},
        {"items": [SETUP, m({"serverContent": {"outputTranscription": {"text": "back"}}})]}],
     "ops": [["connect"], ["recv"], ["recv"]]},
    {"name": "drop without handle", "key": "AIzaSySecretValue12345678901234567890",
     "sockets": [{"items": [SETUP, {"close": [1007, "Invalid key AIzaSySecretValue12345678901234567890 "]}]}],
     "ops": [["connect"], ["recv"]]},
    {"name": "drop no frame", "sockets": [{"items": [SETUP, {"close": [None, ""]}]}], "ops": [["connect"], ["recv"]]},
    {"name": "setup closed", "key": "AIzaSySecretValue12345678901234567890",
     "sockets": [{"items": [{"close": [1007, "Invalid key AIzaSySecretValue12345678901234567890"]}]}],
     "ops": [["connect"], ["text", "x"]]},
    {"name": "setup error", "key": "sekret-key-123",
     "sockets": [{"items": [m({"error": {"code": 403, "message": "m"}})]}, {"items": [m({"error": {"status": "BAD sekret-key-123"}})]},
                 {"items": [m({"error": {}})]}],
     "ops": [["connect"], ["connect"], ["connect"]]},
    {"name": "setup snake and non-object", "sockets": [{"items": [m({"setup_complete": {}})]}, {"items": [{"msg": "[1]"}]},
                                                        {"items": [{"msg": "nope"}]}, {"connect_error": "refused"}],
     "ops": [["connect"], ["connect"], ["connect"], ["connect"]]},
    {"name": "setup timeout", "config": {"recv_timeout_s": 0.05}, "sockets": [{"items": [{"block": True}]}],
     "ops": [["connect"], ["recv"]]},
    {"name": "setup deadline passed", "config": {"recv_timeout_s": 0.0}, "sockets": [{"items": [SETUP]}], "ops": [["connect"]]},
    {"name": "turn", "sockets": [{"items": [SETUP,
        {"bytes": json.dumps({"serverContent": {"modelTurn": {"parts": [{"text": "hidden", "thought": True},
                                                                         {"inlineData": {"data": base64.b64encode(b"\x01\x02").decode()}}]},
                                                 "outputTranscription": {"text": "Clicking "}}})},
        m({"serverContent": {"inputTranscription": {"text": "you said"}, "modelTurn": {"parts": [{"text": "part"}, "x", {"text": ""}]}}}),
        m({"usageMetadata": {"promptTokenCount": 512, "responseTokenCount": 24}}),
        m({"server_content": {"output_transcription": {"text": "search."}, "turn_complete": True, "interaction_status": "IN_PROGRESS"}}),
        m({"serverContent": {"outputTranscription": {"text": " Done."}, "turnComplete": True, "interactionStatus": "IDLE"}}),
        m({"serverContent": {"outputTranscription": {"text": "next"}, "turnComplete": True}})]}],
     "ops": [["connect"], ["turn"], ["turn"]]},
    {"name": "turn interrupted", "sockets": [{"items": [SETUP, m({"serverContent": {"outputTranscription": {"text": "Starting..."}}}),
        m({"toolCallCancellation": {"ids": ["call-42"]}}), m({"serverContent": {"interrupted": True}}),
        m({"serverContent": {"outputTranscription": {"text": "Should not yield"}}})]}],
     "ops": [["connect"], ["turn"]]},
    {"name": "turn error", "sockets": [{"items": [SETUP, m({"error": {"code": 500}})]}], "ops": [["connect"], ["turn"]]},
    {"name": "turn cancel", "sockets": [{"items": [SETUP, m({"serverContent": {"outputTranscription": {"text": "Part 1 "}}}),
        m({"serverContent": {"outputTranscription": {"text": "Part 2"}}})]}],
     "ops": [["connect"], ["turn", "cancel_after_first"]]},
    {"name": "turn goaway reconnect", "clock": 1000.0, "sockets": [
        {"items": [SETUP, m({"sessionResumptionUpdate": {"newHandle": "handle-v1", "resumable": True}}),
                   m({"serverContent": {"outputTranscription": {"text": "Before drop. "}}}), m({"goAway": {"timeLeft": "45s"}}),
                   {"close": [1000, "rotating"]}]},
        {"items": [SETUP, m({"sessionResumptionUpdate": {"newHandle": "handle-v2", "resumable": True}}),
                   m({"serverContent": {"outputTranscription": {"text": "After resume."}, "turnComplete": True}})]},
        {"items": [SETUP]}],
     "ops": [["connect"], ["turn"], ["reconnect"], ["advance", 7201.0], ["reconnect"]]},
    {"name": "turn drop no budget", "config": {"max_reconnects": 0}, "sockets": [
        {"items": [SETUP, m({"sessionResumptionUpdate": {"newHandle": "h", "resumable": True}}), {"close": [1006, ""]}]}],
     "ops": [["connect"], ["turn"]]},
    {"name": "turn timeout", "config": {"recv_timeout_s": 0.05}, "sockets": [{"items": [SETUP, {"block": True}]}],
     "ops": [["connect"], ["turn"]]},
    {"name": "manual vad cancel", "config": {"disable_automatic_vad": True}, "sockets": [{"items": [SETUP]}],
     "ops": [["connect"], ["cancel"], ["close"], ["cancel"]]},
    {"name": "no resumption", "config": {"enable_session_resumption": False}, "sockets": [
        {"items": [SETUP, m({"sessionResumptionUpdate": {"newHandle": "h", "resumable": True}})]}],
     "ops": [["connect"], ["recv"], ["reconnect"]]},
    {"name": "local ws", "base_url": "http://127.0.0.1:9/v1beta/", "sockets": [{"items": [SETUP]}], "ops": [["connect"]]},
    {"name": "models prefix", "model": "models/gemini-x", "sockets": [{"items": [SETUP]}], "ops": [["connect"]]},
]
sessions = [run_scenario(sc) for sc in SCENARIOS]


# ---------------------------------------------------------------------------------------------- provider scripts
def run_provider(pc):
    clock = Clock(pc.get("clock", 0.0))
    sockets, connects, callbacks = [], [], []
    scripts = list(pc["sockets"])

    def fake_connect(url, **kw):
        connects.append({"url": url, "headers": kw.get("additional_headers"), "proxy": kw.get("proxy"),
                         "tls": kw.get("ssl") is not None})
        ws = FakeWS(scripts.pop(0)["items"], [])
        sockets.append(ws)
        cm = FakeCM(ws, [])
        cm.log_index = 0
        return cm

    async def fake_sleep(dt, *a, **k):
        clock.t += dt
        await REAL_SLEEP(0)

    provider = gl.GeminiLiveProvider(model=pc.get("model", "gemini-4-live"), api_key=pc.get("key", "k"), clock=clock,
                                     on_audio=lambda b: callbacks.append(["audio", base64.b64encode(b).decode()]),
                                     on_interrupt=lambda: callbacks.append(["interrupt"]))

    async def go():
        opts = {}
        if "pace_images" in pc:
            opts["pace_images"] = pc["pace_images"]
        if "audio" in pc:
            async def audio():
                for c in pc["audio"]:
                    yield base64.b64decode(c)
            opts["audio"] = audio()
        if "frames" in pc:
            async def frames():
                for f in pc["frames"]:
                    yield Frame(base64.b64decode(f), 2, 2, 0.0)
            opts["frames"] = frames()
        images = [Frame(base64.b64decode(f), 4, 4, 0.0) for f in pc.get("images", [])]
        out = []
        try:
            async for d in provider.stream([Message(r, c) for r, c in pc["messages"]], images=images,
                                           tools=TOOLS[pc.get("tools", "none")], max_tokens=pc.get("max_tokens", 800), **opts):
                out.append(d)
            return {"out": out}
        except Exception as e:  # noqa: BLE001
            return {"out": out, **exc(e)}

    with patch.object(gl, "connect", fake_connect), patch.object(gl.asyncio, "sleep", fake_sleep):
        res = asyncio.run(go())
    t = provider.timing
    return {**pc, **res, "sent": [ws.sent for ws in sockets], "connects": connects, "callbacks": callbacks,
            "state": dataclasses.asdict(provider.state), "timing": [t.input_tokens, t.output_tokens]}


Z = base64.b64encode(b"zoom").decode()
F2 = base64.b64encode(b"\xff\xd8\x00\xff\xd9").decode()
DONE = m({"serverContent": {"turnComplete": True}})
PROVIDERS = [
    {"name": "planner images", "messages": [["user", "Image 2 shows inspect (0, 0, 16, 12)."]], "images": [F1, Z],
     "sockets": [{"items": [SETUP, DONE]}]},
    {"name": "unpaced", "messages": [["user", "p"]], "images": [F1, Z], "pace_images": False, "sockets": [{"items": [SETUP, DONE]}]},
    {"name": "live frames", "messages": [["user", "p"]], "images": [F1, Z], "frames": [F2], "sockets": [{"items": [SETUP, DONE]}]},
    {"name": "audio", "clock": 100.0, "messages": [["system", "Voice assistant"], ["system", ""], ["system", "Two"]],
     "images": [F1, F1, F2], "audio": [PCM, "", PCM], "tools": "one", "max_tokens": 64,
     "sockets": [{"items": [SETUP, m({"serverContent": {"outputTranscription": {"text": "Clicking "}}}),
                            m({"serverContent": {"outputTranscription": {"text": " Done."}, "turnComplete": True}, "usageMetadata": {"promptTokenCount": 512, "responseTokenCount": 24}})]}]},
    {"name": "audio with turns", "messages": [["user", "u"], ["assistant", "a"]], "audio": [PCM],
     "sockets": [{"items": [SETUP, DONE]}]},
    {"name": "empty audio", "messages": [["user", "u"]], "audio": [""], "sockets": [{"items": [SETUP, DONE]}]},
    {"name": "empty audio no turns", "messages": [["system", "s"]], "audio": [], "sockets": [{"items": [SETUP, DONE]}]},
    {"name": "no messages", "messages": [], "sockets": [{"items": [SETUP, DONE]}]},
    {"name": "barge in", "messages": [["user", "go"]], "sockets": [{"items": [SETUP,
        m({"serverContent": {"outputTranscription": {"text": "Starting..."}}}), m({"toolCallCancellation": {"ids": ["call-42"]}}),
        m({"serverContent": {"interrupted": True}})]}]},
    {"name": "resume", "clock": 1000.0, "messages": [["user", "keep going"]], "sockets": [
        {"items": [SETUP, m({"sessionResumptionUpdate": {"newHandle": "handle-v1", "resumable": True}}),
                   m({"serverContent": {"outputTranscription": {"text": "Before drop. "}}}), m({"goAway": {"timeLeft": "45s"}}),
                   {"close": [1000, "rotating"]}]},
        {"items": [SETUP, m({"serverContent": {"outputTranscription": {"text": "After resume."}, "turnComplete": True}})]}]},
    {"name": "no key", "key": None, "messages": [["user", "hello"]], "sockets": []},
]
providers = [run_provider(pc) for pc in PROVIDERS]

consts = {"default_model": gl.DEFAULT_MODEL, "default_base_url": gl.DEFAULT_BASE_URL, "rate": gl.DEFAULT_AUDIO_SAMPLE_RATE,
          "max_video_fps": gl.MAX_VIDEO_FPS, "ttl": gl.RESUMPTION_HANDLE_TTL_S, "recv_timeout": gl.DEFAULT_RECV_TIMEOUT_S,
          "config_defaults": {k: (list(v) if isinstance(v, tuple) else v) for k, v in dataclasses.asdict(gl.LiveSessionConfig()).items()}}
OUT.write_text(json.dumps({"consts": consts, "urls": urls, "setups": setups, "decodes": decodes, "sessions": sessions,
                           "providers": providers}, ensure_ascii=False, separators=(",", ":")))
print(OUT, OUT.stat().st_size, len(setups), len(sessions), len(providers))
