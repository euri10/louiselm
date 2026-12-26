---Bounded Session discovery from the live registries owned by a controller.
---@diagnostic disable-next-line: undefined-global -- Neovim owns the event loop and filesystem.
local nvim = vim
local Scope = require("louiselm.phone_control.scope")
local M = {}
local LABEL_LIMIT = 512
local ID_LIMIT = 8192
local MAX_LINE = 262144
local statuses = {
  starting = true,
  ready = true,
  admitting = true,
  configuring = true,
  preparing = true,
  prompting = true,
  running = true,
  waiting_permission = true,
  cancelling = true,
  disposing = true,
  error = true,
}

local function label(value, limit)
  limit = limit or LABEL_LIMIT
  if type(value) ~= "string" then
    return nil
  end
  local index = 1
  while index <= #value and index <= limit do
    local first = value:byte(index)
    local width = first < 128 and 1
      or (first >= 194 and first <= 223 and 2)
      or (first >= 224 and first <= 239 and 3)
      or (first >= 240 and first <= 244 and 4)
    if first == 0 or not width or index + width - 1 > #value then
      return nil
    end
    if index + width - 1 > limit then
      return value:sub(1, index - 1), true
    end
    for offset = 1, width - 1 do
      local byte = value:byte(index + offset)
      if
        byte < 128
        or byte > 191
        or (offset == 1 and ((first == 224 and byte < 160) or (first == 237 and byte > 159)))
        or (offset == 1 and ((first == 240 and byte < 144) or (first == 244 and byte > 143)))
      then
        return nil
      end
    end
    index = index + width
  end
  return value:sub(1, index - 1), index <= #value
end

---Read configured Agent names in the verified grant, independent of Sessions.
---@param controller table Exact controller and configured Agent names.
---@param grant table Verified local grant.
---@param request table Verified selection request.
---@param callback fun(result: table) Closed response or refusal.
function M.agents(controller, grant, request, callback)
  local agents = {}
  if type(grant.agents) ~= "table" or #grant.agents > 50 then
    callback({ v = 1, type = "error", code = "unavailable" })
    return
  end
  for _, name in ipairs(grant.agents) do
    if controller.agents[name] then
      local valid, shortened = label(name)
      if valid == nil or shortened or valid == "" then
        callback({ v = 1, type = "error", code = "unavailable" })
        return
      end
      agents[#agents + 1] = name
    end
  end
  table.sort(agents)
  callback({
    v = 1,
    type = "selection_agents",
    controller_id = controller.controller_id,
    operation_id = request.operation_id,
    agents = agents,
  })
end

---Return a full authorized path only when the discovery label is too short.
---@param canonical string Canonical authorized working directory.
---@return string? path
function M.long_project_path(canonical)
  if #canonical > LABEL_LIMIT and #canonical <= ID_LIMIT then
    local path = label(canonical, ID_LIMIT)
    return path
  end
end

local function copy_id(state)
  local acp = state.acp_session_id
  if type(acp) ~= "string" or acp == "" or #state.agent + 1 + #acp > ID_LIMIT then
    return nil
  end
  local id = label(state.agent .. "/" .. acp, ID_LIMIT)
  return id
end

---@class louiselm.phone_control.SessionSummary
---@field subject_id string
---@field name string
---@field agent string
---@field project string
---@field status louiselm.session.Status
---@field truncated boolean
---@field name_truncated boolean
---@field local_id? string Editor-local name such as session-5. A label, never an identity.
---@field session_id? string
---@field unread_turn_id? string
---@field failure? "error"|"usage_limit"|"warning"
---@field failure_resets_at? integer Unix seconds when a confirmed usage limit resets.

---Name a Session failure for the phone list and Session page. Only a confirmed
---limit is a usage limit. A warning about one keeps its severity.
---@param failure? table Typed Session failure.
---@return "error"|"usage_limit"|"warning"|nil kind
function M.failure_kind(failure)
  if not failure then
    return nil
  end
  return failure.severity == "error" and failure.category == "limit" and "usage_limit" or failure.severity
end

---Whole Unix seconds when a confirmed limit resets. The service refuses a page
---with any other value, so leave out what it cannot show.
---@param failure? table Typed Session failure.
---@return integer? seconds
function M.failure_reset(failure)
  local seconds = M.failure_kind(failure) == "usage_limit" and failure and failure.resets_at
  if type(seconds) ~= "number" or not (seconds > 0 and seconds <= 253402300799) then
    return nil
  end
  return math.ceil(seconds)
end

---@return louiselm.phone_control.SessionSummary?
local function summary(id, state, canonical)
  local name, name_short = label(state.temporary and "Temporary (no Resume) · " .. state.name or state.name)
  local agent, agent_short = label(state.agent)
  local project, project_short = label(canonical)
  if not name or not agent or agent == "" or not project or not statuses[state.status] then
    return nil
  end
  local unread = state.unread_turn_id
  if
    unread ~= nil
    and (
      type(unread) ~= "string"
      or #unread ~= 32
      or not unread:match("^[0-9a-f]+$")
      or unread == string.rep("0", 32)
      or state.status == "disposing"
    )
  then
    return nil
  end
  local failure = state.session_failure
  if failure ~= nil and failure.severity ~= "error" and failure.severity ~= "warning" then
    return nil
  end
  return {
    subject_id = id,
    name = name,
    agent = agent,
    project = project,
    status = state.status,
    truncated = name_short or agent_short or project_short,
    name_truncated = name_short,
    local_id = type(state.id) == "string" and state.id:match("^session%-[1-9]%d?%d?%d?%d?%d?$") or nil,
    session_id = not agent_short and copy_id(state) or nil,
    unread_turn_id = unread,
    failure = M.failure_kind(failure),
    failure_resets_at = M.failure_reset(failure),
  }
end

---Forget the published list once a card changes, so a value that changes back
---still advances the revision. Ignore events that leave the card alone. A
---running Agent emits state_changed for every tool call, and advancing on each
---one would restart the phone's scan forever.
---@param controller table Owning controller.
---@param session table Session that emitted the event.
---@param id string Subject ID of that Session.
function M.observe(controller, session, id)
  local entry = controller.list_snapshot and controller.list_snapshot[id]
  if not entry then
    return
  end
  -- Runs often, so read the fields in place instead of copying the whole state.
  local state = setmetatable({ acp_session_id = session.acp_session_id }, { __index = session.state })
  if state.working_dir ~= entry.directory or not nvim.deep_equal(summary(id, state, entry.canonical), entry.row) then
    controller.list_snapshot = nil
  end
end

-- Re-read the complete registry after filesystem work. A change before or
-- beyond this cursor must also invalidate the phone's multi-page scan.
local function candidates(controller, grant)
  local scope, states, hidden = {}, {}, 0
  for session, subject in pairs(controller.sessions) do
    local id = subject.id
    local state = session:inspect()
    if
      id
      and controller.subjects[id] == subject
      and session.owner:get_session(state.id) == session
      and state.status ~= "disposed"
    then
      if Scope.contains(grant.agents, state.agent) then
        scope[id] = { agent = state.agent, directory = state.working_dir }
        states[id] = state
      else
        hidden = hidden + 1
      end
    end
  end
  return scope, states, hidden
end

---@class louiselm.phone_control.SessionList
---@field v 3
---@field type "session_list"
---@field controller_id string
---@field operation_id string
---@field list_revision integer
---@field unchecked boolean
---@field hidden_count integer
---@field sessions louiselm.phone_control.SessionSummary[]
---@field next_after string

---@return louiselm.phone_control.SessionList
local function page(controller, request, snapshot, unchecked, hidden)
  if
    hidden ~= controller.list_hidden_count
    or unchecked ~= controller.list_unchecked
    or not nvim.deep_equal(controller.list_snapshot, snapshot)
  then
    controller.list_hidden_count = hidden
    controller.list_unchecked = unchecked
    controller.list_revision = controller.list_revision + 1
    controller.list_snapshot = snapshot
  end
  local after = request.payload:sub(1, 32)
  local limit = tonumber(request.payload:sub(33, 34), 16)
  local rows = {}
  ---@type louiselm.phone_control.SessionList
  local result = {
    v = 3,
    type = "session_list",
    controller_id = controller.controller_id,
    operation_id = request.operation_id,
    list_revision = controller.list_revision,
    unchecked = unchecked,
    hidden_count = hidden,
    sessions = rows,
    next_after = "",
  }
  -- Reserve the continuation cursor and newline, including JSON escaping.
  local bytes = #nvim.json.encode(result) + 32 + 1
  local ids = nvim.tbl_keys(snapshot)
  table.sort(ids)
  for _, id in ipairs(ids) do
    if id > after then
      local row = snapshot[id].row
      bytes = bytes + #nvim.json.encode(row) + 1
      if #rows == limit or bytes > MAX_LINE then
        result.next_after = rows[#rows].subject_id
        break
      end
      rows[#rows + 1] = nvim.deepcopy(row)
    end
  end
  return result
end

---List scoped live Sessions; filesystem resolution and completion are asynchronous.
---@param controller table Owning controller and its tracked Session incarnations.
---@param grant table Verified local grant.
---@param request table Verified list request.
---@param callback fun(result: table) Closed response or refusal.
function M.list(controller, grant, request, callback)
  local scope = candidates(controller, grant)
  local paths, canonical = {}, {}
  local function fail(code)
    callback({ v = 1, type = "error", code = code })
  end
  for _, target in pairs(scope) do
    local directory = target.directory
    if type(directory) ~= "string" or directory == "" then
      fail("unavailable")
      return
    end
    paths[directory] = true
  end
  local function resolve()
    if controller.controller_id ~= request.controller_id then
      return fail("stale_subject")
    end
    local directory = next(paths)
    if directory then
      paths[directory] = nil
      local started, cause = nvim.uv.fs_realpath(directory, function(err, path)
        nvim.schedule(function()
          if not err and path then
            canonical[directory] = path
          end
          resolve()
        end)
      end)
      if not started then
        controller.last_error = { code = "unavailable", cause = cause }
        fail("unavailable")
      end
      return
    end
    local current, states, hidden = candidates(controller, grant)
    if not nvim.deep_equal(scope, current) then
      return fail("stale_subject")
    end
    local snapshot, unchecked = {}, false
    for id, target in pairs(current) do
      local path = canonical[target.directory]
      if not path then
        unchecked = true
      elseif not Scope.within_project(grant.projects, path) then
        hidden = hidden + 1
      else
        local row = summary(id, states[id], path)
        if not row then
          return fail("unavailable")
        end
        snapshot[id] = { row = row, directory = target.directory, canonical = path }
      end
    end
    if hidden > 65535 then
      return fail("unavailable")
    end
    callback(page(controller, request, snapshot, unchecked, hidden))
  end
  resolve()
end

return M
