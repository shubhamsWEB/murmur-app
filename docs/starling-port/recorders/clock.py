"""Records what starling/clock.py and starling/types.py (Starling @ e369e3e, MIT) do, for their Rust and Swift ports.
Writes shell/starling/clients/brain/agent/tests/fixtures/clock.json (ms, ActionTiming.clocks/format/to_dict over sweeps
of marks) and types.json (the dataclass defaults, Frame.b64/data_url/mime).

Run isolated, from outside the Starling checkout: .../starling-src/venv/bin/python -I docs/starling-port/recorders/clock.py
"""

from __future__ import annotations

import dataclasses
import json
from pathlib import Path

from starling.clock import CLOCKS, ActionTiming, ms
from starling.types import DisplayGeometry, Frame, Message, ToolSpec

FIX = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures"

pairs = [(None, 1.0), (1.0, None), (None, None), (0.0, 0.0), (1.0, 1.0004), (1.0, 1.00005), (1.0, 1.00015),
         (0.1, 0.3), (10.0, 9.5), (0.0, 123.456789), (1e6, 1e6 + 0.0123), (2.675, 2.6755), (0.0, 0.00025)]
ms_cases = [{"a": a, "b": b, "out": ms(a, b)} for a, b in pairs]
marks = ["frame_t", "request_t", "headers_t", "line_start_t", "line_done_t", "dispatched_t", "app_response_t", "feedback_t"]
timings = []
base = [1.0, 1.05, 1.3, 1.9, 1.95, 1.96, 2.4, 2.41]
variants = [base, [None] * 8, [1.0, 1.05, None, 1.9, 1.95, None, None, None], [0.5, 0.5004, 0.6, 0.60051, 0.7, 0.7, 0.71, 0.72],
            [None, 2.0, 2.1, 2.2, 2.3, 2.4, None, 2.6], [10.0, 9.0, 8.0, 7.0, 6.0, 5.0, 4.0, 3.0]]
for vals in variants:
    t = ActionTiming(3, 1, "click 10 10", **dict(zip(marks, vals)), extra={"verdict": "allow", "n": 2})
    timings.append({"marks": dict(zip(marks, vals)), "clocks": t.clocks(), "format": t.format(), "to_dict": t.to_dict()})
(FIX / "clock.json").write_text(json.dumps({"module": "starling.clock", "clocks": list(CLOCKS), "ms": ms_cases,
                                            "timings": timings}, indent=1) + "\n", encoding="utf-8")

frames = []
for jpeg in (b"", b"j", b"\xff\xd8\xff\xe0hello", bytes(range(256))):
    f = Frame(jpeg, 4, 2, 0.0)
    frames.append({"jpeg_hex": jpeg.hex(), "b64": f.b64(), "data_url": f.data_url(), "mime": f.mime})
types_ = {
    "module": "starling.types",
    "display_defaults": dataclasses.asdict(DisplayGeometry(0, 0.0, 0.0, 10.0, 10.0)),
    "frame_defaults": {k: v for k, v in dataclasses.asdict(Frame(b"", 1, 1, 0.0)).items() if k != "jpeg"},
    "message": dataclasses.asdict(Message("user", "hi")),
    "tool_spec": dataclasses.asdict(ToolSpec("n", "d")),
    "frames": frames,
}
(FIX / "types.json").write_text(json.dumps(types_, indent=1) + "\n", encoding="utf-8")
print(len(ms_cases), len(timings), len(frames))
