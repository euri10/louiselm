# LouiseLM Tutor

Ask an Agent about a project, review its work and close the Session.

- [Try LouiseLM in your browser](https://louiselm.com/demo/)
  and follow the demo steps. The demo runs Neovim and LouiseLM with scripted
  replies. No Agent or Provider is connected.
- **In Neovim**, open a project you can share with your Agent. Run
  `:LouiselmTutor` to keep these instructions handy. The bundled lesson
  opens with editing disabled.

## Check your setup

Run `:checkhealth louiselm`. If your Agent or its executable is missing,
follow the [onboarding guide](onboarding.md) and check again.

Attention, Beads, capture, skill invocation and phone Session actions start
disabled. Health lists their settings and prerequisites. Approved phones can
read Sessions without enabling actions. To allow actions, add
`phone_control = { enabled = true },` in `setup` and approve **Operate Sessions**
in `:LouiselmPhone`.
See `:help louiselm-optional-capabilities`.

## Try a first prompt

Check your Agent's settings and LouiseLM permission policy before you send.
An automatic approval can let a command run or a file change without a picker.

Run `:LouiselmChat` (default shortcut `<leader>lc`). Wait for **Ready**.
If the Session options menu opens, press Esc to keep the defaults.
In Normal mode, press Enter to start typing after `>` and any context chips.
In Insert mode, type this and press Enter to send. If you pressed Enter
too early, your draft stays at `>`. Press Enter again when ready.

```text
Explain what this project does in three sentences. Do not change any files.
```

The reply appears as it arrives. Check the explanation against a project
file. Press Esc to leave Insert mode before using commands or shortcuts.
To stop the current turn, use `:LouiselmCancel` (`<leader>lC`).
The Session stays with the Agent that started it.

Start a prompt with `/` to see commands the Agent offers in this Session.
For example, type `/au` if it offers `/audit`. Use Neovim's `Ctrl-n` and
`Ctrl-p` to choose a match and `Ctrl-y` to accept it, or keep typing.
Press Enter to send. A slash inside a sentence is ordinary text.

## Permissions

An Agent can still request a safety check in Bypass Permissions mode.

When the Agent asks for approval and the policy calls for your decision,
review the command or request title before choosing. Long commands open in
a scrollable window. With Snacks, all commands open there because the picker
width depends on your layout. If the Agent gives a reason, LouiseLM shows it
with the reported mode when available.
Press `q` or Escape in that window to see the choices. **View request details**
lets you review the command, reason and any directory or pattern scope again.
Press `q` or Escape there to return. Neither step answers the request.

Use `:LouiselmPermissions` (`<leader>lp`) to inspect or revoke remembered
choices. Review the result of an approved action separately.

## Give the Agent context

Queue context, check the prompt and send a follow-up. For example, select
a passage and ask how it supports the Agent's explanation.

| Command | Default shortcut | Context for your next prompt |
| --- | --- | --- |
| `:LouiselmMentionBuffer` | `<leader>lb` | Current file path |
| `:LouiselmDiagnostics` | `<leader>ld` | Diagnostics from that file |
| `:LouiselmPickFile` | `<leader>lf` | File path for the Session that opened the picker |
| `:LouiselmSendSelection` | Visual `<leader>ls` | Selected text |

In Chat, `:LouiselmMentionBuffer` and `:LouiselmDiagnostics` use the file
you opened Chat from.

The file search runs in the background. Repeat `:LouiselmPickFile` or switch
Sessions to cancel a search in progress. Once the picker opens, choose a
path or cancel in the picker. The `[context: path: …]` label means the Agent
will receive the path as text. Picking a PNG sends no image data.

Erase an item's `[context: …]` label to leave it out of your next prompt.
You can undo the edit before sending. If two selections have the same label
and you erase one, LouiseLM stops and lists the attachments in the order
you added them. Choose which one to remove, check the prompt and send again.
Editing the draft leaves prompts already in the queue alone.

To edit in place, select characters or whole lines and press `<leader>le`.
Type an instruction and press Enter, or Escape to cancel. Inline keeps the
selection in place until the reply is complete. Press `u` once to undo the
whole replacement. Run `:LouiselmCancel` while waiting to keep the original.

Inline follows lines you add or remove above the selection. If you edit
the selection or delete the source buffer, Inline warns you and skips the
replacement. Select again to retry. For `:LouiselmSendSelection` or
`:LouiselmInline` in Visual mode, type `:` and keep Neovim's `'<,'>` range.

## Review a change

Run `:LouiselmSessionOverview` (`<leader>lsO`) from the chat. The left
sidebar lists successful edits the Agent reported for this Session, including
restored history. The totals use the edit details the Agent supplied.
Replacing one line shows `+1 -1`, with or without a final newline.
Patch headers and unchanged lines alone do not add a file to the list.
A file can still appear when the Agent gives no line details. Check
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

## Switch or close Sessions

In Normal mode, use `:LouiselmSessionNew` (`<leader>lsn`) to start another Session and
`:LouiselmSessionSwitch` (`<leader>lsw`) to switch between attached Sessions.
In the trial, `<leader>` is `\`. Type `\lsw` and choose the first Session.

**Closing discards the chat buffer and drafts.** Run `:LouiselmSessionClose`
(`<leader>lsx`) when finished. An idle Session without queued work can
close immediately. Active or queued work triggers a native Close/Keep
confirmation, even during a permission request. Press `c` to close.
Press `k`, Enter or Escape to keep the Session.

To close a group, supply the local IDs. Tab completes attached Sessions.

```vim
:LouiselmSessionClose session-3 session-4 session-5
```

Explicit IDs always give one confirmation with active and queued work
marked. An unknown ID or a changed selection stops the whole group.
Duplicate IDs close once. Keep or Escape closes nothing.

Closing stops local work and discards queued prompts. If LouiseLM warns
that it could not confirm queue removal, the saved queue may remain for
review. Each dedicated Agent process stops on close. With
`share_delegated_process`, the shared process stops when its last worker
closes. Resume depends on Agent support.

## Continue learning

Open `:help louiselm` for skills, Session options, Resume, transcript
export and the headless API. This guide lists default shortcuts. Your
configuration can change or disable them.

To edit your own copy in a local Neovim, save it to an unused path in
an existing directory. Enable editing only after the save succeeds.

```vim
:saveas ~/.config/nvim/louiselm-tutorial.md
:setlocal modifiable
```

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
