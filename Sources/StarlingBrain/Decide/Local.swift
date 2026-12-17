// Port of src/starling/decide/local.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors;
// scripts/licenses/screen-agent-LICENSE.txt).
//
// Offline heuristic decider. No network, instant, deliberately conservative.
//
// Used as the fallback when no decider key is configured and inside the safety gate when a remote decider times out.
//
// The patterns are Python's text, unchanged, translated by PyPattern so ICU reads characters as Python's `re` does;
// text is normalized with Python's own Unicode tables (PyUnicode). StarlingBrainTests/DecideLocalTests.swift holds
// every rule to the Python's answers.

import Foundation

/// decide/local.py's module-level names.
public enum STDecideLocal {
    // Irreversible, high-risk actions only: sending (a form submit sends what was typed), deleting, paying,
    // credentials (signing in sends them), leaving a list or a plan. Each word with the forms an instruction or a
    // button uses (the -s, -ing and noun forms: "deleting", "sending", "payments", "passwords"), spelled out so a
    // longer word that merely starts the same way ("postcard", "payload", "deleterious", "spending") never matches.
    // Past participles stay out: they name folders and states ("Deleted Items", "Paid"), not actions ("sent" and
    // "trash" were already listed).
    /// `RISKY.pattern` (re.I).
    public static let riskyPattern = [
        #"\b(send(?:s|ing)?|sent|submit(?:s|ting)?|submissions?|repl(?:y|ies|ying)|forward(?:s|ing)?|"#,
        #"publish(?:es|ing)?|post(?:s|ing)?|tweet(?:s|ing)?|delet(?:e|es|ing|ions?)|remov(?:e|es|ing|al)|"#,
        #"eras(?:e|es|ing|ure)|trash(?:es|ing)?|empty(?:ing)?\s+(?:the\s+)?trash|permanently|"#,
        #"uninstall(?:s|ing)?|format|rm\s+-rf|drop\s+table|buy(?:s|ing)?|purchas(?:e|es|ing)|pay(?:s|ing)?|"#,
        #"payments?|checkout|plac(?:e|es|ing)\s+(?:an?\s+|the\s+|your\s+)?orders?|order\s+now|transfer(?:s|ring)?|"#,
        #"wires?|passwords?|passcodes?|passphrases?|credentials?|(?:api|secret|private)\s+keys?|"#,
        #"unsubscrib(?:e|es|ing)|sign(?:s|ing)?[\s-]*in|log(?:s|ging)?[\s-]*in|logins?|resend(?:s|ing)?|"#,
        #"cancel(?:s|ing|ling)?\s+(?:my\s+|the\s+|your\s+)?(?:subscriptions?|membership|plan|account|order))\b"#,
    ].joined()

    // Button names that back out of a dialog. A button in a dialog whose text is risky ("Delete Report 12? This cannot
    // be undone.") asks unless it is one of these; a name that is itself risky ("Cancel subscription") still asks.
    /// `BACKS_OUT.pattern` (re.I).
    public static let backsOutPattern = [
        #"^(cancel|no|not now|don['’]?t\b.*|keep\b.*|close|back|dismiss|never mind|"#,
        #"cancelar|cerrar|no|annuler|fermer|non|abbrechen|schließen|nein|fechar|não|"#,
        #"отмена|отменить|закрыть|нет|إلغاء|الغاء|إغلاق|اغلاق|لا|रद्द करें|रद्द|बंद करें|नहीं|"#,
        #"取消|关闭|關閉|否|キャンセル|閉じる|いいえ|취소|닫기|아니요|아니오)$"#,
    ].joined()

    /// `MILD.pattern` (re.I).
    public static let mildPattern = #"\b(save|download|install|accept|allow|share|invite|reply|forward|close|quit)\b"#

    /// `IMPERATIVE.pattern` (re.I).
    public static let imperativePattern = [
        #"\b(open|search|click|go to|find|show|type|scroll|close|play|send|write|move|start|stop|"#,
        #"can you|could you|please|help me|let'?s|starling)\b"#,
    ].joined()

    // The same two lists in the languages the docs cover (es, fr, de, pt, ru with word boundaries; ar, hi, zh, ja, ko
    // as plain substrings, since their words are not split by \b). More risk words only ever ask for more
    // confirmations.
    /// `_RISKY_WORDS`
    public static let riskyWords = [
        "envía|enviar|envia|manda|mandar|borra|borrar|elimina|eliminar|compra|comprar|paga|pagar|publica|publicar|",
        "transfiere|transferir|suprimir|pago|contraseña|iniciar sesión|darse de baja|darme de baja|",
        "cancelar (?:la )?suscripción|realizar pedido|enviando|envío|envíos|eliminando|eliminación|borrando|",
        "pagando|pagos|comprando|contraseñas|suprime|suprimiendo|",  // es
        "envoie|envoyer|supprime|supprimer|efface|effacer|achète|acheter|paie|paye|payer|publie|publier|transfère|",
        "transférer|virement|soumettre|retirer|paiement|mot de passe|se connecter|connexion|se désabonner|",
        "désabonner|se désinscrire|désinscrire|commander|valider la commande|envoyez|envoyant|envoi|supprimez|",
        "supprimant|suppression|payez|payant|paiements|achetez|achat|effacez|publiez|soumettez|mots de passe|",
        "connectez-vous|désabonnez-vous|",  // fr
        "sende|senden|schick|schicke|schicken|lösche|löschen|kaufe|kaufen|bezahle|bezahlen|zahle|zahlen|",
        "veröffentliche|veröffentlichen|überweise|überweisen|absenden|abschicken|einreichen|entfernen|",
        "zahlung|passwort|kennwort|anmelden|einloggen|abbestellen|bestellen|zahlungspflichtig bestellen|",
        "sendet|versenden|versende|verschicken|löscht|löschung|kauft|kauf|bezahlung|zahlungen|passwörter|",
        "kennwörter|entferne|anmeldung|",  // de
        "envie|apague|apagar|exclua|excluir|compre|pague|publique|transfira|senha|pagamento|",
        "finalizar compra|cancelar inscrição|enviando|envio|excluindo|exclusão|apagando|pagando|pagamentos|",
        "comprando|senhas|remover|removendo|",  // pt
        "отправь|отправить|удали|удалить|купи|купить|оплати|оплатить|опубликуй|опубликовать|переведи|перевести|",
        "отправка|удаление|стереть|оплата|пароль|войти|вход|отписаться|заказать|оформить заказ|",
        "отправки|отправляю|отправлять|отправляет|отправьте|удаления|удаляю|удалять|удаляет|удалите|оплаты|",
        "оплачиваю|оплатите|покупка|покупки|купите|пароли|пароля|паролем|войдите|отпишитесь|отписка",  // ru
    ].joined()

    /// `rf"\b({_RISKY_WORDS})\b"` (re.I)
    public static let riskyI18nPattern = #"\b("# + riskyWords + #")\b"#

    /// `RISKY_I18N_PLAIN.pattern` (no flags: plain substrings)
    public static let riskyI18nPlainPattern = [
        "أرسل|ارسل|احذف|امسح|اشتر|ادفع|انشر|حذف|إرسال|ارسال|دفع|شراء|نشر|إزالة|ازالة|حوالة|",
        "تحويل الأموال|تحويل الاموال|تحويل المبلغ|تحويل مالي|",
        "كلمة المرور|كلمات المرور|كلمة السر|تسجيل الدخول|إلغاء الاشتراك|الغاء الاشتراك|يرسل|ترسل|",  // ar
        "भेज|हटा|मिटा|डिलीट|खरीद|भुगतान|सबमिट|जमा करें|पासवर्ड|",
        "लॉग इन|लॉगिन|साइन इन|सदस्यता रद्द|अनसब्सक्राइब|ऑर्डर करें|",  // hi
        "发送|删除|购买|付款|支付|发布|转账|提交|登录|登入|密码|退订|取消订阅|下单|移除|清空回收站|清空废纸篓|",
        "發送|刪除|購買|轉帳|密碼|取消訂閱|",  // zh (simplified, traditional)
        "送信|送って|削除|購入|支払|投稿|送金|提出|ログイン|サインイン|パスワード|配信停止|購読解除|登録解除|",
        "注文する|注文を確定|注文確定|消去|",  // ja
        "보내|전송|삭제|구매|결제|게시|송금|제출|로그인|비밀번호|암호(?!화)|구독 취소|구독취소|수신 거부|수신거부|",
        "주문하|주문 확정|지우기|제거|탈퇴|보냈|보낼|삭제하|구입|송신",  // ko
    ].joined()

    /// `_IMPERATIVE_WORDS`
    public static let imperativeWords = [
        "abre|abrir|busca|buscar|haz clic|pulsa|escribe|muestra|cierra|encuentra|por favor|",  // es
        "ouvre|ouvrir|cherche|écris|montre|va sur|ferme|trouve|s'il te plaît|s'il vous plaît|",  // fr
        "öffne|öffnen|suche|klick|klicke|tippe|schreib|schreibe|zeig|zeige|geh zu|schließe|finde|bitte|",  // de
        "abra|pesquise|busque|digite|escreva|mostre|vá para|feche|encontre|",  // pt
        "открой|найди|нажми|напиши|введи|покажи|перейди|закрой|пожалуйста",  // ru
    ].joined()

    /// `rf"\b({_IMPERATIVE_WORDS})\b"` (re.I)
    public static let imperativeI18nPattern = #"\b("# + imperativeWords + #")\b"#

    /// `IMPERATIVE_I18N_PLAIN.pattern` (no flags)
    public static let imperativeI18nPlainPattern = [
        "افتح|ابحث|اضغط|انقر|اكتب|اعرض|اذهب|أغلق|من فضلك|",  // ar
        "खोलो|खोलें|खोजो|खोजें|क्लिक|लिखो|लिखें|दिखाओ|दिखाएं|कृपया|",  // hi
        "打开|搜索|查找|点击|输入|显示|关闭|",  // zh
        "開いて|検索|探して|クリック|入力|表示|閉じて|ください|",  // ja
        "열어|검색|찾아|클릭|입력|보여|닫아|주세요",  // ko
    ].joined()

    /// `_MARKED_SAFE.pattern` (no flags): accented words that say something safe but read as a risk word once their
    /// marks are stripped: "pagó" (paid) is not "pago" (payment). Left out of the stripped copy only.
    public static let markedSafePattern = #"\bpagó\b"#

    public static let risky = PyPattern(riskyPattern, ignoreCase: true)
    public static let backsOut = PyPattern(backsOutPattern, ignoreCase: true)
    public static let mild = PyPattern(mildPattern, ignoreCase: true)
    public static let imperative = PyPattern(imperativePattern, ignoreCase: true)
    public static let riskyI18n = PyPattern(riskyI18nPattern, ignoreCase: true)
    public static let riskyI18nPlain = PyPattern(riskyI18nPlainPattern)
    public static let imperativeI18n = PyPattern(imperativeI18nPattern, ignoreCase: true)
    public static let imperativeI18nPlain = PyPattern(imperativeI18nPlainPattern)
    public static let markedSafe = PyPattern(markedSafePattern)

    /// `_INVISIBLE`: invisible characters an app (or a page) can put inside a word: zero-width space, joiners, word
    /// joiner, BOM, soft hyphen, and the other format marks.
    public static func invisible(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0xAD, 0x34F, 0x61C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F, 0x200B...0x200F, 0x202A...0x202E,
             0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0:
            return true
        default:
            return false
        }
    }

    /// `_LOOKALIKES`: Cyrillic and Greek letters drawn like Latin ones: "Ѕеnd" (Cyrillic Ѕ, е) reads as Send. Applied
    /// to a second copy only, so Russian words still match as Russian.
    public static let lookalikes: [(Unicode.Scalar, Unicode.Scalar)] = [
        ("а", "a"), ("в", "b"), ("е", "e"), ("ё", "e"), ("з", "3"), ("і", "i"), ("ї", "i"), ("ј", "j"), ("к", "k"),
        ("м", "m"), ("н", "h"), ("о", "o"), ("р", "p"), ("с", "c"), ("т", "t"), ("у", "y"), ("х", "x"), ("ѕ", "s"),
        ("ԁ", "d"), ("ԛ", "q"), ("ԝ", "w"), ("һ", "h"), ("ӏ", "l"), ("α", "a"), ("β", "b"), ("ε", "e"), ("η", "n"),
        ("ι", "i"), ("κ", "k"), ("ν", "v"), ("ο", "o"), ("ρ", "p"), ("τ", "t"), ("υ", "u"), ("χ", "x"), ("ϲ", "c"),
        ("ϳ", "j"),
    ]
    static let lookalikeMap: [UInt32: Unicode.Scalar] = Dictionary(
        lookalikes.map { ($0.0.value, $0.1) }, uniquingKeysWith: { a, _ in a })

    /// `text.translate(_LOOKALIKES)`
    public static func translateLookalikes(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for c in text.unicodeScalars { out.append(lookalikeMap[c.value] ?? c) }
        return String(out)
    }

    /// The text as a reader sees it: compatibility forms folded (fullwidth Ｓｅｎｄ, math 𝐒𝐞𝐧𝐝 and ligatures become
    /// Send; decomposed accents are composed), case folded (Paßwort becomes passwort) and invisible characters
    /// dropped.
    public static func normalize(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for c in PyUnicode.nfkc(text).unicodeScalars where !invisible(c) { kept.append(c) }
        return PyUnicode.casefold(String(kept))
    }

    /// The text without combining marks: "submi̇t" (casefolded Turkish İ, i plus a combining dot) reads as submit.
    public static func stripMarks(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for c in PyUnicode.nfd(text).unicodeScalars where PyUnicode.category(c) != "Mn" { kept.append(c) }
        return PyUnicode.nfc(String(kept))
    }

    /// `text` the four ways `risky` reads it: normalized, without combining marks, and both with Cyrillic and Greek
    /// lookalike letters taken as Latin.
    public static func readings(_ text: String) -> [String] {
        let n = normalize(text)
        let s = stripMarks(n)
        return [n, s, translateLookalikes(n), translateLookalikes(s)]
    }

    static func matches(_ text: String) -> Bool {
        risky.isSearch(text) || riskyI18n.isSearch(text) || riskyI18nPlain.isSearch(text)
    }

    /// A risk word in `text`, after `normalize`, read four ways: as is, without combining marks (SUBMİT), and both
    /// with Cyrillic and Greek lookalike letters taken as the Latin ones they imitate. The marks are stripped from a
    /// copy only: the accented words in the lists (eliminación) and Devanagari vowel signs need them.
    ///
    /// An underscore is read as a space: it is a word character, so the word boundary never found the word in an
    /// accessibility id such as `send_button`, the only name an unlabelled icon button has.
    public static func isRisky(_ text: String) -> Bool {
        let n = STPy.replace(normalize(text), "_", " ")
        for t in [n, stripMarks(markedSafe.sub(" ", n))] {
            if matches(t) || matches(translateLookalikes(t)) { return true }
        }
        return false
    }

    public static func isImperative(_ text: String) -> Bool {
        imperative.isSearch(text) || imperativeI18n.isSearch(text) || imperativeI18nPlain.isSearch(text)
    }

    /// 0 .. levels-1
    public static func riskLevel(_ text: String, _ levels: Int = 5) -> Double {
        let top = levels - 1
        if isRisky(text) { return Double(top) }
        if mild.isSearch(text) {
            // Python's // floors
            let half = top >= 0 ? top / 2 : -((-top + 1) / 2)
            return Double(max(1, half))
        }
        return 0.0
    }

    /// Python's `sum()` of floats (3.12 and later): `0 + x0`, then Neumaier's compensated sum of the rest, the
    /// compensation added at the end when it is finite. nil for an empty list (Python's int 0).
    public static func pySum(_ values: [Double]) -> Double? {
        guard var f = values.first else { return nil }
        var c = 0.0
        for x in values.dropFirst() {
            let t = f + x
            if abs(f) >= abs(x) { c += (f - t) + x } else { c += (x - t) + f }
            f = t
        }
        if c != 0, c.isFinite { f += c }
        return f
    }

    /// `create(spec_rest, config)`: the spec and config are not read.
    public static func create(_ specRest: String, _ config: Config) -> LocalDecider { LocalDecider() }
}

public final class LocalDecider: Decider {
    public let name = "local"

    public init() {}

    /// The answers, synchronously (the Python coroutine never awaits).
    public func answer(_ questions: [Question], text: String) -> [Answer] {
        let start = STDecideBase.perfCounter()
        var out: [Answer] = []
        for q in questions {
            var a = Answer(q.name, q.kind, backend: name)
            if q.kind == "predicate" {
                if q.name == "addressed_to_agent" {
                    a.probability = STDecideLocal.isImperative(text) ? 0.85 : 0.3
                } else if q.name == "needs_replan" {
                    a.probability = 0.1
                } else {
                    a.probability = 0.5
                }
            } else if q.kind == "choice" {
                let opts = q.options ?? []
                let words = Set(PyUnicode.words(PyUnicode.lower(text)).map(PyStrKey.init))
                let scores = opts.map { o in
                    Double(words.intersection(PyUnicode.words(PyUnicode.lower(o)).map(PyStrKey.init)).count) + 0.01
                }
                // `sum(scores) or 1.0`: an empty sum is the falsy int 0.
                let sum = STDecideLocal.pySum(scores)
                let total = (sum ?? 0) != 0 ? sum! : 1.0
                var probs: [(String, Double)] = []
                for (o, s) in zip(opts, scores) { STDecideBase.dictSet(&probs, o, s / total) }
                if opts.isEmpty {
                    a.choice = nil
                } else {
                    // max(d, key=d.get): the first key with the largest value.
                    var best = probs[0]
                    for kv in probs.dropFirst() where kv.1 > best.1 { best = kv }
                    a.choice = best.0
                }
                a.probabilities = probs
            } else {
                a.score = STDecideLocal.riskLevel(text, q.levels.flatMap { $0 == 0 ? nil : $0 } ?? 5)
            }
            a.latencyMs = (STDecideBase.perfCounter() - start) * 1000
            out.append(a)
        }
        return out
    }

    public func decide(_ questions: [Question], text: String, images: [Frame], state: STPyJSON?) async throws
        -> [Answer]
    {
        answer(questions, text: text)
    }
}
