local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")

local function pair(path)
  local listener = assert(nvim.uv.new_pipe(false))
  local client = assert(nvim.uv.new_pipe(false))
  local peer
  assert(listener:bind(path) == 0)
  assert(listener:listen(1, function(err)
    assert(not err)
    peer = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(peer) == 0)
  end) == 0)
  client:connect(path, function(err)
    assert(not err)
  end)
  assert(nvim.wait(5000, function()
    return peer ~= nil
  end))
  return listener, client, peer
end

local function opened(object)
  local result
  object:open(function(ok)
    result = ok
  end)
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  assert(result)
end

local function fixture(receiver_pid, guard_pid)
  require("needs_linux")("PID namespaces and the boot clock in /proc")
  local directory = require("tests.fixtures.phone_socket_directory")()
  local gate_listener, gate, gate_peer = pair(directory .. "/gate")
  local controller_listener, controller, controller_peer = pair(directory .. "/controller")
  local namespace = assert(nvim.uv.fs_readlink("/proc/self/ns/pid"))
  local service = { "python3", nvim.fn.getcwd() .. "/tests/fixtures/phone_clock_verifier.py", "healthy" }
  local guard_process = assert(Process.new(guard_pid or nvim.uv.os_getpid(), namespace, service))
  local receiver_process = assert(Process.new(receiver_pid or nvim.uv.os_getpid(), namespace, service))
  local clock = Clock.new(service)
  MiniTest.finally(function()
    guard_process:dispose()
    receiver_process:dispose()
    clock:dispose()
    for _, pipe in ipairs({ gate_listener, gate, gate_peer, controller_listener, controller, controller_peer }) do
      if not pipe:is_closing() then
        pipe:close()
      end
    end
  end)
  opened(guard_process)
  opened(receiver_process)
  opened(clock)
  local start = assert(clock:sample())
  local options = {
    gate = gate,
    controller = controller,
    guard_process = guard_process,
    receiver_process = receiver_process,
    clock = clock,
    started = start,
    remaining_ms = 5000,
    session = {},
    projection = { revision = 1 },
    expected_revision = 1,
    payload_hash = nvim.fn.sha256(string.char(1) .. "phone"),
    controller_id = string.rep("01", 16),
    operation_id = string.rep("02", 16),
    gate_id = string.rep("03", 16),
  }
  return options, gate_peer, controller_peer
end

return fixture
