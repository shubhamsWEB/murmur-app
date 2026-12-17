"""Records what Starling's model adapters (src/starling/providers/, Starling @ e369e3e, MIT) send and how they read
what comes back, for the Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/providers_scenarios.json. One scenario: a provider spec, the
environment and config it is built with, one or more turns (messages, frames, tools, max_tokens), and the replies the
fake transport hands back in order (status, headers, body in chunks, or a transport exception). Recorded: what
get_provider built (or the error), every request (method, URL, headers, JSON body; key values replaced by
<KEY:ENV_NAME>), each turn's yielded text chunks, its error (type and message), its timing marks and token counts, and
what the provider kept afterwards (Gemini's thinking setting). The stream samples come from repo/tests
(test_providers.py, test_providers_plus.py, test_provider_sse.py, test_openai_adapters.py, test_model_errors.py) plus
sweeps of conversations, frames and tool lists for every adapter, and bodies cut into chunks at every size.

No network: httpx.AsyncClient is replaced by one on a MockTransport for the whole run.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/providers_scenarios.py
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
from pathlib import Path
from typing import Any

import httpx

from starling import config as config_mod
from starling.config import DEFAULT_KEY_ENVS, Config
from starling.providers import _http, get_provider
from starling.types import Frame, Message, ToolSpec

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/providers_scenarios.json"

# Synthetic keys, long enough for redact() to scrub them by value.
KEYS = {
    "ANTHROPIC_API_KEY": "test-anthropic-key-0001",
    "CLAUDE_API_KEY": "test-claude-key-0002",
    "GEMINI_API_KEY": "test-gemini-key-0003",
    "GOOGLE_API_KEY": "test-google-key-0004",
    "OPENAI_API_KEY": "test-openai-key-0005",
    "OPENROUTER_API_KEY": "test-openrouter-key-0006",
    "DEEPSEEK_API_KEY": "test-deepseek-key-0007",
    "AI_GATEWAY_API_KEY": "vck_test0000secret0000value0000",
    "OPENAI_COMPATIBLE_API_KEY": "test-compatible-key-0008",
    "MURMUR_CLOUD_TOKEN": "test-murmur-cloud-token-0009",
}
ALL_KEY_ENVS = sorted({n for envs in DEFAULT_KEY_ENVS.values() for n in envs} | set(KEYS))
BASE_URL_ENVS = [
    f"STARLING_{v.upper().replace('-', '_')}_BASE_URL"
    for v in (*config_mod.DEFAULT_BASE_URLS, "murmur-cloud", "x")
]
OTHER_ENVS = ["STARLING_ALLOW_CLEARTEXT_BASE_URL", "STARLING_FAKE_SCRIPT_FILE", "STARLING_FAKE_UNRELIABLE",
              "STARLING_FAKE_CHUNK_MS", "STARLING_FAKE_TTFT_MS", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
              "http_proxy", "https_proxy", "all_proxy", "NO_PROXY", "no_proxy"]

FRAMES = {
    "f1": Frame(b"jpg", 4, 2, 0.0),
    "f2": Frame(b"\xff\xd8jpeg\x00\xff\xd9", 320, 200, 1.5, seq=3),
    "big": Frame(bytes(range(256)) * 3, 1280, 800, 2.0, seq=9),
}

MSGS = {
    "su": [("system", "sys"), ("user", "do it")],
    "u": [("user", "click Apply")],
    "ssua": [("system", "a"), ("system", "b"), ("user", "u1"), ("assistant", "a1")],
    "empty": [],
    "uni": [
        ("system", "Système 🚀\nline2"),
        ("user", 'tapez «bonjour» "quoted" \\ back\ttab'),
        ("assistant", "click 1 2"),
        ("user", ""),
    ],
    "ctrl": [("user", "ctrl \x00\x1f\x7f   end\r\n")],
    "only_system": [("system", "rules")],
    "multi": [("system", "s"), ("user", "u1"), ("assistant", "a1"), ("user", "u2")],
}

TOOLS = {
    "none": [],
    "click": [
        ToolSpec(
            "click",
            "Click at a point",
            {"type": "object", "properties": {"x": {"type": "integer"}, "y": {"type": "integer"}}, "required": ["x", "y"]},
        )
    ],
    "two": [
        ToolSpec("click", "Click at a point", {"type": "object", "properties": {"x": {}, "y": {}}}),
        ToolSpec("type", "Type text"),
    ],
}


def sse_body(events: list[Any], done: bool = True) -> str:
    return "".join(f"data: {json.dumps(e)}\n\n" for e in events) + ("data: [DONE]\n\n" if done else "")


def ok_sse(events: list[Any], done: bool = True, ctype: str = "text/event-stream") -> dict:
    return {"status": 200, "headers": {"content-type": ctype}, "chunks": [sse_body(events, done)]}


def reply(status: int, body: Any, ctype: str = "application/json") -> dict:
    text = body if isinstance(body, str) else json.dumps(body)
    return {"status": status, "headers": {"content-type": ctype}, "chunks": [text]}


def cut(text: str, n: int) -> list[str]:
    """`text` as UTF-8 cut every n bytes; chunks that are not valid UTF-8 go as {"b64": ...}."""
    raw = text.encode()
    out: list[Any] = []
    for i in range(0, len(raw), n):
        piece = raw[i : i + n]
        try:
            out.append(piece.decode())
        except UnicodeDecodeError:
            out.append({"b64": base64.b64encode(piece).decode()})
    return out


ANTHROPIC_OK = [
    {"type": "message_start", "message": {"usage": {"input_tokens": 12}}},
    {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "click 1 "}},
    {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "2\n"}},
    {"type": "message_delta", "usage": {"output_tokens": 4}},
    {"type": "message_stop"},
]
GEMINI_OK = [
    {"candidates": [{"content": {"parts": [{"text": "thinking", "thought": True}, {"text": "press return\n"}]}}]},
    {"usageMetadata": {"promptTokenCount": 9, "candidatesTokenCount": 3}},
]
CHAT_OK = [
    {"choices": [{"delta": {"content": "wait 5"}}]},
    {"choices": [{"delta": {"content": "\n"}}], "usage": {"prompt_tokens": 7, "completion_tokens": 2}},
]
RESPONSES_OK = [
    {"type": "response.output_text.delta", "delta": "click 3 4"},
    {"type": "response.output_text.delta", "delta": "\n"},
    {"type": "response.completed", "response": {"usage": {"input_tokens": 21, "output_tokens": 5}}},
]


def vercel_tool_events(name="click", args='{"x": 120, "y": 340}'):
    half = len(args) // 2
    return [
        {"choices": [{"delta": {"role": "assistant", "content": "Clicking Apply."}}]},
        {
            "choices": [
                {
                    "delta": {
                        "tool_calls": [
                            {"index": 0, "id": "call_1", "type": "function",
                             "function": {"name": name, "arguments": args[:half]}}
                        ]
                    }
                }
            ]
        },
        {"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": args[half:]}}]},
                      "finish_reason": "tool_calls"}]},
        {"choices": [], "usage": {"prompt_tokens": 900, "completion_tokens": 12}},
    ]


# --------------------------------------------------------------------------- fake transport


class ChunkStream(httpx.AsyncByteStream):
    def __init__(self, chunks: list[bytes]):
        self.chunks = chunks

    async def __aiter__(self):
        for c in self.chunks:
            yield c


def chunk_bytes(c: Any) -> bytes:
    return base64.b64decode(c["b64"]) if isinstance(c, dict) else c.encode()


class Recorder:
    def __init__(self, responses: list[dict], secrets: dict[str, str]):
        self.responses = responses
        self.secrets = secrets
        self.requests: list[dict] = []

    def scrub(self, value: str) -> str:
        for name, secret in sorted(self.secrets.items(), key=lambda kv: -len(kv[1])):
            value = value.replace(secret, f"<KEY:{name}>")
        return value

    def handler(self, request: httpx.Request) -> httpx.Response:
        body: Any = None
        if request.content:
            try:
                body = json.loads(request.content)
            except ValueError:
                body = {"raw": request.content.decode("utf-8", "replace")}
        headers = {k.lower(): self.scrub(v) for k, v in request.headers.items()}
        self.requests.append({"method": request.method, "url": self.scrub(str(request.url)), "headers": headers,
                              "body": json.loads(self.scrub(json.dumps(body, ensure_ascii=False))),
                              # The bytes as httpx sent them (compact JSON, key order kept): the Swift port writes the same.
                              "body_text": self.scrub(request.content.decode("utf-8", "replace"))})
        i = min(len(self.requests) - 1, len(self.responses) - 1)
        spec = self.responses[i]
        if "raise" in spec:
            exc = getattr(httpx, spec["raise"])
            raise exc(spec.get("message", ""), request=request)
        return httpx.Response(spec["status"], headers=spec.get("headers", {}),
                              stream=ChunkStream([chunk_bytes(c) for c in spec.get("chunks", [])]))


REAL_CLIENT = httpx.AsyncClient


def install(rec: Recorder) -> None:
    def factory(*args, **kw):
        kw.pop("transport", None)
        return REAL_CLIENT(*args, transport=httpx.MockTransport(rec.handler), **kw)

    httpx.AsyncClient = factory  # _http.client() and openai_responses both build theirs through this
    _http._clients.clear()


# --------------------------------------------------------------------------- one scenario


def timing_of(p) -> dict | None:
    t = getattr(p, "timing", None)
    if t is None:
        return None
    return {
        "headers": t.headers_at is not None,
        "first_token": t.first_token_at is not None,
        "done": t.done_at is not None,
        "input_tokens": plain(t.input_tokens),
        "output_tokens": plain(t.output_tokens),
    }


def plain(v):
    """Token counts as JSON can hold them: a NaN or infinity the server sent is kept as its Python repr."""
    if isinstance(v, float) and v != v or v in (float("inf"), float("-inf")):
        return {"float": repr(v)}
    return v


def provider_info(p) -> dict:
    info = {"class": type(p).__name__, "name": p.name, "model": getattr(p, "model", None),
            "supports_images": p.supports_images, "supports_audio_in": p.supports_audio_in,
            "coordinate_space": getattr(p, "coordinate_space", None)}
    for attr in ("base_url", "vendor", "think_off", "reasoning_effort", "thinking"):
        if hasattr(p, attr):
            info[attr] = getattr(p, attr)
    key = getattr(p, "_key", getattr(p, "api_key", None))
    info["key"] = None if key is None else next((f"<KEY:{n}>" for n, v in KEYS.items() if v == key), key)
    return info


def run(sc: dict) -> dict:
    for name in ALL_KEY_ENVS + BASE_URL_ENVS + OTHER_ENVS:
        os.environ.pop(name, None)
    for name, value in sc.get("env", {}).items():
        os.environ[name] = KEYS.get(value[5:-1], value) if value.startswith("<KEY:") else value
    secrets = {n: v for n, v in KEYS.items() if os.environ.get(n) == v}
    cfg_kw = dict(sc.get("config", {}))
    base_urls = cfg_kw.pop("base_urls", None)
    keys = cfg_kw.pop("keys", None)
    cfg = Config(**cfg_kw)
    if base_urls:
        cfg.base_urls.update(base_urls)
    if keys:
        for vendor, env in keys.items():
            cfg.set_key_env(vendor, env)
    rec = Recorder(sc.get("responses", [ok_sse([])]), secrets)
    install(rec)
    out: dict[str, Any] = {}
    try:
        p = get_provider(sc["spec"], cfg)
    except Exception as exc:  # noqa: BLE001
        out["create_error"] = {"type": type(exc).__name__, "message": str(exc)}
        return out
    out["provider"] = provider_info(p)
    turns = []
    for turn in sc["turns"]:
        msgs = [Message(r, c) for r, c in MSGS[turn.get("messages", "su")]]
        images = [FRAMES[f] for f in turn.get("images", [])]
        tools = TOOLS[turn.get("tools", "none")]
        chunks: list[str] = []
        error = None

        async def go():
            async for c in p.stream(msgs, images=images, tools=tools, max_tokens=turn.get("max_tokens", 800)):
                chunks.append(str(c))

        try:
            asyncio.run(go())
        except BaseException as exc:  # noqa: BLE001
            error = {"type": type(exc).__name__, "message": rec.scrub(str(exc))}
        turns.append({"chunks": chunks, "error": error, "timing": timing_of(p)})
    out["turns"] = turns
    out["requests"] = rec.requests
    out["after"] = provider_info(p)
    return out


# --------------------------------------------------------------------------- the scenarios

SPECS = {
    "anthropic": ("anthropic:claude-haiku-5-5", {"ANTHROPIC_API_KEY": "<KEY:ANTHROPIC_API_KEY>"}, ANTHROPIC_OK),
    "claude": ("claude:claude-opus-5", {"CLAUDE_API_KEY": "<KEY:CLAUDE_API_KEY>"}, ANTHROPIC_OK),
    "gemini": ("gemini:gemini-3.1-flash-lite", {"GEMINI_API_KEY": "<KEY:GEMINI_API_KEY>"}, GEMINI_OK),
    "gemini25": ("gemini:gemini-2.5-flash", {"GOOGLE_API_KEY": "<KEY:GOOGLE_API_KEY>"}, GEMINI_OK),
    "gemini3pro": ("google:models/gemini-3-pro", {"GEMINI_API_KEY": "<KEY:GEMINI_API_KEY>"}, GEMINI_OK),
    "gemini4": ("gemini:gemini-4-neon", {"GEMINI_API_KEY": "<KEY:GEMINI_API_KEY>"}, GEMINI_OK),
    "openai": ("openai:gpt-6-luna", {"OPENAI_API_KEY": "<KEY:OPENAI_API_KEY>"}, RESPONSES_OK),
    "openai_responses": ("openai-responses:gpt-5.4-mini", {"OPENAI_API_KEY": "<KEY:OPENAI_API_KEY>"}, RESPONSES_OK),
    "compatible": ("openai-compatible:qwen2.5-vl", {"OPENAI_COMPATIBLE_API_KEY": "<KEY:OPENAI_COMPATIBLE_API_KEY>"},
                   CHAT_OK),
    "compatible_nokey": ("openai-compatible:qwen3-vl-8b", {}, CHAT_OK),
    "ollama": ("ollama:qwen3-vl:8b", {}, CHAT_OK),
    "lmstudio": ("lmstudio:gemma-3", {}, CHAT_OK),
    "vllm": ("vllm:Qwen/Qwen2.5-VL-7B", {}, CHAT_OK),
    "openrouter": ("openrouter:google/gemini-3.1-flash-lite", {"OPENROUTER_API_KEY": "<KEY:OPENROUTER_API_KEY>"},
                   CHAT_OK),
    "deepseek": ("deepseek:deepseek-flash", {"DEEPSEEK_API_KEY": "<KEY:DEEPSEEK_API_KEY>"}, CHAT_OK),
    "vercel": ("vercel:google/gemini-3.1-flash-lite", {"AI_GATEWAY_API_KEY": "<KEY:AI_GATEWAY_API_KEY>"}, CHAT_OK),
}


def scenarios() -> list[dict]:
    out: list[dict] = []

    def add(id_: str, spec: str, env: dict, turns: list[dict], responses: list[dict] | None = None, **extra):
        out.append({"id": id_, "spec": spec, "env": env, "turns": turns,
                    "responses": responses if responses is not None else [ok_sse([])], **extra})

    # Request shapes: every adapter, every conversation, 0/1/2 frames, tool lists.
    for name, (spec, env, events) in SPECS.items():
        for m in MSGS:
            for imgs in ([], ["f1"], ["f1", "f2"]):
                for tools in ("none", "click") if name in ("vercel", "openai", "openai_responses") else ("none",):
                    add(f"shape/{name}/{m}/{len(imgs)}/{tools}", spec, env,
                        [{"messages": m, "images": imgs, "tools": tools, "max_tokens": 50}], [ok_sse(events)])
        add(f"shape/{name}/big", spec, env, [{"messages": "su", "images": ["big"], "tools": "two",
                                               "max_tokens": 1}], [ok_sse(events)])

    # Config that shapes requests: reasoning_effort, ollama think, base URLs, key env names.
    for spec in ("openai-compatible:m", "lmstudio:m", "vllm:m", "ollama:qwen3-vl:8b", "ollama:gemma4:4b",
                 "openrouter:qwen/qwen3-vl-8b", "deepseek:deepseek-flash", "vercel:openai/gpt-5"):
        env = {n: f"<KEY:{n}>" for n in ("OPENROUTER_API_KEY", "DEEPSEEK_API_KEY", "AI_GATEWAY_API_KEY")}
        for cfg in ({}, {"reasoning_effort": " none "}, {"reasoning_effort": "high"},
                    {"reasoning_effort": "low", "ollama": {"think": True}},
                    {"ollama": {"think": ["qwen3-vl:8b"]}}):
            add(f"config/{spec}/{json.dumps(cfg, sort_keys=True)}", spec, env,
                [{"messages": "u", "max_tokens": 10}], [ok_sse(CHAT_OK)], config=cfg)
    add("config/compatible-at-ollama-port", "openai-compatible:llava", {},
        [{"messages": "u"}], [ok_sse(CHAT_OK)], config={"base_urls": {"openai-compatible": "http://127.0.0.1:11434/v1"}})
    add("config/compatible-env-base-url", "openai-compatible:llava", {"STARLING_OPENAI_COMPATIBLE_BASE_URL":
                                                                      "https://cloud.example.com/v1/"},
        [{"messages": "u", "images": ["f1"]}], [ok_sse(CHAT_OK)])
    # Murmur Cloud's shape: an OpenAI-compatible endpoint with a bearer token from its own env name.
    add("config/murmur-cloud-bearer", "openai-compatible:murmur-1",
        {"MURMUR_CLOUD_TOKEN": "<KEY:MURMUR_CLOUD_TOKEN>"},
        [{"messages": "su", "images": ["f1"]}], [ok_sse(CHAT_OK)],
        config={"base_urls": {"openai-compatible": "https://cloud.murmur.example/api/v1"},
                "keys": {"openai-compatible": "MURMUR_CLOUD_TOKEN"}})
    add("config/anthropic-base-url", "anthropic:m", {"ANTHROPIC_API_KEY": "<KEY:ANTHROPIC_API_KEY>",
                                                    "STARLING_ANTHROPIC_BASE_URL": "https://proxy.example/anthropic/v1/"},
        [{"messages": "u"}], [ok_sse(ANTHROPIC_OK)])
    add("config/gemini-base-url", "gemini:gemini-3.1-flash-lite",
        {"GEMINI_API_KEY": "<KEY:GEMINI_API_KEY>", "STARLING_GEMINI_BASE_URL": "http://localhost:9999/v1beta"},
        [{"messages": "u"}], [ok_sse(GEMINI_OK)])
    add("config/openai-base-url", "openai:gpt-6-luna",
        {"OPENAI_API_KEY": "<KEY:OPENAI_API_KEY>", "STARLING_OPENAI_BASE_URL": "https://gateway.example/openai/v1/"},
        [{"messages": "u"}], [ok_sse(RESPONSES_OK)])
    add("config/openai-empty-base-url", "openai:gpt-6-luna", {"OPENAI_API_KEY": "<KEY:OPENAI_API_KEY>"},
        [{"messages": "u"}], [ok_sse(RESPONSES_OK)], config={"base_urls": {"openai": ""}})
    add("config/vercel-empty-base-url", "vercel:a/b", {"AI_GATEWAY_API_KEY": "<KEY:AI_GATEWAY_API_KEY>"},
        [{"messages": "u"}], [ok_sse(CHAT_OK)], config={"base_urls": {"vercel": ""}})
    add("config/compatible-empty-base-url", "openai-compatible:m", {},
        [{"messages": "u"}], [ok_sse(CHAT_OK)], config={"base_urls": {"openai-compatible": ""}})
    for bad in ("http://192.168.1.10:11434/v1", "https://user:pw@example.com/v1", "ftp://example.com",
                "https://example.com:notaport"):
        add(f"config/bad-base-url/{bad}", "openai-compatible:m", {}, [{"messages": "u"}],
            config={"base_urls": {"openai-compatible": bad}})
    add("config/cleartext-allowed", "openai-compatible:m", {"STARLING_ALLOW_CLEARTEXT_BASE_URL": "1"},
        [{"messages": "u"}], [ok_sse(CHAT_OK)], config={"base_urls": {"openai-compatible": "http://192.168.1.10:8000/v1"}})

    # Registry errors.
    for spec in ("nope:x", "anthropic", "anthropic:", "vercel:", "gemini: ", " OpenRouter : a/b:free ", ":", ""):
        add(f"registry/{spec}", spec, {"ANTHROPIC_API_KEY": "<KEY:ANTHROPIC_API_KEY>",
                                       "OPENROUTER_API_KEY": "<KEY:OPENROUTER_API_KEY>"},
            [{"messages": "u"}], [ok_sse(CHAT_OK)])

    # Missing keys: no request is made.
    for spec in ("anthropic:x", "gemini:gemini-3.1-flash-lite", "openai:gpt-6-luna", "openrouter:a/b",
                 "deepseek:deepseek-flash", "vercel:openai/gpt-6-luna"):
        add(f"nokey/{spec}", spec, {}, [{"messages": "su", "images": ["f1"]}], [ok_sse(CHAT_OK)])

    # --- Anthropic streams (test_providers.py)
    an = {"ANTHROPIC_API_KEY": "<KEY:ANTHROPIC_API_KEY>"}
    a_spec = "anthropic:test-model"
    for i, events in enumerate([
        ANTHROPIC_OK,
        ANTHROPIC_OK[:2],  # no message_stop
        [{"type": "content_block_delta", "delta": None}, {"type": "message_stop"}],
        [{"type": "content_block_delta", "delta": {"type": "text_delta", "text": ["not text"]}}, {"type": "message_stop"}],
        [{"type": "content_block_delta", "delta": {"type": "text_delta"}}, {"type": "message_stop"}],
        [{"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "hm"}},
         {"type": "content_block_delta", "delta": {"type": "text_delta", "text": ""}},
         {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "done \"x\"\n"}},
         {"type": "message_stop"}],
        [{"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}],
        [{"type": "error"}],
        [{"type": "error", "error": "plain"}],
        [{"type": "message_start", "message": {}}, {"type": "message_delta"}, {"type": "message_stop"}],
        [{"type": "message_start", "message": {"usage": {"input_tokens": 5, "output_tokens": 1}}},
         {"type": "ping"}, {"type": "content_block_start", "index": 0},
         {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "a"}},
         {"type": "message_delta", "usage": {"output_tokens": 9}}, {"type": "message_stop"},
         {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "after stop"}}],
        [],
        ["not a dict", 3, None, {"type": "message_stop"}],
    ]):
        add(f"anthropic/stream/{i}", a_spec, an, [{"messages": "su"}], [ok_sse(events)])
    # Every chunking of a reply with multibyte text and CRLF endings.
    body = sse_body([{"type": "content_block_delta", "delta": {"type": "text_delta", "text": "tapez «é» 🚀\n"}},
                     {"type": "message_stop"}]).replace("\n", "\r\n")
    for n in (1, 2, 3, 5, 7, 64):
        add(f"anthropic/chunked/{n}", a_spec, an, [{"messages": "u"}],
            [{"status": 200, "headers": {"content-type": "text/event-stream"}, "chunks": cut(body, n)}])

    # --- HTTP errors through sse_json (every adapter but openai_responses)
    error_bodies = [
        (404, {"error": {"message": "model gone", "code": 404}, "user_id": "user_secret"}),
        (401, {"error": {"message": f"invalid key {KEYS['AI_GATEWAY_API_KEY']} (Authorization: Bearer "
                                    f"{KEYS['AI_GATEWAY_API_KEY']})", "type": "auth"}}),
        (429, {"error": {"message": "Rate limit reached", "code": "rate_limit_exceeded"}}),
        (400, [{"error": {"code": 400, "message": "API key not valid. Please pass a valid API key.",
                          "status": "INVALID_ARGUMENT"}}]),
        (500, {"error": {"code": 500}}),
        (502, {"detail": "Not Found"}),
        (503, "upstream connect error"),
        (503, ""),
        (418, {"error": "nope"}),
        (400, {"error": {"type": "invalid_request_error"}}),
        (400, {"error": {"status": "FAILED_PRECONDITION"}}),
        (422, {"error": {"message": "x" * 600}}),
        (400, {"error": {"message": "bad", "code": True}}),
        (400, {"error": {"message": "bad", "code": 1.5}}),
        (400, {"error": {"message": ["a", "b"]}}),
        (400, {"error": {"message": None, "type": None, "status": None, "code": "c1"}}),
        (400, {"error": []}),
        (400, [1, 2]),
        (400, 3),
        (400, None),
        (400, "NaN"),
        (403, "<html><body>Forbidden ?key=AIza" + "S" * 35 + "</body></html>"),
    ]
    sse_specs = {
        "anthropic": ("anthropic:m", an),
        "gemini": ("gemini:gemini-3-pro", {"GEMINI_API_KEY": "<KEY:GEMINI_API_KEY>"}),
        "openrouter": ("openrouter:x/y", {"OPENROUTER_API_KEY": "<KEY:OPENROUTER_API_KEY>"}),
        "vercel": ("vercel:a/b", {"AI_GATEWAY_API_KEY": "<KEY:AI_GATEWAY_API_KEY>"}),
        "compatible": ("openai-compatible:m", {}),
    }
    for name, (spec, env) in sse_specs.items():
        for i, (status, body) in enumerate(error_bodies):
            ctype = "application/json" if not isinstance(body, str) or body == "NaN" else "text/html"
            add(f"httperror/{name}/{i}", spec, env, [{"messages": "u"}], [reply(status, body, ctype)])
    add("httperror/bad-utf8", "openrouter:x/y", {"OPENROUTER_API_KEY": "<KEY:OPENROUTER_API_KEY>"},
        [{"messages": "u"}], [{"status": 500, "headers": {}, "chunks": [{"b64": base64.b64encode(
            b'{"error": {"message": "caf\xe9 \xff\xfe broken"}}').decode()}]}])

    # Transport failures pass through as httpx raised them.
    for exc in ("ConnectError", "ReadTimeout", "RemoteProtocolError"):
        for name, (spec, env) in [("anthropic", sse_specs["anthropic"]), ("compatible", sse_specs["compatible"]),
                                  ("openai", ("openai:gpt-6-luna", {"OPENAI_API_KEY": "<KEY:OPENAI_API_KEY>"}))]:
            add(f"transport/{name}/{exc}", spec, env, [{"messages": "u"}],
                [{"raise": exc, "message": "All connection attempts failed"}])

    # --- Gemini streams and the thinking retry (test_providers.py)
    g = {"GEMINI_API_KEY": "<KEY:GEMINI_API_KEY>"}

    def gemini_reply(*chunks):
        return ok_sse([{"candidates": [{"content": {"parts": [{"text": t} for t in chunks]}}]}])

    def gerr(msg="Request contains an invalid argument."):
        return reply(400, {"error": {"message": msg}})

    for i, events in enumerate([
        GEMINI_OK,
        [{"error": {"status": "RESOURCE_EXHAUSTED", "message": "Quota exceeded for key " + KEYS["GEMINI_API_KEY"]}}],
        [{"error": "flat"}],
        [{"error": {"message": "only message"}}],
        [{"error": {"status": "X", "message": "m" * 300}}],
        [{"candidates": [{"content": {"parts": [{"text": ""}, {"inlineData": {}}, {"text": "a"}]}},
                         {"content": {"parts": [{"text": "b"}]}}]},
         {"candidates": [{}]}, {"candidates": []}, {}],
        [{"usageMetadata": {"promptTokenCount": 1}}, {"usageMetadata": {}},
         {"candidates": [{"content": {"parts": [{"text": "x", "thought": False}]}}]}],
        [{"candidates": [{"content": {"parts": [{"text": "think", "thought": "yes"}, {"text": "go\n"}]}}]}],
    ]):
        add(f"gemini/stream/{i}", "gemini:gemini-3-pro", g, [{"messages": "su", "images": ["f1"]}], [ok_sse(events)])
    for model in ("gemini-3.5-flash-lite", "gemini-4-neon", "gemini-2.5-flash", "gemini-3-pro"):
        # 400 with thinking on: dropped and retried once; the next turn keeps it off only if the retry spoke.
        add(f"gemini/retry/{model}", f"gemini:{model}", g, [{"messages": "su", "images": ["f1"]}, {"messages": "u"}],
            [gerr(), gemini_reply("wait 1\n"), gemini_reply("ready")])
        add(f"gemini/retry-blank/{model}", f"gemini:{model}", g, [{"messages": "su", "images": ["f1"]}, {"messages": "su", "images": ["f1"]}],
            [{"status": 400, "headers": {}, "chunks": []}, gemini_reply(" ", "\t\n"), gemini_reply("ready")])
        add(f"gemini/retry-fails/{model}", f"gemini:{model}", g, [{"messages": "su", "images": ["f1"]}, {"messages": "su", "images": ["f1"]}],
            [gerr(), gerr("Invalid request"), gemini_reply("ready")])
        add(f"gemini/retry-blank-then-text/{model}", f"gemini:{model}", g, [{"messages": "u"}, {"messages": "u"}],
            [gerr(), gemini_reply(" ", "ready"), gemini_reply("again")])
    for status in (200, 429, 502):
        message = "HTTP 400 from an earlier request"
        first = ok_sse([{"error": {"status": message}}]) if status == 200 else reply(status, {"error": {"message": message}})
        add(f"gemini/no-retry-on-400-text/{status}", "gemini:gemini-4-neon", g,
            [{"messages": "su", "images": ["f1"]}, {"messages": "su", "images": ["f1"]}], [first, gemini_reply("ready")])
    add("gemini/output-then-400", "gemini:gemini-3.5-flash-lite", g, [{"messages": "u"}],
        [{"status": 200, "headers": {"content-type": "text/event-stream"},
          "chunks": [sse_body([{"candidates": [{"content": {"parts": [{"text": "a"}]}}]},
                               {"error": {"status": "HTTP 400 from x"}}], done=False)]}])

    # --- Chat Completions streams (compatible, openrouter, deepseek, vercel)
    sse_cases = {
        # test_provider_sse.py
        "multiline": ("event: message\r\n" 'data: {"choices": [\r\n' ": keepalive\r\n"
                      'data: {"delta": {"content": "hello"}}\r\n' "data:]}\r\n\r\n" "data: [DONE]\r\n\r\n"
                      'data: {"choices": [{"delta": {"content": "ignored"}}]}\r\n\r\n'),
        "incomplete-then-eof": 'data: {"choices":\n\ndata: {"choices":\ndata: [{"delta": {"content": "last"}}]}',
        "no-separators": ('data: {"choices": [{"delta": {"content": "one"}}]}\n'
                          'data: {"choices": [{"delta": {"content": "two"}}]}\n' "data: [DONE]\n"),
        "bad-line": 'data: not-json\ndata: {"choices": [{"delta": {"content": "ok"}}]}\n\n',
        # more
        "cr-only": 'data: {"choices": [{"delta": {"content": "a"}}]}\r\rdata: {"choices": [{"delta": {"content": "b"}}]}\r',
        "unicode-breaks": ('data: {"choices": [{"delta": {"content": "x\\u2028y"}}]}  '
                           'data: {"choices": [{"delta": {"content": "z"}}]}\x0c\x1c\x85'),
        "data-no-space": 'data:{"choices":[{"delta":{"content":"tight"}}]}\n\n',
        "data-padded": 'data:    {"choices":[{"delta":{"content":"pad"}}]}   \t\n\n',
        "uppercase-field": 'DATA: {"choices":[{"delta":{"content":"no"}}]}\n\ndata: {"choices":[{"delta":{"content":"yes"}}]}\n\n',
        "done-padded": 'data:  [DONE]  \n\ndata: {"choices":[{"delta":{"content":"after"}}]}\n\n',
        "empty-data": 'data:\n\ndata:   \n\ndata: {"choices":[{"delta":{"content":"x"}}]}\n\n',
        "split-object": 'data: {"choices":\ndata: [{"delta":\ndata: {"content": "joined"}}]}\n\n',
        "split-string": 'data: {"choices": [{"delta": {"content": "un\ndata: terminated"}}]}\n\n',
        "split-number": 'data: {"choices": [{"delta": {"content": "n"}}], "usage": {"prompt_tokens": 1\ndata: 2}}\n\n',
        "split-literal": 'data: {"choices": [{"delta": {"content": "t", "x": tr\ndata: ue}}]}\n\n',
        "non-dict-events": 'data: [1, 2]\n\ndata: "str"\n\ndata: 5\n\ndata: null\n\ndata: {"choices": null}\n\n',
        "nan": 'data: {"choices": [{"delta": {"content": "nan"}}], "usage": {"prompt_tokens": NaN, "completion_tokens": Infinity}}\n\n',
        "dup-keys": 'data: {"choices": [{"delta": {"content": "first", "content": "second"}}]}\n\n',
        "comments-only": ": ping\n\n: ping\n\n",
        "event-id-retry": 'id: 1\nevent: x\nretry: 10\ndata: {"choices":[{"delta":{"content":"ok"}}]}\n\n',
        "trailing-garbage": 'data: {"choices":[{"delta":{"content":"a"}}]} trailing\n\ndata: {"choices":[{"delta":{"content":"b"}}]}\n\n',
        "whitespace-json": 'data: \t{ "choices" : [ { "delta" : { "content" : "sp" } } ] }\n\n',
        "deep-pending": 'data: {"a": [\ndata: not json\ndata: 1]}\n\ndata: {"choices":[{"delta":{"content":"after"}}]}\n\n',
        "error-dict": 'data: {"error": {"message": "boom ' + KEYS["OPENROUTER_API_KEY"] + '"}}\n\n',
        "error-str": 'data: {"error": "flat error"}\n\n',
        "error-null": 'data: {"error": null}\n\n',
        "error-nomsg": 'data: {"error": {"code": 1}}\n\n',
        "reasoning": sse_body([{"choices": [{"delta": {"role": "assistant", "content": None, "reasoning_content": "hidden"}}]},
                               {"choices": [{"delta": {"content": "click 1 2\n"}}]},
                               {"choices": [], "usage": {"prompt_tokens": 7, "completion_tokens": 2}}]),
        "usage-null": sse_body([{"choices": [{"delta": {"content": "a"}}], "usage": None},
                                {"choices": [{"delta": {}}, {"delta": None}, {}], "usage": {}}]),
        "multi-choice": sse_body([{"choices": [{"delta": {"content": "a"}}, {"delta": {"content": "b"}}]}]),
        "bom": "﻿data: {\"choices\":[{\"delta\":{\"content\":\"bom\"}}]}\n\n",
        "not-sse": '{"choices":[{"delta":{"content":"plain"}}]}',
        "html": "<html><body>login</body></html>",
        "empty": "",
    }
    chat_specs = {
        "compatible": ("openai-compatible:test", {}),
        "openrouter": ("openrouter:x/y", {"OPENROUTER_API_KEY": "<KEY:OPENROUTER_API_KEY>"}),
        "deepseek": ("deepseek:deepseek-flash", {"DEEPSEEK_API_KEY": "<KEY:DEEPSEEK_API_KEY>"}),
        "vercel": ("vercel:a/b", {"AI_GATEWAY_API_KEY": "<KEY:AI_GATEWAY_API_KEY>"}),
    }
    for name, (spec, env) in chat_specs.items():
        for case, body in sse_cases.items():
            add(f"chat/{name}/{case}", spec, env, [{"messages": "u"}],
                [{"status": 200, "headers": {"content-type": "text/event-stream"}, "chunks": [body]}])
    for case in ("multiline", "incomplete-then-eof", "split-object", "unicode-breaks", "cr-only", "split-string"):
        for n in (1, 2, 3, 4, 13):
            add(f"chat/chunked/{case}/{n}", "openai-compatible:test", {}, [{"messages": "u"}],
                [{"status": 200, "headers": {"content-type": "text/event-stream"}, "chunks": cut(sse_cases[case], n)}])
    mb = sse_body([{"choices": [{"delta": {"content": "«é» 🚀 中文"}}]}])
    for n in (1, 2, 3, 5):
        add(f"chat/chunked/multibyte/{n}", "openai-compatible:test", {}, [{"messages": "u"}],
            [{"status": 200, "headers": {}, "chunks": cut(mb, n)}])
    add("chat/invalid-utf8", "openai-compatible:test", {}, [{"messages": "u"}],
        [{"status": 200, "headers": {}, "chunks": [{"b64": base64.b64encode(
            b'data: {"choices": [{"delta": {"content": "a\xff\xfeb"}}]}\n\ndata: {"choices": [{"delta": {"content": "\xe2\x82"}}]}\n\n'
        ).decode()}]}])
    add("chat/invalid-utf8-in-json", "openai-compatible:test", {}, [{"messages": "u"}],
        [{"status": 200, "headers": {}, "chunks": [{"b64": base64.b64encode(
            b'data: {"choices": [{"delta": {"content": "ok\xc3"}}]}\n\ndata: {"choices": [{"delta": {"content": "\xa9"}}]}\n\n'
        ).decode()}]}])
    add("chat/split-utf8-tail", "openai-compatible:test", {}, [{"messages": "u"}],
        [{"status": 200, "headers": {}, "chunks": [{"b64": base64.b64encode(
            b'data: {"choices": [{"delta": {"content": "end"}}]}\n\ndata: x\xe2\x82').decode()}]}])

    # --- Vercel tool calls (test_providers_plus.py)
    vk = {"AI_GATEWAY_API_KEY": "<KEY:AI_GATEWAY_API_KEY>"}
    v_spec = "vercel:google/gemini-3.1-flash-lite"
    add("vercel/tool-call", v_spec, vk, [{"messages": "u", "images": ["f2"], "tools": "click"}],
        [ok_sse(vercel_tool_events())])
    add("vercel/tool-call-no-tools", v_spec, vk, [{"messages": "u"}], [ok_sse(vercel_tool_events())])
    add("vercel/tool-call-line", v_spec, vk, [{"messages": "u", "tools": "two"}],
        [ok_sse(vercel_tool_events("act", '{"line": "press cmd+t"}'))])
    add("vercel/tool-call-type", v_spec, vk, [{"messages": "u", "tools": "two"}],
        [ok_sse(vercel_tool_events("type", '{"text": "hi \\"you\\"\\n"}'))])
    add("vercel/tool-calls-many", v_spec, vk, [{"messages": "u", "tools": "click"}], [ok_sse([
        {"choices": [{"delta": {"tool_calls": [
            {"index": 2, "function": {"name": "done", "arguments": '{"summary": "ok"}'}},
            {"index": 0, "function": {"name": " click ", "arguments": '{"y": 2.0, "x": 1}'}},
        ]}}]},
        {"choices": [{"delta": {"tool_calls": [{"function": {"name": "scroll", "arguments": '{"dy": -3}'}}]}}]},
        {"choices": [{"delta": {"tool_calls": [{"index": 5, "function": {"arguments": '{"x": 1}'}}]}}]},
        {"choices": [{"delta": {"tool_calls": [{"index": 1, "function": {"name": "wait"}}]}}]},
        {"choices": [{"delta": {"content": "text\n", "tool_calls": [
            {"index": 3, "function": {"name": "flag", "arguments": '{"on": true, "off": false, "n": null, "f": 1.25}'}}]}}]},
    ])])
    add("vercel/error-dict", v_spec, vk, [{"messages": "u"}],
        [ok_sse([{"error": {"message": f"invalid key {KEYS['AI_GATEWAY_API_KEY']}", "type": "auth"}}])])
    add("vercel/error-str", v_spec, vk, [{"messages": "u"}], [ok_sse([{"error": "x"}])])

    # --- OpenAI Responses (test_openai_adapters.py, test_model_errors.py)
    ok = {"OPENAI_API_KEY": "<KEY:OPENAI_API_KEY>"}
    o_spec = "openai:gpt-test"
    fake_key = KEYS["OPENAI_API_KEY"]
    for i, (status, body) in enumerate([
        (401, {"error": {"message": f"Incorrect API key provided: {fake_key}", "code": "invalid_api_key"}}),
        (429, {"error": {"message": "Rate limit reached for requests", "code": "rate_limit_exceeded"}}),
        (404, {"error": {"message": "The model `gpt-test` does not exist", "code": "model_not_found"}}),
        (503, {"error": "service unavailable"}),
        (500, ""),
        (500, {"error": {"message": "y" * 400}}),
        (302, ""),
    ]):
        add(f"responses/http/{i}", o_spec, ok, [{"messages": "u", "images": ["f1"]}], [reply(status, body)])
    for i, (ctype, body) in enumerate([
        ("text/html", "<html>login</html>"),
        ("", ""),
        ("application/json; charset=utf-8", '{"ok": true}'),
        ("text/event-stream", "data: {not json\n\n"),
        ("text/event-stream", ": comment\nevent: x\n\n"),
        ("text/event-stream", "data: [DONE]\n\n"),
        ("text/event-stream", 'data:  [DONE] \n\ndata: {"type": "response.output_text.delta", "delta": "x"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.output_text.delta", "delta": "one"}\n\n'
                              'data: {"type": "response.failed"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.failed", "response": {"error": {"code": "server_error", '
                              '"message": "overloaded"}}}\n\n'),
        ("text/event-stream", 'data: {"type": "response.incomplete", "response": {"error": null, '
                              '"incomplete_details": {"reason": "max_output_tokens"}}}\n\n'),
        ("text/event-stream", 'data: {"type": "error", "error": {"message": "bad ' + fake_key + '", "code": "e1"}}\n\n'),
        ("text/event-stream", 'data: {"type": "error", "code": "x", "message": "top-level"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.refusal.done", "refusal": "no"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.created"}\n\ndata: {"type": "response.in_progress"}\n\n'),
        ("text/event-stream", 'data: [1]\n\ndata: {"type": "response.output_text.delta", "delta": "a"}\n\n'
                              'data: {"type": "response.completed", "response": {}}\n\n'),
        ("text/event-stream", 'data: {"type": "response.completed", "response": {"usage": null}}\n\n'),
        ("text/event-stream", 'data:{"type":"response.output_text.delta","delta":"tight"}\r\n\r\n'
                              'data: {"type": "response.completed", "response": {"usage": {"input_tokens": 1}}}\r\n'),
        ("text/event-stream", 'data: {"type": "response.output_text.delta", "delta": ""}\n\n'
                              'data: {"type": "response.output_text.delta", "delta": "b"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.output_text.delta"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.completed"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.failed", "response": "x"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.failed", "response": {"error": {}}}\n\n'),
        ("text/event-stream", 'data: NaN\n\ndata: {"type": "response.output_text.delta", "delta": "n"}\n\n'),
        ("text/event-stream", 'data: {"type": "response.output_text.delta", "delta": 5}\n\n'),
    ]):
        add(f"responses/stream/{i}", o_spec, ok, [{"messages": "u"}],
            [{"status": 200, "headers": {"content-type": ctype} if ctype else {}, "chunks": [body]}])
    body = ('data: {"type": "response.output_text.delta", "delta": "«é» 🚀"}\r\n\r\n'
            'data: {"type": "response.completed", "response": {"usage": {"input_tokens": 3, "output_tokens": 2}}}\r\n\r\n')
    for n in (1, 2, 3, 7):
        add(f"responses/chunked/{n}", o_spec, ok, [{"messages": "u"}],
            [{"status": 200, "headers": {"content-type": "text/event-stream"}, "chunks": cut(body, n)}])
    add("responses/api-key-from-env-only", "openai:gpt-6-luna", ok, [{"messages": "su", "images": ["f1"], "tools": "two"}],
        [ok_sse(RESPONSES_OK)], config={"keys": {"openai": "FFTEST_UNSET_OPENAI_KEY"}})
    return out


def main() -> None:
    cases = scenarios()
    results = []
    for sc in cases:
        results.append({**sc, "expect": run(sc)})
    httpx.AsyncClient = REAL_CLIENT
    doc = {
        "source": "starling/providers @ e369e3e (MIT)",
        "keys": KEYS,
        "frames": {k: {"jpeg_b64": base64.b64encode(f.jpeg).decode(), "width": f.width, "height": f.height,
                       "t": f.t, "seq": f.seq} for k, f in FRAMES.items()},
        "messages": {k: [list(m) for m in v] for k, v in MSGS.items()},
        "tools": {k: [{"name": t.name, "description": t.description, "parameters": t.parameters} for t in v]
                  for k, v in TOOLS.items()},
        "transport_headers": ["host", "accept", "accept-encoding", "connection", "content-length"],
        "scenarios": results,
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(doc, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"{len(results)} scenarios -> {OUT}")


if __name__ == "__main__":
    main()
