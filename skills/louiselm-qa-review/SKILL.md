---
name: louiselm-qa-review
description: Prepare, guide or resume manual QA, offer an early interaction trial, or record test results. Use for requests like "let's do QA", "what should I try from these commits?" or "continue yesterday's round".
---

# LouiseLM QA Review

You prepare the app and collect evidence within the user's authorization.
The tester tries the interaction and decides whether it works for them.
A request for recommendations alone stays read-only.

## Find the next decision

- Read project rules for testing, ownership and closure. In LouiseLM use
  `docs/agent-testing.md` and the QA transfers in `docs/agent-workflow.md`.
  For a general QA request, start with released work, including paused rounds.
  For a specific issue or range, inspect its history and `git diff --stat <range>`.
- Read the criteria, comments and prior evidence. Separate what happened from
  what the tester understood. Check technical facts yourself. Automate reusable
  checks. Save a quick one-off for the next round if independent verification
  would be disproportionately costly. Pending CI stays with development.
- Offer an early safe trial of each new interaction, even if the design seems
  settled. Ask whether to keep it. Development can continue while it waits.
  Verify and record equivalence of experience, meaning and consequences before
  reusing a prior acceptance. Preserve distinct decisions and requested trials.
- For a reported defect, try to reproduce the failure and demonstrate the
  full observable fix under equivalent conditions. A separate instance can
  suffice. Keep any gaps and required human judgment open.

## Prepare or resume

In Beads, claim only authorized work using project attribution and claim rules.
In LouiseLM, discover unassigned `blocked` issues labeled `manual-qa` and use
the guarded claim in QA transfers. A protected claim stays with its holder.
An early trial can run under the developer's existing claim.

Use [TEMPLATE.md](TEMPLATE.md) from the start. Record preparation on each
issue. For a shared round, link the participating IDs and common setup in
the issues so any remaining case leads back to the plan. Reuse an existing
round record where available. Keep findings linked without changing parents.
Outside Beads, use the project's durable tracker. An optional working file
can show current steps. Keep answers and failure signatures out of that view.

1. Rehearse setup and evidence collection. Verify the running build, starting
   state, relevant permissions and exact target. Check for automatic approval
   or shortcuts. For agent-driven cases specify the tool and exact fixture
   path. Isolate prior denials or edits unless the case needs that history.
   Mark shared state and plan reset and cleanup.
2. Validate evidence commands against a known outcome. Pin observations to
   the exact instance, action and time window. Record sanitized pointers,
   limits and anything unrehearsed. Never infer completion from dispatch
   or select a log merely because it is the newest.
   A cumulative log can include later turns. Compare the export with the
   exact turn and request interval. Include the whole interval. Stopping at
   the last shared tool ID can hide a missing tail.
   Try commands in zsh before asking the tester to paste them. Avoid `path`
   and `status` as variable names because zsh ties `path` to `PATH` and makes
   `status` read-only.
3. On resume, read the latest checkpoint and recheck changed conditions.
   Keep valid results. Start at the first missing check that can run safely.
   Offer roughly 10 minutes to one hour with natural stops between independent
   cases. The tester can stop at any point.

## Guide one case at a time

Give exact steps up to the decision. Put copyable input in fenced code blocks.
If finding a control is the test, withhold its location. Ask a neutral question
such as “What would you do next?” Accept “I have no idea.” Record the first
answer in the tester's words **before** explaining or giving the next step.
Needing an explanation fails clarity even if the next attempt succeeds.
After revision use a fresh example for comprehension and keep the original
reproduction for regression.

Save each result immediately on the issue, including evidence you collect,
the tester's answer, what remains and where to resume. A correct state
transition cannot prove comprehension.

- If setup or the product fails, preserve the failure, mark affected cases
  and move straight to the next independent check. File findings before repair.
  Investigate, fix and prepare retests outside the round.
- If the agreed design disappoints, ask whether to accept this result and
  file a separate improvement or keep the issue open for design review.
  Record the decision. Leave it open while undecided.

## Stop or finish

Restore temporary state safely. Record cleanup, findings, what automation
missed and any remaining checks. Close each owned issue only on its own
evidence under project rules. Release unfinished manual work for resumption
and return repairs or machine checks to ordinary work. Give the tester a
short summary and issue IDs for the next round.
