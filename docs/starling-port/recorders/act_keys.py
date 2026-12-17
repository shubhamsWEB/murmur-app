"""Records what starling/act/keys.py (Starling @ e369e3e, MIT) does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/act_keys.json: KEY_CODES, ALIASES and MODIFIER_FLAGS in
their order, normalize_key and parse_combo over every name, alias and a sweep of spellings, for a Mac brain and a
Windows brain ("windows": sys.platform == "win32"), and flags_for.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/act_keys.py
"""

from __future__ import annotations

import json
import types
from pathlib import Path

import starling.act.keys as keys

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/act_keys.json"


def host(windows: bool) -> None:
    keys.sys = types.SimpleNamespace(platform="win32" if windows else "darwin")


names = list(keys.KEY_CODES) + list(keys.ALIASES)
names += [n.upper() for n in names] + [f"  {n}\t" for n in names[:20]]
names += ["", " ", "\t", "Delete", "DEL", "Backspace", "K", "K", "ß", "İ", "ı", "cmd ", " Ctrl ", " cmd ",
          " shift", "nope", "f13", "F12", "Return", "⌘", "⌥", "⌃", "⇧", "↩", "mouse", "all", "++", "+", "-", "plus",
          "minus", "a b", "ctrl+a", "\x1ccmd\x1c", "\u0085tab", "１", "Ａ"]
combos = ["", " ", "+", "++", "+++", "cmd++", "cmd+++", "cmd+plus", "plus", "cmd+shift+t", "ctrl+alt+del", "cmd+nope",
          "cmd+", "+cmd", "cmd + shift + t", " cmd+a ", "CMD+SHIFT+T", "ctrl+alt+delete", "cmd+delete", "a", "a+b+c",
          "cmd++a", "shift+=", "shift++", "cmd+shift++", "ctrl + + ", "rightcmd+delete", "cmd+a+delete",
          "cmd+option+escape", "win+r", "super+l", "meta+space", "fn+f1", "ctrl+pgdn", "ctrl +a", "K+cmd",
          "cmd+K", "control+option+command+shift", "a  +  b", "cmd+ +", "ctrl+-", "ctrl+minus", "cmd+, "]

cases = []
for windows in (False, True):
    host(windows)
    for n in names:
        cases.append({"fn": "normalize_key", "windows": windows, "arg": n, "out": keys.normalize_key(n)})
    for c in combos:
        cases.append({"fn": "parse_combo", "windows": windows, "arg": c, "out": keys.parse_combo(c)})

flag_sets = [[], ["cmd"], ["cmd", "shift"], ["t"], ["rightcmd", "cmd"], list(keys.MODIFIER_FLAGS), ["fn", "a", "option"]]
flags = [{"keys": k, "out": keys.flags_for(k)} for k in flag_sets]

data = {
    "module": "starling.act.keys",
    "key_codes": [[k, v] for k, v in keys.KEY_CODES.items()],
    "aliases": [[k, v] for k, v in keys.ALIASES.items()],
    "modifier_flags": [[k, v] for k, v in keys.MODIFIER_FLAGS.items()],
    "modifiers": sorted(keys.MODIFIERS),
    "cases": cases,
    "flags_for": flags,
}
OUT.write_text(json.dumps(data, ensure_ascii=False, indent=1, allow_nan=False) + "\n", encoding="utf-8")
print(OUT, len(cases))
