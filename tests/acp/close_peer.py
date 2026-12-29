"""Disposable close peer. Wire shapes follow tests/mock/shared_delegation.py.

The delays, missing capability and ignored signals are synthetic.
"""
import json
import signal
import sys
import time


def stop(*_):
    time.sleep(0.1)  # Make acknowledgement and process exit observably distinct.
    sys.exit(0)


mode, ledger = sys.argv[1:]
signal.alarm(10)
signal.signal(signal.SIGTERM, signal.SIG_IGN if mode == "silent" else stop)
for line in sys.stdin:
    request = json.loads(line)
    method = request["method"]
    session = request.get("params", {}).get("sessionId", "")
    with open(ledger, "a", encoding="ascii") as out:
        print((method + " " + session).strip(), file=out)
    result = {}
    if method == "initialize":
        caps = {"loadSession": True}
        if mode != "unsupported":
            caps["sessionCapabilities"] = {"close": {}}
        result = {"protocolVersion": 1, "agentCapabilities": caps}
    elif method == "session/close" and mode == "silent":
        time.sleep(8)
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
