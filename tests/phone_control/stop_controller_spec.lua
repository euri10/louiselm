local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local owner_reports = require("tests.fixtures.phone_owner_reports")
local wait_for_file = require("tests.fixtures.wait_for_file")
local Controller = require("louiselm.phone_control.controller")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")
local Session = require("louiselm.session")

local T = MiniTest.new_set()

local function stop_and_send(with_waiting)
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
    end))
    assert(opened)
  end
  local api = assert(Session.new({
    hold = {
      provider = "test-service",
      command = nvim.v.progpath,
      env = { LOUISELM_MOCK_MODE = "hold" },
      args = {
        "--headless",
        "--noplugin",
        "-u",
        root .. "/tests/mock/init.lua",
        "-c",
        "lua require('louiselm.dev.mock_agent').run()",
      },
    },
  }, nil, { usage_directory = directory .. "/usage" }))
  local controller =
    Controller.new({ service = { nvim.fn.exepath("python3"), root .. "/tests/fixtures/phone_control_owner_stub.py" } })
  MiniTest.finally(function()
    controller:dispose()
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
  local session = assert(api:create_session("hold", { cwd = root }))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  local dispatched
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = event.data.turn_id
    end
  end)
  local target = assert(session:prompt("desktop active"))
  assert(nvim.wait(6000, function()
    return dispatched == target
  end))
  if with_waiting then
    local waiting
    assert(session:enqueue("desktop waiting", function(id)
      waiting = id
    end))
    assert(nvim.wait(6000, function()
      return waiting ~= nil
    end))
  end
  local controller_id = string.rep("01", 16)
  assert(
    controller:attach(
      controller_id,
      { pipe = pipe, process = process, clock = clock, generation = string.rep("09", 16) }
    )
  )
  local subject = assert(controller:track(session))
  local payload = "01" .. target
  local bytes = payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)
  local operation = string.rep("02", 16)
  local request = {
    v = 1,
    type = "stop_turn",
    controller_id = controller_id,
    grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "hold" }, groups = { "operate_sessions" } },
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
      action = 9,
      interaction = 1,
      expected_revision = controller.subjects[subject].projection.revision,
      payload = payload,
      payload_hash = nvim.fn.sha256(bytes),
    },
  }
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
  MiniTest.expect.equality(read(request).type, "action_prepared")
  local result = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = operation,
    gate_id = string.rep("06", 16),
    remaining_ms = 5000,
  })
  MiniTest.expect.equality(result.state, "accepted")
  assert(nvim.wait(6000, function()
    local queue = session:queue_inspect()
    return queue.stop ~= nil and queue.stop.status == "acknowledged"
  end))
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.paused, with_waiting)
  MiniTest.expect.equality(require("louiselm.phone_control.projection").queue(queue).paused, with_waiting)
  if with_waiting then
    MiniTest.expect.equality(queue.entries[1].display_text, "desktop waiting")
  end
  assert(nvim.wait(6000, function()
    for _, report in ipairs(owner_reports(directory)) do
      if report.identity.operation_id == operation and type(report.outcome) == "table" and report.outcome.completed then
        return true
      end
    end
    return false
  end))

  local text = "phone waiting after Stop"
  local send = nvim.deepcopy(request)
  send.type = "send_prompt"
  send.request.action = 3
  send.request.operation_id = string.rep("07", 16)
  send.request.expected_revision = controller.subjects[subject].projection.revision
  send.request.payload = (string.char(1) .. text):gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end)
  send.request.payload_hash = nvim.fn.sha256(string.char(1) .. text)
  MiniTest.expect.equality(read(send).type, "action_prepared")
  local sent = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = send.request.operation_id,
    gate_id = string.rep("08", 16),
    remaining_ms = 5000,
  })
  if not with_waiting then
    MiniTest.expect.equality(sent.state, "accepted")
    assert(nvim.wait(6000, function()
      return dispatched ~= target
    end))
    return
  end
  MiniTest.expect.equality(sent.state, "queued")
  assert(nvim.wait(6000, function()
    return #session:queue_inspect().entries == 2
  end))
  queue = session:queue_inspect()
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.entries[1].display_text, "desktop waiting")
  MiniTest.expect.equality(queue.entries[2].display_text, text)
  MiniTest.expect.equality(dispatched, target)

  for index = 1, 18 do
    assert(session:enqueue("desktop " .. index, function() end))
  end
  assert(nvim.wait(6000, function()
    return #session:queue_inspect().entries == 20
  end))
  send.request.operation_id = string.rep("0a", 16)
  send.request.expected_revision = controller.subjects[subject].projection.revision
  MiniTest.expect.equality(read(send).type, "action_prepared")
  local full = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = send.request.operation_id,
    gate_id = string.rep("0b", 16),
    remaining_ms = 5000,
  })
  MiniTest.expect.equality(full.state, "fenced_no_effect")
  MiniTest.expect.equality(#session:queue_inspect().entries, 20)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
  MiniTest.expect.equality(dispatched, target)

  local next_target = assert(session:prompt("another desktop turn"))
  assert(nvim.wait(6000, function()
    return dispatched == next_target
  end))
  local replacement_text = "replace the active instruction"
  local function decode_hex(value)
    return value:gsub("..", function(pair)
      return string.char(tonumber(pair, 16))
    end)
  end
  local replacement_operation = string.rep("0c", 16)
  local replace = nvim.deepcopy(request)
  replace.type = "stop_and_send"
  replace.request.action = 10
  replace.request.operation_id = replacement_operation
  replace.request.expected_revision = controller.subjects[subject].projection.revision
  local replacement_payload = string.char(1) .. decode_hex(next_target) .. replacement_text
  replace.request.payload = replacement_payload:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end)
  replace.request.payload_hash = nvim.fn.sha256(replacement_payload)
  MiniTest.expect.equality(read(replace).type, "action_prepared")
  local reserved = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = replacement_operation,
    gate_id = string.rep("0d", 16),
    remaining_ms = 5000,
  })
  MiniTest.expect.equality(reserved.state, "accepted")
  assert(nvim.wait(6000, function()
    local value = session:queue_inspect().replacement
    return value ~= nil and value.cancellation == "acknowledged"
  end))
  local replacement = assert(session:queue_inspect().replacement)
  MiniTest.expect.equality(replacement.status, "acknowledged")
  MiniTest.expect.equality(dispatched, next_target)
  assert(nvim.wait(6000, function()
    for _, report in ipairs(owner_reports(directory)) do
      if
        report.identity.operation_id == replacement_operation
        and type(report.outcome) == "table"
        and report.outcome.completed
      then
        return true
      end
    end
    return false
  end))
  nvim.wait(100)
  MiniTest.expect.equality(dispatched, next_target)
  local competing, reason = session:stop_and_send(next_target, "desktop competing draft", function() end)
  MiniTest.expect.equality(competing, false)
  MiniTest.expect.equality(reason, "turn changed; review it again")
  local competing_phone = nvim.deepcopy(replace)
  competing_phone.request.operation_id = string.rep("1d", 16)
  competing_phone.request.expected_revision = controller.subjects[subject].projection.revision
  local competing_payload = string.char(1) .. decode_hex(next_target) .. "phone competing draft"
  competing_phone.request.payload = competing_payload:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end)
  competing_phone.request.payload_hash = nvim.fn.sha256(competing_payload)
  MiniTest.expect.equality(read(competing_phone).type, "action_prepared")
  MiniTest.expect.equality(
    read({
      v = 2,
      type = "action_commit",
      controller_id = controller_id,
      operation_id = competing_phone.request.operation_id,
      gate_id = string.rep("1e", 16),
      remaining_ms = 5000,
    }).state,
    "fenced_no_effect"
  )
  MiniTest.expect.equality(session:queue_inspect().replacement.entry.display_text, replacement_text)

  local dispatch = nvim.deepcopy(request)
  dispatch.type = "dispatch_replacement"
  dispatch.request.action = 11
  dispatch.request.interaction = 0
  dispatch.request.operation_id = string.rep("0e", 16)
  dispatch.request.expected_revision = controller.subjects[subject].projection.revision
  local dispatch_payload = string.char(1)
    .. decode_hex(next_target)
    .. decode_hex(replacement.entry.id)
    .. decode_hex(replacement_operation)
  dispatch.request.payload = dispatch_payload:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end)
  dispatch.request.payload_hash = nvim.fn.sha256(dispatch_payload)
  local wrong_period = nvim.deepcopy(dispatch)
  wrong_period.request.operation_id = string.rep("10", 16)
  wrong_period.request.period_id = string.rep("11", 16)
  MiniTest.expect.equality(read(wrong_period).type, "action_prepared")
  local refused = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = wrong_period.request.operation_id,
    gate_id = string.rep("12", 16),
    remaining_ms = 5000,
  })
  MiniTest.expect.equality(refused.state, "fenced_no_effect")
  MiniTest.expect.equality(dispatched, next_target)
  MiniTest.expect.equality(read(dispatch).type, "action_prepared")
  local authorized = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = dispatch.request.operation_id,
    gate_id = string.rep("0f", 16),
    remaining_ms = 5000,
  })
  MiniTest.expect.equality(authorized.state, "dispatched")
  assert(nvim.wait(6000, function()
    local value = session:queue_inspect().replacement
    return value ~= nil and value.status == "dispatched"
  end))
  MiniTest.expect.equality(session:queue_inspect().replacement.entry.display_text, replacement_text)
  MiniTest.expect.equality(#session:queue_inspect().entries, 20)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
  assert(dispatched ~= next_target)
  local replacement_turn, dispatch_operation = dispatched, dispatch.request.operation_id
  local late = nvim.deepcopy(request)
  late.request.operation_id = string.rep("15", 16)
  late.request.expected_revision = controller.subjects[subject].projection.revision
  late.request.payload = "01" .. next_target
  late.request.payload_hash = nvim.fn.sha256(string.char(1) .. decode_hex(next_target))
  MiniTest.expect.equality(read(late).type, "action_prepared")
  local stale = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = late.request.operation_id,
    gate_id = string.rep("16", 16),
    remaining_ms = 5000,
  })
  MiniTest.expect.equality(stale.state, "fenced_no_effect")
  MiniTest.expect.equality(session:inspect().turn_id, replacement_turn)

  assert(session:stop(replacement_turn))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready" and session:queue_inspect().replacement == nil
  end))
  local veto_target = assert(session:prompt("desktop turn for veto"))
  assert(nvim.wait(6000, function()
    return dispatched == veto_target and session:inspect().status ~= "ready" and not session:queue_inspect().pending
  end))
  nvim.wait(50)
  local veto_operation = string.rep("17", 16)
  replace.request.operation_id = veto_operation
  replace.request.expected_revision = controller.subjects[subject].projection.revision
  replacement_payload = string.char(1) .. decode_hex(veto_target) .. replacement_text
  replace.request.payload = replacement_payload:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end)
  replace.request.payload_hash = nvim.fn.sha256(replacement_payload)
  MiniTest.expect.equality(read(replace).type, "action_prepared")
  local veto_reservation = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = veto_operation,
    gate_id = string.rep("18", 16),
    remaining_ms = 5000,
  })
  assert(veto_reservation.state == "accepted", nvim.inspect(veto_reservation))
  assert(nvim.wait(6000, function()
    local value = session:queue_inspect().replacement
    return value ~= nil and value.cancellation == "acknowledged"
  end))
  local veto_entry = assert(session:queue_inspect().replacement).entry.id
  local veto = nvim.deepcopy(request)
  veto.request.operation_id = string.rep("19", 16)
  veto.request.expected_revision = controller.subjects[subject].projection.revision
  veto.request.payload = "01" .. veto_target
  veto.request.payload_hash = nvim.fn.sha256(string.char(1) .. decode_hex(veto_target))
  -- A delayed Stop from the original active turn cannot veto its successor.
  local delayed = nvim.deepcopy(veto)
  delayed.request.operation_id = string.rep("31", 16)
  delayed.request.expected_revision = replace.request.expected_revision
  MiniTest.expect.equality(read(delayed).type, "action_prepared")
  local refused = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = delayed.request.operation_id,
    gate_id = string.rep("32", 16),
    remaining_ms = 5000,
  })
  MiniTest.expect.equality({ refused.state, refused.code }, { "fenced_no_effect", "stale_subject" })
  MiniTest.expect.equality(assert(session:queue_inspect().replacement).status, "acknowledged")
  MiniTest.expect.equality(read(veto).type, "action_prepared")
  MiniTest.expect.equality(
    read({
      v = 2,
      type = "action_commit",
      controller_id = controller_id,
      operation_id = veto.request.operation_id,
      gate_id = string.rep("1a", 16),
      remaining_ms = 5000,
    }).state,
    "accepted"
  )
  assert(nvim.wait(6000, function()
    local value = session:queue_inspect().replacement
    return value ~= nil and value.status == "unsent"
  end))
  dispatch.request.operation_id = string.rep("1b", 16)
  dispatch.request.expected_revision = controller.subjects[subject].projection.revision
  dispatch_payload = string.char(1) .. decode_hex(veto_target) .. decode_hex(veto_entry) .. decode_hex(veto_operation)
  dispatch.request.payload = dispatch_payload:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end)
  dispatch.request.payload_hash = nvim.fn.sha256(dispatch_payload)
  MiniTest.expect.equality(read(dispatch).type, "action_prepared")
  MiniTest.expect.equality(
    read({
      v = 2,
      type = "action_commit",
      controller_id = controller_id,
      operation_id = dispatch.request.operation_id,
      gate_id = string.rep("1c", 16),
      remaining_ms = 5000,
    }).state,
    "fenced_no_effect"
  )
  MiniTest.expect.equality(dispatched, veto_target)
  MiniTest.expect.equality(session:queue_inspect().replacement.entry.display_text, replacement_text)
  MiniTest.expect.equality(#session:queue_inspect().entries, 20)
  MiniTest.expect.equality(session:queue_inspect().paused, true)

  local removed
  assert(session:queue_cancel(veto_entry, session:queue_inspect().revision, function(changed)
    removed = changed
  end))
  assert(nvim.wait(6000, function()
    return removed ~= nil
  end))
  assert(removed)
  local queued_phone = session:queue_inspect().entries[2]
  MiniTest.expect.equality(queued_phone.display_text, text)
  local moved
  assert(session:queue_move(queued_phone.id, 1, session:queue_inspect().revision, function(changed)
    moved = changed
  end))
  assert(nvim.wait(6000, function()
    return moved ~= nil
  end))
  assert(moved)
  local continued, continue_error
  assert(session:queue_continue(session:queue_inspect().revision, function(changed, err)
    continued, continue_error = changed, err
  end))
  assert(nvim.wait(6000, function()
    return continued ~= nil
  end))
  assert(continued, continue_error)
  assert(
    wait_for_file(directory .. "/queue-helper-started", 6000),
    nvim.inspect({
      queue = session:queue_inspect(),
      status = session:inspect().status,
      controller_error = controller.last_error,
      attached = controller.registration ~= nil,
      subject_current = controller.sessions[session] == controller.subjects[subject],
      authorizer_matches = session.phone_queue_authorizers[controller] == controller.sessions[session].queue_authorizer,
      uncertain = controller.uncertain_sessions[session],
    })
  )
  MiniTest.expect.equality(dispatched, veto_target)
  local queued_commit = {
    v = 2,
    type = "queued_commit",
    controller_id = controller_id,
    subject_id = subject,
    operation_id = queued_phone.id,
    gate_id = string.rep("1f", 16),
    remaining_ms = 5000,
    grant_id = send.request.grant_id,
    grant_revision = send.request.grant_revision,
    receiver_identity = send.request.receiver_identity,
  }
  local forged = nvim.deepcopy(queued_commit)
  forged.grant_id = string.rep("20", 16)
  MiniTest.expect.equality(read(forged).code, "unavailable")
  MiniTest.expect.equality(dispatched, veto_target)
  MiniTest.expect.equality(read(queued_commit).type, "queued_dispatched")
  assert(
    nvim.wait(6000, function()
      for _, report in ipairs(owner_reports(directory)) do
        if
          report.identity.operation_id == queued_phone.phone_origin.action_identity.operation_id
          and type(report.outcome) == "table"
          and report.outcome.dispatched
        then
          return true
        end
      end
      return false
    end),
    "queued Send dispatch has no durable owner outcome"
  )
  assert(nvim.wait(6000, function()
    return dispatched ~= veto_target
  end))
  MiniTest.expect.equality(session:queue_inspect().active.display_text, text)
  local already_dispatched = dispatched
  peer:close()
  nvim.wait(25)
  MiniTest.expect.equality(session:inspect().turn_id, already_dispatched)
  assert(session:cancel())
  assert(
    nvim.wait(6000, function()
      for _, report in ipairs(owner_reports(directory)) do
        if
          report.identity.operation_id == queued_phone.phone_origin.action_identity.operation_id
          and type(report.outcome) == "table"
          and report.outcome.interrupted
          and report.outcome.interrupted.evidence
            == nvim.fn.sha256(
              "louiselm-phone-owner-interrupted-v1:" .. report.identity.operation_id .. ":" .. already_dispatched
            )
        then
          return true
        end
      end
      return false
    end),
    "confirmed cancellation did not interrupt the exact queued Send"
  )
  assert(nvim.fn.writefile({}, directory .. "/queue-helper-release") == 0)
  local interrupted
  for _, report in ipairs(owner_reports(directory)) do
    if
      report.identity.operation_id == dispatch_operation
      and type(report.outcome) == "table"
      and report.outcome.interrupted
    then
      interrupted = report.outcome.interrupted.evidence
    end
  end
  MiniTest.expect.equality(
    interrupted,
    nvim.fn.sha256("louiselm-phone-owner-interrupted-v1:" .. dispatch_operation .. ":" .. replacement_turn)
  )
end

T["a registered phone Stops the exact turn and preserves the desktop queue"] = function()
  stop_and_send(true)
end

T["a registered phone can Send immediately after Stop with nothing waiting"] = function()
  stop_and_send(false)
end

return T
