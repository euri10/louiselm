---@diagnostic disable-next-line: undefined-global -- Neovim injects its runtime API.
local nvim = vim
local M = {}

local function is_dense_string_array(value)
  if type(value) ~= "table" then
    return false
  end
  local length = 0
  while value[length + 1] ~= nil do
    if type(value[length + 1]) ~= "string" or value[length + 1] == "" then
      return false
    end
    length = length + 1
  end
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 or key > length then
      return false
    end
  end
  return true
end

local function validate_policy(policy)
  if type(policy) ~= "table" or type(policy.evaluate) ~= "function" then
    return nil, "permission policy must provide an evaluate function"
  end
  return true
end

local function evaluate(policy, request)
  local valid, policy_error = validate_policy(policy)
  if not valid then
    return nil, policy_error
  end
  local call_ok, decision, evaluation_error = pcall(policy.evaluate, policy, request)
  if not call_ok then
    return nil, tostring(decision)
  end
  if decision ~= "allow" and decision ~= "deny" and decision ~= "ask" then
    return nil, "permission policy returned an invalid decision"
  end
  return decision, evaluation_error
end

local function lower(value)
  return string.lower(tostring(value))
end

local function option_identifier(option)
  if type(option) == "string" then
    return option, lower(option)
  end
  if type(option) ~= "table" then
    return nil, ""
  end
  local identifier = option.optionId or option.option_id
  local label = option.kind or option.name or identifier
  if type(identifier) ~= "string" or identifier == "" then
    return nil, lower(label)
  end
  return identifier, lower(label)
end

---@param option unknown
---@return louiselm.permission.Decision? decision
---@return louiselm.permission.Lifetime? lifetime
local function remembered_kind(option)
  if type(option) ~= "table" or type(option.kind) ~= "string" then
    return nil, nil
  end
  local kinds = {
    allow_once = { "allow", nil },
    reject_once = { "deny", nil },
    deny_once = { "deny", nil },
    allow_session = { "allow", "session" },
    reject_session = { "deny", "session" },
    deny_session = { "deny", "session" },
    allow_always = { "allow", "always" },
    reject_always = { "deny", "always" },
    deny_always = { "deny", "always" },
  }
  local mapped = kinds[option.kind]
  if mapped == nil then
    return nil, nil
  end
  return mapped[1], mapped[2]
end

---Classify a selected ACP option for remembered-permission handling.
---Only exact option kinds carry lifetime semantics; labels are never interpreted.
---@param data table ACP permission request parameters.
---@param result unknown Selected ACP response.
---@return louiselm.permission.Decision? decision
---@return louiselm.permission.Lifetime? lifetime Nil for once-only or unknown choices.
function M.remembered_choice(data, result)
  if type(result) ~= "table" or type(result.outcome) ~= "table" or result.outcome.outcome ~= "selected" then
    return nil, nil
  end
  local selected = result.outcome.optionId
  if type(selected) ~= "string" or type(data.options) ~= "table" then
    return nil, nil
  end
  for _, option in ipairs(data.options) do
    local identifier = option_identifier(option)
    if identifier == selected then
      return remembered_kind(option)
    end
  end
  return nil, nil
end

---Build an automatic response for a remembered decision using an exact once-only ACP option kind.
---@param data table ACP permission request parameters.
---@param decision louiselm.permission.Decision Remembered decision.
---@return table? result Nil when the adapter offers no compatible option kind.
function M.remembered_response(data, decision)
  if decision ~= "allow" and decision ~= "deny" or type(data.options) ~= "table" then
    return nil
  end
  for _, option in ipairs(data.options) do
    local identifier = option_identifier(option)
    local option_decision, lifetime = remembered_kind(option)
    if identifier ~= nil and option_decision == decision and lifetime == nil then
      return { outcome = { outcome = "selected", optionId = identifier } }
    end
  end
  return nil
end

---Return agent options whose exact kind represents one decision.
---@param data table ACP permission request parameters.
---@param decision louiselm.permission.Decision Requested decision.
---@return unknown[] options Empty when no typed option matches.
function M.decision_options(data, decision)
  local matches = {}
  if decision ~= "allow" and decision ~= "deny" or type(data.options) ~= "table" then
    return matches
  end
  for _, option in ipairs(data.options) do
    local identifier = option_identifier(option)
    local option_decision = remembered_kind(option)
    if identifier ~= nil and option_decision == decision then
      matches[#matches + 1] = option
    end
  end
  return matches
end

---Build a selected ACP response for one advertised option.
---@param option unknown Agent-advertised option.
---@return table? result Nil when the option has no identifier.
function M.select_response(option)
  local identifier = option_identifier(option)
  if identifier == nil then
    return nil
  end
  return { outcome = { outcome = "selected", optionId = identifier } }
end

---Identify command requests even when their arguments are missing.
---@param tool_call unknown ACP tool descriptor.
---@return boolean command
function M.is_command(tool_call)
  local kind = type(tool_call) == "table" and lower(tool_call.kind)
  return kind == "command" or kind == "execute" or kind == "shell"
end

local function input(tool_call)
  local raw = tool_call.rawInput or tool_call.raw_input
  return type(raw) == "table" and raw or tool_call
end

---Read only this tool's arguments, even if its kind is missing or unfamiliar.
---@param tool_call unknown ACP tool descriptor.
---@return unknown command
function M.command_input(tool_call)
  if type(tool_call) ~= "table" then
    return nil
  end
  local raw_input = input(tool_call)
  if raw_input.command ~= nil then
    return raw_input.command
  end
  if raw_input.argv ~= nil then
    return raw_input.argv
  end
  return raw_input.CommandLine
end

-- Fields that Claude and Codex send beside a shell string without a tool kind
-- (December 2026). Any other field, such as a sandbox override, can change what
-- the same text does, so the request stays askable.
local UNTYPED_COMMAND_FIELDS = { command = true, cwd = true, description = true, timeout = true }

---Read a whole shell string from a request that names no tool kind.
---@param tool_call table ACP tool descriptor.
---@param workspace? string Session directory that saved command rules belong to.
---@return string? command Absent when the request may mean something else.
local function untyped_command(tool_call, workspace)
  local raw = tool_call.rawInput or tool_call.raw_input
  if tool_call.kind ~= nil or type(raw) ~= "table" then
    return nil
  end
  for key in pairs(raw) do
    if not UNTYPED_COMMAND_FIELDS[key] then
      return nil
    end
  end
  if type(raw.command) ~= "string" or not raw.command:find("%S") then
    return nil
  end
  if raw.cwd ~= nil then
    if type(raw.cwd) ~= "string" or workspace == nil then
      return nil
    end
    if nvim.fs.normalize(raw.cwd) ~= nvim.fs.normalize(workspace) then
      return nil
    end
  end
  return raw.command
end

---Extract a gate operation from an ACP permission payload.
---@param data table ACP permission request parameters.
---@param workspace? string Session directory; a command that names another directory stays askable.
---@return louiselm.permission.Request request Normalized operation; unknown operations remain askable.
function M.from_acp(data, workspace)
  local tool_call = data.toolCall or data.tool_call
  if type(tool_call) ~= "table" then
    return { kind = "unknown" }
  end
  local kind = lower(tool_call.kind)
  if kind == "edit" or kind == "file_edit" or kind == "write" then
    local raw_input = input(tool_call)
    local path = raw_input.path or raw_input.filePath or raw_input.file_path
    if path == nil or path == "" then
      return { kind = "unknown" }
    end
    return {
      kind = "file_edit",
      path = path,
      diff = raw_input.diff,
    }
  end
  if M.is_command(tool_call) then
    local command = M.command_input(tool_call)
    -- ACP execute also covers MCP calls without shell argv. Keep them askable,
    -- but leave explicitly malformed commands for check() to reject.
    if command == nil then
      return { kind = "unknown" }
    end
    if type(command) == "string" then
      command = { command }
    end
    return { kind = "command", command = command }
  end
  local untyped = untyped_command(tool_call, workspace)
  if untyped ~= nil then
    return { kind = "command", command = { untyped } }
  end
  return { kind = "unknown" }
end

---Build the standard ACP result for an automatic permission decision.
---@param data table ACP permission request parameters.
---@param decision louiselm.permission.Decision Automatic decision.
---@return table? result Result when a matching ACP option exists.
function M.response(data, decision)
  if decision == "ask" then
    return nil
  end
  if decision == "deny" and type(data.options) ~= "table" then
    return { outcome = { outcome = "cancelled" } }
  end
  if type(data.options) ~= "table" then
    return nil
  end
  local wanted = decision == "allow" and { "allow", "approve", "yes" } or { "deny", "reject", "no", "cancel" }
  for _, option in ipairs(data.options) do
    local identifier, label = option_identifier(option)
    if identifier ~= nil then
      for _, word in ipairs(wanted) do
        if label:find(word, 1, true) ~= nil then
          return { outcome = { outcome = "selected", optionId = identifier } }
        end
      end
    end
  end
  if decision == "deny" then
    return { outcome = { outcome = "cancelled" } }
  end
  return nil
end

---Evaluate a normalized permission request.
---@param policy louiselm.permission.Policy Policy to apply.
---@param request louiselm.permission.Request Operation to gate.
---@return louiselm.permission.Decision? decision Decision, or nil on invalid input.
---@return string? error_message Validation or policy error.
function M.check(policy, request)
  if type(request) ~= "table" then
    return nil, "permission request must be a table"
  end
  if request.kind ~= "file_edit" and request.kind ~= "command" and request.kind ~= "unknown" then
    return nil, "permission request kind must be file_edit, command, or unknown"
  end
  if request.kind == "file_edit" and (type(request.path) ~= "string" or request.path == "") then
    return nil, "permission file edit must have a non-empty path"
  end
  if request.kind == "command" and not is_dense_string_array(request.command) then
    return nil, "permission command must be a dense array of strings"
  end
  return evaluate(policy, request)
end

---Gate one file edit.
---@param policy louiselm.permission.Policy Policy to apply.
---@param path string File path.
---@param diff? string Proposed diff, if available.
---@return louiselm.permission.Decision? decision Decision, or nil on invalid input.
---@return string? error_message Validation or policy error.
function M.file_edit(policy, path, diff)
  if type(diff) ~= "nil" and type(diff) ~= "string" then
    return nil, "permission file edit diff must be a string"
  end
  return M.check(policy, { kind = "file_edit", path = path, diff = diff })
end

---Gate one command without invoking a shell.
---@param policy louiselm.permission.Policy Policy to apply.
---@param command unknown Command argv.
---@return louiselm.permission.Decision? decision Decision, or nil on invalid input.
---@return string? error_message Validation or policy error.
function M.command(policy, command)
  return M.check(policy, { kind = "command", command = command })
end

return M
