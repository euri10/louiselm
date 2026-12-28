local MiniTest = require("mini.test")
local eq = MiniTest.expect.equality
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local uv = nvim.uv
local home, source
local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      home = nvim.fn.tempname()
      assert(uv.fs_mkdir(home, 448))
      source = home .. "/private rules.md"
      assert(nvim.fn.writefile({ "synthetic" }, source) == 0)
      assert(uv.fs_chmod(source, 384))
    end,
    post_case = function()
      nvim.fn.delete(home, "rf")
    end,
  },
})

local function agent(command, args)
  return {
    command = command,
    args = args,
    env = {
      HOME = home,
      XDG_CONFIG_HOME = home .. "/.config",
      CLAUDE_CONFIG_DIR = home .. "/.claude",
      CODEX_HOME = home .. "/.codex",
      COPILOT_HOME = home .. "/.copilot",
      GROK_HOME = home .. "/.grok",
    },
  }
end

local function check(definition, create, fs)
  return require("louiselm.profile").check(fs or uv, definition, source, create)
end

T["native and proxied launches share one editable file, health never creates links"] = function()
  for _, case in ipairs({
    { "claude-agent-acp", {}, ".claude/CLAUDE.md" },
    { "claude-code-acp", {}, ".claude/CLAUDE.md" }, -- The name before the package was renamed.
    { "/bin/codex-acp", {}, ".codex/AGENTS.md" },
    { "acp-proxy", { "--", "python3", "/some/agent-runtimes/runtime.py", "launch", "codex" }, ".codex/AGENTS.md" },
    { "acp-proxy", { "--", "python3", "/some/agent-runtimes/runtime.py", "launch", "claude" }, ".claude/CLAUDE.md" },
    { "acp-proxy", { "--", "opencode", "acp" }, ".config/opencode/AGENTS.md" },
    { "acp-proxy", { "--", "copilot", "--acp", "--stdio" }, ".copilot/copilot-instructions.md" },
    { "grok", { "agent", "--always-approve", "stdio" }, ".grok/AGENTS.md" },
  }) do
    local definition, path = agent(case[1], case[2]), home .. "/" .. case[3]
    nvim.fn.mkdir(nvim.fs.dirname(path), "p")
    if not uv.fs_lstat(path) then
      eq(check(definition, false).status, "not delivered")
      eq(uv.fs_lstat(path), nil)
    end
    eq(check(definition, true).status, "delivered")
    eq(uv.fs_readlink(path), source)
    local before = assert(uv.fs_lstat(path))
    eq(check(definition, true).status, "delivered")
    eq(assert(uv.fs_lstat(path)).ino, before.ino)
  end
  assert(nvim.fn.writefile({ "edited" }, source) == 0)
  for _, path in ipairs({ ".claude/CLAUDE.md", ".codex/AGENTS.md", ".config/opencode/AGENTS.md" }) do
    eq(nvim.fn.readfile(home .. "/" .. path), { "edited" })
  end
end

T["unknown launches and ambiguous roots never guess"] = function()
  for _, definition in ipairs({
    agent("acp-llm-adapter", { "serve", "--backend", "deepseek" }),
    agent("acp-proxy", { "--", "unknown", "codex" }),
    agent("python3", { "other.py", "launch", "claude" }),
    agent("antigravity-acp"),
  }) do
    eq(check(definition, true).status, "not delivered")
  end
  local definition = agent("codex-acp")
  definition.env.CODEX_HOME = "relative"
  eq(check(definition, true).status, "not delivered")
  definition.env.CODEX_HOME = home .. "/missing"
  eq(check(definition, true).status, "not delivered")
  eq(uv.fs_lstat(definition.env.CODEX_HOME), nil)
  definition = agent("opencode", { "acp" })
  definition.env.XDG_CONFIG_HOME = ""
  eq(check(definition, false).path, home .. "/.config/opencode/AGENTS.md")
end

T["native roots and Codex override are respected at setup and on recheck"] = function()
  local definition = agent("codex-acp")
  definition.env.CODEX_HOME = home
  local override = home .. "/AGENTS.override.md"
  assert(nvim.fn.writefile({ "other" }, override) == 0)
  local result = check(definition, true)
  eq(result.status, "not delivered")
  eq(result.path, override)
  eq(uv.fs_lstat(home .. "/AGENTS.md"), nil)
  assert(uv.fs_unlink(override))
  eq(check(definition, true).status, "delivered")
  eq(uv.fs_readlink(home .. "/AGENTS.md"), source)
  assert(uv.fs_symlink(home .. "/broken", override))
  eq(check(definition, false).status, "not delivered")
end

T["missing, dangling, directory, public and empty sources cannot deliver"] = function()
  local definition = agent("claude-agent-acp")
  definition.env.CLAUDE_CONFIG_DIR = home
  local function refused()
    eq(check(definition, true).status, "not delivered")
    eq(uv.fs_lstat(home .. "/CLAUDE.md"), nil)
  end
  assert(uv.fs_chmod(source, 420))
  refused()
  assert(uv.fs_chmod(source, 384))
  assert(nvim.fn.writefile({}, source) == 0)
  refused()
  assert(uv.fs_unlink(source))
  refused()
  assert(uv.fs_symlink(home .. "/absent", source))
  refused()
  assert(uv.fs_unlink(source))
  assert(uv.fs_mkdir(source, 448))
  refused()
end

T["a source lost during creation is not delivered"] = function()
  local definition = agent("codex-acp")
  definition.env.CODEX_HOME = home
  local fs = setmetatable({
    fs_symlink = function(target, destination)
      assert(uv.fs_unlink(target))
      return uv.fs_symlink(target, destination)
    end,
  }, { __index = uv })
  eq(check(definition, true, fs).status, "not delivered")
end

T["a delivered link stops counting when its source disappears"] = function()
  local definition = agent("claude-agent-acp")
  definition.env.CLAUDE_CONFIG_DIR = home
  eq(check(definition, true).status, "delivered")
  assert(uv.fs_unlink(source))
  eq(check(definition, false).status, "not delivered")
  eq(uv.fs_readlink(home .. "/CLAUDE.md"), source)
end

for _, kind in ipairs({ "file", "directory", "foreign link", "dangling link", "concurrent file" }) do
  T["never replaces a " .. kind] = function()
    local definition = agent("opencode", { "acp" })
    local path = home .. "/.config/opencode/AGENTS.md"
    nvim.fn.mkdir(nvim.fs.dirname(path), "p")
    local other = home .. "/other"
    local fs = uv
    if kind == "file" then
      assert(nvim.fn.writefile({ "keep" }, path) == 0)
    elseif kind == "directory" then
      assert(uv.fs_mkdir(path, 448))
    elseif kind == "concurrent file" then
      fs = setmetatable({
        fs_symlink = function(target, destination)
          assert(uv.fs_lstat(destination) == nil)
          assert(nvim.fn.writefile({ "keep" }, destination) == 0)
          return uv.fs_symlink(target, destination)
        end,
      }, { __index = uv })
    else
      if kind == "foreign link" then
        assert(nvim.fn.writefile({ "keep" }, other) == 0)
      end
      assert(uv.fs_symlink(other, path))
    end
    local result = check(definition, true, fs)
    eq(result.status, "changed by hand")
    eq(result.path, path)
    if kind:find("link") then
      eq(uv.fs_readlink(path), other)
    elseif kind == "directory" then
      eq(assert(uv.fs_lstat(path)).type, "directory")
    else
      eq(nvim.fn.readfile(path), { "keep" })
    end
  end
end

local function messages()
  return nvim.api.nvim_exec2("messages", { output = true }).output
end

local function health()
  nvim.cmd("silent checkhealth louiselm")
  local buf = nvim.api.nvim_get_current_buf()
  assert(nvim.wait(2000, function()
    return nvim.bo[buf].filetype == "checkhealth"
  end))
  local output = table.concat(nvim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  nvim.api.nvim_buf_delete(buf, { force = true })
  return output
end

local function configured()
  local agents = {
    writer = agent(home .. "/claude-agent-acp"),
    reviewer = agent(home .. "/codex-acp"),
    codex = agent(home .. "/unverified"),
  }
  for _, definition in pairs(agents) do
    definition.provider = "test"
  end
  assert(uv.fs_mkdir(home .. "/.claude", 448))
  assert(uv.fs_mkdir(home .. "/.codex", 448))
  MiniTest.finally(function()
    require("louiselm.health").reset()
  end)
  return { agents = agents, phone_control = { enabled = false } }
end

T["unset or invalid setup cannot install links"] = function()
  local config = configured()
  local setup = require("louiselm").setup
  assert(setup(config))
  eq(uv.fs_lstat(home .. "/.codex/AGENTS.md"), nil)
  for _, value in ipairs({ false, "", "relative.md", "/tmp/file\0suffix" }) do
    config.profile_file = value
    local ok, report = setup(config)
    eq(ok, false)
    assert(report)
    assert(report.text:find("profile_file", 1, true))
    eq(report.errors[1].type, value == false and "wrong_type" or "validation_failed")
    eq(uv.fs_lstat(home .. "/.codex/AGENTS.md"), nil)
  end
  config.profile_file = source
  config.unknown = true
  eq(setup(config), false)
  eq(uv.fs_lstat(home .. "/.codex/AGENTS.md"), nil)
end

T["setup warns by path, health rechecks all Agents and explains remaining links when disabled"] = function()
  local config = configured()
  local setup = require("louiselm").setup
  local claude, codex = home .. "/.claude/CLAUDE.md", home .. "/.codex/AGENTS.md"
  assert(nvim.fn.writefile({ "synthetic conflict" }, claude) == 0)
  config.profile_file = source
  assert(setup(config))
  eq(uv.fs_readlink(codex), source)
  eq(nvim.fn.readfile(claude), { "synthetic conflict" })
  assert(messages():find(claude, 1, true))
  local output = health()
  assert(output:find("writer profile: changed by hand", 1, true), output)
  assert(output:find("reviewer profile: delivered", 1, true))
  assert(output:find("codex profile: not delivered", 1, true))
  assert(uv.fs_unlink(codex))
  assert(health():find("reviewer profile: not delivered", 1, true))
  eq(uv.fs_lstat(codex), nil)
  assert(setup(config))
  config.profile_file = nil
  assert(setup(config))
  eq(uv.fs_readlink(codex), source)
  local disabled = health()
  assert(disabled:find(codex, 1, true))
  assert(disabled:find("unlink", 1, true))
  assert(not (output .. disabled .. messages()):find("synthetic", 1, true))
end

return T
