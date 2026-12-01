local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Controller = require("louiselm.phone_control.controller")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")
local Session = require("louiselm.session")

local T = MiniTest.new_set()

T["a registered phone changes only the reviewed Session option and records its acknowledgement"] = function()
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
  local advertised = {
    {
      id = "model",
      name = "Model",
      category = "model",
      type = "select",
      currentValue = "a",
      options = { { value = "a", name = "A" }, { value = "b", name = "B" } },
    },
  }
  local api = assert(Session.new({
    mock = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        root .. "/tests/mock/init.lua",
        "-c",
        "lua require('louiselm.dev.mock_agent').run(" .. nvim.inspect({ config_options = advertised }) .. ")",
      },
    },
  }, nil, { usage_directory = directory .. "/usage" }))
  local controller = Controller.new({ service = { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" } })
  MiniTest.finally(function()
    controller:dispose()
    assert(api:dispose())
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
  local controller_id = string.rep("01", 16)
  assert(
    controller:attach(
      controller_id,
      { pipe = pipe, process = process, clock = clock, generation = string.rep("09", 16) }
    )
  )
  local subject = assert(controller:track(session))
  local payload = string.char(1, 1, 2)
  local request = {
    v = 1,
    type = "set_setting",
    controller_id = controller_id,
    grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "mock" }, groups = { "operate_sessions" } },
    period = {},
    proof = {},
    request = {
      controller_id = controller_id,
      subject_id = subject,
      operation_id = string.rep("02", 16),
      receiver_identity = string.rep("03", 32),
      grant_id = string.rep("04", 16),
      grant_revision = 1,
      period_id = string.rep("05", 16),
      action = 13,
      interaction = 1,
      expected_revision = controller.subjects[subject].projection.revision,
      payload = "010102",
      payload_hash = nvim.fn.sha256(payload),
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
  local function commit(operation, gate)
    return read({
      v = 2,
      type = "action_commit",
      controller_id = controller_id,
      operation_id = operation,
      gate_id = string.rep(gate, 16),
      remaining_ms = 5000,
    })
  end
  local blocked_change, blocked_turn
  session:on(function(event)
    if event.type == "state_changed" and event.data.status == "configuring" then
      blocked_change = select(2, session:set_config_option("model", "a"))
      blocked_turn = select(2, session:prompt("must not race"))
    end
  end)
  MiniTest.expect.equality(read(request).code, "out_of_scope")
  request.grant.groups = { "read", "operate_sessions" }
  MiniTest.expect.equality(read(request).type, "action_prepared")
  MiniTest.expect.equality(commit(request.request.operation_id, "06").state, "accepted")
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready" and session:inspect().config_options[1].current_value == "b"
  end))
  MiniTest.expect.equality({ blocked_change, blocked_turn }, { "session is not idle", "session is not ready" })
  assert(nvim.wait(6000, function()
    local path = directory .. "/owner-reports.jsonl"
    if nvim.uv.fs_stat(path) == nil then
      return false
    end
    for _, line in ipairs(nvim.fn.readfile(path)) do
      local report = nvim.json.decode(line)
      if
        report.identity.operation_id == request.request.operation_id
        and type(report.outcome) == "table"
        and report.outcome.completed
      then
        return true
      end
    end
    return false
  end))
  request.request.operation_id = string.rep("07", 16)
  MiniTest.expect.equality(read(request).type, "action_prepared")
  local stale = commit(request.request.operation_id, "08")
  MiniTest.expect.equality({ stale.state, stale.code }, { "fenced_no_effect", "stale_subject" })
  MiniTest.expect.equality(session:inspect().config_options[1].current_value, "b")
end

return T
