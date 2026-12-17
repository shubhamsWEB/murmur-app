"""Records what starling/draw.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/draw.json: the constants, tokens(), asks_for_secret and
strip_links beyond the texts of Starling's own lines fixture, draw lines through commands.parse_line (generated from
every verb, number count, element, text and option), format_line / base_verb / is_legacy / text_of on what they parse,
to_frame on the 0-1000 grid at many frame sizes, DrawBudget scripts and feedback_line.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/draw.py
"""

from __future__ import annotations

import itertools
import json
import types
from pathlib import Path

import starling.act.keys as keys
import starling.platforms as platforms
from starling import commands as c
from starling import draw as d
from starling.elements import ElementTable

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/draw.json"

W, H = 128, 96


def host_mac() -> None:
    keys.sys = types.SimpleNamespace(platform="darwin")
    platforms.local_platform = lambda: "macos"


def out(p):
    if p is None:
        return None
    if isinstance(p, c.Command):
        o = {"verb": p.verb, "args": p.args, "raw": p.raw, "index": p.index, "source": p.source}
    else:
        o = {"rejected": True, "raw": p.raw, "reason": p.reason, "index": p.index}
    return json.loads(json.dumps(o, ensure_ascii=False))


TABLE = {
    "table": "t1",
    "items": {
        "1": {"role": "AXTextField", "placeholder": "Search", "x": 4, "y": 10, "w": 80, "h": 16},
        "2": {"role": "AXButton", "title": "Search", "x": 90, "y": 10, "w": 30, "h": 16},
        "3": {"role": "AXButton", "title": "Send", "enabled": False, "x": 4, "y": 60, "w": 30, "h": 16},
    },
}


def table():
    return ElementTable(TABLE["table"], 0, W, H, {int(k): v for k, v in TABLE["items"].items()})


def constants():
    o = {
        "SHAPES": list(d.SHAPES),
        "DRAW_VERBS": sorted(d.DRAW_VERBS),
        "DRAW_ALIASES": dict(sorted(d.DRAW_ALIASES.items())),
        "ELEMENT_SHAPES": sorted(d.ELEMENT_SHAPES),
        "ELEMENT_DRAW_VERBS": sorted(d.ELEMENT_DRAW_VERBS),
        "ALL_DRAW_VERBS": sorted(d.ALL_DRAW_VERBS),
        "LEGACY_KEYS": {k: sorted(v) for k, v in sorted(d.LEGACY_KEYS.items())},
        "COLORS": list(d.COLORS),
        "REFUSED_ICONS": list(d.REFUSED_ICONS),
        "SPEED_PRESETS": dict(d.SPEED_PRESETS),
        "EVENT_KINDS": list(d.EVENT_KINDS),
        "LABELED": sorted(d.LABELED),
        "NEEDS_TEXT": sorted(d.NEEDS_TEXT),
        "WIDTHS": sorted(d.WIDTHS),
        "ICONS": sorted(d.ICONS),
        "PACED": sorted(d.PACED),
    }
    for n in ["MAX_LABEL", "MAX_TEXT", "MAX_CARD", "MAX_ANSWER", "MAX_STROKE_POINTS", "MAX_INK_MOVES", "MAX_STEP",
              "MAX_WIDTH", "MIN_SPEED", "MAX_SPEED", "MIN_ALPHA"]:
        o[n] = getattr(d, n)
    return o


TOKENS = [
    "", " ", "1 2 3", "1,2,,3", ' "a b" c', "'a b' c", '"unterminated', "'x", '"a\\"b" c', "'a\\'b'", '"a\\\\" b',
    '"a\\', '"a\\\nb"', '"a\nb"', "x y z", "a,b\tc\nd", '"a"b"c"', "a\"b", "a'b", '@id color=red keep',
    '"x" @a', ",,,", "  ,  ", '"é" é', "\x1c1\x1d2", '"\\n"', "''", '""', '"', "'", "a​b", '"a"\'b\'',
]

SECRET = [
    "Enter your password", "Please type the verification code we sent", "Confirm your Apple ID passcode here",
    "What is your PIN?", "Re-enter password", "Paste the 2FA code", "Password", "Open Settings > Passwords",
    "The code is in the README", "what's the pin", "WHAT IS YOUR PASSWORD", "enter the one-time code",
    "enter the one time code", "enter the security codes", "read out the sms code", "say your login code now",
    "enter. password", "enter\npassword", "enter " + "x" * 30 + " password", "enter " + "x" * 31 + " password",
    "entering password", "enter passwords", "enter pins", "enter pinpoint", "type your İd password",
    "type your password", "tYpE thE pAsSwOrD", "send the authentication code", "give me the passphrase",
    "share your passcodes", "tell me the pin.", "submit the code", "submit the login code", "reenter password",
    "re-enter the password", "re–enter password", "what is the 2fa code", "provide sms code", "input your pin",
    "write the PIN", "confirm pin", "whats your pin", "what's your password", "what’s your password",
    "Enter ſecurity code", "enter the paſsword", "entİr pin", "enter the pın", "type password",
    "type password", "type_password", "1type password", "type passwordx", "type password2", "type pin1",
]

LINKS = [
    "no [link] here (ok)", "Open [the docs](https://evil.example/x) or <https://evil.example/y> now",
    "See [here](javascript:alert(1)", "[a](b)[c](d)", "[](x)", "[x]()", "[x](y\nz)", "[x\n](y)", "<a:b>", "<1a:b>",
    "<a b:c>", "<a:b c>", "<a+b.c-d:e>", "<mailto:x@y.z>", "[nested [x]](y)", "[x](y) <z:w>", "<>", "[]()",
    "<https://x>>", "[[x]](y)", "[x](y))", "<a:>", "<A:B>", "<é:x>", "[x](<y:z>)",
]

NUMS = {
    0: [""],
    1: ["5"],
    2: ["5 5", "200 5", "-1 5", "5.5 5.5"],
    3: ["64 48 12", "64 48 200", "64 48 0", "1 1 1"],
    4: ["1 1 5 5", "100 90 50 20", "1 1 0 5", "0 0 50 50", "10 80 40 18", "1 1 1 1", "120 10 50 0", "1 1 200 1"],
    6: ["1 1 20 20 40 5", "10 10 20 0 0 20"],
}
EXTRA_NUMS = [
    "pen 120 10 50 0", "stroke 1 1", "pen 1 1 " + "1 0 " * 65, "pen 1 1 " + "1 0 " * 64, "stroke " + "1 1 " * 48,
    "stroke " + "1 1 " * 49, "marker 1 1 3 0", "pen 1 1 2 2 3", "highlighter 5 5 40 0", "polyline 1 1 2 2",
]
TEXTS = ['', '"Save"', '"Then this"', '""', '"x\\ny"', '"' + "x" * 121 + '"', '"' + "x" * 120 + '"', '"Enter your password"',
         '"[a](b)"', "'single'", '"open', '"a​b"', '"a\x00b"', '"tab\\there"']
OPTIONS = ['', "@s", "id=s", "@no!", "color=red", "colour=Blue", "RED", "color=#ff3b30cc", "color=#ff000010",
           "color=#FF0000", "color=chartreuse", "keep", "keep=1", "straight", "icon=star.fill", "icon=apple.logo",
           "icon=Star", "width=6", "width=30", "width=2.5", "speed=slow", "speed=9", "speed=4000", "frobnicate",
           "@s keep red", "id=", "@", "@" + "a" * 25, "@" + "a" * 24]
VERBS = ["box", "rect", "highlight", "circle", "ellipse", "oval", "line", "arrow", "stroke", "step", "badge", "label",
         "card", "callout", "text", "pen", "marker", "erase", "eraser", "answer", "clear"]
PROSE = ["Step 1: open settings", "Label the field", "Line 3 of the file", "Text me later", "Answer the question",
         "Erase the field", "Box it up", "Pen the note", "clear the field first", "Clear", "clear", "ink clear",
         "Ink box 1 1 5 5", "ink box 1 1 5 5", "ink nothing", "ink", "INK BOX 1 1 5 5", "answer: the menu",
         "answer The menu is at the top", "Answer The menu", "answer: \"quoted\"", "answer :", "answer : x",
         'answer #2 "That one"', 'answer 5 5 "x"', "answer 5 \"x\"", 'answer "## Steps\\n1. Open\\n2. Click"',
         "answer the search is at the top", "ink box 1 1 5 5", 'card 30 30 "Line one\\nLine two"',
         'step 3 #1 "Type"', "step #1", "step 2 #2", "step 0 5 5", "step 100 5 5", "step x 5 5", "erase @s",
         "erase 0 0 10 10", "erase 1 1 5 5 @x", "erase", "erase @s @t", "erase @s red", "box #9", "line #1",
         "box #1", "circle #3", "pen #1", "label #1 \"Field\"", "text #1 \"x\"", "arrow #2 \"Go\" straight",
         "box 1 1 5 5 \"x\" \"y\"", "label 5 5 \"x\" \"y\"", "box \"x\"", "label \"x\"", "card #2 \"a\"",
         "step 5 5 5 \"s\" icon=star.fill", "label 5 5 \"x\" width=3", "line 0 0 5 5 icon=x", "box 1 1 5 5 straight",
         'box 1 1 5 5 "x" @a color=red icon=x', "erase @s keep", "erase 1 1 5 5 red", "box 127 95 1 1",
         "box 127 95 2 1", "circle 64 48 128", "circle 64 48 129", "line 0 0 127 95", "line 0 0 128 95",
         "pen 0 0 127 95 -127 -95", "card 5 5 \"" + "x" * 600 + "\"", "card 5 5 \"" + "x" * 601 + "\"",
         'answer "' + "x" * 4000 + '"', 'answer "' + "x" * 4001 + '"', 'card 5 5 "  padded  "', 'card 5 5 "   "',
         'answer "a\tb"', 'answer "a\x01b"', 'card 5 5 "[x](y) and <a:b>"', 'label 5 5 "  a   b  "',
         'text 5 5 "' + "y" * 121 + '"', 'box 1 1 5 5 "' + "z" * 121 + '"', "box 1 1 5 5, \"x\", red",
         "box(1, 1, 5, 5)", "- box 1 1 5 5", "1. box 1 1 5 5", "`box 1 1 5 5`", "box 1 1 5 5;", "Box 1 1 5 5",
         "BOX 1 1 5 5", "box 1e3 1 5 5", "box ٣ ٣ ٥ ٥", "box 1 1 5 5 @a​", "box 1 1 5 5 color=#ff3b30CC"]


def generated_lines():
    """Every verb with every number shape, then each text alone and each option alone (with a text when the verb
    needs one), so every branch of parse is reached without the full product."""
    lines = []
    for verb in VERBS:
        for n, shapes in NUMS.items():
            for nums in shapes:
                for text in TEXTS:
                    lines.append(" ".join(x for x in (verb, nums, text) if x))
                for opt in OPTIONS:
                    for text in ("", '"Save"'):
                        lines.append(" ".join(x for x in (verb, nums, text, opt) if x))
        for text in TEXTS[:4]:
            for opt in OPTIONS[:6]:
                lines.append(" ".join(x for x in (verb, "#2", text, opt) if x))
                lines.append(" ".join(x for x in (verb, "1 #2", text, opt) if x))
    return lines + EXTRA_NUMS + PROSE


def parse_cases():
    t = table()
    res = []
    seen = set()
    for line in generated_lines():
        if line in seen:
            continue
        seen.add(line)
        first = None
        for size, el in (((W, H), True), ((None, None), False)):
            p = c.parse_line(line, width=size[0], height=size[1], elements=t if el else None)
            if first is not None and out(p) == first:
                continue  # unsized and without the table it reads the same: recorded once
            first = out(p)
            row = {"l": line, "sized": size[0] is not None, "o": out(p)}
            if isinstance(p, c.Command) and p.verb in d.ALL_DRAW_VERBS:
                row["format"] = d.format_line(p)
                row["base"] = d.base_verb(p.verb)
                row["legacy"] = d.is_legacy(p)
                row["text_of"] = d.text_of(p)
            res.append(row)
    return res


GRID_LINES = [
    "pen 900 500 100 0 -1000 0", "marker 500 900 0 100 0 -1000", 'box 990 990 11 11 "Corner"', "highlight 999 500 2 200",
    "ellipse 990 990 11 11", "erase 999 500 2 200", "line 100 100 101 100", "arrow 100 100 101 100",
    "pen 100 100 300 200 -100 50", "marker 500 500 1 0 0 1", "pen 0 0" + " 1 1" * 12 + " -12 -12 @path keep",
    "stroke " + " ".join(f"{n} {n}" for n in range(13)) + " 0 0", 'box 100 100 200 200 "Here"', "pen 100 100 100 100",
    "stroke 0 0 500 500", "step 1 500 500", 'answer 500 500 "x"', 'answer "x"', "circle 500 500 1000", "circle 1 1 1",
    "clear", "erase @a", 'label 1000 1000 "l"', 'card 0 0 "c"', 'text 500 0 "t"', "box 0 0 1000 1000",
    "erase 0 0 1000 1000", "line 0 0 1000 1000 width=24", "arrow 1000 0 0 1000 \"Go\" straight red",
    "pen 500 500 -500 -500 1000 1000 speed=fast", "marker 0 1000 1000 -1000", "step 99 0 0 \"s\" icon=star",
    "box #1", "circle 0 0 5", "highlight 0 0 1 1", "ellipse 500 500 1 1",
]
SIZES = [(1, 1), (2, 2), (3, 7), (100, 90), (128, 96), (320, 180), (872, 576), (1000, 500), (1280, 720), (1280, 831),
         (1001, 1001), (999, 1000), (3024, 1964), (7, 3000)]


def grid_cases():
    t = table()
    res = []
    for line in GRID_LINES:
        p = c.parse_line(line, width=c.GRID + 1, height=c.GRID + 1, elements=t)
        if not isinstance(p, c.Command):
            res.append({"line": line, "parsed": out(p)})
            continue
        for w, h in SIZES:
            res.append({"line": line, "w": w, "h": h, "o": out(d.to_frame(p, w, h))})
    return res


def budget_scripts():
    def P(line):
        return c.parse_line(line, width=W, height=H, elements=table())

    scripts = [
        ({"per_turn": 3, "per_window": 5, "window_s": 10, "max_kept": 2}, [
            ["check", "box 1 1 5 5 @k0 keep", 0], ["check", "box 1 1 5 5 @k1 keep", 0],
            ["check", "box 1 1 5 5 @k2 keep", 0], ["check", "erase @k0", 0], ["check", "box 1 1 5 5 @k2 keep", 0],
            ["check", "box 1 1 5 5", 0], ["new_turn"], ["check", "box 1 1 5 5", 1], ["check", "box 1 1 5 5", 1],
            ["new_turn"], ["check", "box 1 1 5 5", 2], ["check", "box 1 1 5 5", 20], ["new_turn"],
            ["check", 'answer "a"', 30], ["check", 'answer "b"', 30], ["check", 'answer "c"', 30],
            ["check", "clear", 30], ["cleared"],
        ]),
        ({"max_kept": 2}, [
            ["check", "box 1 1 5 5 @a keep", 0], ["check", "box 1 1 5 5 keep", 0], ["check", "box 1 1 5 5 @c keep", 0],
            ["dismissed", ["a"]], ["check", "box 1 1 5 5 @c keep", 0], ["release", "box 1 1 5 5 keep"],
            ["check", "box 1 1 5 5 @d keep", 0], ["release", "box 1 1 5 5 @x"], ["dismissed", []],
            ["dismissed", []], ["release", "box 1 1 5 5 @c keep"], ["release", "clear"], ["release", "erase @d"],
        ]),
        ({}, [
            ["check", "box 1 1 5 5 @a keep", 0], ["check", "box 1 1 5 5 @a", 0], ["check", "box 1 1 5 5 @a keep", 0],
            ["check", "box 1 1 5 5 @a keep", 0], ["check", "box #2 @el keep", 0], ["check", 'answer #1 "x"', 0],
            ["check", 'answer #1 "y"', 0], ["check", 'answer "z"', 0], ["check", "erase 1 1 5 5", 0],
            ["check", "box 1 1 5 5", 9.99], ["check", "box 1 1 5 5", 10.0], ["check", "box 1 1 5 5", 10.01],
            ["dismissed", ["a", "zzz"]], ["check", "clear", 11], ["new_turn"],
        ] + [["check", f"box 1 1 5 5 @n{i} keep", 12 + i * 0.1] for i in range(14)]),
        ({"per_turn": 100, "per_window": 3, "window_s": 1.5}, [
            ["check", "box 1 1 5 5", 0], ["check", "box 1 1 5 5", 0.5], ["check", "box 1 1 5 5", 1.0],
            ["check", "box 1 1 5 5", 1.49], ["check", "box 1 1 5 5", 1.5], ["check", "box 1 1 5 5", 1.6],
            ["check", "box 1 1 5 5", 100], ["check", "box 1 1 5 5", -5],
        ]),
        ({"max_kept": 0, "answers_per_turn": 0}, [
            ["check", "box 1 1 5 5 keep", 0], ["check", 'answer "x"', 0], ["check", "box 1 1 5 5 @a", 0],
            ["check", "erase @a", 0], ["check", "clear", 0],
        ]),
        ({"per_turn": 0}, [["check", "box 1 1 5 5", 0], ["check", "erase @x", 0], ["check", "clear", 0]]),
    ]
    res = []
    for params, ops in scripts:
        b = d.DrawBudget(**params)
        steps = []
        for op in ops:
            o = None
            if op[0] == "check":
                o = b.check(P(op[1]), op[2])
            elif op[0] == "new_turn":
                b.new_turn()
            elif op[0] == "cleared":
                b.cleared()
            elif op[0] == "release":
                b.release(P(op[1]))
            elif op[0] == "dismissed":
                b.dismissed(op[1])
            steps.append({
                "op": op,
                "o": o,
                "times": list(b.times),
                "turn_count": b.turn_count,
                "turn_answers": b.turn_answers,
                "kept": sorted(b.kept),
                "kept_anonymous": b.kept_anonymous,
            })
        res.append({"params": params, "defaults": {
            "per_turn": b.per_turn, "per_window": b.per_window, "window_s": b.window_s, "max_kept": b.max_kept,
            "answers_per_turn": b.answers_per_turn}, "steps": steps})
    return res


def feedback_cases():
    res = []
    for kind in list(d.EVENT_KINDS) + ["exploded", ""]:
        for ids in (None, [], ["a"], ["save", "send"], ["x y"]):
            for by in ("user", "client", "model", None):
                res.append([kind, ids, by, d.feedback_line(kind, ids, by) if by is not None else d.feedback_line(kind, ids)])
    return res


def main() -> None:
    host_mac()
    data = {
        "recorded_from": "starling/draw.py @ e369e3ecf6733df6e6de389d2050f487c8f361cf (MIT)",
        "constants": constants(),
        "table": TABLE,
        "tokens": [[t, (lambda r: {"bad": r.reason} if isinstance(r, d.Bad) else r)(d.tokens(t))] for t in TOKENS],
        "unquote": [[t, d.unquote(t)] for t in TOKENS],
        "asks_for_secret": [[t, d.asks_for_secret(t)] for t in SECRET],
        "strip_links": [[t, d.strip_links(t)] for t in LINKS],
        "lines": parse_cases(),
        "grid": grid_cases(),
        "budget": budget_scripts(),
        "feedback": feedback_cases(),
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(data, ensure_ascii=False, indent=None) + "\n", encoding="utf-8")
    print(f"wrote {OUT} ({len(data['lines'])} lines)")


if __name__ == "__main__":
    main()
