"""Recorder for brain/stream_guard.py: every feed of many chunk sequences.

Writes shell/starling/clients/brain/agent/tests/fixtures/brain_stream_guard.json:
`cases`: [{"chunks": [[text, offset, attempt] | text], "out": [what each feed passed on],
           "state": [text, attempt, repeats, reordered, restarts, missing, diverged]}].

Sequences: the guard tests' own, providers.fake.unreliable() of many replies, seeds, chunk sizes and restarts
(unicode text included), and random mutations (repeats, swaps, gaps, wrong text, negative offsets, older and newer
attempts, plain text mixed in, more than MAX_PENDING chunks ahead of a gap).

Run with the venv's Python, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/brain_stream_guard.py
"""

from __future__ import annotations

import json
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MURMUR = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
OUT = os.path.join(MURMUR, "shell/starling/clients/brain/agent/tests/fixtures/brain_stream_guard.json")
sys.dont_write_bytecode = True

from starling.brain.stream_guard import MAX_PENDING, StreamGuard  # noqa: E402
from starling.providers.base import Delta  # noqa: E402
from starling.providers.fake import unreliable  # noqa: E402

PLAN = 'click 100 200\ntype "cats"\nclick 300 400\npress return\ndone "searched"\n'
REPLIES = [
    PLAN,
    'type "héllo wörld ✓ 日本語"\npress return\n',
    "scroll 1 1 0 300\nscroll 1 1 0 300\n",
    'say "🙂 emoji 👩‍👩‍👧 and é"\ndone "x"\n',
    "x" * 90,
    "a\nb\nc\nd\ne\nf\ng\nh\n",
    "",
    "q",
]


def enc(c):
    return [str(c), c.offset, c.attempt] if isinstance(c, Delta) else str(c)


def run(chunks):
    g = StreamGuard()
    out = [g.feed(c) for c in chunks]
    state = [g.text, g.attempt, g.repeats, g.reordered, g.restarts, g.missing, g.diverged]
    return {"chunks": [enc(c) for c in chunks], "out": out, "state": state}


def main() -> None:
    cases = []
    # The test file's own sequences.
    for seed in range(40):
        cases.append(run(unreliable(PLAN, 4, seed)))
    for seed in range(20):
        cases.append(run(unreliable(PLAN, 4, seed, restart_after=6)))
    cases.append(run([Delta("click 100 200\n", 0), Delta("type ", 14), Delta("click 999 999\n", 0, 1)]))
    cases.append(run([Delta("click 1 1\n", 0), Delta("click 2 2\n", 0)]))
    cases.append(run([Delta("click 1 1\n", 0), Delta("click 3 3\n", 20)]))
    cases.append(run([Delta("click 1 1\n", 0, 1), Delta("click 1 1\n", 0, 0)]))
    cases.append(run(["scroll 1 1 0 300\n", "scroll 1 1 0 300\n"]))
    cases.append(run([Delta("x", 10 + i) for i in range(300)]))
    cases.append(run([Delta("x", 10 + i) for i in range(MAX_PENDING)] + [Delta("y" * 10, 0)]))
    cases.append(run([Delta("x", 10 + i) for i in range(MAX_PENDING + 1)]))
    cases.append(run([Delta("abc", -1)]))
    cases.append(run([Delta("", 0), Delta("", 5), Delta("ab", 0)]))
    # unreliable() over many replies, seeds, chunk sizes and restarts.
    for reply in REPLIES:
        for chunk in (1, 2, 3, 5, 7, 16):
            for seed in range(6):
                for restart in (None, 0, 2, 5, 40):
                    cases.append(run(unreliable(reply, chunk, seed, restart)))
    # Random mutations.
    rng = random.Random(20261216)
    for _ in range(3000):
        reply = rng.choice(REPLIES + ["".join(rng.choice("ab\n é🙂") for _ in range(rng.randrange(1, 30)))])
        size = rng.randrange(1, 6)
        parts = [Delta(reply[i : i + size], i) for i in range(0, len(reply), size)] or [Delta("", 0)]
        out = []
        attempt = 0
        for p in parts:
            r = rng.random()
            if r < 0.06:
                continue  # a lost chunk
            out.append(Delta(str(p), p.offset, attempt))
            r = rng.random()
            if r < 0.1:
                out.append(Delta(str(p), p.offset, attempt))
            elif r < 0.15:
                out.append(Delta(str(p)[::-1] + "z", p.offset, attempt))  # other text at the same place
            elif r < 0.18:
                out.append(Delta(str(p), p.offset - rng.randrange(0, 3), attempt))
            elif r < 0.21:
                out.append(str(p))  # plain text mixed in
            elif r < 0.24:
                attempt += 1
                out.extend(Delta(str(q), q.offset, attempt) for q in parts[: rng.randrange(0, len(parts) + 1)])
            elif r < 0.26 and attempt > 0:
                out.append(Delta(str(p), p.offset, attempt - 1))
            elif r < 0.28:
                out.append(Delta(reply[p.offset : p.offset + size + 3], p.offset, attempt))  # overlapping
        for i in range(0, len(out) - 1, 2):
            if rng.random() < 0.3:
                out[i], out[i + 1] = out[i + 1], out[i]
        cases.append(run(out))
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump({"max_pending": MAX_PENDING, "cases": cases}, f, ensure_ascii=False, separators=(",", ":"))
    print(OUT, len(cases), os.path.getsize(OUT))


if __name__ == "__main__":
    main()
