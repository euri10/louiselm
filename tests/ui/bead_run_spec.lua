local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim runtime API.
local nvim = vim
local T = MiniTest.new_set()

local function fixture(disposal_error, phone_owner)
  local f = { disposed = 0 }
  local controller = {
    status = "new",
    options = { envelope = { run_id = "run-1" } },
    summary = { accepted = {}, failed = {} },
  }
  function controller:start(done)
    self.status = "active"
    f.done = done
    return true
  end
  function controller:dispose()
    f.disposed = f.disposed + 1
    self.status = "disposed"
    return disposal_error == nil, disposal_error
  end
  -- Only the public controller operations used by the UI are doubled.
  ---@cast controller louiselm.workflow.BeadExecutor
  f.controller = controller
  f.buffer = assert(require("louiselm.ui.bead_run").open(controller, phone_owner))
  MiniTest.finally(function()
    if nvim.api.nvim_buf_is_valid(f.buffer) then
      nvim.api.nvim_buf_delete(f.buffer, { force = true })
    end
  end)
  function f:text()
    return table.concat(nvim.api.nvim_buf_get_lines(self.buffer, 0, -1, false), "\n")
  end
  return f
end

T["Run view shows current Bead and phase without stealing review focus"] = function()
  local f = fixture()
  local other = nvim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    nvim.api.nvim_buf_delete(other, { force = true })
  end)
  nvim.api.nvim_set_current_buf(other)
  for _, phase in ipairs({ "preparing", "working", "verifying", "awaiting_promotion", "promoting" }) do
    f.controller.options.on_progress({ run_id = "run-1", bead_id = "b-2", index = 2, total = 3, phase = phase })
    assert(f:text():find("b-2", 1, true), f:text())
    assert(f:text():find("2/3", 1, true), f:text())
    assert(not f:text():find("Starting", 1, true), f:text())
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), other)
  end
  assert(f:text():find("Promoting", 1, true), f:text())
end

T["completion distinguishes task acceptance from traversal"] = MiniTest.new_set({
  parametrize = {
    { 0, 0, 3, "Run ended with failures" },
    { 1, 1, 1, "Run ended with failures" },
    { 0, 3, 0, "Run ended with rejections" },
    { 3, 0, 0, "Run complete" },
  },
})
T["completion distinguishes task acceptance from traversal"]["summary"] = function(accepted, rejected, failed, headline)
  local f = fixture()
  local summary = { accepted = {}, failed = {}, text = "Run run-1\nAccepted: (test handoff)" }
  for i = 1, accepted do
    summary.accepted[i] = "b-" .. i
  end
  for _ = 1, rejected do
    summary.failed[#summary.failed + 1] = { outcome = "rejected" }
  end
  for _ = 1, failed do
    summary.failed[#summary.failed + 1] = { outcome = "verification_failed" }
  end
  f.controller.status = "completed"
  f.done(true, nil, summary)
  assert(f:text():find(headline, 1, true), f:text())
  local counts = string.format("Accepted: %d | Rejected: %d | Failed: %d", accepted, rejected, failed)
  assert(f:text():find(counts, 1, true), f:text())
  MiniTest.expect.equality(f.disposed, 1)
  local final = f:text()
  f.controller.options.on_progress({ run_id = "run-1", bead_id = "b-1", phase = "working", index = 1, total = 3 })
  MiniTest.expect.equality(f:text(), final)
end

T["disposal after acceptance"] = MiniTest.new_set({
  parametrize = { { true, false }, { false, true }, { true, true } },
})
T["disposal after acceptance"]["reports each failure and releases both owners once"] = function(run_fails, phone_fails)
  local untracked, disconnected = 0, 0
  local f = fixture(run_fails and "fixture disposal failed" or nil, {
    track_run = function()
      return true
    end,
    untrack_run = function()
      untracked = untracked + 1
    end,
    dispose = function()
      disconnected = disconnected + 1
      return not phone_fails, phone_fails and "phone cleanup failed" or nil
    end,
  })
  f.controller.status = "completed"
  f.done(true, nil, { accepted = { "a", "b", "c" }, failed = {}, text = "Run run-1\nFixture handoff" })
  local text = f:text()
  MiniTest.expect.equality(text:match("^[^\n]+"), "Run disposal failed")
  assert(text:find("Accepted: 3 | Rejected: 0 | Failed: 0", 1, true), text)
  assert(text:find("Run run-1\nFixture handoff\nCopy this host handoff", 1, true), text)
  MiniTest.expect.equality(text:find("fixture disposal failed", 1, true) ~= nil, run_fails)
  MiniTest.expect.equality(text:find("phone cleanup failed", 1, true) ~= nil, phone_fails)
  MiniTest.expect.equality({ untracked, disconnected, f.disposed }, { 1, 1, 1 })
  nvim.api.nvim_buf_delete(f.buffer, { force = true })
  MiniTest.expect.equality({ untracked, disconnected, f.disposed }, { 1, 1, 1 })
end

T["other Run outcomes"] = MiniTest.new_set({
  parametrize = {
    { "stopped", "Run stopped: readiness failed" },
    { "continuation", "Saved decision complete; remaining work needs fresh approval" },
    { "rejected", "Run ended with rejections" },
    { "verification_failed", "Run ended with failures" },
  },
})
T["other Run outcomes"]["remain visible alongside disposal failures"] = function(outcome, headline)
  for _, fails in ipairs({ false, true }) do
    local f = fixture(fails and "fixture disposal failed" or nil)
    local failed = {}
    if outcome == "rejected" or outcome == "verification_failed" then
      failed[1] = { outcome = outcome }
    end
    local stopped = outcome == "stopped"
    f.controller.status = stopped and "failed" or "completed"
    f.done(not stopped, stopped and "readiness failed" or nil, {
      accepted = {},
      failed = failed,
      continuation_required = outcome == "continuation",
      text = "Fixture handoff",
    })
    local text = f:text()
    assert(text:find(headline, 1, true), text)
    MiniTest.expect.equality(text:match("^[^\n]+"), fails and "Run disposal failed" or headline)
    MiniTest.expect.equality(text:find("fixture disposal failed", 1, true) ~= nil, fails)
  end
end

T["closing active Run view disposes its controller once"] = function()
  local f = fixture()
  nvim.api.nvim_buf_delete(f.buffer, { force = true })
  MiniTest.expect.equality(f.disposed, 1)
end

T["budget hold keeps Sessions until explicit stop"] = function()
  local f = fixture()
  f.controller.status = "held"
  f.done(false, "budget exhausted", { accepted = {}, failed = {}, text = "Provider budget held" })
  MiniTest.expect.equality(f.disposed, 0)
  assert(f:text():find("Run held", 1, true), f:text())
  nvim.api.nvim_buf_delete(f.buffer, { force = true })
  MiniTest.expect.equality(f.disposed, 1)
end

T["q stops a held Run and preserves its multiline handoff"] = function()
  local f = fixture()
  f.controller.status = "held"
  f.controller.summary.text = "Run run-1\nProvider budget held"
  f.done(false, "budget exhausted", f.controller.summary)
  nvim.api.nvim_feedkeys("q", "mx!", false)
  MiniTest.expect.equality(f.disposed, 1)
  assert(f:text():find("Run stopped by operator", 1, true), f:text())
  assert(f:text():find("Provider budget held", 1, true), f:text())
end

T["waiting view owns a controller without starting it"] = function()
  local started, disposed = 0, 0
  local controller = {
    status = "new",
    options = { envelope = { run_id = "run-waiting" } },
    start = function()
      started = started + 1
      return true
    end,
    dispose = function(self)
      disposed = disposed + 1
      self.status = "disposed"
      return true
    end,
  }
  ---@cast controller louiselm.workflow.BeadExecutor
  local ui = require("louiselm.ui.bead_run")
  assert(not ui.waiting(controller, { run_id = "other", registration_id = "selection", revision = 1 }))
  local buffer = assert(ui.waiting(controller, { run_id = "run-waiting", registration_id = "selection", revision = 2 }))
  local text = table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
  assert(text:find("Waiting", 1, true), text)
  assert(text:find("run-waiting", 1, true), text)
  assert(text:find("selection, revision 2", 1, true), text)
  MiniTest.expect.equality(started, 0)
  nvim.api.nvim_buf_delete(buffer, { force = true })
  MiniTest.expect.equality(disposed, 1)
  MiniTest.expect.equality(started, 0)
end

T["waiting view owns and disconnects its explicit phone controller"] = function()
  local tracked, untracked, disconnected, started, disposed = 0, 0, 0, 0, 0
  local controller = {
    status = "new",
    options = { envelope = { run_id = "run-waiting" } },
    start = function()
      started = started + 1
      return true
    end,
    dispose = function(self)
      disposed = disposed + 1
      self.status = "disposed"
      return true
    end,
  }
  local owner = {
    track_run = function(_, value)
      MiniTest.expect.equality(value, controller)
      tracked = tracked + 1
      return true
    end,
    untrack_run = function(_, value)
      MiniTest.expect.equality(value, controller)
      untracked = untracked + 1
    end,
    dispose = function()
      disconnected = disconnected + 1
      return true
    end,
  }
  ---@cast controller louiselm.workflow.BeadExecutor
  local buffer = assert(require("louiselm.ui.bead_run").waiting(controller, {
    run_id = "run-waiting",
    registration_id = "selection",
    revision = 1,
  }, owner))
  local text = table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
  assert(text:find("connecting", 1, true), text)
  MiniTest.expect.equality({ tracked, started }, { 1, 0 })
  nvim.api.nvim_buf_delete(buffer, { force = true })
  MiniTest.expect.equality({ untracked, disconnected, disposed, started }, { 1, 1, 1, 0 })
end

T["waiting view refuses failed phone registration without starting the Run"] = function()
  local controller = {
    status = "new",
    options = { envelope = { run_id = "run-waiting" } },
  }
  local owner = {
    track_run = function()
      return false, "duplicate Run"
    end,
    untrack_run = function() end,
    dispose = function()
      return true
    end,
  }
  ---@cast controller louiselm.workflow.BeadExecutor
  local buffer, err = require("louiselm.ui.bead_run").waiting(controller, nil, owner)
  MiniTest.expect.equality({ buffer, err }, { nil, "duplicate Run" })
  MiniTest.expect.equality(controller.status, "new")
end

T["active view tracks and releases the exact phone owner"] = function()
  local tracked, untracked, disconnected, started, disposed = 0, 0, 0, 0, 0
  local controller = {
    status = "new",
    options = { envelope = { run_id = "run-1" } },
    summary = { accepted = {}, failed = {}, text = "" },
    start = function(self)
      started = started + 1
      self.status = "active"
      return true
    end,
    dispose = function(self)
      disposed = disposed + 1
      self.status = "disposed"
      return true
    end,
  }
  local owner = {
    track_run = function(_, value)
      MiniTest.expect.equality(value, controller)
      tracked = tracked + 1
      return true
    end,
    untrack_run = function(_, value)
      MiniTest.expect.equality(value, controller)
      untracked = untracked + 1
    end,
    dispose = function()
      disconnected = disconnected + 1
      return true
    end,
  }
  ---@cast controller louiselm.workflow.BeadExecutor
  local buffer = assert(require("louiselm.ui.bead_run").open(controller, owner))
  MiniTest.expect.equality({ tracked, started }, { 1, 1 })
  nvim.api.nvim_buf_delete(buffer, { force = true })
  MiniTest.expect.equality({ untracked, disconnected, disposed }, { 1, 1, 1 })
end

T["active view never starts after failed phone owner registration"] = function()
  local started = 0
  local controller = {
    status = "new",
    options = { envelope = { run_id = "run-1" } },
    start = function()
      started = started + 1
      return true
    end,
  }
  local owner = {
    track_run = function()
      return false, "duplicate Run"
    end,
    untrack_run = function() end,
    dispose = function()
      return true
    end,
  }
  ---@cast controller louiselm.workflow.BeadExecutor
  local buffer, err = require("louiselm.ui.bead_run").open(controller, owner)
  MiniTest.expect.equality({ buffer, err, started }, { nil, "duplicate Run", 0 })
end

T["an asynchronous readiness failure releases the phone and Run owners"] = function()
  local done, disconnected, disposed
  local controller = {
    status = "new",
    options = { envelope = { run_id = "run-1" } },
    summary = { accepted = {}, failed = {}, text = "" },
    start = function(_, callback)
      done = callback
      return true
    end,
    dispose = function(self)
      disposed = true
      self.status = "disposed"
      return true
    end,
  }
  local owner = {
    track_run = function()
      return true
    end,
    untrack_run = function() end,
    dispose = function()
      disconnected = true
      return true
    end,
  }
  ---@cast controller louiselm.workflow.BeadExecutor
  local buffer = assert(require("louiselm.ui.bead_run").open(controller, owner))
  done(false, "Run readiness input cleanup failed", controller.summary)
  MiniTest.expect.equality({ disconnected, disposed }, { true, true })
  nvim.api.nvim_buf_delete(buffer, { force = true })
end

return T
