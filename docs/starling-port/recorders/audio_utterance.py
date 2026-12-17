"""Records starling/audio/utterance.py (heard_speech, clean_transcript, _norm, is_stop) for the Rust and Swift ports.

Run with the venv Python, isolated, from outside the checkout:
  .../starling-src/venv/bin/python -I docs/starling-port/recorders/audio_utterance.py
Writes tests/fixtures/audio_utterance.json. PCM specs and hashes: audio_pcm.py.
"""

import importlib.util
import json
import random
import sys
import unicodedata
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("audio_pcm", HERE / "audio_pcm.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

from starling.audio import read_wav  # noqa: E402
from starling.audio import utterance as U  # noqa: E402
from starling.audio.sources import resample  # noqa: E402

OUT = HERE.parents[2] / "shell/starling/clients/brain/agent/tests/fixtures"
VOICE = Path("/tmp/claude-0/-home-claude/94c360b3-e83b-5458-8f9b-a9615e7f4cb9/scratchpad/starling-src/repo/tests/fixtures/voice")

TEST_STOP = ["Stop.", "stop", "STOP!", "Stop, stop.", "please stop", "Starling, stop.", "stop it", "Cancel.",
             "never mind", "Arrête.", "arrête !", "Arrêtez.", "arrête-toi", "annule", "para", "Stopp!", "pare", "وقف.",
             "توقف", "توقّف", "قف!", "كفى", "停止。", "やめて", "멈춰", "Стоп!", "रुको"]
TEST_NOT_STOP = ["stop the timer", "open the stopwatch", "type stop", "cancel my subscription", "para el correo",
                 "arrête la musique", "توقف عن التشغيل الآن واغلق النافذة", "[BLANK_AUDIO]", "", "Open the notes fixture"]
TEST_CLEAN = ["[BLANK_AUDIO]", " [ Silence ] ", "(coughing)", "[gunshot]", "*cough*", "♪ ♪", "...", "",
              " Open the notes. [BLANK_AUDIO]", "افتح الملاحظات"]

# Pieces random texts are made of: tags, every punctuation and space kind, marks, scripts, the polite words.
ATOMS = ["stop", "Stop", "STOP", "stopp", "cancel", "never", "mind", "arrête", "arrete", "Arrête", "ARRÊTE", "toi",
         "ça", "ca", "hör", "auf", "aufhören", "para", "el", "توقف", "توقّف", "وقف", "قف", "أوقف", "إلغاء", "الغاء",
         "ألغ", "كفى", "من", "فضلك", "रुको", "बंद", "करो", "रुक", "जाओ", "停", "停止", "停下", "取消", "止めて",
         "やめて", "ストップ", "멈춰", "그만", "정지", "стоп", "Стоп", "хватит", "отмена", "hey", "ok", "okay", "OK",
         "please", "Please", "starling", "Starling", "STARLING", "s'il", "te", "plait", "plaît", "por", "favor",
         "bitte", "the", "timer", "open", "type", "a", "1", "٣", "²", "Ⅻ", "x", "İ", "ß", "Σ", "ΣΑ", "ﬁ", "Å", "Å",
         "é", "é", "ñ", "ő", "́", "ّ", "َ", "⃝", "ः", "ि", "‍", "​",
         "[BLANK_AUDIO]", "[", "]", "(", ")", "*", "(music)", "*laughs*", "[ Silence ]", "♪", "♫", "♪♫",
         " ", "  ", "\t", "\n", " ", " ", "　", "\x1c", "\x1f", "\x85", " ", "᠎",
         ".", ",", "!", "?", "¡", "¿", "'", "’", "‘", "-", "‐", "–", "—", "_", "‿", "«", "»", "“", "”", "„", "(", "{",
         "}", "،", "؟", "。", "、", "！", "…", "·", "/", "\\", "@", "#", "%", "&", "§", "¶", "+", "=", "<", "$", "€",
         "^", "`", "~", "|", "😀", "👍🏽", "🇫🇷", "\U0001d400", "\U000e0001", "﻿", "", "\U0010ffff",
         "͸", "\x00", "\x7f", "­", "؀"]


def main():
    rng = random.Random(42)
    # ---- heard_speech
    signals, heard = {}, []
    for name in ("silence", "cough", "en_stop", "fr_stop"):
        pcm, rate = read_wav(VOICE / f"{name}.wav")
        pcm24 = resample(pcm, rate, 24000)
        signals[name] = P.b64(pcm24)
        heard.append([[{"ref": name, "n": len(pcm24)}], 24000, U.heard_speech(pcm24, 24000)])
    specs = [[], [{"z": 1}], [{"b": P.b64(b"\x00\x80")}], [{"z": 4800}], [{"z": 1439}, {"b": P.b64(b"\x40")}]]
    for _ in range(500):
        segs = []
        for _ in range(rng.randrange(1, 4)):
            r = rng.random()
            if r < 0.4:
                segs.append({"z": rng.randrange(0, 4000)})
            elif r < 0.8:
                segs.append({"lcg": rng.randrange(1 << 63), "n": rng.randrange(0, 1500),
                             "a": rng.choice([1, 2, 3, 4, 5, 6, 8, 10, 20, 100, 30000])})
            else:
                segs.append({"b": P.b64(bytes([rng.randrange(256)]))})
        specs.append(segs)
    for s in specs:
        pcm = P.build(s)
        for rate in (rng.choice([16000, 24000, 8000, 44100, 48000, 22050, 1, 0, 33, 34, 66, 67, -5, 100, 7]),):
            heard.append([s, rate, U.heard_speech(pcm, rate)])
    steps = [[r, max(2, int(r * U._WINDOW_S) * 2)] for r in list(range(-10, 2001)) + [8000, 11025, 16000, 22050, 24000,
                                                                                      44100, 48000, 96000, 192000,
                                                                                      (1 << 53) + 1, 10**15 + 7]]

    # ---- texts
    texts = TEST_STOP + TEST_NOT_STOP + TEST_CLEAN + list(U._STOP_WORDS) + [
        "Stop stop stop", "stop stop stop stop", "stop, Stop", "stop stopp", "hey hey stop please please",
        "ok stop ok", "okay stop", "okstop", "stop ok", "stop okay ok", "please", "hey", "s'il te plaît arrête",
        "arrête s'il te plaît", "por favor para", "bitte stopp", "من فضلك توقف", "توقف من فضلك", "Starling stop",
        "STARLING, STOP!", "starling starling", " - stop - ", "'stop'", "‘stop’", "stop!!!", "¡para!", "never  mind",
        "never-mind", "arrête—toi", "arrête-toi !", "Hör auf!", "AUFHÖREN", "stop\nstop", "stop\tit", "(stop)",
        "[stop]", "stop [noise]", "*stop*", "♪ stop ♪", "stoṕ", "ﬆop", "ＳＴＯＰ", "stop​", "停 停",
        "停。停。停", "取消取消", "İstop", "stoP iT", "never mind please", "please never mind", "ok ok",
        "stop it stop it", "stop-stop", "'", "-", "' - '", "2", "Ⅻ", "x²", "\x00", "\U0010ffff", "﻿ stop"]
    for _ in range(3000):
        texts.append("".join(rng.choice(ATOMS) + rng.choice(["", "", " ", ", ", ". "]) for _ in range(rng.randrange(0, 7))))
    seen, uniq = set(), []
    for t in texts:
        if t not in seen:
            seen.add(t)
            uniq.append(t)
    rows = [[t, U.clean_transcript(t), U._norm(t), U.is_stop(t)] for t in uniq]

    # Every code point alone (no surrogates): where _norm(c) is not c, and the ranges clean_transcript keeps.
    norm_diff, keep, start = [], [], None
    for cp in list(range(0, 0xD800)) + list(range(0xE000, 0x110000)):
        c = chr(cp)
        n = U._norm(c)
        if n != c:
            norm_diff.append([cp, n])
        k = U.clean_transcript(c) != ""
        assert not k or U.clean_transcript(c) == c
        if k and start is None:
            start = cp
        elif not k and start is not None:
            keep.append([start, cp - 1])
            start = None
    if start is not None:
        keep.append([start, 0x10FFFF])

    fixture = {
        "silence_dbfs": U.SILENCE_DBFS, "signals": signals, "heard_speech": heard, "steps": steps,
        "texts": rows, "stop_words": sorted(U._STOP_WORDS), "norm_diff": norm_diff, "clean_keeps": keep,
        "none": [U.clean_transcript(None), U.is_stop(None)],
    }
    text = json.dumps(fixture, ensure_ascii=False, separators=(",", ":"))
    (OUT / "audio_utterance.json").write_text(text, encoding="utf-8")
    print("audio_utterance.json", len(text.encode()), "bytes,", len(rows), "texts,", len(heard), "heard,",
          len(norm_diff), "norm diffs,", len(keep), "keep ranges", sum(r[3] for r in rows), "stops")


if __name__ == "__main__":
    main()
