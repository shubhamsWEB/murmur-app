"""Records what starling/act/events.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/act_events.json (foundations-swift's fixture; this recorder
was rebuilt by foundations-rust after it overwrote the original by mistake, and regenerates the same file byte for
byte). `cases`: the lines tests/test_act.py and tests/test_mouse_hold.py plan, and more, each planned with the Retina
mapping ("mapping": true) and then without one (false) against one HeldState that carries over from line to line;
"held" before, "out" (the events with describe(), or the error text), and the held state after. `release_all`: held
states and what release_all posts. `describe`: OSEvent.describe over hand-built events.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/act_events.py [out.json]
"""

from __future__ import annotations

import json
import sys
import types
from dataclasses import asdict
from pathlib import Path

import starling.act.keys as keys
from starling.act.events import HeldState, OSEvent, plan_events, release_all
from starling.act.mapping import Mapping
from starling.commands import parse_line

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/act_events.json"
if len(sys.argv) > 1:
    OUT = Path(sys.argv[1])
keys.sys = types.SimpleNamespace(platform="darwin")

RETINA = Mapping(shot_w=1280, shot_h=831, origin_x=0, origin_y=0, width_pt=1512, height_pt=982)

LINES = [
    "click 100 100 right x2", "double 1 1", "press cmd+shift+t", "hold cmd", "click 10 10", "release cmd",
    'type "' + "x" * 45 + '"', "scroll 10 10 0 400", "scroll 10 10 0 -5", "scroll 10 10 19 20", "scroll 10 10 -20 -21",
    "scroll 10 10 60 -60", "scroll 10 10 100 0", "drag 0 0 100 100", "drag 5 7 1279 830", "move 640 415",
    "hold mouse", "move 700 400", "release mouse", "hold mouse right", "hold mouse", "release mouse", "release mouse",
    "hold shift", "hold option", "press a", "press cmd+a", "release all", "release shift", "wait 250", 'say "hi"',
    "done", 'note "x"', "press escape", "press f12", "press cmd++", "press shift+=", "hold rightcmd",
    'type "😀é́日本語 with a long tail of text that runs past one chunk"', "click 0 0 middle", "click 1 1 x3",
    "move 0 0", "hold cmd", "hold cmd", "drag 10 10 10 10", "release all", "press ctrl+alt+del", "press fn+left",
]


def ev(e):
    return {**asdict(e), "describe": e.describe()}


def held_of(h):
    return {"keys": list(h.keys), "button": h.button}


cases = []
held = HeldState()
for line in LINES:
    cmd = parse_line(line)
    for mapped in (True, False):
        before = held_of(held)
        try:
            out = {"events": [ev(e) for e in plan_events(cmd, RETINA if mapped else None, held)]}
        except Exception as exc:  # noqa: BLE001
            out = {"error": str(exc)}
        cases.append({"line": line, "verb": cmd.verb, "args": cmd.args, "mapping": mapped, "held": before, "out": out,
                      "held_after": held_of(held), "held_describe": held.describe(), "held_flags": held.flags})

rel = []
for keys_, button in [([], None), (["cmd"], None), (["shift", "cmd", "a"], "left"), ([], "right"), (["fn", "x"], None)]:
    h = HeldState(list(keys_), button)
    before = held_of(h)
    out = [ev(e) for e in release_all(h)]
    rel.append({"held": before, "out": out, "held_after": held_of(h)})

desc = []
for kind in ("mouse_move", "mouse_down", "mouse_up", "mouse_drag"):
    for x, y in ((1.25, 2.35), (None, None), (3.0, None)):
        for extra in ({}, {"button": "right", "click_state": 3, "flags": 0x100000}):
            desc.append(ev(OSEvent(kind, x, y, **extra)))
for t in ["", "short", "x" * 40, "y" * 41, "it's", "a\nb", "é" * 45]:
    desc.append(ev(OSEvent("unicode", text=t)))
desc.append(ev(OSEvent("key_down", keycode=0, key="a")))
desc.append(ev(OSEvent("key_down", keycode=55, key="cmd", flags=0x100000)))
desc.append(ev(OSEvent("key_down", keycode=122, key="f1")))
desc.append(ev(OSEvent("scroll", 1.0, 2.04, dx=-1, dy=3)))
desc.append(ev(OSEvent("sleep", ms=50)))
desc.append(ev(OSEvent("weird")))

OUT.write_text(json.dumps({"cases": cases, "release_all": rel, "describe": desc}, ensure_ascii=False, indent=0) + "\n",
               encoding="utf-8")
print(OUT, len(cases))
