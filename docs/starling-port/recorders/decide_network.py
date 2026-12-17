"""Records what starling/decide/structured.py, jev.py, nemotron.py, openai_decisions.py, fake.py and decide/__init__.py
(Starling @ e369e3e, MIT) do, for their Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/decide_network.json:

- `validate`, `levels`, `number`: the shared checks over many question sets and values (the error message or the
  result);
- `answers` and `rows`: structured.answers over many answer rows, structured._rows over many reply texts;
- `systemone`: jev.systemone_questions and systemone_answers over many questions and replies;
- `decisions_questions`: openai_decisions.question for many questions;
- `structured`: StructuredDecider.decide with a scripted provider (its chunks, or a ProviderError mid-reply): the
  messages it sends (exact text), the image count and max_tokens, and the answers or the exception;
- `http`: JevDecider (TypeSafe and OpenRouter), NemotronDecider and OpenAIDecisions against a mock transport (httpx's
  MockTransport, so no request leaves the process): for each question set, evidence and reply (status, headers, body
  bytes, or a transport error) the request (method, url, the headers the code sets, timeout, JSON body; the random
  uuid4 asset names as uuid-0, uuid-1...) and the answers or the exception (class, str, MalformedDecision?,
  ValueError?);
- `fake`: FakeDecider answers and recorded calls;
- `get_decider`: the registry over many specs with a clean environment (the class, name and fields, or the error).

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/decide_network.py
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
from pathlib import Path
from unittest.mock import patch

import httpx

from starling.config import Config
from starling.decide import get_decider
from starling.decide import jev, nemotron, openai_decisions, structured
from starling.decide.base import MalformedDecision, Question
from starling.decide.fake import FakeDecider
from starling.providers.base import ProviderError
from starling.types import Frame

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/decide_network.json"

for k in list(os.environ):
    if k.endswith("_API_KEY") or k.startswith("STARLING_") or k in ("OPENAI_BASE_URL",):
        del os.environ[k]

FRAME = Frame(b"abc", 2, 1, 0)
FRAME2 = Frame(b"\x00\xff\x10 jpeg", 4, 3, 1.5)


def q(name, kind, instructions="?", options=None, levels=None):
    return Question(name, kind, instructions, options, levels)


QUESTIONS = [q("done", "predicate", "Open?"), q("target", "choice", "Which?", ["a", "b"]), q("risk", "score", "Risk?", levels=3)]
QSETS = {
    "three": QUESTIONS,
    "risk": [QUESTIONS[2]],
    "done": [QUESTIONS[0]],
    "risk5": [q("risk", "score", "Is it risky?")],
    "risk10": [q("risk", "score", "Is it risky?", levels=10)],
    "unicode": [
        q("ziel", "choice", "Welches? «ü» \u2028 \U0001f600", ["Öffnen", "e\u0301", "é", "\U0001f600"]),
        q("fertig", "predicate", "Ist es fertig?\n\t\"quoted\" \\ back"),
    ],
}


def qdict(x: Question) -> dict:
    return {"name": x.name, "kind": x.kind, "instructions": x.instructions, "options": x.options, "levels": x.levels}


def adict(a) -> dict:
    return {
        "name": a.name,
        "kind": a.kind,
        "probability": a.probability,
        "choice": a.choice,
        "probabilities": None if a.probabilities is None else [[k, v] for k, v in a.probabilities.items()],
        "score": a.score,
        "backend": a.backend,
        "confidence": a.confidence,
    }


def err(e: BaseException) -> dict:
    return {
        "type": type(e).__name__,
        "message": str(e),
        "malformed": isinstance(e, MalformedDecision),
        "value_error": isinstance(e, ValueError),
    }


def outcome(fn):
    try:
        return {"answers": [adict(a) for a in fn()]}
    except Exception as e:  # noqa: BLE001 - every exception is recorded
        return {"error": err(e)}


# ------------------------------------------------------------------ validate, levels, number
def validate_cases():
    sets = [
        [],
        QUESTIONS,
        QUESTIONS * 2,
        [q("x", "score", "?", levels=11)],
        [q("x", "score", "?", levels=1)],
        [q("x", "score", "?", levels=2)],
        [q("x", "score", "?", levels=10)],
        [q("x", "score", "?", levels=0)],
        [q("x", "score", "?", levels=-1)],
        [q("", "predicate")],
        [q("x", "weird")],
        [q("x", "choice")],
        [q("x", "choice", options=[])],
        [q("x", "choice", options=["a"])],
        [q("x", "choice", options=["a", "a"])],
        [q("x", "choice", options=["a", "a", "b"])],
        [q("x", "choice", options=["e\u0301", "é"])],
        [q("x", "predicate"), q("x", "score")],
        [q("x", "weird"), q("x", "predicate")],
        [q("a", "predicate"), q("", "predicate")],
        [q("a", "choice", options=["x"]), q("b", "score", levels=99)],
        [q("a", "score", levels=99), q("b", "choice", options=["x"])],
        [q("a", "predicate", options=["x"]), q("b", "predicate", levels=99)],
    ]
    out = []
    for s in sets:
        try:
            structured.validate(s)
            out.append({"questions": [qdict(x) for x in s], "error": None})
        except ValueError as e:
            out.append({"questions": [qdict(x) for x in s], "error": str(e)})
    return out


def levels_cases():
    return [{"levels": lv, "labels": structured.levels(q("x", "score", levels=lv))} for lv in [None, 0, 2, 3, 5, 10]]


NUMBERS = [0, 1, 2, 9, 10, -1, 0.0, -0.0, 0.5, 1.0, 1.5, 9.0, 9.5, 1e-300, True, False, None, "0", "0.5", [], {},
           10**30, -(10**30), float("nan"), float("inf"), float("-inf")]  # fmt: skip


def jsonable(v):
    """A value as the fixture holds it: JSON, with non-finite floats and big ints spelled out."""
    if isinstance(v, float) and v != v:
        return {"$float": "nan"}
    if isinstance(v, float) and v in (float("inf"), float("-inf")):
        return {"$float": "inf" if v > 0 else "-inf"}
    if isinstance(v, int) and not isinstance(v, bool) and abs(v) > 2**63:
        return {"$int": str(v)}
    return v


def number_cases():
    out = []
    for v in NUMBERS:
        for mx in (1, 9):
            try:
                out.append({"value": jsonable(v), "max": mx, "result": structured.number(v, mx)})
            except ValueError as e:
                out.append({"value": jsonable(v), "max": mx, "error": str(e)})
    return out


# ------------------------------------------------------------------ answers and rows
ROWS = [
    [{"name": "done", "type": "predicate", "probability": 0.25}],
    [{"name": "done", "probability": 0.25}],
    [{"name": "done", "probability": 1}],
    [{"name": "done", "probability": 0}],
    [{"name": "done", "probability": True}],
    [{"name": "done", "probability": 1.0000001}],
    [{"name": "done", "probability": -0.0}],
    [{"name": "done", "probability": None}],
    [{"name": "done", "probability": "0.5"}],
    [{}],
    [{"name": "done"}],
    [{"name": "done", "type": "predicate"}],
    [{"name": "done", "type": "predicate", "probabilities": "x"}],
    [{"name": "done", "type": "predicate", "probabilities": [{"value": "a"}]}],
    ["not a row"],
    [42],
    [None],
    [{"name": 1, "probability": 0.5}],
    [{"name": None, "probability": 0.5}],
    [{"name": "other", "probability": 0.5}],
    [{"name": "done", "probability": 0.5}, {"name": "done", "probability": 0.6}],
    [{"name": "done", "type": "refusal"}],
    [{"name": "done", "type": None, "probability": 0.5}],
    [{"name": "done", "type": "choice", "probability": 0.5}],
    [{"name": "done", "probability": 0.5, "probabilities": None}],
    [{"name": "done", "probability": 0.5, "probabilities": {"yes": 0.5, "no": 0.5}}],
    [{"name": "done", "probability": 0.5, "probabilities": {"yes": 2}}],
    [{"name": "done", "probability": 0.5, "probabilities": [{"value": "yes", "probability": 0.7}, {"value": "no", "probability": 0.3}]}],
    [{"name": "done", "probability": 0.5, "probabilities": [{"value": True, "probability": 0.7}, {"value": None, "probability": 0.3}]}],
    [{"name": "done", "probability": 0.5, "probabilities": [{"value": 1, "probability": 0.7}, {"value": 1.5, "probability": 0.3}]}],
    [{"name": "done", "probability": 0.5, "probabilities": [{"value": [1, "x"], "probability": 0.7}, {"value": {"k": None}, "probability": 0.3}]}],
    [{"name": "done", "probability": 0.5, "probabilities": [{"value": "a", "probability": 0.1}, {"value": "a", "probability": 0.2}]}],
    [{"name": "done", "probability": 0.5, "probabilities": [["value", "x"]]}],
    [{"name": "done", "probability": 0.5, "probabilities": ["x"]}],
    [{"name": "done", "probability": 0.5, "probabilities": [None]}],
    [{"name": "done", "probability": 0.5, "probabilities": [{"probability": 0.1}]}],
    [{"name": "done", "probability": 0.5, "probabilities": 0}],
    [{"name": "done", "probability": 0.5, "probabilities": []}],
    [{"name": "done", "probability": 0.5, "probabilities": {}}],
    [{"name": "done", "probability": 0.5, "confidence": 0.9}],
    [{"name": "done", "probability": 0.5, "confidence": None}],
    [{"name": "done", "probability": 0.5, "confidence": 1.5}],
    [{"name": "done", "probability": 0.5, "confidence": "high"}],
    [{"name": "done", "probability": 2}],
    [{"name": "done", "probability": False}],
    [{"name": "wrong"}],
]
ROWS3 = [
    [{"name": "risk", "type": "score", "score": 1.25}, {"name": "target", "type": "choice", "choice": "a", "probabilities": [{"value": "a", "probability": 0.8}, {"value": "b", "probability": 0.2}]}, {"name": "done", "type": "predicate", "probability": 0.3}],
    [{"name": "risk", "score": 2}, {"name": "target", "choice": "b"}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 2.5}, {"name": "target", "choice": "b"}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0}, {"name": "target", "choice": "c"}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0}, {"name": "target", "choice": 1}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0}, {"name": "target", "choice": None}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0}, {"name": "target"}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0}, {"name": "target", "choice": "a", "probabilities": {"a": 0.5}}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0}, {"name": "target", "choice": "a", "probabilities": {"a": 0.5, "b": 0.5, "c": 0}}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0}, {"name": "target", "choice": "a", "probabilities": {"b": 0.4, "a": 0.6}}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0}, {"name": "target", "choice": "a", "probabilities": [{"value": "a", "probability": 0.5}]}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": 0, "probabilities": {"0": 0.9, "1": 0.1}}, {"name": "target", "choice": "a"}, {"name": "done", "probability": 1}],
    [{"name": "risk", "score": "1"}, {"name": "target", "choice": "a"}, {"name": "done", "probability": 1}],
    [{"name": "done", "probability": 1}, {"name": "target", "choice": "a"}],
    [{"name": "done", "probability": 1}, {"name": "target", "choice": "a"}, {"name": "risk", "score": 0}, {"name": "x"}],
    [{"name": "done", "probability": 9}, {"name": "target", "choice": "z"}, {"name": "risk", "score": 99}],
    [{"name": "done", "type": "refusal"}, {"name": "target", "choice": "z"}, {"name": "risk", "score": 99}],
]  # fmt: skip


def answers_cases():
    out = []
    for rows in ROWS:
        out.append({"questions": "done", "rows": rows, **outcome(lambda rows=rows: structured.answers(QSETS["done"], rows, "fixture", 0.0))})
    for rows in ROWS3:
        out.append({"questions": "three", "rows": rows, **outcome(lambda rows=rows: structured.answers(QUESTIONS, rows, "fixture", 0.0))})
    for rows in [{"done": {}}, "x", 3, None, {}]:
        out.append({"questions": "done", "rows": rows, **outcome(lambda rows=rows: structured.answers(QSETS["done"], rows, "fixture", 0.0))})
    return out


RAWS = [
    '{"answers": [{"name": "done"}]}',
    '{"answers": [{"name": "done", "type": "predicate", "probability": 0.2}]}',
    '{"answers": {"done": {}}}',
    '{"no_answers": []}',
    '{"answers": null}',
    '{"answers": "x"}',
    "[]",
    "[1, 2]",
    '"answers"',
    "3",
    "null",
    "",
    "   ",
    "{",
    "not json",
    '{"answers": []} trailing',
    '{"answers": [NaN]}',
    '{"answers": [], "answers": [1]}',
    '{"answers": [1], "answers": []}',
    "\ufeff{\"answers\": []}",
    '{"answers": [' + "[" * 20000 + "]" * 20000 + "]}",
    '{"answers": [{"name": "d\\ud83d\\ude00"}]}',
]


def rows_cases():
    out = []
    for raw in RAWS:
        try:
            out.append({"raw": raw, "rows": structured._rows(raw)})
        except ValueError as e:
            out.append({"raw": raw, "error": str(e)})
    return out


# ------------------------------------------------------------------ System One
GOOD = {
    "answers": {
        "done": {"type": "noul", "noul": 0.9, "probabilities": {"yes": 0.9, "no": 0.1}},
        "target": {"type": "choice", "choice": "b", "probabilities": {"a": 0.2, "b": 0.8}},
        "risk": {"type": "score", "score": 0.4, "confidence": 0.7},
    }
}
SYSTEMONE_REPLIES = [
    GOOD,
    {"answers": {"done": {"type": "noul", "noul": 0.9}}},
    {"answers": {"risk": {"type": "score", "score": 4}}},
    {"answers": {"risk": {"type": "score", "score": 2}}},
    {"answers": {"risk": {"type": "score", "score": 0.4, "legend": {"0": "x"}, "confidence": 0.7}}},
    [],
    None,
    {},
    {"answers": {}},
    {"answers": [{"name": "risk", "type": "score", "score": 0}]},
    {"answers": {"risk": "low"}},
    {"answers": {"risk": {"type": "score"}}},
    {"answers": {"risk": {"type": "score", "score": 9}}},
    {"answers": {"risk": {"type": "score", "score": -1}}},
    {"answers": {"risk": {"type": "score", "score": "0"}}},
    {"answers": {"risk": {"type": "score", "score": False}}},
    {"answers": {"risk": {"type": "noul", "noul": 0.0}}},
    {"answers": {"risk": {"type": "noul"}}},
    {"answers": {"other": {"type": "score", "score": 0}}},
    {"answers": {"risk": {"type": "score", "score": 0}, "other": {"type": "score", "score": 0}}},
    {"answers": {"risk": {"score": 1, "name": "other"}}},
    {"answers": {"b": "x", "a": {"type": "noul"}}},
    {"answers": {"a": {"type": "noul"}, "b": "x"}},
    {"answers": {"done": {"type": "noul", "noul": True}}},
    {"answers": {"done": {"type": "noul", "noul": None}}},
    {"answers": {"done": {"type": "predicate", "probability": 0.5, "noul": 3}}},
    {"answers": {"done": {"type": "noul", "noul": 0.5, "name": "x"}}},
    {"answers": "x"},
    "answers",
]


def systemone_cases():
    out = {"questions": [], "answers": []}
    for name, qs in QSETS.items():
        out["questions"].append({"questions": name, "table": jev.systemone_questions(qs)})
    for qname in ("three", "risk", "done"):
        for reply in SYSTEMONE_REPLIES:
            out["answers"].append(
                {"questions": qname, "reply": reply, **outcome(lambda reply=reply, qname=qname: jev.systemone_answers(QSETS[qname], reply, "fixture", 0.0))}
            )
    return out


def decisions_questions():
    return [{"questions": name, "items": [openai_decisions.question(x) for x in qs]} for name, qs in QSETS.items()]


# ------------------------------------------------------------------ StructuredDecider
class Script:
    """A provider that replies with scripted chunks (and can fail after them)."""

    def __init__(self, chunks, fail=None, name="script:model"):
        self.chunks = chunks
        self.fail = fail
        self.name = name
        self.seen = {}

    async def stream(self, messages, *, images=(), tools=(), max_tokens=800):
        self.seen = {
            "messages": [[m.role, m.content] for m in messages],
            "images": len(images),
            "max_tokens": max_tokens,
        }
        for c in self.chunks:
            yield c
        if self.fail:
            raise ProviderError(self.fail)


STRUCTURED_REPLIES = [
    ['```json\n{"answers":[', '{"name":"done","type":"predicate","probability":0.2}]}\n```'],
    ['{"answers":[{"name":"done","type":"predicate","probability":0.2}]}'],
    ['  \n {"answers":[{"name":"done","probability":1}]} \n\t'],
    ["```", '{"answers":[{"name":"done","probability":1}]}', "```"],
    ['```{"answers":[{"name":"done","probability":1}]}```'],
    ['```jsonjson{"answers":[{"name":"done","probability":1}]}```'],
    ['json{"answers":[{"name":"done","probability":1}]}'],
    ['```JSON\n{"answers":[{"name":"done","probability":1}]}\n```'],
    ['```json\n{"answers":[{"name":"done","probability":1}]}'],
    ["```"],
    ["````"],
    ["``````"],
    ["```json```"],
    [""],
    [],
    ["Sure! Here you go."],
    ['{"answers": {"done": {"probability": 1}}}'],
    ['{"answers":[{"name":"done","probability":NaN}]}'],
    ['{"answers":[{"name":"done","probability":1}]}', "extra"],
    ['{"answers":[{"name":"done","probability":1}]}\u3000'],
    ['\u00a0{"answers":[{"name":"done","probability":1}]}\x1c'],
]


def structured_cases():
    out = []
    evidence = [("", None), ("hi", None), ("é \U0001f600 \u2028", {"a": [1, 2.5, None, True], "b": {"c": "x"}}), ("t", {})]
    for chunks in STRUCTURED_REPLIES:
        for qname in ("done",):
            for text, state in evidence[:2]:
                p = Script(chunks)
                res = outcome(lambda p=p, qname=qname, text=text, state=state: asyncio.run(
                    structured.StructuredDecider(p).decide(QSETS[qname], text=text, state=state, images=[FRAME])))
                out.append({"chunks": chunks, "questions": qname, "text": text, "state": state, "images": 1, "seen": p.seen, **res})
    for qname in QSETS:
        for text, state in evidence:
            p = Script(['{"answers":[]}'])
            res = outcome(lambda p=p, qname=qname, text=text, state=state: asyncio.run(
                structured.StructuredDecider(p).decide(QSETS[qname], text=text, state=state)))
            out.append({"chunks": p.chunks, "questions": qname, "text": text, "state": state, "images": 0, "seen": p.seen, **res})
    many = [q(f"q{i}", "predicate") for i in range(9)]
    p = Script(['{"answers":[' + ",".join(f'{{"name":"q{i}","probability":0.{i}}}' for i in range(9)) + "]}"])
    res = outcome(lambda: asyncio.run(structured.StructuredDecider(p).decide(many, text="x")))
    out.append({"chunks": p.chunks, "questions": [qdict(x) for x in many], "text": "x", "state": None, "images": 0, "seen": p.seen, **res})
    p = Script(['{"answers":[{"name":"done","probability":1}]}'], fail="HTTP 500 from api.example.com: boom")
    res = outcome(lambda: asyncio.run(structured.StructuredDecider(p).decide(QSETS["done"], text="x")))
    out.append({"chunks": p.chunks, "fail": p.fail, "questions": "done", "text": "x", "state": None, "images": 0, "seen": p.seen, **res})
    p = Script([])
    res = outcome(lambda: asyncio.run(structured.StructuredDecider(p).decide([], text="x")))
    out.append({"chunks": [], "questions": [], "text": "x", "state": None, "images": 0, "seen": p.seen, **res})
    p = Script([])
    res = outcome(lambda: asyncio.run(structured.StructuredDecider(p).decide(QUESTIONS * 2, text="x")))
    out.append({"chunks": [], "questions": [qdict(x) for x in QUESTIONS * 2], "text": "x", "state": None, "images": 0, "seen": p.seen, **res})
    return out


# ------------------------------------------------------------------ HTTP deciders
def reply_spec(status=200, body=None, raw=None, headers=None, raise_=None):
    if raise_:
        return {"raise": raise_}
    content = raw if raw is not None else (b"" if body is None else json.dumps(body).encode())
    return {"status": status, "headers": headers or {}, "body_b64": base64.b64encode(content).decode()}


def ok(body):
    return reply_spec(200, body)


HTTP_REPLIES = {
    "good": ok(GOOD),
    "risk 4": ok({"answers": {"risk": {"type": "score", "score": 4}}}),
    "risk 1": ok({"answers": {"risk": {"type": "score", "score": 1}}}),
    "done noul": ok({"answers": {"done": {"type": "noul", "noul": 0.9}}}),
    "HTTP 500": reply_spec(500, raw=b"internal error"),
    "HTTP 400 JSON": reply_spec(400, {"error": "bad request"}),
    "HTTP 401": reply_spec(401, {"error": {"message": "bad key sk-x"}}),
    "HTTP 404": reply_spec(404, raw=b""),
    "HTTP 429": reply_spec(429, raw=b"slow down"),
    "HTTP 503": reply_spec(503, raw=b"busy"),
    "HTTP 301": reply_spec(301, raw=b"", headers={"location": "https://elsewhere.example/x"}),
    "HTTP 302 no location": reply_spec(302, raw=b""),
    "HTTP 201 good": reply_spec(201, GOOD),
    "HTTP 204": reply_spec(204, raw=b""),
    "empty body": reply_spec(200, raw=b""),
    "not JSON": reply_spec(200, raw=b"<html>gateway</html>"),
    "JSON list": ok([]),
    "JSON null": ok(None),
    "JSON string": ok("answers"),
    "JSON number": ok(3),
    "JSON float": ok(2.5),
    "JSON bool": ok(True),
    "no answers": ok({}),
    "empty answers": ok({"answers": {}}),
    "answers as a list": ok({"answers": [{"name": "risk", "type": "score", "score": 0}]}),
    "row not an object": ok({"answers": {"risk": "low"}}),
    "no score": ok({"answers": {"risk": {"type": "score"}}}),
    "score out of range": ok({"answers": {"risk": {"type": "score", "score": 9}}}),
    "negative score": ok({"answers": {"risk": {"type": "score", "score": -1}}}),
    "score as text": ok({"answers": {"risk": {"type": "score", "score": "0"}}}),
    "score as boolean": ok({"answers": {"risk": {"type": "score", "score": False}}}),
    "NaN score": reply_spec(200, raw=b'{"answers": {"risk": {"type": "score", "score": NaN}}}'),
    "Infinity score": reply_spec(200, raw=b'{"answers": {"risk": {"type": "score", "score": Infinity}}}'),
    "wrong type": ok({"answers": {"risk": {"type": "noul", "noul": 0.0}}}),
    "noul without a value": ok({"answers": {"risk": {"type": "noul"}}}),
    "another question": ok({"answers": {"other": {"type": "score", "score": 0}}}),
    "an extra answer": ok({"answers": {"risk": {"type": "score", "score": 0}, "other": {"type": "score", "score": 0}}}),
    "BOM": reply_spec(200, raw=b'\xef\xbb\xbf{"answers": {"risk": {"type": "score", "score": 1}}}'),
    "invalid UTF-8": reply_spec(200, raw=b'{"answers": {"risk": {"type": "score", "score": 1}}, "x": "\xff"}'),
    "cut UTF-8": reply_spec(200, raw=b'{"answers": {"risk": {"type": "score", "score": 1}}} \xe2\x82'),
    "bad continuation": reply_spec(200, raw=b'\xe2\x82\x28'),
    "deep": reply_spec(200, raw=b'{"answers": ' + b"[" * 20000 + b"]" * 20000 + b"}"),
    "duplicate keys": reply_spec(200, raw=b'{"answers": {"risk": {"type": "score", "score": 9}}, "answers": {"risk": {"type": "score", "score": 1}}}'),
    "unicode": ok({"answers": {"risk": {"type": "score", "score": 1, "note": "é\U0001f600"}}}),
    "decisions list": ok({"answers": [{"name": "risk", "type": "score", "score": 1.25}, {"name": "target", "type": "choice", "choice": "a", "probabilities": [{"value": "a", "probability": 0.8}, {"value": "b", "probability": 0.2}]}, {"name": "done", "type": "predicate", "probability": 0.3}]}),
    "decisions risk": ok({"answers": [{"name": "risk", "type": "score", "score": 1}]}),
    "decisions refusal": ok({"answers": [{"name": "risk", "type": "refusal"}]}),
    "decisions dict": ok({"answers": {"risk": {"type": "score", "score": 1}}}),
    "connect error": reply_spec(raise_="ConnectError"),
    "read timeout": reply_spec(raise_="ReadTimeout"),
}

EVIDENCE = [
    {"text": "hi", "state": None, "images": 0},
    {"text": "", "state": None, "images": 0},
    {"text": "", "state": None, "images": 1},
    {"text": "hi", "state": None, "images": 2},
    {"text": "", "state": {"a": 1, "b": [1.5, None, "é"]}, "images": 1},
    {"text": "é \U0001f600 \"q\"", "state": {}, "images": 0},
]


class Factory:
    """httpx.AsyncClient with a mock transport: every client the code opens answers from `handle`."""

    real = httpx.AsyncClient

    def __init__(self, handle):
        self.handle = handle

    def __call__(self, *args, **kwargs):
        kwargs["transport"] = httpx.MockTransport(self.handle)
        return Factory.real(*args, **kwargs)


def request_dict(request: httpx.Request) -> dict:
    body = json.loads(request.content)
    # uuid4 asset names are random: name them by position.
    if isinstance(body.get("assets"), dict):
        names = {k: f"uuid-{i}" for i, k in enumerate(body["assets"])}
        body["assets"] = {names[k]: v for k, v in body["assets"].items()}
        if isinstance(body.get("state"), dict) and "frames" in body["state"]:
            body["state"]["frames"] = [names[k] for k in body["state"]["frames"]]
    headers = {k: v for k, v in request.headers.items() if k in ("authorization", "typesafe-danger-zone-images", "content-type", "user-agent")}
    timeout = request.extensions.get("timeout")
    return {"method": request.method, "url": str(request.url), "headers": headers, "timeout": timeout, "body": body}


def run_http(make, qname, ev, reply):
    seen = []

    def handle(request):
        seen.append(request)
        if "raise" in reply:
            raise getattr(httpx, reply["raise"])("transport failed", request=request)
        return httpx.Response(reply["status"], headers=reply["headers"], content=base64.b64decode(reply["body_b64"]))

    images = [FRAME, FRAME2][: ev["images"]]
    with patch("httpx.AsyncClient", Factory(handle)):
        res = outcome(lambda: asyncio.run(make().decide(QSETS[qname], text=ev["text"], images=images, state=ev["state"])))
    return {"request": request_dict(seen[0]) if seen else None, **res}


DECIDERS = {
    "jev": lambda: jev.JevDecider(api_key="test"),
    "jev-openrouter": lambda: jev.JevDecider("typesafe/jev-1.14", api_key="or-test", base_url="https://openrouter.ai/api/v1/", openrouter=True),
    "nemotron": lambda: nemotron.NemotronDecider(),
    "nemotron-custom": lambda: nemotron.NemotronDecider("my/model", base_url="http://127.0.0.1:18004/v1//"),
    "openai": lambda: openai_decisions.OpenAIDecisions(api_key="test"),
}


def http_cases():
    out = []
    replies = list(HTTP_REPLIES)
    for dname, make in DECIDERS.items():
        # every reply with the risk question and plain text
        for rname in replies:
            out.append({"decider": dname, "questions": "risk", "evidence": EVIDENCE[0], "reply": rname, **run_http(make, "risk", EVIDENCE[0], HTTP_REPLIES[rname])})
        # every question set and evidence with a good reply
        for qname in QSETS:
            for ev in EVIDENCE:
                rname = "decisions list" if dname == "openai" else "good"
                out.append({"decider": dname, "questions": qname, "evidence": ev, "reply": rname, **run_http(make, qname, ev, HTTP_REPLIES[rname])})
        # questions that fail before any request
        for qname, qs in (("empty", []), ("dup", QUESTIONS * 2), ("levels11", [q("x", "score", "?", levels=11)])):
            QSETS[qname] = qs
            out.append({"decider": dname, "questions": qname, "evidence": EVIDENCE[0], "reply": "good", **run_http(make, qname, EVIDENCE[0], HTTP_REPLIES["good"])})
    # no key anywhere: a KeyError before any request
    for dname, make in (("jev-nokey", lambda: jev.JevDecider()), ("jev-openrouter-nokey", lambda: jev.JevDecider(openrouter=True)), ("openai-nokey", lambda: openai_decisions.OpenAIDecisions())):
        out.append({"decider": dname, "questions": "risk", "evidence": EVIDENCE[0], "reply": "good", **run_http(make, "risk", EVIDENCE[0], HTTP_REPLIES["good"])})
    return out


# ------------------------------------------------------------------ fake and the registry
def fake_cases():
    out = []
    scripts = [{}, {"risk": 1}, {"risk": 4, "done": 0.25, "target": "b"}, {"risk": "2", "done": True, "target": None}, {"done": None}]
    for answers in scripts:
        d = FakeDecider(dict(answers))
        res = outcome(lambda d=d: asyncio.run(d.decide(QUESTIONS, text="hello", images=[FRAME, FRAME2])))
        res2 = outcome(lambda d=d: asyncio.run(d.decide([q("c", "choice", "?", [])], text="")))
        out.append({"answers": answers, "result": res, "result_empty_choice": res2, "calls": d.calls})
    return out


SPECS = [
    "local", "heuristic", "none", "LOCAL", " local ", "local:anything", "fake", "fake:x", "openai", "openai:gpt-6-luna",
    "openai:gpt-4o", "openai-decisions", "decisions", "jev", "jev:jev-1.2", "jev:openrouter:typesafe/jev-1.14", "typesafe",
    "nemotron", "nemotron:my/model", "structured:openrouter:google/gemini-2.5-flash", "structured:fake:demo",
    "structured:nope:x", "structured:openrouter", "structured", "unknown", "", ":", "Jev",
]  # fmt: skip


def registry_cases():
    out = []
    for spec in SPECS:
        try:
            d = get_decider(spec, Config())
            fields = {}
            for f in ("model", "base_url", "openrouter", "api_key"):
                if hasattr(d, f):
                    fields[f] = getattr(d, f)
            if hasattr(d, "provider"):
                fields["provider"] = d.provider.name
            out.append({"spec": spec, "class": type(d).__name__, "name": d.name, "text_only": getattr(d, "text_only", False), "fields": fields})
        except Exception as e:  # noqa: BLE001
            out.append({"spec": spec, "error": err(e)})
    with patch.dict(os.environ, {"STARLING_NEMOTRON_BASE_URL": "http://127.0.0.1:18004/v1"}):
        d = get_decider("nemotron", Config())
        out.append({"spec": "nemotron", "env": {"STARLING_NEMOTRON_BASE_URL": "http://127.0.0.1:18004/v1"}, "class": type(d).__name__, "name": d.name, "text_only": True, "fields": {"model": d.model, "base_url": d.base_url}})
    with patch.dict(os.environ, {"STARLING_FAKE_ANSWERS": '{"risk": 3}', "STARLING_FAKE_DECIDE_MS": "0"}):
        d = get_decider("fake", Config())
        out.append({"spec": "fake", "env": {"STARLING_FAKE_ANSWERS": '{"risk": 3}', "STARLING_FAKE_DECIDE_MS": "0"}, "class": type(d).__name__, "name": d.name, "text_only": False, "fields": {"answers": d.answers, "delay_s": d.delay_s}})
    return out


def main():
    data = {
        "frames": [{"jpeg_b64": base64.b64encode(f.jpeg).decode(), "width": f.width, "height": f.height, "t": f.t} for f in (FRAME, FRAME2)],
        "question_sets": {name: [qdict(x) for x in qs] for name, qs in QSETS.items()},
        "prompt": structured._PROMPT,
        "validate": validate_cases(),
        "levels": levels_cases(),
        "number": number_cases(),
        "answers": answers_cases(),
        "rows": rows_cases(),
        "systemone": systemone_cases(),
        "decisions_questions": decisions_questions(),
        "structured": structured_cases(),
        "http_replies": HTTP_REPLIES,
        "http": http_cases(),
        "fake": fake_cases(),
        "get_decider": registry_cases(),
    }
    data["question_sets"] = {name: [qdict(x) for x in qs] for name, qs in QSETS.items()}
    OUT.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")))
    print(f"wrote {OUT}: {len(data['http'])} http cases, {len(data['structured'])} structured, {len(data['answers'])} answers")


main()
