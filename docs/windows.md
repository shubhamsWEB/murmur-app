# Murmur for Windows

Murmur for Windows does what the Mac app does in the same sidebar window: dictation (English, Hinglish and 25
European languages), AI clean-up, voice commands and file search.

1. [Download **Murmur-Windows-Setup.exe**](https://github.com/shubhamsWEB/murmur-app/releases/latest/download/Murmur-Windows-Setup.exe)
   and run it. It installs for your account only, so it needs no admin rights.
2. The installer isn't code-signed yet, so Windows warns about it. If Chrome blocks the download, open its downloads
   (Ctrl + J) and choose **Keep**. If SmartScreen says it protected your PC, click **More info → Run anyway**.
3. Choose the folders Murmur may search. The search model (865 MB) and the speech model (about 650 MB) download by
   themselves.
4. Hold **Ctrl + Windows**, speak, and let go: the words are typed where your cursor is. Right Ctrl or Right Alt can
   be the key instead (Settings, where you also pick the microphone and the language).

| Keys | Does |
|---|---|
| Hold **Ctrl + Windows** | Talk. Let go, and it's typed or done. |
| Double-tap **Ctrl + Windows** | Hands-free: talk as long as you like, tap again to finish. **Esc** cancels. |
| Hold **Ctrl + Windows + Alt** | Always a command, never typed (as **fn + ⌃** on the Mac). |
| Hold **Ctrl + Windows + Shift** | Always typed as you said it, never a command. |
| **Ctrl + Shift + Space** | Search your files by describing them. |

Commands open and close apps, open Settings pages, folders and websites (in the browser you name), change the volume
and brightness, control media, write in an app, open your files by description, work on selected text ("summarise
this", "make this more formal") and run PowerShell commands, asking you before anything that changes something. They
need a model, chosen in **Settings → Commands & AI**: Murmur Agent on the PC (a 2.8 GB download, nothing else to
install), another model in [Ollama](https://ollama.com), your own Claude, OpenAI or Sarvam key, or Murmur Cloud. Common
ones ("open Spotify", "volume 30") need none. Press **Esc** (or choose **Stop Command** in the tray) to stop a
command after the step it's on; a new command stops the one before it. When Murmur asks something ("Which file do you
mean?"), say the answer and the same command carries on. Murmur also reads the window in
front and clicks buttons, links and tabs by their words.

AI clean-up uses **Murmur Cleanup**, Murmur's own small model trained only to tidy dictation, once it's downloaded
(0.5 GB through Ollama, from **Settings → Commands & AI → Clean-up model**). Until then, or with **Same as commands**
chosen, it uses the commands' model.

The Murmur button sits above the taskbar (drag it anywhere; click it to open Murmur), and the listening pill grows out
of it while you talk.

It needs 64-bit Windows 10 or 11. Speech runs on the processor through [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx):
NVIDIA's Parakeet for English and the European languages, and Oriserve's
[Whisper-Hindi2Hinglish-Apex](https://huggingface.co/Oriserve/Whisper-Hindi2Hinglish-Apex) for Hinglish, as on the Mac.
Hinglish is a 1 GB model and takes a few seconds per dictation on a processor alone; on some PCs it doesn't load yet,
and Murmur says so. With these, nothing you say leaves the PC.

Murmur for Windows updates itself, as the Mac app does.
