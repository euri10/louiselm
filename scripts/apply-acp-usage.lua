-- Explicit headless apply consumer; never selects a destination or sources.
---@diagnostic disable-next-line: undefined-global -- Neovim owns this process.
local nvim = vim
local import = require("louiselm.session.usage_import")
local withdraw = nvim.env.LOUISELM_USAGE_APPLY_MODE == "withdraw"
local selection = nvim.env.LOUISELM_USAGE_APPLY_SELECTION or ""
if not withdraw then
  local ok, decoded = pcall(nvim.json.decode, selection)
  if not ok then
    io.stderr:write("Invalid selection JSON\n")
    nvim.cmd("cquit 2")
    return
  end
  selection = decoded
end
local ok, declaration = pcall(nvim.json.decode, nvim.env.LOUISELM_USAGE_APPLY_DECLARATION or "")
if not ok then
  io.stderr:write("Invalid declaration or withdrawal JSON\n")
  nvim.cmd("cquit 2")
  return
end

local store, store_error = require("louiselm.session.recording").new(
  nvim.env.LOUISELM_USAGE_APPLY_DIRECTORY or "",
  function() end
)
if not store then
  io.stderr:write((store_error and store_error.message or "Invalid import store") .. "\n")
  nvim.cmd("cquit 2")
  return
end
local function finish(report, err)
  if err then
    io.stderr:write(err.message .. "\n")
    nvim.cmd("cquit 2")
    return
  end
  io.stdout:write(nvim.json.encode(report) .. "\n")
  nvim.cmd("qa!")
end
if withdraw then
  import.withdraw(store, selection, declaration, finish)
else
  import.apply(store, selection, declaration, finish)
end
