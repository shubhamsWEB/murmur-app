"""Records what starling/elements.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/elements.json: _clean_text (the test's cases, a sweep of every
code point, long and mixed texts), parse_table over valid and malformed payloads, ElementTable.lines / state_text / fits,
and ElementStore's synchronous half (put, receive, clear, for_frame) as scripted operation sequences. The store's
waiting (next_table, wait_for) is held by the ported tests instead.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/elements.py
"""

from __future__ import annotations

import json
import unicodedata
from pathlib import Path

from starling import elements as E

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/elements.json"

W, H = 128, 96
FIELD = dict(n=1, role="AXTextField", placeholder="Search", id="search-field", x=4, y=10, w=80, h=16)
SEARCH = dict(n=2, role="AXButton", title="Search", id="search-button", x=90, y=10, w=30, h=16)
SEND = dict(n=3, role="AXButton", title="Send", id="send-button", x=4, y=60, w=30, h=16)
RESULT = dict(n=4, role="AXStaticText", value="No search yet", id="result-label", x=4, y=34, w=80, h=14)


def payload(*els, table="t1", seq=17, size=(W, H)):
    return dict(table=table, frame_seq=seq, frame=list(size), elements=[dict(e) for e in els])


def table_out(t: E.ElementTable) -> dict:
    return {
        "table": t.table,
        "frame_seq": t.frame_seq,
        "width": t.width,
        "height": t.height,
        "elements": [[n, el] for n, el in t.elements.items()],
        "truncated": t.truncated,
    }


def err(e: Exception) -> dict:
    return {"error": type(e).__name__, "message": str(e)}


CLEAN = [
    None, 42, 4.5, True, [], {}, "", "    ", "  Café   検索  ✅  ", "Se​‍nd­",
    "⁦A⁩\tB\r\nC\x00D E F", "  " * 200 + "x" * 199 + "   next", "​" * 200 + "y" * 201,
    "plain", "a\nb\x00c" + "z" * 500, "x" * 199 + "é", "x" * 200, "x" * 201, " " + "x" * 200, "\x1c\x1d\x1e\x1fq",
    "\u0085q\u0085", "﻿BOM", "\U000e0001tag\U000e007f", "\U0001F600 smile", "àb", "­", "​",
    " ", "x y", "᠎", "؜", "z‎z", "　full　width　", "tab\tsep", "\x7fdel",
    "퟿", "private", "\U000F0000", "\U0010FFFF", "͸unassigned", "Ⅻ ǅ", "a  b   c", "\x0b\x0c",
]


def runs(codes: list[str]) -> list[list]:
    """[start, end, code] runs of one code per code point."""
    out, start = [], 0
    for i in range(1, len(codes) + 1):
        if i == len(codes) or codes[i] != codes[start]:
            out.append([start, i - 1, codes[start]])
            start = i
    return out


def sweep() -> list[list]:
    """_clean_text("a" + ch + "b") for every code point: d (dropped), s (a space), k (kept), - (surrogate)."""
    codes = []
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            codes.append("-")
            continue
        ch = chr(cp)
        got = E._clean_text("a" + ch + "b")
        codes.append("d" if got == "ab" else "s" if got == "a b" else "k" if got == "a" + ch + "b" else "?")
    assert "?" not in codes
    return runs(codes)


def check_sweep_categories(r: list[list]) -> None:
    # dropped = format characters; spaced = every other non-printable one
    for a, b, code in r:
        for cp in (a, b):
            ch = chr(cp)
            if code == "d":
                assert unicodedata.category(ch) == "Cf"
            elif code == "s":
                assert ch == " " or (not ch.isprintable() and unicodedata.category(ch) != "Cf")


def table_cases():
    off = dict(n=5, role="AXMenuBarItem", title="File", x=0, y=-30, w=30, h=20)
    noisy = dict(FIELD, title="a\nb\x00c" + "z" * 500)
    cases = [
        payload(FIELD, SEARCH, SEND, RESULT),
        payload(FIELD, off, RESULT),
        payload(noisy),
        dict(payload(FIELD), table=""),
        dict(payload(FIELD), frame=[0, 10]),
        dict(payload(FIELD), elements=[dict(FIELD, n="1")]),
        dict(payload(FIELD), elements=[FIELD, FIELD]),
        dict(payload(FIELD), elements=[dict(FIELD, n=i) for i in range(1, 400)]),
        dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 200)]),
        dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 151)]),
        dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 150)]),
        dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 301)]),
        dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 302)]),
        # Off-frame elements before the cap: the cap counts kept ones only.
        dict(payload(), elements=[dict(off, n=i) for i in range(1, 50)] + [dict(FIELD, n=i) for i in range(50, 250)]),
        # After the cap nothing is validated.
        dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 151)] + [dict(FIELD, n="bad")]),
        dict(payload(), elements=[dict(FIELD, n=i) for i in range(1, 151)] + ["not a dict"]),
        dict(payload(FIELD), truncated=True),
        dict(payload(FIELD), truncated=1),
        dict(payload(FIELD), truncated="yes"),
        dict(payload(FIELD), truncated=False),
        dict(payload(FIELD, SEARCH, SEND), elements=[dict(FIELD, enabled=True, value="Je"), SEARCH]),
        dict(payload(), elements=[dict(SEND, enabled=False), dict(SEARCH, enabled=0), dict(RESULT, enabled=None)]),
        dict(payload(), elements=[dict(FIELD, layer="menu"), dict(SEARCH, layer="window"), dict(SEND, layer=["menu"]),
                                  dict(RESULT, layer="sheet")]),
        dict(payload(), elements=[dict(FIELD, layer="popover", n=7), dict(SEARCH, layer="dialog", n=3)]),
        # Duplicate ids: only kept ones count.
        dict(payload(), elements=[dict(off, n=1), dict(FIELD, n=1)]),
        dict(payload(), elements=[dict(FIELD, n=1), dict(off, n=1)]),
        # Values that are not plain ints.
        dict(payload(), elements=[dict(FIELD, n=True)]),
        dict(payload(), elements=[dict(FIELD, n=1.0)]),
        dict(payload(), elements=[dict(FIELD, n=0)]),
        dict(payload(), elements=[dict(FIELD, n=-1)]),
        dict(payload(), elements=[dict(FIELD, n=2**31)]),
        dict(payload(), elements=[dict(FIELD, n=2**31 - 1)]),
        dict(payload(), elements=[dict(FIELD, x=2**31)]),
        dict(payload(), elements=[dict(FIELD, x=-(2**31))]),
        dict(payload(), elements=[dict(FIELD, x=True)]),
        dict(payload(), elements=[dict(FIELD, w=0)]),
        dict(payload(), elements=[dict(FIELD, h=-3)]),
        dict(payload(), elements=[dict(FIELD, x=-1, w=3)]),
        dict(payload(), elements=[dict(FIELD, x=-1, w=2)]),
        dict(payload(), elements=[dict(FIELD, x=127, w=1)]),
        dict(payload(), elements=[dict(FIELD, x=127, w=2)]),
        dict(payload(), elements=[dict(FIELD, x=128, w=1)]),
        dict(payload(), elements=[dict(FIELD, y=95, h=1)]),
        dict(payload(), elements=[dict(FIELD, y=95, h=3)]),
        dict(payload(), elements=[dict(FIELD, y=-1, h=3)]),
        dict(payload(), elements=[{k: v for k, v in FIELD.items() if k != "h"}]),
        dict(payload(), elements=[dict(FIELD, role="")]),
        dict(payload(), elements=[dict(FIELD, role="   ")]),
        dict(payload(), elements=[dict(FIELD, role=None)]),
        dict(payload(), elements=[dict(FIELD, role=7)]),
        dict(payload(), elements=[dict(FIELD, role="AX" + "Long" * 30)]),
        dict(payload(), elements=[dict(FIELD, role="AX​Button\nX")]),
        dict(payload(), elements=[dict(FIELD, title=5, label="", help="  tip  ", ancestor="Anc", dialog="Dlg\nText")]),
        dict(payload(), elements=[dict(FIELD, value="v" * 300, id=None, placeholder="​")]),
        dict(payload(), elements=[dict(FIELD, extra="ignored", n=9)]),
        dict(payload(), elements=[]),
        dict(payload(), elements=None),
        dict(payload(), elements="x"),
        dict(payload(), elements={"n": 1}),
        dict(payload(FIELD), table=None),
        dict(payload(FIELD), table=5),
        dict(payload(FIELD), table="x" * 64),
        dict(payload(FIELD), table="x" * 65),
        dict(payload(FIELD), table="t\n1"),
        dict(payload(FIELD), table="t​"),
        dict(payload(FIELD), table="表"),
        dict(payload(FIELD), frame_seq=-1),
        dict(payload(FIELD), frame_seq=0),
        dict(payload(FIELD), frame_seq=True),
        dict(payload(FIELD), frame_seq=1.0),
        dict(payload(FIELD), frame_seq=None),
        dict(payload(FIELD), frame_seq=2**31),
        dict(payload(FIELD), frame_seq=2**31 - 1),
        dict(payload(FIELD), frame=[128]),
        dict(payload(FIELD), frame=[128, 96, 1]),
        dict(payload(FIELD), frame=[128.0, 96]),
        dict(payload(FIELD), frame=[True, 96]),
        dict(payload(FIELD), frame=[1, 1]),
        dict(payload(FIELD), frame=[2**31, 96]),
        dict(payload(FIELD), frame="128x96"),
        {k: v for k, v in payload(FIELD).items() if k != "frame"},
        {k: v for k, v in payload(FIELD).items() if k != "table"},
        {},
        dict(payload(dict(FIELD, x=0, y=0, w=1, h=1)), frame=[1, 1]),
        dict(payload(dict(FIELD, x=0, y=0, w=3, h=3)), frame=[1, 1]),
        dict(payload(dict(FIELD, x=2**31 - 1, y=0, w=2**31 - 1, h=1))),
        dict(payload(dict(FIELD, x=-(2**31), w=2**31 - 1))),
    ]
    return cases


def run_tables():
    out = []
    for i, p in enumerate(table_cases()):
        try:
            t = E.parse_table(p)
            o = {"ok": table_out(t)}
        except ValueError as e:
            o = err(e)
        out.append({"payload": p, "o": o})
    return out


def lines_cases():
    t = E.parse_table(payload(FIELD, SEARCH, RESULT, dict(SEND, enabled=False)))
    many = E.parse_table(dict(payload(), elements=[dict(FIELD, n=i, x=i % 100, value=f"v{i}") for i in range(1, 60)]))
    odd = E.parse_table(dict(
        payload(),
        frame=[1000, 3],
        elements=[
            dict(n=1, role="AXButton", title="T" * 100, value="V" * 100, x=0, y=0, w=1, h=1),
            dict(n=2, role="AXButton", title="Same", value="Same", x=1, y=1, w=3, h=1, layer="menu"),
            dict(n=3, role="AXGroup", x=999, y=2, w=1, h=1),
            dict(n=4, role="AXTextField", value="only value", x=500, y=1, w=999, h=2, enabled=False, layer="sheet"),
            dict(n=5, role="AXCell", id="the-id", x=333, y=0, w=5, h=5),
            dict(n=6, role="AXButton", help='quote " and \\ back', x=10, y=1, w=1, h=1),
            dict(n=7, role="Button", ancestor="Parent only", x=11, y=1, w=1, h=1),
        ],
    ))
    one_px = E.parse_table(dict(payload(dict(FIELD, x=0, y=0, w=1, h=1)), frame=[1, 1]))
    tables = {"main": t, "many": many, "odd": odd, "one_px": one_px}
    res = []
    for name, tb in tables.items():
        row = {"name": name, "table": table_out(tb), "lines": {}, "state_text": {}, "fits": []}
        for space in ("pixels", "norm1000", "other"):
            for limit in (None, 0, 1, 3, 40, 150, 1000):
                key = f"{space}:{limit}"
                row["lines"][key] = tb.lines(space) if limit is None else tb.lines(space, limit)
        for limit in (None, 0, 1, 2, 40, 1000):
            row["state_text"][str(limit)] = tb.state_text() if limit is None else tb.state_text(limit)
        for w, h in ((tb.width, tb.height), (tb.width + 1, tb.height), (tb.width, tb.height - 1), (0, 0)):
            row["fits"].append([w, h, tb.fits(w, h)])
        res.append(row)
    return res


def store_scripts():
    """Each script: operations on one ElementStore and what it holds after each."""
    t1 = payload(FIELD, seq=4)
    t2 = payload(SEARCH, table="t2", seq=5)
    scripts = [
        [
            ["for_frame", W, H],
            ["receive", t1],
            ["for_frame", W, H],
            ["for_frame", 999, H],
            ["receive", t2],
            ["receive", dict(table="t2", frame_seq=8, frame=[W, H], unchanged=True)],
            ["receive", dict(table="old", frame_seq=12, frame=[W, H], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=6, frame=[W, H], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=9, frame=[W, 95], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=9.0, frame=[W, H], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=True, frame=[W, H], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=-4, frame=[W, H], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=10, frame=[W, H], unchanged=1)],
            ["receive", dict(table="t2", frame_seq=2**31, frame=[W, H], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=13, unchanged=True)],
            ["receive", dict(table="t2", frame_seq=14, frame=[128.0, 96.0], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=15, frame=[128, 96, 1], unchanged=True)],
            ["receive", dict(table="t2", frame_seq=16, frame="128x96", unchanged=True)],
            ["receive", dict(payload(FIELD), table="")],
            ["clear"],
            ["for_frame", W, H],
            ["receive", dict(table="t2", frame_seq=20, frame=[W, H], unchanged=True)],
            ["put", t1],
            ["for_frame", W, H],
        ],
        [
            ["receive", dict(table="t1", frame_seq=2, frame=[W, H], unchanged=True)],
            ["put", payload(FIELD, seq=1)],
            ["receive", dict(table="t1", frame_seq=2, frame=[W, H], unchanged=True)],
            ["receive", dict(payload(FIELD, SEARCH), table="t3", seq=1)],
            ["receive", dict(payload(FIELD), elements=[FIELD, FIELD])],
            ["for_frame", W, H],
        ],
        [
            ["put", dict(payload(dict(FIELD, x=0, y=0, w=1, h=1)), frame=[1, 1], seq=3)],
            ["receive", dict(table="t1", frame_seq=5, frame=[True, True], unchanged=True)],
            ["receive", dict(table="t1", frame_seq=6, frame=[1.0, True], unchanged=True)],
            ["receive", dict(table="t1", frame_seq=7, frame=[1, 1.5], unchanged=True)],
            ["for_frame", 1, 1],
            ["for_frame", True, 1],
        ],
    ]
    res = []
    for script in scripts:
        s = E.ElementStore()
        steps = []
        for op in script:
            o = None
            try:
                if op[0] == "for_frame":
                    t = s.for_frame(op[1], op[2])
                    o = None if t is None else t.table
                elif op[0] == "receive":
                    s.receive(op[1])
                elif op[0] == "put":
                    s.put(E.parse_table(op[1]))
                elif op[0] == "clear":
                    s.clear()
            except ValueError as e:
                o = err(e)
            latest = s.latest
            steps.append({
                "op": op,
                "o": o,
                "latest": None if latest is None else [latest.table, latest.frame_seq],
                "received": s.received,
            })
        res.append(steps)
    return res


def main() -> None:
    sw = sweep()
    check_sweep_categories(sw)
    data = {
        "recorded_from": "starling/elements.py @ e369e3ecf6733df6e6de389d2050f487c8f361cf (MIT), "
        f"Unicode {unicodedata.unidata_version}",
        "constants": {
            "MAX_ELEMENTS": E.MAX_ELEMENTS,
            "MAX_WIRE_ELEMENTS": E.MAX_WIRE_ELEMENTS,
            "MAX_TEXT": E.MAX_TEXT,
            "PROMPT_VALUE_CHARS": E.PROMPT_VALUE_CHARS,
            "TEXT_KEYS": list(E.TEXT_KEYS),
            "LAYERS": list(E.LAYERS),
            "ACTIONABLE": sorted(E.ACTIONABLE),
        },
        "clean_text": [[v, E._clean_text(v)] for v in CLEAN],
        "clean_sweep": sw,
        "parse_table": run_tables(),
        "tables": lines_cases(),
        "store": store_scripts(),
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
