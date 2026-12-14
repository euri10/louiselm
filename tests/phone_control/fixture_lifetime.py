"""Exercise the phone controller with real mock Agents and a private inherited flock."""

import ctypes
import fcntl
import json
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import tempfile


def children(pid):
    return [int(p) for p in Path(f"/proc/{pid}/task/{pid}/children").read_text().split()]


def running_mocks(controller, lock):
    mocks = []
    for pid in children(controller.pid):
        proc = Path(f"/proc/{pid}")
        try:
            command = (proc / "cmdline").read_bytes()
        except FileNotFoundError:  # short-lived recording helper
            continue
        if b"louiselm.dev.mock_agent" in command:
            assert any(fd.resolve() == lock for fd in (proc / "fd").iterdir())
            mocks.append(pid)
    assert len(mocks) == 2, mocks
    with lock.open() as contender:
        try:
            fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            pass
        else:
            raise AssertionError("inherited lock already free")
    return mocks


def check_exit(mode, mocks, lock):
    # On orderly disposal the controller itself must have waited for both.
    adopted = set(children(os.getpid()))
    assert adopted.intersection(mocks) == (set(mocks) if mode == "kill" else set()), adopted
    # A final sqlite3 recording helper can also inherit the descriptor.
    for pid in adopted:
        fd = os.pidfd_open(pid)
        try:
            assert select.select([fd], [], [], 5)[0], f"child {pid} survived controller"
        finally:
            os.close(fd)
        _, status = os.waitpid(pid, 0)
        if pid in mocks:
            assert status == 0, (pid, status)
    with lock.open() as next_test:
        fcntl.flock(next_test, fcntl.LOCK_EX | fcntl.LOCK_NB)


def exercise(nvim, mode, home):
    root = Path.cwd()
    workflow = home / "louiselm/workflow"
    workflow.mkdir(parents=True)
    (workflow / "operator-capability").write_text("00112233-4455-6677-8899-aabbccddeeff")
    lock = home / "suite.lock"
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(workflow / "phone-control.sock"))
        server.listen()
        server.settimeout(15)
        with lock.open("w") as inherited:
            fcntl.flock(inherited, fcntl.LOCK_EX)
            controller = subprocess.Popen(
                [nvim, "--headless", "--noplugin", "-u", "NONE", "-l",
                 root / "tests/fixtures/phone_control_headless.lua"],
                start_new_session=True, pass_fds=(inherited.fileno(),),
                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                env=dict(HOME=home, PATH="/usr/bin:/bin", LANG="C.UTF-8",
                         LOUISELM_CAPTURE_STATE_DIR=home, LOUISELM_TEST_CAPTURE="/bin/false",
                         LOUISELM_TEST_PROJECT=root, LOUISELM_TEST_USAGE=home / "usage"),
            )
        try:
            with server.accept()[0] as peer:
                peer.settimeout(10)
                assert peer.makefile("rb").readline()
                peer.sendall(b'{"v":1,"type":"attached","controller_id":"11111111111111111111111111111111"}\n')
                assert select.select([controller.stdout], [], [], 15)[0], "no controller report"
                report = json.loads(controller.stdout.readline())
                assert report["subject_id"] != report["other_subject_id"]
                mocks = running_mocks(controller, lock)
                if mode == "kill":
                    # The archived voice ChildGuard kills on success and on unwind.
                    controller.kill()
                elif mode == "stop":
                    controller.stdin.write(b"stop\n")
                controller.stdin.close()
                assert controller.wait(timeout=10) == (-signal.SIGKILL if mode == "kill" else 0)

                check_exit(mode, mocks, lock)
        finally:
            controller.kill()
            controller.wait()
            # Only our own unreaped children can appear here, including on failure.
            for pid in children(os.getpid()):
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)


# Adopt orphaned mocks here, even under a runner that never reaps grandchildren.
PR_SET_CHILD_SUBREAPER = 36
assert ctypes.CDLL(None).prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) == 0
with tempfile.TemporaryDirectory() as directory:
    exercise(sys.argv[1], sys.argv[2], Path(directory))
