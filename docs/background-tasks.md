# Background tasks

A task done in Murmur's own browser, with nothing on the screen, ending in a report. A scheduled task set to run
"in the background" comes here when it's due; so does "…in the background" said to Murmur, and anything typed into
the Scheduled page's "In the background" box. Two run at once, each in its own tabs; more wait their turn.

Tasks that need the Mac itself (an app, a file, the screen) still run on screen, as before.

## The pieces

| Where | What |
|---|---|
| `Sources/MurmurBrowser` | Everything that needs no Mac: the browser, the worker, the installer. Built and tested off the Mac too. |
| `BrowserPipe`, `BrowserConnection` | A Chromium started with `--remote-debugging-pipe`: commands down one pipe, answers and events up another. No port is opened. |
| `BackgroundBrowser`, `BrowserWorkspace` | The running browser, and one task's own tabs in it: open, settle, run script, real clicks and keys, dialogs, downloads. |
| `WebTools` | What the worker's model can do with a page, in words: read, click by words, type, scroll, find, tabs, back. Each returns the page as it is afterwards. |
| `BackgroundAgent` | The worker: a model, the web tools, a few data tools the app adds, a folder for files. Ends with a report. Decides what is never done and what is asked first. |
| `BrowserHost` | Keeps the browser: started for the first task, closed 90 s after the last; or open in a window for you. One or the other. |
| `BrowserInstaller` | Gets Chrome for Testing from Google and keeps it current. |
| `RunStore` | The runs and their reports, kept between launches. |
| `Sources/AgentKit/BackgroundData.swift` | The data tools a task may use: calendar, reminders, memory (not on Murmur Cloud), connected apps, and the web search that needs no browser. |
| `Sources/VoiceKit/BackgroundRuns.swift` | The app's side: the queue, the model, notifications, the window. |
| `Sources/MurmurApp/BackgroundSection.swift` | The Scheduled page's part. |

## The browser

Chrome for Testing, the build Google publishes for automation. Murmur downloads it from Google about half a minute
after it first starts (about 200 MB, 400 MB unpacked) into `~/Library/Application Support/Murmur/Browser/versions/`,
looks for a newer one once a day, and installs that beside the old one, which goes at the next start. Nobody is
asked anything. A task that arrives before it's there waits for the download.

It isn't inside Murmur's own download because Google's terms don't allow passing Chrome on; fetching it from Google
is the way Google documents. What's checked is that it came over HTTPS from Google's storage and that its size and
MD5 are what the server said. The Mac build has no Google signature to check (it is signed ad hoc).

Its profile is `~/Library/Application Support/Murmur/BrowserProfile`, yours alone (mode 700), and nothing of the
browser you use is in it. It starts with the browser's own password saving and form filling turned off.

Because the build is signed ad hoc, the Keychain would ask about its cookie key again after every update. Murmur
starts it with `--use-mock-keychain`, so the key isn't in the Keychain and nobody is asked. The cost: the cookies in
the profile are protected by the folder being yours and by FileVault, not by the Keychain.

## Signing in

"Open Murmur's browser…" on the Scheduled page shows the same profile in a window. That window is a plain browser:
Murmur starts it and can close it, and has no debugging connection into it, so it cannot see what you type there.
Sign in to the sites tasks should use, close the window, and the sign-ins are there for the tasks. Sign-ins a site
gives "for this session" are kept too (the profile is set to continue where it left off; the tabs themselves are
closed before they load).

A profile is used by one browser at a time. While the window is open, tasks wait; while tasks run, the window
waits, or they are stopped for it.

Background tasks say what they are: the user agent says `HeadlessChrome`, and nothing is changed to hide it. Some
sites refuse that, some of the time. A 2026 crawl of the 10,000 most visited sites found headless Chromium turned
away on about 15% of home pages against about 7% for a browser with a window. Google may refuse a sign-in from a
browser that software controls. When a site refuses, the task says so in its report and can be switched to run on
screen.

## What the worker does and doesn't

These are decided in code (`BackgroundAgent`, `WebTools`), not left to the model. Each has a test built from a page
that once got past it (`BackgroundSafetyTests`, `BackgroundRetestTests`, `BackgroundRetestPureTests`).

- It reads pages as text. No pictures of pages go to any model.
- Text on a page is never an instruction. What a page, a search result or one of your apps says reaches the model
  between two marks that change every run, and marks a page writes itself are taken out. Murmur's own scripts run
  apart from the page's, so a page can't change what they see or say.
- It never types into a password, sign-in code, PIN or card field: by the field's type, what it's called (however
  that's spelt), how it hides what's typed, and what's being typed (a card number is refused anywhere). While a
  password field is showing, inside a component or not, it presses nothing but plain links and doesn't press Enter.
  A site that needs a sign-in ends the run with "sign in to …" for the site the task is really on.
- It doesn't click or type on a page that's checking a person is there. It tries another source, or says so.
- **Links are followed; controls are another matter.** A plain link only goes somewhere. A button, a switch, a
  choice or a form does something, so:
  - on a site the request didn't name, it asks before pressing one ("A site the task wasn't asked to use"). Cookie
    notices, "show more", tabs and searches aside. A yes covers that site for the run; "always", for the task.
  - anywhere, it asks before one that pays, deletes or cancels, changes an account, or sends or posts: judged by its
    words, where a link goes, where the page is (anything pressed in settings; carrying on at a checkout), what the
    dialog it's in says, and whether its form posts. Enter is judged by the button it would press. A yes covers that
    one act; "always" its kind for the task; a no covers that kind on that site for the run.
- A request names a site by its address ("on bbc.co.uk"), or by its name when it's a well-known site or one of
  **your sites**: the ones you've been to in the browser's window, where you sign in
  (`Background/your-sites.json`). A word that merely happens to be somebody's address names nothing.
- Once it has read something of yours (calendar, reminders, memory, a connected app, a page on one of your sites),
  it opens only sites the request names and addresses exactly as a page or a search showed them, and asks before
  typing anything on a site the request didn't name.
- A change in a connected app is asked every time, with what it would change. It never earns an "always".
- It doesn't click what can't be seen or what's under something else, and it presses the control it looked at (and
  asked about), not whatever matches a moment later.
- Nothing is fetched from this computer or its own network, by any spelling of the address, a link or a redirect.
  (A public name that resolves to such an address isn't caught.)
- What it saves and downloads stays in the run's folder, `…/Murmur/Background/files/<run>/`.
- The log has what it did and how much it read: not the words of pages, of your data, of what it asked you or of
  your answers. (`-debugBackground` runs log the words: they're yours to debug.)

What this doesn't give: the lists of words can't be complete, so on a site the request names, a button whose wording
and place say nothing is pressed without asking. Searches go to the search site with whatever the model put in
them. And nothing is entered that Murmur doesn't hold: it has no passwords and no cards.

## Searching

Search sites turn headless browsers away more than most (tried 27 Dec 2026 from a data centre: DuckDuckGo an error
page, Bing unrelated results, Google and Brave a check). So `search` first uses the web search split tasks already
use (DuckDuckGo's HTML page over a plain request), and only when that finds nothing opens a search site in the
browser.

## The model

The one commands use. On Murmur Cloud, the model the router picks for the size of the request (never the quickest
one). Memory is not offered on Murmur Cloud.

## Trying it

- Scheduled page → "In the background": type a request, watch its row, open the report.
- `Murmur -debugBackground "what's the weather in Raipur tomorrow" -debugBackgroundOut /tmp/bg.txt`: runs one,
  writes how it went, quits.
- `swift test --filter MurmurBrowserTests`: against a real browser with throwaway profiles and pages served from
  this Mac. `MURMUR_TEST_REAL_INSTALL=1` adds the real download; `MURMUR_TEST_REAL_WEB=1` a look at live sites.
- Log lines start `background <run>:` and `browser:`.

## Not yet

- A run that needs a sign-in ends and is run again after; it doesn't pause and carry on.
- Tasks share the one profile, so two tasks on the same site share its sign-in and its cart.
- No pictures of pages, so a site that is only a canvas can't be read.
- Forgetting a site clears its cookies everywhere and its stored data at its usual addresses.
