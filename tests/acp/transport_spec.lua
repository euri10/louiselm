local MiniTest = require("mini.test")
local Protocol = require("louiselm.acp.protocol")
local Transport = require("louiselm.acp.transport")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@param system function
local function set_system(system)
  rawset(nvim, "system", system)
end

T["start"] = MiniTest.new_set()

T["start"]["frames messages across stdout chunks and writes JSON lines"] = function()
  local calls = {}
  local fake_handle = {
    is_closing = function()
      return false
    end,
    write = function(_, data)
      calls.written = data
    end,
  }
  local original_system = nvim.system
  set_system(function(command, options, on_exit)
    calls.command = command
    calls.options = options
    calls.on_exit = on_exit
    return fake_handle
  end)

  local messages = {}
  local transport, err = Transport.start({ provider = "test-service", command = "agent", args = { "--acp" } }, {
    on_message = function(message)
      messages[#messages + 1] = message
    end,
  })

  set_system(original_system)

  MiniTest.expect.equality(err, nil)
  assert(transport ~= nil)
  MiniTest.expect.equality(calls.command, { "agent", "--acp" })
  MiniTest.expect.equality(calls.options.stdin, true)
  MiniTest.expect.equality(calls.options.text, true)

  calls.options.stdout(nil, '{"jsonrpc":"2.0","method":"session/update",')
  calls.options.stdout(nil, '"params":{"sessionId":"s"}}\n')
  MiniTest.expect.equality(messages, {
    { jsonrpc = "2.0", method = "session/update", params = { sessionId = "s" } },
  })

  local sent, send_error = transport:send({ jsonrpc = "2.0", method = "session/cancel", params = {} })
  MiniTest.expect.equality(sent, true)
  MiniTest.expect.equality(send_error, nil)
  MiniTest.expect.equality(assert(Protocol.decode(calls.written:sub(1, -2))), {
    jsonrpc = "2.0",
    method = "session/cancel",
    params = {},
  })
end

T["start"]["merges Session environment over Agent configuration"] = function()
  local captured
  local original_system = nvim.system
  set_system(function(_, options)
    captured = options.env
    return {
      is_closing = function()
        return false
      end,
    }
  end)
  assert(
    Transport.start(
      { provider = "test-service", command = "agent", args = {}, env = { SHARED = "agent", AGENT = "yes" } },
      {
        env = { SHARED = "run", RUN = "yes" },
      }
    )
  )
  set_system(original_system)
  MiniTest.expect.equality(captured, { SHARED = "run", AGENT = "yes", RUN = "yes" })
end

T["start"]["surfaces malformed stdout and launch errors"] = function()
  local errors = {}
  local original_system = nvim.system
  set_system(function(_, options)
    options.stdout(nil, "not json\n")
    return {
      is_closing = function()
        return false
      end,
    }
  end)

  local transport, err = Transport.start({ provider = "test-service", command = "agent", args = {} }, {
    on_error = function(message)
      errors[#errors + 1] = message
    end,
  })
  set_system(original_system)

  MiniTest.expect.equality(err, nil)
  assert(transport ~= nil)
  MiniTest.expect.equality(#errors, 1)
  MiniTest.expect.equality(errors[1], "invalid JSON")

  original_system = nvim.system
  set_system(function()
    error("cannot spawn")
  end)
  local failed, launch_error = Transport.start({ provider = "test-service", command = "agent", args = {} })
  set_system(original_system)

  MiniTest.expect.equality(failed, nil)
  assert(launch_error ~= nil)
  MiniTest.expect.equality(launch_error:find("cannot spawn", 1, true) ~= nil, true)
end

T["start"]["names a missing command and the next step, and keeps other launch errors"] = function()
  local directory = nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory) == 1)
  MiniTest.finally(function()
    nvim.fn.delete(directory, "rf")
  end)
  local function file(name, body, mode)
    local path = directory .. "/" .. name
    assert(nvim.fn.writefile({ body }, path) == 0)
    assert(nvim.uv.fs_chmod(path, mode))
    return path
  end
  local function launch_error(command, options, env)
    local definition = { provider = "test-service", command = command, args = {}, env = env }
    local transport, err = Transport.start(definition, options)
    MiniTest.expect.equality(transport, nil)
    return assert(err)
  end
  local missing = "command '%s' was not found; install it or fix PATH, then run :checkhealth louiselm"

  for _, command in ipairs({ "louiselm-missing-agent", directory .. "/missing" }) do
    MiniTest.expect.equality(launch_error(command), missing:format(command))
  end

  local only_in_env = "louiselm-agent-on-its-own-path"
  file(only_in_env, "#!/bin/sh", 493)
  local others = {
    interpreter = { "ENOENT", launch_error(file("interpreter", "#!" .. directory .. "/missing", 493)) },
    permission = { "EACCES", launch_error(file("permission", "#!/bin/sh", 420)) },
    -- The Agent's own PATH finds this command, so only the folder is missing.
    folder = { "ENOENT", launch_error(only_in_env, { cwd = directory .. "/missing" }, { PATH = directory }) },
  }
  for name, case in pairs(others) do
    MiniTest.expect.equality({ name, case[2]:find(case[1], 1, true) ~= nil }, { name, true })
    MiniTest.expect.equality({ name, case[2]:find("was not found", 1, true) }, { name, nil })
  end
end

T["start"]["records process exit after a close request"] = function()
  local on_exit
  local transport =
    assert(Transport.start({ provider = "test-service", command = "agent", args = {} }, nil, function(_, _, callback)
      on_exit = callback
      return {
        write = function() end,
        kill = function() end,
        is_closing = function()
          return false
        end,
      }
    end))
  assert(transport:close())
  MiniTest.expect.equality(transport.exited, false)
  on_exit({ code = 0, signal = 0 })
  MiniTest.expect.equality(transport.exited, true)
end

-- with-scratch reaps adopted grandchildren when the test command exits.
-- A zombie has already stopped. Never signal a PID read from this fixture.
local function running(pid)
  local file = io.open("/proc/" .. pid .. "/stat")
  if not file then
    return false
  end
  local stat = file:read("*l")
  file:close()
  return stat ~= nil and stat:match("%) (%a)") ~= "Z"
end

T["start"]["stops the waiting shell and its redirected child, leaving a replacement alive"] = function()
  if nvim.uv.os_uname().sysname ~= "Linux" then
    MiniTest.skip("checks the disposable child's state in /proc")
  end
  local child
  local wrapper = assert(Transport.start({
    provider = "test",
    command = "/bin/sh",
    args = {
      "-c",
      [[sleep 1.2 </dev/null >/dev/null 2>&1 & printf '{"jsonrpc":"2.0","method":"ready","params":{"pid":%s}}\n' "$!"; wait]],
    },
  }, {
    on_message = function(message)
      child = message.params.pid
    end,
  }))
  MiniTest.finally(function()
    wrapper:close()
  end)
  assert(nvim.wait(2000, function()
    return child ~= nil
  end, 5))
  assert(running(child))
  assert(wrapper:close())
  local next_process = assert(Transport.start({ command = "sleep", args = { "3" }, provider = "test" }))
  MiniTest.finally(function()
    assert(next_process:close())
    assert(nvim.wait(3000, function()
      return next_process.exited
    end))
  end)
  assert(
    nvim.wait(600, function()
      return wrapper.exited and not running(child)
    end, 5),
    "wrapper left a running child"
  )
  assert(wrapper:close())
  assert(next_process:is_open())
end

T["start"]["a changed PID never redirects shutdown to a different process group"] = function()
  local other = nvim.system({ "sleep", "3" }, { detach = true })
  MiniTest.finally(function()
    other:close()
    other:wait(3000)
  end)
  for _, changed in ipairs({ other.pid, false, 0, -1, 1, 1.5, 2 ^ 32 }) do
    local owned = assert(Transport.start({ command = "sleep", args = { "3" }, provider = "test" }))
    MiniTest.finally(function()
      owned:close()
    end)
    owned.handle.pid = changed or nil
    local ok, err = owned:close()
    assert(nvim.wait(1500, function()
      return owned.exited
    end))
    MiniTest.expect.equality(other:is_closing(), false)
    MiniTest.expect.equality({ ok, err }, { false, "ACP process identity changed before shutdown" })
  end
end

for _, result in ipairs({ "confirmed", "unconfirmed" }) do
  T["start"]["repeated closes share one deadline and settle once: " .. result] = function()
    local exit
    local closes, replies = 0, {}
    local transport =
      assert(Transport.start({ command = "agent", provider = "test", args = {} }, nil, function(_, _, on_exit)
        exit = on_exit
        return {
          write = function() end,
          kill = function()
            closes = closes + 1
          end,
          close = function()
            closes = closes + 1
          end,
          is_closing = function()
            return false
          end,
        }
      end))
    local function done(err)
      replies[#replies + 1] = err or "confirmed"
    end
    assert(transport:close(done))
    assert(transport:close(done))
    MiniTest.expect.equality({ closes, #replies }, { 1, 0 })
    local timer = assert(transport.close_timer)
    if result == "unconfirmed" then
      assert(nvim.wait(4500, function()
        return #replies > 0
      end))
      MiniTest.expect.equality(transport.exited, false)
    end
    exit({ code = 0, signal = 0 })
    local expected = result == "confirmed" and result or "ACP process exit was not confirmed"
    MiniTest.expect.equality({ closes, replies }, { 1, { expected, expected } })
    assert(timer:is_closing())
    MiniTest.expect.equality(transport.close_timer, nil)
  end
end

T["start"]["failed input close still stops the owned handle once"] = function()
  local killed = {}
  local transport = assert(Transport.start({ command = "agent", provider = "test", args = {} }, nil, function()
    return {
      write = function()
        error("input close failed", 0)
      end,
      kill = function(_, signal)
        killed[#killed + 1] = signal
      end,
      is_closing = function()
        return false
      end,
    }
  end))
  MiniTest.expect.equality({ transport:close() }, { false, "input close failed" })
  transport:close()
  MiniTest.expect.equality(killed, { "sigterm" })
end

return T
