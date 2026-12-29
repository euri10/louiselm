local MiniTest = require("mini.test")
local Protocol = require("louiselm.acp.protocol")
local Permission = require("louiselm.permission")
local Session = require("louiselm.session")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local function fake_processes(git_status)
  local processes = {}
  local original_system = nvim.system
  MiniTest.finally(function()
    rawset(nvim, "system", original_system)
  end)
  rawset(nvim, "system", function(command, options, on_exit)
    if command[1] == "sqlite3" then
      return original_system(command, options, on_exit)
    end
    local process = {
      command = command,
      options = options,
      on_exit = on_exit,
      writes = {},
      closed = false,
    }
    process.handle = {
      write = function(_, data)
        process.writes[#process.writes + 1] = data
      end,
      kill = function()
        process.closed = true
      end,
      is_closing = function()
        return process.closed
      end,
    }
    if command[1] == "git" then
      local timer = assert(nvim.uv.new_timer())
      timer:start(0, 0, function()
        timer:close()
        if git_status and command[4] == "status" then
          on_exit({ code = 0, stdout = git_status })
        else
          on_exit({ code = 128, stdout = "" })
        end
      end)
    end
    processes[#processes + 1] = process
    return process.handle
  end)
  return processes, original_system
end

local function restore_processes(original_system)
  rawset(nvim, "system", original_system)
end

-- Each API owns its recorder through cleanup, including failed expectations.
-- A pending writer from a previous case must never reject this case's prompt.
local function wait_ready(session)
  assert(
    nvim.wait(6000, function()
      return session:inspect().status == "ready"
    end, 10),
    "Session did not become ready"
  )
end

local function new_api(definitions, debug_level, options)
  local directory = options and options.usage_directory or nvim.fn.tempname()
  options = nvim.tbl_extend("force", options or {}, { usage_directory = directory })
  local api, err = Session.new(definitions, debug_level, options)
  if api then
    MiniTest.finally(function()
      local disposed, disposal_error
      assert(api:dispose(function(ok, err)
        disposed, disposal_error = ok, err
      end))
      assert(
        nvim.wait(6000, function()
          return disposed ~= nil
        end, 10),
        "API fixture Disposal did not finish"
      )
      assert(disposed, disposal_error)
      local settled, failure = false, nil
      api:flush_recording(function(recording_error)
        settled, failure = true, recording_error
      end)
      assert(
        nvim.wait(6000, function()
          return settled
        end, 10),
        "API fixture recording cleanup did not finish"
      )
      assert(failure == nil, failure and failure.message)
      nvim.fn.delete(directory, "rf")
    end)
  end
  return api, err
end

local function fake_clock()
  local now = 0
  local timers = {}
  return function(delay_ms, callback)
    timers[#timers + 1] = { at = now + delay_ms, callback = callback }
  end, function(elapsed_ms)
    local target = now + elapsed_ms
    while true do
      table.sort(timers, function(a, b)
        return a.at < b.at
      end)
      local timer = timers[1]
      if timer == nil or timer.at > target then
        break
      end
      table.remove(timers, 1)
      now = timer.at
      timer.callback()
    end
    now = target
  end
end

-- Existing lifecycle assertions start after durable admission. The recording
-- specs separately exercise preparing, write errors and cancellation before send.
local function submit(session, ...)
  local id, err = session:prompt(...)
  if id then
    assert(nvim.wait(6000, function()
      return session:inspect().status ~= "preparing"
    end, 10))
    local recording_error = session:inspect().recording_error
    assert(recording_error == nil, recording_error and recording_error.message)
  end
  return id, err
end

local function respond(process, id, result)
  -- ACP ids exist only after asynchronous admission; answer the wire request.
  if type(id) == "string" and id:match("^%x+$") and #id == 32 then
    for index = #process.writes, 1, -1 do
      local request = assert(Protocol.decode(process.writes[index]:sub(1, -2)))
      if request.method == "session/prompt" then
        id = request.id
        break
      end
    end
  end
  local message = Protocol.response(id, result)
  local encoded = assert(Protocol.encode(message))
  process.options.stdout(nil, encoded .. "\n")
end

local function respond_error(process, id, rpc_error)
  local encoded = assert(Protocol.encode({ jsonrpc = "2.0", id = id, error = rpc_error }))
  process.options.stdout(nil, encoded .. "\n")
end

local function notification(process, method, params)
  local message = assert(Protocol.notification(method, params))
  local encoded = assert(Protocol.encode(message))
  process.options.stdout(nil, encoded .. "\n")
end

local LIMITS_META_KEY = "io.github.euri10.louiselm"
local LIMITS_READ_METHOD = "_io.github.euri10.louiselm/account_limits/read"
local LIMITS_UPDATED_METHOD = "_io.github.euri10.louiselm/account_limits/updated"

local function limits_capabilities()
  return {
    _meta = {
      [LIMITS_META_KEY] = {
        accountLimits = {
          version = 1,
          readMethod = LIMITS_READ_METHOD,
          updatedMethod = LIMITS_UPDATED_METHOD,
        },
      },
    },
  }
end

local function permission_request(process, acp_session_id, id, options, tool)
  local message = {
    jsonrpc = "2.0",
    id = id,
    method = "session/request_permission",
    params = { sessionId = acp_session_id, options = options, toolCall = tool },
  }
  process.options.stdout(nil, assert(Protocol.encode(message)) .. "\n")
end

-- Fail only the targeted peer reply. Leave cancellation, close and EOF writable.
local function fail_permission_write(process, id)
  local attempts = {}
  local write = process.handle.write
  process.handle.write = function(handle, data)
    if data then
      local message = assert(Protocol.decode(data:sub(1, -2)))
      if message.method == nil and message.id == id then
        attempts[#attempts + 1] = message
        error("permission write failed", 0)
      end
    end
    return write(handle, data)
  end
  return attempts
end

---@return { id: string|number, outcome: unknown }[] outcomes One entry per permission response written to the agent.
local function permission_outcomes(process)
  local outcomes = {}
  for _, write in ipairs(process.writes) do
    local message = assert(Protocol.decode(write:sub(1, -2)))
    if type(message.result) == "table" and type(message.result.outcome) == "table" then
      outcomes[#outcomes + 1] = { id = message.id, outcome = message.result.outcome.outcome }
    end
  end
  return outcomes
end

local function start_ready_session(api, processes, name, cwd, agent_capabilities)
  local ready
  local session = assert(api:create_session(name, { cwd = cwd }, function(value, err)
    ready = { session = value, error = err }
  end))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = agent_capabilities or {} })
  -- Assert only what this helper is about. Session metadata rides in `_meta`
  -- and belongs to the tests that are actually about it.
  local params = assert(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params)
  MiniTest.expect.equality(params.cwd, cwd)
  MiniTest.expect.equality(params.mcpServers, {})
  respond(process, 2, { sessionId = name .. "-acp" })
  MiniTest.expect.equality(ready.error, nil)
  MiniTest.expect.equality(ready.session, session)
  return session, process
end

-- Codex ACP 2.18.0 src/__tests__/scenarios/data/air/{command-output-stdin,
-- history-replay,command-failed}.jsonl, session-1. Replacement and combined
-- exit captured in memory on f516dc8bd66d617a, 01a2b45b-e92d-7e41-b940-2745cd828a9c.
-- Interleaving, malformed frames, controls and sizes below are synthetic.
local function terminal_tool(process, session_id, id)
  return function(status, text, code, replacement, terminal_id)
    local meta = {}
    local data = { sessionUpdate = "tool_call_update", toolCallId = id, _meta = meta, status = status }
    if status == "in_progress" or status == "replay" then
      data.sessionUpdate, data.title = "tool_call", "shell " .. id
      data.status = status == "replay" and "completed" or status
      data.content = { { type = "terminal", terminalId = id } }
      meta.terminal_info = { terminal_id = id, cwd = "/tmp" }
    elseif text == false then
      meta.terminal_input = { terminal_id = id, data = "private-input" }
    elseif text ~= nil then
      meta.terminal_output_delta = { terminal_id = terminal_id or id, data = text }
    end
    if code then
      meta.terminal_exit = { terminal_id = id, exit_code = code, signal = nvim.NIL }
    end
    if replacement then
      data.content = { { type = "content", content = { type = "text", text = replacement } } }
    end
    notification(process, "session/update", { sessionId = session_id, update = data })
  end
end

T["terminal output"] = MiniTest.new_set()

T["terminal output"]["Agent opt-in preserves failure reporting without terminal execution"] = function()
  local processes = fake_processes()
  for _, enabled in ipairs({ false, true }) do
    local api = assert(new_api({ test = { provider = "test", command = "agent", terminal_output = enabled } }))
    local _, process = start_ready_session(api, processes, "test", "/tmp")
    local caps = assert(Protocol.decode(process.writes[1]:sub(1, -2))).params.clientCapabilities
    MiniTest.expect.equality(caps._meta.terminal_output_delta, enabled or nil)
    MiniTest.expect.equality(caps.terminal, false)
    MiniTest.expect.equality(caps._meta.jetbrains.air.capabilities, { "sessionFailure" })
  end
end

T["terminal output"]["concurrent and replayed exits appear once in the transcript and Chat inspector"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ test = { provider = "test", command = "agent", terminal_output = true } }))
  local session, process = start_ready_session(api, processes, "test", "/tmp")
  local chat =
    assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false, markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local finishes = 0
  session:on(function(event)
    if event.type == "tool_call_finished" then
      finishes = finishes + 1
    end
  end)
  local a, b = terminal_tool(process, "test-acp", "a"), terminal_tool(process, "test-acp", "b")
  local c, d = terminal_tool(process, "test-acp", "c"), terminal_tool(process, "test-acp", "d")
  a("in_progress")
  b("in_progress")
  a(nil, "last")
  b(nil, "first")
  b(nil, false)
  b(nil, "ignored", nil, nil, "a")
  b(nil, 99)
  b(nil, "second")
  a("completed", nil, 0, "early\nerror\nlast")
  b("failed", nil, 7)
  c("replay")
  c(nil, "replayed", 0)
  d("in_progress")
  d("failed", "immediate", 2)
  assert(nvim.wait(2000, function()
    return table.concat(nvim.api.nvim_buf_get_lines(assert(chat:buffer()), 0, -1, false)):find("shell d", 1, true)
      ~= nil
  end))
  local entries = session.transcript:snapshot()
  MiniTest.expect.equality(#entries, 4)
  MiniTest.expect.equality(finishes, 4)
  for i, words in ipairs({ { "early", "error", "last" }, { "firstsecond" }, { "replayed" }, { "immediate" } }) do
    local entry = entries[i]
    MiniTest.expect.equality(entry.tool_result.exit_code, ({ 0, 7, 0, 2 })[i])
    local buffer = assert(chat:buffer())
    local row = assert(nvim.fn.bufwinid(buffer))
    nvim.api.nvim_set_current_win(row)
    local found = 0
    for line, value in ipairs(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
      if value:find("shell " .. entry.id, 1, true) then
        found = found + 1
        if entry.id == "b" then
          assert(value:find("Failed · Exit 7", 1, true))
        end
        nvim.api.nvim_win_set_cursor(row, { line, 0 })
      end
      assert(not value:find(words[1], 1, true))
    end
    MiniTest.expect.equality(found, 1)
    assert(chat:inspect_tool())
    local inspector = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    for _, rendered in ipairs({ nvim.inspect(entry.raw), inspector }) do
      assert(not rendered:find("private-input") and not rendered:find("ignored"))
      for _, word in ipairs(words) do
        local _, count = rendered:gsub(word, "")
        MiniTest.expect.equality(count, 1)
      end
    end
    nvim.api.nvim_win_close(0, true)
  end
end

T["terminal output"]["bounded, isolated streams keep longer or equal text and ignore late cancellation data"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ test = { provider = "test", command = "agent", terminal_output = true } }))
  local session, p = start_ready_session(api, processes, "test", "/tmp")
  local other, q = start_ready_session(api, processes, "test", "/tmp")
  local a, b = terminal_tool(p, "test-acp", "same"), terminal_tool(q, "test-acp", "same")
  a("in_progress")
  b("in_progress")
  a(nil, "ab")
  terminal_tool(p, "foreign", "same")(nil, "ignored")
  b(nil, "ab")
  a(nil, "cd")
  b("completed", nil, 0, "xx")
  a("completed", nil, 0, "界界")
  local function output(owner, id)
    return owner.transcript.finished_tool_calls[id].raw.content[1].content.text
  end
  MiniTest.expect.equality(output(session, "same"), "abcd")
  MiniTest.expect.equality(output(other, "same"), "ab")
  local large = terminal_tool(p, "test-acp", "large")
  large("in_progress")
  large(nil, "a\027[31m\000\r\n")
  for _ = 1, 200 do
    large(nil, "x")
  end
  large("completed", string.rep("界", 30000), 0)
  local text = output(session, "large")
  assert(#text < 66000 and text:find("truncated") and not text:find("[%z\027\r]"))
  assert(nvim.str_utfindex(text, "utf-16") > 200)
  local request = assert(submit(session, "cancel"))
  local late = terminal_tool(p, "test-acp", "late")
  late("in_progress")
  late(nil, "before")
  assert(session:cancel())
  respond(p, request, { stopReason = "cancelled" })
  late(nil, "after")
  MiniTest.expect.equality(session:inspect().activity, nil)
  local entry = session.transcript.finished_tool_calls.late
  MiniTest.expect.equality(entry.raw.status, "cancelled")
  assert(not nvim.inspect(entry.raw):find("after"))
end

T["terminal output"]["Session cap is independent and applies to full replacements too"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ test = { provider = "test", command = "agent", terminal_output = true } }))
  local session, p = start_ready_session(api, processes, "test", "/tmp")
  local other, q = start_ready_session(api, processes, "test", "/tmp")
  for i = 1, 65 do
    local tool = terminal_tool(p, "test-acp", tostring(i))
    tool("in_progress")
    tool("completed", nil, 0, string.rep("x", 65536))
  end
  local last = terminal_tool(q, "test-acp", "65")
  last("in_progress")
  last("completed", "visible", 0)
  local entries = session.transcript:snapshot()
  MiniTest.expect.equality(#entries[64].raw.content[1].content.text, 65536)
  MiniTest.expect.equality(entries[65].raw.content[1].content.text, "\n[output truncated]")
  MiniTest.expect.equality(other.transcript:snapshot()[1].raw.content[1].content.text, "visible")
end

T["delegated processes"] = MiniTest.new_set()

local function shared_api()
  return assert(new_api({
    agent = { provider = "test", command = "agent", share_delegated_process = true },
    other = { provider = "test", command = "agent", share_delegated_process = true },
  }))
end

local function initialize_shared(process)
  respond(
    process,
    1,
    { protocolVersion = 1, agentCapabilities = { sessionCapabilities = { close = nvim.empty_dict() } } }
  )
end

-- sessionCapabilities.close, session/close and {} reply as observed in the
-- Codex trace cited by tests/mock/shared_delegation.py. Timing is synthetic.
for _, mode in ipairs({ "confirmed", "unsupported", "overlap", "silent", "shared" }) do
  T["delegated processes"]["waits for the owned peer to exit on last close: " .. mode] = function()
    local peer = mode == "overlap" and "unsupported" or mode
    local ledger = nvim.fn.tempname()
    MiniTest.finally(function()
      nvim.fn.delete(ledger)
    end)
    local api = assert(new_api({
      mock = {
        provider = "test",
        command = "python3",
        args = { nvim.fn.getcwd() .. "/tests/acp/close_peer.py", peer, ledger },
        share_delegated_process = mode == "shared",
      },
    }))
    local function load_peer(id)
      local session = assert(api:load_session("mock", id, { delegated = mode == "shared", cwd = nvim.fn.getcwd() }))
      wait_ready(session)
      return session
    end
    local session = load_peer("first")
    local client = assert(session.client)
    if mode == "shared" then
      local sibling = load_peer("sibling")
      assert(sibling.client == client)
      assert(session:dispose())
      assert(nvim.wait(3000, function()
        return session:inspect().status == "disposed"
      end))
      MiniTest.expect.equality(nvim.fn.readfile(ledger)[4], "session/close first")
      MiniTest.expect.equality(sibling:inspect().status, "ready")
      assert(client:is_open())
    end
    local completed = {}
    local function done(ok, err)
      completed[#completed + 1] = { ok = ok, err = err, exited = client.transport.exited, fast = nvim.in_fast_event() }
    end
    if mode == "overlap" then
      assert(session:dispose())
      MiniTest.expect.equality(api:list_sessions(), {})
    end
    if mode == "silent" then
      assert(session:dispose(nil, done))
    else
      assert(api:dispose(done))
    end
    local timer
    if mode == "confirmed" or mode == "silent" then
      timer = assert(client.pending[3].timer)
    end
    assert(
      nvim.wait(5500, function()
        return #completed > 0
      end),
      "shutdown did not settle"
    )
    if mode ~= "shared" then
      local expected = { "initialize", "session/load first" }
      if peer ~= "unsupported" then
        expected[3] = "session/close first"
      end
      MiniTest.expect.equality(nvim.fn.readfile(ledger), expected)
    end
    local err = mode == "silent" and "timed out waiting for ACP session/close" or nil
    MiniTest.expect.equality(completed, { { ok = err == nil, err = err, exited = true, fast = false } })
    MiniTest.expect.equality(next(client.pending), nil)
    assert(not timer or timer:is_closing())
    MiniTest.expect.equality(client.transport.close_timer, nil)
    MiniTest.expect.equality(next(session.owner.stopping), nil)
  end
end

for _, outcome in ipairs({ "confirmed", "timeout", "refused", "write failed" }) do
  T["delegated processes"]["dedicated close settles once and cannot affect a restart: " .. outcome] = function()
    local processes = fake_processes()
    local schedule, advance = fake_clock()
    local api = shared_api()
    local session = assert(api:create_session("agent", { schedule = schedule }))
    local process = processes[1]
    initialize_shared(process)
    respond(process, 2, { sessionId = "first" })
    wait_ready(session)
    if outcome == "write failed" then
      process.handle.write = function(_, data)
        if data then
          error("private write error")
        end
      end
    end
    local completed = {}
    local function done(ok, err)
      completed[#completed + 1] = { ok, err }
    end
    local started, failure = session:dispose(nil, done)
    if outcome == "write failed" then
      MiniTest.expect.equality({ started, failure }, { false, "could not send ACP session/close" })
    else
      assert(started, failure)
      assert(session:dispose())
      MiniTest.expect.equality(session:inspect().status, "disposing")
      MiniTest.expect.equality(process.closed, false)
      MiniTest.expect.equality(#process.writes, 3)
      local request = assert(Protocol.decode(process.writes[3]:sub(1, -2)))
      MiniTest.expect.equality({ request.method, request.params }, { "session/close", { sessionId = "first" } })
    end
    local next_session, replacement = start_ready_session(api, processes, "agent", "/tmp/project")
    if outcome == "confirmed" then
      respond(process, 3, nvim.empty_dict())
    elseif outcome == "refused" then
      respond_error(process, 3, { code = -32000, message = "private refusal" })
    end
    advance(2000)
    assert(nvim.wait(1000, function()
      return #completed == 1
    end))
    respond(process, 3, nvim.empty_dict())
    advance(5000)
    local errors = {
      timeout = "timed out waiting for ACP session/close",
      refused = "Agent did not confirm ACP session/close",
      ["write failed"] = "could not send ACP session/close",
    }
    MiniTest.expect.equality(completed, { { outcome == "confirmed", errors[outcome] } })
    MiniTest.expect.equality(next(assert(session.client).pending), nil)
    MiniTest.expect.equality(
      { process.closed, replacement.closed, next_session:inspect().status },
      { true, false, "ready" }
    )
  end
end

T["delegated processes"]["require explicit delegation, same owner, Agent, workspace and launch policy"] = function()
  local processes = fake_processes()
  local api = shared_api()
  local worker = { delegated = true, cwd = "/one" }
  local invalid = { delegated = "yes" }
  assert(not api:create_session("agent", invalid))
  assert(api:create_session("agent", worker))
  assert(api:create_session("agent", worker))
  MiniTest.expect.equality(#processes, 1)
  assert(shared_api():create_session("agent", worker))
  assert(api:create_session("other", worker))
  for _, extra in ipairs({
    { delegated = false },
    { cwd = "/two" },
    { cwd = "." },
    { cwd = "." },
    { env = { EXTRA = "1" } },
    { disable_mcp = true },
    { permission_policy = Permission.policy() },
  }) do
    assert(api:create_session("agent", nvim.tbl_extend("force", worker, extra)))
  end
  MiniTest.expect.equality(#processes, 10)
end

T["delegated processes"]["unsupported close fails every waiter before session creation"] = function()
  local processes = fake_processes()
  local api, errors = shared_api(), {}
  for _ = 1, 2 do
    assert(api:create_session("agent", { delegated = true }, function(_, err)
      errors[#errors + 1] = err
    end))
  end
  respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = {} })
  MiniTest.expect.equality(#errors, 2)
  assert(errors[1]:find("session/close", 1, true))
  MiniTest.expect.equality(#processes[1].writes, 1)
  assert(processes[1].closed)
end

T["delegated processes"]["disposing during startup closes the late Session and fences acknowledgement"] = function()
  local processes = fake_processes()
  local api = shared_api()
  local first = assert(api:create_session("agent", { delegated = true }))
  local second = assert(api:create_session("agent", { delegated = true }))
  local process = processes[1]
  initialize_shared(process)
  local completed = 0
  assert(first:dispose(nil, function(ok, err)
    assert(ok, err)
    completed = completed + 1
  end))
  MiniTest.expect.equality(first:inspect().status, "disposing")
  respond(process, 2, { sessionId = "late" })
  respond(process, 3, { sessionId = "live" })
  local close = assert(Protocol.decode(process.writes[4]:sub(1, -2)))
  MiniTest.expect.equality(close.method, "session/close")
  MiniTest.expect.equality(close.params.sessionId, "late")
  MiniTest.expect.equality(first:inspect().status, "disposing")
  respond(process, close.id, nvim.empty_dict())
  assert(nvim.wait(1000, function()
    return completed == 1
  end))
  MiniTest.expect.equality(first:inspect().status, "disposed")
  MiniTest.expect.equality(second:inspect().status, "ready")
  assert(not process.closed)
  assert(second:dispose())
  assert(process.closed)
end

local function worker_pair()
  local processes = fake_processes()
  local schedule, advance = fake_clock()
  local api = shared_api()
  local a = assert(api:create_session("agent", { delegated = true, schedule = schedule }))
  local b = assert(api:create_session("agent", { delegated = true, schedule = schedule }))
  initialize_shared(processes[1])
  respond(processes[1], 2, { sessionId = "a" })
  respond(processes[1], 3, { sessionId = "b" })
  return api, processes, a, b, advance
end

-- Silent hold mock in louiselm-onwi6. Use the same order with a controlled
-- clock. Activity while the picker is open and the shared worker are synthetic.
local function stop_chat(api, session)
  local chat =
    assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false, markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local function shows(text)
    local lines = nvim.api.nvim_buf_get_lines(assert(chat:buffer()), 0, -1, false)
    return table.concat(lines, "\n"):find(text, 1, true) ~= nil
  end
  assert(submit(session, "read"))
  assert(nvim.wait(1000, function()
    return shows("> read")
  end))
  chat.views[session:inspect().id].renderer:replace_prompt("keep draft")
  return chat, shows
end

T["Stop"] = MiniTest.new_set()
T["Stop"]["old timers cannot offer recovery on a different Stop or after Disposal"] = function()
  local _, processes, a, b, advance = worker_pair()
  local process = processes[1]
  local first = assert(submit(a, "first"))
  assert(a:stop(first))
  advance(4000)
  respond(process, 4, { stopReason = "cancelled" })
  assert(submit(a, "second"))
  assert(a:cancel())
  advance(1000)
  MiniTest.expect.equality(a:inspect().stop_recovery, nil)
  notification(process, "session/update", {
    sessionId = "a",
    update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "working" } },
  })
  advance(4000)
  MiniTest.expect.equality(a:inspect().stop_recovery, nil)
  advance(5000)
  assert(a:inspect().stop_recovery, "no recovery after a quiet interval")
  assert(submit(b, "sibling"))
  assert(b:cancel())
  assert(b:dispose())
  advance(10000)
  MiniTest.expect.equality(b:inspect().stop_recovery, nil)
  MiniTest.expect.equality(a:inspect().stop_recovery.siblings, {})
end

T["Stop"]["silence only offers a choice after Stop and a late answer withdraws it"] = function()
  local api, processes, a, _, advance = worker_pair()
  local process = processes[1]
  local chat, shows = stop_chat(api, a)
  advance(720000)
  MiniTest.expect.equality({ a:inspect().status, a:inspect().stop_recovery }, { "prompting" })
  assert(chat:cancel())
  local writes = #process.writes
  advance(4999)
  MiniTest.expect.equality(a:inspect().stop_recovery, nil)
  advance(1)
  assert(
    nvim.wait(1000, function()
      return shows(":LouiselmCancel")
    end),
    "missing recovery action after Stop"
  )
  for _, choice in ipairs({ "1", "0" }) do
    nvim.api.nvim_feedkeys(choice .. "\r", "nt", false)
    assert(chat:cancel())
    MiniTest.expect.equality({ a:inspect().status, process.closed, #process.writes }, { "cancelling", false, writes })
    assert(shows("> keep draft"))
  end
  -- The native selector pumps scheduled events. A late chunk invalidates
  -- the choice even though the same Session is still cancelling.
  nvim.schedule(function()
    notification(process, "session/update", {
      sessionId = "a",
      update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "late" } },
    })
    nvim.api.nvim_input("2\r")
  end)
  assert(chat:cancel())
  MiniTest.expect.equality({ a:inspect().status, a:inspect().stop_recovery }, { "cancelling" })
  assert(nvim.wait(1000, function()
    return shows("late") and not shows(":LouiselmCancel")
  end))
  advance(5000)
  assert(a:inspect().stop_recovery)
  respond(process, 4, { stopReason = "cancelled" })
  advance(720000)
  assert(nvim.wait(1000, function()
    return shows("status=ready") and not shows(":LouiselmCancel")
  end))
  MiniTest.expect.equality({ process.closed, #process.writes, a:inspect().stop_recovery }, { false, writes })
end

for _, shared in ipairs({ false, true }) do
  T["Stop"]["explicit close retains draft without resend, shared: " .. tostring(shared)] = function()
    local api, processes, a, b, advance
    if shared then
      api, processes, a, b, advance = worker_pair()
    else
      processes = fake_processes()
      local schedule
      schedule, advance = fake_clock()
      api = shared_api()
      a = assert(api:create_session("agent", { schedule = schedule }))
      respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = {} })
      respond(processes[1], 2, { sessionId = "a" })
    end
    local process = processes[1]
    local chat, shows = stop_chat(api, a)
    local function waiting()
      local marks = nvim.api.nvim_buf_get_extmarks(assert(chat:buffer()), -1, 0, -1, { details = true })
      for _, mark in ipairs(marks) do
        for _, chunk in ipairs(mark[4].virt_text or {}) do
          if chunk[1]:find("waiting", 1, true) then
            return chunk[1]
          end
        end
      end
    end
    assert(a:enqueue("second", function(id, err)
      assert(id, err)
    end))
    assert(nvim.wait(3000, function()
      return waiting() == "1 waiting · :LouiselmQueue"
    end))
    assert(chat:cancel())
    advance(5300)
    local recovery = assert(a:inspect().stop_recovery, "no recovery after Stop")
    MiniTest.expect.equality(recovery.siblings, shared and { b:inspect().id } or {})
    assert(nvim.wait(1000, function()
      return shows(":LouiselmCancel") and (not shared or shows(b:inspect().id))
    end))
    local writes = #process.writes
    nvim.api.nvim_feedkeys("2\r", "nt", false)
    assert(chat:cancel())
    if shared then
      local close = assert(Protocol.decode(process.writes[writes + 1]:sub(1, -2)))
      MiniTest.expect.equality({ close.method, close.params.sessionId }, { "session/close", "a" })
      advance(2000)
      assert(nvim.wait(3000, function()
        return shows("Close was not confirmed")
      end))
      MiniTest.expect.equality(b:inspect().status, "ready")
    end
    assert(nvim.wait(3000, function()
      return shows("outcome uncertain") and shows(":LouiselmResume") and shows("> keep draft")
    end))
    MiniTest.expect.equality(waiting(), nil)
    MiniTest.expect.equality({ chat:manage_queue() }, { false, "Session is closed" })
    respond(process, shared and 4 or 3, { stopReason = "cancelled" })
    advance(720000)
    MiniTest.expect.equality({ a:inspect().status, a:inspect().stop_recovery }, { "disposed" })
    MiniTest.expect.equality({ process.closed, #process.writes }, { not shared, writes + (shared and 1 or 0) })
  end
end

T["delegated processes"]["reject duplicate loads without dropping a replacement created in the callback"] = function()
  local api, _, a, b = worker_pair()
  local replacement
  local duplicate, err = api:load_session("agent", "a", { delegated = true }, function(_, failure)
    assert(failure)
    replacement = assert(api:create_session("agent"))
  end)
  assert(not duplicate and err)
  MiniTest.expect.equality(api:list_sessions(), { a:inspect().id, b:inspect().id, replacement:inspect().id })
end

T["delegated processes"]["late and unknown requests never reach another Session"] = function()
  local _, processes, a, b = worker_pair()
  local process, requests = processes[1], 0
  b:on(function(event)
    if event.type == "permission_requested" or event.type == "chunk" then
      requests = requests + 1
    end
  end)
  assert(a:dispose())
  for i, id in ipairs({ "a", "missing" }) do
    notification(process, "session/update", { sessionId = id, update = { sessionUpdate = "agent_message_chunk" } })
    permission_request(process, id, i + 10, {})
    local response = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
    MiniTest.expect.equality(response.id, i + 10)
    MiniTest.expect.equality(response.error.code, -32602)
  end
  MiniTest.expect.equality(requests, 0)
  respond(process, 4, nvim.empty_dict())
  MiniTest.expect.equality(b:inspect().status, "ready")
end

for _, response in ipairs({ "timeout", "error", "malformed" }) do
  T["delegated processes"]["unconfirmed close retires the process for new work: " .. response] = function()
    local api, processes, a, b, advance = worker_pair()
    local process, result = processes[1], nil
    assert(a:dispose(nil, function(ok, err)
      result = { ok, err }
    end))
    if response == "timeout" then
      advance(5000)
    elseif response == "error" then
      respond_error(process, 4, { code = -32000, message = "private content" })
    else
      respond(process, 4, { "invalid" })
    end
    assert(nvim.wait(1000, function()
      return result ~= nil
    end))
    assert(result)
    assert(not result[1] and result[2]:find("session/close", 1, true))
    assert(not result[2]:find("private", 1, true))
    local ok, err = a:dispose()
    assert(not ok and err == result[2])
    MiniTest.expect.equality(b:inspect().status, "ready")
    assert(not process.closed)
    assert(api:create_session("agent", { delegated = true }))
    MiniTest.expect.equality(#processes, 2)
    assert(b:dispose())
    assert(process.closed)
  end
end

T["delegated processes"]["a late startup reply after the deadline still closes its abandoned worker"] = function()
  local processes = fake_processes()
  local schedule, advance = fake_clock()
  local api = shared_api()
  local a = assert(api:create_session("agent", { delegated = true, schedule = schedule }))
  local b = assert(api:create_session("agent", { delegated = true }))
  local process = processes[1]
  initialize_shared(process)
  respond(process, 3, { sessionId = "b" })
  assert(a:dispose())
  advance(6000)
  MiniTest.expect.equality(a:inspect().status, "disposing")
  advance(20000)
  MiniTest.expect.equality(a:inspect().status, "disposed")
  respond(process, 2, { sessionId = "abandoned" })
  local request = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
  MiniTest.expect.equality(request.method, "session/close")
  MiniTest.expect.equality(request.params.sessionId, "abandoned")
  MiniTest.expect.equality(b:inspect().status, "ready")
end

T["delegated processes"]["a local protocol error closes only the affected Session"] = function()
  local _, processes, a, b = worker_pair()
  local process = processes[1]
  notification(process, "session/update", { sessionId = "a", update = {} })
  MiniTest.expect.equality(a:inspect().status, "error")
  local request = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
  MiniTest.expect.equality(request.method, "session/close")
  MiniTest.expect.equality(request.params.sessionId, "a")
  respond(process, request.id, nvim.empty_dict())
  assert(a:dispose())
  assert(not process.closed)
  MiniTest.expect.equality(b:inspect().status, "ready")
end

T["delegated processes"]["registry disposal settles outstanding closes even when the Agent is silent"] = function()
  local api, processes, a, b = worker_pair()
  local delivered = 0
  local function closed(ok, err)
    assert(ok, err)
    delivered = delivered + 1
  end
  assert(a:dispose(nil, closed))
  assert(api:dispose(closed))
  assert(nvim.wait(1000, function()
    return delivered == 2
  end))
  MiniTest.expect.equality(a:inspect().status, "disposed")
  MiniTest.expect.equality(b:inspect().status, "disposed")
  assert(processes[1].closed)
end

T["delegated processes"]["close cancels only its own prompt and permissions and fences pending queue writes"] = function()
  local _, processes, a, b = worker_pair()
  local process = processes[1]
  local completions = 0
  assert(submit(a, "first", function()
    completions = completions + 1
  end))
  permission_request(process, "a", 9, { "allow", "deny" })
  permission_request(process, "a", 10, { "allow", "deny" })
  assert(a:enqueue("waiting", function() end))
  local result
  assert(a:dispose(nil, function(ok, err)
    result = { ok = ok, err = err }
  end))
  assert(a.queue and a.queue.stopped)
  MiniTest.expect.equality(a:inspect().status, "disposing")
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 9, outcome = "cancelled" },
    { id = 10, outcome = "cancelled" },
  })
  local cancel = assert(Protocol.decode(process.writes[5]:sub(1, -2)))
  MiniTest.expect.equality(cancel.method, "session/cancel")
  MiniTest.expect.equality(cancel.params.sessionId, "a")
  local close = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
  MiniTest.expect.equality(close.method, "session/close")
  respond(process, close.id, nvim.empty_dict())
  respond(process, 4, { stopReason = "cancelled" })
  assert(nvim.wait(6000, function()
    return result ~= nil
  end))
  assert(result)
  assert(result.ok, result.err)
  MiniTest.expect.equality(completions, 0)
  MiniTest.expect.equality(b:inspect().status, "ready")
end

for _, action in ipairs({ "error", "dispose" }) do
  T["delegated processes"]["reports failed permission cleanup on " .. action] = function()
    local _, processes, a, b = worker_pair()
    local process = processes[1]
    local errors, disposed = {}, nil
    a:on(function(event)
      if event.type == "error" then
        errors[#errors + 1] = event.data.message
      end
    end)
    permission_request(process, "a", 9, { "allow", "deny" })
    local attempts = fail_permission_write(process, 9)
    if action == "error" then
      notification(process, "session/update", { sessionId = "a", update = {} })
    else
      a:dispose(nil, function(ok, err)
        disposed = { ok, err }
      end)
    end
    local close = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
    MiniTest.expect.equality(close.method, "session/close")
    respond(process, close.id, nvim.empty_dict())
    MiniTest.expect.equality(#attempts, 1)
    MiniTest.expect.equality(b:inspect().status, "ready")
    if action == "error" then
      MiniTest.expect.equality(errors, {
        "malformed ACP session/update notification; permission cleanup failed: permission write failed",
      })
    else
      assert(nvim.wait(1000, function()
        return disposed ~= nil
      end))
      MiniTest.expect.equality(disposed, { false, "permission write failed" })
    end
  end
end

for _, shared in ipairs({ false, true }) do
  T["delegated processes"]["a failed start names the Agent, shared process: " .. tostring(shared)] = function()
    local original_system = nvim.system
    rawset(nvim, "system", function()
      error("cannot spawn", 0)
    end)
    MiniTest.finally(function()
      rawset(nvim, "system", original_system)
    end)
    local api = assert(Session.new({
      agent = { command = "agent", provider = "test-service", share_delegated_process = shared },
    }))
    local ready = {}
    local session, err = api:create_session("agent", { delegated = true }, function(_, ready_error)
      ready[#ready + 1] = ready_error
    end)
    MiniTest.expect.equality(session, nil)
    MiniTest.expect.equality(err, "could not start Agent 'agent': cannot spawn")
    MiniTest.expect.equality(ready, { err })
  end
end

T["delegated processes"]["a lost process fails its workers without forwarding unscoped stderr"] = function()
  local api, processes, a, b = worker_pair()
  local coordinator = start_ready_session(api, processes, "agent", "/one")
  local errors = {}
  for _, worker in ipairs({ a, b }) do
    worker:on(function(event)
      if event.type == "error" then
        errors[#errors + 1] = event.data.message
      end
    end)
  end
  processes[1].options.stderr(nil, "private stderr")
  processes[1].on_exit({ code = 1 })
  MiniTest.expect.equality(errors, { "agent process exited with code 1", "agent process exited with code 1" })
  MiniTest.expect.equality(coordinator:inspect().status, "ready")
  assert(api:create_session("agent", { delegated = true }))
  MiniTest.expect.equality(#processes, 3)
end

T["delegated processes"]["duplicate ACP identities stop the ambiguous connection"] = function()
  local processes = fake_processes()
  local api = shared_api()
  local a = assert(api:create_session("agent", { delegated = true }))
  local b = assert(api:create_session("agent", { delegated = true }))
  initialize_shared(processes[1])
  respond(processes[1], 2, { sessionId = "same" })
  respond(processes[1], 3, { sessionId = "same" })
  MiniTest.expect.equality(a:inspect().status, "error")
  MiniTest.expect.equality(b:inspect().status, "error")
  assert(processes[1].closed)
end

T["MCP"] = MiniTest.new_set()

local function mcp_config()
  return {
    servers = {
      audit = { type = "stdio", command = "/test/mcp", args = { "echo" }, env = { TOKEN = "private-token" } },
      remote = { type = "http", url = "https://example.test/mcp", headers = { Authorization = "private-header" } },
    },
    default_servers = { "audit" },
  }
end

-- Synthetic ACP v1 client contract, not a captured adapter connection.
T["MCP"]["freezes shared defaults and forwards owned stdio configuration on new and load"] = function()
  local processes = fake_processes()
  local config = mcp_config()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { mcp = config }))
  config.servers.audit.env.TOKEN = "changed"
  for _, method in ipairs({ "new", "load" }) do
    local session = method == "new" and assert(api:create_session("agent"))
      or assert(api:load_session("agent", "previous"))
    local process = processes[#processes]
    MiniTest.expect.equality(session:inspect().mcp, {
      status = "configured",
      servers = { { name = "audit", transport = "stdio" } },
    })
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    local request = assert(Protocol.decode(process.writes[2]:sub(1, -2)))
    MiniTest.expect.equality(request.method, "session/" .. method)
    MiniTest.expect.equality(request.params.mcpServers, {
      {
        name = "audit",
        command = "/test/mcp",
        args = { "echo" },
        env = { { name = "TOKEN", value = "private-token" } },
      },
    })
    MiniTest.expect.equality(session:inspect().mcp.status, "sent")
    local snapshot = session:inspect()
    snapshot.mcp.servers[1].name = "changed"
    MiniTest.expect.equality(session:inspect().mcp.servers[1].name, "audit")
    MiniTest.expect.equality(nvim.inspect(session:inspect()):find("private-", 1, true), nil)
    respond(process, 2, method == "new" and { sessionId = "created" } or {})
    wait_ready(session)
    session:dispose()
  end
end

T["MCP"]["Agent selections replace defaults and empty selections disable forwarding"] = function()
  local processes = fake_processes()
  local api = assert(new_api({
    chosen = { provider = "test", command = "agent", mcp_servers = { "remote" } },
    disabled = { provider = "test", command = "agent", mcp_servers = {} },
  }, nil, { mcp = mcp_config() }))
  for _, name in ipairs({ "chosen", "disabled" }) do
    local session = assert(api:create_session(name))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { mcpCapabilities = { http = true } } })
    local params = assert(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params)
    MiniTest.expect.equality(params.mcpServers, name == "disabled" and {} or {
      {
        name = "remote",
        type = "http",
        url = "https://example.test/mcp",
        headers = { { name = "Authorization", value = "private-header" } },
      },
    })
    MiniTest.expect.equality(session:inspect().mcp.status, name == "disabled" and "disabled" or "sent")
  end
end

T["MCP"]["refuses unsupported HTTP before session creation with a safe actionable error"] = function()
  local processes = fake_processes()
  local api = assert(new_api({
    agent = { provider = "test", command = "agent", mcp_servers = { "remote" } },
  }, nil, { mcp = mcp_config() }))
  for _, capabilities in ipairs({ {}, { mcpCapabilities = { http = false } }, { mcpCapabilities = { http = "true" } } }) do
    local failure
    local session = assert(api:create_session("agent", {}, function(_, err)
      failure = err
    end))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = capabilities })
    MiniTest.expect.equality(#process.writes, 1)
    MiniTest.expect.equality(session:inspect().status, "error")
    MiniTest.expect.equality(session:inspect().mcp.status, "rejected")
    MiniTest.expect.equality(failure, "Agent does not advertise HTTP MCP support required by server 'remote'")
    MiniTest.expect.equality(session:inspect().mcp.error, failure)
  end
end

T["MCP"]["suppresses MCP for selected-content and explicit replay Sessions"] = function()
  local processes = fake_processes()
  local api = assert(
    new_api(
      { agent = { provider = "test", command = "agent", share_delegated_process = true } },
      nil,
      { mcp = mcp_config() }
    )
  )
  local selected = { version = 1, max_tokens = 100, input_bytes = 1000, output_bytes = 1000, timeout_ms = 1000 }
  for _, options in ipairs({
    { disable_mcp = true },
    { selected_content = selected },
  }) do
    options.delegated = true
    local session = assert(api:create_session("agent", options))
    local process = processes[#processes]
    respond(process, 1, {
      protocolVersion = 1,
      agentCapabilities = {
        _meta = { ["io.github.euri10.louiselm.selectedContent"] = { version = 1 } },
      },
    })
    local params = assert(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).params)
    MiniTest.expect.equality(params.mcpServers, {})
    MiniTest.expect.equality(session:inspect().mcp, { status = "disabled", servers = {} })
  end
end

T["MCP"]["rejects unknown server references before starting an Agent"] = function()
  local processes = fake_processes()
  local api, errors = new_api({ agent = { provider = "test", command = "agent", mcp_servers = { "missing" } } })
  MiniTest.expect.equality(api, nil)
  MiniTest.expect.equality(errors[1].path, "agents.agent.mcp_servers[1]")
  MiniTest.expect.equality(#processes, 0)
end

T["MCP"]["startup failures never display credential-bearing peer errors or stderr"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { mcp = mcp_config() }))
  for _, failure_kind in ipairs({ "rpc", "exit" }) do
    local failure
    local events = {}
    local session = assert(api:create_session("agent", {
      on_event = function(event)
        events[#events + 1] = event
      end,
    }, function(_, err)
      failure = err
    end))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
    if failure_kind == "rpc" then
      respond_error(process, 2, { code = -32603, message = "failed with private-token and private-header" })
      MiniTest.expect.equality(failure, "Agent rejected session/new with configured MCP servers (ACP error -32603)")
    else
      process.options.stderr(nil, "failed with private-token and private-header")
      process.on_exit({ code = 23, signal = 0 })
      MiniTest.expect.equality(failure, "agent process exited with code 23")
    end
    MiniTest.expect.equality(session:inspect().mcp.status, "rejected")
    MiniTest.expect.equality(nvim.inspect(events):find("private-", 1, true), nil)
    MiniTest.expect.equality(nvim.inspect(session:inspect()):find("private-", 1, true), nil)
  end
end

T["MCP"]["keeps local startup failures while redacting peer and transport details"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { mcp = mcp_config() }))
  for _, case in ipairs({ "initialize", "transport", "malformed", "missing" }) do
    local failure
    local session = assert(api:load_session("agent", "previous", nil, function(_, err)
      failure = err
    end))
    local process = processes[#processes]
    process.options.stderr(nil, "private-token private-header")
    if case == "initialize" then
      respond_error(process, 1, { code = -32603, message = "private-token private-header" })
    elseif case == "transport" then
      process.options.stdout("private-token private-header", nil)
    else
      respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
      if case == "malformed" then
        respond(process, 2, "private-token")
      else
        respond_error(process, 2, { code = -32002, message = "private-token private-header" })
      end
    end
    MiniTest.expect.equality(session:inspect().status, "error")
    MiniTest.expect.equality(failure:find("private-", 1, true), nil)
    MiniTest.expect.equality(nvim.inspect(session:inspect()):find("private-", 1, true), nil)
    if case == "malformed" then
      MiniTest.expect.equality(failure, "ACP session/load returned a malformed result")
      MiniTest.expect.equality(session:inspect().mcp.status, "sent")
    elseif case == "missing" then
      MiniTest.expect.equality(
        failure,
        "the Agent no longer has this Session; it may have expired, been evicted from the Agent's"
          .. " session store, or the Agent was reinstalled or upgraded"
      )
    end
  end
end

T["MCP"]["a progressing load may cross the startup deadline, but a stalled replay still fails safely"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { mcp = mcp_config() }))
  for _, finish in ipairs({ true, false }) do
    local schedule, advance = fake_clock()
    local failure
    local session = assert(api:load_session("agent", "previous", { schedule = schedule }, function(_, err)
      failure = err
    end))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    advance(19000)
    notification(process, "session/update", {
      sessionId = "previous",
      update = { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = "replay" } },
    })
    advance(1000)
    MiniTest.expect.equality(session:inspect().status, "starting")
    if finish then
      for _ = 1, 2 do
        advance(19000)
        notification(process, "session/update", {
          sessionId = "previous",
          update = { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = "replay" } },
        })
        advance(1000)
        MiniTest.expect.equality(session:inspect().status, "starting")
      end
      respond(process, 2, {})
      wait_ready(session)
      advance(40000)
      MiniTest.expect.equality(session:inspect().status, "ready")
      MiniTest.expect.equality(failure, nil)
    else
      advance(20000)
      MiniTest.expect.equality(session:inspect().status, "error")
      MiniTest.expect.equality(failure, "Session startup made no progress for 20000ms")
      MiniTest.expect.equality(session:inspect().mcp.status, "sent")
    end
  end
end

T["MCP"]["foreign updates cannot keep a stalled load alive or revive it after timeout"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { mcp = mcp_config() }))
  local schedule, advance = fake_clock()
  local callbacks = 0
  local session = assert(api:load_session("agent", "previous", { schedule = schedule }, function()
    callbacks = callbacks + 1
  end))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  advance(39000)
  notification(process, "session/update", {
    sessionId = "other-session",
    update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "other" } },
  })
  advance(1000)
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(callbacks, 1)
  respond(process, 2, {})
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(callbacks, 1)
end

T["MCP"]["never replays buffered MCP startup stderr after a successful startup"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { mcp = mcp_config() }))
  local failure
  local session = assert(api:create_session("agent", {
    on_event = function(event)
      if event.type == "error" then
        failure = event.data.message
      end
    end,
  }))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  process.options.stderr(nil, "launch warning contains private-token")
  respond(process, 2, { sessionId = "created" })
  wait_ready(session)
  process.on_exit({ code = 23, signal = 0 })
  MiniTest.expect.equality(failure, "agent process exited with code 23")
end

T["compaction"] = MiniTest.new_set()
T["compaction"]["negotiates generic compactions and owns isolated snapshots"] = function()
  local processes, original_system = fake_processes()
  MiniTest.finally(function()
    restore_processes(original_system)
  end)
  local api = assert(new_api({
    north = { provider = "test", command = "north" },
    south = { provider = "test", command = "south" },
  }))
  MiniTest.finally(function()
    api:dispose()
  end)
  for _, name in ipairs({ "north", "south" }) do
    local session, process = start_ready_session(api, processes, name, "/tmp/project")
    local init = assert(Protocol.decode(process.writes[1]:sub(1, -2)))
    MiniTest.expect.equality(type(init.params.clientCapabilities.session.compaction), "table")
    MiniTest.expect.equality(nvim.json.encode(init.params.clientCapabilities.session.compaction), "{}")
    local events = {}
    session:on(function(event)
      if event.type == "compaction_updated" then
        events[#events + 1] = event
      end
    end)
    -- Synthetic ACP contract sequence; not a captured runtime trace.
    for _, update in ipairs({
      { sessionUpdate = "compaction_update", compactionId = "c", status = "in_progress" },
      {
        sessionUpdate = "compaction_summary_chunk",
        compactionId = "c",
        content = { type = "text", text = "retained" },
      },
      { sessionUpdate = "compaction_update", compactionId = "c", status = "completed" },
    }) do
      notification(process, "session/update", { sessionId = name .. "-acp", update = update })
    end
    MiniTest.expect.equality(#events, 3)
    MiniTest.expect.equality(events[1].data.summary, nil)
    MiniTest.expect.equality(session:inspect().compactions[1].summary[1].text, "retained")
    events[3].data.summary[1].text = "consumer edit"
    MiniTest.expect.equality(session:inspect().compactions[1].summary[1].text, "retained")
    session:dispose()
    notification(process, "session/update", {
      sessionId = name .. "-acp",
      update = {
        sessionUpdate = "compaction_update",
        compactionId = "late",
        status = "completed",
      },
    })
    MiniTest.expect.equality(#events, 3)
  end
end

T["forensics"] = MiniTest.new_set()

T["compaction"]["replays terminal-only compactions and rejects malformed state before publication"] = function()
  local processes, original_system = fake_processes()
  MiniTest.finally(function()
    restore_processes(original_system)
  end)
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local session = assert(api:load_session("agent", "stored", { cwd = "/tmp/project" }))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  notification(process, "session/update", {
    sessionId = "stored",
    update = {
      sessionUpdate = "compaction_update",
      compactionId = "replayed",
      status = "completed",
      summary = { { type = "text", text = "retained history" } },
    },
  })
  respond(process, 2, {})
  wait_ready(session)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().compactions[1].summary[1].text, "retained history")
  notification(process, "session/update", {
    sessionId = "stored",
    update = {
      sessionUpdate = "compaction_summary_chunk",
      compactionId = "replayed",
      content = { type = "text", text = "invalid late chunk" },
    },
  })
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(session:inspect().compactions[1].summary[1].text, "retained history")
end

T["provider"] = MiniTest.new_set()

T["provider"]["candidate usage resolves each Provider and recomputes confirmed tuples"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    agent = {
      command = "agent",
      provider = {
        { provider = "One", options = { model = "small" } },
        { provider = "Two", options = { model = "large" } },
      },
    },
  }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local function options(model, enabled)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = {
        sessionUpdate = "config_option_update",
        configOptions = {
          {
            id = "model",
            name = "Model",
            type = "select",
            currentValue = model,
            options = {
              { value = "small", name = "Small" },
              { value = "large", name = "Large" },
              {
                value = "unknown",
                name = "Unknown",
              },
            },
          },
          { id = "enabled", name = "Enabled", type = "boolean", currentValue = enabled },
        },
      },
    })
  end
  local function measure(model, enabled, amount)
    options(model, enabled)
    local id = assert(submit(session, "measured"))
    respond(process, id, { stopReason = "end_turn", usage = { totalTokens = amount } })
  end
  local function read(id)
    local done, result, failure
    session:option_usage(id, function(rows, err)
      assert(not nvim.in_fast_event())
      done, result, failure = true, rows, err
    end)
    assert(nvim.wait(6000, function()
      return done
    end, 10))
    return result, failure
  end
  measure("small", false, 120)
  measure("large", false, 240)
  measure("large", true, 480)
  options("small", false)
  local rows = assert(read("model"))
  MiniTest.expect.equality(rows[1].provider, "One")
  MiniTest.expect.equality(rows[1].summary.tokens.total_tokens.average, 120)
  MiniTest.expect.equality(rows[2].provider, "Two")
  MiniTest.expect.equality(rows[2].summary.tokens.total_tokens.average, 240)
  MiniTest.expect.equality(rows[3].error.code, "attribution")
  options("large", true)
  rows = assert(read("model"))
  MiniTest.expect.equality(rows[1].summary.turns, 0)
  MiniTest.expect.equality(rows[2].summary.tokens.total_tokens.average, 480)
  rows = assert(read("enabled"))
  MiniTest.expect.equality(rows[1].value, true)
  MiniTest.expect.equality(rows[1].summary.tokens.total_tokens.average, 480)
  MiniTest.expect.equality(rows[2].value, false)
  MiniTest.expect.equality(rows[2].summary.tokens.total_tokens.average, 240)
  local missing, err = read("missing")
  MiniTest.expect.equality(missing, nil)
  MiniTest.expect.equality(err.code, "invalid")
  api:dispose()
  restore_processes(original_system)
end

T["provider"]["does not dispatch attribution made stale during async admission"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "service", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local rejected, completion_error
  session:on(function(event)
    if event.type == "state_changed" and event.data.status == "preparing" then
      notification(process, "session/update", {
        sessionId = "agent-acp",
        update = {
          sessionUpdate = "config_option_update",
          configOptions = {
            { id = "changed", name = "Changed", type = "boolean", currentValue = true },
          },
        },
      })
    elseif event.type == "prompt_rejected" then
      rejected = event.data
    end
  end)
  assert(submit(session, "must not use old attribution", function(_, err)
    completion_error = err
  end))
  MiniTest.expect.equality(#process.writes, 2)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(type(completion_error), "string")
  MiniTest.expect.equality(rejected.turn_id, session:inspect().turn_id)
  assert(submit(session, "use current attribution"))
  MiniTest.expect.equality(#process.writes, 3)
  api:dispose()
  restore_processes(original_system)
end

T["provider"]["prefix mappings gate dispatch and preserve the prompt-start Provider"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    agent = {
      command = "agent",
      provider = { option = "access", prefixes = { ["one/"] = "One", ["one/team/"] = "Team", ["two/"] = "Two" } },
    },
  }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local function options(value)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = {
        sessionUpdate = "config_option_update",
        configOptions = {
          {
            id = "access",
            name = "Access",
            type = "select",
            currentValue = value,
            options = { { value = value, name = "Same display name" } },
          },
        },
      },
    })
  end
  for _, value in ipairs({ "unknown/model", "one/team/model" }) do
    options(value)
    local writes = #process.writes
    local id, err = submit(session, "must not be sent")
    MiniTest.expect.equality(id, nil)
    MiniTest.expect.equality(assert(err):find("Provider", 1, true) ~= nil, true)
    MiniTest.expect.equality(#process.writes, writes)
    MiniTest.expect.equality(session:inspect().status, "ready")
    MiniTest.expect.equality(session:inspect().current_turn, 0)
    MiniTest.expect.equality(session:inspect().turn_identity, nil)
  end
  options("one/new-model")
  local request = assert(submit(session, "resolved"))
  local identity = session:inspect().turn_identity
  MiniTest.expect.equality(identity.provider, "One")
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    options("two/new-model")
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return session:inspect().config_options[1].current_value == "two/new-model"
  end))
  MiniTest.expect.equality(session:inspect().turn_identity, identity)
  respond(process, request, { stopReason = "end_turn" })
  assert(submit(session, "next service"))
  MiniTest.expect.equality(session:inspect().turn_identity.provider, "Two")
  api:dispose()
  restore_processes(original_system)
end

T["provider"]["refuses unmatched and ambiguous routes before dispatch or turn state changes"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    agent = {
      command = "agent",
      provider = {
        { provider = "one", options = { route = "direct" } },
        { provider = "two", options = { enabled = false } },
      },
    },
  }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local function options(route, enabled)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = {
        sessionUpdate = "config_option_update",
        configOptions = {
          {
            id = "route",
            name = "Route",
            type = "select",
            currentValue = route,
            options = { { value = "direct", name = "Direct" }, { value = "other", name = "Other" } },
          },
          { id = "enabled", name = "Enabled", type = "boolean", currentValue = enabled },
        },
      },
    })
  end
  for _, values in ipairs({ { "other", true }, { "direct", false } }) do
    options(values[1], values[2])
    local writes = #process.writes
    local id, err = submit(session, "must not be sent")
    MiniTest.expect.equality(id, nil)
    MiniTest.expect.equality(err:find("Provider", 1, true) ~= nil, true)
    MiniTest.expect.equality(#process.writes, writes)
    MiniTest.expect.equality(session:inspect().status, "ready")
    MiniTest.expect.equality(session:inspect().current_turn, 0)
    MiniTest.expect.equality(session:inspect().turn_identity, nil)
  end
  options("direct", true)
  assert(submit(session, "resolved"))
  MiniTest.expect.equality(session:inspect().turn_identity.provider, "one")
  api:dispose()
  restore_processes(original_system)
end

T["provider"]["snapshots complete typed identity before prompt events and preserves it"] = function()
  local processes, original_system = fake_processes()
  local definitions = { agent = { command = "agent", provider = "service" } }
  local api = assert(new_api(definitions))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local function options(model, enabled)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = {
        sessionUpdate = "config_option_update",
        configOptions = {
          {
            id = "model",
            name = "Model",
            category = "model",
            type = "select",
            currentValue = model,
            options = { { value = "small", name = "Shared name" }, { value = "large", name = "Shared name" } },
          },
          { id = "enabled", name = "Enabled", type = "boolean", currentValue = enabled },
        },
      },
    })
  end
  options("small", false)
  local observed
  session:on(function(event)
    if event.type == "state_changed" and event.data.status == "prompting" then
      observed = session:inspect()
    end
  end)
  assert(submit(session, "first"))
  local identity =
    { agent = "agent", provider = "service", model = "small", options = { model = "small", enabled = false } }
  MiniTest.expect.equality(observed.current_turn, 1)
  MiniTest.expect.equality(observed.turn_identity, identity)
  definitions.agent.provider = "changed"
  -- Exercise an actual fast-event delivery while the prompt is active.
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    options("large", true)
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return session:inspect().config_options[1].current_value == "large"
  end))
  observed.turn_identity.options.enabled = true
  MiniTest.expect.equality(session:inspect().turn_identity, identity)
  respond(process, 3, { stopReason = "end_turn" })
  assert(submit(session, "second"))
  MiniTest.expect.equality(
    session:inspect().turn_identity,
    { agent = "agent", provider = "service", model = "large", options = { model = "large", enabled = true } }
  )
  api:dispose()
  restore_processes(original_system)
end

T["forensics"]["collects an asynchronous private record for a live Session"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local processes, original_system = fake_processes()
  local api = assert(
    new_api(
      { agent = { provider = "test-service", command = "agent", args = {} } },
      nil,
      { forensics_directory = root }
    )
  )
  MiniTest.finally(function()
    api:dispose()
    restore_processes(original_system)
    nvim.fn.delete(root, "rf")
  end)
  local session = start_ready_session(api, processes, "agent", "/tmp/project")
  local path, collection_error

  assert(api:collect_forensics("agent", "agent-acp", { diagnosing_session_id = "agent/diagnoser" }, function(value, err)
    path = value
    collection_error = err
  end))
  MiniTest.expect.equality(path, nil)
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return path ~= nil or collection_error ~= nil
    end, 10),
    true
  )
  MiniTest.expect.equality(collection_error, nil)
  local record = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n"))
  MiniTest.expect.equality(record.subject, { agent = "agent", acp_session_id = "agent-acp" })
  MiniTest.expect.equality(record.diagnosing_session, "agent/diagnoser")
  MiniTest.expect.equality(record.provenance_binding, { kind = "not_managed" })
  MiniTest.expect.equality(record.output_provenance.code, "not_managed")
  MiniTest.expect.equality(record.evidence_sources[1].state, "omitted")
  MiniTest.expect.equality(record.observations.capabilities.embedded_context, false)
  MiniTest.expect.equality(nvim.uv.fs_stat(path).mode % 512, 384)
  -- The hrtime() component must render as a plain integer, not scientific
  -- notation (louiselm-ysh3): a raw `tostring()` on the double once produced
  -- ids like "1787715628-2.0264597271177e+14".
  MiniTest.expect.equality(record.id:match("^%d+%-%d+$") ~= nil, true)
end

local function forensics_fixture(git_status)
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local processes = fake_processes(git_status)
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }, nil, {
    forensics_directory = nvim.fs.joinpath(root, "records"),
  }))
  MiniTest.finally(function()
    api:dispose()
    nvim.fn.delete(root, "rf")
  end)
  start_ready_session(api, processes, "agent", root)
  return api, root
end

for _, case in ipairs({
  { "release/0.1.0", "release/0.1.0" },
  { "release/0.1.0...origin/release/0.1.0", "release/0.1.0" },
  { "fix/v1.2...origin/main [ahead 2, behind 1]", "fix/v1.2" },
  { "HEAD (no branch)", "HEAD (no branch)" },
  { "No commits yet on release/0.1.0", "release/0.1.0" },
}) do
  T["forensics"]["records the local Git state for " .. case[1]] = function()
    local status = { "## " .. case[1] }
    for i = 1, 101 do
      status[#status + 1] = "?? file." .. i
    end
    local api = forensics_fixture(table.concat(status, "\n") .. "\n")
    local path, failure
    assert(api:collect_forensics("agent", "agent-acp", nil, function(value, err)
      path, failure = value, err
    end))
    assert(nvim.wait(1000, function()
      return path ~= nil or failure ~= nil
    end))
    assert(path, failure)
    local observations = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n")).observations
    MiniTest.expect.equality(observations.git_branch, case[2])
    MiniTest.expect.equality(#observations.dirty_files, 100)
    MiniTest.expect.equality(observations.dirty_files[100], "file.100")
  end
end

T["forensics"]["owns an exact declared source without reading its content"] = function()
  local api, root = forensics_fixture()
  local directory = nvim.fs.joinpath(root, string.rep("long-directory/", 22))
  assert(nvim.fn.mkdir(directory, "p") == 1)
  local source = nvim.fs.joinpath(directory, "source.jsonl")
  assert(nvim.fn.writefile({ "PRIVATE_CONTENT_NOT_EVEN_JSON" }, source) == 0)
  local original_open = nvim.uv.fs_open
  rawset(nvim.uv, "fs_open", function(path, ...)
    assert(path ~= source, "collection must not open source contents")
    return original_open(path, ...)
  end)
  MiniTest.finally(function()
    rawset(nvim.uv, "fs_open", original_open)
  end)
  local options = { source = { kind = "acp_log", path = source } }
  local path, failure, callbacks = nil, nil, 0
  assert(api:collect_forensics("agent", "agent-acp", options, function(value, err)
    MiniTest.expect.equality(nvim.in_fast_event(), false)
    path, failure, callbacks = value, err, callbacks + 1
  end))
  MiniTest.expect.equality(callbacks, 0)
  options.source.path = root .. "/different-session.jsonl"
  options.source.kind = "agent_transcript"
  assert(nvim.wait(1000, function()
    return callbacks > 0
  end))
  MiniTest.expect.equality(failure, nil)
  MiniTest.expect.equality(callbacks, 1)
  local bytes = table.concat(nvim.fn.readfile(path), "\n")
  local record = nvim.json.decode(bytes)
  MiniTest.expect.equality(record.subject, { agent = "agent", acp_session_id = "agent-acp" })
  MiniTest.expect.equality(record.evidence_sources[1], {
    kind = "acp_log",
    path = source,
    state = "present",
    mutable = true,
    reason = "Caller-declared source; contents and Session identity not verified",
  })
  MiniTest.expect.equality(bytes:find("PRIVATE_CONTENT_NOT_EVEN_JSON", 1, true), nil)
end

T["forensics"]["rejects malformed source declarations before collection"] = function()
  local api, root = forensics_fixture()
  local cases = {
    { false, "Forensics source must contain only kind and path" },
    { { kind = "acp_log", path = root, other = true }, "Forensics source must contain only kind and path" },
    { { kind = "git", path = root }, "Forensics source kind must be acp_log or agent_transcript" },
  }
  for _, path in ipairs({ false, "", "relative.jsonl", "/tmp/invalid\0path", "/" .. string.rep("x", 4096) }) do
    cases[#cases + 1] = {
      { kind = "acp_log", path = path },
      "Forensics source path must be an absolute path of at most 4096 bytes without NUL",
    }
  end
  local callbacks = 0
  for _, case in ipairs(cases) do
    local started, error_message = api:collect_forensics("agent", "agent-acp", { source = case[1] }, function()
      callbacks = callbacks + 1
    end)
    MiniTest.expect.equality(started, false)
    MiniTest.expect.equality(error_message, case[2])
  end
  MiniTest.expect.equality(callbacks, 0)
  MiniTest.expect.equality(nvim.fn.isdirectory(root .. "/records"), 0)
end

T["forensics"]["records missing and nonregular sources without following them"] = function()
  local api, root = forensics_fixture()
  local link = root .. "/source-link"
  local source = root .. "/source.jsonl"
  assert(nvim.fn.writefile({ "{}" }, source) == 0)
  assert(nvim.uv.fs_symlink(source, link))
  local cases = {
    { path = root .. "/absent.jsonl", state = "absent", reason = "selected path is missing" },
    { path = root, state = "inaccessible", reason = "selected path is not a regular file" },
    { path = link, state = "inaccessible", reason = "selected path is not a regular file" },
  }
  for _, case in ipairs(cases) do
    local path, failure
    assert(api:collect_forensics("agent", "agent-acp", {
      source = { kind = "agent_transcript", path = case.path },
    }, function(value, err)
      path, failure = value, err
    end))
    assert(nvim.wait(1000, function()
      return path ~= nil or failure ~= nil
    end))
    MiniTest.expect.equality(failure, nil)
    local record = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n"))
    MiniTest.expect.equality(record.evidence_sources[1].state, "omitted")
    MiniTest.expect.equality(record.evidence_sources[3].state, case.state)
    MiniTest.expect.equality(record.evidence_sources[3].path, case.path)
    MiniTest.expect.equality(record.evidence_sources[3].reason:find(case.reason, 1, true) ~= nil, true)
  end
end

T["forensics"]["suppresses publication after disposal during source inspection"] = function()
  local api, root = forensics_fixture()
  local source = root .. "/source.jsonl"
  local original_lstat = nvim.uv.fs_lstat
  local metadata_callback
  rawset(nvim.uv, "fs_lstat", function(path, callback)
    if path == source then
      assert(type(callback) == "function", "source inspection must be asynchronous")
      metadata_callback = callback
      return {}
    end
    return original_lstat(path, callback)
  end)
  MiniTest.finally(function()
    rawset(nvim.uv, "fs_lstat", original_lstat)
  end)
  local callbacks = 0
  assert(api:collect_forensics("agent", "agent-acp", {
    source = { kind = "acp_log", path = source },
  }, function()
    callbacks = callbacks + 1
  end))
  assert(nvim.wait(1000, function()
    return metadata_callback ~= nil
  end))
  api:dispose()
  local timer = assert(nvim.uv.new_timer())
  local drained = false
  timer:start(0, 0, function()
    timer:close()
    metadata_callback(nil, { type = "file" })
    nvim.schedule(function()
      drained = true
    end)
  end)
  assert(nvim.wait(1000, function()
    return drained
  end))
  MiniTest.expect.equality(callbacks, 0)
  MiniTest.expect.equality(nvim.fn.isdirectory(root .. "/records"), 0)
end

T["forensics"]["distinguishes denied reads from a source disappearing during metadata checks"] = function()
  local api, root = forensics_fixture()
  local source = root .. "/source.jsonl"
  assert(nvim.fn.writefile({ "{}" }, source) == 0)
  local original_access = nvim.uv.fs_access
  local access_error
  rawset(nvim.uv, "fs_access", function(path, mode, callback)
    if path ~= source then
      return original_access(path, mode, callback)
    end
    assert(type(callback) == "function", "source access check must be asynchronous")
    local timer = assert(nvim.uv.new_timer())
    timer:start(0, 0, function()
      timer:close()
      callback(access_error, false)
    end)
    return timer
  end)
  MiniTest.finally(function()
    rawset(nvim.uv, "fs_access", original_access)
  end)
  for _, case in ipairs({
    { error = "EACCES: permission denied", state = "inaccessible" },
    { error = "ENOENT: no such file", state = "absent" },
  }) do
    access_error = case.error
    local path, failure
    assert(
      api:collect_forensics("agent", "agent-acp", { source = { kind = "acp_log", path = source } }, function(value, err)
        path, failure = value, err
      end)
    )
    assert(nvim.wait(1000, function()
      return path ~= nil or failure ~= nil
    end))
    MiniTest.expect.equality(failure, nil)
    local record = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n"))
    MiniTest.expect.equality(record.evidence_sources[1].state, case.state)
  end
end

T["forensics"]["records embedded_context from nested promptCapabilities, not a top-level field"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local processes, original_system = fake_processes()
  local api = assert(
    new_api(
      { agent = { provider = "test-service", command = "agent", args = {} } },
      nil,
      { forensics_directory = root }
    )
  )
  MiniTest.finally(function()
    api:dispose()
    restore_processes(original_system)
    nvim.fn.delete(root, "rf")
  end)
  local session = start_ready_session(api, processes, "agent", "/tmp/project", {
    promptCapabilities = { embeddedContext = true },
  })
  local path, collection_error

  assert(api:collect_forensics("agent", "agent-acp", nil, function(value, err)
    path = value
    collection_error = err
  end))
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return path ~= nil or collection_error ~= nil
    end, 10),
    true
  )
  MiniTest.expect.equality(collection_error, nil)
  local record = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n"))
  MiniTest.expect.equality(record.observations.capabilities.embedded_context, true)
end

T["new"] = MiniTest.new_set()

T["new"]["saves a rename made before the ACP identity arrives"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local first = assert(api:create_session("agent", { name = "Creation name" }))
  assert(first:set_name("Early rename"))
  respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(processes[1], 2, { sessionId = "named-acp" })
  wait_ready(first)
  assert(first:dispose())
  local restored = assert(api:load_session("agent", "named-acp"))
  respond(processes[2], 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(processes[2], 2, {})
  wait_ready(restored)
  MiniTest.expect.equality(restored:inspect().name, "Early rename")
end

for _, action in ipairs({ "rename", "dispose" }) do
  T["new"][action .. " takes precedence over a pending name restore"] = function()
    local processes = fake_processes()
    local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
    local ready_count = 0
    local session = assert(api:load_session("agent", "named-acp", nil, function()
      ready_count = ready_count + 1
    end))
    local pending, cancelled
    session.owner.recording.session_name = function(_, _, _, callback)
      nvim.schedule(function()
        pending = callback
      end)
      return function()
        cancelled = true
      end
    end
    respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    respond(processes[1], 2, {})
    assert(nvim.wait(6000, function()
      return pending ~= nil
    end, 10))
    if action == "rename" then
      assert(session:set_name("New name"))
    else
      assert(session:dispose())
    end
    local delivered = false
    nvim.schedule(function()
      pending("Old name")
      delivered = true
    end)
    assert(nvim.wait(6000, function()
      return delivered
    end, 10))
    if action == "rename" then
      wait_ready(session)
    end
    MiniTest.expect.equality(session:inspect().name, action == "rename" and "New name" or "named-acp")
    MiniTest.expect.equality(session:inspect().status, action == "rename" and "ready" or "disposed")
    MiniTest.expect.equality(ready_count, action == "rename" and 1 or 0)
    MiniTest.expect.equality(cancelled, action == "dispose" and true or nil)
  end
end

-- Synthetic frames and order. Feed raw numbers through the ACP decoder since
-- JSON encoding cannot round-trip NaN or infinities.
local function non_finite_usage(process)
  local frame = [[{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agent-acp","update":]]
    .. [[{"sessionUpdate":"usage_update","used":%s,"size":%s,"cost":{"amount":%s,"currency":"USD"}}}}]]
  for _, number in ipairs({ "NaN", "1e999", "-1e999" }) do
    process.options.stdout(nil, frame:format(number, 10, 9) .. "\n")
    process.options.stdout(nil, frame:format(1, number, 9) .. "\n")
    process.options.stdout(nil, frame:format(1, 10, number) .. "\n")
  end
end

T["new"]["persists normalized tokens and cumulative cost evidence from fast callbacks"] = function()
  local directory = nvim.fn.tempname()
  local processes, original_system = fake_processes()
  local api =
    assert(new_api({ agent = { provider = "service", command = "agent" } }, nil, { usage_directory = directory }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local function cost(value)
    notification(
      process,
      "session/update",
      { sessionId = "agent-acp", update = { sessionUpdate = "usage_update", used = 500, size = 1000, cost = value } }
    )
  end
  cost({ amount = 1, currency = "USD" })
  local id = assert(submit(session, "secret prompt"))
  local costs = {
    { amount = 2, currency = "USD" },
    { amount = 0.5, currency = "USD" },
    { amount = 3, currency = "EUR" },
    nvim.NIL,
    { amount = 4, currency = "USD" },
  }
  local updates = {}
  session:on(function(event)
    if event.type == "usage_updated" then
      updates[#updates + 1] = event.data
    end
  end)
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    for _, value in ipairs(costs) do
      cost(value)
    end
    non_finite_usage(process)
    -- CamelCase wire fields match the captured DeepSeek prompt-result fixture
    -- cited by louiselm-4tum (session-25790698-4242-41d4-af23-cfe0e512d90c).
    -- Resets/currency changes and this ordering are synthetic boundary coverage.
    respond(process, id, {
      stopReason = "end_turn",
      usage = {
        totalTokens = 30,
        inputTokens = 20,
        outputTokens = 10,
        thoughtTokens = 5,
        cachedReadTokens = 7,
        cachedWriteTokens = 0,
        ignored = "payload",
      },
    })
    timer:close()
  end)
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end, 10))
  local stale = { used = 500, size = 1000, percentage = 50, pressure = "normal", stale = true }
  MiniTest.expect.equality(#updates, #costs + 9)
  for index = #costs + 1, #updates do
    MiniTest.expect.equality(updates[index], { context = stale, cost = costs[#costs] })
  end
  MiniTest.expect.equality(session:inspect().context, stale)
  MiniTest.expect.equality(session:inspect().cost, costs[#costs])
  MiniTest.expect.equality(session:inspect().recording_error, nil)
  local flushed
  api:flush_recording(function(err)
    assert(err == nil)
    assert(not nvim.in_fast_event())
    flushed = true
  end)
  assert(nvim.wait(6000, function()
    return flushed
  end, 10))
  local function rows(sql)
    local result = original_system({ "sqlite3", "-json", directory .. "/turns.sqlite3", sql }, { text = true }):wait()
    assert(result.code == 0, result.stderr)
    return nvim.json.decode(result.stdout)
  end
  MiniTest.expect.equality(
    nvim.json.decode(rows("SELECT cost_baseline FROM turns")[1].cost_baseline),
    { amount = 1, currency = "USD" }
  )
  local recorded_costs = rows("SELECT data FROM turn_events WHERE kind='cost' ORDER BY sequence")
  MiniTest.expect.equality(#recorded_costs, #costs)
  for index, value in ipairs(costs) do
    MiniTest.expect.equality(nvim.json.decode(recorded_costs[index].data).cost, value)
  end
  local outcome = nvim.json.decode(rows("SELECT data FROM turn_events WHERE kind='outcome'")[1].data)
  MiniTest.expect.equality(outcome.usage, {
    total_tokens = 30,
    input_tokens = 20,
    output_tokens = 10,
    thought_tokens = 5,
    cached_read_tokens = 7,
    cached_write_tokens = 0,
  })
  MiniTest.expect.equality(outcome.peer_response, true)
  assert(session:dispose())
  cost({ amount = 999, currency = "USD" })
  MiniTest.expect.equality(#rows("SELECT data FROM turn_events WHERE kind='cost'"), 5)
  assert(api:dispose())
  restore_processes(original_system)
end

T["new"]["reports live Sessions across headless APIs for exit safety"] = function()
  local processes, original_system = fake_processes()
  local first_api = assert(new_api({ claude = { provider = "test-service", command = "claude", args = {} } }))
  local second_api = assert(new_api({ codex = { provider = "test-service", command = "codex", args = {} } }))
  local first = assert(first_api:create_session("claude"))
  respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(processes[1], 2, { sessionId = "claude-acp" })
  local second = assert(second_api:create_session("codex"))
  respond(processes[2], 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(processes[2], 2, { sessionId = "codex-acp" })
  assert(submit(second, "working"))

  local verdict = Session.exit_verdict()

  MiniTest.expect.equality(#verdict, 2)
  MiniTest.expect.equality(verdict[1].session, first)
  MiniTest.expect.equality(verdict[1].agent, "claude")
  MiniTest.expect.equality(verdict[1].acp_session_id, "claude-acp")
  MiniTest.expect.equality(verdict[1].recoverable, false)
  MiniTest.expect.equality(verdict[1].turn_active, false)
  MiniTest.expect.equality(verdict[2].session, second)
  MiniTest.expect.equality(verdict[2].agent, "codex")
  MiniTest.expect.equality(verdict[2].recoverable, true)
  MiniTest.expect.equality(verdict[2].turn_active, true)

  assert(Session.dispose_all())
  MiniTest.expect.equality(Session.exit_verdict(), {})
  restore_processes(original_system)
end

T["identity"] = MiniTest.new_set()

T["identity"]["a sandboxed caller can pair the configured Agent key with its own ACP id"] = function()
  local processes = fake_processes()
  local definition = { provider = "test", command = "codex-acp", env = { LOUISELM_AGENT_NAME = "configured" } }
  local env = { LOUISELM_AGENT_NAME = "override" }
  local api = assert(new_api({ ["work.one"] = definition, other = definition }))
  assert(api:create_session("work.one", { env = env }))
  local loaded = assert(api:load_session("other", "saved"))
  for _, process in ipairs(processes) do
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  end
  respond(processes[1], 2, { sessionId = "fresh" })
  respond(processes[2], 2, {})
  wait_ready(loaded)
  for index, id in ipairs({ "fresh", "saved" }) do
    local agent = processes[index].options.env.LOUISELM_AGENT_NAME
    MiniTest.expect.equality(agent .. "/" .. id, assert(Session.identity(id)))
  end
  MiniTest.expect.equality(env.LOUISELM_AGENT_NAME, "override")
  MiniTest.expect.equality(definition.env.LOUISELM_AGENT_NAME, "configured")
end

T["identity"]["does not export an unsafe offline actor prefix"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ ["other/name"] = { provider = "test", command = "agent" } }))
  assert(api:create_session("other/name"))
  MiniTest.expect.equality(processes[1].options.env.LOUISELM_AGENT_NAME, "")
end

T["identity"]["resolves dedicated new and loaded Sessions by their own launch handles"] = function()
  local processes = fake_processes()
  local definition = { provider = "test", command = "agent", env = { LOUISELM_SESSION_HANDLE = "configured", A = "1" } }
  local first_api = assert(new_api({ work = definition }))
  local second_api = assert(new_api({ work = definition }))
  local env = { LOUISELM_SESSION_HANDLE = "override", B = "2" }
  local first = assert(first_api:create_session("work", { env = env }))
  local second = assert(second_api:load_session("work", "saved"))
  local launched = processes[1].options.env
  local a, b = launched.LOUISELM_SESSION_HANDLE, processes[2].options.env.LOUISELM_SESSION_HANDLE
  assert(a:match("^%x+$") and #a == 32 and b:match("^%x+$") and #b == 32 and a ~= b)
  MiniTest.expect.equality({ launched.A, launched.B }, { "1", "2" })
  MiniTest.expect.equality(env.LOUISELM_SESSION_HANDLE, "override")
  MiniTest.expect.equality(definition.env.LOUISELM_SESSION_HANDLE, "configured")
  for _, process in ipairs(processes) do
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  end
  -- A load knows its requested id before the peer accepts it.
  for _, handle in ipairs({ a, b }) do
    MiniTest.expect.equality({ Session.identity_from_handle(handle) }, { nil, "Session is still starting" })
  end
  respond(processes[2], 2, {})
  respond(processes[1], 2, { sessionId = "fresh" })
  wait_ready(second)
  MiniTest.expect.equality({ Session.identity_from_handle(b) }, { "work/saved", nil, second })
  MiniTest.expect.equality({ Session.identity_from_handle(a) }, { "work/fresh", nil, first })
  MiniTest.expect.equality({ Session.identity_from_handle("") }, { nil, "invalid Session handle" })
  MiniTest.expect.equality({ Session.identity_from_handle("saved") }, { nil, "invalid Session handle" })
  assert(first:dispose())
  MiniTest.expect.equality({ Session.identity_from_handle(a) }, { nil, "no live Session has this handle" })
  MiniTest.expect.equality({ Session.identity_from_handle(b) }, { "work/saved", nil, second })
  processes[2].on_exit({ code = 1 })
  MiniTest.expect.equality({ Session.identity_from_handle(b) }, { nil, "no live Session has this handle" })
end

T["identity"]["never gives a shared process an individual Session handle"] = function()
  local processes = fake_processes()
  local api = assert(new_api({
    agent = {
      provider = "test",
      command = "agent",
      share_delegated_process = true,
      env = { LOUISELM_SESSION_HANDLE = "configured", LOUISELM_AGENT_NAME = "configured" },
    },
  }))
  assert(api:create_session("agent", { delegated = true }))
  assert(api:create_session("agent", { delegated = true }))
  MiniTest.expect.equality(#processes, 1)
  MiniTest.expect.equality(processes[1].options.env.LOUISELM_SESSION_HANDLE, "")
  MiniTest.expect.equality(processes[1].options.env.LOUISELM_AGENT_NAME, "")
end

T["identity"]["answers each caller separately instead of naming one current Session"] = function()
  local processes, original_system = fake_processes()
  local first_api = assert(new_api({ claude = { provider = "test-service", command = "claude", args = {} } }))
  local second_api = assert(new_api({ codex = { provider = "test-service", command = "codex", args = {} } }))
  local first = assert(first_api:create_session("claude"))
  respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(processes[1], 2, { sessionId = "claude-acp" })
  local second = assert(second_api:create_session("codex"))
  respond(processes[2], 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(processes[2], 2, { sessionId = "codex-acp" })

  -- Both answers are correct at the same instant across both headless APIs.
  -- Nothing here is "current", so no UI focus change can alias one caller onto
  -- the other's identity (louiselm-hmmc).
  MiniTest.expect.equality({ Session.identity("claude-acp") }, { "claude/claude-acp", nil, first })
  MiniTest.expect.equality({ Session.identity("codex-acp") }, { "codex/codex-acp", nil, second })

  assert(Session.dispose_all())
  MiniTest.expect.equality({ Session.identity("claude-acp") }, { nil, "no live Session has ACP session id claude-acp" })
  restore_processes(original_system)
end

T["identity"]["refuses an unmatched caller rather than falling back to the only live Session"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ claude = { provider = "test-service", command = "claude", args = {} } }))
  assert(api:create_session("claude"))
  respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(processes[1], 2, { sessionId = "claude-acp" })

  MiniTest.expect.equality(
    { Session.identity("someone-elses-acp") },
    { nil, "no live Session has ACP session id someone-elses-acp" }
  )

  assert(Session.dispose_all())
  restore_processes(original_system)
end

T["identity"]["refuses an ambiguous match instead of picking one Session"] = function()
  local processes, original_system = fake_processes()
  local first_api = assert(new_api({ claude = { provider = "test-service", command = "claude", args = {} } }))
  local second_api = assert(new_api({ claude = { provider = "test-service", command = "claude", args = {} } }))
  assert(first_api:create_session("claude"))
  respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(processes[1], 2, { sessionId = "shared-acp" })
  assert(second_api:load_session("claude", "shared-acp"))
  respond(processes[2], 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(processes[2], 2, {})

  MiniTest.expect.equality(
    { Session.identity("shared-acp") },
    { nil, "2 live Sessions have ACP session id shared-acp; ask which one is calling" }
  )

  MiniTest.expect.equality(
    { Session.identity_from_handle(processes[1].options.env.LOUISELM_SESSION_HANDLE) },
    { nil, "2 live Sessions have ACP session id shared-acp; ask which one is calling" }
  )

  assert(Session.dispose_all())
  restore_processes(original_system)
end

T["identity"]["rejects a caller identity that is missing or not a string"] = function()
  MiniTest.expect.equality({ Session.identity("") }, { nil, "acp_session_id must be a non-empty string" })
  ---@diagnostic disable-next-line: param-type-mismatch -- Proves the contract rejects a non-string caller id.
  MiniTest.expect.equality({ Session.identity(nil) }, { nil, "acp_session_id must be a non-empty string" })
  ---@diagnostic disable-next-line: param-type-mismatch -- Proves the contract rejects a non-string caller id.
  MiniTest.expect.equality({ Session.identity(42) }, { nil, "acp_session_id must be a non-empty string" })
end

T["new"]["Session observers survive failures on creation, initial enumeration and removal"] = function()
  local observe = require("louiselm.session.registry").observe_sessions
  local processes = fake_processes()
  local calls, seen, failures = 0, {}, {}
  -- The set has no iteration order. Make the first two deliveries fail either way.
  local function listen(session, present, existing)
    calls = calls + 1
    if calls % 3 ~= 0 then
      error("PRIVATE observer")
    end
    seen[#seen + 1] = { session:inspect().id, present, existing }
  end
  for _ = 1, 3 do
    MiniTest.finally(observe(function(...)
      listen(...)
    end))
  end
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  local session = assert(api:create_session("agent", {
    on_event = function(event)
      if event.type == "listener_failed" then
        failures[#failures + 1] = event.data
        error("PRIVATE diagnostic")
      end
    end,
  }))
  respond(processes[1], 1, { protocolVersion = 1 })
  respond(processes[1], 2, { sessionId = "agent-acp" })
  wait_ready(session)

  local initial
  local unsubscribe = observe(function(current, present, existing)
    initial = { current:inspect().id, present, existing }
    error("PRIVATE enumeration")
  end)
  MiniTest.finally(unsubscribe)
  unsubscribe()
  assert(session:dispose())
  MiniTest.expect.equality(initial, { "session-1", true, true })
  MiniTest.expect.equality(seen, { { "session-1", true, false }, { "session-1", false, false } })
  MiniTest.expect.equality(api:list_sessions(), {})
  local diagnostic = { event_type = "session_observer", message = "A Session event listener failed." }
  MiniTest.expect.equality(failures, { diagnostic, diagnostic, diagnostic })
end

T["new"]["Account limits observers survive failures on refresh and incoming updates"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp", limits_capabilities())
  local calls, seen, failures = 0, {}, {}
  session:on(function(event)
    if event.type == "listener_failed" then
      failures[#failures + 1] = event.data
    end
  end)
  local function listen(state)
    calls = calls + 1
    if calls % 2 == 1 then
      state.status = "PRIVATE"
      error("PRIVATE limits")
    end
    seen[#seen + 1] = state.status
  end
  local one = assert(api:on_agent_limits(listen))
  local two = assert(api:on_agent_limits(function(state)
    listen(state)
  end))
  local refreshed
  assert(api:refresh_agent_limits("agent", function(state)
    refreshed = state.status
  end))
  respond(process, 3, { buckets = {}, unlimited = true })
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    timer:close()
    notification(process, LIMITS_UPDATED_METHOD, { buckets = {} })
  end)
  assert(nvim.wait(1000, function()
    return #seen == 3
  end))
  one()
  two()
  notification(process, LIMITS_UPDATED_METHOD, { buckets = {}, unlimited = true })
  MiniTest.expect.equality(refreshed, "unlimited")
  MiniTest.expect.equality(seen, { "loading", "unlimited", "empty" })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "unlimited")
  local diagnostic = { event_type = "agent_limits", message = "A Session event listener failed." }
  MiniTest.expect.equality(failures, { diagnostic, diagnostic, diagnostic })
end

T["new"]["reads and receives normalized Agent account limits through an advertised ACP extension"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local ready
  assert(api:create_session("agent", { cwd = "/tmp/project" }, function(session)
    ready = session
  end))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = limits_capabilities() })
  respond(process, 2, { sessionId = "agent-acp" })
  assert(ready ~= nil)

  local observed = {}
  local unsubscribe = assert(api:on_agent_limits(function(state)
    observed[#observed + 1] = state.status
  end))
  local refreshed
  assert(api:refresh_agent_limits("agent", function(state, err)
    refreshed = { state = state, error = err }
  end))
  MiniTest.expect.equality(process.writes[3]:find('"params":{}', 1, true) ~= nil, true)
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[3]:sub(1, -2))).method, LIMITS_READ_METHOD)
  respond(process, 3, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { usedPercent = 82, windowDurationMins = 300, resetsAt = 4102444800 } },
        planType = "plus",
        credits = { balance = 7.5, unlimited = false },
      },
    },
    resetCredits = {
      availableCount = 1,
      credits = { { id = "credit-1", expiresAt = 4102448400, title = "Reset" } },
    },
  })

  MiniTest.expect.equality(refreshed.error, nil)
  MiniTest.expect.equality(refreshed.state.status, "fresh")
  MiniTest.expect.equality(observed, { "loading", "fresh" })
  MiniTest.expect.equality(refreshed.state.snapshot, {
    default_bucket_id = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { used_percent = 82, duration_mins = 300, resets_at = 4102444800 } },
        plan_type = "plus",
        credits = { balance = 7.5, unlimited = false },
      },
    },
    reset_credits = {
      available_count = 1,
      credits = { { id = "credit-1", expires_at = 4102448400, title = "Reset" } },
    },
  })

  notification(process, LIMITS_UPDATED_METHOD, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        label = "Codex",
        windows = { { usedPercent = 91, windowDurationMins = 10080, resetsAt = 4102452000 } },
        reachedType = "weekly",
      },
    },
  })
  local updated = assert(api:inspect_agent_limits("agent"))
  MiniTest.expect.equality(updated.status, "fresh")
  MiniTest.expect.equality(updated.snapshot.buckets[1].label, "Codex")
  MiniTest.expect.equality(updated.snapshot.buckets[1].windows[1].used_percent, 91)
  MiniTest.expect.equality(observed, { "loading", "fresh", "fresh" })

  unsubscribe()
  notification(process, LIMITS_UPDATED_METHOD, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { usedPercent = 92, windowDurationMins = 10080, resetsAt = 4102452000 } },
      },
    },
  })
  MiniTest.expect.equality(observed, { "loading", "fresh", "fresh" })

  notification(process, LIMITS_UPDATED_METHOD, { buckets = {}, unlimited = true })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "unlimited")
  notification(process, LIMITS_UPDATED_METHOD, { buckets = {} })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "empty")
  notification(process, LIMITS_UPDATED_METHOD, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { usedPercent = 10, windowDurationMins = 60, resetsAt = os.time() - 1 } },
      },
    },
  })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "stale")

  api:dispose()
  restore_processes(original_system)
end

-- Unpatched upstream ACP v1, sanitized field sets and ordering in
-- ~/.cache/louiselm-9bz9i.PpNMPuNT/{codex,claude}-turn-shapes.log.
-- Identifiers, amounts and dates in the cases below are test values.
T["new"]["prefers connection quota, retaining Codex meters across a failed read until a full push"] = function()
  -- 17caeb5, Session 01a2698c-44e8-78f0-9e71-0c7a00975fe9. Dual advertisement
  -- and monthly cap are synthetic (38834ce:src/AccountQuota.ts:95-116).
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local capabilities = limits_capabilities()
  capabilities.quota = nvim.empty_dict()
  local session = assert(api:create_session("agent", { cwd = "/tmp/project" }))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = capabilities })
  local refreshed
  local function read()
    assert(api:refresh_agent_limits("agent", function(state)
      refreshed = state
    end))
    local request = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
    MiniTest.expect.equality(request.method, "quota/status")
    MiniTest.expect.equality(nvim.json.encode(request.params), "{}")
    return request.id
  end
  local pools = {
    {
      poolId = "codex",
      state = "available",
      meters = { { meterId = "primary", usedPercent = 0, window = "P7D", resetsAt = "2100-01-01T00:00:00.000Z" } },
    },
    {
      poolId = "credits",
      label = "Credits",
      state = "available",
      meters = {
        { meterId = "balance", remaining = 0, unit = "credits" },
        { meterId = "spend_cap", window = "P1M", used = 1.5, limit = 12, unit = "USD" },
      },
    },
  }
  respond(process, read(), { pools = pools })
  MiniTest.expect.equality(refreshed.status, "fresh")
  local buckets = refreshed.snapshot.buckets
  MiniTest.expect.equality(buckets[1].windows[1], {
    id = "primary",
    used_percent = 0,
    duration_mins = 10080,
    resets_at = 4102444800,
  })
  MiniTest.expect.equality(buckets[2].windows, {
    { id = "balance", remaining = 0, unit = "credits" },
    { id = "spend_cap", window = "P1M", used = 1.5, limit = 12, unit = "USD" },
  })
  respond(process, 2, { sessionId = "agent-acp" })
  respond_error(process, read(), { code = -32603, message = "private upstream diagnostic" })
  MiniTest.expect.equality(refreshed.status, "stale")
  MiniTest.expect.equality(refreshed.snapshot.buckets, buckets)
  MiniTest.expect.equality(refreshed.error:find("private", 1, true), nil)
  notification(process, LIMITS_UPDATED_METHOD, { buckets = {}, unlimited = true })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "stale")
  notification(process, "quota/status_update", { pools = { pools[1] } })
  local updated = assert(api:inspect_agent_limits("agent"))
  MiniTest.expect.equality(updated.status, "fresh")
  MiniTest.expect.equality(updated.snapshot.buckets, { buckets[1] })
  notification(process, "quota/status_update", { pools = {} })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "empty")
  local pending = read()
  session:dispose()
  respond(process, pending, { pools = pools })
  notification(process, "quota/status_update", { pools = pools })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).snapshot.buckets, {})
end

T["new"]["replaces Claude's empty read with event-only quota and clears exhausted pools"] = function()
  -- v0.117.1, Session 1837d203-b333-4705-a1f0-c925a9608c68. The push
  -- supplied status but no percentage or currency. Recovery is synthetic.
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local _, process = start_ready_session(api, processes, "agent", "/tmp/project", { quota = nvim.empty_dict() })
  assert(api:refresh_agent_limits("agent", function() end))
  respond(process, 3, { pools = {} })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "empty")
  local plan = {
    poolId = "plan",
    label = "Plan usage",
    state = "available",
    meters = {
      {
        meterId = "five_hour",
        label = "5-hour limit",
        window = "PT5H",
        status = "ok",
        resetsAt = "2100-01-01T01:00:00+01:00",
      },
    },
  }
  local extra = {
    poolId = "extra_usage",
    label = "Extra usage",
    state = "exhausted",
    meters = { { meterId = "monthly_cap", label = "Monthly spend limit", status = "exceeded" } },
  }
  local fast
  assert(api:on_agent_limits(function()
    fast = nvim.in_fast_event()
  end))
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    timer:close()
    notification(process, "quota/status_update", { pools = { plan, extra } })
  end)
  assert(nvim.wait(1000, function()
    return fast ~= nil
  end))
  MiniTest.expect.equality(fast, true)
  local state = assert(api:inspect_agent_limits("agent"))
  MiniTest.expect.equality(state.status, "fresh")
  MiniTest.expect.equality(state.snapshot.buckets[1].windows[1], {
    id = "five_hour",
    label = "5-hour limit",
    duration_mins = 300,
    resets_at = 4102444800,
    status = "ok",
  })
  MiniTest.expect.equality(state.snapshot.buckets[2].state, "exhausted")
  MiniTest.expect.equality(state.snapshot.buckets[2].windows[1], {
    id = "monthly_cap",
    label = "Monthly spend limit",
    status = "exceeded",
  })
  plan.meters[1].usedPercent = 2
  notification(process, "quota/status_update", { pools = { plan } })
  local recovered = assert(assert(api:inspect_agent_limits("agent")).snapshot)
  MiniTest.expect.equality(#recovered.buckets, 1)
  MiniTest.expect.equality(recovered.buckets[1].windows[1].used_percent, 2)
end

T["new"]["a stop reason from a newer Agent ends the turn, not the Session"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project", {})
  for _ = 1, 2 do
    local completed = {}
    assert(submit(session, "hello", function(result, err)
      completed[#completed + 1] = { result = result, error = err }
    end))
    local request = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
    respond(process, request.id, { stopReason = "future_reason" })
    MiniTest.expect.equality(completed, { { result = { stopReason = "future_reason" } } })
    MiniTest.expect.equality(session:inspect().status, "ready")
  end
end

T["new"]["quota rejection ends only the turn and correlates the error with the current snapshot"] = function()
  -- Synthetic rejections from the SDK QuotaExceededErrorData shape. Claude
  -- v0.117.1 src/quota-status.ts:228-261 pushes before returning -32003.
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project", { quota = nvim.empty_dict() })
  local pool = { poolId = "plan", meters = { { meterId = "weekly", status = "exceeded" } } }
  local pushed = { pools = { pool } }
  for _, case in ipairs({
    {
      data = { poolId = "plan", meterId = "weekly", resetsAt = "2100-01-01T00:00:00Z", rateLimit = "private" },
      expected = { pool_id = "plan", meter_id = "weekly", resets_at = 4102444800 },
    },
    { data = { poolId = "plan", meterId = "unmatched" }, expected = { pool_id = "plan" } },
    { data = { poolId = "unmatched", meterId = "weekly", resetsAt = "invalid" }, expected = {} },
    { expected = {} },
  }) do
    local completed = {}
    assert(submit(session, "hello", function(result, err, peer_ended)
      completed[#completed + 1] = { result = result, error = err, peer_ended = peer_ended }
    end))
    local request = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
    notification(process, "quota/status_update", pushed)
    respond_error(process, request.id, { code = -32003, message = "private", data = case.data })
    MiniTest.expect.equality(#completed, 1)
    MiniTest.expect.equality(completed[1].result, nil)
    assert(completed[1].error:find("Quota exceeded", 1, true))
    assert(not completed[1].error:find("private", 1, true))
    MiniTest.expect.equality(completed[1].peer_ended, true)
    MiniTest.expect.equality(session:inspect().status, "ready")
    local failure = assert(session:inspect().session_failure)
    MiniTest.expect.equality(
      { failure.severity, failure.category, failure.resets_at },
      { "error", "limit", case.expected.resets_at }
    )
    local state = assert(api:inspect_agent_limits("agent"))
    MiniTest.expect.equality(state.quota_exceeded, case.expected)
    MiniTest.expect.equality(state.snapshot.buckets[1].state, nil)
    notification(process, "quota/status_update", { pools = {} })
    MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).quota_exceeded, nil)
  end
end

T["new"]["a live quota source supersedes earlier extension requests for the Agent"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local _, legacy = start_ready_session(api, processes, "agent", "/tmp/project", limits_capabilities())
  local finished
  assert(api:refresh_agent_limits("agent", function(state)
    finished = state
  end))
  local session, peer = start_ready_session(api, processes, "agent", "/tmp/project", { quota = nvim.empty_dict() })
  local function inspect()
    return assert(api:inspect_agent_limits("agent"))
  end
  local pool = { poolId = "plan", state = "available", meters = {} }
  notification(peer, "quota/status_update", { pools = { pool } })
  notification(legacy, LIMITS_UPDATED_METHOD, { buckets = {}, unlimited = true })
  respond(legacy, 3, { buckets = {}, unlimited = true })
  MiniTest.expect.equality(inspect().status, "fresh")
  MiniTest.expect.equality(finished.status, "fresh")
  notification(peer, "quota/status_update", { pools = { pool, pool } })
  MiniTest.expect.equality(inspect().status, "stale")
  MiniTest.expect.equality(inspect().snapshot.buckets[1].id, "plan")
  assert(api:refresh_agent_limits("agent", function() end))
  respond_error(peer, 3, { code = -32003, message = "private", data = { resetsAt = "2100-01-01T00:00:00Z" } })
  MiniTest.expect.equality(inspect().quota_exceeded, { resets_at = 4102444800 })
  notification(peer, "quota/status_update", { pools = {} })
  MiniTest.expect.equality(inspect().quota_exceeded, nil)
  session:dispose()
  assert(api:refresh_agent_limits("agent", function() end))
  respond(legacy, 4, { buckets = {}, unlimited = true })
  MiniTest.expect.equality(inspect().status, "unlimited")
end

T["new"]["keeps last good account limits stale after malformed data or a refresh error"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  assert(api:create_session("agent", { cwd = "/tmp/project" }))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = limits_capabilities() })
  respond(process, 2, { sessionId = "agent-acp" })

  assert(api:refresh_agent_limits("agent", function() end))
  respond(process, 3, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { usedPercent = 40, windowDurationMins = 60, resetsAt = 4102444800 } },
      },
    },
  })
  notification(process, LIMITS_UPDATED_METHOD, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { usedPercent = 101, windowDurationMins = 60, resetsAt = 4102444800 } },
      },
    },
  })
  local malformed = assert(api:inspect_agent_limits("agent"))
  MiniTest.expect.equality(malformed.status, "stale")
  MiniTest.expect.equality(malformed.snapshot.buckets[1].windows[1].used_percent, 40)

  local failed
  assert(api:refresh_agent_limits("agent", function(state, err)
    failed = { state = state, error = err }
  end))
  respond_error(process, 4, { code = -32603, message = "PRIVATE key", data = { details = "PRIVATE" } })
  local reason = "ACP account limits read failed: Internal error"
  MiniTest.expect.equality(failed.error, reason)
  MiniTest.expect.equality(failed.state.error, reason)
  local stored = assert(api:inspect_agent_limits("agent"))
  MiniTest.expect.equality(stored.error, reason)
  assert(nvim.tbl_contains(require("louiselm.ui.limits").render(stored), "Note: " .. reason))
  MiniTest.expect.equality(failed.state.status, "stale")
  MiniTest.expect.equality(failed.state.snapshot.buckets[1].windows[1].used_percent, 40)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["inspects unsupported and unobserved Agent limits without starting a process"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))

  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "not_observed")
  MiniTest.expect.equality(#processes, 0)

  assert(api:create_session("agent", { cwd = "/tmp/project" }))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "agent-acp" })
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "unsupported")
  MiniTest.expect.equality(#processes, 1)

  local refreshed
  assert(api:refresh_agent_limits("agent", function(state, err)
    refreshed = { state = state, error = err }
  end))
  MiniTest.expect.equality(refreshed.error, nil)
  MiniTest.expect.equality(refreshed.state.status, "unsupported")
  MiniTest.expect.equality(#process.writes, 2)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["ignores account-limit results arriving after their source Session is disposed"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:create_session("agent", { cwd = "/tmp/project" }))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = limits_capabilities() })
  respond(process, 2, { sessionId = "agent-acp" })

  local refreshed
  assert(api:refresh_agent_limits("agent", function(state)
    refreshed = state
  end))
  session:dispose()
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "unavailable")

  respond(process, 3, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { usedPercent = 10, windowDurationMins = 60, resetsAt = 4102444800 } },
      },
    },
  })
  notification(process, LIMITS_UPDATED_METHOD, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { usedPercent = 20, windowDurationMins = 60, resetsAt = 4102444800 } },
      },
    },
  })
  MiniTest.expect.equality(refreshed, nil)
  MiniTest.expect.equality(assert(api:inspect_agent_limits("agent")).status, "unavailable")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["fails account-limit refresh over to another live Session for the same Agent"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local first = assert(api:create_session("agent", { cwd = "/tmp/project" }))
  respond(processes[1], 1, { protocolVersion = 1, agentCapabilities = limits_capabilities() })
  respond(processes[1], 2, { sessionId = "first-acp" })
  assert(api:create_session("agent", { cwd = "/tmp/project" }))
  respond(processes[2], 1, { protocolVersion = 1, agentCapabilities = limits_capabilities() })
  respond(processes[2], 2, { sessionId = "second-acp" })

  assert(api:refresh_agent_limits("agent", function() end))
  MiniTest.expect.equality(#processes[1].writes, 3)
  MiniTest.expect.equality(#processes[2].writes, 2)
  first:dispose()

  local refreshed
  assert(api:refresh_agent_limits("agent", function(state)
    refreshed = state
  end))
  MiniTest.expect.equality(#processes[2].writes, 3)
  respond(processes[2], 3, {
    defaultBucketId = "codex",
    buckets = {
      {
        id = "codex",
        windows = { { usedPercent = 30, windowDurationMins = 60, resetsAt = 4102444800 } },
      },
    },
  })
  MiniTest.expect.equality(refreshed.status, "fresh")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["loads an existing ACP session and receives replayed history"] = function()
  local processes, original_system = fake_processes()
  local events = {}
  local ready
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:load_session("agent", "prior-acp", {
    cwd = "/tmp/project",
    on_event = function(event)
      events[#events + 1] = event
    end,
  }, function(value, err)
    ready = { session = value, error = err }
  end))
  local process = processes[#processes]

  MiniTest.expect.equality(session:inspect().acp_session_id, "prior-acp")

  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[2]:sub(1, -2))), {
    id = 2,
    jsonrpc = "2.0",
    method = "session/load",
    params = {
      sessionId = "prior-acp",
      cwd = "/tmp/project",
      mcpServers = {},
      -- A resumed Session needs the thinking default as much as a new one.
      _meta = { claudeCode = { options = { thinking = { type = "adaptive", display = "summarized" } } } },
    },
  })
  notification(process, "session/update", {
    sessionId = "prior-acp",
    update = {
      sessionUpdate = "agent_message_chunk",
      content = { type = "text", text = "previous answer" },
    },
  })
  notification(process, "session/update", {
    sessionId = "prior-acp",
    update = {
      sessionUpdate = "config_option_update",
      configOptions = {
        { id = "brave", name = "Brave", type = "boolean", currentValue = true },
      },
    },
  })
  respond(process, 2, {})

  assert(nvim.wait(6000, function()
    return ready ~= nil
  end, 10))
  MiniTest.expect.equality(ready.error, nil)
  MiniTest.expect.equality(ready.session, session)
  MiniTest.expect.equality(events[1].data.content.text, "previous answer")
  MiniTest.expect.equality(Session.identity("prior-acp"), "agent/prior-acp")
  MiniTest.expect.equality(session:inspect().acp_session_id, "prior-acp")
  MiniTest.expect.equality(session:inspect().config_options[1].current_value, true)
  MiniTest.expect.equality(session:inspect().status, "ready")

  assert(api:dispose())
  restore_processes(original_system)
end

T["new"]["threads agent Definition.options._meta into session/new params"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    agent = {
      provider = "test-service",
      command = "agent",
      args = {},
      options = { _meta = { claudeCode = { options = { thinking = { type = "adaptive" } } } } },
    },
  }))
  assert(api:create_session("agent", { cwd = "/tmp/project" }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params, {
    cwd = "/tmp/project",
    mcpServers = {},
    _meta = { claudeCode = { options = { thinking = { type = "adaptive" } } } },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["threads agent Definition.options._meta into session/load params"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    agent = {
      provider = "test-service",
      command = "agent",
      args = {},
      options = { _meta = { claudeCode = { options = { thinking = { type = "adaptive" } } } } },
    },
  }))
  assert(api:load_session("agent", "prior-acp", { cwd = "/tmp/project" }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params, {
    sessionId = "prior-acp",
    cwd = "/tmp/project",
    mcpServers = {},
    _meta = { claudeCode = { options = { thinking = { type = "adaptive" } } } },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["invents no _meta beyond the thinking default when the definition has none"] = function()
  -- Replaces an earlier contract that sent no `_meta` at all for a definition
  -- without `options._meta`. That became obsolete when the thinking default
  -- stopped being gated (louiselm-5tuq); what still matters, and is asserted
  -- here, is that nothing else is fabricated alongside it.
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  assert(api:create_session("agent", { cwd = "/tmp/project" }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params, {
    cwd = "/tmp/project",
    mcpServers = {},
    _meta = { claudeCode = { options = { thinking = { type = "adaptive", display = "summarized" } } } },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["defaults Claude's thinking display to summarized"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    claude = { provider = "test-service", command = "agent", args = {}, transcript_layout = "claude" },
  }))
  assert(api:create_session("claude", { cwd = "/tmp/project" }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params._meta, {
    claudeCode = { options = { thinking = { type = "adaptive", display = "summarized" } } },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["defaults thinking display without any configured transcript layout"] = function()
  -- The ordinary configuration. `transcript_layout` is an optional Provenance
  -- hint, so gating the default on it shipped the feature inert for every user
  -- who left it unset, which is the documented-as-fine case (louiselm-5tuq).
  local processes, original_system = fake_processes()
  local api = assert(new_api({ claude = { provider = "test-service", command = "agent", args = {} } }))
  assert(api:create_session("claude", { cwd = "/tmp/project" }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params._meta, {
    claudeCode = { options = { thinking = { type = "adaptive", display = "summarized" } } },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["sends the vendor-namespaced default to a non-Claude agent too"] = function()
  -- `_meta` is ACP's extensibility namespace and the protocol requires that
  -- implementations make no assumptions about keys they do not own, so a
  -- `claudeCode` entry is precisely what a Codex Agent must ignore. Sending it
  -- unconditionally is what makes the default work without configuration.
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    codex = { provider = "test-service", command = "agent", args = {}, transcript_layout = "codex" },
  }))
  assert(api:create_session("codex", { cwd = "/tmp/project" }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params._meta, {
    claudeCode = { options = { thinking = { type = "adaptive", display = "summarized" } } },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["respects an explicit user thinking config instead of overriding it"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    claude = {
      provider = "test-service",
      command = "agent",
      args = {},
      transcript_layout = "claude",
      options = { _meta = { claudeCode = { options = { thinking = { type = "disabled" } } } } },
    },
  }))
  assert(api:create_session("claude", { cwd = "/tmp/project" }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[2]:sub(1, -2))).params._meta, {
    claudeCode = { options = { thinking = { type = "disabled" } } },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["does not mutate the shared agent definition when defaulting Claude's thinking display"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    claude = { provider = "test-service", command = "agent", args = {}, transcript_layout = "claude" },
  }))
  assert(api:create_session("claude", { cwd = "/tmp/project" }, function() end))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "first-acp" })

  assert(api:create_session("claude", { cwd = "/tmp/project" }, function() end))
  local second_process = processes[#processes]
  respond(second_process, 1, { protocolVersion = 1, agentCapabilities = {} })
  MiniTest.expect.equality(assert(Protocol.decode(second_process.writes[2]:sub(1, -2))).params._meta, {
    claudeCode = { options = { thinking = { type = "adaptive", display = "summarized" } } },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["replays the user's own prior messages as user_chunk events when loading a session"] = function()
  local processes, original_system = fake_processes()
  local events = {}
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:load_session("agent", "prior-acp", {
    cwd = "/tmp/project",
    on_event = function(event)
      events[#events + 1] = event
    end,
  }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  notification(process, "session/update", {
    sessionId = "prior-acp",
    update = {
      sessionUpdate = "user_message_chunk",
      content = { type = "text", text = "what did we decide last time" },
    },
  })
  notification(process, "session/update", {
    sessionId = "prior-acp",
    update = {
      sessionUpdate = "agent_message_chunk",
      content = { type = "text", text = "previous answer" },
    },
  })
  respond(process, 2, {})

  wait_ready(session)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality({ events[1].type, events[2].type }, { "user_chunk", "chunk" })
  MiniTest.expect.equality(events[1].data.content.text, "what did we decide last time")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["emits thought_chunk events for replayed agent_thought_chunk notifications"] = function()
  local processes, original_system = fake_processes()
  local events = {}
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:load_session("agent", "prior-acp", {
    cwd = "/tmp/project",
    on_event = function(event)
      events[#events + 1] = event
    end,
  }, function() end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  notification(process, "session/update", {
    sessionId = "prior-acp",
    update = {
      sessionUpdate = "agent_thought_chunk",
      content = { type = "text", text = "**planned** the answer" },
    },
  })
  respond(process, 2, {})

  wait_ready(session)
  MiniTest.expect.equality(session:inspect().status, "ready")
  -- The replay's one content-bearing event is the thought chunk; any remaining
  -- events are lifecycle notifications (e.g. the final state change).
  local thoughts = {}
  for _, event in ipairs(events) do
    if event.type == "thought_chunk" or event.type == "chunk" or event.type == "user_chunk" then
      thoughts[#thoughts + 1] = event
    end
  end
  MiniTest.expect.equality(#thoughts, 1)
  MiniTest.expect.equality(thoughts[1].type, "thought_chunk")
  MiniTest.expect.equality(thoughts[1].data.content.text, "**planned** the answer")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["closes the ACP process when loading returns a malformed result"] = function()
  local processes, original_system = fake_processes()
  local ready
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:load_session("agent", "prior-acp", nil, function(value, err)
    ready = { session = value, error = err }
  end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(process, 2, nvim.NIL)

  MiniTest.expect.equality(ready.session, nil)
  MiniTest.expect.equality(ready.error, "ACP session/load returned a malformed result")
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(process.closed, true)

  api:dispose()
  restore_processes(original_system)
end

local RESUME_PERMISSIONS_KEY = "io.github.euri10.louiselm.resumePermissions"
-- Negotiated option-B contract (louiselm-qr287), not a captured peer frame yet.
-- Real native+adapter acceptance must exercise these shapes before promotion.

T["new"]["retains a typed Resume permission choice without retrying or submitting"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local ready
  local session = assert(api:load_session("agent", "prior-acp", nil, function(value, err)
    ready = { session = value, error = err }
  end))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  local modes = {
    { id = "read-only", name = "Read-only", description = "Read files; ask before editing." },
    { id = "agent-full-access", name = "Full access", description = "Unrestricted access." },
  }
  respond_error(process, 2, {
    code = -32600,
    message = "private peer details must not be displayed",
    data = {
      reason = "resume_permissions_unavailable",
      [RESUME_PERMISSIONS_KEY] = { version = 1, modes = modes },
    },
  })
  MiniTest.expect.equality(
    ready,
    { error = "Saved permissions could not be preserved; choose a replacement mode or cancel Resume" }
  )
  MiniTest.expect.equality(session:inspect().resume_permission_modes, modes)
  local observed = session:inspect()
  observed.resume_permission_modes[1].name = "changed"
  MiniTest.expect.equality(session:inspect().resume_permission_modes, modes)
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(process.closed, true)
  MiniTest.expect.equality(#process.writes, 2)
end

T["new"]["ignores malformed Resume permission offers"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  for _, offer in ipairs({
    { version = 2, modes = { { id = "mode", name = "Mode" } } },
    { version = 1, modes = {} },
    { version = 1, modes = { { id = "mode", name = "Mode" }, { id = "mode", name = "Duplicate" } } },
    { version = 1, modes = { { id = "mode", name = "misleading\nchoice" } } },
    { version = 1, modes = { { id = "mode", name = "Mode", description = nvim.NIL } } },
    { version = 1, modes = { { id = "mode", name = "Mode", description = 42 } } },
    { version = 1, modes = { { id = "mode", name = string.rep("x", 257) } } },
  }) do
    local session = assert(api:load_session("agent", "prior-acp"))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    respond_error(process, 2, {
      code = -32600,
      message = "Load failed",
      data = { reason = "resume_permissions_unavailable", [RESUME_PERMISSIONS_KEY] = offer },
    })
    MiniTest.expect.equality(session:inspect().resume_permission_modes, nil)
    MiniTest.expect.equality(session:inspect().status, "error")
    MiniTest.expect.equality(#process.writes, 2)
  end
end

T["new"]["sends only an explicit Resume mode and requires a matching acknowledgement"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  for _, acknowledgement in ipairs({ false, "read-only", "agent-full-access" }) do
    local session = assert(api:load_session("agent", "prior-acp", { resume_mode = "agent-full-access" }))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    local request = assert(Protocol.decode(process.writes[2]:sub(1, -2)))
    MiniTest.expect.equality(
      request.params._meta[RESUME_PERMISSIONS_KEY],
      { version = 1, modeId = "agent-full-access" }
    )
    MiniTest.expect.equality(request.params.sessionId, "prior-acp")
    local result = acknowledgement
        and { _meta = { [RESUME_PERMISSIONS_KEY] = { version = 1, modeId = acknowledgement } } }
      or {}
    respond(process, 2, result)
    if acknowledgement == "agent-full-access" then
      wait_ready(session)
    else
      MiniTest.expect.equality(session:inspect().status, "error")
      MiniTest.expect.equality(process.closed, true)
    end
    MiniTest.expect.equality(#process.writes, 2)
    MiniTest.expect.equality(session:inspect().resume_permission_modes, nil)
  end
end

-- louiselm-5iw2x, synthetic codex-acp 2.14.0 /tmp/events, 019b1234-5678-7abc-8000-00000005a001.
-- History preceded the Read-only ACK. Only the off-catalog choice is retained here.
T["new"]["resumes with a null description on the saved Model choice"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local history = {}
  local ready
  local session = assert(api:load_session("agent", "prior-acp", {
    resume_mode = "read-only",
    on_event = function(event)
      if event.type == "user_chunk" or event.type == "chunk" then
        history[#history + 1] = event.data.content.text
      end
    end,
  }, function(value, err)
    ready = { session = value, error = err }
  end))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  local request = assert(Protocol.decode(process.writes[2]:sub(1, -2)))
  local choice = { version = 1, modeId = "read-only" }
  MiniTest.expect.equality(request.params._meta[RESUME_PERMISSIONS_KEY], choice)
  for _, role in ipairs({ "user", "agent" }) do
    notification(process, "session/update", {
      sessionId = "prior-acp",
      update = { sessionUpdate = role .. "_message_chunk", content = { type = "text", text = role } },
    })
  end
  respond(process, 2, {
    _meta = { [RESUME_PERMISSIONS_KEY] = choice },
    configOptions = {
      {
        id = "model",
        name = "Model",
        description = "Model Codex uses for the session",
        category = "model",
        type = "select",
        currentValue = "gpt-5.4",
        options = { { value = "gpt-5.4", name = "5.4", description = nvim.NIL } },
      },
    },
  })

  assert(nvim.wait(6000, function()
    return ready ~= nil
  end))
  MiniTest.expect.equality(ready.error, nil)
  MiniTest.expect.equality(ready.session, session)
  local state = session:inspect()
  MiniTest.expect.equality({ state.status, state.acp_session_id, state.current_turn }, { "ready", "prior-acp", 0 })
  MiniTest.expect.equality(history, { "user", "agent" })
  MiniTest.expect.equality(state.config_options[1].current_value, "gpt-5.4")
  MiniTest.expect.equality(state.config_options[1].description, "Model Codex uses for the session")
  MiniTest.expect.equality(state.config_options[1].options, { { value = "gpt-5.4", name = "5.4" } })
  MiniTest.expect.equality(#process.writes, 2)
end

T["new"]["rejects invalid or implicit Resume mode selection before starting an Agent"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  for _, mode in ipairs({ "", false, "bad\nmode", string.rep("x", 129) }) do
    local session, err = api:load_session("agent", "prior-acp", { resume_mode = mode })
    MiniTest.expect.equality(session, nil)
    MiniTest.expect.equality(err, "resume_mode requires a valid explicit mode for a load")
  end
  local session, err = api:create_session("agent", { resume_mode = "read-only" })
  MiniTest.expect.equality(session, nil)
  MiniTest.expect.equality(err, "resume_mode requires a valid explicit mode for a load")
  local configured = assert(new_api({
    agent = {
      provider = "test-service",
      command = "agent",
      args = {},
      options = { _meta = { [RESUME_PERMISSIONS_KEY] = { version = 1, modeId = "agent-full-access" } } },
    },
  }))
  session, err = configured:load_session("agent", "prior-acp")
  MiniTest.expect.equality(session, nil)
  MiniTest.expect.equality(
    err,
    "replacement permissions require an explicit load_session resume_mode, not Agent defaults"
  )
  MiniTest.expect.equality(processes, {})
end

T["new"]["explains an unmaterialized Resume refusal without offering futile choices"] = function()
  local processes = fake_processes()
  for _, with_mcp in ipairs({ false, true }) do
    local api = assert(
      new_api(
        { agent = { provider = "test-service", command = "agent" } },
        nil,
        with_mcp and { mcp = mcp_config() } or nil
      )
    )
    local ready
    local session = assert(api:load_session("agent", "prior-acp", nil, function(value, err)
      ready = { session = value, error = err }
    end))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    respond_error(process, 2, {
      code = -32600,
      message = "private peer details",
      data = { reason = "resume_unmaterialized_unavailable" },
    })
    MiniTest.expect.equality(ready, {
      error = "This Session has no saved prompt history and its permissions cannot be verified; start a new Session",
    })
    MiniTest.expect.equality(session:inspect().resume_permission_modes, nil)
    MiniTest.expect.equality(session:inspect().status, "error")
    MiniTest.expect.equality(process.closed, true)
    MiniTest.expect.equality(#process.writes, 2)
  end
end

-- ~/.local/state/acp-llm-adapter/proxy/sessions/01a27552-6048-7ee1-ae4d-7dde1a282f42/log.jsonl:11976-11977
-- Load was refused before replay. Replace peer text with private markers to check redaction.
local function writer_conflict(id)
  return {
    code = -32600,
    message = "private-header",
    data = { reason = "thread_active_writer", threadId = id, details = "private-token" },
  }
end

T["new"]["both Codex writer conflicts name the requested Session without exposing peer data"] = function()
  -- louiselm-dpvti #8174. The other editor lists the Agent-scoped identity, not this local handle.
  local requested = "01a2794f-487f-7291-9d51-2fb2e5b5a172"
  local processes = fake_processes()
  for _, with_mcp in ipairs({ true, false }) do
    local api = assert(
      new_api({ agent = { provider = "test", command = "agent" } }, nil, with_mcp and { mcp = mcp_config() } or nil)
    )
    for _, refusal in ipairs({
      writer_conflict(requested),
      -- Earlier Codex shape captured in louiselm-zdq0.
      {
        code = -32603,
        message = "Internal error",
        data = { details = "thread sensitive-thread-id already has an active writer" },
      },
    }) do
      local ready, events = nil, {}
      local session = assert(api:load_session("agent", requested, {
        name = "renamed chat",
        on_event = function(event)
          events[#events + 1] = event
        end,
      }, function(value, err)
        ready = { session = value, error = err }
      end))
      local process = processes[#processes]
      respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
      process.options.stderr(nil, "private-stderr")
      local timer = assert(nvim.uv.new_timer())
      timer:start(0, 0, function()
        timer:close()
        assert(nvim.in_fast_event())
        respond_error(process, 2, refusal)
      end)
      assert(nvim.wait(1000, function()
        return ready ~= nil
      end, 1))
      MiniTest.expect.equality(ready, {
        error = "Session agent/"
          .. requested
          .. " is still in use. Close it in the other client before resuming. If you just closed a shared worker, retry in about a minute",
      })
      local state = session:inspect()
      MiniTest.expect.equality(state.status, "error")
      MiniTest.expect.equality(state.mcp.status, with_mcp and "sent" or "disabled")
      MiniTest.expect.equality(state.mcp.error, nil)
      MiniTest.expect.equality(nvim.inspect(events):find("private-", 1, true), nil)
      MiniTest.expect.equality(process.closed, true)
      MiniTest.expect.equality(#process.writes, 2)
    end
  end
end

T["MCP"]["writer conflicts omit unsafe or ambiguous Session identifiers"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { mcp = mcp_config() }))
  for _, id in ipairs({ "a\nprivate-header", "other/target", string.rep("a", 1024) }) do
    local failure
    assert(api:load_session("agent", id, nil, function(_, err)
      failure = err
    end))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    respond_error(process, 2, writer_conflict(id))
    MiniTest.expect.equality(
      failure,
      "This Session is still in use. Close it in the other client before resuming. If you just closed a shared worker, retry in about a minute"
    )
  end
end

T["MCP"]["keeps unrelated and contradictory load rejections private"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { mcp = mcp_config() }))
  for _, refusal in ipairs({
    writer_conflict("another-thread"),
    { code = -32600, message = "private-token", data = { reason = "other" } },
    { code = -32603, message = "private-token", data = { reason = "thread_active_writer" } },
    {
      code = -32603,
      message = "Internal error",
      data = { details = "thread id already has an active writer private-token" },
    },
  }) do
    local failure
    local session = assert(api:load_session("agent", "prior-acp", nil, function(_, err)
      failure = err
    end))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    respond_error(process, 2, refusal)
    MiniTest.expect.equality(
      failure,
      "Agent rejected session/load with configured MCP servers (ACP error " .. refusal.code .. ")"
    )
    MiniTest.expect.equality(session:inspect().mcp.status, "rejected")
  end
end

T["delegated processes"]["a closed worker can be retried after writer release without disturbing its sibling"] = function()
  -- ~/.local/state/acp-llm-adapter/proxy/sessions/01a27865-58fe-7590-b4a3-a615a40119ce/log.jsonl:822-828
  -- Close ACK preceded the writer conflict. Success after release is the desired continuation.
  local api, processes, worker, sibling = worker_pair()
  local shared = processes[1]
  assert(worker:dispose())
  local close = assert(Protocol.decode(shared.writes[4]:sub(1, -2)))
  MiniTest.expect.equality({ close.method, close.params.sessionId }, { "session/close", "a" })
  respond(shared, close.id, nvim.empty_dict())
  MiniTest.expect.equality(worker:inspect().status, "disposed")

  local refusal
  local first = assert(api:load_session("agent", "a", nil, function(_, err)
    refusal = err
  end))
  respond(processes[2], 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond_error(processes[2], 2, writer_conflict("a"))
  assert(refusal:find("retry in about a minute", 1, true))
  assert(first:dispose())
  MiniTest.expect.equality(#processes, 2)
  MiniTest.expect.equality(shared.closed, false)
  MiniTest.expect.equality(sibling:inspect().status, "ready")

  local retry = assert(api:load_session("agent", "a"))
  respond(processes[3], 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond(processes[3], 2, nvim.empty_dict())
  wait_ready(retry)
  MiniTest.expect.equality(retry:inspect().acp_session_id, "a")
  MiniTest.expect.equality(#processes[3].writes, 2)
  MiniTest.expect.equality(#shared.writes, 4)
  assert(sibling:dispose())
  MiniTest.expect.equality(shared.closed, true)
  MiniTest.expect.equality(processes[3].closed, false)
end

T["new"]["names a resource-not-found session/load failure instead of the raw ACP string"] = function()
  local processes, original_system = fake_processes()
  local ready
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:load_session("agent", "expired-session", nil, function(value, err)
    ready = { session = value, error = err }
  end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond_error(process, 2, {
    code = -32002,
    message = "Resource not found: expired-session",
  })

  MiniTest.expect.equality(ready.session, nil)
  MiniTest.expect.equality(
    ready.error,
    "the Agent no longer has this Session; it may have expired, been evicted from the Agent's"
      .. " session store, or the Agent was reinstalled or upgraded"
  )
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(process.closed, true)

  api:dispose()
  restore_processes(original_system)
end

-- Synthetic ACP errors from louiselm-pmksf. Exercise the Session callback,
-- terminal event and attached Chat with the same peer response.
T["request errors"] = MiniTest.new_set()
local sign_in = "Sign in outside Neovim, then run :LouiselmSessionNew"
local capacity = "At capacity · Try later or choose another Model"
local protocol = "ACP error · Run :checkhealth louiselm"
for _, case in ipairs({
  { "new", -32000, "Authentication required", sign_in },
  { "load", -32000, "PRIVATE expired", sign_in },
  { "prompt", -32000, "Authentication required PRIVATE", sign_in },
  { "prompt", -32603, "Selected model is at capacity. Please try a different model.", capacity },
  { "prompt", -32603, "No capacity for PRIVATE", capacity },
  { "prompt", -32602, "Invalid params", protocol },
  { "prompt", -32603, "PRIVATE %{1+1}", protocol },
  { "initialize", -32099, "PRIVATE unknown", protocol },
  { "new", "result", "PRIVATE malformed result", protocol },
  { "prompt", "result", "PRIVATE malformed result", protocol },
  { "prompt", "frame", "PRIVATE invalid JSON", protocol },
}) do
  local method, code, message, instruction = unpack(case)
  T["request errors"][method .. " " .. message] = function()
    local processes = fake_processes()
    local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
    local callback, event_message
    local function completed(_, err)
      callback = err
    end
    local session = method == "load" and assert(api:load_session("agent", "a", nil, completed))
      or assert(api:create_session("agent", nil, completed))
    local chat = assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false }))
    MiniTest.finally(function()
      chat:dispose()
    end)
    assert(chat:attach(session))
    session:on(function(event)
      if event.type == "error" then
        event_message = event.data.message
      end
    end)
    local process = processes[1]
    if method ~= "initialize" then
      respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
    end
    if method == "prompt" then
      respond(process, 2, { sessionId = "a" })
      assert(submit(session, "invented", completed))
    end
    local requests = #process.writes
    if code == "result" then
      respond(process, requests, message)
    elseif code == "frame" then
      process.options.stdout(nil, message .. "\n")
    else
      respond_error(process, requests, { code = code, message = message, data = { details = "PRIVATE" } })
    end
    local function lines()
      return table.concat(nvim.api.nvim_buf_get_lines(assert(chat:buffer()), 0, -1, false), "\n")
    end
    assert(nvim.wait(1000, function()
      return lines():find("Error: ", 1, true) ~= nil
    end))
    local state = session:inspect()
    local status = require("louiselm.ui.chat.status")
    local bar = nvim.api.nvim_eval_statusline(nvim.wo.winbar, { use_winbar = true, maxwidth = 300 }).str
    local picker = status.session_labels({ state })[1]
    local background = status.layout_winbar("Current", nil, { state }, 300)
    assert(callback and event_message == callback)
    assert(
      not nvim
        .inspect({ state, callback, session.transcript:snapshot(), lines(), bar, picker, background })
        :find("PRIVATE")
    )
    assert(lines():find("Error: " .. callback .. "\n" .. instruction, 1, true), "missing Chat guidance")
    for _, surface in ipairs({ bar, picker, background }) do
      assert(surface:find(instruction, 1, true), "missing next step in " .. surface)
    end
    if instruction == sign_in then
      assert(not bar:find("Resume this Session", 1, true))
    elseif method == "prompt" then
      assert(bar:find("Resume this Session", 1, true))
    end
    MiniTest.expect.equality({ state.status, #process.writes }, { "error", requests })
  end
end

T["request errors"]["rejected option change stays private and leaves the Session usable"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "config_option_update",
      configOptions = { { id = "enabled", name = "Enabled", type = "boolean", currentValue = false } },
    },
  })
  local failure
  local id = assert(session:set_config_option("enabled", true, function(_, err)
    failure = err
  end))
  respond_error(process, id, { code = -32602, message = "PRIVATE" })
  MiniTest.expect.equality(failure, "ACP session/set_config_option failed: Invalid parameters")
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().rpc_failure, nil)
end

T["new"]["does not expose arbitrary internal ACP error details"] = function()
  local processes, original_system = fake_processes()
  local ready_error
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  assert(api:load_session("agent", "prior-acp", nil, function(_, err)
    ready_error = err
  end))
  local process = processes[#processes]

  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  respond_error(process, 2, {
    code = -32603,
    message = "Internal error",
    data = { details = "secret adapter context" },
  })

  MiniTest.expect.equality(ready_error, "ACP session/load failed: Internal error")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["discovers paginated sessions with adapter-scoped identities"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    claude = { provider = "test-service", command = "claude-agent", args = {} },
    codex = { provider = "test-service", command = "codex-agent", args = {} },
  }))
  local discovered
  local discovery_errors

  local started, start_error = api:discover_sessions(nil, function(sessions, errors)
    discovered = sessions
    discovery_errors = errors
  end)
  MiniTest.expect.equality({ started, start_error }, { true, nil })
  MiniTest.expect.equality(#processes, 2)

  local by_command = {}
  for _, process in ipairs(processes) do
    by_command[process.command[1]] = process
  end
  local claude = by_command["claude-agent"]
  local codex = by_command["codex-agent"]
  MiniTest.expect.equality(claude.options.env.LOUISELM_SESSION_HANDLE, "")
  MiniTest.expect.equality(claude.options.env.LOUISELM_AGENT_NAME, "")
  respond(claude, 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  MiniTest.expect.equality(assert(Protocol.decode(claude.writes[2]:sub(1, -2))).params, {})
  respond(claude, 2, {
    sessions = {
      { sessionId = "shared", cwd = "/tmp/one", title = "Older", updatedAt = "2026-08-08T10:00:00Z" },
    },
    nextCursor = "page-2",
  })
  MiniTest.expect.equality(assert(Protocol.decode(claude.writes[3]:sub(1, -2))).params, { cursor = "page-2" })
  respond(claude, 3, {
    sessions = {
      { sessionId = "shared", cwd = "/tmp/two", title = "Newest", updatedAt = "2026-08-10T10:00:00Z" },
    },
  })
  MiniTest.expect.equality(discovered, nil)

  respond(codex, 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  respond(codex, 2, {
    sessions = {
      { sessionId = "shared", cwd = "/tmp/one", title = nvim.NIL, updatedAt = nvim.NIL },
    },
    nextCursor = nvim.NIL,
  })
  assert(nvim.wait(6000, function()
    return discovered ~= nil
  end, 10))

  MiniTest.expect.equality(discovery_errors, {})
  MiniTest.expect.equality(discovered, {
    {
      agent = "claude",
      session_id = "shared",
      cwd = "/tmp/two",
      title = "Newest",
      updated_at = "2026-08-10T10:00:00Z",
    },
    {
      agent = "claude",
      session_id = "shared",
      cwd = "/tmp/one",
      title = "Older",
      updated_at = "2026-08-08T10:00:00Z",
    },
    {
      agent = "codex",
      session_id = "shared",
      cwd = "/tmp/one",
    },
  })

  assert(api:dispose())
  restore_processes(original_system)
end

T["new"]["recent discovery pauses each Agent at its first matching page and follows only remaining cursors"] = function()
  local processes = fake_processes()
  local api = assert(new_api({
    first = { provider = "test-service", command = "first", args = {} },
    second = { provider = "test-service", command = "second", args = {} },
    third = { provider = "test-service", command = "third", args = {} },
  }))
  local recent, failures, more, all, errors
  local previews, completions = 0, 0
  assert(api:discover_sessions({
    cwd = "/tmp/project",
    on_recent = function(sessions, issues, resume)
      previews = previews + 1
      recent, failures, more = sessions, issues, resume
    end,
  }, function(sessions, issues)
    completions = completions + 1
    all, errors = sessions, issues
  end))
  local first, second, slow = unpack(processes)
  for _, process in ipairs(processes) do
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { sessionCapabilities = { list = {} } } })
  end
  respond(first, 2, { sessions = {}, nextCursor = "empty" })
  respond(first, 3, { sessions = { { sessionId = "skip", cwd = "/tmp/other" } }, nextCursor = "match" })
  respond(first, 4, {
    sessions = { { sessionId = "shared", cwd = "/tmp/project", updatedAt = "2026-12-01" } },
    nextCursor = "older",
  })
  respond(second, 2, { sessions = { { sessionId = "shared", cwd = "/tmp/project", updatedAt = "2026-12-02" } } })
  MiniTest.expect.equality({ #first.writes, second.closed, previews, completions }, { 4, true, 0, 0 })
  respond(slow, 2, { sessions = {}, nextCursor = "loop" })
  respond(slow, 3, { sessions = {}, nextCursor = "loop" })
  assert(nvim.wait(3000, function()
    return previews == 1
  end))
  MiniTest.expect.equality({ #recent, recent[1].agent, recent[2].agent }, { 2, "second", "first" })
  MiniTest.expect.equality(failures, { { agent = "third", message = "ACP session/list repeated a pagination cursor" } })
  MiniTest.expect.equality({ #first.writes, first.closed, slow.closed, completions }, { 4, false, true, 0 })
  more()
  more()
  for page = 5, 84 do
    local cursor = page == 5 and "older" or tostring(page)
    MiniTest.expect.equality(assert(Protocol.decode(first.writes[page]:sub(1, -2))).params, {
      cwd = "/tmp/project",
      cursor = cursor,
    })
    respond(first, page, {
      sessions = { { sessionId = "older-" .. page, cwd = "/tmp/project" } },
      nextCursor = page < 84 and tostring(page + 1) or nil,
    })
  end
  assert(nvim.wait(3000, function()
    return completions == 1
  end))
  MiniTest.expect.equality(
    { #all, #recent, previews, #processes, #first.writes, #second.writes },
    { 82, 2, 1, 3, 84, 2 }
  )
  MiniTest.expect.equality({ first.closed, all[1].agent, all[2].agent }, { true, "second", "first" })
  MiniTest.expect.equality(errors, {})
end

T["new"]["full history reports an Agent that exited while paused and keeps the other Agent's pages"] = function()
  local processes = fake_processes()
  local api = assert(new_api({
    first = { provider = "test-service", command = "first", args = {} },
    second = { provider = "test-service", command = "second", args = {} },
  }))
  local more, all, errors
  assert(api:discover_sessions({
    on_recent = function(sessions, _, resume)
      MiniTest.expect.equality(#sessions, 2)
      more = resume
    end,
  }, function(sessions, issues)
    all, errors = sessions, issues
  end))
  for _, process in ipairs(processes) do
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { sessionCapabilities = { list = {} } } })
    respond(process, 2, { sessions = { { sessionId = "shared", cwd = "/tmp" } }, nextCursor = "next" })
  end
  assert(nvim.wait(3000, function()
    return more ~= nil
  end))
  processes[1].on_exit({ code = 23, signal = 0 })
  MiniTest.expect.equality(all, nil)
  more()
  MiniTest.expect.equality(#processes[1].writes, 2)
  MiniTest.expect.equality(assert(Protocol.decode(processes[2].writes[3]:sub(1, -2))).params, { cursor = "next" })
  respond(processes[2], 3, { sessions = { { sessionId = "late", cwd = "/tmp" } } })
  assert(nvim.wait(3000, function()
    return all ~= nil
  end))
  MiniTest.expect.equality({ #all, all[1].agent, all[2].agent }, { 2, "second", "second" })
  MiniTest.expect.equality(errors, { { agent = "first", message = "ACP agent exited with code 23" } })
end

T["new"]["discovery cancellation releases paused or active clients and suppresses late replies"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  for _, expand in ipairs({ false, true }) do
    local more, completed
    local started, err, cancel = api:discover_sessions({
      on_recent = function(_, _, resume)
        more = resume
      end,
    }, function()
      completed = true
    end)
    assert(started, err)
    assert(cancel)
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = { sessionCapabilities = { list = {} } } })
    respond(process, 2, { sessions = { { sessionId = "recent", cwd = "/tmp" } }, nextCursor = "next" })
    assert(nvim.wait(3000, function()
      return more ~= nil
    end))
    if expand then
      more()
    end
    assert(cancel())
    assert(cancel())
    more()
    if expand then
      respond(process, 3, { sessions = {} })
    end
    MiniTest.expect.equality({ process.closed, #process.writes, completed }, { true, expand and 3 or 2, nil })
  end
end

T["new"]["discovery carries saved Session names and settles once on the main loop"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local saved
  (api --[[@as louiselm.session.Registry]]).recording:save_session_name(
    "agent",
    "named",
    "Renamed by operator",
    function(err)
      saved = err == nil
    end
  )
  assert(nvim.wait(6000, function()
    return saved ~= nil
  end, 10))
  MiniTest.expect.equality(saved, true)

  local callbacks, discovered, discovery_errors = 0, nil, nil
  assert(api:discover_sessions(nil, function(sessions, errors)
    callbacks = callbacks + 1
    discovered = sessions
    discovery_errors = errors
  end))
  respond(processes[1], 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  respond(processes[1], 2, {
    sessions = {
      { sessionId = "named", cwd = "/tmp/project", title = "Agent title" },
      { sessionId = "plain", cwd = "/tmp/project", title = "Other title" },
    },
  })
  assert(nvim.wait(6000, function()
    return callbacks > 0
  end, 10))

  MiniTest.expect.equality(discovery_errors, {})
  MiniTest.expect.equality(discovered, {
    {
      agent = "agent",
      session_id = "named",
      cwd = "/tmp/project",
      title = "Agent title",
      name = "Renamed by operator",
    },
    { agent = "agent", session_id = "plain", cwd = "/tmp/project", title = "Other title" },
  })
  MiniTest.expect.equality(callbacks, 1)

  assert(api:dispose())
  restore_processes(original_system)
end

T["new"]["disposal suppresses a discovery waiting for saved Session names"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local pending, cancelled
  local recording = (api --[[@as louiselm.session.Registry]]).recording
  recording.session_names = function(_, callback)
    pending = callback
    return function()
      cancelled = true
    end
  end
  local callbacks = 0
  assert(api:discover_sessions(nil, function()
    callbacks = callbacks + 1
  end))
  respond(processes[1], 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  respond(processes[1], 2, { sessions = { { sessionId = "named", cwd = "/tmp/project" } } })
  MiniTest.expect.equality(type(pending), "function")
  assert(api:dispose())
  pending({})
  MiniTest.expect.equality({ callbacks, cancelled }, { 0, true })
  restore_processes(original_system)
end

T["new"]["discovery keeps sessions and reports a failed Session name read"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local recording = (api --[[@as louiselm.session.Registry]]).recording
  recording.session_names = function(_, callback)
    callback(nil, { code = "corrupt", message = "recording store is corrupt" })
    return function() end
  end
  local discovered, discovery_errors
  assert(api:discover_sessions(nil, function(sessions, errors)
    discovered = sessions
    discovery_errors = errors
  end))
  respond(processes[1], 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  respond(processes[1], 2, { sessions = { { sessionId = "named", cwd = "/tmp/project" } } })
  MiniTest.expect.equality(discovered, { { agent = "agent", session_id = "named", cwd = "/tmp/project" } })
  MiniTest.expect.equality(discovery_errors, {
    { message = "could not read saved Session names: recording store is corrupt" },
  })
  assert(api:dispose())
  restore_processes(original_system)
end

T["new"]["filters discovery to one workspace and reports unsupported adapters"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    supported = { provider = "test-service", command = "supported-agent", args = {} },
    unsupported = { provider = "test-service", command = "unsupported-agent", args = {} },
  }))
  local discovered
  local discovery_errors

  assert(api:discover_sessions({
    cwd = "/tmp/project",
    on_recent = function()
      error("nothing to expand")
    end,
  }, function(sessions, errors)
    discovered = sessions
    discovery_errors = errors
  end))
  local by_command = {}
  for _, process in ipairs(processes) do
    by_command[process.command[1]] = process
  end
  local supported = by_command["supported-agent"]
  local unsupported = by_command["unsupported-agent"]
  respond(supported, 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  MiniTest.expect.equality(assert(Protocol.decode(supported.writes[2]:sub(1, -2))).params, { cwd = "/tmp/project" })
  respond(supported, 2, {
    sessions = {
      { sessionId = "keep", cwd = "/tmp/project" },
      { sessionId = "drop", cwd = "/tmp/other" },
    },
  })
  respond(unsupported, 1, { protocolVersion = 1, agentCapabilities = {} })
  assert(nvim.wait(6000, function()
    return discovered ~= nil
  end, 10))

  MiniTest.expect.equality(discovered, {
    { agent = "supported", session_id = "keep", cwd = "/tmp/project" },
  })
  MiniTest.expect.equality(discovery_errors, {
    { agent = "unsupported", message = "ACP agent does not support session/list" },
  })

  assert(api:dispose())
  restore_processes(original_system)
end

T["new"]["discovery hides Agent error text during initialize and session/list"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  local failures = {}
  local function collect(_, errors)
    failures[#failures + 1] = errors[1].message
  end
  assert(api:discover_sessions({}, collect))
  respond_error(processes[1], 1, { code = -32000, message = "PRIVATE key", data = { details = "PRIVATE" } })
  assert(api:discover_sessions({}, collect))
  respond(processes[2], 1, { protocolVersion = 1, agentCapabilities = { sessionCapabilities = { list = {} } } })
  respond_error(processes[2], 2, { code = -32603, message = "At capacity for PRIVATE", data = { details = "PRIVATE" } })
  MiniTest.expect.equality(failures, {
    "ACP initialize failed: Authentication required",
    "ACP session/list failed: Agent at capacity",
  })
end

T["new"]["rejects malformed discovery and ignores late results after disposal"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local callbacks = 0
  local discovered
  local discovery_errors

  local started, start_error = api:discover_sessions({ cwd = "relative/project" }, function() end)
  MiniTest.expect.equality({ started, start_error }, { false, "discovery cwd must be an absolute path" })
  local invalid = { on_recent = true }
  MiniTest.expect.equality(
    { api:discover_sessions(invalid, function() end) },
    { false, "discovery on_recent must be a function" }
  )

  assert(api:discover_sessions(nil, function(sessions, errors)
    callbacks = callbacks + 1
    discovered = sessions
    discovery_errors = errors
  end))
  respond(processes[1], 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  respond(processes[1], 2, { sessions = { { sessionId = "", cwd = "/tmp/project" } } })
  MiniTest.expect.equality(discovered, {})
  MiniTest.expect.equality(discovery_errors, {
    { agent = "agent", message = "ACP session/list returned malformed data: session entry has malformed fields" },
  })

  assert(api:discover_sessions(nil, function()
    callbacks = callbacks + 1
  end))
  local late = processes[2]
  assert(api:dispose())
  MiniTest.expect.equality(late.closed, true)
  respond(late, 1, {
    protocolVersion = 1,
    agentCapabilities = { sessionCapabilities = { list = {} } },
  })
  MiniTest.expect.equality(callbacks, 1)

  restore_processes(original_system)
end

T["new"]["creates concurrent addressable sessions and exposes state"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    one = { provider = "test-service", command = "agent-one", args = {} },
    two = { provider = "test-service", command = "agent-two", args = {} },
  }))

  local first = start_ready_session(api, processes, "one", "/tmp/one")
  local second = start_ready_session(api, processes, "two", "/tmp/two")

  MiniTest.expect.equality(first:inspect(), {
    id = "session-1",
    name = "session-1",
    source = "new",
    agent = "one",
    acp_session_id = "one-acp",
    mcp = { servers = {}, status = "disabled" },
    status = "ready",
    working_dir = "/tmp/one",
    current_turn = 0,
    turn_options_changed = false,
    recording_pending = false,
    config_options = {},
    commands = {},
    compactions = {},
    skills_policy = "off",
    embedded_context = false,
  })
  MiniTest.expect.equality(second:inspect(), {
    id = "session-2",
    name = "session-2",
    source = "new",
    agent = "two",
    acp_session_id = "two-acp",
    mcp = { servers = {}, status = "disabled" },
    status = "ready",
    working_dir = "/tmp/two",
    current_turn = 0,
    turn_options_changed = false,
    recording_pending = false,
    config_options = {},
    commands = {},
    compactions = {},
    skills_policy = "off",
    embedded_context = false,
  })
  MiniTest.expect.equality(api:list_sessions(), { "session-1", "session-2" })
  MiniTest.expect.equality(api:get_session("session-1"), first)
  MiniTest.expect.equality(api:get_session("session-2"), second)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["snapshots the effective skill policy for each session"] = function()
  local processes, original_system = fake_processes()
  local definitions = {
    inherited = { provider = "test-service", command = "agent-inherited", args = {} },
    native = { provider = "test-service", command = "agent-native", args = {}, skills = { policy = "native" } },
  }
  local api = assert(new_api(definitions, "off"))

  local inherited = assert(api:create_session("inherited", { cwd = "/tmp/inherited" }))
  local native = assert(api:create_session("native", { cwd = "/tmp/native" }))
  definitions.inherited.skills = { policy = "inject" }

  MiniTest.expect.equality(inherited:inspect().skills_policy, "off")
  MiniTest.expect.equality(native:inspect().skills_policy, "native")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["starts inject sessions without an external parser dependency"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({
    deepseek = { provider = "test-service", command = "agent", skills = { policy = "inject" } },
  }))

  local session, err = api:create_session("deepseek")

  api:dispose()
  restore_processes(original_system)
  MiniTest.expect.equality(session ~= nil, true)
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(#processes, 1)
end

T["new"]["records embedded context support from agent capabilities"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  local session = assert(api:create_session("agent"))
  local process = processes[#processes]

  respond(process, 1, {
    protocolVersion = 1,
    agentCapabilities = { promptCapabilities = { embeddedContext = true } },
  })
  respond(process, 2, { sessionId = "agent-acp" })

  MiniTest.expect.equality(session:inspect().embedded_context, true)
  api:dispose()
  restore_processes(original_system)
end

T["new"]["tracks supported config options and replaces dependent options after a change"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local events = {}
  local session = assert(api:create_session("agent", {
    cwd = "/tmp/project",
    on_event = function(event)
      events[#events + 1] = event
    end,
  }))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, {
    sessionId = "agent-acp",
    configOptions = {
      {
        id = "model",
        name = "Model",
        category = "model",
        type = "select",
        currentValue = "small",
        options = { { value = "small", name = "Small" }, { value = "large", name = "Large" } },
      },
      { id = "brave", name = "Brave", type = "boolean", currentValue = false },
      { id = "future", name = "Future", type = "slider", currentValue = 3 },
    },
  })

  MiniTest.expect.equality(session:inspect().config_options, {
    {
      id = "model",
      name = "Model",
      category = "model",
      type = "select",
      current_value = "small",
      options = { { value = "small", name = "Small" }, { value = "large", name = "Large" } },
    },
    { id = "brave", name = "Brave", type = "boolean", current_value = false },
  })

  local changed
  assert(session:set_config_option("model", "large", function(options, err)
    changed = { options = options, error = err }
  end))
  MiniTest.expect.equality(session:inspect().status, "configuring")
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).params, {
    sessionId = "agent-acp",
    configId = "model",
    value = "large",
  })
  respond(process, 3, {
    configOptions = {
      {
        id = "model",
        name = "Model",
        category = "model",
        type = "select",
        currentValue = "large",
        options = { { value = "large", name = "Large" } },
      },
    },
  })
  MiniTest.expect.equality(changed.error, nil)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(changed.options, session:inspect().config_options)
  changed.options[1].name = "mutated callback value"
  MiniTest.expect.equality(session:inspect().config_options[1].name, "Model")
  MiniTest.expect.equality(events[#events].type, "config_options_changed")

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = 50, size = 100 },
  })
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "config_option_update",
      configOptions = {
        {
          id = "model",
          name = "Model",
          category = "model",
          type = "select",
          currentValue = "small",
          options = { { value = "small", name = "Small" } },
        },
      },
    },
  })
  MiniTest.expect.equality(session:inspect().config_options[1].current_value, "small")
  MiniTest.expect.equality(session:inspect().context.stale, true)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["holds Auto admission until the baseline pair is confirmed"] = function()
  local processes = fake_processes()
  local api = assert(new_api({
    agent = {
      provider = "test-service",
      command = "agent",
      auto = { model = "large", effort = "high" },
    },
  }))
  local events = {}
  local session = assert(api:create_session("agent", {
    on_event = function(event)
      events[#events + 1] = event
    end,
  }))
  local process = processes[#processes]
  local function options(model, effort)
    return {
      {
        id = "model",
        name = "Model",
        category = "model",
        type = "select",
        currentValue = model,
        options = { { value = "small", name = "Small" }, { value = "large", name = "Large" } },
      },
      {
        id = "effort",
        name = "Effort",
        category = "thought_level",
        type = "select",
        currentValue = effort,
        options = { { value = "medium", name = "Medium" }, { value = "high", name = "High" } },
      },
    }
  end
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "auto-session", configOptions = options("small", "medium") })
  wait_ready(session)
  local turn_id = assert(session:prompt("hello"))
  MiniTest.expect.equality(session:inspect().status, "admitting")
  MiniTest.expect.equality({ session:prompt("again") }, { nil, "session is not ready" })
  MiniTest.expect.equality({ session:set_config_option("model", "small") }, { nil, "session is not idle" })
  assert(nvim.wait(6000, function()
    return #process.writes >= 3
  end, 10))
  local first = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
  MiniTest.expect.equality(first.method, "session/set_config_option")
  MiniTest.expect.equality(first.params.configId, "model")
  respond(process, first.id, { configOptions = options("large", "medium") })
  local second = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
  MiniTest.expect.equality(second.method, "session/set_config_option")
  MiniTest.expect.equality(second.params.configId, "effort")
  respond(process, second.id, { configOptions = options("large", "high") })
  assert(nvim.wait(6000, function()
    return session:inspect().status == "prompting"
  end, 10))
  MiniTest.expect.equality(session:inspect().turn_identity.options, { model = "large", effort = "high" })
  MiniTest.expect.equality(session:inspect().auto_mode, "auto")
  local prompt = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
  MiniTest.expect.equality(prompt.method, "session/prompt")
  MiniTest.expect.equality(session:inspect().turn_id, turn_id)
  local settled
  for _, event in ipairs(events) do
    if event.type == "admission_settled" then
      settled = event.data
    end
  end
  MiniTest.expect.equality(settled and settled.result, "dispatched")
end

local function recorded_usage(session)
  local history
  session:usage_history(function(rows, err)
    assert(rows, err and err.message)
    history = rows
  end)
  assert(nvim.wait(6000, function()
    return history ~= nil
  end))
  return history
end

for _, path in ipairs({ "legacy", "calls", "both" }) do
  T["new"]["two commands, short reply and /status match native deltas via " .. path] = function()
    local turns = dofile(nvim.fn.getcwd() .. "/tests/fixtures/token_usage.lua")
    local processes = fake_processes()
    local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
    local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
    for _, turn in ipairs(turns) do
      local request = assert(submit(session, turn.prompt))
      for _, update in ipairs(turn.updates) do
        if path ~= "legacy" or update.sessionUpdate ~= "token_usage" then
          notification(process, "session/update", { sessionId = "agent-acp", update = update })
        end
      end
      respond(process, request, {
        stopReason = "end_turn",
        usage = path ~= "calls" and (turn.legacy or nvim.NIL) or nil,
        _meta = { quota = turn.quota or { token_count = nvim.NIL, model_usage = {} } },
      })
      MiniTest.expect.equality(session:inspect().usage, turn.expected)
      MiniTest.expect.equality(session:inspect().turn_identity.model, nil)
    end
    MiniTest.expect.equality(session:inspect().context.used, 10)
    local history = recorded_usage(session)
    MiniTest.expect.equality(#history, 3)
    for index, turn in ipairs(turns) do
      MiniTest.expect.equality(history[index].usage, turn.expected)
    end
  end
end

T["new"]["concurrent child prompts isolate measured calls through cancellation and RPC error"] = function()
  local _, processes, a, b = worker_pair()
  local process = processes[1]
  local function measure(id, total)
    notification(process, "session/update", {
      sessionId = id,
      update = { sessionUpdate = "token_usage", model = "runtime-label", usage = { totalTokens = total } },
    })
  end
  measure("a", 990)
  assert(submit(a, "one"))
  local first = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).id
  assert(submit(b, "two"))
  local second = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).id
  measure("a", 8)
  measure("b", 7)
  measure("unbound-child", 999)
  assert(a:cancel())
  measure("a", 2)
  respond(process, first, { stopReason = "cancelled" })
  measure("a", 991)
  respond_error(process, second, { code = -32603, message = "mock failure" })
  MiniTest.expect.equality(a:inspect().usage, { total_tokens = 10 })
  MiniTest.expect.equality(b:inspect().usage, { total_tokens = 7 })
  MiniTest.expect.equality(a:inspect().turn_identity.model, nil)
  MiniTest.expect.equality(recorded_usage(a)[1].usage, { total_tokens = 10 })
  MiniTest.expect.equality(recorded_usage(b)[1].usage, { total_tokens = 7 })
end

T["new"]["cold mock Resume ignores replay and keeps measured calls on a cancelled turn"] = function()
  local turns = dofile(nvim.fn.getcwd() .. "/tests/fixtures/token_usage.lua")
  local api = assert(new_api({
    mock = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        "tests/mock/init.lua",
        "-c",
        [[lua require("louiselm.dev.mock_agent").run(vim.json.decode(vim.env.MOCK_USAGE))]],
      },
      env = {
        MOCK_USAGE = nvim.json.encode({
          mode = "hold",
          replay_updates = turns[2].updates,
          prompt_updates = turns[1].updates,
        }),
      },
    },
  }))
  local session = assert(api:load_session("mock", "resumed"))
  wait_ready(session)
  MiniTest.expect.equality(session:inspect().usage, nil)
  assert(session:prompt("two commands"))
  assert(nvim.wait(6000, function()
    local context = session:inspect().context
    return context and context.used == 56
  end))
  assert(session:cancel())
  wait_ready(session)
  MiniTest.expect.equality(session:inspect().usage, turns[1].expected)
  MiniTest.expect.equality(recorded_usage(session)[1].usage, turns[1].expected)
end

T["new"]["Session snapshots replace across load and prompt without entering turn history"] = function()
  local turn = dofile(nvim.fn.getcwd() .. "/tests/fixtures/cumulative_usage.lua")
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session = assert(api:load_session("agent", "loaded"))
  local p = processes[1]
  local latest
  session:on(function(event)
    if event.type == "usage_updated" then
      latest = event.data.cumulative_usage
    end
  end)
  respond(p, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  local function send(update)
    notification(p, "session/update", { sessionId = "loaded", update = update })
  end
  for _, update in ipairs(turn.updates) do
    send(update)
  end
  respond(p, 2, { sessionId = "loaded" })
  wait_ready(session)
  MiniTest.expect.equality(session:inspect().usage, nil)
  local snapshot = assert(session:inspect().cumulative_usage)
  MiniTest.expect.equality(latest, snapshot)
  MiniTest.expect.equality(snapshot.total, {
    total_tokens = 2223,
    input_tokens = 3,
    output_tokens = 20,
    cached_read_tokens = 200,
    cached_write_tokens = 2000,
  })
  MiniTest.expect.equality(snapshot.models[1], { model = "example-main", usage = turn.expected })
  MiniTest.expect.equality(snapshot.models[2].usage.input_tokens, 2)
  latest.models[1].usage.input_tokens = 999
  MiniTest.expect.equality(session:inspect().cumulative_usage, snapshot)
  for _, path in ipairs({ "legacy", "calls" }) do
    local request = assert(submit(session, turn.prompt))
    for _, update in ipairs(turn.updates) do
      if path == "calls" or update.sessionUpdate == "usage_update" then
        send(update)
      end
    end
    respond(p, request, { stopReason = "end_turn", usage = path == "legacy" and turn.legacy or nil })
    MiniTest.expect.equality(session:inspect().usage, turn.expected)
    MiniTest.expect.equality(session:inspect().cumulative_usage, snapshot)
  end
  local history = recorded_usage(session)
  MiniTest.expect.equality(#history, 2)
  for _, row in ipairs(history) do
    MiniTest.expect.equality(row.usage, turn.expected)
  end
end

T["new"]["Session token reports respect omission, reset, null, partial splits and child isolation"] = function()
  local _, processes, a, b = worker_pair()
  local function report(id, value)
    notification(processes[1], "session/update", {
      sessionId = id,
      update = { sessionUpdate = "usage_update", used = 10, size = 100, cumulativeUsage = value },
    })
  end
  local part = { model = "part", usage = { totalTokens = 7, inputTokens = 5, cachedReadTokens = 2 } }
  report("a", { totalTokens = 10, models = { part } })
  report("b", { totalTokens = 42 })
  report("a", nil)
  local split = assert(a:inspect().cumulative_usage)
  MiniTest.expect.equality(split.total, { total_tokens = 10 })
  MiniTest.expect.equality(split.models[1].usage, { total_tokens = 7, cached_read_tokens = 2 })
  for _, invalid in ipairs({
    {},
    { totalTokens = 0.5 },
    { totalTokens = 2 ^ 53 },
    { totalTokens = 9, models = "bad" },
    { totalTokens = 14, models = { part, part } },
    { totalTokens = 6, models = { part } },
    { totalTokens = 8, cachedReadTokens = 1, models = { part } },
    { totalTokens = 7, cachedReadTokens = 3, models = { part } },
    { totalTokens = 9, models = { { model = "bad\nlabel", usage = part.usage } } },
    { totalTokens = 9, models = { { model = "bad", usage = { totalTokens = 1, inputTokens = 2 } } } },
  }) do
    report("a", invalid)
    MiniTest.expect.equality(a:inspect().cumulative_usage, split)
  end
  report("a", { totalTokens = 0, models = nvim.NIL })
  MiniTest.expect.equality(a:inspect().cumulative_usage, { total = { total_tokens = 0 } })
  report("a", nvim.NIL)
  MiniTest.expect.equality(a:inspect().cumulative_usage, nil)
  MiniTest.expect.equality(b:inspect().cumulative_usage, { total = { total_tokens = 42 } })
  MiniTest.expect.equality(a:inspect().context.used, 10)
end

T["new"]["turn coverage preserves zero and drops fields missing on any measured call"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local request = assert(submit(session, "partial"))
  -- Claude 0.120.1 src/token-usage.ts, ~/.cache/dotfiles-56pz.J2FgLEGK/fork2.log,
  -- da148170-57d0-4d7f-ab1d-a809361a9d17, token_usage and cumulativeUsage.
  -- Extra calls, omitted cache count and contradictory legacy response are synthetic.
  for _, write in ipairs({ 1, nvim.NIL, 1 }) do
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = {
        sessionUpdate = "token_usage",
        model = "runtime-label",
        usage = {
          totalTokens = 5,
          inputTokens = 4,
          cachedReadTokens = 0,
          cachedWriteTokens = write,
          outputTokens = 1,
          thoughtTokens = nvim.NIL,
          future = true,
        },
      },
    })
  end
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = 42, size = 100, cumulativeUsage = { totalTokens = 900 } },
  })
  respond(process, request, { stopReason = "end_turn", usage = { totalTokens = 17 } })
  MiniTest.expect.equality(session:inspect().usage, { total_tokens = 15, output_tokens = 3, cached_read_tokens = 0 })
  MiniTest.expect.equality(session:inspect().context.used, 42)
  MiniTest.expect.equality(session:inspect().turn_identity.model, nil)
end

T["new"]["only valid dispatched calls reach a disposed outcome"] = function()
  local directory = nvim.fn.tempname()
  local processes, system = fake_processes()
  local api =
    assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, { usage_directory = directory }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local function measure(total)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = { sessionUpdate = "token_usage", usage = { totalTokens = total } },
    })
  end
  local request = assert(submit(session, "unmeasured"))
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = 42, size = 100, cumulativeUsage = { totalTokens = 900 } },
  })
  respond(process, request, { stopReason = "end_turn", _meta = { quota = { token_count = { totalTokens = 99 } } } })
  MiniTest.expect.equality(session:inspect().usage, nil)

  assert(session:prompt("interrupted"))
  MiniTest.expect.equality(session:inspect().status, "preparing")
  measure(500)
  assert(nvim.wait(6000, function()
    return session:inspect().status == "prompting"
  end))
  measure(3)
  measure("invalid")
  measure(4)
  assert(session:dispose())
  measure(1000)
  local history = recorded_usage(session)
  MiniTest.expect.equality(history[1].usage, nil)
  MiniTest.expect.equality(history[2].usage, { total_tokens = 7 })
  local rows = system({
    "sqlite3",
    "-readonly",
    directory .. "/turns.sqlite3",
    "SELECT json_extract(data,'$.peer_response') FROM turn_events WHERE kind='outcome' AND json_extract(data,'$.outcome')='disposed'",
  }, { text = true }):wait()
  assert(rows.code == 0, rows.stderr)
  MiniTest.expect.equality(rows.stdout, "0\n")
end

T["new"]["tracks context cost and reported turn usage and ignores malformed telemetry"] = function()
  local processes, original_system = fake_processes()
  local events = {}
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  session:on(function(event)
    events[#events + 1] = event
  end)

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "usage_update",
      used = 180,
      size = 200,
      cost = { amount = 1.25, currency = "USD" },
    },
  })
  MiniTest.expect.equality(session:inspect().context, {
    used = 180,
    size = 200,
    percentage = 90,
    pressure = "high",
    stale = false,
  })
  MiniTest.expect.equality(session:inspect().cost, { amount = 1.25, currency = "USD" })
  MiniTest.expect.equality(events[#events].type, "usage_updated")

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = 150, size = 200 },
  })
  MiniTest.expect.equality(session:inspect().context.pressure, "elevated")
  MiniTest.expect.equality(session:inspect().cost, { amount = 1.25, currency = "USD" })
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = 160, size = 200, cost = nvim.NIL },
  })
  MiniTest.expect.equality(session:inspect().cost, nil)
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = 190, size = 200 },
  })
  MiniTest.expect.equality(session:inspect().context.pressure, "critical")

  local request_id = assert(submit(session, "hello"))
  respond(process, request_id, {
    stopReason = "end_turn",
    usage = { totalTokens = 30, inputTokens = 20, cachedReadTokens = 7, ignored = "future" },
  })
  MiniTest.expect.equality(session:inspect().usage, {
    total_tokens = 30,
    input_tokens = 20,
    cached_read_tokens = 7,
  })

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = -1, size = 0 },
  })
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().context.stale, true)
  MiniTest.expect.equality(session:inspect().context.pressure, "critical")
  MiniTest.expect.equality(events[#events].type, "usage_updated")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["ignores malformed usage_update telemetry when no context has ever arrived"] = function()
  local processes, original_system = fake_processes()
  local events = {}
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  session:on(function(event)
    events[#events + 1] = event
  end)

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = -1, size = 0 },
  })
  non_finite_usage(process)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().context, nil)
  MiniTest.expect.equality(session:inspect().cost, nil)
  MiniTest.expect.equality(#events, 0)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["rejects non-finite usage even when a decoder accepts it"] = function()
  local validation = require("louiselm.session.validation")
  for _, invalid in ipairs({ math.huge, 0 / 0 }) do
    for _, update in ipairs({
      { used = invalid, size = 10 },
      { used = 1, size = invalid },
      { used = 1, size = 10, cost = { amount = invalid, currency = "USD" } },
    }) do
      MiniTest.expect.equality({ validation.usage_update(update) }, { nil, nil, false })
    end
  end
end

T["new"]["accepts an over-full context window"] = function()
  -- Values captured from claude/ef254b92-acbf-44c3-84fd-3eedb982f46d at
  -- 2026-08-28T07:34:25.340Z, in
  -- ~/.local/state/acp-llm-adapter/proxy/sessions/ef254b92-acbf-44c3-84fd-3eedb982f46d/log.jsonl:
  -- the first mid-turn usage_update after session/load reports the agent's
  -- default 200k window before the turn result corrects it to the model's real
  -- 1M one, so `used` momentarily exceeds `size`.
  local processes, original_system = fake_processes()
  local events = {}
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  session:on(function(event)
    events[#events + 1] = event
  end)

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = 237031, size = 200000 },
  })

  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().context, {
    used = 237031,
    size = 200000,
    percentage = 100,
    pressure = "critical",
    stale = false,
  })
  MiniTest.expect.equality(events[#events].type, "usage_updated")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["rejects malformed reported turn usage"] = function()
  local processes, original_system = fake_processes()
  local events = {}
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  session:on(function(event)
    events[#events + 1] = event
  end)

  local request_id = assert(submit(session, "hello"))
  respond(process, request_id, {
    stopReason = "end_turn",
    usage = { totalTokens = "many" },
  })
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(events[#events].data.message, "ACP session/prompt returned malformed usage")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["normalizes null option descriptions and preserves choice text and false settings"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local ready
  local session = assert(api:create_session("agent", nil, function(value, err)
    ready = { session = value, error = err }
  end))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  local choices = { { value = "a", name = "A", description = "Details" }, { value = "b", name = "B" } }
  respond(process, 2, {
    sessionId = "new-acp",
    configOptions = {
      { id = "pick", name = "Pick", type = "select", description = nvim.NIL, currentValue = "a", options = choices },
      { id = "flag", name = "Flag", type = "boolean", description = nvim.NIL, currentValue = false },
    },
  })
  assert(nvim.wait(6000, function()
    return ready ~= nil
  end))
  MiniTest.expect.equality(ready.error, nil)
  MiniTest.expect.equality(ready.session, session)
  MiniTest.expect.equality(session:inspect().config_options, {
    { id = "pick", name = "Pick", type = "select", current_value = "a", options = choices },
    { id = "flag", name = "Flag", type = "boolean", current_value = false },
  })
end

T["new"]["rejects malformed option fields, duplicates and unavailable selections"] = function()
  local validate = require("louiselm.session.validation").config_options
  local choice = { value = "a", name = "A" }
  local option = { id = "pick", name = "Pick", type = "select", currentValue = "a", options = { choice } }
  local function rejects(overrides, message)
    local options, err = validate({ nvim.tbl_extend("force", option, overrides) })
    MiniTest.expect.equality({ options, err }, { nil, message })
  end
  local common = "config option has malformed common fields"
  local select_error = "select config option is malformed"
  for _, value in ipairs({ false, 1, {} }) do
    rejects({ description = value }, common)
    rejects({ options = { { value = "a", name = "A", description = value } } }, select_error)
  end
  rejects({ id = nvim.NIL }, common)
  rejects({ name = nvim.NIL }, common)
  rejects({ currentValue = nvim.NIL }, select_error)
  rejects({ options = { nvim.NIL } }, select_error)
  rejects({ options = { { value = nvim.NIL, name = "A" } } }, select_error)
  rejects({ options = { { value = "a", name = nvim.NIL } } }, select_error)
  rejects({ options = { choice, choice } }, select_error)
  rejects({ currentValue = "b" }, "select config option currentValue is not available")
  local options, err = validate({ option, option })
  MiniTest.expect.equality({ options, err }, { nil, "config option id is duplicated" })
end

T["new"]["rejects malformed supported config options during startup"] = function()
  local processes, original_system = fake_processes()
  local ready
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:create_session("agent", nil, function(value, err)
    ready = { session = value, error = err }
  end))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, {
    sessionId = "agent-acp",
    configOptions = { { id = "brave", name = "Brave", type = "boolean", currentValue = "yes" } },
  })

  MiniTest.expect.equality(ready.session, nil)
  MiniTest.expect.equality(ready.error:find("malformed configOptions", 1, true) ~= nil, true)
  MiniTest.expect.equality(session:inspect().status, "error")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["rejects option changes while prompting or waiting for permission"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  assert(submit(session, "hello"))
  MiniTest.expect.equality({ session:set_config_option("model", "large") }, { nil, "session is not idle" })

  local request = {
    jsonrpc = "2.0",
    id = 9,
    method = "session/request_permission",
    params = { sessionId = "agent-acp", options = { "allow", "deny" } },
  }
  process.options.stdout(nil, assert(Protocol.encode(request)) .. "\n")
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  MiniTest.expect.equality({ session:set_config_option("model", "large") }, { nil, "session is not idle" })
  assert(session:cancel())
  MiniTest.expect.equality(session:inspect().status, "cancelling")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["emits typed streamed events and completes a prompt"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local events = {}
  session:on(function(event)
    events[#events + 1] = event
  end)

  local completed
  local request_id = assert(submit(session, "hello", function(result, err)
    completed = { result = result, error = err }
  end))
  MiniTest.expect.equality(request_id, session:inspect().turn_id)
  MiniTest.expect.equality(#request_id, 32)
  MiniTest.expect.equality(session:inspect().status, "prompting")

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "agent_message_chunk",
      content = { type = "text", text = "hello" },
    },
  })
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "tool_call",
      toolCallId = "tool-1",
      status = "in_progress",
    },
  })
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "tool_call_update",
      toolCallId = "tool-1",
      status = "completed",
    },
  })
  respond(process, request_id, { stopReason = "end_turn" })

  local streamed = {}
  for _, event in ipairs(events) do
    if event.type ~= "state_changed" and event.type ~= "recording_changed" then
      streamed[#streamed + 1] = event
    end
  end
  MiniTest.expect.equality(
    nvim.tbl_map(function(event)
      return event.type
    end, streamed),
    {
      "admission_decided",
      "admission_settled",
      "prompt_dispatched",
      "chunk",
      "tool_call_started",
      "tool_call_finished",
      "turn_done",
    }
  )
  MiniTest.expect.equality(streamed[2].data.turn_id, request_id)
  MiniTest.expect.equality(streamed[2].data.result, "dispatched")
  MiniTest.expect.equality(streamed[3].data.turn_id, request_id)
  MiniTest.expect.equality(streamed[3].data.prompt, { { type = "text", text = "hello" } })
  MiniTest.expect.equality(streamed[4].data.content.text, "hello")
  MiniTest.expect.equality(completed, { result = { stopReason = "end_turn" }, error = nil })
  MiniTest.expect.equality(session:inspect().status, "ready")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["tracks AIR session failure revisions and clears the warning on progress"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local events = {}
  session:on(function(event)
    events[#events + 1] = event
  end)

  local request_id = assert(submit(session, "hello"))
  local function failure(revision, title, version)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = {
        sessionUpdate = "session_info_update",
        _meta = {
          jetbrains = {
            air = {
              version = version or 1,
              sessionFailure = {
                id = "turn:error",
                revision = revision,
                category = "service",
                severity = "warning",
                title = title,
                actions = {},
              },
            },
          },
        },
      },
    })
  end

  failure(2, "Retrying Claude, attempt 2 of 10.")
  MiniTest.expect.equality(session:inspect().session_failure, {
    id = "turn:error",
    revision = 2,
    severity = "warning",
    title = "Retrying Claude, attempt 2 of 10.",
  })

  failure(1, "stale")
  MiniTest.expect.equality(session:inspect().session_failure.title, "Retrying Claude, attempt 2 of 10.")

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "session_info_update",
      _meta = {
        jetbrains = {
          air = {
            version = 1,
            sessionFailure = { id = "bad", revision = 1, severity = "warning", title = 7 },
          },
        },
      },
    },
  })
  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(session:inspect().session_failure.title, "Retrying Claude, attempt 2 of 10.")

  failure(3, "unsupported", 2)
  MiniTest.expect.equality(session:inspect().session_failure.title, "Retrying Claude, attempt 2 of 10.")

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "agent_message_chunk",
      content = { type = "text", text = "recovered" },
    },
  })
  MiniTest.expect.equality(session:inspect().session_failure, nil)
  MiniTest.expect.equality(events[#events].type, "chunk")

  failure(3, "Retrying Claude, attempt 3 of 10.")
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "agent_thought_chunk",
      content = { type = "text", text = "thinking" },
    },
  })
  MiniTest.expect.equality(session:inspect().session_failure, nil)

  failure(4, "Retrying Claude, attempt 4 of 10.")
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "tool_call", toolCallId = "tool-1", status = "in_progress" },
  })
  MiniTest.expect.equality(session:inspect().session_failure, nil)

  failure(5, "Retrying Claude, attempt 5 of 10.")
  respond(process, request_id, { stopReason = "end_turn" })
  MiniTest.expect.equality(session:inspect().session_failure, nil)

  assert(submit(session, "again"))
  failure(6, "Retrying Claude, attempt 6 of 10.")
  assert(session:cancel())
  MiniTest.expect.equality(session:inspect().session_failure, nil)

  failure(7, "Retrying Claude, attempt 7 of 10.")
  session:dispose()
  MiniTest.expect.equality(session:inspect().session_failure, nil)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["keeps a bare Codex systemError from becoming a successful turn"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  MiniTest.finally(function()
    api:dispose()
    restore_processes(original_system)
  end)
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local events = {}
  session:on(function(event)
    events[#events + 1] = event
  end)

  local completed
  local request_id = assert(submit(session, "hello", function(result, err)
    completed = { result = result, error = err }
  end))

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "session_info_update",
      _meta = { codex = { threadStatus = { type = "systemError" } } },
    },
  })

  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(completed, nil)
  MiniTest.expect.equality(process.closed, false)

  -- Preserve the revoked-auth false-success protection from b60706a, even
  -- when the peer supplies no typed diagnostic with its end_turn response.
  respond(process, request_id, { stopReason = "end_turn" })
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(completed.result, nil)
  MiniTest.expect.equality(completed.error, "Codex agent reported a system error for this turn")
  MiniTest.expect.equality(session:inspect().session_failure.title, completed.error)
  MiniTest.expect.equality(process.closed, false)
  for _, event in ipairs(events) do
    MiniTest.expect.equality(event.type ~= "turn_done", true)
  end
end

for _, with_status in ipairs({ true, false }) do
  T["new"]["retains a typed failed turn and permits recovery; systemError=" .. tostring(with_status)] = function()
    -- systemError before completion: codex/01a0ae17-2bfd-7562-8afb-cc965aedc72b,
    -- ~/.local/state/acp-llm-adapter/proxy/sessions/<id>/log.jsonl:1571.
    -- LouiseLM killed that peer before its response. The following terminal
    -- metadata comes from the installed codex-acp build 46b2f984f61a887c,
    -- CodexAcpServer.ts:3287 and auth-error-events.test.ts:79, not a captured
    -- post-systemError response. Also exercise peers without that extension.
    local processes, original_system = fake_processes()
    local directory = nvim.fn.tempname()
    local api = assert(
      new_api(
        { agent = { provider = "test-service", command = "agent", args = {} } },
        nil,
        { usage_directory = directory }
      )
    )
    local timer = assert(nvim.uv.new_timer())
    MiniTest.finally(function()
      timer:stop()
      timer:close()
      api:dispose()
      restore_processes(original_system)
    end)
    local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
    local completions, errors, turns = {}, {}, {}
    session:on(function(event)
      if event.type == "error" then
        errors[#errors + 1] = event.data.message
      elseif event.type == "turn_done" then
        turns[#turns + 1] = event.data.stopReason
      end
    end)
    local turn_id = assert(submit(session, "hello", function(result, err)
      completions[#completions + 1] = { result = result, error = err }
    end))
    local title = "Selected model is at capacity. Please try a different model."
    local failure = { id = "turn:error", revision = 1, severity = "error", title = title, category = "service" }
    local result = {
      stopReason = "end_turn",
      usage = { totalTokens = 17 },
      _meta = { jetbrains = { air = { version = 1, sessionFailure = failure } } },
    }
    local response_was_fast = false
    timer:start(0, 0, function()
      response_was_fast = nvim.in_fast_event()
      if with_status then
        notification(process, "session/update", {
          sessionId = "agent-acp",
          update = {
            sessionUpdate = "session_info_update",
            _meta = { codex = { threadStatus = { type = "systemError" } } },
          },
        })
      end
      respond(process, turn_id, result)
    end)
    assert(nvim.wait(1000, function()
      return #completions > 0
    end, 10))
    MiniTest.expect.equality(response_was_fast, true)
    MiniTest.expect.equality(completions, { { error = title } })
    MiniTest.expect.equality(errors, { title })
    MiniTest.expect.equality(turns, {})
    MiniTest.expect.equality(process.closed, false)
    MiniTest.expect.equality(session:inspect().status, "ready")
    MiniTest.expect.equality(session:inspect().session_failure, failure)
    MiniTest.expect.equality(session:inspect().usage, { total_tokens = 17 })

    -- Duplicate wire responses must neither call back nor record twice.
    respond(process, turn_id, result)
    local flushed = false
    api:flush_recording(function(err)
      assert(err == nil)
      flushed = true
    end)
    assert(nvim.wait(6000, function()
      return flushed
    end, 10))
    local recorded = nvim
      .system({
        "sqlite3",
        "-json",
        directory .. "/turns.sqlite3",
        "SELECT data FROM turn_events WHERE kind='outcome'",
      }, { text = true })
      :wait()
    assert(recorded.code == 0, recorded.stderr)
    local rows = nvim.json.decode(recorded.stdout)
    MiniTest.expect.equality(#rows, 1)
    MiniTest.expect.equality(nvim.json.decode(rows[1].data), {
      outcome = "failed",
      peer_response = true,
      usage = { total_tokens = 17 },
    })
    MiniTest.expect.equality(#completions, 1)

    local options = {
      {
        id = "model",
        name = "Model",
        type = "select",
        currentValue = "busy",
        options = { { value = "busy", name = "Busy" }, { value = "available", name = "Available" } },
      },
    }
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = { sessionUpdate = "config_option_update", configOptions = options },
    })
    local config_id = assert(session:set_config_option("model", "available"))
    options[1].currentValue = "available"
    respond(process, config_id, { configOptions = options })
    local next_id = assert(submit(session, "retry", function(next_result, err)
      completions[#completions + 1] = { result = next_result, error = err }
    end))
    MiniTest.expect.equality(session:inspect().session_failure, nil)
    respond(process, next_id, { stopReason = "end_turn" })
    MiniTest.expect.equality(completions[2], { result = { stopReason = "end_turn" } })
    MiniTest.expect.equality(turns, { "end_turn" })
    MiniTest.expect.equality(errors, { title })
    MiniTest.expect.equality(session:inspect().status, "ready")
    MiniTest.expect.equality(session:inspect().acp_session_id, "agent-acp")
    MiniTest.expect.equality(process.closed, false)
  end
end

T["new"]["keeps one bounded capacity diagnostic across the prompt and attached Chat"] = function()
  -- Same captured systemError order and adapter response contract as above.
  -- Control characters and the oversized UTF-8 suffix are synthetic.
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local chat = assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local completed
  local id = assert(submit(session, "hello", function(result, err)
    completed = { result = result, error = err }
  end))
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "session_info_update", _meta = { codex = { threadStatus = { type = "systemError" } } } },
  })
  local title = "Selected model is at capacity.\r\nPlease try a different model.\0" .. string.rep("é", 300)
  local failure = { id = "turn:error", revision = 1, severity = "error", title = title }
  respond(process, id, {
    stopReason = "end_turn",
    _meta = { jetbrains = { air = { version = 1, sessionFailure = failure } } },
  })
  local prefix = "Selected model is at capacity. Please try a different model. "
  local expected = prefix .. string.rep("é", 255 - #prefix) .. "…"
  MiniTest.expect.equality(completed, { error = expected })
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().session_failure.title, expected)
  MiniTest.expect.equality(process.closed, false)
  assert(nvim.wait(1000, function()
    local lines = nvim.api.nvim_buf_get_lines(chat:buffer(), 0, -1, false)
    return nvim.tbl_contains(lines, "Error: " .. expected) and lines[2]:find(expected, 1, true) ~= nil
  end, 10))
end

for _, failure in ipairs({ { title = 7 }, false }) do
  T["new"]["rejects malformed terminal failure metadata of type " .. type(failure)] = function()
    local processes = fake_processes()
    local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
    local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
    local completed
    local id = assert(submit(session, "hello", function(result, err)
      completed = { result = result, error = err }
    end))
    respond(process, id, {
      stopReason = "end_turn",
      _meta = { jetbrains = { air = { version = 1, sessionFailure = failure } } },
    })
    MiniTest.expect.equality(completed.result, nil)
    MiniTest.expect.equality(completed.error, "ACP session/prompt returned malformed Session failure metadata")
    MiniTest.expect.equality(session:inspect().status, "error")
    MiniTest.expect.equality(process.closed, true)
  end
end

T["new"]["suppresses a failed turn callback when its error observer disposes the Session"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  MiniTest.finally(function()
    api:dispose()
    restore_processes(original_system)
  end)
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local callbacks, errors = 0, 0
  session:on(function(event)
    if event.type == "error" then
      errors = errors + 1
      assert(session:dispose())
    end
  end)
  local id = assert(submit(session, "hello", function()
    callbacks = callbacks + 1
  end))
  local response = {
    stopReason = "end_turn",
    _meta = {
      jetbrains = {
        air = {
          version = 1,
          sessionFailure = { id = "failure", revision = 1, severity = "error", title = "Capacity unavailable" },
        },
      },
    },
  }
  respond(process, id, response)
  respond(process, id, response)
  MiniTest.expect.equality(callbacks, 0)
  MiniTest.expect.equality(errors, 1)
  MiniTest.expect.equality(session:inspect().status, "disposed")
  MiniTest.expect.equality(process.closed, true)
end

T["new"]["does not mistake terminal warnings or unsupported failure extensions for turn failure"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  MiniTest.finally(function()
    api:dispose()
    restore_processes(original_system)
  end)
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  -- Idle/historical thread status must not poison the next accepted prompt.
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "session_info_update", _meta = { codex = { threadStatus = { type = "systemError" } } } },
  })
  for _, air in ipairs({
    { version = 1, sessionFailure = { id = "warning", revision = 1, severity = "warning", title = "Recovered" } },
    { version = 2, sessionFailure = "unsupported shape" },
  }) do
    local completion
    local id = assert(submit(session, "hello", function(result, err)
      completion = { result = result, error = err }
    end))
    local result = { stopReason = "end_turn", _meta = { jetbrains = { air = air } } }
    respond(process, id, result)
    MiniTest.expect.equality(completion, { result = result })
    MiniTest.expect.equality(session:inspect().status, "ready")
    MiniTest.expect.equality(session:inspect().session_failure, nil)
    MiniTest.expect.equality(process.closed, false)
  end
end

T["new"]["does not emit live user message echoes as replay events"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local events = {}
  session:on(function(event)
    events[#events + 1] = event
  end)

  assert(submit(session, "hello"))
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "user_message_chunk",
      content = { type = "text", text = "hello" },
    },
  })

  local user_chunks = {}
  for _, event in ipairs(events) do
    if event.type == "user_chunk" then
      user_chunks[#user_chunks + 1] = event
    end
  end
  MiniTest.expect.equality(#user_chunks, 0)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["headless prompts reach attached Chat once without consuming its draft"] = function()
  -- louiselm-jzw3h: the parent used Session:prompt after creating a visible
  -- child Chat. Model output arrived above the untouched AGENTS.md composer.
  -- The ACP echo/reply frames below are synthetic contract fixtures.
  local Chat = require("louiselm.ui.chat")
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local chat = assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false }))
  local path = nvim.fn.tempname() .. ".md"
  MiniTest.finally(function()
    chat:dispose()
    nvim.fn.delete(path)
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "AGENTS.md", text = "staged instructions" }))
  local view = chat.views[session:inspect().id]
  view.renderer:replace_prompt("[context: AGENTS.md] human draft\nsecond line")
  local dispatched = {}
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched[#dispatched + 1] = event
    end
  end)

  assert(session:prompt("cancelled before dispatch"))
  assert(session:cancel())
  wait_ready(session)
  MiniTest.expect.equality(dispatched, {})
  MiniTest.expect.equality(view.transcript:snapshot(), {})

  local turn_id = assert(submit(session, "delegated task\nwith details"))
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "user_message_chunk",
      content = { type = "text", text = "delegated task\nwith details" },
    },
  })
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "child answer" } },
  })
  respond(process, turn_id, { stopReason = "end_turn" })
  assert(nvim.wait(1000, function()
    return nvim.tbl_contains(nvim.api.nvim_buf_get_lines(chat:buffer(), 0, -1, false), "child answer")
  end, 10))

  local prompts, prompt_line, answer_line = 0, nil, nil
  for index, line in ipairs(nvim.api.nvim_buf_get_lines(chat:buffer(), 0, -1, false)) do
    if line == "> delegated task" then
      prompts, prompt_line = prompts + 1, index
    elseif line == "child answer" then
      answer_line = index
    end
  end
  MiniTest.expect.equality(prompts, 1)
  assert(prompt_line < answer_line)
  MiniTest.expect.equality(view.renderer:prompt_text(), "[context: AGENTS.md] human draft\nsecond line")
  MiniTest.expect.equality(view.draft.contexts, { { label = "AGENTS.md", text = "staged instructions" } })
  MiniTest.expect.equality(view.transcript:snapshot(), {
    { kind = "user", text = "delegated task\nwith details" },
    { kind = "assistant", text = "child answer" },
  })
  MiniTest.expect.equality(#dispatched, 1)
  MiniTest.expect.equality(dispatched[1].data.turn_id, turn_id)
  MiniTest.expect.equality(dispatched[1].data.prompt, { { type = "text", text = "delegated task\nwith details" } })

  local exported
  assert(chat:to_markdown(nil, path, function(written, err)
    assert(err == nil, err)
    exported = written
  end))
  assert(nvim.wait(1000, function()
    return exported ~= nil
  end, 10))
  local markdown = table.concat(nvim.fn.readfile(path), "\n")
  assert(markdown:find("## User\n\ndelegated task\nwith details", 1, true))

  -- Ordinary Chat submission still renders and records exactly once.
  local continued
  assert(session:queue_continue(session:queue_inspect().revision, function(ok, err)
    continued = assert(ok, err)
  end))
  assert(nvim.wait(6000, function()
    return continued
  end, 10))
  assert(chat:submit())
  assert(nvim.wait(6000, function()
    return #view.transcript:snapshot() == 3
  end, 10))
  local transcript = view.transcript:snapshot()
  MiniTest.expect.equality(#transcript, 3)
  MiniTest.expect.equality(transcript[3], {
    kind = "user",
    text = "human draft\nsecond line",
    markdown_text = "staged instructions\nhuman draft\nsecond line",
  })
  MiniTest.expect.equality(view.draft.contexts, {})
end

T["new"]["does not reopen a completed turn for late permission responses"] = function()
  -- This ordering is captured from the ACP proxy trace for
  -- `opencode/ses_fad1ec8d3ffeTYD4TzGM755ney` in
  -- ~/.local/state/acp-llm-adapter/proxy/sessions/ses_fad1ec8d3ffeTYD4TzGM755ney/log.jsonl:
  -- the session/prompt response arrives after permission request 9 and before request 10.
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local permissions = {}
  local completed
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)

  local request_id = assert(submit(session, "hello", function(result, err)
    completed = { result = result, error = err }
  end))
  local options = { "once", "always", "reject" }
  permission_request(process, "agent-acp", 7, options)
  assert(permissions[1].respond({ outcome = { outcome = "selected", optionId = "once" } }))
  permission_request(process, "agent-acp", 8, options)
  assert(permissions[2].respond({ outcome = { outcome = "cancelled" } }))
  permission_request(process, "agent-acp", 9, options)

  respond(process, request_id, { stopReason = "end_turn" })
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  MiniTest.expect.equality(completed, { result = { stopReason = "end_turn" }, error = nil })

  permission_request(process, "agent-acp", 10, options)
  MiniTest.expect.equality(permission_outcomes(process)[3], { id = 10, outcome = "cancelled" })
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  assert(permissions[3].respond({ outcome = { outcome = "selected", optionId = "once" } }))
  MiniTest.expect.equality(#permissions, 3)

  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 7, outcome = "selected" },
    { id = 8, outcome = "cancelled" },
    { id = 10, outcome = "cancelled" },
    { id = 9, outcome = "selected" },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["cancel settles an unfinished mock tool across Chat, transcript, history and phone"] = function()
  -- Codex ~/.local/state/acp-llm-adapter/proxy/sessions/01a24a4b-a176-75b0-a2d9-1821f19ba417/log.jsonl:1503-1507.
  -- No terminal tool update between cancel and the answer. Omit usage and idle telemetry.
  local api = assert(new_api({
    mock = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        "tests/mock/init.lua",
        "-c",
        [[lua require("louiselm.dev.mock_agent").run({ mode = "hold", prompt_updates = {
          { sessionUpdate = "tool_call", toolCallId = "t", title = "Read", status = "in_progress" }
        } })]],
      },
    },
  }))
  local session = assert(api:create_session("mock"))
  wait_ready(session)
  local chat =
    assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false, markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local phone = require("louiselm.phone_control.projection").new(function()
    return session:inspect().status
  end)
  local events = {}
  session:on(function(event)
    phone:record(event)
    if event.type == "tool_call_finished" or event.type == "turn_done" then
      events[#events + 1] = event.type
    end
  end)
  assert(session:prompt("read"))
  assert(nvim.wait(6000, function()
    return session:inspect().activity == "Read"
  end))
  assert(session:cancel())
  wait_ready(session)
  local history
  session:read_history({ before = 0, limit = 10, revision = 0 }, function(page, err)
    assert(page, err)
    history = page
  end)
  assert(nvim.wait(6000, function()
    return history ~= nil
  end))
  local lines = nvim.api.nvim_buf_get_lines(assert(chat:buffer()), 0, -1, false)
  local transcript = session.transcript:snapshot()
  local projected = assert(phone:page(0, 10, 0))
  MiniTest.expect.equality({
    nvim.tbl_contains(lines, "Read  Cancelled"),
    transcript[2].raw.status,
    history.entries[2].status,
    projected.entries[2].status,
  }, { true, "cancelled", "cancelled", "cancelled" })
  MiniTest.expect.equality({ #transcript, #history.entries, #projected.entries }, { 2, 2, 2 })
  MiniTest.expect.equality(events, { "tool_call_finished", "turn_done" })
  MiniTest.expect.equality(session:inspect().activity, nil)
end

T["new"]["only unfinished tools of the cancelling prompt need a finish"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local finishes = {}
  session:on(function(event)
    if event.type == "tool_call_finished" then
      finishes[#finishes + 1] = event.data.toolCallId .. ":" .. event.data.status
    end
  end)
  local function tool(id, status, title)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = { sessionUpdate = "tool_call_update", toolCallId = id, status = status, title = title },
    })
  end

  -- Synthetic prior turn, parallel calls, repeated cancel and late start.
  local prior = assert(submit(session, "prior"))
  tool("old", "in_progress")
  respond(process, prior, { stopReason = "end_turn" })
  local request = assert(submit(session, "cancel"))
  tool("done", "completed")
  tool("done", nil, "After completion")
  tool("pending", "pending")
  -- Claude ~/.local/state/acp-llm-adapter/proxy/sessions/c41cf028-4996-4e2e-961f-44e5a5b44ba3/log.jsonl:19104-19109.
  tool("peer", "in_progress")
  assert(session:cancel())
  assert(session:cancel())
  tool("peer", "failed")
  tool("pending", nil, "Updated")
  tool("late", "in_progress")
  MiniTest.expect.equality(finishes, { "done:completed", "peer:failed" })
  respond(process, request, { stopReason = "cancelled" })
  table.sort(finishes)
  MiniTest.expect.equality(finishes, { "done:completed", "late:cancelled", "peer:failed", "pending:cancelled" })
  MiniTest.expect.equality(session.transcript:snapshot()[5].raw.title, "Updated")

  local next_request = assert(submit(session, "agent cancels"))
  tool("next", "pending")
  respond(process, next_request, { stopReason = "cancelled" })
  MiniTest.expect.equality(finishes[5], "next:cancelled")
end

T["new"]["keeps the Session usable after a cancelled prompt reports null usage"] = function()
  -- Observed order and shapes: codex/01a074b2-a152-70b1-81eb-21ed37d04e7d,
  -- ~/.local/state/acp-llm-adapter/proxy/sessions/01a074b2-a152-70b1-81eb-21ed37d04e7d/log.jsonl:70-73.
  -- The account-limits notification between cancel and idle is unrelated and omitted.
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    timer:stop()
    timer:close()
    api:dispose()
    restore_processes(original_system)
  end)
  local completions, turns, errors = {}, {}, {}
  session:on(function(event)
    if event.type == "turn_done" then
      turns[#turns + 1] = event.data.stopReason
    elseif event.type == "error" then
      errors[#errors + 1] = event.data.message
    end
  end)
  local request_id = assert(submit(session, "hello", function(result, err)
    completions[#completions + 1] = { result = result, error = err }
  end))
  assert(session:cancel())
  MiniTest.expect.equality(session:inspect().status, "cancelling")
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).method, "session/cancel")

  local result = {
    stopReason = "cancelled",
    usage = nvim.NIL,
    _meta = { quota = { token_count = nvim.NIL, model_usage = {} } },
  }
  local response_was_fast = false
  timer:start(0, 0, function()
    response_was_fast = nvim.in_fast_event()
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = { sessionUpdate = "session_info_update", _meta = { codex = { threadStatus = { type = "idle" } } } },
    })
    respond(process, request_id, result)
  end)
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return #completions > 0
    end, 10),
    true
  )
  MiniTest.expect.equality(response_was_fast, true)
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().usage, nil)
  MiniTest.expect.equality(process.closed, false)
  MiniTest.expect.equality(completions, { { result = result } })
  MiniTest.expect.equality(turns, { "cancelled" })
  MiniTest.expect.equality(errors, {})

  local next_id = assert(submit(session, "one more thing", function(next_result, err)
    completions[#completions + 1] = { result = next_result, error = err }
  end))
  respond(process, next_id, { stopReason = "end_turn", usage = { totalTokens = 5 } })
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(session:inspect().usage, { total_tokens = 5 })
  MiniTest.expect.equality(session:inspect().acp_session_id, "agent-acp")
  MiniTest.expect.equality(#completions, 2)
  MiniTest.expect.equality(turns, { "cancelled", "end_turn" })
  MiniTest.expect.equality(errors, {})
  MiniTest.expect.equality(process.closed, false)
end

T["new"]["cancels and disposes without allowing late process results"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")

  assert(submit(session, "hello"))
  local sent, cancel_error = session:cancel()
  MiniTest.expect.equality(sent, true)
  MiniTest.expect.equality(cancel_error, nil)
  MiniTest.expect.equality(session:inspect().status, "cancelling")
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).method, "session/cancel")

  session:dispose()
  MiniTest.expect.equality(session:inspect().status, "disposed")
  MiniTest.expect.equality(api:get_session("session-1"), nil)
  process.on_exit({ code = 1, signal = 0, stdout = "", stderr = "crashed" })
  MiniTest.expect.equality(session:inspect().status, "disposed")

  restore_processes(original_system)
end

T["new"]["publishes disposal once with its reason before ignoring late events"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local changes = {}
  local chat = assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  session:on(function(event)
    if event.type == "state_changed" then
      changes[#changes + 1] = { event.data.status, event.data.previous_status, session:inspect().disposal_reason }
    end
  end)
  assert(session:dispose("Timed out after 1 hour"))
  assert(session:dispose("must not replace the first reason"))
  process.on_exit({ code = 137, signal = 0, stdout = "", stderr = "" })
  MiniTest.expect.equality(changes, { { "disposed", "ready", "Timed out after 1 hour" } })
  MiniTest.expect.equality(session:inspect().disposal_reason, "Timed out after 1 hour")
  MiniTest.expect.equality(api:list_sessions(), {})
  assert(nvim.wait(1000, function()
    local header = nvim.api.nvim_buf_get_lines(chat:buffer(), 1, 2, false)[1]
    return header:find("status=disposed · display=Timed out after 1 hour", 1, true) ~= nil
  end, 1))
  local bar = nvim.api.nvim_eval_statusline(nvim.wo.winbar, { use_winbar = true, maxwidth = 300 }).str
  assert(bar:find("Resume this Session", 1, true))
end

T["new"]["rejects unsafe disposal reasons before changing state"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  local session = start_ready_session(api, processes, "agent", "/tmp/project")
  for _, reason in ipairs({ "", "two\nlines", "carriage\rreturn", "nul\0byte", false }) do
    local disposed, err = session:dispose(reason)
    MiniTest.expect.equality(disposed, false)
    assert(err)
    MiniTest.expect.equality(session:inspect().status, "ready")
  end
end

T["new"]["rejects unsupported agent requests but ignores notifications"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local _, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local writes_before = #process.writes

  local request = assert(Protocol.request(9, "session/unsupported", { sessionId = "agent-acp" }))
  process.options.stdout(nil, assert(Protocol.encode(request)) .. "\n")
  MiniTest.expect.equality(#process.writes, writes_before + 1)
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))), {
    jsonrpc = "2.0",
    id = 9,
    error = { code = -32601, message = "Method not found" },
  })

  notification(process, "session/unsupported", { sessionId = "agent-acp" })
  MiniTest.expect.equality(#process.writes, writes_before + 1)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["routes sparse Codex MCP approvals through explicit decisions and cancellation"] = function()
  -- Captured order/shape: codex_mcp_qa/01a11558-9567-78e3-af85-3088d7b3b7cd,
  -- ~/.local/state/acp-llm-adapter/proxy/sessions/<session-id>/log.jsonl:37-40.
  -- Tool call precedes sparse permission request id 0; irrelevant option metadata
  -- is omitted. Successful decisions/cancellation below are regression scenarios,
  -- not observed in that failed live turn.
  local processes = fake_processes()
  local root = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }, nil, {
    permission_store = assert(Permission.store(nvim.fs.joinpath(root, "permissions.json"))),
  }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    timer:stop()
    timer:close()
  end)
  ---@type louiselm.session.PermissionEvent[]
  local permissions = {}
  local tool_calls = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "tool_call_started" then
      tool_calls[#tool_calls + 1] = event.data
    end
  end)
  local tool_id = "exec-02ec4270-7664-4772-8528-91be2d8ad0a4"
  for index, choice in ipairs({ "cancel", "allow_once", "allow_session", "allow_always", "cancel_turn" }) do
    local prompt_id = assert(submit(session, "MCP permission regression"))
    local fast = false
    local writes_before = #process.writes
    timer:start(0, 0, function()
      fast = nvim.in_fast_event()
      notification(process, "session/update", {
        sessionId = "agent-acp",
        update = {
          sessionUpdate = "tool_call",
          toolCallId = tool_id,
          title = "mcp.audit.stdio_echo",
          kind = "execute",
          status = "in_progress",
        },
      })
      process.options.stdout(nil, assert(Protocol.encode(assert(Protocol.request(0, "session/request_permission", {
        sessionId = "agent-acp",
        toolCall = { toolCallId = tool_id, kind = "execute", status = "pending" },
        _meta = { is_mcp_tool_approval = true },
        options = {
          { optionId = "allow_once", name = "Allow", kind = "allow_once" },
          { optionId = "allow_session", name = "Allow for this session", kind = "allow_always" },
          { optionId = "allow_always", name = "Always allow", kind = "allow_always" },
          { optionId = "cancel", name = "Cancel", kind = "reject_once" },
        },
      })))) .. "\n")
    end)
    assert(nvim.wait(1000, function()
      return #permissions == index or #process.writes > writes_before
    end, 10))
    MiniTest.expect.equality(fast, true)
    MiniTest.expect.equality(#process.writes, writes_before)
    MiniTest.expect.equality(session:inspect().status, "waiting_permission")
    MiniTest.expect.equality(tool_calls[index].title, "mcp.audit.stdio_echo")
    local permission = assert(permissions[index])
    MiniTest.expect.equality(permission.data.operation, { kind = "unknown" })
    MiniTest.expect.equality(permission.data.toolCall, { toolCallId = tool_id, kind = "execute", status = "pending" })
    local outcome = { outcome = "selected", optionId = choice }
    if choice == "cancel_turn" then
      assert(session:cancel())
      outcome = { outcome = "cancelled" }
      MiniTest.expect.equality(
        permission.respond({ outcome = { outcome = "selected", optionId = "allow_once" } }),
        false
      )
    else
      assert(permission.respond({ outcome = outcome }))
    end
    MiniTest.expect.equality(#process.writes, writes_before + (choice == "cancel_turn" and 2 or 1))
    MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))), {
      jsonrpc = "2.0",
      id = 0,
      result = { outcome = outcome },
    })
    respond(process, prompt_id, { stopReason = choice == "cancel_turn" and "cancelled" or "end_turn" })
    wait_ready(session)
    MiniTest.expect.equality(assert(api:list_permissions()), {})
    MiniTest.expect.equality(nvim.uv.fs_stat(nvim.fs.joinpath(root, "permissions.json")), nil)
  end
end

T["new"]["publishes permission requests with a response function"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)

  local request = {
    jsonrpc = "2.0",
    id = 9,
    method = "session/request_permission",
    params = { sessionId = "agent-acp", options = { "allow", "deny" } },
  }
  process.options.stdout(nil, assert(Protocol.encode(request)) .. "\n")

  MiniTest.expect.equality(permission.data.options, { "allow", "deny" })
  MiniTest.expect.equality(permission.data.request_id, 9)
  local sent, send_error = permission.respond({ outcome = { outcome = "cancelled" } })
  MiniTest.expect.equality(sent, true)
  MiniTest.expect.equality(send_error, nil)
  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).id, 9)

  api:dispose()
  restore_processes(original_system)
end

local function permission_session(policy)
  local processes = fake_processes()
  local root = nvim.fn.tempname()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }, nil, {
    usage_directory = root,
    permission_store = assert(Permission.store(nvim.fs.joinpath(root, "permissions.json"))),
  }))
  local session = assert(api:create_session("agent", { cwd = nvim.fn.getcwd(), permission_policy = policy }))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "agent-acp" })
  local permissions = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)
  return session, process, api, permissions
end

T["new"]["a later handler can answer the mock Agent after on_event throws"] = function()
  local api = assert(new_api({
    mock = {
      provider = "test",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-i",
        "NONE",
        "-u",
        "tests/mock/init.lua",
        "-c",
        [[lua require("louiselm.dev.mock_agent").run({ mode = "permission" })]],
      },
    },
  }))
  local first, second, completed = 0, 0, 0
  local late, answer, diagnostic
  local session = assert(api:create_session("mock", {
    cwd = nvim.fn.getcwd(),
    on_event = function(event)
      if event.type == "permission_requested" then
        first = first + 1
        late = event.respond
        error("private handler failure")
      end
    end,
  }))
  session:on(function(event)
    if event.type == "permission_requested" then
      second = second + 1
      answer = event.respond
    elseif event.type == "listener_failed" then
      diagnostic = event.data
    end
  end)
  wait_ready(session)
  assert(session:prompt("invented", function()
    completed = completed + 1
  end))
  assert(nvim.wait(6000, function()
    return first > 0
  end))
  MiniTest.expect.equality({ first, second, completed, session:inspect().status }, { 1, 1, 0, "waiting_permission" })
  MiniTest.expect.equality(diagnostic, {
    event_type = "permission_requested",
    message = "A Session event listener failed.",
  })
  MiniTest.expect.equality(late({ outcome = { outcome = "selected", optionId = "allow-once" } }), false)
  assert(answer({ outcome = { outcome = "cancelled" } }))
  wait_ready(session)
  MiniTest.expect.equality(completed, 1)
  MiniTest.expect.equality(session:queue_inspect().paused, false)
end

-- Synthetic queue. Answering 8 publishes 9, whose reply can publish 10
-- before the listener for 9 returns.
for _, timing in ipairs({ "before", "after" }) do
  T["new"]["a throw " .. timing .. " a reply leaves the next permission intact"] = function()
    local session, process, api, permissions = permission_session()
    local late
    session:on(function(event)
      if event.type == "permission_requested" and event.data.request_id == 9 then
        late = event.respond
        if timing == "after" then
          late({ outcome = { outcome = "selected", optionId = "deny" } })
        end
        error("private tool input")
      end
    end)
    for id = 8, 10 do
      permission_request(process, "agent-acp", id, { "allow", "deny" })
    end
    MiniTest.expect.equality(#permissions, 1)
    assert(permissions[1].respond({ outcome = { outcome = "cancelled" } }))
    MiniTest.expect.equality(#permissions, 3)
    MiniTest.expect.equality(permissions[3].data.request_id, 10)
    MiniTest.expect.equality(session:inspect().status, "waiting_permission")
    MiniTest.expect.equality(late({ outcome = { outcome = "selected", optionId = "allow" } }), false)
    MiniTest.expect.equality(permission_outcomes(process), {
      { id = 8, outcome = "cancelled" },
      { id = 9, outcome = timing == "before" and "cancelled" or "selected" },
    })
    assert(permissions[3].respond({ outcome = { outcome = "cancelled" } }))
    MiniTest.expect.equality(#permission_outcomes(process), 3)
    MiniTest.expect.equality(assert(api:list_permissions()), {})
    MiniTest.expect.equality(session:inspect().status, "prompting")
  end
end

T["new"]["failure reporting malformed permissions cannot change automatic approval"] = function()
  local evaluations = 0
  local session, process, _, permissions = permission_session({
    name = "automatic",
    evaluate = function()
      evaluations = evaluations + 1
      return "allow"
    end,
  })
  session:on(function(event)
    if event.type == "permission_invalid" then
      error("private invalid offer")
    end
  end)
  local once = { optionId = "yes", kind = "allow_once" }
  permission_request(process, "agent-acp", 9, { once, once })
  permission_request(process, "agent-acp", 10, { once })
  MiniTest.expect.equality({ evaluations, #permissions }, { 1, 0 })
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 9, outcome = "cancelled" },
    { id = 10, outcome = "selected" },
  })
end

T["new"]["a failed listener cancellation write retires the request and reports the failure once"] = function()
  local session, process, _, permissions = permission_session()
  local attempts, errors = fail_permission_write(process, 9), {}
  session:on(function(event)
    if event.type == "permission_requested" then
      error("private failure")
    elseif event.type == "error" then
      errors[#errors + 1] = event.data.message
    end
  end)
  permission_request(process, "agent-acp", 9, { "allow", "deny" })
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(errors, { "permission write failed" })
  MiniTest.expect.equality(permissions[1].respond({ outcome = { outcome = "selected", optionId = "allow" } }), false)
  MiniTest.expect.equality(#attempts, 1)
  MiniTest.expect.equality(attempts[1].result, { outcome = { outcome = "cancelled" } })
end

-- Synthetic malformed offers (louiselm-uyhlv). Exercise the actual ACP replies
-- and store even if an interactive client would choose the ambiguous ID.
T["new"]["cancels duplicate permission IDs before a client can remember either decision"] = function()
  local session, process, api, permissions = permission_session()
  session:on(function(event)
    if event.type == "permission_requested" then
      assert(event.respond({ outcome = { outcome = "selected", optionId = "shared" } }))
    end
  end)
  local allow = { optionId = "shared", kind = "allow_always" }
  local deny = { optionId = "shared", kind = "reject_once" }
  local reject = { option_id = "shared", kind = "reject_always" }
  for id, options in ipairs({
    { allow, deny },
    { deny, allow },
    { reject, allow },
    { allow, reject },
    { reject, "shared" },
    { allow, "other", allow },
  }) do
    local writes = #process.writes
    permission_request(process, "agent-acp", id, options, { kind = "execute", rawInput = { command = "private" } })
    MiniTest.expect.equality(#process.writes, writes + 1)
    MiniTest.expect.equality(assert(Protocol.decode(process.writes[writes + 1]:sub(1, -2))), {
      jsonrpc = "2.0",
      id = id,
      result = { outcome = { outcome = "cancelled" } },
    })
    MiniTest.expect.equality(assert(api:list_permissions()), {})
  end
  MiniTest.expect.equality({ #permissions, session:inspect().status }, { 0, "ready" })
end

T["new"]["explains duplicate IDs before edit review without exposing tool data or creating Attention"] = function()
  local session, process, api = permission_session()
  local chat = assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  require("permission_attention")(chat)
  assert(chat:attach(session))
  local turn = assert(submit(session, "review an edit"))
  local buffer = assert(chat:buffer())
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    timer:stop()
    timer:close()
  end)
  local path = nvim.fn.tempname()
  local warnings = {}
  session:on(function(event)
    if event.type == "permission_invalid" then
      warnings[#warnings + 1] = event.data
    end
  end)
  timer:start(0, 0, function()
    permission_request(process, "agent-acp", 9, {
      { optionId = "private-id", kind = "allow_always" },
      { optionId = "private-id", kind = "reject_once" },
    }, { kind = "edit", rawInput = { path = path, old_text = "private old", new_text = "private new" } })
  end)
  assert(nvim.wait(1000, function()
    return #permission_outcomes(process) > 0 or session:inspect().status == "waiting_permission"
  end))
  MiniTest.expect.equality(permission_outcomes(process), { { id = 9, outcome = "cancelled" } })
  local message = "Permission request cancelled because the Agent sent duplicate option IDs."
  MiniTest.expect.equality(warnings, { { request_id = 9, message = message } })
  assert(nvim.wait(1000, function()
    return nvim.tbl_contains(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "Warning: " .. message)
  end))
  local text = table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
  assert(not text:find("private", 1, true) and not text:find(path, 1, true))
  MiniTest.expect.equality(chat.decisions:is_active(), false)
  MiniTest.expect.equality(assert(chat.attention).entries, {})
  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(session:queue_inspect().paused, false)
  respond(process, turn, { stopReason = "end_turn" })
  wait_ready(session)
end

T["new"]["unoffered permission selections cancel once and unblock the next decision"] = function()
  local _, process, api, permissions = permission_session()
  local options = { { optionId = "custom", kind = "agent_choice" }, { optionId = "yes", kind = "allow_always" } }
  for id = 9, 14 do
    permission_request(process, "agent-acp", id, options, { kind = "execute", rawInput = { command = "test" } })
  end
  for index, outcome in ipairs({
    { outcome = "selected", optionId = "elsewhere" },
    { outcome = "selected", optionId = false },
    { outcome = "selected", optionId = "yes", option_id = "custom" },
    { outcome = "cancelled", optionId = "yes" },
  }) do
    local event = assert(permissions[index])
    MiniTest.expect.equality({ event.respond({ outcome = outcome }) }, {
      false,
      "Permission request cancelled because the answer did not identify an offered option.",
    })
    MiniTest.expect.equality(event.respond({ outcome = { outcome = "cancelled" } }), false)
  end
  local rpc_error = { code = -32602, message = "invalid request" }
  assert(permissions[5].respond({ outcome = { outcome = "selected", optionId = "yes" } }, rpc_error))
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).error, rpc_error)
  assert(permissions[6].respond({ outcome = { outcome = "selected", optionId = "custom" } }))
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 9, outcome = "cancelled" },
    { id = 10, outcome = "cancelled" },
    { id = 11, outcome = "cancelled" },
    { id = 12, outcome = "cancelled" },
    { id = 14, outcome = "selected" },
  })
  MiniTest.expect.equality(assert(api:list_permissions()), {})
end

T["new"]["publishes overlapping permission requests one at a time"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  assert(submit(session, "hello"))
  local permissions = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)

  permission_request(process, "agent-acp", 9, { "allow", "deny" })
  permission_request(process, "agent-acp", 10, { "allow", "deny" })

  MiniTest.expect.equality(#permissions, 1)
  MiniTest.expect.equality(permissions[1].data.request_id, 9)
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")

  assert(permissions[1].respond({ outcome = { outcome = "selected", optionId = "allow" } }))
  MiniTest.expect.equality(#permissions, 2)
  MiniTest.expect.equality(permissions[2].data.request_id, 10)
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  MiniTest.expect.equality(
    { permissions[1].respond({ outcome = { outcome = "cancelled" } }) },
    { false, "permission request was already answered" }
  )

  assert(permissions[2].respond({ outcome = { outcome = "cancelled" } }))
  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 9, outcome = "selected" },
    { id = 10, outcome = "cancelled" },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["cancels every outstanding permission request when the turn is cancelled"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  assert(submit(session, "hello"))
  local permissions = {}
  local cancelled = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "permission_cancelled" then
      cancelled[#cancelled + 1] = event.data
    end
  end)

  permission_request(process, "agent-acp", 9, { "allow", "deny" })
  permission_request(process, "agent-acp", 10, { "allow", "deny" })
  assert(session:cancel())

  MiniTest.expect.equality(session:inspect().status, "cancelling")
  MiniTest.expect.equality(#permissions, 1)
  MiniTest.expect.equality(cancelled, { { request_ids = { 9, 10 } } })
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 9, outcome = "cancelled" },
    { id = 10, outcome = "cancelled" },
  })
  MiniTest.expect.equality(
    { permissions[1].respond({ outcome = { outcome = "selected", optionId = "allow" } }) },
    { false, "permission request was already answered" }
  )
  MiniTest.expect.equality(#permission_outcomes(process), 2)

  api:dispose()
  restore_processes(original_system)
end

-- Synthetic interleaving. The mock replies cancelled only after it receives
-- both session/cancel and the matching cancelled permission outcome.
T["new"]["cancels an in-flight mock permission before automatic approval"] = function()
  local ledger = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(ledger)
  end)
  local api = assert(new_api({
    mock = {
      provider = "test",
      command = "python3",
      args = { nvim.fn.getcwd() .. "/tests/mock/shared_delegation.py", ledger },
    },
  }))
  local session = assert(api:create_session("mock", {
    cwd = nvim.fn.getcwd(),
    permission_policy = {
      name = "automatic",
      evaluate = function()
        return "allow"
      end,
    },
  }))
  wait_ready(session)
  local completed
  session:on(function(event)
    if event.type == "prompt_dispatched" then
      assert(session:cancel())
    end
  end)
  assert(session:prompt("cancel", function(result, err)
    completed = { result, err }
  end))
  assert(nvim.wait(6000, function()
    return completed ~= nil
  end))
  MiniTest.expect.equality(completed, { { stopReason = "cancelled" } })
end

T["new"]["late permissions cannot reopen a cancelling turn"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local requested = 0
  session:on(function(event)
    if event.type == "permission_requested" then
      requested = requested + 1
    end
  end)
  assert(submit(session, "cancel"))
  assert(session:cancel())
  permission_request(process, "agent-acp", 9, { "allow", "deny" })
  MiniTest.expect.equality(
    { requested, session:inspect().status, permission_outcomes(process) },
    { 0, "cancelling", { { id = 9, outcome = "cancelled" } } }
  )
end

T["new"]["failed late permission cancellation fails the Session"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local failure
  assert(submit(session, "cancel", function(_, err)
    failure = err
  end))
  assert(session:cancel())
  fail_permission_write(process, 9)
  permission_request(process, "agent-acp", 9, { "allow", "deny" })
  MiniTest.expect.equality({ session:inspect().status, failure }, { "error", "permission write failed" })
end

T["new"]["reports failed cancellation and still retires every permission once"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local permissions, retired, errors, completions = {}, {}, {}, {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    elseif event.type == "permission_cancelled" then
      retired[#retired + 1] = event.data.request_ids
    elseif event.type == "error" then
      errors[#errors + 1] = event.data
    end
  end)
  assert(submit(session, "cancel", function(_, err)
    completions[#completions + 1] = err
  end))
  permission_request(process, "agent-acp", 9, { "allow" })
  permission_request(process, "agent-acp", 10, { "allow" })
  local attempts = fail_permission_write(process, 9)
  local ok, err = session:cancel()
  MiniTest.expect.equality(#attempts, 1)
  MiniTest.expect.equality(attempts[1].result, { outcome = { outcome = "cancelled" } })
  MiniTest.expect.equality(permission_outcomes(process), { { id = 10, outcome = "cancelled" } })
  MiniTest.expect.equality(retired, { { 9, 10 } })
  MiniTest.expect.equality(#permissions, 1)
  MiniTest.expect.equality(
    { permissions[1].respond({ outcome = { outcome = "selected", optionId = "allow" } }) },
    { false, "permission request was already answered" }
  )
  MiniTest.expect.equality({ ok, err }, { false, "permission write failed" })
  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(errors, { { message = err, can_continue = false } })
  MiniTest.expect.equality(completions, { err })
end

for _, kind in ipairs({ "malformed", "invalid policy", "automatic", "duplicate option ID" }) do
  T["new"]["reports failed permission reply for " .. kind] = function()
    local processes = fake_processes()
    local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
    local session = assert(api:create_session("agent", {
      cwd = "/tmp/project",
      permission_policy = {
        name = "test",
        evaluate = function()
          if kind == "invalid policy" then
            error("policy failed", 0)
          end
          return "allow"
        end,
      },
    }))
    local process = processes[1]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
    respond(process, 2, { sessionId = "agent-acp" })
    local errors = {}
    session:on(function(event)
      if event.type == "error" then
        errors[#errors + 1] = event.data
      end
    end)
    local attempts = fail_permission_write(process, 9)
    permission_request(process, kind == "malformed" and "other" or "agent-acp", 9, {
      { optionId = "once", kind = "allow_once" },
      kind == "duplicate option ID" and { optionId = "once", kind = "reject_once" } or nil,
    })
    MiniTest.expect.equality(#attempts, 1)
    if kind == "automatic" then
      MiniTest.expect.equality(attempts[1].result, { outcome = { outcome = "selected", optionId = "once" } })
    elseif kind == "duplicate option ID" then
      MiniTest.expect.equality(attempts[1].result, { outcome = { outcome = "cancelled" } })
    else
      MiniTest.expect.equality(attempts[1].error, {
        code = -32602,
        message = kind == "malformed" and "malformed ACP permission request"
          or "invalid ACP permission request: policy failed",
      })
    end
    MiniTest.expect.equality(errors, { { message = "permission write failed", can_continue = false } })
    MiniTest.expect.equality(session:inspect().status, "error")
  end
end

T["new"]["publishes pathless edit permission requests as generic decisions"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)

  local request = {
    jsonrpc = "2.0",
    id = 9,
    method = "session/request_permission",
    params = {
      sessionId = "agent-acp",
      toolCall = { toolCallId = "call-1", kind = "edit", status = "pending" },
      options = {
        { optionId = "allow-once", kind = "allow_once" },
        { optionId = "reject-once", kind = "reject_once" },
      },
    },
  }
  process.options.stdout(nil, assert(Protocol.encode(request)) .. "\n")

  assert(permission ~= nil, "pathless edit permission was not published")
  MiniTest.expect.equality(permission.data.operation, { kind = "unknown" })
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  assert(permission.respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
    outcome = { outcome = "selected", optionId = "allow-once" },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["attributes only matching sent permission rejections to failed tools"] = function()
  -- Synthetic interleaving, including rejection before the first tool update.
  local processes = fake_processes()
  for _, decision in ipairs({ "ask", "deny" }) do
    local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
    local session = assert(api:create_session("agent", {
      cwd = "/tmp/project",
      permission_policy = {
        name = "test",
        evaluate = function()
          return decision
        end,
      },
    }))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
    respond(process, 2, { sessionId = "agent-acp" })
    local turn = assert(submit(session, "example"))
    local asked, results = 0, {}
    session:on(function(event)
      if event.type == "tool_call_finished" then
        results[event.data.toolCallId] = event.tool_result
      elseif event.type == "permission_requested" then
        asked = asked + 1
        local id = event.data.toolCall.toolCallId
        local outcome = id == "dismiss" and { outcome = "cancelled" }
          or { outcome = "selected", optionId = id == "approve" and "yes" or "no" }
        assert(event.respond({ outcome = outcome }))
      end
    end)
    for index, id in ipairs({ "refused", "approve", "dismiss", "success" }) do
      process.options.stdout(
        nil,
        assert(Protocol.encode(assert(Protocol.request(index + 10, "session/request_permission", {
          sessionId = "agent-acp",
          toolCall = { toolCallId = id, kind = "execute", rawInput = { command = { "example" } } },
          options = { { optionId = "yes", kind = "allow_once" }, { optionId = "no", kind = "reject_once" } },
        })))) .. "\n"
      )
    end
    MiniTest.expect.equality(asked, decision == "ask" and 4 or 0)
    for _, id in ipairs({ "other", "refused", "approve", "dismiss", "success" }) do
      notification(process, "session/update", {
        sessionId = "agent-acp",
        update = {
          sessionUpdate = "tool_call_update",
          toolCallId = id,
          title = id,
          status = id == "success" and "completed" or "failed",
        },
      })
    end
    respond(process, turn, { stopReason = "end_turn" })
    wait_ready(session)
    MiniTest.expect.equality(
      results.refused,
      { outcome = "denied", executed = false, reason = decision == "ask" and "operator" or "policy" }
    )
    local text = require("louiselm.session.transcript").render_compact(session.transcript:snapshot(), session:inspect())
    for id, status in pairs({
      other = "failed",
      refused = "denied",
      approve = decision == "ask" and "failed" or "denied",
      dismiss = decision == "ask" and "failed" or "denied",
      success = "completed",
    }) do
      assert(text:find("**" .. id .. "** — " .. status, 1, true), text)
    end
  end
end

T["new"]["rejects malformed option lists before automatic approval or denial"] = function()
  local policy = assert(Permission.auto_approve_scoped({ commands = { { "allowed" } } }))
  local session, process = permission_session(policy)
  local allow = { optionId = "yes", kind = "allow_once" }
  local deny = { optionId = "no", kind = "reject_once" }
  local invalid = {
    { allow, deny, { option_id = "yes", kind = "reject_once" } },
    { allow, deny, { optionId = "no", kind = "reject_once" } },
    { allow, deny, { optionId = "other", option_id = "no" } },
    { allow, deny, { optionId = 1 } },
    { allow, deny, { optionId = "" } },
    { allow, deny, "" },
    { allow, deny, { name = "No ID" } },
    {},
    false,
  }
  for _, command in ipairs({ "allowed", "denied" }) do
    local tool = { kind = "execute", rawInput = { command = command } }
    for id, options in ipairs(invalid) do
      local writes = #process.writes
      permission_request(process, "agent-acp", id, options, tool)
      MiniTest.expect.equality(#process.writes, writes + 1)
      MiniTest.expect.equality(assert(Protocol.decode(process.writes[writes + 1]:sub(1, -2))).result, {
        outcome = { outcome = "cancelled" },
      })
    end
    permission_request(process, "agent-acp", 10, { allow, deny }, tool)
    MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
      outcome = { outcome = "selected", optionId = command == "allowed" and "yes" or "no" },
    })
  end
  MiniTest.expect.equality(session:inspect().status, "ready")
end

T["new"]["automatic approval asks before a lasting grant and denial cancels without a one-time refusal"] = function()
  local policy = assert(Permission.auto_approve_scoped({ commands = { { "allowed" } } }))
  local session, process, api, permissions = permission_session(policy)
  local tool = { kind = "execute", rawInput = { command = "allowed" } }
  local always = { optionId = "a", kind = "allow_always" }
  permission_request(process, "agent-acp", 9, { always }, tool)
  MiniTest.expect.equality(permission_outcomes(process), {})
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  MiniTest.expect.equality(permissions[1].data.options, { always })
  assert(permissions[1].respond({ outcome = { outcome = "cancelled" } }))
  tool.rawInput.command = "denied"
  permission_request(process, "agent-acp", 10, { always, { optionId = "d", kind = "reject_always" } }, tool)
  MiniTest.expect.equality(#permissions, 1)
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 9, outcome = "cancelled" },
    { id = 10, outcome = "cancelled" },
  })
  MiniTest.expect.equality(assert(api:list_permissions()), {})
end

T["new"]["automatically responds only to explicitly scoped permission requests"] = function()
  local processes, original_system = fake_processes()
  local policy = assert(Permission.policy("auto-approve-scoped", { paths = { "/tmp/project" } }))
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:create_session("agent", {
    cwd = "/tmp/project",
    permission_policy = policy,
  }))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "agent-acp" })
  local permission_event
  session:on(function(event)
    if event.type == "permission_requested" then
      permission_event = event
    end
  end)

  local request = {
    jsonrpc = "2.0",
    id = 9,
    method = "session/request_permission",
    params = {
      sessionId = "agent-acp",
      toolCall = { kind = "edit", rawInput = { path = "/tmp/project/init.lua" } },
      options = { { optionId = "allow-once", kind = "allow_once" } },
    },
  }
  process.options.stdout(nil, assert(Protocol.encode(request)) .. "\n")

  MiniTest.expect.equality(permission_event, nil)
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
    outcome = { outcome = "selected", optionId = "allow-once" },
  })

  assert(submit(session, "cancel"))
  assert(session:cancel())
  request.id = 10
  process.options.stdout(nil, assert(Protocol.encode(request)) .. "\n")
  MiniTest.expect.equality(permission_event, nil)
  MiniTest.expect.equality(session:inspect().status, "cancelling")
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 9, outcome = "selected" },
    { id = 10, outcome = "cancelled" },
  })

  api:dispose()
  restore_processes(original_system)
end

T["new"]["history follows queued permission replacement"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", nvim.fn.getcwd())
  local events = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      events[#events + 1] = event
    end
  end)
  local function request(id, title)
    process.options.stdout(nil, assert(Protocol.encode({
      jsonrpc = "2.0",
      id = id,
      method = "session/request_permission",
      params = {
        sessionId = "agent-acp",
        toolCall = { title = title, kind = "execute", rawInput = id == 9 and { command = { "make", "test" } } or {} },
        options = { { optionId = "allow", name = "Allow", kind = "allow_once" } },
      },
    })) .. "\n")
  end
  local function read(revision, subject)
    local page, err
    session:read_history(
      { before = 0, limit = 50, revision = revision or 0, subject = subject },
      function(value, failure)
        page, err = value, failure
      end
    )
    assert(nvim.wait(6000, function()
      return page ~= nil or err ~= nil
    end))
    return page, err
  end
  request(9, "First")
  request(10, "Second")
  local first = assert(read())
  MiniTest.expect.equality(first.current_permission.title, "First")
  MiniTest.expect.equality(first.current_permission.command, '["make","test"]')
  permission_request(process, "agent-acp", 11, { "shared", { option_id = "shared", kind = "reject_once" } })
  MiniTest.expect.equality(permission_outcomes(process), { { id = 11, outcome = "cancelled" } })
  MiniTest.expect.equality(assert(read(first.revision, first.subject)).current_permission, first.current_permission)
  assert(events[1].respond({ outcome = { outcome = "selected", optionId = "allow" } }))
  local _, stale = read(first.revision, first.subject)
  MiniTest.expect.equality(stale, "stale_subject")
  local second = assert(read())
  MiniTest.expect.equality(second.current_permission.title, "Second")
  MiniTest.expect.equality(second.current_permission.incomplete, true)
  local result, reason = session:answer_phone(second.subject, second.revision, second.revision, 1, {})
  MiniTest.expect.equality({ result, reason }, { "not_sent", "stale_subject" })
  assert(events[2].respond({ outcome = { outcome = "selected", optionId = "allow" } }))
  local page = assert(read())
  MiniTest.expect.equality(page.current_permission, nil)
  MiniTest.expect.equality(
    { session:answer_phone(page.subject, page.revision, page.revision, 1, {}) },
    { "not_sent", "stale_subject" }
  )
  MiniTest.expect.equality(#events, 2)
  api:dispose()
  restore_processes(original_system)
end

T["new"]["replays explicit lifetimes only through unique IDs even when labels and kinds repeat"] = function()
  local _, process, api, permissions = permission_session()
  for index, choice in ipairs({ { "reject", "deny", "session" }, { "allow", "allow", "always" } }) do
    local kind, decision, lifetime = unpack(choice)
    local tool = { kind = "execute", rawInput = { command = kind } }
    local once = { optionId = "once", kind = kind .. "_once", name = "Same" }
    local remember = { option_id = "Grant", kind = kind .. "_" .. lifetime, name = "Same" }
    permission_request(process, "agent-acp", 9, {
      once,
      { optionId = "grant", kind = remember.kind, name = "Same" },
      remember,
    }, tool)
    local answer = { outcome = { outcome = "selected", optionId = "Grant" } }
    assert(permissions[index].respond(answer))
    MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, answer)
    local rules = assert(api:list_permissions())
    MiniTest.expect.equality(#rules, index)
    local rule = assert(nvim.tbl_filter(function(item)
      return item.command[1] == kind
    end, rules)[1])
    MiniTest.expect.equality({ rule.decision, rule.lifetime }, { decision, lifetime })
    permission_request(process, "agent-acp", 10, { once, { optionId = "once", kind = "allow_always" } }, tool)
    MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
      outcome = { outcome = "cancelled" },
    })
    permission_request(process, "agent-acp", 11, { remember, once }, tool)
    MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
      outcome = { outcome = "selected", optionId = "once" },
    })
    MiniTest.expect.equality(#permissions, index)
    permission_request(process, "agent-acp", 12, { remember }, tool)
    if decision == "deny" then
      MiniTest.expect.equality(#permissions, index)
    else
      MiniTest.expect.equality(permissions[index + 1].data.remembered_decision, "allow")
      assert(permissions[index + 1].respond({ outcome = { outcome = "cancelled" } }))
    end
    MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
      outcome = { outcome = "cancelled" },
    })
    MiniTest.expect.equality(assert(api:list_permissions()), rules)
  end
end

T["new"]["remembers one whole shell string when the Agent omits the tool kind"] = function()
  local root = nvim.fn.tempname()
  local workspace = nvim.fs.joinpath(root, "workspace")
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }, nil, {
    permission_store = assert(Permission.store(nvim.fs.joinpath(root, "permissions.json"))),
  }))
  local session, process = start_ready_session(api, processes, "agent", workspace)
  local events = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      events[#events + 1] = event
    end
  end)
  local id = 20
  local function request(raw)
    id = id + 1
    process.options.stdout(nil, assert(Protocol.encode({
      jsonrpc = "2.0",
      id = id,
      method = "session/request_permission",
      params = {
        sessionId = "agent-acp",
        toolCall = { toolCallId = "call-" .. id, title = "Run", rawInput = raw },
        options = {
          { optionId = "once", kind = "allow_once" },
          { optionId = "always", kind = "allow_always" },
          { optionId = "no", kind = "reject_once" },
        },
      },
    })) .. "\n")
    return #events
  end
  local once = { outcome = { outcome = "selected", optionId = "once" } }

  MiniTest.expect.equality(request({ command = "git status", description = "Show changes" }), 1)
  assert(events[1].respond({ outcome = { outcome = "selected", optionId = "always" } }))
  MiniTest.expect.equality(assert(api:list_permissions())[1].command, { "git status" })
  MiniTest.expect.equality(request({ command = "git status", cwd = workspace }), 1)
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, once)

  for index, raw in ipairs({
    { command = "git status; rm -rf x" },
    { command = "git status", cwd = "/" },
    { command = "git status", dangerouslyDisableSandbox = true },
  }) do
    MiniTest.expect.equality(request(raw), index + 1)
    assert(events[index + 1].respond({ outcome = { outcome = "cancelled" } }))
  end
  api:dispose()
  restore_processes(original_system)
  nvim.fn.delete(root, "rf")
end

T["new"]["persists exact always choices and replays only through compatible option kinds"] = function()
  local root = nvim.fn.tempname()
  local state_path = nvim.fs.joinpath(root, "permissions.json")
  local processes, original_system = fake_processes()
  local store = assert(Permission.store(state_path))
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = { "serve" } } }, nil, {
    permission_store = store,
  }))
  local session, process = start_ready_session(api, processes, "agent", nvim.fs.joinpath(root, "workspace"))
  local permission_events = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permission_events[#permission_events + 1] = event
    end
  end)
  local function request(id, options)
    process.options.stdout(nil, assert(Protocol.encode({
      jsonrpc = "2.0",
      id = id,
      method = "session/request_permission",
      params = {
        sessionId = "agent-acp",
        toolCall = { kind = "execute", rawInput = { command = { "git", "status" } } },
        options = options,
      },
    })) .. "\n")
  end

  request(9, {
    { optionId = "allow-once", kind = "allow_once" },
    { optionId = "allow-always", kind = "allow_always" },
  })
  assert(permission_events[1].respond({ outcome = { outcome = "selected", optionId = "allow-always" } }))
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
    outcome = { outcome = "selected", optionId = "allow-always" },
  })
  local remembered = assert(api:list_permissions())
  MiniTest.expect.equality(#remembered, 1)
  MiniTest.expect.equality(remembered[1].command, { "git", "status" })
  MiniTest.expect.equality(remembered[1].adapter, { command = "agent", args = { "serve" } })

  request(10, { { optionId = "allow-once", kind = "allow_once" } })
  MiniTest.expect.equality(#permission_events, 1)
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
    outcome = { outcome = "selected", optionId = "allow-once" },
  })

  request(11, { { optionId = "custom", name = "Allow", kind = "custom" } })
  MiniTest.expect.equality(#permission_events, 2)
  assert(permission_events[2].respond({ outcome = { outcome = "cancelled" } }))

  local attempts = fail_permission_write(process, 12)
  request(12, { { optionId = "allow-once", kind = "allow_once" } })
  MiniTest.expect.equality(attempts[1].result, { outcome = { outcome = "selected", optionId = "allow-once" } })
  MiniTest.expect.equality(#permission_events, 2)
  MiniTest.expect.equality(session:inspect().status, "error")
  api:dispose()

  local reloaded_api =
    assert(new_api({ agent = { provider = "test-service", command = "agent", args = { "serve" } } }, nil, {
      permission_store = assert(Permission.store(state_path)),
    }))
  local reloaded, reloaded_process =
    start_ready_session(reloaded_api, processes, "agent", nvim.fs.joinpath(root, "workspace"))
  local replayed_event
  reloaded:on(function(event)
    if event.type == "permission_requested" then
      replayed_event = event
    end
  end)
  reloaded_process.options.stdout(nil, assert(Protocol.encode({
    jsonrpc = "2.0",
    id = 12,
    method = "session/request_permission",
    params = {
      sessionId = "agent-acp",
      toolCall = { kind = "execute", rawInput = { command = { "git", "status", "--short" } } },
      options = { { optionId = "once", kind = "allow_once" } },
    },
  })) .. "\n")

  MiniTest.expect.equality(replayed_event, nil)
  MiniTest.expect.equality(
    assert(Protocol.decode(reloaded_process.writes[#reloaded_process.writes]:sub(1, -2))).result,
    {
      outcome = { outcome = "selected", optionId = "once" },
    }
  )
  MiniTest.expect.equality(reloaded_api:revoke_permission(remembered[1].id), true)
  MiniTest.expect.equality(assert(reloaded_api:list_permissions()), {})
  reloaded_api:dispose()
  restore_processes(original_system)
  nvim.fn.delete(root, "rf")
end

T["new"]["applies a fresh always choice to permission requests already queued"] = function()
  local root = nvim.fn.tempname()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }, nil, {
    permission_store = assert(Permission.store(nvim.fs.joinpath(root, "permissions.json"))),
  }))
  local session, process = start_ready_session(api, processes, "agent", nvim.fs.joinpath(root, "workspace"))
  local permissions = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)
  local function request(id)
    process.options.stdout(nil, assert(Protocol.encode({
      jsonrpc = "2.0",
      id = id,
      method = "session/request_permission",
      params = {
        sessionId = "agent-acp",
        toolCall = { kind = "execute", rawInput = { command = { "git", "status" } } },
        options = {
          { optionId = "allow-once", kind = "allow_once" },
          { optionId = "allow-always", kind = "allow_always" },
        },
      },
    })) .. "\n")
  end

  assert(submit(session, "remember"))
  request(9)
  request(10)
  MiniTest.expect.equality(#permissions, 1)
  assert(permissions[1].respond({ outcome = { outcome = "selected", optionId = "allow-always" } }))

  MiniTest.expect.equality(#permissions, 1)
  MiniTest.expect.equality(permission_outcomes(process), {
    { id = 9, outcome = "selected" },
    { id = 10, outcome = "selected" },
  })
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
    outcome = { outcome = "selected", optionId = "allow-once" },
  })
  MiniTest.expect.equality(session:inspect().status, "prompting")

  assert(session:cancel())
  request(11)
  MiniTest.expect.equality(#permissions, 1)
  MiniTest.expect.equality(session:inspect().status, "cancelling")
  MiniTest.expect.equality(permission_outcomes(process)[3], { id = 11, outcome = "cancelled" })

  api:dispose()
  restore_processes(original_system)
  nvim.fn.delete(root, "rf")
end

T["new"]["asks again and cancels an always choice when permission state is malformed"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local state_path = nvim.fs.joinpath(root, "permissions.json")
  assert(nvim.fn.writefile({ "not json" }, state_path) == 0)
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }, nil, {
    permission_store = assert(Permission.store(state_path)),
  }))
  local session, process = start_ready_session(api, processes, "agent", root)
  local permission_event
  session:on(function(event)
    if event.type == "permission_requested" then
      permission_event = event
    end
  end)

  process.options.stdout(nil, assert(Protocol.encode({
    jsonrpc = "2.0",
    id = 9,
    method = "session/request_permission",
    params = {
      sessionId = "agent-acp",
      toolCall = { kind = "execute", rawInput = { command = { "git", "status" } } },
      options = { { optionId = "always", kind = "allow_always" } },
    },
  })) .. "\n")

  MiniTest.expect.equality(permission_event.data.permission_error, "permission state is not valid JSON")
  local sent, send_error = permission_event.respond({ outcome = { outcome = "selected", optionId = "always" } })
  MiniTest.expect.equality(sent, false)
  MiniTest.expect.equality(
    send_error,
    "permission choice was cancelled because it could not be remembered: permission state is not valid JSON"
  )
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).result, {
    outcome = { outcome = "cancelled" },
  })
  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(nvim.fn.readfile(state_path), { "not json" })
  api:dispose()
  restore_processes(original_system)
  nvim.fn.delete(root, "rf")
end

T["new"]["calls a prompt callback with the error when the agent crashes"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local completion
  assert(submit(session, "hello", function(result, err)
    completion = { result = result, error = err }
  end))

  process.on_exit({ code = 23, signal = 0, stdout = "", stderr = "boom" })

  MiniTest.expect.equality(completion.result, nil)
  MiniTest.expect.equality(completion.error, "agent process exited with code 23")
  MiniTest.expect.equality(session:inspect().status, "error")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["turns an unexpected agent exit into a session error event"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local event
  session:on(function(value)
    if value.type == "error" then
      event = value
    end
  end)

  process.on_exit({ code = 23, signal = 0, stdout = "", stderr = "boom" })

  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(event.session_id, "session-1")
  MiniTest.expect.equality(event.data.message, "agent process exited with code 23")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["appends buffered agent stderr to the exit error message"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local event
  session:on(function(value)
    if value.type == "error" then
      event = value
    end
  end)

  process.options.stderr(nil, "Error: opencode-ai's postinstall script was not run.\n")
  process.on_exit({ code = 1, signal = 0 })

  MiniTest.expect.equality(
    event.data.message,
    "agent process exited with code 1: Error: opencode-ai's postinstall script was not run."
  )

  api:dispose()
  restore_processes(original_system)
end

T["new"]["caps buffered agent stderr to the most recent output"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local event
  session:on(function(value)
    if value.type == "error" then
      event = value
    end
  end)

  process.options.stderr(nil, string.rep("a", 4096))
  process.options.stderr(nil, "TAIL")
  process.on_exit({ code = 1, signal = 0 })

  local prefix = "agent process exited with code 1: "
  MiniTest.expect.equality(#event.data.message, #prefix + 4096)
  MiniTest.expect.equality(event.data.message:sub(-4), "TAIL")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["fails a session that never completes the ACP handshake after the start timeout"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local scheduled
  local ready
  local session = assert(api:create_session("agent", {
    cwd = "/tmp/project",
    schedule = function(delay_ms, callback)
      scheduled = { delay_ms = delay_ms, callback = callback }
    end,
  }, function(value, err)
    ready = { session = value, error = err }
  end))
  local event
  session:on(function(value)
    if value.type == "error" then
      event = value
    end
  end)

  MiniTest.expect.equality(session:inspect().status, "starting")
  MiniTest.expect.equality(scheduled.delay_ms, 20000)

  scheduled.callback()

  MiniTest.expect.equality(session:inspect().status, "error")
  MiniTest.expect.equality(event.data.message, "Session startup made no progress for 20000ms")
  MiniTest.expect.equality(ready.session, nil)
  MiniTest.expect.equality(ready.error, "Session startup made no progress for 20000ms")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["ignores a stale start timeout after the Session becomes ready"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local scheduled
  local session = assert(api:create_session("agent", {
    cwd = "/tmp/project",
    schedule = function(delay_ms, callback)
      scheduled = { delay_ms = delay_ms, callback = callback }
    end,
  }))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "agent-acp" })
  MiniTest.expect.equality(session:inspect().status, "ready")

  scheduled.callback()

  MiniTest.expect.equality(session:inspect().status, "ready")

  api:dispose()
  restore_processes(original_system)
end

for _, responsive in ipairs({ false, true }) do
  T["new"]["resumes a silent prompt in the same Session; control responsive=" .. tostring(responsive)] = function()
    local processes, original_system = fake_processes()
    local schedule, advance = fake_clock()
    local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
    local session = assert(api:create_session("agent", { cwd = "/tmp/project", schedule = schedule }))
    local process = processes[#processes]
    respond(process, 1, { protocolVersion = 1, agentCapabilities = limits_capabilities() })
    respond(process, 2, { sessionId = "agent-acp" })

    local completion
    local completion_count = 0
    local errors = {}
    local chunks = 0
    session:on(function(event)
      if event.type == "error" then
        errors[#errors + 1] = event.data.message
      elseif event.type == "chunk" then
        chunks = chunks + 1
      end
    end)
    local request_id = assert(submit(session, "hello", function(result, err)
      completion_count = completion_count + 1
      completion = { result = result, error = err }
    end))

    -- Captured proxy sessions/01a089d3-192a-7091-8a22-8ee9d0da45fd/log.jsonl:666-674:
    -- thought -> >5m silence -> successful account-limit reads -> exit.
    -- OpenCode ses_f74032f54ffehPoLhL5Ffqhgok/log.jsonl:9176-9177 was fully silent.
    -- Payload text and subsequent recovery below are synthetic; only ordering is captured.
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = "working" } },
    })
    advance(360000)
    if responsive then
      local refreshed
      assert(api:refresh_agent_limits("agent", function(state, err)
        refreshed = { state = state, error = err }
      end))
      local request = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
      MiniTest.expect.equality(request.method, LIMITS_READ_METHOD)
      respond(process, request.id, { buckets = {}, unlimited = true })
      MiniTest.expect.equality(refreshed.error, nil)
      MiniTest.expect.equality(refreshed.state.status, "unlimited")
    end
    advance(360000)

    MiniTest.expect.equality(session:inspect().status, "prompting")
    MiniTest.expect.equality(process.closed, false)
    MiniTest.expect.equality(completion_count, 0)
    MiniTest.expect.equality(errors, {})

    local timer = assert(nvim.uv.new_timer())
    timer:start(0, 0, function()
      timer:close()
      notification(process, "session/update", {
        sessionId = "agent-acp",
        update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "recovered" } },
      })
      respond(process, request_id, { stopReason = "end_turn" })
      respond(process, request_id, { stopReason = "end_turn" })
    end)
    assert(nvim.wait(1000, function()
      return completion_count > 0
    end, 10))
    advance(3600000)

    MiniTest.expect.equality(session:inspect().status, "ready")
    MiniTest.expect.equality(session:inspect().acp_session_id, "agent-acp")
    MiniTest.expect.equality(completion, { result = { stopReason = "end_turn" } })
    MiniTest.expect.equality(completion_count, 1)
    MiniTest.expect.equality(chunks, 1)
    MiniTest.expect.equality(errors, {})
    local prompts = 0
    for _, write in ipairs(process.writes) do
      if assert(Protocol.decode(write:sub(1, -2))).method == "session/prompt" then
        prompts = prompts + 1
      end
    end
    MiniTest.expect.equality(prompts, 1)

    api:dispose()
    restore_processes(original_system)
  end
end

T["new"]["keeps silent turns cancellable and ignores results after disposal"] = function()
  local processes, original_system = fake_processes()
  local schedule, advance = fake_clock()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:create_session("agent", { cwd = "/tmp/project", schedule = schedule }))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "agent-acp" })

  local completion
  local completion_count = 0
  local request_id = assert(submit(session, "hello", function(result, err)
    completion_count = completion_count + 1
    completion = { result = result, error = err }
  end))
  advance(720000)
  assert(session:cancel())
  MiniTest.expect.equality(session:inspect().status, "cancelling")
  MiniTest.expect.equality(assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2))).method, "session/cancel")
  respond(process, request_id, { stopReason = "cancelled" })
  respond(process, request_id, { stopReason = "cancelled" })
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(completion, { result = { stopReason = "cancelled" } })
  MiniTest.expect.equality(completion_count, 1)

  request_id = assert(submit(session, "again", function()
    completion_count = completion_count + 1
  end))
  advance(720000)
  assert(session:cancel())
  assert(session:dispose())
  respond(process, request_id, { stopReason = "cancelled" })
  process.on_exit({ code = 1, signal = 0 })
  advance(720000)
  MiniTest.expect.equality(session:inspect().status, "disposed")
  MiniTest.expect.equality(process.closed, true)
  MiniTest.expect.equality(completion_count, 1)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["keeps a Session alive through a long human permission wait and subsequent silence"] = function()
  local processes, original_system = fake_processes()
  local schedule, advance = fake_clock()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:create_session("agent", {
    cwd = "/tmp/project",
    schedule = schedule,
  }))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "agent-acp" })
  local request_id = assert(submit(session, "hello"))
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "tool_call_update",
      toolCallId = "chatcmpl-tool-bedebab03551b987",
      title = "read",
      status = "in_progress",
    },
  })
  permission_request(process, "agent-acp", 9, { "allow", "deny" })
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")

  -- Captured OpenCode trace ses_f9a93a9f9ffeXz1SXPE1DLPAg3 stayed here
  -- beyond two watchdog windows while its permission picker was unanswered.
  advance(720000)
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  MiniTest.expect.equality(process.closed, false)

  assert(permission.respond({ outcome = { outcome = "selected", optionId = "allow" } }))
  MiniTest.expect.equality(session:inspect().status, "prompting")
  advance(720000)
  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(process.closed, false)

  respond(process, request_id, { stopReason = "end_turn" })
  advance(720000)
  MiniTest.expect.equality(session:inspect().status, "ready")

  api:dispose()
  restore_processes(original_system)
end

-- Simulated direct answer from louiselm-mpxt0. Replay order, malformed
-- blocks, plan changes and embedded resources are additional synthetic cases.
T["answer parts"] = MiniTest.new_set()

local function answer_chat(replay)
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session = replay and assert(api:load_session("agent", "a")) or assert(api:create_session("agent"))
  local process = processes[1]
  local chat =
    assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false, markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  if not replay then
    respond(process, 2, { sessionId = "a" })
    assert(submit(session, "read"))
  end
  local function update(data)
    notification(process, "session/update", { sessionId = "a", update = data })
  end
  local function lines()
    return table.concat(nvim.api.nvim_buf_get_lines(assert(chat:buffer()), 0, -1, false), "\n")
  end
  return session, process, update, lines
end

for _, replay in ipairs({ false, true }) do
  T["answer parts"]["safe labels in Chat and transcript, replay: " .. tostring(replay)] = function()
    local session, process, update, lines = answer_chat(replay)
    local chunks = 0
    session:on(function(event)
      if event.type == "chunk" then
        chunks = chunks + 1
      end
    end)
    for _, content in ipairs({
      { type = "image", data = "PRIVATE", mimeType = "image/png" },
      { type = "resource_link", uri = "https://PRIVATE.example/path?key=PRIVATE", name = "PRIVATE" },
      { type = "audio", data = "PRIVATE", mimeType = "audio/wav" },
      { type = "text", text = "done" },
    }) do
      update({ sessionUpdate = "agent_message_chunk", content = content })
    end
    update({ sessionUpdate = "plan", entries = { { content = "Check changes", status = "in_progress" } } })
    respond(process, replay and 2 or 3, replay and {} or { stopReason = "end_turn" })
    wait_ready(session)
    assert(nvim.wait(3000, function()
      return lines():find("done", 1, true) ~= nil
    end))
    local entries = session.transcript:snapshot()
    local answer = "[image] [resource link] [audio] done"
    MiniTest.expect.equality({ chunks, entries[#entries].text }, { 4, answer })
    assert(lines():find(answer, 1, true) and lines():find("Plan 0/1 · Check changes (in progress)", 1, true))
    assert(not lines():find("PRIVATE") and not nvim.json.encode(entries):find("PRIVATE"))
    MiniTest.expect.equality(#process.writes, replay and 2 or 3)
  end
end

T["answer parts"]["media only and broken links never fall back to raw fields"] = function()
  local session, process, update, lines = answer_chat(false)
  for _, content in ipairs({
    { type = "image", data = "PRIVATE", text = "PRIVATE" },
    { type = "resource_link", uri = {} },
    { type = "resource_link", uri = "broken\nPRIVATE" },
    { type = "resource_link", uri = "data:text/plain,PRIVATE" },
    { type = "resource", resource = { blob = "PRIVATE" } },
    { type = "audio", data = "PRIVATE" },
  }) do
    update({ sessionUpdate = "agent_message_chunk", content = content, text = "PRIVATE" })
  end
  respond(process, 3, { stopReason = "end_turn" })
  wait_ready(session)
  local answer = "[image] [invalid link] [invalid link] [resource link] [resource] [audio]"
  MiniTest.expect.equality(nvim.trim(session.transcript:snapshot()[2].text), answer)
  assert(nvim.wait(1000, function()
    return lines():find(answer, 1, true) ~= nil
  end))
  assert(not lines():find("PRIVATE"))
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
end

T["answer parts"]["plan replaces its bounded step, clears and cannot carry over"] = function()
  local session, process, update, lines = answer_chat(false)
  local function plan(entries, expected)
    update({ sessionUpdate = "plan", entries = entries })
    assert(
      nvim.wait(1000, function()
        return expected and lines():find(expected, 1, true) ~= nil or not expected and not lines():find("Plan ")
      end),
      "missing or stale plan"
    )
  end
  local first = { content = "Check\nfiles", status = "in_progress" }
  local next_step = { content = "Read " .. string.rep("é", 200) .. "PRIVATE", status = "pending" }
  plan({ first, next_step }, "Plan 0/2 · Check files (in progress)")
  first.status = "completed"
  plan({ first, next_step }, "Plan 1/2 · Read é")
  assert(not lines():find("Check files") and not lines():find("PRIVATE") and lines():find("… (next)", 1, true))
  next_step.status = "completed"
  plan({ first, next_step }, "Plan 2/2")
  assert(not lines():find("Read é"))
  plan({ { content = "See data:image/png;base64,PRIVATE", status = "in_progress" } }, "Plan 0/1")
  assert(not lines():find("PRIVATE"))
  plan({}, nil)
  plan({ { content = { data = "PRIVATE" }, status = "in_progress" } }, nil)
  plan({ first }, "Plan 1/1")
  respond(process, 3, { stopReason = "end_turn" })
  assert(submit(session, "second"))
  assert(nvim.wait(1000, function()
    return not lines():find("Plan ")
  end))
  assert(not lines():find("PRIVATE"))
end

local function session_activity(process, state, session_id)
  notification(process, "session/update", {
    sessionId = session_id or "agent-acp",
    update = {
      sessionUpdate = "session_info_update",
      _meta = { ["io.github.euri10.louiselm.sessionActivity"] = { version = 1, state = state } },
    },
  })
end

T["new"]["only completed live answers have an exact unread identity even without a view"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local function answer(text)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = text } },
    })
  end
  local first = assert(submit(session, "first"))
  answer("A")
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
  respond(process, first, { stopReason = "end_turn" })
  MiniTest.expect.equality(session:inspect().unread_turn_id, first)
  local second = assert(submit(session, "second"))
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
  session_activity(process, "running")
  answer("B")
  respond(process, second, { stopReason = "end_turn" })
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().unread_turn_id, second)
  local revision = session.history.revision
  local reads = {}
  local unsubscribe = session:on(function(event)
    reads[#reads + 1] = { event.type, event.data.turn_id }
  end)
  MiniTest.expect.equality(session:mark_answer_seen(first), false)
  MiniTest.expect.equality(session:inspect().unread_turn_id, second)
  MiniTest.expect.equality(session.history.revision, revision)
  assert(session:mark_answer_seen(second))
  assert(session.history.revision > revision)
  MiniTest.expect.equality(session:mark_answer_seen(second), false)
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
  unsubscribe()
  MiniTest.expect.equality(reads, { { "answer_seen", second } })
  local ids = { [first] = true, [second] = true }
  for _, text in ipairs({ "C", "D" }) do
    session_activity(process, "running")
    answer(text)
    MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
    session_activity(process, "idle")
    local state = session:inspect()
    local id = assert(state.unread_turn_id)
    assert(#id == 32 and id:match("^[0-9a-f]+$") and id ~= string.rep("0", 32) and not ids[id])
    ids[id] = true
    MiniTest.expect.equality(state.turn_id, second)
    MiniTest.expect.equality(session.transcript:snapshot()[state.unread_answer_index].text, text)
    session_activity(process, "idle")
    MiniTest.expect.equality(session:inspect().unread_turn_id, id)
  end
  session_activity(process, "running")
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
  session_activity(process, "running")
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "agent_message_chunk", content = { type = "image", data = "AA==" } },
  })
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
  local cancelled = assert(submit(session, "stop"))
  answer("partial")
  assert(session:cancel())
  respond(process, cancelled, { stopReason = "cancelled" })
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
  local last = assert(submit(session, "last"))
  answer("last")
  respond(process, last, { stopReason = "end_turn" })
  MiniTest.expect.equality(session:inspect().unread_turn_id, last)
  assert(session:dispose())
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
  MiniTest.expect.equality(session:mark_answer_seen(last), false)
end

T["new"]["loaded assistant history cannot become a fresh answer on idle"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session = assert(api:load_session("agent", "agent-acp", { cwd = "/tmp/project" }))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "history" } },
  })
  respond(process, 2, {})
  wait_ready(session)
  session_activity(process, "running")
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
end

-- Synthetic variants of the Claude background fixture, including unobserved prompt orderings.
local function rate_limit(process, info)
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "usage_update", used = 1, size = 10, _meta = { ["_claude/rateLimit"] = info } },
  })
end

T["new"]["only a terminal rejection without overage can stop a turn"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local errors = {}
  session:on(function(event)
    if event.type == "error" then
      errors[#errors + 1] = event.data.message
    end
  end)
  local rejected = { status = "rejected", resetsAt = 4102444800, overageStatus = "rejected", isUsingOverage = false }
  rate_limit(process, rejected)
  session_activity(process, "idle")
  for _, info in ipairs({
    "rejected",
    { status = "allowed" },
    { status = "allowed_warning" },
    { status = "rejected", isUsingOverage = true },
    { status = "rejected", overageInUse = true },
    { status = "rejected", overageStatus = "allowed" },
    { status = "rejected", overageStatus = "allowed_warning" },
    { status = "rejected", isUsingOverage = "false" },
    { status = "rejected", overageStatus = {} },
  }) do
    session_activity(process, "running")
    rate_limit(process, rejected)
    MiniTest.expect.equality(session:inspect().session_failure, nil)
    rate_limit(process, info)
    session_activity(process, "idle")
    MiniTest.expect.equality(session:inspect().session_failure, nil)
  end
  session_activity(process, "running")
  rate_limit(process, rejected)
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "continued" } },
  })
  session_activity(process, "idle")
  local cancelled = assert(submit(session, "cancel"))
  rate_limit(process, rejected)
  assert(session:cancel())
  respond(process, cancelled, { stopReason = "cancelled" })
  MiniTest.expect.equality(errors, {})
  local prompt = assert(submit(session, "limit"))
  session_activity(process, "running")
  rate_limit(process, rejected)
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().status, "prompting")
  respond(process, prompt, { stopReason = "end_turn" })
  MiniTest.expect.equality(errors, { "Usage limit reached" })
  MiniTest.expect.equality(session:inspect().session_failure.resets_at, rejected.resetsAt)
  for _, reset in ipairs({ "private", -1, 0.1, 1e30, {} }) do
    local next_prompt = assert(submit(session, "retry"))
    rate_limit(process, { status = "rejected", resetsAt = reset })
    respond(process, next_prompt, { stopReason = "end_turn" })
    local failure = assert(session:inspect().session_failure)
    MiniTest.expect.equality(failure.resets_at, nil)
    MiniTest.expect.equality(failure.title, "Usage limit reached")
  end
end

T["new"]["AIR errors beat fallback and idle, and settle exactly once with or without a prompt response"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local errors, done = {}, 0
  session:on(function(event)
    if event.type == "error" then
      errors[#errors + 1] = event.data.message
    elseif event.type == "turn_done" then
      done = done + 1
    end
  end)
  local failure = {
    id = "x",
    revision = 1,
    severity = "error",
    category = "limit",
    title = "Limit\nreached",
    resetsAt = "2100-01-01T00:00:00Z",
  }
  local meta = { jetbrains = { air = { version = 1, sessionFailure = failure } } }
  local function report()
    notification(
      process,
      "session/update",
      { sessionId = "agent-acp", update = { sessionUpdate = "session_info_update", _meta = meta } }
    )
  end
  for index, mode in ipairs({ "background", "notification", "both", "result" }) do
    local prompt = mode ~= "background" and assert(submit(session, "work"))
    session_activity(process, "running")
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "partial" } },
    })
    rate_limit(process, { status = "rejected" })
    if mode ~= "result" then
      report()
      report()
    end
    session_activity(process, "idle")
    if prompt then
      respond(process, prompt, { stopReason = "end_turn", _meta = mode ~= "notification" and meta or nil })
    end
    if mode == "background" then
      local warning = { id = "warning", revision = 1, severity = "warning", title = "Reconnecting" }
      notification(process, "session/update", {
        sessionId = "agent-acp",
        update = {
          sessionUpdate = "session_info_update",
          _meta = { jetbrains = { air = { version = 1, sessionFailure = warning } } },
        },
      })
    end
    MiniTest.expect.equality(#errors, index)
    MiniTest.expect.equality(errors[index], "Limit reached")
    MiniTest.expect.equality(done, 0)
    MiniTest.expect.equality(session:inspect().unread_turn_id, nil)
    MiniTest.expect.equality(session:inspect().session_failure.resets_at, 4102444800)
    notification(process, "session/update", {
      sessionId = "agent-acp",
      update = { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = "progress" } },
    })
    MiniTest.expect.equality(session:inspect().session_failure, nil)
  end
end

T["new"]["a rejected retry admission keeps the previous stop until dispatch"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  session_activity(process, "running")
  rate_limit(process, { status = "rejected" })
  session_activity(process, "idle")
  local failure = assert(session:inspect().session_failure)
  local reason
  assert(submit(
    session,
    "retry",
    function(_, err)
      reason = err
    end,
    nil,
    nil,
    function()
      return false, "refused"
    end
  ))
  MiniTest.expect.equality(reason, "refused")
  MiniTest.expect.equality(session:inspect().session_failure, failure)
end

T["new"]["permissions after turn completion require running work"] = function()
  local processes = fake_processes()
  local api = assert(new_api({ agent = { provider = "test", command = "agent" } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local prompt = assert(submit(session, "done"))
  respond(process, prompt, { stopReason = "end_turn" })
  permission_request(process, "agent-acp", 9, { "allow", "deny" })
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality(permission_outcomes(process), { { id = 9, outcome = "cancelled" } })
  session_activity(process, "running")
  permission_request(process, "agent-acp", 10, { "allow", "deny" })
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
end

T["new"]["tracks scheduled work separately from the completed client prompt"] = function()
  -- Reported ACP sequence: claude/f995461f-3871-4cd4-81d9-330b5a697424,
  -- proxy session log lines 26362 (end_turn), 26367 (new tool), 26382 (thought).
  -- Native result -> idle -> wakeup running -> idle verified with SDK 0.3.270,
  -- Session d860f6c9-e24e-406d-be16-5443f9b5303f, local simulated provider:
  -- /tmp/louiselm-claude-wakeup.ft5NG0/native-probe3.log; durable evidence in louiselm-gmcod.
  local processes, original_system = fake_processes()
  MiniTest.finally(function()
    restore_processes(original_system)
  end)
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local callbacks, completions = 0, 0
  session:on(function(event)
    if event.type == "turn_done" then
      completions = completions + 1
    end
  end)
  local request_id = assert(submit(session, "synthetic task", function()
    callbacks = callbacks + 1
  end))
  session_activity(process, "running")
  respond(process, request_id, { stopReason = "end_turn" })
  MiniTest.expect.equality(session:inspect().status, "running")
  MiniTest.expect.equality({ callbacks, completions }, { 1, 1 })
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().status, "ready")
  session_activity(process, "running")
  MiniTest.expect.equality(session:inspect().status, "running")
  MiniTest.expect.equality(Session.exit_verdict()[1].turn_active, true)
  MiniTest.expect.equality(session:prompt("overlap"), nil)
  local _, config_error = session:set_config_option("mode", "agent")
  MiniTest.expect.equality(config_error, "session is not idle")
  session_activity(process, "idle", "other-session")
  MiniTest.expect.equality(session:inspect().status, "running")
  session_activity(process, "requires_action")
  MiniTest.expect.equality(session:inspect().status, "running")
  permission_request(process, "agent-acp", 81, { "allow", "deny" })
  local writes = #process.writes
  MiniTest.expect.equality(session:mark_answer_seen(request_id), false)
  MiniTest.expect.equality(#process.writes, writes)
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  -- Cancellation answers pending permissions and waits for native idle.
  assert(session:cancel())
  MiniTest.expect.equality(session:inspect().status, "cancelling")
  local cancel = assert(Protocol.decode(process.writes[#process.writes]:sub(1, -2)))
  -- A permission cancellation response can follow the cancel notification.
  local saw_cancel = cancel.method == "session/cancel"
  for _, wire in ipairs(process.writes) do
    saw_cancel = saw_cancel or assert(Protocol.decode(wire:sub(1, -2))).method == "session/cancel"
  end
  MiniTest.expect.equality(saw_cancel, true)
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().status, "ready")
  MiniTest.expect.equality({ callbacks, completions, session:inspect().current_turn }, { 1, 1, 1 })
  MiniTest.expect.equality(Session.exit_verdict()[1].turn_active, false)
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "tool_call_update", toolCallId = "late", status = "completed" },
  })
  MiniTest.expect.equality(session:inspect().status, "ready")
end

T["new"]["native idle does not complete a pending prompt and late states cannot revive disposal"] = function()
  local processes, original_system = fake_processes()
  MiniTest.finally(function()
    restore_processes(original_system)
  end)
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local callbacks = 0
  local request_id = assert(submit(session, "synthetic task", function()
    callbacks = callbacks + 1
  end))
  session_activity(process, "running")
  session_activity(process, "idle")
  MiniTest.expect.equality({ session:inspect().status, callbacks }, { "prompting", 0 })
  respond(process, request_id, { stopReason = "end_turn" })
  MiniTest.expect.equality({ session:inspect().status, callbacks }, { "ready", 1 })
  assert(session:dispose())
  session_activity(process, "running")
  MiniTest.expect.equality(session:inspect().status, "disposed")
end

T["new"]["rejects malformed native activity without accepting a false idle"] = function()
  local processes, original_system = fake_processes()
  MiniTest.finally(function()
    restore_processes(original_system)
  end)
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  session_activity(process, "running")
  session_activity(process, false)
  MiniTest.expect.equality(session:inspect().status, "error")
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().status, "error")
end

T["new"]["activity preserves permissions and ignores replay and unsupported extensions"] = function()
  local processes, original_system = fake_processes()
  MiniTest.finally(function()
    restore_processes(original_system)
  end)
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local session = assert(api:load_session("agent", "agent-acp", { cwd = "/tmp/project" }))
  local process = processes[1]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = { loadSession = true } })
  session_activity(process, "running")
  rate_limit(process, { status = "rejected" })
  session_activity(process, "idle")
  respond(process, 2, {})
  wait_ready(session)
  MiniTest.expect.equality(session:inspect().session_failure, nil)
  MiniTest.expect.equality(session:inspect().status, "ready")
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "session_info_update",
      _meta = { ["io.github.euri10.louiselm.sessionActivity"] = { version = 2, state = "running" } },
    },
  })
  MiniTest.expect.equality(session:inspect().status, "ready")
  local permissions = {}
  session:on(function(event)
    if event.type == "permission_requested" then
      permissions[#permissions + 1] = event
    end
  end)
  session_activity(process, "running")
  permission_request(process, "agent-acp", 91, { "once", "reject" })
  assert(permissions[1].respond({ outcome = { outcome = "selected", optionId = "once" } }))
  MiniTest.expect.equality(session:inspect().status, "running")
  permission_request(process, "agent-acp", 92, { "once", "reject" })
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  assert(permissions[2].respond({ outcome = { outcome = "selected", optionId = "once" } }))
  MiniTest.expect.equality(session:inspect().status, "ready")
end

T["new"]["does not dispatch a prepared prompt over newly started autonomous work"] = function()
  -- Synthetic admission race, not claimed as observed peer ordering.
  local processes, original_system = fake_processes()
  MiniTest.finally(function()
    restore_processes(original_system)
  end)
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  session:on(function(event)
    if event.type == "state_changed" and event.data.status == "preparing" then
      session_activity(process, "running")
    end
  end)
  local failure
  assert(submit(session, "overlap", function(_, err)
    failure = err
  end))
  MiniTest.expect.equality({ session:inspect().status, type(failure) }, { "running", "string" })
  for _, wire in ipairs(process.writes) do
    MiniTest.expect.equality(assert(Protocol.decode(wire:sub(1, -2))).method ~= "session/prompt", true)
  end
end

T["new"]["configuration responses preserve independently reported activity"] = function()
  local processes, original_system = fake_processes()
  MiniTest.finally(function()
    restore_processes(original_system)
  end)
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent" } }))
  MiniTest.finally(function()
    api:dispose()
  end)
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local options = { { id = "enabled", name = "Enabled", type = "boolean", currentValue = false } }
  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "config_option_update", configOptions = options },
  })
  local id = assert(session:set_config_option("enabled", true))
  session_activity(process, "running")
  options[1].currentValue = true
  respond(process, id, { configOptions = options })
  MiniTest.expect.equality(session:inspect().status, "running")
  session_activity(process, "idle")
  MiniTest.expect.equality(session:inspect().status, "ready")
end

T["new"]["keeps a prompt alive when a tool completes before prolonged silence"] = function()
  local processes, original_system = fake_processes()
  local schedule, advance = fake_clock()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session = assert(api:create_session("agent", {
    cwd = "/tmp/project",
    schedule = schedule,
  }))
  local process = processes[#processes]
  respond(process, 1, { protocolVersion = 1, agentCapabilities = {} })
  respond(process, 2, { sessionId = "agent-acp" })
  local request_id = assert(submit(session, "hello"))

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "tool_call_update",
      toolCallId = "exec-8cc6a77c-9d77-4c32-9cc6-6b543d12e1bb",
      status = "completed",
    },
  })
  advance(720000)

  MiniTest.expect.equality(session:inspect().status, "prompting")
  MiniTest.expect.equality(process.closed, false)

  respond(process, request_id, { stopReason = "end_turn" })
  advance(720000)
  MiniTest.expect.equality(session:inspect().status, "ready")

  api:dispose()
  restore_processes(original_system)
end

T["new"]["honors a custom start_timeout_ms option"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local scheduled
  assert(api:create_session("agent", {
    cwd = "/tmp/project",
    start_timeout_ms = 500,
    schedule = function(delay_ms, callback)
      scheduled = { delay_ms = delay_ms, callback = callback }
    end,
  }))

  MiniTest.expect.equality(scheduled.delay_ms, 500)

  api:dispose()
  restore_processes(original_system)
end

T["new"]["rejects a negative start_timeout_ms session option"] = function()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, err = api:create_session("agent", { start_timeout_ms = -1 })
  MiniTest.expect.equality(session, nil)
  MiniTest.expect.equality(err, "session option start_timeout_ms must be a non-negative integer")
end

T["new"]["tracks advertised commands and replaces the cache on every update"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local events = {}
  session:on(function(event)
    events[#events + 1] = event
  end)

  MiniTest.expect.equality(session:inspect().commands, {})

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "available_commands_update",
      availableCommands = {
        { name = "grill-me", description = "Stress-test an idea" },
        { name = "plan", description = "Draft an execution plan" },
      },
    },
  })
  MiniTest.expect.equality(session:inspect().commands, {
    { name = "grill-me", description = "Stress-test an idea" },
    { name = "plan", description = "Draft an execution plan" },
  })
  MiniTest.expect.equality(events[#events].type, "commands_changed")
  MiniTest.expect.equality(events[#events].data.commands, session:inspect().commands)
  MiniTest.expect.equality(events[#events].data.diagnostics, {})

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "available_commands_update",
      availableCommands = { { name = "research", description = "Research the codebase" } },
    },
  })
  MiniTest.expect.equality(session:inspect().commands, { { name = "research", description = "Research the codebase" } })

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "available_commands_update", availableCommands = {} },
  })
  MiniTest.expect.equality(session:inspect().commands, {})

  api:dispose()
  restore_processes(original_system)
end

T["new"]["skips malformed advertised commands, diagnoses them, and keeps duplicates visible"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  local session, process = start_ready_session(api, processes, "agent", "/tmp/project")
  local events = {}
  session:on(function(event)
    events[#events + 1] = event
  end)

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = {
      sessionUpdate = "available_commands_update",
      availableCommands = {
        { name = "grill-me", description = "Stress-test an idea" },
        { name = "grill-me", description = "Stress-test an idea" },
        { name = "", description = "empty name" },
        { name = "no-description" },
        "not a table",
      },
    },
  })
  MiniTest.expect.equality(session:inspect().commands, {
    { name = "grill-me", description = "Stress-test an idea" },
    { name = "grill-me", description = "Stress-test an idea" },
  })
  MiniTest.expect.equality(#events[#events].data.diagnostics, 3)

  notification(process, "session/update", {
    sessionId = "agent-acp",
    update = { sessionUpdate = "available_commands_update", availableCommands = "not an array" },
  })
  MiniTest.expect.equality(session:inspect().commands, {})
  MiniTest.expect.equality(#events[#events].data.diagnostics, 1)
  MiniTest.expect.equality(session:inspect().status, "ready")

  api:dispose()
  restore_processes(original_system)
end

T["forensics"]["collects process-wide for a subject owned by another headless API"] = function()
  local root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(root, "p") == 1)
  local processes, original_system = fake_processes()
  -- Two independent APIs, as a broken chat UI and a diagnosing caller would be.
  local other = assert(new_api({ bystander = { provider = "test-service", command = "bystander" } }))
  local api = assert(
    new_api(
      { agent = { provider = "test-service", command = "agent", args = {} } },
      nil,
      { forensics_directory = root }
    )
  )
  -- Disposal must survive a failing expectation: a leaked Session stays in the
  -- process-wide registry list and fails every later cross-API case.
  MiniTest.finally(function()
    other:dispose()
    api:dispose()
    restore_processes(original_system)
    nvim.fn.delete(root, "rf")
  end)
  start_ready_session(other, processes, "bystander", "/tmp/other")
  start_ready_session(api, processes, "agent", "/tmp/project")
  local path, collection_error

  assert(Session.collect_forensics("agent", "agent-acp", nil, function(value, err)
    path = value
    collection_error = err
  end))
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return path ~= nil or collection_error ~= nil
    end, 10),
    true
  )
  MiniTest.expect.equality(collection_error, nil)
  local record = nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n"))
  MiniTest.expect.equality(record.subject, { agent = "agent", acp_session_id = "agent-acp" })
end

T["forensics"]["refuses a subject no live Session owns"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  MiniTest.finally(function()
    api:dispose()
    restore_processes(original_system)
  end)
  start_ready_session(api, processes, "agent", "/tmp/project")

  local started, message = Session.collect_forensics("agent", "absent-acp", nil, function() end)
  MiniTest.expect.equality(started, false)
  MiniTest.expect.equality(message, "no live Session has ACP session id absent-acp for Agent agent")
end

T["forensics"]["refuses collection once every Session is disposed"] = function()
  local processes, original_system = fake_processes()
  local api = assert(new_api({ agent = { provider = "test-service", command = "agent", args = {} } }))
  MiniTest.finally(function()
    api:dispose()
    restore_processes(original_system)
  end)
  start_ready_session(api, processes, "agent", "/tmp/project")
  api:dispose()

  local started, message = Session.collect_forensics("agent", "agent-acp", nil, function() end)
  MiniTest.expect.equality(started, false)
  MiniTest.expect.equality(message, "no live Session has ACP session id agent-acp for Agent agent")
end

return T
