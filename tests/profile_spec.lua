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

return T
