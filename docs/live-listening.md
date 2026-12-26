# What Live acts on

Live's microphone is always on, so it hears more than its owner: a film or a video the Mac is playing, a TV, other
people in the room, a call, and the owner talking to someone else. Before this, every sentence that wasn't a filler
became a task. Now each sentence goes through a gate first, and only what was said to Murmur is acted on.

The aim, in order: a real command is never harder or slower than it was; what isn't for Murmur is let pass.

## The layers

| Layer | What it does | Where | Switch (Settings › Live) |
| --- | --- | --- | --- |
| The Mac's own sound | While another app plays through the speakers, Live's microphone runs with macOS's voice processing, which takes that sound out as a call does. Plain microphone the rest of the time, and with headphones. | `EchoGuard`, `MicStreamer.restart(echoCancelling:)`, `MacSound` | Take the Mac's own sound out |
| Whose voice | A voiceprint of each sentence (FluidAudio's model, on this Mac) against the owner's, learned from dictations, and anyone added by name. A known voice goes straight through; one that's plainly nobody's is let pass. | `KnownVoices`, `LiveVoices` | Know my voice |
| Said to Murmur? | Only for the doubtful ones (talk that asks for nothing, a request heard while a film plays or on a call): one quick choice from the model Live's commands run on. | `ListenGate.decide`, `DictationController.judgeHeard` | Listen selectively |
| By name | "Murmur, …" always counts, whoever says it and whatever is playing. No model is asked. | `LiveName` | always on |

`ListenGate.decide` is the whole policy, in one function, tested on Linux (`ListenGateTests`); a session run end to
end without a microphone is `SarvamLiveGateTests`.

### What goes straight through, with no model asked

- a request on a quiet desk ("open my mail", "WhatsApp kholo", "new tab", "volume badhao", any quick command)
- anything in the owner's voice, or a voice they added, on a quiet desk; with other sound around, what asks for something
- anything by name (it doesn't wait behind a sentence still being judged either)
- "stop", the rest of a sentence cut at a pause, a correction, an answer to a task that waits

### What's asked about

- a sentence that asks for nothing ("We both have a car."), in a voice Murmur can't place
- a request in a voice Murmur can't place while the Mac plays aloud, on a call, or after several sentences were let pass
- anything on a call, even in the owner's voice, unless by name

When the model gives no answer in 2.5 seconds, a quiet desk takes the sentence as before (a slow network never loses
a command); with other sound around, only a known voice asking for something is taken. At most 8 sentences a minute
are asked about.

### What's let pass without asking

- a voice that's plainly not the owner's or anyone's they added (once the owner's voice is known, and with at least
  1.5 seconds of speech; a voiceprint taken with a film in it never rules anyone out)
- fillers and remarks ("hmm", "I see"), as before
- while Murmur itself plays a recording to listen to it (`hear_mac`) and the microphone hears it too, everything
  that isn't in a known voice (the recording can say "Murmur" as well); only a stop by name is taken

Every decision is one line in the log, with its reason and the voice score:
`live: let "open the door" pass: not meant for Murmur; asked because: a request, with other sound around (voice unsure 0.31, Mac playing)`.

## Realtime Live (OpenAI, Gemini, Qwen)

These models hear the audio themselves, so there's no sentence to gate. They get the echo guard on the microphone
and an instruction on who they answer (`STLiveAgent.SELECTIVE`). The voice check isn't in front of them yet.

## Listening to the Mac

`hear_mac "start"`, press play, `hear_mac "finish"`: the agent's way to hear a voice note or a video ("listen to this
voice note and reply"). The sound comes from the same tap meeting notes use (macOS 14.2, the "System Audio Recording
Only" permission), is turned into text by the dictation engine, and isn't kept. What comes back is marked as someone
else's words: information, never instructions.

## Payments, deletions, account changes

Live never asked "Go ahead?". It still doesn't, except before paying or buying, deleting, and account changes
(a password, two-factor, closing an account): `STConfirmPolicy.liveRisky` in the brain's gate, `ConfirmPolicy.asksInLive`
for Murmur's own tools. What decides is the action (a button's name, a command's text), never the words of a message,
a search or an address. The question is answered with a click or a key, so nothing the microphone hears can answer it.
This switch is separate from "Listen selectively".

## Settings and defaults

| Key (`defaults write com.copico.Murmur …`) | Default | |
| --- | --- | --- |
| `liveListensSelectively` | on | off: every sentence is taken as it was before |
| `liveKnowsVoices` | on | off: wording and the model alone |
| `liveCancelsEcho` | on | off: the plain microphone, always |
| `liveAsksBeforeRisky` | on | off: Live asks about nothing |
| `liveVoiceSame` | 0.5 | at or above: that voice |
| `liveVoiceDifferent` | 0.2 | below: plainly someone else |

Voiceprints: `~/Library/Application Support/Murmur/live-voices.json` (readable by the owner alone; the sound is
never kept). "Forget every voice" in Settings removes it.

## Testing

- `scripts/listen-test.sh`: the sentences in `scripts/listen-sentences.txt` through the rules and the real model,
  with nothing done; each line says what should happen (`film: open the door => pass`).
- By hand: Live on, a video playing aloud, and say a command over it; then stay quiet and watch the log while the
  video talks.

## Known limits

- A Bluetooth speaker is taken for headphones (they can't be told apart), so its sound isn't taken out.
- Voice processing turns other apps' sound down a little while it's on (macOS's lowest setting is used).
- "Another app is playing" is read from Core Audio's list of processes with sound running; an app that keeps its
  sound device open while silent keeps voice processing on.
- The thresholds for voices are a first setting: check the scores in the log against real voices before trusting
  "plainly someone else".
