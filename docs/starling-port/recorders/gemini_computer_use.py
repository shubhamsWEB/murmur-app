"""Records what providers/gemini_computer_use.py does, for its Rust and Swift ports.

Writes shell/starling/clients/brain/agent/tests/fixtures/gemini_computer_use.json:
- helpers: quote_arg, format_say, denormalize_coord / _magnitude (with their ValueErrors), normalize_gemini_key on
  macOS and Windows;
- actions: action_to_lines over every action name the module knows (and unknown ones) with good and bad arguments,
  three screen sizes, both platforms and both settings of require_confirmation_blocks;
- payloads: build_payload over messages, frames, tools and options (the body as httpx would send it);
- streams: the provider against a fake HTTP transport (no network): every request (url, headers, body as sent), the
  lines it yielded, the error that ended the stream, the timing's token counts, the thinking level after.

Run with the venv that has the brain installed, isolated, from outside the checkout:
    .../starling-src/venv/bin/python -I docs/starling-port/recorders/gemini_computer_use.py
"""

from __future__ import annotations

import asyncio
import json
import math
import sys
from pathlib import Path

import httpx

from starling.providers import _http
from starling.providers import gemini_computer_use as cu
from starling.providers.base import Message
from starling.types import Frame, ToolSpec

OUT = Path(__file__).resolve().parents[3] / "shell/starling/clients/brain/agent/tests/fixtures/gemini_computer_use.json"
REAL_PLATFORM = sys.platform
PLATFORMS = {"macos": "darwin", "windows": "win32"}
KEY = "test-gemini-key-0001"

FRAMES = [Frame(b"\xff\xd8jpeg-one", 640, 400, 0.0), Frame(bytes(range(30)), 1512, 982, 0.0)]
TOOLS = [ToolSpec("lookup", "Look up", {"properties": {"q": {"type": "string"}}, "required": ["q"], "type": "object"}),
         ToolSpec("noop", "Nothing")]


def on(platform, fn, *a, **kw):
    sys.platform = PLATFORMS[platform]
    try:
        return fn(*a, **kw)
    finally:
        sys.platform = REAL_PLATFORM


def jsonable(v):
    """A value as the fixture holds it: floats that JSON cannot hold are tagged."""
    if isinstance(v, float) and (math.isnan(v) or math.isinf(v)):
        return {"$float": repr(v)}
    if isinstance(v, list):
        return [jsonable(x) for x in v]
    if isinstance(v, dict):
        return {k: jsonable(x) for k, x in v.items()}
    return v


def result(fn, *a):
    try:
        return {"ok": fn(*a)}
    except Exception as e:  # noqa: BLE001
        return {"error": {"type": type(e).__name__, "message": str(e)}}


VALUES = [0, 1, 499, 500, 998, 999, 1000, 5000, -1, -500, 0.5, 999.9, 333.3333, 1e-9, 1.5e3, True, False, None, "5",
          [1], {"a": 1}, float("nan"), float("inf"), float("-inf"), 10**20, 2.5, 3.5, -0.0]


def helpers():
    out = {}
    texts = ["plain", "say \"hi\"", "back\\slash", "a\r\nb\rc\nd\te", "", "   ", "  spaced   out\n\nwords ",
             "café ☃", "　ideographic　space", "tab\tand nbsp", "x" * 50]
    out["quote_arg"] = [[t, cu.quote_arg(t)] for t in texts]
    out["format_say"] = [[t, cu.format_say(t)] for t in texts]
    out["denormalize_coord"] = [[jsonable(v), size, result(cu.denormalize_coord, v, size)]
                                for v in VALUES for size in (1280, 800, 1, 0, -5, 3)]
    out["denormalize_magnitude"] = [[jsonable(v), size, result(cu.denormalize_magnitude, v, size)]
                                    for v in VALUES for size in (1280, 800, 1, 0, 7)]
    keys = [" ", "", "  ", "Enter", "RETURN", "Delete", "delete", "BackSpace", "backspace", "Control_L", "ctrl_r",
            "Shift_L", "Alt_R", "option_l", "Super_L", "Meta_R", "Command_L", "Caps_Lock", "arrow_left",
            "Arrow_Down", "KP_Enter", "Linefeed", "Prior", "Next", "BracketLeft", "bracketright", "apostrophe",
            "grave", "audio_raise_volume", "audio_lower_volume", "audio_mute", "a", "Z", "1", "F5", "f12", "Tab",
            "Escape", "esc", "Home", "End", "PageUp", "page_down", "space", "Space", " a ", "cmd", "command",
            "ctrl", "control", "alt", "option", "win", "super", "nope", "é", "Del", "forwarddelete", "Insert"]
    out["normalize_gemini_key"] = {p: [[k, on(p, cu.normalize_gemini_key, k)] for k in keys] for p in PLATFORMS}
    return out


def action_cases():
    pt = {"x": 500, "y": 250}
    bad = {"x": "a", "y": 2}
    out = []
    for name in ("click", "click_at", "double_click", "triple_click", "right_click", "middle_click", "move",
                 "hover_at", "Click_At ", ""):
        for args in (pt, bad, {"x": 1}, {}, None, {"x": 999, "y": 999}, {"x": 0, "y": 0}, {"x": 12.7, "y": 998.9},
                     {"x": True, "y": 1}, {"x": 1, "y": 2, "intent": "  open the menu  "}, [1, 2], "str"):
            out.append([name, args])
    for args in ({"start_x": 10, "start_y": 20, "end_x": 900, "end_y": 800}, {"x": 1, "y": 2, "destination_x": 3,
                 "destination_y": 4}, {"start_x": 1, "start_y": 2}, {"start_x": "a", "start_y": 2, "x": 5, "y": 6,
                 "end_x": 7, "end_y": 8}, {}, {"intent": "move file"}):
        out.append(["drag_and_drop", args])
    for name in ("scroll", "scroll_at", "scroll_document"):
        for args in ({}, {"direction": "up"}, {"direction": "UP ", "magnitude": 999}, {"direction": "left",
                     "magnitude_in_pixels": 100, "magnitude": 900}, {"direction": "right", "magnitude": -400},
                     {"direction": "sideways"}, {"direction": None}, {"x": 100, "y": 900, "direction": "down"},
                     {"x": "a", "y": 1}, {"x": 5}, {"magnitude": "big"}, {"magnitude": None},
                     {"magnitude_in_pixels": None, "magnitude": 5}, {"magnitude": 0}, {"magnitude": 0.4},
                     {"magnitude": 2.5}, {"direction": 5}):
            out.append([name, args])
    for name in ("type", "type_text_at"):
        for args in ({"text": "hello"}, {"text": "hi \"there\"\n", "x": 10, "y": 20, "press_enter": True},
                     {"text": "", "clear_before_typing": True}, {"text": "x", "clear_before_typing": 1,
                     "press_enter": 0}, {}, {"text": 5}, {"x": "a", "y": 1, "text": "x"}, {"x": 1, "text": "y"},
                     {"text": "a" * 4500}, {"text": "é" * 2001}, {"press_enter": "yes"}):
            out.append([name, args])
    for name in ("press_key", "key_down", "key_up"):
        for args in ({"key": "Enter"}, {"key": "Delete"}, {"key": "Control_L"}, {"key": "nope"}, {"key": 5},
                     {"key": None}, {}, {"key": " "}, {"key": ""}):
            out.append([name, args])
    for name in ("hotkey", "key_combination"):
        for args in ({"keys": "control+c"}, {"keys": ["Control_L", "Shift_L", "t"]}, {"keys": "cmd++"},
                     {"keys": "a+nope"}, {"keys": [1, "c"]}, {"keys": []}, {"keys": ""}, {"keys": None}, {},
                     {"keys": ["Delete"]}, {"keys": "Meta_L+Alt_R+Delete"}, {"keys": {"a": 1}}):
            out.append([name, args])
    for name in ("wait", "wait_5_seconds"):
        for args in ({}, {"seconds": 2}, {"seconds": 0.0005}, {"seconds": 0.0015}, {"seconds": 0.0025},
                     {"seconds": 99}, {"seconds": -3}, {"seconds": "2"}, {"seconds": None}, {"seconds": True},
                     {"seconds": 2.5}):
            out.append([name, args])
    for name in ("mouse_down", "mouse_up"):
        for args in ({}, {"button": "RIGHT"}, {"button": "x1"}, {"x": 5, "y": 6}, {"x": 5}, {"x": "a", "y": 1},
                     {"button": None}, {"button": "middle", "x": 999, "y": 0}):
            out.append([name, args])
    for name, args in [("long_press", pt), ("long_press", {}), ("navigate", {"url": "https://x.test/a b"}),
                       ("navigate", {"url": 5}), ("open_app", {"app_name": "Safari"}), ("open_app", {}),
                       ("go_back", {}), ("search", {"query": "x", "intent": "find"}), ("unknown_thing", None),
                       ("", {}), ("  ", {"intent": " "})]:
        out.append([name, args])
    safety = [{"decision": "blocked", "explanation": "Payment page"}, {"decision": "BLOCKED"},
              {"decision": "require_confirmation", "explanation": "  Sends an email\n now "},
              {"decision": "require_confirmation"}, {"decision": "allowed"}, {"decision": None, "explanation": 0},
              {"explanation": "none"}, "blocked"]
    for s in safety:
        out.append(["click", {"x": 5, "y": 5, "safety_decision": s}])
        out.append(["type_text_at", {"text": "a", "safety_decision": s}])
    return out


def actions():
    rows = []
    for name, args in action_cases():
        for w, h in ((1280, 800), (1, 1), (3024, 1964)):
            row = {"name": name, "args": jsonable(args), "width": w, "height": h}
            for p in PLATFORMS:
                row[p] = on(p, cu.action_to_lines, name, args, width=w, height=h)
            if isinstance(args, dict) and "safety_decision" in args:
                row["no_confirmation_block"] = on("macos", cu.action_to_lines, name, args, width=w, height=h,
                                                  require_confirmation_blocks=False)
            rows.append(row)
    return rows


MSGS = {
    "su": [["system", "SYSTEM"], ["user", "Task: open a tab"]],
    "full": [["system", "A"], ["system", ""], ["system", "B"], ["user", "u1"], ["assistant", "a1"], ["user", "u2"]],
    "ends_model": [["system", "S"], ["user", "u"], ["assistant", "a"]],
    "system_only": [["system", "S"]],
    "none": [],
}


def payloads():
    rows = []
    for mk, msgs in MSGS.items():
        for images in (0, 1, 2):
            for tools in (0, 2):
                for opts in ({}, {"excluded_predefined_functions": ["open_web_browser", "navigate"],
                                  "enable_prompt_injection_detection": True, "thinking_level": "low",
                                  "max_tokens": 64, "environment": "ENVIRONMENT_BROWSER"},
                             {"enable_prompt_injection_detection": False, "thinking_level": ""}):
                    body = cu.build_payload([Message(r, c) for r, c in msgs], FRAMES[:images], tools=TOOLS[:tools],
                                            **opts)
                    rows.append({"messages": mk, "images": images, "tools": tools, "options": opts, "body": body,
                                 "body_text": json.dumps(body, ensure_ascii=False, separators=(",", ":"),
                                                         allow_nan=False)})
    return rows


# --------------------------------------------------------------------------- streams over a fake transport


class Recorder:
    def __init__(self, responses):
        self.responses = responses
        self.requests = []

    def handler(self, request):
        self.requests.append({"method": request.method, "url": str(request.url),
                              "headers": {k.lower(): v for k, v in request.headers.items()
                                          if k.lower() in ("x-goog-api-key", "content-type")},
                              "body": json.loads(request.content),
                              "body_text": request.content.decode()})
        spec = self.responses[min(len(self.requests) - 1, len(self.responses) - 1)]
        return httpx.Response(spec["status"], headers={"content-type": spec.get("ctype", "text/event-stream")},
                              content=spec["body"].encode())


REAL_CLIENT = httpx.AsyncClient


def install(rec):
    def factory(*args, **kw):
        kw.pop("transport", None)
        return REAL_CLIENT(*args, transport=httpx.MockTransport(rec.handler), **kw)

    httpx.AsyncClient = factory
    _http._clients.clear()


def sse(*events):
    return {"status": 200, "body": "".join(f"data: {json.dumps(e)}\n\n" for e in events)}


def fc(name, args=None, key="functionCall"):
    call = {"name": name}
    if args is not None:
        call["args"] = args
    return {key: call}


def cand(*parts):
    return {"candidates": [{"content": {"role": "model", "parts": list(parts)}}]}


def stream_cases():
    ok = [sse(cand(fc("click_at", {"x": 500, "y": 500})),
              {"usageMetadata": {"promptTokenCount": 1200, "candidatesTokenCount": 30}})]
    bad400 = {"status": 400, "ctype": "application/json",
              "body": json.dumps({"error": {"code": 400, "message": "thinking_level is not supported",
                                            "status": "INVALID_ARGUMENT"}})}
    cases = [
        {"responses": ok},
        {"responses": ok, "images": 1},
        {"responses": ok, "images": 2, "messages": "full", "tools": 2},
        {"responses": ok, "messages": "none"},
        {"responses": [sse(cand({"text": "Let me "}, {"text": "look.\nThen "}),
                           cand({"text": "click"}, fc("type_text_at", {"x": 1, "y": 2, "text": "hi",
                                                                       "press_enter": True})),
                           cand({"text": " done\n"}), cand({"text": "  "}))]},
        {"responses": [sse(cand({"text": "thinking", "thought": True}, {"text": "visible"}))]},
        {"responses": [sse(cand(fc("scroll_document", {"direction": "down"}, key="function_call")))]},
        {"responses": [sse(cand({"functionCall": {}, "function_call": {"name": "wait_5_seconds"}}))]},
        {"responses": [sse(cand(fc("navigate", {"url": "https://a.test"}), fc("key_combination",
                                                                                {"keys": "control+l"}))),
                       ], "images": 1},
        {"responses": [sse({"error": {"code": 429, "status": "RESOURCE_EXHAUSTED"}})]},
        {"responses": [sse({"error": {"code": 500}})]},
        {"responses": [sse({"error": {}})]},
        {"responses": [sse({"error": "flat"})]},
        {"responses": [sse(cand({"text": "a"}), {"error": {"status": "X"}})]},
        {"responses": [sse({"candidates": None})]},
        {"responses": [sse({"candidates": [{"content": None}]})]},
        {"responses": [sse({"candidates": [{}]}, {"candidates": [{"content": {}}]})]},
        {"responses": [sse({"candidates": ["x"]})]},
        {"responses": [sse({"candidates": [{"content": {"parts": [5]}}]})]},
        {"responses": [sse({"usageMetadata": {"promptTokenCount": None, "candidatesTokenCount": 7}})]},
        {"responses": [sse({"usageMetadata": "n/a"}, cand(fc("click", {"x": 1, "y": 1})))]},
        {"responses": [bad400, sse(cand(fc("click", {"x": 1, "y": 1})))], "second_turn": True},
        {"responses": [bad400, sse(cand({"text": "  "}))], "second_turn": True},
        {"responses": [bad400, bad400]},
        {"responses": [bad400], "thinking": None},
        {"responses": [{"status": 500, "ctype": "application/json", "body": "{\"error\": \"boom\"}"}]},
        {"responses": ok, "key": None},
        {"responses": ok, "key": ""},
        {"responses": ok, "model": "models/gemini-3-flash-preview"},
        {"responses": ok, "model": "gemini-2.5-flash"},
        {"responses": ok, "model": "", "base_url": "https://gw.test/v1beta///"},
        {"responses": [sse(cand(fc("click_at", {"x": 1, "y": 1, "safety_decision": {
            "decision": "require_confirmation", "explanation": "Buys"}})))], "no_block": True},
    ]
    return cases


def run_stream(case):
    rec = Recorder(case["responses"])
    install(rec)
    kw = {}
    if "thinking" in case:
        kw["thinking_level"] = case["thinking"]
    if case.get("no_block"):
        kw["require_confirmation_blocks"] = False
    p = cu.GeminiComputerUseProvider(case.get("model", cu.DEFAULT_MODEL), api_key=case.get("key", KEY),
                                     base_url=case.get("base_url", cu.DEFAULT_BASE_URL), **kw)
    info = {"name": p.name, "model": p.model, "base_url": p.base_url, "thinking_level": p.thinking_level}
    turns = []
    for _ in range(2 if case.get("second_turn") else 1):
        out, error = [], None

        async def go():
            async for line in p.stream([Message(r, c) for r, c in MSGS[case.get("messages", "su")]],
                                       images=FRAMES[: case.get("images", 0)], tools=TOOLS[: case.get("tools", 0)]):
                out.append(line)

        try:
            asyncio.run(go())
        except Exception as e:  # noqa: BLE001
            error = {"type": type(e).__name__, "message": str(e)}
        turns.append({"yielded": out, "error": error, "input_tokens": p.timing.input_tokens,
                      "output_tokens": p.timing.output_tokens, "done": p.timing.done_at is not None,
                      "thinking_level_after": p.thinking_level})
    return {"case": {k: v for k, v in case.items() if k != "responses"}, "responses": case["responses"],
            "provider": info, "turns": turns, "requests": rec.requests}


def main():
    data = {"helpers": helpers(), "actions": actions(), "payloads": payloads(),
            "streams": [run_stream(c) for c in stream_cases()],
            "constants": {"DEFAULT_MODEL": cu.DEFAULT_MODEL, "DEFAULT_BASE_URL": cu.DEFAULT_BASE_URL,
                          "DEFAULT_ENVIRONMENT": cu.DEFAULT_ENVIRONMENT, "aliases": cu._GEMINI_KEY_ALIASES}}
    OUT.write_text(json.dumps(data, indent=1, ensure_ascii=False) + "\n")
    print(len(data["actions"]), "actions,", len(data["payloads"]), "payloads,", len(data["streams"]), "streams ->",
          OUT)


main()
