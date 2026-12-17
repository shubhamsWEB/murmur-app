"""Recorder for starling.tasks.routines (Starling @ e369e3e, MIT): sweeps beyond what the test suite feeds it.

Writes shell/starling/clients/brain/agent/tests/fixtures/routines_sweeps.json:

- `functions`: _public_line (strings of every kind, token shapes redact() scrubs, non-strings, three limits),
  _word (requests by index, including indexes that are not ints), _valid_goal and _search_field (element variety);
- `reads`: Step.read and Routine.read over valid documents and mutations of them;
- `resolves`: Step.resolve over steps and live tables (matches, duplicates, disabled, dialogs, truncated, secure);
- `recordings`: random acknowledge sequences (element and pixel commands, hits, typing the request's words or
  others, dictation, the step cap) with candidate(status) after each.

Run with the venv's Python, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/routines_sweeps.py
"""

from __future__ import annotations

import copy
import json
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MURMUR = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
OUT = os.path.join(MURMUR, "shell/starling/clients/brain/agent/tests/fixtures/routines_sweeps.json")
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True  # no __pycache__ next to the recorders

from gate_codec import enc_cmd  # noqa: E402

from starling.commands import Command, parse_line  # noqa: E402
from starling.elements import ACTIONABLE, parse_table  # noqa: E402
from starling.tasks import routines as R  # noqa: E402

rng = random.Random(20261216)
for name in list(os.environ):
    if name.endswith(("_API_KEY", "_KEY", "_TOKEN", "_SECRET")):
        del os.environ[name]  # the sweeps hold no configured secret (the ports read their own environment)


def safe(f, *args):
    try:
        return {"out": f(*args)}
    except ValueError as exc:
        return {"error": str(exc)}


STRINGS = [
    "", " ", "  \t", "x", "Search", "search for Jev", "FixtureApp", "Weekly report", "a" * 200, "a" * 201,
    "a" * 256, "a" * 257, "a" * 512, "a" * 513, "é" * 200, "é" * 201, "line\nbreak", "tab\there", "nul\x00",
    "zero​width", "bidi‮", "nbsp x", "　", "emoji 😀", "Ｆｕｌｌ", "日本語のテキスト", "قائمة",
    "sk-abcdefghijklmnopqrstuvwxyz0123456789", "Bearer abcdefghijkl", "https://user:pass@example.com/x",
    "token=abcdef1234567890abcdef", "ghp_abcdefghijklmnopqrstuvwxyz0123456789", "AKIAABCDEFGHIJKLMNOP",
    "password reset", "reset the password", "send the card number", "open the 2fa code", "search the web",
    "Mother's maiden name", "x" * 1000,
]
VALUES = STRINGS + [None, 0, 1, 3.5, True, False, [], ["x"], {"a": 1}]


def record_functions():
    out = []
    for v in VALUES:
        for limit in (200, 256, 512):
            out.append({"fn": "_public_line", "args": [v, limit], **safe(R._public_line, v, limit)})
    requests = ["search for Jev", "search  for\tJev ", "find café", "look up Ｊｅｖ", "search 2 things",
                "search for x", "search for " + "a" * 41, "search for " + "a" * 40, "search for password",
                "search for Сard", "open Notes and search for Jev", "", "Jev", "search for send", "find 日本",
                "find Αθήνα", "find naïve", "find Jev's", "find a-b"]
    indexes = [None, -1, 0, 1, 2, 3, 4, 5, 6, 12, True, False, 1.0, 3.0, "3", [3]]
    for req in requests:
        for i in indexes:
            out.append({"fn": "_word", "args": [req, i], **safe(R._word, req, i)})
    targets = ["FixtureApp", "", " ", "a" * 256, "a" * 257, "Notes\n", "Safari"]
    for req in requests + STRINGS[:20]:
        for t in targets:
            out.append({"fn": "_valid_goal", "args": [req, t], **safe(R._valid_goal, req, t)})
    for el in elements():
        out.append({"fn": "_search_field", "args": [el], **safe(R._search_field, el)})
    return out


def elements():
    out = []
    for role in ("AXSearchField", "AXTextField", "AXTextArea", "AXSecureTextField", "AXButton", "AXComboBox"):
        for title in ("Search", "Search the web", "Find", "Name", "SEARCH", "ſearch", "Research", "Notes",
                      "Password", "Search 2", "Recherche", "Поиск", "Suche"):
            for extra in ({}, {"placeholder": "Search"}, {"id": "search-field"}, {"subrole": "AXSecureTextField"},
                          {"dialog": "Find"}, {"help": "Delete"}, {"title": ""}):
                d = {"role": role, "title": title, **extra}
                out.append(d)
    rng.shuffle(out)
    return out[:400]


FIELD = dict(n=1, role="AXTextField", placeholder="Search", x=4, y=10, w=80, h=16)
SEARCHF = dict(n=4, role="AXSearchField", title="Search", x=4, y=30, w=80, h=16)
BUTTON = dict(n=2, role="AXButton", title="Search", x=90, y=10, w=30, h=16)
SEND = dict(BUTTON, n=3, title="Send", y=60)
LINK = dict(n=5, role="AXLink", title="Report 01", x=4, y=50, w=40, h=8)
CHECK = dict(n=6, role="AXCheckBox", title="Remember me", x=4, y=70, w=40, h=8)


def table(*els, seq=1, truncated=False):
    return parse_table(dict(table=f"table{seq}", frame_seq=seq, frame=[128, 96], elements=list(els),
                            truncated=truncated))


def enc_table(t):
    return {"table": t.table, "frame_seq": t.frame_seq, "width": t.width, "height": t.height,
            "truncated": t.truncated, "elements": [[n, el] for n, el in t.elements.items()]}


def enc_step(s):
    return {"action": s.action, "role": s.role, "label": s.label, "word": s.word}


def record_reads():
    out = []
    valid = [
        {"action": "plan"},
        {"action": "press", "role": "AXButton", "label": "Search"},
        {"action": "focus", "role": "AXTextField", "label": "Search"},
        {"action": "type", "role": "AXTextField", "label": "Search", "word": 3},
        {"action": "type", "role": "AXSearchField", "label": "Find", "word": 3},
        {"action": "plan", "role": "AXButton", "label": "Search"},
        {"action": "press", "role": "AXLink", "label": "Report 01"},
    ]
    changes = [{}, {"action": "open"}, {"action": "click"}, {"action": None}, {"role": "AXWindow"}, {"role": 5},
               {"role": "AXSecureTextField"}, {"label": ""}, {"label": " "}, {"label": "a" * 201},
               {"label": "Password"}, {"label": "Search\n"}, {"label": 7}, {"word": True}, {"word": 0},
               {"word": 9}, {"word": 1}, {"word": 2}, {"word": 3.0}, {"word": "3"}, {"word": None}, {"text": "x"},
               {"extra": 1}, {"label": "Search the web"}, {"label": "Find"}, {"label": "ſearch"}]
    requests = ["search for Jev", "search for password", "search for", "find Jev now"]
    for base in valid:
        for ch in changes:
            d = dict(base)
            d.update(ch)
            for req in requests:
                rec = {"kind": "step", "data": d, "request": req}
                try:
                    rec["out"] = enc_step(R.Step.read(d, req))
                except ValueError as exc:
                    rec["error"] = str(exc)
                out.append(rec)
    for d in ["plan", None, 3, [], {"action": "plan", "role": ""}]:
        rec = {"kind": "step", "data": d, "request": "x"}
        try:
            rec["out"] = enc_step(R.Step.read(d, "x"))
        except (ValueError, AttributeError) as exc:
            rec["error"] = str(exc) if isinstance(exc, ValueError) else "AttributeError"
        out.append(rec)
    good = {"request": "search for Jev", "target": "FixtureApp",
            "steps": [{"action": "type", "role": "AXTextField", "label": "Search", "word": 3},
                      {"action": "press", "role": "AXButton", "label": "Search"}]}
    routine_changes = [
        {}, {"request": "reset the password"}, {"request": ""}, {"target": ""}, {"target": 5}, {"steps": []},
        {"steps": [{"action": "plan"}] * 40}, {"steps": [{"action": "plan"}] * 41}, {"steps": "x"},
        {"extra": 1}, {"request": "search for synthetic"}, {"request": "a" * 513}, {"target": "a" * 257},
        {"steps": [{"action": "open", "role": "AXButton", "label": "x"}]}, {"request": "find Jev"},
    ]
    for ch in routine_changes:
        d = copy.deepcopy(good)
        d.update(ch)
        rec = {"kind": "routine", "data": d}
        try:
            rec["out"] = R.Routine.read(d).payload()
        except ValueError as exc:
            rec["error"] = str(exc)
        out.append(rec)
    for d in [None, [], {"request": "x", "target": "y"}]:
        rec = {"kind": "routine", "data": d}
        try:
            rec["out"] = R.Routine.read(d).payload()
        except ValueError as exc:
            rec["error"] = str(exc)
        out.append(rec)
    return out


def record_resolves():
    out = []
    steps = [R.Step("plan"), R.Step("plan", "AXButton", "Search"), R.Step("press", "AXButton", "Search"),
             R.Step("press", "AXButton", "Send"), R.Step("focus", "AXTextField", "Search"),
             R.Step("type", "AXTextField", "Search", 3), R.Step("type", "AXSearchField", "Search", 3),
             R.Step("type", "AXTextField", "Search", 9), R.Step("type", "AXTextField", "Search", None),
             R.Step("press", "AXLink", "Report 01"), R.Step("press", "AXCheckBox", "Remember me"),
             R.Step("type", "AXButton", "Search", 3), R.Step("focus", "AXSearchField", "Search")]
    tables = [
        table(), table(FIELD, BUTTON), table(dict(FIELD, n=8), dict(BUTTON, n=7, x=30), seq=2),
        table(BUTTON, dict(BUTTON, n=7)), table(dict(BUTTON, enabled=False)), table(dict(BUTTON, dialog="Changed")),
        table(BUTTON, truncated=True), table(dict(FIELD, role="AXSecureTextField"), BUTTON),
        table(dict(FIELD, placeholder="Password"), BUTTON), table(SEARCHF, SEND, LINK, CHECK),
        table(dict(FIELD, help="Account PIN")), table(dict(FIELD, dialog="Reset")), table(dict(BUTTON, title=" Search ")),
        table(dict(BUTTON, enabled=True), dict(SEND, enabled=None)), table(FIELD, dict(FIELD, n=9, y=40)),
    ]
    for s in steps:
        for t in tables:
            for req in ("search for Jev", "search for password", "find", "search for Jev and more"):
                rec = {"step": enc_step(s), "table": enc_table(t), "request": req}
                try:
                    cmd = s.resolve(t, req)
                    rec["out"] = None if cmd is None else enc_cmd(cmd)
                except ValueError as exc:
                    rec["error"] = str(exc)
                out.append(rec)
    return out


def command(line, *els):
    p = parse_line(line, width=128, height=96, elements=table(*els) if els else None)
    return p if isinstance(p, Command) else None


def record_recordings():
    out = []
    els = [FIELD, BUTTON, SEND, SEARCHF, LINK, CHECK, dict(BUTTON, n=7, title=""), dict(BUTTON, n=8, dialog="Delete?"),
           dict(FIELD, n=9, placeholder="Password"), dict(n=10, role="AXStaticText", title="Label", x=4, y=80, w=40, h=8)]
    lines = []
    for e in els:
        n = e["n"]
        lines += [(f"press #{n}", e), (f"focus #{n}", e)]
        for w in ("Jev", "for", "search", "unrequested", "Jev and", "x"):
            lines.append((f'type #{n} "{w}"', e))
    lines += [("click 92 11", None), ("click 5 80", None), ("click 92 11 right", None), ("double 94 14", None),
              ("scroll 94 14 0 -1", None), ("drag 94 14 110 90", None), ('type "Jev"', None), ("press ctrl+a", None),
              ("press return", None), ("hold cmd", None), ("release all", None), ("move 4 4", None),
              ('open "https://example.com"', None), ("wait 100", None), ('say "hi"', None), ("inspect 0 0 10 10", None)]
    hits = [None, BUTTON, SEND, FIELD, SEARCHF, dict(BUTTON, dialog="Sure?"), {}, dict(BUTTON, title=""),
            dict(n=1, role="AXGroup", title="Toolbar")]
    requests = ["search for Jev", "weekly report", "reset the password", "search for x", ""]
    good = [(f"press #{e['n']}", e) for e in (BUTTON, SEND, LINK, CHECK)] + [('type #1 "Jev"', FIELD),
                                                                              ('type #4 "Jev"', SEARCHF),
                                                                              ("click 92 11", None)]
    for i in range(900):
        req = rng.choice(requests) if i % 3 else "search for Jev"
        rec = R.Recording(req, rng.choice(["FixtureApp", "", "Notes"]))
        log = {"request": rec.request, "target": rec.target, "ops": []}
        n = rng.choice([1, 2, 3, 5, 8, 45])
        for _ in range(n):
            line, e = rng.choice(good if i % 3 == 0 and rng.random() < 0.8 else lines)
            cmd = command(line, e) if e else command(line)
            if cmd is None:
                continue
            if rng.random() < 0.05:
                cmd.args["dictation_id"] = "d1"
            hit = rng.choice(hits) if rng.random() < 0.5 else None
            rec.acknowledge(cmd, hit)
            log["ops"].append({"op": "acknowledge", "cmd": enc_cmd(cmd), "hit": hit,
                               "steps": [enc_step(s) for s in rec.steps], "eligible": rec.eligible})
        for status in ("done", "stopped"):
            c = rec.candidate(status)
            log["ops"].append({"op": "candidate", "status": status, "out": None if c is None else c.payload()})
        out.append(log)
    return out


def main():
    doc = {
        "about": "Sweeps of starling.tasks.routines recorded by docs/starling-port/recorders/routines_sweeps.py from "
                 "Starling @ e369e3e (MIT).",
        "python": sys.version.split()[0],
        "actionable": sorted(ACTIONABLE),
        "functions": record_functions(),
        "reads": record_reads(),
        "resolves": record_resolves(),
        "recordings": record_recordings(),
    }
    with open(OUT, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
        fh.write("\n")
    print(f"wrote {OUT}: " + ", ".join(f"{k} {len(v)}" for k, v in doc.items() if isinstance(v, list)))


if __name__ == "__main__":
    main()
