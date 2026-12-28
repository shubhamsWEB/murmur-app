## What changed

<!-- A sentence or two on what this pull request does and why. -->

Closes #

## How it was tested

<!-- Commands you ran, or what you tried by hand (Mac / Windows). -->

- [ ] `swift test` passes (Mac)
- [ ] `cargo test` passes in `shell/src-tauri` (Windows), if the change touches the Windows app

## Checklist

- [ ] One change per pull request; the title says what it does
- [ ] Mac and Windows: I said below whether the other platform needs the same change
- [ ] Speech stays on the device by default; anything online is off until the user turns it on, and says so where it's turned on
- [ ] Meeting files (Markdown and SRT) still come out byte for byte the same from both apps, if touched
- [ ] New dependencies allow Murmur to stay MIT (no GPL)
- [ ] No API keys, recordings of other people, or personal files are committed
- [ ] I agree my work is released under the [MIT licence](../LICENSE)
