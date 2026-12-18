"""Read confirmed agreements at a choice of work. Never execute trial text."""

import json
import subprocess
import sys


def require_text(record, *fields):
    for field in fields:
        if not isinstance(record.get(field), str) or not record[field].strip():
            raise ValueError(f"missing or invalid {field}")


def bound(row, field, target):
    value = row.get(field)
    if not isinstance(value, dict):
        raise ValueError(f"missing {field}")
    if value.get("target") != target:
        raise ValueError(f"wrong {field} target")
    return value


def check_decision(row, target, accepted):
    state = row["state"]
    if "equivalence" in row:
        if state != "accepted" or "decision" in row:
            raise ValueError("unexpected equivalence")
        proof = bound(row, "equivalence", target)
        if not accepted or accepted == target or proof.get("from") != accepted:
            raise ValueError("equivalence must be from a prior acceptance")
        require_text(proof, "experience", "meaning", "consequences")
    elif state in ("rework", "accepted"):
        decision = bound(row, "decision", target)
        if decision.get("choice") != state:
            raise ValueError("wrong decision choice")
        require_text(decision, "source", "observation")
        if state == "rework":
            require_text(decision, "expectation")
    elif "decision" in row:
        raise ValueError("unexpected decision")


def unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate field in Trial")
    return fields


def snapshots(bead, notes):
    if not isinstance(notes, str):
        raise ValueError("missing Trial")
    for line in notes.split("\n"):
        if not line.startswith("Trial "):
            continue
        try:
            row = json.loads(line[6:], object_pairs_hook=unique_fields)
        except json.JSONDecodeError as error:
            raise ValueError("invalid JSON in Trial") from error
        if not isinstance(row, dict) or row.get("bead") != bead:
            raise ValueError("wrong agreement owner")
        require_text(row, "goal", "example", "assumptions", "state", "next")
        if type(row.get("revision")) is not int or row["revision"] < 1:
            raise ValueError("invalid revision")
        yield row


def unchanged(before, after, fields):
    for field in fields:
        if before[field] != after[field]:
            raise ValueError(f"changed {field} under the same identity")


def current(bead, notes):
    """Check history before offering a result, including after closure or restart."""
    previous = accepted = rework = None
    seen = set()
    for row in snapshots(bead, notes):
        revision = row["revision"]
        if previous:
            if revision < previous["revision"]:
                raise ValueError("stale revision")
            if revision == previous["revision"]:
                unchanged(previous, row, ("goal", "example", "assumptions"))
            else:
                require_text(row, "change")
                # Feedback explains the revision. Consent cannot cross it.
                accepted = None

        state = row["state"]
        if state in ("waiting", "stopped", "replaced"):
            check_decision(row, None, accepted)
            if "result" in row or "evidence" in row:
                raise ValueError("unexpected result or evidence")
            if state == "waiting":
                require_text(row, "obstacle")
            else:
                require_text(row, "source", "change")
                accepted = None
            previous = row
            continue
        if state not in ("ready", "later", "rework", "accepted"):
            raise ValueError("unknown state")
        require_text(row, "result", "build", "setup", "start", "gaps")
        target = f"{bead}@{revision}/{row['result']}"
        require_text(bound(row, "evidence", target), "checks")
        if target in seen:
            if (previous.get("result") != row["result"]
                    or previous["state"] in ("rework", "accepted")):
                raise ValueError("stale result")
            unchanged(previous, row, ("build", "setup", "start"))
        seen.add(target)
        check_decision(row, target, accepted)
        if state == "later":
            require_text(row, "source")
        if state == "rework":
            rework = row["decision"]
            accepted = None
        elif rework:
            require_text(row, "change")
        if state == "accepted":
            accepted = target
            rework = None
        previous = row

    if previous is None:
        raise ValueError("missing Trial")
    if previous["state"] in ("accepted", "stopped", "replaced"):
        return None
    if rework and previous["state"] != "rework":
        previous["rework"] = rework
    return previous


def main():
    try:
        data = json.loads(subprocess.check_output(
            ["br", "list", "--label", "trial-agreement", "--status", "all",
             "--limit", "0", "--json"], timeout=30))
    except (OSError, subprocess.SubprocessError, ValueError):
        sys.exit("br list failed. Check tracker access and retry.")
    if (not isinstance(data, dict) or data.get("has_more") is not False
            or not isinstance(data.get("issues"), list)):
        sys.exit("Incomplete br list response")
    failed = False
    for issue in data["issues"]:
        if not isinstance(issue, dict) or not isinstance(issue.get("id"), str):
            sys.exit("Invalid br list issue")
        bead = issue["id"]
        try:
            row = current(bead, issue.get("notes"))
        except ValueError as error:
            print(f"{bead}: {error}. Review the Bead before offering a trial.", file=sys.stderr)
            failed = True
            continue
        if row is not None:
            print(json.dumps(row, ensure_ascii=False))
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
