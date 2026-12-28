---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")

---Open a private receiver connection. Release it after Session disposal and recording flush.
---@return string root
---@return string directory
---@return table registration
---@return fun() cleanup
---@return table peer
return function()
  require("needs_linux")("PID namespaces and the boot clock in /proc")
  local root = nvim.fn.getcwd()
  local namespace = assert(nvim.uv.fs_readlink("/proc/self/ns/pid"))
  local verifier = { "python3", root .. "/tests/fixtures/phone_clock_verifier.py", "healthy" }
  local process = assert(Process.new(nvim.uv.os_getpid(), namespace, verifier))
  local clock = Clock.new(verifier)
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  -- Keep the Unix socket path short even with a long TMPDIR.
  local directory = assert(nvim.uv.fs_mkdtemp("/tmp/louiselm-phone-XXXXXX"))
  local listener, pipe, peer
  local function cleanup()
    process:dispose()
    clock:dispose()
    for _, handle in ipairs({ listener, pipe, peer }) do
      if not handle:is_closing() then
        handle:close()
      end
    end
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
    assert(nvim.fn.delete(directory, "rf") == 0)
  end

  local function connect()
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
    listener = assert(nvim.uv.new_pipe(false))
    pipe = assert(nvim.uv.new_pipe(false))
    local socket = directory .. "/receiver.sock"
    assert(listener:bind(socket) == 0)
    assert(listener:listen(1, function(err)
      assert(not err)
      peer = assert(nvim.uv.new_pipe(false))
      assert(listener:accept(peer) == 0)
    end) == 0)
    pipe:connect(socket, function(err)
      assert(not err)
    end)
    assert(nvim.wait(5000, function()
      return peer ~= nil
    end))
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
  end

  local ok, err = pcall(connect)
  if not ok then
    cleanup()
    error(err)
  end
  local registration = { pipe = pipe, process = process, clock = clock, generation = string.rep("09", 16) }
  return root, directory, registration, cleanup, peer
end
