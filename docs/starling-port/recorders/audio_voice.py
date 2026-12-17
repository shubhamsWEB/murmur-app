"""Records starling/audio/voice.py (VoicePipeline, stt_failure_reason) for the Rust and Swift ports.

Run with the venv Python, isolated, from outside the checkout:
  .../starling-src/venv/bin/python -I docs/starling-port/recorders/audio_voice.py
Writes tests/fixtures/audio_voice.json.

A script runs one VoicePipeline on a fake clock (voice.py's and early.py's `time`), with a scripted STT and decider
that answer after a number of ticks. The harness drives the ticks: for each chunk it advances the clock by the
chunk's duration, wakes the fakes that are due and lets the loop settle, then hands the pipeline the chunk and lets
the loop settle again. After the last chunk (or a source error) it keeps ticking (30 ms each) until run() ends.
Every phase reaches quiescence, so the result does not depend on how a runtime orders tasks within a phase.

Script: rate, chunk (bytes), stream (audio_pcm spec), end ("ok" or an OSError message raised after the chunks),
pipeline settings, stt {words|texts, delays (ticks per call, cycling; -1 never), errors {call: kind}, late [calls that
return their text when cancelled]}, decider (null for none) {answers {question: p}, by_text [[substring, {question:
p|null}]], delays, outcomes {call: fail|timeout|empty|none}}, intent_waits_final.
Recorded: one row per tick [events, STT calls, decider calls, callback calls], and at the end the events, the
callbacks in order, every STT call [bytes, hash, rate], every decider call [questions, text], the VAD's speech
snapshot sizes, stt_failures, had_final_decision_failure, and the outcome ("ok", the error text, or "hang").
"""

import asyncio
import importlib.util
import json
import random
from pathlib import Path
from types import SimpleNamespace

import httpx

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("audio_pcm", HERE / "audio_pcm.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

import starling.audio.early as early_mod  # noqa: E402
import starling.audio.voice as voice  # noqa: E402
from starling.audio.vad import EnergyVAD  # noqa: E402
from starling.decide.base import Answer  # noqa: E402

OUT = HERE.parents[2] / "shell/starling/clients/brain/agent/tests/fixtures"
CLOCK = SimpleNamespace(t=0.0)
voice.time = SimpleNamespace(monotonic=lambda: CLOCK.t, perf_counter=lambda: CLOCK.t)
early_mod.time = SimpleNamespace(perf_counter=lambda: CLOCK.t)
SNAPSHOTS = []


class RecordingVAD(EnergyVAD):
    def feed(self, pcm, **kwargs):
        events = super().feed(pcm, **kwargs)
        SNAPSHOTS.extend(len(e.pcm) for e in events if e.kind == "speech")
        return events


voice.EnergyVAD = RecordingVAD


class Ticks:
    def __init__(self):
        self.now, self.waiting = 0, []

    async def wait(self, n):
        if n == 0:
            await asyncio.sleep(0)
            return
        if n < 0:
            await asyncio.Future()
        ev = asyncio.Event()
        self.waiting.append((self.now + n, ev))
        await ev.wait()

    def tick(self):
        self.now += 1
        keep = []
        for due, ev in self.waiting:
            if due <= self.now:
                ev.set()
            else:
                keep.append((due, ev))
        self.waiting = keep


ERRORS = {
    "http503": lambda: RuntimeError("STT HTTP 503: upstream exploded"),
    "http401": lambda: RuntimeError("local STT HTTP 401: denied"),
    "nokey": lambda: RuntimeError("no API key for STT openai:gpt-4o-mini-transcribe"),
    "value": lambda: ValueError("anything else, with details"),
    "timeout": lambda: httpx.ReadTimeout("slow"),
    "connect_timeout": lambda: httpx.ConnectTimeout("slow"),
    "connect": lambda: httpx.ConnectError("refused"),
    "protocol": lambda: httpx.RemoteProtocolError("bad"),
}


def cycle(xs, i, default=0):
    return xs[i % len(xs)] if xs else default


class SttFake:
    name = "fake:voice"

    def __init__(self, cfg, ticks):
        self.cfg, self.ticks, self.calls = cfg, ticks, []

    def text_for(self, i, pcm, rate):
        if "texts" in self.cfg:
            t = self.cfg["texts"]
            return t[min(i, len(t) - 1)]
        words = self.cfg["words"].split()
        n = max(1, min(len(words), int(len(pcm) / 2 / rate * 3)))
        return " ".join(words[:n])

    async def transcribe(self, pcm, rate):
        i = len(self.calls)
        self.calls.append([len(pcm), P.fnv(pcm), rate])
        try:
            await self.ticks.wait(cycle(self.cfg.get("delays", []), i))
        except asyncio.CancelledError:
            if i in self.cfg.get("late", []):
                return self.text_for(i, pcm, rate)  # a backend that returns its result during cancellation
            raise
        kind = self.cfg.get("errors", {}).get(str(i))
        if kind:
            raise ERRORS[kind]()
        return self.text_for(i, pcm, rate)


class DeciderFake:
    name = "fake"

    def __init__(self, cfg, ticks):
        self.cfg, self.ticks, self.calls = cfg, ticks, []

    async def decide(self, questions, *, text="", images=(), state=None):
        i = len(self.calls)
        self.calls.append([[q.name for q in questions], text])
        await self.ticks.wait(cycle(self.cfg.get("delays", []), i))
        o = self.cfg.get("outcomes", {}).get(str(i))
        if o == "fail":
            raise RuntimeError("offline")
        if o == "timeout":
            raise TimeoutError()
        if o == "empty":
            return []
        ans = dict(self.cfg.get("answers", {}))
        for sub, d in self.cfg.get("by_text", []):
            if sub in text:
                ans.update(d)
        return [Answer(q.name, q.kind, probability=None if o == "none" else ans.get(q.name, 0.5)) for q in questions]


async def settle():
    for _ in range(30):
        await asyncio.sleep(0)


def chunks_of(sc):
    pcm = P.build(sc["stream"])
    n = sc["chunk"]
    return [pcm[i : i + n] for i in range(0, len(pcm), n)]


async def play(sc):
    CLOCK.t = 0.0
    SNAPSHOTS.clear()
    ticks = Ticks()
    stt = SttFake(sc["stt"], ticks)
    decider = DeciderFake(sc["decider"], ticks) if sc["decider"] is not None else None
    log, final_seen = [], asyncio.Event()

    async def on_intent(text):
        log.append(["intent", text])
        if sc.get("intent_waits_final"):
            await final_seen.wait()
            log.append(["intent_done", text])

    def on_final(text):
        log.append(["final", text])
        final_seen.set()

    p = sc["pipeline"]
    pipe = voice.VoicePipeline(stt, decider, partial_every_s=p["partial_every_s"], act_threshold=p["act_threshold"],
                               min_words_for_intent=p["min_words_for_intent"], early=p["early"],
                               on_intent=on_intent, on_final=on_final)
    q = asyncio.Queue()
    rate = sc["rate"]

    async def source():
        while True:
            item = await q.get()
            if item is None:
                return
            if isinstance(item, str):
                raise OSError(item)
            yield item, rate

    task = asyncio.ensure_future(pipe.run(source()))
    trace = []

    def row():
        return [len(pipe.events), len(stt.calls), len(decider.calls) if decider else 0, len(log)]

    async def step(dt, item):
        CLOCK.t += dt
        ticks.tick()
        await settle()
        if item is not False:
            q.put_nowait(item)
        await settle()
        trace.append(row())

    chunks = chunks_of(sc)
    for c in chunks:
        await step(len(c) / 2 / rate, c)
    await step(0.03, None if sc["end"] == "ok" else sc["end"])
    for _ in range(400):
        if task.done():
            break
        await step(0.03, False)
    if task.done():
        exc = task.exception()
        outcome = "ok" if exc is None else f"{type(exc).__name__}: {exc}"
    else:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        outcome = "hang"
    events = [[e.kind, e.text, P.fbits(e.t), None if e.probability is None else P.fbits(e.probability),
               P.fbits(e.stt_ms), P.fbits(e.decide_ms)] for e in pipe.events]
    sc.update(trace=trace, events=events, log=log, stt_calls=stt.calls, decider_calls=decider.calls if decider else [],
              snapshots=list(SNAPSHOTS), stt_failures=pipe.stt_failures,
              had_final_decision_failure=pipe.had_final_decision_failure, outcome=outcome)
    return sc


def pipeline(partial_every_s=1.0, act_threshold=0.7, min_words_for_intent=4, early=False):
    return {"partial_every_s": partial_every_s, "act_threshold": act_threshold,
            "min_words_for_intent": min_words_for_intent, "early": early}


def tone_sq(ms, rate, a=8000, p=73):
    return {"sq": rate * ms // 1000, "a": a, "p": p}


def silence(ms, rate):
    return {"z": 2 * (rate * ms // 1000)}


R = 16000
CH = R * 30 // 1000 * 2  # 30 ms chunks


def script(name, stream, stt, decider=None, rate=R, chunk=CH, end="ok", intent_waits_final=False, **pipe):
    return {"name": name, "rate": rate, "chunk": chunk, "stream": stream, "end": end, "pipeline": pipeline(**pipe),
            "stt": stt, "decider": decider, "intent_waits_final": intent_waits_final}


def scripts():
    out = []
    speech = [silence(300, R), tone_sq(2500, R), silence(800, R)]
    acts = {"answers": {"addressed_to_agent": 0.95, "intent_complete": 0.9}}
    words = {"words": "search for jev in the browser please"}
    # test_audio_cli.py
    out.append(script("acts_before_utterance_ends", speech, words, acts, partial_every_s=0.3))
    out.append(script("ignores_background_talk", [tone_sq(800, R), silence(800, R)],
                      {"words": "yeah see you tomorrow"}, {"answers": {"addressed_to_agent": 0.1}}))
    out.append(script("decider_fails", [tone_sq(800, R), silence(800, R)], {"words": "delete the folder"},
                      {"outcomes": {str(i): "fail" for i in range(10)}}))
    out.append(script("no_decider", [tone_sq(800, R), silence(800, R)], {"words": "open mail"}))
    # test_early_stt.py: the final is transcribed in the hangover
    out.append(script("early_final_in_hangover", [silence(200, R), {"r": P.b64(b"\x00\x10\x00\xf0"), "n": 5600},
                                                  silence(900, R)],
                      {"texts": ["search for jev"]}, chunk=640, partial_every_s=60, early=True))
    # test_voice_partial_cancel.py / test_stale_voice.py analogues
    sp = {"r": P.b64(b"\x40\x1f"), "n": 1440}
    for stage in ("transcription", "decision"):
        for fail in (False, True):
            stt = {"texts": ["open my notes app", "open my notes app is what she said"],
                   "delays": [-1, 0] if stage == "transcription" else [0], "late": [0]}
            dec = {"by_text": [["open my notes app", {"addressed_to_agent": 0.95, "intent_complete": 0.95}],
                               ["is what she said", {"addressed_to_agent": 0.05, "intent_complete": 0.05}]],
                   "delays": [-1, 0] if stage == "decision" else [0]}
            out.append(script(f"cancelled_partial_{stage}_{'error' if fail else 'end'}",
                              [sp, sp, silence(500, R)], stt, dec, chunk=2880 if not fail else 2880,
                              end="audio stopped" if fail else "ok", partial_every_s=0))
    out.append(script("each_utterance_can_start_early",
                      [sp, sp, silence(500, R), sp, sp, silence(500, R)], {"texts": ["scroll"]}, chunk=2880,
                      partial_every_s=0, min_words_for_intent=1))
    sp90 = {"r": P.b64(b"\x40\x1f"), "n": R * 90 // 1000}
    out.append(script("late_partial_after_final", [sp90, sp90, silence(500, R)],
                      {"texts": ["an outdated partial transcript", "the final verified transcript"], "delays": [3, 0]},
                      chunk=2880, partial_every_s=0))
    out.append(script("input_failure_cancels_partial", [sp90, sp90], {"texts": ["x"], "delays": [-1]}, chunk=2880,
                      end="synthetic input failure", partial_every_s=0))
    out.append(script("intent_callback_receives_final", [sp90, sp90, silence(500, R)],
                      {"texts": ["open the notes now please", "open the notes now please"]}, chunk=2880,
                      partial_every_s=0, intent_waits_final=True, min_words_for_intent=1))
    # test_voice_snapshots.py: partials only when one can start
    sp2 = {"r": P.b64(b"\x00\x20"), "n": 1600}
    for blocked in (False, True):
        for trailing in (False, True):
            st = [sp2] * 11 + ([{"z": R}] if trailing else [])
            out.append(script(f"snapshots_{'blocked' if blocked else 'free'}_{'silence' if trailing else 'cut'}", st,
                              {"texts": ["speech"], "delays": [-1, 0] if blocked else [0]}, chunk=3200,
                              partial_every_s=0.29))
    # Failures of the final transcription (stt_failure_reason) and of the decision.
    for kind in ERRORS:
        out.append(script(f"final_stt_{kind}", [tone_sq(400, R), silence(700, R)],
                          {"words": "open the mail", "errors": {"0": kind}}, partial_every_s=60))
    for o in ("fail", "timeout", "empty", "none"):
        out.append(script(f"final_decision_{o}", [tone_sq(400, R), silence(700, R)], {"words": "open the mail"},
                          {"outcomes": {"0": o}}, partial_every_s=60))
    out.append(script("decision_fails_then_later_request", [tone_sq(400, R), silence(700, R), tone_sq(400, R),
                                                            silence(700, R)],
                      {"texts": ["private transcript", "next request"]}, {"outcomes": {"0": "timeout"},
                                                                          "answers": {"addressed_to_agent": 1.0}},
                      partial_every_s=60))
    out.append(script("noise_tags_only", [tone_sq(500, R), silence(700, R)], {"texts": ["[BLANK_AUDIO]"]},
                      acts, partial_every_s=0.2))
    out.append(script("slow_stt_and_decider", speech, words,
                      {**acts, "delays": [2, 0, 5]}, partial_every_s=0.25))
    out.append(script("slow_stt", speech, {**words, "delays": [4, 1, 7]}, acts, partial_every_s=0.2))
    out.append(script("threshold_not_met", speech, words,
                      {"answers": {"addressed_to_agent": 0.95, "intent_complete": 0.6}}, partial_every_s=0.3))
    out.append(script("early_and_partials", speech, words, acts, partial_every_s=0.3, early=True))
    out.append(script("flush_open_utterance", [silence(200, R), tone_sq(900, R)], words, acts, partial_every_s=0.3))
    out.append(script("two_utterances", [tone_sq(700, R), silence(700, R), tone_sq(900, R), silence(700, R)],
                      {"texts": ["first thing to do now", "first thing to do now", "and the second thing",
                                 "second request here please", "second request here please now"]},
                      {"by_text": [["second", {"addressed_to_agent": 0.9, "intent_complete": 0.8}]],
                       "answers": {"addressed_to_agent": 0.2}}, partial_every_s=0.25))
    # Random scripts.
    rng = random.Random(31)
    for k in range(40):
        rate = rng.choice([16000, 16000, 24000, 8000])
        st = [silence(rng.randrange(0, 400), rate)]
        for _ in range(rng.randrange(1, 4)):
            st.append(tone_sq(rng.randrange(150, 1500), rate, a=rng.choice([3000, 8000, 20000]), p=rng.randrange(20, 90)))
            st.append(silence(rng.randrange(100, 900), rate))
        if rng.random() < 0.3:
            st.append({"lcg": rng.randrange(1 << 63), "n": rate // 2, "a": 600})
        stt = {"words": "please open the notes app and type hello world now",
               "delays": [rng.choice([0, 0, 1, 2, 4, 8]) for _ in range(rng.randrange(1, 5))]}
        if rng.random() < 0.25:
            stt["errors"] = {str(rng.randrange(0, 6)): rng.choice(list(ERRORS))}
        if rng.random() < 0.2:
            stt["late"] = [rng.randrange(0, 4)]
        dec = None
        if rng.random() < 0.8:
            dec = {"answers": {"addressed_to_agent": rng.choice([0.1, 0.5, 0.7, 0.95]),
                               "intent_complete": rng.choice([0.3, 0.69, 0.7, 0.9])},
                   "delays": [rng.choice([0, 0, 1, 3]) for _ in range(rng.randrange(1, 4))]}
            if rng.random() < 0.3:
                dec["outcomes"] = {str(rng.randrange(0, 5)): rng.choice(["fail", "timeout", "empty", "none"])}
            if rng.random() < 0.3:
                dec["by_text"] = [["type", {"addressed_to_agent": 0.99, "intent_complete": None}]]
        chunk = rng.choice([rate * 30 // 1000 * 2, rate * 20 // 1000 * 2, 1000, 2 * rng.randrange(50, 900)])
        out.append(script(f"random_{k}", st, stt, dec, rate=rate, chunk=chunk,
                          end="ok" if rng.random() < 0.9 else "audio stopped",
                          intent_waits_final=False if rng.random() < 0.15 else False,
                          partial_every_s=rng.choice([0, 0.1, 0.3, 1.0]), act_threshold=rng.choice([0.7, 0.5, 0.9]),
                          min_words_for_intent=rng.choice([1, 2, 4]), early=rng.random() < 0.4))
    return out


async def record_all():
    return [await play(sc) for sc in scripts()]


def main():
    recorded = asyncio.run(record_all())
    reasons = []
    for kind, make in ERRORS.items():
        reasons.append([kind, voice.stt_failure_reason(make())])
    fixture = {"scripts": recorded, "reasons": reasons,
               "intent_complete": voice.INTENT_COMPLETE.instructions}
    text = json.dumps(fixture, ensure_ascii=False, separators=(",", ":"))
    (OUT / "audio_voice.json").write_text(text, encoding="utf-8")
    print("audio_voice.json", len(text.encode()), "bytes,", len(recorded), "scripts")
    for sc in recorded:
        kinds = [e[0] for e in sc["events"] if e[0] != "partial"]
        print(f"  {sc['name']}: {sc['outcome']} {kinds} log={sc['log']} stt={len(sc['stt_calls'])} "
              f"dec={len(sc['decider_calls'])} fail={sc['stt_failures']}")


if __name__ == "__main__":
    main()
