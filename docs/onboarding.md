# LouiseLM onboarding

Use the Codex quickstart below to open a chat in a separate Neovim profile.
For a free Model without an account, [try Meta with OpenCode v2](#try-meta-without-an-account).
To explore without installing anything, [try LouiseLM in your browser](https://louiselm.com/demo/).
The browser demo lets you review a calculator fix without a live Agent.

## Prerequisites

LouiseLM is tested on Linux. Native Windows is unsupported. Use WSL2 to
run Neovim and your Agent on Windows. WSL2 is untested.
On macOS the Lua tests pass, but chat with a real Agent is untested.
Phone actions need Linux.

You need Neovim 0.13 or newer, Git, network access for the first download
and one ACP Agent. Install the Agent and sign in if required.
The trial download uses curl.

Check that `sqlite3` is on your `PATH` in the terminal where you will start
Neovim. Its version must be at least 3.38 and the JSON check must return `1`.
LouiseLM holds your prompt if it cannot [record the turn](turn-recording.md).

```sh
sqlite3 :memory: "SELECT sqlite_version(), json_valid('{}');"
```

## Quick start: Codex

Codex needs Node.js 22 or newer with npm. Check with `node --version`.
Install [`codex-acp`](https://github.com/agentclientprotocol/codex-acp#installation)
if you need it. It includes Codex.

```sh
npm install --global @agentclientprotocol/codex-acp
codex-acp --version
```

If npm stops with `EACCES`, your system owns its global folder. Follow
[npm's steps for this error](https://docs.npmjs.com/resolving-eacces-permissions-errors-when-installing-packages-globally)
instead of using `sudo`.

Check whether you're already signed in. By default, `cli` runs the copy
of Codex that comes with the adapter.

```sh
codex-acp cli login status
```

If you're signed in, skip to the download. If you see `Not logged in`,
run this command and finish signing in with ChatGPT in your browser.

```sh
codex-acp cli login
```

For [API key login](https://developers.openai.com/codex/auth/), skip browser
sign-in. With the key already in your environment, run the whole line below.
Use `CODEX_API_KEY` in place of `OPENAI_API_KEY` if that's your variable.
Keep the key out of your Neovim configuration.

```sh
printenv OPENAI_API_KEY | codex-acp cli login --with-api-key
```

### Download the example

Run these commands from a terminal in your project. They create a fresh
folder in your home directory, even if your project already
has a `quickstart.lua`. Save the path they print for [cleanup](#remove-it).

```sh
trial=$(mktemp -d "$HOME/louiselm-trial.XXXXXXXX") &&
  echo "$trial" &&
  curl -fL https://raw.githubusercontent.com/euri10/louiselm/main/examples/quickstart.lua \
    -o "$trial/download" &&
  mv "$trial/download" "$trial/quickstart.lua"
```

Review `quickstart.lua` in that folder. If the download failed, use the
[manual example](#if-the-quickstart-cannot-download).
The file and the plugin come from `main`, the newest code.
Neovim keeps the downloaded version until you run `:lua vim.pack.update()`.
To choose a published version, add its tag as `version` next to `src`, for
example `version = "plugin-v0.5.0"`. The
[release guide](https://github.com/euri10/louiselm/blob/main/docs/releases.md#installation-and-pinning)
names the current tag.

Start Neovim in **the same terminal**. The four settings below apply only
to this launch and its child processes. They keep the plugin, lock file,
history and LouiseLM records in the trial folder.

```sh
test -f "${trial:?}/quickstart.lua" &&
  XDG_CONFIG_HOME="$trial/config" XDG_DATA_HOME="$trial/data" \
  XDG_STATE_HOME="$trial/state" XDG_CACHE_HOME="$trial/cache" \
  nvim -u "$trial/quickstart.lua"
```

Run these commands in Neovim. The health check reports the `codex-acp`
version in `:messages` when it finishes.

```vim
:checkhealth louiselm
:LouiselmChat
```

Wait for **Ready**. If the Session options menu opens, press Esc to keep
the defaults. You can reopen it with `:LouiselmSessionOptions`.
In Normal mode, press Enter to start typing at `>`. In Insert mode, type
“Where does this project start?” and press Enter to send. If you send
too early, your draft stays at `>`. Press Enter again when ready.
Press Esc to leave Insert mode before [starting another Session](#after-your-first-chat).

If Codex asks you to sign in, close the trial, check `codex-acp cli login status`
in the same terminal and finish signing in before starting Neovim again.

To practise reviewing an edit, open the [calculator Tutor](tutorial.md)
with `:LouiselmTutor`. You can read it without an Agent. Start the exercise
in a fresh copy of the sample.

Neovim tries to connect to the local phone-control service after setup.
Phone actions are off by default. You can [set up Android](#answer-from-android)
later. A warning about the **Phone Send helper** does not block local chat.

## Use it in your own Neovim

Open your usual `init.lua`. Choose one way to load LouiseLM.

- **With `vim.pack`**, copy the whole `quickstart.lua` into `init.lua`.
- **With another plugin manager**, add `https://github.com/euri10/louiselm.git`
  there. After the plugin loads, run just the block from
  `assert(require("louiselm").setup({` through the closing `}))`.

If you already call `setup`, add the Agent to your existing `agents` table
instead of calling `setup` twice. Restart Neovim as usual, without the trial
settings. Run `:checkhealth louiselm` and `:LouiselmChat`.

You need nothing else for chat. [Try a second Session](#after-your-first-chat)
or add [optional tools](optional-tools.md) for tasks, skills and search.

## Remove it

Close the trial Neovim. In the same terminal, check the folder you created.

```sh
printf '%s\n' "${trial:?}"
```

If you closed that terminal, use the path you saved. Check its contents
and move **only that folder** to the trash. This removes the example and
its trial data, including turn records, queue and remembered permissions.
Leave your usual Neovim folders and shared LouiseLM data alone.

The Agent can keep its own login and history outside this folder.
Only if you installed Codex ACP for this trial and no longer need it,
run `npm uninstall --global @agentclientprotocol/codex-acp`.

## If the quickstart cannot download

If the trial folder was created and you can fetch the plugin, save this
as `quickstart.lua` in that new folder. Use the same
[launch command](#download-the-example) above.

```lua
vim.pack.add({
  {
    src = "https://github.com/euri10/louiselm.git",
    name = "louiselm.nvim",
  },
}, { confirm = false })

assert(require("louiselm").setup({
  agents = { codex = { command = "codex-acp", provider = "OpenAI" } },
}))
```

If the plugin download itself is blocked, put a local copy in a Neovim package
directory or load it with your plugin manager. Use the same `setup` call
and omit `vim.pack.add`.

## Choosing another Agent

Install the Agent and sign in if required before starting Neovim. To switch
Agents, replace the **whole `agents = { ... },` field** inside `setup` with
one example below. To keep Codex too, add only the named entry inside
your existing `agents` table. If it is already there as a comment, remove
the `--` from its code lines.
Keep secrets out of the file. Restart Neovim, run
`:checkhealth louiselm`, then choose the Agent with `:LouiselmSessionNew`.

### Try Meta without an account

Checked on Linux on 29 December 2026 with [OpenCode 2.7.0](https://github.com/anomalyco/opencode/releases/tag/v2.7.0).
We used **Muse Ember 1.1 Free** in LouiseLM without a login, API key or
payment card. You need [OpenCode v2](https://opencode.ai/docs/cli/acp/).
OpenCode v1 no longer offers the free models.

Skip the Codex steps. In an empty folder, [download the example](#download-the-example).
Before starting Neovim, replace the whole `agents` field in `quickstart.lua`.

```lua
agents = {
  opencode = {
    command = "opencode",
    args = { "acp" },
    version = { command = "opencode", args = { "--version" } },
    provider = {
      { provider = "OpenCode Zen", options = { model = "opencode/muse-ember-1.1-free" } },
    },
  },
},
```

This [free offer](https://opencode.ai/docs/console/models/#free-models)
is temporary and depends on your region. It has a [daily limit](https://opencode.ai/console/go).
OpenCode can send text, code and context to a Provider. On 29 December 2026,
the [privacy terms](https://opencode.ai/docs/console/models/#privacy) for
this Model said the Provider keeps data for 30 days and does not use it
for training. Use invented examples. Check [OpenCode permissions](https://opencode.ai/docs/permissions/)
before asking for edits. Commands and edits can run automatically.

Use the [trial launch command](#download-the-example) in the same terminal.
Choose one path.

- **Calculator** — run `:LouiselmTutor`. Follow the
  [first exercise](tutorial.md#make-a-fresh-copy) to make a fresh copy.
  Keep the trial folder for [exercise 2](tutorial.md#exercise-2-with-a-coordinator).
  It needs the [Sessions skill](optional-tools.md#skills) and a helper.
- **First message** — in the empty folder, run `:LouiselmChat`.
  Choose **Model**, then **Muse Ember 1.1 Free**. Use
  `:LouiselmSessionOptions` to reopen the menu. If you cannot confirm
  the free choice, stop. Press Esc to close the menu, then Enter in Normal
  mode to type at `>`. Send `Reply only with OK. Do not use tools.` with Enter.

### Claude Agent ACP: API key path

Check the [package requirements](https://raw.githubusercontent.com/agentclientprotocol/claude-agent-acp/main/package.json)
for the Node.js version. Set `ANTHROPIC_API_KEY` in the environment inherited
by the adapter. Follow [Anthropic's authentication guide](https://platform.claude.com/docs/en/manage-claude/authentication).
LouiseLM does not advertise ACP terminal authentication for Claude
subscription or Console login.

```sh
npm install --global @agentclientprotocol/claude-agent-acp
export ANTHROPIC_API_KEY=your-key
```

```lua
agents = {
  claude = { command = "claude-agent-acp", provider = "Anthropic" },
},
```

### DeepSeek through `acp-llm-adapter`

LouiseLM’s maintainer provides an adapter for Providers without an ACP Agent.
It connects to DeepSeek, GLM or Groq. It can read and edit files and run
commands, subject to your permission settings.
Install it once with Cargo (Rust 1.95 or newer) or use the
[Linux x86-64 binary](https://github.com/euri10/acp-llm-adapter#install).

```sh
cargo install --locked acp-llm-adapter
acp-llm-adapter --version
```

Pick **one** example. Set its key in the terminal before starting Neovim.
For DeepSeek, use `export DEEPSEEK_API_KEY=your-key`.
The Lua block passes that key to the adapter as `LLM_API_KEY`. A missing
or blank key stops setup and names the variable to set.

The value after `--backend` picks the Provider's default address and Model.
Leave `LLM_BASE_URL` and `LLM_MODEL` unset for these examples. They override
those defaults, including where the adapter sends your key.

**DeepSeek** uses `DEEPSEEK_API_KEY`.

```lua
agents = {
  deepseek = {
    provider = "DeepSeek",
    command = "acp-llm-adapter",
    args = { "serve", "--backend", "deepseek" },
    env = {
      LLM_API_KEY = assert(vim.trim(vim.env.DEEPSEEK_API_KEY or ""):match(".+"), "Set DEEPSEEK_API_KEY first"),
    },
  },
},
```

**GLM from Z.ai** uses `GLM_API_KEY`.

```lua
agents = {
  glm = {
    provider = "Z.ai",
    command = "acp-llm-adapter",
    args = { "serve", "--backend", "glm" },
    env = {
      LLM_API_KEY = assert(vim.trim(vim.env.GLM_API_KEY or ""):match(".+"), "Set GLM_API_KEY first"),
    },
  },
},
```

**Groq** uses `GROQ_API_KEY`.

```lua
agents = {
  groq = {
    provider = "Groq",
    command = "acp-llm-adapter",
    args = { "serve", "--backend", "groq" },
    env = {
      LLM_API_KEY = assert(vim.trim(vim.env.GROQ_API_KEY or ""):match(".+"), "Set GROQ_API_KEY first"),
    },
  },
},
```

### Kimi Code CLI

Check [Moonshot's setup guide](https://moonshotai.github.io/kimi-code/en/guides/getting-started.html)
for runtime requirements. Kimi's [ACP server](https://moonshotai.github.io/kimi-code/en/reference/kimi-acp.html)
reuses your terminal login. You can also run `kimi` and enter `/login`.

```sh
npm install --global --ignore-scripts @moonshot-ai/kimi-code@2.10.1
kimi --version
kimi login
```

```lua
agents = {
  kimi = { provider = "Moonshot AI", command = "kimi", args = { "acp" } },
},
```

If `ACP session/new failed: Authentication required` (`-32000`) appears,
run `kimi login` as the same user in a terminal and create a fresh Session.
LouiseLM cannot complete terminal authentication for you.

### Google Antigravity

Use [Antigravity CLI](https://antigravity.google/docs/ide/extensions/acp/)
to chat with Gemini in Neovim. Google
[ended personal access to Gemini CLI](https://developers.google.com/gemini-code-assist/docs/deprecations/code-assist-individuals)
on 18 June 2026.

The [free plan](https://antigravity.google/docs/plans/) includes Gemini
Helium and Gemini Hydrogen. You need an eligible personal Google account.
You don't need a subscription, API key or payment card. The quota resets
weekly and depends on how much work you ask the Agent to do. Run `agy`
and enter `/usage` to check your quota.

[Install Antigravity CLI](https://antigravity.google/docs/getting-started/?tab=cli).
Before starting Neovim, run these commands in a terminal.

```sh
agy --version
agy acp --help
agy acp --login --disable-telemetry
```

Open the link in your browser and choose your personal account. Paste the
sign-in code only in the terminal. If you used the old ACP server, sign
in again.

```lua
agents = {
  antigravity = {
    provider = "Google Antigravity",
    command = "agy",
    args = { "acp", "--process-per-session", "--disable-telemetry" },
    version = { command = "agy", args = { "--version" } },
  },
},
```

This profile turns off telemetry for the ACP server. To stop Google from
using your chats to improve its models across your Antigravity account,
run `agy`, enter `/config` and turn off **Enable Telemetry**.
[Google](https://antigravity.google/terms/) still processes requests to run
and protect the service.

For a quick test, open Neovim in an empty folder. Run `:checkhealth louiselm`,
then `:LouiselmSessionNew` and choose `antigravity`. At the `>` prompt,
type `Reply only with OK. Do not use tools.` and press Enter.

## After your first chat

Press Esc to leave Insert mode, then run `:LouiselmSessionNew`.
The first Session can keep working. If the options menu opens, press Esc
to keep the defaults. In Normal mode, use `:LouiselmSessionSwitch`
(`<leader>lsw`) to return to the first Session. In the trial, `<leader>`
is `\`, so type `\lsw` and choose the first Session.
In the chat bar, `!` means another Session needs permission.
The examples below use invented shop data.

### Review an edit

If an Agent asks to change a file, check the
[proposed edit](../assets/louiselm-review-edit.webp) in the diff.
Press `a` to accept or `d` to reject. Some requests let you save a choice.
Use `:LouiselmPermissions` to review those choices. Your Agent and LouiseLM
settings can also allow automatic approval.

To stop a turn, run `:LouiselmCancel`. To queue a follow-up, send it while
the Agent works. Use `:LouiselmQueue` to see what’s waiting.

### Change Provider with a Handoff

For example, you’re close to your Codex limit. The bar shows what’s left
when the Agent reports it. With both Codex and Claude configured, wait for
the turn to end and the queue to empty. Run `:LouiselmHandOff` and
[choose Claude](../assets/louiselm-handoff.webp).

Replace the placeholder on the `- takeover task:` line with what Claude
should do next. Keep exactly one such line. Review the conversation and
press Ctrl-S in Insert or Normal mode to send it to the new Session.
To cancel, press `q` in Normal mode.
You can still switch back to the original Codex Session.

### Let one Session lead

Try [the Coordinator exercise](tutorial.md#exercise-2-with-a-coordinator)
to review two jobs and check both reports in Neovim.

With the [`louiselm-sessions` skill](optional-tools.md#skills), ask one
Session to split a job and review the results. In the
[film](https://louiselm.com/docs/film/), one worker fixes duplicate orders
and another tests the fix.

When the coordinator divides the work, it proposes
[assignments](../assets/louiselm-assignments.webp). Run the
`:LouiselmReviewAssignments` command it gives you in Neovim.
Press **A** to launch the group, **R** to reject it or **q** to decide later.
If you divided the work yourself or asked for an immediate start, workers
can start directly. Each Agent keeps its own permissions.

### Answer from Android

[Get the Android app (0.2.2)](https://github.com/euri10/louiselm/releases/tag/android-v0.2.2).
For Session access, the app needs the
[Capture service](https://github.com/euri10/louiselm/blob/main/capture-service/README.md#set-up-the-service)
on a Linux computer your phone can reach.
[Check and install the app](https://github.com/euri10/louiselm/blob/main/android/README.md#install-a-release).

Phone actions are off by default. In your usual Neovim configuration, add
`phone_control = { enabled = true },` next to `agents` in `setup`. This also
enables the **Phone Send helper** check. Start Neovim and keep it open.

1. Run `:LouiselmPhone`, choose **Pair phone** and scan the QR code.
   Pairing lets you send voice notes. Session access needs separate approval.
2. Choose the folders and Agents to share. **Read content** lets the unlocked
   phone read those Sessions. To answer requests, also select **Operate Sessions**.
3. [Compare all eight digits](../assets/louiselm-phone-setup.webp) on the two
   devices. Approve only if they match. The example QR code opens louiselm.com.
4. Open **Sessions** on the phone. For your first action, unlock with your
   fingerprint or PIN.

Follow the [full pairing and access steps](https://github.com/euri10/louiselm/blob/main/android/README.md#phone-control-workspace).
Push notifications need [your own Firebase project](https://github.com/euri10/louiselm/blob/main/android/README.md#set-up-push-notifications).
