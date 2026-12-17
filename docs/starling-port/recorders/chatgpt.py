"""Records what starling/providers/chatgpt.py (MIT) does, for its Rust port.

Writes shell/starling/clients/brain/agent/tests/fixtures/chatgpt.json:
- helpers: split_lines, build_input, the tool spec and preamble, _thread_params, login_status / available_features /
  mcp_server_names / launch_argv over fake CLI answers, disabled_mcp_servers;
- conversations: the provider against an in-memory Codex (tests/test_chatgpt_provider.py's MemoryTransport): what
  Codex says during the turn, and what the provider yielded (text, offset, attempt), every message it sent, the
  timing's token counts, and the ProviderError if the step failed.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/chatgpt.py
"""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
from types import SimpleNamespace

from starling.providers import chatgpt  # noqa: E402
from starling.providers.base import Delta, Message, ProviderError  # noqa: E402
from starling.types import Frame  # noqa: E402

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/chatgpt.json"
MSGS = [Message("system", "SYSTEM PROMPT"), Message("user", "Task: open a new Safari tab")]
FRAME = Frame(b"\xff\xd8jpeg", 64, 40, 0.0)


def run_of(answers):
    """A fake `_run`: answers by the argv's first words after the binary."""

    def run(argv):
        for prefix, a in answers:
            if argv[1:][: len(prefix)] == prefix or (prefix == ["mcp"] and "mcp" in argv):
                return None if a is None else SimpleNamespace(**a)
        return None

    return run


def helpers():
    out = {}
    out["split_lines"] = [
        [raw, chatgpt.split_lines(raw)]
        for raw in [
            {"lines": ["press cmd+t", " ", 3, "a\nb", "  wait 10  "]},
            {"lines": 'done "x"'},
            {"nope": 1},
            None,
            {"lines": ["wait 1"] * 100},
            {"lines": ["x" * 5000]},
            ["a\r\nb\rc"],
            "single",
            {"lines": None},
            {"lines": [["nested"]]},
        ]
    ]
    msgs_cases = [
        [["system", "SYSTEM PROMPT"], ["user", "Task: open a new Safari tab"]],
        [["system", "A"], ["system", ""], ["system", "B"], ["user", "u1"], ["assistant", "a1"], ["user", "u2"]],
        [["system", "S"]],
        [["user", ""], ["user", "only"]],
    ]
    rows = []
    for ms in msgs_cases:
        for imgs in ([], [FRAME]):
            ins, items = chatgpt.build_input([Message(r, c) for r, c in ms], imgs)
            rows.append({"messages": ms, "images": len(imgs), "instructions": ins, "items": items})
    out["build_input"] = rows
    out["frame_data_url"] = FRAME.data_url()
    out["tool_spec"] = chatgpt.TOOL_SPEC
    out["preamble"] = chatgpt.TOOL_PREAMBLE
    rows = []
    for model, workdir, effort in [("", None, "low"), ("gpt-5", "/w", "high"), ("default", "/w", "")]:
        p = chatgpt.ChatGPTProvider(model, workdir=workdir, effort=effort)
        rows.append({"model": model, "workdir": workdir, "name": p.name, "params": p._thread_params("INS")})
    out["thread_params"] = rows

    login = []
    for rc, text, err in [(0, "Logged in using ChatGPT", ""), (0, "Logged in using an API key - sk-***", ""),
                          (1, "Not logged in", ""), (0, "something new", ""), (0, "", "NOT LOGGED IN"),
                          (2, "Logged in using ChatGPT", "")]:
        run = lambda argv, rc=rc, text=text, err=err: SimpleNamespace(returncode=rc, stdout=text, stderr=err)  # noqa: E731
        login.append([rc, text, err, chatgpt.login_status("/x/codex", run)])
    login.append([None, None, None, chatgpt.login_status("/x/codex", lambda argv: None)])
    out["login_status"] = login

    feats = []
    for rc, text in [(0, "shell_tool stable true\nplugins beta false\n\n  apps  x\n"), (1, "shell_tool"), (0, "")]:
        run = lambda argv, rc=rc, text=text: SimpleNamespace(returncode=rc, stdout=text, stderr="")  # noqa: E731
        feats.append([rc, text, sorted(chatgpt.available_features("/x/codex", run))])
    out["features"] = feats

    names = []
    for stdout, rc in [("", 0), ("{}", 0), ('{"name": "x"}', 0), ('[{"enabled": true}]', 0), ('[{"name": 3}]', 0),
                       ('["x"]', 0), (None, 0), ("[]", 2), ("[]", 0), ('[{"name": "a"}, {"name": "b.c"}]', 0),
                       ('[{"name": ""}]', 0), ("not json", 0)]:
        run = lambda argv, stdout=stdout, rc=rc: SimpleNamespace(returncode=rc, stdout=stdout, stderr="")  # noqa: E731
        names.append([stdout, rc, chatgpt.mcp_server_names("/x/codex", run, ["--disable", "plugins"])])
    out["mcp_names"] = names

    all_features = "\n".join(f"{f} stable true" for f in chatgpt.DISABLE_FEATURES + ("fast_mode",))
    launches = []
    for features, mcp in [
        (all_features, '[{"name": "demo-server"}, {"name": "already-off", "enabled": false}]'),
        ("shell_tool x\nplugins y\napps z\n", "[]"),
        ("plugins y\n", "[]"),
        (all_features, '[{"name": "my.server"}]'),
        (all_features, "garbage"),
        (all_features, None),
    ]:
        calls = []

        def run(argv, features=features, mcp=mcp, calls=calls):
            calls.append(argv)
            if argv[1:3] == ["features", "list"]:
                return SimpleNamespace(returncode=0, stdout=features, stderr="")
            if mcp is None:
                return None
            return SimpleNamespace(returncode=0, stdout=mcp, stderr="")

        try:
            argv = chatgpt.launch_argv("/x/codex", run)
            launches.append({"features": features, "mcp": mcp, "argv": argv, "calls": calls,
                             "disabled": sorted(chatgpt.disabled_mcp_servers(argv))})
        except ProviderError as exc:
            launches.append({"features": features, "mcp": mcp, "error": str(exc), "calls": calls})
    out["launch_argv"] = launches
    return out


class MemoryTransport(chatgpt.Transport):
    def __init__(self):
        self.to_codex: asyncio.Queue = asyncio.Queue()
        self.from_codex: asyncio.Queue = asyncio.Queue()
        self.sent: list[dict] = []

    async def send(self, msg):
        self.sent.append(json.loads(json.dumps(msg)))
        await self.to_codex.put(msg)

    async def recv(self):
        return await self.from_codex.get()

    async def close(self):
        await self.from_codex.put(None)


def note(method, **params):
    return {"method": method, "params": {"threadId": "T", "turnId": "U", **params}}


async def fake_codex(t, turn_msgs, setup):
    while True:
        msg = await t.to_codex.get()
        m, rid = msg.get("method"), msg.get("id")
        if m == "initialize":
            await t.from_codex.put({"id": rid, "result": {}})
        elif m == "account/read":
            await t.from_codex.put({"id": rid, "result": setup.get("account", {"account": {"type": "chatgpt"}})})
        elif m == "mcpServerStatus/list":
            pages = setup.get("mcp_pages", [{"data": [], "nextCursor": None}])
            n = sum(1 for s in t.sent if s.get("method") == "mcpServerStatus/list") - 1
            await t.from_codex.put({"id": rid, **({"result": pages[min(n, len(pages) - 1)]})})
        elif m == "thread/start":
            await t.from_codex.put({"id": rid, "result": setup.get("thread", {"thread": {"id": "T"}})})
        elif m == "turn/start":
            await t.from_codex.put({"id": rid, "result": {"turn": {"id": "U", "status": "inProgress", "items": []}}})
            for x in turn_msgs:
                await t.from_codex.put(x)
        elif m == "turn/interrupt":
            await t.from_codex.put({"id": rid, "result": {}})


def conversation(turn_msgs, setup=None, disabled=()):
    setup = setup or {}

    async def go():
        t = MemoryTransport()
        peer = asyncio.create_task(fake_codex(t, turn_msgs, setup))
        argv = ["codex", "app-server"] + [x for n in disabled for x in ("-c", f"mcp_servers.{n}.enabled=false")]
        p = chatgpt.ChatGPTProvider("", argv=argv, transport_factory=lambda argv, cwd: t, turn_timeout_s=2)
        chunks, error = [], None
        try:
            async for c in p.stream(MSGS, images=[FRAME]):
                chunks.append([str(c), c.offset, c.attempt] if isinstance(c, Delta) else [str(c), None, None])
        except ProviderError as exc:
            error = str(exc)
        await asyncio.sleep(0.05)  # the fire-and-forget interrupt
        peer.cancel()
        await chatgpt.close_all()
        return {
            "turn": turn_msgs,
            "setup": setup,
            "disabled": list(disabled),
            "chunks": chunks,
            "error": error,
            "sent": t.sent,
            "tokens": [p.timing.input_tokens, p.timing.output_tokens],
        }

    return asyncio.run(go())


def tool_call(rid, call, lines, **extra):
    return {"id": rid, **note("item/tool/call", callId=call, tool="starling_commands", arguments={"lines": lines},
                              **extra)}


def conversations():
    done = note("turn/completed", turn={"id": "U", "status": "completed"})
    cases = [
        ([note("item/started", item={"type": "reasoning", "id": "r"}), tool_call(7, "c", ["press cmd+t", 'done "ok"']),
          note("item/agentMessage/delta", itemId="a", delta="All queued."), done], {}),
        ([tool_call(7, "c", ["press tab"]), tool_call(8, "c", ["press tab"]), tool_call(9, "d", ["press tab"]), done], {}),
        ([tool_call(7, "c", ["a 1"]), note("error", error={"message": "flaky"}, willRetry=True),
          tool_call(8, "e", ["b 2", "é 3"]), done], {}),
        ([note("error", error={"message": "x" * 300}, willRetry=False)], {}),
        ([note("item/agentMessage/delta", delta="press cmd+t\n"), note("item/agentMessage/delta", delta='done "t"  '),
          done], {}),
        ([note("item/agentMessage/delta", delta="lost"), note("error", willRetry=True),
          note("item/agentMessage/delta", delta="kept"), done], {}),
        ([note("item/started", item={"type": "commandExecution", "id": "c", "command": "ls"})], {}),
        ([note("item/started", item={"type": "dynamicToolCall", "id": "d", "tool": "something_else"})], {}),
        ([note("item/started", item={"type": "dynamicToolCall", "id": "d", "tool": "starling_commands"}), done], {}),
        ([note("item/started", item={})], {}),
        ([{"id": 9, **note("item/commandExecution/requestApproval", itemId="c", command="rm")}], {}),
        ([{"id": 9, **note("execCommandApproval", command="rm")}], {}),
        ([{"id": 9, **note("something/else")}], {}),
        ([tool_call(7, "c", ["x 1"], namespace="mcp")], {}),
        ([note("turn/completed", turn={"id": "U", "status": "failed", "error": {"message": "boom"}})], {}),
        ([note("thread/tokenUsage/updated", tokenUsage={"last": {"inputTokens": 1200, "outputTokens": 30}}),
          tool_call(7, "c", ["wait 1"]), done], {}),
        ([{"method": "item/agentMessage/delta", "params": {"threadId": "OTHER", "delta": "no"}},
          {"id": 50, "method": "foreign/request", "params": {"threadId": "OTHER"}},
          tool_call(7, "c", ["wait 2"]), done], {}),
        ([tool_call(7, "c", ["\n".join(f"wait {i}" for i in range(30))]), done], {}),
        ([done], {"thread": {"thread": {}}}),
        ([done], {"account": {"account": None}}),
        ([done], {"mcp_pages": [{"data": [{"name": "plugin-server", "tools": []}], "nextCursor": None}]}),
        ([done], {"mcp_pages": [{"data": [{"name": "demo", "tools": {}}], "nextCursor": "p2"},
                                {"data": [{"name": "demo", "tools": None}], "nextCursor": None}]}),
        ([done], {"mcp_pages": [{"data": [{"name": "demo", "tools": [{"name": "t"}]}], "nextCursor": None}]}),
        ([done], {"mcp_pages": [{"nope": 1}]}),
    ]
    out = []
    for turn, setup in cases:
        disabled = ["demo"] if any("demo" in json.dumps(p) for p in setup.get("mcp_pages", [])) else []
        out.append(conversation(turn, setup, disabled))
    return out


def main():
    data = {"helpers": helpers(), "conversations": conversations()}
    OUT.write_text(json.dumps(data, indent=1, ensure_ascii=True) + "\n", encoding="utf-8")
    print("wrote", OUT, os.path.getsize(OUT), "bytes")


main()
