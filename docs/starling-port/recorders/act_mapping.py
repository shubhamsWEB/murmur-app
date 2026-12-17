"""Records what starling/act/mapping.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/act_mapping.json: Mapping.for_frame over frames with and
without a display, and to_global, to_shot and scale_delta over sweeps of points (inside, edges, outside, fractions,
negative origins, Retina and odd scales).

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/act_mapping.py
"""

from __future__ import annotations

import json
from dataclasses import asdict
from pathlib import Path

from starling.act.mapping import Mapping
from starling.types import DisplayGeometry, Frame

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/act_mapping.json"

mappings = [
    Mapping(1280, 831, 0, 0, 1512, 982),
    Mapping(1280, 720, -1920, -200, 1920, 1080),
    Mapping(1280, 800, 0, 0, 1440, 900),
    Mapping(500, 250, 100, 50, 1000, 500, 7),
    Mapping(1, 1, 0, 0, 1, 1),
    Mapping(3, 7, 0.5, -0.25, 10.3, 3.3),
    Mapping(1920, 1080, 2560, 0, 1920, 1080, 3),
    Mapping(1280, 853, -1512.5, 333.25, 1512.5, 1007.75),
]
xs = [-5, -0.0001, 0, 0.25, 0.4, 0.5, 1, 2.675, 10, 100.25, 249.5, 415, 639.5, 640, 719, 830, 1279, 1279.9, 1280,
      5000, 1e9, -1e9]
cases = []
for m in mappings:
    to_global = [[x, y, list(m.to_global(x, y))] for x in xs for y in xs[::3]]
    gpts = [(gx, gy) for gx in (-1921, -1920, -1919.5, -0.1, 0, 0.6, 99.9, 100, 755.5, 1511.9, 1512, 2559, 2560, 4479.9,
                                4480, 1e6) for gy in (-201, -200, 0, 0.6, 49.9, 50, 491, 549.9, 550, 879.9, 880, 981.9, 982, 1080)]
    to_shot = [[gx, gy, (list(r) if (r := m.to_shot(gx, gy)) is not None else None)] for gx, gy in gpts]
    deltas = [[dx, dy, list(m.scale_delta(dx, dy))] for dx in (-400, -1, 0, 1, 3, 40, 400.5) for dy in (-40, 0, 7, 400)]
    cases.append({"mapping": asdict(m), "to_global": to_global, "to_shot": to_shot, "scale_delta": deltas})

frames = [
    Frame(b"", 500, 250, 0.0, display=DisplayGeometry(7, 100, 50, 1000, 500, 2.0)),
    Frame(b"", 1280, 831, 0.0, display=DisplayGeometry(1, 0, 0, 1512, 982)),
    Frame(b"", 1280, 720, 0.0),
    Frame(b"", 3, 2, 1.0, display=DisplayGeometry(9, -1920.5, -0.5, 1920, 1080, 1.0, False)),
]
for_frame = []
for f in frames:
    m = Mapping.for_frame(f)
    for_frame.append({"width": f.width, "height": f.height, "display": asdict(f.display) if f.display else None,
                      "mapping": asdict(m), "center": list(m.to_global(f.width / 2, f.height / 2))})

OUT.write_text(json.dumps({"module": "starling.act.mapping", "cases": cases, "for_frame": for_frame},
                          ensure_ascii=False, indent=1, allow_nan=False) + "\n", encoding="utf-8")
print(OUT, len(cases))
