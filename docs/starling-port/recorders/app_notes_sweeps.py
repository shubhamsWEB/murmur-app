"""Records what starling/app_notes.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/app_notes_sweeps.json:
- app_key over odd names, shown_name_hint over (app, running apps) cases;
- add() on an empty store with odd app names and notes (the stored result, or the AppNotesError text);
- scenarios: add / remove / clear / all / for_app steps on one store, each step's result (or error) and the notes
  file's text after it (None when there is no file);
- files: notes files written by hand (bytes, as hex), with all() (or the error, the file's path shown as {path}) and
  for_app() of a few names; one case puts a folder where the file should be.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/app_notes_sweeps.py
"""

from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path

from starling import app_notes as an  # noqa: E402

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/app_notes_sweeps.json"


def err(exc: BaseException, path: Path | None = None) -> dict:
    msg = str(exc)
    if path is not None:
        msg = msg.replace(str(path), "{path}")
    return {"error": type(exc).__name__, "message": msg}


def jsonable(v):
    if isinstance(v, tuple):
        return [jsonable(x) for x in v]
    if isinstance(v, list):
        return [jsonable(x) for x in v]
    if isinstance(v, dict):
        return [[k, jsonable(x)] for k, x in v.items()]  # keep the order
    return v


NAMES = [
    "Mail", " mail.app ", "MAIL.APP", "Mail.exe", "mail.app.exe", "mail.exe.app", "Code.EXE ", ".app", ".exe",
    "  ", "", "Mail .app", "Mail. app", "İstanbul", "ß", "Straße.App", " Mail ", " x.app", "Mailspring",
    "x.APP.app", "ǅungla", "ﬃ.app", "ΟΔΟΣ.app", "Σ", "app", ".APP.exe", "a.app\t", "\tb.exe\n", "　c.app　",
    "Ⅻ.app", "é.app", "​Mail", "Mail​", "Microsoft Word.exe", "Google Chrome.app",
]

HINTS = [
    ["Mail", [["Mail.app", "Courrier"]]],
    ["mail", [["Mail.app", "Mail"]]],
    ["Mail", [["Mail.app", "mail"]]],
    ["Mail", [["Notes.app", "Notes"], ["Mail.app", "Courrier"], ["Mail.app", "Post"]]],
    ["Mail.app", [["mail", "Courrier"]]],
    ["", [["Mail.app", "Courrier"]]],
    [".app", [[".app", "X"]]],
    ["Mail", []],
    ["Mail", [["Mailspring.app", "Mailspring"]]],
    ["Code", [["Code.exe", "Visual Studio Code"]]],
    ["  Safari ", [["Safari.app", "Safari "], ["Safari.app", "Navigateur"]]],
    ["Ö", [["ö.app", "Öffnen"]]],
]

LONG = "x" * 200
ADDS = [
    ["Mail", "Sign with 'Best, Sam'"],
    ["  Mail  ", "  padded note  "],
    ["", "note"],
    [" .app ", "note"],
    ["Mail", ""],
    ["Mail", "   "],
    ["Mail", "two\nlines"],
    ["Mail", "tab\there"],
    ["Mail", "nul\x00"],
    ["Mail", "del\x7f"],
    ["Mail", "zero​width"],
    ["Mail", "line sep"],
    ["Mail", "nbsp inside"],
    ["Mail", LONG],
    ["Mail", LONG + "y"],
    ["Mail", "  " + LONG + "  "],
    ["Mail", "😀" * 200],
    ["Mail", "😀" * 201],
    ["Mail", "quote \" and back\\slash"],
    ["Mail", "é combining"],
    ["a" * 256, "note"],
    ["a" * 257, "note"],
    [" " + "a" * 256 + " ", "note"],
    ["Ma\til", "note"],
    ["Ma​il", "note"],
    ["Courrier électronique", "Réponds en français"],
    ["日本語.app", "日本語で"],
]

SCENARIOS = [
    [
        ["add", "Mail", "first"], ["add", "mail.app", "second"], ["add", "MAIL", "first"], ["add", "Mail", "First"],
        ["all"], ["for_app", "mail.app"], ["for_app", "Mailspring"], ["for_app", None], ["for_app", ""],
        ["add", "Notes", "n1"], ["add", "Calendar", "c1"], ["remove", "MAIL.APP"], ["remove", "Mail"],
        ["remove", ""], ["remove", " .exe "], ["all"], ["remove", "notes"], ["remove", "Calendar"], ["all"],
        ["clear"], ["clear"],
    ],
    [["add", "App%d" % i, "line"] for i in range(11)]
    + [["add", "App0", "line"]]
    + [["add", "App0", "l%d" % i] for i in range(6)]
    + [["add", "app0.exe", "l9"], ["remove", "App3"], ["add", "App10", "line"], ["all"], ["clear"], ["all"]],
    [
        ["add", "Straße", "ß note"], ["add", "STRASSE", "ss note"], ["add", "straße.app", "again"],
        ["add", "Ω", "omega \"quoted\" \\ back"], ["add", "日本", "テスト"], ["all"], ["for_app", "straße"],
        ["remove", "日本.exe"], ["all"],
    ],
]


def run_step(store: an.AppNotes, step):
    op, *args = step
    try:
        if op == "add":
            out = store.add(*args)
        elif op == "remove":
            out = store.remove(*args)
        elif op == "clear":
            out = store.clear()
        elif op == "all":
            out = store.all()
        elif op == "for_app":
            out = store.for_app(*args)
        else:
            raise AssertionError(op)
        res = {"result": jsonable(out)}
    except an.AppNotesError as exc:
        res = err(exc, store.path)
    text = store.path.read_text(encoding="utf-8") if store.path.exists() else None
    return {"step": step, **res, "file": text}


def file_case(raw: bytes | None):
    """raw None: a folder where the notes file should be."""
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / an.FILE_NAME
        if raw is None:
            path.mkdir()
        else:
            path.write_bytes(raw)
        store = an.AppNotes(path)
        try:
            out = {"all": jsonable(store.all())}
        except an.AppNotesError as exc:
            out = {"all": err(exc, path)}
        except RecursionError as exc:  # not caught by app_notes: it leaves all() and for_app() as itself
            out = {"all": {"error": "RecursionError", "message": "maximum recursion depth exceeded"}}
        fa = {}
        for name in ["Mail", "mail.app", "Notes", "Ⅻ"]:
            try:
                fa[name] = jsonable(store.for_app(name))
            except RecursionError:
                fa[name] = {"error": "RecursionError"}
        out["for_app"] = fa
        return {"hex": None if raw is None else raw.hex(), **out}


def j(obj) -> bytes:
    return json.dumps(obj, ensure_ascii=False).encode()


FILES: list[bytes | None] = [
    j({"version": 1, "apps": {"Mail": ["a", "b"], "Notes": ["n"]}}),
    j({"apps": {"Mail": ["versionless"]}}),
    j({"version": 2, "apps": {"Mail": ["a"]}}),
    j({"version": "1", "apps": {"Mail": ["a"]}}),
    b'{"version": 1.0, "apps": {"Mail": ["a"]}}',
    b'{"version": true, "apps": {"Mail": ["a"]}}',
    b'{"version": null, "apps": {"Mail": ["a"]}}',
    b'{"version": 1000000000000000000000000000001, "apps": {"Mail": ["a"]}}',
    b'{"version": -0, "apps": {"Mail": ["a"]}}',
    b'{"version": 2, "version": 1, "apps": {"Mail": ["dup version, last wins"]}}',
    b'{"apps": ["Mail"]}',
    b'{"apps": null}',
    b'{"version": 1}',
    b'["apps"]',
    b'"apps"',
    b"",
    b"   \n\t ",
    b"{",
    b'{"apps": {"Mail": ["a",]}}',
    b'{"apps": {"Mail": ["a"]}} x',
    b'{"apps": {"Mail": ["a"]}, "n": NaN, "i": Infinity, "m": -Infinity}',
    b'{"apps": {"Mail": ["a"]}, "big": 1e400, "small": -1e400}',
    b'\xef\xbb\xbf{"apps": {"Mail": ["bom"]}}',
    b'\xff{"apps": {}}',
    b'{"apps": {"Mail": ["\xe2\x82"]}}',
    b'{"apps": {"Mail": ["a"]}}\xe2\x82',
    b'{"apps": {"Mail": ["\xe2\x41"]}}',
    b'{"apps": {"Mail": ["\xf0\x9f\x98\x41"]}}',
    b'{"apps": {"Mail": ["\xc0\x80"]}}',
    b'{"apps": {"Mail": ["\xed\xa0\x80"]}}',
    b'{"apps": {"Mail": ["\xf4\x90\x80\x80"]}}',
    b'{"apps": {"Mail": ["\x80"]}}',
    b'{\r\n  "apps": {\r\n    "Mail": ["crlf"]\r\n  }\r\n}\r\n',
    b'{\r\n  "apps": {\r\n    x\r\n  }\r\n}\r\n',
    b'{\r  "apps": {\r    x\r  }\r}\r',
    b'{\n  "apps": {\n    "Mail": ["a"]\n  },\n}\n',
    b'{"apps": {"Mail": ["tab\tinside"]}}',
    b'{"apps": {"Mail": ["a"], "Notes": ["n"], "Mail": ["b"]}}',
    b'{"apps": {"Mail": ["a"], " Mail ": ["spaced"], "mail.app": ["bundle"]}}',
    j({"apps": {f"App{i}": ["x"] for i in range(12)}}),
    j({"apps": {**{f"Bad\n{i}": ["x"] for i in range(3)}, **{f"App{i}": ["x"] for i in range(12)}}}),
    j({"apps": {"Empty": [], "Blank": ["", "  "], "NotList": "x", "Dict": {"a": 1}, "Mail": ["ok"]}}),
    j({"apps": {"Mail": [1, None, True, ["x"], {"a": 1}, "  kept  ", "two\nlines", "x" * 201, "x" * 200]}}),
    j({"apps": {"Mail": ["1", "2", "3", "4", "5", "6", "7"]}}),
    j({"apps": {"Mail": ["dup", "dup", "Dup"]}}),
    j({"apps": {"a" * 257: ["long name"], "b" * 256: ["ok name"], "": ["empty"], " .app ": ["no key"]}}),
    j({"apps": {"Ma​il": ["zero width"], "Ⅻ": ["roman"], "Mail\x7f": ["del"]}}),
    b'{"apps": {"Mail": ["\\u00e9\\u0301", "\\ud83d\\ude00", "\\u2028"]}}',
    b'{"apps": {"Mail": ["lone \\ud800 surrogate", "ok"]}}',
    b'{"apps": {"Mail": ["a"]}, "extra": {"deep": [[[[[[1]]]]]]}}',
    b'{"apps": {"Mail": ["a"]}, "x": ' + b"[" * 100000 + b"]" * 100000 + b"}",
    b'{"apps": {"Mail": ["a"]}, "x": 01}',
    b'{"apps": {"Mail": ["a"]}, "x": "\x01"}',
    b"{'apps': {}}",
    None,
]


def main() -> None:
    out: dict = {}
    out["app_key"] = [[n, an.app_key(n)] for n in NAMES]
    out["shown_name_hint"] = [[a, r, an.shown_name_hint(a, [tuple(p) for p in r])] for a, r in HINTS]
    adds = []
    for app, line in ADDS:
        with tempfile.TemporaryDirectory() as d:
            store = an.AppNotes(Path(d) / "sub" / an.FILE_NAME)
            adds.append(run_step(store, ["add", app, line]))
    out["add"] = adds
    scen = []
    for steps in SCENARIOS:
        with tempfile.TemporaryDirectory() as d:
            store = an.AppNotes(Path(d) / an.FILE_NAME)
            scen.append([run_step(store, s) for s in steps])
    out["scenarios"] = scen
    out["files"] = [file_case(raw) for raw in FILES]
    OUT.write_text(json.dumps(out, ensure_ascii=True, indent=1) + "\n", encoding="utf-8")
    print("wrote", OUT, os.path.getsize(OUT), "bytes")


if __name__ == "__main__":
    main()
