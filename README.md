# LouiseLM

Run several coding Agents in Neovim. Answer from your editor or your phone.

[![Neovim and Android show three Sessions. The Coordinator is working, Fix has replied and Tests needs permission to run the checkout tests.](assets/louiselm-preview.png)](assets/louiselm-preview.png)

The LouiseLM plugin works with **Codex**, **Claude**, **OpenCode**, **GitHub Copilot** or
[another Agent](#agents-and-adapters). Each chat is a Session.

- **See who needs you.** The chat bar shows who’s working, who replied and who needs permission.
- **Answer from Android.** Check a command on your phone. Allow it once or reject it.
- **Change Provider.** [Hand a Codex task to Claude](docs/onboarding.md#change-provider-with-a-handoff). Keep the original Session.
- **Let one Session lead.** Ask it to [split a job](docs/onboarding.md#let-one-session-lead) between other Sessions and review their work.

**[Try LouiseLM in your browser](https://louiselm.com/demo/)** with scripted replies ·
[Watch the 27-second film](https://louiselm.com/docs/film/) ·
[Install](#install) · [Docs](docs/index.md)

In this shop, a double click places two orders. The Coordinator starts **Fix** and **Tests**.

**Fix** has replied. **Tests** needs permission to run `npm test -- checkout`.
Answer in Neovim or on your phone. The first valid answer counts.

_Real screens with invented data.
[See how to set up the phone](docs/onboarding.md#answer-from-android)._

## Install

**LouiseLM is in alpha.** One person maintains it. Commands and settings can change.
It’s tested on Linux. On macOS, the Lua tests pass but chat with a real
Agent is untested. Native Windows is unsupported. WSL2 is untested.

**Android is optional and takes more setup.**
[Get the Android app (0.2.2)](https://github.com/euri10/louiselm/releases/tag/android-v0.2.2).
For Session access, the app needs the Capture service on a Linux computer
your phone can reach. You must also give the phone permission to act.

To try a free Model without an account, see [OpenCode v2 with Muse Ember](docs/onboarding.md#try-meta-without-an-account).

### Try Codex in a separate Neovim profile

You need Neovim 0.13 or newer, Git, `sqlite3` 3.38 or newer with JSON support,
curl and Node.js 22 or newer with npm. [Use another Agent](#agents-and-adapters)
if you prefer.

Open a terminal in your project. Install Codex ACP if needed.

```sh
npm install --global @agentclientprotocol/codex-acp
```

If you’re already signed in to Codex, skip this step. Otherwise run this
command and finish signing in with ChatGPT in your browser.

```sh
codex-acp cli login
```

Download the example. Save the folder path it prints for [cleanup](docs/onboarding.md#remove-it).

```sh
trial=$(mktemp -d "$HOME/louiselm-trial.XXXXXXXX") &&
  echo "$trial" &&
  curl -fL https://raw.githubusercontent.com/euri10/louiselm/main/examples/quickstart.lua \
    -o "$trial/download" &&
  mv "$trial/download" "$trial/quickstart.lua"
```

Review `quickstart.lua` in that folder. In **the same terminal**, start Neovim.

```sh
test -f "${trial:?}/quickstart.lua" &&
  XDG_CONFIG_HOME="$trial/config" XDG_DATA_HOME="$trial/data" \
  XDG_STATE_HOME="$trial/state" XDG_CACHE_HOME="$trial/cache" \
  nvim -u "$trial/quickstart.lua"
```

In Neovim, check the setup and open a chat.

```vim
:checkhealth louiselm
:LouiselmChat
```

Wait for **Ready**. If the Session options menu opens, press Esc to keep the defaults.
In Normal mode, press Enter to start typing at `>`. In Insert mode, type
“Where does this project start?” and press Enter to send.

Press Esc before typing `:LouiselmSessionNew` to start a second Session.
Keep or change its settings. Press Esc to leave Insert mode, then type
`\lsw` and choose the first Session. In this trial, `<leader>` is `\`.

The example uses `main`. See the [install guide](docs/onboarding.md) to
[use your own Neovim setup](docs/onboarding.md#use-it-in-your-own-neovim)
or [pin a release](https://github.com/euri10/louiselm/blob/main/docs/releases.md#installation-and-pinning).

(agents-and-adapters)=
## Agents and adapters

Install an Agent and sign in if it requires an account. LouiseLM uses the
[Agent Client Protocol](https://agentclientprotocol.com) (ACP).
Features depend on the Agent.

| Agent or Provider | Setup |
| --- | --- |
| Codex | [Quick start](docs/onboarding.md#quick-start-codex) |
| Claude, Kimi Code CLI | [Setup examples](docs/onboarding.md#choosing-another-agent) |
| Google Antigravity CLI | [Try Gemini for free with a personal Google account](docs/onboarding.md#google-antigravity) |
| OpenCode v2 | [Try Meta without an account](docs/onboarding.md#try-meta-without-an-account) |
| GitHub Copilot CLI | [Copilot ACP guide](https://docs.github.com/en/copilot/reference/copilot-cli-reference/acp-server) |
| DeepSeek, GLM, Groq | [`acp-llm-adapter`](docs/onboarding.md#deepseek-through-acp-llm-adapter) |

## More

- [Tutor](docs/tutorial.md) — Send a selection or diagnostics and review changes.
- [After your first chat](docs/onboarding.md#after-your-first-chat) — Try a Handoff or let one Session lead.
- [Optional tools](docs/optional-tools.md) — Search old Sessions with Recall, check Usage or track tasks with Beads.
- [Reference guide](docs/reference.md) — Permissions, the queue, Account limits and MCP servers.

[`:help louiselm`](doc/louiselm.txt) · [Lua API](doc/api.md) ·
[How a phone message travels](https://louiselm.com/docs/phone-journey/) ·
[Blog](blog/index.md) · [Contributing](CONTRIBUTING.md)

[MIT license](LICENSE) · [Trademark policy](TRADEMARK_POLICY.md) ·
[Political statement](POLITICAL_STATEMENT.md)
