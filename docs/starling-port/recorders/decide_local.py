"""Records what starling/decide/local.py and decide/base.py (Starling @ e369e3e, MIT) do, for their Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/decide_local.json:

- the pattern texts and flags, the lookalike table, the invisible characters (every code point _INVISIBLE matches);
- `texts`: every text the Python tests use (test_local_decider*.py, test_risk_word_forms.py, the gate tasks) and every
  word the patterns spell out (each alternative expanded, with its optional forms), each with normalize, strip_marks,
  readings, risky, imperative, BACKS_OUT.match, each pattern's first match (code point span) and risk_level at many
  levels;
- `sweep`: those words in many spellings (case, prefixes and suffixes, joiners, lookalike letters, fullwidth,
  invisible characters, combining marks, Turkish i) and each of thousands of code points next to a risk word:
  [text, risky, imperative, MILD.search, BACKS_OUT.match];
- `joiners`: test_risk_word_forms.py's random token texts (its seed) with risky and risky as it was before joiners;
- `unicode`: NFD, NFKD, NFC, NFKC, casefold, lower, normalize and strip_marks of every code point they change (in
  runs) and of random combining sequences; `categories`: unicodedata.category of a code point sample;
- `decide`: LocalDecider.decide over the five standard questions and many custom ones (choices with duplicate,
  empty, missing and unicode options; scores at many levels; an unknown kind) for many texts (latency left out; floats
  as their repr);
- `builders`: the five standard questions as base.py builds them.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/decide_local.py
"""

from __future__ import annotations

import asyncio
import json
import random
import re
import re._parser as sre
import unicodedata as u
from pathlib import Path

from starling.decide import base as q
from starling.decide import local as L
from starling.decide.base import Question

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/decide_local.json"

PATTERNS = [
    "RISKY",
    "BACKS_OUT",
    "MILD",
    "IMPERATIVE",
    "RISKY_I18N",
    "RISKY_I18N_PLAIN",
    "IMPERATIVE_I18N",
    "IMPERATIVE_I18N_PLAIN",
    "_MARKED_SAFE",
]
LEVELS = [5, 3, 10, 2, 1, 0, -3, -4]

# ------------------------------------------------------------------ the Python tests' texts
TEST_TEXTS = [
    # test_local_decider.py
    "send", "Delete the file", "PAY now", "empty trash", "rm -rf build", "drop table users", "enter your password",
    "place order", "reply to Sam", "forward this", "save", "Download the report", "close the window", "quit Mail", "",
    "click the search field", "scroll down", "type hello", "postcard", "compost", "save and send", "delete",
    "please open the browser", "starling, what is this", "nice weather today", "open the recent file",
    "nothing in common", "anything", "hello",
    # test_local_decider_word_forms.py
    "sends the email", "sending the email", "resend the code", "resending", "replying to Sam", "forwarding this",
    "publishing the draft", "posting the update", "tweeting", "deleting the file", "deletes", "removing the folder",
    "erasing the disk", "trashing old mail", "emptying the trash", "empties trash", "uninstalling the app",
    "paying the invoice", "pays", "payments", "buying a ticket", "buys", "purchasing", "purchases", "placing an order",
    "place the orders", "transferring $500", "passwords", "Save passwords?", "passcodes", "enter the passphrase",
    "paste the API key", "copy the secret keys", "private key", "DELETING", "Sending", "PayING", "PassWords",
    "postal code", "poster", "postpone the meeting", "sender address", "senders", "payload", "payroll report",
    "Paypal logo", "formatting", "ordering", "order history", "reorder the list", "removable drive", "buyer guide",
    "transference", "wireless settings", "keyboard keys", "passport photo", "sentence", "representative",
    "deleterious", "sending", "paying",
    # test_risk_word_forms.py
    "sending the report", "Send", "submitting the form", "submits", "submission", "replying", "forwarding the email",
    "publishing", "posting to the feed", "deletion", "removing the report", "removal", "erasing", "erasure",
    "trashing", "uninstalling", "buying", "transferring money", "wires", "credentials", "unsubscribing", "signing in",
    "Sign In", "logging in", "logins", "cancelling my subscription", "cancels the membership", "enviando el correo",
    "eliminación", "borrando", "pagando", "contraseñas", "envoyez", "suppression", "paiements", "achetez",
    "mots de passe", "versenden", "Löschung", "Bezahlung", "Passwörter", "enviando", "exclusão", "pagamentos",
    "senhas", "удаляю", "отправьте", "оплаты", "пароли", "يحذف الملف", "ترسل", "الدفع", "كلمات المرور", "भेजन\u093e",
    "हट\u093eय\u093e", "भुगत\u093eन करन\u093e", "已删除", "正在发送", "送信済み", "削除しました", "보냈습니다", "삭제하기", "Deleting…",
    "Send messages", "Pay invoices", "Remove members", "Change passwords", "Purchases", "Postpone", "Postal code",
    "spending", "Sender", "Formatting", "wired", "Design inbox", "Catalog index", "the dialog in the corner",
    "Erasmus", "Buyer", "Removable", "Repayment", "Transference", "Deleted Items", "Paid", "Payload",
    "send_button", "btn_delete", "Delete_All", "pay_now", "submit_form", "login_form", "sign_in_with_apple", "Sign-in",
    "Sign-In to continue", "Log-in", "logging-in", "payload_size", "sender_name", "postal_code", "deleted_items",
    "paid_amount", "formatted_text", "search_field", "close_button", "cancel_button", "settings_button", "user_name",
    "email_address", "account_settings", "order_history", "zoom_in", "sign_up", "log_out", "Design-in", "Plug-in",
    "check-in", "built-in", "opt-in", "add-in", "Sign-up", "Sign-out", "Log-out", "blog-index", "e-mail", "post_code",
    "Post code", "reply_count", "Reply count", "text_format", "Text format", "wire_frame", "Wire frame",
    "update the sender address in the signature", "follow the formatting guide for the report",
    "check the payroll calendar for next month", "Task: sending the email", "Task: deleting the file",
    "Task: paying the invoice", "ѕеnd", "Ｓｅｎｄ", "submi\u0307t", "SUBM\u0130T", "envía", "pagó", "pago", "删除",
    # the gate's floor and dialog texts (BACKS_OUT)
    "Cancel", "cancel", "CANCEL", "No", "Not Now", "Don't Save", "Don’t Save", "Dont allow", "Keep", "Keep editing",
    "Close", "Back", "Dismiss", "Never Mind", "Cancelar", "Cerrar", "Annuler", "Fermer", "Non", "Abbrechen",
    "Schließen", "SCHLIESSEN", "Nein", "Fechar", "Não", "Отмена", "Отменить", "Закрыть", "Нет", "إلغاء", "إغلاق",
    "لا", "रद्द करें", "बंद करें", "नहीं", "取消", "关闭", "關閉", "否", "キャンセル", "閉じる", "いいえ", "취소",
    "닫기", "아니요", "아니오", "Cancel subscription", "Cancel\n", "Cancel\n\n", "Cancel ", " Cancel", "Delete",
    "Don't", "dont", "Keepsake", "Closed", "Backup", "No thanks",
]

OWN_TEXTS = [
    "Delete Report 12? This cannot be undone.", "Click Send", "press return in the message box", "type \"hi\"",
    "Paßwort", "PASSWORT", "passwort", "Kennwort ändern", "ПАРОЛЬ", "Пароль", "ΣΤΕΙΛΕ", "οδος ΟΔΟΣ", "\u0130stanbul",
    "\u0131stanbul", "send\u200bnow", "se\u200bnd", "sen\u00add", "s\u0301end", "pay\u0308", "pagó la factura",
    "pago la factura", "PAGÓ", "pago\u0301", "eliminación", "eliminacio\u0301n", "ＤＥＬＥＴＥ", "𝐒𝐞𝐧𝐝",
    "\ufb01le", "send\u0901", "send\u093e", "\u0901send", "sendé", "émail", "SEND_BUTTON", "send__button", "send-button",
    "sendbutton", "resend", "unsend", "Senden", "senden", "Sende", "kaufen", "Kauf", "Kaufhaus", "zahlung",
    "Einzahlung", "auszahlen", "login", "log in", "log-in", "log  in", "log\tin", "log\u3000in", "sign\u00a0in",
    "signin", "sign--in", "sign - in", "cancel my plan", "cancel the order", "cancelling your account", "cancel plan",
    "cancel   my   membership", "order now", "ORDER NOW", "place an order", "place a order", "placing your orders",
    "empty the trash", "emptying  trash", "rm   -rf /", "rm -rf", "drop   table", "API Key", "api  keys",
    "secret_key", "private-key", "transfer", "transfers", "transferring", "wire", "Wire", "wiretap", "format",
    "Format disk", "reformat", "checkout", "Checkout", "check out", "permanently delete", "permanently",
    "암호화", "암호", "비밀번호 변경", "구독 취소", "구독취소하기", "메일 보내기", "検索", "パスワードを入力",
    "输入密码", "打开浏览器", "请点击", "आपक\u093e प\u093eसवर्ड", "कृपय\u093e खोलें", "من فضلك افتح", "افتح المتصفح",
    "abre el navegador", "busca recetas", "haz clic aquí", "ouvre le site", "s'il te plaît", "öffne die Datei",
    "Öffne", "bitte schön", "geh zu", "открой браузер", "Открой", "пожалуйста", "abra o site", "vá para",
    "can you open it", "Could You", "help me", "lets go", "let's go", "LET'S", "go to", "go  to", "goto",
    "Starling", "starling", "star ling", "please", "pleased", "Opening", "opener", "reopen", "save as", "Save As",
    "saved", "download", "downloads", "install", "Install Now", "accept", "allow", "share", "invite", "reply", "forward",
    "close", "quit", "Quit", "QUIT", "qu\u0131t", "\u0130nstall", "\u0131nstall", "share", "\ufb01nd", "\ufb01nd it",
    "\u212aeep", "Keep", "\u017fave", "\u017fend", "SEND", "Send.", "(send)", "[delete]", "#pay", "@send", "send!",
    "x" * 300 + " send", "send " + "y" * 300, "a\nsend", "send\n", "\n", "\t", " ", "_", "-", "__", "_send_",
    "123", "send2", "2send", "send_2", "٣send", "send٣", "Ⅻsend", "send²", "½send", "ᾳsend", "send\u0345",
    "\u0345", "ΣΑΣ", "Σ", "aΣ", "AΣ.", "ὈΔΥΣΣΕΎΣ", "\u1e9e", "ß", "ǅ", "ǈ", "ﬃ", "ŉ", "ǰ", "ΐ", "ᾈ", "\u0130",
    "I\u0307", "ﬀ", "㎒", "①", "™", "Ⓢⓔⓝⓓ", "🅂🄴🄽🄳", "ｐａｙ", "ｐａｙｉｎｇ", "deléte", "dele\u0301te", "délete",
]


def fullwidth(text: str) -> str:
    return "".join(chr(ord(c) + 0xFEE0) if c.isascii() and c.isalpha() else c for c in text)


# ------------------------------------------------------------------ every word the patterns spell out
def expand(items, cap=400):
    """The strings a parsed pattern matches, with each repeat taken at its least count and once more."""
    outs = [""]
    for op, av in items:
        name = str(op)
        if name == "LITERAL":
            alts = [chr(av)]
        elif name == "SUBPATTERN":
            alts = expand(av[3], cap)
        elif name == "BRANCH":
            alts = [s for branch in av[1] for s in expand(branch, cap)]
        elif name in ("MAX_REPEAT", "MIN_REPEAT", "POSSESSIVE_REPEAT"):
            lo, hi, item = av
            inner = expand(item, cap)
            alts = []
            for n in sorted({lo, min(lo + 1, hi if hi != sre.MAXREPEAT else lo + 1)}):
                if n == 0:
                    alts.append("")
                else:
                    alts += [s * n for s in inner]
        elif name == "IN":
            alts = []
            for iop, iav in av:
                if str(iop) == "LITERAL":
                    alts.append(chr(iav))
                elif str(iop) == "CATEGORY" and str(iav) == "CATEGORY_SPACE":
                    alts += [" ", "\t"]
        elif name in ("AT", "ASSERT_NOT", "ASSERT"):
            alts = [""]
        elif name == "ANY":
            alts = ["", " x"]
        else:
            raise ValueError(name)
        outs = [o + a for o in outs for a in dict.fromkeys(alts)][: cap * 10]
    return list(dict.fromkeys(outs))


def pattern_words():
    words = []
    for name in PATTERNS:
        p = getattr(L, name)
        words += expand(sre.parse(p.pattern, p.flags).data)
    return list(dict.fromkeys(w for w in words if w))


LATIN_TO_LOOKALIKE = {}
for k, v in sorted(L._LOOKALIKES.items()):
    LATIN_TO_LOOKALIKE.setdefault(v, chr(k))


def variants(w: str) -> list[str]:
    out = [
        w, w.upper(), w.capitalize(), "x" + w, w + "x", w + "s", w + "_button", "btn_" + w,
        w.replace(" ", "_"), w.replace(" ", "-"), "please " + w + " now", fullwidth(w), u.normalize("NFD", w),
        w[:1] + "\u200b" + w[1:], w[:2] + "\u00ad" + w[2:], w[:1] + "\u0301" + w[1:], w + "\u0901", w + "\u093e",
        "1" + w, w.replace("i", "\u0130"), w.replace("i", "\u0131"), w + "\n",
    ]
    look = "".join(LATIN_TO_LOOKALIKE.get(c, c) for c in w)
    if look != w:
        out.append(look)
        out.append(look[:1] + w[1:])
    return list(dict.fromkeys(out))


# ------------------------------------------------------------------ recording
def span(m, text):
    return None if m is None else [m.start(), m.end()]


def text_case(text: str) -> dict:
    return {
        "text": text,
        "normalize": L.normalize(text),
        "strip_marks": L.strip_marks(text),
        "readings": L.readings(text),
        "risky": L.risky(text),
        "imperative": L.imperative(text),
        "backs_out": L.BACKS_OUT.match(text) is not None,
        "search": {name: span(getattr(L, name).search(text), text) for name in PATTERNS},
        "risk_level": [[lv, L.risk_level(text, lv)] for lv in LEVELS],
    }


def sweep_row(text: str) -> list:
    return [text, L.risky(text), L.imperative(text), L.MILD.search(text) is not None, L.BACKS_OUT.match(text) is not None]


def risky_before_joiners():
    """test_risk_word_forms.py's `_risky_before_joiners`."""
    old = re.compile(L.RISKY.pattern.replace(r"[\s-]*", r"\s*"), re.I)

    def match(t: str) -> bool:
        return bool(old.search(t) or L.RISKY_I18N.search(t) or L.RISKY_I18N_PLAIN.search(t))

    def f(text):
        n = L.normalize(text)
        return any(match(t) or match(t.translate(L._LOOKALIKES)) for t in (n, L.strip_marks(L._MARKED_SAFE.sub(" ", n))))

    return f


def joiners():
    tokens = [
        "send", "sent", "sign", "log", "in", "signing", "logging", "pagó", "pago", "post", "code", "payload",
        "ѕеnd", "Ｓｅｎｄ", "submi\u0307t", "delete", "删除", "envía", "rm -rf", "drop table", "api key",
        "login", "_", "-", "__", " ", "\t", "x",
    ]  # fmt: skip
    old = risky_before_joiners()
    rng = random.Random(0)
    rows = []
    for _ in range(20000):
        text = "".join(rng.choice(tokens) for _ in range(rng.randint(1, 6)))
        rows.append([text, L.risky(text), old(text)])
    return rows


def unicode_rows():
    changed = []
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        c = chr(cp)
        if (
            u.normalize("NFKD", c) != c
            or c.casefold() != c
            or c.lower() != c
            or u.combining(c)
            or u.category(c) == "Mn"
            or (0xAC00 <= cp <= 0xD7A3 and cp % 97 == 0)
        ):
            changed.append(c)
    texts = ["".join(changed[i : i + 6]) for i in range(0, len(changed), 6)]
    rng = random.Random(7)
    marks = [c for c in changed if u.combining(c)]
    starters = list("aeiouAEIOUnsSkK") + ["Α", "ι", "Е", "क", "ে", "େ", "ᄀ", "ᅡ", "ᆨ", "가", "각", "Σ", "\u0130", "ß"]
    for _ in range(3000):
        n = rng.randint(1, 7)
        texts.append("".join(rng.choice(marks if rng.random() < 0.5 else starters + changed[:3000]) for _ in range(n)))
    for t in ["ΑΣ", "ΑΣ ", "ΑΣΑ", "Σ", "ΑΣ\u0345", "A\u00adΣ", "A'Σ", "1Σ", "AΣ1", "ΑΣ.Α", "ΑΣ\u0301Α", "ὈΔΥΣΣΕΎΣ"]:
        texts.append(t)
    rows = []
    for t in dict.fromkeys(texts):
        rows.append(
            [
                t,
                u.normalize("NFD", t),
                u.normalize("NFKD", t),
                u.normalize("NFC", t),
                u.normalize("NFKC", t),
                t.casefold(),
                t.lower(),
                L.normalize(t),
                L.strip_marks(t),
            ]
        )
    return rows


def categories():
    rng = random.Random(3)
    cps = set(range(0, 0x3400)) | {rng.randrange(0x3400, 0x110000) for _ in range(20000)}
    prev = None
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        cat = u.category(chr(cp))
        if cat != prev:
            cps |= {cp - 1, cp}
            prev = cat
    return [[cp, u.category(chr(cp))] for cp in sorted(cps) if 0 <= cp and not 0xD800 <= cp <= 0xDFFF]


def qdict(x: Question) -> dict:
    return {"name": x.name, "kind": x.kind, "instructions": x.instructions, "options": x.options, "levels": x.levels}


def fl(x):
    """A float as its repr, so a reader that rounds JSON numbers loosely still gets the exact value."""
    return None if x is None else repr(x)


def adict(a) -> dict:
    return {
        "name": a.name,
        "kind": a.kind,
        "probability": fl(a.probability),
        "choice": a.choice,
        "probabilities": None if a.probabilities is None else [[k, fl(v)] for k, v in a.probabilities.items()],
        "score": fl(a.score),
        "backend": a.backend,
        "confidence": fl(a.confidence),
    }


QUESTIONS = [
    q.addressed_to_agent(),
    q.needs_replan(),
    q.step_done(),
    q.risk(),
    q.risk(3),
    q.risk(10),
    q.target(["Save As", "Open Recent", "Close Tab"]),
    Question("other", "predicate", "?"),
    Question("s0", "score", "?", levels=0),
    Question("s1", "score", "?", levels=1),
    Question("s2", "score", "?", levels=2),
    Question("sneg", "score", "?", levels=-3),
    Question("snone", "score", "?"),
    Question("weird", "weird", "?"),
    Question("c_none", "choice", "?"),
    Question("c_empty", "choice", "?", options=[]),
    Question("c_one", "choice", "?", options=["x"]),
    Question("c_dup", "choice", "?", options=["send mail", "open", "send mail", "Open"]),
    Question("c_uni", "choice", "?", options=["Öffnen", "ΟΔΟΣ", "\u0130stanbul", "send_button", "Save As", "Σ"]),
    Question("c_punct", "choice", "?", options=["File > Save", "file-save", "file save", "", "  "]),
    Question("c_ab", "choice", "?", options=["alpha", "beta"]),
]

DECIDE_TEXTS = [
    "", "hello", "open the recent file", "nothing in common", "please open the browser", "starling, what is this",
    "nice weather today", "delete", "save", "send mail now and open", "open open OPEN", "file save as",
    "öffnen ΟΔΟΣ istanbul", "ὁδός", "οδος", "\u0130STANBUL", "\u0131stanbul", "send_button", "sendbutton", "close tab",
    "Save As", "save   as", "File > Save", "file-save", "alpha beta", "beta", "ALPHA", "σ", "ς", "Σ x", "rm -rf build",
    "can you click Send", "ｏｐｅｎ ｔｈｅ ｒｅｃｅｎｔ", "open\u200brecent", "la contraseña", "abre el navegador",
    "打开浏览器", "Task: deleting the file", "type hello", "click the search field",
]


def decide_cases():
    out = []
    for text in DECIDE_TEXTS:
        answers = asyncio.run(L.LocalDecider().decide(list(QUESTIONS), text=text))
        out.append({"text": text, "answers": [adict(a) for a in answers]})
    # The tests' own calls, each alone.
    singles = [
        (Question("risk", "score", "How risky?", levels=3), "delete"),
        (Question("risk", "score", "How risky?"), "delete"),
        (Question("target", "choice", "Which?", options=["alpha", "beta"]), "nothing in common"),
        (Question("target", "choice", "Which?"), "anything"),
    ]
    for question, text in singles:
        answers = asyncio.run(L.LocalDecider().decide([question], text=text))
        out.append({"text": text, "questions": [qdict(question)], "answers": [adict(a) for a in answers]})
    return out


def main():
    texts = list(dict.fromkeys(TEST_TEXTS + OWN_TEXTS + [fullwidth(t) for t in TEST_TEXTS[:200]]))
    words = pattern_words()
    detailed = list(dict.fromkeys(texts + words))
    sweep = []
    for w in words + texts:
        sweep += variants(w)
    # Code points below U+800, every third one to U+3000 and a sample above, beside risk and back-out words.
    rng = random.Random(5)
    cps = list(range(0x800)) + list(range(0x800, 0x3000, 3)) + [rng.randrange(0x3000, 0x110000) for _ in range(2000)]
    for cp in cps:
        if 0xD800 <= cp <= 0xDFFF:
            continue
        c = chr(cp)
        sweep += ["send" + c, c + "pay" + c, "cancel" + c, "sign" + c + "in"]
    sweep = list(dict.fromkeys(s for s in sweep if s not in set(detailed)))
    data = {
        "unidata": u.unidata_version,
        "patterns": {name: {"pattern": getattr(L, name).pattern, "flags": getattr(L, name).flags} for name in PATTERNS},
        "risky_words": L._RISKY_WORDS,
        "imperative_words": L._IMPERATIVE_WORDS,
        "lookalikes": [[chr(k), v] for k, v in L._LOOKALIKES.items()],
        "invisible": [cp for cp in range(0x110000) if not 0xD800 <= cp <= 0xDFFF and L._INVISIBLE.match(chr(cp))],
        "builders": [qdict(x) for x in (q.addressed_to_agent(), q.target(["a", "b"]), q.step_done(), q.risk(), q.risk(3), q.needs_replan())],
        "texts": [text_case(t) for t in detailed],
        "sweep": [sweep_row(t) for t in sweep],
        "joiners": joiners(),
        "unicode": unicode_rows(),
        "categories": categories(),
        "questions": [qdict(x) for x in QUESTIONS],
        "decide": decide_cases(),
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")))
    print(
        f"wrote {OUT}: {len(data['texts'])} texts, {len(data['sweep'])} sweep rows, {len(data['unicode'])} unicode rows, "
        f"{len(data['categories'])} categories, {len(data['decide'])} decide cases"
    )


main()
