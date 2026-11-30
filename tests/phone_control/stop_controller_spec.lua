local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Controller = require("louiselm.phone_control.controller")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")
local Session = require("louiselm.session")

local T = MiniTest.new_set()

T["a registered phone Stops the exact turn and preserves the desktop queue"] = function()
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
  local waiting
  assert(session:enqueue("desktop waiting", function(id)
    waiting = id
  end))
  assert(nvim.wait(6000, function()
    return waiting ~= nil
  end))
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
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.entries[1].display_text, "desktop waiting")
  assert(nvim.wait(6000, function()
    local path = directory .. "/owner-reports.jsonl"
    if nvim.uv.fs_stat(path) == nil then
      return false
    end
    for _, line in ipairs(nvim.fn.readfile(path)) do
      local report = nvim.json.decode(line)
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
  MiniTest.expect.equality(sent.state, "accepted")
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
end

return T
