"""One synthetic ACP prompt against an immediate loopback failure, no payload logging."""
import http.server
import json
import subprocess
import threading


class Provider(http.server.BaseHTTPRequestHandler):
    attempts = 0

    def log_message(self, *_):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        Provider.attempts += 1
        self.send_response(502)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")


def request(sequence, method, params):
    frame = dict(jsonrpc="2.0", id=sequence, method=method, params=params)
    print(json.dumps(frame), file=agent.stdin, flush=True)
    for line in agent.stdout:
        reply = json.loads(line)
        if reply.get("id") == sequence:
            if "error" in reply:
                raise RuntimeError(method)
            return reply["result"]
    raise RuntimeError("ACP closed during " + method)


with http.server.HTTPServer(("127.0.0.1", 40773), Provider) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with subprocess.Popen(["/runtime/node", "/runtime/codex-acp.js"], text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as agent:
        air = {"version": 1, "capabilities": ["sessionFailure"]}
        request(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {
            "_meta": {"jetbrains": {"air": air}}}})
        session = request(2, "session/new", {"cwd": "/work", "mcpServers": []})
        result = request(3, "session/prompt", {
            "sessionId": session["sessionId"], "prompt": [{"type": "text", "text": "OK"}]})
        failure = result["_meta"]["jetbrains"]["air"]["sessionFailure"]
        print("attempts", Provider.attempts, "terminal_error", failure["severity"] == "error",
              "service", failure["category"] == "service")
        assert failure["severity"] == "error" and failure["category"] == "service"
        assert (result.get("usage") or {}).get("totalTokens") is None
        assert Provider.attempts == 1
