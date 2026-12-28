---@diagnostic disable-next-line: undefined-global -- Neovim injects its runtime API.
local nvim = vim
local Path = require("louiselm.permission.path")
local M = {}

---Check the complete argument list shared by permission review and matching.
---@param value unknown Candidate arguments.
---@return boolean valid False for an absent program or invalid argument.
function M.valid_command(value)
  if type(value) ~= "table" or not nvim.islist(value) or #value == 0 then
    return false
  end
  for _, arg in ipairs(value) do
    if type(arg) ~= "string" or arg == "" or arg:find("\0", 1, true) then
      return false
    end
  end
  return value[1]:find("%S") ~= nil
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
    return option ~= "" and option or nil
  end
  if type(option) ~= "table" then
    return nil
  end
  if option.optionId ~= nil and option.option_id ~= nil and option.optionId ~= option.option_id then
    return nil
  end
  local identifier = option.optionId or option.option_id
  return type(identifier) == "string" and identifier ~= "" and identifier or nil
end

---ACP sends back only the ID. Every offered option must have its own exact ID.
---@param options unknown Agent-advertised options.
---@return table<string, unknown>? by_id Original options by ID, or nil for an invalid offer.
---@return string? error_message Safe reason without Agent-provided text.
function M.index_options(options)
  if type(options) ~= "table" or not nvim.islist(options) or #options == 0 then
    return nil, "the Agent did not offer a non-empty list of options"
  end
  local by_id = {}
  for _, option in ipairs(options) do
    local id = option_identifier(option)
    if id == nil then
      return nil, "the Agent did not give each option a valid ID"
    end
    if by_id[id] ~= nil then
      return nil, "the Agent sent duplicate option IDs"
    end
    by_id[id] = option
  end
  return by_id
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

---Validate an ACP answer and classify it for remembered-permission handling.
---Only exact option kinds carry lifetime semantics; labels are never interpreted.
---@param data table ACP permission request parameters.
---@param result unknown Selected or cancelled ACP response.
---@return louiselm.permission.Decision? decision
---@return louiselm.permission.Lifetime? lifetime Nil for once-only or unknown choices.
---@return string? error_message Invalid answer or ambiguous offer.
function M.remembered_choice(data, result)
  local outcome = type(result) == "table" and result.outcome
  if
    type(outcome) == "table"
    and outcome.outcome == "cancelled"
    and outcome.optionId == nil
    and outcome.option_id == nil
  then
    return nil, nil
  end
  local by_id, err = M.index_options(data.options)
  if by_id == nil then
    return nil, nil, err
  end
  local selected = type(outcome) == "table"
    and outcome.outcome == "selected"
    and outcome.optionId ~= nil
    and option_identifier(outcome)
  if not selected or by_id[selected] == nil then
    return nil, nil, "the answer did not identify an offered option"
  end
  return remembered_kind(by_id[selected])
end

---Build a once-only response for a remembered decision or permission policy.
---@param data table ACP permission request parameters.
---@param decision louiselm.permission.Decision Remembered decision.
---@return table? result Nil when the adapter offers no compatible option kind.
function M.remembered_response(data, decision)
  if decision ~= "allow" and decision ~= "deny" or not M.index_options(data.options) then
    return nil
  end
  for _, option in ipairs(data.options) do
    local option_decision, lifetime = remembered_kind(option)
    if option_decision == decision and lifetime == nil then
      return M.select_response(option)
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
  if decision ~= "allow" and decision ~= "deny" or not M.index_options(data.options) then
    return matches
  end
  for _, option in ipairs(data.options) do
    if remembered_kind(option) == decision then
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

local function is_edit(tool_call)
  local kind = lower(tool_call.kind)
  return kind == "edit" or kind == "file_edit" or kind == "write"
end

---Find the single ACP diff, checking all declared edit targets first.
---@param tool_call unknown ACP tool descriptor.
---@param workspace? string Session directory for relative paths.
---@return table? entry Single diff content block, if present.
---@return boolean multiple True when one preview cannot cover the request.
function M.edit_content(tool_call, workspace)
  if type(tool_call) ~= "table" or (tool_call.kind ~= nil and not is_edit(tool_call)) then
    return nil, false
  end
  local path
  local function same_target(candidate)
    if candidate == nil then
      return true
    end
    if type(candidate) ~= "string" then
      return false
    end
    path = path or candidate
    if candidate == path then
      return true
    end
    local resolved = Path.resolve(path, workspace)
    return resolved ~= nil and resolved == Path.resolve(candidate, workspace)
  end
  local raw = input(tool_call)
  if not same_target(raw.path) or not same_target(raw.filePath) or not same_target(raw.file_path) then
    return nil, true
  end
  if type(tool_call.locations) == "table" then
    for _, location in ipairs(tool_call.locations) do
      if type(location) == "table" and not same_target(location.path) then
        return nil, true
      end
    end
  end
  local entry
  if type(tool_call.content) == "table" then
    for _, block in ipairs(tool_call.content) do
      if type(block) == "table" and block.type == "diff" then
        if entry or not same_target(block.path) then
          return nil, true
        end
        entry = block
      end
    end
  end
  if type(raw.diff) == "string" then
    local headers = 0
    for _ in ("\n" .. raw.diff):gmatch("\n%-%-%- [^\n]*\n%+%+%+ ") do
      headers = headers + 1
      if headers > 1 then
        return nil, true
      end
    end
  end
  return entry, false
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

-- Only one command representation and its known metadata define a reusable scope.
local COMMAND_FIELDS = { command = true, argv = true, CommandLine = true }
local COMMAND_METADATA = { cwd = true, description = true, timeout = true }

local function command_scope(tool_call, workspace)
  local typed = M.is_command(tool_call)
  local raw = tool_call.rawInput or tool_call.raw_input
  if not typed and (tool_call.kind ~= nil or type(raw) ~= "table") then
    return nil
  end
  if tool_call.rawInput ~= nil and tool_call.raw_input ~= nil then
    return nil
  end
  if raw == nil then
    raw = tool_call
  elseif type(raw) ~= "table" then
    return nil
  end
  local command = M.command_input(tool_call)
  if not typed and (type(raw.command) ~= "string" or not raw.command:find("%S")) then
    return nil
  end
  if command == nil then
    return nil
  end
  -- Keep supplied malformed commands visible to check() for protocol validation.
  if type(command) ~= "string" and not M.valid_command(command) then
    return { kind = "command", command = command }
  end
  local fields = 0
  for key in pairs(raw) do
    if COMMAND_FIELDS[key] then
      fields = fields + 1
    elseif
      not COMMAND_METADATA[key]
      and not (raw.CommandLine ~= nil and (key == "Cwd" or key == "WaitMsBeforeAsync"))
      and not (raw == tool_call and key == "kind")
    then
      return nil
    end
  end
  if fields ~= 1 or (raw.cwd ~= nil and raw.Cwd ~= nil) then
    return nil
  end
  local cwd = raw.cwd
  if cwd == nil then
    cwd = raw.Cwd
  end
  if cwd ~= nil then
    if type(cwd) ~= "string" or not workspace or cwd == "" then
      return nil
    end
    local resolved = Path.resolve(cwd, workspace)
    if not resolved or resolved ~= Path.resolve(workspace) then
      return nil
    end
  end
  if type(command) == "string" then
    return { kind = "command", command = { command }, shell = true }
  end
  return { kind = "command", command = command }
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
  if is_edit(tool_call) then
    local _, multiple = M.edit_content(tool_call, workspace)
    if multiple then
      return { kind = "unknown" }
    end
    local raw_input = input(tool_call)
    local path = raw_input.path or raw_input.filePath or raw_input.file_path
    if path == nil or path == "" then
      return { kind = "unknown" }
    end
    if workspace and type(path) == "string" then
      path = nvim.fs.abspath(path, { cwd = workspace, plain = true })
    end
    return {
      kind = "file_edit",
      path = path,
      diff = raw_input.diff,
    }
  end
  return command_scope(tool_call, workspace) or { kind = "unknown" }
end

---An automatic decision covers only this operation. Without a matching once-only
---kind, cancel a denial and leave an approval for explicit review.
---@param data table ACP permission request parameters.
---@param decision louiselm.permission.Decision Automatic decision.
---@return table? result Selected option or cancellation. Nil requires review.
function M.response(data, decision)
  local response = M.remembered_response(data, decision)
  if response == nil and decision == "deny" then
    return { outcome = { outcome = "cancelled" } }
  end
  return response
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
  if request.kind == "command" and not M.valid_command(request.command) then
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
