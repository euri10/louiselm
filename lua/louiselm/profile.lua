local M = {}

---@class louiselm.profile.Result
---@field status "delivered"|"not delivered"|"changed by hand"
---@field path? string Native instruction path or higher-priority override.
---@field reason? string No file contents or command arguments.

-- Agent keys are arbitrary. Identify the launch, including the managed ACP
-- runtimes, without inferring the harness from a Provider or a Model.
local function harness(agent)
  local command, args, first = agent.command, agent.args or {}, 1
  if command:match("[^/]+$") == "acp-proxy" and args[1] == "--" then
    command, first = args[2] or "", 3
  end
  local exe = command:match("[^/]+$")
  if
    exe == "python3"
    and (args[first] or ""):match("/agent%-runtimes/runtime%.py$")
    and args[first + 1] == "launch"
  then
    local name = args[first + 2]
    if name == "claude" or name == "codex" then
      return name
    end
  elseif exe == "claude-agent-acp" or exe == "claude-code-acp" then
    return "claude"
  elseif exe == "codex-acp" then
    return "codex"
  elseif exe == "opencode" and args[first] == "acp" then
    return "opencode"
  elseif exe == "copilot" and args[first] == "--acp" then
    return "copilot"
  elseif exe == "grok" and args[first] == "agent" then
    return "grok"
  end
end

local function location(agent)
  local name = harness(agent)
  if not name then
    return nil, "no verified personal instruction location"
  end
  local function env(key)
    return (agent.env or {})[key] or os.getenv(key)
  end
  local home = env("HOME") or ""
  local root, file = home .. "/." .. name, "AGENTS.md"
  if name == "claude" then
    root, file = env("CLAUDE_CONFIG_DIR") or root, "CLAUDE.md"
  elseif name == "codex" then
    root = env("CODEX_HOME") or root
  elseif name == "opencode" then
    local xdg = env("XDG_CONFIG_HOME")
    root = (xdg and xdg ~= "" and xdg or home .. "/.config") .. "/opencode"
  elseif name == "copilot" then
    root, file = env("COPILOT_HOME") or root, "copilot-instructions.md"
  elseif name == "grok" then
    root = env("GROK_HOME") or root
  end
  if not home:match("^/") or not root:match("^/") or root:find("%c") then
    return nil, "expected an absolute Agent configuration directory"
  end
  return root .. "/" .. file, nil, name == "codex" and root .. "/AGENTS.override.md" or nil
end

---@param path? string
---@param reason string
---@return louiselm.profile.Result
local function failed(path, reason)
  return { status = "not delivered", path = path, reason = reason }
end

---Check one native instruction link without opening either file. Only setup
---requests creation. Existing entries are never removed, rewritten or merged.
---@param uv table Libuv filesystem operations.
---@param agent table Validated Agent launch definition.
---@param source? string Absolute path of the private file, nil when disabled.
---@param create boolean Attempt exclusive creation before checking.
---@return louiselm.profile.Result result Includes any refusal and affected path.
function M.check(uv, agent, source, create)
  local path, reason, override = location(agent)
  if not path then
    return failed(nil, reason)
  end
  if not source then
    if uv.fs_readlink(path) then
      return failed(
        path,
        "profile_file is off but this link remains. Check its target with readlink and unlink only the link you recognize"
      )
    end
    return failed(path, "profile_file is off")
  end
  if override then
    local entry, _, code = uv.fs_lstat(override)
    if entry or code ~= "ENOENT" then
      return failed(override, "check this higher-priority Codex override")
    end
  end
  local stat, _, code = uv.fs_stat(source)
  if not stat then
    return failed(path, "cannot access profile_file (" .. code .. ")")
  end
  if
    stat.type ~= "file"
    or stat.size == 0
    or stat.uid ~= uv.getuid()
    or stat.mode % 64 ~= 0
    or not uv.fs_access(source, "R")
  then
    return failed(path, "use a nonempty private file you own and can read (mode 600)")
  end
  if create then
    -- symlink itself arbitrates concurrent writers. EEXIST can also mean
    -- another setup already created exactly the link we need.
    local linked, _, err = uv.fs_symlink(source, path)
    if not linked and err ~= "EEXIST" then
      return failed(path, "cannot create link (" .. err .. "). Check the parent directory")
    end
  end
  local entry, _, err = uv.fs_lstat(path)
  if not entry then
    return failed(path, "cannot find link (" .. err .. ")")
  end
  if entry.type ~= "link" or uv.fs_readlink(path) ~= source then
    return {
      status = "changed by hand",
      path = path,
      reason = "existing entry left untouched. Review it before retrying setup",
    }
  end
  local target = uv.fs_stat(path)
  if not target or target.dev ~= stat.dev or target.ino ~= stat.ino then
    return failed(path, "profile_file disappeared or changed during the check. Retry setup")
  end
  return { status = "delivered", path = path }
end

return M
