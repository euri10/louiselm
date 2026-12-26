---Retain payload-free observations of one Session-owned prompt.

---@diagnostic disable-next-line: undefined-global -- Neovim owns scheduling and SHA-256.
local nvim = vim
local M = {}
local Phases = {}
Phases.__index = Phases

local function drain(self)
  if self.disposed or self.writing or #self.queue == 0 then
    return
  end
  self.writing = true
  local item = self.queue[1]
  self.journal:run({
    v = 1,
    type = "report",
    identity = self.identity,
    outcome = item.outcome,
    at_ms = os.time() * 1000,
  }, function(result)
    self.writing = false
    if self.disposed then
      return
    end
    local retry = self.retry_after_write
    self.retry_after_write = false
    if result.type ~= "recorded" then
      if item.callback ~= nil then
        local callback = item.callback
        item.callback = nil
        callback(nil)
      end
      if retry then
        drain(self)
      end
      return
    end
    table.remove(self.queue, 1)
    if item.callback ~= nil then
      item.callback(item.evidence)
    end
    if self.terminal and #self.queue == 0 and self.on_terminal ~= nil then
      local callback = self.on_terminal
      self.on_terminal = nil
      callback(self.terminal_outcome)
    end
    drain(self)
  end)
end

local function append(self, state, callback)
  local evidence =
    nvim.fn.sha256("louiselm-phone-owner-" .. state .. "-v1:" .. self.identity.operation_id .. ":" .. self.turn_id)
  local outcome = state == "unknown" and "unknown" or { [state] = { evidence = evidence } }
  self.queue[#self.queue + 1] = { outcome = outcome, evidence = evidence, callback = callback }
  drain(self)
end

local function dispatched(self, turn_id)
  if self.turn_id == turn_id and not self.dispatched and not self.terminal then
    self.dispatched = true
    append(self, "dispatched")
  end
end

---Bind the returned admission to its Session and persist acceptance first.
---@param turn_id string Exact Session admission identity.
---@param callback fun(evidence: string?) Called after durable acceptance or a storage refusal.
function Phases:admitted(turn_id, callback)
  self.turn_id = turn_id
  append(self, "accepted", callback)
end

---Record the prompt callback without interpreting a failure as completion.
---@param succeeded boolean True only for a successful Session callback.
---@param ended? boolean True only when the Agent itself ended a direct Send with a cancellation or an error reply.
function Phases:completed(succeeded, ended)
  nvim.schedule(function()
    if self.disposed or self.terminal or self.turn_id == nil then
      return
    end
    self.terminal = true
    self.unsubscribe()
    local interrupted = ended and self.identity.action == 3 and self.dispatched
    self.terminal_outcome = succeeded and "completed" or (interrupted and "interrupted" or "unknown")
    append(self, self.terminal_outcome)
  end)
end

---Retry an unconfirmed report after storage becomes available.
function Phases:retry()
  if self.writing then
    self.retry_after_write = true
  else
    drain(self)
  end
end

---Release the Session subscription and ignore outstanding journal callbacks.
function Phases:dispose()
  if not self.disposed then
    self.disposed = true
    self.unsubscribe()
  end
end

---Observe a Session before starting the prompt; construction performs no I/O.
---@param session louiselm.session.Session
---@param journal table Asynchronous native-owner journal.
---@param identity table Exact payload-free action identity.
---@param on_terminal? fun(outcome: string) Called after all terminal evidence is durable.
---@param stop_target? string Exact turn whose persisted Stop outcome is observed.
---@param replacement_operation? string Exact phone reservation whose cancellation is observed.
---@param setting? boolean Whether disposal before an option acknowledgement leaves it unknown.
---@return table phases
function M.new(session, journal, identity, on_terminal, stop_target, replacement_operation, setting)
  local self = setmetatable({
    journal = journal,
    identity = identity,
    queue = {},
    dispatched = false,
    terminal = false,
    on_terminal = on_terminal,
    writing = false,
    disposed = false,
    stop_target = stop_target,
    replacement_operation = replacement_operation,
    setting = setting,
  }, Phases)
  self.unsubscribe = session:on(function(event)
    if event.type == "prompt_dispatched" and type(event.data) == "table" and type(event.data.turn_id) == "string" then
      local turn_id = event.data.turn_id
      nvim.schedule(function()
        if not self.disposed then
          dispatched(self, turn_id)
        end
      end)
    elseif
      self.setting
      and event.type == "state_changed"
      and (event.data.status == "disposed" or event.data.status == "error")
    then
      self:completed(false)
    elseif event.type == "queue_changed" and self.stop_target ~= nil and type(event.data) == "table" then
      local replacement = event.data.replacement
      if
        self.replacement_operation ~= nil
        and type(replacement) == "table"
        and replacement.phone_operation_id == self.replacement_operation
        and replacement.target_turn_id == self.stop_target
      then
        if replacement.cancellation == "acknowledged" then
          self:completed(true)
        elseif
          replacement.cancellation == "completed"
          or replacement.cancellation == "not_sent"
          or replacement.cancellation == "unknown"
        then
          self:completed(false)
        end
        return
      end
      if self.replacement_operation ~= nil then
        return
      end
      local stop = event.data.stop
      if type(stop) == "table" and stop.target_turn_id == self.stop_target then
        local status = stop.status
        if
          status == "acknowledged"
          or status == "not_sent"
          or status == "vetoed"
          or status == "completed"
          or status == "failed"
        then
          self:completed(true)
        elseif status == "unknown" then
          self:completed(false)
        end
      end
    end
  end)
  return self
end

return M
