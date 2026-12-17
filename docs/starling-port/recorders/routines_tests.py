"""Recorder for starling.tasks.routines (Starling @ e369e3e, MIT): every call the Python test suite makes into it.

Runs Starling's routine tests (and the server tests that save and replay routines) with tasks/routines.py
instrumented, and writes shell/starling/clients/brain/agent/tests/fixtures/routines_tests.json:

- `reads`: Step.read and Routine.read on each document the suite gave them: the payload read back, or the
  ValueError's message;
- `resolves`: Step.resolve on each step and live table: the command it rebuilt ({verb, args, raw}), None, or the
  ValueError's message;
- `recordings`: each Recording from creation to its last call: every acknowledge (the command and the element hit)
  with the steps and eligibility after it, and every candidate(status) with the routine it gave;
- `functions`: _public_line, _search_field, _word and _valid_goal on every input.

`env` holds STARLING_TEST_TOKEN when a test set it (redact() scrubs its value), so a replay can set it too.

Run with the venv's Python, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/routines_tests.py
"""

from __future__ import annotations

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MURMUR = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
REPO = "/tmp/claude-0/-home-claude/94c360b3-e83b-5458-8f9b-a9615e7f4cb9/scratchpad/starling-src/repo"
OUT = os.path.join(MURMUR, "shell/starling/clients/brain/agent/tests/fixtures/routines_tests.json")
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True  # no __pycache__ next to the recorders

from gate_codec import enc_cmd, key  # noqa: E402

from starling.commands import Command  # noqa: E402
from starling.tasks import routines as R  # noqa: E402

READS: dict[str, dict] = {}
RESOLVES: dict[str, dict] = {}
FUNCS: dict[str, dict] = {}
RECORDINGS: list[dict] = []


def env():
    v = os.environ.get("STARLING_TEST_TOKEN")
    return {"STARLING_TEST_TOKEN": v} if v else {}


def jsonable(v):
    try:
        json.dumps(v, allow_nan=False)
        return True
    except (TypeError, ValueError):
        return False


def put(table, rec):
    if jsonable(rec):
        table.setdefault(key(rec), rec)


def enc_table(t):
    return {"table": t.table, "frame_seq": t.frame_seq, "width": t.width, "height": t.height,
            "truncated": t.truncated, "elements": [[n, el] for n, el in t.elements.items()]}


def enc_step(s):
    return {"action": s.action, "role": s.role, "label": s.label, "word": s.word}


orig_step_read = R.Step.__dict__["read"].__func__
orig_routine_read = R.Routine.__dict__["read"].__func__
orig_resolve = R.Step.resolve
orig_init = R.Recording.__init__
orig_ack = R.Recording.acknowledge
orig_candidate = R.Recording.candidate


def step_read(cls, data, request):
    rec = {"kind": "step", "data": data, "request": request, "env": env()}
    try:
        s = orig_step_read(cls, data, request)
    except ValueError as exc:
        rec["error"] = str(exc)
        put(READS, rec)
        raise
    rec["out"] = enc_step(s)
    put(READS, rec)
    return s


def routine_read(cls, data):
    rec = {"kind": "routine", "data": data, "env": env()}
    try:
        r = orig_routine_read(cls, data)
    except ValueError as exc:
        rec["error"] = str(exc)
        put(READS, rec)
        raise
    rec["out"] = r.payload()
    put(READS, rec)
    return r


def resolve(self, table, request):
    rec = {"step": enc_step(self), "table": enc_table(table), "request": request, "env": env()}
    try:
        cmd = orig_resolve(self, table, request)
    except ValueError as exc:
        rec["error"] = str(exc)
        put(RESOLVES, rec)
        raise
    rec["out"] = None if cmd is None else enc_cmd(cmd)
    put(RESOLVES, rec)
    return cmd


def init(self, request, target, steps=None, eligible=True):
    orig_init(self, request, target, **({} if steps is None else {"steps": steps}), eligible=eligible)
    self._log = {"request": request, "target": target, "steps": [enc_step(s) for s in self.steps],
                 "eligible": eligible, "env": env(), "ops": []}
    RECORDINGS.append(self._log)


def acknowledge(self, cmd, hit=None):
    orig_ack(self, cmd, hit)
    log = getattr(self, "_log", None)
    if log is not None:
        log["ops"].append({"op": "acknowledge", "cmd": enc_cmd(cmd), "hit": hit,
                           "steps": [enc_step(s) for s in self.steps], "eligible": self.eligible})


def candidate(self, status):
    out = orig_candidate(self, status)
    log = getattr(self, "_log", None)
    if log is not None:
        log["ops"].append({"op": "candidate", "status": status, "out": None if out is None else out.payload()})
    return out


R.Step.read = classmethod(step_read)
R.Routine.read = classmethod(routine_read)
R.Step.resolve = resolve
R.Recording.__init__ = init
R.Recording.acknowledge = acknowledge
R.Recording.candidate = candidate


def fn(name, encode_out=lambda x: x):
    f = getattr(R, name)

    def wrapper(*args):
        rec = {"fn": name, "args": list(args), "env": env()}
        try:
            out = f(*args)
        except ValueError as exc:
            rec["error"] = str(exc)
            put(FUNCS, rec)
            raise
        rec["out"] = encode_out(out)
        put(FUNCS, rec)
        return out

    setattr(R, name, wrapper)


for name in ("_public_line", "_search_field", "_word", "_valid_goal"):
    fn(name)


def main(argv):
    import pytest

    tests = os.path.join(REPO, "tests")
    args = argv or [os.path.join(tests, n) for n in ("test_routines.py", "test_routine_steps.py",
                                                     "test_routine_replay_asks_again.py")]
    code = pytest.main(["-q", "-p", "no:cacheprovider", "--rootdir", REPO, *args])
    recs = [r for r in RECORDINGS if jsonable(r)]
    seen, recordings = set(), []
    for r in recs:
        k = key(r)
        if k not in seen:
            seen.add(k)
            recordings.append(r)
    doc = {
        "about": "Every call Starling's Python routine tests made into starling.tasks.routines, with what it returned. "
                 "Recorded by docs/starling-port/recorders/routines_tests.py from Starling @ e369e3e (MIT).",
        "python": sys.version.split()[0],
        "pytest_exit": int(code),
        "reads": sorted(READS.values(), key=key),
        "resolves": sorted(RESOLVES.values(), key=key),
        "recordings": recordings,
        "functions": sorted(FUNCS.values(), key=key),
    }
    with open(OUT, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
        fh.write("\n")
    print(f"wrote {OUT}: " + ", ".join(f"{k} {len(v)}" for k, v in doc.items() if isinstance(v, list))
          + f", pytest exit {int(code)}")


if __name__ == "__main__":
    main(sys.argv[1:])
