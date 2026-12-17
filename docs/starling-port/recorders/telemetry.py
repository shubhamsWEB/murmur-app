"""Records what starling/telemetry.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports. Writes
shell/starling/clients/brain/agent/tests/fixtures/telemetry.json: the lines Telemetry.event writes for sweeps of fields
(at fixed clock readings), and read_run over run files (hex bytes) with their records or the RunRecordError
(line, message, unterminated). Inputs from tests/test_replay.py, test_replay_bom.py, test_replay_tail.py and sweeps.

Run isolated, from outside the Starling checkout: .../starling-src/venv/bin/python -I docs/starling-port/recorders/telemetry.py
"""

from __future__ import annotations

import json
import tempfile
from pathlib import Path

from starling.telemetry import RunRecordError, Telemetry, read_run

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/telemetry.json"


class FixedClock:
    def __init__(self):
        self.t = 0.0

    def now(self):
        return self.t


events = [
    (0.0, "start", {}),
    (1.23456789, "turn", {"n": 1, "text": "typed secret", "ok": True, "none": None}),
    (2.00005, "frame", {"w": 1280, "h": 831, "diff": 1.5, "label": "screen 1 of 2 (cursor here)"}),
    (3.5, "unicode", {"text": "é 😀   \x01 \"q\" \\"}),
    (4.0, "nested", {"cmd": {"verb": "click", "args": {"x": 1, "y": 2}}, "list": [1, 2.0, "x", [], {}]}),
    (5.12345, "override", {"t": 99, "type": "other"}),
    (1e-5, "tiny", {"nan": float("nan"), "inf": float("inf"), "big": 12345678901234567890}),
    (123456.78915, "long", {"x": "y" * 50}),
]
lines = []
with tempfile.TemporaryDirectory() as d:
    clock = FixedClock()
    tele = Telemetry(Path(d) / "runs", clock, session_id="fixed")
    for t, typ, fields in events:
        clock.t = t
        tele.event(typ, **fields)
    tele.close()
    text = (Path(d) / "runs" / "fixed.jsonl").read_text(encoding="utf-8")
    written = text.splitlines()
for (t, typ, fields), line in zip(events, written):
    lines.append({"t": t, "type": typ, "fields": [[k, repr(v) if isinstance(v, float) and v != v or v in (float("inf"),) else v]
                                                    for k, v in fields.items()], "line": line})

runs = [
    b'{"t": 0.0, "type": "a"}\n{"t": 1.0, "type": "b", "x": 1}\n',
    b'\xef\xbb\xbf{"t": 0.0, "type": "a"}\n',
    b'{"t": 0.0, "type": "a"}\n\xef\xbb\xbf{"type": "b"}\n',
    b'{"t": 0.0, "type": "a"}\n{"t": 1.0, "type": "b"',
    b'{"t": 0.0, "type": "a"}\n{"t": 1.0, "type": "b"}',
    b'{"t": 0.0, "type": "a"}\n{"text": "\xc3',
    b'{"t": 0.0, "type": "a"}\n{"text": "\xff"}\n',
    b'{"t": 0.0, "type": "a"}\n{"text": "\xc3"}\n',
    b'\n\n  \n{"type": "a"}\n\r\n\t\n',
    b'{"type": 1}\n', b'[1, 2]\n', b'"x"\n', b'{"no": "type"}\n', b'not json\n', b'{"type": "a"} trailing\n',
    b'', b'\xef\xbb\xbf', b'{"type": "a", "type": "b"}\n', b'{"type": "a"}\r\n{"type": "b"}\r\n',
    b'{"type": "\\u00e9", "v": NaN}\n', b'{"type": "a"}\n\x0b\n{"type": "c"}',
]
reads = []
for raw in runs:
    with tempfile.TemporaryDirectory() as d:
        p = Path(d) / "run.jsonl"
        p.write_bytes(raw)
        try:
            recs = read_run(p)
            reads.append({"hex": raw.hex(), "records": [json.dumps(r) for r in recs]})
        except RunRecordError as e:
            reads.append({"hex": raw.hex(), "error": str(e), "unterminated": e.unterminated})

OUT.write_text(json.dumps({"module": "starling.telemetry", "events": lines, "read_run": reads}, ensure_ascii=False,
                          indent=1) + "\n", encoding="utf-8")
print(OUT, len(lines), len(reads))
