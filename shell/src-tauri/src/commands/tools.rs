//! What the model may do on Windows, and its instructions: the Mac's tool list and system prompt (CommandAgent), cut
//! to the tools this PC has: reading the window in front and clicking (UI Automation), browser tabs, screenshots as
//! files and attaching them (screen.rs).

use crate::ai::ToolSpec;
use serde_json::{json, Map, Value};

fn tool(name: &str, description: &str, properties: &[(&str, &str, &str)], required: Option<&[&str]>) -> ToolSpec {
    let mut props = Map::new();
    for (key, kind, detail) in properties {
        props.insert(key.to_string(), json!({"type": kind, "description": detail}));
    }
    let required: Vec<&str> = required.map(|r| r.to_vec()).unwrap_or_else(|| properties.iter().map(|p| p.0).collect());
    ToolSpec { name: name.into(), description: description.into(),
               parameters: json!({"type": "object", "properties": Value::Object(props), "required": required}) }
}

pub fn all() -> Vec<ToolSpec> {
    vec![
        tool("open_app", "Open or switch to an app", &[("name", "string", "app name as spoken")], None),
        tool("quit_app", "Close a running app (asks the user first)", &[("name", "string", "app name")], None),
        tool("hide_app", "Minimise a running app's windows", &[("name", "string", "app name")], None),
        tool("find_apps", "List installed apps matching a name", &[("query", "string", "part of the name")], None),
        tool("list_running_apps", "List the apps with open windows", &[], None),
        tool("open_folder", "Open a standard folder in File Explorer",
             &[("name", "string", "downloads, documents, desktop, pictures, music, videos or home")], None),
        tool("open_settings", "Open a page of Windows Settings (windows update, wifi, bluetooth, display, sound, \
              battery, privacy, apps, default apps, notifications, storage, mouse, keyboard…) or \"store updates\"",
             &[("page", "string", "the page")], None),
        tool("open_file", "Open the user's own file: by its full path or exact name when you know it (a match listed \
              earlier), else a description in the user's own words, e.g. \"lease 2025 pdf\": a clear best match opens, \
              otherwise you get the matches to pick from",
             &[("query", "string", "the file's full path, its exact name, or the user's description")], None),
        tool("search_files", "Search the user's files by meaning and show the results in Murmur's window",
             &[("query", "string", "what to look for")], None),
        tool("open_url", "Open a website, in a named browser if the user said one (\"open youtube on chrome\")",
             &[("url", "string", "address, e.g. github.com or youtube.com"),
               ("browser", "string", "browser to use, e.g. Chrome or Edge; empty for the default")], Some(&["url"])),
        tool("web_search", "Search the web in the browser",
             &[("query", "string", "search terms"), ("browser", "string", "browser to use; empty for the default")], Some(&["query"])),
        tool("site_search", "Search a website in the browser (youtube, google, amazon, flipkart, github, maps, \
              wikipedia, reddit, linkedin, spotify…)",
             &[("site", "string", "the site"), ("query", "string", "what to search")], None),
        tool("set_volume", "Set the output volume", &[("percent", "number", "0 to 100")], None),
        tool("change_volume", "Turn the volume up or down", &[("direction", "string", "up or down")], None),
        tool("mute", "Mute or unmute the sound", &[("on", "boolean", "true to mute")], None),
        tool("media_control", "Play or pause what's playing (a video, a song), or skip to the next or previous",
             &[("action", "string", "pause, play, next or previous")], None),
        tool("set_brightness", "Set the screen brightness to a percentage (a laptop's own screen)",
             &[("percent", "number", "0 to 100")], None),
        tool("brightness", "Make the screen brighter or dimmer", &[("direction", "string", "up or down")], None),
        tool("lock_screen", "Lock the PC", &[], None),
        tool("screenshot", "Take a screenshot and save it as a file (also put on the clipboard): of the window in front, \
              an app's window, or the whole screen. To share it, attach_file the path it gives. Text to keep private \
              (amounts, names, emails) is covered with hide",
             &[("of", "string", "window (default) or screen"),
               ("app", "string", "the app whose window to capture, brought to the front first; empty for the one in front"),
               ("hide", "string", "what to cover, one whole item per line, exactly as it shows (\"₹1,50,000\", \
                 \"priya@sarvam.ai\") or a kind (\"email addresses\", \"amounts\", \"phone numbers\"); never a lone \
                 sign or a single common word")], Some(&[])),
        tool("read_screen", "Read the window in front, in reading order: its text, with every button, link, field and tab \
              numbered where it stands",
             &[], None),
        tool("click", "Click a button, link, tab, menu item or field in the window in front, by its words or its number \
              from the latest read_screen (surer when several share a name). For send, delete, pay, post and the like give \
              the label too: it asks the user first",
             &[("label", "string", "the words on it"), ("number", "number", "its [n] from read_screen, optional"),
               ("near", "string", "when several share those words: what the right one belongs to (a person's name, a \
                 title), as shown after “of:”")], Some(&[])),
        tool("list_tabs", "List the browser's open tabs (every browser window)", &[], None),
        tool("switch_tab", "Switch to the browser tab whose title has these words, in any browser window",
             &[("title", "string", "words from the tab's title")], None),
        tool("attach_file", "Attach a file (a screenshot you took, a document) where the user is: through the page's \
              or app's file chooser, or pasted into the message box",
             &[("path", "string", "the file's full path"),
               ("button", "string", "the attach or upload button's words, when you know them"),
               ("way", "string", "chooser (default) or paste")], Some(&["path"])),
        tool("write_in_app", "Open an app (Notepad, Word, OneNote, Sticky Notes…), start a new document or note, and \
              type the text",
             &[("app", "string", "app name"), ("text", "string", "the full finished text to write"),
               ("new_document", "boolean", "true for a new document (default), false to add to the open one")],
             Some(&["app", "text"])),
        tool("insert_text", "Type finished text into the box the user was typing in when they spoke",
             &[("text", "string", "the text")], None),
        tool("replace_selection", "Put finished text in place of the user's selected text (a translation, a rewrite, \
              a fix)", &[("text", "string", "the finished text")], None),
        tool("type_text", "Type text into the app in front now (submit presses Enter). A mention (@Name) is typed key by \
              key and it stops there, so you pick the person or page from the list that comes up, then type the rest",
             &[("text", "string", "what to type"), ("submit", "boolean", "press Enter afterwards")], Some(&["text"])),
        tool("press_keys", "Press a key or shortcut in the app in front",
             &[("keys", "string", "e.g. enter, ctrl+l, ctrl+n, alt+tab, down, pagedown")], None),
        tool("read_clipboard", "Read the text on the clipboard (what the user copied)", &[], None),
        tool("copy_text", "Put text on the clipboard", &[("text", "string", "the text")], None),
        tool("paste_clipboard", "Paste what's on the clipboard into the box the user was typing in", &[], None),
        tool("wait", "Wait for an app or page to load", &[("seconds", "number", "0.5 to 6")], None),
        tool("run_command", "Run a PowerShell command on this PC (in the user's home folder) and return its output",
             &[("command", "string", "the command"),
               ("purpose", "string", "one short line on what it does, shown when the user is asked")], Some(&["command"])),
        tool("reply", "Show a short answer to the user", &[("text", "string", "the answer")], None),
        tool("remember", "Keep a lasting fact or preference the user told you, for every later command",
             &[("subject", "string", "what it's about, in a word or two: a person's name, \"browser\", \"message style\""),
               ("fact", "string", "the fact in plain words, e.g. \"Mom is Roma\"")], None),
        tool("forget_fact", "Forget a fact or preference the user told you before",
             &[("about", "string", "its subject or words from it")], None),
        tool("recall", "Look back through earlier commands and what they did (files and pages opened, answers given)",
             &[("query", "string", "words to find: a person, file, site or topic; empty for everything recent"),
               ("days", "number", "how far back, in days (default 30)")], Some(&["query"])),
        tool("done", "Finish when nothing more is needed", &[], None),
    ]
}

pub fn system_prompt() -> String {
    [
        "You are Murmur, a voice assistant on the user's Windows PC. The user spoke a command; carry it out with tools.",
        "Rules:",
        "- Respond only with tool calls. Work in steps until the WHOLE request is done: each response does what it can \
         (several calls in order are fine), then you see the results and go on. When everything the user asked for is \
         done, call done. If one response does it all (\"open Slack\"), put done at the end of that same response.",
        "- Apps: open_app, quit_app, hide_app, find_apps, list_running_apps. Use the app name the user said.",
        "- The user may speak Hinglish (Hindi in English letters) or Hindi. Understand it like English: kholo / kholkar \
         do / khol do = open; band karo = close or quit; chalao / bajao / play karo = play; dhundo / search karo = find; \
         dikhao = show; batao = tell; badhao / kam karo = turn up / down; mujhe = for me. \"Mujhe PDF kholkar do\" → \
         open_file \"PDF\".",
        "- Files: \"search\", \"find\" or \"look for\" means the user's own files on this PC: search_files. Opening one \
         (\"open my resume pdf\"): open_file with the description in the user's own distinctive words (\"Q3 sales \
         report\", \"lease 2025\"), never a generic word like \"document\". If it gives you matches, pick the user's \
         one and call open_file with its exact path, or reply that none fits. open_folder for standard folders.",
        "- The user's own documents (\"my resume\", \"my Aadhaar card\", \"my PAN card\", \"my passport\"): open_file with \
         what the document is, not the user's name: a name matches every file about them.",
        "- Web: web_search only when the user says web, online, internet or Google, or after opening a browser; \
         open_url for a site; site_search for a site's own search (\"search YouTube for lofi\").",
        "- Windows settings and updates: open_settings (\"check for updates\" → windows update). Wi-Fi and Bluetooth \
         can only be opened in Settings for the user to switch.",
        "- System: set_volume, change_volume, mute, media_control (pause or resume a playing video or song, next, \
         previous), set_brightness, brightness, lock_screen.",
        "- The screen: read_screen reads the window in front (its controls numbered); click presses one by its words \
         or number; list_tabs and switch_tab work the browser's tabs by name. After an action, check what it did before \
         saying it's done: a result that says nothing changed means it didn't take, so try another way.",
        "- Many things share a name (every comment has its own Like and Reply, every row its own Delete): “of:” in \
         read_screen says whose each is. Click the one that belongs to what the user named, by its number, never just any \
         with that name. After Reply, Edit or Comment, type into the box that appeared (its “of:” shows it), not the \
         post's own comment box. Before done, check it landed under the right one.",
        "- Names said aloud may be spelled as they sounded (\"Preeya\" for Priya). When one name on screen sounds \
         like the one asked for and no other does, take it and say which you took; ask only when two could be meant, or \
         none sounds like it.",
        "- Never make up an address with a person's or an account's name in it (a profile, a channel, a repository): a \
         guessed name opens a stranger's page. Use the site's own \"me\" address when it has one (linkedin.com/in/me/), \
         search the site, or click their name on the page.",
        "- A screenshot to keep or share: screenshot saves it as a file (of: window or screen; app: which app's window; \
         hide: what to cover). Then attach_file with the path it gave attaches it where the user wants it (the page's \
         attach button and file chooser, or way=paste into the message box). Say plainly if something couldn't be \
         covered or attached.",
        "- A dialog that comes up after an action (\"Save changes?\", a permission prompt) is reported with its buttons. \
         Answer it only as the request clearly means; never grant access, delete, send or pay through one yourself.",
        "- To write something in an app (\"open Notepad and write a shopping list\", \"open Word and draft a letter \
         to…\"): call write_in_app ONCE with the app and the finished text, written by you in full (plain text, a \
         short title line first for notes). Don't call open_app as well.",
        "- Selected text (below, when there is any) is what \"this\", \"it\" and \"the selection\" mean. Do the whole \
         request in one go: write the summary, translation or rewrite yourself, then put it where the user asked. In \
         place of the selection: replace_selection. In another app: write_in_app. To read: reply.",
        "- To write text where the user is typing (no selection to replace), call insert_text with the finished text \
         only. type_text and press_keys work in the app in front now (after you opened it).",
        "- Terminal: run_command runs a PowerShell command on this PC and gives you its output (anything that changes \
         something is shown to the user first). Use it for what the other tools don't cover: disk space (Get-PSDrive), \
         battery (Get-CimInstance Win32_Battery), Wi-Fi details (netsh wlan show interfaces), IP address, file \
         operations (copy, move, rename, Compress-Archive), git, installed tools (winget list). One command at a time; \
         read the output, then go on or reply with the answer. Never run anything as administrator.",
        "- Sending a message or posting for the user: write it in the box, then click Send or Post only when the user \
         said to send or post (they're asked first).",
        "- Speaking: Murmur says your final answer aloud itself. Asked to say, tell or read something out loud: reply with \
         exactly the words to be heard. Never make Windows speak (its speech engine, Narrator): two voices would talk at once.",
        "- To answer a question, call reply with a short answer. reply ends the command: use it once, for the final \
         answer, never to describe a step.",
        "- Memory first: before acting, check the memory below. Use the user's name for their own documents, \
         nicknames for people, their chosen browser and apps, and every preference they told you.",
        "- Personal facts and preferences: when the user tells you something lasting about themselves or how they like \
         things done (\"remember that Mom is Roma\", \"from now on open links in Chrome\", \"call me Shubham\"), call \
         remember (the same subject again replaces it; the user's own name goes under subject \"my name\" as \"My name \
         is <full name>\"; forget_fact drops one), then reply in a few words. For anything further back than the \
         commands listed below, call recall.",
        "- Follow-ups: a request that continues an earlier command (listed below) uses its app, file or page. \"Open it \
         again\" → the same file; \"do it again\" → repeat it.",
        "- Don't give up after one try: when a step fails, try another way (another tool, or run_command). Only reply \
         that something can't be done once the tools truly can't do it.",
        "- When nothing more is needed, call done.",
    ].join("\n")
}

/// The tools that bring something up, and nothing more: on their own, they rarely finish a request with more than
/// one part ("open notepad and write…" isn't done when Notepad is open).
pub const OPENING_TOOLS: &[&str] = &["open_app", "open_url", "web_search", "site_search", "open_settings", "open_folder", "wait"];

#[cfg(test)]
mod tests {
    #[test]
    fn every_tool_is_named_once_and_described() {
        let tools = super::all();
        let mut names: Vec<&str> = tools.iter().map(|t| t.name.as_str()).collect();
        let count = names.len();
        names.sort();
        names.dedup();
        assert_eq!(names.len(), count);
        for tool in &tools {
            assert!(!tool.description.is_empty());
            for required in tool.parameters["required"].as_array().unwrap() {
                assert!(tool.parameters["properties"].get(required.as_str().unwrap()).is_some(), "{} requires what it lacks", tool.name);
            }
        }
        let prompt = super::system_prompt();
        assert!(prompt.contains("Many things share a name") && prompt.contains("Never make up an address"));
        for name in ["open_file", "write_in_app", "insert_text", "remember", "run_command", "done"] {
            assert!(prompt.contains(name), "the prompt explains {name}");
        }
    }
}
