//! What's in the window, as one list in reading order: the words and the things to press together, every one of them
//! with its number, as the Mac's ScreenOutline. Pages repeat names (every comment has its own Like and Reply, every row
//! its own Delete): shown one "Reply" with nothing saying whose it was, the model answered under the wrong comment. So
//! a control whose name repeats says what it belongs to, and a click by words that several controls answer to is sent
//! back with the choices rather than taken for one of them.
//!
//! Free of Windows: the window comes in as a plain list (screen.rs reads it), so all of this is tested anywhere.

#![cfg_attr(not(windows), allow(dead_code))]

use super::agent::{risky, risky_words};
use crate::ai::cut;
use std::collections::HashMap;

/// Comes before the list in what the model reads.
pub const HEADER: &str = "In reading order ([n]: something to press or type into; “of:” says what it belongs to):";

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    /// Something to press or type into, and what it's called ("button", "text field").
    Control(&'static str),
    Text,
    /// A named part of the window (a group, a table's row): not listed, but its name says what's in it.
    Part,
    Other,
}

/// One element of the window, in reading order: each comes after what it's in, `depth` one more than it.
#[derive(Clone, Debug)]
pub struct Element {
    pub depth: usize,
    pub kind: Kind,
    pub name: String,
    /// What's in a field, as the list says it (` = "a@b.com"`); empty for anything else.
    pub state: String,
    /// On screen, not scrolled away. What isn't on screen isn't listed or pressed, but it still counts when saying
    /// which of several a control is.
    pub shown: bool,
}

/// Something to press or type into.
#[derive(Clone, Debug)]
pub struct Control {
    /// Its number in the list, from 1; none when it's scrolled away.
    pub number: Option<usize>,
    pub kind: &'static str,
    pub label: String,
    state: String,
    /// What it belongs to ("Shalina Bhargava · Great work!"), when others share its name.
    pub of: Option<String>,
    /// Which element it is, and the first one after it that isn't inside it.
    pub element: usize,
    until: usize,
    /// Inside a page or a document, not the window around it.
    in_page: bool,
}

impl Control {
    /// `button "Reply" of: Shalina Bhargava · Great work!`
    pub fn described(&self) -> String {
        format!("{} \"{}\"{}{}", self.kind, self.label, self.state,
                self.of.as_ref().map(|of| format!(" of: {of}")).unwrap_or_default())
    }

    fn line(&self) -> String {
        format!("{}{}", self.number.map(|n| format!("[{n}] ")).unwrap_or_default(), self.described())
    }
}

/// Words on screen that aren't a control: clicked when no control answers to them.
#[derive(Clone, Debug)]
struct Place {
    text: String,
    /// The words around it, for telling two that say the same apart.
    around: String,
    element: usize,
    until: usize,
}

pub struct Outline {
    pub controls: Vec<Control>,
    places: Vec<Place>,
    /// The list, as the model reads it.
    pub text: String,
}

/// Their contents are their name, not more to list.
const WHOLE: &[&str] = &["button", "link", "text field", "checkbox", "option"];
const EDITABLE: &[&str] = &["text field", "dropdown"];
/// Their names say what's in them; a button's never does.
const TELLING: &[&str] = &["link", "list item", "item"];

#[derive(Clone, Copy, PartialEq)]
enum What {
    Text,
    Part,
    Control(usize),
}

struct Record {
    what: What,
    text: String,
    container: usize,
    element: usize,
    shown: bool,
}

/// The contents of one element: what it's in, and which records are inside (first, one past the last).
struct Container {
    parent: usize,
    from: usize,
    to: usize,
}

struct Open {
    depth: usize,
    container: usize,
    /// The name of the row or heading it's in: its words are there already.
    within: String,
    in_page: bool,
}

/// `budget`: characters of the list.
pub fn read(elements: &[Element], budget: usize) -> Outline {
    let mut records: Vec<Record> = Vec::new();
    let mut controls: Vec<Control> = Vec::new();
    let mut containers = vec![Container { parent: 0, from: 0, to: 0 }];
    let mut open: Vec<Open> = Vec::new();
    let mut whole: Option<usize> = None; // inside a control whose contents are its name: that control's depth
    let mut count = 0;
    for (index, element) in elements.iter().enumerate() {
        if whole.is_some_and(|depth| element.depth > depth) {
            continue;
        }
        whole = None;
        while open.last().is_some_and(|o| o.depth >= element.depth) {
            containers[open.pop().unwrap().container].to = records.len();
        }
        let (container, mut within, mut in_page) = match open.last() {
            Some(o) => (o.container, o.within.clone(), o.in_page),
            None => (0, String::new(), false),
        };
        let name = clean(&element.name);
        let add = |records: &mut Vec<Record>, what, text: &str| {
            records.push(Record { what, text: text.to_string(), container, element: index, shown: element.shown });
        };
        match element.kind {
            Kind::Control(kind) => {
                let label = cut(&name, 100);
                if !label.is_empty() || !element.state.is_empty() || kind == "text field" {
                    // A picture and its title that are one link, side by side: once.
                    let again = kind == "link" && element.shown && records.last().is_some_and(|last| match last.what {
                        What::Control(c) => last.shown && controls[c].kind == "link" && controls[c].label == label,
                        _ => false,
                    });
                    if !again {
                        count += usize::from(element.shown);
                        controls.push(Control {
                            number: element.shown.then_some(count), kind, label: label.clone(), state: element.state.clone(),
                            of: None, element: index, until: end(elements, index), in_page,
                        });
                        add(&mut records, What::Control(controls.len() - 1), &label);
                    }
                    if WHOLE.contains(&kind) {
                        whole = Some(element.depth);
                    } else if kind == "document" {
                        in_page = true; // its name is the page's title, which its own heading often repeats
                    } else if !label.is_empty() {
                        within = label;
                    }
                }
            }
            Kind::Text if !name.is_empty() => {
                let text = cut(&name, 300);
                let said = !within.is_empty() && fold(&within).contains(&fold(&text));
                let again = records.last().is_some_and(|r| r.what == What::Text && r.shown == element.shown && r.text == text);
                if !said && !again {
                    add(&mut records, What::Text, &text);
                }
                within = text;
            }
            Kind::Part if name.chars().count() >= 3 => add(&mut records, What::Part, &cut(&name, 300)),
            _ => {}
        }
        if whole.is_none() && elements.get(index + 1).is_some_and(|next| next.depth > element.depth) {
            containers.push(Container { parent: container, from: records.len(), to: records.len() });
            open.push(Open { depth: element.depth, container: containers.len() - 1, within, in_page });
        }
    }
    for o in &open {
        containers[o.container].to = records.len();
    }
    containers[0].to = records.len();
    say_whose(&mut controls, &records, &containers);

    let places = records.iter().enumerate().filter(|(_, r)| r.shown && !matches!(r.what, What::Control(_))).map(|(index, record)| {
        let around = &records[index.saturating_sub(4)..(index + 3).min(records.len())];
        Place { text: record.text.clone(), around: around.iter().map(|r| cut(&r.text, 80)).collect::<Vec<_>>().join(" "),
                element: record.element, until: end(elements, record.element) }
    }).collect();
    let text = written(&records, &controls, budget);
    Outline { controls, places, text }
}

/// The first element after `index` that isn't inside it.
fn end(elements: &[Element], index: usize) -> usize {
    let depth = elements[index].depth;
    elements[index + 1..].iter().position(|e| e.depth <= depth).map_or(elements.len(), |n| index + 1 + n)
}

fn written(records: &[Record], controls: &[Control], budget: usize) -> String {
    let mut lines = Vec::new();
    let mut left = budget;
    for record in records.iter().filter(|r| r.shown) {
        let line = match record.what {
            What::Text => record.text.clone(),
            What::Control(c) => controls[c].line(),
            What::Part => continue,
        };
        let size = line.chars().count() + 1;
        if size > left {
            lines.push("… (there's more in this window than fits here)".to_string());
            break;
        }
        left -= size;
        lines.push(line);
    }
    lines.join("\n")
}

/// Says what each control whose name repeats belongs to: the words that come with it and with no other of its name.
/// That's the biggest part of the window around it that holds only this one; when that's just a row of buttons, the
/// words before it in the part around that, back to the one before.
fn say_whose(controls: &mut [Control], records: &[Record], containers: &[Container]) {
    let mut at: HashMap<(&'static str, String), Vec<usize>> = HashMap::new();
    for (index, record) in records.iter().enumerate() {
        if let What::Control(c) = record.what {
            at.entry((controls[c].kind, fold(&controls[c].label))).or_default().push(index);
        }
    }
    // In reading order, so one can take what the one before it was said to belong to.
    let mut common: Vec<Vec<usize>> = at.into_values().filter(|places| places.len() > 1).collect();
    common.sort();
    for places in common {
        for (order, &index) in places.iter().enumerate() {
            let What::Control(c) = records[index].what else { continue };
            // The same link in many places leads to the same place, as far as anyone can tell: its name is enough.
            if controls[c].kind == "link" {
                continue;
            }
            let label = controls[c].label.clone();
            let before = order.checked_sub(1).map(|o| places[o]);
            let after = places.get(order + 1).copied().unwrap_or(usize::MAX);
            let mut container = records[index].container;
            let mut own = None;
            while container > 0 {
                let part = &containers[container];
                if before.is_some_and(|b| b >= part.from) || after < part.to {
                    break;
                }
                own = Some(container);
                container = part.parent;
            }
            let mut of = own.and_then(|own| words(records, controls, containers[own].from, containers[own].to, &label));
            while of.is_none() {
                let from = containers[container].from.max(before.map_or(0, |b| b + 1));
                if from < index {
                    of = words(records, controls, from, index, &label);
                }
                if container == 0 {
                    break;
                }
                container = containers[container].parent;
            }
            // No words between it and the one before: the button that sends what's in a box, right after the box.
            if let (None, Some(before)) = (&of, before) {
                let field = records[before + 1..index].iter().rev().find_map(|r| match r.what {
                    What::Control(b) if EDITABLE.contains(&controls[b].kind) => Some(&controls[b]),
                    _ => None,
                });
                of = match (field, records[before].what) {
                    (Some(field), _) => Some(format!("the {}{} just before it", field.kind,
                                                     field.number.map(|n| format!(" [{n}]")).unwrap_or_default())),
                    (None, What::Control(p)) => controls[p].of.clone(),
                    _ => None,
                };
            }
            controls[c].of = of;
        }
    }
}

/// The first (a name, a title) and the longest of the rest (what it says): enough to tell it apart by.
fn words(records: &[Record], controls: &[Control], from: usize, to: usize, label: &str) -> Option<String> {
    let mut first: Option<&str> = None;
    let mut longest = "";
    for record in records[from..to].iter().take(80) {
        let text = record.text.as_str();
        let says = match record.what {
            What::Control(c) => TELLING.contains(&controls[c].kind) && text != label,
            _ => true,
        };
        if !says || text.chars().filter(|c| c.is_alphanumeric()).count() < 4 {
            continue;
        }
        match first {
            None => first = Some(text),
            Some(said) if text != said && text.chars().count() > longest.chars().count() => longest = text,
            _ => {}
        }
    }
    let short = |text: &str| if text.chars().count() > 48 { format!("{}…", cut(text, 46)) } else { text.to_string() };
    first.map(|first| if longest.is_empty() { short(first) } else { format!("{} · {}", short(first), short(longest)) })
}

// MARK: Which one is meant

#[derive(Debug, PartialEq)]
pub enum Pick {
    /// Its place among the controls.
    One(usize),
    /// More than one fits: none is pressed, the model chooses by number.
    Several(Vec<usize>),
    /// The only one in view belongs to something other than what `near` says.
    Another(usize),
    None,
}

/// How well a name answers the words asked for: 4 the same, 3 starting with them as words ("Sent 3" for "sent"), 2
/// starting with them, 1 holding them as words (or at all, when they're long enough to be nothing else), 0 not at all.
/// "send" isn't in "Resend".
fn score(name: &str, asked: &str) -> u8 {
    if name.is_empty() || asked.is_empty() {
        return 0;
    }
    let (name_words, asked_words) = (spaced(name), spaced(asked));
    if name == asked {
        4
    } else if name.starts_with(&format!("{asked} ")) {
        3
    } else if name.starts_with(asked) {
        2
    } else if !asked_words.trim().is_empty() && name_words.contains(&asked_words)
        || asked.chars().count() >= 12 && name.contains(asked) {
        1
    } else {
        0
    }
}

/// The control that `asked` names, among those on screen. `near`: words close to it (a person's name, a title). The
/// words may also describe it: "Reply under Shalina Bhargava's comment".
pub fn pick(asked: &str, near: &str, controls: &[Control]) -> Pick {
    let want = fold(asked);
    if want.is_empty() {
        return Pick::None;
    }
    let pool: Vec<usize> = (0..controls.len()).filter(|&c| controls[c].number.is_some() && !controls[c].label.is_empty()).collect();
    let near = tokens(near);
    let said = if near.is_empty() { tokens(asked) } else { near.clone() };
    // How many of the said words are in what a control belongs to (or, given `near`, in its own name too).
    let fits = |&c: &usize| {
        let mut around = tokens(controls[c].of.as_deref().unwrap_or_default());
        if !near.is_empty() {
            around.extend(tokens(&controls[c].label));
        }
        said.iter().filter(|w| around.contains(w)).count()
    };
    let closest = |list: Vec<usize>| -> Vec<usize> {
        let top = list.iter().map(fits).max().unwrap_or(0);
        list.into_iter().filter(|c| top == 0 || fits(c) == top).collect()
    };
    let best = pool.iter().map(|&c| score(&fold(&controls[c].label), &want)).max().unwrap_or(0);
    // A description: the control's own name is among the words, and what it belongs to is among the rest.
    if near.is_empty() && best < 3 {
        let named = closest(pool.iter().copied().filter(|c| {
            let label = tokens(&controls[*c].label);
            !label.is_empty() && label.len() <= 4 && label.iter().all(|w| said.contains(w)) && fits(c) > 0
        }).collect());
        match named.len() {
            0 => {}
            1 => return Pick::One(named[0]),
            _ => return Pick::Several(named),
        }
    }
    if best == 0 {
        return Pick::None;
    }
    let mut hits: Vec<usize> = pool.into_iter().filter(|&c| score(&fold(&controls[c].label), &want) == best).collect();
    // A page's own things before the browser's around it.
    if hits.iter().any(|&c| controls[c].in_page) {
        hits.retain(|&c| controls[c].in_page);
    }
    // A box around another of the same name (a dropdown and the field in it, a row and its link) is one thing: the
    // inner one is what's pressed.
    let all = hits.clone();
    hits.retain(|&c| !all.iter().any(|&inner| {
        let (outer, inner) = (&controls[c], &controls[inner]);
        inner.element > outer.element && inner.element < outer.until && inner.kind != outer.kind
            && fold(&inner.label) == fold(&outer.label)
    }));
    if hits.len() == 1 && !near.is_empty() && controls[hits[0]].of.is_some() && fits(&hits[0]) == 0 {
        return Pick::Another(hits[0]);
    }
    let hits = closest(hits);
    // The same link twice goes to one place.
    let same_link = hits.iter().all(|&c| controls[c].kind == "link" && fold(&controls[c].label) == fold(&controls[hits[0]].label));
    if hits.len() == 1 || same_link { Pick::One(hits[0]) } else { Pick::Several(hits) }
}

/// What the model is told instead of a guess.
pub fn choices(asked: &str, controls: &[Control], which: &[usize]) -> String {
    let list: Vec<String> = which.iter().take(12).map(|&c| controls[c].line()).collect();
    let more = if which.len() > 12 { format!("\n… and {} more", which.len() - 12) } else { String::new() };
    // A number alone isn't enough for one that sends or deletes: with its label too, the user is asked first.
    let how = if which.iter().any(|&c| risky(&controls[c].label)) { "its number, with its label too" } else { "its number" };
    format!("Not clicked: {} things here fit “{asked}”. Click the right one by {how}:\n{}{more}", which.len(), list.join("\n"))
}

/// What a click by words is on: which element, its name, and how it's described.
#[derive(Clone, Debug, PartialEq)]
pub struct Aim {
    pub element: usize,
    pub name: String,
    pub what: String,
}

/// What `asked` names in the window. An error is what the model is told (nothing was clicked); None: nothing there
/// answers to it.
pub fn aim(outline: &Outline, asked: &str, near: &str) -> Result<Option<Aim>, String> {
    let controls = &outline.controls;
    let want = fold(asked);
    // Words that are exactly there, when no control is called that: a menu or a list drawn without telling Windows
    // what it is.
    let exact = near.trim().is_empty() && outline.places.iter().any(|p| fold(&p.text) == want)
        && !controls.iter().any(|c| c.number.is_some() && score(&fold(&c.label), &want) > 1);
    match if exact { Pick::None } else { pick(asked, near, controls) } {
        Pick::One(c) => return Ok(Some(Aim { element: controls[c].element, name: controls[c].label.clone(),
                                             what: controls[c].described() })),
        Pick::Several(which) => return Err(choices(asked, controls, &which)),
        Pick::Another(c) => return Err(format!(
            "Not clicked: the only “{asked}” in view belongs to something else, not “{near}”:\n{}\nPress pagedown or pageup \
             to bring the right one into view, or click this one by its number if it is the one.", controls[c].line())),
        Pick::None => {}
    }
    let best = outline.places.iter().map(|p| score(&fold(&p.text), &want)).max().unwrap_or(0);
    if best == 0 {
        return Ok(None);
    }
    let all: Vec<&Place> = outline.places.iter().filter(|p| score(&fold(&p.text), &want) == best).collect();
    let mut hits: Vec<&Place> = all.iter().copied().filter(|outer| !all.iter().any(|inner| {
        inner.element > outer.element && inner.element < outer.until
    })).collect();
    let near = tokens(near);
    let fits = |p: &Place| {
        let around = tokens(&p.around);
        near.iter().filter(|w| around.contains(w)).count()
    };
    let top = hits.iter().map(|p| fits(p)).max().unwrap_or(0);
    hits.retain(|p| fits(p) == top);
    match hits[..] {
        [place] => Ok(Some(Aim { element: place.element, name: place.text.clone(), what: format!("\"{}\"", cut(&place.text, 80)) })),
        _ => Err(format!("Not clicked: {} places here say “{asked}”, and none is a button or a link. Say which with near \
                          (words next to it), or click something else by its number.", hits.len())),
    }
}

/// A control that sends, deletes or pays is clicked only once the user has been asked about it by its own words, which
/// is decided from the click's label. None when this label did ask (or there's nothing to ask about); otherwise what
/// the model is told, with the label that asks.
pub fn unasked(name: &str, label: &str, number: Option<usize>) -> Option<String> {
    let risks = risky_words(name);
    if risks.is_empty() {
        return None;
    }
    let (named, said) = (spaced(&fold(name)), spaced(&fold(label)));
    let asked = risky_words(label);
    if risks.iter().all(|w| asked.contains(w)) && (score(&fold(name), &fold(label)) > 0 || said.contains(&named)) {
        return None;
    }
    // The whole name, or for a long one (a row with a message in it) the part that matters.
    let use_label = if name.chars().count() <= 100 {
        name.trim().to_string()
    } else {
        let spots: Vec<(usize, usize)> = risks.iter().filter_map(|w| {
            let word = format!(" {w} ");
            named.find(&word).map(|at| (at, at + word.len()))
        }).collect();
        let from = spots.iter().map(|s| s.0).min().unwrap_or(0);
        let to = spots.iter().map(|s| s.1).max().unwrap_or(named.len());
        named[from..to].trim().to_string()
    };
    Some(format!("Not clicked: {}this is \"{}\". Click it with {}label \"{use_label}\" instead (the user is asked first).",
                 number.map(|n| format!("[{n}]: ")).unwrap_or_default(), cut(name, 100),
                 number.map(|n| format!("number {n} and ")).unwrap_or_default()))
}

// MARK: Words

fn clean(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Lower case, without accents, single spaces: "José  Peña" → "jose pena".
fn fold(text: &str) -> String {
    let plain = |c: char| match c {
        'à'..='å' | 'ā' | 'ă' | 'ą' => 'a',
        'ç' | 'ć' | 'č' => 'c',
        'ď' | 'đ' => 'd',
        'è'..='ë' | 'ē' | 'ė' | 'ę' | 'ě' => 'e',
        'ğ' => 'g',
        'ì'..='ï' | 'ī' | 'ı' => 'i',
        'ł' => 'l',
        'ñ' | 'ń' | 'ň' => 'n',
        'ò'..='ö' | 'ø' | 'ō' | 'ő' => 'o',
        'ř' => 'r',
        'ś' | 'ş' | 'š' | 'ș' => 's',
        'ţ' | 'ť' | 'ț' => 't',
        'ù'..='ü' | 'ū' | 'ů' | 'ű' => 'u',
        'ý' | 'ÿ' => 'y',
        'ź' | 'ż' | 'ž' => 'z',
        _ => c,
    };
    clean(&text.to_lowercase().chars().filter(|c| !('\u{300}'..='\u{36f}').contains(c)).map(plain).collect::<String>())
}

/// Only its words, with a space around each: " reply all ".
fn spaced(text: &str) -> String {
    format!(" {} ", text.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).collect::<Vec<_>>().join(" "))
}

const FILLER: &[&str] = &["the", "a", "an", "of", "on", "in", "under", "below", "above", "by", "s", "to", "for", "button", "link",
                          "field", "box", "comment", "post", "and", "is", "at"];

fn tokens(text: &str) -> Vec<String> {
    fold(text).split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty() && !FILLER.contains(w)).map(String::from).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(depth: usize, kind: Kind, name: &str) -> Element {
        Element { depth, kind, name: name.into(), state: String::new(), shown: true }
    }
    fn text(depth: usize, name: &str) -> Element {
        at(depth, Kind::Text, name)
    }
    fn control(depth: usize, kind: &'static str, name: &str) -> Element {
        at(depth, Kind::Control(kind), name)
    }
    fn button(depth: usize, name: &str) -> Element {
        control(depth, "button", name)
    }
    fn group(depth: usize) -> Element {
        at(depth, Kind::Other, "")
    }

    const BOX: &str = "Text editor for creating comment";

    /// A comment at `depth`: who and what they say, its buttons, a reply box when it's open, and the replies in it.
    fn comment(depth: usize, who: &str, words: &str, open: bool, replies: Vec<Element>) -> Vec<Element> {
        let d = depth;
        let mut out = vec![group(d), group(d + 1), control(d + 2, "link", who), text(d + 3, who), text(d + 2, "• 1st"),
                           group(d + 1), text(d + 2, words),
                           group(d + 1), button(d + 2, "Like"), text(d + 3, "Like"), button(d + 2, "Reply"), text(d + 3, "Reply")];
        if open {
            out.extend([group(d + 1), control(d + 2, "text field", BOX), button(d + 2, "Reply")]);
        }
        out.extend(replies);
        out
    }

    fn page(open: bool) -> Vec<Element> {
        let mut out = vec![group(0), button(1, "Reload"), control(0, "document", "Activity"), group(1), group(2),
                           control(3, "link", "Shubham Agrawal"), text(3, "4d"),
                           text(2, "It's 11:40 at night. You have one more message to send."),
                           group(2), button(3, "Like"), button(3, "Comment"), control(2, "text field", BOX)];
        out.extend(comment(2, "Shubham Agrawal", "Murmur is free to download", false, vec![]));
        out.extend(comment(2, "Faraz Saeed", "Nice brother", false, vec![]));
        out.extend(comment(2, "Shalina Bhargava", "Great work! Have plenty of questions", open,
                           comment(3, "Shubham Agrawal", "Thank you! Free on Friday?", false, vec![])));
        out.extend(comment(2, "Nikhil Rao", "Does it work offline?", false, vec![]));
        out
    }

    fn controls(elements: &[Element]) -> Vec<Control> {
        read(elements, 9000).controls
    }
    fn named<'a>(controls: &'a [Control], label: &str) -> Vec<&'a Control> {
        controls.iter().filter(|c| c.label == label).collect()
    }
    fn one(pick: Pick, controls: &[Control]) -> &Control {
        match pick {
            Pick::One(c) => &controls[c],
            other => panic!("not one: {other:?}"),
        }
    }

    #[test]
    fn every_reply_is_listed_with_the_comment_its_under() {
        let controls = controls(&page(false));
        let replies = named(&controls, "Reply");
        let whose: Vec<&str> = replies.iter().map(|c| c.of.as_deref().unwrap_or_default().split(" · ").next().unwrap()).collect();
        assert_eq!(whose, ["Shubham Agrawal", "Faraz Saeed", "Shalina Bhargava", "Shubham Agrawal", "Nikhil Rao"]);
        assert_eq!(replies[2].of.as_deref(), Some("Shalina Bhargava · Great work! Have plenty of questions"));
        assert_eq!(replies[3].of.as_deref(), Some("Shubham Agrawal · Thank you! Free on Friday?"), "a reply in a comment is its own");
    }

    #[test]
    fn the_list_is_in_reading_order_with_every_name_where_it_stands() {
        let outline = read(&page(false), 9000);
        let lines: Vec<&str> = outline.text.lines().collect();
        let shalina = lines.iter().position(|l| l.contains("link \"Shalina Bhargava\"")).unwrap();
        assert_eq!(lines[shalina + 1], "• 1st", "said by every comment, and listed in every one");
        assert_eq!(lines[shalina + 2], "Great work! Have plenty of questions");
        assert!(lines[shalina + 3].contains("button \"Like\" of: Shalina Bhargava"));
        assert!(lines[shalina + 4].contains("button \"Reply\" of: Shalina Bhargava"));
        assert!(!lines.contains(&"Reply"), "a button's own words aren't listed again");
        // Numbered from 1 with none left out, each number the control's own.
        let numbers: Vec<usize> = outline.controls.iter().filter_map(|c| c.number).collect();
        assert_eq!(numbers, (1..=outline.controls.len()).collect::<Vec<_>>());
    }

    #[test]
    fn a_button_is_picked_by_whose_it_is_and_never_guessed() {
        let controls = controls(&page(false));
        let hers = Some("Shalina Bhargava · Great work! Have plenty of questions");
        assert_eq!(one(pick("Reply", "Shalina's comment", &controls), &controls).of.as_deref(), hers);
        assert_eq!(one(pick("Reply link under Shalina Bhargava's comment", "", &controls), &controls).of.as_deref(), hers);
        assert!(one(pick("like", "Faraz Saeed", &controls), &controls).of.as_deref().unwrap().starts_with("Faraz"));
        let Pick::Several(all) = pick("Reply", "", &controls) else { panic!("a guess") };
        assert_eq!(all.len(), 5);
        let said = choices("Reply", &controls, &all);
        assert!(said.starts_with("Not clicked: 5 things here fit “Reply”. Click the right one by its number:"), "{said}");
        let number = controls[all[2]].number.unwrap();
        assert!(said.contains(&format!("[{number}] button \"Reply\" of: Shalina Bhargava")), "{said}");
        assert!(matches!(pick("Reply", "Priya", &controls), Pick::Several(_)), "none is Priya's: no guess");
        assert!(matches!(pick("Comment", "", &controls), Pick::One(_)), "one of its name: pressed");
        assert!(matches!(pick("Shubham Agrawal", "", &controls), Pick::One(_)), "the same link is one place");
        assert_eq!(pick("Delete", "", &controls), Pick::None);
    }

    /// Reply pressed: a second box with the same name as the post's, and a second Reply that sends.
    #[test]
    fn the_reply_box_is_told_apart_from_the_posts_and_its_send_button_from_the_one_that_opened_it() {
        let controls = controls(&page(true));
        let boxes = named(&controls, BOX);
        assert_eq!(boxes.len(), 2);
        assert!(boxes[0].of.as_deref().unwrap().starts_with("Shubham Agrawal · It's 11:40"), "{:?}", boxes[0].of);
        assert!(boxes[1].of.as_deref().unwrap().starts_with("Shalina Bhargava"), "{:?}", boxes[1].of);
        let sends = named(&controls, "Reply")[3];
        assert_eq!(sends.of, Some(format!("the text field [{}] just before it", boxes[1].number.unwrap())));
        assert_eq!(one(pick(BOX, "Shalina", &controls), &controls).number, boxes[1].number);
    }

    #[test]
    fn rows_without_any_grouping_are_told_apart_by_the_words_before() {
        let flat: Vec<Element> = ["report.pdf", "invoice.pdf", "notes.txt"].iter().flat_map(|n| [text(0, n), button(0, "Delete")]).collect();
        let of: Vec<Option<String>> = controls(&flat).into_iter().map(|c| c.of).collect();
        assert_eq!(of, [Some("report.pdf".into()), Some("invoice.pdf".into()), Some("notes.txt".into())]);
        // Rows that are a control of their own, and named parts of the window, say it as well.
        for kind in [Kind::Control("list item"), Kind::Part] {
            let rows: Vec<Element> = ["report.pdf", "invoice.pdf"].iter()
                .flat_map(|n| [at(0, kind, n), text(1, n), button(1, "Delete")]).collect();
            let all = controls(&rows);
            assert_eq!(named(&all, "Delete")[1].of.as_deref(), Some("invoice.pdf"));
        }
    }

    #[test]
    fn whats_scrolled_away_isnt_listed_or_pressed_but_still_counts() {
        let mut elements = vec![text(0, "Faraz Saeed"), button(0, "Reply"), text(0, "Shalina Bhargava"), button(0, "Reply")];
        elements[2].shown = false;
        elements[3].shown = false;
        let outline = read(&elements, 9000);
        assert_eq!(outline.text, "Faraz Saeed\n[1] button \"Reply\" of: Faraz Saeed");
        // The only one in view is Faraz's: asked for hers, it isn't pressed instead.
        let said = aim(&outline, "Reply", "Shalina").unwrap_err();
        assert!(said.starts_with("Not clicked: the only “Reply” in view") && said.contains("[1] button \"Reply\" of: Faraz"), "{said}");
        assert_eq!(aim(&outline, "Reply", "Faraz").unwrap().unwrap().element, 1);
    }

    #[test]
    fn a_long_window_is_cut_but_its_controls_keep_their_numbers() {
        let mut elements: Vec<Element> = (0..400).map(|n| text(0, &format!("Line number {n}"))).collect();
        elements.push(button(0, "Save"));
        let outline = read(&elements, 400);
        assert!(outline.text.starts_with("Line number 0\n") && outline.text.ends_with("than fits here)"));
        assert!(outline.text.chars().count() < 480);
        assert_eq!(aim(&outline, "Save", "").unwrap().unwrap().element, 400);
        assert_eq!(outline.controls[0].number, Some(1));
    }

    #[test]
    fn only_the_same_words_side_by_side_are_said_once() {
        let mut email = control(0, "text field", "Email");
        email.state = " = \"a@b.com\"".into();
        let outline = read(&[text(0, "Total"), text(0, "Total"), text(0, "₹500"), text(0, "Total"), email,
                             control(0, "link", "Article"), control(0, "link", "Article"),
                             text(0, "A heading"), text(1, "A heading")], 9000);
        assert_eq!(outline.text, "Total\n₹500\nTotal\n[1] text field \"Email\" = \"a@b.com\"\n[2] link \"Article\"\nA heading");
    }

    #[test]
    fn a_box_and_the_field_in_it_are_one_thing() {
        let all = controls(&[control(0, "dropdown", "Font"), control(1, "text field", "Font"), button(1, "Open")]);
        assert_eq!(pick("font", "", &all), Pick::One(1));
        // A folder in a folder of the same name isn't.
        let all = controls(&[control(0, "item", "src"), control(1, "item", "src")]);
        assert!(matches!(pick("src", "", &all), Pick::Several(_)));
    }

    #[test]
    fn names_are_matched_as_words() {
        let all = controls(&[button(0, "Resend code"), button(0, "Send now"), button(0, "Peña (Inbox)")]);
        assert_eq!(pick("send", "", &all), Pick::One(1));
        assert_eq!(pick("inbox", "", &all), Pick::One(2));
        assert_eq!(pick("pena", "", &all), Pick::One(2));
        assert_eq!(pick("code sent", "", &all), Pick::None);
        // The page's own before the browser's around it, unless the browser's is the better match.
        let all = controls(&[button(0, "Share"), button(0, "Extensions"), control(0, "document", "Page"), button(1, "Share"),
                             control(1, "link", "Browser extensions guide")]);
        assert_eq!(pick("Share", "", &all), Pick::One(3));
        assert_eq!(pick("Extensions", "", &all), Pick::One(1));
    }

    #[test]
    fn words_that_arent_a_control_are_clicked_when_theres_one_of_them() {
        let outline = read(&[text(0, "Documents"), button(0, "Search documents"), text(0, "Priya"), text(0, "Mute"), text(0, "Rahul"),
                             text(0, "Mute")], 9000);
        assert_eq!(aim(&outline, "documents", "").unwrap().unwrap().element, 0);
        assert!(aim(&outline, "Mute", "").unwrap_err().starts_with("Not clicked: 2 places here say “Mute”"));
        assert_eq!(aim(&outline, "Settings", ""), Ok(None));
    }

    /// Every click passes this before anything is pressed: a control that sends or deletes only with its own words.
    #[test]
    fn one_that_sends_or_deletes_is_never_pressed_under_another_name() {
        assert_eq!(unasked("Reply", "", Some(3)), None);
        let back = unasked("Delete", "", Some(3)).unwrap();
        assert!(back.starts_with("Not clicked: [3]: this is \"Delete\". Click it with number 3 and label \"Delete\""), "{back}");
        assert_eq!(unasked("Delete", "Delete", Some(3)), None);
        assert_eq!(unasked("Delete", "Delete under Shalina's comment", None), None);
        assert_eq!(unasked("Send now", "send", None), None);
        assert!(unasked("Delete", "Like", Some(3)).is_some(), "another control's label");
        assert!(unasked("Delete", "Send", Some(3)).is_some(), "asked about sending, not deleting");
        assert!(unasked("Send to Rahul", "Send to Priya", Some(3)).is_some());
        assert!(unasked("Discard changes", "changes", None).is_some(), "found by a word that doesn't say what it does");
        // A long row: the label it's told to use is one that asks.
        let row = format!("Priya {} please send the deck and delete the old one {}", "word ".repeat(30), "word ".repeat(30));
        let back = unasked(&row, "Priya", None).unwrap();
        assert!(back.contains("label \"send the deck and delete\""), "{back}");
        assert_eq!(unasked(&row, "send the deck and delete", None), None);
    }

    #[test]
    fn several_that_send_or_delete_say_to_use_the_label_too() {
        let all = controls(&[text(0, "report.pdf"), button(0, "Delete"), text(0, "notes.txt"), button(0, "Delete")]);
        let Pick::Several(which) = pick("Delete", "", &all) else { panic!("a guess") };
        assert!(choices("Delete", &all, &which).contains("by its number, with its label too:"));
        assert_eq!(pick("Delete", "notes.txt", &all), Pick::One(1));
    }
}
