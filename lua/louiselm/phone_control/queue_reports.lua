---Deliver queue-owned evidence without replaying queue operations.

---@diagnostic disable-next-line: undefined-global -- Neovim owns scheduling and hashing.
local nvim = vim
local Journal = require("louiselm.phone_control.action_journal")
local Queue = require("louiselm.session.queue")
local M = {}
local Reports = {}
Reports.__index = Reports

local function hex(value, bytes)
  return type(value) == "string" and #value == bytes * 2 and value:match("^[0-9a-f]+$") ~= nil
end

local function valid(report)
  if type(report) ~= "table" or type(report.identity) ~= "table" then
    return false
  end
  for key in pairs(report) do
    if key ~= "identity" and key ~= "entry_id" and key ~= "turn_id" and key ~= "outcome" and key ~= "outbox_id" then
      return false
    end
  end
  local action = report.identity
  local kind = report.outcome
  local turn = kind == "dispatched" or kind == "completed" or kind == "interrupted"
  return (action.action == 3 or action.action == 11)
    and hex(action.operation_id, 16)
    and type(action.recorded_at_ms) == "number"
    and action.recorded_at_ms >= 0
    and action.recorded_at_ms <= 9007199254740991
    and action.recorded_at_ms % 1 == 0
    and hex(report.entry_id, 16)
    and type(report.outbox_id) == "number"
    and (
      (turn and hex(report.turn_id, 16))
      or (
        report.turn_id == "" and (kind == "unknown" or (action.action == 3 and (kind == "queued" or kind == "removed")))
      )
    )
end

local function outcome(report)
  local kind = report.outcome
  if kind == "unknown" then
    return "unknown"
  end
  local binding = kind == "removed" and report.entry_id or report.turn_id
  local evidence =
    nvim.fn.sha256("louiselm-phone-owner-" .. kind .. "-v1:" .. report.identity.operation_id .. ":" .. binding)
  return { [kind] = { evidence = evidence } }
end

local function retry_later(self, delay)
  if not self.disposed then
    self.timer:start(
      delay or 2000,
      0,
      nvim.schedule_wrap(function()
        self:kick()
      end)
    )
  end
end

local function scan(self, cursor, blocked, failed)
  if self.disposed then
    return
  end
  self.store:next_phone_report(cursor, function(report, err)
    if self.disposed then
      return
    end
    if err ~= nil then
      self.working = false
      self.last_error = err
      retry_later(self)
      return
    end
    if report == nil then
      self.working = false
      if self.dirty then
        self.dirty = false
        self:kick()
      elseif failed then
        retry_later(self)
      end
      return
    end
    local next_cursor = report.outbox_id
    local operation = type(report.identity) == "table" and report.identity.operation_id or nil
    if not valid(report) or blocked[operation] then
      if type(operation) == "string" then
        blocked[operation] = true
      end
      scan(self, next_cursor, blocked, true)
      return
    end
    ---@cast operation string -- valid() requires the exact operation identity.
    self.journal:run({
      v = 1,
      type = "report",
      identity = report.identity,
      outcome = outcome(report),
      at_ms = math.max(os.time() * 1000, report.identity.recorded_at_ms),
    }, function(result)
      if self.disposed then
        return
      end
      if result.type ~= "recorded" then
        blocked[operation] = true
        scan(self, next_cursor, blocked, true)
        return
      end
      self.store:ack_phone_report(next_cursor, function(ack_error)
        if self.disposed then
          return
        end
        if ack_error ~= nil then
          blocked[operation] = true
        end
        scan(self, next_cursor, blocked, failed or ack_error ~= nil)
      end)
    end)
  end)
end

local function recover(self, cursor, failed, live)
  if self.disposed then
    return
  end
  self.store:next_phone_recovery(cursor, function(snapshot, err)
    if self.disposed then
      return
    end
    if err ~= nil then
      self.recovering = false
      self.last_error = err
      retry_later(self)
      return
    end
    if snapshot == nil then
      self.recovering = false
      self.recovered = not failed and not live
      if failed or live then
        retry_later(self, failed and 2000 or 10000)
      end
      return
    end
    local report = Queue.recovery_phone_report(snapshot)
    if report == nil then
      recover(self, snapshot.queue_id, failed, live)
      return
    end
    self.store:owner_dead(snapshot.owner, function(dead)
      if self.disposed then
        return
      end
      if not dead then
        recover(self, snapshot.queue_id, failed, true)
        return
      end
      self.store:record_phone_report(snapshot.queue_id, snapshot.state.revision, report, function(write_error)
        if self.disposed then
          return
        end
        if write_error == nil then
          self:kick()
        end
        recover(self, snapshot.queue_id, failed or write_error ~= nil, live)
      end)
    end, snapshot.queue_id)
  end)
end

function Reports:kick()
  if self.disposed then
    return
  end
  if not self.recovered and not self.recovering then
    self.recovering = true
    recover(self, "", false, false)
  end
  if self.working then
    self.dirty = true
    return
  end
  self.timer:stop()
  self.working = true
  scan(self, 0, {}, false)
end

function Reports:dispose()
  if self.disposed then
    return true
  end
  self.disposed = true
  self.timer:stop()
  self.timer:close()
  return self.journal:dispose()
end

function M.new(store, service)
  local timer = nvim.uv.new_timer()
  if timer == nil then
    return nil
  end
  return setmetatable(
    { store = store, journal = Journal.new({ service = service }), timer = timer, working = false, disposed = false },
    Reports
  )
end

return M
