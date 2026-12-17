"""Records starling/audio/local_speech.py for the Rust and Swift ports: the catalog (MODELS), SHA-256 as hashlib
computes it (the install check), language() over preferred-language lists, and the language each utterance is told.

Run with the venv Python, isolated, from outside the checkout:
  .../starling-src/venv/bin/python -I docs/starling-port/recorders/audio_local_speech.py
Writes tests/fixtures/audio_local_speech.json.
"""

import hashlib
import importlib.util
import json
import os
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("audio_pcm", HERE / "audio_pcm.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

from starling.audio import local_speech as L  # noqa: E402

OUT = HERE.parents[2] / "shell/starling/clients/brain/agent/tests/fixtures"


def main():
    models = [[s, m.folder, m.repo, m.revision, [[n, *f] for n, f in m.files.items()], m.kind, m.variant,
               list(m.languages)] for s, m in L.MODELS.items()]
    shas = []
    for n in [0, 1, 3, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 1000, 100000]:
        b = P.lcg(n + 1, n // 2 + 1, 32767)[:n]
        shas.append([P.b64(b), hashlib.sha256(b).hexdigest()])
    langs = []
    for supported in [("en", "de", "es", "fr"), ("fr",), ("de", "en")]:
        for speech, lang in [("", ""), ("fr-FR", ""), ("", "de_DE.UTF-8"), ("JA", "es_ES"), ("pt-BR", "C"), ("En", ""),
                             ("x", "fr"), ("de-CH", "en_US")]:
            os.environ["STARLING_SPEECH_LANGUAGE"], os.environ["LANG"] = speech, lang
            langs.append([list(supported), [speech, lang], L.language(supported)])
    fixture = {"models": models, "sha256": shas, "languages": L.language, "RATE": L.RATE, "DEFAULT": L.DEFAULT}
    fixture["languages"] = langs
    text = json.dumps(fixture, separators=(",", ":"))
    (OUT / "audio_local_speech.json").write_text(text)
    print("audio_local_speech.json", len(text), "bytes")


if __name__ == "__main__":
    main()
