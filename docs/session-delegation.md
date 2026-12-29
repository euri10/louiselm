# Delegate a Session

Use `scripts/session-control` in the owning Neovim environment. Pick a
configured Agent with `scripts/session-control discover`. Choose a fresh
operation ID and keep it through recovery.

- [Review an assignment](#review-one-initial-assignment) to appoint a
  coordinator. The operator approves the first instruction.
- [Launch an ordinary Session](#launch-an-ordinary-session) for immediate
  work without an appointment. The worker stays available after its turn.
- [Watch progress](#reading-progress) or [wait for a batch](#quiet-supervision).
  Only the operator can approve a [follow-up](#one-reviewed-follow-up).
- [Check limits and recovery](#limits-and-recovery) before retrying.

The [Sessions skill](../skills/louiselm-sessions/SKILL.md) comes from this
repository through the [pinned catalog](../skills/README.md). If the API
is missing, update the plugin and restart after accounting for live work.
A skill update cannot replace modules in a running editor.

## Trust and access

The helper launches ordinary Sessions. Run `:checkhealth louiselm` or read
`protection_blocker` in `session-control discover` for the limitation of the
shared editor connection.

If a task requires protection, put `"require_protection": true` on the
top-level `start` request or `batch` manifest. The helper refuses the entire
request locally, before contacting the editor or starting any children.
The Lua API also refuses a protected start before reserving its operation ID.
Keep the requirement on retries. Omitting it requests an ordinary launch.
No pairing, password or change to Agent permissions is involved.

A start with `coordination` must include the caller’s own `acp_session_id`,
`issue` and `scope` inside that object. The owner checks for one live ordinary
Session under this configured Chat owner. Missing or stale IDs and assignments without approval
fail before launch. The ID cannot authenticate a caller. Scope describes work
and changes no permissions. Omit the object for immediate uncoordinated work,
including when your Agent exposes no ID.

## Review one initial assignment

Use `scripts/session-control start -` with a fresh operation ID. For example,
after resolving your own exposed ACP ID, supply the raw ID in the object.

```json
{
  "id": "review-docs-1", "agent": "codex", "cwd": "/absolute/project",
  "coordination": {
    "acp_session_id": "<your own raw ACP ID>",
    "issue": "demo-1", "scope": "Read the tutorial only. No edits."
  },
  "name": "Tutorial reviewer", "prompt": "Report one unclear step in the tutorial."
}
```

A `pending` receipt leaves the current window and drafts alone. Tell the
operator which operation is waiting. To collect its report in this turn,
immediately run
`scripts/session-control wait review-docs-1 --follow --result --timeout-ms 180000`.
The operator opens
`:LouiselmReviewAssignments` for the oldest request or supplies an operation
ID. Check the exact inputs. Press **A** to approve once, **R** to reject or
**q** to leave pending. A chat reply cannot approve. The launch deadline
starts on approval. The worker keeps the declared Session as sole coordinator.
This grants no follow-up. Inspect the same operation to check `delivery` and
`live.coordination`. Cancel before approval to withdraw. Never replay an
uncertain send. Identical retries return the original receipt in this editor.

## Launch an ordinary Session

Resolve your own exposed ACP ID for attribution. This lookup cannot
authenticate an RPC caller. Only a unique `<agent>/<ACP-session-id>` result
identifies your Session. On an unknown or ambiguous ID, stop and ask the
maintainer. Never infer identity from focus.

The control request's deadline starts after these read-only lookups. Use
GNU `timeout` on each headless client. First check your identity.

```sh
timeout -k 2s 10s nvim --headless -i NONE --server "${NVIM:?missing editor socket}" --remote-expr \
  'luaeval("(function() local id, err = require(\"louiselm.session\").identity(_A) return id or err end)()", "<your ACP session id>")' || {
  rc=$?
  case $rc in
    124|137) echo 'Editor busy. Retry this lookup after recovery.' >&2 ;;
  esac
  exit "$rc"
}
```

Choose one objective, workspace, configured Agent, permitted effects, deliverable
and stopping condition. A one-off QA delegation needs one child and one initial
turn, retained for human follow-up. Keep the operation ID before dispatch.

Find the installed helper once through the same editor.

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

If either read times out, report the editor busy. Leave focus and keyboard
alone. Retry the same read after recovery with the original socket and ACP ID.
Stop if the lookup or timeout tool is unavailable. Never apply this timeout
to `start`, `batch` or workers. If dispatch was already attempted, inspect
the original operation IDs first. Only resend identical requests in the same
editor process. A missing record after restart leaves the outcome unknown.

Create `request.json` as data with the file-edit tool:

```json
{
  "id": "<own-acp-id>:qa-1",
  "agent": "codex",
  "cwd": "/absolute/project",
  "name": "Project QA",
  "options": [],
  "prompt": "Read AGENTS.md and required references. Use louiselm-qa-review for ISSUE at COMMIT. Prepare the first human QA round, then wait for the maintainer. No fixes, commits, paid calls, hardware operation or further children.",
  "timeout_ms": 300000
}
```

Use `options` only for requested, advertised choices, as an ordered array of
`{"id":"…","value":"…"}`; values may also be booleans. Model changes precede
dependent effort settings. The controller confirms each replacement list
and the final tuple before dispatch. It preserves configured permission policy;
an Agent's upstream access mode and LouiseLM's approval policy remain separate.

Optional `context` contains explicit `{ "name": "…", "text": "…" }` snapshots.
It never borrows the human's draft or staged `AGENTS.md` attachment. Native Agent
instruction loading remains Agent-owned; the configured Skill policy and an
injected catalog, when selected, are preserved. Add `parent_turn_id` only when
the actual parent admission/turn ID is known; it supplies correlation.

```sh
"$control" start request.json
"$control" wait '<own-acp-id>:qa-1' --timeout-ms 60000
"$control" inspect '<own-acp-id>:qa-1' --result
"$control" cancel '<own-acp-id>:qa-1'
```

`start -` reads bounded JSON from stdin. `cancel` is for authorized cancellation
of the selected operation; it is not a required final step. The Lua equivalent
is `require("louiselm").session_control(request)` with `action="start"`,
`"inspect"` or `"cancel"`. Inspect and cancel require only `action` and `id`;
inspect additionally accepts `result=true`. The API returns `snapshot, nil` or
`nil, error` and starts asynchronous work without blocking the editor. Request
and snapshot fields are documented in the generated public API appendix.

The child gets its own Chat buffer and appears in the Session switcher without
taking focus. The owner reuses configured Agents, MCP selection, permission
handling and Session lifecycle. Initialization, ordered configuration and one
initial prompt are one operation. Failed or cancelled pre-dispatch children are
disposed, and their untouched background views are removed. Chat keeps the
current view and views with a draft, staged context, a selected skill or queued
work. Completed children and children whose dispatch is uncertain stay available
for human follow-up. Later human turns do not reactivate that operation. If a
different turn takes over a child, a delayed failure, cancellation or operation deadline
leaves that turn alone and reports the child's current status.

## Choose child defaults by task

Inside one configured Agent in `setup()`, set any combination of advertised
values. These examples use synthetic options. Omit a field to inherit the
Agent's choice.

```lua
delegation_defaults = {
  implementation = { model = "small", effort = "high" },
  design = { model = "large", effort = "max", mode = "read-only" },
},
```

Check for `delegation_defaults=true` in `discover`. To use these defaults,
add `"task_phase":"implementation"` to a start or shared batch manifest.
Use `design` for a grill. Other phases are `planning`, `review`, `qa` and
`mechanical`. Omit the field for an unclassified task or an older owner.
A resume or follow-up never reapplies launch defaults.

Explicit `options` win individually by advertised ID. For example, an explicit
effort overrides just the effort. The owner looks up categories `model`,
`thought_level` and `mode` on the fresh child, applying Model before dependent
choices. Missing or ambiguous categories, unavailable values or lost
confirmation leave the brief unsent. An explicit or preset Model or effort
pins the pair when Auto is enabled. Access mode controls the upstream Agent.
It does not change LouiseLM's permission policy.

Review shows phase defaults alongside explicit requests. After dispatch,
check the child's Chat or `inspect` for `task_phase`, confirmed `options`
and their `sources` by option ID (`explicit`, `phase` or `agent`). The
operation's own `phase` still tracks progress.

## Optional live coding comparison

This uses real delegated work. It is off by default. Only the operator
should opt in after choosing a cheaper advertised Model, an approved
workload and a spending allowance. Add `trial_model` alongside `model`
in one Agent's `delegation_defaults.implementation`. For example, with
synthetic values, use `implementation = { model = "large", effort = "high",
trial_model = "small" }`. Both Models must support the same requested
settings. Use a single fixed Provider. Remove `trial_model` to stop new
enrollment. Reconfiguring requires a fresh owner. Nothing changes Auto or
promotes a Model.

For an eligible `task_phase="implementation"` start, add this object to the
request. On a batch put it on each eligible task individually.

```json
{"comparison":{"kind":"tested_coding","task":"issue-42","check":"parser-suite"}}
```

These are stable, payload-free IDs of at most 128 bytes using letters,
digits or `_.:/-`. Record the exact tests and evidence with the task.
The coordinator must affirm ordinary coding with clear tests. Never declare
releases, deployments, security work, design, unclear or mixed work.
The helper trusts that declaration and does not read the prompt to classify
it. Any explicit option skips enrollment, including a manual Model.
A pending assignment shows both the request and possible defaults before
review. Check `comparison.arm`, `model` and `check` in the launch receipt
and Chat. Absence of `comparison` means ordinary work.

The private usage database serializes one study, including across editors.
Keep the Agent, Provider and Model pair fixed. Each eligible launch gets
a random draw. A candidate needs a winning one-in-four draw and three
previously dispatched normal tasks since the last candidate reservation.
The first 20 normal assignments are the baseline. Further normal work only
counts toward spacing. Reservations include incomplete work, so neither
arm can exceed 20 tasks. New enrollment ends at both caps or at the start
of 28 February 2027 UTC. A failed launch can leave a pending observation.
Never allocate a second ID to recover uncertain delivery.

In the same state directory, after confirming the actual tests, run
`scripts/session-control grade OPERATION pass` or replace `pass` with
`fail`. This is a coordinator declaration. The recorder requires a matching
terminal peer reply and refuses contradictory grades. A failed candidate
needs a normal-Model rescue. After verifying the prior effects, claim
handoff and remaining authority, submit a fresh start for the same task
and check with `"retry_of":"FAILED_OPERATION"` inside `comparison`. Describe
the remaining work. Leave `options` empty. The helper requires a recorded
failure, pins the normal Model and permits only one successor per attempt.
Keep the comparison config until rescues finish. A linked rescue can finish
after the enrollment deadline. Never automatically replay a tool-using turn.

Run `scripts/session-control comparison` with the same `XDG_STATE_HOME`
for the JSON report. It reads recorded turns without starting a Session.
For each arm check first attempts, subsequent attempts, grades, time from
reservation to grading, actual option tuples, mixed turns, outcomes, linked
descendants and sample counts. Retry and rescue costs stay with the
original assignment. Unlinked verification and coordinator overhead remain
unknown. `first_passes` excludes rescues, while `accepted_tasks` includes them.

### Estimate missing costs

Add `comparison_prices` inside the existing Agent entry in `setup()`. Use
exact advertised Model IDs. These **invented prices** use synthetic IDs.

```lua
comparison_prices = {
  large = { currency = "USD", unit = 1000000, uncached_input = 4,
    cached_input = 1, output = 12, source = "invented" },
  small = { currency = "USD", unit = 1000000, uncached_input = 2,
    cached_input = 0.5, output = 6, source = "invented" },
},
```

`unit` is the positive whole number of tokens each price covers. Supply all
three nonnegative prices, a three-letter uppercase currency and a nonblank
source safe to show in the report. Prices alone never enroll work. LouiseLM
ships no rates and makes no price requests.

With `NVIM` pointing to the configured owner, the helper requests its current
prices over read-only discovery. A fresh owner with different prices can
reprice the same records. The report never writes estimates to history.
With `NVIM` unset the report works offline using reported money alone.

A valid reported cost delta wins, even zero. Otherwise each turn uses its
own recorded Agent and Model, including helpers and rescues. The estimate
adds the three token counts multiplied by their respective prices and
divides by `unit`. For example, 600 fresh input tokens, 800 cache reads and
200 output tokens on `small` give an estimated USD 0.0028. Cache writes
count as fresh input. If total equals input plus output, cache reads are
already in input. If total also includes separate cache reads and writes,
add writes to fresh input. Never add thought tokens again. Missing counts,
unreconciled totals, missing prices or conflicting cost readings leave a
turn unpriced.

Check each side’s `cost_basis`, `unknown_cost` count and `tokens` totals
(only present for a complete split). Each entry in `charges` identifies the
turn, Agent, Model, basis, available counts and amount. Computed entries
include the full `price` with its source. `usage.costs` retains reported
deltas alone. Estimates cannot establish the plan bill or quota.

With 20 accepted tasks on both sides, one initial tuple per side and no
mixed or mismatched turns, the report can identify a lower cost per accepted
task. All costs must be known, in one currency, and either all reported or
all computed. Otherwise it returns **no clear result**. Different real tasks
cannot establish causal savings. The operator decides on defaults and
separately on the existing routing engine.

## Sharing a Codex process

Each Session starts its own Agent process by default. To try sharing, add
`share_delegated_process = true` to the existing `agents.codex` entry in
`setup()`. The setting applies to new workers after setup. It does not merge
running processes.

Workers started or resumed through Session control can then use one
`codex-acp` process and its native `codex app-server` for the same configured
Agent and exact absolute working directory in one registry. Headless callers
identify workers with `{ delegated = true }` in `create_session` or
`load_session`. Open the coordinator through Chat to give it a dedicated
process. Selected-content attempts and calls with a per-Session environment or
permission policy, disabled MCP or a relative working directory keep dedicated
processes.

For an ordinary Session with an ACP connection, `discover` reports
`sessions[].process` as `shared` or `dedicated`. A shared process can have
just one worker. Shared and dedicated Sessions can coordinate. Each appointment
belongs to one live Session. A sibling in the same process gains no authority.

Use this only for trusted workers with the same account and process settings.
The Agent must support concurrent ACP Sessions. Startup fails if it does not
advertise `session/close`. Conversations, permission decisions and cancellation
are addressed separately. A process crash interrupts every worker sharing it.

When a worker hands back its result, verify its latest turn, queue and pending
decisions before closing it. For example, run
`:LouiselmSessionClose session-3 session-4` and review the confirmation.
Closing discards those views and drafts. LouiseLM waits for the Agent to
acknowledge each individual close while siblings remain. If the Agent fails
to confirm a close, LouiseLM reports the failure and stops adding workers
to that process. The last close stops the process. Memory may stay allocated
until then. A completed turn alone leaves the worker available for follow-up.

Codex can acknowledge a worker's close while it still holds the conversation
open. By default, the tested Codex 0.177.1 runtime waits for a minute without
activity or subscribers before unloading it. If Resume reports that the Session
is still in use after you closed it, leave the other workers running and retry
with `:LouiselmResume` from the stopped view after that interval.

For immediate unloading with codex-acp 2.14.0 and Codex 0.177.1, you can set
`thread_unload_delay_secs` to `0` in the Agent's existing `CODEX_CONFIG` JSON
object. If you have no overrides, add this field to `agents.codex.env`.

```lua
CODEX_CONFIG = vim.json.encode({ thread_unload_delay_secs = 0 }),
```

This affects all threads opened by that Agent's new processes. A thread with
activity or a subscriber stays loaded. Closing a worker still requires an
acknowledgment, and another client can still hold the conversation open.

## Quiet supervision

After dispatch, supervise one or more distinct operations with one call.

```sh
"$control" wait task-1 task-2 task-3 --timeout-ms 300000
```

`wait` inspects each outstanding ID in turn, pausing about 250 ms between
rounds. It prints compact JSON lines in observed order. A terminal receipt
wins even if a later turn needs help. Otherwise an operator decision yields
`outcome=blocked` with `blockers` such as `permission` or `approval`.

- Plain `wait` prints one line per ID. A blocked ID leaves the wait while
  the call keeps listening for other IDs. After intervention, wait again
  only for unfinished operations.
- `wait --follow` keeps listening to blocked IDs. It reports a blocker when
  it appears, changes or returns after clearing. Relay each new decision to
  the operator and leave the command running. Each ID gets one final line
  with its terminal receipt or `outcome=unknown`. Only terminal receipts
  can include text with `--result`. Use `watch` for more detailed progress.

Check each line for the phase, available Session and turn IDs, admission,
delivery, stop reason and error. Unknown IDs report `outcome=unknown`.

Each inspection has a five-second limit. A finite wait stops at the first
stalled inspection or when its overall budget expires. With `--unlimited`,
the first stall triggers an immediate retry for unfinished IDs only. If the
editor stays busy, the helper pauses 20 seconds between further attempts
to avoid filling the editor's connection queue. Any reply, even for an
operation still running, restarts the ten-minute limit on silence.

After ten minutes without a reply under `--unlimited`, or immediately on
connection failure in either mode, each outstanding ID reports
`outcome=unknown`. The same applies when a finite wait expires.
Inspect unresolved original IDs before proceeding. Waiting never approves,
starts, retries or cancels work. Failed, timed-out or unknown operations
cause a nonzero exit. Blocked and cancelled operations can exit zero.

## Reading progress

Read the operation receipt and the current child separately. The top-level
`phase`, `revision`, `turn_id`, `status`, admission, confirmed options and
stop reason describe the operation through settlement. A later human turn
leaves that receipt and its result intact. Only `--result` on `inspect` or `wait` adds
the original assistant text tail (at most 8192 UTF-8 bytes) with `truncated`.
Treat that text as private.

`inspect` and `watch` also report two observations.

- `live` identifies the current child by `identity` (Agent/ACP),
  `agent`, `session_id` and `acp_session_id`. Compare its latest `turn_id`
  and `current_turn` with the receipt. Only a matching turn carries
  `live.operation_id`. A missing, ambiguous, replaced or retired binding
  yields only `live.state="unavailable"`.
- `activity.sequence` counts output chunks and tool updates on the original
  dispatched turn. `kind` is the latest `output`, `tool_update` or
  `tool_finish`, and `age_ms` is its monotonic age when read. Repeated
  updates count. Replay, thoughts, later turns and the passage of time
  do not count. The observer releases at settlement.

`live.state` distinguishes `active`, `waiting` and `idle`. Check
`live.status` and `live.blockers` for current permission, question or
plan review requests and paused, uncertain or recovery-review queues.
`live.queue` gives the waiting count and pending, active or replacement
status without instructions. Native idle cannot settle a pending prompt.
Native work can continue after `end_turn`, and `requires_action` alone
does not identify a decision. A ready child can have failed its last turn
or still be awaiting instructions, approval or a dependency. Check the
child's handback and attributed work separately. Observation grants no
permission to answer or send another instruction.

Watch samples roughly every 250 ms until the original operation settles
or the watch deadline expires. It prints the initial snapshot, changes
to the receipt or live state, and at most one activity-only update per
five seconds. The terminal snapshot includes the latest activity.
While review is pending, the receipt includes `review.operator_command` for
the operator and `review.coordinator_watch` for the coordinator. Pass the
latter as separate arguments to `scripts/session-control`, for example
`["watch", "next"]`. Watch only reads the receipt. It continues through
approval and the resulting turn, or returns the rejection or withdrawal.
Check the final phase and delivery even on exit code zero. A cancelled
operation can also exit zero.

A watch deadline reports `unknown` and leaves the review and child alone.
Inspect the same ID. Within a finite monitoring budget, repeat only the
watch if the review or turn is still active. If the budget expires, report
the ID and last known state. A watch cannot restart an ended coordinator
turn. Silence proves neither a stall nor completion.

For a failed or timed-out operation, `status` reports the child's actual state
after attempted cleanup. A cleanup error is reported alongside the failure;
`disposed` alone does not prove external resources, such as a VM started by the
Agent, have stopped.

## Read-only option discovery

```sh
"$control" discover
"$control" discover codex
"$control" discover codex '<local-session-id>'
"$control" discover codex '<local-session-id>' model
```

Discovery covers one configured Chat owner. It cannot rule out Sessions
in other editors or headless owners. Select an Agent if there are more
than 128. These calls return configured names and Sessions tagged with
their `agent`, then that Agent's Session IDs/current values, then an explicitly
selected Session's advertised option IDs, labels, values and
current selections. The last selector narrows to one option. The Lua request is
`{action="discover", agent=..., session_id=..., option_id=...}`; selectors are
optional from right to left. Responses omit descriptions and all configuration
commands/environments; they cap Sessions at 32 (with `truncated`) and the encoded
response at 64 KiB. Oversized advertisements require narrower selectors.

Discovery never initializes an owner or child, changes a Model, sends a prompt,
or opens UI. `availability` is `unavailable`, `select_session` or `available`.
It describes option advertisements, not editor health; a reply at all means the
editor is reachable. `select_session` means Sessions are listed and one must be
selected; `unavailable` means none exist or the selected one advertises nothing.
No existing advertisement means explicit unavailability, not permission to spawn
a probe. When interpreting dependent effort choices, inspect the source
Session's current Model. Existing advertisements are advisory: the launch
controller validates every choice against the child's fresh, ordered replacement
lists, refusing dispatch if a value disappeared or was not confirmed. Unknown
labels require clarification, not invented option IDs. A failed operation does
not include an advertised-choice catalog, and discovery remains unavailable when
no existing Session advertises one.

## One-command background batches

Create a manifest with shared settings and 1–16 selected task briefs:

```json
{
  "agent": "codex",
  "cwd": "/path/to/project",
  "branch": "main",
  "options": [],
  "timeout_ms": false,
  "tasks": [
    {"id": "<own-acp-id>:task-1", "issue": "ISSUE-1", "name": "First task", "prompt": "Read AGENTS.md. Claim ISSUE-1 with your own Session identity, implement it on main, preserve unrelated edits, run required checks and report."},
    {"id": "<own-acp-id>:task-2", "issue": "ISSUE-2", "name": "Second task", "prompt": "Read AGENTS.md. Claim ISSUE-2 with your own Session identity, implement it on main, preserve unrelated edits, run required checks and report."}
  ]
}
```

```sh
"$control" batch batch.json --timeout-ms 60000
```

Supply the Agent's actual advertised options; the example's empty list preserves
configured defaults. Shared fields are `agent`, `cwd`, `task_phase`, `options`, `timeout_ms`,
`context` and `parent_turn_id`. Each task accepts `id`, `name`, `prompt` and an
optional `issue` output label. All inputs validate before any RPC. Optional
`branch` checks the current Git branch before launch; it never switches branches
and does not lock Git against concurrent changes. No task is claimed by the
coordinator. Task choice stays in the project's bounded `br scheduler`/`br ready`
workflow; batch execution neither ranks work nor guesses capability eligibility.

For an ordinary batch the command starts/configures children via the existing owner and emits one JSON
line per operation after dispatch or failure. It exits nonzero on any failure
or uncertainty, retaining successful children. Its dispatch wait is at most 60
seconds, plus up to 5 seconds for the worker's final report, and does not cancel
children, even with `timeout_ms: false` in the manifest. Starts not yet sent at
the deadline are reported as not started. Permission waits remain visible.
After an unknown result, inspect the original ID or rerun the identical
manifest; never generate a replacement ID. Exact manifest retries reuse
existing operations, including failed ones. Completed children remain available.

## Review a whole batch once

To request coordination, include a single caller and give every task an
issue and permitted scope. For example, send this manifest with
`scripts/session-control batch -` after substituting your own raw ACP ID,
configured Agent and project path.

```json
{
  "agent": "codex",
  "cwd": "/absolute/project",
  "coordination": {"acp_session_id": "<your own raw ACP ID>"},
  "tasks": [
    {"id": "review-docs", "issue": "demo-1", "scope": "Read the tutorial only.", "prompt": "Identify an unclear step."},
    {"id": "review-tests", "issue": "demo-2", "scope": "Read tests only.", "prompt": "Identify a missing test."}
  ]
}
```

The helper submits one request and returns one receipt per ID immediately.
A `pending` row awaits an operator decision. The owner checks the entire
list before reserving any ID. Open `:LouiselmReviewAssignments` with either ID
to see the shared settings, context and individual instructions. **A** approves
all listed initial sends once. **R** rejects all. **q** leaves them pending.
Cancelling any pending member cancels the entire review. After approval, each
worker starts independently and cancellation targets only that operation.

To collect both reports, tell the operator to check worker Chats for
permission requests. Run one command in the same turn as the review request.
Both initial approval rows refer to the same decision. Ask only once.

```sh
scripts/session-control wait review-docs review-tests --follow --result --timeout-ms 180000
```

The three minutes include review and work. Keep each completed report while
the other worker runs. Check phase, delivery, stop reason and truncation
before combining the reports. Report rejection or cancellation explicitly.
At expiry, inspect only unresolved IDs. If approved, keep following unfinished
work within the agreed supervision time. Leave a pending review alone.

An ended coordinator turn won't wake on approval or completion. If stopping
with work outstanding, give the operator a message to send after the decision.
“Check review-docs and review-tests. Combine the reports. Do not start new
workers.” On return inspect both original IDs first.

A startup failure or uncertain reply on one row leaves other results intact.
An identical manifest returns current receipts, including failures. Changing
the list, order or assignment cannot reuse an approval. The optional Git
branch check happens in the helper before submission. It does not pin the
checkout while waiting for review.

## Recover after editor exit

Check `"$control" discover` for live Sessions and check for truncation.
Verify other owners separately to avoid duplicate resumes. To find candidates in an existing usage-history index, use:

```sh
louiselm-usage stats turns --group-by session_id,agent --fields session_id,agent,turns --limit 20
```

History is a bounded, potentially stale list of dispatched turns, not proof
that the Agent still has the Session. Durable LouiseLM turn Session IDs have
the form `louiselm:<agent>:<ACP id>` in that index. Confirm the Agent, ACP ID and
working directory independently. The turn projection supplies no working
directory. Never infer permissions or missing values. Create a recovery manifest containing 1–16 distinct operation IDs:

```json
{
  "sessions": [
    {"id":"<own-acp-id>:recover-1", "agent":"codex", "acp_session_id":"<stopped-acp-id>", "cwd":"/path/to/project"},
    {"id":"<own-acp-id>:recover-2", "agent":"codex", "acp_session_id":"<another-acp-id>", "cwd":"/path/to/project"}
  ]
}
```

```sh
"$control" resume-batch recovery.json --timeout-ms 60000
```

For one Session, `"$control" resume request.json` takes the same object without
the outer `sessions` array. Watch or inspect that operation until it settles.
The Lua action is `resume`; inspect the original
operation ID or resend the identical request if its outcome is unknown. A
successful result reports the local `session_id`, ACP state and payload-free
`queue` summary. Sessions attach in the background and no prompt is submitted.
An `already_live` result supplies the existing local Session ID. If the Agent
cannot restore saved permissions, `needs_resume_mode` includes its offered modes;
only an operator-selected `resume_mode` may replace them. Submit that explicit
choice under a new operation ID. Review any interrupted active queue entry in
Chat before dropping or resending it.

## One reviewed follow-up

Use the same editor, coordinator and IDs throughout. This example uses a
Codex coordinator with its own exposed `CODEX_SESSION_ID`, a configured
`copilot` worker and the checkout as working directory. Other Agents use
their own raw ACP ID. Never take it from focus or another Session.

The worker must be the original newly launched child, appointed and idle
with Auto off. Reloaded Sessions cannot qualify. Pending decisions, activity,
drafts, Staged context and queued work block delivery. This includes paused,
uncertain and recovery queues and pending replacements. The owner checks
again at dispatch. After human input, wait for idle and use handback.

**Stay in the same coordinator turn for both reviews.** Tell the operator
which command to use in a progress update. Run each submission and its
watch together as shown below. Let the tool wait for the watch to finish.
Do not end the turn at `pending` or ask for an “Approved” message. Allow
up to 60 seconds per watch and budget separately for tool startup and
submission. If a watch expires, follow the inspection steps above.
Stop on rejection, withdrawal, cancellation, failure or uncertain delivery.

**1. Create the relationship.** Resolve the coordinator as shown above and
check `scripts/session-control discover` for the worker and both review commands.
Keep Auto off. Leave its access and permission
settings alone. Have the coordinator submit this initial request.

```sh
jq -n --arg caller "${CODEX_SESSION_ID:?}" --arg cwd "$PWD" '{
  id:"worker", agent:"copilot", cwd:$cwd, name:"Review trial",
  coordination:{acp_session_id:$caller, issue:"demo-1",
    scope:"Reply with the requested word only. No tools or edits."},
  prompt:"Reply only READY. No tools or edits."
}' | scripts/session-control start - &&
  scripts/session-control watch worker
```

While the coordinator waits, the operator runs `:LouiselmReviewAssignments worker`
in the owning editor, checks the assignment and presses **A** to approve only
the initial prompt. Once the watch reports `phase=completed`, the coordinator
checks `inspect worker` for `delivery=sent`, an idle child, the correct coordinator
and no `live.coordination.blocker`. Leave the worker’s composer empty. A draft
or Staged context temporarily blocks proposals. Active turns, queues and
pending decisions must settle first. Never clear another person’s input.

**2. Create the pending follow-up.** The same coordinator runs the following.
Use a fresh proposal ID each time you want a new decision. Keep the exact
request and the launch ID for reconciliation.

```sh
revision=$(scripts/session-control inspect worker |
  jq -er 'select(.phase == "completed" and .delivery == "sent" and .live.state == "idle") |
          .live.coordination |
          select(.blocker == null) | .revision') &&
jq -n --arg caller "${CODEX_SESSION_ID:?}" --arg rev "$revision" '{
  id:"next", target:"worker", acp_session_id:$caller, if_revision:$rev,
  prompt:"Reply only CHECKED. No tools or edits.",
  context:[{name:"trial", text:"The requested word is CHECKED."}]
}' | scripts/session-control followup - &&
  scripts/session-control watch next
```

Watch the proposal ID `next`. Watching `worker` would immediately return
the completed initial turn. While `next` is pending, `inspect worker` shows
`live.coordination.proposal=next`. Its initial delivery stays `sent`.
A matching retry returns the original receipt. To replace the proposal,
run `scripts/session-control withdraw next "$CODEX_SESSION_ID"` while pending,
then inspect again and propose under a fresh key. Only the appointed live
Session can propose or withdraw. Ordinary delegation trusts the desktop.
A program with editor access can impersonate a Session or operate the controls.

**3. Review in the owning Neovim.** Run `:LouiselmReviewFollowup next`.
Check both names and identities, the issue, previous turn, age at opening,
permitted work, exact instruction and context. Agent options and LouiseLM
permission policy appear separately. Unadvertised upstream settings remain
unknown. Reject wider work and change scope separately. A Chat reply cannot
approve. **q** leaves the proposal pending, **R** rejects only this instruction
and **A** sends it once immediately if all checks still pass. Approval changes
no Model, permission, YOLO setting, issue status or claim.

The running watch returns the outcome for `next` without a chat reply.
The original receipt stays under `worker`. Check the distinct turn and one
visible instruction on the intended worker. A local write reports
`admission=dispatched` with `delivery=unconfirmed` until the reply. A peer
refusal proves delivery (`sent`) even when the operation fails. A lost reply
can leave `uncertain`. A pre-write conflict gives `not_sent`. Inspect the original
key after any helper timeout. If the editor restarted, a missing key leaves
the outcome unknown. Match the exact child ACP ID and recorded turn with
the outbound prompt and corresponding peer response before deciding what
happened. Never replay an uncertain instruction.

## Change coordination

Only the operator uses these commands in the owning editor. Replace `worker`
with the original ordinary start key and `ACP_ID` with the intended live
coordinator’s raw ACP ID. Each command applies immediately. Inspect the launch
afterward. No command sends an instruction.

| Command | Effect |
| --- | --- |
| `:LouiselmCoordinate worker appoint ACP_ID demo-1 Reply only` | Bind an unassigned worker to one coordinator, issue and scope. |
| `:LouiselmCoordinate worker transfer ACP_ID` | Replace the coordinator and retain the issue and scope. |
| `:LouiselmCoordinate worker rescope demo-2 Read the tutorial only` | Set the issue and work separately from transfer. |
| `:LouiselmCoordinate worker handback` | After a human instruction, wait for idle and explicitly return control. |
| `:LouiselmCoordinate worker revoke` | Invalidate unsent approval. An earlier write still stands and requires separate cancellation. |

Names and local numbers may change. Inactivity and assignment completion
expire neither the appointment nor a pending proposal. A lost relationship
requires fresh appointment. Reusing an ACP ID or loading history cannot
restore it. Keep the original operation and editor for this assignment.

## Limits and recovery

| Boundary | Limit or behavior |
| --- | --- |
| Operation records | 128 per configured owner registration; memory only, retained after completion/failure and kept read-only for the editor process across re-registration |
| Operation ID | 128 bytes; exact repeat returns the existing record; different request with the same ID refuses |
| Task/context | Prompt at most 64 KiB; at most 16 named text snapshots; combined prompt/context at most 256 KiB |
| Options | At most 32 distinct IDs, processed in caller order |
| Results/errors | Assistant tail at most 8192 bytes; error at most 1024 bytes |
| Child deadline | `timeout_ms` covers creation through initial-turn completion; default 300000, maximum 3600000; `false` explicitly means no deadline; expiry disposes a still-owned child |
| Local watch | Default/maximum 60000 ms per call; expiration does not cancel the child |
| Local wait | Default 60000 ms for all IDs together. Choose `--timeout-ms N` (1–2147483647) or explicit `--unlimited`. Each inspection has five seconds. Only `--unlimited` retries busy reads, for up to ten minutes without a reply. |
| CLI transport | JSON file/stdin at most 1 MiB; ordinary RPC calls have a 5-second client deadline; batch dispatch waiting is at most 60 seconds plus a 5-second reporting grace |

For an explicitly unlimited task, set `"timeout_ms": false`. No operation timer
is allocated. Cancellation and owner disposal still stop owned work and release
observers. This does not extend the bounded client/watch waits or create a
durable operation record.

Deadline expiry retains the reason in the Session snapshot and chat when it
disposes the child, and the operation reports the child's actual final status.
In a stopped ordinary Session with an ACP identity, click
**Resume this Session** or run
`:LouiselmResume` to load that conversation directly. The old view, draft and
staged context survive failed loads; successful loading replaces the view and
keeps the latest unsent input. Recovery never submits the interrupted prompt or
a queued follow-up automatically.

From an active Session, `:LouiselmResume` shows history for this workspace.
`:LouiselmResume!` always shows history across all workspaces. Both pickers
start with the newest conversations from each Agent. If there are more pages,
choose **Search full history** on the second line to load them. With Snacks,
press **Ctrl-L** to keep your search even when no recent conversation matches.
Press **Esc** to cancel while history loads.

The CLI passes request data to a fixed Lua call. A disposable client bounds
the wait. On RPC loss or deadline expiry, the editor may still act. Inspect
the original ID. Only an explicit no-record reply from the same editor
establishes absence there. For start or resume, retry only the identical
request in that process. Never issue a new ID to resolve uncertainty.

Re-registering with `setup()` leaves old receipts readable and inactive.
Restarting the editor loses them. A missing record after restart cannot
rule out a child or a sent instruction. Reconcile with the Agent before
taking further action.

Use `withdraw` while a follow-up is pending. The helper refuses ordinary
`cancel` on a follow-up. Later cancellation requires human control.

Cancellation while active requests normal Session cancellation; cancellation
before dispatch prevents later configuration callbacks from sending the prompt.
Do not equate a cancellation request with acknowledgement. Watch distinguishes
`cancelling`, `cancelled`, `failed` and `timed_out`; permission waits remain
visible in the Session status. Choose a finite monitoring budget independently
of the child's deadline. No live snapshot or local disposal return proves
containment or remote Provider cancellation.

## What the operator sees

Chat records a dispatched instruction once, including in Markdown export.
An ACP echo adds no copy. Rejection or cancellation before dispatch leaves
no submitted prompt. Cancellation after dispatch keeps it. The operator's
draft stays separate. Default audit logs omit prompts and result tails.

`parent_turn_id` only correlates work. It grants no budget or authority.
For a takeover, use Handoff with an operator instruction and the reviewed
compacted transcript.

## When a worker stops

Check the last admission, turn and tool effects before considering a retry.
A ready Session can have a failed turn. Respect a refusal. Missing or stale
limits, token counts and context occupancy cannot establish quota.

- For reported temporary capacity, respect the retry time or use bounded
  backoff. Only with authority and time left, try one same-Model continuation
  after checking what ran. Return the work if capacity is still unavailable.
- For a fresh exhausted [Account limit](account-limits.md), report the
  window and reset time. Return held work before a long wait. Check again
  at reset. Extra spend and Account or Provider changes need explicit approval.
- At 128 operations, inspect existing IDs. Closing a Chat frees no ID.
- Report held resources and claims. The worker records its evidence and
  remaining work before returning its own claim with `br update --if-unchanged`.
  Follow [QA transfers](agent-workflow.md#qa-transfers). A failed turn
  never transfers ownership.
