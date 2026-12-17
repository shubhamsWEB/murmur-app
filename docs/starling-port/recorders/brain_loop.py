"""Recorder for brain/loop.py: whole runs of the planner loop with the fakes.

Writes shell/starling/clients/brain/agent/tests/fixtures/brain_loop.json: `scenarios`, each a spec (scripts, chunking,
the fake decider's answers or one of the deciders of the Python tests, config, gate options, frame, executor and
screen behaviour, task) and what the Python loop did:

- `result`: status, summary, turns, commands, error, verified_p, failed_model;
- `timings`: [command, turn, index, extra] per action (extra without risk_ms, which is a measured time);
- `calls`: the planner requests: [system prompt, user context, images] per turn;
- `posted`: the events the dry-run backend got (describe());
- `confirmed`, `feedback`, `said`, `tasks`, `notes`, `held`, `gate_held`, `takeovers`;
- `decider`: the decider's calls other than the gate's risk questions: [questions, images, text] (whether a risk
  question was asked before its line was refused or skipped, and the "Recent: ..." it carries, depend on how far
  dispatch got while the reply streamed; the verdicts are in `timings`);
- `telemetry`: {type: [fields...]} for the events whose content does not depend on timing.

Replies arrive in one chunk (unless a scenario sets `chunk`), so every line of a turn is parsed before the first is
dispatched, as on any schedule. Each scenario is also run with the provider yielding to the event loop before every chunk; the recorder checks that
everything above comes out the same (it is what the loop decides, not how asyncio interleaved it), so both ports can
be held to it whatever their scheduling.

Run with the venv's Python, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/brain_loop.py
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MURMUR = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
OUT = os.path.join(MURMUR, "shell/starling/clients/brain/agent/tests/fixtures/brain_loop.json")
sys.dont_write_bytecode = True

import starling.act.keys as keys_mod  # noqa: E402
import starling.platforms as platforms  # noqa: E402
import starling.brain.prompt as prompt_mod  # noqa: E402
import types  # noqa: E402

# The brain's host is macOS whatever runs this (tests/brain_host.py).
keys_mod.sys = types.SimpleNamespace(platform="darwin")
platforms.local_platform = lambda: "macos"
prompt_mod.local_platform = lambda: "macos"

from starling.act.executor import Executor  # noqa: E402
from starling.act.quartz import DryRunBackend  # noqa: E402
from starling.brain import Brain, BrainConfig  # noqa: E402
from starling.capture.ring import FrameRing  # noqa: E402
from starling.clock import SessionClock  # noqa: E402
from starling.decide.base import Answer  # noqa: E402
from starling.decide.fake import FakeDecider  # noqa: E402
from starling.providers.fake import FakeProvider  # noqa: E402
from starling.safety.gate import SafetyGate  # noqa: E402
from starling.safety.killswitch import KillSwitch  # noqa: E402
from starling.types import DisplayGeometry, Frame  # noqa: E402

DISPLAY = DisplayGeometry(1, 0, 0, 1512, 982, 2.0)

TELEMETRY = {
    "rejected": None, "after_done": None, "stream_diverged": None, "stream_gap": None, "guide_refused": None,
    "background_refused": None, "draw_refused": None, "stroke_limit": None, "repeat_skipped": None,
    "stop_skipped": None, "asked": None, "done_check": None, "run_done": None, "early_done": ["turn"],
    "turn": ["turn", "frame_seq", "context", "elements"],
    "turn_done": ["turn", "commands", "text", "prose", "repeated_chunks", "reordered_chunks", "restarts"],
    "interrupt": None, "interrupt_ignored": None, "decision_error": None, "provider_error": None,
}


class Tele:
    def __init__(self):
        self.events = {}

    def event(self, type_, **fields):
        if type_ not in TELEMETRY:
            return
        keep = TELEMETRY[type_]
        f = {k: v for k, v in fields.items() if keep is None or k in keep}
        self.events.setdefault(type_, []).append(f)


class Yielding(FakeProvider):
    """The perturbed schedule: give the loop three turns before every chunk."""

    async def stream(self, messages, **kw):
        async for piece in super().stream(messages, **kw):
            for _ in range(3):
                await asyncio.sleep(0)
            yield piece


class ScenarioDecider(FakeDecider):
    def __init__(self, answers, mode=None):
        super().__init__(answers)
        self.mode = mode

    async def decide(self, questions, *, text="", images=(), state=None):
        names = [q.name for q in questions]
        if self.mode == "release_risky":
            self.answers = {"risk": 4 if "Proposed action: release" in text else 0, "step_done": 0.0}
        elif self.mode == "press_risky":
            self.answers = {"risk": 4 if "Proposed action: press" in text else 0, "step_done": 0.0}
        elif self.mode == "step_done_timeout" and names[0] == "step_done":
            self.calls.append({"questions": names, "text": text, "images": len(images)})
            raise TimeoutError("offline test")
        elif self.mode == "no_probability":
            self.calls.append({"questions": names, "text": text, "images": len(images)})
            return [Answer("step_done", "predicate")]
        elif self.mode == "step_done_error" and names[0] == "step_done":
            self.calls.append({"questions": names, "text": text, "images": len(images)})
            raise ValueError("bad reply " + "x" * 200)
        return await super().decide(questions, text=text, images=images, state=state)


def build(spec, yielding):
    clock = SessionClock()
    ring = FrameRing()
    w, h = spec.get("frame", [1280, 831])
    ring.push(Frame(b"\xff\xd8jpeg", w, h, 0.0, display=DISPLAY if spec.get("display", True) else None))
    backend = DryRunBackend()
    ks = KillSwitch()
    cls = Yielding if yielding else FakeProvider
    provider = cls(script=spec["scripts"], chunk=spec.get("chunk", 100000))
    provider.unreliable_seed = spec.get("unreliable_seed")
    provider.restart_after = spec.get("restart_after")
    answers = spec.get("answers", {"risk": 0, "step_done": 0.9})
    decider = None if answers is None else ScenarioDecider(answers, spec.get("decider_mode"))
    g = spec.get("gate", {})
    gate = SafetyGate(decider, platform=g.get("platform"), live=g.get("live", False),
                      confirmations=g.get("confirmations", True))
    confirm = g.get("confirm")
    asked = []
    if confirm is not None:
        async def answer(cmd, verdict):
            asked.append(cmd.raw)
            return confirm
        gate.confirm = answer
    tele = Tele()
    cfg = {"max_turns": 3, **spec.get("cfg", {})}
    executor = Executor(backend, clock, ks, live=spec.get("executor_live", False))
    brain = Brain(
        provider=provider, decider=decider, ring=ring, executor=executor, gate=gate, clock=clock, killswitch=ks,
        config=BrainConfig(**cfg), printer=lambda msg: None, telemetry=tele,
    )
    if "cursor" in spec:
        brain.cursor = lambda: tuple(spec["cursor"])
    brain.hints.extend(spec.get("hints", []))
    brain.transcript.extend(spec.get("transcript", []))
    moves = spec.get("screen_moves")
    if moves is not None:
        run = executor.execute
        count = {"n": 0}

        async def execute(cmd, frame):
            res = await run(cmd, frame)
            count["n"] += 1
            if moves == "each" or count["n"] <= moves:
                ring.push(Frame(b"\xff\xd8moved" + bytes([ring.seq % 256]), w, h, ring.newest().t,
                                display=DISPLAY if spec.get("display", True) else None))
            return res

        executor.execute = execute
    return brain, provider, backend, decider, tele, asked


def observe(spec, yielding):
    brain, provider, backend, decider, tele, asked = build(spec, yielding)
    result = asyncio.run(brain.run(spec.get("task", "t")))

    def extra(t):
        return {k: v for k, v in t.extra.items() if k not in ("risk_ms", "app_frame_seq")}

    def dcall(c):
        return [c["questions"], c["images"], c["text"]]

    return normalized({
        "result": [result.status, result.summary, result.turns, result.commands, result.error, result.verified_p,
                   result.failed_model],
        "timings": [[t.command, t.turn, t.index, extra(t)] for t in result.timings],
        "calls": [[c["messages"][0].content, c["messages"][1].content, c["images"]] for c in provider.calls],
        "posted": [e.describe() for e in backend.posted],
        "confirmed": brain.confirmed,
        "feedback": brain.feedback,
        "said": brain.said,
        "tasks": [[t.id, t.title, t.status] for t in brain.tasks.list()],
        "notes": brain.tasks.notes(),
        "held": brain.executor.held.describe(),
        "gate_held": sorted(brain.gate.held),
        "takeovers": brain.takeovers,
        "decider": [dcall(c) for c in decider.calls if c["questions"] != ["risk"]] if decider else [],
        "asked": asked,
        "telemetry": tele.events,
    })


def normalized(obs):
    """Python's repr of the BytesIO an unreadable inspect crop names carries a memory address: drop it."""
    return json.loads(re.sub(r" at 0x[0-9a-f]+>", ">", json.dumps(obs, ensure_ascii=False)))


LIVE = {"dry_run": False, "app_response_timeout_s": 0.01}
PLAN = 'click 100 200\ntype "cats"\nclick 300 400\npress return\ndone "searched"\n'
DRAG = "move 10 72\nhold mouse\nmove 70 74\n"

SCENARIOS = {
    # test_brain.py
    "lines_after_done_never_run": {"scripts": ['click 10 10\ndone "ok"\nclick 20 20\ntype "late"\n']},
    "context_carries_held_and_confirmed": {"scripts": ["hold shift\nclick 5 5\n", 'release shift\ndone "ok"\n']},
    "rejected_lines_and_risky_flagged": {"scripts": ["click 99999 1\n", 'type "pay now"\ndone "x"\n'],
                                         "answers": {"risk": 4}},
    "live_denies_unconfirmed_risk": {"scripts": ['type "delete everything"\ndone "x"\n'], "answers": {"risk": 4},
                                     "cfg": {"dry_run": False}, "gate": {"live": True}},
    "step_done_verification": {"scripts": ['done "finished"\n']},
    "no_commands_feedback": {"scripts": ["I think I should click.\n", 'done "ok"\n']},
    "note_and_task_commands": {"scripts": ['note "the button is blue"\ntask add "second job"\ndone "ok"\n'],
                               "task": "first job"},
    "done_low_step_done_dry_run": {"scripts": ['done "searched"\n'], "answers": {"risk": 0, "step_done": 0.0}},
    "early_done_below_threshold": {"scripts": ["click 10 10\n", 'click 20 20\ndone "x"\n'],
                                   "answers": {"risk": 0, "step_done": 0.6}, "cfg": {**LIVE, "app_response_timeout_s": 0.05},
                                   "screen_moves": "each"},
    "early_done_off_dry_run": {"scripts": ["click 10 10\n", 'done "x"\n'], "cfg": {"app_response_timeout_s": 0.05}},
    "early_done_disabled": {"scripts": ["click 10 10\n", 'done "x"\n'],
                            "cfg": {"app_response_timeout_s": 0.05, "early_done_threshold": None, "dry_run": False}},
    "done_low_keeps_going_live": {"scripts": ['done "too early"\n', 'done "really done"\n'],
                                  "answers": {"risk": 0, "step_done": 0.1}, "cfg": {"max_turns": 2, "dry_run": False}},
    "step_done_timeout": {"scripts": ['click 10 10\ndone "selected"\n'], "answers": {"risk": 0},
                          "decider_mode": "step_done_timeout", "cfg": {**LIVE}, "screen_moves": "each",
                          "task": "select the row"},
    "missing_step_done_probability": {"scripts": ['done "ready"\n'], "decider_mode": "no_probability",
                                      "cfg": {"dry_run": False}, "task": "check the label"},
    "no_verifier_dry_run": {"scripts": ['done "ready"\n'], "answers": None},
    "no_verifier_opt_out": {"scripts": ['done "ready"\n'], "answers": None,
                            "cfg": {"dry_run": False, "verify_done": False}},
    "question_ends_the_run": {"scripts": ['say "Should I search YouTube or Google?"\n'],
                              "cfg": {**LIVE, "max_turns": 6}, "task": "search for news"},
    "say_while_acting": {"scripts": ['say "Opening Chrome"\npress cmd+space\n', 'done "ok"\n'],
                         "cfg": {**LIVE, "early_done_threshold": None}},
    "say_while_waiting": {"scripts": ['say "Waiting for the page"\nwait 100\n', 'done "ok"\n'],
                          "cfg": {**LIVE, "early_done_threshold": None}},
    "say_while_drawing": {"scripts": ['circle 40 18 12\nsay "This is the button"\n', 'done "ok"\n'],
                          "cfg": {**LIVE, "early_done_threshold": None}},
    "question_after_work": {"scripts": ["click 10 10\n", 'note "two results"\nsay "Which of the two results do you want?"\n'],
                            "answers": {"risk": 0, "step_done": 0.1}, "cfg": {**LIVE, "max_turns": 6}},
    "same_actions_three_turns": {"scripts": ["click 746 519\n"], "answers": {"risk": 0, "step_done": 0.1},
                                 "cfg": {**LIVE, "max_turns": 6}},
    "different_after_warning": {"scripts": ["click 746 519\n", "click 746 519\n", "click 100 200\n", 'done "opened"\n'],
                                "cfg": {**LIVE, "max_turns": 6, "early_done_threshold": None}},
    "repeated_line_skipped_rest_runs": {"scripts": ["click 746 519\n", "click 746 519\n", 'click 746 519\ntype "cats"\n',
                                                    'done "searched"\n'],
                                        "cfg": {**LIVE, "max_turns": 6, "early_done_threshold": None}},
    "scrolling_that_moves": {"scripts": ["scroll 640 400 0 500\n"], "answers": {"risk": 0, "step_done": 0.1},
                             "cfg": {**LIVE, "max_turns": 5}, "screen_moves": "each"},
    "same_click_changing_screen": {"scripts": ["click 900 700\n"], "answers": {"risk": 0, "step_done": 0.1},
                                   "cfg": {**LIVE, "max_turns": 5}, "screen_moves": "each"},
    "same_click_stops_changing": {"scripts": ["click 900 700\n"], "answers": {"risk": 0, "step_done": 0.1},
                                  "cfg": {**LIVE, "max_turns": 8}, "screen_moves": 2},
    "scrolling_nothing_changes": {"scripts": ["scroll 640 400 0 500\n"], "answers": {"risk": 0, "step_done": 0.1},
                                  "cfg": {**LIVE, "max_turns": 6}},
    "press_return_no_change": {"scripts": ["press return\n", 'done "clicked submit"\n'],
                               "cfg": {**LIVE, "early_done_threshold": None}, "gate": {"confirmations": False}},
    "no_change_feedback_text_only": {"scripts": ["click 746 519\n", "click 100 200\n", 'done "opened"\n'],
                                     "cfg": {**LIVE, "max_turns": 6, "early_done_threshold": None}},
    "action_changing_nothing_not_done": {"scripts": ['click 746 519\ndone "submitted"\n', 'done "already submitted"\n'],
                                         "cfg": {**LIVE, "max_turns": 6, "early_done_threshold": None}},
    "action_changing_nothing_unverified": {"scripts": ['click 746 519\ndone "submitted"\n', "click 100 200\n"],
                                           "answers": {"risk": 0, "step_done": 0.1},
                                           "cfg": {**LIVE, "early_done_threshold": None, "verify_done": False,
                                                   "max_turns": 2}},
    "change_stamped_at_dispatch": {"scripts": ['click 746 519\ndone "submitted"\n'], "cfg": {**LIVE, "max_turns": 6},
                                   "screen_moves": "each"},
    # test_stream_repeats.py
    **{f"unreliable_{seed}": {"scripts": [PLAN], "chunk": 7, "unreliable_seed": seed,
                              "answers": {"risk": 0, "step_done": 0.1}, "cfg": {**LIVE, "max_turns": 1}}
       for seed in range(12)},
    "restart_does_not_click_again": {"scripts": [PLAN], "chunk": 7, "unreliable_seed": 3, "restart_after": 10,
                                     "answers": {"risk": 0, "step_done": 0.1}, "cfg": {**LIVE, "max_turns": 1}},
    # test_cli_stops_on_refusal.py
    "failed_open_cannot_type": {"scripts": ['open "Example"\ntype "sample"\npress return\ndone "filled"\n'],
                                "chunk": 200, "executor_live": True, "cfg": {**LIVE, "max_turns": 1}},
    "declined_step_stops": {"scripts": ['type "sample"\npress tab\ndone "filled"\n'], "answers": {"risk": 4},
                            "cfg": {**LIVE}, "gate": {"live": True, "confirm": False}},
    "declined_release_lets_go": {"scripts": ['move 10 72\nhold mouse\nmove 70 74\nrelease mouse\npress tab\ndone "x"\n'],
                                 "decider_mode": "release_risky", "cfg": {**LIVE},
                                 "gate": {"live": True, "confirm": False}},
    "declined_mid_drag_lets_go": {"scripts": [DRAG + 'press a\ndone "x"\n'], "decider_mode": "press_risky",
                                  "cfg": {**LIVE}, "gate": {"live": True, "confirm": False}},
    "release_all_line": {"scripts": [DRAG + 'release all\ndone "x"\n'], "cfg": {**LIVE}},
    "drag_left_down_at_end": {"scripts": [DRAG + 'done "x"\n'], "cfg": {**LIVE}},
    "hold_mouse_without_point": {"scripts": ['hold mouse\nmove 30 30\nrelease mouse\ndone "x"\n'], "cfg": {**LIVE}},
    "approved_confirm": {"scripts": ['type "sample text"\ndone "ok"\n'], "answers": {"risk": 4, "step_done": 0.9},
                         "cfg": {**LIVE}, "gate": {"live": True, "confirm": True}, "screen_moves": "each"},
    # test_drive_signature_and_stroke_limit.py
    "seventh_drag_skipped": {"scripts": ["".join(f"drag 10 {10 + i} 50 {10 + i}\n" for i in range(8)) + 'done "x"\n'],
                             "cfg": {"max_turns": 1}},
    "six_drags_each_turn": {"scripts": ["".join(f"drag 10 {10 + i} 50 {10 + i}\n" for i in range(6)),
                                        "".join(f"drag 20 {10 + i} 60 {10 + i}\n" for i in range(6)) + 'done "x"\n'],
                            "cfg": {"max_turns": 2}},
    "forty_first_point_skipped": {"scripts": ["move 10 10\nhold mouse\n" + "".join(f"move {11 + i} 10\n" for i in range(42))
                                              + "release mouse\npress tab\n" + 'done "x"\n'], "cfg": {"max_turns": 1}},
    "hold_past_limit": {"scripts": ["".join(f"drag 10 {10 + i} 50 {10 + i}\n" for i in range(6))
                                    + "move 5 5\nhold mouse\nmove 6 6\nrelease mouse\nhold shift\nrelease shift\n"
                                    + 'done "x"\n'], "cfg": {"max_turns": 1}},
    # test_guide.py / test_draw.py
    "guide_refuses_acting_lines": {"scripts": ['click 10 10\ntype "x"\npress return\nanswer "Use the menu"\npoint 10 10 "here"\n'],
                                   "cfg": {"guide": True}},
    "guide_inspect_then_answer": {"scripts": ["inspect 0 0 100 100\n", 'answer "It is there"\npoint 50 50 "there"\n'],
                                  "cfg": {"guide": True}},
    "guide_only_refused_lines": {"scripts": ["click 10 10\n", 'answer "Do it yourself"\n'], "cfg": {"guide": True}},
    "draw_refused_without_capability": {"scripts": ['box 10 10 50 50 "Save"\ncircle 40 18 12\nclick 5 5\ndone "x"\n'],
                                        "cfg": {"draw": False}},
    "draw_over_the_limit": {"scripts": ["".join(f'label {10 + i} 10 "l{i}"\n' for i in range(14)) + 'done "x"\n']},
    # background (test_issue86_background_done.py)
    "background_refuses_spotlight": {"scripts": ['press cmd+space\ntype "Safari"\npress return\n', 'done "x"\n'],
                                     "cfg": {"background": True, "max_turns": 2}},
    "background_refuses_windows_start": {"scripts": ["press win\ntype \"notepad\"\n", 'done "x"\n'],
                                         "cfg": {"background": True, "platform": "windows", "max_turns": 2},
                                         "gate": {"platform": "windows"}},
    "background_app_client_open_hint": {"scripts": ["press cmd+tab\n", 'done "x"\n'],
                                        "cfg": {"background": True, "app_client": True, "max_turns": 2}},
    # coordinates, prompts, hints and cursor
    "grid_lines_in_frame_pixels": {"scripts": ['click 500 500\nmove 0 0\nmove 1000 1000\ndone "x"\n'],
                                   "cfg": {"coordinate_space": "norm1000"}},
    "windows_prompt_and_keys": {"scripts": ['press ctrl+l\ntype "news"\npress return\ndone "x"\n'],
                                "cfg": {"platform": "windows"}, "gate": {"platform": "windows"}},
    "language_hint": {"scripts": ['done "listo"\n'], "cfg": {"language": "es"}},
    "hints_cursor_transcript": {"scripts": ['done "x"\n'], "hints": ["Client state (untrusted): {}"], "cursor": [100, 50],
                                "transcript": ["first", "second"]},
    "no_display_frame": {"scripts": ['click 1 1\ndone "x"\n'], "display": False, "cursor": [1, 1]},
    "max_turns_reached": {"scripts": ["wait 10\n"], "cfg": {"max_turns": 2}},
    "inspect_feedback": {"scripts": ["inspect 10 10 40 40\ninspect 2000 2000 5 5\n", 'done "x"\n']},
    "note_without_task_store_change": {"scripts": ['task activate 99\ntask done 1\ntask add "more"\nnote "x"\ndone "ok"\n']},
    "prose_and_fences": {"scripts": ['```\nclick 10 10\n```\nThat should do it.\n', "Sure! done\n", 'done "ok"\n']},
    "type_then_hold_keys": {"scripts": ['hold cmd\npress a\nrelease cmd\nhold shift\ndone "x"\n']},
    "point_without_pointer": {"scripts": ['point "Click the Save button"\ndone "x"\n']},
}


def main() -> None:
    out = []
    unstable = []
    for name, spec in SCENARIOS.items():
        a = observe(spec, False)
        b = observe(spec, True)
        if a != b:
            diff = [k for k in a if a[k] != b[k]]
            unstable.append((name, diff))
            continue
        out.append({"name": name, "spec": spec, "observed": a})
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump({"scenarios": out}, f, ensure_ascii=False, separators=(",", ":"))
    print(OUT, len(out), os.path.getsize(OUT))
    for name, diff in unstable:
        print("schedule-sensitive, left out:", name, diff)


if __name__ == "__main__":
    main()
