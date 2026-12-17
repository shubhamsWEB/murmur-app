"""Records what starling/safety/killswitch.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/safety_killswitch.json: sequences of on_escape(t) and
trigger(reason) calls on a KillSwitch(window_s), with what each returned and stopped/reason after it.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/safety_killswitch.py
"""

from __future__ import annotations

import json
from pathlib import Path

from starling.safety.killswitch import KillSwitch

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/safety_killswitch.json"

scripts = [
    (1.0, [10.0, 10.9]),
    (1.0, [10.0, 11.0]),
    (1.0, [10.0, 11.0000001]),
    (1.0, [1.0, 2.5, 3.2]),
    (1.0, [5.0, 4.9, 5.5]),
    (1.0, [5.0, 5.0]),
    (1.0, [0.0, 0.5, 0.6, 0.7]),
    (0.25, [0.0, 0.3, 0.5, 0.55]),
    (0.0, [1.0, 1.0, 2.0]),
    (2.0, [-3.0, -1.0, 100.0]),
    (1.0, ["trigger:first", 0.0, 0.1, "trigger:second"]),
    (1.0, [0.0, "trigger:stop", 0.5, 0.6]),
]
cases = []
for window, steps in scripts:
    ks = KillSwitch(window)
    out = []
    for s in steps:
        if isinstance(s, str):
            ks.trigger(s.split(":", 1)[1])
            out.append({"trigger": s.split(":", 1)[1], "stopped": ks.stopped, "reason": ks.reason})
        else:
            r = ks.on_escape(s)
            out.append({"esc": s, "out": r, "stopped": ks.stopped, "reason": ks.reason})
    cases.append({"window_s": window, "steps": out})

OUT.write_text(json.dumps({"module": "starling.safety.killswitch", "default_window_s": KillSwitch().window_s,
                           "cases": cases}, ensure_ascii=False, indent=1, allow_nan=False) + "\n", encoding="utf-8")
print(OUT, len(cases))
