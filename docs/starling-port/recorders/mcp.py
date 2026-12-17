"""Records what starling/mcp/__init__.py (MIT) does, for its Rust port.

Writes:
- shell/starling/clients/brain/agent/src/mcp_tools.json: the tool list FastMCP builds from the tool functions
  (name, description, inputSchema, outputSchema), which the Rust port serves as is;
- shell/starling/clients/brain/agent/tests/fixtures/mcp.json: that list again, and call_tool over many arguments
  with a fake bridge (what the bridge was asked, the content and structured result, or the ToolError's first line).

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/mcp.py
"""

from __future__ import annotations

import asyncio
import copy
import json
import os
from pathlib import Path

from starling.mcp import build  # noqa: E402

ROOT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent"


class FakeBridge:
    def __init__(self):
        self.reply = None
        self.calls = []

    async def call(self, op, **args):
        self.calls.append([op, args])
        r = self.reply
        if isinstance(r, dict) and "__raise__" in r:
            raise ValueError(r["__raise__"])
        return r

    async def close(self):
        pass


CASES = [
    ["starling_observe", {}, {"jpeg": "AAAA", "seq": 3, "label": "Listening", "mode": "dry-run", "tasks": []}],
    ["starling_observe", {}, {"__raise__": "no screen frame"}],
    ["starling_run_task", {"text": "hi"}, {"task_id": 1, "title": "hi", "state": "active", "notes": [], "origin": "model"}],
    ["starling_run_task", {"text": "hi", "mode": "drive", "provider": "openai:x", "decider": "fake"}, {"ok": True}],
    ["starling_run_task", {"text": "hi", "mode": "nope"}, {}],
    ["starling_run_task", {"text": 5}, {}],
    ["starling_run_task", {}, {}],
    ["starling_run_task", {"text": "hi", "extra": 1}, {"é": "ü", "n": 1.5, "l": [1, None, True]}],
    ["starling_run_task", {"text": "hi"}, {"__raise__": "busy, stop the active task first"}],
    ["starling_task_status", {"id": 3}, {"task_id": 3}],
    ["starling_task_status", {"id": "3"}, {"task_id": 3}],
    ["starling_task_status", {"id": 3.0}, {"task_id": 3}],
    ["starling_task_status", {"id": True}, {"task_id": 1}],
    ["starling_task_status", {"id": 3.5}, {}],
    ["starling_task_status", {"id": "x"}, {}],
    ["starling_task_status", {"id": None}, {}],
    ["starling_task_status", {"id": 3}, {"__raise__": "unknown task"}],
    ["starling_tasks", {}, [{"task_id": 1, "state": "done"}, {"task_id": 2}]],
    ["starling_tasks", {}, []],
    ["starling_tasks", {}, "oops"],
    ["starling_act", {"lines": ["click 1 2", "press enter"]}, ["click 1 2 (ok)", "press enter (denied)"]],
    ["starling_act", {"lines": '["click 1 2"]'}, ["click 1 2 (ok)"]],
    ["starling_act", {"lines": '"click 1 2"'}, []],
    ["starling_act", {"lines": "click 1 2"}, []],
    ["starling_act", {"lines": [1]}, []],
    ["starling_act", {"lines": []}, []],
    ["starling_act", {"lines": ["x"]}, {"not": "a list"}],
    ["starling_act", {"lines": ["x"]}, {"__raise__": "invalid command batch"}],
    ["starling_point", {"instruction": 'Click the "Apply" \\ button'}, ["point (ok)"]],
    ["starling_point", {"instruction": 7}, []],
    ["starling_decide", {"questions": [{"name": "q", "kind": "predicate", "instructions": "is it?"}]}, [{"name": "q"}]],
    [
        "starling_decide",
        {"questions": [{"name": "c", "kind": "choice", "instructions": "which", "options": ["a", "b"], "levels": 3}]},
        [{"name": "c", "choice": "a"}],
    ],
    ["starling_decide", {"questions": [{"name": "s", "kind": "score", "instructions": "x", "levels": 1}]}, []],
    ["starling_decide", {"questions": [{"name": "s", "kind": "score", "instructions": "x", "levels": 11}]}, []],
    ["starling_decide", {"questions": [{"name": "s", "kind": "score", "instructions": "x", "levels": "4"}]}, []],
    ["starling_decide", {"questions": [{"name": "s", "kind": "other", "instructions": "x"}]}, []],
    ["starling_decide", {"questions": [{"name": "s", "kind": "score"}]}, []],
    ["starling_decide", {"questions": [{"name": "s", "kind": "score", "instructions": "x", "extra": 1}]}, []],
    ["starling_decide", {"questions": '[{"name": "q", "kind": "predicate", "instructions": "i"}]'}, []],
    ["starling_decide", {"questions": []}, []],
    ["starling_stop", {}, {"stopped": True}],
    ["starling_set_mode", {"mode": "guide"}, {"mode": "guide"}],
    ["starling_set_mode", {"mode": None}, {}],
    ["starling_set_mode", {"mode": "drive"}, {"__raise__": "drive requires explicit app consent"}],
]


def content(c):
    d = c.model_dump(mode="json", exclude_none=True)
    d.pop("annotations", None)
    return d


async def main():
    bridge = FakeBridge()
    m = build(bridge)
    tools = [t.model_dump(mode="json", exclude_none=True) for t in await m.list_tools()]
    (ROOT / "src/mcp_tools.json").write_text(json.dumps(tools, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    out = []
    for name, args, reply in CASES:
        bridge.reply = copy.deepcopy(reply)  # observe pops the JPEG out of what the bridge returned
        bridge.calls = []
        try:
            r = await m.call_tool(name, args)
            if isinstance(r, tuple):
                result = {"content": [content(c) for c in r[0]], "structured": r[1]}
            else:
                result = {"content": [content(c) for c in r], "structured": None}
        except Exception as exc:
            result = {"error": str(exc).splitlines()[0]}
        out.append({"tool": name, "args": args, "reply": reply, "calls": bridge.calls, **result})
    path = ROOT / "tests/fixtures/mcp.json"
    path.write_text(json.dumps({"tools": tools, "calls": out}, indent=1, ensure_ascii=True) + "\n", encoding="utf-8")
    print("wrote", path, os.path.getsize(path), "bytes")


asyncio.run(main())
