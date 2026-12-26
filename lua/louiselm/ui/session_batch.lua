-- Manifest expansion only: the existing Session controller owns every child.
local Control = require("louiselm.ui.session_control")
local M = {}
local SHARED = {
  task_phase = true,
  agent = true,
  cwd = true,
  options = true,
  timeout_ms = true,
  context = true,
  parent_turn_id = true,
}
local TASK = { comparison = true, id = true, name = true, prompt = true, issue = true, scope = true }

local function fields(value, allowed)
  if type(value) ~= "table" then
    return "must be an object"
  end
  for key in pairs(value) do
    if not allowed[key] then
      return "unknown field " .. tostring(key)
    end
  end
end

---Validate the entire manifest before any RPC or child creation.
---@param manifest unknown Decoded JSON object.
---@return louiselm.SessionControlRequest[]? requests Ordered starts; no claims or new registry.
---@return string? error_message Invalid data, including an invalid later task.
function M.expand(manifest)
  if type(manifest) ~= "table" then
    return nil, "batch must be an object"
  end
  if manifest.require_protection == true then
    return nil, Control.PROTECTION_BLOCKER
  end
  for key in pairs(manifest) do
    if not SHARED[key] and key ~= "tasks" and key ~= "branch" and key ~= "coordination" then
      return nil, "batch has unknown field " .. tostring(key)
    end
  end
  if
    manifest.branch ~= nil
    and (
      type(manifest.branch) ~= "string"
      or #manifest.branch == 0
      or #manifest.branch > 256
      or manifest.branch:find("[%z\r\n]")
    )
  then
    return nil, "branch must be a non-empty single line of at most 256 bytes"
  end
  local coordination = manifest.coordination
  if coordination ~= nil then
    local err = fields(coordination, { acp_session_id = true })
    if err then
      return nil, "batch coordination " .. err
    end
  end
  local tasks = manifest.tasks
  if type(tasks) ~= "table" or #tasks < 1 or #tasks > 16 then
    return nil, "tasks must be a dense array of 1 to 16 entries"
  end
  local count = 0
  for key in pairs(tasks) do
    if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > #tasks then
      return nil, "tasks must be a dense array of 1 to 16 entries"
    end
    count = count + 1
  end
  if count ~= #tasks then
    return nil, "tasks must be a dense array of 1 to 16 entries"
  end
  local requests, seen = {}, {}
  for index, task in ipairs(tasks) do
    local err = fields(task, TASK)
    if err then
      return nil, "task " .. index .. ": " .. err
    end
    if
      task.issue ~= nil
      and (type(task.issue) ~= "string" or #task.issue == 0 or #task.issue > 128 or task.issue:find("[%z\r\n]"))
    then
      return nil, "task " .. index .. ": issue must be a non-empty single line of at most 128 bytes"
    end
    local request =
      { action = "start", comparison = task.comparison, id = task.id, name = task.name, prompt = task.prompt }
    if coordination then
      request.coordination = { acp_session_id = coordination.acp_session_id, issue = task.issue, scope = task.scope }
    elseif task.scope ~= nil then
      return nil, "task " .. index .. ": scope requires coordination"
    end
    for key in pairs(SHARED) do
      request[key] = manifest[key]
    end
    local validation_error = Control.validate(request)
    if validation_error then
      return nil, "task " .. index .. ": " .. validation_error
    end
    if seen[request.id] then
      return nil, "duplicate task id " .. request.id
    end
    seen[request.id] = true
    requests[#requests + 1] = request
  end
  return requests
end

---Validate all recovery requests before sending any of them to the editor.
---@param manifest unknown Decoded JSON object.
---@return louiselm.SessionControlRequest[]? requests
---@return string? error_message
function M.expand_resume(manifest)
  local err = fields(manifest, { sessions = true })
  if err then
    return nil, err
  end
  local sessions = manifest.sessions
  if type(sessions) ~= "table" or #sessions < 1 or #sessions > 16 then
    return nil, "sessions must be a dense array of 1 to 16 entries"
  end
  local count = 0
  for key in pairs(sessions) do
    if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > #sessions then
      return nil, "sessions must be a dense array of 1 to 16 entries"
    end
    count = count + 1
  end
  if count ~= #sessions then
    return nil, "sessions must be a dense array of 1 to 16 entries"
  end
  local requests, seen = {}, {}
  for index, value in ipairs(sessions) do
    local field_error =
      fields(value, { id = true, agent = true, acp_session_id = true, cwd = true, resume_mode = true })
    if field_error then
      return nil, "session " .. index .. ": " .. field_error
    end
    local request = {
      action = "resume",
      id = value.id,
      agent = value.agent,
      acp_session_id = value.acp_session_id,
      cwd = value.cwd,
      resume_mode = value.resume_mode,
    }
    local validation_error = Control.validate(request)
    if validation_error then
      return nil, "session " .. index .. ": " .. validation_error
    end
    if seen[request.id] then
      return nil, "duplicate session operation id " .. request.id
    end
    seen[request.id] = true
    requests[#requests + 1] = request
  end
  return requests
end

return M
