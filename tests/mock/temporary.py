"""Offline Codex ACP peer. Only record method names and synthetic startup metadata."""

import json
import sys

ledger, mode = sys.argv[1:]
turns = 0
with open(ledger, "a", encoding="utf-8", buffering=1) as log:
    for line in sys.stdin:
        request = json.loads(line)
        method = request["method"]
        params = request.get("params", {})
        meta = params.get("_meta") if method in ("session/new", "session/load") else None
        log.write(json.dumps([method, meta]) + "\n")
        reply = {"jsonrpc": "2.0", "id": request["id"]}
        if method == "initialize":
            # ACP 2.18.0, ~/.local/state/acp-llm-adapter/proxy/connections/
            # 2b4b91ec-d0fd-461d-aac7-0ddb353de58c.jsonl, Session
            # 01a2b34f-c80e-7503-ae46-e88c42877b4c. Only initialize shape
            # and initialize -> new order observed. Negative cases are synthetic.
            caps = {"loadSession": True, "sessionCapabilities": {}}
            if mode != "old":
                value = {"null": None, "array": [], "bool": True, "future": {"v": 2}}.get(mode, {})
                caps["sessionCapabilities"]["_meta"] = {"ephemeral": value}
            reply["result"] = {"protocolVersion": 1, "agentCapabilities": caps}
        elif method == "session/new":
            if mode == "reject":
                reply["error"] = {"code": -32600, "message": "temporary start rejected"}
            elif mode == "auth":
                reply["error"] = {"code": -32000, "message": "Authentication required"}
            else:
                temporary = mode != "old" and meta.get("codex", {}).get("ephemeral") is True
                session = "one-off" if temporary else "saved"
                reply["result"] = {"sessionId": session}
        elif method == "session/load":
            session = params["sessionId"]
            if session == "saved":
                reply["result"] = {}
            else:
                reply["error"] = {"code": -32002, "message": "Resource not found"}
        elif method == "session/prompt" and params["sessionId"] == session:
            turns += 1
            reply["result"] = {"stopReason": "end_turn", "turns": turns}
        else:
            reply["error"] = {"code": -32601, "message": "unexpected method"}
        print(json.dumps(reply), flush=True)
