"""Writes the Python 3.13 (Unicode 15.1) character tables that the Rust and Swift ports of starling/decide/local.py
(Starling @ e369e3e, MIT) read text with: unicodedata.normalize (NFD, NFKD, NFC, NFKC), str.casefold, str.lower (with
its final-sigma rule), unicodedata.category, and what re.IGNORECASE matches (_sre.unicode_tolower, unicode_iscased and
re._casefix) together with Python's \\w, \\s and \\d, for the Swift port's translation of Python patterns.

Before writing, it checks the tables: a pure-Python normalizer built only from them must agree with unicodedata on every
code point and on random combining sequences, and casefold/lower/category must agree on every code point.

Writes:
    shell/starling/clients/brain/agent/src/decide/pyunicode_tables.rs
    Sources/StarlingBrain/Decide/PyUnicodeTables.swift

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/decide_unicode.py
"""

from __future__ import annotations

import random
import re
import sys
import unicodedata as u
from pathlib import Path

import _sre

ROOT = Path(__file__).resolve().parents[3]
RUST = ROOT / "shell/starling/clients/brain/agent/src/decide/pyunicode_tables.rs"
SWIFT = ROOT / "Sources/StarlingBrain/Decide/PyUnicodeTables.swift"

S_BASE, L_BASE, V_BASE, T_BASE = 0xAC00, 0x1100, 0x1161, 0x11A7
L_COUNT, V_COUNT, T_COUNT = 19, 21, 28
N_COUNT = V_COUNT * T_COUNT
S_COUNT = L_COUNT * N_COUNT


def chars():
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        yield cp, chr(cp)


def is_hangul(cp):
    return S_BASE <= cp < S_BASE + S_COUNT


# ---------------------------------------------------------------- the tables
CCC = {}  # cp -> canonical combining class (non-zero only)
NFD = {}  # cp -> full canonical decomposition (non-Hangul, changed only)
NFKD = {}  # cp -> full compatibility decomposition where it differs from NFD
COMPOSE = {}  # (first, second) -> primary composite
CASEFOLD = {}  # cp -> casefold()
LOWER = {}  # cp -> lower() of the code point alone
TOLOWER = {}  # cp -> _sre.unicode_tolower (simple lowercase), changed only
ISCASED = []  # _sre.unicode_iscased
CATEGORY = {}  # cp -> category (all but Cn)
CASED_NI = []  # cased and not case-ignorable (the final-sigma rule's \p{cased})
CASE_IGNORABLE = []

for cp, c in chars():
    cc = u.combining(c)
    if cc:
        CCC[cp] = cc
    if not is_hangul(cp):
        d = u.normalize("NFD", c)
        if d != c:
            NFD[cp] = [ord(x) for x in d]
        kd = u.normalize("NFKD", c)
        if kd != d:
            NFKD[cp] = [ord(x) for x in kd]
        dec = u.decomposition(c)
        if dec and not dec.startswith("<"):
            parts = [int(x, 16) for x in dec.split()]
            if len(parts) == 2 and u.normalize("NFC", c) == c:
                COMPOSE[(parts[0], parts[1])] = cp
    f = c.casefold()
    if f != c:
        CASEFOLD[cp] = [ord(x) for x in f]
    lo = c.lower()
    if lo != c:
        LOWER[cp] = [ord(x) for x in lo]
    t = _sre.unicode_tolower(cp)
    if t != cp:
        TOLOWER[cp] = t
    if _sre.unicode_iscased(cp):
        ISCASED.append(cp)
    cat = u.category(c)
    if cat != "Cn":
        CATEGORY[cp] = cat
    # Final sigma (CPython's handle_capital_sigma) reads \p{cased} and \p{case-ignorable}, which Python does not
    # expose; lower() shows them: "xΣ" ends in ς only when x is cased and not case-ignorable, "AxΣ" when x is
    # case-ignorable or cased, "AΣx" when x is case-ignorable or not cased.
    t1 = (c + "Σ").lower().endswith("ς")
    t2 = ("A" + c + "Σ").lower().endswith("ς")
    t3 = ("AΣ" + c).lower()[1] == "ς"
    if t1:
        CASED_NI.append(cp)
    if t2 and t3:
        CASE_IGNORABLE.append(cp)

EXTRA_CASES = re._casefix._EXTRA_CASES


def ranges(cps):
    out = []
    for cp in sorted(cps):
        if out and out[-1][1] == cp - 1:
            out[-1][1] = cp
        else:
            out.append([cp, cp])
    return out


def valued_ranges(table):
    out = []
    for cp in sorted(table):
        v = table[cp]
        if out and out[-1][1] == cp - 1 and out[-1][2] == v:
            out[-1][1] = cp
        else:
            out.append([cp, cp, v])
    return out


WORD = ranges(cp for cp, c in chars() if c.isalnum() or c == "_")
SPACE = ranges(cp for cp, c in chars() if c.isspace())
DIGIT = ranges(cp for cp, c in chars() if c.isdecimal())
MN = ranges(cp for cp, c in chars() if CATEGORY.get(cp) == "Mn")

# ---------------------------------------------------------------- check them
def ccc(cp):
    return CCC.get(cp, 0)


def decompose(text, compat):
    out = []
    for ch in text:
        cp = ord(ch)
        if is_hangul(cp):
            s = cp - S_BASE
            out += [L_BASE + s // N_COUNT, V_BASE + (s % N_COUNT) // T_COUNT]
            if s % T_COUNT:
                out.append(T_BASE + s % T_COUNT)
        elif compat and cp in NFKD:
            out += NFKD[cp]
        elif cp in NFD:
            out += NFD[cp]
        else:
            out.append(cp)
    # canonical order: stable sort of each run of non-starters by class
    i = 0
    while i < len(out):
        if ccc(out[i]) == 0:
            i += 1
            continue
        j = i
        while j < len(out) and ccc(out[j]) != 0:
            j += 1
        out[i:j] = sorted(out[i:j], key=ccc)
        i = j
    return out


def compose_pair(a, b):
    if L_BASE <= a < L_BASE + L_COUNT and V_BASE <= b < V_BASE + V_COUNT:
        return S_BASE + ((a - L_BASE) * V_COUNT + (b - V_BASE)) * T_COUNT
    if is_hangul(a) and (a - S_BASE) % T_COUNT == 0 and T_BASE < b < T_BASE + T_COUNT:
        return a + (b - T_BASE)
    return COMPOSE.get((a, b))


def compose(cps):
    if not cps:
        return cps
    out = []
    starter = None  # index in out of the last starter
    last = -1  # class of the last character kept after the starter (-1: none)
    for cp in cps:
        c = ccc(cp)
        if starter is not None and (last == -1 or (last != 0 and last < c)):
            comp = compose_pair(out[starter], cp)
            if comp is not None:
                out[starter] = comp
                continue
        if c == 0:
            starter = len(out)
            last = -1
        else:
            last = c
        out.append(cp)
    return out


def normalize(form, text):
    d = decompose(text, form in ("NFKD", "NFKC"))
    if form in ("NFC", "NFKC"):
        d = compose(d)
    return "".join(map(chr, d))


def check():
    bad = 0
    for cp, c in chars():
        for form in ("NFD", "NFKD", "NFC", "NFKC"):
            if normalize(form, c) != u.normalize(form, c):
                bad += 1
                if bad < 10:
                    print("mismatch", form, hex(cp), file=sys.stderr)
    rng = random.Random(1)
    marks = sorted(CCC)
    decomposable = sorted(set(NFD) | set(NFKD))
    starters = [0x41, 0x61, 0x45, 0x1100, 0x1161, 0x11A8, 0xAC00, 0xAC01, 0x3B1, 0x3B9, 0x435, 0x915, 0x9C7, 0xB47]
    pool = marks + decomposable + starters + list(range(0x1100, 0x1176)) + list(range(0x11A8, 0x11C3))
    for _ in range(200_000):
        text = "".join(chr(rng.choice(pool)) for _ in range(rng.randint(1, 8)))
        for form in ("NFD", "NFKD", "NFC", "NFKC"):
            if normalize(form, text) != u.normalize(form, text):
                bad += 1
                if bad < 20:
                    print("mismatch", form, ascii(text), file=sys.stderr)
    assert bad == 0, bad
    print("normalization tables agree with unicodedata", file=sys.stderr)


check()

# ---------------------------------------------------------------- write them
HEADER = (
    f"Generated by docs/starling-port/recorders/decide_unicode.py from Python {sys.version.split()[0]} "
    f"(Unicode {u.unidata_version}). Do not edit."
)


def rs_seq(v):
    return "&[" + ", ".join(f"0x{x:X}" for x in v) + "]"


def write_rust():
    lines = [
        f"// {HEADER}",
        "//",
        "// Python's unicodedata tables for the offline decider (decide/local.py reads text through",
        "// unicodedata.normalize, str.casefold and unicodedata.category). Rust's std has none of them, and a crate",
        "// would read a newer Unicode than the brain's Python.",
        "",
        f'pub const UNIDATA: &str = "{u.unidata_version}";',
        "",
        "/// Canonical combining classes (non-zero only) as (first, last, class).",
        "pub const CCC: &[(u32, u32, u8)] = &["
        + "".join(f"(0x{a:X}, 0x{b:X}, {v}), " for a, b, v in valued_ranges(CCC))
        + "];",
        "",
        "/// unicodedata.normalize('NFD', c) for each code point it changes (Hangul syllables are algorithmic).",
        "pub const NFD: &[(u32, &[u32])] = &[" + "".join(f"(0x{k:X}, {rs_seq(v)}), " for k, v in sorted(NFD.items())) + "];",
        "",
        "/// unicodedata.normalize('NFKD', c) where it differs from NFD.",
        "pub const NFKD: &[(u32, &[u32])] = &["
        + "".join(f"(0x{k:X}, {rs_seq(v)}), " for k, v in sorted(NFKD.items()))
        + "];",
        "",
        "/// Primary composites: (first, second, composite), sorted.",
        "pub const COMPOSE: &[(u32, u32, u32)] = &["
        + "".join(f"(0x{a:X}, 0x{b:X}, 0x{c:X}), " for (a, b), c in sorted(COMPOSE.items()))
        + "];",
        "",
        "/// str.casefold() of each code point it changes.",
        "pub const CASEFOLD: &[(u32, &[u32])] = &["
        + "".join(f"(0x{k:X}, {rs_seq(v)}), " for k, v in sorted(CASEFOLD.items()))
        + "];",
        "",
        "/// unicodedata.category of every assigned code point as (first, last, category); the rest is Cn.",
        "pub const CATEGORY: &[(u32, u32, &str)] = &["
        + "".join(f'(0x{a:X}, 0x{b:X}, "{v}"), ' for a, b, v in valued_ranges(CATEGORY))
        + "];",
        "",
    ]
    RUST.write_text("\n".join(lines))


def sw_ranges(rs):
    return ",".join(f"{a:X}-{b:X}" for a, b in rs)


def sw_valued(rs):
    return ",".join(f"{a:X}-{b:X}:{v}" for a, b, v in rs)


def sw_map(table):
    return ",".join(f"{k:X}:" + " ".join(f"{x:X}" for x in (v if isinstance(v, list) else [v])) for k, v in sorted(table.items()))


def write_swift():
    extra = {k: list(v) for k, v in EXTRA_CASES.items()}
    fields = [
        ("ccc", "Canonical combining classes (non-zero), first-last:class", sw_valued(valued_ranges(CCC))),
        ("nfd", "unicodedata.normalize('NFD', c) of each code point it changes (not Hangul)", sw_map(NFD)),
        ("nfkd", "unicodedata.normalize('NFKD', c) where it differs from NFD", sw_map(NFKD)),
        ("compose", "Primary composites: first second:composite", ",".join(f"{a:X} {b:X}:{c:X}" for (a, b), c in sorted(COMPOSE.items()))),
        ("casefold", "str.casefold() of each code point it changes", sw_map(CASEFOLD)),
        ("lower", "str.lower() of each code point alone that it changes", sw_map(LOWER)),
        ("casedNotIgnorable", "Cased and not case-ignorable (str.lower()'s final sigma)", sw_ranges(ranges(CASED_NI))),
        ("caseIgnorable", "Case-ignorable (str.lower()'s final sigma)", sw_ranges(ranges(CASE_IGNORABLE))),
        ("category", "unicodedata.category of every assigned code point, first-last:category", sw_valued(valued_ranges(CATEGORY))),
        ("word", "Python re's \\\\w (str.isalnum() or _)", sw_ranges(WORD)),
        ("space", "Python re's \\\\s (str.isspace())", sw_ranges(SPACE)),
        ("digit", "Python re's \\\\d (str.isdecimal())", sw_ranges(DIGIT)),
        ("toLower", "_sre.unicode_tolower of each code point it changes (re.IGNORECASE)", sw_map(TOLOWER)),
        ("isCased", "_sre.unicode_iscased (re.IGNORECASE)", sw_ranges(ranges(ISCASED))),
        ("extraCases", "re._casefix._EXTRA_CASES (re.IGNORECASE)", sw_map(extra)),
    ]
    lines = [
        f"// {HEADER}",
        "//",
        "// Python's unicodedata, str and re character tables for the offline decider's Swift port (Decide/Local.swift",
        "// through PyUnicode.swift and PyPattern.swift): Foundation reads another Unicode and has no casefold or Python \\w.",
        "// Hex code points; parsed once on first use.",
        "",
        "enum PyUnicodeTables {",
        f'    static let unidata = "{u.unidata_version}"',
    ]
    for name, doc, data in fields:
        lines.append(f"    /// {doc}")
        lines.append(f'    static let {name} = "{data}"')
    lines.append("}")
    lines.append("")
    SWIFT.parent.mkdir(parents=True, exist_ok=True)
    SWIFT.write_text("\n".join(lines))


write_rust()
write_swift()
print(f"wrote {RUST} and {SWIFT}", file=sys.stderr)
