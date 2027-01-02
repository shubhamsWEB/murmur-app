# Privacy

- **Your voice** is, by default, transcribed on your Mac by NVIDIA Parakeet on the Neural Engine. Audio is held in memory only
  while it’s transcribed, and never saved or sent anywhere.
- **Your files** are indexed on your Mac, only in the folders you choose, with Google DeepMind’s EmbeddingGemma 2.
- **Your screen** is read only while a command needs it, or as you work if you turn on remembering what you work on in **Memory**: the browser page’s text, or the front window’s text and buttons through Accessibility,
  or, if you allow **Screen Recording**, its text read from a picture of the window, on your Mac. The picture isn't
  saved, and it stays on your Mac with one exception, next.
- **Commands** stay on your Mac with the local model. If you choose Claude or OpenAI, the command’s words, the front
  app’s name, any selected text and, when a step reads the screen or a page, that text are sent to that provider.
  Never audio, never files.
- **Murmur Cloud** (optional) gets the command and the screen text it needs. If you use it for dictation or Live, the audio goes
  through it to Sarvam, which turns it into text; Murmur Cloud stores none of it. With your own key, Live's audio goes to
  the provider you chose. Since 1.13, when a command has to look at
  an app that can’t be read as text (a canvas page, icons), a picture of that window goes too, and isn’t kept. The
  picture stays on your Mac when Murmur recognises a password manager, a banking, payment, health or ID page, or a
  password, key or card number on it; no check is perfect, so to keep every picture on your Mac set **Commands & AI ›
  Screenshots go to** to **On this Mac**. With your own Claude or OpenAI key, pictures go to that
  provider only if you choose **The cloud model** there.
- **AI cleanup** (off unless you turn it on) tidies dictation with the same model as commands: on your Mac with the
  local model, or, if you chose Claude or OpenAI, the dictated words are sent to that provider. Never audio.
- **Network use** is otherwise limited to the one-time model downloads from Hugging Face, update checks and, on the
  Mac, the browser Murmur uses for background tasks (about 200 MB from Google, and again when there’s a newer version).

Settings, the index and models live in `~/Library/Application Support/Murmur`.
