local Catalog = require("louiselm.ui.context.catalog")
local Comparison = require("louiselm.routing.comparison")
local Coordination = require("louiselm.ui.coordination")
local Delegation = require("louiselm.agent.delegation")
local Phase = require("louiselm.routing.phase")
local Draft = require("louiselm.ui.chat.draft")
local ResumePermissions = require("louiselm.session.resume_permissions")
---@diagnostic disable-next-line: undefined-global -- Neovim owns this controller.
local nvim = vim

---@class louiselm.ui.SessionControlOperation
---@field group? louiselm.ui.SessionControlOperation[] Ordered members of one pending or decided assignment review.
---@field appointment? louiselm.ui.Appointment
---@field generation? integer Appointment revision.
---@field outstanding? string Pending or dispatching follow-up key.
---@field proof? louiselm.ui.CoordinatorProof
---@field evidence? table
---@field previous_count? integer
---@field conflict? string
---@field created_ns? number
---@field launch? louiselm.ui.SessionControlOperation
---@field request louiselm.SessionControlRequest Owned exact retry input.
---@field enrolled? boolean Count this reservation toward the spacing limit.
---@field defaults? louiselm.agent.DelegationDefaults
---@field applied? louiselm.agent.LaunchChoice[]
---@field snapshot louiselm.SessionControlSnapshot
---@field session? louiselm.session.Session
---@field detach? fun() Release an untouched background view after disposing its Session.
---@field timer? {stop: fun(self: table), close: fun(self: table), is_closing: fun(self: table): boolean}
---@field unsubscribe? fun()
---@field terminal boolean
---@field finishing? boolean Waiting for Session cleanup before publishing a terminal phase.
---@field subject? string Exact Session incarnation, retained without owning the Session.
---@field sequence integer
---@field last_kind? "output"|"tool_update"|"tool_finish"
---@field last_ns? number
---@field output string Bounded assistant text, never included by default.
---@field truncated boolean
---@field cancel_requested? boolean Cancellation was requested by the operation owner.
---@field peer_reply? boolean
---@field report? louiselm.ui.ReportHooks
---@field completion_received? boolean Peer completion arrived; scheduled settlement must win a later cancel.
---@field completion_error? string Completion error waiting for cancellation admission settlement.
---@field admission_result? string Peer settlement observed before scheduled delivery.

---@class louiselm.ui.SessionControl
---@field coordinate fun(self: louiselm.ui.SessionControl, target: string, action: string, coordinator?: louiselm.session.Session, issue?: string, scope?: string): boolean?, string?
---@field assign fun(self: louiselm.ui.SessionControl, rows: louiselm.SessionControlRequest[]): louiselm.SessionControlSnapshot[]?, string?
---@field review_assignment fun(self: louiselm.ui.SessionControl, id?: string): louiselm.ui.AssignmentReview?, string?
---@field review fun(self: louiselm.ui.SessionControl, id: string): louiselm.ui.FollowupReview?, string?
---@field agents table Configured Agent settings.
---@field show_launch? fun(snapshot: louiselm.SessionControlSnapshot)
---@field api louiselm.session.Api
---@field attach fun(session: louiselm.session.Session): integer?, string?, (fun())?
---@field operations table<string, louiselm.ui.SessionControlOperation>
---@field count integer
---@field disposed boolean
---@field skill_paths string[] Configured Skill roots resolved in each child workspace.
---@field resumed? fun(acp_session_id: string) Mark a successfully loaded Session resumed.
---@field request fun(self: louiselm.ui.SessionControl, request: unknown, report?: louiselm.ui.ReportHooks): louiselm.SessionControlSnapshot?, string?
---@field knows fun(self: louiselm.ui.SessionControl, id: string): boolean
---@field dispose fun(self: louiselm.ui.SessionControl)

local M = {}
-- An RPC request queued behind a busy editor still runs after its client has
-- gone, so "no record" means "not received yet", never "lost". Exact repeats
-- reuse the record, which makes resending the only safe recovery (louiselm-ungwb).
M.NOT_RECEIVED =
  "no operation with this id has reached this editor; only retry identical starts or resumes in the original editor; never replay an uncertain follow-up"
M.REREGISTERED = "Session controls were registered again; this child stopped with its previous owner"
M.PROTECTION_BLOCKER =
  "Protected delegation is unavailable over shared editor RPC. Ordinary coordination trusts the desktop and declared Session ID. Do not retry as an ordinary launch."
local Control = {}
Control.__index = Control
local START_FIELDS = {
  action = true,
  coordination = true,
  id = true,
  agent = true,
  cwd = true,
  name = true,
  prompt = true,
  context = true,
  options = true,
  task_phase = true,
  comparison = true,
  parent_turn_id = true,
  timeout_ms = true,
}
local ACTIVE = {
  admitting = true,
  preparing = true,
  prompting = true,
  running = true,
  waiting_permission = true,
  cancelling = true,
}

local function fields(value, allowed, label)
  if type(value) ~= "table" then
    return label .. " must be an object"
  end
  for key in pairs(value) do
    if not allowed[key] then
      return label .. " has unknown field " .. tostring(key)
    end
  end
end

local function text(value, maximum)
  return type(value) == "string" and #value > 0 and #value <= maximum and not value:find("%z")
end

local function array(value, limit, label)
  if type(value) ~= "table" then
    return label .. " must be an array"
  end
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
      return label .. " must be a dense array"
    end
    count = count + 1
  end
  if count > limit then
    return label .. " must be dense with at most " .. limit .. " entries"
  end
  for index = 1, count do
    if value[index] == nil then
      return label .. " must be a dense array"
    end
  end
end

local function valid_coordinator_id(id)
  return text(id, 1024) and id:find("%S") and not id:find("[\r\n]")
end

---Validate the untouched request before constructing owners or reserving keys.
---@param value unknown Decoded external request.
---@return string? error_message
function M.validate(value)
  if type(value) ~= "table" then
    return "request must be an object"
  end
  if value.action == "start" and value.require_protection == true then
    return M.PROTECTION_BLOCKER
  end
  if value.action == "discover" then
    if value.comparison_prices == true then
      return fields(value, { action = true, comparison_prices = true }, "request")
    end
    local err = fields(value, { action = true, agent = true, session_id = true, option_id = true }, "request")
    if err then
      return err
    end
    for _, key in ipairs({ "agent", "session_id", "option_id" }) do
      if value[key] ~= nil and not text(value[key], 128) then
        return key .. " must be a non-empty string of at most 128 bytes"
      end
    end
    if value.session_id and not value.agent then
      return "session_id requires agent"
    end
    if value.option_id and not value.session_id then
      return "option_id requires session_id"
    end
    return
  end
  if
    value.action ~= "start"
    and value.action ~= "followup"
    and value.action ~= "withdraw"
    and value.action ~= "resume"
    and value.action ~= "inspect"
    and value.action ~= "cancel"
  then
    return "action must be start, followup, withdraw, resume, inspect, cancel or discover"
  end
  local allowed = value.action == "start" and START_FIELDS
    or value.action == "followup" and {
      action = true,
      id = true,
      acp_session_id = true,
      target = true,
      if_revision = true,
      prompt = true,
      context = true,
    }
    or value.action == "withdraw" and { action = true, id = true, acp_session_id = true }
    or value.action == "resume" and {
      action = true,
      id = true,
      agent = true,
      acp_session_id = true,
      cwd = true,
      resume_mode = true,
    }
    or { action = true, id = true, result = value.action == "inspect" }
  local err = fields(value, allowed, "request")
  if err then
    return err
  end
  if not text(value.id, 128) then
    return "id must be a non-empty string of at most 128 bytes"
  end
  if value.result ~= nil and type(value.result) ~= "boolean" then
    return "result must be boolean"
  end
  if value.action == "resume" then
    if not text(value.agent, 128) then
      return "agent must be a configured Agent name"
    end
    if not text(value.acp_session_id, 1024) then
      return "acp_session_id must be a non-empty Session identity"
    end
    if value.cwd ~= nil and (not text(value.cwd, 4096) or value.cwd:sub(1, 1) ~= "/") then
      return "cwd must be an absolute directory"
    end
    if value.resume_mode ~= nil and not ResumePermissions.valid_mode(value.resume_mode) then
      return "resume_mode must be a valid explicit mode"
    end
    return
  end
  if value.action == "followup" or value.action == "withdraw" then
    local id = value.acp_session_id
    if not valid_coordinator_id(id) then
      return "coordination requires a live ACP session id"
    end
    if value.action == "withdraw" then
      return
    end
    if not text(value.target, 128) or not text(value.if_revision, 128) or value.id == value.target then
      return "followup requires a distinct launch target and live revision"
    end
  elseif value.action == "start" then
    if value.task_phase ~= nil and not Phase.is_canonical(value.task_phase) then
      return "task_phase must be one of " .. table.concat(Phase.canonical(), ", ")
    end
    if value.comparison ~= nil then
      local test = value.comparison
      err = fields(test, { task = true, check = true, kind = true, retry_of = true }, "comparison")
      if err then
        return err
      end
      if value.task_phase ~= "implementation" or test.kind ~= "tested_coding" then
        return "comparison requires implementation and tested_coding"
      end
      for _, key in ipairs({ "task", "check" }) do
        if not text(test[key], 128) or not test[key]:match("^[%w_.:/%-]+$") then
          return "comparison requires a compact " .. key .. " ID"
        end
      end
      if test.retry_of ~= nil and (not text(test.retry_of, 128) or test.retry_of == value.id) then
        return "comparison retry_of requires a distinct failed operation ID"
      end
    end
    local assignment = value.coordination
    if assignment ~= nil then
      err = fields(assignment, { acp_session_id = true, issue = true, scope = true }, "coordination")
      if err then
        return err
      end
      local id = assignment.acp_session_id
      if not valid_coordinator_id(id) then
        return "coordination requires a live ACP session id"
      end
      if not text(assignment.issue, 128) or not assignment.issue:find("%S") or assignment.issue:find("[\r\n]") then
        return "coordination requires a single-line issue of at most 128 bytes"
      end
      if not text(assignment.scope, 65536) or not assignment.scope:find("%S") then
        return "coordination requires a scope of at most 65536 bytes"
      end
    end
    if not text(value.agent, 128) then
      return "agent must be a configured Agent name"
    end
    if not text(value.cwd, 4096) or value.cwd:sub(1, 1) ~= "/" then
      return "cwd must be an absolute directory"
    end
  else
    return
  end
  if not text(value.prompt, 65536) or not value.prompt:find("%S") then
    return "prompt must contain text, at most 65536 bytes"
  end
  if value.name ~= nil and (not text(value.name, 256) or value.name:find("[\r\n]")) then
    return "name must be a non-empty single line, at most 256 bytes"
  end
  if value.parent_turn_id ~= nil and not text(value.parent_turn_id, 128) then
    return "parent_turn_id must be a non-empty turn identity"
  end
  if
    value.timeout_ms ~= nil
    and value.timeout_ms ~= false
    and (
      type(value.timeout_ms) ~= "number"
      or value.timeout_ms % 1 ~= 0
      or value.timeout_ms < 1
      or value.timeout_ms > 3600000
    )
  then
    return "timeout_ms must be false (no deadline) or an integer from 1 to 3600000"
  end
  local seen = {}
  if value.options ~= nil then
    err = array(value.options, 32, "options")
    if err then
      return err
    end
    for _, option in ipairs(value.options) do
      err = fields(option, { id = true, value = true }, "option")
      if err then
        return err
      end
      if not text(option.id, 128) or not (type(option.value) == "boolean" or text(option.value, 256)) then
        return "option requires id and a string or boolean value"
      end
      if seen[option.id] then
        return "duplicate option id " .. option.id
      end
      seen[option.id] = true
    end
  end
  if value.context ~= nil then
    err = array(value.context, 16, "context")
    if err then
      return err
    end
    local bytes = #value.prompt
    for _, item in ipairs(value.context) do
      err = fields(item, { name = true, text = true }, "context item")
      if err then
        return err
      end
      if not text(item.name, 256) or item.name:find("[\r\n]") or not text(item.text, 262144) then
        return "context requires a single-line name and non-empty text"
      end
      bytes = bytes + #item.text + #item.name
    end
    if bytes > 262144 then
      return "prompt and context exceed 262144 bytes"
    end
  end
end

local function values(options)
  local result = {}
  for _, option in ipairs(options) do
    result[option.id] = option.current_value
  end
  return result
end

local ASSIGNMENT_REVIEW = ":LouiselmReviewAssignments"
local FOLLOWUP_REVIEW = ":LouiselmReviewFollowup"

---Read existing advertisements only; never construct a Session, change options or open UI.
---@param api? louiselm.session.Api Existing configured owner, if already initialized.
---@param definitions table Configured Agent definitions. Price requests exclude Session data.
---@param request louiselm.SessionControlDiscoveryRequest Validated selectors.
---@return louiselm.SessionControlDiscovery? discovery Bounded metadata, not a guarantee of future choices.
---@return string? error_message Unknown selector or oversized advertisement.
function M.discover(api, definitions, request)
  if request.agent and not definitions[request.agent] then
    return nil, "unknown configured Agent"
  end
  local result = {
    delegation_defaults = true,
    coding_comparison = true,
    agents = {},
    sessions = {},
    availability = "unavailable",
    truncated = false,
    protection_blocker = M.PROTECTION_BLOCKER,
    assignment_review = ASSIGNMENT_REVIEW,
    followup_review = FOLLOWUP_REVIEW,
    coordination_control = ":LouiselmCoordinate",
  }
  if request.comparison_prices then
    local prices = {}
    for name, agent in pairs(definitions) do
      if agent.comparison_prices then
        prices[name] = nvim.deepcopy(agent.comparison_prices)
      end
    end
    result.comparison_prices = prices
    if #nvim.json.encode(result) > 65536 then
      return nil, "comparison prices exceed the 64 KiB discovery limit"
    end
    return result
  end
  for name in pairs(definitions) do
    if not request.agent or name == request.agent then
      result.agents[#result.agents + 1] = name
    end
  end
  table.sort(result.agents)
  if #result.agents > 128 then
    return nil, "too many configured Agents; select agent"
  end
  if api then
    for _, id in ipairs(request.session_id and { request.session_id } or api:list_sessions()) do
      local session = api:get_session(id)
      local state = session and session:inspect()
      if request.session_id and (not state or state.agent ~= request.agent) then
        return nil, "Session is unavailable or belongs to a different Agent"
      end
      if session and state and (not request.agent or state.agent == request.agent) then
        if #result.sessions == 32 then
          result.truncated = true
          break
        end
        local process
        if session.client then
          process = session.shared_member and "shared" or "dedicated"
        end
        result.sessions[#result.sessions + 1] = {
          agent = state.agent,
          session_id = state.id,
          acp_session_id = state.acp_session_id,
          status = state.status,
          process = process,
          options = values(state.config_options),
        }
        result.availability = "select_session"
        if request.session_id then
          result.availability = "unavailable"
          if state.status ~= "disposed" and state.status ~= "starting" and #state.config_options > 0 then
            result.options = {}
            for _, option in ipairs(state.config_options) do
              if not request.option_id or option.id == request.option_id then
                local selected = {
                  id = option.id,
                  name = option.name,
                  category = option.category,
                  type = option.type,
                  current_value = option.current_value,
                }
                if option.options then
                  selected.options = {}
                  for _, choice in ipairs(option.options) do
                    selected.options[#selected.options + 1] = { name = choice.name, value = choice.value }
                  end
                end
                result.options[#result.options + 1] = selected
              end
            end
            if request.option_id and #result.options == 0 then
              return nil, "option is not advertised by this Session"
            end
            result.availability = "available"
          end
        end
      end
    end
  elseif request.session_id then
    return nil, "Session advertisements are unavailable; no configured owner is initialized"
  end
  if #nvim.json.encode(result) > 65536 then
    return nil, "discovery exceeds 64 KiB; select agent, session_id and option_id"
  end
  return result
end

---@param timeout_ms integer
---@return string reason
local function deadline_reason(timeout_ms)
  for _, unit in ipairs({ { 3600000, "hour" }, { 60000, "minute" }, { 1000, "second" }, { 1, "ms" } }) do
    if timeout_ms % unit[1] == 0 then
      local count = timeout_ms / unit[1]
      return string.format("Timed out after %d %s%s", count, unit[2], count ~= 1 and unit[2] ~= "ms" and "s" or "")
    end
  end
  error("validated deadline has no unit")
end

---@param op louiselm.ui.SessionControlOperation
---@param changes? table
local function update(op, changes)
  local state = nvim.deepcopy(op.snapshot)
  if op.session and not (op.completion_received and op.admission_result == "dispatched") then
    local child = op.session:inspect()
    state.session_id, state.acp_session_id = child.id, child.acp_session_id
    state.status, state.current_turn = child.status, child.current_turn
    state.options = values(child.config_options)
  end
  for key, value in pairs(changes or {}) do
    if key == "error" and #value > 1024 then
      local last = 1024
      while last > 0 and value:byte(last + 1) >= 128 and value:byte(last + 1) < 192 do
        last = last - 1
      end
      value = value:sub(1, last)
    end
    state[key] = value
  end
  if not nvim.deep_equal(state, op.snapshot) then
    state.revision = state.revision + 1
    op.snapshot = state
  end
end

---@param op louiselm.ui.SessionControlOperation
local function release(op)
  if op.unsubscribe then
    op.unsubscribe()
    op.unsubscribe = nil
  end
  if op.timer then
    if not op.timer:is_closing() then
      op.timer:stop()
      op.timer:close()
    end
    op.timer = nil
  end
end

---@param op louiselm.ui.SessionControlOperation
---@param state louiselm.session.State
---@return boolean
local function owns_current_turn(op, state)
  return (op.snapshot.turn_id == nil and state.current_turn == 0)
    or (op.snapshot.turn_id ~= nil and state.turn_id == op.snapshot.turn_id)
end

---@param op louiselm.ui.SessionControlOperation
---@return boolean
local function before_dispatch(op)
  if not op.session or not owns_current_turn(op, op.session:inspect()) then
    return false
  end
  if op.admission_result ~= nil then
    return op.admission_result == "not_sent" or op.admission_result == "cancelled"
  end
  return op.snapshot.turn_id == nil
end

---@param op louiselm.ui.SessionControlOperation
---@param reason? string
---@param discard_view boolean
---@param callback fun(error_message?: string)
local function dispose_child(op, reason, discard_view, callback)
  local session = op.session
  if not session then
    callback()
    return
  end
  local finished = false
  local function complete(disposed, err)
    if finished then
      return
    end
    finished = true
    if session:inspect().status == "disposed" then
      if discard_view and op.detach then
        op.detach()
      end
      op.detach = nil
    end
    callback(not disposed and (err or "child disposal failed") or nil)
  end
  local started, err = session:dispose(reason, complete)
  if not started then
    complete(false, err)
  elseif session:inspect().status == "disposed" then
    complete(true)
  end
end

---@param op louiselm.ui.SessionControlOperation
---@param phase string
---@param err? string
---@param cleanup? "discard"|"retain"
---@param reason? string
local function finish(op, phase, err, cleanup, reason)
  if op.terminal or op.finishing then
    return
  end
  op.proof = nil
  if op.launch then
    -- A follow-up never owns the child's lifetime, even on failed admission.
    cleanup = nil
    if op.launch.outstanding == op.request.id then
      op.launch.outstanding = nil
    end
    op.evidence = nil
  elseif phase == "failed" and cleanup == nil and before_dispatch(op) then
    cleanup = "discard"
  end
  if op.launch or op.request.coordination then
    local delivery = op.snapshot.delivery
    if op.admission_result == "uncertain" or (op.admission_result == "dispatched" and not op.peer_reply) then
      delivery = "uncertain"
    elseif op.admission_result == "dispatched" then
      delivery = "sent"
    elseif delivery ~= "rejected" and delivery ~= "withdrawn" then
      delivery = "not_sent"
    end
    update(op, { delivery = delivery })
    if not op.launch and delivery ~= "sent" then
      op.appointment = nil
    end
  end
  op.finishing = true
  release(op)
  local function complete(dispose_error)
    if dispose_error then
      err = "child disposal failed: " .. dispose_error .. (err and "; " .. err or "")
      phase = "failed"
    end
    op.finishing = false
    op.terminal = true
    update(op, { phase = phase, error = err })
    if op.report then
      op.report.finish(phase, op.output)
      op.report = nil
    end
    if cleanup == nil or not op.session or op.session:inspect().status == "disposed" then
      op.session = nil
    end
    if cleanup ~= "discard" or op.session == nil then
      op.detach = nil
    end
  end
  if cleanup then
    update(op, { phase = "cancelling" })
    dispose_child(op, reason, cleanup == "discard", complete)
    if op.finishing then
      update(op)
    end
  else
    complete()
  end
end

---@param self louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
---@param callback fun()
local function scheduled(self, op, callback)
  nvim.schedule(function()
    if not self.disposed and not op.terminal and not op.finishing then
      callback()
    end
  end)
end

-- Use only the original registration, incarnation and attached Chat buffer.
-- A successful lookup identifies the child, never the caller.
---@param self louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
---@return louiselm.SessionControlLive?
---@return louiselm.session.Session?
local function live_child(self, op)
  local receipt = op.snapshot
  if self.disposed or not op.subject or not receipt.session_id or not text(receipt.acp_session_id, 1024) then
    return
  end
  local session = Coordination.resolve(self, op.subject)
  if not session or session.acp_session_id ~= receipt.acp_session_id then
    return
  end
  local state = session.state
  if
    state.agent ~= (op.launch or op).request.agent
    or state.status == "disposed"
    or state.status == "disposing"
    or state.status == "error"
  then
    return
  end
  local attached = false
  for view, chat in pairs(session.chat_views or {}) do
    if
      not chat.disposed
      and chat.api == self.api
      and chat.views[state.id] == view
      and view.session == session
      and not view.closing
      and view.renderer.buffer == receipt.buffer
      and nvim.api.nvim_buf_is_valid(view.renderer.buffer)
    then
      attached = true
      break
    end
  end
  if not attached then
    return
  end
  local identity = require("louiselm.session").identity(session.acp_session_id)
  if not identity then
    return
  end

  local blockers = nvim.empty_dict()
  if session.permission_active then
    blockers.permission = true
  end
  for _, entry in ipairs(session.interactions) do
    if not entry.answered then
      blockers[entry.data.kind] = true
    end
  end
  local decision = next(blockers) ~= nil
  local queue = session:queue_inspect()
  blockers.paused = queue.paused or nil
  blockers.recovery_review = queue.recovery_review or nil
  if queue.uncertain or queue.uncertain_proposal then
    blockers.uncertain = true
  end
  local activity = "active"
  if decision or (state.status == "ready" and next(blockers)) then
    activity = "waiting"
  elseif state.status == "ready" then
    activity = "idle"
  end
  return {
    state = activity,
    identity = identity,
    agent = state.agent,
    session_id = state.id,
    acp_session_id = session.acp_session_id,
    status = state.status,
    current_turn = state.current_turn,
    turn_id = state.turn_id,
    operation_id = state.turn_id and state.turn_id == receipt.turn_id and receipt.id or nil,
    blockers = blockers,
    queue = {
      waiting = #queue.entries,
      pending = queue.pending or nil,
      active_status = queue.active_status,
      replacement = queue.replacement and queue.replacement.status,
    },
  },
    session
end

local ACTIVITY = { chunk = "output", tool_call_started = "tool_update", tool_call_finished = "tool_finish" }

---@param self louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
---@param event louiselm.session.Event
local function observe(self, op, event)
  -- Check ownership at arrival. A queued callback can run after a new turn
  -- starts, and session/load also emits historical chunks.
  if op.launch and not op.admission_result then
    if event.type == "permission_requested" or event.type == "interaction_requested" then
      op.conflict = "pending decision"
    elseif event.type == "config_options_changed" or event.type == "queue_changed" then
      op.conflict = "reviewed state changed"
    end
  end
  local kind = ACTIVITY[event.type]
  if kind then
    if
      op.admission_result ~= "dispatched"
      or not op.snapshot.turn_id
      or not op.session
      or op.completion_received
      or op.session.state.turn_id ~= op.snapshot.turn_id
    then
      return
    end
    op.sequence = op.sequence + 1
    op.last_kind, op.last_ns = kind, nvim.uv.hrtime()
    if event.type == "chunk" then
      local content = event.data.content
      if type(content) == "table" and content.type == "text" and type(content.text) == "string" then
        local combined = #content.text > 8192 and content.text or op.output .. content.text
        op.truncated = op.truncated or #combined > 8192
        local first = math.max(1, #combined - 8191)
        -- A bounded tail must still be valid UTF-8 for JSON and the next reader.
        while first <= #combined and combined:byte(first) >= 128 and combined:byte(first) < 192 do
          first = first + 1
        end
        op.output = combined:sub(first)
      end
    end
    return
  end
  if event.type == "thought_chunk" then
    return
  end
  if event.type == "admission_settled" then
    if op.snapshot.turn_id and event.data.turn_id and event.data.turn_id ~= op.snapshot.turn_id then
      return
    end
    op.admission_result = event.data.result
    if (op.launch or op.request.coordination) and event.data.result == "dispatched" then
      update(op, { delivery = op.launch and "unconfirmed" or "sent" })
    end
  end
  scheduled(self, op, function()
    if event.type == "admission_settled" then
      update(op, { admission = event.data.result })
      if event.data.result == "dispatched" then
        update(op, { phase = "running" })
        if op.request.task_phase and self.show_launch then
          self.show_launch(op.snapshot)
        end
      elseif event.data.result == "cancelled" then
        finish(op, "cancelled", nil, op.cancel_requested and before_dispatch(op) and "discard" or nil)
      elseif op.completion_error then
        finish(op, "failed", op.completion_error)
      end
    elseif event.type == "error" and op.request.action ~= "resume" then
      finish(op, "failed", event.data.message)
    else
      update(op)
      if op.snapshot.status == "disposed" then
        finish(op, "cancelled")
      end
    end
  end)
end

---@param self louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
local function submit(self, op)
  local session = op.session
  if not session then
    return
  end
  local state = session:inspect()
  if state.status ~= "ready" or (not op.launch and state.current_turn ~= 0) then
    finish(op, "failed", "child is no longer idle and empty")
    return
  end
  local current = values(state.config_options)
  for _, option in ipairs(op.applied or {}) do
    if current[option.id] ~= option.value then
      finish(op, "failed", "child did not confirm requested option " .. option.id)
      return
    end
  end
  local draft = Draft.new()
  local catalog = not op.launch and Catalog.resolve(state, self.skill_paths)
  if catalog then
    draft:set_catalog(catalog)
  end
  for _, item in ipairs(op.request.context or {}) do
    draft:add_context({ label = item.name, text = item.text })
  end
  local content = draft:with_context(op.request.prompt, state.embedded_context)
  local veto
  if op.launch then
    veto = function(turn_id)
      local _, child = live_child(self, op.launch)
      local blocker = Coordination.check(self, op.launch, op, child, turn_id)
      return blocker == nil, blocker
    end
  elseif op.proof or op.request.task_phase then
    veto = function()
      if op.proof and not Coordination.verified(self, op) then
        return false, "verification lost"
      end
      if op.proof then
        local _, child = live_child(self, op)
        if child ~= session or session.state.current_turn ~= 1 then
          return false, "child changed"
        end
      end
      local confirmed = values(session.state.config_options)
      for _, option in ipairs(op.applied or {}) do
        if confirmed[option.id] ~= option.value then
          return false, "reviewed options changed"
        end
      end
      return true
    end
  end
  update(op, { phase = "admitting", delivery = op.launch and "preparing" or nil })
  local turn, err = session:prompt(content, function(result, failure)
    -- Record arrival before scheduling: the Session may already be idle while
    -- the UI callback is queued. A later cancel must not dispose that result.
    -- Freeze the compact child fields before a later turn can replace them.
    -- Only main-loop settlement below may finish or dispose the operation.
    if not op.terminal and not op.finishing and op.admission_result == "dispatched" then
      update(op)
    end
    local recording = session.recording_turn
    op.peer_reply = not failure or (recording and recording.id == op.snapshot.turn_id and recording.peer_response)
    op.completion_received = true
    scheduled(self, op, function()
      if failure and op.cancel_requested and op.snapshot.admission == nil then
        op.completion_error = failure
        return
      end
      if failure then
        finish(op, "failed", failure)
        return
      end
      local reason = type(result) == "table" and result.stopReason or nil
      if type(reason) == "string" then
        update(op, { stop_reason = reason })
      end
      finish(op, reason == "cancelled" and "cancelled" or "completed")
    end)
  end, {
    parent_turn_id = op.request.parent_turn_id,
    phase = op.request.task_phase and Phase.parse(op.request.task_phase) or nil,
  }, nil, veto)
  if not turn then
    finish(op, "failed", err or "prompt admission failed")
    return
  end
  if op.enrolled then
    session.owner.recording:bind_comparison(op.request.id, turn)
  end
  if op.appointment then
    op.appointment.turn = turn
  end
  update(op, { turn_id = turn })
end

---@param self louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
local function configure(self, op)
  if op.proof and not Coordination.verified(self, op) then
    finish(op, "failed", "verification lost")
    return
  end
  local session = op.session
  if not session then
    return
  end
  local applied = op.applied or {}
  local advertised = session:inspect().config_options
  local option, reason = Delegation.next_choice(op.defaults or {}, op.request.options or {}, applied, advertised)
  if reason then
    finish(op, "failed", reason)
    return
  end
  if not option then
    if op.request.task_phase then
      local sources = {}
      for _, item in ipairs(advertised) do
        sources[item.id] = "agent"
      end
      for _, item in ipairs(applied) do
        sources[item.id] = item.field and "phase" or "explicit"
        if item.field == "model" and op.snapshot.comparison then
          sources[item.id] = "comparison"
        end
      end
      update(op, { sources = sources })
    end
    submit(self, op)
    return
  end
  if #applied >= 32 then
    finish(op, "failed", "delegation defaults exceed the 32 option limit")
    return
  end
  local prefix = op.request.task_phase and (option.id .. ": ") or ""
  update(op, { phase = "configuring" })
  local request_id, err = session:set_config_option(option.id, option.value, function(replacement, failure)
    scheduled(self, op, function()
      if not replacement then
        finish(op, "failed", prefix .. (failure or "option change failed"))
        return
      end
      if values(replacement)[option.id] ~= option.value then
        finish(op, "failed", "Agent did not confirm requested option " .. option.id)
        return
      end
      applied[#applied + 1] = option
      op.applied = applied
      configure(self, op)
    end)
  end)
  if not request_id then
    finish(op, "failed", prefix .. (err or "option change refused"))
  end
end

---@param self louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
local function choose_model(self, op)
  local request, defaults, session = op.request, op.defaults, op.session
  local test = request.comparison
  if not session then
    return
  end
  if not test or not defaults or not Comparison.eligible(request, defaults) then
    if test and test.retry_of then
      finish(op, "failed", "a comparison retry requires the enabled study without overrides")
      return
    end
    configure(self, op)
    return
  end
  -- Routing across services would need separate disclosure and spend approval.
  local provider = session.definition.provider
  if type(provider) ~= "string" then
    finish(op, "failed", "coding comparison requires a single fixed Provider")
    return
  end
  local random, random_error = nvim.uv.random(1)
  if not random then
    finish(op, "failed", "could not draw comparison assignment: " .. tostring(random_error))
    return
  end
  local day = os.date("!%Y-%m-%d")
  ---@cast day string The UTC format requests text, never the *t date table.
  session.owner.recording:reserve_comparison({
    id = request.id,
    agent = request.agent,
    provider = provider,
    normal = defaults.model,
    cheaper = defaults.trial_model,
    task = test.task,
    check = test.check,
    retry_of = test.retry_of,
    day = day,
    draw = random:byte() % 4,
  }, function(row, err)
    scheduled(self, op, function()
      if not row then
        finish(op, "failed", "comparison reservation failed: " .. (err and err.message or "unknown assignment"))
        return
      end
      op.enrolled = row.arm ~= "ended"
      if row.arm == "candidate" or row.arm == "baseline" then
        op.defaults = nvim.tbl_extend("force", defaults, { model = row.model })
        update(op, {
          comparison = {
            arm = row.arm,
            model = row.model,
            task = test.task,
            check = test.check,
            retry_of = test.retry_of,
          },
        })
      end
      configure(self, op)
    end)
  end)
end

---@param self louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
local function start(self, op)
  if op.proof and not Coordination.verified(self, op) then
    finish(op, "failed", "verification lost")
    return
  end
  local session, err = self.api:create_session(op.request.agent, {
    delegated = true,
    cwd = op.request.cwd,
    name = op.request.name,
  }, function(ready, failure)
    scheduled(self, op, function()
      if not ready then
        finish(op, "failed", failure or "child initialization failed")
        return
      end
      if op.report then
        -- A background report owns its monthly claim until a child is ready.
        op.report.ready(function(committed)
          scheduled(self, op, function()
            if committed then
              choose_model(self, op)
            else
              finish(op, "failed", "monthly report claim lost")
            end
          end)
        end)
      else
        choose_model(self, op)
      end
    end)
  end)
  if not session then
    finish(op, "failed", err or "child creation failed")
    return
  end
  op.session = session
  op.subject = session.option_observer_id
  op.unsubscribe = session:on(function(event)
    observe(self, op, event)
  end)
  local buffer, attach_error, detach = self.attach(session)
  op.detach = detach
  if not buffer then
    finish(op, "failed", attach_error or "child attachment failed")
    return
  end
  update(op, { buffer = buffer })
end

---@param self louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
local function resume(self, op)
  local request = op.request
  local function collision(existing)
    local state = existing and existing:inspect()
    if
      state
      and state.agent == request.agent
      and state.status ~= "disposed"
      and state.status ~= "error"
      and (state.acp_session_id == request.acp_session_id or existing.load_session_id == request.acp_session_id)
    then
      update(
        op,
        { session_id = state.id, acp_session_id = request.acp_session_id, status = state.status, code = "already_live" }
      )
      finish(op, "failed", "this conversation already has a live Session")
      return true
    end
    return false
  end
  for _, id in ipairs(self.api:list_sessions()) do
    if collision(self.api:get_session(id)) then
      return
    end
  end
  for _, verdict in ipairs(require("louiselm.session").exit_verdict()) do
    if collision(verdict.session) then
      return
    end
  end
  local session, err = self.api:load_session(request.agent, request.acp_session_id, {
    delegated = true,
    cwd = request.cwd,
    resume_mode = request.resume_mode,
  }, function(ready, failure)
    scheduled(self, op, function()
      local loading = op.session
      if not loading then
        return
      end
      local state = loading:inspect()
      if ready ~= loading or state.status ~= "ready" or failure ~= nil then
        if state.resume_permission_modes ~= nil then
          update(op, { code = "needs_resume_mode", resume_permission_modes = state.resume_permission_modes })
        end
        finish(op, "failed", failure or "could not resume Session")
        return
      end
      local queue = loading:queue_inspect()
      local summary = {
        revision = queue.revision,
        paused = queue.paused,
        uncertain = queue.uncertain,
        recovery_review = queue.recovery_review,
        active = queue.active ~= nil,
        active_status = queue.active_status,
        waiting = #queue.entries,
        replacement = queue.replacement ~= nil and true or nil,
        reason = queue.reason,
      }
      update(op, { queue = summary })
      if self.resumed then
        self.resumed(request.acp_session_id)
      end
      finish(op, "completed")
    end)
  end)
  if not session then
    finish(op, "failed", err or "could not resume Session")
    return
  end
  op.session = session
  op.subject = session.option_observer_id
  op.unsubscribe = session:on(function(event)
    observe(self, op, event)
  end)
  local buffer, attach_error, detach = self.attach(session)
  op.detach = detach
  if not buffer then
    finish(op, "failed", attach_error or "could not attach resumed Session")
    return
  end
  update(op, { buffer = buffer })
end

---Own bounded delegation records over an existing configured Session API.
---The caller owns the API and supplies background Chat attachment on the main loop.
---@param api louiselm.session.Api Existing configured owner; never reconstructed from process state.
---@param attach fun(session: louiselm.session.Session): integer?, string?, (fun())? Attach without changing focus; return a view-release callback.
---@param skill_paths? string[] Skill roots for new inject-policy children.
---@param resumed? fun(acp_session_id: string) Publish successful Session recovery.
---@param agents? table Configured Agent definitions.
---@param show_launch? fun(snapshot: louiselm.SessionControlSnapshot) Present the confirmed choices in the child Chat.
---@return louiselm.ui.SessionControl controller Explicitly disposed by the command registration.
function M.new(api, attach, skill_paths, resumed, agents, show_launch)
  return setmetatable({
    api = api,
    attach = attach,
    skill_paths = skill_paths or {},
    resumed = resumed,
    agents = agents or {},
    show_launch = show_launch,
    operations = {},
    count = 0,
    disposed = false,
  }, Control)
end

---Apply an explicit operator command to an original child. Never exposed as an RPC action.
---Appointment and transfer require an exact live coordinator, issue and scope.
---@param target string Launch key.
---@param action "appoint"|"transfer"|"revoke"|"handback"|"rescope"
---@param coordinator? louiselm.session.Session
---@param issue? string
---@param scope? string
---@return boolean? applied
---@return string? error_message Unverified, missing or conflicting assignment.
function Control:coordinate(target, action, coordinator, issue, scope)
  if self.disposed then
    return nil, "Session controls are disposed"
  end
  local launch = self.operations[target]
  if not launch or launch.request.action ~= "start" then
    return nil, "unknown launch"
  end
  local _, child = live_child(self, launch)
  local previous = launch.appointment
  if action == "revoke" then
    launch.appointment = nil
  elseif not child or child.state.source ~= "new" or not launch.terminal then
    return nil, "ordinary child unavailable"
  elseif action == "handback" then
    if not previous or child.state.status ~= "ready" then
      return nil, "idle appointment required"
    end
    previous.turn = child.state.turn_id
  elseif action == "appoint" or action == "transfer" or action == "rescope" then
    if (action == "appoint") ~= (previous == nil) then
      return nil, "appointment conflict"
    end
    local next_assignment = Coordination.appoint(self, coordinator, issue, scope, child.state.turn_id)
    if not next_assignment or coordinator == child then
      return nil, "invalid appointment"
    end
    if previous then
      if action == "rescope" and previous.subject ~= next_assignment.subject then
        return nil, "transfer required"
      end
      if action == "transfer" and (previous.scope ~= scope or previous.issue ~= issue) then
        return nil, "separate scope decision required"
      end
      next_assignment.turn = previous.turn
    end
    launch.appointment = next_assignment
  else
    return nil, "unknown operator action"
  end
  launch.generation = (launch.generation or 0) + 1
  local op = launch.outstanding and self.operations[launch.outstanding]
  if op and not op.admission_result then
    op.conflict = "appointment changed"
    if op.snapshot.phase == "pending" then
      finish(op, "failed", op.conflict)
    end
  end
  return true
end

---@param op louiselm.ui.SessionControlOperation
---@return louiselm.SessionControlSnapshot
local function receipt(op)
  local snapshot = nvim.deepcopy(op.snapshot)
  if snapshot.phase == "pending" then
    snapshot.review = {
      operator_command = op.launch and FOLLOWUP_REVIEW or ASSIGNMENT_REVIEW,
      coordinator_watch = { "watch", snapshot.id },
    }
  end
  return snapshot
end

local function followup(self, request, op)
  local proof, err = Coordination.declared(self, request.acp_session_id)
  if not proof then
    return nil, err or "unverified coordinator"
  end
  local function matches(appointment)
    return appointment.subject == proof.session.option_observer_id and appointment.coordinator == proof.identity
  end
  if op then
    if not op.launch or not op.appointment then
      return nil, "not a follow-up"
    end
    if not matches(op.appointment) then
      return nil, "different coordinator"
    end
    if request.action == "withdraw" then
      if not op.terminal and op.snapshot.phase ~= "pending" then
        return nil, "proposal already decided"
      end
      if not op.terminal then
        update(op, { delivery = "withdrawn" })
        finish(op, "cancelled")
      end
    elseif not nvim.deep_equal(request, op.request) then
      return nil, "operation id already has a different request"
    end
    return receipt(op)
  end
  if self.disposed then
    return nil, "Session controls are disposed"
  end
  if request.action == "withdraw" then
    return nil, "unknown proposal"
  end
  local launch = self.operations[request.target]
  if not launch or launch.request.action ~= "start" then
    return nil, "unknown launch"
  end
  local a = launch.appointment
  if not a then
    return nil, "appointment required"
  end
  if not matches(a) then
    return nil, "different coordinator"
  end
  local live, child = live_child(self, launch)
  if not live or not child then
    return nil, "child unavailable"
  end
  local current, evidence = Coordination.inspect(self, launch, child)
  if current.blocker then
    return nil, current.blocker
  end
  if current.revision ~= request.if_revision then
    return nil, "stale revision"
  end
  if self.count >= 128 then
    return nil, "Session control operation limit (128) reached for this editor lifetime"
  end
  op = {
    request = nvim.deepcopy(request),
    launch = launch,
    appointment = a,
    proof = proof,
    evidence = evidence,
    snapshot = {
      id = request.id,
      revision = 1,
      phase = "pending",
      delivery = "pending",
      options = values(child.state.config_options),
      session_id = live.session_id,
      acp_session_id = live.acp_session_id,
      buffer = launch.snapshot.buffer,
    },
    created_ns = nvim.uv.hrtime(),
    previous_count = live.current_turn,
    subject = launch.subject,
    terminal = false,
    sequence = 0,
    output = "",
    truncated = false,
  }
  self.operations[request.id] = op
  self.count = self.count + 1
  launch.outstanding = request.id
  return receipt(op)
end

---@class louiselm.ui.FollowupReview
---@field child {id:string,name:string,identity:string}
---@field coordinator {id:string,name:string,identity:string}
---@field issue string
---@field scope string
---@field previous_turn string
---@field previous_count integer
---@field prompt string
---@field context table[]
---@field age_ms integer
---@field permissions {policy:string,advertised:table}
---@field decide fun(action:"approve_once"|"reject"): boolean?, string? Recheck the original proposal; no permission survives the decision.

---Read one exact proposal in the owning editor. A review is
---a copy. The decision closure always acts on the original owned instruction.
---@param id string Proposal key.
---@return louiselm.ui.FollowupReview? review
---@return string? error_message Retired owner or stale proposal.
function Control:review(id)
  if self.disposed then
    return nil, "Session controls are disposed"
  end
  local op = self.operations[id]
  if not op or not op.launch or op.snapshot.phase ~= "pending" then
    return nil, "no pending proposal"
  end
  local launch = op.launch
  local live, child = live_child(self, launch)
  local blocker = Coordination.check(self, launch, op, child)
  if blocker or not live or not child then
    finish(op, "failed", blocker)
    return nil, blocker
  end
  local a = op.appointment
  local parent = op.proof.session.state
  return {
    child = { id = live.session_id, name = child.state.name, identity = live.identity },
    coordinator = { id = parent.id, name = parent.name, identity = a.coordinator },
    issue = a.issue,
    scope = a.scope,
    previous_turn = a.turn,
    previous_count = op.previous_count,
    prompt = op.request.prompt,
    context = nvim.deepcopy(op.request.context or {}),
    age_ms = math.floor((nvim.uv.hrtime() - op.created_ns) / 1000000),
    permissions = { policy = op.evidence.policy, advertised = values(op.evidence.options) },
    decide = function(action)
      if op.snapshot.phase ~= "pending" then
        return nil, "proposal already decided"
      end
      if action == "reject" then
        update(op, { delivery = "rejected" })
        finish(op, "cancelled")
        return true
      end
      if action ~= "approve_once" then
        return nil, "explicit decision required"
      end
      local _, current = live_child(self, launch)
      local err = Coordination.check(self, launch, op, current)
      if err or not current then
        finish(op, "failed", err)
        return nil, err
      end
      op.session = current
      op.unsubscribe = current:on(function(event)
        observe(self, op, event)
      end)
      submit(self, op)
      return true
    end,
  }
end

---@param self louiselm.ui.SessionControl
---@param created louiselm.ui.SessionControlOperation
local function begin(self, created)
  local request = created.request
  if request.action == "start" and request.timeout_ms ~= false then
    local timeout_ms = request.timeout_ms or 300000
    created.timer = nvim.defer_fn(function()
      if self.disposed or created.terminal or created.completion_received then
        return
      end
      local reason = deadline_reason(timeout_ms)
      local owned = not created.session or owns_current_turn(created, created.session:inspect())
      finish(created, "timed_out", reason, owned and "retain" or nil, reason)
    end, timeout_ms)
  end
  scheduled(self, created, function()
    if created.request.action == "resume" then
      resume(self, created)
    else
      start(self, created)
    end
  end)
end

local function reserve(self, request)
  local agent = self.agents[request.agent]
  local defaults = agent and agent.delegation_defaults
  local op = {
    defaults = defaults and defaults[request.task_phase],
    request = nvim.deepcopy(request),
    snapshot = { id = request.id, revision = 1, phase = "starting", task_phase = request.task_phase, options = {} },
    terminal = false,
    sequence = 0,
    output = "",
    truncated = false,
  }
  self.operations[request.id] = op
  self.count = self.count + 1
  return op
end

---Reserve an entire validated manifest or return the original ordered receipts.
---The caller validates and expands all starts before entering the owner.
---@param rows louiselm.SessionControlRequest[] One or more coordinated starts, unique IDs and one coordinator.
---@return louiselm.SessionControlSnapshot[]? receipts
---@return string? error_message Collision, capacity or coordinator refusal. No partial reservation.
function Control:assign(rows)
  local first = self.operations[rows[1].id]
  local group = first and first.group
  for index, row in ipairs(rows) do
    local existing = self.operations[row.id]
    if group then
      if #group ~= #rows or existing ~= group[index] or not nvim.deep_equal(group[index].request, row) then
        return nil, "operation id already has a different request"
      end
    elseif existing then
      return nil, "operation id already has a different request"
    end
  end
  if not group then
    if self.disposed then
      return nil, "Session controls are disposed"
    end
    if self.count + #rows > 128 then
      return nil, "Session control operation limit (128) reached for this editor lifetime"
    end
    local assignment = rows[1].coordination
    if not assignment then
      return nil, "batch review requires coordination"
    end
    local proof, reason = Coordination.declared(self, assignment.acp_session_id)
    if not proof then
      return nil, reason
    end
    group = {}
    local created = nvim.uv.hrtime()
    for _, row in ipairs(rows) do
      local op = reserve(self, row)
      op.group, op.proof, op.created_ns = group, proof, created
      op.snapshot.phase, op.snapshot.delivery = "pending", "pending"
      group[#group + 1] = op
    end
  end
  local receipts = {}
  for index, op in ipairs(group) do
    receipts[index] = receipt(op)
  end
  return receipts
end

local function stop_review(group, phase, reason)
  for _, op in ipairs(group) do
    if phase == "rejected" then
      update(op, { delivery = "rejected" })
    end
    finish(op, phase == "failed" and "failed" or "cancelled", reason)
  end
end

---@class louiselm.ui.AssignmentReview
---@field coordinator string
---@field requests louiselm.SessionControlRequest[]
---@field defaults? louiselm.agent.DelegationDefaults
---@field decide fun(action:"approve_once"|"reject"): boolean?, string?

---Open an exact pending assignment for the local decision surface only.
---@param id? string Operation to review. Defaults to the oldest pending launch.
---@return louiselm.ui.AssignmentReview? review
---@return string? error_message No such pending request or original coordinator.
function Control:review_assignment(id)
  local op
  for key, candidate in pairs(self.operations) do
    if
      candidate.snapshot.phase == "pending"
      and candidate.group
      and (not id or id == key)
      and (not op or candidate.created_ns < op.created_ns)
    then
      op = candidate
    end
  end
  if not op or not op.proof or not op.group then
    return nil, "no pending assignment"
  end
  local proof, group = op.proof, op.group
  local function invalidate(reason)
    stop_review(group, "failed", reason)
    return nil, reason
  end
  if not proof.valid() then
    return invalidate("verification lost")
  end
  local reviewed = {}
  for index, member in ipairs(group) do
    reviewed[index] = nvim.deepcopy(member.request)
  end
  return {
    coordinator = proof.identity,
    requests = reviewed,
    defaults = nvim.deepcopy(op.defaults),
    decide = function(action)
      if self.disposed or op.snapshot.phase ~= "pending" then
        return nil, "assignment already decided"
      end
      if action == "reject" then
        stop_review(group, "rejected")
        return true
      end
      if action ~= "approve_once" then
        return nil, "explicit decision required"
      end
      if not proof.valid() then
        return invalidate("verification lost")
      end
      local appointments = {}
      for index, member in ipairs(group) do
        if member.snapshot.phase ~= "pending" or not nvim.deep_equal(member.request, reviewed[index]) then
          return invalidate("assignment changed")
        end
        local assignment = member.request.coordination
        if not assignment then
          return invalidate("assignment changed")
        end
        local appointment = Coordination.appoint(self, proof.session, assignment.issue, assignment.scope)
        if not appointment then
          return invalidate("verification lost")
        end
        appointments[index] = appointment
      end
      for index, member in ipairs(group) do
        member.appointment = appointments[index]
        update(member, { phase = "starting", delivery = "preparing" })
        begin(self, member)
      end
      return true
    end,
  }
end

---Apply a validated data request. Exact start or resume retries return the original operation.
---Keys and bounded result tails live as long as this controller object; no disk logs.
---After disposal, known keys answer read-only and unknown keys are refused.
---@param request unknown Untrusted decoded request; validated before side effects.
---@return louiselm.SessionControlSnapshot? snapshot Owned compact snapshot.
---@return string? error_message Specific validation, unknown-key or retry-conflict error.
---@param report? louiselm.ui.ReportHooks Internal monthly launch only. Never decoded from a request.
function Control:request(request, report)
  local err = M.validate(request)
  if err then
    return nil, err
  end
  ---@cast request louiselm.SessionControlRequest
  if request.coordination then
    local receipts, reason = self:assign({ request })
    if not receipts then
      return nil, reason
    end
    return receipts[1]
  end
  local op = self.operations[request.id]
  if request.action == "followup" or request.action == "withdraw" then
    return followup(self, request, op)
  end
  if op and op.launch and request.action == "cancel" then
    return nil, "follow-up cancellation requires separate human control"
  end
  if op and (request.action == "start" or request.action == "resume") and not nvim.deep_equal(op.request, request) then
    return nil, "operation id already has a different request"
  end
  if self.disposed then
    -- A retired record stays readable and never acts again.
    if not op then
      return nil, "Session controls are disposed"
    end
  elseif request.action == "start" or request.action == "resume" then
    if not op then
      if self.count >= 128 then
        return nil, "Session control operation limit (128) reached for this editor lifetime"
      end
      op = reserve(self, request)
      op.report = report
      begin(self, op)
    end
  elseif not op then
    return nil, M.NOT_RECEIVED
  elseif request.action == "cancel" and op.snapshot.phase == "pending" and op.group then
    stop_review(op.group, "cancelled")
  elseif request.action == "cancel" and op.terminal and op.session then
    dispose_child(op, nil, true, function(dispose_error)
      local err = dispose_error and ("child disposal failed: " .. dispose_error .. "; " .. (op.snapshot.error or ""))
      update(op, err and { error = err } or nil)
      if op.session and op.session:inspect().status == "disposed" then
        op.session = nil
      end
    end)
    update(op)
  elseif request.action == "cancel" and not op.terminal and not op.finishing and not op.completion_received then
    op.cancel_requested = true
    local session = op.session
    local state = session and session:inspect()
    if state and not owns_current_turn(op, state) then
      finish(op, "failed", "child is no longer owned by this operation")
    elseif session and state and ACTIVE[state.status] then
      local cancelled, cancel_error = session:cancel()
      if not cancelled then
        finish(op, "failed", cancel_error or "cancellation failed")
      else
        update(op, { phase = "cancelling" })
      end
    else
      finish(op, "cancelled", nil, (not session or before_dispatch(op)) and "discard" or nil)
    end
  end
  local snapshot = receipt(op)
  if request.action == "inspect" then
    local live, child = live_child(self, op)
    if live and child and op.request.action == "start" then
      live.coordination = Coordination.inspect(self, op, child)
    end
    snapshot.live = live or { state = "unavailable" }
    snapshot.activity = {
      sequence = op.sequence,
      kind = op.last_kind,
      age_ms = op.last_ns and math.floor((nvim.uv.hrtime() - op.last_ns) / 1000000),
    }
  end
  if request.result then
    snapshot.result = { text = op.output, truncated = op.truncated }
  end
  return snapshot
end

---Report whether this controller holds a record for an operation key.
---@param id string Operation key.
---@return boolean known True for active and terminal records, including after disposal.
function Control:knows(id)
  return self.operations[id] ~= nil
end

---Release observers/timers and stop this controller's still-active children.
---Completed children remain owned by the Chat/API for human follow-up.
---Records stay readable afterwards; a disposed controller never acts again.
function Control:dispose()
  if self.disposed then
    return
  end
  self.disposed = true
  for _, op in pairs(self.operations) do
    if op.launch and not op.terminal then
      finish(op, "cancelled", "registration retired")
    elseif not op.terminal then
      local owned = not op.session or owns_current_turn(op, op.session:inspect())
      finish(op, "cancelled", M.REREGISTERED, owned and "retain" or nil)
    elseif op.session then
      dispose_child(op, nil, true, function(dispose_error)
        if dispose_error then
          update(op, { error = "child disposal failed: " .. dispose_error })
        end
      end)
    end
  end
end

return M
