"""Records what providers/openai_realtime.py does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/openai_realtime.json: for each case, the socket request
(url, headers, proxy), every text frame the provider sent (byte for byte), what it yielded, the error that ended the
stream (type and message), and whether the timing was marked done. The socket is a stand-in for websockets' connect
that answers with the case's scripted server frames.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/openai_realtime.py
"""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path

from starling.providers import openai_realtime
from starling.providers.base import Message
from starling.types import Frame, ToolSpec

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/openai_realtime.json"

FRAMES = [Frame(b"\xff\xd8jpeg-one", 64, 40, 0.0), Frame(bytes(range(40)), 32, 20, 0.0)]
TOOL = ToolSpec(
    "lookup",
    "Look a word up é",
    {"properties": {"word": {"type": "string"}}, "required": ["word"], "type": "object"},
)
TOOL2 = ToolSpec("noop", "Nothing")

DONE = {"type": "response.done", "response": {"status": "completed"}}


class FakeWs:
    def __init__(self, replies):
        self.replies = list(replies)
        self.sent = []

    async def send(self, text):
        self.sent.append(text)

    async def recv(self):
        if not self.replies:
            raise RuntimeError("script ran out")
        return self.replies.pop(0)


class FakeConnect:
    def __init__(self, replies, log):
        self.replies = replies
        self.log = log

    def __call__(self, url, **kw):
        self.log["url"] = url
        self.log["headers"] = [list(x) for x in kw["additional_headers"].items()]
        self.log["proxy"] = kw["proxy"]
        self.ws = FakeWs(self.replies)
        self.log["sent"] = self.ws.sent
        return self

    async def __aenter__(self):
        return self.ws

    async def __aexit__(self, *a):
        return False


async def agen(chunks):
    for c in chunks:
        yield c


def messages_of(rows):
    return [Message(r, c) for r, c in rows]


async def run(case):
    log = {"url": None, "headers": None, "proxy": None, "sent": []}
    replies = [r if isinstance(r, str) else json.dumps(r) for r in case["replies"]]
    openai_realtime.connect = FakeConnect(replies, log)
    os.environ.pop("OPENAI_API_KEY", None)
    if case.get("env_key"):
        os.environ["OPENAI_API_KEY"] = case["env_key"]
    p = openai_realtime.OpenAIRealtime(case.get("model", "gpt-realtime-2.1"), api_key=case.get("key"),
                                       base_url=case.get("base_url", "https://api.openai.com/v1"))
    tools = [TOOL, TOOL2][: case.get("tools", 0)]
    images = FRAMES[: case.get("images", 0)]
    audio = case.get("audio")
    kw = {}
    if audio is not None:
        kw["audio"] = agen([bytes(c) for c in audio])
    out, error = [], None
    try:
        async for t in p.stream(messages_of(case["messages"]), images=images, tools=tools,
                                max_tokens=case.get("max_tokens", 800), **kw):
            out.append(t if isinstance(t, str) else {"non_str": repr(t)})
    except Exception as e:  # noqa: BLE001
        error = {"type": type(e).__name__, "message": str(e)}
    os.environ.pop("OPENAI_API_KEY", None)
    return {
        "case": {k: v for k, v in case.items()},
        "name": p.name,
        "base_url": p.base_url,
        "url": log["url"],
        "headers": log["headers"],
        "proxy": log["proxy"],
        "sent": log["sent"],
        "yielded": out,
        "error": error,
        "headers_marked": p.timing.headers_at is not None,
        "token_marked": p.timing.first_token_at is not None,
        "done_marked": p.timing.done_at is not None,
    }


def cases():
    su = [["system", "SYSTEM"], ["user", "Task: open a tab"]]
    full = [["system", "A"], ["developer", "B ☃"], ["user", "u1"], ["assistant", "a1"], ["user", "u2 \"q\" \\"],
            ["tool", "t1"]]
    deltas = [{"type": "response.output_text.delta", "delta": "press cmd+t\n"},
              {"type": "response.output_text.delta", "delta": "done \"ok\"\n"}, DONE]
    out = []
    for msgs in (su, full, [["user", "only"]], []):
        for images in (0, 1, 2):
            for tools in (0, 1, 2):
                out.append({"messages": msgs, "images": images, "tools": tools, "key": "test-key-1",
                            "replies": deltas})
    for audio in (None, [], [[]], [[1, 2, 3, 4]], [[1, 2], [], list(range(256))]):
        out.append({"messages": su, "audio": audio, "key": "test-key-1", "replies": deltas})
    for base in ("https://api.openai.com/v1/", "http://127.0.0.1:8000/v1", "https://proxy.example/https://x/v1",
                 "https://gw.example/openai/"):
        out.append({"messages": su, "base_url": base, "key": "test-key-1", "replies": deltas})
    for model in ("gpt-realtime-2.1", "gpt realtime/x&y=z", "modél"):
        out.append({"messages": su, "model": model, "key": "test-key-1", "replies": deltas, "max_tokens": 64})
    out.append({"messages": su, "key": None, "env_key": "test-env-key-2", "replies": deltas})
    out.append({"messages": su, "key": None, "replies": deltas})
    out.append({"messages": su, "key": "", "env_key": "test-env-key-3", "replies": deltas})
    other = {"type": "session.updated", "session": {}}
    scripts = [
        [other, {"type": "response.output_text.delta", "delta": "x"}, {"type": "rate_limits.updated"}, DONE],
        [{"type": "error", "error": {"code": "invalid_api_key", "message": "bad"}}],
        [{"type": "error", "error": {"message": "no code"}}],
        [{"type": "error", "error": {"code": 42}}],
        [{"type": "error", "error": "flat"}],
        [{"type": "response.output_text.delta", "delta": "a"}, {"type": "response.done",
                                                                 "response": {"status": "failed"}}],
        [{"type": "response.done", "response": {"status": "incomplete"}}],
        [{"type": "response.done", "response": {"status": None}}],
        [{"type": "response.done", "response": {}}],
        [{"type": "response.done"}],
        [{"no_type": 1}],
        ["[1, 2]"],
        ["\"text\""],
        ["null"],
        ["{not json"],
        [""],
        [{"type": "response.output_text.delta"}],
        [{"type": "response.output_text.delta", "delta": ""}, DONE],
        [{"type": "response.output_text.delta", "delta": "café 😀"}, DONE],
    ]
    for s in scripts:
        out.append({"messages": su, "key": "test-key-1", "replies": s})
    return out


async def main():
    rows = [await run(c) for c in cases()]
    OUT.write_text(json.dumps({"cases": rows}, indent=1, ensure_ascii=False) + "\n")
    print(len(rows), "cases ->", OUT)


asyncio.run(main())
