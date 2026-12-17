"""Recorder for starling.safety.gate (Starling @ e369e3e, MIT): every call the Python test suite makes into the gate.

Runs Starling's own pytest suite with the gate instrumented and writes what each call got and returned to
shell/starling/clients/brain/agent/tests/fixtures/gate_tests.json:

- `calls`: SafetyGate methods (assess, finalize, ordered_verdict, rule_check, needs_risk_check, fast_allow, floor,
  fast_field, closes, keys_down, held_keys, mouse_held), each with the gate's settings and held keys at the call
  (and, for the app client's WireGate, the keys the client reported), its arguments and its result. `assess` also
  holds what the decider answered (or raised, or that it timed out), the text the risk question carried, and the
  text the offline check read; the ports replay the decider's answers and run their own offline check.
- `functions`: the module's functions (fast_name_ok, plain_line, starts_starling_agent, leaves_field_at,
  normalized_score, at_command_position, has_line_break, typed_key, is_focus_key,
  presses_focus) on every input the suite gave them.

Run with the venv's Python, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/gate_tests.py [pytest args]
"""

from __future__ import annotations

import asyncio
import contextvars
import json
import math
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MURMUR = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
REPO = "/tmp/claude-0/-home-claude/94c360b3-e83b-5458-8f9b-a9615e7f4cb9/scratchpad/starling-src/repo"
OUT = os.path.join(MURMUR, "shell/starling/clients/brain/agent/tests/fixtures/gate_tests.json")
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True  # no __pycache__ next to the recorders

from gate_codec import enc_answers, enc_cmd, enc_gate, enc_score, enc_verdict, key  # noqa: E402

from starling.safety import gate as G  # noqa: E402
from starling.decide.base import MalformedDecision  # noqa: E402
from starling.decide.local import LocalDecider  # noqa: E402

CALLS: dict[str, dict] = {}
FUNCS: dict[str, dict] = {}
_capture: contextvars.ContextVar[dict | None] = contextvars.ContextVar("gate_capture", default=None)


def put(table: dict, rec: dict) -> None:
    table.setdefault(key(rec), rec)


class DeciderProxy:
    """Forwards to the gate's decider and notes, for the assess in progress, what it was asked and answered."""

    def __init__(self, real, role):
        object.__setattr__(self, "_real", real)
        object.__setattr__(self, "_role", role)

    def __getattr__(self, name):
        return getattr(object.__getattribute__(self, "_real"), name)

    async def decide(self, questions, *, text="", images=(), state=None):
        real, role = self._real, self._role
        cap = _capture.get()
        entry = {"questions": [[q.name, q.kind, q.levels] for q in questions], "text": text, "images": len(images)}
        if cap is not None:
            cap.setdefault(role, []).append(entry)
        try:
            answers = await real.decide(questions, text=text, images=images, state=state)
        except asyncio.CancelledError:
            entry["timeout"] = True
            raise
        except MalformedDecision as exc:
            entry["raises"] = "MalformedDecision"
            entry["message"] = str(exc)
            raise
        except BaseException as exc:
            entry["raises"] = type(exc).__name__
            raise
        entry["answers"] = enc_answers(answers)
        return answers


def proxied(gate):
    if gate.decider is not None and not isinstance(gate.decider, DeciderProxy):
        gate.decider = DeciderProxy(gate.decider, "decider")
    if not isinstance(gate.fallback, DeciderProxy):
        gate.fallback = DeciderProxy(gate.fallback, "fallback")


def gate_state(g) -> dict:
    out = enc_gate(g)
    real = g.decider._real if isinstance(g.decider, DeciderProxy) else g.decider
    fb = g.fallback._real if isinstance(g.fallback, DeciderProxy) else g.fallback
    out["decider"] = None if real is None else {
        "name": getattr(real, "name", None),
        "text_only": bool(getattr(real, "text_only", False)),
    }
    out["fallback_local"] = isinstance(fb, LocalDecider)
    if type(g) is not G.SafetyGate:
        # WireGate (server/dispatch.py): the keys the client reports count as held too.
        try:
            out["reported"] = sorted(g.reported_held())
        except Exception:  # noqa: BLE001
            out["reported"] = None
    return out


def held_list(held) -> list[str]:
    return sorted(set(held))


orig = {name: getattr(G.SafetyGate, name) for name in (
    "assess", "finalize", "ordered_verdict", "rule_check", "needs_risk_check", "fast_allow", "closes", "keys_down",
    "held_keys", "mouse_held",
)}
orig_floor = G.SafetyGate.__dict__["floor"].__func__
orig_fast_field = G.SafetyGate.__dict__["fast_field"].__func__


async def assess(self, cmd, frame=None, context="", under="", targets=(), held=(), allow_fast=True):
    proxied(self)
    state = gate_state(self)
    cap = {}
    token = _capture.set(cap)
    try:
        v = await orig["assess"](self, cmd, frame, context, under, targets, held, allow_fast)
    finally:
        _capture.reset(token)
    rec = {
        "fn": "assess", "gate": state, "cmd": enc_cmd(cmd), "frame": frame is not None, "context": context,
        "under": under, "targets": list(targets), "held": held_list(held), "allow_fast": allow_fast,
        "decider_calls": cap.get("decider", []), "fallback_calls": cap.get("fallback", []), "out": enc_verdict(v),
    }
    if not state["fallback_local"]:
        rec["fallback_script"] = cap.get("fallback", [])
    put(CALLS, rec)
    return v


class ConfirmProxy:
    def __init__(self, real):
        self.real = real

    async def __call__(self, cmd, verdict):
        cap = _capture.get()
        try:
            ok = await self.real(cmd, verdict)
        except BaseException as exc:
            if cap is not None:
                cap["confirm"] = {"raises": type(exc).__name__}
            raise
        if cap is not None:
            cap["confirm"] = {"returns": ok if isinstance(ok, bool) else repr(ok)}
        return ok


async def finalize(self, cmd, v):
    if self.confirm is not None and not isinstance(self.confirm, ConfirmProxy):
        self.confirm = ConfirmProxy(self.confirm)
    state = gate_state(self)
    v_in = enc_verdict(v)
    cap = {}
    token = _capture.set(cap)
    try:
        out = await orig["finalize"](self, cmd, v)
    finally:
        _capture.reset(token)
    put(CALLS, {
        "fn": "finalize", "gate": state, "cmd": enc_cmd(cmd), "v": v_in, "has_confirm": self.confirm is not None,
        "confirm": cap.get("confirm"), "out": enc_verdict(out), "held_after": sorted(self.held),
    })
    return out


def sync_method(name, encode_out, extra=None):
    f = orig[name]

    def wrapper(self, cmd, *args):
        state = gate_state(self)
        rec = {"fn": name, "gate": state, "cmd": enc_cmd(cmd)}
        if extra:
            rec.update(extra(*args))
        out = f(self, cmd, *args)
        rec["out"] = encode_out(out)
        put(CALLS, rec)
        return out

    return wrapper


def ordered_verdict(self, cmd, v):
    state = gate_state(self)
    v_in = enc_verdict(v)
    out = orig["ordered_verdict"](self, cmd, v)
    put(CALLS, {"fn": "ordered_verdict", "gate": state, "cmd": enc_cmd(cmd), "v": v_in, "out": enc_verdict(out)})
    return out


def with_held(*args):
    return {"held": held_list(args[0]) if args else []}


def held_keys(self, held=()):
    out = orig["held_keys"](self, held)
    if type(self) is G.SafetyGate:
        put(CALLS, {"fn": "held_keys", "gate": gate_state(self), "held": held_list(held), "out": sorted(out)})
    return out


def mouse_held(self, held=()):
    out = orig["mouse_held"](self, held)
    if type(self) is G.SafetyGate:
        put(CALLS, {"fn": "mouse_held", "gate": gate_state(self), "held": held_list(held), "out": out})
    return out


def floor(cmd, under="", targets=()):
    out = orig_floor(cmd, under, targets)
    put(CALLS, {"fn": "floor", "cmd": enc_cmd(cmd), "under": under, "targets": list(targets), "out": out})
    return out


def fast_field(el):
    out = orig_fast_field(el)
    put(CALLS, {"fn": "fast_field", "el": el if isinstance(el, dict) else repr(el), "out": out})
    return out


G.SafetyGate.assess = assess
G.SafetyGate.finalize = finalize
G.SafetyGate.ordered_verdict = ordered_verdict
G.SafetyGate.rule_check = sync_method("rule_check", lambda v: None if v is None else enc_verdict(v), with_held)
G.SafetyGate.needs_risk_check = sync_method("needs_risk_check", bool, with_held)
G.SafetyGate.fast_allow = sync_method("fast_allow", lambda s: s, with_held)
G.SafetyGate.closes = sync_method("closes", lambda s: s)
G.SafetyGate.keys_down = sync_method("keys_down", sorted, with_held)
G.SafetyGate.held_keys = held_keys
G.SafetyGate.mouse_held = mouse_held
G.SafetyGate.floor = staticmethod(floor)
G.SafetyGate.fast_field = staticmethod(fast_field)


def module_fn(name, encode_args, encode_out=lambda x: x):
    f = getattr(G, name)

    def wrapper(*args):
        out = f(*args)
        put(FUNCS, {"fn": name, "args": encode_args(*args), "out": encode_out(out)})
        return out

    setattr(G, name, wrapper)


module_fn("fast_name_ok", lambda t: [t])
module_fn("plain_line", lambda t: [t])
module_fn("starts_starling_agent", lambda t: [t])
module_fn("leaves_field_at", lambda t: [t])
module_fn("at_command_position", lambda t, s: [t, s])
# normalize_for_deny is left out: starling_gate's fixture (gate_cases.json) holds Python's normalization of every
# text the suite and its sweeps give the gate, and the Rust and Swift tests run it.
module_fn("has_line_break", lambda t: [t])
module_fn("typed_key", lambda c: [c])
module_fn("is_focus_key", lambda c: [enc_cmd(c)])
module_fn("presses_focus", lambda c: [enc_cmd(c)])
module_fn(
    "normalized_score",
    lambda a, levels: [{"name": a.name, "score": enc_score(a.score)}, levels],
)


def main(argv):
    import pytest

    tests = os.path.join(REPO, "tests")
    # test_gate_parity_fixture.py replays starling_gate's fixture through the Python gate; the ports run that
    # fixture themselves (gate_cases.json), so its million calls are left out here.
    args = argv or [tests, "--ignore", os.path.join(tests, "test_gate_parity_fixture.py")]
    code = pytest.main(["-q", "-p", "no:cacheprovider", "--rootdir", REPO, "-x" if os.environ.get("X") else "-q",
                        *args])
    calls = sorted(CALLS.values(), key=key)
    funcs = sorted(FUNCS.values(), key=key)
    doc = {
        "about": "Every call Starling's Python test suite made into starling.safety.gate, with what it returned. "
                 "Recorded by docs/starling-port/recorders/gate_tests.py from Starling @ e369e3e (MIT).",
        "python": sys.version.split()[0],
        "pytest_exit": int(code),
        "calls": calls,
        "functions": funcs,
    }
    with open(OUT, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, ensure_ascii=False, indent=None, separators=(",", ":"), allow_nan=False)
        fh.write("\n")
    print(f"wrote {OUT}: {len(calls)} calls, {len(funcs)} function cases, pytest exit {int(code)}")


if __name__ == "__main__":
    main(sys.argv[1:])
