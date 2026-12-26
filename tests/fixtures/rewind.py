"""Disposable ACP v1 peer. Only synthetic prompts enter the private test directory.

Live after-agent and replay before-user frames and order from
~/Pictures/louiselm-edit-resend/claude.txt, f9dda513-91cc-4a60-a136-17310f807f33,
and live codex.txt, 01a2b43d-1dbd-7df0-b82e-fcd2d1d38f47. Installed peers
advertised fork alone. Rewind opt-in, event before reply and refusals follow
the session-rewind contracts. Tools and adversarial sequences are synthetic.
"""
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
mode = sys.argv[2]
saved = root / "history"
turns = json.loads(saved.read_text()) if saved.exists() else ["Keep the orchard", "Plant pears", "Count trees"]


def send(**fields):
    print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)


def update(kind, session="garden", **fields):
    send(method="session/update", params=dict(sessionId=session, update=dict(sessionUpdate=kind, **fields)))


def chunk(kind, key, text):
    update(kind + "_chunk", messageId=key, content=dict(type="text", text=text))


def cursor(i, live=False):
    anchor = dict(type="agent_message", position="after", messageId=f"a{i-1}") if live else dict(
        type="user_message", position="before", messageId=f"u{i}")
    caps = {"fork": {}}
    if mode != "fork":
        caps["rewind"] = [] if mode == "malformed" else {}
    if mode == "wrong":
        anchor["messageId"] = "elsewhere"
    update("cursor_update", session="other" if mode == "foreign" else "garden",
           anchor=anchor, cursorId=(f"fresh {i}" if live and i < 3 else f"opaque {i}"), capabilities=caps)


def answer(i, text):
    for j in range(4):
        update("tool_call", toolCallId=f"tool-{i}-{j}", title=f"Survey {i}.{j}",
               status="completed", rawOutput=f"Plot {i}")
    chunk("agent_message", f"a{i}", "Done — " + text)


for line in sys.stdin:
    msg = json.loads(line)
    method, params = msg["method"], msg.get("params", {})
    if method == "initialize":
        caps = params["clientCapabilities"]["session"]
        assert caps["cursors"] == caps["rewind"] == {}
        send(id=msg["id"], result=dict(protocolVersion=1, agentCapabilities={"loadSession": True}))
    elif method == "session/load":
        assert params["sessionId"] == "garden"
        for i, text in enumerate(turns):
            if i and mode == "early":
                cursor(i)
            chunk("user_message", f"u{i}", text)
            if i and mode not in ("early", "missing"):
                cursor(i)
            if i and mode in ("revoked", "conflict"):
                update("cursor_update", cursorId=f"opaque {i}",
                       anchor=dict(type="user_message", position="before", messageId="u0"),
                       capabilities={"rewind": {}} if mode == "conflict" else {"fork": {}})
            if i and mode == "mixed":
                update("user_message_chunk", messageId=f"u{i}", content=dict(type="image"))
                chunk("user_message", f"u{i}", "extra")
                update("cursor_update", cursorId=f"extra {i}", capabilities={"rewind": {}},
                       anchor=dict(type="user_message", position="before", messageId=f"u{i}"))
            if mode != "adjacent" or i == len(turns) - 1:
                answer(i, text)
        update("cursor_update", cursorId="end", capabilities={"rewind": {}},
               anchor=dict(position="after", type="agent_message", messageId=f"a{len(turns)-1}"))
        send(id=msg["id"], result={})
    elif method == "session/rewind":
        assert params["sessionId"] == "garden"
        key = params["cursorId"]
        with (root / "requests").open("a") as log:
            print("rewind", key, file=log)
        if mode == "silent":
            continue
        if mode == "disconnect":
            break
        if mode == "reject":
            send(id=msg["id"], error=dict(code=-32602, message="expired"))
            continue
        if mode == "compact":
            update("compaction_update", compactionId="c", status="completed")
        if mode == "late":
            send(id=msg["id"], result={})
        if mode != "no_event":
            turns = turns[:int(key.split()[1])]
            saved.write_text(json.dumps(turns))
            for _ in range(2):
                update("session_rewound", cursorId="wrong" if mode == "mismatch" else key)
        if mode == "normal":
            update("tool_call_update", toolCallId="tool-2-1", title="Late tool", status="completed")
        send(id=msg["id"], result=[] if mode == "bad_reply" else {})
    elif method == "session/prompt":
        assert params["sessionId"] == "garden"
        text = params["prompt"][0]["text"]
        with (root / "requests").open("a") as log:
            print("prompt", text, file=log)
        if mode == "resend_error":
            send(id=msg["id"], error=dict(code=-32003, message="quota"))
            continue
        i = len(turns)
        cursor(i, True)
        turns.append(text)
        saved.write_text(json.dumps(turns))
        answer(i, text)
        send(id=msg["id"], result=dict(stopReason="end_turn", usage={"totalTokens": 30, "inputTokens": 20, "outputTokens": 10}))
    else:
        send(id=msg["id"], error=dict(code=-32601, message="unsupported"))
