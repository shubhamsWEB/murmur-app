"""Records what starling/platforms.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/platforms.json: PLATFORMS, PLATFORM_NAMES, and
local_platform / resolve_platform for a brain on each OS ("host": what sys.platform says there).

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/platforms.py
"""

from __future__ import annotations

import json
import types
from pathlib import Path

import starling.platforms as p

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/platforms.json"

cases = []
for host in ("darwin", "win32", "linux"):
    p.sys = types.SimpleNamespace(platform=host)
    for arg in (None, "macos", "windows", "linux", "", "MacOS", "darwin", "win32", " linux", "beos", "linux\n", "é"):
        try:
            cases.append({"host": host, "arg": arg, "out": p.resolve_platform(arg)})
        except ValueError as e:
            cases.append({"host": host, "arg": arg, "error": str(e)})
    cases.append({"host": host, "local_platform": p.local_platform()})

OUT.write_text(json.dumps({"module": "starling.platforms", "platforms": list(p.PLATFORMS),
                           "platform_names": [[k, v] for k, v in p.PLATFORM_NAMES.items()], "cases": cases},
                          ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
print(OUT, len(cases))
