local MiniTest = require("mini.test")
local Gate = require("louiselm.phone_control.admission_gate")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function wait_for(predicate)
  assert(nvim.wait(10000, predicate, 10), "Session transition did not finish")
end

local function answer_gate(session, page, sequence, option_index)
  require("needs_linux")("PID namespaces and the boot clock in /proc")
  local directory = nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  local listener = assert(nvim.uv.new_pipe(false))
  local controller = assert(nvim.uv.new_pipe(false))
  local peer
  local process, clock
  MiniTest.finally(function()
    if process ~= nil then
      process:dispose()
    end
    if clock ~= nil then
      clock:dispose()
    end
    for _, pipe in ipairs({ listener, controller, peer }) do
      if not pipe:is_closing() then
        pipe:close()
      end
    end
    nvim.fn.delete(directory, "rf")
  end)
  assert(listener:bind(directory .. "/controller") == 0)
  assert(listener:listen(1, function(err)
    assert(not err)
    peer = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(peer) == 0)
  end) == 0)
  controller:connect(directory .. "/controller", function(err)
    assert(not err)
  end)
  wait_for(function()
    return peer ~= nil
  end)
  local service = { "python3", nvim.fn.getcwd() .. "/tests/fixtures/phone_clock_verifier.py", "healthy" }
  local namespace = assert(nvim.uv.fs_readlink("/proc/self/ns/pid"))
  process = assert(Process.new(nvim.uv.os_getpid(), namespace, service))
  clock = Clock.new(service)
  for _, resource in ipairs({ process, clock }) do
    local opened
    resource:open(function(ok)
      opened = ok
    end)
    wait_for(function()
      return opened ~= nil
    end)
    assert(opened)
  end
  local bytes, remaining = {}, sequence
  for index = 8, 1, -1 do
    bytes[index] = string.char(remaining % 256)
    remaining = math.floor(remaining / 256)
  end
  local payload = type(option_index) == "string" and option_index
    or string.char(1) .. table.concat(bytes) .. string.char(option_index)
  local gate = assert(Gate.registered({
    controller = controller,
    receiver_process = process,
    clock = clock,
    started = assert(clock:sample()),
    remaining_ms = 5000,
    session = session,
    projection = { revision = page.revision },
    expected_revision = page.revision,
    payload_hash = nvim.fn.sha256(payload),
    controller_id = string.rep("01", 16),
    operation_id = string.rep("02", 16),
    gate_id = string.rep("03", 16),
    answer = { subject = page.subject, sequence = sequence, option_index = option_index, payload = payload },
  }))
  return gate, peer
end

return answer_gate
