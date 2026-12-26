# Explicit selected-content reader

Leave `agents.<name>.reader` unset to keep ordinary reads without a Reader
control. To ask one question about a line snapshot, use the headless API
below. Neither path requires Auto.

**Enabling automatic Reader grants standing permission** to send each
eligible file's current content, real path and Agent-authored question
to the configured worker Provider without another prompt. Questions may
quote private conversations. Permission covers later edits and new files at
any depth under an allowed directory. Existing tool permissions and
auto-approval still apply.

## Enable automatic reading

Start with Reader off. Choose files and exclusions before enabling it.
Inside the main Agent, configure a worker with its complete advertised
option tuple. Obtain [comparison approval](routing-qualification.md)
for this reader workload, both routes and policy revision with comparable
economics. Neither approval nor the switch alone authorizes a call.

```lua
reader = {
  enabled = false,
  paths = { "/project/ci.log" },
  directories = { "/project/reports", "/project/docs" },
  exclude = { "/project/reports/private", "/project/docs/agent-testing.md" },
  min_bytes = 4096,
  requests = 2,
  workload = "ci-failures",
  skill = "investigate-ci",
  policy_revision = "reader-policy-1",
  candidate = {
    agent = "worker",
    provider = "Example",
    model = "small",
    model_option_id = "model",
    options = {
      model = "small", mode = "ask",
      reasoning_effort = "default", max_tokens = "default",
    },
  },
  limits = { input_bytes = 65536, output_bytes = 4096, max_tokens = 256 },
},
```

### Limit what can leave

- Choose 1–64 files (`paths`) and trees (`directories`) in total. The rule
  grants no filesystem access and lists no directories. Only the file
  actually read qualifies. `reports-old/run.log` falls outside `reports`.
- Put sensitive material and every required reference in `exclude` before
  adding files. Up to 64 exclusions cover each named path and descendants,
  overriding exact and narrower allows. Leave uncertain trees out.
  AGENTS.md, CLAUDE.md, GEMINI.md and SKILL.md always stay direct regardless
  of case. Declare other required reading yourself.
- Use canonical absolute paths unique per list, at most 512 bytes each.
  Exclude by real target. Omit root, trailing slashes, repeated separators,
  dot segments, control characters and globs. The adapter checks the open
  file. LouiseLM rechecks the resolved path. Aliases, multiple hard links
  and unverifiable identities stay direct.
- Choose `min_bytes` from 1–131072, within the input limit, and `requests`
  from 1–64 jobs per parent. Allow room for the question and encoded envelope.
  Automatic routes default `limits.version` to 1 and `limits.timeout_ms`
  to 30000. Supply all three size limits.

| Limit | Inclusive range |
| --- | --- |
| `input_bytes` for the whole encoded prompt | 1–131072 |
| `output_bytes` for answer and thought together | 1–65536 |
| `max_tokens` for output | 1–8192 |
| `timeout_ms` per job | 1–30000 |

### Authorize a submission

The Session starts off unless `enabled = true`. Use **Reader** in
`:LouiselmSessionOptions`, or call `session:set_reader(true)` or
`session:set_reader(false)` and check the returned boolean and optional error.
Chat requires idle for enabling and other option changes. The switch leaves
the main Model, effort, Auto or pin and permission mode unchanged.

Mark each submission separately. In Chat select exactly one Skill bound
by `reader.skill`, here `investigate-ci`. A trusted headless caller can pass
the exact `reader.workload` instead, as in
`session:prompt("Investigate CI", nil, { workload = "ci-failures" })`.
Omit `reader.skill` to allow explicit workload IDs alone. If both selectors
are supplied, both must match. Queued prompts keep their own selection.
Slash commands bypass staged Skills. Prompt text, phase, tool arguments,
Auto and previous turns grant no access.

A matching read can reach the worker even with a pinned main Model.
An unmarked follow-up stays `direct` with `workload_unmatched` and zero
attempts. Changing main options invalidates the comparison and stops
pending work. A different pair needs its own approval.

**Turn Reader off during a turn to cancel immediately**, even during startup.
Sent data and charges cannot be recalled. The attempt counts. An active
parent gets one ordinary direct read with the usual permission, source
and output checks. Expect `fallback` with reason `disabled`. Cancelling or
disposing the parent stops the pending read without fallback. Late replies
have no effect. Re-enabling requires a later qualifying submission.

## Adapter interception

Only the maintained Linux ACP v1 adapter's advertised
`io.github.euri10.louiselm.bulkRead` version 4 can intercept a local
`read_file` before Model consumption. Notifications alone cannot.
Older runtimes, shared processes, helpers, editor filesystem reads, shell,
MCP, explicit ranges, missing questions and unlisted files stay direct.

The editor supplies the route and scope. Check the exact Session and turn,
path, question (up to 4096 bytes) and effective main and worker tuples.
Each request needs a fresh 32-character lowercase hexadecimal `job_id`.
A repeat cannot start a second worker. The adapter reports the final source
check with that ID so a delayed rejection cannot invalidate a later answer.
The helper receives a complete normalized snapshot without chat history.
The adapter receives numbered references and inserts its resolved path.
The question and result remain in ordinary main tool history.

Each parent counts jobs started, including qualification and interrupted
attempts. A worker gets one attempt. Matching failures stay direct for
the turn, keyed by approved path, extent, normalized snapshot and question.
The key grants no filesystem authority. A new turn starts fresh. Busy worker,
exhausted request cap, deadline, lost allowance, missing context, empty
evidence or invalid response causes fallback without replaying the parent.

### Complete file analysis

For a 2,000-line report, request
`read_file({"path":"reports/run.log","question":"Which failures recur?","whole_file":true})`.
Only this flag with a valid question and no range permits analysis beyond
the ordinary window. A question alone requires a complete read below 200
lines and within 65,536 characters. Omitting `line` and `limit` never widens it.

The adapter normalizes LF and CRLF, preserving line numbers. The complete
encoded request, including path, provenance and instructions, must fit.
Overflow sends no prefix. Before the next main Model request, the adapter
reopens the original file and checks identity and all normalized content,
including lines past 200. Changed identity or lost access fails the read.
Changed content discards the answer. Otherwise a checked answer and
references replace the tool result.

On refusal or failure the main Model gets at most 200 lines and 65,536
characters. Incomplete whole-file results start with
`[Incomplete read. Request targeted lines with line and limit.]`.
Request `line = 1995, limit = 6` to inspect the end directly.

### Inspect a decision

The header shows a short indicator when space permits. Use
`:LouiselmSessionOptions` or `session:inspect().reader` for route, caps, status
and counts (`scope.files`, `scope.directories`, `scope.exclusions`).
“v1 verified” confirms only the main adapter handshake. Each helper must
acknowledge its own tool-less contract. A completed answer shows the approved
route. Unsupported Sessions stay direct.

Watch `reader_changed` for running, completed, cancelled or fallback outcomes.
The event omits source names, content and questions. Check
`session:inspect().reader_outcome` for available parent, helper and job IDs,
count, duration and reason. Direct reasons include `excluded`, `instruction`,
`outside_scope`, `unverified_path`, `ordinary_read` (including targeted reads),
`client_read` and `read_size`. Missing approval gives `unqualified`.
A stale answer can give `source_changed`.

The private database orders `reader_events` per parent `turn_id`. Rows
record route, workload, policy revision, decision and limits. Completion
includes elapsed time and approval revision when known. A later `answered`
or refusal records the adapter disposition. Running and cancellation rows
can already carry the helper ID. Count distinct `helper_turn_id` values.
Join to `turns` for confirmed options and `turn_events` for usage and cost.
Reader rows omit paths, questions, content, answers and billing amounts.

## One headless question

`api:read_selected_content(job, callback)` starts a distinct Session with
complete caller-selected snapshots. It never opens their paths or discovers
files. For each `ComparisonRoute`, supply Agent, resolved Provider, Model,
Model option ID and complete supported options. The candidate is the worker.
A current exact reader approval is required. Feedback or a caller flag
cannot authorize a trial. Obtain separate trial authority and qualification
before using an unqualified route.

```lua
local reader, err = api:read_selected_content({
  scope = {
    workload = { kind = "reader", id = "status-summary" },
    baseline = baseline_route,
    candidate = reader_route,
    policy_revision = "reader-policy-1",
  },
  parent_turn_id = parent_admission_id,
  parent_allowance_ms = 30000,
  question = "What status does this selected source report?",
  sources = {
    { id = "status", path = "status.txt", first_line = 10,
      lines = { "Idle" }, provenance = "operator-selected snapshot" },
  },
}, function(result, failure)
  if failure then return end -- stable code and payload-free message
  -- result.answer, references and missing_context are bounded.
end)
-- reader:dispose() cancels; api:dispose() also disposes owned jobs.
```

Omit `limits` for these defaults. If supplied, include exactly all five fields.
Use positive integers within the table above and version 1.

```lua
{ version = 1, input_bytes = 131072, output_bytes = 65536,
  max_tokens = 4096, timeout_ms = 30000 }
```

The timeout includes qualification and startup. It cannot exceed the caller's
remaining `parent_allowance_ms`. This bounds local waiting subject to editor
scheduling. Provider charges may continue. Keep the question within 4096 bytes
and parent ID within 256. Supply 1–16 sources with unique IDs (128 bytes),
display paths (512 bytes), provenance (1024 bytes), positive first lines
and dense nonempty arrays of individual lines. No embedded CR, LF or NUL.
The full encoded instruction, question and snapshots must fit without truncation.

### Worker contract

Require the maintained `acp-llm-adapter` version 1 advertisement under
`agentCapabilities._meta["io.github.euri10.louiselm.selectedContent"]`.
Send exact limits in `session/new._meta` under the same key. Require exact
acknowledgement, confirm every option and Provider through ACP, then recheck
approval before sending content. Unsupported runtimes fail before disclosure.

The immutable contract permits one prompt attempt and one Model request.
No tools, MCP servers or additional directories are available. Option and
mode changes cannot grant tools or remove the token cap. A tool delta,
combined byte overflow or streaming deadline ends the attempt without retry.
Plan mode alone permits independent reads. These limits depend on the
maintained tool harness and cannot confine arbitrary executables.

Require closed JSON with `answer`, `references` and `missing_context`.
Reject malformed JSON, extra fields and forged references. Allow 64 references
to selected `source_id` values with inclusive line bounds and 16 missing-context
descriptions of up to 2048 bytes each. Thoughts count toward limits but never
supply the answer. LouiseLM attaches the selected path, provenance and SHA-256
of all selected lines joined with newline bytes. Validation establishes
membership only. It cannot verify truth or fill gaps.

Results include helper and parent admission IDs, approval report and revision,
confirmed route and observed usage. Correlation survives absent parent dispatch.
Default recording omits questions, sources, answers, thoughts and tool content.
Adapter helpers persist no raw history or source-derived title. Explicit
protocol logging still follows its own policy. Missing usage stays unknown.

Caller or API disposal releases the timer and worker and settles once. Late
callbacks cannot revive work. Cleanup failure prevents success and remains
visible on repeated disposal. The main Model, pin, history and permissions
stay unchanged. Offline checks in `tests/routing/reader_spec.lua` and adapter
`selected_content` tests cannot certify quality or authorize paid disclosure.
