//! What to cover on a screenshot before it's shared, as the Mac's CoverText: which words of a line read off the picture
//! (Windows' OCR gives each word with its box) make up an item the model named to hide. Free of Windows, so it's
//! tested anywhere. Read off a picture, words don't come back as written ("₹1,50,000" read as "71,50,000"), so the
//! comparison is of letters and digits only, and a figure is also found by its digits alone.

/// Kinds of thing, named in words, that cover every one of them.
const EMAILS: &[&str] = &["email addresses", "email address", "emails", "email ids", "email id", "e-mail addresses"];
const PHONES: &[&str] = &["phone numbers", "phone number", "mobile numbers", "mobile number"];
const AMOUNTS: &[&str] = &["amounts", "amount", "money", "prices", "price", "figures"];
const SIGNS: &str = "₹$€£¥";
const MONEY_WORDS: &[&str] = &["rs", "rs.", "inr", "usd", "eur", "rupees", "dollars", "euros", "lakh", "lakhs", "crore", "cr"];

fn core(text: &str) -> String {
    text.chars().filter(|c| c.is_alphanumeric()).flat_map(char::to_lowercase).collect()
}

fn digits(text: &str) -> String {
    text.chars().filter(char::is_ascii_digit).collect()
}

/// The model's `hide` argument as a list: one per line, or separated by ";" or "|" (commas stay: "₹1,50,000"). A lone
/// sign or a single short common word ("₹", "credits") isn't an item: it blacks out every place the word is used.
pub fn list(said: &str) -> Vec<String> {
    said.split(['\n', ';', '|']).map(|s| s.trim().to_string())
        .filter(|item| {
            if core(item).chars().count() < 3 {
                return false;
            }
            let lower = item.to_lowercase();
            let kind = EMAILS.contains(&lower.as_str()) || PHONES.contains(&lower.as_str()) || AMOUNTS.contains(&lower.as_str());
            kind || item.chars().any(|c| c.is_ascii_digit()) || item.contains(' ') || item.contains('@') || item.contains('.')
                || item.chars().next().is_some_and(char::is_uppercase)
        })
        .collect()
}

/// The digits of an amount or number, for checking the covered picture: none of these may still show.
pub fn digits_of(item: &str) -> Option<String> {
    let d = digits(item);
    (d.len() >= 4).then_some(d)
}

/// Which of a line's words (by index) to cover for `item`.
pub fn words_to_cover(item: &str, words: &[String]) -> Vec<usize> {
    let lower = item.trim().to_lowercase();
    let mut out: Vec<usize> = Vec::new();
    if EMAILS.contains(&lower.as_str()) {
        out.extend(words.iter().enumerate().filter(|(_, w)| w.contains('@')).map(|(i, _)| i));
        return out;
    }
    if PHONES.contains(&lower.as_str()) {
        // A run of number groups with seven digits or more between them.
        let mut i = 0;
        while i < words.len() {
            let mut j = i;
            let mut count = 0;
            while j < words.len() && !words[j].is_empty()
                && words[j].chars().all(|c| c.is_ascii_digit() || "+-()".contains(c)) && words[j].chars().any(|c| c.is_ascii_digit()) {
                count += digits(&words[j]).len();
                j += 1;
            }
            if count >= 7 {
                out.extend(i..j);
            }
            i = j.max(i + 1);
        }
        return out;
    }
    if AMOUNTS.contains(&lower.as_str()) {
        for (i, w) in words.iter().enumerate() {
            let signed = w.chars().next().is_some_and(|c| SIGNS.contains(c));
            let number = digits(w).len() >= 3 && w.chars().all(|c| c.is_ascii_digit() || ",.".contains(c) || SIGNS.contains(c));
            let beside = |k: Option<&String>| k.is_some_and(|k| MONEY_WORDS.contains(&k.to_lowercase().as_str()) || k.chars().all(|c| SIGNS.contains(c)));
            if (signed && digits(w).len() >= 1) || (number && (beside(i.checked_sub(1).and_then(|p| words.get(p))) || beside(words.get(i + 1)))) {
                out.push(i);
            }
        }
        return out;
    }
    let target = core(item);
    if target.chars().count() < 3 {
        return out;
    }
    // The line's letters and digits, each with the word it's in.
    let mut kept: Vec<char> = Vec::new();
    let mut owner: Vec<usize> = Vec::new();
    for (i, w) in words.iter().enumerate() {
        for c in core(w).chars() {
            kept.push(c);
            owner.push(i);
        }
    }
    let target: Vec<char> = target.chars().collect();
    let sign_first = item.trim().chars().next().is_some_and(|c| !c.is_alphanumeric());
    let mut start = 0;
    while start + target.len() <= kept.len() {
        let end = start + target.len();
        // A number isn't part of a longer one ("98765" isn't in "1987654"), unless a currency sign was read as a digit.
        let cuts = (target[0].is_ascii_digit() && !sign_first && start > 0 && kept[start - 1].is_ascii_digit() && owner[start - 1] == owner[start])
            || (target[target.len() - 1].is_ascii_digit() && end < kept.len() && kept[end].is_ascii_digit() && owner[end] == owner[end - 1]);
        if !cuts && kept[start..end] == target[..] {
            out.extend(owner[start]..=owner[end - 1]);
            start = end;
        } else {
            start += 1;
        }
    }
    if out.is_empty() {
        // A long phrase that wraps: this whole line is a piece of it.
        let line: String = kept.iter().collect();
        let whole: String = target.iter().collect();
        if line.chars().count() >= 10 && whole.contains(&line) {
            out.extend(0..words.len());
        }
        // Its figures, by their digits (a sign read as a digit makes one more in front).
        for number in numbers(item) {
            for (i, w) in words.iter().enumerate() {
                let d = digits(w);
                if d.ends_with(&number) && d.len() <= number.len() + usize::from(sign_first) {
                    out.push(i);
                }
            }
        }
    }
    out.sort_unstable();
    out.dedup();
    out
}

/// The numbers in an item worth covering: three digits or more.
fn numbers(item: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut current = String::new();
    let flush = |current: &mut String, found: &mut Vec<String>| {
        let d = digits(current);
        if d.len() >= 3 {
            found.push(d);
        }
        current.clear();
    };
    let chars: Vec<char> = item.chars().collect();
    for (i, c) in chars.iter().enumerate() {
        let joins = (*c == ',' || *c == '.') && i > 0 && chars[i - 1].is_ascii_digit() && chars.get(i + 1).is_some_and(char::is_ascii_digit);
        if c.is_ascii_digit() || joins {
            current.push(*c);
        } else {
            flush(&mut current, &mut found);
        }
    }
    flush(&mut current, &mut found);
    found
}

/// What the model is told after covering: what was found, what wasn't, and what can still be read.
pub fn report(items: &[String], covered: &[String], still: &[String]) -> String {
    let missing: Vec<&String> = items.iter().filter(|i| !covered.contains(i)).collect();
    let mut said = String::new();
    if !covered.is_empty() {
        said += &format!(" Covered: {}.", covered.join("; "));
    }
    if !missing.is_empty() {
        said += &format!(" Couldn't find on it: {}. If one of these shows on the picture, it is NOT covered.",
                         missing.iter().map(|s| s.as_str()).collect::<Vec<_>>().join("; "));
    }
    if !still.is_empty() {
        said += &format!(" STILL VISIBLE on it, NOT covered: {}. Say so; don't share it as hidden.", still.join("; "));
    }
    said
}

#[cfg(test)]
mod tests {
    use super::*;

    fn w(line: &str) -> Vec<String> {
        line.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn a_phrase_by_its_letters() {
        let line = w("You get ₹1,50,000 in API credits today");
        assert_eq!(words_to_cover("₹1,50,000 in API credits", &line), vec![2, 3, 4, 5]);
        assert_eq!(words_to_cover("api CREDITS", &line), vec![4, 5]);
    }

    #[test]
    fn a_sign_read_as_a_digit() {
        let line = w("You get 71,50,000 in credits");
        assert_eq!(words_to_cover("₹1,50,000", &line), vec![2]);
        assert!(words_to_cover("1,50,000", &w("ref 9150000 sent")).is_empty());
    }

    #[test]
    fn kinds() {
        assert_eq!(words_to_cover("email addresses", &w("from priya@sarvam.ai to me")), vec![1]);
        assert_eq!(words_to_cover("phone numbers", &w("call +91 98765 43210 now")), vec![1, 2, 3]);
        assert_eq!(words_to_cover("amounts", &w("a grant of ₹25,000 and 3,000 credits")), vec![3]);
        assert_eq!(words_to_cover("amounts", &w("pay 1,500 rupees")), vec![1]);
    }

    #[test]
    fn a_wrapped_phrase() {
        let item = "Your startup gets business tier access for twelve months";
        assert_eq!(words_to_cover(item, &w("business tier access for")), vec![0, 1, 2, 3]);
    }

    #[test]
    fn the_list_drops_lone_signs_and_words() {
        assert_eq!(list("₹\ncredits\n₹1,50,000; Shubham Agrawal | priya@x.ai"), vec!["₹1,50,000", "Shubham Agrawal", "priya@x.ai"]);
        assert_eq!(digits_of("₹1,50,000").as_deref(), Some("150000"));
        assert!(report(&["a".into(), "b".into()], &["a".into()], &[]).contains("Couldn't find on it: b"));
    }
}
