"""Records starling/audio/vad.py (rms_dbfs, EnergyVAD) for the Rust and Swift ports.

Run with the venv Python, isolated, from outside the checkout:
  .../starling-src/venv/bin/python -I docs/starling-port/recorders/audio_vad.py
Writes tests/fixtures/audio_vad.json (the Python tests' signals and edge cases) and audio_vad_sweeps.json (random
streams, chunkings and settings). PCM specs, hashes and float bits: audio_pcm.py.
"""

import array
import importlib.util
import json
import math
import random
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("audio_pcm", HERE / "audio_pcm.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

from starling.audio import read_wav  # noqa: E402
from starling.audio.sources import resample  # noqa: E402
from starling.audio.vad import EnergyVAD, rms_dbfs  # noqa: E402


OUT = HERE.parents[2] / "shell/starling/clients/brain/agent/tests/fixtures"
VOICE = Path("/tmp/claude-0/-home-claude/94c360b3-e83b-5458-8f9b-a9615e7f4cb9/scratchpad/starling-src/repo/tests/fixtures/voice")
PARAMS = ["rate", "margin_db", "min_db", "start_ms", "hangover_ms", "noise_escape_ms", "noise_escape_db",
          "noise_steady_db", "max_utterance_s", "noise_db"]


class Hasher:
    """FNV of growing snapshots without rehashing the shared prefix."""

    def __init__(self):
        self.last, self.h = b"", P.fnv(b"")

    def __call__(self, b):
        if len(b) >= len(self.last) and b[: len(self.last)] == self.last:
            h = int(self.h, 16)
            for x in b[len(self.last):]:
                h = ((h ^ x) * 0x100000001B3) & P.MASK
            self.last, self.h = b, f"{h:016x}"
            return self.h
        self.last, self.h = b, P.fnv(b)
        return self.h


def state(v):
    return [P.fbits(v.noise_db), v._voiced_samples, v._silent_samples, v._steady_samples, P.fbits(v._steady_lo),
            P.fbits(v._steady_hi), P.fbits(v._peak_db), v._active, len(v._buf), len(v._pre), v._total_samples]


def run(params, stream, ops, signals=None):
    """ops: ["f", nbytes, emit] | ["fs", total, piece, emit] | ["flush"] | ["utt"]. One trace row per feed/flush/utt."""
    v = EnergyVAD(**params)
    pcm = P.build(stream, SIGNALS if signals is None else signals)
    pos, trace, hasher = 0, [], Hasher()

    def ev(events):
        return [[e.kind, len(e.pcm), hasher(e.pcm), P.fbits(e.t)] for e in events]

    def feed(n, emit):
        nonlocal pos
        chunk = pcm[pos : pos + n]
        pos += n
        trace.append([ev(v.feed(chunk, emit_speech=bool(emit))), state(v)])

    for op in ops:
        if op[0] == "f":
            feed(op[1], op[2])
        elif op[0] == "fs":
            for i in range(0, op[1], op[2]):
                feed(min(op[2], op[1] - i), op[3])
        elif op[0] == "flush":
            trace.append([ev(v.flush()), state(v)])
        elif op[0] == "utt":
            u = v.utterance()
            trace.append(["utt", len(u), P.fnv(u)])
    assert pos <= len(pcm)
    return {"params": params, "stream": stream, "ops": ops, "trace": trace}


RATE = 16000


def tone(seconds, amp=8000.0, freq=220, rate=RATE):
    n = int(rate * seconds)
    return array.array("h", (int(amp * math.sin(2 * math.pi * freq * i / rate)) for i in range(n))).tobytes()


def silence(seconds):
    return b"\x00\x00" * int(RATE * seconds)


def fan(seconds, level=600.0, seed=3):
    rng = random.Random(seed)
    out, lp = array.array("h"), 0.0
    for _ in range(int(RATE * seconds)):
        lp = 0.9 * lp + 0.1 * rng.gauss(0, 1)
        out.append(max(-32768, min(32767, int(lp * level * 4.4))))
    return out.tobytes()


def syllables(seconds, amp=8000.0):
    n = int(RATE * seconds)
    return array.array("h", (int(amp * (0.15 + 0.85 * abs(math.sin(math.pi * 4 * i / RATE)))
                                 * math.sin(2 * math.pi * 220 * i / RATE)) for i in range(n))).tobytes()


def chunked(total, piece, emit=1):
    return [["fs", total, piece, emit]]


SIGNALS = {}


def main():
    signals = SIGNALS

    def sig(name, b):
        signals[name] = P.b64(b)
        return {"ref": name, "n": len(b)}

    # ---- rms_dbfs
    rms_inputs = [[], [{"b": P.b64(b"\x01")}], [{"z": 1}], [{"z": 2}], [{"b": P.b64(b"\x01\x00")}],
                  [{"b": P.b64(b"\xff\xff")}], [{"b": P.b64(b"\x00\x80")}], [{"b": P.b64(b"\xff\x7f")}],
                  [{"b": P.b64(b"\x00\x80\x07")}], [{"z": 4800}], [{"r": P.b64(b"\x00\x80"), "n": 1000}],
                  [{"r": P.b64(b"\xff\x7f"), "n": 999}, {"b": P.b64(b"\x01")}],
                  [{"z": 95998}, {"b": P.b64(b"\x01\x00")}], [{"z": 95998}, {"b": P.b64(b"\x00\x80")}],
                  [{"r": P.b64(b"\x00\x10\x00\xf0"), "n": 240}], [{"r": P.b64(b"\x00\x20"), "n": 1600}]]
    rng = random.Random(7)
    for a in (0, 1, 2, 3, 5, 10, 31, 100, 316, 1000, 3162, 8000, 20000, 32767):
        for n in (1, 2, 3, 7, 160, 240, 480, 661, 720, 1323, 1440):
            rms_inputs.append([{"lcg": rng.randrange(1 << 63), "n": n, "a": a}])
    for _ in range(300):
        rms_inputs.append([{"lcg": rng.randrange(1 << 63), "n": rng.randrange(0, 3000), "a": rng.randrange(0, 32768)},
                           {"z": rng.choice([0, 0, 1, 3, 100])}])
    for n, a, p in ((480, 8000, 80), (720, 1000, 120), (1000, 32767, 2), (999, 5, 7)):
        rms_inputs.append([{"sq": n, "a": a, "p": p}])
    # Sums past 2**53: Python divides exactly; float(sum) / n would round twice.
    big = [[{"r": P.b64(b"\x00\x80"), "n": 9_000_000}, {"b": P.b64(b"\x01\x00")}],
           [{"r": P.b64(b"\x01\x80\x03\x00"), "n": 4_400_000}, {"b": P.b64(b"\x05\x00")}],
           [{"r": P.b64(b"\xff\x7f\x00\x80\x01\x00"), "n": 3_000_001}]]
    rms = [[s, P.fbits(rms_dbfs(P.build(s)))] for s in rms_inputs + big]

    div = []
    for _ in range(400):
        b = rng.choice([rng.randrange(1, 1 << 20), rng.randrange(1, 1 << 40), rng.randrange(1, 1 << 60)])
        a = rng.randrange(0, (1 << 30) * b + 1)
        div.append([str(a), str(b), P.fbits(a / b)])
    for a, b in ((9663676416000000001, 9000001), ((1 << 53) + 1, 1), ((1 << 53) + 3, 2), ((1 << 60) - 1, 3),
                 ((1 << 54) + 1, 1 << 30), (1, (1 << 62) + 1), ((1 << 90) - 1, (1 << 61) - 1)):
        div.append([str(a), str(b), P.fbits(a / b)])

    # ---- the Python tests' streams
    cases = {}
    pcm = silence(0.5) + tone(1.0) + silence(1.0)
    sig("tone_1s", tone(1.0))
    cases["vad_finds_one_utterance"] = run({"rate": RATE}, [{"z": 16000}, {"ref": "tone_1s", "n": 32000}, {"z": 32000}],
                                            chunked(len(pcm), 960))
    rate, chunk = 22050, 661
    cases["wav_hangover_uses_actual_samples"] = run(
        {"rate": rate}, [{"r": P.b64(b"\x00\x20"), "n": 4 * chunk}, {"z": 2 * 17 * chunk}],
        chunked(2 * 21 * chunk, 2 * chunk))
    cases["counts_partial_milliseconds"] = run(
        {"rate": 44100}, [{"r": P.b64(b"\x00\x20"), "n": 3969}, {"z": 2 * 22050}],
        [["f", 2 * 3968, 1], ["f", 2, 1], ["f", 2 * 22049, 1], ["f", 2, 1]])
    signals["tone_009"] = P.b64(tone(0.09))
    cases["flush_timestamp_includes_idle"] = run(
        {"rate": RATE}, [{"z": 34000}, {"ref": "tone_009", "n": 2880}],
        [["fs", 34000, 34, 1], ["f", 2880, 1], ["flush"], ["utt"]])
    cases["empty_frame"] = run(
        {"rate": 1000, "start_ms": 20}, [{"r": P.b64(b"\x00\x20"), "n": 20}],
        [["f", 20, 1], ["f", 0, 1], ["utt"], ["f", 20, 1], ["utt"], ["f", 0, 1], ["flush"], ["utt"], ["flush"]])
    cases["speech_snapshots"] = run(
        {"rate": RATE}, [{"r": P.b64(b"\x00\x20"), "n": 3200}, {"z": 16000}],
        [["f", 3200, 1], ["f", 3200, 1], ["f", 16000, 1]])
    fan4 = fan(4.0)
    sig("fan4", fan4)
    sig("fan2_seed4", fan(2.0, seed=4))
    sig("syll", syllables(1.5, amp=1600))
    sig("tone_2s", tone(2.0))
    sig("tone_05", tone(0.5))
    escape = [{"z": 9600}, {"ref": "tone_1s", "n": 32000}, {"ref": "fan4", "n": len(fan4)}]
    n = 9600 + 32000 + len(fan4)
    step = RATE * 40 // 1000 * 2
    cases["fan_after_speech_ends"] = run({"rate": RATE}, escape, chunked(n, step))
    again = escape + [{"ref": "tone_1s", "n": 32000}, {"ref": "fan2_seed4", "n": 64000}]
    cases["fan_is_the_room_now"] = run({"rate": RATE}, again, chunked(n + 96000, step))
    cases["no_escape_held_open"] = run({"rate": RATE, "noise_escape_ms": 0}, escape, chunked(n, step) + [["utt"]])
    cases["silence_ends_after_hangover"] = run(
        {"rate": RATE}, [{"z": 9600}, {"ref": "tone_1s", "n": 32000}, {"z": 48000}], chunked(89600, step))
    cases["softer_speech_not_noise"] = run(
        {"rate": RATE}, [{"z": 9600}, {"ref": "tone_05", "n": 16000}, {"ref": "syll", "n": 48000}, {"z": 32000}],
        chunked(105600, step))
    cases["speech_loud_never_escapes"] = run(
        {"rate": RATE}, [{"z": 9600}, {"ref": "tone_2s", "n": 64000}, {"z": 32000}], chunked(105600, step))
    nrng = random.Random(1)
    for name in ("en_open_type", "fr_open_type", "ar_open_type", "en_stop"):
        pcm, rate = read_wav(VOICE / f"{name}.wav")
        pcm = resample(pcm, rate, RATE)
        a = array.array("h")
        a.frombytes(pcm + silence(1.5))
        noisy = array.array("h", (max(-32768, min(32767, x + int(nrng.gauss(0, 30)))) for x in a)).tobytes()
        sig("say_" + name, noisy)
        cases["recorded_" + name] = run({"rate": RATE}, [{"ref": "say_" + name, "n": len(noisy)}],
                                        chunked(len(noisy), step))
    # Edge settings.
    cases["max_utterance_cap"] = run({"rate": 8000, "max_utterance_s": 0.5}, [{"sq": 16000, "a": 8000, "p": 40}],
                                     chunked(32000, 320) + [["flush"]])
    cases["start_ms_zero"] = run({"rate": 8000, "start_ms": 0}, [{"z": 640}, {"sq": 800, "a": 3000, "p": 16}],
                                 chunked(2240, 160) + [["flush"], ["flush"]])
    cases["hangover_zero"] = run({"rate": 8000, "hangover_ms": 0}, [{"sq": 2000, "a": 3000, "p": 16}, {"z": 640}],
                                 chunked(4640, 160))
    cases["flush_then_voice_restarts"] = run(
        {"rate": 8000}, [{"sq": 2000, "a": 3000, "p": 16}, {"sq": 2000, "a": 3000, "p": 16}],
        [["fs", 4000, 160, 1], ["flush"], ["utt"], ["fs", 4000, 160, 0], ["flush"]])
    cases["odd_chunks"] = run({"rate": 16000}, [{"lcg": 5, "n": 3000, "a": 20}, {"sq": 8000, "a": 5000, "p": 73},
                                                {"lcg": 6, "n": 12000, "a": 20}],
                              chunked(46000, 641) + [["utt"], ["flush"]])
    cases["one_byte_chunks"] = run({"rate": 1000, "start_ms": 4, "hangover_ms": 6},
                                   [{"sq": 20, "a": 9000, "p": 2}, {"z": 30}], chunked(70, 1))

    fixture = {"rms": rms, "int_true_div": div, "signals": signals, "cases": cases}
    text = json.dumps(fixture, separators=(",", ":"))
    (OUT / "audio_vad.json").write_text(text)
    print("audio_vad.json", len(text), "bytes,", len(cases), "cases,", len(rms), "rms")

    # ---- sweeps
    srng = random.Random(2026)
    sweeps = []
    for k in range(70):
        rate = srng.choice([8000, 8000, 16000, 16000, 22050, 24000, 44100, 48000, 1000, 11025])
        params = {"rate": rate}
        for name, choices in (("margin_db", [12.0, 6.0, 20.0, 0.0]), ("min_db", [-45.0, -30.0, -60.0]),
                              ("start_ms", [90, 0, 20, 200, 45]), ("hangover_ms", [500, 0, 100, 250, 333]),
                              ("noise_escape_ms", [750, 0, 300, 120]), ("noise_escape_db", [10.0, 3.0, 20.0]),
                              ("noise_steady_db", [6.0, 1.5, 12.0]), ("max_utterance_s", [20.0, 0.4, 1.0, 0.0]),
                              ("noise_db", [-60.0, -40.0, -90.5, -20.0])):
            if srng.random() < 0.35:
                params[name] = srng.choice(choices)
        stream, total = [], 0
        budget = int(rate * srng.uniform(0.6, 2.4)) if rate <= 16000 else int(rate * srng.uniform(0.3, 0.9))
        while total < budget:
            n = srng.randrange(rate // 50, rate // 2)
            kind = srng.random()
            if kind < 0.3:
                stream.append({"z": 2 * n})
            elif kind < 0.75:
                stream.append({"lcg": srng.randrange(1 << 63), "n": n,
                               "a": srng.choice([1, 3, 30, 100, 300, 1000, 3000, 8000, 20000, 32767])})
            else:
                stream.append({"sq": n, "a": srng.choice([50, 400, 3000, 8000, 32767]), "p": srng.randrange(2, 200)})
            total += n
        nbytes = 2 * total + srng.choice([0, 0, 1])
        if nbytes % 2:
            stream.append({"b": P.b64(b"\x7f")})
        ops, pos = [], 0
        piece = srng.choice([rate // 50 * 2, rate * 30 // 1000 * 2, 641, 160, 1000, 2 * srng.randrange(1, 900)])
        while pos < nbytes:
            r = srng.random()
            if r < 0.03:
                ops.append(["flush"])
            elif r < 0.06:
                ops.append(["utt"])
            elif r < 0.08:
                ops.append(["f", 0, 1])
            else:
                n = min(nbytes - pos, piece if srng.random() < 0.8 else srng.randrange(1, 4 * piece))
                ops.append(["f", n, int(srng.random() < 0.7)])
                pos += n
        ops.append(["flush"])
        sweeps.append(run(params, stream, ops))
    text = json.dumps({"cases": sweeps}, separators=(",", ":"))
    (OUT / "audio_vad_sweeps.json").write_text(text)
    print("audio_vad_sweeps.json", len(text), "bytes,", len(sweeps), "cases")


if __name__ == "__main__":
    main()
