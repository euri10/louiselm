# LouiseLM

**Run several coding Agents in Neovim, see who needs you, and answer from your editor or Android phone.**

[![The same permission request, open in Neovim on the left and on an Android phone on the right. Both offer Allow once and Reject.](assets/louiselm-two-screens.webp)](https://louiselm.com/docs/film/)

_One request, two screens. **[Watch the 27-second film](https://louiselm.com/docs/film/).** The screens are real. The data in all pictures is invented._

**[Try LouiseLM in your browser](https://louiselm.com/demo/)** with nothing to install ·
**[Install it](#install)** in a separate Neovim profile ·
[Documentation](docs/index.md)

LouiseLM is a Neovim plugin. It works with Codex, Claude, GitHub Copilot,
OpenCode, DeepSeek and other Agents that speak the
[Agent Client Protocol](https://agentclientprotocol.com) (ACP).
You keep your Agents and your logins. LouiseLM gives them one place.

## What you gain

### You know who needs you

Each Agent works in its own Session. One bar above the chat shows who is
working, who has finished and who waits for your permission. Press
`<leader>lsw` and jump to the one that needs you.

### You answer from the laptop or the phone

Go to lunch while the tests run. If an Agent needs permission, you see the
exact command on your phone and answer there. The first valid answer counts,
on either device.

You set up the phone inside Neovim. Run `:LouiselmPhone`, scan the QR code,
choose which folders and Agents the phone may see, and compare eight digits.

![Two steps of the phone setup inside Neovim. Step 1 shows a QR code to scan. Step 3 shows eight digits to compare, with the folders, Agents and permissions you approve.](assets/louiselm-phone-setup.webp)

The phone can only read until you
[also allow actions](https://github.com/euri10/louiselm/blob/main/android/README.md#phone-control-workspace).
To act, you then unlock with your fingerprint or PIN.

### One Session can lead the others

Ask one Session to split a job between workers and review their results.
In the scripted demo, one worker handles the checkout fix and another
handles the tests.

Assignment review is optional. With the `louiselm-sessions` skill, the
coordinator proposes assignments when it decides how to split the work.
Run the `:LouiselmReviewAssignments` command it gives you in Neovim.
Press **A** to launch the group, **R** to reject it or **q** to decide
later. If you already divided the work or ask for an immediate start,
the workers can start directly.

![The Review assignment window lists two workers, Fix and Tests, with the exact instruction for each. The keys are A to approve, R to reject and q to leave it pending.](assets/louiselm-assignments.webp)

### You can change Provider and keep your work

Your Codex plan is almost used up? The bar shows what is left when the Agent
reports it. Run `:LouiselmHandOff`, choose Claude, write what comes next and
check the text it will receive. The first Session stays as it was.

![A Codex Session with 4 percent of its weekly limit left. The Handoff list offers claude and codex.](assets/louiselm-handoff.webp)

### You decide what changes

When an Agent asks before an edit, you read it as a diff first. Allow an
action once, let LouiseLM remember your answer, or reject it. Stop a turn, or
queue your next instruction while the Agent works. If you prefer automatic approval, you can choose that too.

![A proposed edit shown as a diff in Neovim, with a to accept and d, q or Escape to reject.](assets/louiselm-review-edit.webp)

### It feels like Neovim

- Send a selection, a file or diagnostics to the chat. Edit a selection in place.
- Use your Agent Skills and MCP servers.
- Resume old Sessions, or export one to Markdown.
- Build your own tools on the [Lua API](doc/api.md), without the chat window.

## Before you start

- LouiseLM is alpha software, maintained by one person. Commands and settings can change.
- You need **Neovim 0.13**, Git, `sqlite3` 3.38 or newer, and one Agent you can sign in to.
- The Codex example below also needs curl and **Node.js 22 or newer** with npm.
- It is tested on Linux. On macOS the Lua tests pass, but chat with a real
  Agent is untested. On Windows, use WSL2, also untested.
- **The phone is optional and takes more work.** You install the Android app
  from the releases page and keep a small service running on a Linux computer.

## Install

Open a terminal in your project. Install Codex ACP if you need it.

```sh
npm install --global @agentclientprotocol/codex-acp
```

If you haven't signed in to Codex on this computer, run this command
and finish signing in with ChatGPT in your browser.

```sh
codex-acp cli login
```

Download the example into a new folder. Save the path it prints for cleanup.

```sh
trial=$(mktemp -d "$HOME/louiselm-trial.XXXXXXXX") &&
  echo "$trial" &&
  curl -fL https://raw.githubusercontent.com/euri10/louiselm/main/examples/quickstart.lua \
    -o "$trial/download" &&
  mv "$trial/download" "$trial/quickstart.lua"
```

Review `quickstart.lua` in that folder. In **the same terminal**, start
Neovim with a separate profile.

```sh
test -f "${trial:?}/quickstart.lua" &&
  XDG_CONFIG_HOME="$trial/config" XDG_DATA_HOME="$trial/data" \
  XDG_STATE_HOME="$trial/state" XDG_CACHE_HOME="$trial/cache" \
  nvim -u "$trial/quickstart.lua"
```

Run these commands in Neovim. The adapter version appears in `:messages`
when the health check finishes.

```vim
:checkhealth louiselm
:LouiselmChat
```

Type a short question at the `>` prompt and press Enter to send it.
If you're in Normal mode, press Enter first to move to the prompt.
While the Agent works, open a second Session with `:LouiselmSessionNew`.

The [install guide](docs/onboarding.md) shows how to sign in, use another
Agent, move the setup to your own configuration, or
[remove the trial](docs/onboarding.md#remove-it). LouiseLM never installs
other tools for you.

The example downloads the newest code. Neovim keeps that version until you run
`:lua vim.pack.update()`. To choose a published version, see
[how to pin a release](https://github.com/euri10/louiselm/blob/main/docs/releases.md#installation-and-pinning).

(agents-and-adapters)=
## Agents and adapters

| Agent | Setup |
| --- | --- |
| Codex | [Quick start](docs/onboarding.md#quick-start-codex) |
| Claude, Kimi Code CLI, Google Antigravity | [Recipes](docs/onboarding.md#choosing-another-agent) |
| DeepSeek, GLM, Groq | [`acp-llm-adapter`](docs/onboarding.md#deepseek-through-acp-llm-adapter), our own adapter for Providers without an ACP Agent |
| OpenCode | [OpenCode ACP guide](https://opencode.ai/docs/acp) |
| GitHub Copilot CLI | [Copilot ACP guide](https://docs.github.com/en/copilot/reference/copilot-cli-reference/acp-server) |

What works depends on what each Agent supports.

## Add more when you need it

Chat needs none of this. The [optional tools guide](docs/optional-tools.md)
explains each one, what it gives you and how to remove it.

- **Recall** finds what was said in an old Session.
- **Usage** counts the commands and tokens your Agents used.
- **Skills** for planning, reviewing and delegating work.
- **Beads** keeps a task list that your Agents can read and update.
- **Android** for answers and voice notes.
  [Set up the service](https://github.com/euri10/louiselm/blob/main/capture-service/README.md#set-up-the-service),
  then [install the app](https://github.com/euri10/louiselm/blob/main/android/README.md#install-a-release).
  Push notifications need [your own Firebase project](https://github.com/euri10/louiselm/blob/main/android/README.md#set-up-push-notifications).

## More

[Tutor](docs/tutorial.md) · [Reference guide](docs/reference.md) ·
[`:help louiselm`](doc/louiselm.txt) · [How a phone message travels](https://louiselm.com/docs/phone-journey/) ·
[Blog](blog/index.md) · [Contributing](CONTRIBUTING.md)

[MIT license](LICENSE) · [Trademark policy](TRADEMARK_POLICY.md) ·
[Political statement](POLITICAL_STATEMENT.md)
