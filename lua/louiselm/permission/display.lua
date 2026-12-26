---Display facts from the current permission only. Never consult tool history.
---@diagnostic disable-next-line: undefined-global -- Neovim supplies the JSON encoder.
local nvim = vim
local Gates = require("louiselm.permission.gates")
local M = {}

---Read the arguments this request asks to run. Claude and Codex omit the tool
---kind and send one shell string. This also shows strings that policy leaves unknown.
---@param data table Permission event.
---@return unknown argv Unvalidated arguments, absent without a command.
function M.argv(data)
  local operation = data.operation
  if type(operation) == "table" and operation.kind == "command" then
    return operation.command
  end
  local command = Gates.command_input(data.toolCall or data.tool_call)
  return type(command) == "string" and { command } or command
end

---Encode the normalized argv without shell interpretation or loss of boundaries.
---@param data table Permission event.
---@return string? text Absent for missing or invalid arguments.
function M.command(data)
  local argv = M.argv(data)
  if type(argv) ~= "table" or not nvim.islist(argv) or #argv == 0 then
    return nil
  end
  for _, arg in ipairs(argv) do
    if type(arg) ~= "string" or arg == "" or arg:find("\0", 1, true) then
      return nil
    end
  end
  if not argv[1]:find("%S") then
    return nil
  end
  return nvim.json.encode(argv)
end

---Read the Agent's explanation from the supported metadata version.
---@param data table Permission event.
---@return string? text No explanation if not supplied.
---@return boolean invalid A supplied explanation could not be displayed.
function M.reason(data)
  local meta = type(data._meta) == "table" and data._meta or {}
  local jetbrains = type(meta.jetbrains) == "table" and meta.jetbrains or {}
  local air = type(jetbrains.air) == "table" and jetbrains.air or {}
  local permission = type(air.permission) == "table" and air.permission or {}
  if air.version == 1 and permission.version == 1 then
    local text = permission.description
    if type(text) == "string" and text:find("%S") then
      return text, false
    end
    return nil, text ~= nil
  end
  return nil, false
end

return M
