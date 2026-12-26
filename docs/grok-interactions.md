# Grok interactive ACP requests

Answer in the requesting Session. To handle requests headlessly, respond
during `interaction_requested` or claim the request before returning.
Without an answer or owner, LouiseLM returns `cancelled` for either kind.
Simply observing events leaves this fallback intact. LouiseLM needs
explicit plan approval. Grok's [headless client](https://github.com/xai-org/grok-build/blob/72a61251fcffb464bcc687aeb5a998e5a98ec0c9/crates/codegen/xai-grok-pager/src/headless/ext_protocol.rs)
approves plans automatically.

## Requests and replies

LouiseLM accepts `x.ai/ask_user_question` and `x.ai/exit_plan_mode` with or
without the ACP `_` prefix. Both forms use flat JSON-RPC `params` and return
the same direct result object. Do not nest `{method, params}` or send these
as `_meta.x.ai/sessionConfig.options`.

- Match `sessionId` to the ACP Session. Supply a nonempty `toolCallId`.
- For questions, use `mode` of `default` or `plan` and a nonempty `questions`
  array. Each unique, nonempty `question` needs an `options` array.
  `multiSelect` is an optional boolean. Each option needs a nonempty `label`
  unique to the question and a string `description`. `preview` is optional.
- For plan review, `planContent` is optional. It and `preview` take strings.
  Optional values can be null.

Invalid requests get `-32602`, unsupported methods `-32601`. Unknown optional
fields are ignored. Valid events expose snake_case data. Pass these result
shapes to `event.respond`.

| Interaction | Wire result |
| --- | --- |
| Accepted questions | `{outcome="accepted", answers={ [question]={label, ...} }, annotations?={ [question]={preview?, notes?} }}` |
| Plan interview discussion | `{outcome="chat_about_this", partial_answers={ [question]=label }}` |
| Skip plan interview | `{outcome="skip_interview", partial_answers={ [question]=label }}` |
| Cancel questions or plan review | `{outcome="cancelled"}` |
| Approve plan | `{outcome="approved"}` |
| Request plan changes | `{outcome="cancelled", feedback?=text}` |
| Abandon plan | `{outcome="abandoned"}` |

Key answers by question text. Omit unanswered questions. Encode empty maps
as JSON objects and omit empty annotations.

- Accepted answers use nonempty arrays of distinct offered labels. Preserve
  commas within labels. Return only one label unless `multiSelect` is true.
  For freeform text alone, send `{"Other"}` with nonempty annotation notes.
  Annotate answered questions only. Copy the selected preview verbatim for
  single-select questions. Multi-select questions never return previews.
- Only plan mode allows partial answers. Join labels with `", "` into one
  string per question. Freeform text alone becomes `"Other"` without notes.

## Ownership and cancellation

For asynchronous work, retain `event.respond` only if `event.claim()`
succeeds during delivery. An invalid reply leaves the request pending.
A valid reply settles ownership before the write, even if the write fails.
Retire callbacks and UI for `event.data.request_ids` on either event.

- `interaction_retired` follows a settled answer, including one from another
  view. A late reply cannot send twice.
- `interaction_cancelled` covers pending requests on prompt completion or
  failure, cancellation, disposal or process exit. Settlement happens once
  even if the transport has closed and no reply can reach the Agent.

Decisions show the Agent, local Session ID and name on pickers, inputs,
details and file-edit reviews. Background requests wait without blocking
other Sessions, including delegated ones. Switching away hides the decision
without answering it. Returning restores choices, search, preview position
and unfinished notes or feedback. Hidden or retired callbacks cannot answer.

If Snacks provides `vim.ui.select`, decision selectors keep its layout,
filters and keys. Global resume cannot reopen hidden or retired decisions.
Otherwise LouiseLM uses native windows. Inputs and read-only previews
always stay native. Picker auto-confirmation is off for decisions. Agent
permission policy and automatic approvals are unchanged.

## Offline UI replay

Use trusted JSON-RPC 2.0 requests with object `params`. The mock **requires**
`_x.ai/ask_user_question` or `_x.ai/exit_plan_mode`. Set `interaction_file` or
`LOUISELM_MOCK_INTERACTION_FILE`. An invalid file or envelope fails before
initialization with `-32602`. Unset, the mock keeps its ordinary behavior.

Each prompt replays the frame with fresh request, Session and tool-call IDs.
The mock echoes the client reply as JSON and ends the turn. Cancel retires
the request. Late replies cannot complete a later turn.

Start a **separate** Neovim from the checkout, with private state and no ShaDa.

```sh
qa_state=$(mktemp -d /tmp/louiselm-interactions.XXXXXX) || exit 1
XDG_STATE_HOME="$qa_state" nvim --noplugin -i NONE \
  -u scripts/interaction_qa.lua --listen "$qa_state/nvim.sock"
```

Other commands, such as the Session picker, use the configured UI provider.
To check those commands with the usual provider in a separate instance, omit
`--noplugin -u scripts/interaction_qa.lua` and instead add
`-c 'luafile scripts/interaction_qa.lua'`. The init refuses live Sessions. Never
source it into an active editor. It configures only `replay-plan`,
`replay-questions`, and `replay-echo`, and starts none of them.

Use `scripts/session-control` with `NVIM` set to that new socket to launch each
explicit case. Keep one fresh operation ID per attempt and record its returned
Session/turn IDs. The human operates the picker. Do not drive it with simulated
input. `replay-plan` opens the captured approval plan, `replay-questions` opens
the captured questionnaire, and `replay-echo` checks surviving-Session replies.
No model, credentials, or Provider call is involved. Retain the private state
and operation results as the round's evidence until cleanup is decided.

Replay tests local behavior. Current Grok behavior and cancellation timing
need separate live checks. Late and repeated replies are synthetic.

## Fixture sources

`tests/fixtures/grok_ask_user_question.json` and
`tests/fixtures/grok_exit_plan_mode.json` are captured frames.
`tests/fixtures/grok_interactions.lua` uses xai-org/grok-build at
`72a61251fcffb464bcc687aeb5a998e5a98ec0c9`.

- [Question wire types](https://github.com/xai-org/grok-build/blob/72a61251fcffb464bcc687aeb5a998e5a98ec0c9/crates/codegen/xai-grok-tools/src/implementations/grok_build/ask_user_question/types.rs)
- [Question and option definitions](https://github.com/xai-org/grok-build/blob/72a61251fcffb464bcc687aeb5a998e5a98ec0c9/crates/codegen/xai-grok-tools/src/implementations/grok_build/ask_user_question/mod.rs)
- [Plan wire types](https://github.com/xai-org/grok-build/blob/72a61251fcffb464bcc687aeb5a998e5a98ec0c9/crates/codegen/xai-grok-tools/src/implementations/grok_build/exit_plan_mode/types.rs)
