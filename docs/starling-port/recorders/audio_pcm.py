"""Shared by the audio_*.py recorders: PCM described as segments, so the fixtures stay small and the Rust and Swift
tests build the same bytes. A spec is a list of segments:

  {"z": n}                       n zero bytes
  {"b": base64}                  these bytes
  {"r": base64, "n": k}          these bytes k times
  {"lcg": seed, "n": s, "a": a}  s samples of integer noise in [-a, a] (64-bit LCG, below)
  {"sq": s, "a": a, "p": p}      s samples of a square wave: +a for i % p < p // 2, else -a
  {"ref": name, "n": n}          the first n bytes of the fixture's signals[name] (base64)

Hashes are FNV-1a 64 (hex); floats are their IEEE-754 bits (16 hex digits).
"""

import base64
import struct

MASK = (1 << 64) - 1
LCG_MUL = 6364136223846793005
LCG_ADD = 1442695040888963407


def lcg(seed, n, a):
    st, out = seed & MASK, bytearray()
    for _ in range(n):
        st = (st * LCG_MUL + LCG_ADD) & MASK
        out += struct.pack("<h", ((st >> 33) % (2 * a + 1)) - a)
    return bytes(out)


def square(n, a, p):
    hi, lo = struct.pack("<h", a), struct.pack("<h", -a)
    return b"".join(hi if i % p < p // 2 else lo for i in range(n))


def build(spec, signals=None):
    out = bytearray()
    for s in spec:
        if "z" in s:
            out += bytes(s["z"])
        elif "b" in s:
            out += base64.b64decode(s["b"])
        elif "r" in s:
            out += base64.b64decode(s["r"]) * s["n"]
        elif "lcg" in s:
            out += lcg(s["lcg"], s["n"], s["a"])
        elif "sq" in s:
            out += square(s["sq"], s["a"], s["p"])
        elif "ref" in s:
            out += base64.b64decode(signals[s["ref"]])[: s["n"]]
        else:
            raise ValueError(s)
    return bytes(out)


def b64(b):
    return base64.b64encode(b).decode("ascii")


def raw(b):
    return {"b": b64(b)}


def fnv(b):
    h = 0xCBF29CE484222325
    for x in b:
        h = ((h ^ x) * 0x100000001B3) & MASK
    return f"{h:016x}"


def fbits(x):
    return struct.pack(">d", x).hex()
