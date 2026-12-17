"""Records what starling/act/events.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/act_events_sweeps.json (more than act_events.json, the
fixture both ports share). Each case is a sequence of commands planned
one after another against one HeldState (hold/release carry over), with a mapping or none: for every step the parsed
command (verb, args, raw, index: the port builds the Command from these, independent of the parser), the planned
OSEvents (asdict) with describe() of each, or the error text (str(exc)), and the held state after (keys, button,
describe, flags). Then release_all of what is still held. Lines are every one tests/test_act.py and
tests/test_mouse_hold.py plan, plus sweeps (scroll rounding, typing chunks of unicode text, every modifier, held
modifiers on pointer events, drags with fractions). Also OSEvent.describe over hand-built events.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/act_events_sweeps.py
"""

from __future__ import annotations

import json
import types
from dataclasses import asdict
from pathlib import Path

import starling.act.keys as keys
from starling.act.events import HeldState, OSEvent, plan_events, release_all
from starling.act.mapping import Mapping
from starling.commands import Command, parse_line

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/act_events_sweeps.json"
keys.sys = types.SimpleNamespace(platform="darwin")

RETINA = Mapping(1280, 831, 0, 0, 1512, 982)
M = Mapping(1280, 800, 0, 0, 1440, 900)
ODD = Mapping(333, 211, -1920.5, 10.25, 1000.5, 700.25)


def held_out(h):
    return {"keys": list(h.keys), "button": h.button, "describe": h.describe(), "flags": h.flags}


def ev_out(e):
    return {**asdict(e), "describe": e.describe()}


def cmd_out(c):
    return {"verb": c.verb, "args": c.args, "raw": c.raw, "index": c.index}


cases = []


def seq(name, lines, mapping, held=None):
    held = held or HeldState()
    start = held_out(held)
    steps = []
    for line in lines:
        cmd = line if isinstance(line, Command) else parse_line(line)
        assert isinstance(cmd, Command), (line, cmd)
        step = {"command": cmd_out(cmd)}
        try:
            step["events"] = [ev_out(e) for e in plan_events(cmd, mapping, held)]
        except Exception as exc:  # noqa: BLE001
            step["error"] = str(exc)
        step["held"] = held_out(held)
        steps.append(step)
    rel = release_all(held)
    cases.append({"name": name, "mapping": asdict(mapping) if mapping else None, "start": start, "steps": steps,
                  "release_all": [ev_out(e) for e in rel], "held_end": held_out(held)})


seq("test_act", ["click 100 100 right x2", "double 1 1", "press cmd+shift+t", "hold cmd", "hold cmd", "click 10 10",
                 'type "' + "x" * 45 + '"', "scroll 10 10 0 400", "scroll 10 10 0 -5", "drag 0 0 100 100",
                 "press cmd++", "press cmd+plus", "press cmd+=", "press a"], RETINA)
seq("mouse_hold", ["hold mouse", "hold mouse", "move 100 100", "release mouse", "move 100 100", "hold mouse right"], M)
seq("mouse_hold_release_all_keys", ["hold shift", "hold mouse middle", "hold cmd", "move 5 5", "click 1 1",
                                    "press t", "release shift", "release shift", "release cmd"], M)
seq("release_all_line", ["hold shift", "hold option", "hold mouse", "release all", "press a"], RETINA)
seq("no_mapping", ["click 1 1", "move 1 1", "double 1 1", "drag 1 1 2 2", "scroll 1 1 0 1", 'type "hi"', "press a",
                   "wait 250", "hold cmd", "hold mouse", "release mouse", 'say "hi"', 'done "ok"', 'note "n"',
                   "inspect 1 1 10 10", 'task add "x"'], None)
seq("scroll_rounding", [f"scroll 640 400 {dx} {dy}" for dx, dy in
                        [(0, 0), (0, 1), (0, -1), (0, 19), (0, 20), (0, 21), (0, 39), (0, 40), (0, 59), (0, 60),
                         (0, 61), (0, 100), (0, -100), (0, 140), (0, -140), (20, 0), (-20, 0), (60, -60),
                         (-61, 61), (1000, -1000), (0, 9999)]], ODD)
seq("clamp_and_fractions", ["click 0 0", "click 1279 830", "click 5000 5000", "move 332 210", "move 333 211",
                            "drag 0 0 332 210", "drag 332 210 0 0", "drag 7 9 8 10", "scroll 0 0 0 40"], ODD)
seq("typing", ['type "' + t + '"' for t in ["a", "x" * 20, "x" * 21, "x" * 40, "x" * 41,
                                             "é" * 25, "😀" * 21, "a\\nb", "tab\\there", "日本語" * 9]], RETINA)
seq("every_modifier", ["press " + "+".join(sorted(keys.MODIFIER_FLAGS)) + "+a",
                       "press rightcmd+rightshift+z", "press fn+f1", "press control+option+cmd+shift+escape",
                       "hold rightoption", "press shift+tab", "click 3 3", "release rightoption"], RETINA)
seq("held_flags_on_pointer", ["hold control", "hold shift", "move 1 1", "click 2 2", "double 3 3", "drag 1 1 9 9",
                              "scroll 5 5 0 80", 'type "x"', "press shift+a", "press a"], M)
seq("hold_keys", ["hold a", "hold a", "hold cmd", "press b", "release a", "release a", 
                  "hold escape", "release all"], M)
seq("waits", ["wait 0", "wait 1", "wait 10000"], None)
seq("click_counts", ["click 5 5 x3", "click 5 5 middle x1", "click 5 5 left"], M)

# Commands built by hand: what the parser never gives (a missing arg, a key KEY_CODES lacks).
seq("hand_built", [Command("press", {"keys": ["cmd", "nope"]}, "press cmd+nope"),
                   Command("click", {"x": 1}, "click 1"),
                   Command("scroll", {"x": 1, "y": 1, "dx": 0}, "scroll 1 1 0"),
                   Command("type", {"text": ""}, 'type ""'),
                   Command("wait", {"ms": 5}, "wait 5")], M)
seq("zero_size", ["click 1 1"], Mapping(0, 0, 0, 0, 10, 10))

describe = []
for e in [OSEvent("mouse_move", 1.25, 2.35), OSEvent("mouse_down"), OSEvent("mouse_up", button="right", click_state=3),
          OSEvent("mouse_drag", -0.05, 0.05, flags=0x100000), OSEvent("mouse_down", 1, 2, click_state=2, flags=0x20000),
          OSEvent("key_down", keycode=0, key="a"), OSEvent("key_up", keycode=117, key="forwarddelete", flags=0x180000),
          OSEvent("scroll", 3.0, 4.0, dx=-1, dy=10), OSEvent("unicode", text="x" * 40),
          OSEvent("unicode", text="x" * 41), OSEvent("unicode", text="it's \"q\" \\ \n\x00é😀​"),
          OSEvent("unicode"), OSEvent("sleep", ms=50), OSEvent("other"), OSEvent("mouse_move", 1.0, None),
          OSEvent("mouse_move", 0.25, 0.35), OSEvent("mouse_move", 2.45, 1e17)]:
    describe.append({"event": asdict(e), "describe": e.describe()})

OUT.write_text(json.dumps({"module": "starling.act.events", "scroll_px_per_line": 40, "type_chunk": 20,
                           "cases": cases, "describe": describe}, ensure_ascii=False, indent=1, allow_nan=False) + "\n",
               encoding="utf-8")
print(OUT, len(cases))
