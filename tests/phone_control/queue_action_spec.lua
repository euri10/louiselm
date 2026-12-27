local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Controller = require("louiselm.phone_control.controller")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")
local Session = require("louiselm.session")
local owner_reports = require("tests.fixtures.phone_owner_reports")
local wait_for_file = require("tests.fixtures.wait_for_file")

local T = MiniTest.new_set()

local function reported(directory, operation, kind)
  for _, report in ipairs(owner_reports(directory)) do
    if
      report.identity.operation_id == operation
      and (report.outcome == kind or (type(report.outcome) == "table" and type(report.outcome[kind]) == "table"))
    then
      return true
    end
  end
  return false
end

T["queued Send requires a complete owner report for the matching operation"] = function()
  local directory = nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  MiniTest.finally(function()
    nvim.fn.delete(directory, "rf")
  end)
  local path = directory .. "/owner-reports.jsonl"
  MiniTest.expect.equality(owner_reports(directory), {})
  local other = '{"identity":{"operation_id":"other"},"outcome":{"completed":{}}}'
  local prefix = '{"identity":{"operation_id":"send"},"outcome":'
  local queued = '{"identity":{"operation_id":"send"},"outcome":{"queued":{}}}'
  assert(nvim.fn.writefile({ other, queued, prefix }, path, "b") == 0)
  MiniTest.expect.equality(reported(directory, "send", "completed"), false)
  MiniTest.expect.equality(reported(directory, "other", "completed"), true)
  assert(nvim.fn.writefile({ '{"completed":{}}}' }, path, "ab") == 0)
  MiniTest.expect.equality(reported(directory, "send", "completed"), false)
  assert(nvim.fn.writefile({ "" }, path, "a") == 0)
  MiniTest.expect.equality(reported(directory, "send", "completed"), true)
  assert(nvim.fn.writefile({ prefix }, path, "a") == 0)
  MiniTest.expect.error(function()
    owner_reports(directory)
  end, "Expected value")
end

local function registered_queue(send_text, expected, recording_failure)
  require("needs_linux")("PID namespaces and the boot clock in /proc")
  local root, directory = nvim.fn.getcwd(), nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
  local listener, pipe = assert(nvim.uv.new_pipe(false)), assert(nvim.uv.new_pipe(false))
  local peer
  assert(listener:bind(directory .. "/receiver.sock") == 0)
  assert(listener:listen(1, function(err)
    assert(not err)
    peer = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(peer) == 0)
  end) == 0)
  pipe:connect(directory .. "/receiver.sock", function(err)
    assert(not err)
  end)
  assert(nvim.wait(5000, function()
    return peer ~= nil
  end))
  local namespace = assert(nvim.uv.fs_readlink("/proc/self/ns/pid"))
  local verifier = { "python3", root .. "/tests/fixtures/phone_clock_verifier.py", "healthy" }
  local process = assert(Process.new(nvim.uv.os_getpid(), namespace, verifier))
  local clock = Clock.new(verifier)
  for _, item in ipairs({ process, clock }) do
    local opened
    item:open(function(ok)
      opened = ok
    end)
    assert(nvim.wait(5000, function()
      return opened ~= nil
    end) and opened)
  end
  local api = assert(Session.new({
    mock = {
      provider = "test-service",
      command = "python3",
      env = { LOUISELM_SYNTHETIC_COUNTS = directory },
      args = { root .. "/tests/fixtures/session_progress_agent.py", "phone-stop" },
    },
  }, nil, { usage_directory = directory .. "/usage" }))
  local controller = Controller.new({ service = { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" } })
  MiniTest.finally(function()
    controller:dispose()
    for _, id in ipairs(api:list_sessions()) do
      local owned = api:get_session(id)
      if owned and owned:queue_inspect().uncertain then
        assert(owned:abandon())
      end
    end
    local disposed, disposal_error
    assert(api:dispose(function(ok, err)
      disposed, disposal_error = ok, err
    end))
    assert(nvim.wait(6000, function()
      return disposed ~= nil
    end))
    assert(disposed, disposal_error)
    local flushed
    api:flush_recording(function()
      flushed = true
    end)
    assert(nvim.wait(6000, function()
      return flushed
    end))
    process:dispose()
    clock:dispose()
    for _, handle in ipairs({ listener, pipe, peer }) do
      if not handle:is_closing() then
        handle:close()
      end
    end
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
    nvim.fn.delete(directory, "rf")
  end)
  local session = assert(api:create_session("mock", { cwd = root }))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  session.queue = assert(require("louiselm.session.queue").new(session, session.owner.queue_store))
  session.queue:pause("review")
  local entries = {}
  for _, text in ipairs({ "one", "two", "three" }) do
    local id
    assert(session:enqueue(text, function(value)
      id = value
    end))
    assert(nvim.wait(6000, function()
      return id ~= nil
    end))
    entries[#entries + 1] = id
  end
  local controller_id = string.rep("01", 16)
  assert(
    controller:attach(
      controller_id,
      { pipe = pipe, process = process, clock = clock, generation = string.rep("09", 16) }
    )
  )
  local subject = assert(controller:track(session))
  local function read(message)
    local result
    controller:read(nvim.json.encode(message), function(value)
      result = value
    end)
    assert(nvim.wait(6000, function()
      return result ~= nil
    end))
    return result
  end
  local function mutate(action, payload, revision, operation)
    local bytes = payload:gsub("..", function(pair)
      return string.char(tonumber(pair, 16))
    end)
    local request = {
      v = 1,
      type = ({ [5] = "queue_cancel", [6] = "queue_move", [7] = "queue_replace", [8] = "queue_continue" })[action],
      controller_id = controller_id,
      grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "mock" }, groups = { "operate_sessions" } },
      period = {},
      proof = {},
      request = {
        controller_id = controller_id,
        subject_id = subject,
        operation_id = operation,
        receiver_identity = string.rep("03", 32),
        grant_id = string.rep("04", 16),
        grant_revision = 1,
        period_id = string.rep("05", 16),
        action = action,
        interaction = 1,
        expected_revision = revision,
        payload = payload,
        payload_hash = nvim.fn.sha256(bytes),
      },
    }
    MiniTest.expect.equality(read(request).type, "action_prepared")
    return read({
      v = 2,
      type = "action_commit",
      controller_id = controller_id,
      operation_id = operation,
      gate_id = string.rep("06", 16),
      remaining_ms = 5000,
    })
  end
  local function hex(bytes)
    return (bytes:gsub(".", function(byte)
      return string.format("%02x", byte:byte())
    end))
  end
  local send_operation = string.rep("20", 16)
  local send_bytes = string.char(1) .. send_text
  local send = {
    v = 1,
    type = "send_prompt",
    controller_id = controller_id,
    grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "mock" }, groups = { "operate_sessions" } },
    period = {},
    proof = {},
    request = {
      controller_id = controller_id,
      subject_id = subject,
      operation_id = send_operation,
      receiver_identity = string.rep("03", 32),
      grant_id = string.rep("04", 16),
      grant_revision = 1,
      period_id = string.rep("05", 16),
      action = 3,
      interaction = 1,
      expected_revision = controller.subjects[subject].projection.revision,
      payload = hex(send_bytes),
      payload_hash = nvim.fn.sha256(send_bytes),
    },
  }
  MiniTest.expect.equality(read(send).type, "action_prepared")
  MiniTest.expect.equality(
    read({
      v = 2,
      type = "action_commit",
      controller_id = controller_id,
      operation_id = send_operation,
      gate_id = string.rep("21", 16),
      remaining_ms = 5000,
    }).state,
    "queued"
  )
  local queued = session:queue_inspect()
  local entry = queued.entries[#queued.entries]
  MiniTest.expect.equality(entry.display_text, send_text)
  local removed
  assert(session:queue_cancel(entry.id, queued.revision, function(changed)
    removed = changed
  end))
  assert(nvim.wait(6000, function()
    return removed ~= nil
  end) and removed)
  assert(
    nvim.wait(6000, function()
      return reported(directory, send_operation, "removed")
    end),
    "removed queued Send has no durable owner outcome"
  )
  local revision = session:queue_inspect().revision
  assert(revision ~= controller.subjects[subject].projection.revision)
  MiniTest.expect.equality(mutate(6, "01" .. entries[3] .. "0001", revision, string.rep("10", 16)).state, "completed")
  MiniTest.expect.equality(session:queue_inspect().entries[1].id, entries[3])
  local stale = mutate(5, "01" .. entries[1], revision, string.rep("11", 16))
  MiniTest.expect.equality({ stale.state, stale.code }, { "fenced_no_effect", "stale_subject" })
  revision = session:queue_inspect().revision
  MiniTest.expect.equality(mutate(5, "01" .. entries[1], revision, string.rep("12", 16)).state, "completed")
  revision = session:queue_inspect().revision
  local replacement = "private phone queue replacement"
  local replaced = mutate(7, "01" .. entries[2] .. hex(replacement), revision, string.rep("13", 16))
  MiniTest.expect.equality(replaced.state, "completed")
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.entries[2].display_text, replacement)
  MiniTest.expect.equality(queue.entries[2].phone_origin.grant_id, string.rep("04", 16))
  send.request.operation_id = string.rep("22", 16)
  send.request.expected_revision = controller.subjects[subject].projection.revision
  MiniTest.expect.equality(read(send).type, "action_prepared")
  MiniTest.expect.equality(
    read({
      v = 2,
      type = "action_commit",
      controller_id = controller_id,
      operation_id = send.request.operation_id,
      gate_id = string.rep("23", 16),
      remaining_ms = 5000,
    }).state,
    "queued"
  )
  local queued_entry = session:queue_inspect().entries[#session:queue_inspect().entries]
  local moved
  assert(session:queue_move(queued_entry.id, 1, session:queue_inspect().revision, function(ok)
    moved = ok
  end))
  assert(nvim.wait(6000, function()
    return moved ~= nil
  end) and moved)
  MiniTest.expect.equality(mutate(8, "01", session:queue_inspect().revision, string.rep("14", 16)).state, "completed")
  assert(wait_for_file(directory .. "/queue-helper-started", 6000))
  local function dispatch(gate)
    return read({
      v = 2,
      type = "queued_commit",
      controller_id = controller_id,
      subject_id = subject,
      operation_id = queued_entry.id,
      gate_id = string.rep(gate, 16),
      remaining_ms = 5000,
      grant_id = send.request.grant_id,
      grant_revision = send.request.grant_revision,
      receiver_identity = send.request.receiver_identity,
    }).type
  end
  if recording_failure then
    local usage = directory .. "/usage"
    assert(nvim.uv.fs_chmod(usage, 511))
    assert(nvim.uv.fs_stat(usage).mode % 512 == 511)
    MiniTest.expect.equality(dispatch("25"), "error")
    assert(nvim.fn.writefile({}, directory .. "/queue-helper-release") == 0)
    assert(nvim.wait(6000, function()
      local held = session:queue_inspect()
      return held.paused
        and not held.pending
        and held.active_status == "not_sent"
        and not controller.queued_actions[queued_entry.id]
    end))
    local held = session:queue_inspect()
    MiniTest.expect.equality(held.active, queued_entry)
    assert(nvim.uv.fs_chmod(usage, 448))
    assert(nvim.uv.fs_stat(usage).mode % 512 == 448)
    assert(nvim.fn.delete(directory .. "/queue-helper-release") == 0)
    assert(nvim.fn.delete(directory .. "/queue-helper-started") == 0)
    local refused
    assert(session:queue_phone({ action = 8, payload = string.char(1) }, held.revision, {}, {}, function(ok, err)
      refused = { ok, err }
    end))
    assert(nvim.wait(6000, function()
      return refused ~= nil
    end))
    MiniTest.expect.equality(refused, { false, "phone admission unavailable" })
    MiniTest.expect.equality(mutate(8, "01", held.revision, string.rep("15", 16)).state, "completed")
    assert(wait_for_file(directory .. "/queue-helper-started", 6000))
    MiniTest.expect.equality(session:queue_inspect().active, queued_entry)
    MiniTest.expect.equality(session:queue_inspect().active_turn_id, nil)
    MiniTest.expect.equality(reported(directory, send.request.operation_id, "dispatched"), false)
  end
  MiniTest.expect.equality(dispatch("24"), "queued_dispatched")
  assert(nvim.fn.writefile({}, directory .. "/queue-helper-release") == 0)
  assert(
    nvim.wait(6000, function()
      return reported(directory, send.request.operation_id, expected)
    end),
    "missing queued Send outcome " .. expected
  )
  local reports = table.concat(nvim.fn.readfile(directory .. "/owner-reports.jsonl"), "\n")
  MiniTest.expect.equality(reports:find(replacement, 1, true), nil)
  MiniTest.expect.equality(reports:find(send_text, 1, true), nil)
  if expected == "interrupted" then
    local failure = session:inspect().session_failure
    MiniTest.expect.equality(failure and failure.category, send_text == "failure" and "limit" or nil)
    MiniTest.expect.equality(session:inspect().status, "ready")
    MiniTest.expect.equality(session:queue_inspect().paused, true)
  end
end

T["registered queue changes use the reviewed queue revision and durable owner journal"] = function()
  registered_queue("phone queued instruction", "completed")
end

T["phone Continue of a held Send requires fresh queue and dispatch gates"] = function()
  registered_queue("held phone instruction", "completed", true)
end

T["a quota reply interrupts the dispatched queued Send and keeps waiting work paused"] = function()
  registered_queue("failure", "interrupted")
end

T["a lost Agent leaves the dispatched queued Send unknown"] = function()
  registered_queue("lose reply", "unknown")
end

T["a stop reason from a newer Agent ends the queued Send without completing it"] = function()
  registered_queue("new stop reason", "interrupted")
end

T["a malformed prompt reply leaves the dispatched queued Send unknown"] = function()
  registered_queue("malformed", "unknown")
end

return T
