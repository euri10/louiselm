---Native admission of one exact phone-authored Session instruction.

---@diagnostic disable-next-line: undefined-global -- Neovim owns scheduling and SHA-256.
local nvim = vim
local ActionPhases = require("louiselm.phone_control.action_phases")
local AdmissionGate = require("louiselm.phone_control.admission_gate")
local Projection = require("louiselm.phone_control.projection")
local M = {}
local Action = {}
Action.__index = Action

---@class louiselm.phone_control.ActionOptions
---@field journal table
---@field generation string? Receiver generation bound to this controller.
---@field session louiselm.session.Session
---@field projection table
---@field current fun(): boolean, string?
---@field authorize fun(done: fun(permit: table?))
---@field on_terminal? fun(outcome: string) Called after durable terminal evidence.

local function failure(code)
  return { v = 1, type = "error", code = code }
end

local function release(self, permit)
  if permit == nil then
    return true
  end
  if type(permit) ~= "table" or type(permit.release) ~= "function" then
    return false
  end
  if permit.released then
    return true
  end
  permit.released = true
  local ok, cause = pcall(permit.release)
  if not ok then
    self.last_error = cause
  end
  if self.permit == permit then
    self.permit = nil
  end
  return ok
end

local function execute(self, identity, text, answer, callback, stop_turn, replacement, setting, queue, closing)
  if self.disposed or self.pending then
    nvim.schedule(function()
      if not self.disposed then
        callback(failure("unavailable"))
      end
    end)
    return
  end
  if type(self.generation) ~= "string" or #self.generation ~= 32 or self.generation:match("^[0-9a-f]+$") == nil then
    nvim.schedule(function()
      if not self.disposed then
        callback(failure("unavailable"))
      end
    end)
    return
  end
  local payload
  local function id_bytes(value)
    if type(value) ~= "string" or #value ~= 32 or value:match("^[0-9a-f]+$") == nil then
      return nil
    end
    return (value:gsub("..", function(pair)
      return string.char(tonumber(pair, 16))
    end))
  end
  if closing then
    payload = string.char(1)
  elseif queue ~= nil then
    payload = type(queue) == "table" and queue.payload or nil
  elseif setting ~= nil then
    if
      type(setting.option_index) == "number"
      and setting.option_index >= 1
      and setting.option_index <= 3
      and setting.option_index % 1 == 0
      and type(setting.choice_index) == "number"
      and setting.choice_index >= 1
      and setting.choice_index <= 50
      and setting.choice_index % 1 == 0
    then
      payload = string.char(1, setting.option_index, setting.choice_index)
    end
  elseif replacement ~= nil and id_bytes(replacement.target) ~= nil then
    local target = id_bytes(replacement.target)
    if type(replacement.text) == "string" and replacement.text ~= "" and #replacement.text <= 4079 then
      payload = string.char(1) .. target .. replacement.text
    elseif id_bytes(replacement.entry) ~= nil and id_bytes(replacement.operation) ~= nil then
      payload = string.char(1) .. target .. id_bytes(replacement.entry) .. id_bytes(replacement.operation)
    end
  elseif type(stop_turn) == "string" and #stop_turn == 32 and stop_turn:match("^[0-9a-f]+$") ~= nil then
    payload = string.char(1)
      .. stop_turn:gsub("..", function(pair)
        return string.char(tonumber(pair, 16))
      end)
  elseif
    answer == nil
    and type(text) == "string"
    and text ~= ""
    and #text <= 4095
    and text:find("\0", 1, true) == nil
  then
    payload = string.char(1) .. text
  elseif
    type(answer) == "table"
    and type(answer.subject) == "string"
    and answer.subject ~= ""
    and type(answer.sequence) == "number"
    and (type(answer.option_index) == "number" or type(answer.option_index) == "string")
    and type(answer.payload) == "string"
    and #answer.payload >= 10
    and #answer.payload <= 4096
  then
    payload = answer.payload
  end
  if
    type(identity) ~= "table"
    or identity.action ~= (closing and 14 or queue and queue.action or (setting and 13 or (replacement and (replacement.text and 10 or 11) or (stop_turn and 9 or (answer and 4 or 3)))))
    or type(identity.operation_id) ~= "string"
    or type(identity.payload_hash) ~= "string"
    or type(identity.expected_revision) ~= "number"
    or identity.expected_revision <= 0
    or payload == nil
    or nvim.fn.sha256(payload) ~= identity.payload_hash
  then
    nvim.schedule(function()
      if not self.disposed then
        callback(failure("malformed"))
      end
    end)
    return
  end
  self.pending = true
  local finished, began, authorized = false, false, false
  local reserved, detached, transitioning, reporting, admitted = false, false, false, false, false
  local detach_callback, fence_code
  local function finish(result)
    if finished or self.disposed then
      return
    end
    finished = true
    self.pending = false
    self.detach_action = nil
    if detached then
      detach_callback(result)
    else
      callback(result)
    end
  end
  local function report(state, code, turn_id)
    reporting = true
    if state == "fenced_no_effect" then
      fence_code = fence_code or code
      code = fence_code
    end
    local evidence =
      nvim.fn.sha256("louiselm-phone-owner-" .. state .. "-v1:" .. identity.operation_id .. ":" .. (turn_id or code))
    self.journal:run({
      v = 1,
      type = "report",
      identity = identity,
      outcome = { [state] = { evidence = evidence } },
      at_ms = os.time() * 1000,
    }, function(result)
      if result.type ~= "recorded" then
        if state == "fenced_no_effect" and not self.disposed then
          reporting = false
          if detached then
            local done = detach_callback
            detach_callback = nil
            done(failure("unavailable"))
          else
            detached = true
            callback(failure("unavailable"))
          end
        else
          finish(failure("unavailable"))
        end
      else
        finish({
          v = 1,
          type = "action_result",
          operation_id = identity.operation_id,
          state = state,
          code = code,
          evidence = evidence,
        })
      end
    end)
  end
  self.detach_action = function(done)
    if detached then
      if detach_callback == nil and reserved and not transitioning and not reporting and not admitted then
        detach_callback = done
        report("fenced_no_effect", "unavailable")
      else
        nvim.schedule(function()
          done(failure("unavailable"))
        end)
      end
      return
    end
    detached, detach_callback = true, done
    if reserved and not transitioning and not reporting and not admitted then
      report("fenced_no_effect", "unavailable")
    elseif began and not reserved and not reporting then
      finish(failure("unavailable"))
    end
  end
  self.journal:run({ v = 2, type = "begin", generation = self.generation, identity = identity }, function(result)
    if began or self.disposed then
      return
    end
    began = true
    if result.type == "existing" then
      finish(result)
      return
    elseif result.type ~= "begun" then
      finish(failure(result.code or "unavailable"))
      return
    end
    reserved = true
    if detached then
      report("fenced_no_effect", "unavailable")
      return
    end
    self.authorize(function(permit)
      if authorized or self.disposed or detached then
        release(self, permit)
        return
      end
      authorized = true
      self.permit = permit
      if type(permit) ~= "table" or type(permit.gate) ~= "table" or type(permit.release) ~= "function" then
        self.permit = nil
        if type(permit) == "table" and type(permit.release) == "function" and not release(self, permit) then
          finish(failure("unavailable"))
        else
          report("fenced_no_effect", "unavailable")
        end
        return
      end
      local state = self.session:inspect()
      -- Stop targets the signed turn. Close compares the reviewed facts in current().
      local page = queue ~= nil
        or closing
        or stop_turn ~= nil
        or self.projection:page(0, 1, permit.revision or identity.expected_revision)
      local current, current_error = self.current()
      current = current and state.status ~= "disposed" and self.session.owner.sessions[state.id] == self.session
      local code
      if not current or page == nil then
        code = current_error or "stale_subject"
      end
      if detached or finished then
        release(self, permit)
        return
      end
      if code ~= nil then
        if release(self, permit) then
          report("fenced_no_effect", code)
        else
          finish(failure("unavailable"))
        end
        return
      end
      if closing then
        if not AdmissionGate.check_close(permit.gate, self.session) then
          release(self, permit)
          report("fenced_no_effect", "unavailable")
          return
        end
        admitted, self.admitted = true, true
        local phases = ActionPhases.new(self.session, self.journal, identity, self.on_terminal)
        self.phases[#self.phases + 1] = phases
        local started, err = self.session:dispose("Closed from phone", function(disposed, cause, release_unfenced)
          self.last_error = cause
          -- A queue-only failure offers local release. A terminal Session with a
          -- failed callback fenced its queue but could not confirm shutdown.
          local binding = identity.subject_id
          if not disposed then
            local part = release_unfenced and "queue"
              or (self.session:inspect().status == "disposed" and "shutdown" or "both")
            binding = binding .. ":" .. part
          end
          local released = release(self, permit)
          phases:admitted(binding, function(evidence)
            if evidence == nil or not released then
              finish(failure("unavailable"))
            else
              finish({
                v = 1,
                type = "action_result",
                operation_id = identity.operation_id,
                state = "accepted",
                code = "",
                evidence = evidence,
              })
            end
          end)
          phases:completed(disposed)
        end)
        if not started then
          self.last_error = err
        end
        return
      end
      if queue ~= nil then
        transitioning, admitted, self.admitted = true, true, true
        local started, queue_error = self.session:queue_phone(
          queue,
          identity.expected_revision,
          permit.gate,
          identity,
          function(changed, err)
            transitioning = false
            if self.disposed then
              return
            end
            local released = release(self, permit)
            if not released or (not changed and self.session.queue ~= nil and self.session.queue.state.uncertain) then
              self.last_error = err
              finish(failure("unavailable"))
            elseif changed then
              report("completed", "")
            else
              admitted, self.admitted = false, false
              report("fenced_no_effect", err == "queue changed; review it again" and "stale_subject" or "unavailable")
            end
          end
        )
        if not started then
          transitioning, admitted, self.admitted = false, false, false
          self.last_error = queue_error
          if release(self, permit) then
            report("fenced_no_effect", "unavailable")
          else
            finish(failure("unavailable"))
          end
        end
        return
      end
      if answer ~= nil then
        transitioning = true
        local result, answer_error = self.session:answer_phone(
          answer.subject,
          identity.expected_revision,
          answer.sequence,
          answer.option_index,
          permit.gate
        )
        transitioning = false
        local released = release(self, permit)
        if result == "not_sent" and released then
          local allowed = { expired = true, stale_subject = true, busy = true, unavailable = true }
          report("fenced_no_effect", allowed[answer_error] and answer_error or "unavailable")
        elseif result == "sent" then
          admitted, self.admitted = true, true
          if released then
            report("accepted", "")
          else
            finish(failure("unavailable"))
          end
        else
          admitted, self.admitted = true, true
          self.last_error = answer_error
          finish(failure("unavailable"))
        end
        return
      end
      if setting ~= nil then
        local selected = Projection.setting_selection(state.config_options, setting.option_index, setting.choice_index)
        if state.status ~= "ready" or selected == nil then
          if release(self, permit) then
            report("fenced_no_effect", state.status ~= "ready" and "busy" or "stale_subject")
          else
            finish(failure("unavailable"))
          end
          return
        end
        local phases = ActionPhases.new(self.session, self.journal, identity, self.on_terminal, nil, nil, true)
        self.phases[#self.phases + 1] = phases
        transitioning = true
        local request, option_error, attempted = self.session:set_config_option_phone(
          selected.id,
          selected.value,
          permit.gate,
          function(options, err)
            if err ~= nil or options == nil then
              phases:completed(false)
            else
              self.session.owner.recording:flush(function(recording_error)
                phases:completed(recording_error == nil)
              end)
            end
          end
        )
        transitioning = false
        local released = release(self, permit)
        if request == nil then
          phases:dispose()
          table.remove(self.phases)
          if attempted then
            admitted, self.admitted = true, true
            self.last_error = option_error
            finish(failure("unavailable"))
          elseif released then
            report("fenced_no_effect", "unavailable")
          else
            finish(failure("unavailable"))
          end
        else
          admitted, self.admitted = true, true
          phases:admitted(tostring(request), function(evidence)
            if evidence == nil or not released then
              finish(failure("unavailable"))
            else
              finish({
                v = 1,
                type = "action_result",
                operation_id = identity.operation_id,
                state = "accepted",
                code = "",
                evidence = evidence,
              })
            end
          end)
        end
        return
      end
      if stop_turn ~= nil then
        if not AdmissionGate.check_stop(permit.gate, self.session, stop_turn) then
          if release(self, permit) then
            report("fenced_no_effect", "stale_subject")
          else
            finish(failure("unavailable"))
          end
          return
        end
        local phases = ActionPhases.new(self.session, self.journal, identity, self.on_terminal, stop_turn)
        self.phases[#self.phases + 1] = phases
        transitioning = true
        local sent, stop_error = self.session:stop(stop_turn)
        transitioning = false
        local released = release(self, permit)
        if not sent and (stop_error == "turn changed; review it again" or stop_error == "turn already completed") then
          phases:dispose()
          table.remove(self.phases)
          if released then
            report("fenced_no_effect", "stale_subject")
          else
            finish(failure("unavailable"))
          end
          return
        end
        admitted, self.admitted = true, true
        if sent and released then
          phases:admitted(stop_turn, function(evidence)
            if evidence == nil then
              finish(failure("unavailable"))
            else
              finish({
                v = 1,
                type = "action_result",
                operation_id = identity.operation_id,
                state = "accepted",
                code = "",
                evidence = evidence,
              })
            end
          end)
        else
          phases:dispose()
          table.remove(self.phases)
          self.last_error = stop_error
          finish(failure("unavailable"))
        end
        return
      end
      if replacement ~= nil then
        local phases
        if replacement.text ~= nil then
          phases = ActionPhases.new(
            self.session,
            self.journal,
            identity,
            self.on_terminal,
            replacement.target,
            identity.operation_id
          )
          self.phases[#self.phases + 1] = phases
        end
        transitioning, self.queued = true, true
        local released
        local function settled(outcome)
          transitioning = false
          if self.disposed then
            return
          end
          if not release(self, permit) or outcome == "unknown" then
            admitted, self.admitted = true, true
            finish(failure("unavailable"))
          elseif outcome == "not_sent" then
            report("fenced_no_effect", "unavailable")
          else
            admitted, self.admitted = true, true
            if phases ~= nil then
              self.queued = false
              phases:admitted(replacement.target, function(evidence)
                if evidence == nil then
                  finish(failure("unavailable"))
                else
                  finish({
                    v = 1,
                    type = "action_result",
                    operation_id = identity.operation_id,
                    state = "accepted",
                    code = "",
                    evidence = evidence,
                  })
                end
              end)
            else
              report("dispatched", "")
            end
          end
        end
        local started
        if replacement.text ~= nil then
          started = self.session:stop_and_send_phone(
            replacement.target,
            replacement.text,
            identity,
            permit.gate,
            function(id)
              local queue = self.session.queue
              settled(id ~= nil and "sent" or (queue ~= nil and queue.state.uncertain and "unknown" or "not_sent"))
            end
          )
        else
          started = self.session:authorize_phone_replacement(
            replacement.target,
            replacement.entry,
            replacement.operation,
            identity,
            permit.gate,
            settled
          )
        end
        if not started then
          transitioning = false
          released = release(self, permit)
          if released then
            report("fenced_no_effect", "unavailable")
          else
            finish(failure("unavailable"))
          end
        end
        return
      end
      local phases = ActionPhases.new(self.session, self.journal, identity, self.on_terminal)
      self.phases[#self.phases + 1] = phases
      transitioning = true
      local turn_id, prompt_error, queued_released
      turn_id, prompt_error = self.session:prompt_phone(text, permit.gate, function(result, err, peer_ended)
        if turn_id == "queued" then
          transitioning = false
          if self.disposed then
            return
          end
          if
            not queued_released or (result == nil and (self.session.queue == nil or self.session.queue.state.uncertain))
          then
            admitted, self.admitted = true, true
            self.last_error = err
            finish(failure("unavailable"))
          elseif result == nil then
            report("fenced_no_effect", "unavailable")
          else
            admitted, self.admitted, self.queued = true, true, true
            report("queued", "")
          end
        else
          local completed = { end_turn = true, max_tokens = true, max_turn_requests = true, refusal = true }
          local reason = err == nil and type(result) == "table" and result.stopReason
          phases:completed(completed[reason] == true, reason == "cancelled" or peer_ended == true)
        end
      end, identity)
      if turn_id == "queued" then
        self.queued = true
        table.remove(self.phases)
        phases:dispose()
        queued_released = release(self, permit)
        return
      end
      transitioning = false
      admitted = turn_id ~= nil
      self.admitted = admitted
      local released = release(self, permit)
      if turn_id == nil then
        phases:dispose()
        table.remove(self.phases)
      end
      if turn_id == nil and not released then
        finish(failure("unavailable"))
      elseif turn_id == nil then
        self.last_error = prompt_error
        report("fenced_no_effect", "unavailable")
      else
        phases:admitted(turn_id, function(evidence)
          if evidence == nil or not released then
            finish(failure("unavailable"))
          else
            finish({
              v = 1,
              type = "action_result",
              operation_id = identity.operation_id,
              state = "accepted",
              code = "",
              evidence = evidence,
            })
          end
        end)
      end
    end)
  end)
end

---Reserve, authorize and submit one explicit text-only prompt.
---@param identity table Payload-free identity already bound to the signed request and native scope.
---@param text string Exact phone-authored text.
---@param callback fun(result: table) Called at most once on the main loop.
function Action:send(identity, text, callback)
  execute(self, identity, text, nil, callback)
end

---Reserve, authorize and answer one exact native question.
---@param identity table Payload-free signed operation identity.
---@param answer table Native history subject and signed sequence, option index and payload.
---@param callback fun(result: table) Called at most once on the main loop.
function Action:answer(identity, answer, callback)
  execute(self, identity, nil, answer, callback)
end

---Dispose only the reviewed live Session. Completion follows its callback.
---@param identity table
---@param callback fun(result: table)
function Action:close(identity, callback)
  execute(self, identity, nil, nil, callback, nil, nil, nil, nil, true)
end

---Reserve, authorize and submit one exact advertised setting choice.
function Action:setting(identity, setting, callback)
  execute(self, identity, nil, nil, callback, nil, nil, setting)
end

---Reserve, authorize and stop one exact reviewed turn.
---@param identity table Payload-free signed operation identity.
---@param turn_id string Exact turn reviewed by the phone.
---@param callback fun(result: table) Called at most once on the main loop.
function Action:stop(identity, turn_id, callback)
  execute(self, identity, nil, nil, callback, turn_id)
end

function Action:replacement(identity, replacement, callback)
  execute(self, identity, nil, nil, callback, nil, replacement)
end

---Reserve and apply one reviewed queue mutation through a one-use gate.
function Action:queue(identity, queue, callback)
  execute(self, identity, nil, nil, callback, nil, nil, nil, queue)
end

---Retry unconfirmed native phase reports when storage becomes available.
function Action:retry_phases()
  for _, phases in ipairs(self.phases) do
    phases:retry()
  end
end

---Fence an unadmitted action after its controller connection is lost.
---@param callback fun(result: table) Called after durable owner evidence or an unavailable refusal.
function Action:detach(callback)
  if self.detach_action ~= nil then
    self.detach_action(callback)
  else
    nvim.schedule(function()
      callback(failure("unavailable"))
    end)
  end
end

---Suppress pending replies without cancelling already admitted Session work.
function Action:dispose()
  if self.disposed then
    return
  end
  self.disposed = true
  release(self, self.permit)
  for _, phases in ipairs(self.phases) do
    phases:dispose()
  end
end

---Create a Session-bound action owner with asynchronous journal and authority callbacks.
---@param options louiselm.phone_control.ActionOptions
---@return table action
function M.new(options)
  return setmetatable({
    journal = options.journal,
    generation = options.generation,
    session = options.session,
    projection = options.projection,
    current = options.current,
    authorize = options.authorize,
    on_terminal = options.on_terminal,
    phases = {},
    pending = false,
    disposed = false,
  }, Action)
end

return M
