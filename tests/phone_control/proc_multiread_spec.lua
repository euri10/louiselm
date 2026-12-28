local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Process = require("louiselm.phone_control.process_identity")
local Clock = require("louiselm.phone_control.boot_clock")

local T = MiniTest.new_set()

T["process and clock open when the proc mount appears after a short read"] = function()
  require("needs_linux")("mount namespaces and /proc")
  if nvim.env.LOUISELM_TEST_PROC_MULTIREAD ~= "1" then
    MiniTest.skip("Skipped. This test needs the isolated multi-read proc mount fixture.")
  end
  local binary = assert(nvim.env.LOUISELM_TEST_CAPTURE)
  local uv = nvim.uv
  local sample = assert(uv.fs_open("/proc/uptime", "r", 0))
  local fdinfo = assert(uv.fs_open("/proc/self/fdinfo/" .. sample, "r", 0))
  local info = assert(uv.fs_read(fdinfo, 4097, 0))
  local mount_id = assert(info:match("\nmnt_id:%s*(%d+)"))
  local mounts = assert(uv.fs_open("/proc/self/mountinfo", "r", 0))
  local parts, size = {}, 0
  while true do
    local part = assert(uv.fs_read(mounts, 1048577 - size, size))
    if #part == 0 then
      break
    end
    parts[#parts + 1] = part
    size = size + #part
    assert(size <= 1048576)
  end
  assert(uv.fs_close(mounts))
  assert(uv.fs_close(fdinfo))
  assert(uv.fs_close(sample))
  local pattern = "\n" .. mount_id .. " "
  MiniTest.expect.equality(#parts > 1, true)
  MiniTest.expect.equality(("\n" .. parts[1]):find(pattern, 1, true), nil)
  MiniTest.expect.no_equality(("\n" .. table.concat(parts)):find(pattern, 1, true), nil)

  local exited = false
  local child = nvim.system({ "cat" }, { stdin = true }, function()
    exited = true
  end)
  local process = assert(Process.new(child.pid, assert(uv.fs_readlink("/proc/self/ns/pid")), { binary }))
  local clock = Clock.new({ binary })
  MiniTest.finally(function()
    process:dispose()
    clock:dispose()
    if not exited then
      child:kill(9)
    end
  end)
  local process_calls, clock_calls = 0, 0
  local process_ok, process_error, process_fast, clock_ok, clock_error, clock_fast
  process:open(function(ok, err)
    process_calls = process_calls + 1
    process_ok, process_error, process_fast = ok, err, nvim.in_fast_event()
  end)
  clock:open(function(ok, err)
    clock_calls = clock_calls + 1
    clock_ok, clock_error, clock_fast = ok, err, nvim.in_fast_event()
  end)
  assert(nvim.wait(10000, function()
    return process_calls > 0 and clock_calls > 0
  end))
  MiniTest.expect.equality({ process_ok, process_error, process_fast, process:alive() }, { true, nil, false, true })
  MiniTest.expect.equality({ clock_ok, clock_error, clock_fast }, { true, nil, false })
  MiniTest.expect.no_equality(clock:sample(), nil)
  local process_fd, clock_fd = process.fd, clock.fd
  assert(process:dispose())
  assert(clock:dispose())
  MiniTest.expect.equality(uv.fs_fstat(process_fd), nil)
  MiniTest.expect.equality(uv.fs_fstat(clock_fd), nil)
  nvim.wait(100)
  MiniTest.expect.equality({ process_calls, clock_calls }, { 1, 1 })
  child:write(nil)
  assert(nvim.wait(5000, function()
    return exited
  end))
end

return T
