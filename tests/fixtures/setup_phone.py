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
grant = folder / "grant"
revision_file = folder / "revision"
revision = int(revision_file.read_text()) if revision_file.exists() else 0
# A test may retain several roots, as (path, id) pairs.
retained = folder / "roots.json"
roots = json.loads(retained.read_text()) if retained.exists() else []


def values(name):
    return [args[i + 1] for i, arg in enumerate(args) if arg == "--" + name]


with (folder / "calls").open("a") as out:
    print(command, file=out)
if (folder / "fault").exists():
    print("█▀▀▀█ 04713926", file=sys.stderr)
    sys.exit(1)
if command == "status":
    phones = [dict(device_id=device, device_name="Pocket", paired_at_ms=1735031100000,
                   last_delivery_at_ms=None)] if not (folder / "forgotten").exists() else []
    print(json.dumps(dict(devices=phones, paired_device_count=len(phones),
                          network=dict(receiver_url="https://laptop.example:7391", phone_reachable=True))))
    sys.exit()
if command == "pair":
    print((" " * 13 + "\n") * 2 + ("    █▀▀▀█    \n") * 3 + (" " * 13 + "\n") * 2, end="")
    sys.exit()
if command == "project-offer":
    path = values("path")[0]
    if (folder / "unsupported-review").exists():
        sys.exit(2)
    offered = folder / "offered"
    review = ("11" if offered.exists() else "22") * 32
    confirm = values("confirm")
    choices = [dict(folder=str(Path(path).parent), offered=offered.exists(), review=review)]
    if confirm:
        assert confirm == [review]
        if offered.exists():
            assert offered.read_text() == path
            offered.unlink()
        else:
            offered.write_text(path)
        choices = []
    if (folder / "foreign-review").exists():
        path += "/child"
    if (folder / "invalid-review").exists():
        choices[0]["review"] = "bad"
    print(json.dumps(dict(v=1, type="project_offer", path=path, confirmed=confirm[0] if confirm else "", choices=choices)))
    sys.exit()
if command == "project-roots":
    print(json.dumps(dict(v=1, type="project_roots", roots=[dict(id=i, path=p) for p, i in roots],
                          next_after="")))
    sys.exit()
if command == "register-root":
    roots.append([values("path")[0], f"{0xa0 + len(roots):032x}"])
    retained.write_text(json.dumps(roots))
    print(json.dumps(dict(v=1, type="root_registered", root_id=roots[-1][1])))
    sys.exit()
assert args[args.index("--device-id") + 1] == device
reply = dict(v=2, device_id=device)
if command == "inspect-grant":
    if not grant.exists():
        sys.exit("louiselm-capture: invalid command: phone-control request refused: revoked")
    reply.update(type="grant_inspection", grant_id=f"{revision:032x}", grant_revision=revision, scope=json.loads(grant.read_text()),
                 receiver_identity="66"*32, scope_approved=True, project_confirmations_valid=True,
                 scope_digest="77"*32, **keys)
elif command in ("start", "inspect"):
    deadline = folder / "deadline"
    if command == "start":
        lifetime = 3000 if (folder / "short").exists() else 120000
        if (folder / "expired").exists():
            lifetime = 0
        deadline.write_text(str(int(time.time()*1000) + lifetime))
    reply.update(type="enrollment_started" if command == "start" else "enrollment_inspection",
                 enrollment_id=offer, expires_at_ms=int(deadline.read_text()))
    if command == "inspect":
        reply.update(matching_code="04713926", **keys)
        if (folder / "foreign").exists():
            reply["enrollment_id"] = "33" * 16
        if (folder / "waiting").exists():
            reply.update(enrolled_key="", read_key="", matching_code=None)
elif command == "approve":
    for name, value in dict(enrollment_id=offer, **keys).items():
        assert values(name.replace("_", "-")) == [value]
    known = dict(roots)
    # Every folder must keep the identity it already had.
    assert values("project-root-id") == [known[path] for path in values("project")]
    if (folder / "reject").exists():
        sys.exit(1)
    revision += 1
    revision_file.write_text(str(revision))
    grant.write_text(json.dumps(dict(projects=values("project"), agents=values("agent"), groups=values("group"))))
    if (folder / "lost").exists():
        sys.exit(1)
    reply.update(type="enrollment_approved", grant_id=f"{revision:032x}", grant_revision=revision, project_root_ids=["88"*16])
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
