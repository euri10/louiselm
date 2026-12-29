local MiniTest = require("mini.test")

local Protocol = require("louiselm.acp.protocol")
local Command = require("louiselm.ui.chat.command")
local Beads = require("louiselm.ui.beads")
local ForensicsStore = require("louiselm.forensics.store")
local Louiselm = require("louiselm")
local Session = require("louiselm.session")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local project_root = nvim.fn.getcwd()

local function has_chat_command()
  return nvim.api.nvim_get_commands({ builtin = false }).LouiselmChat ~= nil
end

-- Delay real recording completions without changing their fast-event context.
local function fake_process(sqlite_delay_ms)
  local process = { writes = {} }
  local original_system = nvim.system
  rawset(nvim, "system", function(command, options, on_exit)
    if command[1] == "sqlite3" then
      if sqlite_delay_ms ~= nil and on_exit ~= nil then
        local delay = sqlite_delay_ms
        local timer = assert(nvim.uv.new_timer())
        MiniTest.finally(function()
          if not timer:is_closing() then
            timer:close()
          end
        end)
        return original_system(command, options, function(result)
          if timer:is_closing() then
            on_exit(result)
            return
          end
          timer:start(delay, 0, function()
            timer:close()
            process.sqlite_delayed = nvim.in_fast_event()
            on_exit(result)
          end)
        end)
      end
      return original_system(command, options, on_exit)
    end
    process.command = command
    process.options = options
    process.on_exit = on_exit
    process.handle = {
      write = function(_, data)
        process.writes[#process.writes + 1] = data
      end,
      kill = function() end,
      is_closing = function()
        return false
      end,
    }
    -- Forensics collection asks Git for repository facts. Answer it here so the
    -- collection completes deterministically instead of waiting on a real repo.
    if command[1] == "git" then
      nvim.schedule(function()
        on_exit({ code = 128, stdout = "", stderr = "not a repository" })
      end)
    end
    return process.handle
  end)
  return process, original_system
end

local function respond(process, id, result)
  process.options.stdout(nil, assert(Protocol.encode(Protocol.response(id, result))) .. "\n")
end

local function wait_for_prompt(process, session)
  -- Recording permits a 5s SQLite operation before it can dispatch the prompt.
  local dispatched = nvim.wait(6000, function()
    return #process.writes >= 3
  end, 1)
  local state = session:inspect()
  assert(dispatched, "prompt did not dispatch: " .. nvim.inspect({
    writes = #process.writes,
    status = state.status,
    recording_pending = state.recording_pending,
    recording_error = state.recording_error,
  }))
end

local function current_decision_title()
  local config = nvim.api.nvim_win_get_config(0)
  return config.relative ~= "" and config.title and config.title[1][1] or ""
end

local function decision_mapping(key)
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(0, "n")) do
    if mapping.lhs == key then
      return assert(mapping.callback)
    end
  end
  error("missing decision key: " .. key)
end

local LIMITS_READ_METHOD = "_io.github.euri10.louiselm/account_limits/read"

local function limits_capabilities()
  return {
    _meta = {
      ["io.github.euri10.louiselm"] = {
        accountLimits = {
          version = 1,
          readMethod = LIMITS_READ_METHOD,
          updatedMethod = "_io.github.euri10.louiselm/account_limits/updated",
        },
      },
    },
  }
end

local function mock_definition()
  return {
    provider = "test-service",
    command = nvim.v.progpath,
    args = {
      "--headless",
      "--noplugin",
      "-i",
      "NONE",
      "-u",
      project_root .. "/tests/mock/init.lua",
      "-c",
      "lua require('louiselm.dev.mock_agent').run()",
    },
  }
end

---@param mode "q"|"qa"
---@param recoverable boolean
---@return table result
---@return string state_root
---@return string continued_marker
---@return string disposed_marker
local function run_exit_child(mode, recoverable)
  local root = nvim.fn.tempname()
  local state_root = nvim.fs.joinpath(root, "state")
  local script = nvim.fs.joinpath(root, "exit.lua")
  local continued_marker = nvim.fs.joinpath(root, "continued")
  local disposed_marker = nvim.fs.joinpath(root, "disposed")
  assert(nvim.fn.mkdir(root, "p") == 1)
  assert(nvim.fn.writefile({
    "vim.opt.rtp:prepend(vim.env.LOUISELM_TEST_ROOT)",
    "local Protocol = require('louiselm.acp.protocol')",
    "local Command = require('louiselm.ui.chat.command')",
    "local Session = require('louiselm.session')",
    "local process",
    "vim.system = function(_, options)",
    "  process = { options = options, writes = {} }",
    "  process.handle = {",
    "    write = function(_, data) process.writes[#process.writes + 1] = data end,",
    "    kill = function() vim.fn.writefile({ 'disposed' }, vim.env.LOUISELM_TEST_DISPOSED) end,",
    "    is_closing = function() return false end,",
    "  }",
    "  return process.handle",
    "end",
    "Command.configure({ agents = { codex = { provider = 'test-service', command = 'agent', args = {} } } })",
    "Command.register()",
    "vim.cmd('LouiselmChat')",
    "local capabilities = vim.env.LOUISELM_TEST_RECOVERABLE == '1' and { loadSession = true } or {}",
    "process.options.stdout(nil, assert(Protocol.encode(Protocol.response(1, { protocolVersion = 1, agentCapabilities = capabilities }))) .. '\\n')",
    "process.options.stdout(nil, assert(Protocol.encode(Protocol.response(2, { sessionId = 'child-acp' }))) .. '\\n')",
    "if vim.env.LOUISELM_TEST_EXIT == 'qa' then",
    "  vim.cmd('LouiselmMentionBuffer')",
    "  assert(Session.exit_verdict()[1].session:prompt('working'))",
    "end",
    "vim.cmd(vim.env.LOUISELM_TEST_EXIT)",
    "vim.fn.writefile({ 'continued' }, vim.env.LOUISELM_TEST_MARKER)",
    "vim.cmd('qa!')",
  }, script) == 0)
  local result = nvim
    .system({ nvim.v.progpath, "--headless", "--clean", "-u", "NONE", "-c", "lua dofile(vim.env.LOUISELM_TEST_SCRIPT)" }, {
      text = true,
      env = {
        XDG_STATE_HOME = state_root,
        LOUISELM_TEST_ROOT = project_root,
        LOUISELM_TEST_SCRIPT = script,
        LOUISELM_TEST_MARKER = continued_marker,
        LOUISELM_TEST_DISPOSED = disposed_marker,
        LOUISELM_TEST_EXIT = mode,
        LOUISELM_TEST_RECOVERABLE = recoverable and "1" or "0",
      },
    })
    :wait(5000)
  return result, state_root, continued_marker, disposed_marker
end

local function restore_environment(name, value)
  nvim.env[name] = value
end

local function delete_chat_buffers()
  for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
    if nvim.api.nvim_buf_is_valid(buffer) and nvim.api.nvim_buf_get_name(buffer):match("^louiselm://") then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end
end

---@param buffer integer
---@param needle string
---@return boolean
local function buffer_contains(buffer, needle)
  for _, line in ipairs(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
    if line:find(needle, 1, true) ~= nil then
      return true
    end
  end
  return false
end

local function submit_buffer(buffer)
  local submit
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(buffer, "i")) do
    if mapping.desc == "Submit louiselm prompt" then
      submit = mapping.callback
      break
    end
  end
  assert(type(submit) == "function")
  nvim.api.nvim_buf_call(buffer, submit)
end

T["command"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      -- A failing expectation skips a test's own cleanup.
      local completed
      local started, err = Session.dispose_all(function(ok, failure)
        completed = { ok, failure }
      end)
      assert(started, err)
      assert(
        nvim.wait(6000, function()
          return completed ~= nil
        end, 10),
        "Session Disposal did not settle"
      )
      assert(completed[1], completed[2])
      delete_chat_buffers()
    end,
  },
})

T["command"]["minimal init exposes the canonical chat command"] = function()
  local commands = nvim.api.nvim_get_commands({ builtin = false })
  MiniTest.expect.equality(has_chat_command(), true)
  MiniTest.expect.equality(commands.LouiselmCancel ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmSessionNew ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmResume ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmResume.bang, true)
  MiniTest.expect.equality(commands.LouiselmSessionSwitch ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmHandOff ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmSessionRename ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmSessionClose ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmSessionClose.nargs, "*")
  MiniTest.expect.equality(commands.LouiselmSessionId ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmInspectBead ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmInspectProvenance ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmToMarkdown ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmInspectTool ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmSessionOptions ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmMcp ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmLimits ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmLimits.nargs, "?")
  MiniTest.expect.equality(commands.LouiselmPermissions ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmInline ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmPickSkill ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmPickFile ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmMentionBuffer ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmSendSelection ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmDiagnostics ~= nil, true)
  MiniTest.expect.equality(commands.LouiselmTutor ~= nil, true)
  MiniTest.expect.equality(nvim.api.nvim_get_commands({ builtin = false }).LouisLMChat, nil)
  MiniTest.expect.equality(nvim.api.nvim_get_commands({ builtin = false }).LuiseLmChat, nil)
end

local report_hint = "Prepare a bug report with :LouiselmBugReport"

local function expect_command_error(notification, message)
  MiniTest.expect.equality(notification.level, nvim.log.levels.ERROR)
  assert(
    notification.message == "louiselm: " .. message .. "  " .. report_hint
      or notification.message == message .. " " .. report_hint,
    notification.message
  )
end

T["command"]["the no-chat error and hint fit the default 80-column command line"] = function()
  local columns = nvim.o.columns
  MiniTest.finally(function()
    nvim.o.columns = columns
    Command.register()
  end)
  nvim.o.columns = 80
  Command.register()
  local ok, err = pcall(nvim.cmd, "LouiselmSessionId")
  assert(not ok and err:find("no chat session is open", 1, true) and err:find(report_hint, 1, true))
  local text = assert(err:match("Vim:(.*)"))
  assert(nvim.fn.strdisplaywidth(text) <= nvim.v.echospace, text)
end

T["command"]["a command failure keeps its message and hints once without a chat"] = function()
  MiniTest.finally(Command.register)
  local columns = nvim.o.columns
  MiniTest.finally(function()
    nvim.o.columns = columns
  end)
  nvim.o.columns = 120
  local buf, windows = nvim.api.nvim_get_current_buf(), nvim.api.nvim_list_wins()
  local function run(command)
    local ok, err = pcall(nvim.cmd, command)
    assert(not ok, "expected command failure")
    return assert(err:match("louiselm: .*"))
  end
  for _ = 1, 2 do
    Command.register()
    local message = "louiselm: no chat session is open"
    MiniTest.expect.equality(run("LouiselmSessionId"), message .. "  " .. report_hint)
    MiniTest.expect.equality(run("LouiselmSessionId"), message)
    MiniTest.expect.equality(run("LouiselmSessionId"), message)
    local different = run("LouiselmSessionNew invalid")
    assert(different:find("use :LouiselmSessionNew [temporary]", 1, true) and different:find(report_hint, 1, true))
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buf)
    MiniTest.expect.equality(nvim.api.nvim_list_wins(), windows)
    nvim.cmd("LouiselmBugReport")
    assert(buffer_contains(0, "## Steps") and not buffer_contains(0, "Action:"))
    assert(not buffer_contains(0, "no chat session") and not buffer_contains(0, "invalid"))
    nvim.api.nvim_feedkeys("q", "mx", false)
  end
end

T["command"]["bug report needs no chat and setup retires the previous draft"] = function()
  local config = { agents = { demo = { provider = "demo", command = "absent-demo-agent" } } }
  MiniTest.finally(function()
    Command.configure(nil)
    Command.register()
  end)
  assert(Louiselm.setup(config))
  local command = nvim.api.nvim_get_commands({ builtin = false }).LouiselmBugReport
  assert(command, "missing :LouiselmBugReport")
  MiniTest.expect.equality(command.nargs, "0")
  nvim.cmd("LouiselmBugReport")
  local buf = nvim.api.nvim_get_current_buf()
  assert(buffer_contains(buf, "## Steps"))
  assert(not buffer_contains(buf, "demo"))
  MiniTest.expect.equality(Session.exit_verdict(), {})
  assert(Louiselm.setup(config))
  assert(not nvim.api.nvim_buf_is_valid(buf))
  nvim.cmd("LouiselmBugReport")
  assert(buffer_contains(0, "## Steps"))
end

T["command"]["only a current failed send can add a fixed action to the reviewed report"] = function()
  local urls = {}
  MiniTest.finally(function()
    Command.configure(nil)
    Command.register()
  end)
  Command.configure({ agents = { invented = mock_definition() }, skills = { paths = {} } })
  Command.register(function(url)
    urls[#urls + 1] = url
    return {}
  end)
  nvim.cmd("LouiselmChat")
  assert(nvim.wait(5000, function()
    local entry = Session.exit_verdict()[1]
    return entry and entry.session:inspect().status == "ready"
  end))
  local session = Session.exit_verdict()[1].session
  local chat = nvim.api.nvim_get_current_buf()
  nvim.cmd("LouiselmMentionBuffer")
  local function emit(kind)
    session.emitter:emit({
      type = kind,
      session_id = session:inspect().id,
      data = { turn_id = "invented-id", message = "invented error /private/demo" },
    })
    local done = false
    nvim.schedule(function()
      done = true
    end)
    assert(nvim.wait(1000, function()
      return done
    end))
  end
  local function report(action)
    local lines = nvim.api.nvim_buf_get_lines(chat, 0, -1, false)
    local queue, transcript = session:queue_inspect(), session.transcript:snapshot()
    nvim.cmd("LouiselmBugReport")
    MiniTest.expect.equality(buffer_contains(0, "- Action:"), action)
    assert(not buffer_contains(0, "invented") and not buffer_contains(0, "/private"))
    if action then
      assert(buffer_contains(0, "- Action: Send message"))
      nvim.api.nvim_feedkeys(nvim.keycode("iTry Tab<Esc><CR><CR>"), "mx", false)
      MiniTest.expect.equality(urls, { "https://github.com/euri10/louiselm/issues/new?template=bug_report.yml" })
      MiniTest.expect.equality(nvim.fn.getreg("+"), table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"))
    end
    nvim.api.nvim_feedkeys("q", "mx", false)
    MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(chat, 0, -1, false), lines)
    MiniTest.expect.equality(session:queue_inspect(), queue)
    MiniTest.expect.equality(session.transcript:snapshot(), transcript)
  end
  emit("prompt_rejected")
  assert(buffer_contains(chat, "Prompt not sent: invented error"))
  report(true)
  report(false)
  emit("prompt_rejected")
  nvim.api.nvim_buf_set_lines(chat, -2, -1, false, { "> invented unsent edit" })
  report(false)
  emit("prompt_rejected")
  nvim.cmd("enew")
  report(false)
  nvim.api.nvim_set_current_buf(chat)
  report(false)
  emit("prompt_rejected")
  emit("error")
  report(false)
  emit("prompt_rejected")
  emit("turn_done")
  report(false)
  emit("prompt_rejected")
  local ok, err = pcall(nvim.cmd, "LouiselmSessionNew invalid")
  assert(not ok and err:find(report_hint, 1, true))
  report(false)
  emit("prompt_rejected")
  Command.register()
  nvim.cmd("LouiselmBugReport")
  assert(not buffer_contains(0, "Action:"))
end

T["command"]["bug report leaves chat input and queued context alone"] = function()
  MiniTest.finally(function()
    Command.configure(nil)
    Command.register()
  end)
  Command.configure({ agents = { invented = mock_definition() }, skills = { paths = {} } })
  Command.register()
  nvim.cmd("LouiselmChat")
  assert(nvim.wait(5000, function()
    local entry = Session.exit_verdict()[1]
    return entry and entry.acp_session_id ~= nil
  end))
  nvim.cmd("LouiselmMentionBuffer")
  local chat = nvim.api.nvim_get_current_buf()
  assert(buffer_contains(chat, "[context: buffer:"))
  nvim.api.nvim_buf_set_lines(chat, -2, -1, false, { "invented unsent text" })
  local before = nvim.api.nvim_buf_get_lines(chat, 0, -1, false)
  nvim.cmd("LouiselmBugReport")
  assert(buffer_contains(0, "## Steps") and not buffer_contains(0, "invented"))
  nvim.api.nvim_feedkeys(nvim.keycode("<CR><Esc>q"), "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(chat, 0, -1, false), before)
end

T["command"]["chat owns mouse reporting until disposal or a user option change"] = function()
  Command.register()
  local old_move = nvim.o.mousemoveevent
  local _, original_system = fake_process()
  MiniTest.finally(function()
    Command.register()
    rawset(nvim, "system", original_system)
    nvim.o.mousemoveevent = old_move
    Command.configure(nil)
  end)
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent" } } })
  for _, initially_enabled in ipairs({ false, true }) do
    nvim.o.mousemoveevent = initially_enabled
    nvim.cmd("LouiselmChat")
    MiniTest.expect.equality(nvim.o.mousemoveevent, true)
    Command.register()
    MiniTest.expect.equality(nvim.o.mousemoveevent, initially_enabled)
  end
  nvim.o.mousemoveevent = false
  nvim.cmd("LouiselmChat")
  -- OptionSet is suppressed during startup (-c), so dispatch the user's change explicitly.
  nvim.api.nvim_exec_autocmds("OptionSet", { pattern = "mousemoveevent" })
  Command.register()
  MiniTest.expect.equality(nvim.o.mousemoveevent, true)
end

T["command"]["tells a new user which Agent command is missing"] = function()
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message, level }
  end)
  MiniTest.finally(function()
    rawset(nvim, "notify", original_notify)
    Command.configure(nil)
  end)
  Command.configure({ agents = { codex = { provider = "test-service", command = "louiselm-missing-agent" } } })
  Command.register()

  local reason =
    "command 'louiselm-missing-agent' was not found; install it or fix PATH, then run :checkhealth louiselm"
  local launch = "louiselm: could not start Agent 'codex': " .. reason
  local discovery = "louiselm: session discovery: codex: " .. reason
  for _, case in ipairs({
    { "LouiselmChat", launch .. "  " .. report_hint },
    { "LouiselmSessionNew", launch },
    { "LouiselmResume", discovery .. "  " .. report_hint },
  }) do
    notifications = {}
    nvim.cmd(case[1])
    assert(nvim.wait(1000, function()
      return #notifications > 0
    end))
    MiniTest.expect.equality(notifications, { { case[2], nvim.log.levels.ERROR } })
  end
end

T["command"]["collects Forensics for an explicit Session while no chat is open"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)
  MiniTest.finally(function()
    rawset(nvim, "notify", original_notify)
    Command.configure(nil)
  end)
  Command.register()

  MiniTest.expect.no_error(function()
    nvim.cmd("LouiselmForensics codex absent-acp")
  end)

  MiniTest.expect.equality(#notifications, 1)
  -- Reaching process-wide resolution is the point: a chat-only command would
  -- have refused with "no chat session is open" and never looked for a subject.
  MiniTest.expect.equality(
    notifications[1].message:find("no live Session has ACP session id absent-acp for Agent codex", 1, true) ~= nil,
    true
  )
end

T["command"]["names the explicit form when a bare collection has no chat to diagnose"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)
  MiniTest.finally(function()
    rawset(nvim, "notify", original_notify)
    Command.configure(nil)
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmForensics", args = {} }, {})

  MiniTest.expect.equality(#notifications, 1)
  MiniTest.expect.equality(
    notifications[1].message:find("use :LouiselmForensics AGENT ACP_SESSION_ID", 1, true) ~= nil,
    true
  )
end

T["command"]["collects an explicit Session and opens the latest chat record without a path"] = function()
  local state_home = nvim.fn.tempname()
  assert(nvim.fn.mkdir(state_home, "p") == 1)
  local original_state_home = nvim.env.XDG_STATE_HOME
  nvim.env.XDG_STATE_HOME = state_home
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)
  MiniTest.finally(function()
    rawset(nvim, "system", original_system)
    rawset(nvim, "notify", original_notify)
    Command.configure(nil)
    nvim.env.XDG_STATE_HOME = original_state_home
    nvim.fn.delete(state_home, "rf")
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "first-acp" })

  nvim.api.nvim_cmd({ cmd = "LouiselmForensics", args = { "codex", "first-acp" } }, {})

  assert(nvim.wait(2000, function()
    return #notifications > 0
  end, 10))
  local message = notifications[#notifications].message
  MiniTest.expect.equality(message:find("Forensics record written to", 1, true) ~= nil, true)
  MiniTest.expect.equality(message:find(state_home, 1, true) ~= nil, true)

  -- The bare viewer follows the latest collection in this chat.
  local latest
  for _ = 1, 2 do
    notifications = {}
    nvim.api.nvim_cmd({ cmd = "LouiselmForensics" }, {})
    assert(nvim.wait(2000, function()
      return #notifications > 0
    end))
    local path = assert(notifications[1].message:match("Forensics record written to (.+)$"))
    latest = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n")).id
  end
  local chat_buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.no_error(function()
    nvim.cmd("LouiselmForensicsView")
  end)
  assert(nvim.wait(2000, function()
    return nvim.api.nvim_get_current_buf() ~= chat_buffer
  end))
  local heading = nvim.api.nvim_buf_get_lines(0, 0, 1, false)
  nvim.api.nvim_set_current_buf(chat_buffer)
  MiniTest.expect.equality(heading, { "# Session Forensics " .. latest })
end

T["command"]["collects an explicit source then exports its selected redacted JSONL range"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p", 448) == 1)
  local source = nvim.fs.joinpath(root, "subject: transcript.jsonl")
  local source_lines = {
    '{"method":"session/update","params":{"sessionId":"PRIVATE_SENTINEL","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"PRIVATE_SENTINEL"}}}}',
    '{"text":"UNSELECTED_SENTINEL"}',
  }
  assert(nvim.fn.writefile(source_lines, source) == 0)
  local process, original_system = fake_process()
  local api = assert(Session.new({ subject = { provider = "test-service", command = "agent" } }, nil, {
    forensics_directory = nvim.fs.joinpath(root, "records"),
    usage_directory = nvim.fs.joinpath(root, "usage"),
  }))
  local original_notify = nvim.notify
  local messages = {}
  local view_buffer
  rawset(nvim, "notify", function(message)
    messages[#messages + 1] = message
  end)
  MiniTest.finally(function()
    api:dispose()
    Command.register()
    if view_buffer and nvim.api.nvim_buf_is_valid(view_buffer) then
      nvim.api.nvim_buf_delete(view_buffer, { force = true })
    end
    rawset(nvim, "system", original_system)
    rawset(nvim, "notify", original_notify)
    nvim.fn.delete(root, "rf")
  end)
  local session = assert(api:create_session("subject", { cwd = root }))
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "subject-acp" })
  assert(nvim.wait(5000, function()
    return session:inspect().status == "ready"
  end))
  for _, args in ipairs({
    { "subject", "subject-acp", "source.jsonl" },
    { "subject", "subject-acp", "git:" .. source },
    { "subject", "subject-acp", "acp_log:" .. source, "extra" },
  }) do
    local count = #messages
    nvim.api.nvim_cmd({ cmd = "LouiselmForensics", args = args }, {})
    MiniTest.expect.equality(#messages, count + 1)
    MiniTest.expect.equality(messages[#messages]:find("Forensics", 1, true) ~= nil, true)
  end
  MiniTest.expect.equality(nvim.fn.isdirectory(root .. "/records"), 0)
  messages = {}
  -- Exercise Ex escaping as typed by an operator; no Chat is needed.
  nvim.cmd("LouiselmForensics subject subject-acp agent_transcript:" .. nvim.fn.fnameescape(source))
  assert(nvim.wait(2000, function()
    return #messages > 0
  end))
  local record_path = messages[1]:match("Forensics record written to (.+)$")
  assert(record_path, messages[1])
  local record_bytes = table.concat(nvim.fn.readfile(record_path), "\n")
  local record = nvim.json.decode(record_bytes)
  MiniTest.expect.equality(record.subject, { agent = "subject", acp_session_id = "subject-acp" })
  MiniTest.expect.equality(record.diagnosing_session, nil)
  MiniTest.expect.equality(record.evidence_sources[1].state, "omitted")
  MiniTest.expect.equality(record.evidence_sources[3].path, source)
  MiniTest.expect.equality(record.evidence_sources[3].state, "present")
  MiniTest.expect.equality(
    record.evidence_sources[3].reason,
    "Caller-declared source; contents and Session identity not verified"
  )
  MiniTest.expect.equality(record_bytes:find("PRIVATE_SENTINEL", 1, true), nil)
  nvim.api.nvim_cmd({ cmd = "LouiselmForensicsView", args = { record_path } }, {})
  assert(nvim.wait(1000, function()
    return nvim.api.nvim_buf_get_name(nvim.api.nvim_get_current_buf()) == "louiselm://forensics-view"
  end))
  view_buffer = nvim.api.nvim_get_current_buf()
  local view_text = table.concat(nvim.api.nvim_buf_get_lines(view_buffer, 0, -1, false), "\n")
  MiniTest.expect.equality(view_text:find(record.evidence_sources[3].reason, 1, true) ~= nil, true)
  local output = nvim.fs.joinpath(root, "selected evidence.json")
  nvim.api.nvim_cmd({ cmd = "LouiselmForensicsExport", args = { record_path, output, "source:3:1:1" } }, {})
  assert(nvim.wait(2000, function()
    return nvim.fn.filereadable(output) == 1
  end))
  local exported_bytes = table.concat(nvim.fn.readfile(output), "\n")
  local artifact = nvim.json.decode(exported_bytes)
  MiniTest.expect.equality(artifact.items[1].state, "exported")
  MiniTest.expect.equality(#artifact.items[1].lines, 1)
  MiniTest.expect.equality(artifact.items[1].lines[1].line, 1)
  MiniTest.expect.equality(artifact.items[1].lines[1].value.method, "session/update")
  MiniTest.expect.equality(artifact.items[1].lines[1].value.params.sessionId, "[redacted]")
  MiniTest.expect.equality(exported_bytes:find("PRIVATE_SENTINEL", 1, true), nil)
  MiniTest.expect.equality(exported_bytes:find("UNSELECTED_SENTINEL", 1, true), nil)
  MiniTest.expect.equality(nvim.fn.readfile(source), source_lines)
  MiniTest.expect.equality(table.concat(nvim.fn.readfile(record_path), "\n"), record_bytes)
end

T["command"]["renders a Forensics record as a human projection, not raw JSON"] = function()
  local root = nvim.fn.tempname()
  local store = assert(ForensicsStore.new(nvim.fs.joinpath(root, "forensics")))
  local record_path = assert(store:write({
    schema_version = 1,
    id = "record-1",
    observed_at = 1787715628,
    subject = { agent = "codex", acp_session_id = "acp-1" },
    diagnosing_session = "claude/acp-diagnoser",
    observations = { cwd = "/tmp/project" },
    evidence_sources = {
      { kind = "acp_log", state = "omitted", mutable = true, reason = "ACP adapter did not advertise a log path" },
      { kind = "git", state = "present", mutable = true },
    },
  }))
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)

  nvim.api.nvim_cmd({ cmd = "LouiselmForensicsView", args = { record_path } }, {})
  assert(nvim.wait(1000, function()
    return nvim.api.nvim_buf_get_name(nvim.api.nvim_get_current_buf()) == "louiselm://forensics-view"
  end))

  local buffer = nvim.api.nvim_get_current_buf()
  local lines = nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
  local text = table.concat(lines, "\n")
  MiniTest.expect.equality(text:find("Subject Session:    codex/acp-1", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("Diagnosing Session: claude/acp-diagnoser", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("Observed at:        2026-08-26T03:40:28Z", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("why: ACP adapter did not advertise a log path", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("repository_state: available", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("conversation_content: missing", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("wire_ordering: missing", 1, true) ~= nil, true)
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("buftype", { buf = buffer }), "nofile")
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("modifiable", { buf = buffer }), false)
end

T["command"]["exports selected Forensics evidence without a chat and cancels on re-registration"] = function()
  local root = nvim.fn.tempname()
  local store = assert(ForensicsStore.new(root))
  local record_path = assert(store:write({
    id = "export-command",
    schema_version = 1,
    observed_at = 100,
    subject = { agent = "private-agent", acp_session_id = "private-session" },
    observations = { cwd = "/private/project" },
    evidence_sources = {},
  }))
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local output = nvim.fs.joinpath(root, "evidence.json")
  nvim.api.nvim_cmd({ cmd = "LouiselmForensicsExport", args = { record_path, output, "observation:cwd" } }, {})
  assert(nvim.wait(5000, function()
    return nvim.fn.filereadable(output) == 1
  end))
  local artifact = nvim.json.decode(table.concat(nvim.fn.readfile(output), "\n"))
  MiniTest.expect.equality(artifact.items[1].value, "[redacted]")
  Command.register()
  local cancelled = nvim.fs.joinpath(root, "cancelled.json")
  nvim.api.nvim_cmd({ cmd = "LouiselmForensicsExport", args = { record_path, cancelled, "observation:cwd" } }, {})
  Command.register()
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  assert(nvim.wait(1000, function()
    return drained
  end))
  MiniTest.expect.equality(nvim.fn.filereadable(cancelled), 0)
end

T["command"]["opens the Tutor without a configured Agent"] = function()
  nvim.api.nvim_cmd({ cmd = "LouiselmTutor", args = {} }, {})

  local buffer = nvim.api.nvim_get_current_buf()
  MiniTest.finally(function()
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(buffer):match("docs/tutorial%.md$") ~= nil, true)
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("modifiable", { buf = buffer }), false)
  MiniTest.expect.equality(buffer_contains(buffer, ":LouiselmChat"), true)
end

T["command"]["opens the exact Tutor path returned by the runtime"] = function()
  local runtimepath = nvim.o.runtimepath
  local root = nvim.fn.tempname() .. " #1"
  local path = root .. "/docs/tutorial.md"
  local previous = nvim.api.nvim_get_current_buf()
  MiniTest.finally(function()
    nvim.o.runtimepath = runtimepath
    if nvim.api.nvim_get_current_buf() ~= previous then
      nvim.api.nvim_buf_delete(0, { force = true })
    end
    nvim.fn.delete(root, "rf")
  end)
  assert(nvim.fn.mkdir(root .. "/docs", "p") == 1)
  assert(nvim.fn.writefile({ "Tutorial example" }, path) == 0)
  nvim.opt.runtimepath:prepend(root)
  MiniTest.expect.equality(nvim.api.nvim_get_runtime_file("docs/tutorial.md", false)[1], path)
  nvim.cmd.LouiselmTutor()
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(0), path)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "Tutorial example")
end

T["command"]["inspects Beads only in the current Chat, using the Session workspace"] = function()
  Command.configure({
    beads = { enabled = true },
    agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } },
  })
  local process, original_system = fake_process()
  local original_inspect = Beads.inspect
  local original_cwd = nvim.fn.getcwd()
  local inspect_options
  rawset(Beads, "inspect", function(_, options)
    inspect_options = options
    return true
  end)
  MiniTest.finally(function()
    rawset(Beads, "inspect", original_inspect)
    rawset(nvim, "system", original_system)
    nvim.cmd("lcd " .. nvim.fn.fnameescape(original_cwd))
    Command.configure(nil)
  end)

  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "beads-cwd-acp" })

  nvim.api.nvim_buf_set_lines(0, -2, -1, false, { "> shop-42" })
  nvim.api.nvim_win_set_cursor(0, { nvim.fn.line("$"), 3 })
  nvim.cmd.vnew(nvim.fn.tempname())
  nvim.api.nvim_set_current_line("shop-42")
  local ok, err = pcall(nvim.cmd, "LouiselmInspectBead")
  nvim.cmd.bwipeout({ bang = true })
  MiniTest.expect.equality(inspect_options, nil)
  assert(not ok and err:find("put the cursor on the task ID in the current Chat", 1, true), err)

  nvim.cmd("lcd /tmp")
  nvim.api.nvim_cmd({ cmd = "LouiselmInspectBead", args = {} }, {})

  MiniTest.expect.equality(inspect_options.cwd, original_cwd)
end

T["command"]["setup passes shared MCP servers to chat and its inspection command"] = function()
  local process, original_system = fake_process()
  MiniTest.finally(function()
    Command.register()
    rawset(nvim, "system", original_system)
    Command.configure(nil)
  end)
  assert(Louiselm.setup({
    agents = { codex = { provider = "test-service", command = "codex-agent" } },
    mcp = {
      servers = { audit = { type = "stdio", command = "/usr/local/bin/audit-mcp", args = { "--test" } } },
      default_servers = { "audit" },
    },
  }))
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  nvim.api.nvim_cmd({ cmd = "LouiselmMcp", args = {} }, {})
  MiniTest.expect.equality(buffer_contains(0, "Status: configured"), true)
  MiniTest.expect.equality(buffer_contains(0, "audit (stdio)"), true)
  nvim.api.nvim_buf_delete(0, { force = true })

  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  local request = assert(Protocol.decode(process.writes[2]:sub(1, -2)))
  MiniTest.expect.equality(request.method, "session/new")
  MiniTest.expect.equality(request.params.mcpServers, {
    { name = "audit", command = "/usr/local/bin/audit-mcp", args = { "--test" }, env = {} },
  })
  respond(process, 2, { sessionId = "mcp-acp" })
  nvim.api.nvim_cmd({ cmd = "LouiselmMcp", args = {} }, {})
  MiniTest.expect.equality(buffer_contains(0, "Status: sent"), true)
  MiniTest.expect.equality(buffer_contains(0, "audit (stdio)"), true)
  MiniTest.expect.equality(buffer_contains(0, "audit-mcp"), false)
end

T["command"]["shows and refreshes the active Agent account limits"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  rawset(nvim, "notify", function() end)
  MiniTest.finally(function()
    rawset(nvim, "notify", original_notify)
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = limits_capabilities() })
  respond(process, 2, { sessionId = "codex-acp" })
  nvim.api.nvim_cmd({ cmd = "LouiselmLimits", args = {} }, {})

  MiniTest.expect.equality(assert(Protocol.decode(process.writes[3]:sub(1, -2))).method, LIMITS_READ_METHOD)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(0), "louiselm://limits/codex")
  respond(process, 3, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        label = "Codex",
        windows = { { usedPercent = 82, windowDurationMins = 300, resetsAt = 4102444800 } },
        planType = "plus",
        credits = { balance = 7.5, unlimited = false },
      },
      {
        id = "other",
        label = "Other",
        windows = {
          { usedPercent = 25, windowDurationMins = 90, resetsAt = 4102444800 },
          { usedPercent = 33, windowDurationMins = 10080, resetsAt = 4102448400 },
        },
      },
    },
    resetCredits = { availableCount = 1 },
  })
  local rendered = nvim.wait(1000, function()
    return buffer_contains(nvim.api.nvim_get_current_buf(), "18% left · 82% used")
  end)

  local buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(rendered, true)
  MiniTest.expect.equality(buffer_contains(buffer, "Agent: codex"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "Codex (codex)"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "Window: 5h"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "Plan: plus"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "Credits: 7.5"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "Other (other)"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "75% left · 25% used"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "67% left · 33% used"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "Window: 90m"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "Window: 7d"), true)
  MiniTest.expect.equality(buffer_contains(buffer, "Reset credits: 1"), true)
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("modifiable", { buf = buffer }), false)

  rawset(nvim, "system", original_system)
  Command.configure(nil)
end

T["command"]["LouiselmUsage separates the current Session report from recorded turns on refresh"] = function()
  Command.configure({ agents = { agent = { provider = "test-service", command = "agent" } } })
  local process, original_system = fake_process()
  MiniTest.finally(function()
    Command.configure(nil)
    rawset(nvim, "system", original_system)
  end)
  Command.register()
  nvim.cmd("LouiselmChat")
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "usage-acp" })
  local function send(update)
    local msg = assert(Protocol.notification("session/update", { sessionId = "usage-acp", update = update }))
    process.options.stdout(nil, assert(Protocol.encode(msg)) .. "\n")
  end
  local turn = dofile(project_root .. "/tests/fixtures/cumulative_usage.lua")
  send(turn.updates[2])
  assert(not buffer_contains(0, "example-small"))
  nvim.cmd("LouiselmUsage")
  assert(buffer_contains(0, "2223 tokens"))
  assert(buffer_contains(0, "example-main") and buffer_contains(0, "1111 tokens"))
  assert(buffer_contains(0, "example-small") and buffer_contains(0, "1112 tokens"))
  assert(buffer_contains(0, "3 fresh") and buffer_contains(0, "2000 cache write"))
  send({ sessionUpdate = "usage_update", used = 20, size = 100, cumulativeUsage = { totalTokens = 4 } })
  nvim.api.nvim_feedkeys("r", "mx!", false)
  assert(buffer_contains(0, "4 tokens") and not buffer_contains(0, "example-small"))
  assert(buffer_contains(0, "Model split unavailable") and buffer_contains(0, "? fresh"))
  send({
    sessionUpdate = "usage_update",
    used = 21,
    size = 100,
    cumulativeUsage = { totalTokens = 6, models = { { model = "solo", usage = { totalTokens = 4 } } } },
  })
  nvim.api.nvim_feedkeys("r", "mx!", false)
  assert(buffer_contains(0, "solo") and buffer_contains(0, "only part of this total"))
  send({ sessionUpdate = "usage_update", used = 20, size = 100, cumulativeUsage = nvim.NIL })
  nvim.api.nvim_feedkeys("r", "mx!", false)
  assert(not buffer_contains(0, "4 tokens"))
  nvim.api.nvim_feedkeys("q", "mx!", false)
end

T["command"]["LouiselmLimits follows quota read and full push destinations"] = function()
  Command.configure({ agents = { agent = { provider = "test-service", command = "agent", args = {} } } })
  local process, original_system = fake_process()
  MiniTest.finally(function()
    Command.configure(nil)
    rawset(nvim, "system", original_system)
  end)
  Command.register()
  nvim.cmd("LouiselmChat")
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { quota = nvim.empty_dict() } })
  respond(process, 2, { sessionId = "quota-acp" })
  -- Open during the initial refresh triggered by Session readiness.
  assert(nvim.wait(1000, function()
    return process.writes[3] ~= nil
  end))
  nvim.cmd("LouiselmLimits agent")
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[3]:sub(1, -2))).method, "quota/status")
  local buffer = nvim.api.nvim_get_current_buf()
  -- Synthetic destinations and read/push ordering, including a pool disappearing.
  local plan = { poolId = "plan", url = "https://plan.example/usage", meters = {} }
  local extra = { poolId = "extra", url = "https://extra.example/usage", meters = {} }
  respond(process, 3, { pools = { plan, extra } })
  assert(nvim.wait(1000, function()
    return buffer_contains(buffer, "### extra")
  end))
  assert(buffer_contains(buffer, plan.url) and buffer_contains(buffer, extra.url))
  MiniTest.expect.equality(nvim.api.nvim_win_get_height(0), nvim.api.nvim_buf_line_count(buffer))

  local function push(pools)
    local update = assert(Protocol.notification("quota/status_update", { pools = pools }))
    process.options.stdout(nil, assert(Protocol.encode(update)) .. "\n")
  end
  local old = plan.url
  plan.url = "https://plan.example/new"
  push({ plan })
  assert(nvim.wait(1000, function()
    return buffer_contains(buffer, plan.url)
  end))
  assert(not buffer_contains(buffer, old) and not buffer_contains(buffer, extra.url))
  push({ { poolId = "plan", meters = {} } })
  assert(nvim.wait(1000, function()
    return not buffer_contains(buffer, plan.url)
  end))
  assert(buffer_contains(buffer, "### plan"))
end

T["command"]["shows an explicitly named unobserved Agent without starting it"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmLimits", args = { "codex" } }, {})
  local buffer = nvim.api.nvim_get_current_buf()

  MiniTest.expect.equality(process.command, nil)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(buffer), "louiselm://limits/codex")
  MiniTest.expect.equality(buffer_contains(buffer, "Status: not observed"), true)

  rawset(nvim, "system", original_system)
  Command.configure(nil)
end

T["command"]["refuses real :q and :q! for an unrecoverable Session"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "first-acp" })

  local chat_buffer = nvim.api.nvim_get_current_buf()
  nvim.api.nvim_cmd({ cmd = "quit" }, {})
  nvim.api.nvim_cmd({ cmd = "quit", bang = true }, {})

  rawset(nvim, "system", original_system)
  rawset(nvim, "notify", original_notify)
  Command.configure(nil)

  MiniTest.expect.equality(#nvim.api.nvim_list_wins(), 1)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat_buffer)
  MiniTest.expect.equality(#notifications, 2)
  MiniTest.expect.equality(notifications[1].message:find("codex: cannot resume", 1, true) ~= nil, true)
  MiniTest.expect.equality(notifications[1].message:find(":qa to exit anyway", 1, true) ~= nil, true)
  MiniTest.expect.equality(notifications[2], notifications[1])
end

T["command"]["refuses real :q for a recoverable Session with a turn in flight"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(process, 2, { sessionId = "active-acp" })
  assert(Session.exit_verdict()[1].session:prompt("working"))

  nvim.api.nvim_cmd({ cmd = "quit" }, {})

  rawset(nvim, "system", original_system)
  rawset(nvim, "notify", original_notify)
  Command.configure(nil)
  MiniTest.expect.equality(notification.message:find("codex: turn in flight", 1, true) ~= nil, true)
end

T["command"]["refuses real :q when a recoverable Session has Staged context"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(process, 2, { sessionId = "staged-acp" })
  nvim.api.nvim_cmd({ cmd = "LouiselmMentionBuffer", args = {} }, {})

  nvim.api.nvim_cmd({ cmd = "quit" }, {})

  rawset(nvim, "system", original_system)
  rawset(nvim, "notify", original_notify)
  Command.configure(nil)
  MiniTest.expect.equality(notification.message:find("1 queued context", 1, true) ~= nil, true)
end

T["command"]["guards a headless API Session with no chat buffer"] = function()
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()
  local api = assert(Session.new({ codex = { provider = "test-service", command = "codex-agent", args = {} } }))
  assert(api:create_session("codex"))
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "headless-acp" })

  nvim.api.nvim_cmd({ cmd = "quit" }, {})

  rawset(nvim, "system", original_system)
  rawset(nvim, "notify", original_notify)
  MiniTest.expect.equality(notification.message:find("codex: cannot resume", 1, true) ~= nil, true)
end

T["command"]["allows recoverable idle :q and surfaces its breadcrumb once at setup"] = function()
  local result, state_root, continued_marker, disposed_marker = run_exit_child("q", true)
  local path = nvim.fs.joinpath(state_root, "louiselm", "abandoned.json")

  MiniTest.expect.equality(result.code, 0)
  MiniTest.expect.equality(nvim.fn.filereadable(continued_marker), 0)
  MiniTest.expect.equality(nvim.fn.filereadable(disposed_marker), 1)
  MiniTest.expect.equality(nvim.fn.filereadable(path), 1)
  local record = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n"))
  MiniTest.expect.equality(record.sessions[1].recoverable, true)

  local original_state_home = nvim.env.XDG_STATE_HOME
  local original_notify = nvim.notify
  local notification
  nvim.env.XDG_STATE_HOME = state_root
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  assert(Louiselm.setup({ agents = { codex = { provider = "test-service", command = "agent", args = {} } } }))
  rawset(nvim, "notify", original_notify)
  nvim.env.XDG_STATE_HOME = original_state_home

  MiniTest.expect.equality(notification.message:find(":LouiselmResume", 1, true) ~= nil, true)
  MiniTest.expect.equality(nvim.fn.filereadable(path), 0)
  nvim.fn.delete(nvim.fs.dirname(state_root), "rf")
end

T["command"]["allows :qa past refusal clauses and records an unrecoverable Session"] = function()
  local result, state_root, continued_marker, disposed_marker = run_exit_child("qa", false)
  local path = nvim.fs.joinpath(state_root, "louiselm", "abandoned.json")

  MiniTest.expect.equality(result.code, 0)
  MiniTest.expect.equality(nvim.fn.filereadable(continued_marker), 0)
  MiniTest.expect.equality(nvim.fn.filereadable(disposed_marker), 1)
  MiniTest.expect.equality(nvim.fn.filereadable(path), 1)
  local record = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n"))
  MiniTest.expect.equality(record.sessions[1].recoverable, false)
  MiniTest.expect.equality(record.sessions[1].turn_active, true)
  MiniTest.expect.equality(record.sessions[1].staged.contexts, 1)
  nvim.fn.delete(nvim.fs.dirname(state_root), "rf")
end

T["command"]["routes a window bar click through its clicked window"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_getmousepos = nvim.fn.getmousepos
  MiniTest.finally(function()
    rawset(nvim, "system", original_system)
    nvim.fn.getmousepos = original_getmousepos
    Command.configure(nil)
    delete_chat_buffers()
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "first-acp" })
  local first_buffer = nvim.api.nvim_get_current_buf()
  nvim.api.nvim_cmd({ cmd = "LouiselmSessionNew", args = {} }, {})
  respond(process, 3, { sessionId = "second-acp" })
  local clicked_window = nvim.api.nvim_get_current_win()
  nvim.cmd.vsplit()
  local other_window = nvim.api.nvim_get_current_win()
  nvim.fn.getmousepos = function()
    return { winid = clicked_window }
  end

  Command.winbar_click(1, 1, "l", "")

  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), clicked_window)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), first_buffer)
  nvim.api.nvim_win_close(other_window, true)
end

T["command"]["closes explicit Session IDs without a picker provider"] = function()
  local process, original_system = fake_process()
  local original_confirm = nvim.fn.confirm
  MiniTest.finally(function()
    Command.register()
    rawset(nvim, "system", original_system)
    nvim.fn.confirm = original_confirm
    Command.configure(nil)
  end)
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent" } } })
  Command.register()
  nvim.cmd("LouiselmChat")
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "first-acp" })
  local first_buffer = nvim.api.nvim_get_current_buf()
  nvim.cmd("LouiselmSessionNew")
  respond(process, 3, { sessionId = "second-acp" })
  local second_buffer = nvim.api.nvim_get_current_buf()
  local first_id = nvim.api.nvim_buf_get_name(first_buffer):match("louiselm://(.+)")
  local second_id = nvim.api.nvim_buf_get_name(second_buffer):match("louiselm://(.+)")
  nvim.cmd("LouiselmSessionNew")
  respond(process, 4, { sessionId = "third-acp" })
  local third_buffer = nvim.api.nvim_get_current_buf()
  local third_id = nvim.api.nvim_buf_get_name(third_buffer):match("louiselm://(.+)")
  local confirmations = 0
  nvim.fn.confirm = function()
    confirmations = confirmations + 1
    return 1
  end
  MiniTest.expect.equality(nvim.fn.getcompletion("LouiselmSessionClose ", "cmdline"), { first_id, second_id, third_id })
  nvim.api.nvim_cmd({ cmd = "LouiselmSessionClose", args = { first_id, second_id } }, {})
  MiniTest.expect.equality(confirmations, 1)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(first_buffer), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(second_buffer), false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), third_buffer)
  nvim.cmd("LouiselmSessionClose")
  MiniTest.expect.equality(confirmations, 1) -- No-argument idle close is unchanged.
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(third_buffer), false)
end

T["command"]["reports when no session id is available"] = function()
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmSessionId", args = {} }, {})

  rawset(nvim, "notify", original_notify)
  expect_command_error(notification, "no chat session is open")
end

T["session id clipboard"] = MiniTest.new_set({ parametrize = { { false }, { true } } })
T["session id clipboard"]["offers manual copy on failure and reports a successful retry"] = function(provider)
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    if child.is_running() then
      child.lua('require("louiselm.ui.chat.command").register()')
      child.stop()
    end
  end)
  child.start({ "--noplugin", "-u", "NONE", "-i", "NONE" })
  child.lua(
    [[
    local provider, agent = ...
    vim.opt.rtp:prepend(vim.fn.getcwd())
    if provider then
      local function copy(lines)
        if not vim.g.retry then error("private test error") end
        vim.g.copied = lines
      end
      local function paste() return { vim.g.copied, "v" } end
      vim.g.clipboard = { name = "test", copy = {["+"]=copy, ["*"]=copy}, paste = {["+"]=paste, ["*"]=paste} }
    else
      vim.g.loaded_clipboard_provider = 0
    end
    assert(require("louiselm").setup({ agents = { example = agent } }))
    vim.cmd.LouiselmChat()
    local session = require("louiselm.session").exit_verdict()[1].session
    assert(vim.wait(6000, function() return session:inspect().status == "ready" end, 5))
  ]],
    { provider, mock_definition() }
  )
  local function message()
    return child.api.nvim_exec2("LouiselmSessionId", { output = true }).output
  end
  MiniTest.expect.equality(child.fn.has("clipboard"), provider and 1 or 0)
  MiniTest.expect.equality(message(), "louiselm: copy session id manually: example/mock-session-1")
  if provider then
    child.g.retry = true
    MiniTest.expect.equality(message(), "louiselm: copied session id example/mock-session-1")
    MiniTest.expect.equality(child.fn.getreg("+"), "example/mock-session-1")
  end
end

T["command"]["copies and reports the current ACP session id"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local original_clipboard = nvim.fn.getreg("+")
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "prior-acp" })

  nvim.api.nvim_cmd({ cmd = "LouiselmSessionId", args = {} }, {})

  MiniTest.expect.equality(nvim.fn.getreg("+"), "codex/prior-acp")
  local fixture = nvim.fn.readfile("android/app/src/test/resources/session-list-v3.json")
  MiniTest.expect.equality(nvim.fn.getreg("+"), nvim.json.decode(table.concat(fixture, "\n")).sessions[1].session_id)
  MiniTest.expect.equality(notification, {
    message = "louiselm: copied session id codex/prior-acp",
    level = nvim.log.levels.INFO,
  })
  nvim.fn.setreg("+", original_clipboard)
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  Command.configure(nil)
  delete_chat_buffers()
end

T["command"]["copies the current OpenCode session id without an environment variable"] = function()
  Command.configure({ agents = { opencode = { provider = "test-service", command = "opencode", args = {} } } })
  local process, original_system = fake_process()
  local original_clipboard = nvim.fn.getreg("+")
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "ses-current" })

  nvim.api.nvim_cmd({ cmd = "LouiselmSessionId", args = {} }, {})

  MiniTest.expect.equality(nvim.fn.getreg("+"), "opencode/ses-current")
  nvim.fn.setreg("+", original_clipboard)
  rawset(nvim, "system", original_system)
  Command.configure(nil)
  delete_chat_buffers()
end

T["command"]["reports when no chat session is open for LouiselmToMarkdown"] = function()
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmToMarkdown", args = {} }, {})

  rawset(nvim, "notify", original_notify)
  expect_command_error(notification, "no chat session is open")
end

T["command"]["reports when no chat session is open for the context-picker commands"] = function()
  for _, name in ipairs({
    "LouiselmPickSkill",
    "LouiselmPickFile",
    "LouiselmMentionBuffer",
    "LouiselmSendSelection",
    "LouiselmDiagnostics",
    "LouiselmHandOff",
  }) do
    local original_notify = nvim.notify
    local notification
    rawset(nvim, "notify", function(message, level)
      notification = { message = message, level = level }
    end)
    Command.register()

    nvim.api.nvim_cmd({ cmd = name, args = {} }, {})

    rawset(nvim, "notify", original_notify)
    expect_command_error(notification, "no chat session is open")
  end
end

T["command"]["queues the source buffer as context through LouiselmMentionBuffer and sends it with the next prompt"] = function()
  local process, original_system = fake_process()
  assert(
    Louiselm.setup({ agents = { claude = { provider = "test-service", command = "claude-agent-acp", args = {} } } })
  )
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "mention-acp" })

  nvim.api.nvim_cmd({ cmd = "LouiselmMentionBuffer", args = {} }, {})
  local buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(buffer_contains(buffer, "[context: buffer:"), true)

  local prompt_line = nvim.api.nvim_buf_line_count(buffer) - 1
  local line = nvim.api.nvim_buf_get_lines(buffer, prompt_line, prompt_line + 1, false)[1]
  nvim.api.nvim_buf_set_lines(buffer, prompt_line, prompt_line + 1, false, { line .. "hello" })
  submit_buffer(buffer)
  assert(nvim.wait(6000, function()
    return #process.writes >= 3
  end, 10))
  local prompt = assert(Protocol.decode(process.writes[3]:sub(1, -2))).params.prompt

  rawset(nvim, "system", original_system)
  Command.configure(nil)

  MiniTest.expect.equality(prompt[1].text:find("buffer", 1, true) ~= nil, true)
  MiniTest.expect.equality(prompt[2], { type = "text", text = "hello" })
  delete_chat_buffers()
end

T["command"]["prompts for a path and exports the current session's transcript to a generated default"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_input = nvim.ui.input
  local input_prompt
  nvim.ui.input = function(options, callback)
    input_prompt = options.prompt
    callback("")
  end
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "acp-1" })

  nvim.api.nvim_cmd({ cmd = "LouiselmToMarkdown", args = {} }, {})
  assert(nvim.wait(1000, function()
    return notification ~= nil and notification.message:find("exported transcript", 1, true) ~= nil
  end))

  nvim.ui.input = original_input
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  Command.configure(nil)

  MiniTest.expect.equality(input_prompt, "louiselm markdown path (blank for default): ")
  MiniTest.expect.equality(notification ~= nil and notification.level, nvim.log.levels.INFO)
  local path = notification and notification.message:match("^louiselm: exported transcript to (.+)$")
  MiniTest.expect.equality(type(path), "string")
  MiniTest.expect.equality(nvim.fn.filereadable(path), 1)
  if type(path) == "string" then
    nvim.fn.delete(path)
  end
  delete_chat_buffers()
end

T["command"]["passes an explicit session id argument to LouiselmToMarkdown"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_input = nvim.ui.input
  nvim.ui.input = function(_, callback)
    callback("")
  end
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "acp-1" })

  nvim.api.nvim_cmd({ cmd = "LouiselmToMarkdown", args = { "does-not-exist" } }, {})

  nvim.ui.input = original_input
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  Command.configure(nil)

  expect_command_error(notification, "session is not attached")
  delete_chat_buffers()
end

T["command"]["rejects an unknown session id without prompting for a path"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_input = nvim.ui.input
  -- The sibling test above stubs vim.ui.input to invoke its callback at once,
  -- so it cannot see whether the prompt was opened before the session id was
  -- rejected. Counting calls is the whole point of this test (louiselm-euj).
  local input_calls = 0
  nvim.ui.input = function(_, callback)
    input_calls = input_calls + 1
    callback("")
  end
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "acp-1" })

  nvim.api.nvim_cmd({ cmd = "LouiselmToMarkdown", args = { "does-not-exist" } }, {})

  nvim.ui.input = original_input
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  Command.configure(nil)

  -- Buffers are dropped before asserting: this spec has no post_case hook, so
  -- a failed expectation would otherwise abort the test with its chat buffer
  -- still open and cascade "Buffer with this name already exists" into every
  -- later case (louiselm-f0n2).
  delete_chat_buffers()

  MiniTest.expect.equality(input_calls, 0)
  expect_command_error(notification, "session is not attached")
end

T["command"]["still prompts for a path when an explicit session id is attached"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_input = nvim.ui.input
  local input_calls = 0
  nvim.ui.input = function(_, callback)
    input_calls = input_calls + 1
    callback("")
  end
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "acp-1" })

  -- Views are keyed by the session's own state.id, not by the ACP sessionId
  -- echoed above, and the chat buffer is named "louiselm://<state.id>" -- so
  -- read the id back rather than hardcoding an internal one.
  local session_id = nvim.api.nvim_buf_get_name(nvim.api.nvim_get_current_buf()):match("^louiselm://(.+)$")

  nvim.api.nvim_cmd({ cmd = "LouiselmToMarkdown", args = { session_id } }, {})
  assert(nvim.wait(1000, function()
    return notification ~= nil and notification.message:find("exported transcript", 1, true) ~= nil
  end))

  nvim.ui.input = original_input
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  Command.configure(nil)

  local path = notification and notification.message:match("^louiselm: exported transcript to (.+)$")
  if type(path) == "string" then
    nvim.fn.delete(path)
  end
  delete_chat_buffers()

  MiniTest.expect.equality(input_calls, 1)
  MiniTest.expect.equality(type(path), "string")
end

T["command"]["manual init configures current logged agents"] = function()
  local original_add = nvim.pack.add
  local original_setup = Louiselm.setup
  local original_api_key = nvim.env.DEEPSEEK_API_KEY
  local configured
  nvim.pack.add = function() end
  rawset(Louiselm, "setup", function(config)
    configured = config
    return true
  end)
  nvim.env.DEEPSEEK_API_KEY = "test-key"
  local ok, error_message = pcall(dofile, "manual_init.lua")
  nvim.pack.add = original_add
  rawset(Louiselm, "setup", original_setup)
  restore_environment("DEEPSEEK_API_KEY", original_api_key)

  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(error_message, nil)
  MiniTest.expect.equality(configured, {
    agents = {
      claude = {
        provider = "Anthropic",
        command = "acp-proxy",
        args = { "--", "claude-agent-acp" },
        version = { command = "claude-agent-acp", args = { "--version" } },
      },
      deepseek = {
        provider = "DeepSeek",
        command = "acp-llm-adapter",
        args = { "serve", "--backend", "deepseek" },
        env = { ACP_LOG = "1", LLM_API_KEY = "test-key" },
        version = { command = "acp-llm-adapter", args = { "--version" } },
      },
    },
  })
end

T["command"]["quickstart installs LouiseLM and configures Codex"] = function()
  local original_add = nvim.pack.add
  local original_setup = Louiselm.setup
  local added
  local configured
  nvim.pack.add = function(spec, options)
    added = { spec = spec, options = options }
  end
  rawset(Louiselm, "setup", function(config)
    configured = config
    return true
  end)
  MiniTest.finally(function()
    nvim.pack.add = original_add
    rawset(Louiselm, "setup", original_setup)
  end)

  local ok, error_message = pcall(dofile, project_root .. "/examples/quickstart.lua")

  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(error_message, nil)
  MiniTest.expect.equality(added, {
    spec = {
      {
        src = "https://github.com/euri10/louiselm.git",
        name = "louiselm.nvim",
      },
    },
    options = { confirm = false },
  })
  MiniTest.expect.equality(configured, { agents = { codex = { provider = "OpenAI", command = "codex-acp" } } })
end

T["command"]["register is repeatable"] = function()
  local registered = Command.register()
  MiniTest.expect.equality(registered, true)
  MiniTest.expect.equality(has_chat_command(), true)
end

T["command"]["warns and stops when no Agent is configured"] = function()
  local original_api_key = nvim.env.DEEPSEEK_API_KEY
  local original_command = nvim.env.LOUISELM_AGENT_COMMAND
  nvim.env.DEEPSEEK_API_KEY = "test-key"
  nvim.env.LOUISELM_AGENT_COMMAND = "custom-acp-agent"
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)
  local original_input = nvim.ui.input
  local input_calls = 0
  nvim.ui.input = function()
    input_calls = input_calls + 1
  end

  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  nvim.api.nvim_cmd({ cmd = "LouiselmResume", args = {} }, {})
  nvim.api.nvim_cmd({ cmd = "LouiselmInline", args = {} }, {})

  nvim.ui.input = original_input
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  restore_environment("DEEPSEEK_API_KEY", original_api_key)
  restore_environment("LOUISELM_AGENT_COMMAND", original_command)

  MiniTest.expect.equality(process.command, nil)
  MiniTest.expect.equality(input_calls, 0)
  MiniTest.expect.equality(notifications, {
    {
      message = "louiselm: no Agent configured. See :help louiselm.setup() and :checkhealth louiselm",
      level = nvim.log.levels.WARN,
    },
    {
      message = "louiselm: no Agent configured. See :help louiselm.setup() and :checkhealth louiselm",
      level = nvim.log.levels.WARN,
    },
    {
      message = "louiselm: no Agent configured. See :help louiselm.setup() and :checkhealth louiselm",
      level = nvim.log.levels.WARN,
    },
  })
end

T["command"]["launches a configured named agent"] = function()
  Command.configure({
    agents = {
      claude = {
        provider = "test-service",
        command = "claude-agent-acp",
        args = { "--test" },
        env = { TOKEN = "secret" },
      },
    },
  })
  local process, original_system = fake_process()

  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})

  rawset(nvim, "system", original_system)
  Command.configure(nil)

  MiniTest.expect.equality(process.command, { "claude-agent-acp", "--test" })
  local handle = process.options.env.LOUISELM_SESSION_HANDLE
  assert(handle:match("^[0-9a-f]+$") and #handle == 32)
  MiniTest.expect.equality(
    process.options.env,
    { TOKEN = "secret", LOUISELM_SESSION_HANDLE = handle, LOUISELM_AGENT_NAME = "claude" }
  )
  delete_chat_buffers()
end

T["command"]["uses the configuration published by setup"] = function()
  assert(Louiselm.setup({
    agents = { claude = { provider = "test-service", command = "configured-agent" } },
    skills = { paths = {} },
  }))
  local process, original_system = fake_process()

  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})

  rawset(nvim, "system", original_system)
  Command.configure(nil)

  MiniTest.expect.equality(process.command, { "configured-agent" })
  delete_chat_buffers()
end

T["command"]["does not block a native session when local picker discovery lacks lyaml"] = function()
  local skill_root = nvim.fn.tempname()
  local skill_dir = nvim.fs.joinpath(skill_root, "local-skill")
  assert(nvim.fn.mkdir(skill_dir, "p") == 1)
  assert(
    nvim.fn.writefile(
      { "---", "name: local-skill", "description: Local skill", "---" },
      nvim.fs.joinpath(skill_dir, "SKILL.md")
    ) == 0
  )
  assert(Louiselm.setup({
    agents = { claude = { provider = "test-service", command = "configured-agent" } },
    skills = { paths = { skill_root }, policy = "native" },
  }))
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  local loaded = package.loaded.lyaml
  local preload = package.preload.lyaml
  package.loaded.lyaml = nil
  rawset(package.preload, "lyaml", function()
    error("forced missing lyaml")
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})

  package.loaded.lyaml = loaded
  rawset(package.preload, "lyaml", preload)
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  Command.configure(nil)
  nvim.fn.delete(skill_root, "rf")
  MiniTest.expect.equality(process.command, { "configured-agent" })
  MiniTest.expect.equality(notification, nil)
  delete_chat_buffers()
end

T["command"]["rejects setup transitions without disposing a live Session"] = function()
  assert(Louiselm.setup({ agents = { agent = { provider = "test-service", command = "configured-agent" } } }))
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  rawset(nvim, "notify", function() end)
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "retained-acp" })
  local before = Session.exit_verdict()
  local ok, report = Louiselm.setup({ attention = { enabled = true } })
  local after = Session.exit_verdict()
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  Command.configure(nil)
  delete_chat_buffers()
  MiniTest.expect.equality(ok, false)
  MiniTest.expect.equality(assert(report).text:find("live Sessions retain their configuration", 1, true) ~= nil, true)
  MiniTest.expect.equality(#before, 1)
  MiniTest.expect.equality(#after, 1)
  MiniTest.expect.equality(before[1].session, after[1].session)
end

T["command"]["keeps chat available while reporting unavailable skill injection"] = function()
  local skill_root = nvim.fn.tempname()
  local skill_dir = nvim.fs.joinpath(skill_root, "local-skill")
  assert(nvim.fn.mkdir(skill_dir, "p") == 1)
  assert(
    nvim.fn.writefile(
      { "---", "name: local-skill", "description: Local skill", "---" },
      nvim.fs.joinpath(skill_dir, "SKILL.md")
    ) == 0
  )
  assert(Louiselm.setup({
    agents = { claude = { provider = "test-service", command = "configured-agent" } },
    skills = { paths = { skill_root }, policy = "inject" },
  }))
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  local loaded = package.loaded.lyaml
  local preload = package.preload.lyaml
  package.loaded.lyaml = nil
  rawset(package.preload, "lyaml", function()
    error("module 'lyaml' not found", 0)
  end)
  Command.register()
  local process, original_system = fake_process()

  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "skills-unavailable-acp" })

  package.loaded.lyaml = loaded
  rawset(package.preload, "lyaml", preload)
  rawset(nvim, "notify", original_notify)
  rawset(nvim, "system", original_system)
  Command.configure(nil)
  nvim.fn.delete(skill_root, "rf")
  MiniTest.expect.equality(notification, {
    message = "louiselm: skill injection is unavailable: Neovim cannot load lyaml; run :checkhealth louiselm",
    level = nvim.log.levels.WARN,
  })
  delete_chat_buffers()
end

T["command"]["resume discovers the current workspace and bang discovers all without creating a session"] = function()
  Command.configure({ agents = { codex = { provider = "test-service", command = "codex-agent", args = {} } } })
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local notifications = 0
  rawset(nvim, "notify", function()
    notifications = notifications + 1
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmResume", args = {} }, {})
  respond(process, 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  local current_request = assert(Protocol.decode(process.writes[2]:sub(1, -2)))
  MiniTest.expect.equality(current_request.method, "session/list")
  MiniTest.expect.equality(current_request.params, { cwd = nvim.fn.getcwd() })
  respond(process, 2, { sessions = {} })
  -- Discovery completion is scheduled; a second click while it is pending is ignored.
  assert(nvim.wait(1000, function()
    return notifications == 1
  end, 1))

  nvim.api.nvim_cmd({ cmd = "LouiselmResume", args = {}, bang = true }, {})
  respond(process, 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  MiniTest.expect.equality(process.writes[4]:find('"params":{}', 1, true) ~= nil, true)
  local all_request = assert(Protocol.decode(process.writes[4]:sub(1, -2)))
  MiniTest.expect.equality(all_request.method, "session/list")
  MiniTest.expect.equality(all_request.params, {})
  respond(process, 2, { sessions = {} })
  MiniTest.expect.equality(
    nvim.wait(100, function()
      return notifications == 2
    end, 1),
    true
  )

  for _, write in ipairs(process.writes) do
    local message = assert(Protocol.decode(write:sub(1, -2)))
    MiniTest.expect.equality(message.method == "session/new", false)
  end
  for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
    MiniTest.expect.equality(nvim.api.nvim_buf_get_name(buffer):match("^louiselm://"), nil)
  end

  rawset(nvim, "system", original_system)
  rawset(nvim, "notify", original_notify)
  Command.configure(nil)
  delete_chat_buffers()
end

T["command"]["schedules real ACP discovery before notifying the UI"] = function()
  Command.configure({ agents = { mock = mock_definition() } })
  local original_notify = nvim.notify
  local notification
  rawset(nvim, "notify", function(message)
    notification = { message = message, fast = nvim.in_fast_event() }
  end)
  Command.register()

  nvim.api.nvim_cmd({ cmd = "LouiselmResume", args = {} }, {})
  local completed = nvim.wait(3000, function()
    return notification ~= nil
  end, 10)

  rawset(nvim, "notify", original_notify)
  Command.configure(nil)
  MiniTest.expect.equality(completed, true)
  MiniTest.expect.equality(notification, { message = "louiselm: no recoverable sessions found", fast = false })
  delete_chat_buffers()
end

T["command"]["warns without blocking chat creation when a configured agent trails its latest-version check"] = function()
  local definition = mock_definition()
  definition.latest = { command = "npm", args = { "view", "mock-acp", "version" } }
  Command.configure({ agents = { mock = definition } })

  local original_system = nvim.system
  local original_executable = nvim.fn.executable
  local calls = {}
  rawset(nvim, "system", function(command, options, on_exit)
    local entry = { command = command, options = options, on_exit = on_exit }
    calls[#calls + 1] = entry
    entry.handle = {
      write = function() end,
      kill = function() end,
      is_closing = function()
        return false
      end,
    }
    return entry.handle
  end)
  rawset(nvim.fn, "executable", function()
    return 1
  end)

  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)

  Command.register()
  local buffer_before = nvim.api.nvim_get_current_buf()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  local buffer_after = nvim.api.nvim_get_current_buf()

  -- The chat buffer opens synchronously; the staleness checks below are
  -- still pending vim.system calls at this point, proving they cannot have
  -- delayed chat creation.
  MiniTest.expect.equality(buffer_after ~= buffer_before, true)

  local version_call, latest_call
  for _, entry in ipairs(calls) do
    if entry.command[1] == "npm" then
      latest_call = entry
    elseif entry.command[#entry.command] == "--version" then
      version_call = entry
    end
  end
  assert(version_call ~= nil, "expected a --version health check to have been spawned")
  assert(latest_call ~= nil, "expected the configured latest-version check to have been spawned")

  latest_call.on_exit({ code = 0, signal = 0, stdout = "9.9.9\n", stderr = "" })
  MiniTest.expect.equality(notifications, {})
  version_call.on_exit({ code = 0, signal = 0, stdout = "mock-acp 1.0.0\n", stderr = "" })

  rawset(nvim, "system", original_system)
  rawset(nvim.fn, "executable", original_executable)
  rawset(nvim, "notify", original_notify)
  Command.configure(nil)

  MiniTest.expect.equality(notifications, {
    {
      message = "louiselm: mock is outdated (mock-acp 1.0.0 installed, 9.9.9 upstream)\n  No upgrade instructions configured. Check this agent's installation instructions before updating.",
      level = nvim.log.levels.WARN,
    },
  })
  delete_chat_buffers()
end

T["command"]["ignores a stale health result after a newer chat check starts"] = function()
  local definition = mock_definition()
  definition.latest = { command = "npm", args = { "view", "mock-acp", "version" } }
  Command.configure({ agents = { mock = definition } })

  local original_system = nvim.system
  local calls = {}
  rawset(nvim, "system", function(command, options, on_exit)
    local entry = { command = command, options = options, on_exit = on_exit }
    calls[#calls + 1] = entry
    entry.handle = {
      write = function() end,
      kill = function() end,
      is_closing = function()
        return false
      end,
    }
    return entry.handle
  end)
  local original_executable = nvim.fn.executable
  rawset(nvim.fn, "executable", function()
    return 1
  end)
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)

  local function health_calls(start)
    local version_call, latest_call
    for index = start, #calls do
      local entry = calls[index]
      if entry.command[1] == "npm" then
        latest_call = entry
      elseif entry.command[#entry.command] == "--version" then
        version_call = entry
      end
    end
    return assert(version_call), assert(latest_call)
  end

  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  local first_version, first_latest = health_calls(1)
  Session.dispose_all()
  delete_chat_buffers()

  local second_start = #calls + 1
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  local second_version, second_latest = health_calls(second_start)

  second_latest.on_exit({ code = 0, signal = 0, stdout = "1.7.0\n", stderr = "" })
  second_version.on_exit({ code = 0, signal = 0, stdout = "mock-acp 1.7.0\n", stderr = "" })
  first_latest.on_exit({ code = 0, signal = 0, stdout = "1.7.0\n", stderr = "" })
  first_version.on_exit({ code = 0, signal = 0, stdout = "mock-acp 1.6.2\n", stderr = "" })

  rawset(nvim, "system", original_system)
  rawset(nvim.fn, "executable", original_executable)
  rawset(nvim, "notify", original_notify)
  Command.configure(nil)

  MiniTest.expect.equality(notifications, {})
end

T["command"]["refreshes upgrade checks when reopening chat or creating another Session"] = function()
  local Agent = require("louiselm.agent")
  local original_check, original_notify, original_select = Agent.check, nvim.notify, nvim.ui.select
  local _, original_system = fake_process()
  local callbacks, notifications = {}, {}
  MiniTest.finally(function()
    rawset(Agent, "check", original_check)
    rawset(nvim, "notify", original_notify)
    rawset(nvim.ui, "select", original_select)
    rawset(nvim, "system", original_system)
    Session.dispose_all()
    Command.configure(nil)
    delete_chat_buffers()
  end)
  rawset(Agent, "check", function(_, callback)
    callbacks[#callbacks + 1] = callback
  end)
  rawset(nvim, "notify", function(message)
    notifications[#notifications + 1] = message
  end)
  rawset(nvim.ui, "select", function(items, _, callback)
    callback(items[1], 1)
  end)
  local definition = mock_definition()
  definition.latest = { command = "npm", args = { "view", "mock-acp", "version" } }
  definition.upgrade = "Prepare, verify, then promote the managed runtime."
  Command.configure({ agents = { mock = definition } })
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat" }, {})
  callbacks[1]({ ok = true, command = definition.command, available = true, outdated = false })
  MiniTest.expect.equality(notifications, {})

  nvim.api.nvim_cmd({ cmd = "LouiselmChat" }, {})
  MiniTest.expect.equality(#callbacks, 2)
  callbacks[2]({
    ok = true,
    command = definition.command,
    available = true,
    version = "1.13.1",
    latest_version = "2.1.0",
    outdated = true,
  })
  MiniTest.expect.equality(notifications, {
    "louiselm: mock is outdated (1.13.1 installed, 2.1.0 upstream)\n  Manual update: Prepare, verify, then promote the managed runtime.",
  })
  nvim.api.nvim_cmd({ cmd = "LouiselmSessionNew" }, {})
  MiniTest.expect.equality(#callbacks, 3)
  callbacks[3]({ ok = true, available = true, version = "1.13.1", latest_error = "private stderr\nUpgrade: unsafe" })
  MiniTest.expect.equality(#notifications, 2)
  MiniTest.expect.equality(notifications[2], "louiselm: could not check mock: latest-version command failed")
end

T["command"]["separates failed probes from upgrades and excludes unchecked and current Agents"] = function()
  local function agent(version, latest, target)
    return {
      provider = "test-service",
      command = "/bin/sh",
      args = { "-c", version },
      latest = latest and { command = "/bin/sh", args = { "-c", latest } },
      upgrade = { "update", target or "unsafe" },
    }
  end
  local current = "echo 2.0.0"
  local failure = "echo private-diagnostic >&2; exit 137"
  local missing_version = agent(current, current)
  missing_version.version = { command = nvim.fn.tempname(), args = {} }
  local missing_latest = agent(current, current)
  missing_latest.latest = { command = nvim.fn.tempname(), args = {} }
  local agents = {
    ahead = agent("echo 2.0.1", "echo 1.9.9"),
    alpha = agent("echo 1.0.0", current, "first"),
    beta = agent("echo 1.1.0", current, "second"),
    current = agent(current, current),
    disabled = agent(failure),
    empty = agent(current, "exit 0"),
    installed = agent("exit 0", current),
    killed = agent(failure, current),
    missing_latest = missing_latest,
    missing_version = missing_version,
    partial = agent("echo private-output; " .. failure, current),
    unknown = agent("echo nightly", current),
    unreadable = agent(current, "echo private-output"),
    upstream = agent(current, failure),
  }

  -- Observe the real notification in a fresh editor, independent of other
  -- specs' notification handlers. Cancel the picker without starting an Agent.
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(child.stop)
  child.start({ "--noplugin", "-u", "tests/minimal_init.lua" })
  local message = child.lua(
    [[
    assert(require("louiselm.ui.chat.command").configure({ agents = ... }))
    vim.api.nvim_feedkeys("0\r", "t", false)
    vim.api.nvim_cmd({ cmd = "LouiselmChat" }, {})
    local output
    assert(vim.wait(5000, function()
      output = vim.api.nvim_exec2("messages", { output = true }).output
      return output:find("louiselm: alpha is outdated", 1, true) ~= nil
    end, 5), output)
    return output
  ]],
    { agents }
  )
  MiniTest.expect.equality(
    message,
    table.concat({
      "louiselm: alpha is outdated (1.0.0 installed, 2.0.0 upstream)",
      "  Upgrade: 'update' 'first'",
      "louiselm: beta is outdated (1.1.0 installed, 2.0.0 upstream)",
      "  Upgrade: 'update' 'second'",
      "louiselm: could not check empty: latest-version command returned no output",
      "louiselm: could not check installed: version command returned no output",
      "louiselm: could not check killed: version command failed (exit 137)",
      "louiselm: could not check missing_latest: latest-version executable not found on PATH",
      "louiselm: could not check missing_version: version executable not found on PATH",
      "louiselm: could not check partial: version command failed (exit 137)",
      "louiselm: cannot compare versions for unknown",
      "louiselm: cannot compare versions for unreadable",
      "louiselm: could not check upstream: latest-version command failed",
      "Upgrade all: 'update' 'first' && 'update' 'second'",
    }, "\n")
  )
end

T["command"]["groups upgrade guidance after async checks in either completion order"] = function()
  local Agent = require("louiselm.agent")
  local original_check, original_notify = Agent.check, nvim.notify
  local original_select = nvim.ui.select
  rawset(nvim.ui, "select", function(items, _, callback)
    callback(items[1], 1)
  end)
  local _, original_system = fake_process()
  local callbacks, notifications = {}, {}
  local spawn_failure = false
  rawset(Agent, "check", function(definition, callback)
    if spawn_failure and definition.command == "beta" then
      return nil, "process spawn failed: private argv"
    end
    callbacks[definition.command] = callback
  end)
  rawset(nvim, "notify", function(message)
    notifications[#notifications + 1] = { message = message, fast = nvim.in_fast_event() }
  end)
  local ok, err = pcall(function()
    for _, scenario in ipairs({
      "forward",
      "reverse",
      "single",
      "current",
      "missing",
      "manual",
      "failed",
      "spawn_failure",
      "unchecked_spawn_failure",
      "disposed",
      "queued_disposal",
    }) do
      callbacks, notifications = {}, {}
      spawn_failure = scenario == "spawn_failure" or scenario == "unchecked_spawn_failure"
      local manual = "Local checkout: /work/agent\nUpdate and rebuild it; global npm upgrades do not affect this copy."
      Command.configure({
        agents = {
          alpha = {
            provider = "test-service",
            command = "alpha",
            args = {},
            upgrade = { "npm", "install", "-g", "alpha@latest" },
          },
          beta = {
            provider = "test-service",
            command = "beta",
            args = {},
            latest = scenario == "spawn_failure" and { command = "check-beta", args = {} } or nil,
            upgrade = scenario == "manual" and manual
              or (scenario ~= "missing" and { "/path with spaces/updater", "a'b;$(no)" } or nil),
          },
        },
      })
      Command.register()
      nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
      MiniTest.expect.equality(notifications, {})
      local first, second = "alpha", "beta"
      if scenario == "reverse" or spawn_failure then
        first, second = second, first
      end
      local function complete(name)
        if callbacks[name] == nil then
          return
        end
        callbacks[name]({
          ok = scenario ~= "failed" or name ~= "beta",
          outdated = scenario ~= "current" and (name == "alpha" or (scenario ~= "single" and scenario ~= "failed")),
          version = "1.0.0",
          latest_version = "2.0.0",
        })
      end
      complete(first)
      MiniTest.expect.equality(notifications, {})
      local timer = assert(nvim.uv.new_timer())
      local finished = false
      timer:start(0, 0, function()
        timer:close()
        -- Queue disposal first, then let the final result queue publication.
        if scenario == "queued_disposal" then
          nvim.schedule(function()
            Command.register()
          end)
        end
        complete(second)
        finished = true
      end)
      if scenario == "disposed" then
        Command.register()
      end
      assert(nvim.wait(1000, function()
        return finished
      end, 1))
      nvim.wait(10, function()
        return false
      end, 1)
      if scenario == "current" or scenario == "disposed" or scenario == "queued_disposal" then
        MiniTest.expect.equality(notifications, {})
      else
        local message =
          "louiselm: alpha is outdated (1.0.0 installed, 2.0.0 upstream)\n  Upgrade: 'npm' 'install' '-g' 'alpha@latest'"
        if scenario == "spawn_failure" then
          message = message .. "\nlouiselm: could not check beta: could not start version check"
        elseif scenario ~= "single" and scenario ~= "failed" and not spawn_failure then
          message = message .. "\nlouiselm: beta is outdated (1.0.0 installed, 2.0.0 upstream)\n  "
          if scenario == "manual" then
            message = message
              .. "Manual update: Local checkout: /work/agent\n  Update and rebuild it; global npm upgrades do not affect this copy."
          elseif scenario == "missing" then
            message = message
              .. "No upgrade instructions configured. Check this agent's installation instructions before updating."
          else
            message = message .. "Upgrade: '/path with spaces/updater' 'a'\\''b;$(no)'"
          end
          if scenario ~= "missing" and scenario ~= "manual" then
            message = message
              .. "\nUpgrade all: 'npm' 'install' '-g' 'alpha@latest' && '/path with spaces/updater' 'a'\\''b;$(no)'"
          end
        end
        MiniTest.expect.equality(notifications, { { message = message, fast = false } })
      end
      Session.dispose_all()
      delete_chat_buffers()
    end
  end)
  rawset(Agent, "check", original_check)
  rawset(nvim, "system", original_system)
  rawset(nvim, "notify", original_notify)
  rawset(nvim.ui, "select", original_select)
  Command.configure(nil)
  assert(ok, err)
end

T["command"]["new workspaces never receive the first chat's automatic context"] = function()
  local cwd = nvim.fn.getcwd()
  local root = nvim.fn.tempname()
  local process, original_system = fake_process()
  MiniTest.finally(function()
    Command.configure(nil)
    rawset(nvim, "system", original_system)
    nvim.fn.chdir(cwd)
    nvim.fn.delete(root, "rf")
  end)
  for _, name in ipairs({ "alpha", "beta" }) do
    local dir = nvim.fs.joinpath(root, name, ".skills", name)
    assert(nvim.fn.mkdir(dir, "p") == 1)
    assert(nvim.fn.writefile({ "---", "name: " .. name, "description: Local", "---" }, dir .. "/SKILL.md") == 0)
    assert(nvim.fn.writefile({ "# Contract" }, root .. "/" .. name .. "/AGENTS.md") == 0)
  end
  assert(nvim.fn.mkdir(root .. "/empty") == 1)
  assert(Louiselm.setup({
    agents = { mock = { provider = "test-service", command = "mock-agent" } },
    skills = { paths = { ".skills" }, policy = "inject" },
    context = { instructions_file = "AGENTS.md" },
  }))
  local function start(name, command)
    nvim.cmd.cd(root .. "/" .. name)
    nvim.cmd(command)
    respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
    local request = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
    MiniTest.expect.equality(request.method, "session/new")
    MiniTest.expect.equality(request.params.cwd, root .. "/" .. name)
    respond(process, 2, { sessionId = name })
  end
  local function send()
    local before = #process.writes
    local buffer = nvim.api.nvim_get_current_buf()
    local line = nvim.api.nvim_buf_get_lines(buffer, -2, -1, false)[1]
    nvim.api.nvim_buf_set_lines(buffer, -2, -1, false, { line .. "hello" })
    submit_buffer(buffer)
    assert(nvim.wait(6000, function()
      return #process.writes > before
    end, 10))
    local request = assert(Protocol.decode(process.writes[before + 1]:sub(1, -2)))
    MiniTest.expect.equality(request.method, "session/prompt")
    return request.params.prompt
  end
  start("alpha", "LouiselmChat")
  start("beta", "LouiselmSessionNew")
  local beta = send()
  start("empty", "LouiselmSessionNew")
  local empty = send()
  Command.winbar_click(1, 1, "l", "")
  nvim.cmd.cd(root .. "/beta")
  local alpha = send()
  local function check(prompt, name, other)
    MiniTest.expect.equality(nvim.json.encode(prompt):find(other, 1, true), nil)
    MiniTest.expect.equality(#prompt, 3)
    MiniTest.expect.equality(nvim.fn.count(prompt[1].text, "<name>" .. name .. "</name>"), 1)
    local workspace = root .. "/" .. name
    MiniTest.expect.equality(nvim.fn.count(prompt[1].text, workspace .. "/.skills/" .. name .. "/SKILL.md"), 1)
    MiniTest.expect.equality(prompt[2].uri, "file://" .. workspace .. "/AGENTS.md")
    MiniTest.expect.equality(prompt[3].text, "hello")
  end
  check(beta, "beta", "alpha")
  check(alpha, "alpha", "beta")
  MiniTest.expect.equality(empty, { { type = "text", text = "hello" } })
end

T["command"]["injects the hidden bounded catalog through the normal chat path"] = function()
  local skill_root = nvim.fn.tempname()
  local source_root = nvim.fs.joinpath(skill_root, "source")
  local generated_root = nvim.fs.joinpath(skill_root, "generated")
  local function write_linked_skill(name, description, metadata)
    local source_dir = nvim.fs.joinpath(source_root, name)
    local generated_dir = nvim.fs.joinpath(generated_root, name)
    assert(nvim.fn.mkdir(source_dir, "p") == 1)
    assert(nvim.fn.mkdir(generated_dir, "p") == 1)
    local lines = { "---", "name: " .. name, "description: " .. description }
    nvim.list_extend(lines, metadata or {})
    lines[#lines + 1] = "---"
    local source = nvim.fs.joinpath(source_dir, "SKILL.md")
    assert(nvim.fn.writefile(lines, source) == 0)
    assert(nvim.uv.fs_symlink(source, nvim.fs.joinpath(generated_dir, "SKILL.md")))
  end
  write_linked_skill("alpha-skill", "First skill")
  write_linked_skill("beta-skill", "Second skill", { "triggers:", "  - beta" })

  local process, original_system = fake_process()
  assert(Louiselm.setup({
    agents = { claude = { provider = "test-service", command = "claude-agent-acp", args = {} } },
    skills = { paths = { generated_root }, policy = "inject" },
  }))
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "skills-acp" })

  local buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(buffer_contains(buffer, "skill-index"), false)
  MiniTest.expect.equality(buffer_contains(buffer, "available_skills"), false)
  nvim.api.nvim_buf_set_lines(buffer, 5, 6, false, { "> list skills" })
  submit_buffer(buffer)
  assert(nvim.wait(6000, function()
    return #process.writes >= 3
  end, 10))
  local prompt = assert(Protocol.decode(process.writes[3]:sub(1, -2))).params.prompt
  local index = prompt[1].text

  rawset(nvim, "system", original_system)
  Command.configure(nil)

  MiniTest.expect.equality(process.command, { "claude-agent-acp" })
  MiniTest.expect.equality(#index <= 8000, true)
  MiniTest.expect.equality(index:find("<name>alpha-skill</name>", 1, true) ~= nil, true)
  MiniTest.expect.equality(index:find("<name>beta-skill</name>", 1, true) ~= nil, true)
  delete_chat_buffers()
  nvim.fn.delete(skill_root, "rf")
end

T["command"]["attaches a project instructions resource_link on a new session through the normal chat path"] = function()
  local project = nvim.fn.tempname()
  assert(nvim.fn.mkdir(project, "p") == 1)
  local instructions_path = nvim.fs.joinpath(project, "AGENTS.md")
  assert(nvim.fn.writefile({ "# Contract" }, instructions_path) == 0)
  local original_cwd = nvim.fn.getcwd()
  nvim.fn.chdir(project)

  local process, original_system = fake_process()
  assert(Louiselm.setup({
    agents = { claude = { provider = "test-service", command = "claude-agent-acp", args = {} } },
    context = { instructions_file = "AGENTS.md" },
  }))
  Command.register()
  nvim.api.nvim_cmd({ cmd = "LouiselmChat", args = {} }, {})
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "instructions-acp" })

  local buffer = nvim.api.nvim_get_current_buf()
  local prompt_line = nvim.api.nvim_buf_line_count(buffer) - 1
  nvim.api.nvim_buf_set_lines(buffer, prompt_line, prompt_line + 1, false, { "> [context: AGENTS.md] hello" })
  submit_buffer(buffer)
  assert(nvim.wait(6000, function()
    return #process.writes >= 3
  end, 10))
  local prompt = assert(Protocol.decode(process.writes[3]:sub(1, -2))).params.prompt

  rawset(nvim, "system", original_system)
  Command.configure(nil)
  nvim.fn.chdir(original_cwd)

  MiniTest.expect.equality(process.command, { "claude-agent-acp" })
  MiniTest.expect.equality(prompt, {
    { type = "resource_link", uri = "file://" .. instructions_path, name = "AGENTS.md" },
    { type = "text", text = "hello" },
  })
  delete_chat_buffers()
  nvim.fn.delete(project, "rf")
end

T["command"]["inline permission controls"] =
  MiniTest.new_set({ parametrize = { { "allow" }, { "deny", 2000 }, { "dismiss" }, { "cancel" } } })

T["command"]["explains an upstream safety request in a bypass Session before offering choices"] = function()
  -- Captured frame/order: proxy/sessions/85539299-3199-44e3-b221-6eaa94054b7f/log.jsonl,
  -- 2026-11-23 06:16:02.777Z tool_call_update then 06:16:02.793Z request_permission.
  -- The command is a display-only substitute; the original request touched secrets.
  local process, original_system = fake_process()
  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "old" })
  nvim.api.nvim_set_current_buf(buffer)
  MiniTest.finally(function()
    Command.register()
    Command.configure(nil)
    rawset(nvim, "system", original_system)
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end)
  assert(Command.configure({ agents = { mock = { provider = "test-service", command = "mock-agent" } } }))
  Command.register()
  nvim.api.nvim_feedkeys(":LouiselmInline\rrewrite\r", "xt", false)
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, {
    sessionId = "inline-acp",
    configOptions = {
      {
        id = "mode",
        name = "Mode",
        category = "mode",
        type = "select",
        currentValue = "bypassPermissions",
        options = { { value = "bypassPermissions", name = "Bypass Permissions" } },
      },
    },
  })
  local session = Session.exit_verdict()[1].session
  wait_for_prompt(process, session)
  local command = 'rm -f "$scratch"/*.json'
  local reason = 'Reason: Dangerous rm operation on possibly-empty variable path.\nUse "${scratch:?}"/*.json.'
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    if not timer:is_closing() then
      timer:close()
    end
  end)
  timer:start(0, 0, function()
    process.options.stdout(nil, assert(Protocol.encode(assert(Protocol.notification("session/update", {
      sessionId = "inline-acp",
      update = { sessionUpdate = "tool_call_update", toolCallId = "tool", rawInput = { command = command } },
    })))) .. "\n")
    process.options.stdout(nil, assert(Protocol.encode(assert(Protocol.request(9, "session/request_permission", {
      sessionId = "inline-acp",
      toolCall = { toolCallId = "tool", title = command, rawInput = { command = command } },
      options = {
        { optionId = "allow-once", name = "Yes", kind = "allow_once" },
        { optionId = "reject", name = "No", kind = "reject_once" },
      },
      _meta = {
        jetbrains = {
          air = {
            version = 1,
            permission = {
              version = 1,
              title = command,
              description = reason,
            },
          },
        },
      },
    })))) .. "\n")
  end)
  assert(nvim.wait(1000, function()
    return session:inspect().status == "waiting_permission" and current_decision_title() ~= ""
  end, 1))
  local text = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  MiniTest.expect.equality(text:find("Agent requested approval", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("Mode: Bypass Permissions", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find(reason, 1, true) ~= nil, true)
  MiniTest.expect.equality(session:inspect().config_options[1].current_value, "bypassPermissions")
  local function permission_responses()
    local responses = {}
    for _, encoded in ipairs(process.writes) do
      local message = assert(Protocol.decode(encoded:sub(1, -2)))
      if message.id == 9 then
        responses[#responses + 1] = message.result
      end
    end
    return responses
  end
  MiniTest.expect.equality(permission_responses(), {})
  decision_mapping("q")()
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, -1, false), { "No", "Yes", "View request details" })
  nvim.api.nvim_win_set_cursor(0, { 3, 0 })
  decision_mapping("<CR>")()
  MiniTest.expect.equality(table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"), text)
  decision_mapping("<Esc>")()
  MiniTest.expect.equality(permission_responses(), {})
  nvim.api.nvim_win_set_cursor(0, { 2, 0 })
  decision_mapping("<CR>")()
  MiniTest.expect.equality(permission_responses(), { { outcome = { outcome = "selected", optionId = "allow-once" } } })
end

T["command"]["inline permission controls"]["answer the request without an open Chat"] = function(
  choice,
  sqlite_delay_ms
)
  local process, original_system = fake_process(sqlite_delay_ms)
  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "old" })
  nvim.api.nvim_set_current_buf(buffer)
  MiniTest.finally(function()
    Command.register()
    Command.configure(nil)
    rawset(nvim, "system", original_system)
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end)
  assert(Command.configure({ agents = { mock = { provider = "test-service", command = "mock-agent" } } }))
  Command.register()
  nvim.api.nvim_feedkeys(":LouiselmInline\rrewrite\r", "xt", false)
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "inline-acp" })
  local session = Session.exit_verdict()[1].session
  wait_for_prompt(process, session)
  MiniTest.expect.equality(process.sqlite_delayed, sqlite_delay_ms ~= nil and true or nil)
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    if not timer:is_closing() then
      timer:close()
    end
  end)
  timer:start(0, 0, function()
    process.options.stdout(nil, assert(Protocol.encode(assert(Protocol.request(9, "session/request_permission", {
      sessionId = "inline-acp",
      toolCall = { toolCallId = "tool", kind = "execute", title = "Test command" },
      options = {
        { optionId = "allow", kind = "allow_once" },
        { optionId = "deny", kind = "reject_once" },
      },
    })))) .. "\n")
  end)
  assert(
    nvim.wait(1000, function()
      return current_decision_title():find("louiselm permission", 1, true) ~= nil
    end, 1),
    "inline did not present its permission request"
  )
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  if choice == "cancel" then
    nvim.cmd.LouiselmCancel()
  elseif choice == "dismiss" then
    decision_mapping("<Esc>")()
  else
    MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, 2, false), { "reject_once", "allow_once" })
    nvim.api.nvim_win_set_cursor(0, { choice == "deny" and 1 or 2, 0 })
    decision_mapping("<CR>")()
  end
  local outcomes, cancels = {}, 0
  for _, encoded in ipairs(process.writes) do
    local message = assert(Protocol.decode(encoded:sub(1, -2)))
    if message.id == 9 then
      outcomes[#outcomes + 1] = message.result.outcome
    elseif message.method == "session/cancel" then
      cancels = cancels + 1
    end
  end
  MiniTest.expect.equality(outcomes, {
    (choice == "cancel" or choice == "dismiss") and { outcome = "cancelled" }
      or { outcome = "selected", optionId = choice },
  })
  MiniTest.expect.equality(cancels, choice == "cancel" and 1 or 0)
  respond(process, 3, { stopReason = choice == "cancel" and "cancelled" or "end_turn" })
  assert(nvim.wait(1000, function()
    return session:inspect().status == "ready"
  end, 1))
end

T["command"]["inline cancellation followed by immediate disposal"] =
  MiniTest.new_set({ parametrize = { { true }, { false } } })
T["command"]["inline cancellation followed by immediate disposal"]["reports no stale response error"] = function(
  presented
)
  local process, original_system = fake_process()
  local original_notify = nvim.notify
  local errors = {}
  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "old" })
  nvim.api.nvim_set_current_buf(buffer)
  MiniTest.finally(function()
    Command.register()
    Command.configure(nil)
    rawset(nvim, "system", original_system)
    rawset(nvim, "notify", original_notify)
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end)
  assert(Command.configure({ agents = { mock = { provider = "test-service", command = "mock-agent" } } }))
  Command.register()
  nvim.api.nvim_feedkeys(":LouiselmInline\rrewrite\r", "xt", false)
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "inline-acp" })
  local session = Session.exit_verdict()[1].session
  wait_for_prompt(process, session)
  process.options.stdout(nil, assert(Protocol.encode(assert(Protocol.request(9, "session/request_permission", {
    sessionId = "inline-acp",
    toolCall = { toolCallId = "tool", kind = "execute", title = "Test command" },
    options = { { optionId = "deny", kind = "reject_once" } },
  })))) .. "\n")
  if presented then
    assert(nvim.wait(1000, function()
      return current_decision_title():find("louiselm permission", 1, true) ~= nil
    end, 1))
  end
  rawset(nvim, "notify", function(message, level)
    if level == nvim.log.levels.ERROR then
      errors[#errors + 1] = message
    end
  end)

  nvim.cmd.LouiselmCancel()
  -- Re-registration disposes the owner before its scheduled permission_cancelled event runs.
  Command.register()
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  assert(nvim.wait(1000, function()
    return drained
  end, 1))
  local outcomes = {}
  for _, encoded in ipairs(process.writes) do
    local message = assert(Protocol.decode(encoded:sub(1, -2)))
    if message.id == 9 then
      outcomes[#outcomes + 1] = message.result.outcome
    end
  end
  MiniTest.expect.equality(outcomes, { { outcome = "cancelled" } })
  MiniTest.expect.equality(errors, {})
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
end

T["command"]["inline and Chat share permission ownership while cancellation follows focus"] = function()
  local chat_process, original_system = fake_process()
  local source = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_lines(source, 0, -1, false, { "source" })
  nvim.api.nvim_set_current_buf(source)
  MiniTest.finally(function()
    Command.register()
    Command.configure(nil)
    rawset(nvim, "system", original_system)
    if nvim.api.nvim_buf_is_valid(source) then
      nvim.api.nvim_buf_delete(source, { force = true })
    end
  end)
  assert(Command.configure({ agents = { mock = { provider = "test-service", command = "mock-agent" } } }))
  Command.register()
  nvim.cmd.LouiselmChat()
  respond(chat_process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(chat_process, 2, { sessionId = "chat-acp" })
  local chat_buffer = nvim.api.nvim_get_current_buf()
  local chat_session = Session.exit_verdict()[1].session
  assert(chat_session:prompt("chat work"))
  local inline_process = fake_process()
  nvim.api.nvim_set_current_buf(source)
  nvim.api.nvim_feedkeys(":LouiselmInline\rrewrite\r", "xt", false)
  respond(inline_process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(inline_process, 2, { sessionId = "inline-acp" })
  local inline_session
  for _, verdict in ipairs(Session.exit_verdict()) do
    if verdict.session ~= chat_session then
      inline_session = verdict.session
    end
  end
  assert(inline_session ~= nil)
  wait_for_prompt(chat_process, chat_session)
  wait_for_prompt(inline_process, inline_session)
  local host_window = nvim.api.nvim_get_current_win()
  local function permission(process, acp_id, request_id)
    process.options.stdout(
      nil,
      assert(Protocol.encode(assert(Protocol.request(request_id, "session/request_permission", {
        sessionId = acp_id,
        toolCall = { toolCallId = "tool", kind = "execute", title = acp_id },
        options = { { optionId = "allow", kind = "allow_once" }, { optionId = "deny", kind = "reject_once" } },
      })))) .. "\n"
    )
  end
  permission(chat_process, "chat-acp", 9)
  permission(inline_process, "inline-acp", 10)
  assert(nvim.wait(1000, function()
    return current_decision_title():find("inline-acp", 1, true) ~= nil
      and inline_session:inspect().status == "waiting_permission"
  end, 1))
  local stale_inline_choice = decision_mapping("<CR>")
  nvim.api.nvim_set_current_win(host_window)
  nvim.api.nvim_set_current_buf(chat_buffer)
  assert(nvim.wait(1000, function()
    return current_decision_title():find("chat-acp", 1, true) ~= nil
  end, 1))
  stale_inline_choice()
  MiniTest.expect.equality(inline_session:inspect().status, "waiting_permission")
  nvim.cmd.LouiselmCancel()
  assert(nvim.wait(1000, function()
    return chat_session:inspect().status == "cancelling"
  end, 1))
  MiniTest.expect.equality(inline_session:inspect().status, "waiting_permission")
  nvim.api.nvim_set_current_win(host_window)
  nvim.api.nvim_set_current_buf(source)
  assert(nvim.wait(1000, function()
    return current_decision_title():find("inline-acp", 1, true) ~= nil
  end, 1))
  nvim.cmd.LouiselmCancel()
  MiniTest.expect.equality(inline_session:inspect().status, "cancelling")
  stale_inline_choice()
  for _, process in ipairs({ chat_process, inline_process }) do
    local cancellations, responses = 0, {}
    for _, encoded in ipairs(process.writes) do
      local message = assert(Protocol.decode(encoded:sub(1, -2)))
      if message.method == "session/cancel" then
        cancellations = cancellations + 1
      elseif message.result ~= nil and (message.id == 9 or message.id == 10) then
        responses[#responses + 1] = message.result.outcome
      end
    end
    MiniTest.expect.equality(cancellations, 1)
    MiniTest.expect.equality(responses, { { outcome = "cancelled" } })
    respond(process, 3, { stopReason = "cancelled" })
  end
end

T["command"]["inline process permission flow"] = MiniTest.new_set({
  parametrize = { { "allow" }, { "reject" }, { "cancel" }, { "no_request" } },
})

T["command"]["inline process permission flow"]["uses native controls with the mock ACP peer"] = function(action)
  local cwd = nvim.fn.getcwd()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local path = nvim.fs.joinpath(root, "mock.txt")
  assert(nvim.fn.writefile({ "old" }, path) == 0)
  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "old" })
  nvim.api.nvim_set_current_buf(buffer)
  local definition = mock_definition()
  nvim.list_extend(definition.args, { "--cmd", "lua vim.opt.rtp:prepend(" .. string.format("%q", project_root) .. ")" })
  definition.env = {
    LOUISELM_MOCK_MODE = action == "no_request" and "static" or "permission",
    LOUISELM_MOCK_RESPONSE = "replacement",
  }
  MiniTest.finally(function()
    Command.register()
    Command.configure(nil)
    nvim.api.nvim_cmd({ cmd = "lcd", args = { cwd } }, {})
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
    nvim.fn.delete(root, "rf")
  end)
  nvim.api.nvim_cmd({ cmd = "lcd", args = { root } }, {})
  assert(Command.configure({ agents = { mock = definition } }))
  Command.register()
  local function submit(previous)
    nvim.api.nvim_feedkeys("ggV" .. nvim.keycode("<Esc>"), "nx!", false)
    nvim.api.nvim_feedkeys(":LouiselmInline\rrewrite\r", "xt", false)
    local session
    for _, row in ipairs(Session.exit_verdict()) do
      if row.session ~= previous then
        session = row.session
        break
      end
    end
    assert(session, "inline command did not start a new Session")
    -- Startup and the 5s SQLite admission happen before the mock can reply.
    local dispatched = false
    local unsubscribe = session:on(function(event)
      if event.type == "prompt_dispatched" then
        dispatched = true
      end
    end)
    local sent = nvim.wait(6000, function()
      return dispatched
    end, 5)
    unsubscribe()
    assert(sent, "inline prompt did not dispatch, Session status " .. session:inspect().status)
    return session
  end

  local session = submit()
  if action ~= "no_request" then
    assert(
      nvim.wait(2000, function()
        return nvim.api.nvim_get_option_value("filetype", { buf = 0 }) == "diff"
          and current_decision_title():find("Review proposed edit", 1, true) ~= nil
      end, 1),
      "mock permission did not open a usable diff review"
    )
    MiniTest.expect.equality(session:inspect().status, "waiting_permission")
    if action == "cancel" then
      nvim.cmd.LouiselmCancel()
    else
      nvim.api.nvim_feedkeys(action == "allow" and "a" or "d", "xt!", false)
    end
  end
  assert(nvim.wait(2000, function()
    return session:inspect().current_turn == 1
      and session:inspect().status == "ready"
      and nvim.api.nvim_get_current_buf() == buffer
      and (action == "cancel" or nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "replacement")
  end, 1))
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), {
    action == "cancel" and "old" or "replacement",
  })
  if action == "no_request" then
    local second = nvim.fs.joinpath(root, "second")
    assert(nvim.fn.mkdir(second) == 1)
    nvim.api.nvim_cmd({ cmd = "lcd", args = { second } }, {})
    local next_session = submit(session)
    assert(nvim.wait(3000, function()
      local state = next_session:inspect()
      return state.current_turn == 1 and state.status == "ready"
    end, 5))
    MiniTest.expect.equality(next_session:inspect().working_dir, second)
  end
  -- The scripted peer acknowledges the decision; it never applies the proposed edit.
  MiniTest.expect.equality(nvim.fn.readfile(path), { "old" })
end

return T
