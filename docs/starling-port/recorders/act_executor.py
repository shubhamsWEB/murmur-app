"""Records what starling/act/executor.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports. Writes
shell/starling/clients/brain/agent/tests/fixtures/act_executor.json.

Each scenario runs steps on one Executor over act.quartz.DryRunBackend (records, posts nothing): a command line (as
parse_line made it: verb, args, raw), "release_all", or "stop" (the kill switch). For every step: what the backend
received, the ExecResult (events, error, injected, posted_t set or not) or the release_all events, and the executor's
held keys, button, pointer and pressed_at after it. Lines from tests/test_act.py and sweeps.

Run isolated, from outside the Starling checkout: .../starling-src/venv/bin/python -I docs/starling-port/recorders/act_executor.py
"""

from __future__ import annotations

import asyncio
import dataclasses
import json
from pathlib import Path

from starling.act.executor import Executor
from starling.act.quartz import DryRunBackend
from starling.clock import SessionClock
from starling.commands import Command, parse_line
from starling.safety.killswitch import KillSwitch
from starling.types import DisplayGeometry, Frame

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/act_executor.json"

FRAME = {"width": 1280, "height": 831, "display": {"display_id": 1, "x": 0, "y": 0, "width_pt": 1512, "height_pt": 982,
                                                    "scale": 2.0, "is_main": True}}
ZERO = {"width": 0, "height": 0, "display": None}

scenarios = [
    ("dry click", False, FRAME, ["click 10 10", 'say "hi"', "stop", "click 10 10"]),
    ("live click", True, FRAME, ["click 10 10", "move 20 20", "double 5 5", "release_all"]),
    ("no frame", False, None, ["click 10 10", "press cmd+a", "wait 5", 'type "hi"', "move 1 1"]),
    ("zero frame", False, ZERO, ["click 1 1", "press a"]),
    ("elements", False, FRAME, ["press #3", "open \"Safari\"", "copy 0 0 10 10", "inspect 0 0 10 10", "done"]),
    ("live open copy", True, FRAME, ['open "Safari"', "copy 0 0 10 10", "note \"x\""]),
    ("hold mouse drag", False, FRAME, ["move 10 72", "hold mouse", "move 70 74", "release_all", "move 5 5"]),
    ("live hold mouse drag", True, FRAME, ["move 10 72", "hold mouse", "move 70 74", "release_all"]),
    ("hold mouse at a point", True, FRAME, ["hold mouse", "release_all", "click 3 3", "hold mouse right", "release_all"]),
    ("hold keys", True, FRAME, ["hold shift", "hold cmd", "click 1 1", "release cmd", "release_all"]),
    ("hold twice", False, FRAME, ["hold shift", "hold shift", "release shift", "release shift", "release all"]),
    ("release all line", True, FRAME, ["hold option", "hold mouse", "release all", "release_all"]),
    ("drag", False, FRAME, ["drag 0 0 100 100"]),
    ("live type", True, FRAME, ['type "' + "x" * 45 + '"', 'type "y"']),
    ("stopped before", True, FRAME, ["hold shift", "stop", 'type "abc"', "press a", "release_all"]),
    ("scroll", True, FRAME, ["scroll 10 10 0 400", "scroll 10 10 -3 3"]),
    ("wait", True, None, ["wait 1", "hold cmd", "release_all"]),
]


def frame_of(spec):
    if spec is None:
        return None
    d = spec["display"]
    return Frame(b"", spec["width"], spec["height"], 0.0, display=DisplayGeometry(**d) if d else None)


def ev(e):
    return dataclasses.asdict(e)


def state(x):
    return {"keys": list(x.held.keys), "button": x.held.button, "pointer": list(x.pointer) if x.pointer else None,
            "pressed_at": list(x.pressed_at) if x.pressed_at else None}


out = []
for name, live, fspec, steps in scenarios:
    backend = DryRunBackend()
    ks = KillSwitch()
    x = Executor(backend, SessionClock(), ks, live=live)
    frame = frame_of(fspec)
    rows = []
    for step in steps:
        before = len(backend.posted)
        row = {"step": step}
        if step == "release_all":
            row["released"] = [ev(e) for e in x.release_all()]
        elif step == "stop":
            ks.trigger("test")
        else:
            cmd = Command("el_press", {"id": 3}, step) if step == "press #3" else parse_line(step)
            assert isinstance(cmd, Command), step
            row["command"] = {"verb": cmd.verb, "args": cmd.args, "raw": cmd.raw}
            res = asyncio.run(x.execute(cmd, frame))
            row["result"] = {"events": [ev(e) for e in res.events], "error": res.error, "injected": res.injected,
                             "posted": res.posted_t is not None}
        row["posted"] = [ev(e) for e in backend.posted[before:]]
        row["state"] = state(x)
        rows.append(row)
    out.append({"name": name, "live": live, "frame": fspec, "steps": rows})

OUT.write_text(json.dumps({"module": "starling.act.executor", "scenarios": out}, ensure_ascii=False, indent=1) + "\n",
               encoding="utf-8")
print(OUT, len(out))
