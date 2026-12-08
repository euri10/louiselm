local MiniTest = require("mini.test")
local Session = require("louiselm.session")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

T["large mock replay remains live across a startup watchdog check"] = function()
  local directory = nvim.fn.tempname()
  local api = assert(Session.new(
    {
      mock = {
        provider = "test",
        command = nvim.v.progpath,
        args = {
          "--headless",
          "--noplugin",
          "-u",
          "tests/mock/init.lua",
          "-c",
          "luafile tests/fixtures/large_replay.lua",
        },
      },
    },
    nil,
    {
      usage_directory = directory,
      mcp = {
        servers = { test = { type = "stdio", command = "/fake", args = {}, env = { TOKEN = "private-token" } } },
        default_servers = { "test" },
      },
    }
  ))
  MiniTest.finally(function()
    local done, failure
    assert(api:dispose(function(ok, err)
      done, failure = ok, err
    end))
    assert(
      nvim.wait(10000, function()
        return done ~= nil
      end),
      "Session disposal did not settle"
    )
    assert(done, failure)
    nvim.fn.delete(directory, "rf")
  end)
  local timer, watchdog_checked, ready, failure
  local count = 0
  local session = assert(api:load_session("mock", "previous", {
    schedule = function(_, callback)
      timer = callback
    end,
    on_event = function(event)
      if event.type == "tool_call_started" or event.type == "tool_call_finished" then
        count = count + 1
        if count == 3000 then
          nvim.schedule(function()
            watchdog_checked = true
            timer()
          end)
        end
      end
    end,
  }, function(value, err)
    ready, failure = value, err
  end))
  assert(
    nvim.wait(30000, function()
      return ready ~= nil or failure ~= nil
    end, 10),
    "large replay did not settle"
  )
  MiniTest.expect.equality(watchdog_checked, true)
  MiniTest.expect.equality(failure, nil)
  MiniTest.expect.equality(ready, session)
  MiniTest.expect.equality(count, 11960)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().mcp.status, "sent")
end

return T
