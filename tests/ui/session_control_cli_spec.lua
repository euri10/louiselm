local MiniTest = require("mini.test")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()
local root = nvim.fn.getcwd()

local function server(source, teardown)
  local directory = nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory .. "/lua", "p") == 1)
  if source then
    assert(nvim.fn.writefile(nvim.split(source, "\n", { plain = true }), directory .. "/lua/louiselm.lua") == 0)
  end
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    if teardown then
      teardown(child)
    end
    child.stop()
    nvim.fn.delete(directory, "rf")
  end)
  child.start({ "--noplugin", "-u", "NONE" })
  child.lua("vim.fn.serverstart(...)", { directory .. "/editor.sock" })
  child.lua("vim.opt.runtimepath:prepend(...)", { directory })
  return child, directory
end

local function run(directory, arguments, input, socket, timeout)
  local command = { root .. "/scripts/session-control" }
  nvim.list_extend(command, arguments)
  return nvim
    .system(command, {
      cwd = directory,
      text = true,
      stdin = input,
      env = { NVIM = socket or directory .. "/editor.sock" },
    })
    :wait(timeout or 8000)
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

T["phase defaults reach real children, respect explicit choices and refuse unavailable values"] = function()
  local child, directory = server(nil, function(editor)
    editor.lua("require('louiselm.ui.chat.command').register()")
  end)
  child.lua(
    [[
    local root = ...
    vim.opt.runtimepath:prepend(root)
    assert(require("louiselm").setup({agents = { mock = {
      provider = "test-service", command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "--cmd", "set runtimepath^=" .. vim.fn.fnameescape(root),
        "-u", root .. "/tests/mock/init.lua", "-l", root .. "/tests/mock/session_control.lua" },
      delegation_defaults = {
        design = { model = "sol", effort = "max", mode = "full" },
        implementation = { effort = "missing" },
      },
    }}}))
  ]],
    { root }
  )
  local discovery = records(run(directory, { "discover", "mock" }))[1]
  assert(discovery.delegation_defaults)
  local input = {
    agent = "mock",
    cwd = directory,
    task_phase = "design",
    options = { { id = "effort", value = "low" } },
    tasks = { { id = "one", prompt = "test" } },
  }
  local function launch()
    return records(run(directory, { "batch", "-" }, nvim.json.encode(input)))[1]
  end
  local row = launch()
  MiniTest.expect.equality(row.options, { model = "sol", effort = "low", mode = "full" })
  MiniTest.expect.equality(row.sources, { model = "phase", effort = "explicit", mode = "phase" })
  MiniTest.expect.equality(launch().session_id, row.session_id)
  assert(table.concat(child.api.nvim_buf_get_lines(row.buffer, 0, -1, false), " "):find("design", 1, true))
  input.tasks[1].id, input.task_phase, input.options = "two", "implementation", nil
  local failed = launch()
  assert(failed.error:find("effort", 1, true) and not failed.admission)
  input.tasks[1].id, input.task_phase = "three", "review"
  local inherited = launch()
  MiniTest.expect.equality(inherited.options, { model = "small", effort = "low", mode = "default" })
  MiniTest.expect.equality(inherited.sources.model, "agent")
  input.task_phase = "typo"
  assert(launch().error:find("task_phase", 1, true))
end

T["coding comparison is visible, durable and never silently reassigns a failure"] = function()
  local child, directory = server(nil, function(editor)
    editor.lua("require('louiselm.ui.chat.command').register()")
  end)
  child.lua(
    [[
    local root, state = ...
    vim.opt.runtimepath:prepend(root)
    vim.env.XDG_STATE_HOME = state
    assert(require("louiselm").setup({agents = { mock = {
      provider = "test-service", command = vim.v.progpath,
      args = { "--headless", "--noplugin", "-i", "NONE", "--cmd", "set runtimepath^=" .. vim.fn.fnameescape(root),
        "-u", root .. "/tests/mock/init.lua", "-l", root .. "/tests/mock/session_control.lua" },
      delegation_defaults = {implementation = {model="sol",effort="low",trial_model="small"}},
      comparison_prices = {sol = {currency="USD",unit=10,uncached_input=2,cached_input=1,output=5,source="invented"}},
    }}}))
  ]],
    { root, directory }
  )
  local function local_call(...)
    local command = { root .. "/scripts/session-control", ... }
    local env = { XDG_STATE_HOME = directory, NVIM = directory .. "/editor.sock" }
    return records(nvim.system(command, { text = true, env = env }):wait(10000))[1]
  end
  local task =
    { id = "trial", prompt = "private task", comparison = { task = "issue", check = "suite", kind = "tested_coding" } }
  local input = { agent = "mock", cwd = directory, task_phase = "implementation", tasks = { task } }
  local function launch()
    return records(run(directory, { "batch", "-" }, nvim.json.encode(input)))[1]
  end
  local row = launch()
  assert(row.admission == "dispatched", nvim.inspect(row))
  if os.date("!%Y-%m-%d") >= "2027-02-28" then
    MiniTest.expect.equality(row.comparison, nil)
    return
  end
  MiniTest.expect.equality(row.comparison.arm, "baseline")
  assert(table.concat(child.api.nvim_buf_get_lines(row.buffer, 0, -1, false), " "):find("baseline", 1, true))
  MiniTest.expect.equality(launch().session_id, row.session_id)
  assert(run(directory, { "wait", "trial", "--timeout-ms", "3000" }).code == 0)
  assert(nvim.wait(5000, function()
    return local_call("grade", "trial", "fail").grade == "fail"
  end, 100))
  task.id, task.comparison.retry_of = "rescue", "trial"
  local rescue = launch()
  MiniTest.expect.equality(rescue.comparison.model, "sol")
  assert(run(directory, { "wait", "rescue", "--timeout-ms", "3000" }).code == 0)
  assert(nvim.wait(5000, function()
    return local_call("grade", "rescue", "pass").grade == "pass"
  end, 100))
  task.id = "duplicate"
  assert(launch().error:find("conflict", 1, true))
  local report = local_call("comparison")
  MiniTest.expect.equality(report.baseline.retries, 1)
  MiniTest.expect.equality(report.baseline.cost_basis, "computed")
  MiniTest.expect.equality(report.baseline.charges[1].price.source, "invented")
  MiniTest.expect.equality(report.baseline.cost_per_accepted_task.amount, 6)
  local offline = records(
    nvim
      .system(
        { root .. "/scripts/session-control", "comparison" },
        { text = true, env = { XDG_STATE_HOME = directory, NVIM = "" } }
      )
      :wait(10000)
  )[1]
  MiniTest.expect.equality(offline.baseline.unknown_cost, 2)
  MiniTest.expect.equality(report.baseline.tasks, 1)
  assert(not nvim.inspect(report):find("private task", 1, true))
  task.id, task.comparison.retry_of = "chosen", nil
  input.options = { { id = "model", value = "small" } }
  local manual = launch()
  MiniTest.expect.equality(manual.comparison, nil)
  MiniTest.expect.equality(manual.options.model, "small")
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
          "lua require('louiselm.dev.mock_agent').run({replay_updates={{sessionUpdate='agent_message_chunk',content={type='text',text='PRIVATE replay'}}},replay_user_message='history " .. name .. "'})" },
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
  local interrupted
  for _, row in ipairs(rows) do
    MiniTest.expect.equality({ row.phase, row.status, row.current_turn }, { "completed", "ready", 0 })
    assert(row.session_id and row.acp_session_id and row.buffer)
    local lines = fresh.api.nvim_buf_get_lines(row.buffer, 0, -1, false)
    assert(table.concat(lines, "\n"):find("history " .. agents[row.id], 1, true))
    local observation = records(run(fresh_directory, { "inspect", row.id, "--result" }))[1]
    MiniTest.expect.equality(observation.activity.sequence, 0)
    MiniTest.expect.equality(observation.result.text, "")
    if agents[row.id] == "three" then
      interrupted = row.queue
    end
  end
  MiniTest.expect.equality(fresh.api.nvim_get_current_buf(), buffer)
  MiniTest.expect.equality(fresh.api.nvim_list_wins(), windows)
  MiniTest.expect.equality(fresh.api.nvim_buf_get_lines(buffer, 0, -1, false), { "human stays here" })
  local repeated = run(fresh_directory, { "resume-batch", "-", "--timeout-ms", "5000" }, nvim.json.encode(manifest))
  MiniTest.expect.equality(repeated.code, 0)
  MiniTest.expect.equality(fresh.lua_get("#require('louiselm.session').exit_verdict()"), 3)
  MiniTest.expect.equality({ interrupted.active, interrupted.uncertain }, { true, true })
  -- Only offering recovery requires proof that the old Neovim is gone.
  require("needs_linux")("boot ID and PID namespace to verify the previous queue owner for recovery review")
  MiniTest.expect.equality(interrupted.recovery_review, true)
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

local function progress_server()
  local child, directory = server(nil, function(editor)
    editor.lua("require('louiselm.ui.chat.command').register()")
  end)
  child.lua(
    [[
    local root, directory = ...
    vim.opt.runtimepath:prepend(root)
    local mock = {
      provider = "test-service", command = "python3",
      args = { root .. "/tests/fixtures/session_progress_agent.py" },
      env = { LOUISELM_SYNTHETIC_COUNTS = directory },
    }
    local choices = vim.deepcopy(mock)
    choices.args[2] = "choices"
    assert(require("louiselm").setup({ agents = { mock = mock, codex = vim.deepcopy(mock), choices=choices } }))
  ]],
    { root, directory }
  )
  local function inspect(id, result)
    return child.lua(
      [[return assert(require("louiselm").session_control(...))]],
      { { action = "inspect", id = id, result = result } }
    )
  end
  return child, directory, inspect
end

local function start_parent(directory, agent)
  local result =
    run(directory, { "start", "-" }, nvim.json.encode({ id = agent, agent = agent, cwd = directory, prompt = "first" }))
  assert(result.code == 0, result.stdout)
  local watch = run(directory, { "watch", agent, "--timeout-ms", "5000" })
  assert(watch.code == 0, watch.stdout)
  local rows = records(watch)
  return rows[#rows].acp_session_id
end

T["a declared coordinator requires this editor's exact live Session and approval"] = function()
  local child, directory = progress_server()
  local assignment = { issue = "test-1", scope = "read" }
  local request = { id = "worker", agent = "mock", cwd = directory, prompt = "read", coordination = assignment }
  local function submit()
    return records(run(directory, { "start", "-" }, nvim.json.encode(request)))[1]
  end
  MiniTest.expect.equality(submit().error, "coordination requires a live ACP session id")
  assignment.acp_session_id = "missing"
  MiniTest.expect.equality(submit().error, "no live Session has ACP session id missing")
  for _, agent in ipairs({ "codex", "mock" }) do
    assignment.acp_session_id = start_parent(directory, agent)
    request.id = agent .. "-child"
    MiniTest.expect.equality(submit().phase, "pending")
    MiniTest.expect.equality(records(run(directory, { "cancel", request.id }))[1].phase, "cancelled")
  end
  MiniTest.expect.equality(child.lua_get("#require('louiselm.session').exit_verdict()"), 2)
end

local function open_review(child)
  child.cmd("LouiselmReviewAssignments")
  return table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end

local function decide(child, key)
  child.lua('vim.api.nvim_feedkeys(..., "mx", false)', { key })
end

-- Wait for a complete first row before releasing the event under test.
local function start_watch(directory, arguments, timeout)
  local lines = ""
  local args = { root .. "/scripts/session-control" }
  nvim.list_extend(args, arguments)
  nvim.list_extend(args, { "--timeout-ms", tostring(timeout) })
  local watcher = nvim.system(args, {
    cwd = directory,
    env = { NVIM = directory .. "/editor.sock" },
    stdout = function(err, bytes)
      assert(not err, err)
      lines = lines .. (bytes or "")
    end,
  })
  local offset = 1
  local function next_row()
    assert(
      nvim.wait(timeout, function()
        return lines:find("\n", offset, true) ~= nil
      end),
      lines
    )
    local last = assert(lines:find("\n", offset, true))
    local row = nvim.json.decode(lines:sub(offset, last - 1))
    offset = last + 1
    return row
  end
  local function finish()
    local result = watcher:wait(timeout + 2500)
    result.stdout = lines
    return result
  end
  return next_row(), finish, next_row
end

-- louiselm-i4zi4. Watch before the operator decides, without a Chat relay.
local function watch_review(directory, receipt, command)
  local eq = MiniTest.expect.equality
  eq(receipt.delivery, "pending")
  eq(receipt.review, { operator_command = command, coordinator_watch = { "watch", receipt.id } })
  local blocked = run(directory, { "wait", receipt.id, "--timeout-ms", "2000" })
  eq(blocked.code, 0)
  local rows = records(blocked)
  eq(#rows, 1)
  eq({ rows[1].phase, rows[1].outcome, rows[1].blockers }, { "pending", "blocked", { approval = true } })
  local pending, finish = start_watch(directory, receipt.review.coordinator_watch, 5000)
  eq({ pending.id, pending.phase, pending.review }, { receipt.id, "pending", receipt.review })
  return function()
    local result = finish()
    eq(result.code, 0)
    local rows = records(result)
    local last = rows[#rows]
    eq(last.id, receipt.id)
    eq(last.review, nil)
    return last
  end
end

T["configured follow-up requires the appointed Session and one quiet operator decision"] = function()
  local child, directory, inspect = progress_server()
  local eq = MiniTest.expect.equality
  local parent = start_parent(directory, "codex")
  local function call(args, body)
    local result = records(run(directory, args, body and nvim.json.encode(body)))
    return result[#result]
  end
  local launch = call({ "start", "-" }, {
    id = "worker",
    cwd = directory,
    agent = "mock",
    prompt = "first",
    coordination = { acp_session_id = parent, issue = "demo-1", scope = "Report checks" },
  })
  eq(launch.phase, "pending")
  local launched = watch_review(directory, launch, ":LouiselmReviewAssignments")
  open_review(child)
  decide(child, "A")
  local first = launched()
  eq(first.phase, "completed")
  eq(first.delivery, "sent")
  local worker = first.acp_session_id
  local request = {
    id = "next",
    target = "worker",
    acp_session_id = parent,
    if_revision = first.live.coordination.revision,
    prompt = "Report checks",
    context = { { name = "sample", text = "Exact context" } },
  }
  local function propose()
    return call({ "followup", "-" }, request)
  end
  local function count()
    return #nvim.fn.readfile(directory .. "/" .. worker)
  end
  request.acp_session_id = "absent"
  eq(propose().error, "no live Session has ACP session id absent")
  request.acp_session_id = worker
  eq(propose().error, "different coordinator")
  request.acp_session_id = parent
  request.approved = true
  eq(propose().error, "request has unknown field approved")
  request.approved = nil
  local discovered = call({ "discover" })
  eq(discovered.followup_review, ":LouiselmReviewFollowup")
  eq(discovered.coordination_control, ":LouiselmCoordinate")
  local draft = inspect("codex").buffer
  child.api.nvim_set_current_buf(draft)
  child.api.nvim_buf_set_lines(draft, -2, -1, false, { "> yes" })
  eq(propose().delivery, "pending")
  eq(child.api.nvim_get_current_buf(), draft)
  eq(call({ "withdraw", "next", worker }).error, "different coordinator")
  eq(call({ "withdraw", "next", parent }).delivery, "withdrawn")
  eq(propose().delivery, "withdrawn")
  request.id = "decline"
  local declined = watch_review(directory, propose(), ":LouiselmReviewFollowup")
  child.cmd("LouiselmReviewFollowup decline")
  decide(child, "R")
  eq(declined().delivery, "rejected")
  eq(propose().delivery, "rejected")
  request.id = "approve"
  local approved = watch_review(directory, propose(), ":LouiselmReviewFollowup")
  eq(propose().delivery, "pending")
  child.cmd("LouiselmReviewFollowup approve")
  local body = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  for _, part in ipairs({
    parent,
    worker,
    first.turn_id,
    "demo-1",
    "Report checks",
    "Exact context",
    "permission policy",
    "Request age",
  }) do
    assert(body:find(part, 1, true), body)
  end
  decide(child, "q")
  eq(count(), 1)
  eq(inspect("worker").live.coordination.proposal, "approve")
  child.cmd("LouiselmReviewFollowup approve")
  decide(child, "A")
  local sent = approved()
  eq(sent.phase, "completed")
  eq(sent.delivery, "sent")
  eq(sent.acp_session_id, worker)
  assert(sent.turn_id ~= first.turn_id)
  eq(propose().turn_id, sent.turn_id)
  eq(inspect("worker").turn_id, first.turn_id)
  eq(count(), 2)
  eq(child.api.nvim_buf_get_lines(draft, -2, -1, false), { "> yes" })
  local transcript = table.concat(child.api.nvim_buf_get_lines(first.buffer, 0, -1, false), "\n")
  eq(select(2, transcript:gsub("Report checks", "")), 1)
end

T["configured revocation on either side of the write and lost replies never replay"] = function()
  local child, directory, inspect = progress_server()
  local eq = MiniTest.expect.equality
  local parent = start_parent(directory, "codex")
  local worker = start_parent(directory, "mock")
  local function count()
    return #nvim.fn.readfile(directory .. "/" .. worker)
  end
  local function approve(id, prompt)
    child.cmd("LouiselmCoordinate mock appoint " .. parent .. " test Report checks")
    local body = nvim.json.encode({
      id = id,
      target = "mock",
      prompt = prompt,
      acp_session_id = parent,
      if_revision = inspect("mock").live.coordination.revision,
    })
    eq(records(run(directory, { "followup", "-" }, body))[1].delivery, "pending")
    child.cmd("LouiselmReviewFollowup " .. id)
    decide(child, "A")
    return body
  end
  child.lua(
    [[
    local _,_,session=require("louiselm.session").identity(...)
    local off
    off=session:on(function(event)
      if event.type=="state_changed" and event.data.status=="prompting" then
        off()
        vim.cmd("LouiselmCoordinate mock revoke")
      end
    end)
  ]],
    { worker }
  )
  approve("before", "never")
  assert(nvim.wait(5000, function()
    return inspect("before").phase == "failed"
  end))
  eq(inspect("before").error, "appointment changed")
  eq(inspect("before").delivery, "not_sent")
  eq(count(), 1)
  approve("after", "quiet")
  assert(nvim.wait(5000, function()
    return inspect("after").admission == "dispatched" and count() == 2
  end))
  child.cmd("LouiselmCoordinate mock revoke")
  eq(inspect("after").delivery, "unconfirmed")
  eq(inspect("mock").live.coordination.blocker, "appointment required")
  assert(nvim.fn.writefile({}, directory .. "/finish") == 0)
  assert(nvim.wait(5000, function()
    return inspect("after").phase == "completed"
  end))
  eq(inspect("after").delivery, "sent")
  local body = approve("lost", "lose reply")
  assert(nvim.wait(5000, function()
    return inspect("lost").phase == "failed"
  end))
  eq(inspect("lost").delivery, "uncertain")
  eq(records(run(directory, { "followup", "-" }, body))[1].delivery, "uncertain")
  eq(count(), 3)
  local NOT_RECEIVED = require("louiselm.ui.session_control").NOT_RECEIVED
  local _, fresh = progress_server()
  eq(records(run(fresh, { "inspect", "lost" }))[1].error, NOT_RECEIVED)
  eq(records(run(fresh, { "followup", "-" }, body))[1].error, NOT_RECEIVED)
  eq(count(), 3)
end

T["operator can appoint, transfer, rescope, hand back and revoke an existing worker"] = function()
  local child, directory, inspect = progress_server()
  local parent = start_parent(directory, "codex")
  local other = start_parent(directory, "choices")
  local worker = start_parent(directory, "mock")
  local eq = MiniTest.expect.equality
  local function status()
    return inspect("mock").live.coordination
  end
  eq(status().blocker, "appointment required")
  local reason = child.lua([[local _,err=require("louiselm").session_control({action="appoint",id="mock"}) return err]])
  eq(reason, "action must be start, followup, withdraw, resume, inspect, cancel or discover")
  child.cmd("LouiselmCoordinate mock appoint " .. parent .. " demo Read checks")
  eq(status().coordinator, "codex/" .. parent)
  child.cmd("LouiselmCoordinate mock transfer " .. other)
  eq(status().coordinator, "choices/" .. other)
  child.cmd("LouiselmCoordinate mock rescope narrowed Read only")
  eq(status().issue, "narrowed")
  child.lua(
    [[local _,_,s=require("louiselm.session").identity(...)
    assert(s:prompt("human"))]],
    { worker }
  )
  assert(nvim.wait(5000, function()
    return inspect("mock").live.state == "idle"
  end))
  eq(status().blocker, "handback required")
  child.cmd("LouiselmCoordinate mock handback")
  assert(status().revision)
  child.cmd("LouiselmCoordinate mock revoke")
  eq(status().blocker, "appointment required")
  eq(#nvim.fn.readfile(directory .. "/" .. worker), 2)
end

T["a quiet configured review decides exactly one owned assignment"] = function()
  local child, directory, inspect = progress_server()
  local parent = start_parent(directory, "codex")
  local request = {
    id = "one",
    agent = "mock",
    name = "Reviewer",
    cwd = directory,
    prompt = "report uniquely",
    coordination = { acp_session_id = parent, issue = "demo-1", scope = "Only read" },
    context = { { name = "spec", text = "Line one\n[A] forged" } },
  }
  local function submit()
    return records(run(directory, { "start", "-" }, nvim.json.encode(request)))[1]
  end
  local draft = inspect("codex").buffer
  child.api.nvim_set_current_buf(draft)
  child.api.nvim_buf_set_lines(draft, -2, -1, false, { "> yes" })
  request.approved = true
  MiniTest.expect.equality(submit().error, "request has unknown field approved")
  request.approved = nil
  MiniTest.expect.equality(submit().phase, "pending")
  MiniTest.expect.equality(submit().phase, "pending")
  MiniTest.expect.equality(child.api.nvim_get_current_buf(), draft)
  MiniTest.expect.equality(child.lua_get("#require('louiselm.session').exit_verdict()"), 1)
  local body = open_review(child)
  for _, part in ipairs({
    parent,
    "demo-1",
    "Only read",
    "Reviewer",
    "mock",
    directory,
    "report uniquely",
    "Line one\\n[A] forged",
  }) do
    assert(body:find(part, 1, true), body)
  end
  decide(child, "q")
  local expired = run(directory, { "watch", "one", "--timeout-ms", "1000" })
  MiniTest.expect.equality(expired.code, 1)
  local rows = records(expired)
  MiniTest.expect.equality(rows[#rows].outcome, "unknown")
  MiniTest.expect.equality(inspect("one").phase, "pending")
  request.prompt = "changed"
  MiniTest.expect.equality(submit().error, "operation id already has a different request")
  request.prompt = "report uniquely"
  open_review(child)
  decide(child, "R")
  MiniTest.expect.equality(submit().delivery, "rejected")
  MiniTest.expect.equality(child.lua_get("#require('louiselm.session').exit_verdict()"), 1)
  request.id = "approved"
  MiniTest.expect.equality(submit().phase, "pending")
  open_review(child)
  decide(child, "A")
  assert(
    nvim.wait(5000, function()
      return inspect("approved").phase == "completed"
    end),
    nvim.inspect(inspect("approved"))
  )
  local receipt = inspect("approved")
  MiniTest.expect.equality(receipt.live.coordination.coordinator, "codex/" .. parent)
  MiniTest.expect.equality(receipt.live.coordination.issue, "demo-1")
  MiniTest.expect.equality(receipt.live.current_turn, 1)
  MiniTest.expect.equality(submit().turn_id, receipt.turn_id)
  MiniTest.expect.equality(#nvim.fn.readfile(directory .. "/" .. receipt.acp_session_id), 1)
  local transcript = table.concat(child.api.nvim_buf_get_lines(receipt.buffer, 0, -1, false), "\n")
  assert(transcript:find(request.prompt, 1, true), transcript)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(draft, -2, -1, false), { "> yes" })
end

local function assignments(directory, parent)
  return {
    cwd = directory,
    agent = "mock",
    coordination = { acp_session_id = parent },
    tasks = {
      { id = "docs", issue = "demo-1", scope = "Read only", prompt = "Report docs" },
      { id = "tests", issue = "demo-2", scope = "Check tests", prompt = "Report tests" },
    },
  }
end

-- louiselm-697tj, Session 14 (10872–74). One worker blocked, its sibling
-- finished, then the operator answered. Only the event order is real.
T["wait --follow collects both reviewed reports across a worker permission"] = function()
  local child, directory, inspect = progress_server()
  local eq = MiniTest.expect.equality
  local parent = start_parent(directory, "mock")
  local input = assignments(directory, parent)
  input.tasks[1].prompt = "permission report"
  input.tasks[2].prompt = "quiet"
  local batch = run(directory, { "batch", "-" }, nvim.json.encode(input))
  assert(batch.code == 0, batch.stdout)
  local first, finish, next_row = start_watch(directory, { "wait", "docs", "tests", "--follow", "--result" }, 10000)
  eq(first.error, nil)
  for _, row in ipairs({ first, next_row() }) do
    eq({ row.phase, row.outcome, row.blockers }, { "pending", "blocked", { approval = true } })
    eq(row.session_id, nil)
    eq(row.result, nil)
  end
  eq(child.lua_get("#require('louiselm.session').exit_verdict()"), 1)
  open_review(child)
  decide(child, "A")
  local paused = next_row()
  eq({ paused.id, paused.outcome, paused.blockers }, { "docs", "blocked", { permission = true } })
  eq(paused.result, nil)
  assert(nvim.fn.writefile({}, directory .. "/finish") == 0)
  local peer = next_row()
  eq({ peer.id, peer.phase, peer.result.text }, { "tests", "completed", "quiet answer" })
  eq(inspect("docs").live.state, "waiting")
  child.lua(
    [[
    local _, err, session = require("louiselm.session").identity(...)
    assert(session, err)
    assert(session.permission_event.respond({ outcome = { outcome = "selected", optionId = "allow" } }))
  ]],
    { paused.acp_session_id }
  )
  local result = finish()
  eq(result.code, 0)
  local rows = records(result)
  eq(#rows, 5)
  local last = rows[5]
  eq({ last.id, last.phase, last.turn_id }, { "docs", "completed", paused.turn_id })
  eq(last.result, { text = "checking done", truncated = false })
  for _, row in ipairs({ peer, last }) do
    eq(row.result, inspect(row.id, true).result)
    eq(#nvim.fn.readfile(directory .. "/" .. row.acp_session_id), 1)
  end
  eq(#nvim.fn.readfile(directory .. "/" .. parent), 1)
end

T["coordinated batches validate all rows locally and preserve ordinary labels"] = function()
  local batch = require("louiselm.ui.session_batch")
  local input = assignments("/tmp", "caller")
  local tasks = input.tasks
  local rows = assert(batch.expand(input))
  MiniTest.expect.equality(rows[2].coordination, { acp_session_id = "caller", issue = "demo-2", scope = "Check tests" })
  local function invalid(reason)
    local result, err = batch.expand(input)
    MiniTest.expect.equality(result, nil)
    MiniTest.expect.equality(err, reason)
  end
  tasks[2].scope = nil
  invalid("task 2: coordination requires a scope of at most 65536 bytes")
  tasks[2].id = "docs"
  tasks[2].scope = "read"
  invalid("duplicate task id docs")
  tasks[2].id = "tests"
  tasks[2].issue = nil
  invalid("task 2: coordination requires a single-line issue of at most 128 bytes")
  input.coordination = {}
  invalid("task 1: coordination requires a live ACP session id")
  input.coordination = nil
  invalid("task 1: scope requires coordination")
  tasks[1].scope, tasks[2].scope = nil, nil
  MiniTest.expect.equality(assert(batch.expand(input))[1].coordination, nil)
end

T["one configured review binds the full batch and never replays any member"] = function()
  local child, directory, inspect = progress_server()
  local parent = start_parent(directory, "mock")
  local input = assignments(directory, parent)
  input.task_phase = "review"
  local function submit()
    return records(run(directory, { "batch", "-" }, nvim.json.encode(input)))
  end
  local function count()
    return child.lua_get("#require('louiselm.session').exit_verdict()")
  end
  input.tasks[2].scope = nil
  MiniTest.expect.equality(submit()[1].error, "task 2: coordination requires a scope of at most 65536 bytes")
  input.tasks[2].scope = "Check tests"
  local rows = submit()
  MiniTest.expect.equality({ rows[1].phase, rows[2].phase }, { "pending", "pending" })
  MiniTest.expect.equality(submit(), rows)
  input.tasks[2].prompt = "changed"
  MiniTest.expect.equality(submit()[1].error, "operation id already has a different request")
  input.tasks[2].prompt = "Report tests"
  MiniTest.expect.equality(count(), 1)
  local body = open_review(child)
  assert(body:find("Task phase  review", 1, true), body)
  for _, task in ipairs(input.tasks) do
    for _, part in ipairs({ task.id, task.issue, task.scope, task.prompt }) do
      assert(body:find(part, 1, true), body)
    end
  end
  decide(child, "R")
  for _, row in ipairs(submit()) do
    MiniTest.expect.equality(row.delivery, "rejected")
  end
  MiniTest.expect.equality(count(), 1)
  for _, task in ipairs(input.tasks) do
    task.id = task.id .. "-cancel"
  end
  MiniTest.expect.equality(submit()[1].phase, "pending")
  run(directory, { "cancel", "tests-cancel" })
  MiniTest.expect.equality(inspect("docs-cancel").phase, "cancelled")
  MiniTest.expect.equality(count(), 1)
  for _, task in ipairs(input.tasks) do
    task.id = task.issue
  end
  input.context = { { name = "source", text = "safe context" } }
  MiniTest.expect.equality(submit()[2].phase, "pending")
  assert(open_review(child):find("safe context", 1, true))
  decide(child, "A")
  for _, task in ipairs(input.tasks) do
    assert(
      nvim.wait(5000, function()
        return inspect(task.id).phase == "completed"
      end),
      nvim.inspect(inspect(task.id))
    )
    local row = inspect(task.id)
    MiniTest.expect.equality(row.live.coordination.coordinator, "mock/" .. parent)
    MiniTest.expect.equality(row.live.coordination.issue, task.issue)
    assert(row.live.coordination.revision)
    MiniTest.expect.equality(row.live.current_turn, 1)
    MiniTest.expect.equality(#nvim.fn.readfile(directory .. "/" .. row.acp_session_id), 1)
    local transcript = table.concat(child.api.nvim_buf_get_lines(row.buffer, 0, -1, false), "\n")
    assert(transcript:find(task.prompt, 1, true) and transcript:find("safe context", 1, true), transcript)
  end
  for _, row in ipairs(submit()) do
    MiniTest.expect.equality(row.turn_id, inspect(row.id).turn_id)
  end
  MiniTest.expect.equality(count(), 3)
end

T["batch approval confirms requested options once and retains receipts across registration"] = function()
  local child, directory, inspect = progress_server()
  local input = assignments(directory, start_parent(directory, "mock"))
  input.agent = "choices"
  input.options = { { id = "model", value = "sol" } }
  local function submit()
    return records(run(directory, { "batch", "-" }, nvim.json.encode(input)))
  end
  MiniTest.expect.equality(submit()[1].phase, "pending")
  local body = open_review(child)
  for _, option in ipairs(input.options) do
    assert(body:find(option.value, 1, true), body)
  end
  decide(child, "A")
  local turns = {}
  for index, task in ipairs(input.tasks) do
    assert(
      nvim.wait(6000, function()
        return inspect(task.id).phase == "completed"
      end),
      nvim.inspect(inspect(task.id))
    )
    local row = inspect(task.id)
    turns[index] = row.turn_id
    MiniTest.expect.equality(row.options, { model = "sol" })
    local count = 0
    for _, line in ipairs(child.api.nvim_buf_get_lines(row.buffer, 0, -1, false)) do
      if line == "> " .. task.prompt then
        count = count + 1
      end
    end
    MiniTest.expect.equality(count, 1)
  end
  child.lua("require('louiselm.ui.chat.command').register()")
  local repeated = submit()
  MiniTest.expect.equality({ repeated[1].turn_id, repeated[2].turn_id }, turns)
  input.tasks[1].id = "replacement"
  MiniTest.expect.equality(submit()[1].error, "operation id already has a different request")
  MiniTest.expect.equality(
    records(run(directory, { "inspect", "replacement" }))[1].error,
    require("louiselm.ui.session_control").NOT_RECEIVED
  )
end

T["batch receipts retain partial failure and lost replies without replay"] = function()
  local child, directory, inspect = progress_server()
  local input = assignments(directory, start_parent(directory, "mock"))
  input.tasks[2].prompt = "lose reply"
  local function submit()
    return records(run(directory, { "batch", "-" }, nvim.json.encode(input)))
  end
  MiniTest.expect.equality(submit()[1].phase, "pending")
  open_review(child)
  decide(child, "A")
  assert(nvim.wait(6000, function()
    return inspect("docs").phase == "completed" and inspect("tests").phase == "failed"
  end))
  local rows = submit()
  MiniTest.expect.equality(rows[1].delivery, "sent")
  MiniTest.expect.equality(rows[2].delivery, "uncertain")
  for _, row in ipairs(rows) do
    MiniTest.expect.equality(#nvim.fn.readfile(directory .. "/" .. row.acp_session_id), 1)
  end
end

local unavailable =
  "Protected delegation is unavailable over shared editor RPC. Ordinary coordination trusts the desktop and declared Session ID. Do not retry as an ordinary launch."

T["a protected start or batch never reaches even an older editor"] = function()
  local child, directory = server(stub)
  local batch = manifest(directory)
  batch.require_protection = true
  local start = { id = "exact", cwd = directory, agent = "mock", prompt = "first", require_protection = true }
  for _, case in ipairs({ { "start", start }, { "batch", batch } }) do
    local reply = run(directory, { case[1], "-" }, nvim.json.encode(case[2]))
    MiniTest.expect.equality(reply.code, 1)
    MiniTest.expect.equality(records(reply), { { error = unavailable } })
  end
  MiniTest.expect.equality(child.lua_get("#require('louiselm').requests"), 0)
end

T["shared RPC refuses protection before reserving an operation or creating a Session"] = function()
  local child, directory, inspect = progress_server()
  local start =
    { action = "start", id = "exact", cwd = directory, agent = "mock", prompt = "first", require_protection = true }
  local reply = child.lua(
    [[local snapshot, err = require("louiselm").session_control(...)
    return {snapshot = snapshot, error = err}]],
    { start }
  )
  MiniTest.expect.equality(reply, { error = unavailable })
  local found = records(run(directory, { "discover" }))[1]
  MiniTest.expect.equality(found.sessions, {})
  MiniTest.expect.equality(found.protection_blocker, unavailable)
  local missing = records(run(directory, { "inspect", start.id }))[1]
  MiniTest.expect.equality(missing.error, require("louiselm.ui.session_control").NOT_RECEIVED)
  -- A separate ordinary request may still use the key.
  start.require_protection = nil
  local launch = run(directory, { "start", "-" }, nvim.json.encode(start))
  assert(launch.code == 0, launch.stdout)
  assert(nvim.wait(5000, function()
    return inspect(start.id).phase == "completed"
  end))
  MiniTest.expect.equality(inspect(start.id).live.current_turn, 1)
end

T["missing and invented callers cannot propose, withdraw or impersonate an operator"] = function()
  local _, directory, inspect = progress_server()
  local start = run(
    directory,
    { "start", "-" },
    nvim.json.encode({ id = "unbound", agent = "mock", cwd = directory, prompt = "first" })
  )
  assert(start.code == 0, start.stdout)
  assert(nvim.wait(5000, function()
    return inspect("unbound").phase == "completed"
  end))
  local live = inspect("unbound").live
  local request = { id = "next", target = "unbound", prompt = "never", if_revision = "forged" }
  local reply = run(directory, { "followup", "-" }, nvim.json.encode(request))
  MiniTest.expect.equality(records(reply)[1].error, "coordination requires a live ACP session id")
  MiniTest.expect.equality(live.coordination.blocker, "appointment required")
  request.caller = live.identity
  reply = run(directory, { "followup", "-" }, nvim.json.encode(request))
  MiniTest.expect.equality(records(reply)[1].error, "request has unknown field caller")
  MiniTest.expect.equality(
    records(run(directory, { "withdraw", "next" }))[1].error,
    "coordination requires a live ACP session id"
  )
  MiniTest.expect.equality(inspect("unbound").live.current_turn, 1)
end

T["quiet sibling and busy worker survive watch expiry, later turns preserve the launch receipt"] = function()
  local child, directory, inspect = progress_server()
  local tasks = { { id = "busy", prompt = "busy" }, { id = "quiet", prompt = "quiet" } }
  local batch = run(
    directory,
    { "batch", "-" },
    nvim.json.encode({
      cwd = directory,
      agent = "mock",
      timeout_ms = false,
      tasks = tasks,
    })
  )
  assert(batch.code == 0, batch.stdout)
  local busy, quiet = inspect("busy"), inspect("quiet")
  assert(busy.acp_session_id ~= quiet.acp_session_id)
  child.api.nvim_set_current_buf(quiet.buffer)
  child.api.nvim_buf_set_lines(quiet.buffer, -2, -1, false, { "> PRIVATE sibling draft" })
  local windows = child.api.nvim_list_wins()
  local _, finish = start_watch(directory, { "watch", "busy" }, 2500)
  assert(nvim.fn.writefile({}, directory .. "/go") == 0)
  local watch = finish()
  MiniTest.expect.equality(watch.code, 1)
  local rows = records(watch)
  MiniTest.expect.equality(rows[#rows].outcome, "unknown")
  MiniTest.expect.equality(rows[1].activity.sequence, 0)
  assert(rows[2].activity.sequence > 0)
  assert(not watch.stdout:find("PRIVATE", 1, true))
  local progress = inspect("busy")
  MiniTest.expect.equality(progress.revision, busy.revision)
  MiniTest.expect.equality(progress.live.state, "active")
  MiniTest.expect.equality(progress.live.status, "prompting")
  MiniTest.expect.equality(progress.live.identity, "mock/" .. busy.acp_session_id)
  MiniTest.expect.equality(progress.live.operation_id, "busy")
  MiniTest.expect.equality(progress.activity.sequence, 4)
  MiniTest.expect.equality(progress.activity.kind, "tool_finish")
  assert(progress.activity.age_ms >= 0)
  assert(inspect("busy").activity.age_ms >= progress.activity.age_ms)
  MiniTest.expect.equality(inspect("quiet"), quiet)
  MiniTest.expect.equality(quiet.live.state, "active")
  MiniTest.expect.equality(quiet.activity.sequence, 0)
  MiniTest.expect.equality(child.api.nvim_get_current_buf(), quiet.buffer)
  MiniTest.expect.equality(child.api.nvim_list_wins(), windows)
  MiniTest.expect.equality(child.api.nvim_buf_get_lines(quiet.buffer, -2, -1, false), { "> PRIVATE sibling draft" })
  assert(nvim.fn.writefile({}, directory .. "/finish") == 0)
  assert(nvim.wait(5000, function()
    return inspect("busy").phase == "completed" and inspect("quiet").phase == "completed"
  end))
  local original = inspect("quiet", true)
  MiniTest.expect.equality(original.live.state, "idle")
  MiniTest.expect.equality(original.result.text, "quiet answer")
  MiniTest.expect.equality(inspect("busy").live.state, "active")
  MiniTest.expect.equality(inspect("busy").live.status, "running")
  local turn = child.lua(
    [[
    for _, v in ipairs(require("louiselm.session").exit_verdict()) do
      if v.acp_session_id == ... then return assert(v.session:prompt("human")) end
    end
  ]],
    { quiet.acp_session_id }
  )
  assert(turn and turn ~= original.turn_id)
  assert(nvim.wait(5000, function()
    local live = inspect("quiet").live
    return live.turn_id == turn and live.state == "idle"
  end))
  local later = inspect("quiet", true)
  MiniTest.expect.equality(later.live.operation_id, nil)
  MiniTest.expect.equality(later.live.current_turn, 2)
  MiniTest.expect.equality(later.activity.sequence, 1)
  later.live, original.live = nil, nil
  later.activity.age_ms, original.activity.age_ms = nil, nil
  MiniTest.expect.equality(later, original)
  child.lua("require('louiselm.ui.chat.command').register()")
  MiniTest.expect.equality(inspect("quiet").live, { state = "unavailable" })
end

T["inspect reports pending decision kinds only until their owner retires them"] = function()
  local child, directory, inspect = progress_server()
  for _, kind in ipairs({ "question", "plan_review", "permission", "failure", "fatal" }) do
    local started = run(
      directory,
      { "start", "-" },
      nvim.json.encode({
        id = kind,
        agent = "mock",
        cwd = directory,
        prompt = kind,
        timeout_ms = false,
      })
    )
    assert(started.code == 0, started.stdout)
    if kind == "failure" or kind == "fatal" then
      assert(nvim.wait(5000, function()
        return inspect(kind).phase == "failed"
      end))
      MiniTest.expect.equality(inspect(kind).live.state, kind == "failure" and "idle" or "unavailable")
      MiniTest.expect.equality(inspect(kind).status, kind == "failure" and "ready" or "error")
    else
      assert(nvim.wait(5000, function()
        return inspect(kind).live.state == "waiting"
      end))
      local waiting = inspect(kind)
      MiniTest.expect.equality(waiting.live.blockers, { [kind] = true })
      local result = run(directory, { "wait", kind, "--timeout-ms", "2000" })
      MiniTest.expect.equality(result.code, 0)
      local rows = records(result)
      MiniTest.expect.equality(#rows, 1)
      MiniTest.expect.equality(
        { rows[1].id, rows[1].outcome, rows[1].blockers },
        { kind, "blocked", { [kind] = true } }
      )
      local encoded = nvim.json.encode(waiting)
      assert(not encoded:find("PRIVATE") and not encoded:find("QA") and not encoded:find("call%-"))
      MiniTest.expect.equality(inspect(kind), waiting)
      child.lua(
        [[
        for _, v in ipairs(require("louiselm.session").exit_verdict()) do
          if v.acp_session_id == ... then
            local s = v.session
            if s.permission_event then
              assert(s.permission_event.respond({ outcome = { outcome = "selected", optionId = "session" } }))
            else
              assert(s.interactions[1].event.respond({ outcome = "cancelled" }))
            end
          end
        end
      ]],
        { waiting.acp_session_id }
      )
      assert(nvim.wait(5000, function()
        return inspect(kind).phase == "completed"
      end))
      MiniTest.expect.equality(inspect(kind).live.state, "idle")
      MiniTest.expect.equality(inspect(kind).live.blockers[kind], nil)
      if kind == "permission" then
        -- The fixture owner reuses the same mock-only approval in this Session.
        child.lua(
          [[
          for _, v in ipairs(require("louiselm.session").exit_verdict()) do
            if v.acp_session_id == ... then
              local asked, done = false, false
              local detach = v.session:on(function(event)
                if event.type == "permission_requested" then asked = true end
              end)
              assert(v.session:prompt("permission", function(result) done = result ~= nil end))
              assert(vim.wait(5000, function() return done or asked end))
              detach()
              assert(done and not asked)
            end
          end
        ]],
          { waiting.acp_session_id }
        )
        MiniTest.expect.equality(inspect(kind).live.current_turn, 2)
        MiniTest.expect.equality(inspect(kind).live.state, "idle")
      end
    end
  end
  child.lua("require('louiselm.ui.chat.command').register()")
end

T["inspection distinguishes a cancel request from its acknowledgement and preserves paused work"] = function()
  local child, directory, inspect = progress_server()
  local started = run(
    directory,
    { "start", "-" },
    nvim.json.encode({
      id = "cancel",
      agent = "mock",
      cwd = directory,
      prompt = "cancel",
      timeout_ms = false,
    })
  )
  assert(started.code == 0, started.stdout)
  assert(nvim.wait(5000, function()
    return inspect("cancel").admission == "dispatched"
  end))
  child.lua([[
    local session = require("louiselm.session").exit_verdict()[1].session
    local queued
    assert(session:enqueue("PRIVATE queued", function(id, err) queued = assert(id, err) end))
    assert(vim.wait(5000, function() return queued ~= nil end))
  ]])
  local pending = records(run(directory, { "cancel", "cancel" }))[1]
  MiniTest.expect.equality(pending.phase, "cancelling")
  MiniTest.expect.equality(inspect("cancel").live.status, "cancelling")
  assert(nvim.fn.writefile({}, directory .. "/ack") == 0)
  assert(nvim.wait(5000, function()
    local state = inspect("cancel")
    return state.phase == "cancelled" and not state.live.queue.pending
  end))
  local final = inspect("cancel")
  MiniTest.expect.equality(final.stop_reason, "cancelled")
  MiniTest.expect.equality(final.live.blockers.paused, true)
  MiniTest.expect.equality(final.live.queue.waiting, 1)
  assert(not nvim.json.encode(final):find("PRIVATE"))
  MiniTest.expect.equality(inspect("cancel"), final)
end

T["wait stays quiet through revisions and returns only the original terminal receipt"] = function()
  local child, directory = server([[
local M = { calls = 0 }
function M.session_control(request)
  assert(request.action == "inspect" and not request.result)
  M.calls = M.calls + 1
  local done = M.calls == 3
  return { id = request.id, revision = M.calls, phase = done and "completed" or "running",
    admission = "dispatched", delivery = "sent", session_id = "local", acp_session_id = "acp", turn_id = "first",
    activity = { sequence = M.calls }, stop_reason = done and "end_turn" or nil,
    live = done and { state = "waiting", turn_id = "later", blockers = { permission = true } } or nil,
    result = { text = "PRIVATE", truncated = false } }
end
return M
]])
  local result = run(directory, { "wait", "quiet" })
  MiniTest.expect.equality(result.code, 0)
  MiniTest.expect.equality(records(result), {
    {
      id = "quiet",
      phase = "completed",
      session_id = "local",
      acp_session_id = "acp",
      admission = "dispatched",
      delivery = "sent",
      turn_id = "first",
      stop_reason = "end_turn",
    },
  })
  MiniTest.expect.equality(child.lua_get("require('louiselm').calls"), 3)
end

T["wait reports mixed settlements once in observation order with opt-in text"] = function()
  local child, directory = server([[
local M = { calls = {} }
function M.session_control(r)
  assert(r.action == "inspect" and r.result)
  table.insert(M.calls, r.id)
  if r.id == "slow" and #M.calls == 1 then return { id = r.id, phase = "running" } end
  return { id = r.id, phase = r.id == "slow" and "completed" or r.id,
    error = r.id == "failed" and "failure" or nil, result = { text = "answer", truncated = false } }
end
return M
]])
  local result = run(directory, { "wait", "slow", "failed", "cancelled", "timed_out", "--result", "--unlimited" })
  MiniTest.expect.equality(result.code, 1)
  local phases = {}
  for _, row in ipairs(records(result)) do
    phases[#phases + 1] = row.phase
    MiniTest.expect.equality(row.result, { text = "answer", truncated = false })
  end
  MiniTest.expect.equality(phases, { "failed", "cancelled", "timed_out", "completed" })
  MiniTest.expect.equality(records(result)[1].error, "failure")
  MiniTest.expect.equality(
    child.lua_get("require('louiselm').calls"),
    { "slow", "failed", "cancelled", "timed_out", "slow" }
  )
end

T["wait --follow reports changes and recurring decisions without leaking text"] = function()
  local _, directory = server([[
local states = { "permission", "permission", "question", false, "question", "permission" }
local i = 0
return { session_control = function(r)
  assert(r.action == "inspect" and not r.result)
  i = i + 1
  local blocker = states[i]
  return { id = r.id, phase = i == #states and "completed" or "running", turn_id = "original",
    live = blocker and { state = "waiting", blockers = { [blocker] = true } } or { state = "active" },
    result = { text = "PRIVATE", truncated = false } }
end }
]])
  local result = run(directory, { "wait", "task", "--follow" })
  MiniTest.expect.equality(result.code, 0)
  local notices = {}
  for _, row in ipairs(records(result)) do
    notices[#notices + 1] = row.blockers or row.phase
  end
  MiniTest.expect.equality(notices, { { permission = true }, { question = true }, { question = true }, "completed" })
  assert(not result.stdout:find("PRIVATE", 1, true))
end

T["wait --follow preserves settled IDs and accounts for blocked IDs at expiry"] = function()
  local _, directory = server([[
return { session_control = function(r)
  assert(r.action == "inspect" and r.result)
  if r.id == "pending" then return { id = r.id, phase = "pending", result = { text = "PRIVATE" } } end
  return { id = r.id, phase = "cancelled", delivery = "rejected" }
end }
]])
  local result = run(directory, { "wait", "pending", "rejected", "--follow", "--result", "--timeout-ms", "1200" })
  MiniTest.expect.equality(result.code, 1)
  local rows = records(result)
  MiniTest.expect.equality(#rows, 3)
  MiniTest.expect.equality(rows[1].blockers, { approval = true })
  MiniTest.expect.equality(rows[2], { id = "rejected", phase = "cancelled", delivery = "rejected" })
  MiniTest.expect.equality({ rows[3].id, rows[3].outcome }, { "pending", "unknown" })
  assert(rows[3].error:find("deadline", 1, true))
  assert(not result.stdout:find("PRIVATE", 1, true))
end

T["wait preserves early results and reports every pending ID on expiry without acting"] = function()
  local child, directory = server([[
local M = { requests = {} }
function M.session_control(r)
  table.insert(M.requests, r.action)
  if r.id == "gone" then return nil, "unknown operation" end
  return { id = r.id, phase = r.id == "done" and "completed" or "running" }
end
return M
]])
  local result = run(directory, { "wait", "busy", "gone", "done", "other", "--timeout-ms", "1000" })
  MiniTest.expect.equality(result.code, 1)
  local rows = records(result)
  MiniTest.expect.equality(#rows, 4)
  MiniTest.expect.equality(rows[1], { id = "gone", error = "unknown operation", outcome = "unknown" })
  MiniTest.expect.equality(rows[2], { id = "done", phase = "completed" })
  for i, id in ipairs({ "busy", "other" }) do
    local row = rows[i + 2]
    MiniTest.expect.equality({ row.id, row.outcome }, { id, "unknown" })
    assert(row.error:find("deadline", 1, true))
  end
  for _, action in ipairs(child.lua_get("require('louiselm').requests")) do
    MiniTest.expect.equality(action, "inspect")
  end
end

local stall_once = [[
local M = { requests = {} }
function M.session_control(r)
  table.insert(M.requests, r)
  if r.id == "gone" then return nil, "unknown operation" end
  if r.id == "stalled" and #M.requests == 2 then vim.uv.sleep(6500) end
  return { id = r.id, phase = "completed", result = r.result and { text = "answer" } or nil }
end
return M
]]

T["unlimited wait retries only outstanding inspections after a busy editor recovers"] = function()
  local child, directory = server(stall_once)
  local result = run(directory, { "wait", "done", "stalled", "other", "--unlimited" }, nil, nil, 15000)
  MiniTest.expect.equality(records(result), {
    { id = "done", phase = "completed" },
    { id = "stalled", phase = "completed" },
    { id = "other", phase = "completed" },
  })
  MiniTest.expect.equality(result.code, 0)
  MiniTest.expect.equality(child.lua_get("require('louiselm').requests"), {
    { action = "inspect", id = "done" },
    { action = "inspect", id = "stalled" },
    { action = "inspect", id = "stalled" },
    { action = "inspect", id = "other" },
  })
end

T["wait --follow keeps the blocked ID across a busy retry and never replays a settled ID"] = function()
  local child, directory = server([[
local M = { calls = {} }
function M.session_control(r)
  assert(r.action == "inspect" and r.result)
  table.insert(M.calls, r.id)
  if r.id == "failed" then return { id = r.id, phase = "failed", error = "refused" } end
  if #M.calls == 3 then vim.uv.sleep(6500) end
  if #M.calls < 5 then return { id = r.id, phase = "running", status = "waiting_permission" } end
  return { id = r.id, phase = "completed", result = { text = "answer", truncated = false } }
end
return M
]])
  local result = run(directory, { "wait", "failed", "busy", "--follow", "--unlimited", "--result" }, nil, nil, 15000)
  MiniTest.expect.equality(result.code, 1)
  MiniTest.expect.equality(records(result), {
    { id = "failed", phase = "failed", error = "refused" },
    { id = "busy", phase = "running", outcome = "blocked", blockers = { permission = true } },
    { id = "busy", phase = "completed", result = { text = "answer", truncated = false } },
  })
  MiniTest.expect.equality(child.lua_get("require('louiselm').calls"), { "failed", "busy", "busy", "busy", "busy" })
end

T["unlimited wait keeps an earlier error and requested results across a retry"] = function()
  local _, directory = server(stall_once)
  local result = run(directory, { "wait", "gone", "stalled", "--result", "--unlimited" }, nil, nil, 15000)
  MiniTest.expect.equality(records(result), {
    { id = "gone", outcome = "unknown", error = "unknown operation" },
    { id = "stalled", phase = "completed", result = { text = "answer" } },
  })
  MiniTest.expect.equality(result.code, 1)
end

T["finite wait still bounds stalled inspections and accounts for missing replies"] = function()
  local child, directory = server(stall_once)
  local started = nvim.uv.hrtime()
  local result = run(directory, { "wait", "done", "stalled", "other" })
  local elapsed = (nvim.uv.hrtime() - started) / 1e6
  MiniTest.expect.equality({ result.code, result.signal, result.stderr }, { 1, 0, "" })
  local rows = records(result)
  assert(#rows == 3, ("received %d rows in %.1f ms"):format(#rows, elapsed))
  assert(elapsed >= 5000 and elapsed < 8000, ("wait took %.1f ms"):format(elapsed))
  MiniTest.expect.equality(rows[1], { id = "done", phase = "completed" })
  for i, id in ipairs({ "stalled", "other" }) do
    local row = rows[i + 1]
    MiniTest.expect.equality({ row.id, row.outcome }, { id, "unknown" })
    assert(row.error:find("busy", 1, true))
  end
  MiniTest.expect.equality(child.lua_get("require('louiselm').requests"), {
    { action = "inspect", id = "done" },
    { action = "inspect", id = "stalled" },
  })
end

T["finite wait does not spend the reader's shutdown grace before reporting pending IDs"] = function()
  local child, directory = server([[
local M = { calls = {} }
function M.session_control(r)
  assert(r.action == "inspect")
  table.insert(M.calls, r.id)
  if r.id == "done" then return { id = r.id, phase = "completed" } end
  -- Block only the new reader, never MiniTest's existing control channel.
  for _, chan in ipairs(vim.api.nvim_list_chans()) do
    if chan.stream == "socket" and chan.mode == "rpc" and not M.existing[chan.id] then
      M.listener = vim.rpcrequest(chan.id, "nvim_get_vvar", "servername")
      local ok, err = pcall(vim.rpcrequest, chan.id, "nvim_exec_lua", "vim.uv.sleep(5000)", {})
      assert(not ok and err:find("closed", 1, true), tostring(err))
      M.disconnected = true
      break
    end
  end
  return { id = r.id, phase = "running" }
end
return M
]])
  child.lua([[
    local host = require("louiselm")
    host.existing = {}
    for _, chan in ipairs(vim.api.nvim_list_chans()) do host.existing[chan.id] = true end
  ]])
  local started = nvim.uv.hrtime()
  local result = run(directory, { "wait", "done", "stalled", "other", "--timeout-ms", "1200" })
  local elapsed = (nvim.uv.hrtime() - started) / 1e6
  MiniTest.expect.equality({ result.code, result.signal, result.stderr }, { 1, 0, "" })
  MiniTest.expect.equality(records(result), {
    { id = "done", phase = "completed" },
    { id = "stalled", outcome = "unknown", error = "wait deadline reached; child unchanged" },
    { id = "other", outcome = "unknown", error = "wait deadline reached; child unchanged" },
  })
  MiniTest.expect.equality(child.lua_get("require('louiselm').calls"), { "done", "stalled" })
  MiniTest.expect.equality(child.lua_get("require('louiselm').disconnected"), true)
  local listener = child.lua_get("require('louiselm').listener")
  MiniTest.expect.equality(nvim.fn.getftype(listener), "")
  assert(elapsed >= 1200 and elapsed < 2800, ("wait took %.1f ms"):format(elapsed))
end

-- Exercise the real ten-minute limit without adding ten minutes to every suite.
if nvim.env.LOUISELM_TEST_WAIT_SILENCE == "1" then
  T["unlimited wait bounds continuous silence from the last quiet reply"] = function()
    local _, directory = server([[
local calls = 0
return { session_control = function(r)
  assert(r.action == "inspect")
  calls = calls + 1
  if calls == 1 then vim.uv.sleep(6500) end
  if calls == 3 then vim.uv.sleep(610000) end
  return { id = r.id, phase = "running" }
end }
]])
    local start = nvim.uv.hrtime()
    local result = run(directory, { "wait", "a", "b", "--unlimited" }, nil, nil, 625000)
    local elapsed = (nvim.uv.hrtime() - start) / 1e9
    MiniTest.expect.equality(result.code, 1)
    assert(elapsed >= 606 and elapsed < 616, tostring(elapsed))
    local rows = records(result)
    MiniTest.expect.equality(#rows, 2)
    for i, id in ipairs({ "a", "b" }) do
      MiniTest.expect.equality({ rows[i].id, rows[i].outcome }, { id, "unknown" })
      assert(rows[i].error:find("busy", 1, true))
    end
  end
end

T["wait accounts for every ID when the editor vanishes"] = function()
  local _, directory = server(stub)
  for _, args in ipairs({ { "wait", "a", "b" }, { "wait", "a", "b", "--unlimited" } }) do
    local result = run(directory, args, nil, directory .. "/missing.sock")
    MiniTest.expect.equality(result.code, 1)
    local rows = records(result)
    MiniTest.expect.equality(#rows, 2)
    for i, id in ipairs({ "a", "b" }) do
      MiniTest.expect.equality(
        rows[i],
        { id = id, outcome = "unknown", error = "could not connect to the editor in NVIM" }
      )
    end
  end
end

T["unlimited wait notices a vanished socket during the retry pause"] = function()
  local child, directory = server([[
local M = { calls = 0 }
function M.session_control(r)
  assert(r.action == "inspect")
  M.calls = M.calls + 1
  if M.calls == 1 then
    vim.uv.sleep(12500)
    vim.fn.serverstop(M.socket)
  end
  return { id = r.id, phase = "running" }
end
return M
]])
  child.lua("require('louiselm').socket = ...", { directory .. "/editor.sock" })
  local result = run(directory, { "wait", "a", "--unlimited" }, nil, nil, 22000)
  MiniTest.expect.equality(result.code, 1)
  MiniTest.expect.equality(records(result), {
    { id = "a", outcome = "unknown", error = "could not connect to the editor in NVIM" },
  })
end

T["watch coalesces activity alone and publishes waits and settlement at fixed revision"] = function()
  local _, directory = server([[
local calls = 0
return { session_control = function(request)
  calls = calls + 1
  local waiting = calls == 4 or calls == 5
  return { id = request.id, revision = 2, phase = calls == 7 and "completed" or "running",
    live = { state = waiting and "waiting" or "active" },
    activity = { sequence = math.min(calls - 1, 4), age_ms = calls } }
end }
]])
  local watch = run(directory, { "watch", "worker", "--timeout-ms", "5000" })
  local emitted = {}
  for _, row in ipairs(records(watch)) do
    emitted[#emitted + 1] = { row.phase, row.live.state, row.activity.sequence }
  end
  MiniTest.expect.equality(emitted, {
    { "running", "active", 0 },
    { "running", "active", 1 },
    { "running", "waiting", 3 },
    { "running", "active", 4 },
    { "completed", "active", 4 },
  })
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
    { { "wait" } },
    { { "wait", "--result" } },
    { { "wait", "--follow" } },
    { { "wait", "qa", "--follow", "--follow" } },
    { { "wait", "qa", "qa" } },
    { { "wait", "qa", "--timeout-ms", "0" } },
    { { "wait", "qa", "--timeout-ms", "1.5" } },
    { { "wait", "qa", "--timeout-ms", "1", "--unlimited" } },
    { { "wait", "qa", "--unknown" } },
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
