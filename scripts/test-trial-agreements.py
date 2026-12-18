"""Offline behavior of the ordinary Session's read-only Beads query."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

QUERY = Path(__file__).with_name("trial-agreements.py")
A, B = "demo-one", "demo-two"


def ready(bead=A, result="first"):
    return dict(bead=bead, revision=1, goal="Resume", example="Pause at 30s",
                assumptions="Rewind enough?", next="Try without coaching",
                work=["demo-player", "demo-ui"], state="ready", result=result,
                build="abc123", setup="Disposable clip, paused at 30s",
                start="Open the clip", gaps="Headphones untried",
                evidence=dict(target=f"{bead}@1/{result}", checks="Resume smoke passed"))


def issue(*records, bead=A, **fields):
    notes = ["Unrelated pre-existing notes"]
    for row in records:
        notes.append("Trial " + json.dumps(row))
    return dict(id=bead, labels=["trial-agreement"], notes="\n".join(notes), **fields)


def accepted():
    return dict(ready(), state="accepted",
                decision=dict(target="demo-one@1/first", choice="accepted",
                              source="operator #2", observation="Kept my place"))


class Trials(unittest.TestCase):
    def lookup(self, *rows, error=None):
        with tempfile.TemporaryDirectory() as directory:
            br = Path(directory) / "br"
            br.write_text("""#!/usr/bin/env python3
import json, os, sys
assert sys.argv[1:] == ['list', '--label', 'trial-agreement', '--status', 'all',
                        '--limit', '0', '--json']
rows = json.loads(os.environ['ROWS'])
if rows == [None]:
    sys.exit(2)
print(json.dumps(dict(issues=[r for r in rows if 'trial-agreement' in r['labels']],
                      has_more=False)))
""")
            br.chmod(0o700)
            env = dict(os.environ, PATH=directory + os.pathsep + os.environ["PATH"],
                       ROWS=json.dumps(rows))
            run = subprocess.run([sys.executable, QUERY], env=env, text=True,
                                 capture_output=True, timeout=10)
        if error:
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(error, run.stderr)
            self.assertNotIn("Traceback", run.stderr)
        else:
            self.assertEqual(run.returncode, 0, run.stderr)
        return [json.loads(line) for line in run.stdout.splitlines()]

    def test_discovery(self):
        other = dict(issue(ready(B), bead=B), labels=["explore", "deferred"])
        self.assertEqual(self.lookup(other), [])
        self.assertEqual(self.lookup(other, issue(ready(), status="closed")), [ready()])

    def test_quiet_and_interrupted(self):
        later = dict(ready(), state="later", source="operator postponed")
        waiting = dict(bead=B, revision=1, state="waiting", goal="Sort", example="Two clips",
                       assumptions="Order?", obstacle="Permission missing", next="Review scope")
        self.assertEqual(self.lookup(issue(later), issue(waiting, bead=B, assignee="other")),
                         [later, waiting])

    def test_correction(self):
        decision = dict(target="demo-one@1/first", source="operator #1", choice="rework",
                        observation="Lost a word", expectation="Hear full sentence",
                        suggestion="Rewind 5s")
        failed = dict(ready(), state="rework", decision=decision)
        fixed = dict(ready(result="second"), build="def456", change="Resume earlier")
        self.assertEqual(self.lookup(issue(ready(), failed, fixed)),
                         [dict(fixed, rework=decision)])
        self.assertEqual(self.lookup(issue(failed, dict(ready(), change="No change")),
                                     error="stale result"), [])
        self.assertEqual(self.lookup(issue(failed, dict(fixed, evidence=failed["evidence"])),
                                     error="evidence target"), [])

    def test_shared_build(self):
        self.assertEqual(self.lookup(issue(accepted()), issue(ready(B), bead=B)), [ready(B)])
        self.assertEqual(self.lookup(issue(dict(ready(), state="accepted")),
                                     error="missing decision"), [])
        wrong = dict(accepted()["decision"], choice="rework")
        self.assertEqual(self.lookup(issue(dict(accepted(), decision=wrong)),
                                     error="decision choice"), [])

    def test_mismatched_target(self):
        self.assertEqual(self.lookup(issue(ready(B)), error="wrong agreement owner"), [])
        for field in ("evidence", "decision"):
            for target in ("demo-two@1/first", "demo-one@2/first", "demo-one@1/other"):
                with self.subTest(field=field, target=target):
                    bad = accepted()
                    bad[field]["target"] = target
                    self.assertEqual(self.lookup(issue(bad), error=field + " target"), [])

    def test_ambiguous_target(self):
        bad = issue(ready())
        bad["notes"] = bad["notes"].replace('"target":', '"target":"demo-two@1/first","target":')
        self.assertEqual(self.lookup(bad, error="duplicate field"), [])

    def test_interrupted_revision(self):
        decision = dict(target="demo-one@1/first", choice="rework", source="operator #1",
                        observation="Lost context", expectation="Resume at sentence start")
        failed = dict(ready(), state="rework", decision=decision)
        waiting = dict(bead=A, goal="Resume", revision=1, example="Pause at 30s",
                       assumptions="Rewind enough?", state="waiting", obstacle="Needs approval",
                       next="Confirm revised intent")
        revised = dict(ready(result="second"), revision=2, assumptions="Sentence boundary",
                       change="Operator chose a full sentence", build="def456")
        revised["evidence"]["target"] = "demo-one@2/second"
        self.assertEqual(self.lookup(issue(failed, waiting)), [dict(waiting, rework=decision)])
        self.assertEqual(self.lookup(issue(failed, waiting, revised)), [dict(revised, rework=decision)])

    def test_stale_identity(self):
        for field in ("goal", "example", "assumptions", "build", "setup", "start"):
            with self.subTest(field=field):
                changed = dict(ready(), **{field: "different"})
                self.assertEqual(self.lookup(issue(ready(), changed), error="changed " + field), [])
        new = dict(ready(), revision=2, goal="Find clip", change="Operator changed goal")
        self.assertEqual(self.lookup(issue(ready(), new), error="evidence target"), [])
        new["evidence"]["target"] = "demo-one@2/first"
        self.assertEqual(self.lookup(issue(ready(), new)), [new])
        self.assertEqual(self.lookup(issue(ready(), new, ready()), error="stale revision"), [])

    def test_stopped_or_replaced(self):
        for state in ("stopped", "replaced"):
            end = dict(bead=A, goal="Resume", revision=1, example="Pause at 30s",
                       assumptions="Rewind enough?", state=state, source="operator #3",
                       change="New direction", next="Keep the history")
            self.assertEqual(self.lookup(issue(ready(), end)), [])
            self.assertEqual(self.lookup(issue(ready(), dict(end, decision=accepted()["decision"])),
                                         error="unexpected decision"), [])

    def test_equivalence(self):
        proof = {"from": "demo-one@1/first", "target": "demo-one@1/second",
                 "experience": "Replay same clip at same offset",
                 "meaning": "Same resume action", "consequences": "Same saved position"}
        new = dict(ready(result="second"), build="def456")
        carry = dict(new, state="accepted", equivalence=proof)
        self.assertEqual(self.lookup(issue(accepted(), new)), [new])
        self.assertEqual(self.lookup(issue(accepted(), carry)), [])
        self.assertEqual(self.lookup(issue(ready(), carry), error="prior acceptance"), [])
        for key in proof:
            bad = dict(proof)
            bad[key] = "demo-two@1/first" if key in ("from", "target") else " "
            self.assertEqual(self.lookup(issue(accepted(), dict(carry, equivalence=bad)),
                                         error=key), [])
        self.assertEqual(self.lookup(issue(accepted(), dict(carry, revision=2,
            change="New goal", evidence=dict(new["evidence"], target="demo-one@2/second"),
            equivalence=dict(proof, target="demo-one@2/second"))), error="prior acceptance"), [])

    def test_bad_latest_never_falls_back(self):
        bad = issue(ready())
        bad["notes"] += "\nTrial {broken"
        self.assertEqual(self.lookup(bad, issue(ready(B), bead=B), error="demo-one: invalid JSON"),
                         [ready(B)])
        self.assertEqual(self.lookup(issue(), error="missing Trial"), [])
        self.assertEqual(self.lookup(issue(dict(ready(), example=" ")), error="example"), [])

    def test_read_failure(self):
        self.assertEqual(self.lookup(None, error="br list failed"), [])


if __name__ == "__main__":
    unittest.main()
