"""Records the helpers under Starling's model adapters (src/starling/providers/, Starling @ e369e3e, MIT), for the Rust
and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/providers_helpers.json:

- json: how Python's json.loads reads a text (the value's str() and type, json.dumps of it; or the error message and
  position), over the event shapes the adapters see and every prefix of them: the SSE reader keeps an incomplete first
  line only when the error is at the end of the text (`exc.pos == len(raw)`).
- lines: httpx's aiter_lines over bytes cut into chunks (incremental UTF-8 decoding with replacement, str.splitlines
  line ends, a trailing CR held for the next chunk).
- sse: _http.sse_json's events over bodies and chunkings (as str() of each event).
- safe_error_text, event_reason, origin and host (httpx.URL), default_thinking, tool_call_line, is_ollama.
- fake: unreliable() over seeds, texts, chunk sizes and restarts; the demo script for frame sizes; FakeProvider's
  chunks; create() with STARLING_FAKE_* settings.
- vendors: the registry table.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/providers_helpers.py
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import re
import tempfile
from pathlib import Path
from typing import Any

import httpx
from httpx._decoders import LineDecoder, TextDecoder

from starling.providers import VENDORS, _http
from starling.providers import fake as fake_mod
from starling.providers.gemini import default_thinking
from starling.providers.openai_compatible import is_ollama
from starling.providers.openai_responses import _event_reason
from starling.providers.vercel import tool_call_line
from starling.types import Frame, Message, ToolSpec

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/providers_helpers.json"


def b(chunks: list[bytes]) -> list[Any]:
    """Byte chunks as JSON: text when valid UTF-8, else {"b64": ...}."""
    out: list[Any] = []
    for c in chunks:
        try:
            out.append(c.decode())
        except UnicodeDecodeError:
            out.append({"b64": base64.b64encode(c).decode()})
    return out


def cut(raw: bytes, n: int) -> list[bytes]:
    return [raw[i : i + n] for i in range(0, len(raw), n)] or [b""]


def pytype(v: Any) -> str:
    return type(v).__name__


# ---------------------------------------------------------------------------- json

JSON_SAMPLES = [
    '{"choices": [{"delta": {"content": "hello"}}]}',
    '{"type":"message_start","message":{"usage":{"input_tokens":12}}}',
    '{"a": 1, "b": [true, false, null], "c": {"d": -0.5e3, "e": "x\\"y\\\\z\\n\\t\\u00e9\\ud83d\\ude80"}}',
    '{"usage": {"prompt_tokens": NaN, "completion_tokens": Infinity, "x": -Infinity}}',
    '{"dup": 1, "dup": 2, "other": 3}',
    "[1, 2.0, 3e2, -0, 0.1, 1e16, 1.5e-7, 123456789012345678901234567890, 1e400, -1e-400, 5e-324]",
    '"just a string"',
    "  \t\r\n 42  \n",
    "true", "false", "null", "NaN", "-Infinity",
    "[]", "{}", '[{}]', '{"": ""}',
    '{"a": "\\ud800"}',
    '{"a": "tab\there"}',
    '{"a": "line\nbreak"}',
    '{"a" : 1 , "b" :2}',
    '{"a": 1,}',
    "[1, 2,]",
    "[01]",
    "[1.]",
    "[.5]",
    "[+1]",
    "[1e]",
    "[-]",
    "[tru]",
    "[nul]",
    "[Infinit]",
    '{"a": 1} trailing',
    '{"a": 1}{"b": 2}',
    "{'a': 1}",
    '{"a": "\\x41"}',
    '{"a": "\\u12"}',
    '{"a": "\\u12G4"}',
    '{"a": "unterminated',
    '{"a": "x\\',
    '{"a"',
    '{"a" ',
    '{"a":',
    '{"a": [',
    '{"a": {',
    "{",
    "[",
    "",
    "   ",
    "﻿{}",
    '{"a": 1 2}',
    '{"a" 1}',
    '{1: 2}',
    "[1 2]",
    '["a" "b"]',
    '{"a": [1, 2], }',
    '{"k": "€ 中文 🚀"}',
    '{"k": "\x7f"}',
    "-",
    "-1.5E+10",
    "2E-2",
    "1.0",
    "100",
    "-0.0",
    "1e-7",
    "1e+16",
    "12345678901234567",
    "0.000123",
    "1.7976931348623157e308",
    "[1e22, 1e21, 1e-5, 1e-4, 9007199254740993]",
    '{"error": {"message": ["a", "b\'c", "d\\"e", "f\'g\\"h"], "n": [1.5, -2, true, null]}}',
    '{"s": "back\\\\slash \\u0000 \\u001f \\u007f \\u0085 \\u00a0 \\u2028 \\ud83d\\ude80 \\udc00"}',
]


def json_case(text: str) -> dict:
    try:
        v = json.loads(text)
    except json.JSONDecodeError as exc:
        return {"text": text, "error": exc.msg, "pos": exc.pos, "str": str(exc)}
    try:
        dumped = json.dumps(v, ensure_ascii=False, separators=(",", ":"))
    except ValueError:
        dumped = None
    return {"text": text, "str": str(v), "type": pytype(v), "dumps": dumped,
            "repr": repr(v)}


def json_cases() -> list[dict]:
    texts = list(JSON_SAMPLES)
    for s in JSON_SAMPLES[:6] + [
        '{"choices": [{"delta": {"content": "x"}}], "usage": {"prompt_tokens": 12, "completion_tokens": 3.5}}',
        '{"type": "response.output_text.delta", "delta": "é \\"q\\""}',
        '{"a": [true, false, null, -12.5e-3, "s"]}',
    ]:
        texts += [s[:i] for i in range(len(s))]
    seen: set[str] = set()
    return [json_case(t) for t in texts if not (t in seen or seen.add(t))]


# ---------------------------------------------------------------------------- lines and sse


def lines_of(chunks: list[bytes], encoding: str = "utf-8") -> list[str]:
    text = TextDecoder(encoding=encoding)
    dec = LineDecoder()
    out: list[str] = []
    for c in chunks:
        t = text.decode(c)
        if t:
            out += dec.decode(t)
    t = text.flush()
    if t:
        out += dec.decode(t)
    out += dec.flush()
    return out


LINE_BODIES = [
    b"a\nb\r\nc\rd\n\ne",
    b"data: x\r\n\r\ndata: y\r\n",
    b"\r\n\r\n",
    b"\r",
    b"\n",
    b"a\r",
    b"a\n\r",
    b"no newline",
    b"",
    "x y z\x0bw\x0cv\x1cu\x1dt\x1es\x85r ".encode(),
    "café \U0001f680 中\n".encode(),
    b"bad \xff\xfe bytes\ncut \xe2\x82",
    b"\xe2\x82\xac\n\xf0\x9f\x9a",
    b"\xc3\x28 \xa0\xa1 \xe2\x28\xa1 \xe2\x82\x28 \xf0\x28\x8c\xbc \xf0\x90\x28\xbc \xf8\xa1\xa1\xa1\xa1\n",
    b"\xed\xa0\x80 surrogate \xc0\xaf overlong \xf4\x90\x80\x80 too big\n",
    "﻿bom\n".encode(),
    b"tail\r\r\n\r",
]


def line_cases() -> list[dict]:
    out = []
    for body in LINE_BODIES:
        for n in (1, 2, 3, 4, 7, 1000):
            chunks = cut(body, n)
            out.append({"chunks": b(chunks), "lines": lines_of(chunks)})
    return out


SSE_BODIES = [
    b'data: {"a": 1}\n\ndata: {"b": [1, 2]}\n\ndata: [DONE]\n\ndata: {"c": 3}\n\n',
    b'event: message\r\ndata: {"choices": [\r\n: keepalive\r\ndata: {"delta": {"content": "hello"}}\r\ndata:]}\r\n\r\n',
    b'data: {"choices":\n\ndata: {"choices":\ndata: [{"delta": {"content": "last"}}]}',
    b'data: {"x": 1}\ndata: {"y": 2}\ndata: [DONE]\n',
    b'data: not-json\ndata: {"ok": 1}\n\n',
    b'data: {"a":\ndata: "unterminated\ndata: x"}\n\n',
    b'data: {"a": tr\ndata: ue}\n\n',
    b'data: {"a": 1\ndata: 2}\n\n',
    b'data: {"a": 1.\ndata: 5}\n\n',
    b'data: {"a": [\ndata: 1,\ndata: 2]}\n\n',
    b'data: [1, 2]\n\ndata: "s"\n\ndata: null\n\ndata: NaN\n\ndata: {"n": NaN}\n\n',
    b'data:  [DONE]\n\ndata: {"after": 1}\n\n',
    b"data:\n\ndata:  \n\n",
    b'data: {"a": 1} x\n\ndata: {"b": 2}\n\n',
    b'data: {"a": {"b": {\ndata: }}}\n\n',
    b'data: {"k": "\xe2\x82\xac \xf0\x9f\x9a\x80"}\n\n',
    b'data: {"k": "a\xffb"}\n\n',
    b'DATA: {"no": 1}\n\ndata:{"yes": 1}\n\n',
    b'data: {"a":\n\n\ndata: {"b": 1}\n\n',
    b'data: {"a": 1}\rdata: {"b": 2}\r\rdata: [DONE]\r',
    b'data: {"a": "\xe2\x80\xa8"}\xe2\x80\xa8data: {"b": 1}\xe2\x80\xa8',
    b": only comments\n\n",
    b"",
]


class ChunkStream(httpx.AsyncByteStream):
    def __init__(self, chunks):
        self.chunks = chunks

    async def __aiter__(self):
        for c in self.chunks:
            yield c


def sse_events(chunks: list[bytes]) -> dict:
    transport = httpx.MockTransport(lambda r: httpx.Response(200, stream=ChunkStream(chunks)))

    async def go():
        async with httpx.AsyncClient(transport=transport) as c:
            orig = _http.client
            _http.client = lambda base_url="": c
            try:
                return [str(e) async for e in _http.sse_json("http://127.0.0.1:1/x", headers={}, payload={})]
            finally:
                _http.client = orig

    return {"events": asyncio.run(go())}


def sse_cases() -> list[dict]:
    out = []
    for body in SSE_BODIES:
        for n in (1, 2, 3, 5, 8, 4096):
            chunks = cut(body, n)
            out.append({"chunks": b(chunks), **sse_events(chunks)})
    return out


# ---------------------------------------------------------------------------- errors and URLs

ERROR_BODIES = [
    b'{"error": {"message": "model gone", "code": 404}, "user_id": "user_secret"}',
    b'{"error": {"message": "Incorrect API key provided: sk-test-synthetic0123456789abcdef", "code": "invalid_api_key"}}',
    b'{"error": {"message": "Rate limit reached", "code": "rate_limit_exceeded"}}',
    b'[{"error": {"code": 400, "message": "API key not valid. Please pass a valid API key.", "status": "INVALID_ARGUMENT"}}]',
    b'[{"message": "list item without error key", "code": 7}]',
    b'[{"error": "flat in list"}]',
    b'[]', b'[[1]]', b'["x"]',
    b'{"error": {"code": 500}}',
    b'{"detail": "Not Found"}',
    b'{"object": "error", "message": "vllm says no", "type": "BadRequestError", "code": 400}',
    b"upstream connect error",
    b"",
    b'{"error": "nope"}',
    b'{"error": {"type": "invalid_request_error"}}',
    b'{"error": {"status": "FAILED_PRECONDITION"}}',
    b'{"error": {"message": "same 429 inside", "code": 429}}',
    b'{"error": {"message": "bad", "code": true}}',
    b'{"error": {"message": "bad", "code": false}}',
    b'{"error": {"message": "bad", "code": 1.5}}',
    b'{"error": {"message": "bad", "code": 0}}',
    b'{"error": {"message": "bad", "status": "x"}}',
    b'{"error": {"message": "", "type": "", "status": 0, "code": "zero"}}',
    b'{"error": {"message": ["a", "b"]}}',
    b'{"error": {"message": {"nested": "dict"}}}',
    b'{"error": {"message": 12.0}}',
    b'{"error": {"message": null, "type": null, "status": null, "code": "c1"}}',
    b'{"error": []}', b'{"error": null}', b'{"error": 0}', b'{"error": ""}', b'{"error": {}}',
    b"[1, 2]", b"3", b"null", b"true", b"NaN", b"-Infinity", b"1e400", b'"str body"', b"12345678901234567890",
    b'{"error": {"message": "x", "code": 12345678901234567890}}',
    b'<html><body>Forbidden ?key=AIza' + b"S" * 35 + b"</body></html>",
    b'{"error": {"message": "invalid key vck_test0000secret0000value0000 (Authorization: Bearer vck_test0000secret0000value0000)"}}',
    b'{"error": {"message": "' + b"x" * 600 + b'"}}',
    b'{"error": {"message": "caf\xe9 \xff\xfe broken"}}',
    b'{"error": {"message": "\xe2\x82\xac \xf0\x9f\x9a\x80 \xe4\xb8\xad"}}',
    "{\"error\": {\"message\": \"" + "é" * 500 + "\"}}".__str__(),
    b'{"error": {"message": "tab\\there \\u2028 nl\\n", "code": "c"}}',
    b'{"error": {"message": "dict repr", "code": {"a": 1}}}',
    b'{"message": "top-level message", "code": "tc"}',
    b'{"error": {"message": "has (c) code", "code": "c"}}',
    b'{"error": {"message": "\'quotes\' and \\"dq\\"", "type": "t"}}',
    b'{"error": [{"message": "inner list"}]}',
    b'{"error": [{"error": {"message": "inner error"}}]}',
]


def safe_cases() -> list[dict]:
    out = []
    for body in ERROR_BODIES:
        raw = body.encode() if isinstance(body, str) else body
        for limit in (400, 200, 10):
            out.append({"body": b([raw])[0], "limit": limit, "text": _http._safe_error_text(raw, limit)})
    return out


EVENTS = [
    {"type": "error", "error": {"message": "bad", "code": "e1"}},
    {"type": "error", "error": "flat"},
    {"type": "error", "code": "x", "message": "top-level"},
    {"type": "response.failed", "response": {"error": {"code": "server_error", "message": "overloaded"}}},
    {"type": "response.failed", "response": {"error": None, "incomplete_details": {"reason": "max_output_tokens"}}},
    {"type": "response.incomplete", "response": {"incomplete_details": {"reason": "content_filter"}}},
    {"type": "response.failed", "response": "x"},
    {"type": "response.failed", "response": {"error": {}}},
    {"type": "response.failed", "response": {"error": {}, "incomplete_details": {"reason": "r"}}},
    {"type": "response.failed", "response": {"error": {"message": "sk-test-synthetic0123456789abcdef leaked"}}},
    {"type": "response.failed"},
    {"type": "response.refusal.done", "refusal": "no"},
    {"type": "error", "error": {"type": "t", "status": 5}},
    {"type": "error", "error": {"message": "m", "code": 7}},
    {"type": "error", "error": {"message": "n" * 300}},
    {"type": "error", "error": {"code": 1.5}},
]


def event_cases() -> list[dict]:
    return [{"event": e, "reason": _event_reason(e)} for e in EVENTS]


URLS = [
    "http://localhost:8080/v1/chat?model=test", "http://127.0.0.2:8080/v1", "http://[::1]:8080/v1",
    "https://localhost.example.com/v1", "https://api.openai.com/v1/responses", "https://API.OpenAI.com:443/v1",
    "http://example.com:80/x", "https://example.com:8443/x?y#z", "http://[::ffff:127.0.0.1]:8080",
    "http://localhost.:8080", "https://generativelanguage.googleapis.com/v1beta/models/gemini-3:streamGenerateContent?alt=sse",
    "https://bücher.example/v1", "https://xn--bcher-kva.example/v1", "http://127.0.0.1:1/x", "https://h", "HTTPS://H.EXAMPLE/P",
]


def url_cases() -> list[dict]:
    out = []
    for u in URLS:
        try:
            out.append({"url": u, "origin": _http._origin(u), "host": httpx.URL(u).host})
        except Exception as exc:  # noqa: BLE001
            out.append({"url": u, "error": f"{type(exc).__name__}: {exc}"})
    return out


MODELS = [
    "gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-2.0-flash", "gemini-2.5-pro", "gemini-3-flash", "gemini-3.1-flash-lite",
    "gemini-3.5-flash-lite", "gemini-3.7-flash", "gemini-3.8-flash", "gemini-3.9-flash-lite", "gemini-3.10-flash", "gemini-3-pro",
    "gemini-3.5-pro", "gemini-4-hydrogen", "gemini-4-neon", "gemini-4-live", "gemini-4.1-flash-image", "gemini-4-tts",
    "gemini-embedding-4", "gemini-4-decision", "gemini-5", "gemini-12.3-pro", "models/gemini-3-flash", "flash", "pro",
    "", "gemini-", "gemini-x-flash", "my-gemini-4-proxy", "gemini-4live", "Gemini-4-flash", "gemini-3.flash",
    "gemini-2.5-flash-gemini-4", "gemini-٣-flash", "gemini-3.٨-flash", "gemini-99999999999999999999-flash",
    "gemini-3.5-flash-live", "gemini-1.5-flash", "gemini-1-pro",
]

CLICK = ToolSpec("click", "Click at a point",
                 {"type": "object", "properties": {"x": {"type": "integer"}, "y": {"type": "integer"}}, "required": ["x", "y"]})
TYPE = ToolSpec("type", "Type", {"type": "object", "properties": {"text": {"type": "string"}}})
NOPROPS = ToolSpec("scroll", "Scroll", {"type": "object"})
NULLPROPS = ToolSpec("wait", "Wait", {"type": "object", "properties": None})
TOOLSETS = {"none": [], "click": [CLICK], "all": [CLICK, TYPE, NOPROPS, NULLPROPS]}

TOOL_CALLS = [
    ("click", '{"y": 2, "x": 1}', "click"),
    ("type", '{"text": "hi \\"you\\""}', "none"),
    ("scroll", '{"x": 1.0, "y": 2, "dx": 0, "dy": -3}', "none"),
    ("act", '{"line": "press cmd+t"}', "none"),
    ("act", '{"command": "  click 1 2  "}', "none"),
    ("act", '{"line": "press cmd+t", "x": 1}', "none"),
    ("act", '{"line": 5}', "none"),
    ("done", "not json", "none"),
    ("done", "", "none"),
    ("done", "   ", "none"),
    ("done", "[1, 2]", "none"),
    ("done", "null", "none"),
    ("done", '"str"', "none"),
    ("  click  ", '{"x": 1, "y": 2}', "click"),
    ("click", '{"x": 1, "y": 2, "button": "right"}', "click"),
    ("click", '{"button": "right", "y": 2, "x": 1}', "click"),
    ("click", '{"x": null, "y": 2}', "click"),
    ("click", '{"x": true, "y": false}', "click"),
    ("click", '{"x": 1.5, "y": -0.0}', "click"),
    ("click", '{"x": 1e20, "y": 1e16, "z": 1e15, "w": 123456789.0}', "click"),
    ("click", '{"x": 12345678901234567890, "y": -7}', "click"),
    ("type", '{"text": "line1\\nline2\\ttab \\\\ back"}', "all"),
    ("type", '{"text": ["a", "b"], "obj": {"k": "v"}}', "all"),
    ("type", '{"text": "é 🚀 中"}', "all"),
    ("scroll", '{"dy": 3, "dx": 1}', "all"),
    ("wait", '{"ms": 500}', "all"),
    ("unknown", '{"b": 1, "a": 2}', "all"),
    ("done", '{"summary": "it\'s done"}', "none"),
    ("done", '{"summary": ""}', "none"),
    ("x", '{"n": NaN, "i": Infinity}', "none"),
    ("x", '{"f": 0.1, "g": 2.5e-8, "h": 100.0}', "none"),
    ("", "{}", "none"),
]


def tool_cases() -> list[dict]:
    return [{"name": n, "arguments": a, "tools": t, "line": tool_call_line(n, a, TOOLSETS[t])} for n, a, t in TOOL_CALLS]


OLLAMA = [
    ("ollama", "http://192.168.1.4:11434/v1"), ("openai-compatible", "http://127.0.0.1:11434/v1"),
    ("openai-compatible", "http://localhost:11434/v1"), ("openai-compatible", "http://127.0.0.1:8000/v1"),
    ("lmstudio", "http://localhost:1234/v1"), ("openai-compatible", "https://example.com:11434/v1"),
    ("openai-compatible", "http://[::1]:11434/v1"), ("vllm", "http://localhost:11434"), ("openai-compatible", ""),
    ("openai-compatible", "http://localhost:notaport/v1"), ("openai-compatible", "http://LOCALHOST.:11434/v1"),
    ("openai-compatible", "localhost:11434"), ("openai-compatible", "http://[::ffff:127.0.0.1]:11434"),
    ("Ollama", "http://example.com/v1"), ("openai-compatible", "http://localhost:011434/v1"),
    ("openai-compatible", "http://localhost:99999/v1"),
]


def ollama_cases() -> list[dict]:
    return [{"vendor": v, "base_url": u, "is_ollama": is_ollama(v, u)} for v, u in OLLAMA]


# ---------------------------------------------------------------------------- fake

TEXTS = [
    'open "Safari"\nwait 500\ndone "opened Safari (scripted)"\n',
    "click 10 20\nclick 30 40\ntype \"héllo 🚀 world\"\npress return\ndone \"ok\"\n",
    "ab",
    "",
    "x" * 50,
]


def unreliable_cases() -> list[dict]:
    out = []
    for text in TEXTS:
        for chunk in (1, 3, 4, 7):
            for seed in range(12):
                for restart in (None, 0, 2, 6, 100):
                    ds = fake_mod.unreliable(text, chunk, seed, restart)
                    out.append({"text": text, "chunk": chunk, "seed": seed, "restart_after": restart,
                                "deltas": [[str(d), d.offset, d.attempt] for d in ds]})
    return out


def demo_cases() -> list[dict]:
    out = [{"frame": None, "script": fake_mod._demo_script(None)}]
    for w, h in ((1280, 720), (640, 180), (641, 361), (640, 361), (641, 360), (1, 1), (0, 0), (288, 640), (2000, 2000)):
        out.append({"frame": [w, h], "script": fake_mod._demo_script(Frame(b"", w, h, 0))})
    return out


def fake_stream(p, images, messages) -> list:
    async def go():
        return [[str(c), getattr(c, "offset", None), getattr(c, "attempt", None)]
                async for c in p.stream(messages, images=images)]

    return asyncio.run(go())


def fake_cases() -> list[dict]:
    out = []
    frames = {"none": [], "normal": [Frame(b"", 1280, 720, 0)], "two": [Frame(b"", 1280, 720, 0), Frame(b"", 640, 180, 1)],
              "small": [Frame(b"", 100, 50, 0)]}
    for model in ("demo", "bench", ""):
        for script in (None, "click 640 360\ndone \"custom\"\n", ["one\n", "two\n", "three\n"], fake_mod.DEMO_SCRIPT, "é🚀x" * 5):
            for chunk in (1, 7, 100):
                for fr in frames:
                    for unreliable in (None, 3):
                        p = fake_mod.FakeProvider(model, script=script, chunk=chunk, unreliable_seed=unreliable,
                                                  restart_after=4 if unreliable else None)
                        turns = [fake_stream(p, frames[fr], [Message("user", "go")]) for _ in range(4)]
                        out.append({"model": model, "script": script, "chunk": chunk, "frames": fr,
                                    "unreliable_seed": unreliable, "restart_after": 4 if unreliable else None,
                                    "name": p.name, "turns": turns, "calls": [c["images"] for c in p.calls]})
    return out


def create_cases() -> list[dict]:
    out = []
    contents = [None, 'say "one"\n---\nsay "two"\n', "one\n---\ntwo", "\n\n", "   ", "a\n---\n---\nb\n", "x\r\n---\r\ny",
                "---\nonly", "first\n---\n", b"\xff\xfe not utf-8 \x80", "missing"]
    envs = [{}, {"STARLING_FAKE_CHUNK_MS": "25", "STARLING_FAKE_TTFT_MS": "1.5", "STARLING_FAKE_UNRELIABLE": " 7 "},
            {"STARLING_FAKE_UNRELIABLE": "x"}, {"STARLING_FAKE_UNRELIABLE": ""}, {"STARLING_FAKE_UNRELIABLE": "-1"},
            {"STARLING_FAKE_CHUNK_MS": ""}, {"STARLING_FAKE_CHUNK_MS": "abc"}, {"STARLING_FAKE_UNRELIABLE": "٣"},
            {"STARLING_FAKE_TTFT_MS": "1e3"}, {"STARLING_FAKE_CHUNK_MS": " 2 "}, {"STARLING_FAKE_CHUNK_MS": "inf"},
            {"STARLING_FAKE_CHUNK_MS": "nan"}]
    with tempfile.TemporaryDirectory() as tmp:
        for model in ("demo", "bench"):
            for content in contents:
                for env in envs:
                    for name in ("STARLING_FAKE_SCRIPT_FILE", "STARLING_FAKE_CHUNK_MS", "STARLING_FAKE_TTFT_MS",
                                 "STARLING_FAKE_UNRELIABLE"):
                        os.environ.pop(name, None)
                    path = Path(tmp) / "script.txt"
                    if path.exists():
                        path.unlink()
                    if content is not None:
                        if content != "missing":
                            path.write_bytes(content if isinstance(content, bytes) else content.encode())
                        os.environ["STARLING_FAKE_SCRIPT_FILE"] = str(path)
                    os.environ.update(env)
                    case: dict[str, Any] = {"model": model, "file": None if content is None else b([content])[0]
                                            if isinstance(content, bytes) else content, "env": env}
                    try:
                        p = fake_mod.create(model, None)
                        case.update({"scripts": p.scripts, "delay_s": p.delay_s, "first_token_s": p.first_token_s,
                                     "unreliable_seed": p.unreliable_seed, "chunk": p.chunk})
                    except Exception as exc:  # noqa: BLE001
                        msg = str(exc).replace(str(path), "<PATH>")
                        case["error"] = {"type": type(exc).__name__, "message": msg}
                    out.append(case)
    for name in ("STARLING_FAKE_SCRIPT_FILE", "STARLING_FAKE_CHUNK_MS", "STARLING_FAKE_TTFT_MS", "STARLING_FAKE_UNRELIABLE"):
        os.environ.pop(name, None)
    return out


def finite(v: Any) -> Any:
    """NaN and infinities as {"float": repr}, so the fixture stays plain JSON; a lone surrogate (Python keeps one from
    a "\\ud800" escape, Rust and Swift strings cannot hold it) as U+FFFD, as the ports read it."""
    if isinstance(v, float) and (v != v or v in (float("inf"), float("-inf"))):
        return {"float": repr(v)}
    if isinstance(v, str):
        return re.sub("[\ud800-\udfff]", "\ufffd", v)
    if isinstance(v, dict):
        return {k: finite(x) for k, x in v.items()}
    if isinstance(v, (list, tuple)):
        return [finite(x) for x in v]
    return v


def main() -> None:
    doc = {
        "source": "starling/providers @ e369e3e (MIT)",
        "vendors": VENDORS,
        "user_agent": _http.USER_AGENT,
        "default_timeout": {"connect": _http.DEFAULT_TIMEOUT.connect, "read": _http.DEFAULT_TIMEOUT.read,
                            "write": _http.DEFAULT_TIMEOUT.write, "pool": _http.DEFAULT_TIMEOUT.pool},
        "default_script": fake_mod.DEFAULT_SCRIPT,
        "demo_script": fake_mod.DEMO_SCRIPT,
        "json": json_cases(),
        "lines": line_cases(),
        "sse": sse_cases(),
        "safe_error_text": safe_cases(),
        "event_reason": event_cases(),
        "urls": url_cases(),
        "default_thinking": [{"model": m, "thinking": default_thinking(m)} for m in MODELS],
        "tool_call_line": tool_cases(),
        "toolsets": {k: [{"name": t.name, "description": t.description, "parameters": t.parameters} for t in v]
                     for k, v in TOOLSETS.items()},
        "is_ollama": ollama_cases(),
        "unreliable": unreliable_cases(),
        "demo": demo_cases(),
        "fake": fake_cases(),
        "fake_create": create_cases(),
    }
    OUT.write_text(json.dumps(finite(doc), ensure_ascii=False, indent=None, allow_nan=False) + "\n", encoding="utf-8")
    print({k: len(v) if isinstance(v, list) else 1 for k, v in doc.items()}, "->", OUT)


if __name__ == "__main__":
    main()
