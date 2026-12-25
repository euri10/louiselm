"""Private, synthetic CLI for the Neovim setup view. Never run a receiver."""
import json
from pathlib import Path
import sys
import time

folder = Path(sys.argv[1])
assert sys.argv[2] == "--require-interface=1"
args = sys.argv[3:]
command = args[1] if args[0] == "phone-control" else args[0]
device = "11111111-2222-4333-8444-555555555555"
offer = "11" * 16
keys = dict(enrolled_key="04" + "12" * 64, read_key="04" + "34" * 64)
scope = dict(projects=[str(Path.cwd())], agents=["codex"], groups=["read"])
grant = folder / "grant"
with (folder / "calls").open("a") as out:
    print(command, file=out)
if command == "status":
    phones = [dict(device_id=device, device_name="Pocket", paired_at_ms=1735031100000,
                   last_delivery_at_ms=None)] if not (folder / "forgotten").exists() else []
    print(json.dumps(dict(devices=phones, paired_device_count=len(phones),
                          network=dict(receiver_url="https://laptop.example:7391", phone_reachable=True))))
    sys.exit()
if command == "pair":
    print((" " * 13 + "\n") * 2 + ("    █▀▀▀█    \n") * 3 + (" " * 13 + "\n") * 2, end="")
    sys.exit()
if command == "project-roots":
    print(json.dumps(dict(v=1, type="project_roots", roots=[], next_after="")))
    sys.exit()
assert args[args.index("--device-id") + 1] == device
reply = dict(v=2, device_id=device)
if command == "inspect-grant":
    if not grant.exists():
        sys.exit("louiselm-capture: invalid command: phone-control request refused: revoked")
    reply.update(type="grant_inspection", grant_id="55"*16, grant_revision=1, scope=scope,
                 receiver_identity="66"*32, scope_approved=True, project_confirmations_valid=True,
                 scope_digest="77"*32, **keys)
elif command in ("start", "inspect"):
    deadline = folder / "deadline"
    if command == "start":
        deadline.write_text(str(int(time.time()*1000) + (0 if (folder / "expired").exists() else 120000)))
    reply.update(type="enrollment_started" if command == "start" else "enrollment_inspection",
                 enrollment_id=offer, expires_at_ms=int(deadline.read_text()))
    if command == "inspect":
        reply.update(matching_code="04713926", **keys)
        if (folder / "foreign").exists():
            reply["enrollment_id"] = "33" * 16
        if (folder / "waiting").exists():
            reply.update(enrolled_key="", read_key="", matching_code=None)
elif command == "approve":
    for name, value in (("enrollment-id",offer),("group","read"),("project",str(Path.cwd())),("agent","codex"),
                        ("enrolled-key",keys["enrolled_key"]),("read-key",keys["read_key"])):
        assert args[args.index("--"+name)+1] == value
    grant.touch()
    if (folder / "lost").exists():
        sys.exit(1)
    reply.update(type="enrollment_approved", grant_id="55"*16, grant_revision=1, project_root_ids=["88"*16])
elif command == "cancel":
    assert args[args.index("--enrollment-id")+1] == offer
    reply.update(type="enrollment_cancelled", enrollment_id=offer, refuse="--refuse" in args)
elif command == "disable":
    grant.unlink()
    reply.update(v=1, type="disabled")
elif command == "forget":
    (folder / "forgotten").touch()
    reply.update(v=1, type="forgotten")
else:
    raise ValueError("unexpected command")
print(json.dumps(reply))
