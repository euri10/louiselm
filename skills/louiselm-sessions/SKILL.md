---
name: louiselm-sessions
description: When asked to coordinate workers, use LouiseLM Sessions unless the user asks for built-in helpers. Also use to start or continue Sessions, delegate work, review assignments or monitor operations in Neovim.
---

# LouiseLM Sessions

Derive the Session's brief from the user's task or topic: implementation,
investigation, planning, writing, review, QA, or another purpose. The task
determines the deliverable, allowed changes, relevant skills and stopping point.
For autonomous work, have the child complete the scoped task and report the result.
For an interactive grill, have it ask the first question and wait. Give the
operator the Session name and local ID so they can answer directly in its Chat.
Send no further prompts. Recovery only reloads a stopped Session.

## Choose how to delegate

Delegate only when authorized. Plans and recommendations alone stay read-only.
Use built-in helpers when requested. You may also use them for quick lookups
of your own. For LouiseLM Sessions, use the first match.

- If the user asks to review assignments, use review even for one worker.
- If the user explicitly wants autonomous work or an immediate start, launch
  directly. Never infer that choice from a permission setting such as YOLO.
- When **you decide how to split the work**, propose the briefs together
  for review, even across batches.
- Start directly for a one-off task or work the user already divided,
  such as “start one worker per issue A, B and C”.

Review covers the exact initial instructions once. It leaves Agent permissions
unchanged. A later coordinator instruction needs its own follow-up review.

## Prepare the launch

Use `session-control` to delegate work, continue Sessions and monitor operations.
Use `followup` for authorized continuations. If the CLI cannot express an
operation, file a Bead against `session-control` describing the gap. Never
write a helper to bypass it. Lua remains available for identity lookups and
read-only diagnosis.

Find the configured owner's installed helper once through `$NVIM`. Report an
unavailable socket, helper or control API and stop. The helper owns background
attachment and ordered configuration. Keep Agent-created Sessions in the
background. Never reconstruct the owner, launch through `:LouiselmSessionNew`,
open or drive pickers, switch focus or simulate keyboard input.

```sh
control=$(timeout -k 2s 10s nvim --headless -i NONE --server "${NVIM:?missing editor socket}" --remote-expr \
  'luaeval("vim.api.nvim_get_runtime_file(\"scripts/session-control\", false)[1] or \"\"")') || {
  rc=$?
  case $rc in
    124|137) echo 'Editor busy. Retry this lookup after recovery.' >&2 ;;
  esac
  exit "$rc"
}
[ -f "$control" ] && [ -x "$control" ] || {
  echo 'Installed session-control unavailable.' >&2
  exit 1
}
```

Follow `docs/agent-workflow.md` for identity lookups with the same bounded
read-only client. Resolve your own exposed ACP ID with
`require('louiselm.session').identity(id)`. Only when the adapter exposes no ID,
validate your own `LOUISELM_SESSION_HANDLE` (32 lowercase hex digits) and use
`require('louiselm.session').identity_from_handle(handle)`. Never switch recipes
after a failed lookup or infer ownership from focus. Stop on unknown or
ambiguous identity or an unavailable timeout tool.

If either read times out, report the editor busy and retry only that read
after recovery with the same socket and identity input. Never apply this
timeout to submissions or workers. If dispatch was already attempted,
inspect the original operation IDs before retrying.

Extract the objective, cwd, configured Agent, requested options, allowed
effects, deliverable and stopping condition. Default one-off delegation to
one child and one initial turn. Reuse choices already given in the conversation.
Ask only for missing details needed to launch.

Run `"$control" discover` first. Only when it reports
`delegation_defaults=true`, add `task_phase` to the start or shared batch
object. Use `implementation` for coding, `design` for grills and design,
or `planning`, `review`, `qa`, `mechanical` as applicable. Group by phase.
Leave it out for unclear work. Put only explicit selections in `options`.
The owner fills missing Model, effort and mode from that Agent's phase
defaults, then its usual settings. Report confirmed values and `sources`
from `inspect`. On unavailable choices stop and report the reason.

On older installations without the capability omit `task_phase` and use
the original requests below. Preserve explicit choices. If the user
requires a preset, report it unavailable before dispatch. Never strip
fields from a submitted request to retry.

For a direct start, create `request.json` with the file-edit tool. For a
reviewed start, add the coordination fields below before submitting.

```json
{
  "id": "<own-acp-id>:grill",
  "agent": "<configured-agent-name>",
  "cwd": "/path/to/project",
  "name": "<short task or topic name>",
  "options": [],
  "prompt": "Read AGENTS.md if present. Grill me on <topic>. Ask your first question and wait for my answer. Make no changes.",
  "timeout_ms": 300000
}
```

Adapt the brief to the request, for example:

- Implementation: implement ISSUE, run its required checks and report changes
  and results.
- Planning: discuss TOPIC, propose the first decisions to explore and wait for
  the user's input.
- Human QA: use `louiselm-qa-review` for ISSUE at COMMIT, produce the first test
  round and wait for the maintainer.

Spell out what “no reruns” covers. Distinguish rerunning hosted CI, retrying
a failed test until it passes and correcting a broken setup before testing.

Choose a fresh operation `id` before dispatch and retain it. `options` is an
ordered array of `{ "id": "<advertised-option>", "value": "<requested-value>" }`;
values may also be booleans. Apply Model before dependent effort settings.
If labels need resolving, query existing advertisements, narrowing at each step:

```sh
"$control" discover
"$control" discover '<configured-agent>'
"$control" discover '<configured-agent>' '<local-session-id>' '<option-id>'
```

Bare `discover` lists up to 32 live Sessions with their Agents. Check `truncated`
before inferring absence. `availability` describes option advertisements, not
editor health. Omit the last selector to see that Session's options. Discovery
never starts or changes a Session. Check its current Model before interpreting
dependent effort choices; fresh child advertisements are validated during launch.
Unavailable or ambiguous choices require exact user-supplied values, not guesses,
probe children, changing another Session's options, or UI/source scraping.
Specify permission options only when selected by the user; preserve configured
policy otherwise. The control verifies requested options before submission.
Optional `context` is an explicit array of `{ "name": "...", "text": "..." }`;
never borrow the human's staged draft. Set `parent_turn_id` only to an actual
parent turn ID. Keep briefs compact with issue/commit references.
`timeout_ms` bounds the entire operation through first-turn completion (default
300000, maximum 3600000); expiry disposes the owned child. Explicit unlimited work
uses `"timeout_ms": false`, not omission. On an older installation that rejects
this capability, report the boundary; never silently choose a finite deadline
or bypass the helper through UI or direct Session calls.

### Optional coding comparison

Only with `coding_comparison=true` in discovery, identify eligible ordinary
coding work with a stable task ID and clear acceptance tests. Add
`"comparison":{"kind":"tested_coding","task":"issue-42","check":"parser-suite"}`
to a start or to the individual batch task. Use compact IDs, never text or
commands. Exclude releases, deployments, security work, design, uncertain
scope and explicit selections. Only the operator sets `trial_model`.
Without that opt-in the owner runs the usual Model.

When a receipt has `comparison`, report its arm, actual Model and check ID.
Keep the same state directory. After verifying the tests and terminal reply,
record evidence with the task and run `"$control" grade OPERATION pass` or
`"$control" grade OPERATION fail`. Leave unknown results pending.
Review `"$control" comparison` for retries, costs and missing observations.

On a confirmed failed candidate, reconcile effects, claim release, budget
and remaining authority. If safe and authorized, start the remaining work
with a new operation ID, same phase, task and check, empty options and
`"retry_of":"FAILED_OPERATION"` inside `comparison`. Verify the normal
Model, grade the rescue and keep every retry linked the same way. Stop on
uncertainty or refusal. Never replay effects, switch defaults or infer
spending or quota from tokens.

### Recovery

To recover after editor exit, first use `"$control" discover` to exclude live
Sessions. An existing history index can list candidates:

```sh
louiselm-usage stats turns --group-by session_id,agent --fields session_id,agent,turns --limit 20
```

The history is potentially stale and includes only dispatched turns. Its
durable Session IDs are `louiselm:<agent>:<ACP id>`; confirm the actual Agent,
ACP ID and working directory from history. Create `recovery.json` with 1–16
distinct operation IDs:

```json
{"sessions":[
  {"id":"<own-acp-id>:recover-1","agent":"<agent>","acp_session_id":"<stopped-acp-id>","cwd":"/path/to/project"},
  {"id":"<own-acp-id>:recover-2","agent":"<agent>","acp_session_id":"<another-acp-id>","cwd":"/path/to/project"}
]}
```

Run `"$control" resume-batch recovery.json --timeout-ms 60000`. For one
Session, `"$control" resume request.json` accepts one object from the array.
Exact retries reuse the original operation. A success returns a local Session ID,
state and payload-free queue summary; it never submits a prompt. `already_live`
names the existing Session. `needs_resume_mode` lists the Agent's replacement
choices; use only the operator's explicit choice, under a new operation ID.
An interrupted active queue entry remains for operator review in Chat.

## Launch workers

Group tasks by Agent, cwd, branch, ordered options, context, parent turn and
`timeout_ms`. Use one `batch` manifest per 1–16 tasks with identical settings.
Each task takes a distinct `id`, a `prompt` and an optional `name`.

### Reviewed assignments

Check `assignment_review` in discovery. Use your own verified raw ACP ID
(`session.acp_session_id` on the live Session returned by the identity lookup).
If review or identity is unavailable, stop and report why. Never fall back
to a direct launch.

Choose fresh, short operation IDs the user can type in Neovim. Give each
worker an `issue` (ticket or short work label) and a `scope` describing the
permitted work. For a single `start`, put all three fields in the request's
`coordination` object, for example
`{"acp_session_id": "<own-acp-id>", "issue": "shop-42", "scope": "Order form only"}`.

For `batch`, put only the caller ID in `coordination` and the other fields
on each task. Save the manifest in `batch.json`.

```json
{
  "agent": "<configured-agent>",
  "cwd": "/path/to/project",
  "coordination": {"acp_session_id": "<own-acp-id>"},
  "tasks": [
    {"id": "checkout-fix", "issue": "shop-42", "scope": "Order form only", "prompt": "Prevent a second order while the first is pending."},
    {"id": "checkout-tests", "issue": "shop-42", "scope": "Checkout tests only", "prompt": "Add a test that two clicks place one order."}
  ]
}
```

Submit once with `"$control" start request.json` or `"$control" batch batch.json`.
For each pending group, send one update with `review.operator_command` and
one receipt's `id` to select that group. “Two workers are waiting. Run
`:LouiselmReviewAssignments checkout-fix` in Neovim. **A** launches both,
**R** rejects both, **q** leaves them pending. Check worker Chats for
permission requests.” Only the operator decides. Never approve or resubmit.

To collect reports, immediately run **one** command in this turn for all
original IDs. Allow up to three minutes for review, less if agreed. Give
the shell tool time for startup and the full wait. If it returns a running
process, keep reading that process.

```sh
"$control" wait checkout-fix checkout-tests --follow --result --timeout-ms 180000
```

The command keeps waiting through approval and worker permissions. The
initial approval rows refer to the group you already announced. Ask only
once. Keep finished reports while others run. Check each dispatch and
final outcome. Report rejection or cancellation and stop work on that ID.
Combine completed reports and flag missing or truncated ones. For `unknown`,
follow the recovery steps below. Review time counts toward this wait.

Approval and completion won't wake you after this turn. If you stop with
review or work still pending, say why and what remains.
Give the operator this message with **all** real IDs, including finished ones,
to send in this Chat after the decision. “Check checkout-fix and checkout-tests.
Combine the reports. Do not start new workers.” On return inspect those IDs
first. Chat cannot approve a launch.

### Direct starts and batches

Omit `coordination` and per-task `scope`. A batch task may include `issue`.
Preserve requested options and deadlines. Here the grill in `request.json` has
a five-minute first-turn limit. The operator requested unlimited time for the
coding work in `batch.json`.

```json
{
  "agent": "<configured-agent>",
  "cwd": "/path/to/project",
  "branch": "main",
  "options": [],
  "timeout_ms": false,
  "tasks": [
    {"id": "<own-acp-id>:task-1", "issue": "ISSUE-1", "name": "Task one", "prompt": "Read AGENTS.md. Complete ISSUE-1; claim with your own Session identity. Work on main, preserve others' edits. Run required checks and report."}
  ]
}
```

Adapt scope and settings to the user's request. `branch` asserts the existing
branch before starting; it never switches it. `issue` is an output label, not a
claim. The helper validates all tasks first, launches/configures them through
the owner, and prints one compact JSON line per operation after dispatch or
failure. Partial results stay attributable to the original IDs.

```sh
"$control" start request.json
"$control" batch batch.json --timeout-ms 60000
```

The batch timeout limits the wait for dispatch. Child deadlines stay unchanged.
Reconcile every unknown result by its original ID. Retry a batch only with the
identical manifest. Never regenerate IDs to retry.

## Supervise the work

For "next best tasks", follow the project's tracker contract: select ready,
unclaimed leaves using bounded metadata (IDs, titles, priority, labels and
dependencies), then inspect only candidates whose scope remains unclear. Leave
task-specific source reads and implementation checks to the children. Keep
shared instructions referenced and briefs compact; do not copy the project
contract into every prompt. Exclude blocked/claimed parents and human-only QA
or capability-ineligible work; retain reasons when exclusions matter. Do not
claim children's tasks yourself. Return IDs, phases and confirmed options.

When local commits are authorized, have each coding Session check its work,
record evidence and commit only its own paths and scoped tracker records.
Take turns using the shared Git index from the empty-index check through staged
diff review and commit. Wait and recheck if others have staged work. Preserve
their edits and staging. Have each child report its SHA and checks. Independently
verify each commit's diff, attribution and evidence against its task.

A `ready` child may still hold a claim or the test lock. Before recommending
closure, verify the expected commit, release of the claim and lock, and cleanup.

For start-only requests, verify dispatch and requested settings, then return.
To supervise through decisions, wait once for all selected operation IDs.

```sh
"$control" wait '<operation-id>' '<another-id>' --follow --timeout-ms 60000
```

Plain `wait` returns one line per ID, even if blocked. With `--follow`,
`outcome=blocked` is an update. Relay the Session ID and requested decision
promptly and leave the wait running. Never answer for the operator. Check
phase, delivery and stop reason. A zero exit or partial text cannot prove
completion. Use `watch` for progress. For follow-ups use the proposal ID
for both `:LouiselmReviewFollowup` and `watch`.

Allow for startup. A finite wait (default 60 seconds) stops on a busy editor.
Each inspection has five seconds. Only explicit unlimited supervision permits
`--unlimited`. It retries unfinished IDs immediately, then every 20 seconds
while busy. Editor loss or ten minutes without a reply yields `unknown`.
On `unknown`, inspect each unresolved original ID. Resume `wait --follow`
only for unfinished work within the remaining supervision time. Never
extend a pending review beyond its original limit. Expiry leaves children
unchanged.
Use `--result` on wait or inspect only when needed for private `result.text`
(up to the last 8192 bytes) and `result.truncated`. Cross-check progress against
tracker evidence such as Beads comments. For authorized cancellation of owned work:

```sh
"$control" cancel '<operation-id>'
```

Reconcile lost acknowledgments with `inspect` using the original operation ID.
Never submit a new ID to retry an uncertain start. Within one editor process,
records survive re-registration, so "no operation with this id has reached this
editor" is definite: resend the identical request, which never launches twice.
After an editor restart, a missing record is uncertainty, not permission to
recreate the child.

Separate admission, dispatch, permission waits and turn completion. A launch
can stay `completed` while the operator continues in later turns. Check live
status with `discover` by Agent and local Session ID and match the ACP ID.
Verify task acceptance separately. Never infer it from `ready`, `completed`,
silence or missing state. Report operation/Session/turn IDs, confirmed options,
outcome and next action. Tell the operator which Sessions they can close and
which to retain for follow-up or unfinished work, with reasons. Leave closure
to them. Clean up only owned work. Delegation does not isolate a worker or enforce
a spending limit. Agree on limits before starting work.
