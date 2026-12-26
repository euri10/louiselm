#!/usr/bin/env python3
"""Controlled ACP peer for the isolated phone Answer acceptance fixture."""

import json
import os
from pathlib import Path
import sys

# The question is derived from the captured xAI frame documented in
# tests/mock/agent_spec.lua (Session 01a15350-f134-71f0-bd33-d506e3bb2f50:80).
# Initialization, cancellation and race order are controlled by this fixture.
root = Path(os.environ["LOUISELM_TEST_PROJECT"])
interaction = os.environ.get("LOUISELM_TEST_INTERACTION", "single")
plan = interaction == "plan"
name = "grok_exit_plan_mode.json" if plan else "grok_ask_user_question.json"
question = json.loads((root / "tests/fixtures" / name).read_text())
if interaction == "single":
    question["params"]["questions"] = question["params"]["questions"][:1]
if interaction == "interview":
    # Captured fields, with synthetic plan mode for partial outcomes.
    question["params"]["mode"] = "plan"
if interaction in ("permission_first", "permission_last"):
    # Synthetic permission and order. The displayed label differs from the ACP ID.
    options = [
        {"optionId": "allow-test", "kind": "allow_once", "name": "Allow once"},
        {"optionId": "deny-test", "kind": "reject_once", "name": "Reject"},
    ]
    if interaction == "permission_first":
        options.reverse()
    question = {"jsonrpc": "2.0", "method": "session/request_permission", "params": {
        "toolCall": {"kind": "execute", "title": "Run tests", "rawInput": {"command": ["synthetic"]}},
        "options": options,
    }}
question["params"]["sessionId"] = "mock-session-1"
question["params"]["toolCallId"] = "mock-interaction-1001"
question["id"] = 1001


def send(message):
    print(json.dumps(message, separators=(",", ":")), flush=True)


def reply(request_id, result):
    send({"jsonrpc": "2.0", "id": request_id, "result": result})


pending = None
with open(os.environ["LOUISELM_TEST_ACP_TRACE"], "w", encoding="utf-8", buffering=1) as trace:
    for line in sys.stdin:
        message = json.loads(line)
        trace.write(json.dumps(message, separators=(",", ":")) + "\n")
        method = message.get("method")
        if method == "initialize":
            reply(message["id"], {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}})
        elif method == "session/new":
            reply(message["id"], {"sessionId": "mock-session-1"})
        elif method == "session/prompt":
            if pending is not None:
                send({"jsonrpc": "2.0", "id": message["id"], "error": {"code": -32000, "message": "prompt already pending"}})
                continue
            pending = message["id"]
            send(question)
        elif method == "session/cancel" and pending is not None:
            reply(pending, {"stopReason": "cancelled"})
            pending = None
        elif method is None and message.get("id") == 1001 and pending is not None:
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": "mock-session-1", "update": {"sessionUpdate": "turn_done", "stopReason": "end_turn"}}})
            reply(pending, {"stopReason": "end_turn"})
            pending = None
