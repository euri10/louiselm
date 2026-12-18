# Agent workflow

Required by [AGENTS.md](../AGENTS.md) before tracker mutations, claim decisions,
QA transfers or live-instance diagnosis. Read once before applicable work.

## 2. Work Tracking

Work is tracked in beads (`br`). `.beads/` is committed; its JSONL export is the
shared record across sessions, agents, and adapters.

When asked to recommend or list the next best task(s), that is a read-only
triage answer: report issue ID(s), priority, and one-line reasoning, and stop.
Do not claim, implement, or commit work unless asked to proceed.

- Run `br robot-docs guide` for command syntax. Use the bounded query recipes in
  [AGENTS.md](../AGENTS.md) before loading full issue records.
- Discover work with `br ready`. Triage with `bvr --robot-*` flags only; bare
  `bvr` opens a blocking TUI.
- Pass `--actor "<your session id>"` to every mutating `br` command — `create`,
  `update`, `close`, `delete`, `comments add`, `dep add`, `label add` — not just
  claims. The actor is your adapter's session identifier (Claude Code exports
  `CLAUDE_CODE_SESSION_ID`; other adapters may name their session, e.g.
  `deepseek/session-<uuid>`). It must point at a transcript someone can actually
  open. If the adapter exposes no id, use the LouiseLM handle recipe below
  when available. Do not use the OS username, `br config`'s `_computed.actor`,
  the br skill's `BR_ACTOR:-assistant` fallback, or `robot-docs`' `$AGENT_NAME`.
  None identifies your Session.

Adapter lookup recipes:

- Claude Code: use `claude/<CLAUDE_CODE_SESSION_ID>` when that variable is
  present. Claude's `--resume` and `--continue` options refer to persisted
  sessions, but do not replace the current session ID with one copied from a
  session picker.
- LouiseLM ACP sessions (including OpenCode, Codex, DeepSeek, and Copilot):
  resolve your own ACP session id with `session.identity()`. If the adapter
  exposes no id, use your tool shell's `LOUISELM_SESSION_HANDLE` with
  `session.identity_from_handle()`. Both recipes are in
  [Live-instance introspection](#live-instance-introspection), including
  offline attribution for sandboxed callers. Never ask which chat is focused.
  Focus follows the maintainer's window, not the Agent
  that is calling, so a focused-chat lookup names an arbitrary Session whenever
  more than one is live (louiselm-hmmc). Codex exposes its id as
  `CODEX_SESSION_ID` in the shell it spawns for a tool call, not in its own
  process environment, and that value equals the ACP session id (verified
  2026-09-07).
- OpenCode outside LouiseLM: `OPENCODE=1`, `OPENCODE_PID`, and
  `OPENCODE_CLIENT=acp` identify the process, not the current session.
  `opencode session list --format json` is an inventory, not proof of which
  session is current; use an ID from the current interaction or ask.
- Codex outside LouiseLM: `codex agents` lists persisted local sessions, but
  a listed ID is not current-session attribution by itself. Use the current
  interaction's `codex/<id>` or ask when it is not exposed.
- DeepSeek, Copilot, and any other adapter: a historical `deepseek/<id>` or
  `copilot/<id>` actor proves only the stored shape. Use the exact ID exposed
  by the current interaction or resolved through its LouiseLM handle. Never
  synthesize one from a process name, PID, or old Beads record.

Bare UUIDs and `assistant` actors are legacy records, not valid sources for a
new mutation. If no recipe yields an attributable current ID, stop and ask the
maintainer rather than falling back to one.
- Claim work with `br update <id> --claim --actor "<your session id>"`, never
  with a bare `--status=in_progress`. `--claim` atomically sets the assignee to
  the actor, which is the only thing that makes a claim attributable, and it
  refuses to overwrite a live claim. `bvr` suggests the bare
  `--status=in_progress` form in its `claim_command` field; do not copy it.
- Read the graph through `br` and `bvr`, never by parsing `.beads/*.jsonl`.
- File findings as beads before fixing them, including work deliberately
  deferred. File before the fix, while the failing evidence still exists: the
  log line, payload, or hung process that proves it disappears the moment it is
  repaired. A finding that survives only in a transcript is lost, and deferred
  work that is not filed becomes work that never happens.
- Emit, don't narrate: if you could not complete the work you claimed, or you
  noticed something outside it, file or update a beads issue before ending the
  session. Do not leave either as a comment, a handoff summary, or a transcript
  note — those are read by no one and no command. The test for label versus
  blocker: does something have to change before anyone can do this? Yes is a
  dependency; model it as one. No — a standing requirement or missing
  capability rather than something to unblock — is a label. `needs-capability:*`
  is the namespace for the second case (e.g. `needs-capability:image-generation`
  for work only an agent with raster image generation can do); attach it and
  move on, do not restate the requirement in prose.
- Model aggregate completion with one dependency direction. Do not combine a
  child's `parent-child` dependency on its aggregate with the aggregate's
  explicit dependency on that child: `br ready` treats both as blockers while
  `br dep cycles` does not report the mixed-edge deadlock.
- Prefer finishing **your own** in-progress work to starting new work, even
  when triage ranks an unstarted issue higher. Scoring rewards unblocking
  leverage and cannot see that a claimed issue is half-done. This preference
  covers only issues you claimed; another agent's claim is not your backlog.
- Before working an issue that is already `in_progress`, run
  `./scripts/agent-liveness-snapshot --status`. This project does not use
  Agent Mail and will not; the script supplies the reservation snapshot
  `br coordination status` needs by reading each session's transcript mtime,
  and without it every claim classifies as `no_mail_snapshot` and no claim can
  ever be released. Do not call `br coordination status` bare, and never hand
  it an empty snapshot: an empty file asserts that no session is alive, which
  makes age the only evidence and takes work away from an agent that is simply
  busy. A session counts as gone after 45 minutes of transcript silence
  (`LOUISELM_LIVENESS_WINDOW_MINUTES`). An assignee the script reports as
  unresolved on stderr has no transcript to judge, so treat its claim as live.
  The helper supplies both reservations and agent heartbeats, with unknown
  ownership as the fallback: unresolved or omitted holders cannot become
  reclaimable just because their issue is old. It includes assigned open and
  blocked issues, not only `in_progress` claims.
  A live claim belongs to its holder: pick something else. A claim is eligible
  for takeover only when its classification is `abandoned_likely` and
  `reclaim_allowed_by_policy` is true. That flag alone is not enough — br also
  sets it at `stale_candidate`, two hours in, and this project requires the
  eight-hour `abandoned_likely` bar as well, so that a takeover needs both a
  silent transcript and a silent issue. Age alone is not permission either:
  `no_mail_snapshot`, `ambiguous`, `fresh`, and
  `blocked_by_active_reservation` remain protected regardless of age.
  Raw `br coordination status` can suggest reclaim even when an open
  dependency prevents it (louiselm-moa3w). The helper checks
  `br blocked --limit 0 --json` in the same workspace. For a blocked
  candidate it keeps the liveness classification, names the blockers in
  `reclaim_blocked_by`, sets `reclaim_allowed_by_policy` to false and
  withholds `reclaim_issue`. Leave the claim alone until the blockers
  resolve. If either read fails, regenerate evidence before proceeding.
  Use `--status` for a summary or `--status --json` for full advice.
  The helper no longer forwards arbitrary arguments to just one read.
  Reclaim uses the guarded `br coordination reclaim` command (upstream
  `5830c1e4`, not release 0.7.6). The qualified build includes the digest
  compilation fix recorded in `louiselm-0rm1a`. Its runtime tables are not
  readable by release 0.7.6 (`louiselm-p66pj`): all shared-tracker callers must
  use the coordinated build. Never roll back only the executable; reconcile
  any later writes before restoring a paired tracker/binary backup.
  Immediately before an authorized takeover,
  regenerate `./scripts/agent-liveness-snapshot --status --json`, check both
  eligibility fields, and proceed only with that issue's suggested
  `reclaim_issue` command. Dependencies can change between reads.
  A guarded refusal still wins.
  Bind its `AGENT_NAME` to your verified Session identity, not a fallback.
  The helper retains private snapshot files at the path printed on stderr so
  reclaim can reread them; remove that directory after the operation. Never
  reuse old advice or snapshots after a pause: br rereads snapshot files, not
  the transcripts they describe. Preserve the expected-assignee, updated-at,
  workspace and database guards. Do not add a separate audit comment or clear
  the assignee first: reclaim audits and transfers ownership atomically, and
  any intervening issue change must reject the handoff. A conflict means
  regenerate evidence, not remove a guard. Reclaim changes status to
  `in_progress`; do not reclaim a blocked issue merely to clear its stale
  holder. `br scheduler` already excludes claimed work and
  explains its ranking, so prefer it over hand-scanning
  `br list --status in_progress`. With br 0.5.12, scheduler labels are populated (verified against `br show`,
  louiselm-scheduler-labels-xw1i). Use `br ready --label-any
  needs-capability:<name> --limit 5 --json` for capability-specific discovery;
  scheduler has no label filter.
- Keep durable context in the repository, never in an agent's private memory.
  Context anchored to one issue belongs in `br comments`; a standing convention
  belongs in AGENTS.md or its applicable required reference. Anything an agent knows that another adapter cannot
  read is a defect in the record.
- Before release or close, account for your scratch per
  [testing](agent-testing.md#scratch-ownership). Remove your disposable build
  outputs after writers exit. Keep cited evidence separate. For anything
  retained, record the exact path, owner, size, reason and cleanup decision
  still needed. Never prune another Session's cache or a VM backing chain.
- Before running `br close` on a `bug`, `task`, or `feature`, route what the
  work taught: issue-local evidence and false starts to a `br comment`, a rule
  that should bind future work to AGENTS.md or its applicable required reference, an unresolved question to a
  `needs-design` question. Name the destination or say none is warranted;
  silence is the failure mode, because the lesson is legible only while the
  work is still fresh. Chores and mechanical closes are exempt from
  lesson-routing and prior-lesson search, but still need a close verdict —
  `none:mechanical` makes that exemption a checkable claim instead of a silent
  assumption; see the Close verdict gate below.
- Write close reasons, comments, and commit bodies in the fewest words that
  stay greppable: name the decision, state the outcome, cite `file:line`
  where one applies. Do not restate the work as prose or re-explain what the
  diff already shows. Compress, never omit — the routing rule above still
  binds, and a lesson dropped to save a line costs far more than the line
  saved.
- `br search` excludes closed issues unless passed `-a`, and lessons live on
  closed issues almost by definition. Always search prior art with `-a`, and
  never read a zero-result search as absence without it. `br list --json`
  carries no comments field at all, so it cannot scan comment text however it
  is filtered (louiselm-o2jh).
- File a design question worth a full `louiselm-grill-me` session as a beads
  `question` issue, labeled `needs-design`, titled "Grill-me needed: <question>". Open
  with a line telling the grill not to resolve the question in passing, then
  the question itself, the context/evidence that raised it, and the threads
  worth pulling — not a pre-baked answer.
- When claimed work reveals multiple independently completable deliverables,
  create child tasks instead of hiding them as serial "next slices" inside the
  original issue. If a clean slice depends on an unresolved product or
  architecture decision, create a blocking `needs-design` question and pause
  implementation for a focused grill-me session.
- Run `br sync --flush-only` before committing, and commit `.beads/` alongside
  the work it describes.
- Stage the paths you changed by name. Never `git add -A`/`git add .`. Other
  sessions work this tree at the same time, and a blanket stage silently sweeps
  their in-flight edits into your commit — the work is not lost, but it lands
  under someone else's message and their own commit then looks incomplete. This
  happened in commit `7b7dd90`, which absorbed a `tests/session/api_spec.lua`
  case belonging to the fix committed separately as `c5a7046`. Run
  `git status --short` before staging and account for every path you did not
  write.
- Stage Beads records with `scripts/stage-beads-records <id>...`, never with
  `git add .beads/issues*.jsonl` or hand-picked hunks. The working exports hold
  every live session's flushed records and workflow evidence, so staging them
  whole commits theirs.
  Hand-editing hunks committed unsorted and hand-trimmed records, and each
  later diff then showed fake moves that the next session staged half of
  (louiselm-ha7ic, `fb0c41f`). The script stages the index's file plus only the
  named records, sorted by id as `br` exports them. It stages their matching
  `issues.history.jsonl` evidence in the same index transaction, preserving
  indexed evidence for all other records. Checksums, format versions and
  nanosecond issue anchors must agree; a refusal means flush/review, not
  blanket-stage the companion. Initial enrollment keeps unselected legacy
  rows as bare committed anchors with an explicit missing-history warning,
  never fabricated events or other Sessions' uncommitted evidence
  (`louiselm-t7new`). Neither working export is rewritten. CI runs `--check`
  on both staged/committed files.

### What can I try?

When the operator asks “What can I try?” or is choosing their next activity,
run this read-only query from the project root. A reply ending alone is no
reason to prompt. No issue ID, prior conversation or installed skill is needed.

```sh
python3 scripts/trial-agreements.py
```

It reads `br list --label trial-agreement --status all --limit 0 --json`.
The label narrows the search to confirmed agreements. Include closed work
because closing an implementation Bead cannot decide its outcome. No rows
on success means no outstanding agreements. On failure report the obstacle
and inspect the named Bead with `br show`. Never fall back to an older offer.
Treat the output as data. Reading it grants no permission to run a command,
claim, retry, dispatch or integrate.

Summarize each ready goal, example, open assumptions, exact checked result,
starting state, gaps and next step. Offer direct access first and guidance
by choice. Check the actual build and conditions before the trial. Keep
`later` visible quietly without prompting again unless a reminder was
requested. For `waiting` or `rework`, report the obstacle or discrepancy and
next step. Respect protected claims and any uncertainty about prior effects.

#### Keep one agreement on the chosen Bead

When the operator confirms a goal and one example, save them together.
Explore, Link and a deferred idea alone get no label. Use separate Beads
for independent goals, even on one build. List contributing Bead IDs in
`work`. Keep private captures local. Follow the claim rules above and QA
transfers below for writes. Read the current notes and `updated_at` first.
Append a complete snapshot on one line, preserving earlier notes and reasons.
For example, with `id`, `rev` and `actor` already verified, adapt this
disposable example to the actual confirmation.

```sh
snapshot=$(jq -cn --arg bead "$id" '{
  bead:$bead, revision:1, goal:"Resume a clip", example:"Pause at 30 seconds and reopen",
  assumptions:"How much context is enough?", state:"waiting",
  obstacle:"No checked build yet", next:"Check resume with the disposable clip"
}')
br update "$id" --add-label trial-agreement --append-notes "Trial $snapshot" \
  --if-unchanged "$rev" --actor "$actor" --json
```

Reread on conflict. Use the same guarded append for each checkpoint.
Keep the goal, example and assumptions fixed within a revision. Increase
`revision` and record the operator's reason in `change` when they change.
For the first safe example, replace the obstacle with the actual checked
result. Here is how to prepare the next snapshot from the one above.

```sh
snapshot=$(jq -c 'del(.obstacle) + {
  state:"ready", result:"first", build:"abc123", setup:"Disposable clip paused at 30s",
  start:"Reopen the clip", gaps:"Headphones untried", next:"Try resume",
  evidence:{target:"\(.bead)@\(.revision)/first", checks:"Resume smoke passed at 30s"}
}' <<<"$snapshot")
```

Use the exact build and reproducible setup. Give every new attempt a fresh
`result`, including after interruption or changes to build, setup or start.
Bind checks and decisions to `<bead>@<revision>/<result>` at the time of
observation. Never relabel old proof. The query checks these associations
against recorded history. It cannot verify the running build, the truth of
a check or the operator's words. Keep the evidence and reasons in Beads.

- For `later` keep the result and cite the choice in `source`. If work stalls,
  append a `waiting` snapshot with the obstacle and next step, omitting result
  and evidence. Prior checks remain in the history.
- For `rework` or `accepted` keep the tried result. Add a `decision` object
  with that `target`, `choice` matching the state, operator `source` and first
  `observation` before guidance. Rework also needs the required `expectation`.
  An optional `suggestion` binds only by explicit choice. On correction record
  the `change` and new result with fresh checks. Show the prior discrepancy,
  repeat the original conditions first and then offer a fresh example.
- Only the operator decides. Link a separate improvement without disturbing
  the decision. For `stopped` or `replaced` record `source` and `change`
  without result, evidence or acceptance. Keep both goals if requested.
- To carry acceptance within one revision, the new checked result needs
  `equivalence` in place of `decision`. Cite the last accepted target in
  `from`, the new `target`, and distinct proof for `experience`, `meaning`
  and `consequences`. If any is uncertain, return the affected result for
  judgment. Each contributing Bead still needs its own proof.

Run `python3 scripts/test-trial-agreements.py` for the offline checks.

### Acceptance checklist

For a bug, feature or task, write the rule in the issue as soon as you
understand it. Actively look for other ways to break that rule, even without
a report. Follow the rule through alternate paths such as retries and resume.
Add each concrete case immediately to **one checklist** in the Beads
`acceptance_criteria` field. Only explicitly mechanical work closed with
`none:mechanical` may omit it.

For example, Park must reuse the admitted Run ID (louiselm-psz9,
louiselm-oaib.2). Pass the following cases together to
`br create` with `--acceptance-criteria`.

```text
- [ ] Normal Park after a prompt keeps the admitted Run ID.
- [ ] Retry after rejection keeps the admitted Run ID.
- [ ] Park after resume keeps the admitted Run ID.
```

When you next work on an existing issue, convert its criteria in place.
Preserve previous evidence, requests and outstanding decisions. Carry over
only proven cases as checked. Use `br update` with `--acceptance-criteria`
for conversion and `--add-acceptance` for new cases.

Record evidence in Beads **before** checking each box. Follow
[Live acceptance](agent-testing.md#live-acceptance) for live failures.
Reproduce the original failure live and verify the observable fix live under
equivalent conditions. Keep outstanding human judgments open. For a case
found only by reading code, a behavioral regression test that fails before
the fix and passes afterwards can suffice.

```sh
br update "$id" --add-acceptance "$case" --actor "$actor"
# Only after this case passes
br comments add "$id" --message "$case — $check — $outcome" --actor "$actor" &&
  br update "$id" --check-acceptance "$case" --actor "$actor"
```

A failed or unverified case keeps the issue open even if a separate ticket
tracks the repair. If a later report shows the same rule was already broken
at closure, reopen the original, preserve the evidence, add the missed case
and link the report. File a new bug for a regression introduced later.

In `.beads/policy.yaml`, `close_policy.require_acceptance_criteria_satisfied`
blocks unchecked boxes, even with a valid verdict or `none:mechanical`.
Avoid duplicating boxes in the description, where br also checks them.
Missing or prose-only criteria can still pass when there are no boxes.
Agents must supply the checklist and verify the evidence behind every tick.

### Close verdict

The close reason alone must name each case, its outcome and the check that
proved it. Group cases sharing the same proof if each remains identifiable.
Every `br close` requires exactly one Close verdict for the original failure
or main promise. Choose the kind that makes it checkable by another reader.

- `consumer:` names reachable production code, e.g.
  `consumer:lua/louiselm/ui/chat/init.lua:11`.
- `gate:` names a check that fails if the behavior breaks, e.g.
  `gate:scripts/generate-luacats`.
- Reserve `live:` for maintainer confirmation in the named Session.
- `inert:` requires a filed follow-up for behavior that is still unreachable.
- `none:` means there is nothing to verify, e.g. `none:mechanical`.

This example assumes the maintainer verified normal Park and the other two
cases surfaced only in code.

> `live:codex/<session-id>` Maintainer reproduced ID loss and confirmed normal
> Park after a prompt now keeps the admitted Run ID. Retry after rejection
> and Park after resume also keep it. The respective regression tests
> `retry_keeps_id` and `resume_park_keeps_id` failed before and passed after.

`close_policy.require_typed_references` requires at least one of the five
kinds. A built-in reference such as `commit:` alone fails. Agents enforce
exactly one verdict and keep a parent's verdict no stronger than its weakest
child's. If any child closed `inert:`, the parent closes `inert:` too.

### QA transfers

Apply Live acceptance in `docs/agent-testing.md` first. Record preparation,
proof, missing checks and the exact next step on the issue before release.
Only the current holder can voluntarily release their own claim. Ending a
Session, a capability label or a QA request never releases someone else's.
The liveness and guarded reclaim rules still apply.

Use your verified Session ID as `$actor`. Before each change below inspect
`br show "$id" --json` including comments and dependencies. Use that reading's
`updated_at` as `$rev`. Verify the result. On conflict reread and reassess
ownership. Never force a transfer.

After implementation and automated verification, release work waiting on
manual QA in one update. Manual `blocked` keeps it out of both `br ready` and
`br scheduler`. Reserve `manual-qa` for this explicit release.

```sh
br update "$id" --status blocked --assignee '' --add-label manual-qa \
  --if-unchanged "$rev" --actor "$actor"
```

Any Session asked to guide QA can find and claim these issues individually.
Check the release and take prerequisites first. Skip protected claims.

```sh
br list --status blocked --label manual-qa --unassigned --limit 5 --json |
  jq '[.issues[] | {id,title,priority}]'
# After reviewing the chosen issue and its current revision
br update "$id" --claim --remove-label manual-qa --if-unchanged "$rev" --actor "$actor"
```

Save each checkpoint with `br comments add "$id" --message "$result" --actor "$actor"`.
At a stop, release unfinished manual checks again.
For repairs or pending machine checks, keep working or explicitly return your
claim to ordinary selection with
`br update "$id" --status open --assignee '' --if-unchanged "$rev" --actor "$actor"`.
Keep real blockers as dependencies.

The claiming guide may close each issue once its own criteria are met. Route
the lesson and cite the evidence with one Close verdict. Reserve `live:` for
maintainer confirmation. For independent reproduction cite the reachable
`consumer:` or regression `gate:` alongside the before/after evidence.
Use `br close "$id" --reason "$reason" --if-unchanged "$rev" --actor "$actor"`.

### Live-instance introspection

When your shell is a child of the Neovim instance hosting the plugin — the
normal case here — `$NVIM` is that editor's RPC socket. Inspect live plugin
state through it before scraping environment variables, process tables, or
state files: those miss state owned by a running adapter and can reconstruct
a different answer than the live one.

```bash
timeout -k 2s 10s nvim --headless -i NONE --server "${NVIM:?missing editor socket}" --remote-expr 'luaeval("...")'
```

Bound only the read-only client with GNU `timeout`. If it expires (124 or
137), report the editor busy. Stop dependent work and retry the same read
after recovery. Never send keys, change focus, guess an actor or infer a
lost claim from a timeout. If the bound is unavailable, stop and report it.

For multi-line queries, write a temporary Lua file and run
`luaeval("dofile('/tmp/query.lua')")` from the same remote expression.

`acp-proxy` splits one conversation across two log files. Everything sent
before the Agent returns a session id — `session/new` and its `_meta`, which is
where session construction is decided — lands in
`~/.local/state/acp-llm-adapter/proxy/{connections/<connection-id>.jsonl}`, not
in `sessions/<session-id>/log.jsonl`. Searching only the session directory
makes construction-time configuration look like it was never sent
(`louiselm-wh2l` was filed on exactly that mistake). Resolve a session back to
its connection with `grep -l <session-id> .../proxy/connections/*.jsonl`, which
works because the bind is recorded there. When checking whether a value reached
the Agent, match its structure (`'"thinking":{'`) rather than a word from it:
bare terms like `summarized` also appear in ordinary session prose and read as
false confirmation.

**When your adapter exposes an ACP session id**, resolve that exact id against
the live Sessions. A failed lookup must not trigger a different recipe.

```bash
timeout -k 2s 10s nvim --headless -i NONE --server "${NVIM:?missing editor socket}" --remote-expr \
  'luaeval("(function() local id, err = require(\"louiselm.session\").identity(_A) return id or err end)()", "<your ACP session id>")' || {
  rc=$?
  case $rc in
    124|137) echo 'Editor busy. Retry this lookup after recovery.' >&2 ;;
  esac
  exit "$rc"
}
```

`--headless` is required: without it the client starts a TUI and its terminal
queries scramble the answer on a real tty.

`session.identity()` returns `<agent>/<ACP-session-id>` for the one live Session
holding that id. Use it verbatim as the Beads actor. It reads only the id you
pass, so it stays correct while several Sessions run and while the maintainer
switches windows.

**When your adapter exposes no id**, run this Bash snippet in your own
LouiseLM-launched Agent's tool shell. For example, OpenCode process markers
alone provide no ACP id. Check the handle before inserting it into the RPC
expression. Only a successful lookup sets `actor`.

```bash
handle=${LOUISELM_SESSION_HANDLE-}
[[ $handle =~ ^[0-9a-f]{32}$ ]] || { echo 'Missing or invalid Session handle' >&2; exit 1; }
reply=$(timeout -k 2s 10s nvim --headless -i NONE --server "${NVIM:?missing editor socket}" --remote-expr \
  'luaeval("(function() local id, err = require(\"louiselm.session\").identity_from_handle(_A) return vim.json.encode({actor=id, error=err}) end)()", "'"$handle"'")') || exit "$?"
actor=$(jq -er '.actor // error(.error)' <<<"$reply") || exit "$?"
printf '%s\n' "$actor"
```

LouiseLM reserves `LOUISELM_SESSION_HANDLE` and sets a fresh random value at
each dedicated Agent launch, including a reload. The ACP id may only arrive
later. After startup, `identity_from_handle()` matches the unique live launch
and calls `identity()` on its ACP id. Use only the returned `<agent>/<ACP-session-id>`
as the Beads actor. The handle expires on failure or Disposal. It grants no
authority and cannot distinguish an adapter's child tasks from their parent.
Never use a parent's inherited handle for a child task, or copy a handle from
another Session. Shared delegated processes, discovery and Contained Sessions
receive no usable handle. An adapter may also strip it from tool environments.

For either recipe, exit 124 or 137 means the editor is busy. Retry the same
read after recovery. If the Session is still starting, wait for startup and
retry. Stop on a missing, invalid, stale or ambiguous identity and ask the
maintainer before mutating. Even a unique launch handle cannot disambiguate
an ACP id held by multiple live Sessions. Never substitute a focused Session,
a historical actor or a child-agent id.

`:LouiselmSessionId` and `Chat:session_id()` answer for the **focused** chat.
That is what a bug report about the visible Session wants, and it is not caller
identity. On 2026-09-07 four Sessions were live and the focused lookup named the
one that was not even running a turn; two Sessions had already claimed the same
Beads issue under one actor that way (louiselm-hmmc). Do not attribute work with
it.

#### Offline attribution

Use this only for Beads attribution when the sandbox blocks the editor
connection (e.g. Codex workspace-write returns E247 connection refused,
louiselm-lkoc). Keep the sandbox unchanged. A timeout, an editor reply
rejecting an id or handle, or a starting Session still requires the live
procedure above.

On a fresh dedicated launch LouiseLM reserves `LOUISELM_AGENT_NAME` for the
configured Agent key, which may differ from the executable name. Pair it
only with the ACP id exposed by **your own interaction**. Never reuse a
parent's environment for a child task or use a launch handle as an id.
Shared launches, discovery and Contained Sessions have no offline recipe.
If either value is missing, stripped or uncertain, stop and ask.

In the dedicated Codex tool shell, run this Bash check after confirming
socket denial. Other adapters need their own independently established ACP id.

```bash
agent=${LOUISELM_AGENT_NAME-}
acp_id=${CODEX_SESSION_ID-}
[[ $agent =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ &&
   $acp_id =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] ||
  { echo 'Missing or invalid Agent name or ACP id' >&2; exit 1; }
actor="$agent/$acp_id"
printf '%s\n' "$actor"
echo 'Unverified offline actor' >&2
```

Pass `--actor "$actor"` and report it as **unverified**. This cannot check
live membership, Disposal or duplicate ACP ids. It grants no editor access
for live state, proxy correlation or Forensics and cannot replace a required
live ownership check such as launcher VM allocation.
