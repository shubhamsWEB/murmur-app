//! Port of src/starling/decide/local.py (Starling @ e369e3e, MIT; shell/starling/LICENSE).
//!
//! Offline heuristic decider. No network, instant, deliberately conservative.
//!
//! Used as the fallback when no decider key is configured and inside the safety gate when a remote decider times out.
//!
//! The patterns are Python's text, unchanged, compiled with `starling_pycompat` so they read characters as Python's
//! `re` does (`\w`, `\s`, `\b`, IGNORECASE's İ and ı, `$`); text is normalized with Python's own Unicode tables
//! (`pyunicode`). `tests/decide_local.rs` holds every rule to the Python's answers.

use std::collections::HashSet;
use std::sync::LazyLock;
use std::time::Instant;

use fancy_regex::Regex;
use starling_pycompat::pattern::{Flags, translate};
use starling_pycompat::re::PyRe;
use starling_pycompat::text::lower;
use serde_json::Value;

use super::base::{Answer, DecideFuture, Decider, Frame, Question, dict_set};
use super::pyunicode::{casefold, category, nfc, nfd, nfkc};

const IGNORECASE: Flags = Flags {
    ignore_case: true,
    multiline: false,
    verbose: false,
    dotall: false,
};

macro_rules! risky_pattern {
    () => {
        concat!(
            r"\b(send(?:s|ing)?|sent|submit(?:s|ting)?|submissions?|repl(?:y|ies|ying)|forward(?:s|ing)?|",
            r"publish(?:es|ing)?|post(?:s|ing)?|tweet(?:s|ing)?|delet(?:e|es|ing|ions?)|remov(?:e|es|ing|al)|",
            r"eras(?:e|es|ing|ure)|trash(?:es|ing)?|empty(?:ing)?\s+(?:the\s+)?trash|permanently|",
            r"uninstall(?:s|ing)?|format|rm\s+-rf|drop\s+table|buy(?:s|ing)?|purchas(?:e|es|ing)|pay(?:s|ing)?|",
            r"payments?|checkout|plac(?:e|es|ing)\s+(?:an?\s+|the\s+|your\s+)?orders?|order\s+now|transfer(?:s|ring)?|",
            r"wires?|passwords?|passcodes?|passphrases?|credentials?|(?:api|secret|private)\s+keys?|",
            r"unsubscrib(?:e|es|ing)|sign(?:s|ing)?[\s-]*in|log(?:s|ging)?[\s-]*in|logins?|resend(?:s|ing)?|",
            r"cancel(?:s|ing|ling)?\s+(?:my\s+|the\s+|your\s+)?(?:subscriptions?|membership|plan|account|order))\b",
        )
    };
}

/// Irreversible, high-risk actions only: sending (a form submit sends what was typed), deleting, paying, credentials
/// (signing in sends them), leaving a list or a plan. Each word with the forms an instruction or a button uses (the
/// -s, -ing and noun forms: "deleting", "sending", "payments", "passwords"), spelled out so a longer word that merely
/// starts the same way ("postcard", "payload", "deleterious", "spending") never matches. Past participles stay out:
/// they name folders and states ("Deleted Items", "Paid"), not actions ("sent" and "trash" were already listed).
/// (`RISKY.pattern`; compiled with re.I.)
pub const RISKY_PATTERN: &str = risky_pattern!();

/// Button names that back out of a dialog. A button in a dialog whose text is risky ("Delete Report 12? This cannot
/// be undone.") asks unless it is one of these; a name that is itself risky ("Cancel subscription") still asks.
/// (re.I.)
pub const BACKS_OUT_PATTERN: &str = concat!(
    r"^(cancel|no|not now|don['’]?t\b.*|keep\b.*|close|back|dismiss|never mind|",
    r"cancelar|cerrar|no|annuler|fermer|non|abbrechen|schließen|nein|fechar|não|",
    r"отмена|отменить|закрыть|нет|إلغاء|الغاء|إغلاق|اغلاق|لا|रद्द करें|रद्द|बंद करें|नहीं|",
    r"取消|关闭|關閉|否|キャンセル|閉じる|いいえ|취소|닫기|아니요|아니오)$",
);

/// (re.I.)
pub const MILD_PATTERN: &str = r"\b(save|download|install|accept|allow|share|invite|reply|forward|close|quit)\b";

/// (re.I.)
pub const IMPERATIVE_PATTERN: &str = concat!(
    r"\b(open|search|click|go to|find|show|type|scroll|close|play|send|write|move|start|stop|",
    r"can you|could you|please|help me|let'?s|starling)\b",
);

// The same two lists in the languages the docs cover (es, fr, de, pt, ru with word boundaries; ar, hi, zh, ja, ko as
// plain substrings, since their words are not split by \b). More risk words only ever ask for more confirmations.
macro_rules! risky_words {
    () => {
        concat!(
            "envía|enviar|envia|manda|mandar|borra|borrar|elimina|eliminar|compra|comprar|paga|pagar|publica|publicar|",
            "transfiere|transferir|suprimir|pago|contraseña|iniciar sesión|darse de baja|darme de baja|",
            "cancelar (?:la )?suscripción|realizar pedido|enviando|envío|envíos|eliminando|eliminación|borrando|",
            "pagando|pagos|comprando|contraseñas|suprime|suprimiendo|", // es
            "envoie|envoyer|supprime|supprimer|efface|effacer|achète|acheter|paie|paye|payer|publie|publier|transfère|",
            "transférer|virement|soumettre|retirer|paiement|mot de passe|se connecter|connexion|se désabonner|",
            "désabonner|se désinscrire|désinscrire|commander|valider la commande|envoyez|envoyant|envoi|supprimez|",
            "supprimant|suppression|payez|payant|paiements|achetez|achat|effacez|publiez|soumettez|mots de passe|",
            "connectez-vous|désabonnez-vous|", // fr
            "sende|senden|schick|schicke|schicken|lösche|löschen|kaufe|kaufen|bezahle|bezahlen|zahle|zahlen|",
            "veröffentliche|veröffentlichen|überweise|überweisen|absenden|abschicken|einreichen|entfernen|",
            "zahlung|passwort|kennwort|anmelden|einloggen|abbestellen|bestellen|zahlungspflichtig bestellen|",
            "sendet|versenden|versende|verschicken|löscht|löschung|kauft|kauf|bezahlung|zahlungen|passwörter|",
            "kennwörter|entferne|anmeldung|", // de
            "envie|apague|apagar|exclua|excluir|compre|pague|publique|transfira|senha|pagamento|",
            "finalizar compra|cancelar inscrição|enviando|envio|excluindo|exclusão|apagando|pagando|pagamentos|",
            "comprando|senhas|remover|removendo|", // pt
            "отправь|отправить|удали|удалить|купи|купить|оплати|оплатить|опубликуй|опубликовать|переведи|перевести|",
            "отправка|удаление|стереть|оплата|пароль|войти|вход|отписаться|заказать|оформить заказ|",
            "отправки|отправляю|отправлять|отправляет|отправьте|удаления|удаляю|удалять|удаляет|удалите|оплаты|",
            "оплачиваю|оплатите|покупка|покупки|купите|пароли|пароля|паролем|войдите|отпишитесь|отписка", // ru
        )
    };
}

/// `_RISKY_WORDS`.
pub const RISKY_WORDS: &str = risky_words!();

/// `rf"\b({_RISKY_WORDS})\b"` (re.I).
pub const RISKY_I18N_PATTERN: &str = concat!(r"\b(", risky_words!(), r")\b");

/// No flags: plain substrings.
pub const RISKY_I18N_PLAIN_PATTERN: &str = concat!(
    "أرسل|ارسل|احذف|امسح|اشتر|ادفع|انشر|حذف|إرسال|ارسال|دفع|شراء|نشر|إزالة|ازالة|حوالة|",
    "تحويل الأموال|تحويل الاموال|تحويل المبلغ|تحويل مالي|",
    "كلمة المرور|كلمات المرور|كلمة السر|تسجيل الدخول|إلغاء الاشتراك|الغاء الاشتراك|يرسل|ترسل|", // ar
    "भेज|हटा|मिटा|डिलीट|खरीद|भुगतान|सबमिट|जमा करें|पासवर्ड|",
    "लॉग इन|लॉगिन|साइन इन|सदस्यता रद्द|अनसब्सक्राइब|ऑर्डर करें|", // hi
    "发送|删除|购买|付款|支付|发布|转账|提交|登录|登入|密码|退订|取消订阅|下单|移除|清空回收站|清空废纸篓|",
    "發送|刪除|購買|轉帳|密碼|取消訂閱|", // zh (simplified, traditional)
    "送信|送って|削除|購入|支払|投稿|送金|提出|ログイン|サインイン|パスワード|配信停止|購読解除|登録解除|",
    "注文する|注文を確定|注文確定|消去|", // ja
    "보내|전송|삭제|구매|결제|게시|송금|제출|로그인|비밀번호|암호(?!화)|구독 취소|구독취소|수신 거부|수신거부|",
    "주문하|주문 확정|지우기|제거|탈퇴|보냈|보낼|삭제하|구입|송신", // ko
);

macro_rules! imperative_words {
    () => {
        concat!(
            "abre|abrir|busca|buscar|haz clic|pulsa|escribe|muestra|cierra|encuentra|por favor|", // es
            "ouvre|ouvrir|cherche|écris|montre|va sur|ferme|trouve|s'il te plaît|s'il vous plaît|", // fr
            "öffne|öffnen|suche|klick|klicke|tippe|schreib|schreibe|zeig|zeige|geh zu|schließe|finde|bitte|", // de
            "abra|pesquise|busque|digite|escreva|mostre|vá para|feche|encontre|", // pt
            "открой|найди|нажми|напиши|введи|покажи|перейди|закрой|пожалуйста", // ru
        )
    };
}

/// `_IMPERATIVE_WORDS`.
pub const IMPERATIVE_WORDS: &str = imperative_words!();

/// `rf"\b({_IMPERATIVE_WORDS})\b"` (re.I).
pub const IMPERATIVE_I18N_PATTERN: &str = concat!(r"\b(", imperative_words!(), r")\b");

/// No flags: plain substrings.
pub const IMPERATIVE_I18N_PLAIN_PATTERN: &str = concat!(
    "افتح|ابحث|اضغط|انقر|اكتب|اعرض|اذهب|أغلق|من فضلك|",       // ar
    "खोलो|खोलें|खोजो|खोजें|क्लिक|लिखो|लिखें|दिखाओ|दिखाएं|कृपया|",      // hi
    "打开|搜索|查找|点击|输入|显示|关闭|",                    // zh
    "開いて|検索|探して|クリック|入力|表示|閉じて|ください|", // ja
    "열어|검색|찾아|클릭|입력|보여|닫아|주세요",              // ko
);

/// `_MARKED_SAFE.pattern` (no flags): accented words that say something safe but read as a risk word once their marks
/// are stripped: "pagó" (paid) is not "pago" (payment). Left out of the stripped copy only.
pub const MARKED_SAFE_PATTERN: &str = r"\bpagó\b";

pub static RISKY: LazyLock<PyRe> = LazyLock::new(|| PyRe::new(RISKY_PATTERN, IGNORECASE));
pub static BACKS_OUT: LazyLock<PyRe> = LazyLock::new(|| PyRe::new(BACKS_OUT_PATTERN, IGNORECASE));
pub static MILD: LazyLock<PyRe> = LazyLock::new(|| PyRe::new(MILD_PATTERN, IGNORECASE));
pub static IMPERATIVE: LazyLock<PyRe> = LazyLock::new(|| PyRe::new(IMPERATIVE_PATTERN, IGNORECASE));
pub static RISKY_I18N: LazyLock<PyRe> = LazyLock::new(|| PyRe::new(RISKY_I18N_PATTERN, IGNORECASE));
pub static RISKY_I18N_PLAIN: LazyLock<PyRe> = LazyLock::new(|| PyRe::plain(RISKY_I18N_PLAIN_PATTERN));
pub static IMPERATIVE_I18N: LazyLock<PyRe> = LazyLock::new(|| PyRe::new(IMPERATIVE_I18N_PATTERN, IGNORECASE));
pub static IMPERATIVE_I18N_PLAIN: LazyLock<PyRe> = LazyLock::new(|| PyRe::plain(IMPERATIVE_I18N_PLAIN_PATTERN));
pub static MARKED_SAFE: LazyLock<PyRe> = LazyLock::new(|| PyRe::plain(MARKED_SAFE_PATTERN));

/// Python's `re.findall(r"\w+", ...)`.
static WORDS: LazyLock<Regex> = LazyLock::new(|| Regex::new(&translate(r"\w+", Flags::default())).unwrap());

/// `_INVISIBLE`: invisible characters an app (or a page) can put inside a word: zero-width space, joiners, word
/// joiner, BOM, soft hyphen, and the other format marks.
pub fn invisible(c: char) -> bool {
    matches!(
        c,
        '\u{ad}'
            | '\u{34f}'
            | '\u{61c}'
            | '\u{115f}'
            | '\u{1160}'
            | '\u{17b4}'
            | '\u{17b5}'
            | '\u{180b}'..='\u{180f}'
            | '\u{200b}'..='\u{200f}'
            | '\u{202a}'..='\u{202e}'
            | '\u{2060}'..='\u{206f}'
            | '\u{3164}'
            | '\u{fe00}'..='\u{fe0f}'
            | '\u{feff}'
            | '\u{ffa0}'
    )
}

/// `_LOOKALIKES`: Cyrillic and Greek letters drawn like Latin ones: "Ѕеnd" (Cyrillic Ѕ, е) reads as Send. Applied to
/// a second copy only, so Russian words still match as Russian.
pub const LOOKALIKES: &[(char, char)] = &[
    ('а', 'a'),
    ('в', 'b'),
    ('е', 'e'),
    ('ё', 'e'),
    ('з', '3'),
    ('і', 'i'),
    ('ї', 'i'),
    ('ј', 'j'),
    ('к', 'k'),
    ('м', 'm'),
    ('н', 'h'),
    ('о', 'o'),
    ('р', 'p'),
    ('с', 'c'),
    ('т', 't'),
    ('у', 'y'),
    ('х', 'x'),
    ('ѕ', 's'),
    ('ԁ', 'd'),
    ('ԛ', 'q'),
    ('ԝ', 'w'),
    ('һ', 'h'),
    ('ӏ', 'l'),
    ('α', 'a'),
    ('β', 'b'),
    ('ε', 'e'),
    ('η', 'n'),
    ('ι', 'i'),
    ('κ', 'k'),
    ('ν', 'v'),
    ('ο', 'o'),
    ('ρ', 'p'),
    ('τ', 't'),
    ('υ', 'u'),
    ('χ', 'x'),
    ('ϲ', 'c'),
    ('ϳ', 'j'),
];

/// `text.translate(_LOOKALIKES)`.
pub fn translate_lookalikes(text: &str) -> String {
    text.chars()
        .map(|c| LOOKALIKES.iter().find(|&&(k, _)| k == c).map_or(c, |&(_, v)| v))
        .collect()
}

/// The text as a reader sees it: compatibility forms folded (fullwidth Ｓｅｎｄ, math 𝐒𝐞𝐧𝐝 and ligatures become
/// Send; decomposed accents are composed), case folded (Paßwort becomes passwort) and invisible characters dropped.
pub fn normalize(text: &str) -> String {
    let n: String = nfkc(text).chars().filter(|&c| !invisible(c)).collect();
    casefold(&n)
}

/// The text without combining marks: "submi̇t" (casefolded Turkish İ, i plus a combining dot) reads as submit.
pub fn strip_marks(text: &str) -> String {
    if text.is_ascii() {
        // No combining marks, and ASCII is in every normal form.
        return text.to_string();
    }
    let decomposed: String = nfd(text).chars().filter(|&c| category(c) != "Mn").collect();
    nfc(&decomposed)
}

/// `text` the four ways `risky` reads it: normalized, without combining marks, and both with Cyrillic and Greek
/// lookalike letters taken as Latin.
pub fn readings(text: &str) -> Vec<String> {
    let n = normalize(text);
    let s = strip_marks(&n);
    let nt = translate_lookalikes(&n);
    let st = translate_lookalikes(&s);
    vec![n, s, nt, st]
}

fn matches(text: &str) -> bool {
    RISKY.is_search(text) || RISKY_I18N.is_search(text) || RISKY_I18N_PLAIN.is_search(text)
}

/// A risk word in `text`, after `normalize`, read four ways: as is, without combining marks (SUBMİT), and both with
/// Cyrillic and Greek lookalike letters taken as the Latin ones they imitate. The marks are stripped from a copy
/// only: the accented words in the lists (eliminación) and Devanagari vowel signs need them.
///
/// An underscore is read as a space: it is a word character, so the word boundary never found the word in an
/// accessibility id such as `send_button`, the only name an unlabelled icon button has.
pub fn risky(text: &str) -> bool {
    let n = normalize(text).replace('_', " ");
    let stripped = strip_marks(&MARKED_SAFE.sub(&n, 0, |_| " ".to_string()));
    for t in [n, stripped] {
        if matches(&t) || matches(&translate_lookalikes(&t)) {
            return true;
        }
    }
    false
}

pub fn imperative(text: &str) -> bool {
    IMPERATIVE.is_search(text) || IMPERATIVE_I18N.is_search(text) || IMPERATIVE_I18N_PLAIN.is_search(text)
}

/// 0 .. levels-1 (`risk_level(text, levels=5)`).
pub fn risk_level(text: &str, levels: i64) -> f64 {
    let top = levels - 1;
    if risky(text) {
        return top as f64;
    }
    if MILD.is_search(text) {
        return 1.max(top.div_euclid(2)) as f64;
    }
    0.0
}

/// `set(re.findall(r"\w+", text.lower()))`.
fn words(text: &str) -> HashSet<String> {
    let lowered = lower(text);
    WORDS
        .find_iter(&lowered)
        .filter_map(Result::ok)
        .map(|m| m.as_str().to_string())
        .collect()
}

/// Python's `sum()` of floats (3.12 and later): `0 + x0` and then Neumaier's compensated sum of the rest, the
/// compensation added at the end when it is finite. `None` for an empty list (Python's int 0).
pub fn py_sum(values: &[f64]) -> Option<f64> {
    let (&first, rest) = values.split_first()?;
    let mut f = first;
    let mut c = 0.0;
    for &x in rest {
        let t = f + x;
        if f.abs() >= x.abs() {
            c += (f - t) + x;
        } else {
            c += (x - t) + f;
        }
        f = t;
    }
    if c != 0.0 && c.is_finite() {
        f += c;
    }
    Some(f)
}

#[derive(Debug, Clone, Copy, Default)]
pub struct LocalDecider;

impl LocalDecider {
    pub const NAME: &'static str = "local";

    pub fn new() -> LocalDecider {
        LocalDecider
    }

    /// The answers, synchronously (the Python's coroutine never awaits).
    pub fn answer(&self, questions: &[Question], text: &str) -> Vec<Answer> {
        let start = Instant::now();
        let mut out = Vec::with_capacity(questions.len());
        for q in questions {
            let mut a = Answer::new(q.name.clone(), q.kind.clone());
            a.backend = Self::NAME.to_string();
            if q.kind == "predicate" {
                a.probability = Some(if q.name == "addressed_to_agent" {
                    if imperative(text) { 0.85 } else { 0.3 }
                } else if q.name == "needs_replan" {
                    0.1
                } else {
                    0.5
                });
            } else if q.kind == "choice" {
                let opts: &[String] = q.options.as_deref().unwrap_or(&[]);
                let words_in_text = words(text);
                let scores: Vec<f64> = opts
                    .iter()
                    .map(|o| words_in_text.intersection(&words(o)).count() as f64 + 0.01)
                    .collect();
                // `sum(scores) or 1.0`: an empty sum is the falsy int 0.
                let total = match py_sum(&scores) {
                    Some(sum) if sum != 0.0 => sum,
                    _ => 1.0,
                };
                let mut probs: Vec<(String, f64)> = vec![];
                for (o, s) in opts.iter().zip(&scores) {
                    dict_set(&mut probs, o.clone(), s / total);
                }
                // max(d, key=d.get): the first key with the largest value.
                a.choice = if opts.is_empty() {
                    None
                } else {
                    let mut best: Option<&(String, f64)> = None;
                    for kv in &probs {
                        if best.is_none_or(|b| kv.1 > b.1) {
                            best = Some(kv);
                        }
                    }
                    best.map(|b| b.0.clone())
                };
                a.probabilities = Some(probs);
            } else {
                a.score = Some(risk_level(text, q.levels.filter(|&l| l != 0).unwrap_or(5)));
            }
            a.latency_ms = start.elapsed().as_secs_f64() * 1000.0;
            out.push(a);
        }
        out
    }
}

impl Decider for LocalDecider {
    fn name(&self) -> &str {
        Self::NAME
    }

    fn decide<'a>(
        &'a self,
        questions: &'a [Question],
        text: &'a str,
        _images: &'a [Frame],
        _state: Option<&'a Value>,
    ) -> DecideFuture<'a> {
        Box::pin(async move { Ok(self.answer(questions, text)) })
    }
}

/// `create(spec_rest, config)`: the spec and config are not read.
pub fn create(_spec_rest: &str, _config: &crate::config::Config) -> LocalDecider {
    LocalDecider
}
