---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
vim.pack.add({
  {
    src = "https://github.com/euri10/louiselm.git",
    name = "louiselm.nvim",
  },
}, { confirm = false })

assert(require("louiselm").setup({
  agents = {
    codex = {
      provider = "OpenAI",
      command = "codex-acp",
    },

    -- Optional Claude Agent ACP profile.
    -- Install with Node.js 22+: npm install --global @agentclientprotocol/claude-agent-acp
    -- Authenticate with an environment variable before launching Neovim:
    --   export ANTHROPIC_API_KEY=...
    -- claude = { command = "claude-agent-acp", provider = "Anthropic" },

    -- Optional DeepSeek profile.
    -- Install with: cargo install --locked acp-llm-adapter
    -- Authenticate before launching Neovim:
    --   export DEEPSEEK_API_KEY=...
    -- deepseek = {
    --   provider = "DeepSeek",
    --   command = "acp-llm-adapter",
    --   args = { "serve", "--backend", "deepseek" },
    --   env = {
    --     LLM_API_KEY = assert(vim.trim(vim.env.DEEPSEEK_API_KEY or ""):match(".+"), "Set DEEPSEEK_API_KEY first"),
    --   },
    -- },

    -- Optional Kimi Code CLI profile.
    -- Follow docs/onboarding.md to install Kimi and run `kimi login` in a terminal.
    -- kimi = { provider = "Moonshot AI", command = "kimi", args = { "acp" } },

    -- Optional Google Antigravity CLI profile.
    -- Install agy as shown in docs/onboarding.md. Sign in from a terminal with
    --   agy acp --login --disable-telemetry
    -- antigravity = {
    --   provider = "Google Antigravity",
    --   command = "agy",
    --   args = { "acp", "--process-per-session", "--disable-telemetry" },
    --   version = { command = "agy", args = { "--version" } },
    -- },
  },
}))

-- Optional provider commands and environment mappings were verified against
-- upstream sources on 2026-08-28 (Antigravity: 2026-12-29, Kimi: 2026-12-17).
-- Installation, sign-in and examples for other Agents:
-- https://github.com/euri10/louiselm/blob/main/docs/onboarding.md#choosing-another-agent
