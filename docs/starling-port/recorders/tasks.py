"""Records what starling/tasks/__init__.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports. Writes
shell/starling/clients/brain/agent/tests/fixtures/tasks.json: scripts of TaskStore calls on a fresh store (in memory,
and a file in a fresh folder), with what each call returned and, after the script, the three tables without their time
columns. Also the SCHEMA text.

Run isolated, from outside the Starling checkout: .../starling-src/venv/bin/python -I docs/starling-port/recorders/tasks.py
"""

from __future__ import annotations

import json
import tempfile
from pathlib import Path

from starling.tasks import SCHEMA, Task, TaskStore

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/tasks.json"


def enc(v):
    if isinstance(v, Task):
        return {"id": v.id, "title": v.title, "status": v.status}
    if isinstance(v, (list, tuple)):
        return [enc(x) for x in v]
    return v


scripts = {
    "test_task_store": [["add", "first"], ["add", "second"], ["activate", 2], ["active"], ["get", 1], ["note", "remember x"],
                        ["notes", 2], ["done", 2], ["summary"], ["activate", 99]],
    "notes": [["add", "first"], ["add", "second"], ["note_for", 1, "first"]] + [["note_for", 2, str(i)] for i in range(15)]
             + [["note_for", None, "unassigned"], ["notes", 1], ["notes", 2], ["notes", 3], ["notes", None, 3],
                ["notes", None, 0], ["notes", 2, -1], ["note_targets_since", 0], ["note_targets_since", 15]],
    "summary": [["add", "finished"], ["add", "waiting"], ["add", "current", True], ["done", 1], ["summary"], ["done", 2],
                ["done", 3], ["summary"], ["list"], ["list", "done"], ["list", ""], ["recent", 2], ["recent", 0],
                ["recent", -1]],
    "activation": [["active"], ["add", "a"], ["add", "b", True], ["add", "c"], ["active"], ["list", "queued"],
                   ["done", 2], ["active"], ["add", "d"], ["active"], ["activate", 1], ["activate", 2], ["list"],
                   ["note", "to active"], ["done", 99], ["get", 0], ["note", "unassigned?"], ["notes", None, 10]],
    "unicode": [["add", "café 😀"], ["note", "é́ ñ"], ["add", ""], ["notes", 1], ["summary"], ["log", "custom", "text", 1],
                ["log", "other", "", None]],
}


def run(store, script):
    out = []
    for step in script:
        fn, *args = step
        r = getattr(store, fn)(*args)
        out.append({"call": step, "out": enc(r)})
    tables = {
        "tasks": store.db.execute("SELECT id, title, status FROM tasks ORDER BY id").fetchall(),
        "notes": store.db.execute("SELECT id, task_id, text FROM notes ORDER BY id").fetchall(),
        "history": store.db.execute("SELECT id, task_id, session, kind, text FROM history ORDER BY id").fetchall(),
    }
    return out, {k: [list(r) for r in v] for k, v in tables.items()}


cases = []
for name, script in scripts.items():
    for where in ("memory", "file"):
        if where == "memory":
            store = TaskStore(session="sess-1")
            steps, tables = run(store, script)
            store.close()
        else:
            with tempfile.TemporaryDirectory() as d:
                store = TaskStore(Path(d) / "sub" / "tasks.sqlite", session="sess-2")
                steps, tables = run(store, script)
                store.close()
        cases.append({"name": name, "where": where, "session": "sess-1" if where == "memory" else "sess-2",
                      "steps": steps, "tables": tables})

OUT.write_text(json.dumps({"module": "starling.tasks", "schema": SCHEMA, "cases": cases}, ensure_ascii=False, indent=1)
               + "\n", encoding="utf-8")
print(OUT, len(cases))
