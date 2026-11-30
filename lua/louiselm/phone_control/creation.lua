---Durable admission and startup evidence for one phone-created Session.
---@diagnostic disable-next-line: undefined-global -- Neovim owns scheduling and SHA-256.
local nvim = vim
local Gate = require("louiselm.phone_control.admission_gate")
local Phases = require("louiselm.phone_control.action_phases")
local M = {}
local Creation = {}
Creation.__index = Creation

local function failure(code)
  return { v = 1, type = "error", code = code }
end

local function release(permit)
  if type(permit) ~= "table" or type(permit.release) ~= "function" then
    return false
  end
  local ok, err = pcall(permit.release)
  if not ok then
    return false, err
  end
  return true
end

---Reserve the native identity, await the receiver gate, then construct the Session.
---@param identity table Durable, payload-free action identity.
---@param selection table Exact receiver-resolved project and signed selection.
---@param callback fun(result: table) Admission result.
function Creation:start(identity, selection, callback)
  self.pending = true
  local function release_permit(permit)
    local ok, err = release(permit)
    if not ok then
      self.last_error = err or "could not release phone admission"
    end
    return ok
  end
  local finished, began, reserved, detached, reporting = false, false, false, false, false
  local detach_callback
  local function finish(result)
    if finished or self.disposed then
      return
    end
    finished, self.pending = true, false
    if detached then
      detach_callback(result)
    else
      callback(result)
    end
  end
  local function fence(code)
    if reporting then
      return
    end
    reporting = true
    local evidence = nvim.fn.sha256("louiselm-phone-create-fence-v1:" .. identity.operation_id .. ":" .. code)
    self.journal:run({
      v = 1,
      type = "report",
      identity = identity,
      outcome = { fenced_no_effect = { evidence = evidence } },
      at_ms = os.time() * 1000,
    }, function(result)
      reporting = false
      if result.type == "recorded" then
        finish({
          v = 1,
          type = "action_result",
          operation_id = identity.operation_id,
          state = "fenced_no_effect",
          code = code,
          evidence = evidence,
        })
      else
        finish(failure("unavailable"))
      end
    end)
  end
  self.detach_action = function(done)
    if self.admitted or finished then
      nvim.schedule(function()
        done(failure("unavailable"))
      end)
      return
    end
    detached, detach_callback = true, done
    if reserved then
      fence("unavailable")
    elseif began then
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
      fence("unavailable")
      return
    end
    self.authorize(function(permit)
      if self.disposed or detached or finished then
        if permit ~= nil then
          release_permit(permit)
        end
        return
      end
      local current, code = self.current()
      if not current or type(permit) ~= "table" or type(permit.release) ~= "function" then
        if permit ~= nil and not release_permit(permit) then
          finish(failure("unavailable"))
          return
        end
        fence(code or "unavailable")
        return
      end
      if
        not Gate.check_create(
          permit.gate,
          self.registry,
          identity.subject_id,
          selection.project,
          selection.agent,
          selection.payload
        )
      then
        if release_permit(permit) then
          fence("unavailable")
        else
          finish(failure("unavailable"))
        end
        return
      end
      self.admitted = true
      local session, ready, ready_seen
      local function settled(created)
        if ready_seen then
          return
        end
        ready_seen, ready = true, created ~= nil
        if self.phases ~= nil then
          if ready then
            if self.on_created ~= nil then
              nvim.schedule(function()
                local state = session:inspect()
                if self.disposed or state.status ~= "ready" or session.owner:get_session(state.id) ~= session then
                  return
                end
                local ok, attached, err = pcall(self.on_created, session)
                if not ok or not attached then
                  self.last_error = ok and err or attached
                end
              end)
            end
            self.phases:completed(true)
          elseif session ~= nil then
            local started = session:dispose("phone Session startup failed", function()
              if self.phases ~= nil then
                self.phases:completed(false)
              end
            end)
            if not started then
              self.phases:completed(false)
            end
          end
        end
      end
      self.controller.creating = {
        registry = self.registry,
        subject_id = identity.subject_id,
        project = selection.project,
        agent = selection.agent,
      }
      local ok, created, create_error =
        pcall(self.registry.create_session, self.registry, selection.agent, { cwd = selection.project }, settled)
      self.controller.creating = nil
      local released = release_permit(permit)
      if not ok or created == nil then
        self.last_error = ok and create_error or created
        finish(failure("unavailable"))
        self.on_terminal("unknown")
        return
      end
      session, self.session = created, created
      local subject = self.controller.subjects[identity.subject_id]
      if subject == nil or subject.session ~= session then
        session:dispose("phone Session identity unavailable")
        finish(failure("unavailable"))
        self.on_terminal("unknown")
        return
      end
      self.phases = Phases.new(session, self.journal, identity, function(outcome)
        self.terminal = true
        self.on_terminal(outcome)
      end)
      self.phases:admitted(session:inspect().id, function(evidence)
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
      if ready_seen then
        ready_seen = false
        settled(ready and session or nil)
      end
    end)
  end)
end

---Fence an unadmitted attempt during connection loss.
---@param callback fun(result: table)
function Creation:detach(callback)
  if self.detach_action then
    self.detach_action(callback)
  else
    nvim.schedule(function()
      callback(failure("unavailable"))
    end)
  end
end

---Retry a failed durable startup report without creating another Session.
function Creation:retry_phases()
  if self.phases then
    self.phases:retry()
  end
end

---Release observers and an unfinished startup owned by this action.
function Creation:dispose()
  if self.disposed then
    return
  end
  self.disposed = true
  if self.phases then
    self.phases:dispose()
  end
  if self.session and not self.terminal then
    local stopped, err = self.session:dispose("phone creation owner disposed")
    if not stopped then
      self.last_error = err
    end
  end
end

---Create a pending owner action without starting a process.
---@param options table Exact registry, controller, journal and callbacks.
---@return table action
function M.new(options)
  return setmetatable({
    journal = options.journal,
    generation = options.generation,
    controller = options.controller,
    registry = options.registry,
    on_created = options.on_created,
    current = options.current,
    authorize = options.authorize,
    on_terminal = options.on_terminal,
    pending = false,
    admitted = false,
    disposed = false,
  }, Creation)
end

return M
