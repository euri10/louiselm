# LouiseLM onboarding

Use the Codex quickstart below to open a chat in a separate Neovim profile.
To explore without installing anything, [try LouiseLM in your browser](https://louiselm.com/demo/).
The demo uses scripted replies and connects to no Provider.

## Prerequisites

LouiseLM is tested on Linux. Native Windows is unsupported. Use WSL2 to
run Neovim and your Agent on Windows. WSL2 is untested.
On macOS the Lua tests pass, but chat with a real Agent is untested.
Phone actions need Linux.

You need Neovim 0.13 or newer, Git, network access for the first download
and one ACP Agent. You install and authenticate the Agent separately.
The Codex quickstart also needs curl and Node.js 22 or newer with npm.
Check with `node --version`.

Check that `sqlite3` is on your `PATH` in the terminal where you will start
Neovim. Its version must be at least 3.38 and the JSON check must return `1`.
LouiseLM holds your prompt if it cannot [record the turn](turn-recording.md).

```sh
sqlite3 :memory: "SELECT sqlite_version(), json_valid('{}');"
```

## Quick start: Codex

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

**Download the example** from a terminal in your project. These commands
create a fresh folder in your home directory, even if your project already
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
version in `:messages` when it finishes. The [Tutor](tutorial.md) gives
you a first task.

```vim
:checkhealth louiselm
:LouiselmTutor
:LouiselmChat
```

Type a short question at the `>` prompt and press Enter to send it.
If you're in Normal mode, press Enter first to move to the prompt.
If Codex asks you to sign in, close the trial, check `codex-acp cli login status`
in the same terminal and finish signing in before starting Neovim again.
You can read the Tutor without an Agent.

Neovim tries to connect to the local phone-control service after setup.
Phone Session actions are off by default. An unlocked phone with **Read content**
approval can read Sessions in scope. To allow actions in this editor, add
`phone_control = { enabled = true },` next to `agents` in `setup` and approve
**Operate Sessions** in `:LouiselmPhone`. This enables the **Phone Send helper**
check. A warning does not block local chat.
See [phone setup](https://github.com/euri10/louiselm/blob/main/capture-service/README.md#set-up-the-service)
if you want to use a phone.

## Use it in your own Neovim

Open your usual `init.lua`. Choose one way to load LouiseLM.

- **With `vim.pack`**, copy the whole `quickstart.lua` into `init.lua`.
- **With another plugin manager**, add `https://github.com/euri10/louiselm.git`
  there. After the plugin loads, run just the block from
  `assert(require("louiselm").setup({` through the closing `}))`.

If you already call `setup`, add the Agent to your existing `agents` table
instead of calling `setup` twice. Restart Neovim as usual, without the trial
settings. Run `:checkhealth louiselm` and `:LouiselmChat`.

You need nothing else for chat. [Optional tools](optional-tools.md) add a task
list, skills, and search in old Sessions.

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
[launch command](#quick-start-codex) above.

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

Install the Agent and set up its login before starting Neovim. To switch
Agents, replace the **whole `agents = { ... },` field** inside `setup` with
one example below. To keep Codex too, add only the named entry inside
your existing `agents` table. If it is already there as a comment, remove
the `--` from its code lines.
Keep secrets out of the file. Restart Neovim, run
`:checkhealth louiselm`, then choose the Agent with `:LouiselmSessionNew`.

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

One adapter connects LouiseLM to DeepSeek, GLM or Groq. It can read and
edit files and run commands, subject to your permission settings.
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

Get the ACP server from the [ACP registry](https://github.com/agentclientprotocol/registry/blob/main/antigravity-acp/agent.json).
The `agy` terminal application is separate. Use the executable and arguments
for your platform. The example below is for **Linux x86-64** only.
It needs `curl`, `unzip` and about 2 GB on disk. Keep both files together
and pass the empty `--uid=` argument. If the 1.1.1 folder already exists,
the download stops. Check the existing files before continuing.

```sh
agy="$HOME/.local/share/antigravity-acp"
mkdir -p "$agy" && mkdir "$agy/1.1.1" &&
  curl -fL https://dl.google.com/agy-extensions/releases/linux/agy-acp-server-agy_acp_server_1.1.1-linux-x86_64.zip \
    -o "$agy/1.1.1/server.zip" &&
  unzip -n "$agy/1.1.1/server.zip" -d "$agy/1.1.1" &&
  chmod u+x "$agy/1.1.1/agy_acp_server.par" "$agy/1.1.1/localharness_external"
```

```lua
agents = {
  antigravity = {
    provider = "Google Antigravity",
    command = vim.fn.expand("~/.local/share/antigravity-acp/1.1.1/agy_acp_server.par"),
    args = { "--uid=" },
  },
},
```

For a personal Google account, merge this setting into
`~/.gemini/antigravity-acp/settings.json`. Preserve existing settings.

```json
{ "auth": { "type": "oauth-personal" } }
```

The server opens browser sign-in when needed and caches credentials locally.
Check [Google's guidance](https://antigravity.google/docs/ide/extensions#authentication--licensing)
for eligibility.

LouiseLM checks startup progress every 20 seconds. A full interval without
progress fails startup. If there was progress, LouiseLM checks again after
another interval. For a slow first login, run this once in Neovim with
LouiseLM loaded. It extends the check interval to 180,000 ms for this
Session. Complete sign-in in the browser.

```vim
lua << EOF
local api = assert(require("louiselm.session").new({
  antigravity = {
    provider = "Google Antigravity",
    command = vim.fn.expand("~/.local/share/antigravity-acp/1.1.1/agy_acp_server.par"),
    args = { "--uid=" },
  },
}))
local session, err = api:create_session("antigravity", { start_timeout_ms = 180000 }, function(_, failure)
  api:dispose()
  vim.schedule(function() vim.notify(failure or "Antigravity sign-in completed") end)
end)
if not session then api:dispose(); error(err) end
EOF
```

Now start a fresh `antigravity` Session with `:LouiselmSessionNew`. The
profile leaves permissions to the Agent's settings and LouiseLM policy.
