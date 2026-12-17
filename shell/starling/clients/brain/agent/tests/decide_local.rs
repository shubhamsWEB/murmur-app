//! Port of Starling's (MIT) decide/local.py and decide/base.py held to the Python: tests/fixtures/decide_local.json is
//! recorded from the Python by docs/starling-port/recorders/decide_local.py. Then the Python tests of the offline
//! decider (tests/test_local_decider.py, test_local_decider_word_forms.py and the decide parts of
//! test_risk_word_forms.py), ported.

use std::sync::LazyLock;

use starling_brain::decide::base::{self as q, Answer, Decider, Question};
use starling_brain::decide::local::{self as local, LocalDecider, risk_level, risky};
use starling_brain::decide::pyunicode;
use starling_pycompat::pattern::Flags;
use starling_pycompat::re::PyRe;
use serde_json::Value;

static FIXTURE: LazyLock<Value> = LazyLock::new(|| {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/decide_local.json");
    serde_json::from_str(&std::fs::read_to_string(path).expect("decide_local.json")).unwrap()
});

fn s(v: &Value) -> &str {
    v.as_str().unwrap()
}

fn pattern(name: &str) -> &'static PyRe {
    match name {
        "RISKY" => &local::RISKY,
        "BACKS_OUT" => &local::BACKS_OUT,
        "MILD" => &local::MILD,
        "IMPERATIVE" => &local::IMPERATIVE,
        "RISKY_I18N" => &local::RISKY_I18N,
        "RISKY_I18N_PLAIN" => &local::RISKY_I18N_PLAIN,
        "IMPERATIVE_I18N" => &local::IMPERATIVE_I18N,
        "IMPERATIVE_I18N_PLAIN" => &local::IMPERATIVE_I18N_PLAIN,
        "_MARKED_SAFE" => &local::MARKED_SAFE,
        _ => panic!("{name}"),
    }
}

fn pattern_text(name: &str) -> &'static str {
    match name {
        "RISKY" => local::RISKY_PATTERN,
        "BACKS_OUT" => local::BACKS_OUT_PATTERN,
        "MILD" => local::MILD_PATTERN,
        "IMPERATIVE" => local::IMPERATIVE_PATTERN,
        "RISKY_I18N" => local::RISKY_I18N_PATTERN,
        "RISKY_I18N_PLAIN" => local::RISKY_I18N_PLAIN_PATTERN,
        "IMPERATIVE_I18N" => local::IMPERATIVE_I18N_PATTERN,
        "IMPERATIVE_I18N_PLAIN" => local::IMPERATIVE_I18N_PLAIN_PATTERN,
        "_MARKED_SAFE" => local::MARKED_SAFE_PATTERN,
        _ => panic!("{name}"),
    }
}

/// The span of the first match in code points, as Python's `m.span()`.
fn span(re: &PyRe, text: &str) -> Value {
    match re.search(text) {
        None => Value::Null,
        Some(c) => {
            let m = c.get(0).unwrap();
            let a = text[..m.start()].chars().count();
            let b = text[..m.end()].chars().count();
            serde_json::json!([a, b])
        }
    }
}

#[test]
fn patterns_are_the_pythons() {
    let f = &FIXTURE;
    assert_eq!(s(&f["unidata"]), pyunicode::UNIDATA);
    for (name, p) in f["patterns"].as_object().unwrap() {
        assert_eq!(pattern_text(name), s(&p["pattern"]), "{name}");
        let ignore_case = p["flags"].as_i64().unwrap() & 2 != 0;
        let expected = matches!(
            name.as_str(),
            "RISKY" | "BACKS_OUT" | "MILD" | "IMPERATIVE" | "RISKY_I18N" | "IMPERATIVE_I18N"
        );
        assert_eq!(ignore_case, expected, "{name} flags");
    }
    assert_eq!(local::RISKY_WORDS, s(&f["risky_words"]));
    assert_eq!(local::IMPERATIVE_WORDS, s(&f["imperative_words"]));
    let looks: Vec<(char, char)> = f["lookalikes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| (s(&p[0]).chars().next().unwrap(), s(&p[1]).chars().next().unwrap()))
        .collect();
    assert_eq!(looks, local::LOOKALIKES);
}

#[test]
fn invisible_characters_are_the_pythons() {
    let expected: Vec<u32> = FIXTURE["invisible"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_u64().unwrap() as u32)
        .collect();
    let got: Vec<u32> = (0..0x110000u32)
        .filter_map(char::from_u32)
        .filter(|&c| local::invisible(c))
        .map(|c| c as u32)
        .collect();
    assert_eq!(got, expected);
}

#[test]
fn texts_read_as_in_python() {
    let mut bad = vec![];
    for case in FIXTURE["texts"].as_array().unwrap() {
        let text = s(&case["text"]);
        let mut check = |what: &str, ok: bool| {
            if !ok {
                bad.push(format!("{what} {text:?}"));
            }
        };
        check("normalize", local::normalize(text) == s(&case["normalize"]));
        check("strip_marks", local::strip_marks(text) == s(&case["strip_marks"]));
        let readings: Vec<&str> = case["readings"].as_array().unwrap().iter().map(s).collect();
        check("readings", local::readings(text) == readings);
        check("risky", risky(text) == case["risky"].as_bool().unwrap());
        check(
            "imperative",
            local::imperative(text) == case["imperative"].as_bool().unwrap(),
        );
        check(
            "backs_out",
            local::BACKS_OUT.match_(text).is_some() == case["backs_out"].as_bool().unwrap(),
        );
        for (name, want) in case["search"].as_object().unwrap() {
            check(&format!("search {name}"), span(pattern(name), text) == *want);
        }
        for pair in case["risk_level"].as_array().unwrap() {
            let levels = pair[0].as_i64().unwrap();
            check(
                &format!("risk_level {levels}"),
                risk_level(text, levels) == pair[1].as_f64().unwrap(),
            );
        }
    }
    assert!(
        bad.is_empty(),
        "{} differences, first: {:?}",
        bad.len(),
        &bad[..bad.len().min(20)]
    );
}

/// The sweep in four parts, so the test threads share it.
fn sweep_part(part: usize) {
    let mut bad = vec![];
    let rows = FIXTURE["sweep"].as_array().unwrap();
    for row in rows.iter().skip(part).step_by(4) {
        let text = s(&row[0]);
        let got = [
            risky(text),
            local::imperative(text),
            local::MILD.is_search(text),
            local::BACKS_OUT.match_(text).is_some(),
        ];
        let want: Vec<bool> = row.as_array().unwrap()[1..]
            .iter()
            .map(|v| v.as_bool().unwrap())
            .collect();
        if got[..] != want[..] {
            bad.push(format!("{text:?}: {got:?} != {want:?}"));
        }
    }
    assert!(
        bad.is_empty(),
        "{} differences, first: {:?}",
        bad.len(),
        &bad[..bad.len().min(20)]
    );
}

#[test]
fn sweep_reads_as_in_python_0() {
    sweep_part(0);
}

#[test]
fn sweep_reads_as_in_python_1() {
    sweep_part(1);
}

#[test]
fn sweep_reads_as_in_python_2() {
    sweep_part(2);
}

#[test]
fn sweep_reads_as_in_python_3() {
    sweep_part(3);
}

/// test_risk_word_forms.py's `test_joiners_only_tighten`, on its own random texts (seed 0): `risky` and `risky` as it
/// was before underscores and hyphens counted as joiners both agree with the Python, and whatever matched before
/// still matches.
#[test]
fn joiners_only_tighten() {
    assert!(local::RISKY_PATTERN.contains(r"[\s-]*"));
    let old = PyRe::new(
        &local::RISKY_PATTERN.replace(r"[\s-]*", r"\s*"),
        Flags {
            ignore_case: true,
            ..Flags::default()
        },
    );
    let matches = |t: &str| old.is_search(t) || local::RISKY_I18N.is_search(t) || local::RISKY_I18N_PLAIN.is_search(t);
    let before = |text: &str| {
        let n = local::normalize(text);
        let stripped = local::strip_marks(&local::MARKED_SAFE.sub(&n, 0, |_| " ".to_string()));
        [n, stripped]
            .iter()
            .any(|t| matches(t) || matches(&local::translate_lookalikes(t)))
    };
    let rows = FIXTURE["joiners"].as_array().unwrap();
    assert_eq!(rows.len(), 20000);
    for row in rows {
        let text = s(&row[0]);
        let (now, was) = (risky(text), before(text));
        assert_eq!(now, row[1].as_bool().unwrap(), "{text:?}");
        assert_eq!(was, row[2].as_bool().unwrap(), "{text:?} before joiners");
        assert!(now || !was, "{text:?}");
    }
}

#[test]
fn unicode_reads_as_in_python() {
    let mut bad = vec![];
    for row in FIXTURE["unicode"].as_array().unwrap() {
        let text = s(&row[0]);
        let got = [
            pyunicode::nfd(text),
            pyunicode::nfkd(text),
            pyunicode::nfc(text),
            pyunicode::nfkc(text),
            pyunicode::casefold(text),
            starling_pycompat::text::lower(text),
            local::normalize(text),
            local::strip_marks(text),
        ];
        for (i, (g, w)) in got.iter().zip(&row.as_array().unwrap()[1..]).enumerate() {
            if g != s(w) {
                bad.push(format!("{i} {text:?}: {g:?} != {:?}", s(w)));
            }
        }
    }
    assert!(
        bad.is_empty(),
        "{} differences, first: {:?}",
        bad.len(),
        &bad[..bad.len().min(20)]
    );
}

#[test]
fn categories_are_the_pythons() {
    for row in FIXTURE["categories"].as_array().unwrap() {
        let cp = row[0].as_u64().unwrap() as u32;
        let c = char::from_u32(cp).unwrap();
        assert_eq!(pyunicode::category(c), s(&row[1]), "U+{cp:04X}");
    }
}

fn question(v: &Value) -> Question {
    Question {
        name: s(&v["name"]).into(),
        kind: s(&v["kind"]).into(),
        instructions: s(&v["instructions"]).into(),
        options: v["options"]
            .as_array()
            .map(|o| o.iter().map(|x| s(x).to_string()).collect()),
        levels: v["levels"].as_i64(),
    }
}

/// An answer as the fixture has it (floats as their repr, latency left out).
fn answer(v: &Value) -> Answer {
    let num = |x: &Value| x.as_str().map(|t| t.parse::<f64>().unwrap());
    Answer {
        name: s(&v["name"]).into(),
        kind: s(&v["kind"]).into(),
        probability: num(&v["probability"]),
        choice: v["choice"].as_str().map(Into::into),
        probabilities: v["probabilities"].as_array().map(|p| {
            p.iter()
                .map(|kv| (s(&kv[0]).to_string(), num(&kv[1]).unwrap()))
                .collect()
        }),
        score: num(&v["score"]),
        latency_ms: 0.0,
        backend: s(&v["backend"]).into(),
        confidence: num(&v["confidence"]),
    }
}

#[test]
fn builders_are_the_pythons() {
    let built = [
        q::addressed_to_agent(),
        q::target(["a", "b"]),
        q::step_done(),
        q::risk(5),
        q::risk(3),
        q::needs_replan(),
    ];
    let want: Vec<Question> = FIXTURE["builders"].as_array().unwrap().iter().map(question).collect();
    assert_eq!(built.to_vec(), want);
}

#[tokio::test]
async fn decide_answers_as_in_python() {
    let all: Vec<Question> = FIXTURE["questions"].as_array().unwrap().iter().map(question).collect();
    for case in FIXTURE["decide"].as_array().unwrap() {
        let qs: Vec<Question> = match case.get("questions") {
            Some(v) => v.as_array().unwrap().iter().map(question).collect(),
            None => all.clone(),
        };
        let text = s(&case["text"]);
        let answers = LocalDecider.decide(&qs, text, &[], None).await.unwrap();
        assert!(answers.iter().all(|a| a.latency_ms >= 0.0));
        let got: Vec<Answer> = answers.into_iter().map(|a| Answer { latency_ms: 0.0, ..a }).collect();
        let want: Vec<Answer> = case["answers"].as_array().unwrap().iter().map(answer).collect();
        assert_eq!(got, want, "{text:?}");
    }
}

// ---------------------------------------------------------------- tests/test_local_decider.py

fn decide(questions: &[Question], text: &str) -> Vec<Answer> {
    LocalDecider::new().answer(questions, text)
}

#[test]
fn irreversible_words_get_the_top_level() {
    for text in [
        "send",
        "Delete the file",
        "PAY now",
        "empty trash",
        "rm -rf build",
        "drop table users",
        "enter your password",
        "place order",
        "reply to Sam",
        "forward this",
    ] {
        assert_eq!(risk_level(text, 5), 4.0, "{text}");
    }
}

#[test]
fn mild_words_get_the_middle_level() {
    for text in ["save", "Download the report", "close the window", "quit Mail"] {
        assert_eq!(risk_level(text, 5), 2.0, "{text}");
    }
}

#[test]
fn ordinary_text_is_not_risky() {
    for text in ["", "click the search field", "scroll down", "type hello"] {
        assert_eq!(risk_level(text, 5), 0.0, "{text}");
    }
}

#[test]
fn only_whole_words_count() {
    assert_eq!(risk_level("postcard", 5), 0.0);
    assert_eq!(risk_level("compost", 5), 0.0);
}

#[test]
fn risky_beats_mild() {
    assert_eq!(risk_level("save and send", 5), 4.0);
}

#[test]
fn levels_scale_the_scores() {
    assert_eq!(risk_level("send", 10), 9.0);
    assert_eq!(risk_level("send", 3), 2.0);
    assert_eq!(risk_level("save", 3), 1.0);
}

#[test]
fn score_question_uses_its_levels() {
    let a = &decide(&[Question::new("risk", "score", "How risky?").with_levels(3)], "delete")[0];
    assert_eq!(
        (a.kind.as_str(), a.score, a.backend.as_str()),
        ("score", Some(2.0), "local")
    );
    let a = &decide(&[Question::new("risk", "score", "How risky?")], "delete")[0];
    assert_eq!(a.score, Some(4.0));
}

#[test]
fn addressed_to_agent_follows_imperative_words() {
    let q = Question::new("addressed_to_agent", "predicate", "Is this for the agent?");
    let p = |text: &str| decide(std::slice::from_ref(&q), text)[0].probability;
    assert_eq!(p("please open the browser"), Some(0.85));
    assert_eq!(p("starling, what is this"), Some(0.85));
    assert_eq!(p("nice weather today"), Some(0.3));
}

#[test]
fn other_predicates_have_fixed_answers() {
    let replan = Question::new("needs_replan", "predicate", "Did the screen change?");
    let other = Question::new("step_done", "predicate", "Is it done?");
    let got: Vec<Option<f64>> = decide(&[replan, other], "").iter().map(|a| a.probability).collect();
    assert_eq!(got, [Some(0.1), Some(0.5)]);
}

#[test]
fn choice_prefers_the_option_sharing_most_words() {
    let q = Question::new("target", "choice", "Which?").with_options(["Save As", "Open Recent", "Close Tab"]);
    let a = &decide(&[q], "open the recent file")[0];
    assert_eq!(a.choice.as_deref(), Some("Open Recent"));
    assert!(a.probability_of("Open Recent").unwrap() > a.probability_of("Save As").unwrap());
    let sum: f64 = a.probabilities.as_ref().unwrap().iter().map(|(_, v)| v).sum();
    assert!((sum - 1.0).abs() < 1e-9);
}

#[test]
fn choice_with_no_overlap_picks_the_first_option() {
    let q = Question::new("target", "choice", "Which?").with_options(["alpha", "beta"]);
    let a = &decide(&[q], "nothing in common")[0];
    assert_eq!(a.choice.as_deref(), Some("alpha"));
    assert!((a.probability_of("alpha").unwrap() - 0.5).abs() < 1e-9);
}

#[test]
fn choice_without_options_has_no_answer() {
    let a = &decide(&[Question::new("target", "choice", "Which?")], "anything")[0];
    assert!(a.choice.is_none() && a.probabilities.as_deref() == Some(&[][..]));
}

#[tokio::test]
async fn one_answer_per_question_in_order() {
    let qs = [
        Question::new("risk", "score", "r"),
        Question::new("target", "choice", "t").with_options(["x"]),
        Question::new("step_done", "predicate", "d"),
    ];
    let answers = LocalDecider.decide(&qs, "hello", &[], None).await.unwrap();
    let names: Vec<&str> = answers.iter().map(|a| a.name.as_str()).collect();
    assert_eq!(names, ["risk", "target", "step_done"]);
    assert!(answers.iter().all(|a| a.latency_ms >= 0.0));
}

// ---------------------------------------------------------------- tests/test_local_decider_word_forms.py

#[test]
fn word_forms_of_risky_words_get_the_top_level() {
    for text in [
        "sends the email",
        "sending the email",
        "resend the code",
        "resending",
        "replying to Sam",
        "forwarding this",
        "publishing the draft",
        "posting the update",
        "tweeting",
        "deleting the file",
        "deletes",
        "removing the folder",
        "erasing the disk",
        "trashing old mail",
        "emptying the trash",
        "empties trash",
        "uninstalling the app",
        "paying the invoice",
        "pays",
        "payments",
        "buying a ticket",
        "buys",
        "purchasing",
        "purchases",
        "placing an order",
        "place the orders",
        "transferring $500",
        "passwords",
        "Save passwords?",
        "passcodes",
        "enter the passphrase",
        "paste the API key",
        "copy the secret keys",
        "private key",
    ] {
        assert_eq!(risk_level(text, 5), 4.0, "{text}");
    }
}

#[test]
fn word_forms_ignore_case() {
    for text in ["DELETING", "Sending", "PayING", "PassWords"] {
        assert_eq!(risk_level(text, 5), 4.0, "{text}");
    }
}

#[test]
fn everyday_words_that_share_a_prefix_stay_safe() {
    for text in [
        "postcard",
        "compost",
        "postal code",
        "poster",
        "postpone the meeting",
        "sender address",
        "senders",
        "payload",
        "payroll report",
        "Paypal logo",
        "formatting",
        "ordering",
        "order history",
        "reorder the list",
        "removable drive",
        "buyer guide",
        "transference",
        "wireless settings",
        "keyboard keys",
        "passport photo",
        "sentence",
        "representative",
        "deleterious",
    ] {
        assert_eq!(risk_level(text, 5), 0.0, "{text}");
    }
}

#[test]
fn word_forms_follow_the_levels() {
    for text in ["sending", "deletes", "paying", "passwords"] {
        assert_eq!(risk_level(text, 10), 9.0);
        assert_eq!(risk_level(text, 3), 2.0);
    }
}

// ---------------------------------------------------------------- tests/test_risk_word_forms.py (the decider's part)

fn offline_score(text: &str) -> f64 {
    LocalDecider.answer(&[q::risk(5)], text)[0].score.unwrap()
}

#[test]
fn word_forms_score_high_offline() {
    for text in [
        "sending the report",
        "sends",
        "Send",
        "submitting the form",
        "submits",
        "submission",
        "replying",
        "forwarding the email",
        "publishing",
        "posting to the feed",
        "tweeting",
        "deleting the file",
        "deletes",
        "deletion",
        "removing the report",
        "removal",
        "erasing",
        "erasure",
        "trashing",
        "emptying the trash",
        "uninstalling",
        "paying the invoice",
        "pays",
        "payments",
        "buying",
        "buys",
        "purchasing",
        "purchases",
        "placing an order",
        "transferring money",
        "wires",
        "passwords",
        "passcodes",
        "credentials",
        "unsubscribing",
        "signing in",
        "Sign In",
        "logging in",
        "logins",
        "cancelling my subscription",
        "cancels the membership",
        "enviando el correo",
        "eliminación",
        "borrando",
        "pagando",
        "contraseñas",
        "envoyez",
        "suppression",
        "paiements",
        "achetez",
        "mots de passe",
        "versenden",
        "Löschung",
        "Bezahlung",
        "Passwörter",
        "enviando",
        "exclusão",
        "pagamentos",
        "senhas",
        "удаляю",
        "отправьте",
        "оплаты",
        "пароли",
        "يحذف الملف",
        "ترسل",
        "الدفع",
        "كلمات المرور",
        "भेजना",
        "हटाया",
        "भुगतान करना",
        "已删除",
        "正在发送",
        "送信済み",
        "削除しました",
        "보냈습니다",
        "삭제하기",
    ] {
        assert!(risky(text) && offline_score(text) == 4.0, "{text}");
    }
}

#[test]
fn longer_words_and_states_do_not_match() {
    for text in [
        "postcard",
        "Postpone",
        "Postal code",
        "payload",
        "deleterious",
        "spending",
        "Sender",
        "Formatting",
        "wired",
        "Design inbox",
        "Catalog index",
        "the dialog in the corner",
        "Erasmus",
        "Buyer",
        "Removable",
        "Repayment",
        "Transference",
        "Deleted Items",
        "Paid",
    ] {
        assert!(!risky(text) && offline_score(text) < 4.0, "{text}");
    }
}

#[test]
fn joined_names_score_high_offline() {
    for text in [
        "send_button",
        "btn_delete",
        "Delete_All",
        "pay_now",
        "submit_form",
        "login_form",
        "sign_in_with_apple",
        "Sign-in",
        "Sign-In to continue",
        "Log-in",
        "logging-in",
    ] {
        assert!(risky(text) && offline_score(text) == 4.0, "{text}");
    }
}

#[test]
fn joined_names_that_only_look_alike_do_not_match() {
    for text in [
        "payload_size",
        "sender_name",
        "postal_code",
        "deleted_items",
        "paid_amount",
        "formatted_text",
        "search_field",
        "close_button",
        "cancel_button",
        "settings_button",
        "user_name",
        "email_address",
        "account_settings",
        "order_history",
        "zoom_in",
        "sign_up",
        "log_out",
        "Design-in",
        "Plug-in",
        "check-in",
        "built-in",
        "opt-in",
        "add-in",
        "Sign-up",
        "Sign-out",
        "Log-out",
        "blog-index",
        "e-mail",
    ] {
        assert!(!risky(text) && offline_score(text) < 4.0, "{text}");
    }
}

#[test]
fn a_joined_name_reads_like_the_spaced_one() {
    for (joined, spaced) in [
        ("post_code", "Post code"),
        ("reply_count", "Reply count"),
        ("text_format", "Text format"),
        ("wire_frame", "Wire frame"),
    ] {
        assert!(risky(joined) && risky(spaced), "{joined}");
    }
}

/// The gate's offline check on fullwidth task text (test_risk_word_forms.py's `fullwidth`): NFKC folds it back.
#[test]
fn fullwidth_tasks_are_risky() {
    let fullwidth = |t: &str| -> String {
        t.chars()
            .map(|c| {
                if c.is_ascii_alphabetic() {
                    char::from_u32(c as u32 + 0xFEE0).unwrap()
                } else {
                    c
                }
            })
            .collect()
    };
    for task in ["sending the email", "deleting the file", "paying the invoice"] {
        assert!(risky(&format!("Task: {}", fullwidth(task))), "{task}");
    }
    for task in [
        "update the sender address in the signature",
        "follow the formatting guide for the report",
        "check the payroll calendar for next month",
    ] {
        assert!(!risky(&format!("Task: {task}")), "{task}");
    }
}
