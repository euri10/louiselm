local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local owner_reports = require("tests.fixtures.phone_owner_reports")
local T = MiniTest.new_set()

T["queue reports retry after restart without blocking independent Sends"] = function()
  local root, directory = nvim.fn.getcwd(), nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
  local store = require("louiselm.session.queue_store").new(directory .. "/queues")
  local Reports = require("louiselm.phone_control.queue_reports")
  local reporter
  MiniTest.finally(function()
    if reporter ~= nil then
      reporter:dispose()
    end
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
    nvim.fn.delete(directory, "rf")
  end)
  local function identity(operation)
    return {
      operation_id = operation,
      controller_id = string.rep("02", 16),
      subject_id = string.rep("03", 16),
      grant_id = string.rep("04", 16),
      grant_revision = 1,
      period_id = string.rep("05", 16),
      receiver_identity = string.rep("06", 32),
      action = 3,
      expected_revision = 1,
      recorded_at_ms = 1,
      payload_hash = string.rep("07", 32),
      project = root,
      agent = "mock",
    }
  end
  local first, second = identity(string.rep("11", 16)), identity(string.rep("12", 16))
  local revision, queue_id = 0, string.rep("13", 16)
  local function append(action, kind)
    local saved
    store:save(queue_id, revision, {
      queue_id = queue_id,
      agent = "mock",
      acp_session_id = "test",
      working_dir = root,
      state = { revision = revision + 1, prompt = "private queued content" },
      phone_reports = {
        { identity = action, entry_id = string.rep("14", 16), turn_id = "", outcome = kind },
      },
    }, function(err)
      assert(err == nil, err)
      saved = true
    end)
    assert(nvim.wait(6000, function()
      return saved
    end))
    revision = revision + 1
  end
  append(first, "queued")
  append(first, "removed")
  append(second, "queued")
  append(second, "removed")
  local oldest
  store:next_phone_report(0, function(value)
    oldest = value
  end)
  assert(nvim.wait(6000, function()
    return oldest ~= nil
  end))
  local guarded, guard_error
  store:record_phone_report(queue_id, revision + 1, {
    identity = first,
    entry_id = string.rep("14", 16),
    turn_id = "",
    outcome = "unknown",
  }, function(err)
    guarded, guard_error = true, err
  end)
  assert(nvim.wait(6000, function()
    return guarded
  end))
  assert(guard_error ~= nil, "a stale queue revision accepted recovery evidence")
  assert(nvim.fn.writefile({ first.operation_id }, directory .. "/fail-once-removed") == 0)
  local function reported(operation, kind)
    for _, report in ipairs(owner_reports(directory)) do
      if report.identity.operation_id == operation and type(report.outcome) == "table" and report.outcome[kind] then
        return true
      end
    end
    return false
  end
  reporter = assert(Reports.new(store, { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" }))
  reporter:kick()
  assert(nvim.wait(6000, function()
    return reported(second.operation_id, "removed")
  end))
  MiniTest.expect.equality(reported(first.operation_id, "removed"), false)
  assert(reporter:dispose())
  reporter = assert(
    Reports.new(
      require("louiselm.session.queue_store").new(store.directory),
      { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" }
    )
  )
  reporter:kick()
  assert(nvim.wait(6000, function()
    return reported(first.operation_id, "removed")
  end))
  local empty, reading = false, false
  assert(nvim.wait(6000, function()
    if not reading then
      reading = true
      store:next_phone_report(0, function(value, err)
        assert(err == nil, err)
        empty, reading = value == nil, false
      end)
    end
    return empty
  end))
  assert(reporter:dispose())
  reporter = nil
  append(identity(string.rep("15", 16)), "queued")
  local stale_ack
  store:ack_phone_report(oldest.outbox_id, function(err)
    assert(err == nil, err)
    stale_ack = true
  end)
  assert(nvim.wait(6000, function()
    return stale_ack
  end))
  local after_stale
  store:next_phone_report(0, function(value)
    after_stale = value
  end)
  assert(nvim.wait(6000, function()
    return after_stale ~= nil
  end))
  MiniTest.expect.equality(after_stale.identity.operation_id, string.rep("15", 16))
  assert(after_stale.outbox_id > oldest.outbox_id)
  local reports = table.concat(nvim.fn.readfile(directory .. "/owner-reports.jsonl"), "\n")
  MiniTest.expect.equality(reports:find("private", 1, true), nil)
end

local function abandoned_dispatch(replacement)
  local root, directory = nvim.fn.getcwd(), nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
  local store = require("louiselm.session.queue_store").new(directory .. "/queues")
  local Reports = require("louiselm.phone_control.queue_reports")
  local reporter
  MiniTest.finally(function()
    if reporter ~= nil then
      reporter:dispose()
    end
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
    nvim.fn.delete(directory, "rf")
  end)
  local text = "private abandoned active Send"
  local action = {
    operation_id = string.rep("31", 16),
    controller_id = string.rep("32", 16),
    subject_id = string.rep("33", 16),
    grant_id = string.rep("34", 16),
    grant_revision = 1,
    period_id = string.rep("35", 16),
    receiver_identity = string.rep("36", 32),
    action = 3,
    expected_revision = 1,
    recorded_at_ms = 1,
    payload_hash = nvim.fn.sha256(string.char(1) .. text),
    project = root,
    agent = "mock",
  }
  local state = {
    revision = 1,
    entries = {},
    paused = false,
    uncertain = false,
    active = {
      id = string.rep("37", 16),
      prompt = text,
      display_text = text,
      contexts = {},
      phone_origin = {
        grant_id = action.grant_id,
        grant_revision = 1,
        receiver_identity = action.receiver_identity,
        action_identity = action,
      },
    },
    active_status = "dispatched",
    active_turn_id = string.rep("38", 16),
  }
  if replacement then
    action.action = 11
    local entry = state.active
    entry.phone_origin = nil
    state.replacement = {
      entry = entry,
      turn_id = state.active_turn_id,
      target_turn_id = string.rep("40", 16),
      status = "dispatched",
      cancellation = "acknowledged",
      dispatch_identity = action,
    }
    state.active, state.active_turn_id, state.active_status = nil, nil, nil
  end
  local saved
  store:save(string.rep("39", 16), 0, {
    queue_id = string.rep("39", 16),
    agent = "mock",
    acp_session_id = "test",
    working_dir = root,
    agent_running = true,
    state = state,
  }, function(err)
    assert(err == nil, err)
    saved = true
  end)
  assert(nvim.wait(6000, function()
    return saved
  end))
  local checked, dead = false, false
  store.owner_dead = function(_, _, callback)
    nvim.schedule(function()
      checked = true
      callback(dead)
    end)
  end
  reporter = assert(Reports.new(store, { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" }))
  reporter:kick()
  assert(nvim.wait(6000, function()
    return checked
  end))
  nvim.wait(100)
  MiniTest.expect.equality(nvim.uv.fs_stat(directory .. "/owner-reports.jsonl"), nil)
  assert(reporter:dispose())
  dead = true
  reporter = assert(Reports.new(store, { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" }))
  reporter:kick()
  assert(
    nvim.wait(6000, function()
      for _, report in ipairs(owner_reports(directory)) do
        if report.identity.operation_id == action.operation_id and report.outcome == "unknown" then
          return true
        end
      end
      return false
    end),
    "dead owner's queued Send stayed falsely unqualified after restart"
  )
  local report_text = table.concat(nvim.fn.readfile(directory .. "/owner-reports.jsonl"), "\n")
  MiniTest.expect.equality(report_text:find(text, 1, true), nil)
end

T["restart marks a dead owner's active phone Send unknown without reopening its Session"] = function()
  abandoned_dispatch(false)
end

T["restart marks a dead owner's dispatched replacement unknown without replay"] = function()
  abandoned_dispatch(true)
end

return T
