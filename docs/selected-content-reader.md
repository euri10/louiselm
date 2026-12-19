# Explicit selected-content reader

`api:read_selected_content(job, callback)` answers one explicit question in a
distinct headless Session using complete caller-selected line snapshots. It
never opens their paths or discovers additional files. No main Auto setting is
required. The maintained `acp-llm-adapter` must be rebuilt with the new contract;
unsupported runtimes fail before content is sent. Plan mode permits independent
reads and is insufficient. Ordinary Agent approval policies remain unchanged.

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

Routes are complete `ComparisonRoute` records: configured Agent, resolved
Provider, advertised Model and Model option ID, plus the complete supported
option tuple. The exact pair, reader workload and policy revision require a
current durable qualification approval. The candidate is the worker. Every
option is confirmed through ACP before dispatch; the complete tuple and
resolved Provider must match. Approval is revalidated after configuration.
This production API infers no experimental trial authority from a caller flag,
feedback or an unapproved comparison. Separate trial authorization and
qualification must precede use of an unqualified route.

Optional closed `limits` defaults to:

```lua
{ version = 1, input_bytes = 131072, output_bytes = 65536,
  max_tokens = 4096, timeout_ms = 30000 }
```

Positive integer limits can be narrowed within those byte/time ceilings;
output tokens have a maximum of 8192. The input limit includes the entire
encoded instruction, question and snapshots. Oversized input is refused rather
than truncated. Questions have a 4096-byte ceiling; at most 16 sources have
unique IDs, display paths, positive first-line numbers, dense individual-line
arrays and explicit provenance. The caller owns its remaining parent allowance;
the whole job, including qualification/startup, cannot outlive its local timeout
or that allowance. This bounds local latency, not Provider-side billing, and is
not a hard real-time scheduling guarantee.

The adapter advertises version 1 under
`agentCapabilities._meta["io.github.euri10.louiselm.selectedContent"]`.
LouiseLM sends exact limits in `session/new._meta` under the same key and
requires an exact acknowledgement before sending content. The immutable
Session contract permits one prompt attempt and one Model request, with no
advertised or executable tools, MCP servers, or additional directories.
Mode/option changes cannot grant tools or remove the output-token ceiling.
A tool delta, combined answer/thought overflow, or streaming deadline ends the
attempt without a follow-up request. This is confinement in the maintained
tool harness, not kernel containment of an arbitrary executable.

The worker returns closed JSON with `answer`, `references` and `missing_context`.
Each reference names a selected `source_id` and inclusive first/last line.
LouiseLM validates membership and attaches the selected path, provenance and
SHA-256 of the complete selected lines joined with newline bytes. At most 64
references and 16 bounded missing-context descriptions are accepted. Valid
references establish provenance, not semantic truth; missing evidence remains
missing. Non-JSON, extra fields and forged references are refused. Thoughts
count against output limits but are not answers.

Results also include worker/parent admission IDs, qualification report/revision,
confirmed Agent/Provider/Model/options and observed usage. Ordinary recording
preserves helper correlation even if the parent never dispatches. Default
LouiseLM recording contains no question, snapshot, answer, thought or tool
content. Adapter helpers persist no raw history or source-derived title;
explicit protocol logging follows the existing logging policy. Missing usage
remains unknown, and cancellation is not evidence of zero billing.

Caller/API disposal releases the owned timer and worker, settling once. Late
callbacks cannot revive it; cleanup failure prevents success and remains
visible on repeated reader disposal. Main Model, pin, history and permissions
are untouched. The explicit API never retries.

`tests/routing/reader_spec.lua` exercises the actual headless consumer with
asynchronous ACP doubles; the adapter's `selected_content` tests exercise actual
turn and registry boundaries with a fake Provider. Full suites, static analysis
and generated docs checks remain required. These offline gates neither certify
paid Model quality nor authorize a live paid call or Provider disclosure.

## Adapter interception

Only the maintained Linux ACP v1 adapter's advertised
`io.github.euri10.louiselm.bulkRead` version 4 contract can intercept a
local `read_file` before Model consumption. Older adapters stay direct.
The tool-less worker still uses `selectedContent` version 1. The parent admission owns the
extension request and checks the exact Session and turn IDs, selected path
and question. The route and comparison scope come from the editor. A fresh
comparison must match the effective main tuple and worker tuple and pass
the automatic economics checks. The helper receives the real path,
complete normalized read and bounded question. LouiseLM attaches no chat
history. The adapter receives numbered references
and inserts its own resolved path. The question and response remain part of
ordinary main tool history.

Explicit ranges, required instructions and their references, reads with no
question, editor filesystem reads, shell, MCP and unadvertised runtimes stay
direct. ACP notifications alone provide no interception. Contained, Run-owned,
shared-process and helper Sessions cannot acquire this bridge.

Each parent counts jobs started, including qualification and interrupted
attempts. A worker gets one attempt. Matching failed jobs stay direct for
the rest of that turn. The in-memory key covers the exact approved path,
read extent, normalized snapshot and question. It grants no filesystem authority. Another
turn starts fresh. A busy worker, exhausted request cap, deadline, lost
allowance, missing context, empty evidence or invalid response falls back
without replaying the parent. See `session:inspect().reader_outcome` for the
parent and available helper admission IDs, adapter `job_id`, job count,
duration and reason. Each adapter request carries a fresh job ID. A repeated
ID cannot start a second worker. The adapter reports its final source check
with that ID so a delayed rejection cannot invalidate a later answer.
A cancelled job can still incur charges. Unobserved usage stays unknown.

The private turn database retains ordered `reader_events` for each parent
`turn_id`. Each row records a decision, the configured route, workload,
policy revision and limits. Worker completion includes elapsed time and
the approval revision when known. A subsequent `answered` or source refusal
records the adapter disposition for the same job. Only the worker outcome
links to the helper admission. Use that `helper_turn_id` to look up the
confirmed tuple in `turns` and observed usage and cost in `turn_events`.
Count each helper turn once. The Reader rows omit paths, question, content,
answers and billing amounts.

### Complete file analysis

For a 2,000-line report, the main Agent can request
`read_file({"path":"reports/run.log","question":"Which failures recur?","whole_file":true})`.
Only this explicit flag with a valid question and no range permits analysis
beyond the ordinary window. A question alone can delegate only a complete
read below 200 lines that fits the direct character limit. Omitting both
`line` and `limit` never widens the read by itself.

The adapter normalizes LF and CRLF lines and sends one complete snapshot.
Line 2000 remains line 2000. The encoded question, instructions, path,
provenance and lines must all fit the configured input cap. No prefix is
submitted on overflow. A checked answer and references replace the tool
result before the next main Model request.

After waiting, the adapter reopens the original file and checks its identity
and complete normalized contents, including lines past 200. Changed content
discards the answer. Changed identity or lost access fails the read. On
failure or refusal the main Model gets at most the ordinary 200 lines and
65,536 characters. An incomplete whole-file result starts with
`[Incomplete read. Request targeted lines with line and limit.]`.
For example, request `line = 1995, limit = 6` to inspect the end directly.

## Enable automatic reading

Leave `agents.<name>.reader` unset for ordinary direct reads with no Reader
control. A configured reader starts off unless `enabled = true`. Enabling it
grants standing permission to send each eligible file's **current contents,
real path and main Agent-authored question** to the specified worker Provider
without another prompt. The question can quote private conversation text.
Existing tool permissions, including auto-approval, still apply.

Each submission must also identify the approved work. A trusted headless
caller can pass the exact `reader.workload` as prompt metadata. In Chat,
select exactly one Skill whose name the operator bound with `reader.skill`.
Omit that field to allow only explicit workload IDs. If a caller supplies
both selectors, both must match. A queued prompt carries its own selection.
Slash commands bypass staged Skills. Prompt text, phase, tool arguments,
main Auto selection and earlier turns grant no access.

Here is an example field inside the main Agent definition. Replace the sample
route with one configured Agent and its complete advertised option tuple.
Approve the comparison for this workload and policy revision with comparable
economics as described in [routing qualification](routing-qualification.md).
Neither the toggle nor an approval alone permits a worker call.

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

For example, select the `investigate-ci` Skill in Chat and ask about common
test failures. The headless equivalent is
`session:prompt("Investigate CI", nil, { workload = "ci-failures" })`.
With Reader enabled, a successful complete read of a new `reports/run.log` with
the question “Which failures have the same cause?” can reach the approved
worker even with a pinned main Model. Repeat the same read and question
on an unmarked follow-up and the main Model gets the ordinary direct read.
Check `session:inspect().reader_outcome` for `direct` with reason
`workload_unmatched` and zero attempts. A change to the main options
invalidates the comparison for the turn and stops pending work.

Use `paths` for individual files, `directories` for trees, or both. Select
1–64 entries in total. **Standing approval covers later edits and new files
at any depth.** It never lists a directory or changes filesystem permissions.
In this example `reports-old/run.log` is outside the tree. Each matching
submission can delegate only the file actually read.

Put sensitive material and **every required reference** in `exclude` (up to
64 files or trees). An exclusion covers the named path and all descendants,
even inside a narrower allow or on an exact file allow. For example, the
main Model still gets `docs/agent-testing.md` through ordinary permitted reads.
AGENTS.md, CLAUDE.md, GEMINI.md and SKILL.md always stay direct regardless
of case. Only the operator can declare other required reading. Update the
rule before adding new required or sensitive material to an approved tree.
Leave uncertain trees out of scope.

Use unique canonical absolute paths within each list, up to 512 bytes each.
Omit trailing slashes, the filesystem root, repeated separators, dot segments,
control characters and globs. Use the real target name for exclusions.
The adapter checks the opened file and LouiseLM rechecks the resolved path
against the rule for that turn. Aliases, multiple hard links and unverifiable
identities stay direct. A line range, a missing question or an unlisted file
also stays direct. Questions
are limited to 4096 bytes. Select a minimum read size of 1–131072 bytes and
1–64 jobs per parent turn. Allow room for the question and encoded envelope
in the input cap (1–131072 bytes). Answer and thought share 1–65536 bytes.
The output token cap is 1–8192. Each job gets one attempt and defaults to
30 seconds. Set `limits.timeout_ms` from 1 to 30000 to shorten that deadline.
The only supported `limits.version` is 1.

Use **Reader** in `:LouiselmSessionOptions`, or call `session:set_reader(true)`
or `session:set_reader(false)` and check the returned boolean and optional
error. The choice belongs to the Session. In Chat you can turn Reader off
during a turn. Enabling it and changing other options require an idle Chat.
The main Model, effort, Auto or pinned selection and permission mode stay
unchanged. A different main pair needs its own matching approval.

**Reader off cancels the active job immediately**, including during startup.
It cannot retract data already sent or reverse Provider charges. The attempt
still counts. An active parent receives one ordinary direct-read fallback
with the usual permission, source and output checks. Look for `fallback`
with reason `disabled` in `session:inspect().reader_outcome`. Cancelling or
disposing the parent stops the pending read without a fallback. Late worker
replies cannot change the result. Re-enabling applies only to a later
submission that independently qualifies.

The Chat header and `session:inspect().reader` show the configured route,
caps, status and standing scope counts (`scope.files`, `scope.directories`,
`scope.exclusions`). “v1 verified” confirms the main ACP v1 adapter handshake only.
Direct read reasons include `excluded`, `instruction`, `outside_scope`,
`unverified_path`, `ordinary_read` (including targeted reads), `client_read`
and `read_size`.
Every helper must separately acknowledge the tool-less contract. A completed
answer shows the approved route for that job. Unsupported Sessions stay
direct. Watch `reader_changed` for running, completed, cancelled or fallback
outcomes. For example, `unqualified` means no matching approval and
`source_changed` means the adapter discarded a stale answer. The event omits
source names, contents and questions.
