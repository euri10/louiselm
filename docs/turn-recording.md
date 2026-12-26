# Durable turn recording

Every production Session, including headless Sessions, records turn metadata in
`$XDG_STATE_HOME/louiselm/usage/turns.sqlite3`, falling back to
`~/.local/state/louiselm/usage/turns.sqlite3` when the variable is unset or empty.
This is shared across Neovim profiles (`NVIM_APPNAME`). There is no opt-out. Headless
owners may choose an absolute private directory with `Session.new`'s third
argument, `{ usage_directory = path }`.

All shared LouiseLM state uses the same root, independently of the editor profile:

| Relative path | Owner and purpose |
| --- | --- |
| `usage/turns.sqlite3` | Session registry: durable facts, custom names and current routing preferences |
| `queues/queues.sqlite3` | Session registry: private frozen instruction and context payloads |
| `usage.json` | Chat: read-only legacy replay annotations |
| `forensics/` | Session registry: immutable Forensics records |
| `permissions.json` | Permission store: remembered rules |
| `abandoned.json`, `routing-evidence.json` | Neovim: abandonment breadcrumb and routing evidence |
| `capture-recordings/` | Neovim: private recording scratch, removed after successful ingestion |
| `capture/`, `workflow/` | Capture service: pairing/TLS, uploads and Attention |

Explicit headless store paths take precedence. `LOUISELM_CAPTURE_STATE_DIR`
overrides the Capture service's state base.
Configuration stays in its existing configuration directory, and canonical
capture audio stays beneath `$XDG_DATA_HOME/louiselm/captures`.

Older builds used `stdpath("state")/louiselm` for Neovim-owned state. Moving
existing records is an explicit operator action, never an import/setup side
effect. Settle all old writers before transferring their state, preserve
private permissions and a recoverable backup, and resolve existing destination
files before copying. A running editor retains its existing store paths until
its owners are disposed or explicitly transferred; installing updated files
does not change live objects. Do not turn QA backups into active permission rules.

`sqlite3` >= 3.38 with JSON support is required on `PATH`. CI installs it and
tests use real temporary databases. Each connection verifies the version, JSON
functions, foreign keys, schema version, DELETE journal mode, and synchronous
EXTRA. The development executable tested initially was SQLite 3.50.6. WAL is
not used. [SQLite's synchronous documentation](https://sqlite.org/pragma.html#pragma_synchronous)
describes the additional directory synchronization provided by EXTRA with DELETE
journals; the [WAL documentation](https://sqlite.org/wal.html#the_wal_reset_bug)
records the separate WAL reset defect affecting that installed version.

## Admission and lifecycle

`session:prompt(content, callback)` returns a random 128-bit hexadecimal turn
ID, or `nil, message` for immediate validation/Provider/identity failures. The
ID is **not an ACP request ID or evidence of peer receipt**. Once accepted, the
Session is `preparing` and rejects another prompt/configuration request until
admission ends. The callback runs once on completion or asynchronous failure;
Disposal suppresses later prompt callbacks as before.

Before dispatch, the registry's recorder commits all earlier queued facts and
the new immutable start row. Only its successful acknowledgement permits the
ACP prompt write. A failed admission leaves the Session `ready`, calls the
callback with an error, and sends no prompt. Accepted attempts advance the local
turn ordinal even if admission fails; consumers must use the durable ID for
identity. Chat retains an unsent instruction in the paused Session queue and
shows the error. Replacing it creates a new instruction identity.

A Handoff bypasses the queue. A successful `Chat:submit_handoff` starts
admission and locks the review. Only a matching `admission_settled` result
of `dispatched` closes it. Immediate refusal, `not_sent` and `cancelled`
leave the edited brief available for an explicit retry with `<C-s>`.
An `uncertain` result preserves the text but blocks resubmission from that
review. Check the target Session before sending another prompt.

An Agent configured with `auto = { model = "<advertised value>", effort = "<advertised value>" }`
opts new Sessions into baseline Auto admission. Omit `effort` only when the Agent
advertises no thought-level option. Set `auto.default = false` to start new
Sessions with the current pair pinned while keeping explicit Auto available.
Unset Agents use the ordinary path. Auto
holds the Session in `admitting` while it confirms the Model, re-reads the
Agent's effort choices, confirms the effort, and checks the effective pair.
It then enters the same durable `preparing` barrier. The operator can pin the
whole confirmed pair by changing either option with `set_config_option`, and
`session:set_auto(true, callback)` explicitly returns to Auto; `false` pins the
current pair. Model/effort selection and pin/Auto changes keep the Session
`configuring` until the private writer durably acknowledges the choice. The
optional callback receives a save error, if any, on the main loop. Disposal
suppresses late callbacks. The Chat options picker, header and winbar show Auto
or Pinned beside the effective pair; the picker offers an explicit mode change.

Schema version 4 adds mutable `routing_preferences`, keyed by configured Agent
and exact ACP Session ID, without rewriting historical facts or Forensics.
Resumed Sessions retain their saved mode despite a changed Agent default.
An older Session without preference data stays manual; it never inherits a
newly enabled Auto default. Saved pins are restored Model first, then effort
against the refreshed choices, before `ready` is published. Unsupported pins,
corrupt state and failed persistence are actionable errors; they never silently
select another pair or enable Auto. A saved Auto choice requires the Agent's
baseline to remain configured. These controls do not change reading workers.

Schema version 5 adds mutable `session_names`, keyed by configured Agent and
ACP Session ID. Explicit `options.name` values and `session:set_name(name)`
renames are saved through the same private asynchronous writer. Names supplied
before the Agent assigns an ID are saved during startup. Rename persistence
uses `recording_changed`/`recording_pending`/`recording_error`; failed writes
remain queued for `flush_recording`. Loading restores a saved name before
publishing `ready`, unless an explicit name was supplied or set during loading.
Generated local handles and ACP-ID display fallbacks are never saved as custom
names. Pre-feature stores have no recoverable name unless it was saved elsewhere;
set that name again after updating. Older plugin processes cannot read schema 5,
so restart all editors sharing this store when updating.

A failed or unknown configuration never triggers a resend. Chat first freezes
the visible text and selected context in the Session queue; after durable queue
admission, the next draft is separate. Each Session accepts up to 20 waiting
instructions. `:LouiselmQueue` reviews, cancels, replaces or reorders waiting
entries and continues a paused queue. Replacement from that picker is text only
and gives the replacement a new identity. Stop pauses waiting work, including
instructions added before the result arrives. An empty queue resumes after
a confirmed cancellation, normal completion or a known local stop before
dispatch. Failures, uncertainty and replacements still need review.
Unsent, dispatched and uncertain work remain distinct; neither an
unknown write nor an interrupted turn is automatically retried.

`:LouiselmStopAndSend` reserves one frozen replacement outside those 20 places.
Its reservation callback confirms durable admission, not cancellation or
delivery. Only the targeted turn's actual cancelled prompt response permits the
replacement to start; an ordinary completion or local cancellation before
dispatch does not. A plain Stop before the replacement's transport write vetoes
it. The older queue stays paused. After restart, a replacement known not to have
started is unsent; one that might have started remains uncertain and is not
replayed. Headless callers can target a turn with `session:stop(turn_id)` or
`session:stop_and_send(turn_id, prompt, callback)` and inspect queue state.

Queue payloads are stored separately from the payload-free turn record in the
private `queues/queues.sqlite3` file. With a headless `usage_directory`, the
queue file is `<usage_directory>/queues/queues.sqlite3`. Restoring requires the
same Agent, ACP Session ID and workspace plus evidence that the former owner and
recorded turns have settled. Restored work is paused until explicit Continue;
missing evidence leaves it unavailable for execution. Closing a Session fences
its queue before confirming Disposal. If the fence fails after local shutdown,
the callback reports failure and may offer a `release_unfenced` function to
release the local Session without claiming the saved queue was disposed. Chat
uses it to close the local view and warns that queue disposal is unconfirmed;
the fallback does not modify or retry the saved queue. Exiting the editor
retains saved work for review.

If you resume before the old Neovim exits, close it and send again in the
new editor. Send reloads the queue and checks who owns it. Only one editor
can take over the saved revision. A refused Send leaves your draft in place.
An exited editor's background activity alone does not block a settled empty
queue. Missing turn results still block it.

The headless `session:prompt` contract above
remains immediate; owners that want queued admission use `session:enqueue` and
its asynchronous callback.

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

`admission_events` is in the same private SQLite store. It records one
payload-free `decision` and one terminal `settlement` keyed by the returned
admission ID for every submission, including attempts with no `turns` row.
A dispatched admission uses that ID as its prepared turn ID. Decision metadata names the pair, origin
and reason. Ordinary and pinned submissions use `manual` / `current_pair`,
without selecting or changing their configuration. Auto also records payload-free
`selection` provenance: baseline
and requested pairs, resolved rule/workload, exact approval and global revisions,
labelled economic basis and allowance, or a typed fallback reason. These
figures describe approved comparisons, never factual billing or usage. See
[routing qualification](https://github.com/euri10/louiselm/blob/main/docs/routing-qualification.md) for `auto.rules` and explicit
submission metadata. The Session rechecks approvals and configuration after
confirmation and immediately before the ACP write; stale selection rejects
admission without retrying.
Continuation decisions also retain `recovery = { turn_id, reason }` for the
failed economical attempt; the requested pair and confirmed settlement show
whether baseline or a later manual pin was used.
A headless helper may pass `{ parent_turn_id = id }` as the third
argument to `session:prompt`, even when its Agent has no Auto baseline. This
explicitly correlated attempt uses the same admission record and may name a
parent that never dispatched.
Settlement metadata names the result, confirmed pair, complete option tuple,
configuration request IDs, reason code, and elapsed milliseconds. Request IDs
correlate changed option rows without requiring a prepared turn. The same facts
are emitted as typed `admission_decided` and `admission_settled` events. No prompt content or tool
payload is recorded there.

Immediately before the ACP write, the Session checks the options, Model,
resolved Provider, and cumulative-cost baseline against the committed snapshot.
A change during admission rejects the attempt with `prompt_rejected` rather
than sending under stale attribution. Chat renders that event as “Prompt not
sent”; the operator can submit again using the current configuration.

The lifecycle publishes `preparing` only after queuing its start row. An observer
may synchronously Cancel or Dispose there: the terminal observation follows
the start row, and the pending callback cannot dispatch or revive the Session.
Cancellation after dispatch is a request, not proof of completion. A terminal
ACP response supplies completion/failed/cancelled evidence; transport loss and
Disposal explicitly record that no terminal response was observed. Prompt silence
alone never ends a turn or produces a failed outcome; it remains active until
the peer responds, an explicit error occurs, or the operator disposes it.

Agent-reported terminal failures (AIR `sessionFailure` metadata on the prompt
response) record `failed` with `peer_response=true`, including any reported
usage. The prompt callback receives `nil, message`; an `error` event replaces
`turn_done`. The ACP connection stays available, and the Session returns to
`ready` once the Agent is idle and permission requests are settled. Chat keeps
the diagnostic visible. Failures pause accepted follow-ups for review; the
operator can inspect the queue, choose another Model and explicitly Continue.

A failed qualified economical attempt instead persists local
`routing_recovery = { turn_id, reason }`, with reason `not_sent`, `turn_failed`
or `delivery_unknown`. In Auto, the next authorized submission confirms the
configured baseline before dispatch, bypassing economical rule selection.
An explicitly queued follow-up is a separate authorized submission. After a
failure it continues only after operator review and explicit Continue, when the
Session is safe and idle. No original failed request is
replayed, no tool is rerun and no workspace change is undone. Queue replacement,
editing and captured-context ownership still apply. The header shows pending
baseline recovery, including after supported `session/load` resume.

A later manual Model/effort change or pin stays authoritative; its continuation
records the recovery source and actual pair. Recovery remains pending through
rejected admission, cancellation and further failures, and clears when a
continuation completes. Completion clears local recovery only: it neither
proves correctness nor changes qualification approvals. If baseline cannot be
confirmed, input remains a draft; restore baseline availability or select a
manual pin and submit explicitly. A dead Session requires operator restore and
resume or explicit Handoff; it never changes Agents or claims prompt delivery.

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

Recording failures publish `recording_changed` with a typed, sanitized error and
pending-write state. `Session:inspect()` exposes the same fields. Active work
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

Each SQLite process has a 1-second lock wait and a 5-second process bound.
Acknowledgements and recording observers run on Neovim's main loop. Disposal
does not kill an already queued final write: the bounded operation drains
independently, and its callbacks cannot revive a removed Session. If the editor
exits or storage remains broken, only committed facts survive. A missing
terminal fact means **completion unobserved**, including after resume; loading
history never invents a completion or reuses an old turn ID.

## Schema version 2

The writer upgrades version 1 transactionally by adding `option_events`; existing
turn facts remain untouched. Older writers refuse version 2. Restart other
editors using an older plugin before continuing to record into this database.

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

Outcomes are `completed`, `cancelled`, `failed`, `disposed`, or `not_sent`.
`peer_response` distinguishes a received terminal ACP response from local
termination/admission failure. There can be at most one outcome per turn.
Prepared rows alone are attempts, not proven started work. A dispatched turn
without a terminal observation has unknown completion. Neither timestamp nor
process disappearance proves successful completion.

`usage` preserves every supported reported token field: `total_tokens`,
`input_tokens`, `output_tokens`, `thought_tokens`, `cached_read_tokens`, and
`cached_write_tokens`. Zero is retained when reported; missing fields remain
absent. Context occupancy is never substituted for consumption.

Cost observations preserve the baseline, every accepted active-turn cumulative
reading, currency changes, decreases/resets, and explicit clearing. No per-turn
price is guessed. Consumers can derive a complete delta only from an observed
baseline, at least one in-turn reading, and an uninterrupted same-currency,
nondecreasing sequence. First
readings, a reset, clearing, or currency switch make a whole-turn delta
unavailable; do not treat a later partial delta as the whole turn or sum
currencies. Late idle readings can become the next turn's baseline but are not
retroactively attributed to a finished turn.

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

A response records only its explicitly requested option/value as requested.
Additional changed options remain observations. A notification has no request
link, even while a request is pending. If a notification already confirmed the
whole change, an identical response adds no event or retrospective request link.
Failed requests do not themselves create transitions. No timing-based cause or
operator motive is inferred.

An active attempt retains its immutable prompt-start tuple. Any associated
`option_events` row makes that attempt unsuitable for comparisons claiming one
fixed option combination, even if the values later return to their starting
values. `Session:inspect().turn_options_changed` exposes the same fact for the
current/latest attempt and resets on the next attempt. Consumers exclude these
turns from fixed-combination comparisons with `NOT EXISTS (SELECT 1 FROM
option_events o WHERE o.turn_id = turns.id)`; they remain in overall usage and
outcome counts. Do not estimate how consumption splits across configurations.

Option-write failures use the existing durable retry/admission barrier and do
not undo the configuration the Agent actually accepted. An unresolved Provider
adds a Session-local `recording_error` with code `attribution`; successful storage
alone cannot clear it. A confirmed valid configuration clears that error, and
prompt admission still requires all earlier writes to commit. Other Sessions
are unaffected by this attribution error. Option events carry no guessed
Provider: resolved Provider attribution remains part of each turn's start row.

## Integrity and scope

The recorder is owned by the Session registry. It serializes local writes;
SQLite transactions coordinate independent registries/editors. Duplicate
acknowledgements retry the same encoded ID/sequence/content. Identical facts
are idempotent; conflicting facts fail the transaction and never overwrite
history. Failed writes stay queued. Invalid metadata fences that writer rather
than allowing a successful admission with no start row.

The directory must be owned and mode 0700; the database must be an owned regular
0600 file with one link; existing SQLite sidecars must meet the same checks.
SQL values are hex-encoded text literals; caller
strings never become SQL identifiers, SQL grammar, shell text, or CLI commands.
The CLI receives an argument array and SQL on stdin, with user startup scripts
disabled. Errors contain neither SQL nor record contents. No prompt, tool,
environment, or raw error payload is stored. Facts have no automatic expiry or
lossy rollup.

## Replay annotations

The Session lifecycle counts historical user turns during `session/load`, grouping
consecutive user chunks, including non-text content. Intermediate historical state
updates do not end replay. Each successful local prompt dispatch records its
`transcript_turn` after the observed history; failed admission and cancellation
before dispatch consume no transcript position. The random durable turn ID remains
the identity of the fact. Loading the same Session never records its history again.

`session:usage_history(callback)` asynchronously reads committed associations for
exactly that Agent and ACP Session, returning `{id, turn, usage?}` records on the
main loop. The known ACP ID is available before load initialization finishes.
It first acknowledges any pending writes owned by this registry, so an immediate
reload cannot outrun the previous completion. The underlying store read creates
no database and migrates no history; missing storage returns an empty list and
other failures return a typed error.

Chat waits for this read before presenting queued replay events, preserving their
immutable status and order. It shows exact SQLite usage beside the associated
turn and uses exact entries from the pre-rollout `usage.json` only where no new
association exists. A new unmeasured turn or several durable IDs at one position
suppresses fallback rather than guessing. A read failure is visible and does not
prevent rendering the available history. Queued callbacks cannot revive a disposed
view; live completion snapshots retain their own measurements even if a later turn
has already started before the UI callback runs.

Old SQLite dispatches that lack `transcript_turn` remain unassociated; timestamps
and attempt counts cannot reconstruct that evidence. External changes to an Agent's
history (truncation/reordering, or concurrently prompting the same ACP Session)
cannot be made lossless by client ordinals. No prompt content is stored or matched.

`usage.json` is read-only: its write APIs are removed. Exact legacy annotations
remain readable; legacy marginal buckets never enter the Session options picker
or SQLite analytics.

## Exact option cohorts

`session:option_usage(option_id, callback)` snapshots the confirmed configuration
and resolves Provider for each advertised candidate with every other typed option
unchanged. It acknowledges pending recorder writes before querying committed
history. A candidate with unresolved Provider returns an attribution error; a
storage failure remains distinct from an empty cohort. Callbacks run on the main
loop. The picker discards pending results after configuration changes, Session
switching, a newer picker, or Disposal.

`store:usage_summaries(cohorts, callback)` is the shared typed SQL query boundary.
Each closed filter specifies Agent, Provider, and the complete option tuple. One
read-only transaction queries all candidates; it creates no store and migrates no
history. SQL excludes unsent attempts and turns with associated option changes.
No match returns zero turns and absent measurements, never a broader fallback.

Summaries return dispatched turn counts, outcome counts (including `unobserved`),
each reported token field's mean and measurement count, and complete cost deltas
with separate means and counts per currency. Cost coverage requires a terminal
peer response and the uninterrupted baseline/readings described above. Zero is
a measurement; absent telemetry is not. The picker names total turns and the
denominator for each displayed metric, or shows `No matching history`.

## Interactive usage history

`:LouiselmUsage` opens committed history without requiring a live Session. It
starts with totals across all recorded dispatched turns. There is no optional
configuration gate. Each refresh queries SQLite asynchronously; closing the
buffer or replacing the query cancels its reader. Pending recorder writes are
not flushed by exploration. Refresh after a turn finishes to include new facts.
Pressing `q` returns to the buffer that opened the explorer when it still exists,
including an unlisted chat. Disposing from another active buffer keeps its focus.
Pressing `p` while a next page loads returns to the previous page.
Completed queries select the first result while the explorer is active, so
Enter inspects that result immediately after paging or returning to a list.
The explorer uses Markdown headings, emphasized labels and literal values with
Neovim's built-in Markdown syntax highlighting. Its filetype stays
`louiselm_usage`; no Markdown renderer or Tree-sitter parser is required.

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
is one joint filter. Boolean `false` differs from string `"false"`; JSON `null`
matches an absent dimension. Strings match their decoded values even when the
recorder and SQLite use different JSON escapes. Filters always use recorded
attribution and the immutable starting tuple. Unknown query fields and invalid
values are errors.
Dimension values reflect matching recorded turns, not current Agent settings.
Use `f` and `{"attribution":"machine"}` to restrict results to
machine-observed attribution. Turn rows and their inspection show the source;
human attribution includes its declaration, batch identity, selection and
evidence references. Default queries and picker comparisons include both.

Turn ranges and buckets use the recorded `prepared_at` timestamp. Event ranges
use `observed_at`. UTC is explicit throughout; ranges include their start and
exclude their end. Hour/day buckets follow UTC clock/calendar boundaries, with
no local-time or daylight-saving conversion. Opening a bucket retains any
narrower outer time range. Ordering within an observation stream uses sequence
numbers to break timestamp ties; ordering across streams does not imply causality.

Overall and Agent/Session totals retain mixed turns. A summary filtered or grouped
by Provider, Model, or options excludes mixed turns and reports the exclusion
count. This conservative rule never allocates a mixed turn's measurements to a
fixed configuration. Turn listings still support starting-value filters and
`mixed = "only"`, so excluded evidence remains inspectable. Details show the
starting tuple, cost baseline, recorded usage/outcome, changed-during-turn state,
option replacements, observed source, and request links only where established.
Between-turn transitions are available in the Session timeline; a configuration
filter cannot attribute those transitions to an unrecorded Provider.

Each token field and currency has its own sum, mean, and measured-turn coverage.
Unreported metrics remain absent; zero remains a measurement. Costs use the
picker's complete-delta rules above and never combine currencies or estimate
prices. The display bounds pages to 25 rows; the API permits 1–100 rows. Facts
are retained indefinitely. Each page is a fresh snapshot; concurrent recording
can change totals or page positions, so refresh to restart an inspection.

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

On-demand advisory reflection is provided by the maintainer's
`louiselm-usage-reflect` skill. It consumes this structured query API, reports
coverage and source references, and separates hypotheses from measured facts.
It does not change configuration, authorize actions, or access transcript/tool
content. Its source and installation belong to the maintainer's skill catalog;
collection and exploration remain independent of it.

## Historical ACP import preview

Historical import starts with an explicit dry run. It reads only selected ACP
wire JSONL files and never opens or changes the usage store. Native-only
histories, including Codex rollouts, are reported as
unsupported. Source selection does not establish that older or evicted data is
complete.

For each connection, select its `connections/<connection-id>.jsonl` file and
the inclusive line range belonging to that connection in the paired Session's
`log.jsonl`. The Session range must start with the `session/new` response or
the `session/load` request. A new Session response must match a request at
or before the response time. A load cannot share a connection with a new
Session request. A range starting after line 1 requires an observed exit on
the preceding line and cannot predate that exit. Multiple ranges from the
same Session file must be adjacent, and each new binding must follow the
preceding exit. The preview excludes missing or ambiguous boundaries.
Use exact paths and line ranges already identified by the operator; the preview
does not discover or scan histories. The connection ID is the selected filename
without `.jsonl`; it is not a claim about a renamed file's origin.

The selection requires an inclusive `from`, an exclusive `until_time`, and
explicit file and byte limits. Timestamps are UTC with up to millisecond
precision. Full file bytes count against the limit even when only a line range
is selected; the digest covers those bytes and the complete selection. Values
before `from` can establish starting options and the cost baseline for a
selected dispatch. A response at or after `until_time` is outside the preview,
so that dispatch remains without an observed outcome. Agent and Provider are
human proposals, always marked `unconfirmed`; no Model name or current
configuration establishes them.

Prompt and option requests must identify the selected Session. Responses
match request IDs by type and exact value within the connection. Numeric IDs
must be integers between −9007199254740991 and 9007199254740991 inclusive.
If malformed or unmatched option evidence interrupts a turn, the preview
marks it `options_uncertain` and `mixed`. Its dispatch still counts in overall
statistics. Fixed-configuration comparisons omit it, and later dispatches
need a new complete option snapshot.

The report contains the exact selection, a proposed attribution batch for each
ACP source segment, per-file status and digest, candidate dispatches and option
replacements, source/line references, bounded exclusions and counts, and a
selection digest. Supported option tuples are taken from full
validated `configOptions`; missing, malformed, or unsupported options do not
become a guessed tuple. Matched responses identify their request, but do not
attribute other changes to it. Missing completion and token fields stay absent;
cost readings retain explicit clearing, resets, and currency changes without
calculating a price. A malformed or truncated cost stream has `telemetry_gap`;
do not derive a complete cost from it. The report omits prompt, tool,
environment, replay-content and error-message payloads.

The preview limits a selection to 16 source segments, 32 distinct files, 8 MiB
total, 10,000 Session lines per segment, 50,000 lines per file, and 256 KiB per
record. At most 1,000 candidates, 1,000 transitions, 128 cost readings per turn
and 256 exclusion details are returned; the exclusion count includes reasons beyond the detail
limit. Limits and incomplete, changed, unreadable, missing, or unsupported
sources are visible in the report. Each read checks file identity, size and
timestamps before and after reading. A five-second operation bound and
scheduled parsing keep the editor responsive. Re-run the same selection and
compare its digest before any future confirmation: the digest describes the
bytes read, not a continuing watch on the source files.

For example, after substituting an actual connection ID, exact paths and line
range, run the explicit JSON report consumer:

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

Subsequent statistics, picker comparisons, event timelines, attribution filters
and replay reads exclude withdrawn evidence. The private database retains the
declaration, source references, normalized turns, events and option observations.
Inspect the audit locally with a read-only SQLite connection to `turns.sqlite3`.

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

Writers upgrade the private database to schema 7 in the write transaction.
Older writers reject that schema. Current readers can inspect older stores
without migrating them. Update all writers before using the upgraded store.
