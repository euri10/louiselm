"""Synthetic checkout story. The editor owns the Sessions and all decisions."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys

project = Path.cwd()
control = Path(__file__).resolve().parents[2] / "scripts/session-control"
runtime = Path(os.environ["XDG_RUNTIME_DIR"])
fix = "Added a check that stops a second order while the first is pending."
tests = "Two clicks now place one order. 12 tests passed."


def cue(name):
    """Hold the turn until the driver releases this point in the story."""
    with socket.socket(socket.AF_UNIX) as channel:
        channel.connect(str(runtime / "cues"))
        channel.sendall(name.encode())
        channel.shutdown(socket.SHUT_WR)
        if channel.recv(1) != b"+":
            raise EOFError(name)


def request(*args, manifest=None):
    rows = subprocess.check_output(
        [control, *args], input=json.dumps(manifest), text=True, timeout=15,
        env={**os.environ, "NVIM": str(runtime / "editor")},
    )
    return [json.loads(row) for row in rows.splitlines()]


def send(**fields):
    print(json.dumps({"jsonrpc": "2.0", **fields}), flush=True)


def say(session, text):
    send(method="session/update", params={
        "sessionId": session,
        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}},
    })


def tool(status):
    send(method="session/update", params={
        "sessionId": "b",
        "update": {"sessionUpdate": "tool_call" if status == "in_progress" else "tool_call_update",
                   "toolCallId": "checkout", "status": status, "title": "npm test -- checkout",
                   "content": []},
    })


def coordinate(session):
    receipts = request("batch", "-", manifest={
        "agent": "demo", "cwd": str(project), "timeout_ms": False, "coordination": {"acp_session_id": session},
        "tasks": [
            {"id": "fix", "name": "Fix", "issue": "checkout", "scope": "Order form",
             "prompt": "Stop a second order while the first is pending."},
            {"id": "tests", "name": "Tests", "issue": "checkout", "scope": "Checkout tests",
             "prompt": "Check that two clicks place one order."},
        ],
    })
    assert [row["phase"] for row in receipts] == ["pending", "pending"]
    cue("assigned")
    say(session, "I started two Sessions. Fix will block repeat clicks. Tests will count the orders.")
    cue("review")
    for name, local, report in [("fix", "session-2", fix), ("tests", "session-3", tests)]:
        row, = request("inspect", name, "--result")
        assert row["session_id"] == local and row["phase"] == "completed"
        assert row["live"]["coordination"]["coordinator"] == "demo/" + session
        assert row["result"]["text"] == report
    say(session, "\n\nReviewed both results. Two clicks now place one order.")


# The two delegated Sessions share one ACP process. Only the parent is dedicated.
ids = iter(["checkout"] if os.environ.get("LOUISELM_SESSION_HANDLE") else ["a", "b"])
workers = {}
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    params = msg.get("params", {})
    sid = params.get("sessionId")
    if method == "initialize":
        send(id=msg["id"], result={"protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"close": {}}}})
    elif method == "session/new":
        send(id=msg["id"], result={"sessionId": next(ids), "configOptions": [{
            "id": "model", "category": "model", "name": "Model", "type": "select",
            "currentValue": "demo", "options": [{"value": "demo", "name": "Demo Model"}],
        }]})
    elif method == "session/prompt":
        send(method="session/update", params={
            "sessionId": sid,
            "update": {"sessionUpdate": "usage_update", "used": {"checkout": 640, "a": 320, "b": 480}[sid],
                       "size": 8000},
        })
        if sid == "checkout":
            assert params["prompt"][0]["text"] == (
                "Double clicks place two orders. Fix and test."
            )
            coordinate(sid)
            send(id=msg["id"], result={"stopReason": "end_turn"})
        else:
            expected = {"a": "Stop a second order", "b": "Check that two clicks"}
            assert params["prompt"][0]["text"].startswith(expected[sid])
            workers[sid] = msg["id"]
            if len(workers) == 2:
                cue("workers")
                say("a", fix)
                send(id=workers.pop("a"), result={"stopReason": "end_turn"})
                send(id="test", method="session/request_permission", params={
                    "sessionId": "b",
                    "toolCall": {"toolCallId": "checkout", "kind": "execute", "title": "npm test -- checkout",
                                 "rawInput": {"command": "npm test -- checkout"}},
                    "options": [
                        {"optionId": "once", "kind": "allow_once", "name": "Allow once"},
                        {"optionId": "no", "kind": "reject_once", "name": "Reject"},
                    ],
                })
    elif method is None:
        selected = msg == {"jsonrpc": "2.0", "id": "test", "result": {
            "outcome": {"outcome": "selected", "optionId": "once"},
        }}
        with (runtime / "answers").open("a") as replies:
            print("once" if selected else "unexpected", file=replies)
        assert selected
        tool("in_progress")
        tool("completed")
        say("b", tests)
        send(id=workers.pop("b"), result={"stopReason": "end_turn"})
    elif method == "session/close":
        send(id=msg["id"], result={})
