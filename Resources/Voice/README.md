# Murmur's English voice

SVARANVA-1 by Abhitodan (https://huggingface.co/Abhitodan/svaranva-1-voice), Apache License 2.0, as it was at revision
`2e774907888fe9b8d8f35afe841a2a464f9ce362`. Its license and notices are in `scripts/licenses/voice`.

Only the files Murmur needs, unchanged. A fixed copy, not a download: what speaks is what was tested. `Sources/MurmurVoice`
runs it on the Mac and, in `murmur-engine voice-service`, on Windows.

| File | What it does |
| --- | --- |
| `prosody.onnx` | How long, how high and how loud each sound is |
| `decoder.onnx` | The filters that shape the voice |
| `english.tsv.gz`, `more_words.tsv.gz` | How words and names are said |
| `guess.onnx`, `guess.json` | A guess for words in neither list |
| `phonemes.json` | The sounds it knows |
