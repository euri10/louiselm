# Durable turn recording

Open `:LouiselmUsage` to see recorded turns. Use `:LouiselmQueue` to review
a held instruction before sending it again. A missing result means LouiseLM
did not observe completion. The Agent may already have acted.

Every production Session records metadata indefinitely, including headless
Sessions. There is no opt-out or lossy rollup. The turn database excludes prompt text, tool
payloads, environments and raw errors. The separate private queue can hold
your instruction and context.

**Withdrawal does not erase an import.** The plugin excludes withdrawn
facts immediately. The separate `louiselm-usage` index excludes them after
the next successful refresh of that store.

## Where the files live

Profiles share `$XDG_STATE_HOME/louiselm` regardless of `NVIM_APPNAME`.
An empty or unset state base means `~/.local/state`. Explicit headless store
paths take precedence. To change the usage directory, pass
`{ usage_directory = path }` as the third argument to `Session.new`.
Use an absolute private path.

| Relative path | Owner and purpose |
| --- | --- |
| `usage/turns.sqlite3` | Session registry: durable facts, custom names and current routing preferences |
| `queues/queues.sqlite3` | Session registry: private frozen instruction and context payloads |
| `usage.json` | Chat: read-only legacy replay annotations |
| `forensics/` | Session registry: immutable Forensics records |
| `permissions.json` | Permission store: remembered rules |
| `abandoned.json`, `routing-evidence.json` | Neovim: abandonment breadcrumb and routing evidence |
| `routing-evidence.json.qualifications.json` | Session registry: qualification decisions |
| `capture-recordings/` | Neovim: private recording scratch, removed after successful ingestion |
| `capture/`, `workflow/` | Capture service: pairing/TLS, uploads and Attention |

`LOUISELM_CAPTURE_STATE_DIR` overrides the service state base.
The service stores audio under `louiselm/captures` and voice input under
`louiselm/voice-captures`, relative to `LOUISELM_CAPTURE_DATA_DIR`,
`XDG_DATA_HOME` or `~/.local/share`, in that order. Configuration stays separate.

To move records from `stdpath("state")/louiselm`, first stop all old writers.
Back up the files, resolve destination conflicts and preserve private permissions.
Never activate QA copies of permission rules. Setup does no migration between
directories. Live owners keep their paths until Disposal or explicit transfer.

## Recover a held instruction

Chat freezes the text and selected context before admitting an instruction.
After the queue saves it, the next draft is separate. Each Session can hold
20 waiting instructions. In `:LouiselmQueue`, review, cancel, replace or reorder
them. A text-only replacement gets a new identity. Choose Continue to restart
a paused queue after review.

If recording fails before dispatch, the active entry shows `not_sent`.
Fix the reported problem, then choose **Continue queue** in `:LouiselmQueue`.
LouiseLM tries that entry once with its original text and context before any
waiting instructions. If recording still fails, the entry stays paused with
the reason. Continue never repeats a dispatched or uncertain instruction.
Phone entries still need a fresh authority check before dispatch.

Headless clients call `session:queue_continue(revision, callback)`. The callback
confirms the queue change. Check `session:queue_inspect()` for a new hold or
observe `prompt_dispatched` for local transport acceptance.

Stop pauses waiting work, even instructions added before the result arrives.
An empty queue resumes after confirmed cancellation, normal completion or
a known local stop before dispatch. Failures, uncertainty and replacements
need review. LouiseLM never automatically retries an interrupted turn or an
unknown write.

`:LouiselmStopAndSend` reserves one frozen replacement outside those 20 places.
Its reservation callback confirms durable admission, not cancellation or
delivery. Only the targeted turn's actual cancelled prompt response permits the
replacement to start; an ordinary completion or local cancellation before
dispatch does not. A plain Stop before the replacement's transport write vetoes
it. The older queue stays paused. After restart, a replacement known not to have
started is unsent; one that might have started remains uncertain and is not
replayed. Headless callers can target a turn with `session:stop(turn_id)` or
`session:stop_and_send(turn_id, prompt, callback)` and inspect queue state.

### Restore the queue

Headless `usage_directory` puts the queue at
`<usage_directory>/queues/queues.sqlite3`. Restore requires the same Agent,
ACP Session ID and workspace. The former owner and recorded turns must have
settled. A saved pre-dispatch failure can be recovered even if it prevented
creation of the first usage database. Missing evidence for a possible dispatch
blocks execution. Restored work waits for Continue.

Exiting Neovim preserves saved work. Closing a Session fences its queue before
confirming Disposal. If fencing fails after local shutdown, the callback reports
failure and may offer `release_unfenced`. Chat uses it to close locally and
warns that queue disposal is unconfirmed. This leaves the saved queue alone.

If you resume before the old Neovim exits, close it and send again in the
new editor. Send reloads the queue and checks who owns it. Only one editor
can take over the saved revision. A refused Send leaves your draft in place.
An exited editor's background activity alone does not block a settled empty
queue. Missing turn results still block it.

When a fenced former owner left an active turn with a recorded Disposal but no
peer response, `:LouiselmQueue` offers **Settled, drop it** and **Resend once**.
After a reboot, the same choices are available if the saved active instruction
has exactly one recorded dispatch and its outcome is the only one still
unresolved. LouiseLM verifies the earlier boot and retains that evidence until
you decide. An unknown Stop or a pending replacement blocks this recovery.
Dropping the instruction keeps the conversation and lets you send a fresh
follow-up. Resending may repeat work the Agent already performed.
Your decision resolves that queue entry for future loads in the same workspace.
The original turn's outcome stays unobserved in usage history.

Headless clients inspect `recovery_review` and call
`session:queue_resolve_active(entry_id, revision, "drop"|"resend", callback)`.
The private queue store records the entry and turn IDs, choice and time without
the prompt. The decision and queue transition commit together. A lost write
acknowledgement never authorizes a resend; another restart never repeats one.
A new authorized phone Send can proceed without resolving the interrupted entry.

## Interactive usage history

`:LouiselmUsage` starts with all visible committed dispatches. It needs no
live Session or configuration. Each page is a fresh asynchronous SQLite
snapshot. Recording can move rows or change totals. Refresh after a turn
finishes. Exploration does not flush pending writes.

Open the explorer from Chat to see the latest Session token report above the
initial history query. Press `r` to refresh. The Agent may report only some
Models or omit the split. A `?` marks an unknown count. Fresh input excludes
cache reads and writes. Output includes reasoning.

`session:inspect().cumulative_usage` and the `usage_updated` event expose
`total` and optional `models` entries with `model` and `usage`. Each valid
ACP v1 `usage_update.cumulativeUsage` replaces the whole report, even after
a reset. Omission keeps the last report and JSON null clears it. A loaded
Session starts without a total until the Agent supplies one.

Claude can include Subagents, compaction and title generation in the
Session report. LouiseLM never adds it to measured calls, prices the
difference or infers which turn caused it. Reports stay in memory.
Recording and historical imports keep their independent turn figures.

Closing or replacing a query cancels its reader. The active explorer selects
the first result after paging or going back. Press `p` even while the next
page loads. Closing returns to the opening buffer if available, even an
unlisted chat. Closing from elsewhere preserves focus. The filetype is
`louiselm_usage`. Highlighting uses built-in Markdown syntax.

| Key | Action |
| --- | --- |
| `f` | Edit joint filters as a JSON object; `{}` clears them |
| `g` | Edit grouping as a JSON array of dimension names; `[]` removes grouping |
| `t` | Edit the UTC range as `{"from":"2026-09-07T00:00:00Z","until_time":"2026-09-08T00:00:00Z"}`; `{}` clears it |
| `b` | Cycle no bucket, UTC hour, UTC day |
| `d` | Browse paged recorded dimension values; Enter applies the selected value |
| `v` | Cycle summaries, turns, and observations/transitions |
| `m` | Cycle including, excluding, or inspecting only mixed turns |
| Enter / Backspace | Drill into a group, then a turn; return to the previous query |
| `s` | From a turn, show its Session timeline, including transitions between turns |
| `n` / `p` | Next / previous page |
| `r` / `q` | Refresh / close |

Dimension names are `agent`, `provider`, `model`, `session` (the ACP Session ID),
`attribution` (`machine` or `human`), and `option:<recorded option ID>`. For example,
`{"agent":"codex","model":"astra","option:reasoning":"medium","option:enabled":false}`
is one joint filter. Boolean `false` differs from string `"false"`. Strings
match decoded values across JSON escapes. JSON `null` matches absence except
for `attribution`, which accepts only `human` or `machine`.

Filters use recorded attribution and starting options. Unknown fields and
invalid values fail. Use `f` and `{"attribution":"machine"}` for machine
observations alone. Queries and picker comparisons normally include human
imports too. Inspect a turn for its declaration, batch, selection and sources.

Ranges include the start and exclude the end. Use UTC `prepared_at` for turns
and hour/day buckets, `observed_at` for events. Opening a bucket preserves
narrower bounds. Sequence orders ties only within one observation stream.

Overall and Agent/Session totals include mixed turns. Filtering or grouping
a summary by Provider, Model or option excludes them and reports the count.
Use starting filters and `mixed = "only"` to inspect them. Details show
the initial tuple, cost baseline, usage, outcome, option changes, source
and known request links. The Session timeline includes between-turn changes
without assuming a Provider.

Each token field and currency has its own sum, mean and coverage. Pages
show up to 25 rows. The API accepts 1–100 rows.

### Headless query API

The recorder extends the picker's query boundary with
`store:usage_query(query, callback) -> cancel`. It uses the same SQL metric
calculation as `usage_summaries`; Lua only submits queries and renders results.

```lua
local recording = require("louiselm.session.recording")
local paths = require("louiselm.paths")
local store, err = recording.new(vim.fs.joinpath(paths.state(), "usage"), function() end)
if not store then
  -- Handle err.code / err.message.
  return
end
local cancel = store:usage_query({
  view = "summary", -- also "turns", "events", or "dimensions"
  filters = { agent = "codex", ["option:enabled"] = false },
  group_by = { "provider", "model", "option:reasoning" },
  bucket = "day", -- "none", "hour", or "day"
  from = "2026-09-07T00:00:00Z", -- optional; inclusive
  until_time = "2026-09-08T00:00:00Z", -- optional; exclusive
  mixed = "include", -- or "exclude" / "only"
  limit = 25,
  offset = 0,
}, function(page, query_error)
  -- Main-loop callback: inspect page or handle the typed query_error.
  -- page.summary: turns, outcomes, tokens[field], costs[]
  -- Each metric: samples, average, total; cost entries also have currency.
  -- page.rows: grouped summaries / starting turns / events / dimension values.
  -- page.total, page.next_offset, page.mixed_turns, page.excluded_mixed.
end)
-- cancel() suppresses delivery and stops only this query's SQLite process.
```

`view = "events", turn_id = "<durable turn ID>"` returns that turn's observations
and linked transitions. Use Agent and `session` filters without `turn_id` for the
Session timeline. Missing storage produces an empty page without creating a
database. Invalid filters, corrupt metadata, permissions and query/storage
failures return typed sanitized errors. A cancelled query has no callback;
otherwise it completes once. The private reader keeps its bounded timeout.

The [louiselm-usage-reflect skill](https://github.com/euri10/louiselm/tree/main/skills/louiselm-usage-reflect)
uses these queries for optional advice. It reports coverage and sources,
separates hypotheses from measurements and never reads transcript or tool
content, changes configuration or authorizes actions. See the
[catalog pin instructions](https://github.com/euri10/louiselm/blob/main/skills/README.md).

## Admission and lifecycle

`session:prompt(content, callback)` returns a random 128-bit hexadecimal turn ID.
Immediate validation, Provider or identity errors return `nil, message`.
Use `session:enqueue` with its asynchronous callback for queued admission.
A turn ID proves neither ACP dispatch nor peer receipt. Use it for identity
because even a failed admission advances the local ordinal.

1. Manual admission enters `preparing` directly. Auto and parent-correlated
   helpers enter `admitting` first. Both states block other prompts and
   configuration requests.
2. The recorder queues the immutable start row before publishing `preparing`.
   Earlier writes and the start row must commit before dispatch. Cancelling
   or disposing synchronously at this point queues the terminal observation
   after the start. The pending callback cannot send or revive the Session.
3. Before writing to ACP, LouiseLM rechecks the options, Model, Provider and
   cumulative-cost baseline against the snapshot. A change emits
   `prompt_rejected` (“Prompt not sent”). Review the current configuration
   before submitting again.

Failed admission sends no prompt. Chat pauses the queue with the unsent
instruction and shows the error. The Session usually returns to `ready`.
A wake can leave it `running`. Uncertain Auto configuration can leave it in
`error`. The callback runs once on completion or asynchronous failure.
Disposal suppresses late prompt callbacks.

A Handoff bypasses the queue. A successful `Chat:submit_handoff` starts
admission and locks the review. Only a matching `admission_settled` result
of `dispatched` closes it. Immediate refusal, `not_sent` and `cancelled`
leave the edited brief available for an explicit retry with `<C-s>`.
An `uncertain` result preserves the text but blocks resubmission from that
review. Check the target Session before sending another prompt.

### Auto and saved choices

Set `auto = { model = "<advertised value>", effort = "<advertised value>" }`
on an Agent to start new Sessions in Auto. Omit effort only if the Agent
advertises no thought level. Set `auto.default = false` to start pinned while
allowing explicit Auto. Without a baseline, prompts use ordinary admission.

Auto confirms the Model, refreshes effort choices, confirms effort and checks
the effective pair before preparation. Use `set_config_option` on either option
to pin the whole pair. Use `session:set_auto(true, callback)` to return to Auto
or `false` to pin. Chat shows the mode and pair in the header, winbar and
options picker. The picker can switch modes. The Session stays `configuring`
until the private writer acknowledges the change. The optional main-loop
callback reports save errors. Disposal suppresses late callbacks.

`routing_preferences` (schema 4) and `session_names` (schema 5) are mutable,
keyed by configured Agent and ACP Session ID. Changes leave historical facts
and Forensics intact.

- Resume restores the saved mode before `ready`. Without saved preferences,
  older Sessions stay manual. A saved Auto choice needs a configured baseline.
  Pins restore Model first, then effort from refreshed choices. Unsupported
  pins, corrupt state or failed persistence raise errors. No silent substitution
  or switch to Auto occurs. These settings leave reading workers alone.
- `options.name` and `session:set_name(name)` save asynchronously, including
  names set before startup assigns an ID. An explicit name during loading wins
  over the name restored before `ready`. Generated handles and display fallbacks
  are never saved. Set unsaved names again. Failed renames stay queued for
  `flush_recording`.

### Admission records

`admission_events` in the turn database stores a payload-free `decision` and
terminal `settlement` by admission ID, even for attempts without a `turns`
row. Dispatch uses that ID as the prepared turn ID. The decision records the
pair, origin and reason.

- Ordinary and pinned requests use `manual` / `current_pair`.
- A helper can pass `{ parent_turn_id = id }` as the third argument to
  `session:prompt`, even if the parent never dispatched. Without Auto the
  origin and reason are `helper` / `parent_correlation`.
- Auto records baseline and requested pairs, rule and workload, approval and
  global revisions, economic basis and allowance or a typed fallback reason.
  This `selection` describes approved comparisons, never actual billing. See
  [routing qualification](https://github.com/euri10/louiselm/blob/main/docs/routing-qualification.md)
  for `auto.rules` and submission metadata. Stale approvals or configuration
  after confirmation or just before the ACP write reject admission without retry.

Settlements include the result, confirmed pair, full option tuple, configuration
request IDs, reason code and elapsed milliseconds. Request IDs link option rows
even without a prepared turn. The Session emits `admission_decided` and
`admission_settled` with the same facts.

### Failures after dispatch

Cancellation requests do not prove completion. Silence never ends a turn.
A terminal ACP response supplies evidence. Transport loss and Disposal record
that no terminal response was observed.

Agent-reported terminal failures (AIR `sessionFailure` metadata on the prompt
response) record `failed` with `peer_response=true`, including any reported
usage. The prompt callback receives `nil, message`; an `error` event replaces
`turn_done`. The ACP connection stays available, and the Session returns to
`ready` once the Agent is idle and permission requests are settled. Chat keeps
the diagnostic visible. Failures pause accepted follow-ups for review; the
operator can inspect the queue, choose another Model and explicitly Continue.

When Codex sends `systemError`, LouiseLM waits for the prompt response before
settling the failed turn. Even an `end_turn` response can carry an AIR v1
error. The callback, `error` event, `Session:inspect().session_failure.title`
and Chat share one diagnostic. LouiseLM replaces runs of ASCII control
characters with a space and limits the title to 256 Unicode characters,
including the ellipsis when truncated. If the Model is at capacity, wait
and retry or select another Model in the same Session.

After `systemError`, a response without a detailed error still reports the
generic Codex turn error. Malformed AIR v1 `sessionFailure` on a prompt
response, including an explicit `false`, is a protocol failure. Protocol
and process failures terminate the Session.

### Recovery after an economical attempt

After a failed qualified attempt, LouiseLM saves
`routing_recovery = { turn_id, reason }`. Reasons are `not_sent`, `turn_failed`
and `delivery_unknown`. The header shows pending recovery, including after
supported `session/load` resume. The next authorized Auto submission confirms
the baseline and skips economical rules. A queued follow-up counts separately
and requires review, a safe idle Session and Continue after failure. This does
not replay requests, rerun tools or undo changes.

A later manual pin or Model/effort change wins. The continuation decision's
`recovery = { turn_id, reason }`, requested pair and confirmed settlement show
what happened. Rejection, cancellation and further failures keep recovery
pending. Completion clears local recovery without proving correctness or
changing approvals. If baseline confirmation fails, keep the draft, restore
availability or pin manually, then submit explicitly. For a dead Session,
restore and resume or use Handoff. A Session cannot switch Agents.

## Integrity and scope

Install `sqlite3` 3.38 or newer with JSON support on `PATH`. Connections check
the version, JSON functions, foreign keys, schema, DELETE journal mode and
synchronous EXTRA. Avoid WAL. See [SQLite synchronization](https://sqlite.org/pragma.html#pragma_synchronous)
and the [WAL reset defect](https://sqlite.org/wal.html#the_wal_reset_bug).

The directory must be owned and mode 0700. The database and existing SQLite
sidecars must be owned regular files with one link and mode 0600. Startup
scripts are disabled. The writer encodes text as hex literals. Caller strings
never become SQL grammar, identifiers, shell text or CLI commands. Errors
omit SQL and record contents.

The registry serializes local writes. SQLite coordinates editors. Retries reuse
the encoded ID, sequence and content. Identical facts are idempotent. Conflicts
fail the transaction. Invalid metadata fences the writer.

Ordinary SQLite processes get SQL on stdin, a one-second lock wait and a
five-second process timeout. **At editor exit**, a detached writer can save
pending normalized outcomes for dispatched turns. It passes SQL as a process
argument that may be visible to process inspection. The same lock wait
applies without a five-second process timeout. Only committed facts survive.

Recording failures publish `recording_changed` with a typed, sanitized error and
`recording_pending` state. `Session:inspect()` exposes the same fields. Active work
continues; subsequent prompt admission must first flush the failed queue.
After dispatch, a recording failure preserves the Agent's terminal result and
ACP connection, including when saving or clearing economical recovery metadata.
The completion callback and terminal event still describe the Agent's outcome.
Startup and explicit Model/effort or Auto/pin changes retain their durable-save
requirement; a failed admission still sends no prompt.
`api:flush_recording(function(err) ... end)` retries without starting work and
also supports acknowledging final facts after registry Disposal. It never blocks
Neovim. Do not quit the editor before its callback if final-write confirmation
is required.

Acknowledgements and observers run on the main loop. Queued final writes can
finish after Disposal without reviving a removed Session. Resume never invents
a completion or reuses a turn ID.

## Schema version 7

Writers upgrade the private database to schema 7 in the write transaction.
Older writers reject that schema. Current readers can inspect older stores
without migrating them. Update and restart all editors sharing the store before using it again.
The version 1 to 2 upgrade adds `option_events` without changing existing
turn facts. `reader_events` stores selected-content decisions by turn and
sequence, including route, limits, status and available helper IDs. Count
distinct `helper_turn_id` values. The parent record omits the selected content
and helper metering.

`import_batches` holds the selection, declaration, digest and sources.
`import_turns` and `import_options` link evidence to its owning batch.
`import_withdrawals` holds the first withdrawal receipt per batch.

`turns` contains immutable initial records:

| Column | Meaning |
| --- | --- |
| `id` | Durable turn ID; primary key |
| `agent`, `provider`, `acp_session_id` | Explicit prompt-start attribution |
| `prepared_at` | UTC preparation timestamp |
| `options` | Canonical JSON object with typed string/boolean values |
| `model` | JSON string/boolean, or SQL NULL if unadvertised |
| `cost_baseline` | Last reported cumulative `{amount,currency}`, or SQL NULL |

`turn_events` contains immutable ordered observations, keyed by
`(turn_id, sequence)` with a foreign key to `turns`. Sequence starts at 1.
`observed_at` is UTC; sequence establishes order even when timestamps tie.

| `kind` | JSON `data` |
| --- | --- |
| `dispatch` | `request_id`: the locally accepted ACP write; `transcript_turn`: observed replay position; neither proves peer receipt |
| `cost` | `cost`: normalized cumulative amount/currency, or explicit JSON null |
| `cancel_requested` | Empty object; local cancellation request succeeded |
| `outcome` | `outcome`, `peer_response`, optional `usage` |

A prepared row alone proves no dispatch. Each turn has at most one outcome,
`completed`, `cancelled`, `failed`, `disposed` or `not_sent`. Only
`peer_response` identifies an observed terminal ACP response. Neither a
timestamp nor process exit proves success.

`usage` preserves reported `total_tokens`, `input_tokens`, `output_tokens`,
`thought_tokens`, `cached_read_tokens` and `cached_write_tokens`. Zero counts.
Missing fields stay absent. Context occupancy measures something else.

LouiseLM advertises `clientCapabilities.session.tokenUsage` in ACP v1.
Live Sessions and historical imports count each valid `token_usage` update
between a prompt and its response on that Session, even for equal calls,
cancellations and failures. Calls during replay or between prompts do not
belong to the next turn. The Model dimension remains the configured option
at dispatch. A call's optional Model label cannot establish that option.

The total covers measured calls only. A breakdown appears only when every
counted call reports it. Fresh input requires inclusive input and both
cache counts. Output already includes reasoning. Malformed measurements
are skipped and listed as exclusions on import. An overflowing sum stays
unknown. Without call measurements, older Agents' `result.usage` supplies
the turn fields directly. Neither `_meta.quota` nor `cumulativeUsage` adds
tokens to a turn. `usage_update` still supplies context and cost.

A complete cost delta requires a terminal peer response, an observed baseline
and at least one active-turn reading. All cumulative readings must form an
unbroken, nondecreasing sequence in one currency. The store preserves resets,
clearing and currency switches. Any of them invalidates the delta. Never
estimate a price or combine currencies. Idle readings can supply only a later
baseline.

## Confirmed option history

`option_events` records each accepted change to the complete typed option tuple,
including changes made without any prompt. It records additions and removals as
well as value changes. Display-name changes and unchanged advertisements add no
events. Initial configuration and notifications during `session/load` establish
the baseline; replay never recollects historical transitions.

| Column | Meaning |
| --- | --- |
| `id` | Stable observation ID, unchanged when a failed write is retried |
| `observer_id`, `sequence` | Random live Session stream identity and its increasing observation order |
| `agent`, `acp_session_id` | Session whose confirmed configuration changed |
| `observed_at` | UTC observation time; sequence orders ties within one stream |
| `previous_options`, `options` | Canonical JSON objects before and after the accepted replacement |
| `source` | `notification` or `response`, describing the observed ACP source |
| `request` | JSON `{id,option,value}` for a matched response; otherwise SQL NULL |
| `turn_id` | Affected active attempt, or SQL NULL while idle |

Every resumed/live observer gets a distinct stream identity. Stream sequence
states observed order; it does not impose a global causal order on independent
editors. Both snapshots are captured and queued before Session events publish
the accepted state, so later mutable state and reentrant callbacks cannot
rewrite or overtake an observation.

A matched response records the requested option and value even if an earlier
notification confirmed the same tuple. The notification stays independent.
Other changes carry no inferred intent. Failed requests alone add no event.

The start tuple is immutable. `Session:inspect().turn_options_changed` tracks
actual changes during the current or latest attempt and resets at the next.
Fixed comparisons use a stricter rule. Plugin queries first exclude turns and
option events whose owning batch appears in `import_withdrawals`. This includes
between-turn events. They then require a dispatch and apply this predicate to
the temporary `usage_turns` view, where `import_mixed` is the imported mixed
flag or zero.

```sql
t.import_mixed = 0 AND NOT EXISTS (
  SELECT 1 FROM active_options e WHERE e.turn_id = t.id
)
```

Even a change back to the original values leaves a mixed turn. Do not divide
its consumption across configurations.

Option-write failure leaves the accepted configuration in place. Retry the
queued write before admission. Only a confirmed valid configuration clears
a Session's `recording_error` with code `attribution` for unresolved Provider.
Option events omit Provider. The start row records it.

## Replay annotations

During `session/load`, consecutive user chunks, including non-text chunks,
count as one turn. Historical state updates do not end replay. Loading does
not record history again. Only dispatch advances `transcript_turn` beyond
that history. Timestamps and ordinals cannot repair missing positions,
truncation, reordering or concurrent prompts. No prompt text is matched.

`session:usage_history(callback)` waits for this registry's pending writes.
The ACP ID is available during load. The main-loop callback returns committed
`{id, turn, usage?}` records for that Agent and Session, an empty list for
missing storage or a typed error. Reading never creates or migrates storage.

Chat waits for this read, then renders immutable events in order, even after
a visible read error. Late callbacks cannot revive a disposed view or change
a live completion's measurements. Only positions without SQLite associations
can use exact read-only `usage.json` annotations. An unmeasured turn or
multiple IDs at one position block fallback. Legacy marginal buckets never
enter the picker or analytics.

## Exact option cohorts

`session:option_usage(option_id, callback)` resolves Provider for each candidate,
holding all other confirmed options fixed. It waits for pending recorder writes.
An unresolved Provider gives an attribution error, distinct from storage failure
or an empty result. Callbacks run on the main loop. Changing configuration,
switching Sessions, opening another picker or disposing invalidates results.

`store:usage_summaries(cohorts, callback)` queries exact Agent, Provider and
typed option tuples together in one read-only transaction. It creates and
migrates nothing. Only visible dispatches with a fixed configuration qualify.
No match gives zero turns and absent measurements (`No matching history`).
The picker shows totals and metric denominators. Summaries count outcomes
including `unobserved` and give means and sample counts by token field
and currency.

## Historical ACP import preview

Preview only the ACP wire JSONL files you select. This dry run leaves the
usage store unopened. There is no discovery or guarantee of completeness.
Native-only histories such as Codex rollouts are unsupported.

- Pair each `connections/<connection-id>.jsonl` with an inclusive line range
  in that Session's `log.jsonl`. The ID comes from the filename. A renamed
  file has no proven origin.
- Start at the `session/new` response or `session/load` request. Match new
  requests at or before their response. A load cannot share a connection
  with a new request.
- After line 1, the preceding line must show an exit no later than the new
  binding. Keep ranges from the same file adjacent. Missing or ambiguous
  boundaries exclude evidence.
- Set UTC `from` (inclusive), `until_time` (exclusive) to at most millisecond
  precision. Earlier values can establish options and cost baselines.
  A response outside the upper bound leaves completion unobserved.
- Specify file and byte limits. Entire files count toward the limit and
  digest. Proposed Agent and Provider stay `unconfirmed`, regardless of
  Model or current settings.

Prompt and option requests must identify the selected Session. Responses
match request IDs by type and exact value within the connection. Numeric IDs
must be integers between −9007199254740991 and 9007199254740991 inclusive.
If malformed or unmatched option evidence interrupts a turn, the preview
marks it `options_uncertain` and `mixed`. Its dispatch still counts in overall
statistics. Fixed-configuration comparisons omit it, and later dispatches
need a new complete option snapshot.

Check the returned selection and digest, proposed attribution per segment,
file status and digests, candidate dispatches, option replacements, line
references and exclusions. Only full validated `configOptions` establish a
tuple. Responses link only the requested change. Missing usage stays absent.
A malformed or truncated cost stream sets `telemetry_gap` and prevents a
complete delta. The report excludes prompt, tool, environment, replay and
error-message payloads.

| Preview limit | Maximum |
| --- | --- |
| Source segments / distinct files / total bytes | 16 / 32 / 8 MiB |
| Session lines per segment / lines per file / bytes per record | 10,000 / 50,000 / 256 KiB |
| Candidates / transitions / cost readings per turn | 1,000 / 1,000 / 128 |
| Exclusion details | 256, with all exclusions counted |
| Scheduled operation | 5 seconds |

The report flags limits and incomplete, changed, unreadable, missing or
unsupported sources. Reads compare file identity, size and timestamps
before and after. Repeat preview and compare digests before confirming.
A digest covers only the selection and bytes read.

Substitute the exact IDs, paths and line range.

```sh
selection='{
  "from":"2026-08-31T17:00:00Z",
  "until_time":"2026-08-31T18:00:00Z",
  "max_files":2,
  "max_bytes":1048576,
  "sources":[{
    "kind":"acp",
    "session_id":"SESSION_ID",
    "connection_id":"CONNECTION_ID",
    "connection_path":"/absolute/path/connections/CONNECTION_ID.jsonl",
    "session_path":"/absolute/path/sessions/SESSION_ID/log.jsonl",
    "first_line":1,
    "last_line":30,
    "proposal":{"agent":"my-agent","provider":"my-provider"}
  }]
}'
scripts/preview-acp-usage "$selection"
```

The same selection is available to a headless Lua consumer:

```lua
local preview = require("louiselm.session.usage_import")
local cancel = preview.preview(selection, function(report, err)
  -- Main-loop callback: examine report or the sanitized err.code / err.message.
end)
-- cancel() suppresses delivery; any already-started read still closes its file.
```

## Applying a confirmed preview

After reviewing the preview, explicitly confirm its exact digest, proposed
Agent/Provider mappings, source segments and time bounds. Supply the human
confirmer, UTC confirmation time and a review reference. Applying re-runs the
preview and refuses changed evidence or a changed selection. It never discovers
additional files, infers attribution from current configuration, or stores raw
prompts, tool content, environments or source payloads.

Choose the private destination explicitly. The following command takes the same
`selection` JSON used for preview and a declaration containing the digest from
that preview:

```sh
declaration='{"digest":"sha256:REPLACE_WITH_REVIEWED_DIGEST","bindings":{"1":{"agent":"my-agent","provider":"my-provider"}},"confirmer":"reviewer","confirmed_at":"2026-09-01T10:00:00Z","reference":"review-123"}'
scripts/apply-acp-usage /absolute/private/usage "$selection" "$declaration"
```

`bindings` explicitly names the Agent and Provider for every selected ACP
source index; its entries must match the reviewed proposals exactly.
Agent, Provider, confirmer and review reference must all be nonblank.
The directory must meet the recorder's existing ownership and mode checks. A
successful JSON report names the durable `batch_id`, digest, admitted and
existing turn counts, and excluded evidence count and bounded reasons. The
exclusion count includes preview reasons and option transitions as well as
excluded turns. Repeating an active declaration returns its batch ID.
Already imported facts remain owned by their original batch. An
overlapping or conflicting import never rewrites them. Ambiguous request-ID
overlap with live records is excluded; separate historical connections are
distinguished only where their reviewed source bytes and boundaries prove it.
Import identifiers are reserved: ordinary recorder writes cannot append new
observations to an imported turn or impersonate an imported option event.
Between-turn option observations are excluded with a reason when their source
cannot be separated safely from live or excluded history.

All admitted facts, source references and the declaration commit together.
Unobserved outcomes and unreported measurements remain absent; mixed turns
stay excluded from fixed-configuration comparisons. An incomplete cost stream
cannot produce a complete cost delta, and currencies are never combined.
Storage failures return sanitized errors and do not leave an import queued for
an implicit retry. Retry explicitly with a fresh evidence check.

The headless consumer is also available from Lua:

```lua
local import = require("louiselm.session.usage_import")
local recording = require("louiselm.session.recording")
local store, err = recording.new("/absolute/private/usage", function() end)
if not store then
  return -- handle err.code / err.message
end
local cancel = import.apply(store, selection, declaration, function(report, apply_error)
  -- Runs once on the main loop; inspect report or the sanitized error.
end)
-- cancel() suppresses delivery before writing starts; an accepted write finishes.
```

## Withdrawing and correcting a confirmed import

Use the exact `batch_id` from the apply report or the turn's human attribution.
Withdrawal affects every turn and option observation owned by that batch.
Check the scope first. Live observations and facts owned by other batches
remain visible, including any turns reported as `existing` in this batch.

```sh
audit='{"actor":"reviewer","withdrawn_at":"2026-09-02T10:00:00Z","reference":"review-456"}'
scripts/apply-acp-usage --withdraw /absolute/private/usage "$batch_id" "$audit"
```

Supply the operator's name, UTC decision time and a review reference. The
command returns a JSON receipt with the batch ID and the original audit fields.
Retrying after a failure or a lost response is safe. The first committed receipt
stands even if a retry supplies a different actor, time or reference. An unknown
batch fails. Nothing schedules a withdrawal or a retry automatically.

The Lua API accepts the same store and batch ID, with a Lua table for the audit.

```lua
import.withdraw(store, batch_id, {
  actor = "reviewer",
  withdrawn_at = "2026-09-02T10:00:00Z",
  reference = "review-456",
}, function(receipt, err)
  -- Runs once on the main loop with the stored receipt or a sanitized error.
end)
```

Plugin statistics, picker comparisons, event timelines, attribution filters
and replay reads exclude withdrawn evidence on the next read. When indexing,
`louiselm-usage` also excludes each turn or option event whose owning batch
has a withdrawal receipt. Until the refresh succeeds, queries can still show
the previous snapshot. Run `louiselm-usage index --all` for the default store
or `louiselm-usage index --source louiselm=/absolute/path/to/turns.sqlite3`
for a custom store. No rebuild is needed.

The monthly report runs `louiselm-usage index --all` before requesting
aggregates. Recall can use the refreshed usage index for turn metadata and
filters. Withdrawal leaves its separately indexed transcripts searchable.

The recording database retains the original rows. Inspect the declaration
and audit locally with a read-only SQLite connection to `turns.sqlite3`.

```sql
SELECT b.id, CASE WHEN w.batch_id IS NULL THEN 'active' ELSE 'withdrawn' END AS status,
       b.declaration, b.selection, w.actor, w.withdrawn_at, w.reference
FROM import_batches b LEFT JOIN import_withdrawals w ON w.batch_id = b.id;
```

Use `import_turns.batch_id` and `import_options.batch_id` to trace the retained
rows to `turns.id`, `turn_events.turn_id` and `option_events.id` via their
`turn_id` and `event_id` fields. These tables include withdrawn history.

To correct attribution, preview the selected evidence again with the correct
Agent and Provider. Confirm the new digest and bindings with a fresh review
reference, then apply that declaration. Check the new batch ID, counts and
exclusions. A withdrawn declaration cannot be reactivated, and an earlier
overlapping declaration cannot acquire its facts on retry. Active evidence
still prevents double counting. Live overlap and conflicting active attribution
still produce exclusions.
