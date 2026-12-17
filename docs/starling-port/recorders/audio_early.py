"""Records starling/audio/early.py (check_mode, early_enabled, EarlyTranscriber) and stt.voice_stays_local for the
Rust and Swift ports.

Run with the venv Python, isolated, from outside the checkout:
  .../starling-src/venv/bin/python -I docs/starling-port/recorders/audio_early.py
Writes tests/fixtures/audio_early.json.

Each script drives one EarlyTranscriber with recorded audio, a scripted STT and a fake perf_counter, and records its
state after every step. The loop only runs where the script says ("settle": twenty sleep(0)s, enough for every task
to run until it waits on something), so the ports can reproduce the same interleaving: a run started in feed() has not
called the STT until the next settle (or until take() awaits it).

Ops:
  ["feed", nbytes, piece, settle_each, "bytes"|"fn"]  the next nbytes of the stream in pieces; audio is the recording
                                                      so far as bytes, or a function returning it
  ["settle"]
  ["release", i, text|null, fail]   resolve gated STT call i (pre-release allowed); text null: the script's text
  ["release_all", text|null, fail]  every call made so far and not yet released
  ["advance", ms]                   perf_counter += ms / 1000
  ["take"]                          await take()
  ["take_start"] / ["take_join"]    take() as a task (then settle) / await it; while it is pending a row is
                                    ["pending", calls]
  ["cancel"]
STT: {"mode": "instant"|"gated", "text": str} or {"mode": ..., "words": str} (FakeSTT's growing partials: the first
max(1, min(len(words), int(len(pcm) / 2 / rate * 3))) words), "fail": [call indices that raise] (instant mode).
Row: [heard, silent, snap_len, valid, task, len(rest), noise_db bits, started, used, discarded, wait_ms bits, calls]
(+ the result for take / take_join).
"""

import asyncio
import importlib.util
import json
import math
import random
from pathlib import Path
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("audio_pcm", HERE / "audio_pcm.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

import starling.audio.early as E  # noqa: E402
from starling.audio.stt import voice_stays_local  # noqa: E402
from starling.config import Config  # noqa: E402

OUT = HERE.parents[2] / "shell/starling/clients/brain/agent/tests/fixtures"
SIGNALS = {}
CLOCK = SimpleNamespace(t=0.0)
E.time = SimpleNamespace(perf_counter=lambda: CLOCK.t)


class ScriptSTT:
    name = "fake:script"

    def __init__(self, cfg):
        self.cfg, self.calls, self.results, self.gates = cfg, [], {}, {}

    def text_for(self, pcm, rate):
        if "words" in self.cfg:
            words = self.cfg["words"].split()
            n = max(1, min(len(words), int(len(pcm) / 2 / rate * 3)))
            return " ".join(words[:n])
        return self.cfg["text"]

    def gate(self, i):
        return self.gates.setdefault(i, asyncio.Event())

    async def transcribe(self, pcm, rate):
        i = len(self.calls)
        self.calls.append([len(pcm), P.fnv(pcm), rate])
        if self.cfg["mode"] == "instant":
            await asyncio.sleep(0)
            if i in self.cfg.get("fail", []):
                raise RuntimeError("STT HTTP 500")
            return self.text_for(pcm, rate)
        await self.gate(i).wait()
        text, fail = self.results[i]
        if fail:
            raise RuntimeError("STT HTTP 500")
        return self.text_for(pcm, rate) if text is None else text


def row(e, stt):
    t = e._task
    task = "none" if t is None else ("done" if t.done() else "running")
    return [e._heard, e._silent, e._snap_len, e._valid, task, len(e._rest), P.fbits(e.noise_db), e.stats.started,
            e.stats.used, e.stats.discarded, P.fbits(e.stats.wait_ms), len(stt.calls)]


async def settle():
    for _ in range(20):
        await asyncio.sleep(0)


async def play(script):
    CLOCK.t = 0.0
    stt = ScriptSTT(script["stt"])
    e = E.EarlyTranscriber(stt, script["rate"], **script.get("params", {}))
    pcm = P.build(script["stream"], SIGNALS)
    audio, pos, trace, pending = bytearray(), 0, [], None
    for op in script["ops"]:
        k = op[0]
        if k == "feed":
            n, piece, each, mode = op[1:]
            for i in range(0, n, piece):
                chunk = pcm[pos + i : pos + min(n, i + piece)]
                audio.extend(chunk)
                e.feed(chunk, (lambda: bytes(audio)) if mode == "fn" else audio)
                if each:
                    await settle()
                trace.append(row(e, stt))
            pos += n
            continue
        if k == "settle":
            await settle()
        elif k == "release":
            stt.results[op[1]] = (op[2], op[3])
            stt.gate(op[1]).set()
        elif k == "release_all":
            for i in range(len(stt.calls)):
                if i not in stt.results:
                    stt.results[i] = (op[1], op[2])
                    stt.gate(i).set()
        elif k == "advance":
            CLOCK.t += op[1] / 1000
        elif k == "take":
            r = await e.take()
            trace.append(row(e, stt) + [r])
            continue
        elif k == "take_start":
            pending = asyncio.ensure_future(e.take())
            await settle()
        elif k == "take_join":
            r = await pending
            pending = None
            trace.append(row(e, stt) + [r])
            continue
        elif k == "cancel":
            e.cancel()
        trace.append(["pending", len(stt.calls)] if pending is not None else row(e, stt))
    assert pending is None and pos <= len(pcm), script
    e.cancel()
    await settle()
    script["trace"] = trace
    script["calls"] = stt.calls
    return script


def voiced(ms, rate):
    return {"r": P.b64(b"\x00\x10\x00\xf0"), "n": rate * ms // 1000 // 2}


def quiet(ms, rate):
    return {"z": 2 * (rate * ms // 1000)}


def tone(ms, dbfs, rate, hz=200):
    amp = 32768 * 10 ** (dbfs / 20) * math.sqrt(2)
    n = rate * ms // 1000
    return b"".join(int(amp * math.sin(2 * math.pi * hz * i / rate)).to_bytes(2, "little", signed=True)
                    for i in range(n))


def nbytes(stream):
    return len(P.build(stream, SIGNALS))


def ref(name, ms, rate):
    return {"ref": name, "n": 2 * (rate * ms // 1000)}


TEXT = {"mode": "instant", "text": "search for jev"}


def scripts():
    R = 24000
    piece = R * 2 // 50
    SIGNALS["fan"] = P.b64(tone(1000, -48, R, hz=120))
    SIGNALS["t30"] = P.b64(tone(800, -30, R))
    SIGNALS["t40"] = P.b64(tone(600, -40, R))
    SIGNALS["t50"] = P.b64(tone(500, -50, R))

    def s(name, stream, stt=TEXT, ops=None, rate=R, params=None, each=0, mode="bytes", pc=None, tail=("take",)):
        n = nbytes(stream)
        ops = ops or [["feed", n, pc or piece, each, mode]] + [[t] for t in tail]
        return {"name": name, "rate": rate, "params": params or {}, "stt": stt, "stream": stream, "ops": ops}

    out = [
        s("pause_then_release", [voiced(600, R), quiet(400, R)]),
        s("speaking_again_discards", [voiced(600, R), quiet(300, R), voiced(400, R)]),
        s("soft_last_word_over_fan", [ref("fan", 1000, R), ref("t30", 800, R), ref("fan", 500, R), ref("t40", 600, R),
                                      ref("fan", 400, R)]),
        s("fan_alone_keeps", [ref("fan", 1000, R), ref("t30", 800, R), ref("fan", 900, R)]),
        s("soft_last_word_quiet_room", [quiet(300, R), ref("t30", 800, R), quiet(400, R), ref("t50", 500, R),
                                        quiet(300, R)]),
        s("silence_alone", [quiet(2000, R)]),
        s("failed_run_falls_back", [voiced(500, R), quiet(300, R)], stt={**TEXT, "fail": [0]}),
    ]
    a, b = nbytes([voiced(500, R), quiet(300, R)]), nbytes([voiced(400, R), quiet(300, R)])
    out.append(s("second_pause_new_run", [voiced(500, R), quiet(300, R), voiced(400, R), quiet(300, R)],
                 ops=[["feed", a, piece, 0, "bytes"], ["settle"], ["feed", b, piece, 0, "bytes"], ["take"]]))
    # The same requests with the loop running between frames, as in a live session.
    for name, stream in [("live_pause", [voiced(600, R), quiet(400, R)]),
                         ("live_again", [voiced(600, R), quiet(300, R), voiced(400, R)]),
                         ("live_again_twice", [voiced(600, R), quiet(300, R), voiced(400, R), quiet(300, R),
                                               voiced(200, R), quiet(500, R)]),
                         ("live_fan", [ref("fan", 1000, R), ref("t30", 800, R), ref("fan", 500, R), ref("t40", 600, R),
                                       ref("fan", 400, R)]),
                         ("live_quiet_room", [quiet(300, R), ref("t30", 800, R), quiet(400, R), ref("t50", 500, R),
                                              quiet(300, R)])]:
        out.append(s(name, stream, each=1))
        out.append(s(name + "_fn_words", stream, each=1, mode="fn",
                     stt={"mode": "instant", "words": "search for jev and open the first result please"}))
    # Gated STT: the run waits; the release comes before or after the end of the recording.
    g = {"mode": "gated", "text": "open the notes"}
    st = [voiced(600, R), quiet(500, R)]
    n = nbytes(st)
    out.append(s("gated_wait_ms", st, stt=g, ops=[["feed", n, piece, 1, "bytes"], ["take_start"], ["advance", 37.5],
                                                  ["release", 0, None, False], ["settle"], ["take_join"]]))
    out.append(s("gated_done_before_take", st, stt=g, ops=[["feed", n, piece, 1, "bytes"], ["advance", 5],
                                                           ["release", 0, None, False], ["settle"], ["take"]]))
    out.append(s("gated_prerelease", st, stt=g, ops=[["release", 0, "pre released", False],
                                                     ["feed", n, piece, 1, "bytes"], ["take"]]))
    out.append(s("gated_fail", st, stt=g, ops=[["feed", n, piece, 1, "bytes"], ["take_start"],
                                               ["release", 0, None, True], ["settle"], ["take_join"]]))
    out.append(s("gated_empty_text", st, stt=g, ops=[["feed", n, piece, 1, "bytes"], ["release", 0, "   ", False],
                                                     ["settle"], ["take"]]))
    st2 = [voiced(600, R), quiet(300, R), voiced(300, R), quiet(400, R)]
    a = nbytes([voiced(600, R), quiet(300, R)])
    out.append(s("gated_superseded_then_take", st2, stt=g, ops=[
        ["feed", nbytes(st2), piece, 1, "bytes"], ["take"]]))
    out.append(s("gated_superseded_release_rerun", st2, stt=g, ops=[
        ["feed", a, piece, 1, "bytes"], ["release", 0, "first", False], ["feed", nbytes(st2) - a, piece, 1, "bytes"],
        ["take_start"], ["advance", 12], ["release_all", "second", False], ["settle"], ["take_join"]]))
    out.append(s("cancel_running", st, stt=g, ops=[["feed", n, piece, 1, "bytes"], ["cancel"], ["settle"],
                                                   ["take"], ["take"]]))
    out.append(s("cancel_done", st, ops=[["feed", n, piece, 1, "bytes"], ["settle"], ["cancel"], ["take"]]))
    out.append(s("cancel_before_run", st, ops=[["feed", n, piece, 0, "bytes"], ["cancel"], ["settle"], ["take"]]))
    out.append(s("take_twice", st, ops=[["feed", n, piece, 1, "bytes"], ["take"], ["take"]]))
    out.append(s("feed_after_take", st + [voiced(300, R), quiet(400, R)], ops=[
        ["feed", n, piece, 1, "bytes"], ["take"], ["feed", nbytes([voiced(300, R), quiet(400, R)]), piece, 1, "bytes"],
        ["take"]]))
    # Settings, rates and odd pieces.
    out.append(s("pause_ms_600", [voiced(500, R), quiet(400, R)], params={"pause_ms": 600}, each=1))
    out.append(s("pause_ms_0", [quiet(100, R), voiced(200, R), quiet(100, R)], params={"pause_ms": 0}, each=1))
    out.append(s("loud_floor", [ref("fan", 1000, R), ref("t30", 800, R), ref("fan", 600, R)],
                 params={"noise_db": -48.0}, each=1))
    out.append(s("after_margin_wide", [quiet(300, R), ref("t30", 800, R), quiet(400, R), ref("t50", 500, R),
                                       quiet(300, R)], params={"after_margin_db": 30.0, "after_min_db": -45.0}, each=1))
    for rate in (16000, 48000, 8000, 44100, 22050):
        out.append(s(f"rate_{rate}", [voiced(600, rate), quiet(400, rate), voiced(100, rate), quiet(300, rate)],
                     rate=rate, each=1, pc=rate * 2 // 50, stt={"mode": "instant", "words": "one two three four five"}))
    for pc in (959, 1441, 4801):
        out.append(s(f"piece_{pc}", [voiced(600, R), quiet(400, R)], pc=pc, each=int(pc > 900)))
    out.append(s("piece_1", [voiced(300, 1000), quiet(300, 1000)], rate=1000, pc=1, each=1))
    out.append(s("piece_7", [voiced(300, 4000), quiet(300, 4000)], rate=4000, pc=7))
    out.append(s("rate_zero", [voiced(10, 1000), quiet(10, 1000)], rate=0, pc=4, each=1))
    # Random scripts: speech, pauses, soft sounds and a fan; the loop sometimes runs between frames.
    rng = random.Random(9)
    for k in range(60):
        rate = rng.choice([16000, 24000, 24000, 48000, 8000])
        stream = []
        for _ in range(rng.randrange(2, 9)):
            ms = rng.randrange(40, 700)
            r = rng.random()
            n = rate * ms // 1000
            if r < 0.35:
                stream.append({"sq": n, "a": rng.choice([2000, 4096, 9000, 20000]), "p": rng.randrange(20, 120)})
            elif r < 0.6:
                stream.append(quiet(ms, rate))
            else:
                stream.append({"lcg": rng.randrange(1 << 63), "n": n, "a": rng.choice([3, 20, 60, 150, 400, 900, 2500])})
        total = nbytes(stream)
        gated = rng.random() < 0.4
        stt = ({"mode": "gated", "words": "alpha beta gamma delta epsilon zeta eta theta"} if gated else
               {"mode": "instant", "words": "alpha beta gamma delta epsilon zeta eta theta",
                "fail": [i for i in range(6) if rng.random() < 0.15]})
        params = {}
        if rng.random() < 0.3:
            params["pause_ms"] = rng.choice([100, 250, 400])
        if rng.random() < 0.2:
            params["noise_db"] = rng.choice([-70.0, -50.0, -40.0])
        ops, pos = [], 0
        piece = rng.choice([rate * 2 // 50, rate * 2 // 100, 1000, 2 * rng.randrange(1, 800) + rng.choice([0, 1])])
        while pos < total:
            n = min(total - pos, piece * rng.randrange(1, 12))
            ops.append(["feed", n, piece, int(rng.random() < 0.6), rng.choice(["bytes", "fn"])])
            pos += n
            r = rng.random()
            if r < 0.25:
                ops.append(["settle"])
            elif r < 0.35:
                ops.append(["advance", rng.choice([1, 2.5, 20, 133])])
            elif r < 0.45 and gated:
                ops.append(["release_all", rng.choice([None, "early words", ""]), rng.random() < 0.2])
            elif r < 0.48:
                ops.append(["cancel"])
        if gated:
            ops += [["take_start"], ["advance", rng.choice([0, 3, 41])],
                    ["release_all", rng.choice([None, "final words"]), rng.random() < 0.15], ["settle"], ["take_join"]]
        else:
            ops += [["settle"]] if rng.random() < 0.5 else []
            ops.append(["take"])
        out.append({"name": f"random_{k}", "rate": rate, "params": params, "stt": stt, "stream": stream, "ops": ops})
    return out


async def record_all():
    return [await play(sc) for sc in scripts()]


def main():
    recorded = asyncio.run(record_all())
    # No event loop: feed() never starts a run.
    e = E.EarlyTranscriber(ScriptSTT(TEXT), 24000)
    pcm = P.build([voiced(500, 24000), quiet(300, 24000)])
    audio = bytearray()
    for i in range(0, len(pcm), 960):
        audio.extend(pcm[i : i + 960])
        e.feed(pcm[i : i + 960], audio)
    no_loop = {"stream": [voiced(500, 24000), quiet(300, 24000)], "started": e.stats.started, "valid": e._valid,
               "snap_len": e._snap_len, "heard": e._heard, "silent": e._silent}

    modes = []
    for v in [None, "", "auto", "on", "off", " ON ", "Off", "AUTO\n", "　on\x85", "sometimes", "o n", "ＯＮ",
              "İ", "auto ", "Koff", "'", '"', "on'\"", "\x00", "ön", "true", "1", "\tOFF\x1c"]:
        try:
            modes.append([v, E.check_mode(v), None])
        except ValueError as exc:
            modes.append([v, None, str(exc)])
    stts = ["openai:gpt-4o-mini-transcribe", "whisper-local", "whisper-local:x", " WHISPER-LOCAL :m", "Whisper-Local",
            "whisper:small", "whisper:turbo", "parakeet:v3", "canary:180m-flash", "Parakeet:v3", " parakeet:v3",
            "parakeet:v3 ", "fake:x", "", "whisper‐local", "whisper-local :x", "gemini:x", "deepseek:asr",
            "whisper", "parakeet", "openai-compatible:whisper-1"]
    local = [[x, voice_stays_local(Config(stt=x))] for x in stts]
    enabled = []
    for x in stts[:12]:
        for m in ("auto", "on", "off", "sometimes", " Auto ", ""):
            try:
                enabled.append([x, m, E.early_enabled(Config(stt=x, stt_early=m)), None])
            except ValueError as exc:
                enabled.append([x, m, None, str(exc)])
    fixture = {"signals": SIGNALS, "scripts": recorded, "no_loop": no_loop, "modes": modes, "voice_stays_local": local,
               "early_enabled": enabled, "defaults": {"pause_ms": 250, "after_min_db": E.SILENCE_DBFS + 3.0,
                                                      "window_ms": E.WINDOW_MS}}
    text = json.dumps(fixture, ensure_ascii=False, separators=(",", ":"))
    (OUT / "audio_early.json").write_text(text, encoding="utf-8")
    print("audio_early.json", len(text.encode()), "bytes,", len(recorded), "scripts,",
          sum(len(s["calls"]) for s in recorded), "STT calls,", sum(len(s["trace"]) for s in recorded), "rows")
    for sc in recorded[:8]:
        takes = [r[-1] for r in sc["trace"] if len(r) == 13]
        print(" ", sc["name"], "calls", [c[0] for c in sc["calls"]], "take", takes, "stats", sc["trace"][-1][7:10])


if __name__ == "__main__":
    main()
