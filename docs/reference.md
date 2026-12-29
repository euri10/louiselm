---
title: Reference guide
description: How LouiseLM features behave. The chat bar, queue, permissions, Handoff, MCP servers, Provider names and account limits.
---

# Reference guide

Read this when you want the exact behavior of a feature. For a first chat,
use the [install guide](onboarding.md). Practise with the [calculator Tutor](tutorial.md).
For every command and setting, run `:help louiselm`.

## Features in detail

- **Chat in Neovim.** Stream replies, reasoning when supplied, tool activity,
  context usage, and cost when the Agent reports them. Agents advertising
  ACP quota can also show [Account limits](#account-limits).
  In Insert mode, Enter shows a hint above the cursor if the prompt is empty.
  During Resume, an early Enter keeps your draft and shows a retry hint above
  it until loading ends. When you see **Your turn**, press Enter again to send.
  To inspect a tool call, put the cursor on its row in the current Chat
  and run `:LouiselmInspectTool`.
  Agents supporting experimental ACP compaction updates also provide timeline
  status and optional retained summaries; inspect a compaction row with
  `:LouiselmInspectTool`. Support depends on protocol events, not Agent names.
  If another buffer already uses the Chat name, the new view gets a free
  `/view-N` suffix. Existing buffers keep their names and contents. If Chat
  cannot open, LouiseLM stops only the Session it just created.
- **Use several Agents and Sessions.** Create, switch, rename, and close
  independent Sessions. Resume history when the Agent supports ACP Session
  discovery and loading. With at least two Agents configured, a reviewed
  Handoff opens a separate Session while preserving the source Session.
  It reuses the latest usable completed compaction summary with recent
  conversation when available, or falls back to the filtered full transcript.
  Review the context and fill in exactly one `- takeover task:` line in the
  opening `## Handoff` list. Task lines in the transcript or source metadata
  do not count. Preparing the Handoff requires no new source turn.
  Erase an attachment label from the target prompt to leave it out of the
  Handoff. If two labels match and you erase one, choose which attachment
  to remove, then submit the review again.
  Press `<C-s>` in Insert or Normal mode to submit. If the task is invalid,
  you stay in the review in Normal mode with a warning and all your edits.
  To cancel, press `q` or `Esc` in Normal mode. The review stays locked until
  admission settles and closes on dispatch. If the prompt was never sent, the edited review
  unlocks for an explicit retry. If delivery is uncertain, check the target
  Session first. LouiseLM keeps the text but blocks resubmission from that review.
- **Complete Agent commands.** Type `/` at the start of the Chat prompt to see
  commands for this Session in Neovim's completion menu. Keep typing or
  choose a match with `Ctrl-n` and accept it with `Ctrl-y`. Manual commands
  still work. A slash command leaves staged context for the next ordinary prompt.
- **Send editor context.** Queue the current buffer path, a file path, a Visual selection,
  or diagnostics for the next prompt. In Visual mode, `<leader>ls` queues the
  selected text for Chat. Each selection or group of diagnostics stays in
  one Markdown code block, even if it contains its own code fences.
  LouiseLM sends up to 50 errors and warnings. Each message ends on a
  complete UTF-8 character within 500 bytes.
  See [context in Chat](#context-in-chat) for shortcuts and how to remove an item.

  `:LouiselmPickFile [directory]` (`<leader>lf`) searches in the background.
  Repeat the command or switch Sessions to cancel a running search. Once
  the picker opens, a choice belongs to the Session that opened it.
  The Agent receives only the path as text, even for an image.

  The search uses ripgrep's ignore rules when available, or Git's file
  list in a repository. Plain folders need neither tool. If the built-in
  search finds an ignore file it cannot apply, enter the path manually.

  `<leader>le` captures the selection before asking for an instruction.
  Select text with `v` or whole lines with `V`. Inline refuses a block
  selection (`Ctrl-V`) and changes nothing. It replaces the selection only
  when the Agent finishes its reply. Undo the whole replacement with one `u`.
  A cancelled, failed or incomplete reply leaves the selection alone.
  Inline follows the selection when you edit above it. If the selection
  changes or disappears, Inline warns you and skips the replacement.
  With no selection, Inline streams text at the cursor. Cancelling leaves
  the text already inserted there.
  Inline uses the same permission review as chat; `:LouiselmCancel` from its
  source buffer or permission review cancels that inline turn.
- **Control side effects.** Permission requests require a human decision by
  default. Each option needs a distinct, non-empty ID. Labels and kinds can
  repeat. If IDs are missing, invalid or repeated, LouiseLM cancels the request
  before review or automatic approval and explains why. It saves no rule.
  Automatic answers use only an explicit one-time option. If none matches,
  an automatic denial cancels the request and an automatic approval asks you
  to choose. The Agent's own auto-approval settings still apply.
  See [permission requests](#permission-requests) for the review keys.

  If a Session listener fails during review, the other listeners still get
  the request. A Lua handler that needs time to answer should save
  `event.respond` during `permission_requested`. If no handler answers or
  keeps the reply function after a failure, LouiseLM cancels that request
  once. The `listener_failed` event omits the error text and request contents.
  If a Session or Account limits observer fails, the other observers still
  receive the update. The source Session reports `listener_failed` once for
  that update, with `data.event_type` set to `session_observer` or `agent_limits`.

  Review a patch, a whole file or an exact text replacement in a diff.
  The diff compares the Agent's proposal with the file on disk. It warns
  about unsaved changes in an open buffer or a proposal that mixes LF and
  CRLF line endings. If you type after opening the review, check the warning
  before approving again. Approval sends your decision to the Agent, which
  writes the file. Replacement previews preserve the rest of the file.
  If the expected text is missing or different, or LouiseLM cannot read the
  file, the permission view explains why the preview failed. You cannot approve
  that request. Press `d`, `q` or `Esc` to reject it once. If the Agent offers
  no clear one-time rejection, those keys cancel the request. Ask the Agent to
  read the file again before proposing a new edit.
  Remembered decisions stay scoped to the Agent command and workspace, and
  `:LouiselmCancel` stops only the current turn.
- **Inspect the work.** [Review a change](#review-a-change) in the Session Overview.
  Inspect raw tool payloads and Beads issues, browse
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

## Context in Chat

| Command | Default shortcut | Context for your next prompt |
| --- | --- | --- |
| `:LouiselmMentionBuffer` | `<leader>lb` | Current file path |
| `:LouiselmDiagnostics` | `<leader>ld` | Diagnostics from that file |
| `:LouiselmPickFile` | `<leader>lf` | File path for the Session that opened the picker |
| `:LouiselmSendSelection` | Visual `<leader>ls` | Selected text |

In Chat, `:LouiselmMentionBuffer` and `:LouiselmDiagnostics` use the file
you opened Chat from.

Erase an item's `[context: …]` label to leave it out of your next prompt.
You can undo the edit before sending. If two selections have the same label
and you erase one, LouiseLM stops and lists the attachments in the order
you added them. Choose which one to remove, check the prompt and send again.
Editing the draft leaves prompts already in the queue alone.

For `:LouiselmSendSelection` or `:LouiselmInline` in Visual mode, type `:`
and keep Neovim's `'<,'>` range.

## Permission requests

Even in Bypass Permissions mode, an Agent can ask for a safety check.
Check the request title, command and reason. Long commands open in a
scrollable window. With Snacks, all commands open there. LouiseLM shows
the mode if the Agent reports it.

Press `q` or Esc in that window to see the choices. **View request details**
shows the command, reason and any directory or pattern again. Press `q` or
Esc there to return. Neither step answers the request.

In an edit review, check the file and diff. Press `a` to accept or
`d` to reject. If the Agent offers several choices, select how long your
answer applies. Use `:LouiselmPermissions` (`<leader>lp`) to inspect or
revoke remembered choices. Check the result of an approved action on disk.

## Review a change

Run `:LouiselmSessionOverview` (`<leader>lsO`) from the chat. The left
sidebar lists successful edits the Agent reported for this Session, including
restored history. The totals use the edit details the Agent supplied.
Replacing one line shows `+1 -1`, with or without a final newline.
Unchanged lines in the preview do not count toward the totals.
If a patch has no changed lines, Chat skips the file and gives no warning.
A successful edit reported with just a path still appears. Check
the file on disk to confirm its current contents.

After a live edit, Chat asks Neovim to check the affected open file.
With `autoread` enabled, a clean buffer picks up the new text. If you have
unsaved changes, Chat warns you and leaves your buffer alone. Compare your
text with the file on disk before saving. Restoring history skips these checks.

- Press Enter on a file or edit to jump there. Jumps reuse the numbered
  window below the sidebar. The chat stays on the right.
- Press `d` on an edit for a read-only preview. Line numbers refer to the
  file at the time of the edit. On a file heading, `d` shows the latest
  patch. Close the preview with `d` or `q`.
- In the sidebar, `r` refreshes, `s` returns to chat and `q` or Escape closes
  the sidebar. The file stays open. Visiting a file or preview keeps the
  sidebar open. Switching Sessions closes it. Reopen it from the chat
  you want to inspect.

## Report a bug

Run `:LouiselmBugReport` after setup, even without a chat. Chat shows
**Prepare a bug report with `:LouiselmBugReport`** below the latest error.
The hint stays out of the conversation. Repeated command errors show
the hint only once.

1. **Edit.** Press `i` to type. Describe the steps, the expected result
   and what happened. Enter adds a line while you type. Press Esc to
   finish typing, then Enter to review.
2. **Review.** Read the exact Markdown that LouiseLM will copy. Press Esc
   to edit again, `y` to copy only, or Enter to copy the report and open
   the empty GitHub bug form. If the browser fails to open, LouiseLM
   shows the form address. If copying fails, fix the clipboard and retry.
   The review stays open.

Press `q` in Normal mode to discard the draft. Running the command again
also starts fresh. This does not clear a copy you already made.

**Check the public title and body.** Paste once into **Report** only if
you want to share the text with GitHub. **Create** publishes the issue.
LouiseLM sends no report text in the link and never submits the issue.
If you cannot run the command, choose **Issues → New issue → Bug report**
on GitHub and write the three parts there.

The draft starts with only the headings, known version numbers and a
known action when available. A failed send can add **Send message** while
the same chat stays focused and unchanged. LouiseLM never inserts the
error text or collects evidence for a report. Keep secrets,
paths, IDs, chats, prompts, raw logs and private Forensics records out.
Use a reviewed, redacted Evidence export only if requested later.

Both copy keys check the whole report locally. They block empty reports,
reports over 64 KiB, control characters other than tabs and line breaks,
and signs of private data. Checks look for private key headers, common
credential assignments, bearer credentials and the `evidence_sources`
field in raw Forensics records. They also flag bare tokens starting with
`ghp_`, `github_pat_`, `glpat-`, `sk-` or `AKIA` followed by at least 16
letters, digits, underscores or hyphens. If a line is flagged, press Esc,
correct it and review again. Checks can miss private text. Manual copies,
the title, direct entries and later edits on GitHub bypass these checks.

## The bar above the chat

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

When an ACP request ends the Session, Chat, the bar and the Session picker
show what to do next. If the Agent needs authentication, sign in with the
Agent in a terminal outside Neovim. Run `:LouiselmSessionNew` to start a
fresh Session. If the Agent is at capacity, try later or choose another
Model. For other protocol errors, run `:checkhealth louiselm`. LouiseLM
uses a fixed reason or error code and hides the Agent's raw error message
and data. The same safe reasons appear when `:LouiselmResume` cannot list
saved Sessions or `:LouiselmLimits` cannot read Account limits. LouiseLM
never signs in or retries for you.

A reported turn failure stays red even after you read the answer. The current
label, background entry, picker and chat show the reason. A usage limit with
a known reset shows local time. A reset sends nothing automatically.
If the queue is paused, the label shows
`Usage limit reset · :LouiselmQueue → Continue queue`. Open `:LouiselmQueue`,
review the waiting instructions and choose **Continue queue**. If the outcome
is uncertain, the label asks you to review the queue and Continue is unavailable.
With no pause, the label says `Usage limit reset, you can continue`.
Dispatching a new prompt or receiving fresh Agent output clears the alert.
Temporary warnings and unread answers are yellow.

Chat and the transcript show `[image]`, `[resource link]`, `[resource]` and
`[audio]` in the order the Agent sent them, including on Resume. A missing
or malformed link gets an `[invalid link]` label. The labels contain no
addresses or file data. LouiseLM opens and downloads nothing automatically.

When the Agent reports a plan, the Chat header shows how many steps are
complete and a short preview of the current or next step. Each update
replaces the summary. An empty plan or a new turn clears it. A progress
update never asks for approval.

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

## The queue

Each Chat Session has its own ordered queue. Sending while the Agent is busy
freezes the instruction and its selected context; the next draft stays separate.
Use `:LouiselmQueue` to inspect, cancel, replace or reorder waiting instructions
and to continue a paused queue. There can be 20 waiting instructions per Session.
Stop pauses the queue. Once the turn stops or finishes normally, an empty
queue resumes on its own. If you reject an edit and the Agent confirms
cancellation, you can send a fresh question as soon as the queue is empty.
Instructions submitted before cancellation finishes still wait for Continue.

If the Agent stays silent for five seconds after Stop, Chat shows **No reply**.
Run `:LouiselmCancel` again to review the affected Session and any others
sharing its process. **Keep waiting** leaves everything open. **Close this
Session** keeps your draft and discards queued prompts. Other Sessions stay
open. Once closed, Chat hides the waiting count and `:LouiselmQueue` offers
no actions. The outcome of the interrupted turn is uncertain. Check the work
before sending again. Use `:LouiselmResume` to reload a saved conversation yourself.
A reply clears the offer. Ordinary prompts have no silence timeout.

If `sqlite3` is missing before Send can save the instruction, Chat keeps
the draft and context. Restore `sqlite3` on `PATH`, then press Enter in
Insert mode to send the draft again. An unconfirmed write still blocks
Send and Continue.

If recording fails before dispatch, fix the reported problem
and choose **Continue queue** in `:LouiselmQueue`. The held instruction goes
first with its original context. **Replace** creates a new text-only instruction.

After an Agent crash, editor exit or reboot, Resume can show **Send blocked ·
Outcome unknown**. Resuming in the same editor keeps your draft.
Check what the Agent did, then open `:LouiselmQueue` and select the interrupted
instruction. **Settled, drop it** lets you continue without repeating it.
**Resend once** repeats the instruction and may repeat work the Agent
already did. LouiseLM records your choice. Later instructions stay paused
until **Continue queue**. Uncertain work never runs automatically. If
LouiseLM cannot verify the previous owner or the dispatch, the queue stays
blocked.

A new authorized phone Send can proceed while this decision is pending.
The computer stores queued instructions and selected context privately. Under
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

## Edit an earlier prompt

In an idle chat with an empty queue, run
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

## Resume a saved conversation

Use `:LouiselmResume` for the current workspace or `:LouiselmResume!` for all
workspaces. In a stopped chat, the first command tries to resume that chat
directly. The picker shows each Agent’s first page of matching conversations.
Choose **Search full history** on the second line to load any remaining pages.
In Snacks, **Ctrl-L** keeps your search even when the list is empty.
Press **Esc** to stop loading. You can run Resume before opening a Chat.
Once the conversation loads, its messages and editable prompt appear
without another keypress. Choosing a conversation already open in this
editor takes you to its chat.

Headless clients get the full list by default. If you pass `on_recent` to
`api:discover_sessions`, it runs only when more pages are available. Call
its third argument to continue, or call the cancel function returned by
`discover_sessions` to release the waiting Agents. The final callback gets
the whole list and any new errors.

## Close and rename Sessions

Switch with `:LouiselmSessionSwitch` (`<leader>lsw`). To close the current
Session, run `:LouiselmSessionClose` (`<leader>lsx`). Closing stops local
work and discards the chat buffer, draft and queued prompts. An idle Session
can close immediately. Active work, queued prompts and temporary Sessions
need confirmation, even during a permission request. Press `c` to close.
Press `k`, Enter or Esc to keep the Session.

Close several attached Sessions with `:LouiselmSessionClose session-3 session-4`.
Tab completes local Session IDs. Explicit IDs always give one confirmation.
Check the group and any active or queued work. An unknown ID or a changed
selection stops the whole group. Duplicate IDs close once.

If a dedicated Agent supports `session/close`, LouiseLM gives it two seconds
to reply before stopping the process. Otherwise shutdown starts immediately.
On Unix, LouiseLM sends SIGTERM to the process group it started while it
still owns the group leader. Children that leave the group are outside its
reach. A shared Agent stays running until its last Session closes.
LouiseLM reports a refused or timed-out request or an unconfirmed process exit.

If the saved queue cannot be fenced, the local view can still close after the
local Session stops; a warning says its saved queue disposal is unconfirmed.
The fallback does not retry or resend the saved instructions.
See the [optional Snacks picker](#optional-snacks-picker) to close marked
Sessions with Ctrl-d.

`:LouiselmSessionRename` changes the human-readable name (`Review` above).
Custom names, including names supplied by Session-creation skills, are saved
locally and restored when resuming the same Agent conversation after a restart.
Names lost before name persistence was available must be set again.
`session-7` is an internal handle and the initial default name; it stays stable
after renaming. `codex/<uuid>` identifies the Agent conversation and can be
copied with `:LouiselmSessionId`. If Neovim has no clipboard or reports a
write failure, the command shows the ID for you to copy by hand.
The statusline's `louiselm://session-7` is a
virtual buffer name, with Neovim filetype `louiselm-session`, rather than a file
on disk. The transcript heading includes these diagnostic identifiers; the
winbar omits names that merely repeat an identifier.

## Optional Snacks picker

Add this entry to `picker.sources.select.kinds` in your Snacks configuration.
Tab marks a row and advances. Ctrl-d closes the picker and asks you to
confirm closing the marked Sessions, or the cursor row if none are marked.
Enter still switches Sessions.

Status cells use the window bar highlights. Many themes show blue for
working, yellow for an unseen response or pending permission, and green
for ready. Other pickers can use the `louiselm_session` kind and the
`id` and `label` fields. The group command works without a picker plugin.

```lua
louiselm_session = {
  actions = {
    close_sessions = function(picker)
      local ids = {}
      for _, item in ipairs(picker:selected({ fallback = true })) do
        ids[#ids + 1] = item.item.id
      end
      if #ids == 0 then
        return
      end
      picker:close()
      vim.schedule(function()
        vim.api.nvim_cmd({ cmd = "LouiselmSessionClose", args = ids }, {})
      end)
    end,
  },
  win = {
    input = {
      keys = { ["<C-d>"] = { "close_sessions", mode = { "n", "i" }, desc = "Close selected Sessions" } },
    },
    list = {
      keys = { ["<C-d>"] = { "close_sessions", desc = "Close selected Sessions" } },
    },
  },
},
```

## Provider names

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

## Optional coding comparison prices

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
`delegation_defaults.implementation.trial_model`. See the [delegation guide](https://github.com/euri10/louiselm/blob/main/docs/session-delegation.md)
for the comparison rules.

## MCP servers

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

Every selected server costs tokens in every Session, even if nobody uses it.
Some Agents first load only the tool names. Others may load every tool
description. To limit a server to one project, choose the defaults by the
folder where you start Neovim:

```lua
mcp = {
  servers = {
    docs = { type = "http", url = "https://docs.example.com/mcp" },
  },
  default_servers = vim.fn.getcwd():find("/code/my-website", 1, true) and { "docs" } or {},
},
```

Setup reads the folder once. After `:cd` to another project, restart Neovim.
An Agent with its own `mcp_servers` list ignores these defaults.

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

## Account limits

LouiseLM prefers the [ACP quota draft](account-limits.md) advertised by
upstream Codex ACP builds containing #865 and Claude Agent ACP v0.117.1.
Use `:LouiselmLimits <agent>` to inspect rate windows, credit balances, spend
caps and reset times. An Agent may report an exhausted limit without giving
an amount, or have no data until after the first turn. LouiseLM shows only
the measurements it receives. For Agents without quota, LouiseLM still reads
the advertised `accountLimits` v1 extension. Ordinary chat works with neither.

## Read history from Lua

The local `session:read_history({ before = 0, limit = 50, revision = 0 }, callback)`
reads a bounded page of the Session's conversation. For older pages, pass the
returned `subject`, `revision`, and `next_before` as `before`; a changed or
disposed Session returns `stale_subject` and requires a fresh first page. The
page reports replay, unavailable archive binding, redaction, missing content,
and truncation. The returned function cancels the pending callback. A remote
consumer must independently authorize access to the exact Session before
delivering this content.
