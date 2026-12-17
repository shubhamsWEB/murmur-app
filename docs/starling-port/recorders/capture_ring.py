"""Records what starling/capture/ring.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/capture_ring.json: shows_after over frames with and without
a `captured` time (numbers, bools, strings, null) and with or without the client's time; and FrameRing scripts of
push (with or without seq), latest(n), newest, changed_after(t), seq, changes and last_changed_t. The waiting itself
(wait_for, notify) is checked by the ports of tests/test_frame_notifications.py and test_frame_wait_budget.py.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/capture_ring.py
"""

from __future__ import annotations

import json
from pathlib import Path

from starling.capture.ring import FrameRing, shows_after
from starling.types import Frame

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/capture_ring.json"

shows = []
for ft in (9.9, 10.0, 10.5):
    for captured in (None, 1.4, 1.5, 1.6, 2, True, False, "1.6", [1.6]):
        for t, client_t in ((10.0, 1.5), (10.0, None), (9.0, 1.5), (11.0, 1.0)):
            meta = {} if captured is None else {"captured": captured}
            f = Frame(b"", 1, 1, ft, meta=meta)
            shows.append({"frame_t": ft, "meta": meta, "t": t, "client_t": client_t, "out": shows_after(f, t, client_t)})


def snap(ring):
    return {"seq": ring.seq, "changes": ring.changes, "last_changed_t": ring.last_changed_t,
            "frames": [[f.seq, f.t, f.changed] for f in ring.latest(1 << 16)],
            "newest": ring.newest().seq if ring.newest() else None}


scripts = []
for size, pushes in [
    (4, [(1.0, True, None), (2.0, False, None), (3.0, True, None), (4.0, True, 10), (5.0, False, None), (6.0, True, 3)]),
    (1, [(1.0, True, None), (2.0, True, None), (0.5, False, None)]),
    (0, [(1.0, True, None), (2.0, True, None)]),
    (8, [(t / 10, t % 3 == 0, None) for t in range(12)]),
]:
    ring = FrameRing(size)
    steps = []
    for t, changed, seq in pushes:
        f = ring.push(Frame(b"", 1, 1, t, changed=changed), seq=seq)
        steps.append({"push": [t, changed, seq], "pushed_seq": f.seq, "state": snap(ring),
                      "latest": {n: [x.seq for x in ring.latest(n)] for n in (-1, 0, 1, 2, 3, 100)},
                      "changed_after": {str(a): (ring.changed_after(a).seq if ring.changed_after(a) else None)
                                        for a in (-1.0, 0.0, 0.5, 1.0, 2.5, 100.0)}})
    scripts.append({"size": size, "steps": steps})

OUT.write_text(json.dumps({"module": "starling.capture.ring", "shows_after": shows, "scripts": scripts},
                          ensure_ascii=False, indent=1, allow_nan=False) + "\n", encoding="utf-8")
print(OUT, len(shows), len(scripts))
