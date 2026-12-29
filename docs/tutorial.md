# LouiseLM Tutor

Our calculator gives `-1` for `add(2, 3)`. It should give `5`.
Ask an Agent for a fix. Reject it once. Then accept the change
and check the saved file in a second Session.

[Try LouiseLM in your browser](https://louiselm.com/demo/) without a live
Agent. The replay keeps your input in the tab.

For the live lesson, run `:LouiselmTutor` in Neovim. It opens this guide
with editing disabled. You can read it without an Agent. Nothing is sent.

## Before you start

**Already use another Agent?** Keep it for both Sessions. Check its costs,
privacy and permissions. Skip the OpenCode setup and free Model checks.
If you need help, run `:checkhealth louiselm` or see the [setup guide](onboarding.md).

**Free example** — the maintainer used OpenCode 2.7.0 with
**Muse Ember 1.1 Free** on Linux, signed out. Follow the
[OpenCode v2 setup](onboarding.md#try-meta-without-an-account) up to
`:LouiselmTutor` if you need it.

OpenCode can send your text, code and context to a Provider. On 29 December
2026 the [privacy terms](https://opencode.ai/docs/console/models/#privacy)
for this Model said the Provider keeps data for 30 days and does not use it
for training. The [offer](https://opencode.ai/docs/console/models/#free-models)
is temporary. It depends on your region and has a
[daily request limit](https://opencode.ai/console/go).

**Check permissions** — your Agent and LouiseLM can allow edits and
commands without asking. The sample folder does not limit the Agent's
access. The maintainer's trial blocked shell commands and asked before
editing the calculator. Check [OpenCode permissions](https://opencode.ai/docs/permissions/).
If your settings skip review or you are unsure, use the browser demo.

## Make a fresh copy

Use a terminal with Bash or Zsh and `diff`. Leave your own projects closed
in the lesson editor.

**In Neovim** — run this from the Tutor in Normal mode. Copy the
`export sample=…` line it prints. It points to the bundled sample.

```vim
:echo 'export sample=' .. shellescape(expand('%:p:h:h') .. '/demo/sample')
```

**In the terminal** — if you used the trial setup, quit that editor
with `:qa` first. Use the same terminal to keep `$trial`.
Paste the line and press Enter.
For OpenCode, run `opencode --version`. Stop unless it shows version 2.

Run these lines to copy only the three sample files into an empty folder.
Save the path they print. Stop on any error.

```sh
work=$(mktemp -d "$HOME/louiselm-calc.XXXXXXXX") &&
  printf '%s\n' "$work" &&
  mkdir "$work/lua" "$work/tests" &&
  cp "$sample/README.md" "$work/" &&
  cp "$sample/lua/calculator.lua" "$work/lua/" &&
  cp "$sample/tests/calculator_spec.lua" "$work/tests/" &&
  cd "$work"
```

**Your usual Neovim** — run `nvim lua/calculator.lua` in that terminal.

**Trial** — use this command in the new folder instead. The trial uses
separate settings. Check the permissions that apply there.

```sh
test -f "${trial:?}/quickstart.lua" &&
  XDG_CONFIG_HOME="$trial/config" XDG_DATA_HOME="$trial/data" \
  XDG_STATE_HOME="$trial/state" XDG_CACHE_HOME="$trial/cache" \
  nvim -u "$trial/quickstart.lua" lua/calculator.lua
```

Look for `return left - right`. To keep these steps handy, run
`:tabnew`, then `:LouiselmTutor`. In Normal mode, `gt` switches tabs.
Return to the calculator.

## Ask for the fix

**Normal mode** — from `lua/calculator.lua`, run `:LouiselmChat`. Choose
your Agent if asked. In a numbered menu, type the number and press Enter.

**Settings** — wait for **Ready** or the Session options menu.
Type your question only at `>` in Chat.

- **OpenCode** — choose **Model**, then **Muse Ember 1.1 Free**.
  Check the name when the menu returns. Press Esc to close it.
  No menu? Press Esc in Chat and run `:LouiselmSessionOptions`.
- **Another Agent** — press Esc to keep your settings. If there is
  no menu, go straight to Chat.

**Stop** if the free Model is missing, different or hard to verify in
either OpenCode Session. Also stop for a region, capacity or quota warning,
or a request to log in or pay. Do not retry or pick a substitute.
[Close the lesson](#close-and-reset) and
[use the browser demo](https://louiselm.com/demo/). The link sends none of
your text.

**In Chat** — press Esc for Normal mode. Run `:LouiselmMentionBuffer`.
Check the path at `>`. It must end in `lua/calculator.lua`. If it names
the Tutor, close the Session and start Chat from the calculator.

**Type** — in Normal mode, press Enter to type after the label at `>`.
If you are already in Insert mode, start typing there.

```text
find and fix the calculator bug
```

**Send** — press Enter in Insert mode. If you pressed it too early and
your draft is still at `>`, wait for **Ready** and press Enter again.

## Reject the first edit

**Review** — look for just this change in `lua/calculator.lua`.

```diff
-  return left - right
+  return left + right
```

**Press `d`** to reject the edit. If asked, reject just this request.
Decline any other change or command and stop. If no review appears,
an automatic edit may already be on disk.

**Check the files** — wait for **Your turn** in the chat bar. Press Esc
and run this command to compare the files on disk with the originals.

```vim
:!diff -ru "$sample" .
```

Expect no differences. Press Enter to return. If the files changed or you
missed the review, stop here and practise in the browser.

## Try once more

**Type** — when nothing is waiting, press Enter in Normal mode to type at `>`.

```text
Try the calculator fix again.
```

**Send** — press Enter in Insert mode. The retry went straight to review
in the live run. If you see a waiting message, check
[the queue](reference.md#the-queue). Do not send a second copy.

**Press `a`** only for the same one-line fix. If a menu opens, select
**Allow once** and press Enter. For a different edit, press `d` and stop.

**Check the files** — wait for **Your turn**. Press Esc and run the same command.

```vim
:!diff -ru "$sample" .
```

Expect only the change from `-` to `+` shown above. Here, `shell returned 1`
means `diff` found a difference. Press Enter to return. Stop if the fix
is missing or anything else changed.

## Check the fix in a second Session

**Normal mode** — run `:LouiselmSessionNew`. Choose the same Agent.
Repeat the settings check above. For OpenCode, confirm **Muse Ember 1.1 Free**
again before sending anything.

**Type** — at `>`, press Enter if you are in Normal mode. Type one message.

```text
Read lua/calculator.lua and tests/calculator_spec.lua. Does the saved code satisfy add(2, 3) == 5? Explain briefly. Do not edit files or run commands.
```

**Send** — press Enter in Insert mode. Decline any edit or command.

**Check the answer** — `left + right` gives `5` for `2` and `3`.
That matches the test. In the second live Session the Agent only read
the two files. It did not run the calculator or the tests.

**Switch back** — press Esc and run `:LouiselmSessionSwitch`. Choose
the first Session (`1` then Enter in the trial). Look for your retry.
Press Esc and run `:!diff -ru "$sample" .` again. Expect the same fix.

## Close and reset

1. If a settings menu is open, press Esc until you see Chat. To stop a
   turn, run `:LouiselmCancel` in Normal mode. Wait for work to stop.
2. Press Esc for Normal mode and run `:LouiselmSessionClose`. Closing
   discards drafts and queued prompts. If unsure, choose **Keep**.
3. If another lesson chat appears, it can open in Insert mode. Press
   Esc again and repeat step 2. Wait until all lesson chats are closed.
   Only then quit the lesson editor with `:qa`.

In the same terminal, run `cd "$HOME"` and `printf '%s\n' "$work"`.
Check that the path matches the folder you saved. Move only that folder
to the trash. To reset, repeat the copy and launch commands in this
terminal. You should see `return left - right` again. When done with
the trial, [remove it separately](onboarding.md#remove-it).

**More help** — [send context](reference.md#context-in-chat),
[review permissions](reference.md#permission-requests),
[inspect edits](reference.md#review-a-change) or
[close several Sessions](reference.md#close-and-rename-sessions).

**Shortened example** — the prompts and diff come from the live run on
29 December 2026. We kept the original English. We omitted the replies,
tool details, outer spaces and three stray backticks after the last prompt.
Your Agent may answer differently.
