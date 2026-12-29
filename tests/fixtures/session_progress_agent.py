"""Offline ACP peer for session-control. Synthetic content and identities."""

import json
import os
from pathlib import Path
import select
import sys
import time

session = f"synthetic-{os.getpid()}"
fixtures = Path(__file__).parent


def send(**message):
    print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)


def update(kind, **fields):
    send(method="session/update", params={
        "sessionId": session, "update": {"sessionUpdate": kind, **fields}
    })


def native(state):
    # Same extension as louiselm-gmcod, tests/session/api_spec.lua.
    update("session_info_update", _meta={
        "io.github.euri10.louiselm.sessionActivity": {"version": 1, "state": state}
    })


def wait_for(name):
    deadline = time.monotonic() + 20
    while not Path(name).exists():
        if time.monotonic() > deadline or os.getppid() == 1:
            raise TimeoutError(name)
        time.sleep(0.01)


# Synthetic Model choices with distinct ACP identities across worker processes.
choices = [{"id": "model", "category": "model", "name": "Model", "type": "select",
            "currentValue": "small", "options": [{"value": "small", "name": "Small"},
                                                 {"value": "sol", "name": "Sol"}]}]
pending = None
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    if method == "initialize":
        send(id=msg["id"], result={"protocolVersion": 1, "agentCapabilities": {}})
    elif method == "session/new":
        result = {"sessionId": session}
        if sys.argv[1:] == ["choices"]:
            result["configOptions"] = choices
        send(id=msg["id"], result=result)
    elif method == "session/set_config_option":
        assert msg["params"]["configId"] == "model" and msg["params"]["value"] == "sol"
        choices[0]["currentValue"] = "sol"
        send(id=msg["id"], result={"configOptions": choices})
    elif method == "session/prompt":
        assert pending is None and msg["params"]["sessionId"] == session
        task = msg["params"]["prompt"][0]["text"]
        if directory := os.getenv("LOUISELM_SYNTHETIC_COUNTS"):
            with (Path(directory) / session).open("a") as counts:
                print(msg["id"], file=counts)
            if task == "malformed":
                # Synthetic invalid result. A failure label cannot validate its stop reason.
                failure = {"id": "failure", "revision": 1, "severity": "error", "title": "Capacity unavailable"}
                send(id=msg["id"], result={"stopReason": 1, "_meta": {
                    "jetbrains": {"air": {"version": 1, "sessionFailure": failure}}
                }})
                continue
            if task == "new stop reason":
                # Synthetic: a reason that this LouiseLM version does not know.
                send(id=msg["id"], result={"stopReason": "future_reason"})
                continue
            if task == "lose reply":
                break
        pending = msg["id"]
        if task == "stream until stopped":
            # Keep sending chunks until the owner's cancellation arrives on stdin.
            while not select.select([sys.stdin], [], [], 0.01)[0]:
                update("agent_message_chunk", content={"type": "text", "text": "."})
            continue
        if task == "background limit":
            # Reduced sequence from 08:46–08:52 UTC on 2026-12-25 in
            # ~/.local/state/acp-llm-adapter/proxy/sessions/147e9534-7691-4a57-a4cb-952720d951f0/log.jsonl.
            # The preceding prompt and short reset interval are synthetic.
            send(id=pending, result={"stopReason": "end_turn"})
            pending = None
            native("running")
            update("agent_thought_chunk", content={"type": "text", "text": "working"})
            update("usage_update", used=10, size=100, _meta={"_claude/model": "mock"})
            update("usage_update", used=10, size=100, _meta={
                "_claude/model": "mock", "_claude/rateLimit": {
                    "status": "rejected", "rateLimitType": "five_hour",
                    "resetsAt": int(time.time()) + 3, "overageStatus": "rejected",
                    "overageDisabledReason": "out_of_credits", "isUsingOverage": False,
                }
            })
            for cycle in ("one", "two"):
                if cycle == "two":
                    native("running")
                update("usage_update", used=10, size=100, cost={"amount": 0, "currency": "USD"},
                       _meta={"_claude/model": "mock", "_claude/origin": {
                           "kind": "task-notification", "producer": "session-task", "runId": cycle}})
                native("idle")
            continue
        if task in ("busy", "quiet"):
            native("idle")
            if task == "busy":
                wait_for("go")
                update("agent_thought_chunk", content={"type": "text", "text": "PRIVATE thought"})
                update("agent_message_chunk", content={"type": "text", "text": "PRIVATE output"})
                for status in ("in_progress", "in_progress", "completed"):
                    update("tool_call_update", toolCallId="PRIVATE id", title="PRIVATE title",
                           rawInput={"key": "PRIVATE argument"}, status=status)
                native("requires_action")
            wait_for("finish")
        elif task == "cancel":
            continue
        elif task in ("permission", "permission report"):
            if task == "permission report":
                update("agent_message_chunk", content={"type": "text", "text": "checking "})
            send(id=99, method="session/request_permission", params={
                "sessionId": session, "toolCall": {"kind": "execute", "title": "PRIVATE",
                                                     "rawInput": {"command": ["synthetic"]}},
                "options": [{"optionId": "allow", "kind": "allow_once", "name": "Allow"},
                            {"optionId": "session", "kind": "allow_session", "name": "Session"}]
            })
            continue
        elif task in ("question", "plan_review"):
            # Captured shapes and provenance in tests/fixtures/grok_interactions.lua.
            name = "grok_ask_user_question" if task == "question" else "grok_exit_plan_mode"
            frame = json.loads((fixtures / (name + ".json")).read_text())
            frame["params"]["sessionId"] = session
            send(id=99, method=frame["method"], params=frame["params"])
            continue
        elif task == "limit":
            # Synthetic quota error as in tests/session/api_spec.lua, with a short reset.
            reset = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 2))
            send(id=pending, error={"code": -32003, "message": "synthetic limit", "data": {"resetsAt": reset}})
            pending = None
            continue
        elif task in ("failure", "fatal"):
            send(id=pending, error={"code": -32003 if task == "failure" else -32000, "message": "synthetic refusal"})
            pending = None
            continue
        update("agent_message_chunk", content={"type": "text", "text": task + " answer"})
        send(id=pending, result={"stopReason": "end_turn"})
        pending = None
    elif method is None and msg["id"] == 99:
        if task == "permission report":
            assert msg["result"]["outcome"] == {"outcome": "selected", "optionId": "allow"}
            update("agent_message_chunk", content={"type": "text", "text": "done"})
        send(id=pending, result={"stopReason": "end_turn"})
        pending = None
    elif method == "session/cancel" and pending is not None:
        if sys.argv[1:] != ["phone-stop"]:
            wait_for("ack")
        send(id=pending, result={"stopReason": "cancelled"})
        pending = None
