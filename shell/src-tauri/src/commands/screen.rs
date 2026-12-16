//! Seeing and working the screen on Windows, as the Mac agent does: reading the window in front (UI Automation, the
//! accessibility tree screen readers use), clicking a control by its words, browser tabs by name, a screenshot saved as
//! a file (with private text covered), attaching a file through the page's file chooser, and the harness's checks
//! around every action: whether it changed anything, whether a dialog now waits for an answer, and whether the user has
//! taken over (their own click or key press stops the command: their input always comes first).
//!
//! The words the model is given are here, free of Windows, so they're tested anywhere; the Windows parts are in `win`.

use std::time::Instant;

/// The actions whose effect is checked: when the screen is the same afterwards, the model is told so, rather than
/// "Pressed" or "Typed" for something that didn't take.
pub const CHECKED: &[&str] = &["click", "press_keys", "type_text", "switch_tab"];

/// Tools after which a dialog that now waits for an answer is reported.
pub const ACTING: &[&str] = &["click", "press_keys", "type_text", "switch_tab", "open_app", "attach_file", "write_in_app",
                               "paste_clipboard"];

/// Keys that change nothing anyone can see (copying, selecting all, saving): never reported as not having worked.
pub fn quiet_keys(keys: &str) -> bool {
    let quiet = ["ctrl+c", "ctrl+a", "ctrl+s", "ctrl+z", "ctrl+shift+s", "shift", "ctrl", "alt"];
    let pressed: Vec<String> = keys.to_lowercase().split_whitespace().map(String::from).collect();
    !pressed.is_empty() && pressed.iter().all(|k| quiet.contains(&k.as_str()))
}

pub fn unchanged_note(tool: &str) -> String {
    format!("\nNothing visible changed after this: the same window, the same focus and the same text on screen. If it was \
             meant to change something, it most likely didn't take, so don't report it done: read_screen to check, and \
             if it didn't, try another route (a different control, a keyboard shortcut, the app's menu) rather than the \
             same {tool} again.")
}

/// A dialog that waits for an answer before anything else in its app works.
#[derive(Clone, Debug, Default)]
pub struct Dialog {
    pub app: String,
    pub title: String,
    pub text: String,
    pub buttons: Vec<String>,
}

pub fn dialog_note(dialog: &Dialog) -> String {
    let named = if dialog.title.is_empty() { String::new() } else { format!(" “{}”", crate::ai::cut(&dialog.title, 80)) };
    format!("\n\nA dialog{named} is open in {} and waits for an answer before anything else there works. It says: \"{}\". \
             Its buttons: {}. Answer it only as the user's request clearly means (Save, OK, Continue for what they \
             asked); never grant access, delete, send or pay through it on your own: reply and ask the user. press_keys \
             escape closes most of them without choosing; click finds its buttons by their words.",
            dialog.app, crate::ai::cut(&dialog.text, 400),
            dialog.buttons.iter().map(|b| format!("[{b}]")).collect::<Vec<_>>().join(" "))
}

/// Nothing visible changed between two marks: the same window and controls, and the same focus, unless all that
/// changed is that the clicked button or link now has it (it takes the focus whether or not it did anything).
pub fn same_mark(before: &str, after: &str) -> bool {
    let (Some((window_a, focus_a)), Some((window_b, focus_b))) = (before.split_once('\t'), after.split_once('\t')) else {
        return before == after;
    };
    window_a == window_b && (focus_a == focus_b || focus_b.starts_with("pressable") || focus_a.starts_with("pressable"))
}

/// "Thrilled to join @Sarvam AI's program": a mention brings up a list of people and pages only when its letters are
/// typed one by one (pasted, it stays plain text, 16 Dec). The text up to the end of the first mention's name, and
/// what's left after it.
pub fn mention_split(text: &str) -> Option<(String, String)> {
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    for (k, &(at, c)) in chars.iter().enumerate() {
        let starts = k == 0 || chars[k - 1].1.is_whitespace();
        if c == '@' && starts && chars.get(k + 1).is_some_and(|(_, n)| n.is_alphabetic()) {
            let mut end = text.len();
            for &(i, n) in &chars[k + 1..] {
                if !(n.is_alphanumeric() || "_.-".contains(n)) {
                    end = i;
                    break;
                }
            }
            let _ = at;
            return Some((text[..end].to_string(), text[end..].to_string()));
        }
    }
    None
}

/// What type_text says after stopping at a mention.
pub fn mention_note(rest: &str, submit: bool) -> String {
    let left = if rest.trim().is_empty() {
        String::new()
    } else {
        format!(" Then type_text the rest (it isn't typed yet): «{rest}»{}.", if submit { ", with submit, as asked" } else { "" })
    };
    format!("Typed the text up to the mention, key by key, and stopped there (not submitted). A mention brings up a list \
             of people and pages under it: read_screen and click the right one in it, or the mention stays plain text.{left}")
}

/// The name a screenshot is saved under: "Murmur Screenshot 2026-12-16 at 11.30.05.png".
pub fn file_name(year: u16, month: u16, day: u16, hour: u16, minute: u16, second: u16) -> String {
    format!("Murmur Screenshot {year:04}-{month:02}-{day:02} at {hour:02}.{minute:02}.{second:02}.png")
}

/// Whether a control's name answers the words asked for: exactly (best), then starting with them, then holding them.
pub fn name_score(name: &str, asked: &str) -> u8 {
    let (name, asked) = (name.trim().to_lowercase(), asked.trim().to_lowercase());
    if name.is_empty() || asked.is_empty() {
        0
    } else if name == asked {
        3
    } else if name.starts_with(&asked) {
        2
    } else if name.contains(&asked) {
        1
    } else {
        0
    }
}

/// A tab whose title holds every word asked for ("the sarvam tab" → "Sarvam Dashboard - Google Chrome").
pub fn tab_matches(title: &str, asked: &str) -> bool {
    let title = title.to_lowercase();
    let words: Vec<String> = asked.to_lowercase().split(|c: char| !c.is_alphanumeric())
        .filter(|w| w.len() > 1 && !["the", "tab", "my", "to", "on", "go", "switch"].contains(w)).map(String::from).collect();
    !words.is_empty() && words.iter().all(|w| title.contains(w.as_str()))
}

/// The user's own clicks and key presses while a command runs. Started with the command; `taken()` says whether the
/// user has done anything since (after a moment's grace, for the keys that started it). Murmur's own input carries its
/// mark and isn't counted, and neither is anything done in Murmur's own windows (its questions).
pub struct Takeover {
    #[cfg(windows)]
    inner: win::Watch,
    #[allow(dead_code)]
    started: Instant,
}

impl Takeover {
    pub fn start() -> Takeover {
        Takeover {
            #[cfg(windows)]
            inner: win::Watch::start(),
            started: Instant::now(),
        }
    }

    pub fn taken(&self) -> bool {
        #[cfg(windows)]
        return self.inner.taken();
        #[cfg(not(windows))]
        false
    }
}

#[cfg(windows)]
pub use win::{attach, click, dialog, mark, read_screen, screenshot, switch_tab, tabs, type_keys};

#[cfg(windows)]
mod win {
    use super::super::{actions, cover};
    use super::Dialog;
    use std::collections::hash_map::DefaultHasher;
    use std::hash::{Hash, Hasher};
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::Arc;
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
    use windows::core::{Interface, BSTR};
    use windows::Win32::Foundation::HWND as WHWND;
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
    use windows::Win32::UI::Accessibility::*;
    use windows_sys::Win32::Foundation::{GlobalFree, HANDLE, HWND, RECT};
    use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_EXTENDED_FRAME_BOUNDS};
    use windows_sys::Win32::Graphics::Gdi::{
        BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, GetDC, GetDIBits, GetMonitorInfoW,
        MonitorFromWindow, ReleaseDC, SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, DIB_RGB_COLORS,
        MONITORINFO, MONITOR_DEFAULTTONEAREST, SRCCOPY,
    };
    use windows_sys::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData};
    use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    use windows_sys::Win32::System::SystemInformation::GetLocalTime;
    use windows_sys::Win32::System::Threading::GetCurrentProcessId;
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        GetAsyncKeyState, INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE,
        MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEINPUT,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        EnumWindows, GetClassNameW, GetForegroundWindow, GetWindow, GetWindowThreadProcessId, IsWindowVisible,
        SetCursorPos, GW_OWNER,
    };

    const OWN: usize = crate::dictation::keys::OWN_INPUT;
    /// Until when a click is Murmur's own (ms since 1970): the takeover watch passes it over.
    static OWN_CLICK_UNTIL: AtomicU64 = AtomicU64::new(0);

    fn now_ms() -> u64 {
        SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
    }

    // MARK: UI Automation

    fn automation() -> Option<IUIAutomation> {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let automation: IUIAutomation = CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok()?;
            if let Ok(two) = automation.cast::<IUIAutomation2>() {
                let _ = two.SetConnectionTimeout(1500);
                let _ = two.SetTransactionTimeout(1500);
            }
            Some(automation)
        }
    }

    /// One control of the window, as read.
    struct Node {
        element: IUIAutomationElement,
        name: String,
        kind: UIA_CONTROLTYPE_ID,
        rect: RECT,
        offscreen: bool,
        id: String,
    }

    /// Every control in a window, in one call (each name and kind read with it, not asked one by one).
    fn nodes(automation: &IUIAutomation, root: &IUIAutomationElement, limit: usize) -> Vec<Node> {
        unsafe {
            let Ok(cache) = automation.CreateCacheRequest() else { return Vec::new() };
            for property in [UIA_NamePropertyId, UIA_ControlTypePropertyId, UIA_BoundingRectanglePropertyId,
                             UIA_IsOffscreenPropertyId, UIA_AutomationIdPropertyId] {
                let _ = cache.AddProperty(property);
            }
            let Ok(condition) = automation.CreateTrueCondition() else { return Vec::new() };
            let Ok(found) = root.FindAllBuildCache(TreeScope_Descendants, &condition, &cache) else { return Vec::new() };
            let count = found.Length().unwrap_or(0).max(0) as usize;
            let mut out = Vec::with_capacity(count.min(limit));
            for index in 0..count.min(limit) {
                let Ok(element) = found.GetElement(index as i32) else { continue };
                let name = element.CachedName().map(|n| n.to_string()).unwrap_or_default();
                let kind = element.CachedControlType().unwrap_or_default();
                let r = element.CachedBoundingRectangle().unwrap_or_default();
                let rect = RECT { left: r.left, top: r.top, right: r.right, bottom: r.bottom };
                let offscreen = element.CachedIsOffscreen().map(|b| b.as_bool()).unwrap_or(false);
                let id = element.CachedAutomationId().map(|n| n.to_string()).unwrap_or_default();
                out.push(Node { element, name, kind, rect, offscreen, id });
            }
            out
        }
    }

    fn front_hwnd() -> HWND {
        unsafe { GetForegroundWindow() }
    }

    fn element_of(automation: &IUIAutomation, hwnd: HWND) -> Option<IUIAutomationElement> {
        unsafe { automation.ElementFromHandle(WHWND(hwnd)).ok() }
    }

    fn is_ours(hwnd: HWND) -> bool {
        let mut pid = 0u32;
        unsafe { GetWindowThreadProcessId(hwnd, &mut pid) };
        pid == unsafe { GetCurrentProcessId() }
    }

    fn class_of(hwnd: HWND) -> String {
        let mut name = [0u16; 128];
        let length = unsafe { GetClassNameW(hwnd, name.as_mut_ptr(), name.len() as i32) };
        String::from_utf16_lossy(&name[..length.max(0) as usize])
    }

    fn role(kind: UIA_CONTROLTYPE_ID) -> Option<&'static str> {
        Some(match kind {
            k if k == UIA_ButtonControlTypeId || k == UIA_SplitButtonControlTypeId => "button",
            k if k == UIA_HyperlinkControlTypeId => "link",
            k if k == UIA_EditControlTypeId => "text field",
            k if k == UIA_DocumentControlTypeId => "document",
            k if k == UIA_CheckBoxControlTypeId => "checkbox",
            k if k == UIA_RadioButtonControlTypeId => "option",
            k if k == UIA_ComboBoxControlTypeId => "dropdown",
            k if k == UIA_TabItemControlTypeId => "tab",
            k if k == UIA_MenuItemControlTypeId => "menu item",
            k if k == UIA_ListItemControlTypeId => "list item",
            k if k == UIA_TreeItemControlTypeId => "item",
            _ => return None,
        })
    }

    thread_local! {
        /// The controls the last read_screen numbered, for click [n].
        static NUMBERED: std::cell::RefCell<Vec<IUIAutomationElement>> = const { std::cell::RefCell::new(Vec::new()) };
    }

    /// The window in front as the model reads it: its controls, numbered, and its text.
    pub fn read_screen() -> String {
        let Some(automation) = automation() else { return "Can't read the screen (UI Automation isn't available).".into() };
        let hwnd = front_hwnd();
        let Some(root) = element_of(&automation, hwnd) else { return "Can't read the window in front.".into() };
        let title = actions::title_of(hwnd);
        let program = actions::program_of(hwnd);
        let list = nodes(&automation, &root, 2500);
        let mut lines = vec![format!("Window in front: \"{}\" ({program}).", crate::ai::cut(&title, 150))];
        let mut numbered = Vec::new();
        let mut seen_text = std::collections::HashSet::new();
        let mut size = 0;
        for node in &list {
            if node.offscreen || size > 9000 {
                continue;
            }
            let name = node.name.trim();
            let line = match role(node.kind) {
                Some(role) => {
                    let mut value = String::new();
                    if node.kind == UIA_EditControlTypeId || node.kind == UIA_ComboBoxControlTypeId {
                        if let Ok(pattern) = unsafe { node.element.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) } {
                            if let Ok(v) = unsafe { pattern.CurrentValue() } {
                                let v = v.to_string();
                                if !v.trim().is_empty() {
                                    value = format!(" = \"{}\"", crate::ai::cut(&v, 120));
                                }
                            }
                        }
                    }
                    if name.is_empty() && value.is_empty() && node.kind != UIA_EditControlTypeId {
                        continue;
                    }
                    numbered.push(node.element.clone());
                    format!("[{}] {role} \"{}\"{value}", numbered.len(), crate::ai::cut(name, 100))
                }
                None if node.kind == UIA_TextControlTypeId && !name.is_empty() => {
                    if !seen_text.insert(name.to_string()) {
                        continue;
                    }
                    crate::ai::cut(name, 300).to_string()
                }
                None => continue,
            };
            size += line.len();
            lines.push(line);
        }
        if numbered.is_empty() && lines.len() == 1 {
            lines.push("(This window shows nothing UI Automation can read: a game or a drawn app. Use keys.)".into());
        }
        NUMBERED.with(|cell| *cell.borrow_mut() = numbered);
        lines.join("\n")
    }

    /// Does what a click on the control does: its own action (press, select, tick, open), else a real click on it.
    fn press(element: &IUIAutomationElement, rect: RECT) -> bool {
        unsafe {
            if let Ok(pattern) = element.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId) {
                if pattern.Invoke().is_ok() {
                    return true;
                }
            }
            if let Ok(pattern) = element.GetCurrentPatternAs::<IUIAutomationSelectionItemPattern>(UIA_SelectionItemPatternId) {
                if pattern.Select().is_ok() {
                    return true;
                }
            }
            if let Ok(pattern) = element.GetCurrentPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId) {
                if pattern.Toggle().is_ok() {
                    return true;
                }
            }
            if let Ok(pattern) = element.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) {
                if pattern.Expand().is_ok() {
                    return true;
                }
            }
        }
        click_at(rect)
    }

    /// A real left click in the middle of a box, marked as Murmur's own.
    fn click_at(rect: RECT) -> bool {
        if rect.right <= rect.left || rect.bottom <= rect.top {
            return false;
        }
        OWN_CLICK_UNTIL.store(now_ms() + 600, Ordering::SeqCst);
        let (x, y) = ((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2);
        unsafe { SetCursorPos(x, y) };
        let event = |flags| INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx: 0, dy: 0, mouseData: 0,
            dwFlags: flags, time: 0, dwExtraInfo: OWN } } };
        actions::send(&[event(MOUSEEVENTF_LEFTDOWN), event(MOUSEEVENTF_LEFTUP)]);
        true
    }

    /// Clicks a control in the window in front: by its number from read_screen, or by its words.
    pub fn click(label: &str, number: Option<usize>) -> String {
        click_matching(label, number, false)
    }

    /// `exact`: only a control named just that (for trying the usual upload buttons, never a near miss).
    fn click_matching(label: &str, number: Option<usize>, exact: bool) -> String {
        let Some(automation) = automation() else { return "Can't reach the window's controls.".into() };
        if let Some(n) = number.filter(|n| *n > 0) {
            let element = NUMBERED.with(|cell| cell.borrow().get(n - 1).cloned());
            if let Some(element) = element {
                let name = unsafe { element.CurrentName() }.map(|n| n.to_string()).unwrap_or_default();
                // One that sends, deletes or pays is clicked by its words, so the user is asked first.
                if super::super::agent::risky(&name) && label.trim().is_empty() {
                    return format!("[{n}] is \"{name}\": click it with label \"{name}\" instead (the user is asked first).");
                }
                let r = unsafe { element.CurrentBoundingRectangle() }.unwrap_or_default();
                let rect = RECT { left: r.left, top: r.top, right: r.right, bottom: r.bottom };
                return if press(&element, rect) {
                    std::thread::sleep(Duration::from_millis(400));
                    format!("Clicked [{n}] \"{}\". Now in front: \"{}\".", crate::ai::cut(&name, 80), actions::title_of(front_hwnd()))
                } else {
                    format!("Couldn't click [{n}] \"{name}\".")
                };
            }
            if label.trim().is_empty() {
                return format!("There's no [{n}] on the last read: read_screen again.");
            }
        }
        let hwnd = front_hwnd();
        let Some(root) = element_of(&automation, hwnd) else { return "Can't read the window in front.".into() };
        let list = nodes(&automation, &root, 4000);
        let best = list.iter()
            .filter(|n| !n.offscreen)
            .map(|n| (super::name_score(&n.name, label) + if role(n.kind).is_some() { 1 } else { 0 }, n))
            .filter(|(score, n)| *score > 1 || (*score == 1 && role(n.kind).is_none() && super::name_score(&n.name, label) == 1))
            .filter(|(_, n)| super::name_score(&n.name, label) > if exact { 2 } else { 0 })
            .max_by_key(|(score, _)| *score);
        match best {
            Some((_, node)) => {
                if press(&node.element, node.rect) {
                    std::thread::sleep(Duration::from_millis(400));
                    format!("Clicked {} \"{}\". Now in front: \"{}\".", role(node.kind).unwrap_or("item"),
                            crate::ai::cut(&node.name, 80), actions::title_of(front_hwnd()))
                } else {
                    format!("Found \"{}\" but couldn't click it.", node.name)
                }
            }
            None => format!("Nothing called \"{label}\" in \"{}\". read_screen to see what's there.",
                            crate::ai::cut(&actions::title_of(hwnd), 80)),
        }
    }

    // MARK: Tabs

    /// The browser windows' tabs: (window, tab element, title).
    fn all_tabs(automation: &IUIAutomation) -> Vec<(HWND, IUIAutomationElement, String)> {
        let mut out = Vec::new();
        for window in actions::windows() {
            let program = window.program.to_lowercase();
            if !["chrome.exe", "msedge.exe", "firefox.exe", "brave.exe", "opera.exe", "vivaldi.exe", "arc.exe"].contains(&program.as_str()) {
                continue;
            }
            let hwnd = window.hwnd as HWND;
            let Some(root) = element_of(automation, hwnd) else { continue };
            for node in nodes(automation, &root, 1500) {
                if node.kind == UIA_TabItemControlTypeId && !node.name.trim().is_empty() {
                    out.push((hwnd, node.element, node.name));
                }
            }
        }
        out
    }

    pub fn tabs() -> String {
        let Some(automation) = automation() else { return "Can't read the browser's tabs.".into() };
        let tabs = all_tabs(&automation);
        if tabs.is_empty() {
            return "No browser tabs found (is a browser open?).".into();
        }
        format!("Open tabs:\n{}", tabs.iter().map(|(_, _, t)| format!("- {}", crate::ai::cut(t, 120))).collect::<Vec<_>>().join("\n"))
    }

    /// Switches to the tab whose title holds the words, in any browser window, and brings that window forward.
    pub fn switch_tab(asked: &str) -> String {
        let Some(automation) = automation() else { return "Can't reach the browser's tabs.".into() };
        let tabs = all_tabs(&automation);
        match tabs.iter().find(|(_, _, title)| super::tab_matches(title, asked)) {
            Some((hwnd, element, title)) => {
                actions::bring_to_front(*hwnd as isize);
                let rect = unsafe { element.CurrentBoundingRectangle() }.map(|r| RECT { left: r.left, top: r.top, right: r.right, bottom: r.bottom }).unwrap_or(RECT { left: 0, top: 0, right: 0, bottom: 0 });
                press(element, rect);
                std::thread::sleep(Duration::from_millis(400));
                format!("Switched to the tab \"{}\".", crate::ai::cut(title, 120))
            }
            None if tabs.is_empty() => "No browser tabs found (is a browser open?).".into(),
            None => format!("No tab matches \"{asked}\". The tabs: {}",
                            tabs.iter().map(|(_, _, t)| crate::ai::cut(t, 60).to_string()).collect::<Vec<_>>().join(" | ")),
        }
    }

    // MARK: Did anything change

    /// What's on screen, briefly: the window in front and its controls, hashed, then (after a tab) what has the
    /// keyboard, with its text, and whether that's a button or link. Compared with `same_mark`.
    pub fn mark() -> Option<String> {
        let automation = automation()?;
        let hwnd = front_hwnd();
        let mut window = DefaultHasher::new();
        if let Some(root) = element_of(&automation, hwnd) {
            for node in nodes(&automation, &root, 1500) {
                node.name.hash(&mut window);
                node.kind.0.hash(&mut window);
                node.offscreen.hash(&mut window);
            }
        }
        let mut focused = DefaultHasher::new();
        let mut pressable = false;
        if let Ok(focus) = unsafe { automation.GetFocusedElement() } {
            unsafe {
                let kind = focus.CurrentControlType().unwrap_or_default();
                pressable = kind == UIA_ButtonControlTypeId || kind == UIA_HyperlinkControlTypeId;
                focus.CurrentName().map(|n| n.to_string()).unwrap_or_default().hash(&mut focused);
                if let Ok(pattern) = focus.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) {
                    pattern.CurrentValue().map(|v| v.to_string()).unwrap_or_default().hash(&mut focused);
                }
                if let Ok(pattern) = focus.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId) {
                    if let Ok(range) = pattern.DocumentRange() {
                        range.GetText(4000).map(|t| t.to_string()).unwrap_or_default().hash(&mut focused);
                    }
                }
            }
        }
        Some(format!("{:?}|{}|{}\t{}|{}", hwnd, actions::title_of(hwnd), window.finish(),
                     if pressable { "pressable" } else { "other" }, focused.finish()))
    }

    // MARK: Dialogs

    /// The window that's a dialog waiting for an answer in the app in front: the front window itself (a message box,
    /// a "Save changes?"), or one it owns. File choosers are told apart: attach_file handles those.
    fn dialog_window() -> Option<HWND> {
        let front = front_hwnd();
        if front.is_null() || is_ours(front) {
            return None;
        }
        if class_of(front) == "#32770" {
            return Some(front);
        }
        struct Look {
            owner: HWND,
            found: HWND,
        }
        unsafe extern "system" fn each(hwnd: HWND, look: isize) -> i32 {
            let look = &mut *(look as *mut Look);
            if IsWindowVisible(hwnd) != 0 && GetWindow(hwnd, GW_OWNER) == look.owner && class_of(hwnd) == "#32770" {
                look.found = hwnd;
                return 0;
            }
            1
        }
        let mut look = Look { owner: front, found: std::ptr::null_mut() };
        unsafe { EnumWindows(Some(each), &mut look as *mut Look as isize) };
        (!look.found.is_null()).then_some(look.found)
    }

    /// The file name box of a file chooser that's open in front (Windows' Open dialog's, id 1148), if one is.
    fn file_chooser() -> Option<(HWND, IUIAutomationElement)> {
        let hwnd = dialog_window()?;
        let automation = automation()?;
        let root = element_of(&automation, hwnd)?;
        nodes(&automation, &root, 800).into_iter()
            .find(|n| (n.kind == UIA_EditControlTypeId || n.kind == UIA_ComboBoxControlTypeId) && n.id == "1148")
            .map(|n| (hwnd, n.element))
    }

    pub fn dialog() -> Option<Dialog> {
        let hwnd = dialog_window()?;
        if file_chooser().is_some() {
            return None;
        }
        let automation = automation()?;
        let root = element_of(&automation, hwnd)?;
        let mut text = Vec::new();
        let mut buttons = Vec::new();
        for node in nodes(&automation, &root, 300) {
            let name = node.name.trim().to_string();
            if name.is_empty() {
                continue;
            }
            if node.kind == UIA_ButtonControlTypeId {
                buttons.push(name);
            } else if node.kind == UIA_TextControlTypeId && !text.contains(&name) {
                text.push(name);
            }
        }
        if buttons.is_empty() {
            return None;
        }
        let owner = unsafe { GetWindow(hwnd, GW_OWNER) };
        let app_window = if owner.is_null() { hwnd } else { owner };
        let app = actions::app_name(&actions::Window { hwnd: app_window as isize, title: actions::title_of(app_window),
                                                        program: actions::program_of(app_window) });
        Some(Dialog { app, title: actions::title_of(hwnd), text: text.join(" "), buttons: buttons.into_iter().take(6).collect() })
    }

    // MARK: Typing key by key

    /// Types text as key presses (each character as itself, whatever the keyboard layout), marked as Murmur's own.
    pub fn type_keys(text: &str) {
        let mut inputs = Vec::new();
        for unit in text.encode_utf16() {
            for up in [false, true] {
                inputs.push(INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: 0, wScan: unit,
                    dwFlags: KEYEVENTF_UNICODE | if up { KEYEVENTF_KEYUP } else { 0 }, time: 0, dwExtraInfo: OWN } } });
            }
        }
        // In small groups, so a web page keeps up and its mention list comes up.
        for chunk in inputs.chunks(16) {
            actions::send(chunk);
            std::thread::sleep(Duration::from_millis(15));
        }
    }

    // MARK: Screenshots

    /// The picture of a box on screen, as RGBA rows.
    fn grab(rect: RECT) -> Result<(u32, u32, Vec<u8>), String> {
        let (width, height) = (rect.right - rect.left, rect.bottom - rect.top);
        if width <= 0 || height <= 0 {
            return Err("nothing to capture".into());
        }
        unsafe {
            let screen = GetDC(std::ptr::null_mut());
            let memory = CreateCompatibleDC(screen);
            let bitmap = CreateCompatibleBitmap(screen, width, height);
            let old = SelectObject(memory, bitmap);
            let copied = BitBlt(memory, 0, 0, width, height, screen, rect.left, rect.top, SRCCOPY | CAPTUREBLT) != 0;
            let mut info: BITMAPINFO = std::mem::zeroed();
            info.bmiHeader = BITMAPINFOHEADER { biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32, biWidth: width,
                biHeight: -height, biPlanes: 1, biBitCount: 32, biCompression: BI_RGB, ..std::mem::zeroed() };
            let mut pixels = vec![0u8; (width * height * 4) as usize];
            SelectObject(memory, old);
            let rows = GetDIBits(memory, bitmap, 0, height as u32, pixels.as_mut_ptr().cast(), &mut info, DIB_RGB_COLORS);
            DeleteObject(bitmap);
            DeleteDC(memory);
            ReleaseDC(std::ptr::null_mut(), screen);
            if !copied || rows == 0 {
                return Err("Windows didn't give the picture".into());
            }
            for pixel in pixels.chunks_exact_mut(4) {
                pixel.swap(0, 2); // BGRA → RGBA
                pixel[3] = 255;
            }
            Ok((width as u32, height as u32, pixels))
        }
    }

    fn save_png(path: &std::path::Path, width: u32, height: u32, rgba: &[u8]) -> Result<(), String> {
        let file = std::fs::File::create(path).map_err(|e| format!("can't write {}: {e}", path.display()))?;
        let mut encoder = png::Encoder::new(std::io::BufWriter::new(file), width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().map_err(|e| e.to_string())?;
        writer.write_image_data(rgba).map_err(|e| e.to_string())
    }

    /// Where screenshots go: Pictures\Screenshots, as Windows' own; else the Desktop; else the temp folder.
    fn folder() -> std::path::PathBuf {
        let home = std::env::var_os("USERPROFILE").map(std::path::PathBuf::from);
        for candidate in [home.as_ref().map(|h| h.join("Pictures").join("Screenshots")), home.as_ref().map(|h| h.join("Desktop"))]
            .into_iter().flatten() {
            if std::fs::create_dir_all(&candidate).is_ok() {
                return candidate;
            }
        }
        std::env::temp_dir()
    }

    /// Covers boxes with a dark fill, a few pixels beyond each.
    fn fill(rgba: &mut [u8], width: u32, height: u32, boxes: &[[f64; 4]]) {
        for b in boxes {
            let x0 = (b[0] - 3.0).max(0.0) as u32;
            let y0 = (b[1] - 3.0).max(0.0) as u32;
            let x1 = ((b[0] + b[2] + 3.0) as u32).min(width);
            let y1 = ((b[1] + b[3] + 3.0) as u32).min(height);
            for y in y0..y1 {
                for x in x0..x1 {
                    let at = ((y * width + x) * 4) as usize;
                    rgba[at..at + 4].copy_from_slice(&[31, 31, 35, 255]);
                }
            }
        }
    }

    /// The box around words `first..=last` of a line.
    fn span(words: &[(String, [f64; 4])], indices: &[usize]) -> Vec<[f64; 4]> {
        // Runs of neighbouring words, each one box.
        let mut out: Vec<[f64; 4]> = Vec::new();
        let mut last: Option<usize> = None;
        for &i in indices {
            let r = words[i].1;
            match (last, out.last_mut()) {
                (Some(l), Some(b)) if i == l + 1 => {
                    let right = (b[0] + b[2]).max(r[0] + r[2]);
                    let bottom = (b[1] + b[3]).max(r[1] + r[3]);
                    b[0] = b[0].min(r[0]);
                    b[1] = b[1].min(r[1]);
                    b[2] = right - b[0];
                    b[3] = bottom - b[1];
                }
                _ => out.push(r),
            }
            last = Some(i);
        }
        out
    }

    /// Takes a screenshot of the window in front (or the whole screen it's on), covers what `hide` names, saves it as
    /// a file and puts it on the clipboard. Says where it went and what was covered.
    pub fn screenshot(whole_screen: bool, app: &str, hide: &str) -> String {
        let mut hwnd = front_hwnd();
        if !app.trim().is_empty() {
            match actions::windows_of(app).first() {
                Some(window) => {
                    actions::bring_to_front(window.hwnd);
                    std::thread::sleep(Duration::from_millis(350));
                    hwnd = window.hwnd as HWND;
                }
                None => return format!("{app} has no window open to capture: open it first."),
            }
        }
        std::thread::sleep(Duration::from_millis(250));
        let mut rect = RECT { left: 0, top: 0, right: 0, bottom: 0 };
        unsafe {
            if whole_screen || hwnd.is_null() {
                let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
                let mut info: MONITORINFO = std::mem::zeroed();
                info.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
                GetMonitorInfoW(monitor, &mut info);
                rect = info.rcMonitor;
            } else if DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS as u32, (&mut rect as *mut RECT).cast(),
                                            std::mem::size_of::<RECT>() as u32) != 0 {
                windows_sys::Win32::UI::WindowsAndMessaging::GetWindowRect(hwnd, &mut rect);
            }
        }
        let (width, height, mut rgba) = match grab(rect) {
            Ok(picture) => picture,
            Err(error) => return format!("Couldn't take the screenshot: {error}."),
        };
        let mut time: windows_sys::Win32::Foundation::SYSTEMTIME = unsafe { std::mem::zeroed() };
        unsafe { GetLocalTime(&mut time) };
        let path = folder().join(super::file_name(time.wYear, time.wMonth, time.wDay, time.wHour, time.wMinute, time.wSecond));
        if let Err(error) = save_png(&path, width, height, &rgba) {
            return format!("Couldn't save the screenshot: {error}.");
        }
        let items = cover::list(hide);
        let mut said = String::new();
        if !items.is_empty() {
            let read = crate::ocr::words(&path.to_string_lossy());
            match read {
                Err(error) => said += &format!(" Couldn't read its text to cover anything ({error}): NOTHING is covered."),
                Ok(lines) => {
                    let mut covered = Vec::new();
                    let mut boxes = Vec::new();
                    for item in &items {
                        let mut hit = false;
                        for line in &lines {
                            let texts: Vec<String> = line.iter().map(|(t, _)| t.clone()).collect();
                            let which = cover::words_to_cover(item, &texts);
                            if !which.is_empty() {
                                hit = true;
                                boxes.extend(span(line, &which));
                            }
                        }
                        if hit {
                            covered.push(item.clone());
                        }
                    }
                    fill(&mut rgba, width, height, &boxes);
                    let _ = save_png(&path, width, height, &rgba);
                    // Checked again: what can still be read of an item's figures is reported, not claimed hidden.
                    let mut still = Vec::new();
                    if let Ok(again) = crate::ocr::words(&path.to_string_lossy()) {
                        let text: String = again.iter().flatten().map(|(t, _)| t.as_str()).collect::<Vec<_>>().join(" ");
                        let digits: String = text.chars().filter(char::is_ascii_digit).collect();
                        for item in &items {
                            if cover::digits_of(item).is_some_and(|d| digits.contains(&d)) {
                                still.push(item.clone());
                            }
                        }
                    }
                    said += &cover::report(&items, &covered, &still);
                }
            }
        }
        let copied = put_on_clipboard(&path, width, height, &rgba);
        format!("Saved the screenshot of {} to {}{}.{said}", if whole_screen { "the screen" } else { "the window" },
                path.display(), if copied { " and put it on the clipboard" } else { "" })
    }

    // MARK: The clipboard

    unsafe fn put(format: u32, data: &[u8]) -> bool {
        let memory = GlobalAlloc(GMEM_MOVEABLE, data.len().max(1));
        if memory.is_null() {
            return false;
        }
        let target = GlobalLock(memory) as *mut u8;
        if target.is_null() {
            GlobalFree(memory);
            return false;
        }
        std::ptr::copy_nonoverlapping(data.as_ptr(), target, data.len());
        GlobalUnlock(memory);
        if SetClipboardData(format, memory as HANDLE).is_null() {
            GlobalFree(memory);
            return false;
        }
        true
    }

    /// The file (as Explorer's copy puts it) and, for a picture, its pixels: pasting gives whichever the app takes.
    fn put_on_clipboard(path: &std::path::Path, width: u32, height: u32, rgba: &[u8]) -> bool {
        let mut drop = Vec::new();
        drop.extend_from_slice(&20u32.to_le_bytes()); // where the names start
        drop.extend_from_slice(&[0u8; 12]); // the drop point and fNC
        drop.extend_from_slice(&1u32.to_le_bytes()); // wide names
        for unit in path.to_string_lossy().encode_utf16().chain([0, 0]) {
            drop.extend_from_slice(&unit.to_le_bytes());
        }
        let mut dib = Vec::with_capacity(40 + rgba.len());
        if width > 0 {
            dib.extend_from_slice(&40u32.to_le_bytes());
            dib.extend_from_slice(&(width as i32).to_le_bytes());
            dib.extend_from_slice(&(height as i32).to_le_bytes()); // bottom-up
            dib.extend_from_slice(&1u16.to_le_bytes());
            dib.extend_from_slice(&32u16.to_le_bytes());
            dib.extend_from_slice(&[0u8; 24]);
            for row in (0..height as usize).rev() {
                for pixel in rgba[row * width as usize * 4..(row + 1) * width as usize * 4].chunks_exact(4) {
                    dib.extend_from_slice(&[pixel[2], pixel[1], pixel[0], 255]);
                }
            }
        }
        for _ in 0..20 {
            if unsafe { OpenClipboard(std::ptr::null_mut()) } != 0 {
                let ok = unsafe {
                    EmptyClipboard();
                    let file = put(15, &drop); // CF_HDROP
                    if !dib.is_empty() {
                        put(8, &dib); // CF_DIB
                    }
                    file
                };
                unsafe { CloseClipboard() };
                return ok;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        false
    }

    // MARK: Attaching a file

    const UPLOAD_BUTTONS: &[&str] = &["Attach", "Attach files", "Add attachment", "Upload", "Add media", "Media", "Add a photo",
                                      "Photo", "Add photos", "Choose file", "Browse", "Add file", "Image"];

    fn wait_for_chooser(seconds: f64) -> Option<(HWND, IUIAutomationElement)> {
        let until = Instant::now() + Duration::from_secs_f64(seconds);
        loop {
            if let Some(found) = file_chooser() {
                return Some(found);
            }
            if Instant::now() > until {
                return None;
            }
            std::thread::sleep(Duration::from_millis(200));
        }
    }

    /// Attaches a file where the user is: through the page's or app's file chooser (opened with `button`, or a
    /// common upload button), its name box filled with the full path; or `paste`d, the file on the clipboard.
    pub fn attach(path: &str, button: &str, paste: bool) -> String {
        if !std::path::Path::new(path).exists() {
            return format!("There's no file at {path}: give its full path (a screenshot's path is in what screenshot said).");
        }
        if paste {
            if !put_on_clipboard(std::path::Path::new(path), 0, 0, &[]) {
                return "Couldn't use the clipboard (another app has it open).".into();
            }
            actions::chord(&[0x11, b'V' as u16]);
            std::thread::sleep(Duration::from_millis(800));
            return format!("Pasted the file {path} where the focus is. read_screen to check it shows as attached.");
        }
        let mut chooser = file_chooser();
        if chooser.is_none() && !button.trim().is_empty() {
            let clicked = click(button, None);
            if clicked.starts_with("Nothing called") {
                return clicked;
            }
            chooser = wait_for_chooser(4.0);
        }
        if chooser.is_none() {
            for name in UPLOAD_BUTTONS {
                if !click_matching(name, None, true).starts_with("Clicked") {
                    continue;
                }
                chooser = wait_for_chooser(3.0);
                if chooser.is_some() {
                    break;
                }
            }
        }
        let Some((hwnd, field)) = chooser else {
            return "Nothing was attached: no file chooser opened. Click the place's own attach or upload button first \
                    (read_screen for its words), or use way=paste with the focus in the message box.".into();
        };
        actions::bring_to_front(hwnd as isize);
        unsafe {
            let _ = field.SetFocus();
            match field.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) {
                Ok(pattern) => {
                    let _ = pattern.SetValue(&BSTR::from(path));
                }
                Err(_) => type_keys(path),
            }
        }
        std::thread::sleep(Duration::from_millis(250));
        actions::chord(&[0x0D]);
        std::thread::sleep(Duration::from_millis(1200));
        if file_chooser().is_some() {
            actions::chord(&[0x0D]);
            std::thread::sleep(Duration::from_millis(1000));
        }
        if file_chooser().is_some() {
            actions::chord(&[0x1B]);
            return "The file chooser didn't take the file, so it was closed again: nothing attached. Try way=paste with \
                    the focus in the message box.".into();
        }
        format!("Chose {path} in the file chooser. read_screen to check it shows as attached before sending.")
    }

    // MARK: The user takes over

    /// Watches the user's own mouse buttons and keys while a command runs.
    pub struct Watch {
        alive: Arc<AtomicBool>,
        taken: Arc<AtomicBool>,
    }

    impl Watch {
        pub fn start() -> Watch {
            let alive = Arc::new(AtomicBool::new(true));
            let taken = Arc::new(AtomicBool::new(false));
            let (a, t) = (alive.clone(), taken.clone());
            let started = Instant::now();
            let keys_at_start = crate::dictation::keys::last_user_key();
            let _ = std::thread::Builder::new().name("murmur-takeover".into()).spawn(move || {
                let down = |key: i32| unsafe { (GetAsyncKeyState(key) as u16) & 0x8000 != 0 };
                let mut was = [down(0x01), down(0x02)];
                let mut keys = keys_at_start;
                while a.load(Ordering::SeqCst) {
                    std::thread::sleep(Duration::from_millis(40));
                    let now = [down(0x01), down(0x02)];
                    let pressed = (now[0] && !was[0]) || (now[1] && !was[1]);
                    was = now;
                    let key = crate::dictation::keys::last_user_key();
                    let typed = key != keys;
                    keys = key;
                    if started.elapsed() < Duration::from_millis(1500) {
                        continue;
                    }
                    let own_click = now_ms() < OWN_CLICK_UNTIL.load(Ordering::SeqCst);
                    // In Murmur's own windows (its questions, its answer) it's an answer to Murmur, not a takeover.
                    if ((pressed && !own_click) || typed) && !is_ours(front_hwnd()) {
                        t.store(true, Ordering::SeqCst);
                        break;
                    }
                }
            });
            Watch { alive, taken }
        }

        pub fn taken(&self) -> bool {
            self.taken.load(Ordering::SeqCst)
        }
    }

    impl Drop for Watch {
        fn drop(&mut self) {
            self.alive.store(false, Ordering::SeqCst);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mentions_stop_after_the_name() {
        assert_eq!(mention_split("Thrilled @Sarvam AI accepted us"), Some(("Thrilled @Sarvam".into(), " AI accepted us".into())));
        assert_eq!(mention_split("@Priya thanks"), Some(("@Priya".into(), " thanks".into())));
        assert_eq!(mention_split("mail me at a@b.com"), None);
        assert!(mention_note(" AI accepted", true).contains("« AI accepted»"));
    }

    #[test]
    fn names_and_tabs() {
        assert_eq!(name_score("Send", "send"), 3);
        assert_eq!(name_score("Send now", "send"), 2);
        assert_eq!(name_score("Resend", "send"), 1);
        assert_eq!(name_score("Cancel", "send"), 0);
        assert!(tab_matches("Sarvam Dashboard - Google Chrome", "the sarvam tab"));
        assert!(!tab_matches("Gmail - Inbox", "the sarvam tab"));
        assert!(!tab_matches("Anything", "the tab"));
    }

    #[test]
    fn a_button_taking_the_focus_is_no_change() {
        assert!(same_mark("w|t|1\tother|5", "w|t|1\tpressable|9"));
        assert!(same_mark("w|t|1\tother|5", "w|t|1\tother|5"));
        assert!(!same_mark("w|t|1\tother|5", "w|t|1\tother|6"));
        assert!(!same_mark("w|t|1\tother|5", "w|t|2\tpressable|9"));
    }

    #[test]
    fn quiet_keys_and_notes() {
        assert!(quiet_keys("ctrl+c"));
        assert!(!quiet_keys("enter"));
        assert!(unchanged_note("click").contains("same click again"));
        let note = dialog_note(&Dialog { app: "Notepad".into(), title: "Notepad".into(), text: "Save changes?".into(),
                                         buttons: vec!["Save".into(), "Don't Save".into()] });
        assert!(note.contains("[Save] [Don't Save]") && note.contains("never grant access"));
        assert_eq!(file_name(2026, 12, 16, 9, 5, 7), "Murmur Screenshot 2026-12-16 at 09.05.07.png");
    }
}
