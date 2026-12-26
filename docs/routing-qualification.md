# Routing comparison decisions

Inspect a payload-free JSON report before deciding. Choose a regular file
of at most 1 MiB.

- `:LouiselmApproveComparison {report-file}` records approval.
- `:LouiselmRejectComparison {report-file}` removes eligibility for that scope.

These commands pass only the action and report. Neither starts a trial,
submits a prompt, enables Auto or grants disclosure permission.
**Approval alone can leave Auto on the baseline.** To authorize an economical
choice, include separate economics with the headless decision below.

## Report format

Use version 1. This example uses synthetic data.

```json
{
  "version": 1,
  "id": "selected-comparison-1",
  "policy_revision": "policy-1",
  "workload": { "kind": "main", "id": "implementation" },
  "baseline": {
    "agent": "alpha", "provider": "OpenAI", "model": "large",
    "model_option_id": "model",
    "options": { "model": "large", "effort": "high" }
  },
  "candidate": {
    "agent": "alpha", "provider": "OpenAI", "model": "small",
    "model_option_id": "model",
    "options": { "model": "small", "effort": "low" }
  },
  "fixtures": [{
    "id": "selected-task-1",
    "source": "operator-selected snapshot",
    "digest": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "checks": [{ "id": "expected-result", "baseline": "pass", "candidate": "pass" }],
    "human_review_required": true,
    "human": { "baseline": "pass", "candidate": "pass", "reviewer": "operator" }
  }]
}
```

Use `main` or `reader` and an exact workload ID. Each distinct route needs
the configured Agent, resolved Provider, advertised Model, Model option ID
and complete supported option tuple. Unknown fields fail validation.

Select at least one fixture. Give each a unique ID, source description,
SHA-256 digest and at least one check. Results are `pass`, `fail` or `pending`.
Set `human_review_required` on every fixture. Include a human result only
when required. Approval requires complete results on both sides, including
any required human review. Every candidate result must pass. Completion
and Good feedback cannot replace checks.

## Save economics with a decision

Open `require("louiselm.routing.qualification").new(path)`. Use a nonempty
path, preferably absolute. A report-only headless decision is
`store:decide({ action = "approve", report = selected_report }, callback)`.
To add economics, pass them alongside the report.

```lua
store:decide({
  action = "approve",
  report = selected_report,
  economics = {
    { route = "baseline", kind = "estimated", metric = "api_cost",
      value = 1, unit = "USD", provenance = "operator estimate per fixture" },
    { route = "candidate", kind = "estimated", metric = "api_cost",
      value = 0.25, unit = "USD", provenance = "operator estimate per fixture" },
  },
}, callback)
```

Each `economics` entry needs a finite nonnegative value, unit, provenance,
kind (`estimated` or `measured`) and metric (`api_cost`, `quota` or `latency`).
Use three uppercase currency letters for costs. Figures without a route
(`baseline` or `candidate`) are descriptive only.

- Supply at least one API cost comparison. Pair each currency and quota
  unit exactly once per route with matching kinds. Missing, duplicate or
  incompatible figures keep the baseline.
- Reduce cost or quota use without worsening either. Only a quota gain can
  justify extra cost. Explicitly approve
  `api_for_quota = { max_extra_cost = { value = 1, currency = "USD" }, provenance = "operator allowance" }`
  with a sufficient amount in the matching currency. This bounds only the
  planned difference for this workload. It cannot cap cumulative billing.
- Estimates can qualify but stay separate from actual usage. Tokens, output
  size, context occupancy, unsupported Account limits and latency alone
  cannot establish savings. No credential store or Provider API is consulted.

## Auto selection

Configure exact workload rules beneath an Agent's baseline:

```lua
auto = {
  model = "large",
  effort = "high",
  rules = {
    implementation = {
      model = "small",
      effort = "low",
      policy_revision = "policy-1",
      require_traits = { "coding" }, -- optional configured Agent constraints
    },
  },
}
```

Auto resolves an explicit `workload` first, then a matching selected Skill,
then a declared canonical phase. For example, use
`session:prompt(content, callback, { workload = "implementation" })`.
Chat forwards exactly one staged Skill unless a direct slash command bypasses
it. Prompt keywords, earlier phases, inferred phases, multiple selected Skills
and a helper's `parent_turn_id` alone cannot select a rule.

Require an exact approved `main` comparison for the same Agent. Check current
Model and effort choices, all other options, Providers and Agent constraints.
Omit effort only without a thought-level option. Capabilities alone say
nothing about quality. Reader approvals and legacy recommendations cannot
qualify main turns.

Manual pairs bypass rules. Without `auto`, submission stays ordinary.
Missing rules, qualification, economics or a workload keep the baseline.
Admission confirms the requested pair, records the decision and commits
the start row before dispatch. Stale approval or configuration stops
dispatch without retry. Records include both pairs, rule, workload, approval
revisions, economic basis and fallback reason, without prompt or Skill content.

After an economical failure the next authorized Auto submission confirms
the baseline with `fallback_reason = "economical_failure"`. The decision
identifies the failed turn and reason. A manual pin wins. Recovery survives
supported resume and stays pending until completion. Review paused follow-ups
before Continue. If the baseline or Session is unavailable, keep the input
for operator action. Nothing retries, undoes work, restarts an Agent, creates
a Handoff or changes approval automatically. See
[turn recovery](turn-recording.md#recovery-after-an-economical-attempt).

## Optional classification

Setting `agents.<name>.auto.classifier` gives standing permission to send
conversation text to one configured Agent and Provider. Omit it for rules-only
routing. Reader controls and comparison approval grant no such permission.
This synthetic example belongs beside `auto.rules`. Choose actual limits and
review the Provider and workload names before enabling it.

```lua
classifier = {
  disclosure = "prompt_and_recent_messages",
  recent_turns = 1,
  route = {
    agent = "helper",
    provider = "Other",
    model = "small",
    model_option_id = "model",
    options = { model = "small", effort = "low" },
  },
  limits = { input_bytes = 2048, output_bytes = 64, max_tokens = 20 },
}
```

Pins, recovery, explicit workloads, matching rules and helper parent IDs
skip classification. An unresolved Skill or phase may use a classifier
only with a distinct eligible main pair. The helper sees sorted workload
names and returns one index or zero to decline. Uncertain, invalid and stale
answers keep the baseline. Authority changes during configuration stop
admission and preserve unsent input.

One fresh Session must acknowledge the maintained adapter's tool-less
`selectedContent` version 1 contract and confirm the exact Provider and all
options, including effort when advertised. The two seconds cover approval
lookup, startup, configuration, durable preparation and response. At expiry
LouiseLM requests ACP cancellation for a dispatched, unfinished turn, disposes
the helper and proceeds on baseline without waiting for a reply. A failed
cancellation write or disposal reports `cleanup_failed`. This bounds local
waiting subject to editor scheduling. It cannot retract data or cancel charges.

The request includes the visible prompt, explicit phase and selected Skill name
when supplied, and up to `recent_turns` (1–4) complete local user/assistant
exchanges in memory. It excludes replay, attached context, injected Skill
bodies, thoughts and tool events. Message text itself can contain private data.
A multipart prompt needs visible text matching its final text block. Oldest
exchanges drop first to fit the complete encoded byte limit. A prompt shorter
than 32 trimmed bytes needs at least one remaining exchange. Otherwise it stays
on baseline, as does a prompt too large to fit. Queued work uses the context
and current approvals at release.

In `:LouiselmSessionOptions`, review the classifier separately from Reader.
Read-only rows show Provider, Model, limits and latest decision. The winbar
shows progress when space permits. Confirmed ACP options can differ from
the requested pair while pending or after refusal. Timeouts and unsupported
routes keep the baseline. Cancellation ends admission without main dispatch.

### Audit a classification

- `session:inspect().routing_decision` mirrors `admission_decided` until the
  next attempt. Qualified `selection` without `classifier` means rules.
  Inspect `selection.classifier.outcome` (`selected`, `uncertain`,
  `missing_context`, `no_candidate`, `deadline`, `stale` and other outcomes),
  `elapsed_ms` and `deadline_ms`.
- Refresh `session:inspect().classifier` on `classifier_changed`. Counts here
  are maxima. Only `selection.classifier.disclosure` records dispatch, with
  Provider, Model, actual encoded bytes and complete exchanges. No raw inputs
  or answers enter the receipt. Dispatch proves neither receipt nor billing.
- Join the optional `turn_id` to the helper's `parent_turn_id`, route and
  usage observations. Preparation alone may allocate an ID. Count each
  helper once, even after failure or absent main dispatch.
  `classifier.usage` uses the explorer's exact-turn query. Tokens require
  measurements. Cost requires a complete cumulative delta in one currency.
  Pending or unavailable readings and final charges after cancellation can
  remain unknown. Include this overhead in savings comparisons.

## Lookup and revision checks

The default store is
`$XDG_STATE_HOME/louiselm/routing-evidence.json.qualifications.json`, with
the shared state fallback. Headless owners can set `qualification_path` in
the third argument to `Session.new`.

Each saved decision adds one revision. Writers lock the store before reading
and validating it. Lookup alone takes no lock. A `comparison approval conflict`
leaves the decision unsaved. Review before retrying. There is no automatic
retry. If a stale `.lock` directory remains, stop all writers, check the last
revision and remove only the empty sibling lock directory.

Read `store:revision(callback)` during preparation. Pass that global revision
to `store:lookup({workload, baseline, candidate, policy_revision}, expected_revision, callback)`.
The latest exact match wins. Approval returns the report, ID, policy revision
and approval revision, which may predate the global revision. Rejection or
absence gives no eligibility. Invalid history fails closed. Admission records
both revisions and rechecks the global one just before dispatch. Any intervening
decision invalidates the lookup.
