---Session authority for an authenticated local phone-control connection.

---@diagnostic disable-next-line: undefined-global -- Neovim owns the process and filesystem boundaries.
local nvim = vim
local Projection = require("louiselm.phone_control.projection")
local Discovery = require("louiselm.phone_control.discovery")
local Scope = require("louiselm.phone_control.scope")
local Action = require("louiselm.phone_control.action")
local Creation = require("louiselm.phone_control.creation")
local ActionJournal = require("louiselm.phone_control.action_journal")
local QueueReports = require("louiselm.phone_control.queue_reports")
local AdmissionGate = require("louiselm.phone_control.admission_gate")
local InteractionPayload = require("louiselm.phone_control.interaction_payload")
local BootClock = require("louiselm.phone_control.boot_clock")
local M = {}
local Controller = {}
Controller.__index = Controller

local MAX_LINE = 262144
local MAX_INTEGER = 9007199254740991
local codes = {
  unauthenticated = true,
  expired = true,
  revoked = true,
  out_of_scope = true,
  stale_subject = true,
  unavailable = true,
  malformed = true,
  unsupported = true,
}

local function error_result(code)
  return { v = 1, type = "error", code = code }
end

local function report_store(self, store)
  if type(store) ~= "table" or type(store.path) ~= "string" or type(store.next_phone_report) ~= "function" then
    return
  end
  local reporter = self.queue_reports[store.path]
  if reporter == nil then
    reporter = QueueReports.new(store, self.service)
    if reporter == nil then
      self.last_error = { code = "unavailable", cause = "queue evidence timer unavailable" }
      return
    end
    self.queue_reports[store.path] = reporter
  end
  reporter:kick()
end

local function report_queue(self, session)
  report_store(self, session and session.owner and session.owner.queue_store)
end

function Controller:recover_queue_reports(store)
  report_store(self, store)
end

local function release_action(self, pending)
  if not self.actions[pending] then
    return true
  end
  self.actions[pending] = nil
  pending.action:dispose()
  local stopped, cause = pending.journal:dispose()
  if not stopped then
    self.last_error = { code = "unavailable", cause = cause }
  end
  return stopped
end

local function fence_action(self, pending)
  if pending.fencing then
    pending.retry_fence = true
    return
  end
  pending.fencing = true
  pending.action:detach(function(result)
    pending.fencing = false
    if not self.actions[pending] then
      return
    end
    if pending.action.admitted and pending.action.queued then
      if
        result.state ~= "accepted"
        and result.state ~= "queued"
        and result.state ~= "dispatched"
        and self.sessions[pending.subject.session] ~= nil
      then
        self.uncertain_sessions[pending.subject.session] = true
      end
      release_action(self, pending)
    elseif pending.action.admitted then
      if pending.retry_fence then
        pending.action:retry_phases()
      end
    elseif result.state == "fenced_no_effect" or not pending.action.pending then
      release_action(self, pending)
    elseif pending.retry_fence then
      pending.retry_fence = false
      fence_action(self, pending)
    end
  end)
end

local function hex_id(value)
  return type(value) == "string" and #value == 32 and value:match("^[0-9a-f]+$") ~= nil
end

local function random_id()
  local bytes, err = nvim.uv.random(16)
  if bytes == nil then
    return nil, err
  end
  return (bytes:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end))
end

local contains = Scope.contains
local within_project = Scope.within_project

local function parse_payload(payload)
  if type(payload) ~= "string" or #payload ~= 20 or payload:match("^[0-9a-f]+$") == nil then
    return nil
  end
  local before = tonumber(payload:sub(1, 16), 16)
  local limit = tonumber(payload:sub(17), 16)
  if before == nil or before > MAX_INTEGER or limit == nil or limit < 1 or limit > 50 then
    return nil
  end
  return before, limit
end

local function parse_send_payload(request)
  local payload = request.payload
  if
    type(payload) ~= "string"
    or #payload < 4
    or #payload > 8192
    or #payload % 2 ~= 0
    or payload:match("^[0-9a-f]+$") == nil
    or payload:sub(1, 2) ~= "01"
    or request.interaction ~= 1
    or type(request.payload_hash) ~= "string"
  then
    return nil
  end
  local bytes = payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)
  local text = bytes:sub(2)
  if text:find("\0", 1, true) ~= nil or nvim.fn.sha256(bytes) ~= request.payload_hash then
    return nil
  end
  return text
end

local function parse_answer_payload(request)
  local payload = request.payload
  if
    type(payload) ~= "string"
    or #payload < 20
    or #payload > 8192
    or #payload % 2 ~= 0
    or payload:match("^[0-9a-f]+$") == nil
    or request.interaction ~= 1
    or type(request.payload_hash) ~= "string"
  then
    return nil
  end
  local bytes = payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)
  local decoded = InteractionPayload.decode(bytes)
  if decoded == nil or nvim.fn.sha256(bytes) ~= request.payload_hash then
    return nil
  end
  return { sequence = decoded.sequence, option_index = decoded.option_index or bytes, payload = bytes }
end

local function parse_setting_payload(request)
  local payload = request.payload
  if
    type(payload) ~= "string"
    or #payload ~= 6
    or payload:sub(1, 2) ~= "01"
    or payload:match("^[0-9a-f]+$") == nil
    or request.interaction ~= 1
    or type(request.payload_hash) ~= "string"
  then
    return nil
  end
  local option_index, choice_index = tonumber(payload:sub(3, 4), 16), tonumber(payload:sub(5, 6), 16)
  if option_index < 1 or option_index > 3 or choice_index < 1 or choice_index > 50 then
    return nil
  end
  if nvim.fn.sha256(string.char(1, option_index, choice_index)) ~= request.payload_hash then
    return nil
  end
  return { option_index = option_index, choice_index = choice_index }
end

local function parse_queue_payload(request)
  local payload = request.payload
  if
    type(payload) ~= "string"
    or #payload < 2
    or #payload % 2 ~= 0
    or payload:match("^[0-9a-f]+$") == nil
    or payload:sub(1, 2) ~= "01"
    or type(request.payload_hash) ~= "string"
  then
    return nil
  end
  local bytes = payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)
  if nvim.fn.sha256(bytes) ~= request.payload_hash then
    return nil
  end
  local action = request.action
  if action == 5 and #bytes == 17 then
    return { id = payload:sub(3), action = action, payload = bytes }
  end
  if action == 6 and #bytes == 19 then
    local position = bytes:byte(18) * 256 + bytes:byte(19)
    return position > 0 and { id = payload:sub(3, 34), position = position, action = action, payload = bytes } or nil
  end
  if action == 7 and #bytes >= 18 then
    local text = bytes:sub(18)
    return text ~= ""
        and not text:find("\0", 1, true)
        and { id = payload:sub(3, 34), text = text, action = action, payload = bytes }
      or nil
  end
  if action == 8 and #bytes == 1 then
    return { action = action, payload = bytes }
  end
  return nil
end

local function parse_stop_payload(request)
  local payload = request.payload
  if
    type(payload) ~= "string"
    or #payload ~= 34
    or payload:sub(1, 2) ~= "01"
    or payload:match("^[0-9a-f]+$") == nil
    or request.interaction ~= 1
    or type(request.payload_hash) ~= "string"
  then
    return nil
  end
  local target = payload:sub(3)
  local bytes = payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)
  if target == string.rep("0", 32) or nvim.fn.sha256(bytes) ~= request.payload_hash then
    return nil
  end
  return target
end

local function parse_replacement_payload(request, dispatch)
  local payload = request.payload
  if
    type(payload) ~= "string"
    or #payload < 36
    or #payload > 8192
    or #payload % 2 ~= 0
    or payload:sub(1, 2) ~= "01"
    or payload:match("^[0-9a-f]+$") == nil
    or request.interaction ~= (dispatch and 0 or 1)
    or type(request.payload_hash) ~= "string"
  then
    return nil
  end
  local target = payload:sub(3, 34)
  local bytes = payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)
  if target == string.rep("0", 32) or nvim.fn.sha256(bytes) ~= request.payload_hash then
    return nil
  end
  if dispatch then
    if #payload ~= 98 then
      return nil
    end
    local entry, operation = payload:sub(35, 66), payload:sub(67, 98)
    if entry == string.rep("0", 32) or operation == string.rep("0", 32) then
      return nil
    end
    return { target = target, entry = entry, operation = operation }
  end
  local text = bytes:sub(18)
  if text == "" or text:find("\0", 1, true) ~= nil then
    return nil
  end
  return { target = target, text = text }
end

local function parse_create_payload(request, project)
  if
    type(request.payload) ~= "string"
    or #request.payload < 36
    or #request.payload > 1058
    or #request.payload % 2 ~= 0
    or request.payload:match("^[0-9a-f]+$") == nil
  then
    return nil
  end
  local bytes = request.payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)
  if
    bytes:byte(1) ~= 1
    or request.payload:sub(3, 34) == string.rep("0", 32)
    or type(request.payload_hash) ~= "string"
    or nvim.fn.sha256(bytes) ~= request.payload_hash
    or type(project) ~= "table"
  then
    return nil
  end
  local count = 0
  for key in pairs(project) do
    if key ~= "id" and key ~= "path" and key ~= "agent" then
      return nil
    end
    count = count + 1
  end
  local agent = bytes:sub(18)
  if
    count ~= 3
    or project.id ~= request.payload:sub(3, 34)
    or project.agent ~= agent
    or type(project.path) ~= "string"
    or project.path:sub(1, 1) ~= "/"
    or #project.path > 512
    or project.path:find("\0", 1, true)
    or agent == ""
    or agent:find("\0", 1, true)
    or request.interaction ~= 1
  then
    return nil
  end
  return { project = project.path, agent = agent, payload = bytes }
end

local function current(self, subject_id)
  local subject = self.subjects[subject_id]
  if subject == nil then
    return nil
  end
  local session = subject.session
  local state = session:inspect()
  if state.status == "disposed" or session.owner.sessions[state.id] ~= session then
    return nil
  end
  return subject, state
end

-- A transcript index includes private entries. Only the exact timeline item
-- projected intact on the newest page can identify a displayed answer. The
-- unread ID belongs to a live answer, so replay or gaps elsewhere in the
-- Session do not matter. Those page flags stay set for a resumed Session.
local function answer_sequence(session, state, page, before)
  if before ~= 0 or not state.unread_turn_id or not state.unread_answer_index then
    return nil
  end
  local answer = session.transcript.entries[state.unread_answer_index]
  local item = session.history.transcript_entries[answer]
  if not item or item.hidden or item.incomplete or answer.kind ~= "assistant" then
    return nil
  end
  for _, entry in ipairs(page.entries) do
    if
      session.history.entries[entry.seq] == item
      and entry.kind == "message"
      and entry.role == "assistant"
      and not entry.truncated
      and entry.text ~= ""
      and entry.text == answer.text
    then
      return entry.seq
    end
  end
  return nil
end

local function receipt_current(subject, state, turn, revision)
  return subject.answer_revision == revision
    and subject.session.history.revision == revision
    and subject.answer_turn == turn
    and state.unread_turn_id == turn
end

local function active_turn(state)
  if
    ({
      admitting = true,
      preparing = true,
      prompting = true,
      running = true,
      waiting_permission = true,
      cancelling = true,
    })[state.status]
    and hex_id(state.turn_id)
    and state.turn_id ~= string.rep("0", 32)
  then
    return state.turn_id
  end
end

-- Keep request identities even when a successor has the same displayed labels.
local function review_facts(session)
  local state, queue = session:inspect(), session:queue_inspect()
  if queue.pending or queue.uncertain or not session.permission_queue or #session.permission_queue > 0 then
    return nil
  end
  local requests = {}
  for index, pending in ipairs(session.interactions) do
    requests[index] = pending.event
  end
  return {
    turn_id = state.turn_id,
    status = state.status,
    queue = queue.revision,
    paused = queue.paused,
    permission = session.permission_event,
    requests = requests,
  }
end

local function unchanged(review, now)
  if
    not review
    or not now
    or #review.requests ~= #now.requests
    or review.turn_id ~= now.turn_id
    or review.status ~= now.status
    or review.queue ~= now.queue
    or review.paused ~= now.paused
    or review.permission ~= now.permission
  then
    return false
  end
  for index, event in ipairs(now.requests) do
    if review.requests[index] ~= event then
      return false
    end
  end
  return true
end

-- A passive refresh can arrive while a choice or fingerprint is open. Retain
-- only actual newest-page revisions with the same facts, bounded per subject.
local function remember_review(subject, page)
  local previous = subject.review
  subject.review = nil
  if
    not page.queue
    or (page.current_interactions and page.current_interactions.incomplete)
    or (page.current_permission and page.current_permission.incomplete)
    or (page.status == "waiting_permission" and not page.current_permission)
  then
    return
  end
  local review = review_facts(subject.session)
  if not review then
    return
  end
  local revisions = unchanged(previous, review) and previous.revisions or {}
  if revisions[#revisions] ~= page.revision then
    revisions[#revisions + 1] = page.revision
    if #revisions > 64 then
      table.remove(revisions, 1)
    end
  end
  review.revisions = revisions
  review.revision = page.revision
  subject.review = review
end

local function send_current(subject, expected)
  local exact = subject.projection.revision == expected
  local review = subject.review
  if review and active_turn(review) and nvim.tbl_contains(review.revisions, expected) then
    return unchanged(review, review_facts(subject.session))
  end
  -- No retained busy review can justify a revision change. Even an exact
  -- page may predate a queue save that has not published its revision yet.
  return exact and (not active_turn(subject.session:inspect()) or review_facts(subject.session) ~= nil)
end

-- The receiver confirms the verified operation on this same connection
-- after checking its live read lease again. Consume that confirmation once.
local function confirm_answer(self, pending, message, line)
  local fields = { v = true, type = true, controller_id = true, operation_id = true }
  if message.v ~= 1 or line:find("\\", 1, true) or not line:match('"v"%s*:%s*1%s*[,}]') then
    return error_result("malformed")
  end
  for key in line:gmatch('"([^"]*)"%s*:') do
    if not fields[key] then
      return error_result("malformed")
    end
    fields[key] = nil
  end
  if next(fields) or not hex_id(message.controller_id) or not hex_id(message.operation_id) then
    return error_result("malformed")
  end
  if not pending or message.controller_id ~= self.controller_id or message.operation_id ~= pending.operation_id then
    return error_result("stale_subject")
  end
  local subject, state = current(self, pending.subject_id)
  if
    subject == nil
    or subject ~= pending.subject
    or not state
    or state.agent ~= pending.agent
    or state.working_dir ~= pending.working_dir
    or not receipt_current(subject, state, pending.turn_id, pending.revision)
    or not subject.session:mark_answer_seen(pending.turn_id)
  then
    return error_result("stale_subject")
  end
  return {
    v = 1,
    type = "answer_seen",
    controller_id = message.controller_id,
    operation_id = message.operation_id,
    subject_id = pending.subject_id,
    turn_id = pending.turn_id,
    revision = subject.session.history.revision,
  }
end

local function action_scope(self, message, line, callback)
  local allowed = { v = true, type = true, controller_id = true, subject_id = true, operation_id = true }
  local seen, count = {}, 0
  if line:find("\\", 1, true) then
    nvim.schedule(function()
      callback(error_result("malformed"))
    end)
    return
  end
  for name in line:gmatch('"([a-z_]+)"%s*:') do
    if seen[name] then
      nvim.schedule(function()
        callback(error_result("malformed"))
      end)
      return
    end
    seen[name] = true
  end
  for name in pairs(message) do
    if not allowed[name] then
      nvim.schedule(function()
        callback(error_result("malformed"))
      end)
      return
    end
    count = count + 1
  end
  if
    count ~= 5
    or message.v ~= 1
    or not line:match('"v"%s*:%s*1%s*[,}]')
    or not hex_id(message.controller_id)
    or not hex_id(message.subject_id)
    or not hex_id(message.operation_id)
  then
    nvim.schedule(function()
      callback(error_result("malformed"))
    end)
    return
  end
  local subject, state = current(self, message.subject_id)
  if message.controller_id ~= self.controller_id or subject == nil or state == nil then
    nvim.schedule(function()
      callback(error_result("stale_subject"))
    end)
    return
  end
  if type(state.working_dir) ~= "string" or state.working_dir == "" or type(state.agent) ~= "string" then
    nvim.schedule(function()
      callback(error_result("unavailable"))
    end)
    return
  end
  self.pending = true
  local generation, controller_id = self.generation, self.controller_id
  local working_dir, agent = state.working_dir, state.agent
  nvim.uv.fs_realpath(working_dir, function(err, project)
    nvim.schedule(function()
      if self.disposed or self.generation ~= generation then
        return
      end
      self.pending = false
      local latest, now = current(self, message.subject_id)
      if
        self.controller_id ~= controller_id
        or latest ~= subject
        or now == nil
        or now.working_dir ~= working_dir
        or now.agent ~= agent
      then
        callback(error_result("stale_subject"))
      elseif err ~= nil or type(project) ~= "string" then
        callback(error_result("unavailable"))
      else
        callback({
          v = 1,
          type = "action_scope",
          controller_id = controller_id,
          subject_id = message.subject_id,
          operation_id = message.operation_id,
          project = project,
          agent = agent,
        })
      end
    end)
  end)
end

local function action_independence(self, message, line, callback)
  local function reject(code)
    nvim.schedule(function()
      callback(error_result(code))
    end)
  end
  local function exact(value, keys, wanted)
    if type(value) ~= "table" then
      return false
    end
    local count = 0
    for key in pairs(value) do
      if not keys[key] then
        return false
      end
      count = count + 1
    end
    return count == wanted
  end
  local top = { v = true, type = true, controller_id = true, subject_id = true, operation_id = true, unknowns = true }
  local item_keys = { controller_id = true, subject_id = true, operation_id = true }
  if
    not exact(message, top, 6)
    or message.v ~= 1
    or not line:match('"v"%s*:%s*1%s*[,}]')
    or line:find("\\", 1, true)
    or not hex_id(message.controller_id)
    or not hex_id(message.subject_id)
    or not hex_id(message.operation_id)
    or type(message.unknowns) ~= "table"
    or #message.unknowns > 50
  then
    reject("malformed")
    return
  end
  local length, seen = #message.unknowns, {}
  local indices = 0
  for key in pairs(message.unknowns) do
    if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > length then
      reject("malformed")
      return
    end
    indices = indices + 1
  end
  if indices ~= length then
    reject("malformed")
    return
  end
  for _, item in ipairs(message.unknowns) do
    if
      not exact(item, item_keys, 3)
      or not hex_id(item.controller_id)
      or not hex_id(item.subject_id)
      or not hex_id(item.operation_id)
      or seen[item.operation_id]
    then
      reject("malformed")
      return
    end
    seen[item.operation_id] = true
  end
  local counts =
    { v = 1, type = 1, unknowns = 1, controller_id = length + 1, subject_id = length + 1, operation_id = length + 1 }
  for name in line:gmatch('"([a-z_]+)"%s*:') do
    if counts[name] == nil or counts[name] == 0 then
      reject("malformed")
      return
    end
    counts[name] = counts[name] - 1
  end
  for _, count in pairs(counts) do
    if count ~= 0 then
      reject("malformed")
      return
    end
  end
  local target = current(self, message.subject_id)
  if message.controller_id ~= self.controller_id or target == nil then
    reject("stale_subject")
    return
  end
  local independent = {}
  for _, item in ipairs(message.unknowns) do
    local previous = self.seen_subjects[item.subject_id]
    local prior = previous and previous.controller_id == item.controller_id and self.sessions[previous.session] or nil
    -- Each live Session keeps all bindings ever allocated to it, including
    -- through controller replacement. A foreign editor cannot own this object.
    local bindings = target.session.phone_subjects
    local foreign = previous == nil
      and item.controller_id ~= self.controller_id
      and bindings ~= nil
      and bindings[message.subject_id] == self.controller_id
      and bindings[item.subject_id] == nil
    local ended = previous ~= nil
      and previous.controller_id == item.controller_id
      and previous.session == nil
      and bindings ~= nil
      and bindings[item.subject_id] == nil
    if
      foreign
      or ended
      or (prior ~= nil and prior.id ~= nil and current(self, prior.id) == prior and prior.session ~= target.session)
    then
      independent[#independent + 1] = item.operation_id
    end
  end
  nvim.schedule(function()
    callback({
      v = 1,
      type = "action_independence",
      controller_id = message.controller_id,
      subject_id = message.subject_id,
      operation_id = message.operation_id,
      independent = independent,
    })
  end)
end

local function action_commit(self, message, line, callback)
  local pending = self.pending_action
  if pending == nil or pending.authorize == nil or pending.commit ~= nil then
    nvim.schedule(function()
      callback(error_result("unavailable"))
    end)
    return
  end
  local fields =
    { v = true, type = true, controller_id = true, operation_id = true, gate_id = true, remaining_ms = true }
  local count, seen = 0, {}
  if line:find("\\", 1, true) then
    nvim.schedule(function()
      callback(error_result("malformed"))
    end)
    return
  end
  for name in line:gmatch('"([a-z_]+)"%s*:') do
    if seen[name] then
      nvim.schedule(function()
        callback(error_result("malformed"))
      end)
      return
    end
    seen[name] = true
  end
  for name in pairs(message) do
    if not fields[name] then
      nvim.schedule(function()
        callback(error_result("malformed"))
      end)
      return
    end
    count = count + 1
  end
  local remaining = message.remaining_ms
  if
    count ~= 6
    or message.v ~= 2
    or not line:match('"v"%s*:%s*2%s*[,}]')
    or message.controller_id ~= self.controller_id
    or message.operation_id ~= pending.operation_id
    or not hex_id(message.gate_id)
    or message.gate_id == string.rep("0", 32)
    or self.registration ~= pending.registration
    or type(remaining) ~= "number"
    or remaining <= 0
    or remaining > 5000
    or remaining % 1 ~= 0
    or not line:match('"remaining_ms"%s*:%s*%d+%s*[,}]')
  then
    nvim.schedule(function()
      callback(error_result("malformed"))
    end)
    return
  end
  local registration = pending.registration
  local gate_options = {
    controller = registration.pipe,
    receiver_process = registration.process,
    clock = registration.clock,
    started = pending.started,
    remaining_ms = remaining,
    payload_hash = pending.identity.payload_hash,
    controller_id = message.controller_id,
    operation_id = message.operation_id,
    gate_id = message.gate_id,
  }
  local gate
  if pending.selection then
    gate_options.registry = pending.registry
    gate_options.subject_id = pending.identity.subject_id
    gate_options.project = pending.selection.project
    gate_options.agent = pending.selection.agent
    gate_options.payload = pending.selection.payload
    gate = AdmissionGate.registered_create(gate_options)
  else
    gate_options.session = pending.subject.session
    gate_options.projection = pending.subject.projection
    local identity = pending.identity
    gate_options.expected_revision = identity.expected_revision
    if identity.action == 3 or identity.action == 10 then
      -- current() checks the signed review before admission. Pin the gate to
      -- this exact snapshot through the synchronous Session transition.
      gate_options.expected_revision = pending.subject.projection.revision
    end
    gate_options.answer = pending.answer
    gate_options.closing = pending.closing
    gate_options.setting = pending.setting
    gate_options.stop_turn_id = pending.stop_turn_id
    gate_options.replacement = pending.replacement
    gate_options.queue = pending.queue
    gate = AdmissionGate.registered(gate_options)
  end
  if gate == nil then
    nvim.schedule(function()
      callback(error_result("unavailable"))
    end)
    return
  end
  self.pending = true
  pending.commit = callback
  pending.authorize({
    gate = gate,
    revision = gate_options.expected_revision,
    release = function() end,
  })
end

local function queued_commit(self, message, line, callback)
  local pending = self.queued_actions[message.operation_id]
  local fields = {
    v = true,
    type = true,
    controller_id = true,
    subject_id = true,
    operation_id = true,
    gate_id = true,
    remaining_ms = true,
    grant_id = true,
    grant_revision = true,
    receiver_identity = true,
  }
  local count, seen = 0, {}
  if line:find("\\", 1, true) then
    callback(error_result("malformed"))
    return
  end
  for name in line:gmatch('"([a-z_]+)"%s*:') do
    if seen[name] then
      callback(error_result("malformed"))
      return
    end
    seen[name] = true
  end
  for name in pairs(message) do
    if not fields[name] then
      callback(error_result("malformed"))
      return
    end
    count = count + 1
  end
  local remaining = message.remaining_ms
  local origin = pending and pending.entry.phone_origin
  if
    count ~= 10
    or message.v ~= 2
    or not line:match('"v"%s*:%s*2%s*[,}]')
    or pending == nil
    or pending.authorized
    or self.sessions[pending.subject.session] ~= pending.subject
    or self.uncertain_sessions[pending.subject.session]
    or self.registration ~= pending.registration
    or message.controller_id ~= self.controller_id
    or message.subject_id ~= pending.subject.id
    or message.operation_id ~= pending.entry.id
    or not hex_id(message.gate_id)
    or message.gate_id == string.rep("0", 32)
    or type(remaining) ~= "number"
    or remaining <= 0
    or remaining > 5000
    or remaining % 1 ~= 0
    or not line:match('"remaining_ms"%s*:%s*%d+%s*[,}]')
    or type(origin) ~= "table"
    or message.grant_id ~= origin.grant_id
    or message.grant_revision ~= origin.grant_revision
    or message.receiver_identity ~= origin.receiver_identity
  then
    callback(error_result("unavailable"))
    return
  end
  local registration = pending.registration
  local gate = AdmissionGate.registered_queued({
    controller = registration.pipe,
    receiver_process = registration.process,
    clock = registration.clock,
    started = pending.started,
    remaining_ms = remaining,
    payload_hash = nvim.fn.sha256("queued-phone:" .. pending.entry.id),
    controller_id = message.controller_id,
    operation_id = pending.entry.id,
    gate_id = message.gate_id,
    session = pending.subject.session,
    origin = origin,
  })
  if gate == nil then
    callback(error_result("unavailable"))
    return
  end
  self.pending, pending.authorized = true, true
  pending.deliver(gate, function(sent)
    pending.settled = true
    if self.generation == pending.generation and self.registration == pending.registration then
      self.pending = false
      callback(
        sent and { v = 1, type = "queued_dispatched", operation_id = pending.entry.id } or error_result("unavailable")
      )
    end
  end)
end

local function authorize_queued(self, subject, entry, deliver)
  if
    self.disposed
    or self.registration == nil
    or self.controller_id == nil
    or subject.id == nil
    or self.queued_actions[entry.id] ~= nil
    or self.uncertain_sessions[subject.session]
    or type(entry.phone_origin) ~= "table"
  then
    return false
  end
  local started = BootClock.sample(self.registration.clock)
  if started == nil then
    return false
  end
  local pending = {
    entry = nvim.deepcopy(entry),
    subject = subject,
    registration = self.registration,
    controller_id = self.controller_id,
    subject_id = subject.id,
    generation = self.generation,
    started = started,
    deliver = deliver,
  }
  self.queued_actions[entry.id] = pending
  local function fail()
    if self.queued_actions[entry.id] ~= pending then
      return
    end
    self.queued_actions[entry.id] = nil
    if not pending.authorized then
      deliver(nil)
    end
  end
  local state = subject.session:inspect()
  nvim.uv.fs_realpath(state.working_dir, function(err, project)
    nvim.schedule(function()
      local current = subject.session:inspect()
      if
        err ~= nil
        or type(project) ~= "string"
        or self.disposed
        or self.generation ~= pending.generation
        or self.registration ~= pending.registration
        or subject.id ~= pending.subject_id
        or self.sessions[subject.session] ~= subject
        or current.working_dir ~= state.working_dir
        or current.agent ~= state.agent
        or subject.session.owner.sessions[state.id] ~= subject.session
      then
        fail()
        return
      end
      local origin = pending.entry.phone_origin
      local argv = nvim.list_extend(nvim.deepcopy(self.service), {
        "phone-control",
        "dispatch-queued",
        "--controller-id",
        pending.controller_id,
        "--subject-id",
        pending.subject_id,
        "--entry-id",
        entry.id,
        "--grant-id",
        origin.grant_id,
        "--grant-revision",
        tostring(origin.grant_revision),
        "--receiver-identity",
        origin.receiver_identity,
        "--project",
        project,
        "--agent",
        state.agent,
      })
      local env = {}
      for _, key in ipairs({
        "PATH",
        "HOME",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_STATE_HOME",
        "XDG_CACHE_HOME",
        "LANG",
        "LOUISELM_CAPTURE_CONFIG_DIR",
        "LOUISELM_CAPTURE_DATA_DIR",
        "LOUISELM_CAPTURE_STATE_DIR",
      }) do
        if nvim.env[key] ~= nil then
          env[key] = nvim.env[key]
        end
      end
      local spawned, process = pcall(
        nvim.system,
        argv,
        { text = true, timeout = 10000, clear_env = true, env = env },
        function(result)
          nvim.schedule(function()
            if self.queued_actions[entry.id] ~= pending then
              return
            end
            if result.code ~= 0 or not pending.settled then
              fail()
            else
              self.queued_actions[entry.id] = nil
            end
          end)
        end
      )
      if not spawned or process == nil then
        self.last_error = { code = "unavailable", cause = process }
        fail()
      else
        pending.process = process
      end
    end)
  end)
  return true
end

local function allocate(self, subject, requested)
  local id, err = requested, nil
  if id == nil then
    id, err = random_id()
  end
  if id == nil or id == string.rep("0", 32) or self.seen_subjects[id] then
    return nil, err or "subject identity collision"
  end
  local bindings = subject.session.phone_subjects or {}
  if bindings[id] ~= nil then
    return nil, "subject identity collision"
  end
  bindings[id] = self.controller_id
  subject.session.phone_subjects = bindings
  self.seen_subjects[id] = { controller_id = self.controller_id, session = subject.session }
  subject.identities = subject.identities or {}
  subject.identities[#subject.identities + 1] = id
  subject.id = id
  self.subjects[id] = subject
  return id
end

---Attach a fresh receiver-issued controller identity to this connection.
---@param controller_id string Receiver-issued random identity.
---@param registration? table Fresh receiver registration bound to the original connection.
---@return boolean attached
---@return string? error_message Invalid identity or subject allocation failure.
function Controller:attach(controller_id, registration)
  if self.disposed or not hex_id(controller_id) then
    return false, "invalid controller identity"
  end
  if self.seen_controllers[controller_id] then
    return false, "controller identity was already used"
  end
  local detached, detach_error = self:detach()
  if not detached then
    return false, detach_error
  end
  self.seen_controllers[controller_id] = true
  self.controller_id = controller_id
  self.registration = registration
  for _, subject in pairs(self.sessions) do
    local id, err = allocate(self, subject)
    if id == nil then
      self:detach()
      return false, err
    end
  end
  for pending in pairs(self.actions) do
    if pending.action.admitted then
      pending.action:retry_phases()
    elseif pending.action.pending then
      fence_action(self, pending)
    end
  end
  return true
end

---Observe one Session for the lifetime of this controller owner.
---@param session louiselm.session.Session Exact registry-owned Session.
---@return string? subject_id Current connection's identity, if attached.
---@return string? error_message Random identity or disconnected controller.
function Controller:track(session)
  local subject = self.sessions[session]
  if subject == nil then
    local initial = session:inspect()
    local awaiting_initial = initial.status == "starting"
    subject = {
      session = session,
      projection = Projection.new(function()
        return session:inspect().status
      end, initial.status ~= "configuring" and initial.config_options or nil),
    }
    subject.projection.revision = session.history.revision
    self.sessions[session] = subject
    subject.queue_authorizer = function(entry, deliver)
      return authorize_queued(self, subject, entry, deliver)
    end
    session.phone_queue_authorizers = session.phone_queue_authorizers or {}
    session.phone_queue_authorizers[self] = subject.queue_authorizer
    if type(session.on) == "function" then
      subject.unsubscribe = session:on(function(event)
        if event.type == "answer_seen" or event.type == "state_changed" then
          Discovery.observe(self, session, subject.id)
        end
        if event.type == "queue_changed" then
          report_queue(self, session)
        end
        if event.type == "config_options_changed" and session:inspect().status == "configuring" then
          -- An unsolicited update cannot acknowledge an outstanding desktop request.
          subject.projection:record({ type = "config_options_changed", data = {} })
        else
          subject.projection:record(event)
        end
        if awaiting_initial and event.type == "state_changed" and event.data.status == "ready" then
          awaiting_initial = false
          subject.projection:record({ type = "config_options_changed", data = session:inspect().config_options })
        end
        subject.projection.revision = session.history.revision
      end)
    end
    report_queue(self, session)
  end
  if self.controller_id == nil then
    return nil, "controller is not attached"
  end
  if subject.id == nil then
    local creating = self.creating
    if creating ~= nil then
      local state = session:inspect()
      if
        session.owner == creating.registry
        and state.agent == creating.agent
        and state.working_dir == creating.project
      then
        return allocate(self, subject, creating.subject_id)
      end
    end
    return allocate(self, subject)
  end
  return subject.id
end

---Stop observing a Session after its registry removes it.
---@param session louiselm.session.Session Removed Session incarnation.
function Controller:untrack(session)
  local subject = self.sessions[session]
  if subject == nil then
    return
  end
  if self.pending_receipt and self.pending_receipt.subject == subject then
    self.pending_receipt = nil
  end
  if subject.id ~= nil then
    self.subjects[subject.id] = nil
    if self.list_snapshot and self.list_snapshot[subject.id] then
      self.list_snapshot = nil
    end
  end
  if subject.unsubscribe ~= nil then
    subject.unsubscribe()
  end
  if session.phone_queue_authorizers ~= nil then
    session.phone_queue_authorizers[self] = nil
    if next(session.phone_queue_authorizers) == nil then
      session.phone_queue_authorizers = nil
    end
  end
  for _, id in ipairs(subject.identities or {}) do
    self.seen_subjects[id].session = nil
  end
  self.sessions[session] = nil
  self.uncertain_sessions[session] = nil
end

local function prepare_creation(self, grant, request, selection, attached, generation, finish)
  if
    not contains(grant.groups, "operate_sessions")
    or not contains(grant.agents, selection.agent)
    or not self.agents[selection.agent]
  then
    finish(error_result("out_of_scope"))
    return
  end
  local registry = type(self.registry) == "function" and self.registry() or self.registry
  if type(registry) ~= "table" or self.seen_subjects[request.subject_id] then
    finish(error_result("stale_subject"))
    return
  end
  nvim.uv.fs_realpath(selection.project, function(err, canonical)
    nvim.schedule(function()
      if self.disposed or self.generation ~= generation then
        return
      end
      if err ~= nil or canonical ~= selection.project or not within_project(grant.projects, canonical) then
        finish(error_result("out_of_scope"))
        return
      end
      if self.controller_id ~= attached or self.registration == nil or self.seen_subjects[request.subject_id] then
        finish(error_result("stale_subject"))
        return
      end
      local identity = {
        operation_id = request.operation_id,
        receiver_identity = request.receiver_identity,
        controller_id = attached,
        subject_id = request.subject_id,
        action = 51,
        payload_hash = request.payload_hash,
        grant_id = request.grant_id,
        grant_revision = request.grant_revision,
        period_id = request.period_id,
        expected_revision = 0,
        project = canonical,
        agent = selection.agent,
        recorded_at_ms = os.time() * 1000,
      }
      local journal = ActionJournal.new({ service = self.service })
      local pending = {
        operation_id = request.operation_id,
        journal = journal,
        identity = identity,
        selection = selection,
        registry = registry,
        registration = self.registration,
      }
      local action
      action = Creation.new({
        journal = journal,
        generation = pending.registration.generation,
        controller = self,
        registry = registry,
        on_created = self.on_created,
        current = function()
          local now = type(self.registry) == "function" and self.registry() or self.registry
          if
            self.generation ~= generation
            or self.controller_id ~= attached
            or self.registration ~= pending.registration
            or now ~= registry
            or registry.disposed
            or not registry.definitions[selection.agent]
            or self.seen_subjects[request.subject_id]
          then
            return false, "stale_subject"
          end
          return true
        end,
        authorize = function(done)
          pending.authorize, pending.started = done, BootClock.sample(pending.registration.clock)
          if pending.started == nil then
            done(nil)
            return
          end
          finish({
            v = 1,
            type = "action_prepared",
            controller_id = attached,
            subject_id = request.subject_id,
            operation_id = request.operation_id,
          })
        end,
        on_terminal = function(outcome)
          if outcome == "unknown" and action.session ~= nil then
            self.uncertain_sessions[action.session] = true
          end
          release_action(self, pending)
        end,
      })
      pending.action = action
      self.pending_action = pending
      self.actions[pending] = true
      action:start(identity, selection, function(outcome)
        if self.pending_action == pending then
          self.pending_action = nil
        end
        if not action.admitted and not action.pending then
          release_action(self, pending)
        end
        if self.disposed or self.generation ~= generation then
          return
        end
        if pending.commit ~= nil then
          self.pending = false
          pending.commit(outcome)
        else
          finish(outcome)
        end
      end)
    end)
  end)
end

---Verify and serve a single socket line asynchronously. No response carries raw errors.
---@param line string Original bounded JSON line, without its newline.
---@param callback fun(result: table) Called once on the main loop while connected.
function Controller:read(line, callback)
  if self.disposed or self.controller_id == nil or self.pending then
    nvim.schedule(function()
      callback(error_result("unavailable"))
    end)
    return
  end
  local receipt = self.pending_receipt
  self.pending_receipt = nil
  if type(line) ~= "string" or #line + 1 > MAX_LINE then
    nvim.schedule(function()
      callback(error_result("malformed"))
    end)
    return
  end
  local ok, message = pcall(nvim.json.decode, line)
  if not ok then
    self.last_error = { code = "malformed", cause = message }
    nvim.schedule(function()
      callback(error_result("malformed"))
    end)
    return
  end
  if type(message) == "table" and message.type == "confirm_answer_seen" then
    local generation = self.generation
    self.pending = true
    nvim.schedule(function()
      if not self.disposed and self.generation == generation then
        local result = confirm_answer(self, receipt, message, line)
        self.pending = false
        callback(result)
      end
    end)
    return
  end
  if type(message) == "table" and message.type == "action_scope" then
    action_scope(self, message, line, callback)
    return
  end
  if type(message) == "table" and message.type == "action_independence" then
    action_independence(self, message, line, callback)
    return
  end
  if type(message) == "table" and message.type == "action_commit" then
    action_commit(self, message, line, callback)
    return
  end
  if type(message) == "table" and message.type == "queued_commit" then
    queued_commit(self, message, line, callback)
    return
  end
  if type(message) ~= "table" or type(message.request) ~= "table" or type(message.grant) ~= "table" then
    nvim.schedule(function()
      callback(error_result("malformed"))
    end)
    return
  end
  local request, grant = message.request, message.grant
  local marking = message.type == "mark_answer_seen" and request.action == 89
  local listing = message.type == "list_sessions" and request.action == 49
  local selecting = message.type == "list_selection" and request.action == 50
  local creating = message.type == "create_session" and request.action == 51
  local reading_settings = message.type == "read_settings" and request.action == 12
  local closing = message.type == "close_session" and request.action == 14
  local changing_setting = message.type == "set_setting" and request.action == 13
  local sending = message.type == "send_prompt" and request.action == 3
  local answering = message.type == "answer_question" and request.action == 4
  local stopping = message.type == "stop_turn" and request.action == 9
  local replacing = (message.type == "stop_and_send" and request.action == 10)
    or (message.type == "dispatch_replacement" and request.action == 11)
  local queueing = (message.type == "queue_cancel" and request.action == 5)
    or (message.type == "queue_move" and request.action == 6)
    or (message.type == "queue_replace" and request.action == 7)
    or (message.type == "queue_continue" and request.action == 8)
  local writing = closing or sending or answering or stopping or replacing or queueing or changing_setting
  if (writing or creating) and self.registration == nil then
    nvim.schedule(function()
      callback(error_result("unsupported"))
    end)
    return
  end
  if
    message.v ~= 1
    or not (
      listing
      or marking
      or selecting
      or creating
      or reading_settings
      or writing
      or (message.type == "read_session" and request.action == 1)
    )
  then
    nvim.schedule(function()
      callback(error_result("unsupported"))
    end)
    return
  end
  local before, limit
  local seen_turn
  if marking then
    local payload = request.payload
    if
      type(payload) == "string"
      and payload:sub(1, 2) == "01"
      and hex_id(payload:sub(3))
      and payload:sub(3) ~= string.rep("0", 32)
      and request.interaction == 0
      and request.operation_id ~= string.rep("0", 32)
      and request.subject_id ~= string.rep("0", 32)
    then
      seen_turn = payload:sub(3)
      before, limit = 0, 1
    end
  elseif closing then
    if
      request.payload == "01"
      and request.payload_hash == nvim.fn.sha256(string.char(1))
      and request.interaction == 1
      and request.operation_id ~= string.rep("0", 32)
      and request.subject_id ~= string.rep("0", 32)
      and request.controller_id ~= string.rep("0", 32)
    then
      before, limit = 0, 1
    end
  elseif creating or queueing then
    before, limit = 0, 1
  else
    before, limit = parse_payload(request.payload)
  end
  if reading_settings and request.payload == "01" then
    before, limit = 0, 1
  end
  local send_text = sending and parse_send_payload(request) or nil
  local answer = answering and parse_answer_payload(request) or nil
  local setting = changing_setting and parse_setting_payload(request) or nil
  local stop_turn_id = stopping and parse_stop_payload(request) or nil
  local replacement = replacing and parse_replacement_payload(request, request.action == 11) or nil
  local queue_request = queueing and parse_queue_payload(request) or nil
  local selection = creating and parse_create_payload(request, message.create_project) or nil
  if (sending and send_text ~= nil) or answer ~= nil or setting ~= nil or stop_turn_id ~= nil or replacement ~= nil then
    before, limit = 0, 1
  end
  if listing or selecting then
    before, limit = nil, nil
    local payload = request.payload
    if type(payload) == "string" and #payload == 34 and payload:match("^[0-9a-f]+$") then
      before, limit = 0, tonumber(payload:sub(33), 16)
      if
        request.subject_id ~= string.rep("0", 32)
        or request.expected_revision ~= 0
        or limit == nil
        or limit < 1
        or limit > 50
      then
        before = nil
      end
    end
  end
  local expected = request.expected_revision
  if
    before == nil
    or (creating and selection == nil)
    or (creating and (request.subject_id == string.rep("0", 32) or expected ~= 0 or self.pending_action ~= nil))
    or (reading_settings and (request.payload ~= "01" or expected == 0))
    or (writing and ((sending and send_text == nil) or (answering and answer == nil) or (changing_setting and setting == nil) or (stopping and stop_turn_id == nil) or (replacing and replacement == nil) or (queueing and queue_request == nil) or self.pending_action ~= nil))
    or not hex_id(request.subject_id)
    or not hex_id(request.operation_id)
    or type(expected) ~= "number"
    or expected < 0
    or expected > MAX_INTEGER
    or expected % 1 ~= 0
    or ((writing or marking) and expected == 0)
  then
    nvim.schedule(function()
      callback(error_result("malformed"))
    end)
    return
  end
  local attached = self.controller_id
  self.pending = true
  local generation = self.generation
  local function finish(result)
    if self.disposed or self.generation ~= generation then
      return
    end
    self.pending = false
    self.process = nil
    callback(result)
  end
  local argv = nvim.list_extend(nvim.deepcopy(self.service), { "phone-control", "verify" })
  local env = {}
  for _, key in ipairs({
    "PATH",
    "HOME",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
    "XDG_CACHE_HOME",
    "LANG",
    "LOUISELM_CAPTURE_CONFIG_DIR",
    "LOUISELM_CAPTURE_DATA_DIR",
    "LOUISELM_CAPTURE_STATE_DIR",
  }) do
    if nvim.env[key] ~= nil then
      env[key] = nvim.env[key]
    end
  end
  local spawned, process = pcall(nvim.system, argv, {
    stdin = line .. "\n",
    text = true,
    timeout = 5000,
    cwd = nvim.uv.cwd(),
    clear_env = true,
    env = env,
  }, function(result)
    nvim.schedule(function()
      if self.disposed or self.generation ~= generation then
        return
      end
      local output = type(result.stdout) == "string" and result.stdout:match("^%s*(.-)%s*$") or ""
      if result.code ~= 0 or #output > 512 then
        finish(error_result("unavailable"))
        return
      end
      if output ~= '{"v":1,"type":"verified"}' then
        local code = output:match('^%{"v":1,"type":"error","code":"([a-z_]+)"%}$')
        finish(error_result(codes[code] and code or "unavailable"))
        return
      end
      if listing or selecting then
        if self.controller_id ~= attached or message.controller_id ~= attached or request.controller_id ~= attached then
          finish(error_result("stale_subject"))
        elseif not contains(grant.groups, "read") then
          finish(error_result("out_of_scope"))
        else
          if listing then
            Discovery.list(self, grant, request, finish)
          else
            Discovery.agents(self, grant, request, finish)
          end
        end
        return
      end
      if creating then
        if self.controller_id ~= attached or message.controller_id ~= attached or request.controller_id ~= attached then
          finish(error_result("stale_subject"))
        else
          prepare_creation(self, grant, request, selection, attached, generation, finish)
        end
        return
      end
      local subject, state = current(self, request.subject_id)
      if
        subject == nil
        or state == nil
        or self.controller_id ~= attached
        or message.controller_id ~= attached
        or request.controller_id ~= attached
      then
        finish(error_result("stale_subject"))
        return
      end
      if
        not contains(grant.groups, writing and "operate_sessions" or "read")
        or not contains(grant.agents, state.agent)
        or ((closing or changing_setting) and not contains(grant.groups, "read"))
      then
        finish(error_result("out_of_scope"))
        return
      end
      local working_dir, agent = state.working_dir, state.agent
      if type(working_dir) ~= "string" or working_dir == "" then
        finish(error_result("unavailable"))
        return
      end
      nvim.uv.fs_realpath(working_dir, function(path_error, canonical)
        nvim.schedule(function()
          if self.disposed or self.generation ~= generation then
            return
          end
          local now, latest = current(self, request.subject_id)
          if
            now ~= subject
            or latest == nil
            or latest.working_dir ~= working_dir
            or latest.agent ~= agent
            or self.controller_id ~= attached
          then
            finish(error_result("stale_subject"))
          elseif path_error ~= nil or type(canonical) ~= "string" then
            finish(error_result("unavailable"))
          elseif not within_project(grant.projects, canonical) then
            finish(error_result("out_of_scope"))
          elseif marking then
            if not receipt_current(subject, latest, seen_turn, expected) then
              finish(error_result("stale_subject"))
              return
            end
            self.pending_receipt = {
              subject = subject,
              subject_id = request.subject_id,
              operation_id = request.operation_id,
              agent = agent,
              working_dir = working_dir,
              turn_id = seen_turn,
              revision = expected,
            }
            finish({
              v = 1,
              type = "answer_seen_prepared",
              controller_id = attached,
              operation_id = request.operation_id,
            })
          elseif reading_settings then
            if expected ~= subject.projection.revision then
              finish(error_result("stale_subject"))
            else
              local result = {
                v = 1,
                type = "session_settings",
                controller_id = attached,
                subject_id = request.subject_id,
                operation_id = request.operation_id,
                revision = expected,
                options = latest.status == "ready" and Projection.setting_choices(latest.config_options or {}) or {},
              }
              if hex_id(subject.session.turn_config_id) and type(subject.session.turn_config_options) == "table" then
                result.turn = {
                  id = subject.session.turn_config_id,
                  settings = Projection.turn_settings(subject.session.turn_config_options),
                }
              end
              finish(result)
            end
          elseif writing then
            if sending and not send_current(subject, expected) then
              finish(error_result("stale_subject"))
              return
            end
            if answer ~= nil then
              if type(subject.history_subject) ~= "string" or subject.history_subject == "" then
                finish(error_result("stale_subject"))
                return
              end
              answer.subject = subject.history_subject
            end
            local identity = {
              operation_id = request.operation_id,
              receiver_identity = request.receiver_identity,
              controller_id = attached,
              subject_id = request.subject_id,
              action = request.action,
              payload_hash = request.payload_hash,
              grant_id = request.grant_id,
              grant_revision = request.grant_revision,
              period_id = request.period_id,
              expected_revision = expected,
              project = canonical,
              agent = agent,
              recorded_at_ms = os.time() * 1000,
            }
            local journal = ActionJournal.new({ service = self.service })
            local pending = {
              operation_id = request.operation_id,
              journal = journal,
              subject = subject,
              identity = identity,
              answer = answer,
              closing = closing,
              setting = setting,
              stop_turn_id = stop_turn_id,
              replacement = replacement,
              queue = queue_request,
              registration = self.registration,
            }
            self.pending_action = pending
            local action = Action.new({
              journal = journal,
              generation = pending.registration.generation,
              session = subject.session,
              projection = subject.projection,
              on_terminal = function(outcome)
                if outcome == "unknown" and self.sessions[subject.session] ~= nil then
                  self.uncertain_sessions[subject.session] = true
                end
                release_action(self, pending)
              end,
              current = function()
                if
                  self.generation ~= generation
                  or self.controller_id ~= attached
                  or self.registration ~= pending.registration
                  or current(self, request.subject_id) ~= subject
                then
                  return false, "stale_subject"
                end
                if (sending or request.action == 10) and not send_current(subject, expected) then
                  return false, "stale_subject"
                end
                -- Veto of an acknowledged replacement is a different confirmation.
                if stopping and expected ~= subject.projection.revision then
                  if
                    expected > subject.projection.revision or active_turn(subject.session:inspect()) ~= stop_turn_id
                  then
                    return false, "stale_subject"
                  end
                end
                if closing then
                  local session, review = subject.session, subject.review
                  local state_now = session:inspect()
                  if
                    not review
                    or review.revision ~= expected
                    or not unchanged(review, review_facts(session))
                    or session.disposal_callbacks
                    or state_now.status == "disposing"
                  then
                    return false, "stale_subject"
                  end
                end
                if self.uncertain_sessions[subject.session] then
                  return false, "unavailable"
                end
                for prior in pairs(self.actions) do
                  if
                    prior ~= pending
                    and prior.subject.session == subject.session
                    and prior.action.admitted
                    and not (closing and nvim.tbl_contains({ 3, 9, 10, 11, 13, 51 }, prior.identity.action))
                    and not ((answering or stopping or replacing or queueing) and prior.identity.action == 3)
                    and not (sending and prior.identity.action == 3 and subject.session:inspect().status ~= "ready")
                    and not (
                      replacement ~= nil
                      and replacement.operation == prior.identity.operation_id
                      and prior.identity.action == 10
                    )
                  then
                    return false, "unavailable"
                  end
                end
                return true
              end,
              authorize = function(done)
                pending.authorize, pending.started = done, BootClock.sample(pending.registration.clock)
                if pending.started == nil then
                  done(nil)
                  return
                end
                finish({
                  v = 1,
                  type = "action_prepared",
                  controller_id = attached,
                  subject_id = request.subject_id,
                  operation_id = request.operation_id,
                })
              end,
            })
            pending.action = action
            self.actions[pending] = true
            local function completed(outcome)
              if self.pending_action == pending then
                self.pending_action = nil
              end
              if
                (answering or stopping or changing_setting or action.queued)
                and action.admitted
                and outcome.state ~= "accepted"
                and outcome.state ~= "queued"
                and outcome.state ~= "dispatched"
              then
                self.uncertain_sessions[subject.session] = true
              end
              if queueing and action.admitted and outcome.state ~= "completed" then
                self.uncertain_sessions[subject.session] = true
              end
              if
                (
                  answering
                  or queueing
                  or action.queued
                  or ((stopping or changing_setting) and outcome.state ~= "accepted")
                  or not action.admitted
                )
                and not action.pending
                and not release_action(self, pending)
              then
                outcome = error_result("unavailable")
              end
              if self.disposed or self.generation ~= generation then
                return
              end
              if pending.commit ~= nil then
                self.pending = false
                pending.commit(outcome)
              else
                finish(outcome)
              end
            end
            if closing then
              action:close(identity, completed)
            elseif queue_request ~= nil then
              action:queue(identity, queue_request, completed)
            elseif replacement ~= nil then
              action:replacement(identity, replacement, completed)
            elseif stop_turn_id ~= nil then
              action:stop(identity, stop_turn_id, completed)
            elseif answer ~= nil then
              action:answer(identity, answer, completed)
            elseif setting ~= nil then
              action:setting(identity, setting, completed)
            else
              action:send(identity, send_text, completed)
            end
          else
            self.cancel_history = subject.session.history:read({
              subject = (before ~= 0 or expected ~= 0) and subject.history_subject or nil,
              before = before,
              limit = limit,
              revision = expected,
            }, function(page, page_error)
              if self.disposed or self.generation ~= generation then
                return
              end
              self.cancel_history = nil
              local still, state_now = current(self, request.subject_id)
              if
                still ~= subject
                or state_now == nil
                or state_now.working_dir ~= working_dir
                or state_now.agent ~= agent
                or self.controller_id ~= attached
              then
                finish(error_result("stale_subject"))
              elseif page == nil then
                finish(error_result(codes[page_error] and page_error or "unavailable"))
              elseif page.revision ~= subject.projection.revision then
                finish(error_result("stale_subject"))
              else
                subject.history_subject = page.subject
                page.subject = nil
                page.settings = nvim.deepcopy(subject.projection.settings)
                page.stop_turn_id = active_turn(state_now)
                if type(subject.session.queue_inspect) == "function" then
                  page.queue = Projection.queue(subject.session:queue_inspect())
                  local queue = page.queue
                  for _, entry in ipairs(queue.entries) do
                    page.complete = page.complete and not entry.truncated
                  end
                  if queue.active ~= nil then
                    page.complete = page.complete and not queue.active.entry.truncated
                  end
                  if queue.replacement ~= nil then
                    page.complete = page.complete and not queue.replacement.entry.truncated
                  end
                end
                page.v, page.type = 5, "session_page"
                page.project_path = Discovery.long_project_path(canonical)
                page.context = Projection.context(state_now.context)
                local owner = subject.session.owner
                page.limits = Projection.limits(owner.inspect_agent_limits and owner:inspect_agent_limits(agent) or nil)
                page.failure = Discovery.failure_kind(state_now.session_failure)
                page.failure_resets_at = Discovery.failure_reset(state_now.session_failure)
                page.unread_turn_id = state_now.unread_turn_id
                page.answer_seq = answer_sequence(subject.session, state_now, page, before)
                page.controller_id, page.subject_id, page.operation_id =
                  attached, request.subject_id, request.operation_id
                if #nvim.json.encode(page) + 1 > MAX_LINE then
                  finish(error_result("unavailable"))
                else
                  if before == 0 then
                    remember_review(subject, page)
                  end
                  if page.answer_seq then
                    subject.answer_revision, subject.answer_turn = page.revision, page.unread_turn_id
                  end
                  finish(page)
                end
              end
            end, true)
          end
        end)
      end)
    end)
  end)
  if not spawned then
    self.last_error = { code = "unavailable", cause = process }
    nvim.schedule(function()
      finish(error_result("unavailable"))
    end)
  else
    self.process = process
  end
end

---Invalidate the connection and its subject identities; late callbacks are ignored.
---@return boolean detached
---@return string? error_message Cancellation failure, without process details.
function Controller:detach()
  self.generation = self.generation + 1
  self.controller_id = nil
  self.list_revision = 0
  self.list_snapshot = nil
  self.pending_receipt = nil
  self.registration = nil
  self.subjects = {}
  self.pending = false
  local failure
  if self.cancel_history ~= nil then
    self.cancel_history()
    self.cancel_history = nil
  end
  if self.pending_action ~= nil then
    local pending = self.pending_action
    self.pending_action = nil
    if not pending.action.admitted then
      fence_action(self, pending)
    end
  end
  for _, subject in pairs(self.sessions) do
    subject.id = nil
    subject.history_subject = nil
    subject.review = nil
    subject.answer_revision, subject.answer_turn = nil, nil
  end
  for id, queued in pairs(self.queued_actions) do
    self.queued_actions[id] = nil
    if not queued.authorized then
      queued.deliver(nil)
    end
    if queued.process ~= nil then
      local stopped, cause = pcall(queued.process.kill, queued.process, 15)
      if not stopped then
        self.last_error = { code = "unavailable", cause = cause }
        failure = failure or "could not stop phone queue verifier"
      end
    end
  end
  if self.process ~= nil then
    local process = self.process
    self.process = nil
    local stopped, cause = pcall(process.kill, process, 15)
    if not stopped then
      self.last_error = { code = "unavailable", cause = cause }
      failure = failure or "could not stop phone-control verifier"
    end
  end
  return failure == nil, failure
end

---Release all subscriptions and any in-flight verifier.
---@return boolean disposed
---@return string? error_message Cancellation failure, without process details.
function Controller:dispose()
  if self.disposed then
    return true
  end
  local detached, detach_error = self:detach()
  self.disposed = true
  for pending in pairs(self.actions) do
    if not release_action(self, pending) then
      detached, detach_error = false, detach_error or "could not stop action journal"
    end
  end
  for _, reporter in pairs(self.queue_reports) do
    local stopped, cause = reporter:dispose()
    if not stopped then
      detached, detach_error = false, detach_error or cause
    end
  end
  self.queue_reports = {}
  for _, subject in pairs(self.sessions) do
    local authorizers = subject.session.phone_queue_authorizers
    if authorizers ~= nil then
      authorizers[self] = nil
      if next(authorizers) == nil then
        subject.session.phone_queue_authorizers = nil
      end
    end
    if subject.unsubscribe ~= nil then
      subject.unsubscribe()
    end
  end
  self.sessions = {}
  self.queued_actions = {}
  self.seen_subjects = {}
  self.seen_controllers = {}
  self.uncertain_sessions = {}
  return detached, detach_error
end

---@class louiselm.phone_control.ControllerOptions
---@field service string[]
---@field agents? table
---@field registry? louiselm.session.Api|fun(): louiselm.session.Api?
---@field on_created? fun(session: louiselm.session.Session): boolean, string?

---Create a disconnected controller with the configured capture-service argv prefix.
---@param options louiselm.phone_control.ControllerOptions
---@return table controller
function M.new(options)
  local agents = {}
  for name in pairs(options.agents or {}) do
    agents[name] = true
  end
  return setmetatable({
    service = nvim.deepcopy(options.service),
    registry = options.registry,
    on_created = options.on_created,
    agents = agents,
    sessions = {},
    subjects = {},
    actions = {},
    queued_actions = {},
    queue_reports = {},
    uncertain_sessions = {},
    seen_subjects = {},
    seen_controllers = {},
    generation = 0,
    disposed = false,
    pending = false,
  }, Controller)
end

return M
