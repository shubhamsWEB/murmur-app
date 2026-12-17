"""Records what starling/commands.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/commands.json. The line grammar itself (parse_line,
LineParser over thousands of lines, sessions and code point sweeps) is already in Starling's own fixture,
shell/starling/clients/brain/lines/tests/fixtures/lines_cases.json; this one holds what the brain's commands.py has
beyond it: its constants, quote and unquote, the element helpers (element_name ... describe_command), the 0-1000 grid,
format_command and grid_to_frame, parse_all, LineParser's refusals, coordinate_space and model_space.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/commands.py
"""

from __future__ import annotations

import json
import types
from pathlib import Path

import starling.act.keys as keys
import starling.platforms as platforms
from starling import commands as c
from starling import draw
from starling.elements import ElementTable

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/commands.json"


def host(windows: bool) -> None:
    """Read key names and the brain's own OS as on Windows or a Mac (tests/brain_host.py)."""
    keys.sys = types.SimpleNamespace(platform="win32" if windows else "darwin")
    platforms.local_platform = lambda: "windows" if windows else "macos"


def out(p):
    if p is None:
        return None
    if isinstance(p, c.Command):
        o = {"verb": p.verb, "args": p.args, "raw": p.raw, "index": p.index, "source": p.source}
    else:
        o = {"rejected": True, "raw": p.raw, "reason": p.reason, "index": p.index}
    return json.loads(json.dumps(o, ensure_ascii=False))


def err(e: Exception) -> dict:
    return {"error": type(e).__name__, "message": str(e)}


def sets():
    names = [
        "INK_VERBS", "VERBS", "ELEMENT_VERBS", "MUTATING", "POINTER", "RECT_VERBS", "SHOW_VERBS",
        "ELEMENT_REF_VERBS", "COORD_VERBS", "GUIDE_VERBS", "STRING_VERBS",
    ]
    o = {n: sorted(getattr(c, n)) for n in names}
    o["VERB_ALIASES"] = dict(sorted(c.VERB_ALIASES.items()))
    for n in [
        "MAX_STROKES_PER_TURN", "MAX_STROKE_POINTS", "MAX_WAIT_MS", "MIN_COPY_PX", "MAX_TYPE_CHARS",
        "MAX_POINT_CHARS", "MAX_OPEN_CHARS", "MAX_LABEL_CHARS", "MAX_ELEMENT_ID", "PIXELS", "NORM1000", "GRID",
    ]:
        o[n] = getattr(c, n)
    o["NAME_KEYS"] = list(c.NAME_KEYS)
    o["COORDINATE_SPACES"] = list(c.COORDINATE_SPACES)
    return o


TEXTS = [
    "", "a", "hello world", 'say "hi"', "it's", "back\\slash", "\\", '"', "'", "\n", "\t", "\r", "a\nb\tc\rd",
    'mixed "quotes" and \'singles\'', "\\n literal", "\\\\", "trailing\\", "Résumé 検索 ✅", "\x00\x1f\x7f",
    "​‍  ", "😀 emoji", '\\"', "  padded  ", "#1 hello", "a\\nb", " nbsp",
]

UNQUOTE = [
    '"abc"', "'abc'", '"a\\nb"', '"a\\tb"', '"a\\"b"', "'a\\'b'", '"a\\\\b"', '"a\\xb"', '"a\\', '"\\"',
    '""', "''", '"', "'", "abc", ' "padded" ', '"mixed\'', "'mixed\"", '"\\n\\t\\r"', '"tail\\"', "\t'x'\n",
    '"é\\é"', "  ", "", '"x"y"', " \"x\" ", " 'q'", '"\\u0041"',
]

ELEMENTS = [
    {"role": "AXTextField", "placeholder": "Search", "id": "search-field", "x": 4, "y": 10, "w": 80, "h": 16},
    {"role": "AXButton", "title": "Search", "id": "search-button", "x": 90, "y": 10, "w": 30, "h": 16},
    {"role": "AXButton", "title": "Send", "id": "send-button", "x": 4, "y": 60, "w": 30, "h": 16},
    {"role": "AXStaticText", "value": "No search yet", "id": "result-label", "x": 4, "y": 34, "w": 80, "h": 14},
    {"role": "AXButton", "title": "  ", "label": " Label ", "x": 0, "y": 0, "w": 1, "h": 1},
    {"role": "AXButton", "help": "Move to Trash"},
    {"role": "AXButton", "ancestor": "Message actions"},
    {"role": "AXButton", "ancestor": "  "},
    {"role": "AXButton", "ancestor": 5},
    {"role": "AXButton"},
    {"role": "AXGroup", "dialog": ' Delete "Report 12"? This cannot be undone. '},
    {"role": "AXGroup", "dialog": 12},
    {"role": "AXGroup", "dialog": ""},
    {"role": "button"},
    {"role": "AX"},
    {"role": "AXÉcran", "title": "É"},
    {"role": ""},
    {"role": None},
    {"role": 5},
    {"role": True},
    {"role": False},
    {"role": 0},
    {},
    {"title": "x" * 200},
    {"title": "y" * 79 + "é" * 3, "role": "AXLink"},
    {"title": 'Quote "me" \\ now\n', "role": "AXCell"},
    {"title": 7, "label": "Seven"},
    {"title": "Title", "label": "Label", "placeholder": "Ph", "help": "Help", "id": "Id"},
    {"label": "", "placeholder": " Ph "},
    {"id": "only-id", "ancestor": "Parent"},
    {"title": "​"},
    {"role": "AXCheckBox", "title": "Remember me", "dialog": "Sign in"},
    {"role": "AXMenuItem", "title": "Delete", "ancestor": "Edit", "dialog": None},
    {"role": "axbutton", "title": "lower ax"},
    {"role": "AXButton", "title": "⁦Send⁩"},
    {"role": "AXButton", "title": "Ⅻ ǅ ß İ"},
]

TABLES = [
    {"table": "t1", "items": {
        "1": {"role": "AXTextField", "placeholder": "Search", "id": "search-field", "x": 4, "y": 10, "w": 80, "h": 16},
        "2": {"role": "AXButton", "title": "Search", "id": "search-button", "x": 90, "y": 10, "w": 30, "h": 16},
        "3": {"role": "AXButton", "title": "Send", "id": "send-button", "x": 4, "y": 60, "w": 30, "h": 16},
        "4": {"role": "AXStaticText", "value": "No search yet", "id": "result-label", "x": 4, "y": 34, "w": 80, "h": 14},
        "5": {"role": "AXButton", "title": "Archive", "enabled": False, "x": 10, "y": 40, "w": 40, "h": 20},
        "6": {"role": "AXButton", "ancestor": "Message actions", "x": 1, "y": 1, "w": 2, "h": 2},
        "7": {"role": "AXGroup", "x": 0, "y": 0, "w": 100, "h": 90},
        "8": {"role": "AXButton", "title": "x" * 150, "x": 1, "y": 1, "w": 2, "h": 2},
    }},
    {"table": None, "items": {"1": {"role": "AXButton", "title": "Plain", "x": 0, "y": 0, "w": 9, "h": 9}}},
]


def elements_of(t):
    if t is None:
        return None
    items = {int(k): v for k, v in t["items"].items()}
    return items if t["table"] is None else ElementTable(t["table"], 0, 0, 0, items)


ELEMENT_LINES = [
    "press #1", "press #2", "click #3", "type #1 \"Jev\"", 'type #4 "x"', "focus #1", "focus #5", "press #5",
    "point #2", 'point #3 "Here"', "point #6", "point #7", "point #8", "press #6", "press #7", "box #2", 'box #3 "Send"',
    'step 2 #1 "Type"', 'answer #4 "Result"', "circle #2", "ellipse #3 red", "arrow #2", 'label #1 "Field"',
    'card #2 "Card"', "highlight #3", "press #9", "click 5 5", 'type "x"', "press return", "box 1 1 5 5",
    "point 3 3", 'point "Click Apply"', "clear", "scroll 1 1 0 3", "erase @a", "press #1 left", "type #1 Jev",
]


def element_cases():
    out_ = []
    for el in ELEMENTS:
        out_.append({
            "el": el,
            "name": c.element_name(el),
            "role": c.element_role(el),
            "describe": c.element_describe(el),
            "names": c.element_names(el),
            "dialog": c.element_dialog(el),
        })
    return out_


def command_cases():
    res = []
    for ti, t in enumerate(TABLES):
        e = elements_of(t)
        for line in ELEMENT_LINES:
            p = c.parse_line(line, width=100, height=90, elements=e)
            row = {"line": line, "t": ti, "o": out(p)}
            if isinstance(p, c.Command):
                el = c.command_element(p)
                row.update(
                    element=el,
                    element_text=c.element_text(p),
                    describe=c.describe_command(p),
                    summary=p.summary(),
                    as_written=p.as_written,
                )
            res.append(row)
    return res


def grid_cases():
    values = list(range(-3, 12)) + [99, 100, 101, 333, 499, 500, 501, 666, 998, 999, 1000, 1001, 1002, 5000, -1000]
    sizes = [1, 2, 3, 7, 10, 99, 100, 101, 128, 320, 576, 720, 799, 800, 831, 872, 1000, 1001, 1280, 1920, 2560, 3024]
    return {
        "to_px": [[v, s, c.grid_to_px(v, s)] for v in values for s in sizes],
        "len_to_px": [[v, s, c.grid_len_to_px(v, s)] for v in values for s in sizes],
    }


FORMAT_LINES = [
    "move 10 20", "double 3 4", "click 5 6", "click 5 6 right x2", "click 5 6 middle", "click 5 6 x3", "drag 1 2 3 4",
    "scroll 1 2 -3 4", "inspect 1 2 3 4", "highlight 1 2 3 4", "copy 1 2 30 40", 'point 3 4 "Here"', "point 3 4",
    "circle 10 10 5", "arrow 1 1 9 9", 'type "x"', "press cmd+t", 'say "ok"', "wait 5", "hold shift", "clear",
    'box 1 1 5 5 "x" @a red keep', "pen 1 1 2 2", "stroke 1 1 5 5", 'answer "hi"', "erase @a", "task add \"x\"",
    "release all", "hold mouse right", 'open "Safari"', 'note "n"', 'done "d"',
]

SIZES = [(1, 1), (2, 3), (100, 90), (320, 180), (872, 576), (1280, 831), (1001, 1001), (1000, 500), (7, 3000)]

GRID_LINES = FORMAT_LINES + [
    "click 1000 1000", "move 0 0", "drag 0 500 1000 500", "inspect 500 500 100 50", "inspect 999 999 1000 1000",
    "scroll 500 500 0 300", "click 500 500 right x2", "copy 0 0 8 8", "copy 990 990 1000 1000", 'point 1000 0 "edge"',
    "highlight 999 500 2 200", "circle 500 500 1000", "circle 0 0 1", "arrow 100 100 101 100", "line 100 100 101 100",
    "pen 100 100 300 200 -100 50", "marker 500 500 1 0 0 1", 'box 990 990 11 11 "Corner"', "ellipse 990 990 11 11",
    "erase 999 500 2 200", "stroke 0 0 500 500 1000 1000", 'step 1 500 500 "s"', 'answer 500 500 "x"',
    'label 0 1000 "l"', 'card 1000 1000 "c"', 'text 3 997 "t"', "pen 0 0" + " 1 1" * 12 + " -12 -12 @path keep",
]


def format_and_grid():
    fmt = []
    for line in FORMAT_LINES:
        p = c.parse_line(line, width=1001, height=1001)
        if isinstance(p, c.Command):
            fmt.append({"line": line, "o": out(p), "formatted": c.format_command(p)})
    grid = []
    for line in GRID_LINES:
        p = c.parse_line(line, width=c.GRID + 1, height=c.GRID + 1)
        if not isinstance(p, c.Command):
            continue
        for w, h in SIZES:
            grid.append({"line": line, "w": w, "h": h, "o": out(c.grid_to_frame(p, w, h))})
    return fmt, grid


PARSE_ALL = [
    ('```\nclick 1 2\npress return\n```\ndone "ok"', None, None, "pixels"),
    ("click 414 384 left\n", 872, 576, "norm1000"),
    ("click 414 384 left\n", 872, 576, "pixels"),
    ("click 1200 5\n", 1280, 831, "norm1000"),
    ("line 100 100 101 100\nclick 500 500", 320, 180, "norm1000"),
    ("pen 100 100 300 200 -100 50\nclick 500 500", 1, 1, "norm1000"),
    ("marker 500 500 1 0 0 1\nclick 500 500", 320, 180, "norm1000"),
    ('type "Jev"\n', 872, 576, "norm1000"),
    ("click 414 384\n", None, None, "pixels"),
    ("click 414 384\n", None, 576, "norm1000"),
    ("click 414 384\n", 872, None, "norm1000"),
    ("click 414 384\n", None, None, "norm1000"),
    ("click 414 384\n", 0, 576, "norm1000"),
    ("click 414 384\n", 872, 0, "norm1000"),
    ("click 414 384\n", -5, 576, "norm1000"),
    ("click 1 2\n", 10, 10, "percent"),
    ("click 1 2\n", 10, 10, "auto"),
    ("click 1 2\n", 10, 10, ""),
    ("click 1 2\n", 10, 10, "PIXELS"),
    ("I will click.\nclick 1 2\n- press cmd+l\n```text\ntype \"a\"\n```\nnot a command", 100, 100, "pixels"),
    ("drag 0 500 1000 500\ninspect 500 500 100 50\nscroll 500 500 0 300\nclick 500 500 right x2", 872, 576, "norm1000"),
    ("press #2\nclick 500 500\n", 128, 96, "norm1000"),
    ("", 10, 10, "pixels"),
    ("\n\n\n", 10, 10, "pixels"),
    ("click 1 2", 10, 10, "pixels"),
    ("```click 1 2```\n```\n", 10, 10, "pixels"),
]


def parse_all_cases():
    res = []
    for text, w, h, space in PARSE_ALL:
        for ti in (None, 0):
            try:
                o = [out(p) for p in c.parse_all(text, width=w, height=h, space=space, elements=elements_of(
                    None if ti is None else TABLES[ti]))]
            except ValueError as e:
                o = err(e)
            res.append({"text": text, "w": w, "h": h, "space": space, "t": ti, "o": o})
    return res


MISSING = "<missing>"


def coordinate_cases():
    res = []
    for attr in [MISSING, "pixels", "norm1000", "percent", None, "", 5, "NORM1000"]:
        prov = types.SimpleNamespace() if attr == MISSING else types.SimpleNamespace(coordinate_space=attr)
        for override in [None, "", "auto", "pixels", "norm1000", "percent", "AUTO", "Pixels"]:
            try:
                o = {"ok": c.coordinate_space(prov, override)}
            except ValueError as e:
                o = err(e)
            res.append({"attr": attr, "override": override, "o": o})
    return res


MODELS = [
    "gemini-3.1-flash-lite", "google/gemini-3.1-flash-lite", "anthropic/claude-haiku-5-5", "qwen2.5vl", "qwen2.5vl:7b",
    "qwen3-vl", "qwen3-vl:4b-instruct", "Qwen/Qwen3-VL-8B-Instruct-GGUF", "qwen/qwen3-vl-32b-instruct", "qwen3:4b",
    "Qwen3-VL/custom-pixel-model", "qwen3-vlx", "qwen3-vl-", "qwen3-vl:", "qwen3-vl\n", "a/b/qwen3-vl", "QWEN3-VL",
    "GEMINI", "my-gemini-tune", "", "deepseek-flash", "gpt-6-luna", "qwen3-vl\nfoo", "x/qwen3-vl/", "qwen3‐vl",
    "İqwen3-vl", "gemİni", "GEMİNİ", "qwen3-vl 4b",
]


def unquote_cases():
    return [[t, c._unquote(t), c._unterminated_quote(t)] for t in UNQUOTE]


def main() -> None:
    host(False)
    fmt, grid = format_and_grid()
    data = {
        "recorded_from": "starling/commands.py @ e369e3ecf6733df6e6de389d2050f487c8f361cf (MIT)",
        "constants": sets(),
        "quote": [[t, c.quote(t)] for t in TEXTS + UNQUOTE],
        "unquote": unquote_cases(),
        "elements": element_cases(),
        "tables": TABLES,
        "commands": command_cases(),
        "grid": grid_cases(),
        "format_command": fmt,
        "grid_to_frame": grid,
        "parse_all": parse_all_cases(),
        "coordinate_space": coordinate_cases(),
        "model_space": [[m, c.model_space(m)] for m in MODELS],
        "draw_verbs": sorted(draw.ALL_DRAW_VERBS),
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
