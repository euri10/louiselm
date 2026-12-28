# LouiseLM

**LouiseLM lets you run and supervise many Agents at once, from any Provider, without leaving Neovim.**

LouiseLM runs the Agent commands you configure and gives each one a streaming
chat Session. Keep several Sessions open, attach editor context, review file
edits and permissions, invoke Agent Skills, hand work to another Agent, and
inspect raw tool activity or export the full transcript. Documented or tested
paths include Codex, Claude, DeepSeek, OpenCode, and GitHub Copilot.

**[Try LouiseLM in your browser](https://louiselm.com/demo/)** — no installation,
Agent, Provider, credentials, or project files required. The guided Agent
behavior is clearly labelled and scripted; the Neovim and LouiseLM UI are real.

> [!IMPORTANT]
> LouiseLM is alpha software for Neovim 0.12 and newer. Commands and APIs may
> change. LouiseLM does not install Agents or manage their credentials.

[Open the Tutor](docs/tutorial.md) · [Agents and adapters](#agents-and-adapters) ·
[Vim help](doc/louiselm.txt) · [Headless API](doc/api.md)

![LouiseLM's real Neovim chat in the scripted browser demo, showing attached file context and a rejected tool edit](assets/louiselm-chat-demo.webp)

_The left pane is the scripted browser guide; the right pane is LouiseLM's
real Neovim UI. No Agent or Provider is connected._

## Start here

LouiseLM is tested on Linux. Native Windows is unsupported. Use WSL2 to
run Neovim and your Agent on Windows. WSL2 is untested.
On macOS the Lua tests pass, but chat with a real Agent is untested.
Phone actions need Linux.

Already configured? Open the in-editor Tutor:

```vim
:LouiselmTutor
```

The Tutor works even before an Agent is ready. It walks through the health
check, a first prompt, permissions, context, cancellation, and Session controls.

For a first chat you need one installed and authenticated ACP Agent. Codex is
the shortest documented path; install `codex-acp` using its
[official instructions](https://github.com/agentclientprotocol/codex-acp#installation).

Install `sqlite3` 3.38 or newer with JSON support on `PATH`. The
[onboarding guide](docs/onboarding.md) shows how to check both the version
and JSON support. Every Session records private
turn metadata before sending a prompt. Recording failures hold new prompts;
active work can finish. See [durable turn recording](docs/turn-recording.md)
for storage, recovery, and the asynchronous headless API contract.
Shared state defaults to `~/.local/state/louiselm/` (`$XDG_STATE_HOME/louiselm/`
when set), independently of the Neovim profile.

The source is public, and the first alpha release is available as
`plugin-v0.1.0`. Exact plugin pins are described in the
[release guide](https://github.com/euri10/louiselm/blob/main/docs/releases.md).
Core chat works without Capture or Android. If you have a checkout, replace
the path below and save this as `quickstart.lua`:

```lua
vim.opt.runtimepath:prepend("/absolute/path/to/louiselm")

assert(require("louiselm").setup({
  agents = {
    codex = { command = "codex-acp", provider = "OpenAI" },
  },
}))
```

Start an isolated Neovim, then check the setup and chat:

```sh
nvim --clean -u quickstart.lua
```

```vim
:checkhealth louiselm
:LouiselmTutor
:LouiselmChat
```

The quickstart does not modify your normal Neovim configuration. Move the same
setup block into your regular configuration when ready, or see the
[Agent table](#agents-and-adapters) for other paths.

Attention, Beads, capture and skill invocation start disabled.
See `:help louiselm-optional-capabilities` and
`:checkhealth louiselm` for setup instructions.

**Phone Session actions are off by default.** Neovim connects to the local
service for approved reads. An unlocked phone with **Read content** approval
can read Sessions in scope. Voice notes, Captures and Attention work independently.

To allow actions in this editor, add this line next to `agents` in `setup`
and approve **Operate Sessions** in `:LouiselmPhone`. The phone also requires
authentication. Add this line even if your phone could already send messages.

```lua
phone_control = { enabled = true },
```

With actions enabled, `:checkhealth louiselm` runs the **Phone Send helper**
help command. A warning does not block local chat. Neither the connection
nor the check grants phone access.

Run `:LouiselmPhone` to pair a phone and manage its Session access. This
uses the configured local capture command. See the [phone setup steps](https://github.com/euri10/louiselm/blob/main/android/README.md#phone-control-workspace)
for the receiver requirements, comparison and recovery.

Run `:LouiselmPhoneProject` in a project directory to offer that exact
directory in **New Session**. Review the project and approved folder, then
press Enter to confirm or Esc to cancel. Run the command again to withdraw it.

Every Agent must declare its access/quota `provider`, independently of the Model
manufacturer: a Model reached through GitHub Copilot has Provider `GitHub Copilot`.
For an Agent whose advertised option values identify services by namespace,
configure a literal prefix map (the option ID need not be `model`):

```lua
provider = {
  option = "model",
  prefixes = {
    ["opencode-go/"] = "OpenCode Go",
    ["opencode/"] = "OpenCode Zen",
    ["deepseek/"] = "DeepSeek",
  },
}
```

These mappings are explicit configuration, not built-in Agent-specific rules.
New Models under a configured prefix need no config edit. Prefixes are nonempty,
literal and case-sensitive: no patterns or longest-match precedence. Missing or
non-string option values, no match, and multiple matches refuse attribution;
even overlapping prefixes naming the same service are ambiguous.

When attribution depends on multiple options or exact values, use routes instead:

```lua
provider = {
  { provider = "OpenAI", options = { model = "openai/example-model" } },
  { provider = "GitHub Copilot", options = { model = "github-copilot/example-model" } },
}
```

Use the option IDs and values your Agent actually advertises, and map the service
supplying your access. All entries in a route's `options` must match, including
boolean values. Exactly one route or prefix must match before either Chat or the
headless Session API sends a prompt. Missing configuration fails setup; missing or
ambiguous active routes leave the Session ready and report how to fix attribution.
`Session:inspect().turn_identity` preserves Agent, Provider, advertised Model,
and the complete supported option tuple at prompt start; later option changes
do not rewrite it. Durable turn recording preserves this attribution with usage history.

### Optional coding comparison prices

Inside an Agent entry in `setup()`, set `comparison_prices` by exact advertised
Model ID to estimate missing costs in `scripts/session-control comparison`.
These **invented prices** are per million tokens.

```lua
comparison_prices = {
  small = { currency = "USD", unit = 1000000, uncached_input = 2,
    cached_input = 0.5, output = 6, source = "invented" },
},
```

Supply prices for both Models and any helpers. Reported costs take precedence.
The report uses the current editor’s prices each time you read it. Estimates
do not measure your bill or quota. Enrollment stays off until you configure
`delegation_defaults.implementation.trial_model`. See `docs/session-delegation.md`
for the comparison rules.

### MCP servers

Define a shared server catalog and select the defaults to send to ordinary
Sessions. Registering a server does not enable it. An Agent's `mcp_servers`
list replaces the defaults; omit it to inherit them, or use `{}` to disable
LouiseLM-supplied MCP servers for that Agent.

```lua
require("louiselm").setup({
  mcp = {
    servers = {
      docs = { type = "http", url = "https://docs.example.com/mcp" },
      audit = { type = "stdio", command = "/absolute/path/to/audit-mcp", args = {} },
    },
    default_servers = { "docs" },
  },
  agents = {
    codex = { command = "codex-acp", provider = "OpenAI" },
    qa = { command = "codex-acp", provider = "OpenAI", mcp_servers = { "audit" } },
  },
})
```

Stdio `command` values must be absolute paths. Optional stdio `env` and HTTP
`headers` use string maps, such as `env = { TOKEN = "..." }`.

LouiseLM passes the selected definitions to the Agent when creating or loading
a Session. The Agent starts stdio servers or connects to Streamable HTTP
servers and owns their tools and connection lifecycle. HTTP requires the
Agent to advertise ACP support; unsupported transport selections fail with
the server name. MCP tool calls use the Agent's existing approval behavior
and LouiseLM's permission policy, including configured automatic approval.

Use `:LouiselmMcp` to inspect the current Session's server names, transports,
and configuration status, even while starting, responding, or reporting an
error. The view is a snapshot; reopen it for the latest state. `sent` means
the definitions were sent to the Agent, not that its servers connected or
its tools became available. The view omits commands, arguments, URLs,
environment values, and headers. Server settings stay fixed for an existing
Session; loading a Session uses the current configuration.

LouiseLM supplies no MCP servers for selected-content readers or transcript
export. Agents can still discover servers through their native settings.
Startup errors for MCP Sessions report safe context and protocol codes; raw
peer error text and process stderr are withheld because they can echo credentials.

The headless API accepts the same catalog as its third constructor argument:
`Session.new(agents, nil, { mcp = mcp_config })`. Pass `disable_mcp = true` in
Session creation/loading options when an operation needs no supplied servers.

## Features

- **Chat in Neovim.** Stream replies, reasoning when supplied, tool activity,
  context usage, and cost when the Agent reports them. Agents advertising
  ACP quota can also show [Account limits](#agents-and-adapters).
  Agents supporting experimental ACP compaction updates also provide timeline
  status and optional retained summaries; inspect a compaction row with
  `:LouiselmInspectTool`. Support depends on protocol events, not Agent names.
- **Use several Agents and Sessions.** Create, switch, rename, and close
  independent Sessions. Resume history when the Agent supports ACP Session
  discovery and loading. With at least two Agents configured, a reviewed
  Handoff opens a separate Session while preserving the source Session.
  It reuses the latest usable completed compaction summary with recent
  conversation when available, or falls back to the filtered full transcript.
  Review the context and fill in exactly one `- takeover task:` line in the
  opening `## Handoff` list. Task lines in the transcript or source metadata
  do not count. Preparing the Handoff requires no new source turn.
  Press `<C-s>` to submit. The review stays locked until admission settles
  and closes on dispatch. If the prompt was never sent, the edited review
  unlocks for an explicit retry. If delivery is uncertain, check the target
  Session first. LouiseLM keeps the text but blocks resubmission from that review.
- **Send editor context.** Queue the current buffer, a file, a Visual selection,
  or diagnostics for the next prompt. In Visual mode, `<leader>ls` queues the
  selected text for Chat. `<leader>le` captures the selection before asking for
  an instruction. Inline replaces characterwise or linewise selections as the
  response streams and refuses blockwise edits. Inline follows the selection
  when you edit above it. If you change the selected text or the partial
  response, Inline warns you and stops writing.
  Inline uses the same permission review as chat; `:LouiselmCancel` from its
  source buffer or permission review cancels that inline turn.
- **Control side effects.** Permission requests require a human decision by
  default. Each option needs a distinct, non-empty ID. Labels and kinds can
  repeat. If IDs are missing, invalid or repeated, LouiseLM cancels the request
  before review or automatic approval and explains why. It saves no rule.
  Automatic answers use only an explicit one-time option. If none matches,
  an automatic denial cancels the request and an automatic approval asks you
  to choose. The Agent's own auto-approval settings still apply.

  Review a patch, a whole file or an exact text replacement in a diff.
  Replacement previews preserve the rest of the file. If an edit needs text
  that is missing or different, or LouiseLM cannot read the file, the
  permission view explains why it cannot show a preview. You cannot approve
  that request. Press `d`, `q` or `Esc` to reject it once. If the Agent offers
  no clear one-time rejection, those keys cancel the request. Ask the Agent to
  read the file again before proposing a new edit.
  Remembered decisions stay scoped to the Agent command and workspace, and
  `:LouiselmCancel` stops only the current turn.
- **Inspect the work.** Inspect raw tool payloads and Beads issues, browse
  commit/issue/Session Provenance, export the full transcript to Markdown, copy
  the Agent-scoped Session ID, and inspect supported account limits. Known
  Agent transcript layouts are supported; raw ACP logs remain adapter-owned.
  The Beads inspector shows the assignee (or unassigned), dependencies,
  dependents, and comments with their author and timestamp. It wraps text and
  grows to fit, up to the available editor height; longer issues scroll inside
  the float.
- **Keep diagnostic evidence.** Private Forensics records preserve a bounded
  snapshot of Session configuration, capabilities, and Git state for later
  inspection. `:LouiselmForensics` covers the current Session; naming an Agent
  and ACP Session ID diagnoses any live Session, including one whose own chat
  is the thing that broke. `:LouiselmForensicsView` reads a record back as
  plain text, showing which evidence is still readable and which is gone.
  [Evidence export](https://github.com/euri10/louiselm/blob/main/docs/evidence-export.md) creates a bounded,
  redacted artifact from selected observations or JSONL ranges for sharing.
  Include one exact JSONL pointer with
  `:LouiselmForensics AGENT ACP_SESSION_ID acp_log:/absolute/session.jsonl`
  (or `agent_transcript:/absolute/session.jsonl`). Collection records this
  caller-declared source using metadata only; it does not verify Session
  ownership or read its contents.
  `:LouiselmToMarkdown` exports the full transcript with a provenance comment.
  It includes context sent with each prompt and proposed plans shown for
  review. Check for private details before sharing. Leave the path blank to
  create a new file in the current directory. For an existing file, press
  Enter or Escape to keep it. Only **Replace** overwrites it. Headless
  transcript export requires an unused path.
  Ordinary Sessions report `not_managed`. Missing or unverifiable provenance
  is reported as `unknown`.
- **Read JSONL in place.** `:LouiselmJsonl` toggles compact summaries in the
  current text buffer, regardless of its JSON schema. The cursor record and
  Visual selections stay raw for editing and copying; file contents never
  change. Nested values stay compact, up to eight fields/items are shown,
  and malformed records or records over 16 KiB remain raw. No folds, extra
  panels, parser dependency, or automatic activation.
- **Use Agent Skills.** Discover and pick local skills, delegate to an Agent's
  native skill support, inject a bounded catalog, or turn skill automation off
  per Agent.
- **Track Attention.** Open `:LouiselmAttention` to see ready turns, permission
  requests and Session failures stored by the optional capture service.
  Answering on your phone or desktop clears only that permission request.
  An unread reply stays in Attention until you view it.
- **Capture speech.** Optional desktop commands record durable local audio and
  manage transcription. `:LouiselmCaptureInbox` shows pending captures alongside
  completed transcripts in a read-only buffer. It preserves line breaks and
  blank lines. The source-built Android companion records offline,
  uploads later to a paired private receiver, and shows Attention. With a
  two-key phone-control enrollment, an unlocked phone reads authorized Sessions
  without a LouiseLM prompt. The first acting operation opens a fingerprint-
  or PIN-authenticated Act period inline; cancellation sends nothing. It
  survives screen-off until its five-minute idle or one-hour absolute limit,
  app process restart, or **Lock actions**. Existing one-key grants require
  re-enrollment.
- **Build on the headless API.** The same Agent configuration, Session
  lifecycle, permission policies, and typed events are available without the
  chat buffer.

The local `session:read_history({ before = 0, limit = 50, revision = 0 }, callback)`
reads a bounded page of the Session's conversation. For older pages, pass the
returned `subject`, `revision`, and `next_before` as `before`; a changed or
disposed Session returns `stale_subject` and requires a fresh first page. The
page reports replay, unavailable archive binding, redaction, missing content,
and truncation. The returned function cancels the pending callback. A remote
consumer must independently authorize access to the exact Session before
delivering this content.

The chat winbar shows turn state, a useful Session name, Agent, and current
Model and effort while you scroll. The example below includes Account limits
from an Agent advertising quota. Agents without support show `limits n/a`.

```text
Your turn · Review · codex · limits 98%/7d ↻6d 0h · GPT-6 e=high +2 · ctx 53% · compact ×3
```

`/7d` is the full quota window; `↻6d 0h` is the time until reset, shown as
whole days and remaining hours. The limits detail view also shows the absolute
reset time.

`+N` counts hidden options, including model or effort when they no longer fit.
The options block folds to `opts` in narrow windows; Agents without supported
options have no block. Click the whole block or use `:LouiselmSessionOptions`
(`<leader>lso`) to inspect every value. During a response the overview is
read-only; changes require an idle Session. Summaries reflect current settings,
with no comparison to defaults or the start of the Session.

Context percentage (including stale indication) and cost follow those fields.
When completed ACP compactions have been reported, `compact ×N` appears beside
the context percentage, or on its own if context usage is unavailable. It counts
distinct completed records, including replayed history; progress, failures,
cancellations, and repeated patches do not increase it. The indicator is hidden
until a completion is observed. Reporting varies by Agent, so this is an observed
count, not a guaranteed lifetime total or a measure of Model quality.
Full ACP identity and raw telemetry remain in the transcript header. Redundant
default quota labels are omitted; distinct quota buckets keep their names.
The neutral `limits n/a` marker is clickable: it opens the same inspector as
`:LouiselmLimits`, which explains when an Agent does not advertise support.
Agents not yet observed have no limits marker; their inspector explains that
a Session must first be started to check support.
As windows narrow, cost disappears, then context and the compaction count,
then effort and model fold,
then limits, Agent, and name give way. At extreme widths even `opts` yields to
turn state. Background attention has reserved space before optional detail.

Background Sessions that do not fit collapse into counts with the same status
colors and glyphs: blue `+2…` for two working Sessions, yellow `+1●` for an unseen
completed response, and green `+1●` for a ready Session already seen. Permission
requests and errors keep their labelled entries. Click any count to open the
Session picker, or use `:LouiselmSessionSwitch`. Counts update as Sessions change
state and when windows resize.

A reported turn failure stays red even after you read the answer. The current
label, background entry, picker and chat show the reason. A usage limit with
a known reset shows local time. At reset the label changes to
`Usage limit reset, you can continue`. Nothing is sent automatically.
Dispatching a new prompt or receiving fresh Agent output clears the alert.
Temporary warnings and unread answers are yellow.

The live Session remembers a completed answer even when no chat is attached.
Focusing a buffer that shows it marks that answer read across views. This
leaves permission requests pending. A new dispatch or autonomous wake replaces
the previous unread state. Replayed history, failed turns and cancellations
do not create unread answers.

`session:inspect().unread_turn_id` identifies the unseen answer. Its
`unread_answer_index` points into `session.transcript:snapshot()`. A client
that displayed that answer can call `session:mark_answer_seen(turn_id)`.
It returns false for a stale or duplicate ID. A successful read emits
`answer_seen` with `data.turn_id` and advances the history revision.

The Session picker aligns fields in columns, leaving blank cells for missing
names or metadata. Agent and options precede the full Agent/ACP Session ID.
Effort aligns by its ACP category; model settings such as Fast mode align by
label. Ambiguous matches retain separate columns so no option disappears.
Rows are a snapshot; reopen the picker to refresh their values and column widths.

Each Chat Session has its own ordered queue. Sending while the Agent is busy
freezes the instruction and its selected context; the next draft stays separate.
Use `:LouiselmQueue` to inspect, cancel, replace or reorder waiting instructions
and to continue a paused queue. There can be 20 waiting instructions per Session.
Stop pauses the queue. Once the turn stops or finishes normally, an empty
queue resumes on its own. Instructions added before Stop settles still wait
for Continue. If recording fails before dispatch, fix the reported problem
and choose **Continue queue** in `:LouiselmQueue`. The held instruction goes
first with its original context. **Replace** creates a new text-only instruction.
Saved instructions return paused
only when the same Agent Session can be recovered and its earlier outcome and
owner can be reconciled; uncertain work never runs automatically. If an active
instruction was interrupted by editor exit or a reboot, open `:LouiselmQueue`
and select the interrupted instruction. Choose **Settled, drop it** to keep
the conversation and send a fresh follow-up. **Resend once** repeats the
original instruction, including any work the Agent may already have done.
LouiseLM records your choice and never repeats the resend on restart.
A new authorized phone Send can proceed while
this decision is pending. The computer
stores the full queued instruction and its selected context privately. Under
read authority, a paired phone with Read content access to the Session can
see the queue order, status and submitted text. Long entries appear shortened.
An unsent desktop draft stays in the composer. Headless `session:prompt` remains
immediate and returns a busy error while the Session is occupied.

`:LouiselmStopAndSend` freezes the current draft and context in a separate
replacement place, requests cancellation of the active turn, and sends only
after that turn acknowledges cancellation. The 20 waiting places remain
available to ordinary instructions. `:LouiselmCancel` before replacement
dispatch stops it; older instructions stay paused until `:LouiselmQueue` →
Continue. A normal completion or lost response does not authorize a send.
Inspect an unsent or uncertain replacement in `:LouiselmQueue`; it is never
automatically replayed after restart. Headless callers can use
`session:stop(turn_id)` and `session:stop_and_send(turn_id, prompt, callback)`.

**Edit an earlier prompt.** In an idle chat with an empty queue, run
`:LouiselmEditResend` and choose a prompt. Edit the text in the separate
draft. In Normal mode, press **Ctrl-S** to review the cut, or **q** to
discard the edit. Cancel returns to the edit. Your chat draft and Staged
context stay in place.

**Rewind and resend** removes the chosen prompt and everything after it in
the same Session. Background work may stop, even work started earlier.
File changes stay on disk. Historical Usage and logs remain. LouiseLM sends
only the edited text, without reattaching context. If the replacement fails,
copy the draft with `ggyG` before closing it. Check the conversation before
submitting that text as a regular prompt. If the rewind result is uncertain,
resume the Session first. LouiseLM never retries automatically.

The command appears only for eligible ACP v1 rewind positions or to reopen
an edit draft. A fork cursor alone is insufficient. Codex ACP 2.18.0 and
Claude ACP 0.120.1 reserve standard rewind for ACP v2, so the command stays
hidden on those builds.

Headless clients can review `session:editable_prompts()` and pass an unchanged
choice to `session:edit_resend(choice, text, callback)`. A stale review fails
before dispatch. The `session_rewound` event identifies the first removed
entry and prompt. Completion reports `sent`, `rejected`, `uncertain`, or
`rewound` when the cut succeeded but the replacement did not finish.

Close several attached Sessions with `:LouiselmSessionClose session-3 session-4`.
Tab completes local Session IDs. Explicit IDs use one Close/Keep confirmation
listing the group and flagging active work or queued prompts; Keep is the default.
Without arguments, the command closes the current Session as before.
If the saved queue cannot be fenced, the local view can still close after the
local Session stops; a warning says its saved queue disposal is unconfirmed.
The fallback does not retry or resend the saved instructions.
Snacks users can bind Ctrl-d to the marked group through the optional
`louiselm_session` picker kind; see the recipe in `docs/tutorial.md`.
Snacks remains optional, and Enter still switches Sessions.

`:LouiselmSessionRename` changes the human-readable name (`Review` above).
Custom names, including names supplied by Session-creation skills, are saved
locally and restored when resuming the same Agent conversation after a restart.
Names lost before name persistence was available must be set again.
`session-7` is an internal handle and the initial default name; it stays stable
after renaming. `codex/<uuid>` identifies the Agent conversation and can be
copied with `:LouiselmSessionId`. The statusline's `louiselm://session-7` is a
virtual buffer name, with Neovim filetype `louiselm-session`, rather than a file
on disk. The transcript heading includes these diagnostic identifiers; the
winbar omits names that merely repeat an identifier.

The complete command list is in [`:help louiselm`](doc/louiselm.txt). Common
entry points are grouped by purpose:

- Sessions: `:LouiselmSessionNew`, `:LouiselmSessionSwitch`,
  `:LouiselmHandOff`, `:LouiselmResume`.
- Context and control: `:LouiselmPickFile`, `:LouiselmPickSkill`,
  `:LouiselmPermissions`, `:LouiselmCancel`, `:LouiselmQueue`.
- Inspection: `:LouiselmMcp`, `:LouiselmInspectTool`, `:LouiselmInspectProvenance`,
  `:LouiselmToMarkdown`, `:LouiselmForensics`.
- Optional capture commands include `:LouiselmCapture` and `:LouiselmCaptureInbox`.

(agents-and-adapters)=
## Agents and adapters

LouiseLM starts named stdio ACP commands; the UI is not tied to one Provider or
Model. Configure several commands at once and choose an Agent when creating a
Session. Capabilities and authentication still depend on each Agent.

| Agent | ACP entrypoint | Setup support |
| --- | --- | --- |
| [Codex](https://github.com/agentclientprotocol/codex-acp) | `codex-acp` | Documented recipe and local quickstart profile |
| [Claude Agent ACP](https://github.com/agentclientprotocol/claude-agent-acp) | `claude-agent-acp` | Documented API-key recipe |
| [DeepSeek through `acp-llm-adapter`](https://github.com/euri10/acp-llm-adapter) | `acp-llm-adapter serve --backend deepseek` | Documented recipe |
| [Google Antigravity](https://github.com/agentclientprotocol/registry/tree/main/antigravity-acp) | `agy_acp_server.par --uid=` (Linux) | Official ACP server; documented setup recipe |
| [OpenCode](https://opencode.ai/docs/acp) | `opencode acp` | Captured ACP behavior; use upstream setup |
| [GitHub Copilot CLI](https://docs.github.com/en/copilot/reference/copilot-cli-reference/acp-server) | `copilot --acp --stdio` | Tested transcript layout; use upstream setup |

The table links to each upstream installation source. LouiseLM gives stdio ACP
commands the same `command`, `args`, and `env` configuration shape; that does
not imply identical capabilities across Agents.

LouiseLM prefers the [ACP quota draft](docs/account-limits.md) advertised by
upstream Codex ACP builds containing #865 and Claude Agent ACP v0.117.1.
Use `:LouiselmLimits <agent>` to inspect rate windows, credit balances, spend
caps and reset times. An Agent may report an exhausted limit without giving
an amount, or have no data until after the first turn. LouiseLM shows only
the measurements it receives. For Agents without quota, LouiseLM still reads
the advertised `accountLimits` v1 extension. Ordinary chat works with neither.

## Optional components

- The [capture service](https://github.com/euri10/louiselm/blob/main/capture-service/README.md#explicit-capability-selection)
  stores recordings, transcription state and Attention items.
  You enable the receiver, phone control, transcription and push separately.
- The [Android app](https://github.com/euri10/louiselm/blob/main/android/README.md#build)
  records offline. Pair it to upload recordings and opt in to generic
  notifications. To read Sessions or send messages, also enable phone control
  on the receiver and [enroll the phone](https://github.com/euri10/louiselm/blob/main/android/README.md#phone-control-workspace).
  Sending also requires `phone_control = { enabled = true },` in Neovim's
  `setup` and **Operate Sessions** for the approved projects and Agents.

## Scope

The features above exist today. LouiseLM does not claim to turn every idea into
a finished result, autonomously triage a backlog, or execute an entire task
graph without operator decisions.

## Documentation and development

- [Tutor](docs/tutorial.md): the short first-use tour available through
  `:LouiselmTutor`.
- [Vim help](doc/louiselm.txt): generated commands and configuration reference.
- [API appendix](doc/api.md): headless Session API and public Lua types.
- [ACP log backups](https://github.com/euri10/louiselm/blob/main/docs/acp-log-backups.md): opt-in encrypted snapshots, cloud
  copy, staged restore and reviewed retention. The maintainer accepted scheduled
  local/cloud recovery on 2026-09-10; new installations remain opt-in, and retention
  remains manually reviewed.
- [Contributing](CONTRIBUTING.md) and `AGENTS.md`: project policy and quality
  gates.

Build the checked documentation site with `npm ci && npm run site:build`.
Online local builds use `LOUISELM_DEMO_PACKAGE_TOKEN` with GitLab package-read
access; CI uses its same-project job token. With dependencies, the pinned MyST
theme and exact demo assets already staged, use
`npm run site:build -- --offline-assets /private/demo-assets` without a token.
The [demo promotion guide](https://github.com/euri10/louiselm/blob/main/demo/promotion.md) describes the required offline inputs.

## License and project policies

LouiseLM is available under the [MIT License](LICENSE). Use of its name and marks
is covered by the [trademark policy](TRADEMARK_POLICY.md). The project's
political position is documented separately in the
[political statement](POLITICAL_STATEMENT.md).
