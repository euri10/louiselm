"""Scripted Agents for the README pictures. Names are real, all data is invented."""
import json
from pathlib import Path
import sys

name = sys.argv[1]
used = {"codex": 96, "claude": 12}[name]
page = Path.cwd() / "checkout.js"
old = "button.onclick = () => placeOrder();\n"
new = "button.onclick = () => {\n  button.disabled = true;\n  placeOrder();\n};\n"
prompt = None


def send(**fields):
    print(json.dumps({"jsonrpc": "2.0", **fields}), flush=True)


def update(**fields):
    send(method="session/update", params={"sessionId": name, "update": fields})


for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    if method == "initialize":
        send(id=msg["id"], result={"protocolVersion": 1, "agentCapabilities": {
            "quota": {}, "sessionCapabilities": {"close": {}}}})
    elif method == "session/new":
        send(id=msg["id"], result={"sessionId": "demo", "configOptions": [{
            "id": "model", "category": "model", "name": "Model", "type": "select",
            "currentValue": "demo", "options": [{"value": "demo", "name": "Demo Model"}],
        }]})
        name = "demo"
    elif method == "quota/status":
        send(id=msg["id"], result={"pools": [{"poolId": "plan", "meters": [
            {"meterId": "weekly", "usedPercent": used, "window": "P7D"}]}]})
    elif method == "session/prompt":
        prompt = msg["id"]
        update(sessionUpdate="usage_update", used=480, size=8000)
        send(id="edit", method="session/request_permission", params={
            "sessionId": name,
            "toolCall": {"toolCallId": "edit", "kind": "edit", "title": "Edit checkout.js",
                         "rawInput": {"path": str(page)}, "locations": [{"path": str(page)}],
                         "content": [{"type": "diff", "path": str(page), "oldText": old, "newText": new}]},
            "options": [
                {"optionId": "once", "kind": "allow_once", "name": "Allow once"},
                {"optionId": "no", "kind": "reject_once", "name": "Reject"},
            ],
        })
    elif method is None and msg.get("id") == "edit":
        assert msg["result"]["outcome"] == {"outcome": "selected", "optionId": "once"}
        update(sessionUpdate="agent_message_chunk", content={
            "type": "text", "text": "The button now switches off after the first click."})
        send(id=prompt, result={"stopReason": "end_turn"})
    elif "id" in msg:
        send(id=msg["id"], result={})
