# LouiseLM Tutor

Welcome. LouiseLM gives you a chat inside Neovim and lets an Agent work with
the files in your project. This short tour teaches the core loop.

Want to feel the interaction before configuring an Agent? [Try LouiseLM in
your browser](https://louiselm.com/demo/). It runs real Neovim and LouiseLM
against a clearly disclosed scripted demo; no Agent or Provider is connected.

## 1. Start here

You are reading the Tutor inside Neovim. The file is read-only so the shipped
lesson stays intact. To keep your own copy, use:

```vim
:saveas ~/.config/nvim/louiselm-tutorial.md
```

Commands are the reliable way to use LouiseLM. Default keymaps are listed as
shortcuts; your Neovim configuration may change or disable them.

## 2. Check your setup

Run:

```vim
:checkhealth louiselm
```

Health checks tell you whether LouiseLM can find your configured Agents and
their executables. If no Agent is configured, finish the setup instructions in
the README or [onboarding guide](onboarding.md), then run the health check again.

The same health report lists optional capabilities and their exact opt-in settings.
Attention, Beads, capture, workflow Runs, skill invocation and trusted skill
management start disabled. Enable the integrations you want, install their
prerequisites manually, and rerun health. Existing tools or credentials do not
enable them. See `:help louiselm-optional-capabilities` for editor and service
choices; ordinary chat retains your configured Agent permission policy.

## 3. Try a first prompt

Open the chat:

```vim
:LouiselmChat
```

Type your prompt after the `>` marker and press `<Enter>` in Insert mode. Try
something small, such as:

```text
Explain what this project does in three sentences. Do not change any files.
```

From Normal mode, `<Enter>` returns to the prompt in Insert mode, after the
`> ` marker and any context chips. Existing draft text stays intact.

The current Session stays attached to the Agent that started it. LouiseLM
shows the Agent's response as it arrives and asks you before an Agent performs
an operation that needs your permission.

Default shortcut: `<leader>lc`.

## 4. Permissions

When the Agent asks to run a command or change a file, read the request and
choose deliberately. A permission decision is not the same as accepting the
Agent's answer. You remain responsible for allowing effects in your project.

The picker shows the command or the Agent's request title when available.
When the Agent supplies a permission reason, LouiseLM first shows that
explanation with the Agent-reported mode. Press `q` or `Esc` to continue to
the approval choices; this does not approve or decline the request. An Agent
may require a safety check even in Bypass Permissions mode.
Choose **View request details** to scroll through the complete request,
including the reason, long commands and directory or pattern scope. Press `q`
or `Esc` in the details window to return to the approval choices; viewing details
does not approve the request.

Inspect or revoke remembered choices with:

```vim
:LouiselmPermissions
```

Default shortcut: `<leader>lp`.

## 5. Give the Agent context

You can queue context for the next prompt. LouiseLM sends queued context when
you submit that prompt.

To queue a file path, run this command from that file:

```vim
:LouiselmMentionBuffer
```

Check the path in the Chat prompt before sending. You can also run
`:LouiselmDiagnostics` from the file to queue its errors and warnings.
Inside Chat, these commands use the file you opened Chat from.

To choose a different file, open the picker. The choice stays with the
Session that opened it, even if you switch Sessions.

```vim
:LouiselmPickFile
```

You can also select text in Visual mode and run:

```vim
:LouiselmSendSelection
```

Default shortcuts:

- `<leader>lb` queues the current buffer.
- `<leader>lf` picks a file.
- In Visual mode, `<leader>ls` queues the selected text for your next prompt.
- To edit in place, select characters or whole lines and press `<leader>le`.
  Type an instruction and press Enter, or press Escape to cancel. Inline
  follows your selection if you add or remove lines above it. If you edit
  the selection or the partial response, Inline keeps your edits and stops
  writing. Select the text again to retry.

You can also type `:` in Visual mode and leave Neovim’s `'<,'>` range in
place for `LouiselmSendSelection` or `LouiselmInline`.

## 6. Stay in control

Stop the current turn when you change your mind:

```vim
:LouiselmCancel
```

Default shortcut: `<leader>lC`.

Create another Session without closing the current one:

```vim
:LouiselmSessionNew
```

Switch between attached Sessions:

```vim
:LouiselmSessionSwitch
```

Close the current Session when you are done:

```vim
:LouiselmSessionClose
```

Active Sessions use a native Close/Keep confirmation, even while a permission
picker is open. Press `c` to close; `k`, Enter, or Escape keeps the Session open.

To close a group, pass its local IDs (Tab completes attached Sessions):

```vim
:LouiselmSessionClose session-3 session-4 session-5
```

Explicit IDs always produce one confirmation listing the selected Sessions.
Active Sessions and queued prompts are flagged. Closing discards the selected
chat buffers and drafts. Each dedicated Agent process stops on close. If
`share_delegated_process` is enabled, a shared process stops when its last
worker closes. Resuming a saved conversation depends on the Agent's support.
An unknown ID refuses the whole group. Duplicate IDs close once. Keep or Escape closes nothing.

With Snacks, add this entry to `picker.sources.select.kinds` in your Snacks
configuration. Tab marks a row and advances; Ctrl-d closes the marked group,
or the cursor's Session when no rows are marked. Enter continues switching.
The picker closes before the native confirmation opens. Snacks also colors
each row's status cell like the Session's window-bar entry: blue while
working, yellow for an unseen response or a pending permission, green when
ready. Other picker providers
can use the same `louiselm_session` kind and each item's `id` and `label` fields;
plain Neovim supports the command above without any picker plugin.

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

Default shortcuts:

- `<leader>lsn` creates a Session.
- `<leader>lsw` switches Sessions.
- `<leader>lsx` closes a Session.
- `<leader>lsO` opens Session Overview in a left sidebar.

The overview shows the invoking Session's modified files, change totals, and
edition lines beside the conversation. It refreshes as the Session works.
Press Enter on a file or edition to open that location in a numbered file window
below the sidebar, with the conversation on the right. Further jumps reuse that
file window. Press `d` on an edition to preview that recorded change; on a file
header it previews the latest patch for that file. Edition line numbers refer
to the file at the time of that edit. Previews are read-only; `d` or `q` closes
them. In the sidebar, `s` returns to the chat, `r` refreshes, and `q` or Escape
closes the sidebar. The file stays open when the sidebar closes.
Switching to another Session closes the sidebar. Moving into an ordinary file
or the diff preview keeps it open. To inspect a different Session, invoke
`<leader>lsO` from that Session's chat; returning to an earlier Session does not
reopen its sidebar automatically.
The same view is available through `:LouiselmSessionOverview`.

## 7. Continue learning

The human reference is available with:

```vim
:help louiselm
```

Useful next topics include skills, inline edits, session options, resuming a
previous Session, and exporting a transcript. LouiseLM also has headless APIs
for applications that do not use the chat buffer.
