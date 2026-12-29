//! Murmur's own settings by voice: "don't speak from now on", "turn on grammar fixing", "bolna band karo". The Mac's
//! OwnSettings (Sources/AgentKit/OwnSettings.swift), for the switches this app has: the same names and sentences.

use super::{answer, wake};
use crate::Shell;
use fancy_regex::Regex;
use serde_json::json;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Manager};

struct Setting {
    id: &'static str,
    /// As Settings names it.
    title: &'static str,
    /// Other ways to call it, in lowercase without "the" or "your".
    words: &'static [&'static str],
    /// The value that's asked about first, and why.
    asks: Option<(bool, &'static str)>,
}

const fn setting(id: &'static str, title: &'static str, words: &'static [&'static str], asks: Option<(bool, &'static str)>) -> Setting {
    Setting { id, title, words, asks }
}

const ALL: &[Setting] = &[
    setting("speaks", "Speak answers", &["speak", "speaking", "speech", "voice", "talking", "talking back", "speak option", "reading answers",
        "spoken answers", "reading answers out", "reading answers aloud", "voice answers", "bolna"], None),
    setting("live", "Live mode", &["live"], None),
    setting("cleanup", "AI clean-up", &["ai cleanup", "cleanup", "clean up", "ai clean up", "tidying up", "tidy up", "dictation cleanup"], None),
    setting("grammar", "Fix grammar", &["grammar", "grammar fix", "grammar fixing", "grammar correction", "fixing grammar"], None),
    setting("detect", "Tell commands from dictation", &["telling commands from dictation", "command detection", "detecting commands"], None),
    setting("learn", "Learn from mistakes", &["learning from mistakes", "self improvement"], None),
    setting("quietVoice", "Quiet voice", &["whisper mode", "quiet mode"], None),
    setting("floatingButton", "Murmur button on screen", &["murmur button", "on screen button", "floating button"], None),
    setting("keepHistory", "Keep a history", &["dictation history", "history", "keeping history", "keeping a history"],
        Some((false, "What's in it now is deleted from this PC as well."))),
    setting("keepRecordings", "Keep recordings", &["keeping recordings", "recordings"],
        Some((true, "Every recording, and what was heard, is saved on this PC."))),
    setting("hidden", "Hide from screen sharing", &["hiding from screen sharing", "hide from screen share", "screen sharing protection"],
        Some((false, "Others will see Murmur's answers and meeting notes when you share your screen."))),
    setting("updates", "Check for updates by itself", &["automatic updates", "auto update", "auto updates", "automatic update checks", "update checks"], None),
    setting("login", "Open Murmur when you log in", &["open at login", "opening at login", "start at login", "launch at login", "auto start", "autostart"], None),
    setting("pause", "Pause indexing", &["indexing pause"], None),
];

#[derive(Clone, Debug, PartialEq)]
pub struct Request {
    /// A setting's id, or "once": the answer said aloud, whatever the setting.
    pub setting: &'static str,
    pub on: bool,
    /// What else was asked in the same breath.
    pub rest: Option<String>,
    /// Only Murmur can be meant, also where the words could have been dictated into a text box.
    pub plain: bool,
}

fn request(setting: &'static str, on: bool, plain: bool) -> Option<Request> {
    Some(Request { setting, on, rest: None, plain })
}

fn re(pattern: &'static str) -> &'static Regex {
    static MADE: OnceLock<Mutex<std::collections::HashMap<&'static str, &'static Regex>>> = OnceLock::new();
    let mut made = MADE.get_or_init(Default::default).lock().unwrap();
    made.entry(pattern).or_insert_with(|| Box::leak(Box::new(Regex::new(pattern).expect("a pattern of ours"))))
}

fn is(pattern: &'static str, text: &str) -> bool {
    re(pattern).is_match(text).unwrap_or(false)
}

fn without(pattern: &'static str, text: &str) -> String {
    re(pattern).replace_all(text, " ").into_owned()
}

const STANDING: &str = r"[ ,]+(?:from now on(?:wards)?|from here on|going forward|from today(?: onwards)?|any ?more|any longer|in (?:the )?future|for good|permanently|at all|always|ab se|aage se|aaj se|आगे से|अब से)(?=[ ,.]|$)";

/// Lowercase, without the name in front, "please", and "from now on".
fn clean(said: &str) -> String {
    let t = said.to_lowercase().replace('’', "'").replace("do not", "don't");
    let t = without(r"[.!?।,;:]+(?=\s*$)", &t);
    let t = wake::strip(t.trim()).filter(|rest| !rest.trim().is_empty()).map(|rest| rest.to_lowercase()).unwrap_or(t);
    let t = without(r"^\s*(?:(?:hey|hi|ok|okay|so|now|please|also|actually|can you|could you|would you|will you|i want you to|i need you to|you should|you can|ab|abhi|zara)[ ,]+)+", &format!(" {} ", t.trim()));
    let t = without(STANDING, &t);
    let t = without(r"[ ,]+(?:please|for me|ok|okay|yaar|bhai|na)(?=\s*$)", &t);
    without(r"\s+", &t).trim_matches([' ', ',']).to_string()
}

/// A setting's name without what's said around it: "your grammar fixing option" → "grammar fixing".
fn bare(name: &str) -> String {
    let t = format!(" {} ", without(r"[^\p{L}\p{M}\p{N}' ]", &name.to_lowercase()));
    let t = without(r" (?:the|your|my|murmur's|a|an) ", &t);
    let t = without(r"(?: (?:setting|settings|option|options|feature|switch|toggle))+(?= *$)", &t);
    without(r"\s+", &t).trim().to_string()
}

fn named(name: &str) -> Option<&'static Setting> {
    let wanted = bare(name);
    if wanted.is_empty() {
        return None;
    }
    ALL.iter().find(|s| std::iter::once(&s.title).chain(s.words).any(|w| bare(w) == wanted || bare(&format!("{w} mode")) == wanted))
}

const OFF: &[&str] = &[
    r"^(?:don't|never|stop|quit|no need to|you don't (?:need|have) to|no more) (?:speak(?:ing)?|talk(?:ing)?|read(?:ing)?|say(?:ing)?|tell(?:ing)?)(?: me)?(?: out)? (?:(?:the|your|all|all the|all your|every|any|my) )?(?:answers?|responses?|repl(?:y|ies)|results?)(?: (?:out loud|aloud|loudly|out|to me|by voice|in voice))*$",
    r"^(?:don't|never|you don't (?:need|have) to|no need to) (?:speak|talk)(?: back)?(?: (?:out loud|aloud|loudly|out|to me|by voice|in voice))*$",
    r"^(?:turn off your voice|mute yourself|keep quiet|stay quiet|stay silent|answer silently|reply silently|(?:just|only) (?:show|type|write)(?: me)? (?:(?:the|your|all|my) )?(?:answers?|responses?|repl(?:y|ies)|results?)(?: on (?:the )?screen)?)$",
    r"^(?:mat bolo|mat bolna|bolna mat|bolna band (?:karo|kar do|kardo|kar)|bolna bandh (?:karo|kar do)|(?:jawab|answer) (?:mat bolo|bolna band karo)|bolne ki zaroorat nahi(?: hai)?)$",
    r"^(?:मत बोलो|मत बोलना|बोलना मत|बोलना बंद (?:करो|कर दो)|जवाब मत बोलो)$",
];
const OFF_LATER: &str = r"^(?:stop (?:speaking|talking)|be quiet|be silent|shut up|chup raho|chup rehna|चुप रहो|चुप रहना)$";
const ON: &[&str] = &[
    r"^(?:start|begin|resume|keep) (?:speaking|talking)(?: again)?(?: to me)?$",
    r"^(?:start|begin|resume|keep) (?:reading|saying|speaking)(?: out)? (?:(?:the|your|all|all the|all your|every|any|my) )?(?:answers?|responses?|repl(?:y|ies)|results?)(?: (?:out loud|aloud|loudly|out|to me|by voice|in voice))*(?: again)?$",
    r"^(?:speak|say|read)(?: out)? (?:your|all your|all the|all|every|my) (?:answers?|responses?|repl(?:y|ies))(?: (?:out loud|aloud|loudly|out|to me|by voice|in voice))*$",
    r"^(?:speak|talk)(?: back)? to me(?: again)?$|^(?:speak|talk) (?:again|back|out loud|aloud)$|^unmute yourself$|^turn on your voice$",
    r"^(?:answer|reply|respond)(?: to)?(?: me)? (?:out loud|aloud|by voice|in voice|by speaking)$",
    r"^(?:bolna (?:shuru|chalu|start) (?:karo|kar do|kardo)|bolo(?: ab)?|(?:jawab|answer) bol(?: ke| kar)?(?: do| batao| bata do| dena)?|bol ?(?:ke|kar) (?:batao|bata do|batana|jawab do|answer do))$",
    r"^(?:बोलना (?:शुरू|चालू) (?:करो|कर दो)|(?:जवाब )?बोल ?कर (?:बताओ|बता दो|बताना|जवाब दो)|जवाब बोलो)$",
];
const ONCE: &str = r"^(?:speak|say|read)(?: me)?(?: out)? (?:the|that|this|the last|your last|whatever the) (?:answer|response|reply|result)(?: is)?(?: (?:out loud|aloud|loudly|out|to me|by voice|in voice))*(?: again)?$|^(?:say|read) (?:that|it) (?:again|out loud|aloud|out)$|^jawab bolo$|^phir se bolo$|^फिर से बोलो$";
/// (The sentence, whether "on" or "off" comes before the name.)
const SWITCHES: &[(&str, bool)] = &[
    (r"^(?:turn|switch|put) (?:back )?(on|off) (.+?)(?: again)?$", true),
    (r"^(?:turn|switch|put) (.+?) (?:back )?(on|off)(?: again)?$", false),
    (r"^(enable|disable|activate|deactivate) (.+?)(?: again)?$", true),
    (r"^(.+?) (?:ko )?(on|off|chalu|chaalu|shuru|band|bandh) (?:karo|kar do|kardo|kar dena|karna|kar)$", false),
    (r"^(.+?) (?:को )?(चालू|शुरू|बंद) (?:करो|कर दो|कर देना)$", false),
];

fn change(text: &str, last: Option<&'static str>) -> Option<Request> {
    let plain = is(r"answer|response|repl|voice|yourself|results?", text);
    if OFF.iter().any(|p| is(p, text)) {
        return request("speaks", false, plain);
    }
    if is(ONCE, text) {
        return request("once", true, false);
    }
    if ON.iter().any(|p| is(p, text)) {
        return request("speaks", true, plain);
    }
    if is(r"^resume indexing$", text) {
        return request("pause", false, true);
    }
    if is(r"^(?:pause|stop) indexing$", text) {
        return request("pause", true, true);
    }
    for (pattern, on_first) in SWITCHES {
        let Ok(Some(found)) = re(pattern).captures(text) else { continue };
        let (Some(a), Some(b)) = (found.get(1), found.get(2)) else { continue };
        let (state, name) = if *on_first { (a.as_str(), b.as_str()) } else { (b.as_str(), a.as_str()) };
        let on = ["on", "enable", "activate", "chalu", "chaalu", "shuru", "चालू", "शुरू"].contains(&state);
        if ["it", "that", "it back", "that back", "isko", "ise", "इसे"].contains(&bare(name).as_str()) {
            return request(last?, on, false);
        }
        if let Some(setting) = named(name) {
            return request(setting.id, on, true);
        }
    }
    None
}

/// The change a sentence asks for, when it asks for nothing else first. `last`: the setting changed a moment ago, for
/// "turn it back on".
pub fn asked(said: &str, last: Option<&'static str>) -> Option<Request> {
    let text = clean(said);
    if text.is_empty() || text.chars().count() >= 240 {
        return None;
    }
    // "Stop talking from now on": the setting, where alone it only quiets Murmur.
    if is(STANDING, &format!(" {}", said.to_lowercase())) && is(OFF_LATER, &text) {
        return request("speaks", false, true);
    }
    if let Some(whole) = change(&text, last) {
        return Some(whole);
    }
    for joiner in [" and then ", " and ", " then ", ", ", ". ", " aur ", " और "] {
        let Some((head, tail)) = text.split_once(joiner) else { continue };
        let Some(first) = change(head, last) else { continue };
        if tail.trim().is_empty() {
            continue;
        }
        if let Some(second) = change(&clean(tail), last) {
            if second.setting == first.setting || (second.setting == "once" && first.setting == "speaks") {
                return Some(first);
            }
        }
        // As it was said, capitals and all.
        let lower = said.to_lowercase();
        let rest = lower.rfind(tail).filter(|_| lower.len() == said.len()).and_then(|at| said.get(at..)).unwrap_or(tail);
        return Some(Request { rest: Some(rest.trim().to_string()), plain: false, ..first });
    }
    for joiner in [" and ", " aur ", ", "] {
        let Some((head, tail)) = text.rsplit_once(joiner) else { continue };
        if change(tail, None).is_some_and(|end| end.setting == "once") {
            return Some(Request { setting: "once", on: true, rest: Some(head.to_string()), plain: false });
        }
    }
    None
}

// MARK: Reading and changing them

fn read(app: &AppHandle, id: &str) -> Option<bool> {
    let shell = app.state::<Arc<Shell>>();
    if id == "pause" {
        return Some(shell.status.lock().unwrap().paused);
    }
    if id == "login" {
        use tauri_plugin_autostart::ManagerExt;
        return app.autolaunch().is_enabled().ok();
    }
    let settings = shell.settings.lock().unwrap();
    Some(match id {
        "speaks" => settings.speak_answers,
        "live" => settings.live_mode,
        "cleanup" => settings.ai_cleanup,
        "grammar" => settings.grammar_fix,
        "detect" => !settings.detect_commands_off,
        "learn" => !settings.learn_off,
        "quietVoice" => !settings.quiet_voice_off,
        "floatingButton" => !settings.floating_button_off,
        "keepHistory" => !settings.history_off,
        "keepRecordings" => settings.keep_recordings,
        "hidden" => !settings.show_in_sharing,
        "updates" => !settings.update_checks_off,
        _ => return None,
    })
}

fn write(app: &AppHandle, id: &str, on: bool) -> Result<(), String> {
    match id {
        "cleanup" | "grammar" | "detect" | "learn" => crate::set_assistant(app.clone(), id.into(), json!(on)),
        // Without the hello of Settings' switch: what's said is that it's done.
        "speaks" => {
            let shell = app.state::<Arc<Shell>>();
            let mut settings = shell.settings.lock().unwrap();
            settings.speak_answers = on;
            settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
            crate::voice::set(on);
            Ok(())
        }
        "live" => crate::set_dictation(app.clone(), "liveMode".into(), json!(on)),
        "quietVoice" | "floatingButton" | "keepHistory" | "keepRecordings" => crate::set_dictation(app.clone(), id.into(), json!(on)),
        "hidden" => crate::set_hide_from_sharing(app.clone(), app.state(), on),
        "updates" => crate::set_update_checks(app.state(), on),
        "login" => crate::set_open_at_login(app.clone(), app.state(), on),
        "pause" => {
            crate::set_paused(app, on);
            Ok(())
        }
        _ => Err("That's changed in Murmur's Settings.".into()),
    }
}

fn done(setting: &Setting, on: bool, already: bool) -> String {
    if setting.id == "speaks" {
        return if on {
            format!("{} my answers out to you.", if already { "I already read" } else { "Okay, I'll read" })
        } else {
            format!("{} My answers show on screen. Say “start speaking” to hear me again.",
                    if already { "I'm already quiet." } else { "Okay, I'll stay quiet." })
        };
    }
    let state = if on { "on" } else { "off" };
    if already { format!("{} is already {state}.", setting.title) } else { format!("{} is {state} now.", setting.title) }
}

static LAST: Mutex<Option<(&'static str, Instant)>> = Mutex::new(None);

/// A command that's about Murmur's own settings: carried out. What's left to do, if anything ("" for nothing); None
/// when it's another command.
pub fn handle(app: &AppHandle, said: &str, log: &(dyn Fn(&str) + Sync)) -> Option<String> {
    let last = LAST.lock().unwrap().filter(|(_, at)| at.elapsed() < Duration::from_secs(300)).map(|(id, _)| id);
    let asked = asked(said, last)?;
    let rest = asked.rest.clone().unwrap_or_default();
    log(&format!("command: Murmur's own setting: {} → {}{}", asked.setting, if asked.on { "on" } else { "off" },
                 if rest.is_empty() { "" } else { ", then the rest" }));
    if asked.setting == "once" {
        if !rest.is_empty() {
            crate::voice::say_next();
        } else if let Some(answer) = Some(answer::latest()).filter(|answer| !answer.is_empty()) {
            crate::voice::say_now(&answer);
        } else {
            answer::show(app, "I haven't given an answer yet.");
        }
        return Some(rest);
    }
    let setting = ALL.iter().find(|s| s.id == asked.setting)?;
    let now = read(app, setting.id)?;
    *LAST.lock().unwrap() = Some((setting.id, Instant::now()));
    let line = if now == asked.on {
        done(setting, asked.on, true)
    } else if setting.asks.is_some_and(|(value, why)| value == asked.on && !confirm(app, setting.title, asked.on, why)) {
        format!("{} is still {}.", setting.title, if now { "on" } else { "off" })
    } else {
        match write(app, setting.id, asked.on) {
            Ok(()) => done(setting, asked.on, false),
            Err(problem) => problem,
        }
    };
    if rest.is_empty() {
        answer::show(app, &line);
    }
    Some(rest)
}

fn confirm(app: &AppHandle, title: &str, on: bool, why: &str) -> bool {
    use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
    app.dialog().message(why).title(format!("Turn {} “{title}”?", if on { "on" } else { "off" })).kind(MessageDialogKind::Warning)
        .buttons(MessageDialogButtons::OkCancelCustom("Yes".into(), "Cancel".into())).blocking_show()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asks(said: &str) -> String {
        asked(said, None).map_or("-".into(), |r| {
            format!("{} {}{}", r.setting, if r.on { "on" } else { "off" }, r.rest.map(|rest| format!(" | {rest}")).unwrap_or_default())
        })
    }

    #[test]
    fn speaking_is_turned_off_and_on() {
        for said in ["Don't speak going forward.", "Murmur, don't speak from now on", "do not speak anymore", "Stop reading your answers out loud",
                     "turn off speaking", "Mute yourself.", "Stop talking from now on", "bolna band karo", "Aage se mat bolna", "बोलना बंद कर दो"] {
            assert_eq!(asks(said), "speaks off", "{said}");
        }
        for said in ["Start speaking again", "turn on speaking", "Speak your answers", "read all your answers aloud", "talk to me",
                     "turn on speaking and speak whatever the answer is", "bol ke batao", "बोल कर बताओ"] {
            assert_eq!(asks(said), "speaks on", "{said}");
        }
        assert_eq!(asked("Turn it back on", Some("speaks")).unwrap().setting, "speaks");
        assert_eq!(asks("Start speaking and tell me the weather in Pune"), "speaks on | tell me the weather in Pune");
        assert_eq!(asks("What's the weather and speak the answer"), "once on | what's the weather");
        assert_eq!(asks("Read that out loud"), "once on");
    }

    #[test]
    fn every_switch_answers_to_its_names() {
        for setting in ALL {
            for name in std::iter::once(&setting.title).chain(setting.words) {
                assert_eq!(asks(&format!("turn off the {name} setting")), format!("{} off", setting.id), "{name}");
            }
        }
        assert_eq!(asks("grammar fixing chalu karo"), "grammar on");
        assert_eq!(asks("resume indexing"), "pause off");
    }

    #[test]
    fn what_isnt_about_murmur_is_left() {
        for said in ["turn off bluetooth", "turn on wifi", "Don't speak to Priya about it", "stop talking", "be quiet", "stop", "mute", "pause",
                     "Start speaking to the client about the budget", "read the last email out loud", "turn off notifications", "open settings",
                     "I don't speak French", "turn on dark mode", "stop the music", "Turn it back on", "send the answer to Priya"] {
            assert_eq!(asks(said), "-", "{said}");
        }
    }
}
