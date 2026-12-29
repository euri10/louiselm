---
title: Optional tools
description: What Beads, skills, Usage, Recall and acp-proxy add to LouiseLM, how to install each one and how to remove it.
---

# Optional tools

**You can skip this page.** Chat needs only Neovim, `sqlite3` and one Agent.
Come back when you miss something. LouiseLM never installs these tools for you.

| You want to | Add | It needs |
| --- | --- | --- |
| Find what was said in an old Session | [Recall](#recall-and-usage) | Rust to build it |
| See which commands and tokens your Agents used | [Usage](#recall-and-usage) | Rust to build it |
| Give your Agents ready-made ways to work | [Skills](#skills) | Nothing |
| Keep a task list your Agents can read and update | [Beads](#beads) | `br` |
| Use DeepSeek, GLM or Groq | [`acp-llm-adapter`](onboarding.md#deepseek-through-acp-llm-adapter) | An API key |
| See the raw messages of an Agent that misbehaves | [`acp-proxy`](#acp-proxy) | `acp-llm-adapter` |

For Skills, Recall or Usage, ask Neovim where it loaded LouiseLM.
Run this in your trial or your usual Neovim after the plugin loads.

```vim
:echo 'LOUISELM=' .. shellescape(fnamemodify(nvim_get_runtime_file('lua/louiselm/init.lua', v:false)[0], ':h:h:h'))
```

Copy the whole line that starts with `LOUISELM=`, including the quotes.
Run it in your terminal. Use that same terminal for the commands below.

## Skills

A skill is a text file that teaches an Agent one way of working. LouiseLM
brings its own, and you choose which ones to use. Link a skill into the folder
where your Agent looks. Claude uses `~/.claude/skills`. Codex uses
`~/.agents/skills`.

```sh
mkdir -p ~/.agents/skills
ln -s "${LOUISELM:?}/skills/louiselm-grill-me" ~/.agents/skills/
```

When you delete the trial folder, links to its skills stay in place but
stop working.

Good ones to start with:

- `louiselm-grill-me` asks you hard questions about a plan before you build it.
- `louiselm-sessions` lets an Agent start and follow other Sessions.
  For OpenCode, use the [trial link in exercise 2](tutorial.md#get-ready)
  to keep the skill inside the trial.
- `louiselm-qa-review` turns recent changes into a list of checks you do by hand.
- `louiselm-recall` and `louiselm-usage` use the two tools below.

The `louiselm-to-beads` skills, `louiselm-init-project` and
`louiselm-reality-check` need [Beads](#beads). `louiselm-grill-me` can also
save its result there.

Start a new Session to load a skill. To remove one, delete its link.

## Beads

Beads is a task list that lives in your project, in a `.beads` folder.
Agents can read it, take a task and record what they found, so the next
Session knows where the last one stopped. LouiseLM uses the command
[`br`](https://github.com/Dicklesworthstone/beads_rust), made by another author.

Read the script first if you prefer. With these options it adds one file,
`~/.local/bin/br`, and leaves your shell settings and skills alone.

```sh
curl -fsSL \
  https://raw.githubusercontent.com/Dicklesworthstone/beads_rust/main/install.sh |
  bash -s -- --skip-skills --no-gum
```

In a project where you want a task list:

```sh
br init
```

Then turn it on in `setup`. To use `:LouiselmInspectBead`, put the cursor on
a task ID such as `shop-42` in the current Chat and run the command.

```lua
beads = { enabled = true },
```

**Read the `br` license.** It is MIT with an extra rule that gives no rights
to OpenAI, Anthropic or people who act for them.

To remove it, delete `~/.local/bin/br`. The `.beads` folder in each project
holds your tasks. Delete it only if you no longer want them.

## Recall and Usage

**Recall** searches the text of your old Sessions. Run `:LouiselmRecall` and
type a few words. **Usage** counts tools, commands and tokens, for example the
ten commands your Agents run most.

Both work on your computer, without a service. They read the history that
Codex, Claude, OpenCode, Copilot and Gemini already keep. Neither changes it.

Both need Rust and the SQLite development files (`libsqlite3-dev` and
`pkg-config` on Debian).

```sh
cargo install --path "${LOUISELM:?}/usage-cli" --locked
louiselm-usage index --all
louiselm-usage stats commands --limit 10
louiselm-recall index --all
louiselm-recall search "double click" --limit 3
```

**Recall keeps a private copy of your conversations** in
`~/.local/state/louiselm/recall`. It hides common keys and passwords, but not
every secret. Usage keeps no conversation text. Run `index --all` again to
add newer Sessions. The
[full guide](https://github.com/euri10/louiselm/blob/main/usage-cli/README.md)
covers filters, search by meaning and how to forget a Session.

To remove them, run `cargo uninstall louiselm-usage`, then delete
`~/.local/state/louiselm/recall` and `~/.local/state/louiselm/usage-analysis`.

## acp-proxy

`acp-proxy` sits between LouiseLM and an Agent and writes their messages to a
log. It comes with
[`acp-llm-adapter`](https://github.com/euri10/acp-llm-adapter).

**Most people do not need it.** Usage and Recall already read the history of
the Agents listed above. Use the proxy when:

- an Agent fails and you want to see what it really sent.
- your Agent keeps no history that Usage can read. The proxy log then lets
  Usage count its tool calls.
- on Linux, you want all processes an Agent started to stop when Neovim does.

```sh
cargo install --locked acp-llm-adapter
```

Put `acp-proxy` first and the Agent after `"--"`:

```lua
codex = {
  command = "acp-proxy",
  args = { "--", "codex-acp" },
  provider = "OpenAI",
},
```

Logs go to `~/.local/state/acp-llm-adapter/proxy`. They hide prompts, answers
and file contents, so Recall cannot search that text. `ACP_LOG_UNREDACTED=1`
keeps everything, including any password an Agent sees. Use it only while you
look for a problem. By default, no log is ever deleted.

To remove it, put the Agent command back and delete that folder.

## Keep your Agents up to date

Add `latest` to check for a newer Agent version. LouiseLM shows your
`upgrade` instructions only when the upstream version is newer. It never
runs the upgrade command. Equal or older upstream versions stay quiet.

Both checks should print a version such as `1.10.0` or `Agent v1.10.0` on
the first line. If either version is unclear, LouiseLM says it cannot
compare them.

```lua
codex = {
  command = "codex-acp",
  provider = "OpenAI",
  latest = {
    command = "npm",
    args = { "view", "@agentclientprotocol/codex-acp", "version" },
  },
  upgrade = {
    "npm", "install", "--global",
    "@agentclientprotocol/codex-acp@latest",
  },
},
```
