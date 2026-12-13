local MiniTest = require("mini.test")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()
local root = nvim.fn.getcwd()

local function server(source)
  local directory = nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory .. "/lua", "p") == 1)
  if source then
    assert(nvim.fn.writefile(nvim.split(source, "\n", { plain = true }), directory .. "/lua/louiselm.lua") == 0)
  end
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    child.stop()
    nvim.fn.delete(directory, "rf")
  end)
  child.start({ "--noplugin", "-u", "NONE" })
  child.lua("vim.fn.serverstart(...)", { directory .. "/editor.sock" })
  child.lua("vim.opt.runtimepath:prepend(...)", { directory })
  return child, directory
end

local function run(directory, arguments, input, socket)
  local command = { root .. "/scripts/session-control" }
  nvim.list_extend(command, arguments)
  return nvim
    .system(command, {
      cwd = directory,
      text = true,
      stdin = input,
      env = { NVIM = socket or directory .. "/editor.sock" },
    })
    :wait(8000)
end

local function records(result)
  local output = {}
  for line in result.stdout:gmatch("[^\n]+") do
    output[#output + 1] = nvim.json.decode(line)
  end
  return output
end

local stub = [[
local M = { requests = {} }
function M.session_control(request)
  M.requests[#M.requests + 1] = request
  return { id = request.id, revision = 1, phase = "completed", result = request.result and { text = "answer", truncated = false } or nil }
end
return M
]]

T["start forwards JSON data from a file or stdin without evaluating prompt text"] = function()
  local child, directory = server(stub)
  local request = {
    id = "qa-quoted",
    agent = "mock",
    cwd = directory,
    prompt = "quotes '\" \\ and $(touch /tmp/not-executed)\nreturn error('not code')",
    options = { { id = "mode", value = false } },
    timeout_ms = false,
  }
  local encoded = nvim.json.encode(request)
  assert(nvim.fn.writefile({ encoded }, directory .. "/request.json") == 0)
  local result = run(directory, { "start", "request.json" })
  MiniTest.expect.equality(result.code, 0)
  MiniTest.expect.equality(records(result)[1].id, request.id)
  request.action = "start"
  MiniTest.expect.equality(child.lua_get("require('louiselm').requests[1]"), request)
  local stdin_result = run(directory, { "start", "-" }, encoded)
  MiniTest.expect.equality(stdin_result.code, 0)
  MiniTest.expect.equality(child.lua_get("require('louiselm').requests[2]"), request)
end

T["inspect result and cancel send only their selected operation"] = function()
  local child, directory = server(stub)
  local inspected = run(directory, { "inspect", "qa", "--result" })
  MiniTest.expect.equality(inspected.code, 0)
  MiniTest.expect.equality(records(inspected)[1].result.text, "answer")
  local cancelled = run(directory, { "cancel", "qa" })
  MiniTest.expect.equality(cancelled.code, 0)
  MiniTest.expect.equality(child.lua_get("require('louiselm').requests"), {
    { action = "inspect", id = "qa", result = true },
    { action = "cancel", id = "qa" },
  })
end

T["resume and resume-batch forward validated recovery requests"] = function()
  local child, directory = server(stub)
  local first = { id = "recover-1", agent = "mock", acp_session_id = "old-1", cwd = directory }
  local result = run(directory, { "resume", "-" }, nvim.json.encode(first))
  MiniTest.expect.equality(result.code, 0)
  first.action = "resume"
  MiniTest.expect.equality(child.lua_get("require('louiselm').requests[1]"), first)
  local second = { id = "recover-2", agent = "mock", acp_session_id = "old-2", resume_mode = "ask" }
  local manifest = { sessions = { first, second } }
  first.action = nil
  result = run(directory, { "resume-batch", "-", "--timeout-ms", "2000" }, nvim.json.encode(manifest))
  MiniTest.expect.equality(result.code, 0)
  MiniTest.expect.equality(#records(result), 2)
  local sent = child.lua_get("require('louiselm').requests")
  MiniTest.expect.equality(
    { sent[2].action, sent[2].acp_session_id, sent[3].resume_mode },
    { "resume", "old-1", "ask" }
  )
  manifest.sessions[2].id = first.id
  result = run(directory, { "resume-batch", "-" }, nvim.json.encode(manifest))
  MiniTest.expect.equality(result.code, 1)
  MiniTest.expect.equality(child.lua_get("#require('louiselm').requests"), 3)
end

T["discover forwards only explicit selectors without starting a child"] = function()
  local child, directory = server(stub)
  local result = run(directory, { "discover", "mock", "known", "model" })
  MiniTest.expect.equality(result.code, 0)
  MiniTest.expect.equality(child.lua_get("require('louiselm').requests"), {
    { action = "discover", agent = "mock", session_id = "known", option_id = "model" },
  })
  MiniTest.expect.equality(run(directory, { "discover" }).code, 0)
end

local function manifest(directory)
  local result = {
    agent = "mock",
    cwd = directory,
    branch = "main",
    timeout_ms = false,
    options = { { id = "model", value = "sol" }, { id = "effort", value = "max" }, { id = "mode", value = "full" } },
    tasks = {},
  }
  for index = 1, 5 do
    result.tasks[index] =
      { id = "task-" .. index, issue = "issue-" .. index, name = "Task " .. index, prompt = "Do issue-" .. index }
  end
  return result
end

T["batch validates every task and checks the branch before any start"] = function()
  local child, directory = server(stub)
  assert(nvim.system({ "git", "init", "--initial-branch=other", directory }):wait().code == 0)
  local input = manifest(directory)
  local result = run(directory, { "batch", "-" }, nvim.json.encode(input))
  MiniTest.expect.equality(result.code, 1)
  assert(records(result)[1].error:find("branch", 1, true))
  input.branch, input.tasks[5].prompt = nil, ""
  result = run(directory, { "batch", "-" }, nvim.json.encode(input))
  MiniTest.expect.equality(result.code, 1)
  input.tasks[5].prompt, input.tasks[5].id = "valid", input.tasks[1].id
  result = run(directory, { "batch", "-" }, nvim.json.encode(input))
  MiniTest.expect.equality(result.code, 1)
  MiniTest.expect.equality(child.lua_get("#require('louiselm').requests"), 0)
end

T["batch returns dispatched children and preserves per-ID partial failures"] = function()
  local child, directory = server([[
local M = { starts = {}, inspections = {} }
function M.session_control(request)
  if request.action == "start" then
    M.starts[#M.starts + 1] = request
    if request.id == "task-2" then return nil, "option unavailable" end
    return { id = request.id, phase = "starting", revision = 1 }
  end
  M.inspections[request.id] = (M.inspections[request.id] or 0) + 1
  return { id = request.id, phase = "running", revision = 2,
    admission = "dispatched", status = request.id == "task-3" and "waiting_permission" or "prompting",
    session_id = request.id .. "-session", turn_id = request.id .. "-turn", options = { model = "sol", effort = "max", mode = "full" } }
end
return M
]])
  assert(nvim.system({ "git", "init", "--initial-branch=main", directory }):wait().code == 0)
  local result = run(directory, { "batch", "-", "--timeout-ms", "2000" }, nvim.json.encode(manifest(directory)))
  MiniTest.expect.equality(result.code, 1)
  local rows = records(result)
  MiniTest.expect.equality(#rows, 5)
  assert(#result.stdout < 10240)
  local by_id = {}
  for _, row in ipairs(rows) do
    by_id[row.id] = row
  end
  MiniTest.expect.equality(by_id["task-2"].error, "option unavailable")
  MiniTest.expect.equality(by_id["task-3"].status, "waiting_permission")
  MiniTest.expect.equality(by_id["task-5"].admission, "dispatched")
  MiniTest.expect.equality(by_id["task-5"].issue, "issue-5")
  local starts = child.lua_get("require('louiselm').starts")
  MiniTest.expect.equality(#starts, 5)
  for index, request in ipairs(starts) do
    MiniTest.expect.equality(request.cwd, directory)
    MiniTest.expect.equality(request.timeout_ms, false)
    MiniTest.expect.equality(request.options, manifest(directory).options)
    MiniTest.expect.equality(request.prompt, "Do issue-" .. index)
  end
end

T["batch worker failure before contacting the editor is definite, not unknown"] = function()
  local _, directory = server(stub)
  local input = manifest(directory)
  input.branch = nil
  local result = run(directory, { "batch", "-" }, nvim.json.encode(input), directory .. "/missing.sock")
  MiniTest.expect.equality(result.code, 1)
  local rows = records(result)
  MiniTest.expect.equality(#rows, 5)
  for index, row in ipairs(rows) do
    MiniTest.expect.equality(row.id, "task-" .. index)
    MiniTest.expect.equality(row.outcome, nil)
    MiniTest.expect.equality(
      row.error,
      "batch stopped before contacting the editor: could not connect to the editor in NVIM; nothing started; rerun the identical manifest after fixing the cause"
    )
  end
end

T["batch lost acknowledgments report original IDs without replay or cancellation"] = function()
  local child, directory = server([[
local M = { requests = {} }
function M.session_control(request)
  M.requests[#M.requests + 1] = request
  if #M.requests == 1 then
    return { id = request.id, phase = "completed", revision = 1 }
  end
  vim.wait(1000, function() return false end)
  return { id = request.id, phase = "starting", revision = 1 }
end

return M
]])
  local input = manifest(directory)
  input.branch = nil
  local result = run(directory, { "batch", "-", "--timeout-ms", "100" }, nvim.json.encode(input))
  MiniTest.expect.equality(result.code, 1)
  local rows = records(result)
  MiniTest.expect.equality(#rows, 5)
  local by_id = {}
  for _, row in ipairs(rows) do
    by_id[row.id] = row
  end
  MiniTest.expect.equality(by_id["task-1"].outcome, nil)
  MiniTest.expect.equality(by_id["task-1"].phase, "completed")
  -- The second start was sent and may have been admitted: unknown, never replayed.
  MiniTest.expect.equality(by_id["task-2"].outcome, "unknown")
  -- Starts after the deadline are never sent, so their outcome is definite.
  for index = 3, 5 do
    MiniTest.expect.equality(by_id["task-" .. index].outcome, nil)
    assert(by_id["task-" .. index].error:find("nothing started", 1, true))
  end
  MiniTest.expect.equality(child.lua_get("#require('louiselm').requests"), 2)
end

T["one batch starts five real configured mock Sessions exactly once in the background"] = function()
  local child, directory = server()
  child.lua("vim.opt.runtimepath:prepend(...)", { root })
  assert(nvim.system({ "git", "init", "--initial-branch=main", directory }):wait().code == 0)
  child.lua(
    [[
    local root = ...
    assert(require("louiselm").setup({ agents = { mock = {
      provider = "test-service", command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "--cmd", "set runtimepath^=" .. vim.fn.fnameescape(root),
        "-u", root .. "/tests/mock/init.lua", "-l", root .. "/tests/mock/session_control.lua" },
    } } }))
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "human draft stays here" })
  ]],
    { root }
  )
  local buffer, windows = child.api.nvim_get_current_buf(), child.api.nvim_list_wins()
  local input = manifest(directory)
  local started = nvim.uv.hrtime()
  local result = run(directory, { "batch", "-", "--timeout-ms", "5000" }, nvim.json.encode(input))
  local elapsed_ms = (nvim.uv.hrtime() - started) / 1000000
  MiniTest.expect.equality(result.code, 0)
  local rows = records(result)
  MiniTest.expect.equality(#rows, 5)
  assert(#result.stdout < 10240)
  MiniTest.add_note(
    string.format(
      "five-child batch: one helper invocation, %d output bytes, %.1f ms (offline mock)",
      #result.stdout,
      elapsed_ms
    )
  )
  local repeated = run(directory, { "batch", "-", "--timeout-ms", "5000" }, nvim.json.encode(input))
  MiniTest.expect.equality(repeated.code, 0)
  MiniTest.expect.equality(child.api.nvim_get_current_buf(), buffer)
  MiniTest.expect.equality(child.api.nvim_list_wins(), windows)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(buffer, 0, -1, false), { "human draft stays here" })
  MiniTest.expect.equality(child.lua_get("#require('louiselm.session').exit_verdict()"), 5)
  for _, row in ipairs(rows) do
    MiniTest.expect.equality(row.admission, "dispatched")
    MiniTest.expect.equality(row.options, { model = "sol", effort = "max", mode = "full" })
    assert(row.session_id and row.acp_session_id and row.turn_id)
    local actual = child.lua_get(
      [[(function(id)
      for _, verdict in ipairs(require("louiselm.session").exit_verdict()) do
        local state = verdict.session:inspect()
        if state.id == id then return { cwd = state.working_dir, turns = state.current_turn } end
      end
    end)(...)]],
      { row.session_id }
    )
    MiniTest.expect.equality(actual, { cwd = directory, turns = 1 })
    local found = run(directory, { "discover", "mock", row.session_id, "model" })
    MiniTest.expect.equality(found.code, 0)
    MiniTest.expect.equality(records(found)[1].options[1].current_value, "sol")
    local lines = child.api.nvim_buf_get_lines(row.buffer, 0, -1, false)
    local count = 0
    for _, line in ipairs(lines) do
      if line == "> Do " .. row.issue then
        count = count + 1
      end
    end
    MiniTest.expect.equality(count, 1)
  end
  child.lua("require('louiselm.ui.chat.command').register()")
end

T["batch resumes three editor-exit Sessions without replay or focus changes"] = function()
  local old, directory = server()
  old.lua(
    "local root, state = ...; vim.opt.runtimepath:prepend(root); vim.env.XDG_STATE_HOME = state",
    { root, directory .. "/state" }
  )
  local setup = [[
    local root = ...
    local definitions = {}
    for _, name in ipairs({ "one", "two", "three" }) do
      definitions[name] = {
        provider = "test-service", command = vim.v.progpath,
        env = { LOUISELM_MOCK_MODE = name == "three" and "hold" or "static" },
        args = { "--headless", "--noplugin", "-u", root .. "/tests/mock/init.lua", "-c",
          "lua require('louiselm.dev.mock_agent').run({replay_user_message='history " .. name .. "'})" },
      }
    end
    return definitions
  ]]
  old.lua("_G.recovery_definitions = (function(...) " .. setup .. " end)(...)", { root })
  old.lua("assert(require('louiselm').setup({ agents = _G.recovery_definitions }))")
  local ids = old.lua_get([[
    (function()
      local api = assert(require("louiselm.session").new(_G.recovery_definitions))
      local sessions = {}
      for _, name in ipairs({ "one", "two", "three" }) do
        local session = assert(api:create_session(name, { cwd = vim.fn.getcwd() }))
        assert(vim.wait(10000, function() return session:inspect().status == "ready" end))
        sessions[#sessions + 1] = session
      end
      for index = 1, 2 do
        assert(sessions[index]:prompt("prior " .. index))
        assert(vim.wait(10000, function() return sessions[index]:inspect().status == "ready" end))
      end
      assert(sessions[3]:enqueue("interrupted before exit", function(id, err) assert(id, err) end))
      assert(vim.wait(10000, function()
        local q = sessions[3]:queue_inspect()
        return q.active_status == "dispatched" and q.active_turn_id ~= nil and not q.pending
      end))
      local result = {}
      for _, session in ipairs(sessions) do
        local state = session:inspect()
        result[#result + 1] = { agent = state.agent, acp_session_id = state.acp_session_id, cwd = state.working_dir }
      end
      vim.api.nvim_exec_autocmds("VimLeavePre", { modeline = false })
      local flushed
      api:flush_recording(function(err) assert(err == nil); flushed = true end)
      assert(vim.wait(10000, function() return flushed end))
      return result
    end)()
  ]])
  old.stop()
  local fresh, fresh_directory = server()
  fresh.lua(
    "local root, state = ...; vim.opt.runtimepath:prepend(root); vim.env.XDG_STATE_HOME = state",
    { root, directory .. "/state" }
  )
  fresh.lua("assert(require('louiselm').setup({ agents = (function(...) " .. setup .. " end)(...) }))", { root })
  fresh.lua("vim.api.nvim_buf_set_lines(0, 0, -1, false, {'human stays here'})")
  local buffer, windows = fresh.api.nvim_get_current_buf(), fresh.api.nvim_list_wins()
  for index, value in ipairs(ids) do
    value.id = "recover-" .. index
  end
  local manifest = { sessions = ids }
  local result = run(fresh_directory, { "resume-batch", "-", "--timeout-ms", "5000" }, nvim.json.encode(manifest))
  MiniTest.expect.equality(result.code, 0)
  local rows = records(result)
  MiniTest.expect.equality(#rows, 3)
  local agents = {}
  for _, value in ipairs(ids) do
    agents[value.id] = value.agent
  end
  for _, row in ipairs(rows) do
    MiniTest.expect.equality({ row.phase, row.status, row.current_turn }, { "completed", "ready", 0 })
    assert(row.session_id and row.acp_session_id and row.buffer)
    local lines = fresh.api.nvim_buf_get_lines(row.buffer, 0, -1, false)
    assert(table.concat(lines, "\n"):find("history " .. agents[row.id], 1, true))
    if agents[row.id] == "three" then
      MiniTest.expect.equality(
        { row.queue.active, row.queue.uncertain, row.queue.recovery_review },
        { true, true, true }
      )
    end
  end
  MiniTest.expect.equality(fresh.api.nvim_get_current_buf(), buffer)
  MiniTest.expect.equality(fresh.api.nvim_list_wins(), windows)
  MiniTest.expect.equality(fresh.api.nvim_buf_get_lines(buffer, 0, -1, false), { "human stays here" })
  local repeated = run(fresh_directory, { "resume-batch", "-", "--timeout-ms", "5000" }, nvim.json.encode(manifest))
  MiniTest.expect.equality(repeated.code, 0)
  MiniTest.expect.equality(fresh.lua_get("#require('louiselm.session').exit_verdict()"), 3)
end

-- louiselm-ungwb: a batch hit its client deadline while the editor was busy,
-- the late start never arrived, and inspect then answered "unknown operation id".
T["a start delayed by a busy editor stays resolvable across re-registration"] = function()
  local child, directory = server()
  child.lua("vim.opt.runtimepath:prepend(...)", { root })
  local setup = [[
    local root = ...
    assert(require("louiselm").setup({ agents = { mock = {
      provider = "test-service", command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "--cmd", "set runtimepath^=" .. vim.fn.fnameescape(root),
        "-u", root .. "/tests/mock/init.lua", "-l", root .. "/tests/mock/session_control.lua" },
    } } }))
  ]]
  child.lua(setup, { root })
  local input = manifest(directory)
  input.branch, input.tasks = nil, { input.tasks[1] }
  -- Busy past the batch deadline plus the supervisor's 5 s reporting grace.
  child.lua_notify("vim.uv.sleep(6500)")
  local result = run(directory, { "batch", "-", "--timeout-ms", "200" }, nvim.json.encode(input))
  MiniTest.expect.equality(result.code, 1)
  local row = records(result)[1]
  MiniTest.expect.equality(row.id, "task-1")
  MiniTest.expect.equality(row.outcome, "unknown")
  assert(row.error:find("busy", 1, true), row.error)
  assert(row.error:find("never launches twice", 1, true), row.error)
  -- Neovim may run or drop a request whose client died while it was busy; it
  -- dropped this one when main-loop work was scheduled. Either answer is
  -- definite, and resending the identical manifest is safe after both.
  local NOT_RECEIVED = require("louiselm.ui.session_control").NOT_RECEIVED
  local answer
  assert(
    nvim.wait(15000, function()
      answer = records(run(directory, { "inspect", "task-1" }))[1]
      return answer.outcome == nil
    end, 100),
    nvim.inspect(answer)
  )
  if answer.error == NOT_RECEIVED then
    MiniTest.expect.equality(child.lua_get("#require('louiselm.session').exit_verdict()"), 0)
  end
  local state
  assert(
    nvim.wait(15000, function()
      state = records(run(directory, { "batch", "-", "--timeout-ms", "2000" }, nvim.json.encode(input)))[1]
      return state.admission == "dispatched"
    end, 100),
    nvim.inspect(state)
  )
  local session_id = state.session_id
  MiniTest.expect.equality(child.lua_get("#require('louiselm.session').exit_verdict()"), 1)
  child.lua("require('louiselm.ui.chat.command').register()")
  local retired = records(run(directory, { "inspect", "task-1" }))[1]
  MiniTest.expect.equality(retired.session_id, session_id)
  assert(retired.error ~= NOT_RECEIVED, retired.error)
  -- An exact retry after re-registration answers from the record; nothing relaunches.
  local live = child.lua_get("#require('louiselm.session').exit_verdict()")
  local repeated = run(directory, { "batch", "-", "--timeout-ms", "2000" }, nvim.json.encode(input))
  MiniTest.expect.equality(records(repeated)[1].session_id, session_id)
  MiniTest.expect.equality(child.lua_get("#require('louiselm.session').exit_verdict()"), live)
  local missing = records(run(directory, { "inspect", "never-sent" }))[1]
  MiniTest.expect.equality(missing.error, NOT_RECEIVED)
  child.lua("require('louiselm.ui.chat.command').register()")
end

T["watch emits changed snapshots once then stops at a terminal phase"] = function()
  local child, directory = server([[
local M = { calls = 0 }
function M.session_control(request)
  M.calls = M.calls + 1
  return { id = request.id, revision = M.calls < 3 and 1 or 2, phase = M.calls < 3 and "running" or "completed" }
end
return M
]])
  local result = run(directory, { "watch", "qa", "--timeout-ms", "2000" })
  MiniTest.expect.equality(result.code, 0)
  MiniTest.expect.equality(records(result), {
    { id = "qa", revision = 1, phase = "running" },
    { id = "qa", revision = 2, phase = "completed" },
  })
  MiniTest.expect.equality(child.lua_get("require('louiselm').calls"), 3)
end

T["watch deadline reports an error without cancelling the child"] = function()
  local child, directory = server([[
local M = { requests = {} }
function M.session_control(request)
  M.requests[#M.requests + 1] = request
  return { id = request.id, revision = 1, phase = "running" }
end
return M
]])
  -- The deadline includes worker startup and the first RPC. Allow time for
  -- the initial snapshot without assuming how many polls fit before expiry.
  local result = run(directory, { "watch", "qa", "--timeout-ms", "2000" })
  MiniTest.expect.equality(result.code, 1)
  local output = records(result)
  MiniTest.expect.equality(output[1], { id = "qa", revision = 1, phase = "running" })
  MiniTest.expect.equality(output[#output], {
    id = "qa",
    outcome = "unknown",
    error = "watch deadline reached; current state unknown; child unchanged",
  })
  local requests = child.lua_get("require('louiselm').requests")
  assert(#requests > 0)
  for _, request in ipairs(requests) do
    MiniTest.expect.equality(request, { action = "inspect", id = "qa" })
  end
end

T["watch deadline also bounds an editor that delays its RPC reply"] = function()
  local _, directory = server([[
return { session_control = function(request)
  vim.wait(1000, function() return false end)
  return { id = request.id, revision = 1, phase = "running" }
end }
]])
  local started = nvim.uv.hrtime()
  local result = run(directory, { "watch", "qa", "--timeout-ms", "20" })
  MiniTest.expect.equality(result.code, 1)
  MiniTest.expect.equality(records(result)[1].error, "watch deadline reached; current state unknown; child unchanged")
  MiniTest.expect.equality(records(result)[1].id, "qa")
  MiniTest.expect.equality(records(result)[1].outcome, "unknown")
  MiniTest.expect.equality((nvim.uv.hrtime() - started) / 1000000 < 900, true)
end

T["invalid arguments and bounded JSON fail before any RPC"] = function()
  local child, directory = server(stub)
  assert(nvim.fn.writefile({ string.rep(" ", 1024 * 1024 + 1) }, directory .. "/oversized.json") == 0)
  local cases = {
    { { "inspect", "qa", "--unknown" } },
    { { "cancel", "qa", "--result" } },
    { { "watch", "qa", "--timeout-ms", "60001" } },
    { { "watch", "qa", "--timeout-ms", "0" } },
    { { "watch", "qa", "--timeout-ms", "2.5" } },
    { { "start", "-" }, "{" },
    { { "start", "-" }, "[]" },
    { { "start", "-" }, '{"action":"cancel","id":"qa"}' },
    { { "start", "-" }, string.rep(" ", 1024 * 1024 + 1) },
    { { "start", "oversized.json" } },
  }
  for _, case in ipairs(cases) do
    local result = run(directory, case[1], case[2])
    MiniTest.expect.equality(result.code, 1)
    MiniTest.expect.equality(type(records(result)[1].error), "string")
  end
  MiniTest.expect.equality(child.lua_get("#require('louiselm').requests"), 0)
end

T["missing API and unavailable editor fail with JSON diagnostics"] = function()
  local _, directory = server("return {}")
  local missing = run(directory, { "inspect", "qa" })
  MiniTest.expect.equality(missing.code, 1)
  MiniTest.expect.equality(
    records(missing)[1].error,
    "configured Session controls are unavailable; update LouiseLM in the editor"
  )
  local disconnected = run(directory, { "inspect", "qa" }, nil, directory .. "/missing.sock")
  MiniTest.expect.equality(disconnected.code, 1)
  MiniTest.expect.equality(records(disconnected)[1].error, "could not connect to the editor in NVIM")
end

T["API failures remain explicit JSON errors"] = function()
  local _, directory = server([[return { session_control = function() return nil, "unknown operation" end }]])
  local result = run(directory, { "inspect", "unknown" })
  MiniTest.expect.equality(result.code, 1)
  MiniTest.expect.equality(records(result)[1].error, "unknown operation")
end

return T
