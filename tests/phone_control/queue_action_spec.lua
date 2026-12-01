local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Controller = require("louiselm.phone_control.controller")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")
local Session = require("louiselm.session")

local T = MiniTest.new_set()

T["registered queue changes use the reviewed queue revision and durable owner journal"] = function()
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
  local controller = Controller.new({ service = { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" } })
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
  local revision = session:queue_inspect().revision
  assert(revision ~= controller.subjects[subject].projection.revision)
  MiniTest.expect.equality(mutate(6, "01" .. entries[3] .. "0001", revision, string.rep("10", 16)).state, "completed")
  MiniTest.expect.equality(session:queue_inspect().entries[1].id, entries[3])
  local stale = mutate(5, "01" .. entries[1], revision, string.rep("11", 16))
  MiniTest.expect.equality({ stale.state, stale.code }, { "fenced_no_effect", "stale_subject" })
  revision = session:queue_inspect().revision
  MiniTest.expect.equality(mutate(5, "01" .. entries[1], revision, string.rep("12", 16)).state, "completed")
  revision = session:queue_inspect().revision
  MiniTest.expect.equality(mutate(7, "01" .. entries[2] .. "6e6577", revision, string.rep("13", 16)).state, "completed")
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.entries[2].display_text, "new")
  MiniTest.expect.equality(queue.entries[2].phone_origin.grant_id, string.rep("04", 16))
  MiniTest.expect.equality(mutate(8, "01", queue.revision, string.rep("14", 16)).state, "completed")
  local reports = table.concat(nvim.fn.readfile(directory .. "/owner-reports.jsonl"), "\n")
  MiniTest.expect.equality(reports:find("new", 1, true), nil)
end

return T
