"""How the gate recorders write Python values into the fixtures (Starling @ e369e3e, MIT).

A decider's score can be any Python value (the gate refuses all but finite numbers in range), so it is written with
its type: {"int": 5}, {"float": 0.25}, {"float": "nan"}, {"str": "2"}, {"bytes": "3"}, {"bool": true}, or null, with
"repr" holding Python's repr (the gate's backend text quotes it).
"""

from __future__ import annotations

import json
import math


def enc_score(s):
    if s is None:
        return None
    out: dict = {"repr": repr(s)}
    if isinstance(s, bool):
        out["bool"] = s
    elif isinstance(s, int):
        out["int"] = s
    elif isinstance(s, float):
        out["float"] = s if math.isfinite(s) else ("nan" if math.isnan(s) else ("inf" if s > 0 else "-inf"))
    elif isinstance(s, str):
        out["str"] = s
    elif isinstance(s, bytes):
        out["bytes"] = s.decode("latin-1")
    else:
        out["other"] = repr(s)
    return out


def enc_answers(answers):
    if answers is None:
        return None
    out = []
    for a in answers:
        out.append({"name": getattr(a, "name", None), "kind": getattr(a, "kind", None),
                    "score": enc_score(getattr(a, "score", None))})
    return out


def enc_cmd(cmd):
    out = {"verb": cmd.verb, "args": cmd.args, "raw": cmd.raw}
    if getattr(cmd, "source", None) is not None:
        out["source"] = cmd.source
    return out


def enc_float(x):
    if x is None:
        return None
    if isinstance(x, float) and not math.isfinite(x):
        return {"float": "nan" if math.isnan(x) else ("inf" if x > 0 else "-inf")}
    return x


def enc_verdict(v):
    return {"action": v.action, "reason": v.reason, "risk": enc_float(v.risk), "backend": v.backend, "fast": v.fast}


def enc_gate(g):
    return {
        "platform": g.platform,
        "mode": g.mode,
        "threshold": g.threshold,
        "threshold_repr": repr(g.threshold),
        "levels": g.levels,
        "timeout_s": g.timeout_s,
        "live": g.live,
        "confirmations": g.confirmations,
        "fast_path": g.fast_path,
        "held": sorted(g.held),
    }


def _default(o):
    if isinstance(o, (set, frozenset)):
        return sorted(o)
    if isinstance(o, tuple):
        return list(o)
    raise TypeError(f"not JSON: {o!r}")


def key(rec) -> str:
    return json.dumps(rec, sort_keys=True, ensure_ascii=False, default=_default)
