"""Records what server/session.py, server/dispatch.py and server/routines.py (MIT) do, for the Rust port.

Writes shell/starling/clients/brain/agent/tests/fixtures/server.json:
- helpers: memory_hint, history_hint, insert_text, failure_message / failure_note over RunResults, _point,
  cli._key_vendor, recoverable, _cmd_serial, client_to_session, scripted, MissingKey, _reported_name,
  WireGate.reported_held, target, stale and crop_png (decoded pixels: PNG bytes are zlib's), routines catalog /
  match / handoff;
- sessions: a Session on a fake socket fed messages (text events and binary frames, as hex) that need no planner:
  for each message, the events it sent (type and data), the exception (class and text) and the session's state.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/server.py
"""

from __future__ import annotations

import asyncio
import json
import os
import types
from io import BytesIO
from pathlib import Path

for k in list(os.environ):
    if k.startswith("STARLING_") or k.endswith("_API_KEY"):
        del os.environ[k]

from PIL import Image  # noqa: E402

from starling.brain.loop import RunResult  # noqa: E402
from starling.cli import _key_vendor  # noqa: E402
from starling.commands import parse_line  # noqa: E402
from starling.config import Config  # noqa: E402
from starling.elements import ElementStore  # noqa: E402
from starling.server import dispatch as d  # noqa: E402
from starling.server import routines as r  # noqa: E402
from starling.server import session as s  # noqa: E402
from starling.clock import ActionTiming  # noqa: E402
from starling.types import Frame  # noqa: E402

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/server.json"


def jpeg(w, h, color="white", draw=None, quality=75):
    im = Image.new("RGB", (w, h), color)
    if draw:
        for x0, y0, x1, y1, c in draw:
            for y in range(y0, y1):
                for x in range(x0, x1):
                    im.putpixel((x, y), c)
    buf = BytesIO()
    im.save(buf, "JPEG", quality=quality)
    return buf.getvalue()


def err(exc):
    return {"error": type(exc).__name__, "message": str(exc)}


def helpers():
    out = {}
    out["memory_hint"] = [[t, s.memory_hint(t)] for t in ["", "likes tea", "a <<<x>>> b " + s.MEMORY_END, "é" * 2100]]
    out["history_hint"] = [
        [h, s.history_hint(h)]
        for h in [
            [["open mail", "done", True]],
            [["q%d" % i, "  a  b\n c %d <<<" % i, i % 2 == 0] for i in range(9)],
            [["it's \"x\"", s.HISTORY_END + "r", False]],
        ]
    ]
    out["insert_text"] = [
        [t, s.insert_text(t)]
        for t in ["hello  world", " a​b ‮c\n\td ", "\x00\x01", "x y", "é́ ok", ""]
    ]
    runs = [
        RunResult("error", error="boom sk-abcdefghijklmnopqrstuvwxyz0123"),
        RunResult("error", error="429 rate", failed_model="openai:gpt-x"),
        RunResult("error"),
        RunResult("max_turns", turns=1),
        RunResult("max_turns", turns=6),
        RunResult("timeout"),
        RunResult("stuck", error="click 1 2"),
        RunResult("stopped", summary="stopped"),
        RunResult("stopped", summary="user said so"),
        RunResult("stopped"),
        RunResult("unverified", summary="Sent  the\nmail", error="low"),
        RunResult("unverified"),
        RunResult("weird", error="x" * 400),
    ]
    rows = []
    for rr in runs:
        msg = s.failure_message(rr)
        rows.append(
            [
                {k: getattr(rr, k) for k in ("status", "summary", "turns", "error", "failed_model")},
                msg,
                s.failure_note(rr, msg),
            ]
        )
    out["failure"] = rows
    out["point"] = [
        [v, s._point(v)]
        for v in [None, {"x": 1, "y": 2}, {"x": 1.5, "y": -2}, {"x": True, "y": 1}, {"x": "1", "y": 1}, [1, 2], {"x": 1}]
    ]
    out["key_vendor"] = [
        [spec, _key_vendor(spec)]
        for spec in [
            "fake:demo", "openai:gpt-5", "anthropic:claude", "claude:x", "google:g", "structured:openai:x",
            "structured:fake", "jev:openrouter:x", "jev:x", "typesafe:openrouter:y", "qwen:x", "ollama:llama",
            "openrouter:a/b", "whisper-local", "parakeet:v3", "nemotron", "gemini-live:x", "realtime", "murmur-cloud:m",
        ]
    ]
    out["recoverable"] = [
        [e, m, d.recoverable(e, m)]
        for e in [None, "", "no_target_app", "open_not_found: x", " element_disabled :y", "stale_target", 5]
        for m in ["background", "dry-run", "drive", "guide"]
    ]
    out["cmd_serial"] = [
        [v, d._cmd_serial(v)]
        for v in [None, "c_000000000012", "c_", "c_12a", "c_" + "1" * 22, "c_" + "1" * 23, 12, "c_١٢", "x_1"]
    ]
    f = Frame(b"", 10, 10, 5.0, meta={"client_ts": 100.0})
    f2 = Frame(b"", 10, 10, 5.0, meta={})
    out["client_to_session"] = [
        [at, meta, d.client_to_session(at, fr)]
        for at, meta, fr in [
            (101.5, {"client_ts": 100.0}, f),
            (None, {"client_ts": 100.0}, f),
            ("1", {"client_ts": 100.0}, f),
            (True, {"client_ts": 100.0}, f),
            (3, {}, f2),
        ]
    ]
    out["scripted"] = [[v, d.scripted(v)] for v in [None, "", "fake", "fake:demo", " FAKE :x", "openai:fake", "fakes"]]
    out["missing_key"] = [[v, e, str(d.MissingKey(v, e))] for v, e in [("openai", "OPENAI_API_KEY"), ("dashscope", "X")]]
    out["dry_run_only"] = d.DryRunOnly.MESSAGE
    out["reported_name"] = [
        [n, d._reported_name(n)]
        for n in ["mouse_left", "Mouse", "ctrl", "alt", "win", "rightctrl", " Shift ", "cmd", "nonsense", "right", "f5"]
    ]
    gate = types.SimpleNamespace()
    held = []
    for h in [[], ["ctrl", "mouse_left"], "ctrl", [1], None, ["x"], {}, 0]:
        gate.s = types.SimpleNamespace(state={"held": h})
        held.append([h, sorted(d.WireGate.reported_held(gate))])
    out["reported_held"] = held

    # target / stale / crop_png
    base = jpeg(64, 48, draw=[(10, 10, 20, 20, (200, 0, 0))])
    moved = jpeg(64, 48, draw=[(40, 30, 50, 40, (0, 0, 200))])
    gray = Image.new("L", (40, 30), 128)
    buf = BytesIO()
    gray.save(buf, "JPEG")
    grayj = buf.getvalue()
    frames = {"base": base, "moved": moved, "gray": grayj}
    out["frames"] = {k: v.hex() for k, v in frames.items()}
    lines = [
        "click 15 15", "click 45 35", "drag 5 5 60 40", "scroll 15 15 0 3", "type \"x\"", "press enter",
        "move 1 1", "double 45 35", "copy 5 5 20 20", "copy 60 40 30 30", "copy -10 -10 15 15", "copy 0 0 64 48",
    ]
    cases = []
    for line in lines:
        for name in frames:
            fr = Frame(frames[name], *Image.open(BytesIO(frames[name])).size, 1.0, seq=3, meta={"display": 2})
            cmd = parse_line(line, width=fr.width, height=fr.height)
            if not hasattr(cmd, "verb"):
                cases.append({"line": line, "frame": name, "rejected": True})
                continue
            row = {"line": line, "frame": name, "target": d.target(cmd, fr)}
            if cmd.verb == "copy":
                png = d.crop_png(fr, cmd.args)
                if png is None:
                    row["crop"] = None
                else:
                    im = Image.open(BytesIO(__import__("base64").b64decode(png["png"])))
                    row["crop"] = {"width": png["width"], "height": png["height"], "mode": im.mode,
                                   "pixels": im.tobytes().hex()}
            for other in frames:
                for now in (2.0, 3.0):
                    latest = Frame(frames[other], *Image.open(BytesIO(frames[other])).size, 2.5, seq=4,
                                   meta={"display": 2})
                    row.setdefault("stale", []).append([other, now, d.stale(cmd, fr, latest, now)])
            row["stale_same"] = d.stale(cmd, fr, fr, 9.0)
            row["stale_display"] = d.stale(
                cmd, fr, Frame(frames[name], fr.width, fr.height, 2.5, seq=4, meta={"display": 9}), 9.0
            )
            cases.append(row)
    out["dispatch_frames"] = cases
    return out


def routines_cases():
    plan = {
        "request": "send the report",
        "target": "Mail",
        "steps": [
            {"action": "press", "role": "AXButton", "label": "New"},
            {"action": "press", "role": "AXButton", "label": "Send"},
        ],
    }
    cats = []
    for data in [
        {"routines": [{"name": "Morning  Mail", "plan": plan}]},
        {"routines": [{"name": "Straße", "plan": plan}, {"name": "STRASSE", "plan": plan}]},
        {"routines": [{"name": "a", "plan": plan}, {"name": " A ", "plan": plan}]},
        {"routines": "x"},
        {"routines": [{"name": "x", "plan": plan}] * 33},
        {"routines": [{"name": "x", "plan": plan, "y": 1}]},
        {"routines": [{"name": "", "plan": plan}]},
        {"routines": [{"name": "a\nb", "plan": plan}]},
        {"routines": [{"name": "x" * 81, "plan": plan}]},
        {"routines": [{"name": "ok", "plan": {"request": "x"}}]},
        {},
    ]:
        try:
            cats.append([data, {k: v.payload() for k, v in r.catalog(data).items()}])
        except Exception as exc:
            cats.append([data, err(exc)])
    catalog = r.catalog({"routines": [{"name": "Morning Mail", "plan": plan}, {"name": "go.", "plan": plan}]})
    matches = []
    for text in ["run morning mail", "Run  Morning Mail.", "run morning mail.", "run go.", "run go", "go",
                 "run", "run unknown", "RUN MORNING MAIL"]:
        for exact in (False, True):
            m = r.match(catalog, text, exact=exact)
            matches.append([text, exact, m.payload() if m else None])
    from starling.tasks.routines import Routine

    routine = Routine.read(plan)
    handoffs = []
    for errors in [[], [None], ["x"], [None, "y"]]:
        brain = types.SimpleNamespace(timings=[types.SimpleNamespace(extra={"error": e} if e else {}) for e in errors])
        try:
            handoffs.append([errors, r.handoff(brain, routine)])
        except Exception as exc:
            handoffs.append([errors, err(exc)])
    return {"catalog": cats, "match": matches, "handoff": handoffs, "plan": plan}


class FakeWS:
    def __init__(self):
        self.sent = []

    async def send(self, msg):
        self.sent.append(msg)


def snapshot(sess):
    return {
        "mode": sess.mode,
        "modes": sorted(sess.modes),
        "consent": sess.consent,
        "status": sess.status,
        "display": sess.display,
        "displays": sorted(sess.displays),
        "target_app": sess.target_app,
        "capture_mode": sess.capture_mode,
        "platform": sess.platform,
        "confirmations": sess.confirmations,
        "app_notes": sess.app_notes,
        "capabilities": sorted(sess.capabilities),
        "memory": sess.memory,
        "routines": sorted(sess.routines),
        "state": list(sess.state.items()),
        "draw_notes": sess.draw_notes,
        "stopped": sorted(sess.stopped),
        "frames": [[f.seq, f.width, f.height, f.changed, dict(f.meta)] for f in sess.ring.latest(16)],
        "tasks": [[t.id, t.title, t.status] for t in sess.tasks.list()],
        "audio": len(sess.audio),
        "audio_overflow": sess.audio_overflow,
        "request_pointer": sess.request_pointer,
        "elements": sess.elements.received,
    }


def binary(msg):
    """A binary message: hex, or its header and a count of zero bytes when the rest is all zeros."""
    body = msg[s.HEADER.size :]
    if len(body) > 4096 and not body.strip(b"\x00"):
        return {"head": msg[: s.HEADER.size].hex(), "zeros": len(body)}
    return {"hex": msg.hex()}


def event_out(raw):
    e = json.loads(raw)
    return [e["type"], e["data"]]


def H(kind, ts, seq):
    return s.HEADER.pack(kind, ts, seq)


def text(type_, **data):
    return json.dumps({"type": type_, "data": data})


async def run_session(cfg_kwargs, messages, local=False, prep=None):
    ws = None if local else FakeWS()
    sess = s.Session(Config(**cfg_kwargs), ws)
    if prep:
        prep(sess)
    steps = []
    for msg in messages:
        before = len(ws.sent) if ws else 0
        res = None
        try:
            if isinstance(msg, dict) and msg.get("__create__"):
                await sess.create(msg["data"])
            elif isinstance(msg, dict) and msg.get("__call__"):
                res = await sess.call(msg["op"], **msg.get("args", {}))
            else:
                await sess.receive(msg)
            outcome = {"ok": True, "result": res}
        except Exception as exc:
            outcome = err(exc)
        await asyncio.sleep(0)
        sent = [event_out(m) for m in (ws.sent[before:] if ws else []) if isinstance(m, str)]
        steps.append(
            {
                "msg": binary(msg) if isinstance(msg, bytes) else msg,
                "outcome": outcome,
                "sent": sent,
                "state": snapshot(sess),
            }
        )
    await sess.close()
    return steps


def C(**data):
    return {"__create__": True, "data": data}


def X(op, **args):
    return {"__call__": True, "op": op, "args": args}


def sessions():
    white = jpeg(128, 96)
    black = jpeg(128, 96, "black")
    big = jpeg(4100, 4000, quality=10)
    cfg = {"provider": "fake", "decider": "fake", "stt": "fake:search", "data_dir": "", "runs_dir": "/nonexistent"}
    plan = routines_cases()["plan"]
    scen = {}
    scen["create"] = [
        [C(mode="dry-run", modes=["dry-run", "background", "drive"])],
        [C(mode="drive", modes=["drive"])],
        [C(mode="drive", modes=["drive"], drive_consent=True, displays=[{"id": 5, "x": 0}, {"id": 6}, {"x": 1}],
           capabilities=["draw", 3, "routines"], target_app="Mail", platform="windows", confirmations=False,
           app_notes=False)],
        [C(modes="x")],
        [C(displays=[{"id": -1}])],
        [C(displays=[{"id": True}])],
        [C(displays=[5])],
        [C(target_app="a\nb")],
        [C(target_app=5)],
        [C(target_app="   ")],
        [C(capture="window")],
        [C(target_app="Mail", capture="screen")],
        [C(capture="app")],
        [C(platform="beos")],
        [C(mode="guide", modes=["guide"])],
        [C(mode="nope")],
    ]
    base = [C(mode="dry-run", modes=["dry-run", "background", "drive"], capabilities=["routines", "draw"])]
    scen["frames"] = base + [
        H(1, 0.5, 17) + white,
        text("media.frame.meta", seq=17, display=7, scale=2, captured=0.25, region=[0, 0, 1, 1], other=1),
        H(1, 0.6, 17) + white,
        H(1, 0.7, 18) + white,
        text("media.frame.meta", seq=18, captured=0.9),
        text("media.frame.meta", seq=18, captured=True),
        H(1, 0.8, 19) + black,
        H(1, -1.0, 20) + white,
        H(1, float("nan"), 20) + white,
        H(3, 0.8, 20) + white,
        H(1, 0.8, 20) + b"not a jpeg",
        H(1, 0.8, 21) + white[:200],
        H(1, 0.8, 22) + big,
        b"\x01\x00",
        text("media.frame.meta", seq="18"),
        text("media.frame.meta", seq=18, display=-1),
        text("media.frame.meta", seq=18, display=True),
        text("media.frame.meta", display=1),
    ]
    scen["audio"] = base + [
        text("input.audio.end"),
        H(2, 0.1, 1) + b"\x00",
        H(2, 0.1, 1) + b"\x00\x00" * 10,
        H(2, 0.1, 2) + b"\x00\x00" * (24000 * 120),
        H(2, 0.1, 3) + b"\x00\x00",
        text("input.audio.end", pointer={"x": 1, "y": 2}),
        text("input.audio.end"),
    ]
    scen["events"] = base + [
        text("client.state", held=["ctrl"], frontmost_app="Mail", ax_focus={"role": "AXTextField"}),
        text("client.state", frontmost_app="Notes", extra=[1, 2]),
        text("client.state", held="ctrl"),
        text("client.state", held=[1]),
        text("memory.set", text="  likes tea  "),
        text("memory.set", text=5),
        text("memory.set", text="x" * 2001),
        text("memory.set", text="   "),
        text("routines.set", routines=[{"name": "Morning", "plan": plan}]),
        text("routines.set", routines="x"),
        text("draw.event", kind="cleared"),
        text("draw.event", kind="dismissed", ids=["a1", "b_2"], by="client"),
        text("draw.event", kind="moved", ids=["a1"]),
        text("draw.event", kind="paused"),
        text("draw.event", kind="resumed"),
        text("draw.event", kind="cleared", by="user"),
        text("draw.event", kind="nope"),
        text("draw.event", kind="cleared", by="robot"),
        text("draw.event", kind="cleared", ids="a"),
        text("draw.event", kind="cleared", ids=["bad id"]),
        text("draw.event", kind="cleared", ids=["x"] * 33),
        text("ax.elements", table=1),
        text("ax.result", query_id="nobody"),
        text("computer.command.results", results=[{"cmd_id": "c_1", "ok": True}]),
        text("confirm.reply", confirm_id="k", approved=True),
        text("task.finish", task_id=99),
        text("nope"),
        json.dumps({"type": "client.state", "data": [1]}),
        json.dumps({"type": "client.state"}),
        "not json",
        text("input.text.append", text="hello", replay="yes"),
        text("input.text.append", text="run Morning", routine_only=True, replay=True),
        text("input.text.append", text="run unknown", routine_only=True),
        text("answer.insert", text=5),
        text("answer.insert", text="​"),
        text("live.stop"),
        text("client.state", drive_consent=False),
        X("tasks"),
        X("task_status", id=1),
        X("set_mode", mode="background"),
        X("set_mode", mode="drive"),
        X("set_mode", mode="guide"),
        X("nope"),
        X("stop"),
    ]
    out = {}
    for name, msgs in scen.items():
        if name == "create":
            out[name] = [asyncio.run(run_session(cfg, m)) for m in msgs]
        else:
            out[name] = asyncio.run(run_session(cfg, msgs))
    return out


def main():
    data = {"helpers": helpers(), "routines": routines_cases(), "sessions": sessions()}
    OUT.write_text(json.dumps(data, ensure_ascii=True, indent=1, default=list) + "\n", encoding="utf-8")
    print("wrote", OUT, os.path.getsize(OUT), "bytes")


if __name__ == "__main__":
    main()
