local MiniTest = require("mini.test")
local Control = require("louiselm.ui.session_control")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function fixture()
  local api, children, attached, resumed = {}, {}, {}, {}
  function api:list_sessions()
    local ids = {}
    for _, child in ipairs(children) do
      if child.state.status ~= "disposed" then
        ids[#ids + 1] = child.state.id
      end
    end
    return ids
  end
  function api:get_session(id)
    for _, child in ipairs(children) do
      if child.state.id == id then
        return child
      end
    end
  end
  function api:load_session(agent, acp_id, options, callback)
    local child = {
      state = {
        id = "session-" .. (#children + 1),
        agent = agent,
        status = "starting",
        current_turn = 0,
        config_options = {},
      },
      load_session_id = acp_id,
      options = options,
      ready = callback,
    }
    function child:inspect()
      return nvim.deepcopy(self.state)
    end
    function child:queue_inspect()
      return self.queue or { revision = 0, entries = {}, paused = false, uncertain = false }
    end
    function child:on()
      return function() end
    end
    function child:dispose(_, done)
      self.state.status = "disposed"
      if done then
        nvim.schedule(function()
          done(true)
        end)
      end
      return true
    end
    children[#children + 1] = child
    return child
  end
  local control = Control.new(
    api,
    function(child)
      assert(not nvim.in_fast_event())
      attached[#attached + 1] = child
      return 100 + #attached
    end,
    nil,
    function(id)
      assert(not nvim.in_fast_event())
      resumed[#resumed + 1] = id
    end
  )
  MiniTest.finally(function()
    control:dispose()
  end)
  return control, children, attached, resumed
end

local function await(predicate)
  assert(nvim.wait(3000, predicate, 5), "resume did not settle")
end

T["resumes once in the background and reports blocked queue metadata"] = function()
  local control, children, attached, resumed = fixture()
  local request = { action = "resume", id = "recover-1", agent = "mock", acp_session_id = "old-1", cwd = "/tmp" }
  assert(control:request(request))
  assert(control:request(request))
  await(function()
    return #children == 1
  end)
  local child = children[1]
  child.queue = {
    revision = 8,
    entries = {},
    active = { prompt = "private" },
    active_status = "uncertain",
    paused = true,
    uncertain = true,
    recovery_review = true,
    reason = "review",
  }
  child.state.status, child.state.acp_session_id = "ready", "old-1"
  local timer = assert(nvim.uv.new_timer())
  timer:start(1, 0, function()
    timer:close()
    assert(nvim.in_fast_event())
    child.ready(child)
  end)
  await(function()
    return assert(control:request({ action = "inspect", id = request.id })).phase == "completed"
  end)
  local result = assert(control:request(request))
  MiniTest.expect.equality(
    { result.session_id, result.acp_session_id, result.status },
    { "session-1", "old-1", "ready" }
  )
  MiniTest.expect.equality(result.queue, {
    revision = 8,
    paused = true,
    uncertain = true,
    recovery_review = true,
    active_status = "uncertain",
    active = true,
    waiting = 0,
    reason = "review",
  })
  MiniTest.expect.equality({ #children, #attached, resumed }, { 1, 1, { "old-1" } })
  assert(not nvim.json.encode(result):find("private", 1, true))
end

T["late readiness after disposal never announces or revives a resume"] = function()
  local control, children, _, resumed = fixture()
  local request = { action = "resume", id = "late", agent = "mock", acp_session_id = "old", cwd = "/tmp" }
  assert(control:request(request))
  await(function()
    return #children == 1
  end)
  control:dispose()
  children[1].ready(children[1])
  nvim.wait(30)
  MiniTest.expect.equality(resumed, {})
  MiniTest.expect.equality(children[1].state.status, "disposed")
end

T["refuses duplicate live and in-flight conversations with their Session ID"] = function()
  local control, children = fixture()
  local first = { action = "resume", id = "first", agent = "mock", acp_session_id = "same", cwd = "/tmp" }
  assert(control:request(first))
  await(function()
    return #children == 1
  end)
  local second = nvim.deepcopy(first)
  second.id = "second"
  assert(control:request(second))
  await(function()
    return assert(control:request({ action = "inspect", id = second.id })).phase == "failed"
  end)
  local result = assert(control:request({ action = "inspect", id = second.id }))
  MiniTest.expect.equality({ result.code, result.session_id, #children }, { "already_live", "session-1", 1 })
end

T["refuses a live conversation owned by a different registry"] = function()
  local directory, root = nvim.fn.tempname(), nvim.fn.getcwd()
  local api = assert(require("louiselm.session").new({
    mock = {
      provider = "test",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        root .. "/tests/mock/init.lua",
        "-c",
        "lua require('louiselm.dev.mock_agent').run()",
      },
    },
  }, nil, { usage_directory = directory }))
  MiniTest.finally(function()
    local disposed
    assert(api:dispose(function(ok)
      disposed = ok
    end))
    await(function()
      return disposed ~= nil
    end)
    assert(disposed)
    local flushed
    api:flush_recording(function()
      flushed = true
    end)
    await(function()
      return flushed
    end)
    nvim.fn.delete(directory, "rf")
  end)
  local existing = assert(api:load_session("mock", "foreign", { cwd = root }))
  await(function()
    return existing:inspect().status == "ready"
  end)
  local control, children = fixture()
  local request =
    { action = "resume", id = "foreign-duplicate", agent = "mock", acp_session_id = "foreign", cwd = root }
  assert(control:request(request))
  await(function()
    return assert(control:request({ action = "inspect", id = request.id })).phase == "failed"
  end)
  local result = assert(control:request({ action = "inspect", id = request.id }))
  MiniTest.expect.equality({ result.code, result.session_id, #children }, { "already_live", existing:inspect().id, 0 })
end

T["reports saved permission refusal without inferring a replacement mode"] = function()
  local control, children = fixture()
  local request = { action = "resume", id = "permissions", agent = "mock", acp_session_id = "old", cwd = "/tmp" }
  assert(control:request(request))
  await(function()
    return #children == 1
  end)
  local child = children[1]
  MiniTest.expect.equality(child.options.resume_mode, nil)
  child.state.status = "error"
  child.state.resume_permission_modes = { { id = "ask", name = "Ask" } }
  nvim.schedule(function()
    child.ready(nil, "saved permissions unavailable")
  end)
  await(function()
    return assert(control:request({ action = "inspect", id = request.id })).phase == "failed"
  end)
  local result = assert(control:request({ action = "inspect", id = request.id }))
  MiniTest.expect.equality(result.code, "needs_resume_mode")
  MiniTest.expect.equality(result.resume_permission_modes, { { id = "ask", name = "Ask" } })
end

return T
