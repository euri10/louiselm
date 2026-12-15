"""Synthetic ACP peer. Session IDs identify the real process that created them.

Codex ACP 2.14.0, isolated acp-proxy trace (louiselm-delegated-sessions-oom-buyht):
connections/1734fb3f-689d-4014-9a3c-e4d299b5410b.jsonl advertised sessionCapabilities.close = {}.
sessions/01a2784e-98b1-7972-9ebc-9f17419c595c/log.jsonl recorded session/close
with sessionId and an empty object reply, then the sibling continued. The
permission interleaving and replay timing below are deliberately synthetic.
"""

import json
import os
import sys


def send(**message):
    print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)


def chunk(session_id, text):
    send(method="session/update", params={
        "sessionId": session_id,
        "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}},
    })


initialized = False
created = 0
pending = {}
cancelling = set()
closed = []
with open(sys.argv[1], "a", encoding="ascii") as processes:
    print(os.getpid(), file=processes)

for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    params = request.get("params", {})
    session = params.get("sessionId")
    if method == "initialize":
        assert not initialized
        initialized = True
        send(id=request["id"], result={
            "protocolVersion": 1,
            "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"close": {}}},
        })
    elif method == "session/new":
        created += 1
        send(id=request["id"], result={"sessionId": f"{os.getpid()}-{created}"})
    elif method == "session/load":
        chunk(session, f"history from {os.getpid()}")
        send(id=request["id"], result={})
    elif method == "session/prompt":
        pending[session] = request["id"]
        chunk(session, params["prompt"][0]["text"])
        send(id=f"ask:{session}", method="session/request_permission", params={
            "sessionId": session,
            "toolCall": {"toolCallId": "tool", "kind": "execute", "title": "Synthetic action"},
            "options": [{"optionId": "allow", "kind": "allow_once", "name": "Allow"}],
        })
    elif method == "session/cancel":
        cancelling.add(session)
    elif method == "session/close":
        closed.append(session)
        send(id=request["id"], result={})
    elif method is None:
        session = request["id"].split(":", 1)[1]
        outcome = request["result"]["outcome"]
        if outcome["outcome"] == "cancelled":
            # Complete only after both session/cancel and the matching permission reply.
            cancelling.remove(session)
            send(id=pending.pop(session), result={"stopReason": "cancelled"})
        else:
            assert outcome == {"outcome": "selected", "optionId": "allow"}
            chunk(session, " after closing " + ",".join(closed) if closed else " done")
            send(id=pending.pop(session), result={"stopReason": "end_turn"})
    elif "id" in request:
        send(id=request["id"], error={"code": -32601, "message": "method not found"})
