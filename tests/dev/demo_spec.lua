local MiniTest = require("mini.test")
local Demo = require("louiselm.dev.demo")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

-- Public excerpts approved in louiselm-bsca8.2, comment 11274.
local first = "find and fix the calculator bug"
local retry = "Try the calculator fix again."
local check =
  "Read lua/calculator.lua and tests/calculator_spec.lua. Does the saved code satisfy add(2, 3) == 5? Explain briefly. Do not edit files or run commands."

local function fixture()
  local root = nvim.fn.tempname()
  local path = root .. "/lua/calculator.lua"
  nvim.fn.mkdir(root .. "/lua", "p")
  nvim.fn.mkdir(root .. "/tests", "p")
  for _, file in ipairs({ "lua/calculator.lua", "tests/calculator_spec.lua" }) do
    nvim.fn.writefile(nvim.fn.readfile("demo/sample/" .. file, "b"), root .. "/" .. file, "b")
  end
  return root, path
end

local function scheduler()
  local queued = {}
  return queued, function(_, callback)
    queued[#queued + 1] = callback
  end
end

local function drain(queued)
  while #queued > 0 do
    table.remove(queued, 1)()
  end
end

local function wait_until(queued, predicate)
  assert(nvim.wait(1000, function()
    drain(queued)
    return predicate()
  end))
end

T["demo API"] = MiniTest.new_set()

local function start_demo(schedule, exercise)
  local root = fixture()
  local cwd = nvim.fn.getcwd()
  local commands = nvim.api.nvim_get_commands({ builtin = false })
  local runtime
  MiniTest.finally(function()
    if runtime ~= nil then
      runtime.chat:dispose()
      runtime.api:dispose()
    end
    for name in pairs(nvim.api.nvim_get_commands({ builtin = false })) do
      if commands[name] == nil then
        nvim.api.nvim_del_user_command(name)
      end
    end
    -- Demo startup replaces the production commands installed by minimal_init.
    require("louiselm.ui.chat.command").register()
    nvim.api.nvim_set_current_dir(cwd)
    for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
      if nvim.api.nvim_buf_get_name(buffer):sub(1, #root) == root then
        nvim.api.nvim_buf_delete(buffer, { force = true })
      end
    end
    nvim.fn.delete(root, "rf")
  end)
  runtime = assert(Demo.start({ project_root = root, schedule = schedule, exercise = exercise }))
  return runtime
end

-- Full prompts and shortened excerpts approved in louiselm-bsca8.3 #11280.
local coordinate =
  [[Use the louiselm-sessions skill. Coordinate two LouiseLM Sessions, Fix and Tests. Propose both assignments together for my review before starting either worker. Do not use built-in helpers.

Use OpenCode and explicitly select opencode/muse-ember-1.1-free for both workers. Verify your identity using OPENCODE_SESSION_ID and session.identity(). Use scripts/session-control.

Fix should correct the addition bug in lua/calculator.lua only. Tests should run the existing test on the saved fix using nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua without editing anything.

Give me the assignment review command. After approval, collect both reports and review the result. Start each worker only once.]]
local followup =
  "Check calc-fix and calc-tests. Read both final reports and review the result. Do not start new workers."

local function press(key)
  nvim.api.nvim_feedkeys(key, "mx!", false)
end

local function team()
  local queued, schedule = scheduler()
  local runtime = start_demo(schedule, 2)
  local coordinator = runtime.session
  local function send(text)
    assert(runtime.chat:submit(text))
    wait_until(queued, function()
      local queue = coordinator:queue_inspect()
      return coordinator:inspect().status == "ready" and not queue.active and not queue.pending
    end)
  end
  local function read(session)
    local buf = assert(runtime.chat:buffer(session:inspect().id))
    return table.concat(nvim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  return runtime, queued, send, read
end

T["demo API"]["only the full recorded request and A can start both assignments"] = function()
  local runtime, queued, send, read = team()
  local api, coordinator = runtime.api, runtime.session
  MiniTest.expect.equality(api:list_sessions(), { "demo-1" })
  MiniTest.expect.equality(Demo.sample_state(api.project_root), "broken")
  send(coordinate .. " extra")
  MiniTest.expect.equality(coordinator.notice, "mismatch")
  assert(not read(coordinator):find("Independent review", 1, true))
  for _, key in ipairs({ "q", "R", "A" }) do
    if key ~= "R" then
      send(coordinate)
    end
    nvim.cmd.LouiselmReviewAssignments()
    local review = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    for _, text in ipairs({
      "[A]",
      "[R]",
      "[q]",
      "Correct the addition bug in lua/calculator.lua only. […] Edit no other file, do not edit tests.",
      "Do not edit anything. First read lua/calculator.lua and wait/poll (bounded, up to about 2 minutes) until the saved fix is present (M.add returns left + right) […] Do not rerun, retry until passing, or change any file.",
    }) do
      assert(review:find(text, 1, true), text)
    end
    MiniTest.expect.equality(#api:list_sessions(), 1)
    press(key)
    drain(queued)
    MiniTest.expect.equality(#api:list_sessions(), key == "A" and 3 or 1)
  end
  send(coordinate)
  send(followup)
  MiniTest.expect.equality(#api:list_sessions(), 3)
  assert(not read(coordinator):find("Independent review", 1, true))
  MiniTest.expect.equality(Demo.sample_state(api.project_root), "broken")
end

T["demo API"]["a narrow review shows both assignments to the end"] = function()
  local columns, lines = nvim.o.columns, nvim.o.lines
  MiniTest.finally(function()
    nvim.o.columns, nvim.o.lines = columns, lines
  end)
  nvim.o.columns, nvim.o.lines = 78, 24
  local _, _, send = team()
  send(coordinate)
  nvim.cmd.LouiselmReviewAssignments()
  local window = nvim.api.nvim_get_current_win()
  MiniTest.expect.equality(nvim.api.nvim_win_get_height(window), nvim.api.nvim_win_text_height(window, {}).all)
end

for _, change in ipairs({ "assignment", "calculator" }) do
  T["demo API"]["A cannot start either worker after a changed " .. change] = function()
    local runtime, queued, send = team()
    send(coordinate)
    nvim.cmd.LouiselmReviewAssignments()
    if change == "assignment" then
      nvim.bo.modifiable = true
      nvim.api.nvim_buf_set_lines(0, -2, -1, false, { "different instruction" })
    else
      nvim.fn.writefile({ "-- another calculator" }, runtime.session.calculator_path)
    end
    press("A")
    drain(queued)
    MiniTest.expect.equality(runtime.api:list_sessions(), { "demo-1" })
    MiniTest.expect.equality(runtime.session.notice, "changed")
  end
end

local function approved()
  local runtime, queued, send, read = team()
  send(coordinate)
  nvim.cmd.LouiselmReviewAssignments()
  press("A")
  drain(queued)
  local api = runtime.api
  MiniTest.expect.equality(api:list_sessions(), { "demo-1", "demo-2", "demo-3" })
  local fix, tests = api:get_session("demo-2"), api:get_session("demo-3")
  MiniTest.expect.equality({ fix:inspect().status, tests:inspect().status }, { "waiting_permission", "prompting" })
  return runtime, queued, send, read, fix, tests
end

local function decide(session, option)
  local event = assert(session.permission_event)
  assert(event.respond({ outcome = { outcome = "selected", optionId = option } }))
  local ok, err = event.respond({ outcome = { outcome = "selected", optionId = option } })
  MiniTest.expect.equality({ ok, err }, { false, "permission request was already answered" })
end

T["demo API"]["two separate permissions, saved fix, both reports, then the same Chat"] = function()
  local runtime, queued, send, read, fix, tests = approved()
  local coordinator = runtime.session
  local root = runtime.api.project_root
  local spec = nvim.fn.readfile(root .. "/tests/calculator_spec.lua", "b")
  MiniTest.expect.equality(tests.permission_event, nil)
  MiniTest.expect.equality(fix.permission_event.data.operation.kind, "file_edit")
  decide(fix, "allow-once")
  MiniTest.expect.equality(Demo.sample_state(root), "broken")
  drain(queued)
  MiniTest.expect.equality(Demo.sample_state(root), "fixed")
  MiniTest.expect.equality(tests.permission_event.data.operation, {
    kind = "command",
    command = { "nvim --headless -u NONE -i NONE --cmd 'set runtimepath^=.' -l tests/calculator_spec.lua" },
  })
  send(followup)
  assert(not read(coordinator):find("Independent review", 1, true))
  assert(read(fix):find("[…] changed `return left - right` to `return left + right` in `M.add`.", 1, true))
  assert(not read(tests):find("test passed", 1, true))
  decide(tests, "allow-once")
  drain(queued)
  send(followup .. "?")
  assert(read(tests):find("**Yes, the test passed on the saved fix.**", 1, true))
  assert(not read(coordinator):find("Independent review", 1, true))
  send(followup)
  wait_until(queued, function()
    return read(coordinator):find(
      "Independent review confirms `lua/calculator.lua:4` is `return left + right` and the test assertion is unchanged.",
      1,
      true
    ) ~= nil
  end)
  send(followup)
  MiniTest.expect.equality(select(2, read(coordinator):gsub("Independent review", "")), 1)
  MiniTest.expect.equality({ fix:inspect().current_turn, tests:inspect().current_turn }, { 1, 1 })
  MiniTest.expect.equality(nvim.fn.readfile(root .. "/tests/calculator_spec.lua", "b"), spec)
end

T["demo API"]["saved files must still match when the Coordinator reviews both reports"] = function()
  local runtime, queued, _, read, fix, tests = approved()
  decide(fix, "allow-once")
  drain(queued)
  decide(tests, "allow-once")
  drain(queued)
  nvim.fn.writefile({ "-- no longer the same assertion" }, runtime.api.project_root .. "/tests/calculator_spec.lua")
  assert(runtime.chat:submit(followup))
  wait_until(queued, function()
    return runtime.session:queue_inspect().paused
  end)
  assert(read(tests):find("test passed", 1, true))
  MiniTest.expect.equality(runtime.session.notice, "changed")
  assert(not read(runtime.session):find("Independent review", 1, true))
end

for _, failure in ipairs({ "reject Fix", "reject Tests", "cancel", "missing Fix", "changed assertion", "reset" }) do
  T["demo API"]["no false test pass or review after " .. failure] = function()
    local runtime, queued, send, read, fix, tests = approved()
    local reports = 0
    tests:on(function(event)
      if event.type == "chunk" then
        reports = reports + 1
      end
    end)
    decide(fix, failure == "reject Fix" and "reject-once" or "allow-once")
    drain(queued)
    if failure == "reject Fix" then
      MiniTest.expect.equality(Demo.sample_state(runtime.api.project_root), "broken")
      MiniTest.expect.equality(tests.permission_event, nil)
    elseif failure == "cancel" then
      assert(tests:cancel())
    else
      decide(tests, failure == "reject Tests" and "reject-once" or "allow-once")
      if failure == "missing Fix" then
        fix:dispose()
      elseif failure == "changed assertion" then
        nvim.fn.writefile({ "-- stale" }, runtime.api.project_root .. "/tests/calculator_spec.lua")
      elseif failure == "reset" then
        runtime.api:dispose()
      end
    end
    drain(queued)
    if failure ~= "reset" then
      send(followup)
      assert(not read(runtime.session):find("Independent review", 1, true))
    end
    MiniTest.expect.equality(reports, 0)
  end
end

T["demo API"]["the full request starts the assignments however its lines are broken"] = function()
  for _, text in ipairs({
    (coordinate:gsub("%s+", " ")),
    (coordinate:gsub("\n\n", "\n")),
    (coordinate:gsub("%. ", ".\n")),
  }) do
    local runtime, _, send, read = team()
    send(text)
    MiniTest.expect.equality(runtime.session.stage, "pending")
    assert(not read(runtime.session):find("no recorded reply", 1, true))
    runtime.api:dispose()
  end
end

T["demo API"]["one part of the request says that Enter sends and starts nothing"] = function()
  local runtime, _, send, read = team()
  for _, part in ipairs(nvim.split(coordinate, "\n\n", { plain = true })) do
    send(part)
    MiniTest.expect.equality({ runtime.session.notice, runtime.session.stage }, { "part", "coordinate" })
  end
  assert(read(runtime.session):find("only this part arrived", 1, true))
  assert(not read(runtime.session):find("no recorded reply", 1, true))
  send("Start each worker only once.")
  MiniTest.expect.equality(runtime.session.notice, "mismatch")
  send(coordinate)
  MiniTest.expect.equality(runtime.session.stage, "pending")
end

T["demo API"]["only the exact recorded prompt can open the first review"] = function()
  local queued, schedule = scheduler()
  local runtime = start_demo(schedule)
  local replies, permissions = {}, {}
  runtime.session:on(function(event)
    if event.type == "chunk" then
      replies[#replies + 1] = event.data.content.text
    elseif event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)
  for index, text in ipairs({ first .. " please", retry, check }) do
    assert(runtime.session:prompt(text))
    drain(queued)
    MiniTest.expect.equality({ #replies, #permissions, runtime.session:inspect().status }, { index, 0, "ready" })
    assert(replies[index]:find("no recorded reply", 1, true))
    assert(replies[index]:find(first, 1, true))
    assert(not replies[index]:find("Fixing your calculator bug", 1, true))
  end
  replies = {}
  assert(runtime.chat:submit(first))
  wait_until(queued, function()
    return #permissions == 1
  end)
  MiniTest.expect.equality(#replies, 1)
  assert(replies[1]:find("Fixing your calculator bug — reading the module to locate the fault.", 1, true))
end

T["demo API"]["spaces around the recorded prompt still open the first review"] = function()
  local queued, schedule = scheduler()
  local runtime = start_demo(schedule)
  assert(runtime.chat:submit(" " .. first .. " "))
  wait_until(queued, function()
    return runtime.session:inspect().status == "waiting_permission"
  end)
  MiniTest.expect.equality(runtime.session.notice, nil)
end

T["demo API"]["startup opens an idle chat before any prompt or diff"] = function()
  local runtime = start_demo()
  MiniTest.expect.equality(runtime.session:inspect().status, "ready")
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(0):match("^louiselm://demo%-") ~= nil, true)
  local content = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  MiniTest.expect.equality(content:find("calculator.lua", 1, true) ~= nil, true)
  assert(runtime.chat:submit("fix the calculator"))
  local view = runtime.chat.views[runtime.session:inspect().id]
  assert(nvim.wait(1000, function()
    return #view.transcript:snapshot() > 0
  end))
  MiniTest.expect.equality(view.transcript:snapshot()[1], {
    kind = "user",
    text = "fix the calculator",
    markdown_text = "Current buffer: " .. runtime.session.calculator_path .. "\nfix the calculator",
  })
end

T["demo API"]["real Chat can send again after an empty cancelled turn"] = function()
  local queued, schedule = scheduler()
  local runtime = start_demo(schedule)
  local turns = 0
  runtime.session:on(function(event)
    if event.type == "permission_requested" then
      turns = turns + 1
    end
  end)
  assert(runtime.chat:submit(first))
  wait_until(queued, function()
    return turns == 1
  end)
  nvim.cmd.LouiselmCancel()
  wait_until(queued, function()
    local state = runtime.session:queue_inspect()
    return runtime.session:inspect().status == "ready" and not state.pending and not state.active
  end)
  MiniTest.expect.equality(runtime.session:queue_inspect().paused, false)
  assert(runtime.chat:submit(first))
  wait_until(queued, function()
    return turns == 2
  end)
end

T["demo API"]["real Chat keeps busy submissions and drops queued UI work after disposal"] = function()
  local queued, schedule = scheduler()
  local runtime = start_demo(schedule)
  local session, chat = runtime.session, runtime.chat
  local permissions = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)
  assert(chat:submit(first))
  assert(nvim.wait(1000, function()
    drain(queued)
    return #permissions == 1
  end))
  assert(chat:submit(retry))
  assert(nvim.wait(1000, function()
    drain(queued)
    return #session:queue_inspect().entries == 1 and not session:queue_inspect().pending
  end))
  assert(chat:submit("waiting two"))
  assert(nvim.wait(1000, function()
    drain(queued)
    return #session:queue_inspect().entries == 2 and not session:queue_inspect().pending
  end))
  local entries = session:queue_inspect().entries
  MiniTest.expect.equality({ entries[1].display_text, entries[2].display_text }, { retry, "waiting two" })
  assert(permissions[1].respond({ outcome = { outcome = "selected", optionId = "reject-once" } }))
  wait_until(queued, function()
    local state = session:queue_inspect()
    return state.paused and not state.pending and state.active == nil
  end)
  MiniTest.expect.equality(#permissions, 1)
  assert(session:queue_continue(session:queue_inspect().revision, function(ok, err)
    assert(ok, err)
  end))
  assert(nvim.wait(1000, function()
    drain(queued)
    return #permissions == 2
  end))
  local view = chat.views[session:inspect().id]
  assert(nvim.wait(1000, function()
    local content = table.concat(nvim.api.nvim_buf_get_lines(view.renderer.buffer, 0, -1, false), "\n")
    return content:find(retry, 1, true) ~= nil
  end))
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "waiting two")
  assert(permissions[2].respond({ outcome = { outcome = "selected", optionId = "reject-once" } }))
  chat:dispose()
  runtime.api:dispose()
  drain(queued)
  nvim.wait(20)
  MiniTest.expect.equality(session:inspect().status, "disposed")
end

T["demo API"]["real Chat can stop and send its visible replacement"] = function()
  local queued, schedule = scheduler()
  local runtime = start_demo(schedule)
  local session, chat = runtime.session, runtime.chat
  local dispatched = {}
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    end
  end)
  assert(chat:submit(first))
  wait_until(queued, function()
    return #dispatched == 1 and session:inspect().status == "waiting_permission"
  end)
  local view = chat.views[session:inspect().id]
  view.renderer:replace_prompt(first)
  nvim.cmd.LouiselmStopAndSend()
  wait_until(queued, function()
    return #dispatched == 2
  end)
  MiniTest.expect.equality(dispatched[2].display_text, first)
  MiniTest.expect.equality(session:queue_inspect().paused, true)
end

T["demo API"]["full queue rejection completes asynchronously"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  assert(session:prompt(first))
  drain(queued)
  for index = 1, 20 do
    local accepted
    assert(session:enqueue("waiting " .. index, function(id, err)
      accepted = { id = id, error = err }
    end))
    wait_until(queued, function()
      return accepted ~= nil
    end)
    assert(accepted.id, accepted.error)
  end
  local result
  assert(session:enqueue("overflow", function(id, err)
    result = { id = id, error = err }
  end))
  MiniTest.expect.equality(result, nil)
  wait_until(queued, function()
    return result ~= nil
  end)
  MiniTest.expect.equality(result, { error = "Session queue is full (20 waiting instructions)" })
end

T["demo API"]["does not dispatch after an admission listener disposes the Session"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local events, completed = {}, false
  session:on(function(event)
    events[#events + 1] = event.type
    if event.type == "admission_settled" then
      session:dispose()
    end
  end)
  assert(session:prompt(first, function()
    completed = true
  end))
  drain(queued)
  MiniTest.expect.equality(events, { "state_changed", "admission_settled", "state_changed" })
  MiniTest.expect.equality(completed, false)
end

T["demo API"]["disposal during a recorded reply does not revive the Session"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local events = {}
  session:on(function(event)
    events[#events + 1] = event.type
    if event.type == "chunk" then
      session:dispose()
    end
  end)
  assert(session:prompt(first))
  drain(queued)
  MiniTest.expect.equality(
    events,
    { "state_changed", "admission_settled", "prompt_dispatched", "chunk", "state_changed" }
  )
  MiniTest.expect.equality(session:inspect().status, "disposed")
end

T["demo API"]["disposal before the ready callback does not revive the Session"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local ready = false
  local session = assert(api:create_session("OpenCode", nil, function()
    ready = true
  end))
  assert(session:dispose())
  drain(queued)
  MiniTest.expect.equality(session:inspect().status, "disposed")
  MiniTest.expect.equality(ready, false)
end

T["demo API"]["cancellation during a recorded reply completes the turn once"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local outcomes, completions, requested, tools = {}, {}, false, 0
  session:on(function(event)
    if event.type == "chunk" and not requested then
      requested = true
      assert(session:cancel())
    elseif event.type == "turn_done" then
      outcomes[#outcomes + 1] = event.data.stopReason
    elseif event.type == "tool_call_finished" then
      tools = tools + 1
    end
  end)
  assert(session:prompt(first, function(result)
    completions[#completions + 1] = result.stopReason
  end))
  drain(queued)
  MiniTest.expect.equality(outcomes, { "cancelled" })
  MiniTest.expect.equality(completions, { "cancelled" })
  MiniTest.expect.equality(tools, 0)
end

T["demo API"]["cancellation pauses waiting work until reviewed and continued"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local permissions, result = {}, nil
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)
  assert(session:prompt(first, function(value, err)
    result = { value, err }
  end))
  drain(queued)
  local accepted
  assert(session:enqueue(first, function(id, err)
    accepted = { id = id, error = err }
  end))
  wait_until(queued, function()
    return accepted ~= nil
  end)
  assert(accepted.id, accepted.error)
  assert(session:cancel())
  wait_until(queued, function()
    return result ~= nil and session:queue_inspect().paused and not session:queue_inspect().pending
  end)
  local state = session:queue_inspect()
  MiniTest.expect.equality({ state.paused, #state.entries, #permissions }, { true, 1, 1 })
  MiniTest.expect.equality(result, { { stopReason = "cancelled" } })
  local continued
  assert(session:queue_continue(state.revision, function(ok, err)
    continued = { ok, err }
  end))
  MiniTest.expect.equality(continued, nil)
  assert(nvim.wait(1000, function()
    drain(queued)
    return #permissions == 2
  end))
  MiniTest.expect.equality(continued, { true })
  MiniTest.expect.equality(session:queue_inspect().paused, false)
end

T["demo API"]["Stop fences an admission while the Session is still ready"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local admitted
  assert(session:enqueue("waiting", function(id, err)
    admitted = { id = id, error = err }
  end))
  MiniTest.expect.equality(session:inspect().status, "ready")
  assert(session:cancel())
  wait_until(queued, function()
    local state = session:queue_inspect()
    return admitted ~= nil and state.paused and not state.pending
  end)
  assert(admitted.id, admitted.error)
  MiniTest.expect.equality(#session:queue_inspect().entries, 1)
  MiniTest.expect.equality(session:inspect().current_turn, 0)
end

T["demo API"]["cancelling before dispatch settles admission without a tool event"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local events, result = {}, nil
  session:on(function(event)
    events[#events + 1] = event
  end)
  local id = assert(session:prompt("cancel before dispatch", function(value, err)
    result = { value, err }
  end))
  assert(session:cancel())
  drain(queued)
  local types = {}
  for _, event in ipairs(events) do
    types[#types + 1] = event.type
  end
  MiniTest.expect.equality(types, { "state_changed", "admission_settled", "state_changed", "turn_done" })
  MiniTest.expect.equality({ events[2].data.turn_id, events[2].data.result }, { id, "cancelled" })
  MiniTest.expect.equality(result, { { stopReason = "cancelled" } })
end

T["demo API"]["retains, edits, and dispatches independent busy submissions"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local permissions, dispatched, changes = {}, {}, {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event.data
    elseif event.type == "queue_changed" then
      changes[#changes + 1] = event.data
    end
  end)
  assert(session:prompt(first))
  drain(queued)
  MiniTest.expect.equality(#permissions, 1)

  local contexts = { { label = "file", text = "original" } }
  local admissions = {}
  assert(session:enqueue("first", function(id, err)
    admissions[#admissions + 1] = { id = id, error = err }
  end, nil, "first visible", contexts))
  assert(session:enqueue("second", function(id, err)
    admissions[#admissions + 1] = { id = id, error = err }
  end))
  contexts[1].text = "changed later"
  MiniTest.expect.equality(admissions, {})
  wait_until(queued, function()
    return #admissions == 2
  end)
  local state = session:queue_inspect()
  MiniTest.expect.equality(#state.entries, 2)
  MiniTest.expect.equality(state.entries[1].contexts[1].text, "original")
  MiniTest.expect.equality({ admissions[1].id, admissions[2].id }, { state.entries[1].id, state.entries[2].id })
  MiniTest.expect.equality(#changes > 0, true)

  local moved
  assert(session:queue_move(state.entries[2].id, 1, state.revision, function(ok, err)
    moved = { ok, err }
  end))
  MiniTest.expect.equality(moved, nil)
  wait_until(queued, function()
    return moved ~= nil
  end)
  MiniTest.expect.equality(moved, { true })
  state = session:queue_inspect()
  MiniTest.expect.equality(state.entries[1].display_text, "second")

  local replaced
  assert(session:queue_replace(state.entries[1].id, state.revision, retry, function(ok, err)
    replaced = { ok, err }
  end))
  wait_until(queued, function()
    return replaced ~= nil
  end)
  MiniTest.expect.equality(replaced, { true })
  state = session:queue_inspect()
  local replacement_id = state.entries[1].id
  MiniTest.expect.equality(state.entries[1].display_text, retry)
  MiniTest.expect.equality(replacement_id ~= admissions[2].id, true)

  local cancelled
  assert(session:queue_cancel(state.entries[2].id, state.revision, function(ok, err)
    cancelled = { ok, err }
  end))
  wait_until(queued, function()
    return cancelled ~= nil
  end)
  MiniTest.expect.equality(cancelled, { true })
  assert(permissions[1].respond({ outcome = { outcome = "selected", optionId = "reject-once" } }))
  wait_until(queued, function()
    local state = session:queue_inspect()
    return state.paused and not state.pending and state.active == nil
  end)
  MiniTest.expect.equality(#permissions, 1)
  assert(session:queue_continue(session:queue_inspect().revision, function(ok, err)
    assert(ok, err)
  end))
  assert(nvim.wait(1000, function()
    drain(queued)
    return #permissions == 2
  end))
  MiniTest.expect.equality(dispatched[2].queue_entry.id, replacement_id)
  MiniTest.expect.equality(dispatched[2].queue_entry.display_text, retry)
  MiniTest.expect.equality(session:queue_inspect().active_status, "dispatched")
end

T["demo API"]["drops unacknowledged queue work and late callbacks on disposal"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local events, result = {}, nil
  session:on(function(event)
    events[#events + 1] = event.type
  end)
  assert(session:enqueue("queued", function(id, err)
    result = { id = id, error = err }
  end))
  assert(session:dispose())
  local count = #events
  local disposal_result = nvim.deepcopy(result)
  drain(queued)
  nvim.wait(20)
  MiniTest.expect.equality(#events, count)
  MiniTest.expect.equality(result, disposal_result)
  if result ~= nil then
    MiniTest.expect.equality(result, { error = "Session Disposal stopped queue admission" })
  end
  MiniTest.expect.equality(session:inspect().status, "disposed")
  MiniTest.expect.equality(session:inspect().current_turn, 0)
end

T["demo API"]["a failed replay reports its error and pauses waiting work"] = function()
  local root, path = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  local completion, admission
  assert(session:prompt(first, function(result, err)
    completion = { result = result, error = err }
  end))
  assert(session:enqueue("waiting", function(id, err)
    admission = { id = id, error = err }
  end))
  assert(nvim.fn.delete(path) == 0)
  wait_until(queued, function()
    return completion ~= nil and admission ~= nil and not session:queue_inspect().pending
  end)
  MiniTest.expect.equality(completion, { error = "demo project is missing " .. path })
  assert(admission.id, admission.error)
  local state = session:queue_inspect()
  MiniTest.expect.equality({ state.paused, #state.entries, session:inspect().current_turn }, { true, 1, 1 })
end

T["demo API"]["a new Session does not inherit disposed queue entries"] = function()
  local root = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("OpenCode"))
  drain(queued)
  assert(session:prompt(first))
  drain(queued)
  local admitted
  assert(session:enqueue("waiting", function(id, err)
    admitted = { id = id, error = err }
  end))
  wait_until(queued, function()
    return admitted ~= nil
  end)
  assert(admitted.id, admitted.error)
  MiniTest.expect.equality(#session:queue_inspect().entries, 1)
  assert(session:dispose())
  drain(queued)
  local restored = assert(api:create_session("OpenCode"))
  drain(queued)
  MiniTest.expect.equality({ restored:inspect().status, #restored:queue_inspect().entries }, { "ready", 0 })
end

local function replay()
  local root, path = fixture()
  local queued, schedule = scheduler()
  local api = assert(Demo.new({ project_root = root, schedule = schedule }))
  MiniTest.finally(function()
    api:dispose()
    local buffer = nvim.fn.bufnr(path)
    if buffer ~= -1 then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
    nvim.fn.delete(root, "rf")
  end)
  local events, messages, hints, permissions = {}, {}, {}, {}
  local function listen(event)
    events[#events + 1] = event.type
    if event.type == "chunk" then
      local text = event.data.content.text
      if text:find("no recorded reply", 1, true) then
        hints[#hints + 1] = text
      else
        messages[#messages + 1] = text
      end
    elseif event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end
  local session = assert(api:create_session("OpenCode", { on_event = listen }))
  local function send(prompt, target)
    assert((target or session):prompt(prompt))
    drain(queued)
  end
  local function answer(option)
    local outcome = option and { outcome = "selected", optionId = option } or { outcome = "cancelled" }
    assert(permissions[#permissions].respond({ outcome = outcome }))
    drain(queued)
  end
  return {
    api = api,
    session = session,
    send = send,
    answer = answer,
    path = path,
    spec = root .. "/tests/calculator_spec.lua",
    queued = queued,
    messages = messages,
    hints = hints,
    permissions = permissions,
    events = events,
    listen = listen,
  }
end

T["demo API"]["early acceptance applies only the reviewed line without a follow-up reply"] = function()
  local r = replay()
  nvim.cmd.edit(nvim.fn.fnameescape(r.path))
  local buffer = nvim.api.nvim_get_current_buf()
  assert(r.session:prompt(first))
  MiniTest.expect.equality(r.session:inspect().status, "prompting")
  MiniTest.expect.equality(r.events, { "state_changed" })
  drain(r.queued)
  MiniTest.expect.equality(r.session:inspect().status, "waiting_permission")
  MiniTest.expect.equality(r.events, {
    "state_changed",
    "admission_settled",
    "prompt_dispatched",
    "chunk",
    "tool_call_started",
    "state_changed",
    "permission_requested",
  })
  local permission = r.permissions[1]
  MiniTest.expect.equality(permission.data.operation, {
    kind = "file_edit",
    path = r.path,
    diff = "@@ -4 +4 @@\n-  return left - right\n+  return left + right\n",
  })
  local bad, err = permission.respond({ outcome = { outcome = "selected", optionId = "unknown" } })
  MiniTest.expect.equality({ bad, err }, { false, "demo permission response must select an advertised option" })
  assert(permission.respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  MiniTest.expect.equality(nvim.fn.readfile(r.path)[4], "  return left - right")
  drain(r.queued)
  MiniTest.expect.equality(nvim.fn.readfile(r.path)[4], "  return left + right")
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 3, 4, false)[1], "  return left + right")
  MiniTest.expect.equality(r.session:inspect().status, "ready")
  MiniTest.expect.equality({ r.events[#r.events - 1], r.events[#r.events] }, { "state_changed", "turn_done" })
  local responded, response_error = permission.respond({ outcome = { outcome = "cancelled" } })
  MiniTest.expect.equality({ responded, response_error }, { false, "permission request was already answered" })
  r.send(check, assert(r.api:create_session("OpenCode", { on_event = r.listen })))
  MiniTest.expect.equality(#r.messages, 1)
end

T["demo API"]["refusal, direct retry, exact saved change, then a separate read-only check"] = function()
  local r = replay()
  local original = nvim.fn.readfile(r.path, "b")
  local spec = nvim.fn.readfile(r.spec, "b")
  r.send(first)
  r.answer("reject-once")
  MiniTest.expect.equality(nvim.fn.readfile(r.path, "b"), original)
  MiniTest.expect.equality(r.session:inspect().status, "ready")
  MiniTest.expect.equality(#r.messages, 1)
  r.send(retry)
  MiniTest.expect.equality(#r.permissions, 2)
  MiniTest.expect.equality(r.permissions[1].data.operation, r.permissions[2].data.operation)
  r.answer("allow-once")
  original[4] = "  return left + right"
  MiniTest.expect.equality(nvim.fn.readfile(r.path, "b"), original)
  r.send(check)
  MiniTest.expect.equality(#r.messages, 3)
  local second = assert(r.api:create_session("OpenCode", { on_event = r.listen }))
  r.send(first, second)
  r.send(check .. " extra", second)
  MiniTest.expect.equality(#r.messages, 3)
  MiniTest.expect.equality(#r.hints, 3)
  r.send(check, second)
  MiniTest.expect.equality(#r.permissions, 2)
  MiniTest.expect.equality(#r.messages, 5)
  MiniTest.expect.equality(nvim.fn.readfile(r.path, "b"), original)
  MiniTest.expect.equality(nvim.fn.readfile(r.spec, "b"), spec)
  for index, message in ipairs({
    "Fixing your calculator bug — reading the module to locate the fault.",
    "Retrying the fix — `add` should sum, not subtract.",
    "Fixed `lua/calculator.lua`: `M.add` was subtracting (`left - right`); changed to `left + right`, matching `tests/calculator_spec.lua` which expects `add(2, 3) == 5`.",
    "Checking your calculator against `add(2,3)==5` — reading the implementation and spec.",
    "Yes. `lua/calculator.lua` defines `add(left, right)` returning `left + right`, so `add(2, 3)` returns `5`, satisfying the assertion in `tests/calculator_spec.lua`.",
  }) do
    if index == 5 then
      -- Chat appends adjacent chunks to the same reply.
      MiniTest.expect.equality(r.messages[index], "\n\n" .. message)
    else
      assert(r.messages[index]:find("Muse Ember 1.1 Free", 1, true))
      MiniTest.expect.equality(r.messages[index]:match("\n\n(.*)$"), message)
    end
  end
end

T["demo API"]["repeated refusal and cancellation leave the recorded retry available"] = function()
  local r = replay()
  local before = nvim.fn.readfile(r.path, "b")
  r.send(first)
  r.answer("reject-once")
  r.send(retry)
  r.answer("reject-once")
  r.send(retry)
  r.answer(nil)
  r.send(retry)
  MiniTest.expect.equality({ #r.permissions, #r.messages }, { 4, 4 })
  MiniTest.expect.equality(nvim.fn.readfile(r.path, "b"), before)
  assert(r.session:cancel())
  drain(r.queued)
  MiniTest.expect.equality(#r.messages, 4)
  MiniTest.expect.equality(nvim.fn.readfile(r.path, "b"), before)
end

T["demo API"]["a changed file cannot be overwritten after review or mistaken for the fix"] = function()
  local r = replay()
  r.send(first)
  r.answer("reject-once")
  r.send(retry)
  assert(r.permissions[2].respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  local changed = { "-- changed", "  return left + right" }
  nvim.fn.writefile(changed, r.path)
  drain(r.queued)
  MiniTest.expect.equality(nvim.fn.readfile(r.path), changed)
  r.send(check, assert(r.api:create_session("OpenCode", { on_event = r.listen })))
  MiniTest.expect.equality(#r.messages, 2)
end

T["demo API"]["acceptance leaves an unsaved calculator buffer intact"] = function()
  local r = replay()
  nvim.cmd.edit(nvim.fn.fnameescape(r.path))
  r.send(first)
  nvim.api.nvim_buf_set_lines(0, 0, 1, false, { "-- draft" })
  r.answer("allow-once")
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, 1, false), { "-- draft" })
  MiniTest.expect.equality(nvim.bo.modified, true)
  MiniTest.expect.equality(nvim.fn.readfile(r.path)[4], "  return left - right")
end

T["demo API"]["a changed assertion prevents a recorded answer"] = function()
  local r = replay()
  r.send(first)
  r.answer("reject-once")
  r.send(retry)
  r.answer("allow-once")
  local second = assert(r.api:create_session("OpenCode", { on_event = r.listen }))
  nvim.fn.writefile({ "-- no assertion here" }, r.spec)
  r.send(check, second)
  MiniTest.expect.equality(#r.messages, 3)
  MiniTest.expect.equality(#r.permissions, 2)
end

T["demo API"]["labels translated replies and keeps the same Session on language change"] = function()
  local r = replay()
  r.send(first)
  r.answer("reject-once")
  MiniTest.expect.equality({ r.api:set_language("fr") }, { false, "unknown demo language 'fr'" })
  assert(r.api:set_language("zh-CN"))
  r.send("请再次尝试修复计算器。")
  MiniTest.expect.equality(#r.permissions, 2)
  assert(r.messages[2]:find("中文翻译", 1, true))
  assert(r.messages[2]:find("重新尝试", 1, true))
end

T["demo API"]["drops scheduled Agent work after disposal"] = function()
  local r = replay()
  assert(r.session:prompt(first))
  assert(r.session:dispose())
  drain(r.queued)
  MiniTest.expect.equality(r.events, { "state_changed", "state_changed" })
  MiniTest.expect.equality(r.session:inspect().status, "disposed")
end

T["demo API"]["the replay has no live account limits"] = function()
  local r = replay()
  local observed
  assert(r.api:refresh_agent_limits("OpenCode", function(state)
    observed = state
  end))
  MiniTest.expect.equality(observed, nil)
  drain(r.queued)
  MiniTest.expect.equality(observed, { agent = "OpenCode", status = "not_observed" })
end

return T
