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

return T
