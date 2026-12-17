"""Records starling/audio/sources.py (read_wav, write_wav, resample, wav_chunks' step) for the Rust and Swift ports.

Run with the venv Python, isolated, from outside the checkout:
  .../starling-src/venv/bin/python -I docs/starling-port/recorders/audio_sources.py
Writes tests/fixtures/audio_sources.json: WAV files (valid ones of every shape, and malformed ones: bad ids, missing or
misplaced chunks, odd and oversized chunks, truncated data, other formats and widths, random header damage) with what
read_wav returned or raised; write_wav's bytes; resample over many lengths and rate pairs.
"""

import importlib.util
import json
import random
import struct
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("audio_pcm", HERE / "audio_pcm.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

from starling.audio import sources as S  # noqa: E402

OUT = HERE.parents[2] / "shell/starling/clients/brain/agent/tests/fixtures"
PCM_GUID = b"\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x008\x9bq"


def chunk(name, body, size=None, pad=True):
    size = len(body) if size is None else size
    out = name + struct.pack("<L", size) + body
    if pad and len(body) % 2:
        out += b"\x00"
    return out


def fmt(tag=1, ch=1, rate=16000, bits=16, ext=None, avg=None, align=None):
    width = (bits + 7) // 8
    body = struct.pack("<HHLLHH", tag, ch, rate, avg if avg is not None else (rate * ch * width) & 0xFFFFFFFF,
                       align if align is not None else ch * width, bits)
    if ext is not None:
        body += struct.pack("<HHL", 22, bits, 0) + ext
    return chunk(b"fmt ", body)


def riff(*chunks, size=None, form=b"WAVE", rid=b"RIFF"):
    body = form + b"".join(chunks)
    return rid + struct.pack("<L", len(body) if size is None else size) + body


def run_read(blob):
    with tempfile.TemporaryDirectory() as d:
        p = Path(d) / "a.wav"
        p.write_bytes(blob)
        try:
            pcm, rate = S.read_wav(p)
            return {"len": len(pcm), "hash": P.fnv(pcm), "rate": rate}
        except Exception as exc:  # noqa: BLE001
            return {"error": [type(exc).__name__, str(exc)]}


def main():
    rng = random.Random(5)
    pcm = P.lcg(11, 300, 20000)
    stereo = P.lcg(12, 600, 32767)
    blobs = [
        b"", b"RIFF", b"RIFF\x04\x00\x00\x00", b"RIFF\x04\x00\x00\x00WAVE", b"RIFX\x04\x00\x00\x00WAVE",
        riff(form=b"WAVX"), riff(), riff(fmt()), riff(chunk(b"data", pcm)), riff(chunk(b"data", pcm), fmt()),
        riff(fmt(), chunk(b"data", pcm)), riff(fmt(ch=2), chunk(b"data", stereo)), riff(fmt(ch=3), chunk(b"data", stereo)),
        riff(fmt(ch=3), chunk(b"data", stereo[:594])), riff(fmt(bits=8), chunk(b"data", pcm)),
        riff(fmt(bits=24), chunk(b"data", pcm[:597])), riff(fmt(bits=12), chunk(b"data", pcm)),
        riff(fmt(bits=9), chunk(b"data", pcm)), riff(fmt(bits=17), chunk(b"data", pcm)),
        riff(fmt(bits=0), chunk(b"data", pcm)), riff(fmt(ch=0), chunk(b"data", pcm)),
        riff(fmt(tag=3), chunk(b"data", pcm)), riff(fmt(tag=0xFFFE, ext=PCM_GUID), chunk(b"data", pcm)),
        riff(fmt(tag=0xFFFE, ext=b"\x03" + PCM_GUID[1:]), chunk(b"data", pcm)),
        riff(fmt(tag=0xFFFE, ext=PCM_GUID[:10]), chunk(b"data", pcm)),
        riff(chunk(b"fmt ", b"\x01\x00\x01\x00"), chunk(b"data", pcm)),
        riff(chunk(b"fmt ", struct.pack("<HHLLH", 1, 1, 16000, 32000, 2)), chunk(b"data", pcm)),
        riff(chunk(b"LIST", b"INFOabc"), fmt(), chunk(b"junk", b"xyz"), chunk(b"data", pcm)),
        riff(fmt(), chunk(b"LIST", b"x" * 10), chunk(b"data", pcm[:101])),
        riff(fmt(), chunk(b"data", pcm[:101], pad=False)), riff(fmt(), chunk(b"data", pcm, size=len(pcm) + 10)),
        riff(fmt(), chunk(b"data", pcm, size=len(pcm) - 1)), riff(fmt(), chunk(b"data", pcm, size=0)),
        riff(fmt(), chunk(b"data", pcm), size=20), riff(fmt(), chunk(b"data", pcm), size=10 ** 9),
        riff(fmt(), chunk(b"junk", b"abc", size=10 ** 6), chunk(b"data", pcm)),
        riff(fmt(), chunk(b"data", b"")), riff(fmt(), chunk(b"data", b"\x01")),
        riff(fmt(ch=2), chunk(b"data", stereo[:6])), riff(fmt(ch=2), chunk(b"data", b"\x00\x80\xff\x7f\x01\x80\x00\x80")),
        riff(fmt(rate=0), chunk(b"data", pcm)), riff(fmt(rate=2 ** 32 - 1), chunk(b"data", pcm)),
        riff(fmt(), fmt(rate=8000), chunk(b"data", pcm)), riff(fmt(bits=8), fmt(), chunk(b"data", pcm)),
        riff(fmt(), chunk(b"data", pcm))[:-7], riff(fmt(), chunk(b"data", pcm))[:30],
    ]
    base = [riff(fmt(), chunk(b"data", pcm)), riff(fmt(ch=2), chunk(b"LIST", b"abcde"), chunk(b"data", stereo)),
            riff(fmt(tag=0xFFFE, ext=PCM_GUID, ch=2), chunk(b"data", stereo))]
    for _ in range(300):
        b = bytearray(rng.choice(base))
        for _ in range(rng.randrange(1, 4)):
            i = rng.randrange(0, 80)
            if i < len(b):
                b[i] = rng.randrange(256)
        if rng.random() < 0.2:
            b = b[: rng.randrange(0, len(b))]
        blobs.append(bytes(b))
    reads = [[P.b64(b), run_read(b)] for b in blobs]

    writes = []
    with tempfile.TemporaryDirectory() as d:
        for pcm_w, rate in [(b"", 16000), (pcm, 16000), (pcm, 44100), (pcm[:5], 16000), (pcm, 0), (pcm, -1),
                            (pcm, 2 ** 31 - 1), (pcm, 2 ** 31), (pcm, 2 ** 32), (b"\x01\x02", 1)]:
            p = Path(d) / "w.wav"
            try:
                S.write_wav(p, pcm_w, rate)
                b = p.read_bytes()
                writes.append([P.b64(pcm_w), rate, {"len": len(b), "hash": P.fnv(b)}])
            except Exception as exc:  # noqa: BLE001
                writes.append([P.b64(pcm_w), rate, {"error": [type(exc).__name__, str(exc)]}])

    res = []
    rates = [(24000, 16000), (16000, 24000), (48000, 16000), (44100, 16000), (8000, 16000), (16000, 16000),
             (22050, 16000), (16000, 8000), (48000, 24000), (3, 2), (1, 3), (16000, 44100), (96000, 16000),
             (11025, 24000), (32000, 48000), (12000, 8000)]
    for n in list(range(0, 13)) + [31, 100, 241, 1000, 4801]:
        for src, dst in rates:
            data = P.lcg(n * 7 + src, n, 32767) if n % 3 else P.square(n, 32767, 3) if n else b""
            out = S.resample(data, src, dst)
            res.append([P.b64(data), src, dst, len(out), P.fnv(out)])
    for _ in range(150):
        n = rng.randrange(0, 2000)
        src, dst = rng.choice([(rng.randrange(1, 200000), rng.randrange(1, 200000))] + rates)
        data = P.lcg(rng.randrange(1 << 63), n, rng.choice([1, 100, 32767]))
        out = S.resample(data, src, dst)
        res.append([P.b64(data), src, dst, len(out), P.fnv(out)])
    for v in (b"\x00\x80\x00\x80\x00\x80", b"\xff\x7f\xff\x7f\xff\x7f", b"\x01\x00\xfe\xff\xff\xff" * 5,
              b"\x00\x80\xff\xff\x00\x80" * 4):
        for src, dst in rates:
            out = S.resample(v, src, dst)
            res.append([P.b64(v), src, dst, len(out), P.fnv(out)])

    fixture = {"reads": reads, "writes": writes, "resample": res, "chunk_ms": S.CHUNK_MS}
    text = json.dumps(fixture, separators=(",", ":"))
    (OUT / "audio_sources.json").write_text(text)
    oks = sum(1 for _, r in reads if "error" not in r)
    print("audio_sources.json", len(text), "bytes,", len(reads), "reads (", oks, "ok ),", len(writes), "writes,",
          len(res), "resamples")
    print(sorted({tuple(r["error"]) for _, r in reads if "error" in r}))


if __name__ == "__main__":
    main()
