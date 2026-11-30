#!/usr/bin/env python3
"""Fail Answer's owner acceptance report while forwarding all other native calls."""

import json
import os
from pathlib import Path
import socket
import subprocess
import sys

capture, marker, fault, port, *args = sys.argv[1:]
if args != ["phone-control", "owner-journal"]:
    os.execv(capture, [capture, *args])

payload = sys.stdin.buffer.read()
request = json.loads(payload)
is_answer = request.get("identity", {}).get("action") == 4
if fault == "unknown" and is_answer and request.get("type") == "report" and "accepted" in request.get("outcome", {}):
    with Path(marker).open("a", encoding="utf-8") as evidence:
        evidence.write("accepted report refused\n")
    sys.exit(1)

result = subprocess.run([capture, *args], input=payload, capture_output=True, check=False)
if is_answer and request.get("type") == "begin" and result.returncode == 0:
    if json.loads(result.stdout).get("type") == "begun":
        with Path(marker).open("a", encoding="utf-8") as evidence:
            evidence.write("owner identity begun\n")
        if fault == "cutoff":
            with socket.create_connection(("127.0.0.1", int(port)), timeout=20) as control:
                control.sendall(b"cutoff\n")
                if control.makefile("rb").readline() != b"revoked\n":
                    raise RuntimeError("fixture cutoff did not complete")
            with Path(marker).open("a", encoding="utf-8") as evidence:
                evidence.write("cutoff completed\n")
sys.stdout.buffer.write(result.stdout)
sys.stderr.buffer.write(result.stderr)
sys.exit(result.returncode)
