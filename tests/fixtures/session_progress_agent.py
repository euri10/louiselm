"""Offline ACP peer for session-control. All event ordering is synthetic."""

import json
import os
from pathlib import Path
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
            if task == "lose reply":
                break
        pending = msg["id"]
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
        elif task == "permission":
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
        elif task in ("failure", "fatal"):
            send(id=pending, error={"code": -32003 if task == "failure" else -32000, "message": "synthetic refusal"})
            pending = None
            continue
        update("agent_message_chunk", content={"type": "text", "text": task + " answer"})
        send(id=pending, result={"stopReason": "end_turn"})
        pending = None
    elif method is None and msg["id"] == 99:
        send(id=pending, result={"stopReason": "end_turn"})
        pending = None
    elif method == "session/cancel" and pending is not None:
        wait_for("ack")
        send(id=pending, result={"stopReason": "cancelled"})
        pending = None
