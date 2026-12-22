# Session delegation: recipe and AX review

This checkout provides `require("louiselm").session_control(request)` and
`scripts/session-control` for scoped delegation through the editor's configured
Session owner. The recipe comes from the maintainer's 2026-10-13 Botanotype QA
Session. Implementation is tracked in **louiselm-6twgs**, with the prompt-history
defect in **louiselm-jzw3h**. Ordinary delegation does not establish containment,
a capability envelope, or a Run.

The `louiselm-sessions` skill is installed from the maintainer's dotfiles catalog.
Updating a checkout or installing a skill does not replace loaded Lua modules.
Use the normal plugin update and editor restart before invoking the new API;
a missing API is reported explicitly. Implementation and offline verification
do not modify the maintainer's live editor.

## What happened

Parent `codex/01a133f2-4eb1-7fe2-91c4-69566beb7056` created child
`codex/01a1342b-4d8c-7510-a0d5-b46741cdcbc0` after the maintainer requested
a separate QA Session using Astra / max / Full access in the same Neovim.

| Observed step | Evidence / significance |
| --- | --- |
| Discover running editor and APIs | `$NVIM`, installed code reads, current Session inspection |
| Create visible child | `LouiselmSessionNew`, inspect picker window, select `codex`, find new ACP ID |
| Configure child | Rename; set `model=gpt-6-astra`, `reasoning_effort=max`, `mode=agent-full-access` sequentially |
| Check before dispatch | Require `ready`, `current_turn=0`, and all three confirmed option values |
| Send scoped assignment | Direct `Session:prompt()` with a 2,332-byte task brief |
| Verify first turn | Inspect child status, turn identity/options and buffer |

The setup turn contains **26 tool calls**, including **12 Neovim RPC calls**
whose command strings total **9,903 UTF-8 bytes**. These are observed command
counts/bytes, not token usage or a prediction of savings. Most of the avoidable
work was discovering the control path, driving the picker, and repeating lookup
and option checks. The task brief itself carried useful scope and acceptance.

Primary local evidence (private logs remain in place):

- Parent: `~/.local/state/acp-llm-adapter/proxy/sessions/01a133f2-4eb1-7fe2-91c4-69566beb7056/log.jsonl`.
  Creation request is the user turn at `07:25:01.763Z`; dispatch tool ID is
  `exec-e5eba311-87d7-4ebe-bcb1-d3de9c08ca6a`.
- Child: same root, `sessions/01a1342b-4d8c-7510-a0d5-b46741cdcbc0/log.jsonl`:
  option requests at lines 3/5/7; `session/prompt` at line 9, `07:33:44.572Z`.
- Construction: same root, `connections/c9b833a4-980f-4812-a213-4eea48a2224b.jsonl:4`.
  It records `session/new` with `/home/lotso/code/botanotype` as cwd.
- Screenshots: `~/Pictures/scrot/20261013_0934_1920x1200_1791876881.png`
  (child) and `20261013_0934_1920x1200_1791876892.png` (parent, line 828).

The complete original prompt reached the Agent. Its absence from the child
chat is **louiselm-jzw3h**: direct Session submission bypasses Chat's pending
submission, local transcript record and staged-context consumption. The
`> [context: AGENTS.md]` line is an untouched composer. It is not the submitted
assignment. The wire prompt has one text block, not that queued attachment;
native Agent instruction loading is a separate mechanism.

The diagnosis used installed revision `025a0c5e`, before this fix.
See `lua/louiselm/ui/chat/init.lua` (`submit_prompt`, `accept_prompt`,
`settle_prompt`, `Chat:new_session`), `session/lifecycle.lua` (live user-echo
suppression), and `session/transcript.lua`. The live Chat's export/Handoff also
depends on that missing local transcript entry. Resumed history was not tested.

## Concrete recipe

### Check whether the task requires protection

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
Session in this editor. Missing or stale IDs and assignments without approval
fail before launch. The ID cannot authenticate a caller. Scope describes work
and changes no permissions. Omit the object for immediate uncoordinated work,
including when your Agent exposes no ID.

### Review one initial assignment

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
operator which operation is waiting and start watching it in the same turn.
For this example run `scripts/session-control watch review-docs-1` immediately.
The operator opens
`:LouiselmReviewAssignments` for the oldest request or supplies an operation
ID. Check the exact inputs. Press **A** to approve once, **R** to reject or
**q** to leave pending. A chat reply cannot approve. The launch deadline
starts on approval. The worker keeps the declared Session as sole coordinator.
This grants no follow-up. Inspect the same operation to check `delivery` and
`live.coordination`. Cancel before approval to withdraw. Never replay an
uncertain send. Identical retries return the original receipt in this editor.

### Launch an ordinary Session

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
  "cwd": "/home/lotso/code/botanotype",
  "name": "Botanotype QA",
  "options": [],
  "prompt": "Read AGENTS.md and required references. Use louiselm-qa-review for ISSUE at COMMIT. Prepare the first human QA round, then wait for the maintainer. No fixes, commits, paid calls, hardware operation or further children.",
  "timeout_ms": 300000
}
```

Use `options` only for requested, advertised choices, as an ordered array of
`{"id":"…","value":"…"}`; values may also be booleans. Model changes precede
dependent effort settings. The observed QA choice was `model=gpt-6-astra`,
`reasoning_effort=max`, `mode=agent-full-access`; those are evidence for that
Agent, not universal option IDs. The controller confirms each replacement list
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

### Sharing a Codex process

Each Session starts its own Agent process by default. To try sharing, add
`share_delegated_process = true` to the existing `agents.codex` entry in
`setup()`. The setting applies to new workers after setup. It does not merge
running processes.

Workers started or resumed through Session control can then use one
`codex-acp` process and its native `codex app-server` for the same configured
Agent and exact absolute working directory in one registry. Headless callers
identify workers with `{ delegated = true }` in `create_session` or
`load_session`. Open the coordinator through Chat to give it a dedicated
process. Broker-managed and Contained Sessions, selected-content attempts,
and calls with a per-Session environment or permission policy, disabled MCP
or a relative working directory keep dedicated processes.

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

### Quiet supervision

After dispatch, supervise one or more distinct operations with one call.

```sh
"$control" wait task-1 task-2 task-3 --timeout-ms 300000
```

`wait` inspects each outstanding ID in turn, pausing about 250 ms between
rounds. It prints one compact JSON line per ID in observed order. There is
no global completion order. A terminal receipt wins even if a later turn
needs help. Otherwise an operator decision yields `outcome=blocked` with
`blockers` such as `permission` or `approval`. Relay the decision promptly.
The call keeps listening for the other IDs. After intervention, wait again
only for unfinished operations. Use `watch` for progress or to continue
through a pending approval in the same coordinator turn.

Check each line for the phase, available Session and turn IDs, admission,
delivery, stop reason and error. Unknown IDs report `outcome=unknown`.
On deadline, stalled RPC or editor loss, each remaining ID reports uncertainty.
Inspect the original IDs before proceeding. Waiting never starts, retries
or cancels work. Failed, timed-out or unknown operations cause a nonzero exit.
Blocked and cancelled operations can exit zero.

### Reading progress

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

### Read-only option discovery

```sh
"$control" discover
"$control" discover codex
"$control" discover codex '<local-session-id>'
"$control" discover codex '<local-session-id>' model
```

These return configured Agent names with every live Session (each tagged with
its `agent`), then that Agent's Session IDs/current values, then an explicitly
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

### One-command background batches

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
configured defaults. Shared fields are `agent`, `cwd`, `options`, `timeout_ms`,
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

### Review a whole batch once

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

Use `inspect` or `watch` on each original ID. A startup failure or uncertain
reply on one row leaves other results intact. An identical manifest returns
current receipts, including failures. Changing the list, order or assignment
cannot reuse an approval. The optional Git branch check happens in the helper
before submission. It does not pin the checkout while waiting for review.

The offline five-child CLI gate measured **one helper invocation, 1,610 output
bytes and 320 ms** on this host. It also checks exact retries, selected options,
cwd, `main`, one visible prompt per child, and unchanged draft/focus/windows.
The historical live launch used 34 model responses, 49 shell invocations,
280,648 retained tool-output bytes and 575,309 ms. These are different workloads
(offline mock versus live Agents); this proves the deterministic launch path,
not a real-Provider speedup or token/billing savings. Worker implementation
consumption is outside the launch measurement.

### Recover after editor exit

First list currently live Sessions with `"$control" discover` so they are not
resumed twice. To find candidates in an existing usage-history index, use:

```sh
louiselm-usage stats turns --group-by session_id,agent --fields session_id,agent,turns --limit 20
```

History is a bounded, potentially stale list of dispatched turns, not proof
that the Agent still has the Session. Durable LouiseLM turn Session IDs have
the form `louiselm:<agent>:<ACP id>` in that index. Confirm the Agent, ACP ID and
working directory from the available history; do not infer missing values or
permissions. Create a recovery manifest containing 1–16 distinct operation IDs:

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

### One reviewed follow-up

Use a fresh configured Neovim with the updated plugin and its own ordinary
coordinator Session. Leave any older editor running. The steps below use
a Codex coordinator with its own exposed `CODEX_SESSION_ID`, a configured
`copilot` worker, the checkout as the working directory and fresh operation
IDs. The coordinator runs the shell commands through its tools from that
checkout. Other Agents can use their own raw ACP ID. Never copy an ID from
focus or another Session. Keep the same editor, coordinator and IDs throughout.

**Stay in the same coordinator turn for both reviews.** Tell the operator
which command to use in a progress update. Run each submission and its
watch together as shown below. Let the tool wait for the watch to finish.
Do not end the turn at `pending` or ask for an “Approved” message. Allow
up to 60 seconds per watch and budget separately for tool startup and
submission. If a watch expires, follow the inspection steps above.
Stop on rejection, withdrawal, cancellation, failure or uncertain delivery.

**1. Create the relationship.** Resolve the coordinator as shown above and
check `scripts/session-control discover` for the worker and both review commands.
Use an Agent with automatic Model selection off. Leave its access and permission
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

### Change coordination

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
restore it. Keep the original operation and editor for this trial.

### Limits and recovery

| Boundary | Limit or behavior |
| --- | --- |
| Operation records | 128 per configured owner registration; memory only, retained after completion/failure and kept read-only for the editor process across re-registration |
| Operation ID | 128 bytes; exact repeat returns the existing record; different request with the same ID refuses |
| Task/context | Prompt at most 64 KiB; at most 16 named text snapshots; combined prompt/context at most 256 KiB |
| Options | At most 32 distinct IDs, processed in caller order |
| Results/errors | Assistant tail at most 8192 bytes; error at most 1024 bytes |
| Child deadline | `timeout_ms` covers creation through initial-turn completion; default 300000, maximum 3600000; `false` explicitly means no deadline; expiry disposes a still-owned child |
| Local watch | Default/maximum 60000 ms per call; expiration does not cancel the child |
| Local wait | Default 60000 ms for all IDs together. Choose `--timeout-ms N` (1–2147483647) or explicit `--unlimited`. A separate five-second watchdog still bounds each inspection. |
| CLI transport | JSON file/stdin at most 1 MiB; ordinary RPC calls have a 5-second client deadline; batch dispatch waiting is at most 60 seconds plus a 5-second reporting grace |

For an explicitly unlimited task, set `"timeout_ms": false`. No operation timer
is allocated. Cancellation and owner disposal still stop owned work and release
observers. This does not extend the bounded client/watch waits or provide Run
supervision, containment or a durable operation record.

Deadline expiry retains the reason in the Session snapshot and chat when it
disposes the child, and the operation reports the child's actual final status.
In a stopped ordinary
Session with an ACP identity, click **Resume this Session** or run
`:LouiselmResume` to load that conversation directly. The old view, draft and
staged context survive failed loads; successful loading replaces the view and
keeps the latest unsent input. Recovery never submits the interrupted prompt or
a queued follow-up automatically. Managed Sessions use their Run recovery.
`:LouiselmResume!` always opens the history picker across all workspaces.

The CLI sends a fixed Lua call with request data as RPC arguments. A separate
disposable client enforces deadlines even when the hosting editor stops
responding. A timeout reports the original ID and unknown outcome. A busy
editor (an open prompt or long command) causes it: the request may still run
when the editor is free, or Neovim may drop it once the client has gone; both
were observed (louiselm-ungwb). Inspect the original ID, or resend the identical
request: an exact repeat never launches twice. Never allocate a new ID to retry
an uncertain start.

Operation records survive `setup()` re-registration read-only for the life of
the editor process: an old ID returns its last snapshot and never relaunches.
An unknown ID therefore means no request with that ID has reached this editor,
so repeating an identical start or resume in that editor is safe. After an editor restart the records
are gone; an unknown ID there is not permission to recreate a possibly existing
child.

Cancellation while active requests normal Session cancellation; cancellation
before dispatch prevents later configuration callbacks from sending the prompt.
Do not equate a cancellation request with acknowledgement. Watch distinguishes
`cancelling`, `cancelled`, `failed` and `timed_out`; permission waits remain
visible in the Session status. Choose a finite monitoring budget independently
of the child's deadline. No live snapshot or local disposal return proves
containment or remote Provider cancellation.

## Following up and closing delegated Sessions

Design review for **louiselm-6twgs.3**, 2026-11-26.

### Original behavior at design review

The installed package (`20096991`) and checkout (`a1d5465c`) have identical
helper and controller files. `start`/`batch` launch children, `discover`
reads advertisements, and `inspect`/`watch` report the original operation.
In `lua/louiselm/ui/session_control.lua:530`, normal success calls `finish`
without cleanup. It releases the observer and clears `op.session` (407–417).
Terminal `cancel` reaches disposal only if unsuccessful cleanup retained that
reference (668). Normally it returns the frozen result. Active cancel targets
the owned turn.

Humans can submit in Chat and use `:LouiselmSessionClose` with explicit local
IDs and Close/Keep confirmation. `Chat:submit(text)` writes the current
composer. The orchestrator needs separate operation, Session and issue lookups,
plus slot status for a VM. The helper has no addressed follow-up or verified close.

`Session:prompt` can deliver its completion callback directly from ACP stdout.
Capture the stop reason there and use `vim.schedule` to run `vim.fn.writefile`
on Neovim's main loop. If the receipt is missing, look up the follow-up turn's
dispatch and its matching ACP response before deciding whether to retry.
Session 25 returned `end_turn` before its receipt write raised `E5560`
(`louiselm-6twgs.4`).

### Proposed controls at design review

**1. Can the orchestrator send the next message?** Add `followup FILE` to
`scripts/session-control`. Extend `inspect <launch-id>` with live parent/child
ACP identities, latest turn, revision, blockers and permitted action alongside
the original result. Bind control to the verified caller and operator's scope
at launch. Neither the key nor `parent_turn_id` grants authority. When 53
became 76 the same ACP actor could continue monitoring (`louiselm-qbr.12:5696`).
A different actor needs an explicit transfer naming child, issue, turn and scope.

Both new commands take an action `id`, original `target` launch ID and
`if_revision` from live inspect. At the point of action the configured owner
rechecks registration, child ACP, turn and Chat input/queue state. Follow-up
sends explicit text/context through the idle Session's admission and Chat's
`prompt_dispatched` event. Return the new turn ID and delivery outcome.
A human takeover, draft, staged skill/context, queued work, active turn or
pending decision yields a conflict. In 55 the original `qbr12-recovery-1`
was terminal (`failed/ready`), yet the person who continued it still had a
live worker on `louiselm-qbr.12.4.11`.

Identical retries return the original receipt. Changed input conflicts. Inspect
the same action ID after a lost reply. A lost registration leaves delivery
unknown. Reconcile with the live owner and issue before explicit rebinding.
A stopped, loadable conversation already has the operator-directed Resume path.

**2. Can it close a finished child?** Add `close FILE` with the same guards
and a reference to accepted work or a handback. The skill checks the delivered
scope or recorded remainder, claim disposition and resource receipts. The
owner checks for a later turn, visible human work, draft, queue and pending
decisions. Missing proof or takeover returns “keep” with a reason. Await the
`Session:dispose` callback and saved-queue fence, recheck the view, and report
Session disposal and view removal or retention separately from external
cleanup. A missing view without an owner receipt, or a failed callback, leaves closure unconfirmed.

A grill can launch with “return on final confirmation.” Its usual final
“Confirm and return” records decision revision, Session and turn and authorizes
closing that view once idle. A new draft, later human turn or “keep discussing”
wins. An unplanned takeover lasts until the person hands the child back.

74's operation still reads `completed/ready` after manual close. Its exact
`8df311cf` gates, two returned claims and cleaned VM established handback while
integration stayed open (`louiselm-qbr.12.4.15.5:5913,5917`,
`louiselm-qbr.12.4.15:5920`). When issue, inputs, environment, issuer and
result match, consume confirmed evidence directly. Examples include the
confined controls in `louiselm-6twgs.1`, human-confirmed prompt/draft/export
in `louiselm-6twgs.2` and `louiselm-jzw3h`, two-guest pairing receipts in
`louiselm-qbr.12:5661` and the host-scope decision in `louiselm-qbr.12.4.13`.
Installed writer integration, physical acceptance (`louiselm-qbr.12.22`) and
historical-cause judgment (`louiselm-qbr.12.48`) have separate gates.

**3. What if the worker cannot take another turn?** 46 needed a maintainer
relay after a policy interruption and held a disposable VM until handback
(`louiselm-qbr.12.48:5360`). This supplied no quota diagnosis. A failed turn
can leave a ready Session and record measured usage once. Surface the Session's
typed failure (ID, revision, severity, title) and admission in the receipt.
Today the helper reduces the diagnostic to text. Show an unclassified title as such.

| Evidence | Next action |
| --- | --- |
| Reported temporary Model/Provider capacity | Honour a retry time or bounded backoff. With authority, try one same-Model continuation within the deadline after checking what ran. Hand back if still unavailable. |
| Fresh exhausted bucket from Agent-advertised ACP `accountLimits` | Show the window and reset. Return held work before a long wait. Recheck at reset or use an approved alternative. Extra spend, account or Provider changes need explicit authority. |
| Refusal, uncertain delivery or missing/stale limits | Respect the stop. Reconcile action, turn and tool effects. Never replay potentially effectful work or infer quota from tokens or context occupancy. |
| Local limit | At 128 operation IDs, inspect existing work and stop allocating IDs in that registration. At the VM cap/disk floor, wait or release an owned slot. Closing a Chat frees neither reservation. |

Wake the parent ACP's bounded watch with a typed change. On reconnect inspect
outstanding conditions by child/turn/revision. After registration loss, use
recorded turns, Beads and slot receipts, retaining unknowns. Only when a person
must act, show one updated status with cause, retry/reset time, held resources
and the decision needed. Reuse the Session-failure Attention item where applicable.

The child records the commit, evidence and remaining work, then returns its own claim with
`br update --if-unchanged`. The verified VM holder runs
`scripts/launcher-vm --slot cleanup` and checks the allocation is absent and
unit inactive. To release without a Model turn, let the holder enroll a
release-only action at allocation. Under the slot locks recheck owner, exact
allocation, quiescent gate and permission to discard. Keep base and logs.
Existing `--slot cleanup --gone` checks the whole pool for provably gone owners.
Protect live/unknown holders and retained/persistent guests.

A future exact-claim return without a Model turn needs tracker support for
one-use authority from the holder, bound to issue, assignee and version, audited
under the actual caller. A changed claim conflicts. Until then report “claim
retained” and its holder. Current takeover requires a fresh liveness snapshot,
`abandoned_likely`, policy permission and guarded reclaim.

**4. Can coding and grills use different defaults?** Propose optional
`agents.<name>.delegation_defaults` keyed by declared phase. Coding
(`implementation`) could select **6.1 Terra / max**, a grill (`design`)
**6.2 Astra**. Inherit unspecified effort and access. Read-only discovery confirmed this review's explicit
**6.2 Astra / max / Full access**. Codex Auto is
unset in the maintainer's configuration.

Explicit launch values win, then applicable phase preferences, then Agent
defaults. Set Model first, validate dependent effort against the replacement
advertisement and confirm the final tuple before dispatch. An unavailable
requested value keeps the brief unsent. Show phase, effective Model, effort,
access and each value's source in Chat and inspect. Apply presets at creation.
A manual Model or effort choice pins the whole pair in Auto. Preserve
permission policy, advisory phase ranking
(`louiselm-mubf`) and opt-in qualified Auto (`louiselm-economical-routing-1ig31.1`).

### Implementation order and acceptance

1. **Inspect and follow up.** With mock ACP, switch focus and lose an ACK.
   Retry once and require one exported instruction, the right child and intact
   draft. Exercise 55's takeover and 53/76's stable ACP.
2. **Close.** Replay 74's handback and a grill's final confirmation. Compare
   clean disposal with typing during close and a failed disposal fence.
3. **Recover.** Exercise overload with quota left, exhaustion and 128 spent
   IDs. Reconnect the parent and require one actionable status. Use a 46-style
   slot and a changed claim to check exact release, refusal and retained ownership.
4. **Configure defaults and update the source-catalog skill.** Check unset,
   coding, grill, override and unavailable effort on single and batch starts
   against the dispatched turn or unsent brief.

### Operator choices

Choose which assignments close on verified handback, which grills return on
confirmation, the retry budget and approved alternatives, and the phase
preferences. A standing choice covers matching children. With matching
receipts the target is one inspection and one guarded action plus its result,
with zero human relays or manual closes.

## AX rationale and skill ownership

The configured-owner facade replaces source archaeology, picker keystrokes,
window-focus targeting and repeated Session lookups. Its implementation stays
private; callers need only data, operation IDs and the public reference.
Existing typed events feed compact records. Operation ownership releases its
observers and timers at completion, cancellation, disposal or deadline.
Prompt payloads and result tails are not added to default audit logs.

The **louiselm-jzw3h** fix observes dispatched prompts at the shared Session
boundary. Chat can record/render direct submission once, preserve unrelated
drafts and deduplicate live ACP echoes. Rejected or pre-dispatch-cancelled
prompts create no submitted history; cancellation after dispatch retains it.
The maintainer confirmed the original visible prompt, draft/context preservation
and Markdown export in **louiselm-jzw3h** and **louiselm-6twgs.2**.

For multiple workers or durable supervision, compose the existing
`workflow.Run` ownership/cancel/Park lifecycle and generated-work ledger.
`parent_turn_id` is correlation, not a budget or authorization. Starting a new
task is delegation; canonical **Handoff** remains a takeover with the operator
instruction and reviewed compacted transcript. The skill translates intent
into existing controls; it owns no second scheduler, policy or durable store.

`louiselm-sessions/SKILL.md` is maintained in the dotfiles Agent Skills catalog
and generated/installed through that catalog's normal workflow. It points to
the installed helper and keeps mechanics in plugin code. This guide documents
the implementation and evidence; it does not duplicate the installed skill.

The compact brief from the observed task remains a useful example:

> In /home/lotso/code/botanotype, use louiselm-qa-review to prepare the first
> human QA round for commit 931418e / botanotype-resin-workbench-252.8.6.
> Read AGENTS.md and required references. Check complete-set selection, immutable
> export retrieval after restart, and historical/stale handling. Prior software
> gates reportedly passed; physical printer acceptance remains unverified.
> Preserve other Sessions' A4 work. Deliver the QA plan path and first test
> steps, then wait for the maintainer. No fixes, commit/push, paid AI calls,
> printer operation or further children. Record confirmed bugs under your own
> Session identity.

## Verification

| Slice | Acceptance |
| --- | --- |
| Prompt visibility (louiselm-jzw3h) | Direct submission appears once before its answer and in Chat export; unrelated draft survives. Rejection or cancellation before dispatch creates no submitted history; cancellation after dispatch retains it. ACP echoes never duplicate it. Maintainer confirms the screenshot reproduction. |
| Configured-owner controls | Two concurrent children receive their own cwd/options/brief despite focus changes. Missing options, initialization/configuration failures, permission waits and uncertain writes yield bounded, attributable results. Retry cannot duplicate an admitted operation. |
| Skill packaging | The installed catalog skill performs the same QA delegation without source archaeology or picker manipulation; report measured calls/bytes separately from tokens. |

Executable slices follow `docs/agent-testing.md`: red/green focused Session and
Chat regressions with the mock ACP Agent, complete Lua suite, StyLua, LuaLS,
generated API/type/doc checks, and applicable installed gates. The accepted
initial-turn skill exercise and visible prompt/context checks are recorded in
**louiselm-6twgs.2**. Follow-up approval has separate configured-owner tests. Verified close remains a proposal.
Disposable mock-Agent checks are not evidence of live Provider behavior or the
maintainer's installed plugin revision. Documentation and generated output need
no artificial failing behavior test.

The installed skill was exercised by an independent consumer in a disposable
editor with an offline ACP peer. Five command invocations (two helper/identity
queries, start, watch, result inspection) used 866 UTF-8 command bytes and an
809-byte request. The supplied advertised Model/effort/mode were confirmed;
one prompt appeared before its reply, and the parent buffer/focus survived.
This differs from the historical task and is not a token-savings measurement
or evidence that a real QA deliverable was accepted.

AX checklist reviewed: clear Session/Chat/Run ownership and dependency direction;
explicit IDs and authority boundaries; one configured control path; state before
mutation and outcomes afterward; bounded errors/retries/cleanup; discoverable
catalog entry and API reference; event-based, bounded output; existing lifecycle
and tests reused; delivery ordered from visible correctness to usable controls
to skill packaging. The documented request schema and CLI are the supported
control surface; UI ownership and transport mechanics stay implementation details.
