local MiniTest = require("mini.test")
local Acp = require("louiselm.acp")
local Chat = require("louiselm.ui.chat")
local Session = require("louiselm.session")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local project_root = nvim.fn.getcwd()

local function mock_definition(mode, response, extra_env)
  local env = { LOUISELM_MOCK_MODE = mode }
  if response ~= nil then
    env.LOUISELM_MOCK_RESPONSE = response
  end
  for key, value in pairs(extra_env or {}) do
    env[key] = value
  end
  return {
    provider = "test-service",
    command = nvim.v.progpath,
    args = {
      "--headless",
      "--noplugin",
      "-u",
      project_root .. "/tests/mock/init.lua",
      "-c",
      "lua require('louiselm.dev.mock_agent').run()",
    },
    env = env,
  }
end

---@param predicate fun(): boolean
local function wait_for(predicate)
  MiniTest.expect.equality(nvim.wait(3000, predicate, 10), true)
end

-- Disposal is normally the last line of each test body below, but a failing
-- `assert`/`wait_for` earlier in the same test aborts the function first and
-- skips it, leaking the spawned headless mock-agent process (louiselm-hysa).
-- Tracking the live resource here and force-disposing it in `post_case` makes
-- cleanup unconditional on test outcome, on top of the normal inline dispose.
local live_resources = {}

---@param resource table
---@param method string
---@return table resource
local function track(resource, method)
  live_resources[#live_resources + 1] = function()
    if method == "dispose" and resource.queue_store ~= nil then
      local completed
      local started, err = resource:dispose(function(ok, failure)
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
    else
      local ok, err = pcall(resource[method], resource)
      assert(ok, err)
    end
  end
  return resource
end

T["mock agent"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      for _, dispose in ipairs(live_resources) do
        dispose()
      end
      live_resources = {}
    end,
  },
})

local function interaction_trace(fixture, tail)
  local definition = mock_definition("echo", nil, { LOUISELM_MOCK_INTERACTION_FILE = fixture })
  local command = { definition.command }
  nvim.list_extend(command, definition.args)
  nvim.list_extend(command, { "-c", "qa!" })
  local requests = {
    { jsonrpc = "2.0", id = 1, method = "initialize" },
    { jsonrpc = "2.0", id = 2, method = "session/new", params = {} },
    {
      jsonrpc = "2.0",
      id = 3,
      method = "session/prompt",
      params = { sessionId = "mock-session-1", prompt = {} },
    },
  }
  nvim.list_extend(requests, tail)
  local lines = {}
  for _, request in ipairs(requests) do
    lines[#lines + 1] = nvim.json.encode(request)
  end
  local result = nvim
    .system(command, {
      cwd = project_root,
      env = definition.env,
      text = true,
      stdin = table.concat(lines, "\n") .. "\n",
    })
    :wait(3000)
  MiniTest.expect.equality(result.code, 0)
  local messages = {}
  for line in result.stdout:gmatch("[^\n]+") do
    messages[#messages + 1] = nvim.json.decode(line)
  end
  return messages
end

T["mock agent"]["replays captured interaction requests and reports their exact response once"] = function()
  -- Actual peer frames: proxy/sessions/<ACP-ID>/log.jsonl under the maintainer's
  -- .local/state/acp-llm-adapter. Question: 01a15350-f134-71f0-bd33-d506e3bb2f50:80;
  -- plan: 01a15376-b52e-73c2-a67b-d51d4f32d95e:198 (2026-10-19, round r3gec).
  -- Initialize/new/prompt sequencing here is a controlled replay, not captured timing.
  for _, case in ipairs({
    { "grok_ask_user_question.json", { outcome = "cancelled" } },
    { "grok_exit_plan_mode.json", { outcome = "abandoned" } },
  }) do
    local fixture = project_root .. "/tests/fixtures/" .. case[1]
    local original = nvim.json.decode(table.concat(nvim.fn.readfile(fixture), "\n"))
    local messages = interaction_trace(fixture, {
      { jsonrpc = "2.0", id = 1001, result = case[2] },
      { jsonrpc = "2.0", id = 1001, result = case[2] },
    })
    local expected = nvim.deepcopy(original)
    expected.id = 1001
    expected.params.sessionId = "mock-session-1"
    expected.params.toolCallId = "mock-interaction-1001"
    MiniTest.expect.equality(messages[3], expected)
    MiniTest.expect.equality(#messages, 6)
    MiniTest.expect.equality(nvim.json.decode(messages[4].params.update.content.text), {
      id = 1001,
      result = case[2],
    })
    MiniTest.expect.equality(messages[6], { jsonrpc = "2.0", id = 3, result = { stopReason = "end_turn" } })
  end
end

T["mock agent"]["cancelled replay ignores late responses while the next turn is waiting"] = function()
  -- Deliberately injected ordering; the old response is not an observed Grok race.
  local messages = interaction_trace(project_root .. "/tests/fixtures/grok_exit_plan_mode.json", {
    { jsonrpc = "2.0", method = "session/cancel", params = { sessionId = "mock-session-1" } },
    {
      jsonrpc = "2.0",
      id = 4,
      method = "session/prompt",
      params = { sessionId = "mock-session-1", prompt = {} },
    },
    { jsonrpc = "2.0", id = 1001, result = { outcome = "approved" } },
    { jsonrpc = "2.0", id = 1002, result = { outcome = "cancelled", feedback = "surviving feedback" } },
    { jsonrpc = "2.0", id = 1002, result = { outcome = "approved" } },
  })
  MiniTest.expect.equality(#messages, 9)
  MiniTest.expect.equality(messages[3].id, 1001)
  MiniTest.expect.equality(messages[5], { jsonrpc = "2.0", id = 3, result = { stopReason = "cancelled" } })
  MiniTest.expect.equality(messages[6].id, 1002)
  MiniTest.expect.equality(nvim.json.decode(messages[7].params.update.content.text), {
    id = 1002,
    result = { outcome = "cancelled", feedback = "surviving feedback" },
  })
  MiniTest.expect.equality(messages[9], { jsonrpc = "2.0", id = 4, result = { stopReason = "end_turn" } })
end

T["mock agent"]["unreadable interaction fixture fails explicitly rather than falling back to echo"] = function()
  local messages = interaction_trace(project_root .. "/tests/fixtures/no-such-interaction.json", {})
  MiniTest.expect.equality(messages, {
    { jsonrpc = "2.0", id = nvim.NIL, error = { code = -32602, message = "invalid mock interaction fixture" } },
  })
end

T["mock agent"]["captured plan replay crosses the real Session interaction boundary"] = function()
  local api = assert(Session.new({
    replay = mock_definition("echo", nil, {
      LOUISELM_MOCK_INTERACTION_FILE = project_root .. "/tests/fixtures/grok_exit_plan_mode.json",
    }),
  }))
  MiniTest.finally(function()
    assert(api:dispose())
  end)
  local ready, completed, interaction, reply
  local session = assert(api:create_session("replay", {
    cwd = project_root,
    on_event = function(event)
      if event.type == "interaction_requested" then
        interaction = event
        assert(event.claim())
        nvim.schedule(function()
          assert(event.respond({ outcome = "abandoned" }))
        end)
      elseif event.type == "chunk" then
        reply = event.data.content.text
      end
    end,
  }, function(value, err)
    assert(value, err)
    ready = true
  end))
  wait_for(function()
    return ready
  end)
  assert(session:prompt("replay the captured plan", function(result, err)
    assert(result, err)
    completed = result
  end))
  wait_for(function()
    return completed ~= nil
  end)
  MiniTest.expect.equality(interaction.data.kind, "plan_review")
  MiniTest.expect.equality(interaction.data.plan_content:match("^# byvq approval QA"), "# byvq approval QA")
  MiniTest.expect.equality(nvim.json.decode(reply), { id = 1001, result = { outcome = "abandoned" } })
  MiniTest.expect.equality(completed.stopReason, "end_turn")
  local sent, err = interaction.respond({ outcome = "approved" })
  MiniTest.expect.equality({ sent, err }, { false, "interaction request was already answered" })
end

T["mock agent"]["ignores unknown notifications, rejects unknown requests, and still cancels"] = function()
  local definition = mock_definition("permission")
  local command = { definition.command }
  nvim.list_extend(command, definition.args)
  nvim.list_extend(command, { "-c", "qa!" })
  -- EOF ends the mock's input loop, so stdout proves silence without a timed
  -- absence check. Exercise notifications before initialization and with and
  -- without params; cancellation must still complete the pending prompt.
  local result = nvim
    .system(command, {
      cwd = project_root,
      env = definition.env,
      text = true,
      stdin = table.concat({
        '{"jsonrpc":"2.0","method":"unknown"}',
        '{"jsonrpc":"2.0","id":1,"method":"initialize"}',
        '{"jsonrpc":"2.0","method":"unknown"}',
        '{"jsonrpc":"2.0","method":"unknown","params":{}}',
        '{"jsonrpc":"2.0","id":2,"method":"unknown","params":{}}',
        '{"jsonrpc":"2.0","id":3,"method":"session/new","params":{}}',
        '{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":"mock-session-1","prompt":[]}}',
        '{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"mock-session-1"}}',
        "",
      }, "\n"),
    })
    :wait(3000)
  MiniTest.expect.equality(result.code, 0)
  local messages = {}
  for line in result.stdout:gmatch("[^\n]+") do
    messages[#messages + 1] = nvim.json.decode(line)
  end
  MiniTest.expect.equality(#messages, 6)
  MiniTest.expect.equality(messages[1].id, 1)
  MiniTest.expect.equality(messages[1].result.protocolVersion, 1)
  MiniTest.expect.equality(messages[2], {
    jsonrpc = "2.0",
    id = 2,
    error = { code = -32601, message = "method not found" },
  })
  MiniTest.expect.equality(messages[3], {
    jsonrpc = "2.0",
    id = 3,
    result = { sessionId = "mock-session-1" },
  })
  MiniTest.expect.equality(messages[4].method, "session/request_permission")
  MiniTest.expect.equality(messages[5], {
    jsonrpc = "2.0",
    method = "session/update",
    params = {
      sessionId = "mock-session-1",
      update = { sessionUpdate = "turn_done", stopReason = "cancelled" },
    },
  })
  MiniTest.expect.equality(messages[6], { jsonrpc = "2.0", id = 4, result = { stopReason = "cancelled" } })
end

T["mock agent"]["preserves null request ids and emits null ids for parse errors"] = function()
  local definition = mock_definition("echo")
  local command = { definition.command }
  nvim.list_extend(command, definition.args)
  nvim.list_extend(command, { "-c", "qa!" })
  local result = nvim
    .system(command, {
      cwd = project_root,
      text = true,
      stdin = table.concat({
        "{",
        '{"jsonrpc":"2.0","id":null,"method":"initialize"}',
        '{"jsonrpc":"2.0","method":"unknown"}',
        '{"jsonrpc":"2.0","id":null,"method":"unknown","params":{}}',
        "",
      }, "\n"),
    })
    :wait(3000)
  MiniTest.expect.equality(result.code, 0)
  local messages = {}
  for line in result.stdout:gmatch("[^\n]+") do
    messages[#messages + 1] = nvim.json.decode(line)
  end
  MiniTest.expect.equality(#messages, 3)
  MiniTest.expect.equality(messages[1], {
    jsonrpc = "2.0",
    id = nvim.NIL,
    error = { code = -32700, message = "invalid JSON" },
  })
  MiniTest.expect.equality(messages[2].id, nvim.NIL)
  MiniTest.expect.equality(messages[2].result.protocolVersion, 1)
  MiniTest.expect.equality(messages[3], {
    jsonrpc = "2.0",
    id = nvim.NIL,
    error = { code = -32601, message = "method not found" },
  })
end

T["mock agent"]["Chat retains unsent work when the Provider is unresolved"] = function()
  local definition = mock_definition("echo")
  definition.provider = { { provider = "service", options = { route = "direct" } } }
  local api = track(assert(Session.new({ mock = definition })), "dispose")
  local chat = track(assert(Chat.new(api, { agents = { "mock" } })), "dispose")
  local session = assert(chat:new_session("mock", { cwd = project_root }))
  wait_for(function()
    return session:inspect().status == "ready"
  end)
  assert(chat:submit("must not reach Agent"))
  wait_for(function()
    return session:queue_inspect().active_status == "not_sent" and not session:queue_inspect().pending
  end)
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.active.display_text, "must not reach Agent")
  MiniTest.expect.equality(queue.reason:find("Provider", 1, true) ~= nil, true)
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(session:inspect().current_turn, 0)
  local disposed
  assert(api:dispose(function(ok)
    disposed = ok
  end))
  wait_for(function()
    return disposed ~= nil
  end)
  MiniTest.expect.equality(disposed, true)
end

T["mock agent"]["supports the ACP session flow and static responses"] = function()
  local updates = {}
  local client = track(
    assert(Acp.connect(mock_definition("static", "fixed response"), {
      on_notification = function(message)
        updates[#updates + 1] = message
      end,
    })),
    "close"
  )

  local initialized
  assert(client:initialize(nil, function(result, err)
    initialized = { result = result, error = err }
  end))
  wait_for(function()
    return initialized ~= nil
  end)
  MiniTest.expect.equality(initialized.error, nil)
  MiniTest.expect.equality(initialized.result.protocolVersion, 1)

  local created
  assert(client:new_session({ cwd = project_root, mcpServers = {} }, function(result, err)
    created = { result = result, error = err }
  end))
  wait_for(function()
    return created ~= nil
  end)
  MiniTest.expect.equality(created.error, nil)

  local session_id = created.result.sessionId
  local listed
  assert(client:list_sessions({ cwd = project_root }, function(result, err)
    listed = { result = result, error = err }
  end))
  wait_for(function()
    return listed ~= nil
  end)
  MiniTest.expect.equality(listed, {
    result = {
      sessions = { { sessionId = session_id, cwd = project_root, title = "Mock " .. session_id } },
    },
    error = nil,
  })

  local rejected
  assert(client:list_sessions(nvim.json.decode("[]"), function(result, err)
    rejected = { result = result, error = err }
  end))
  wait_for(function()
    return rejected ~= nil
  end)
  MiniTest.expect.equality(rejected.result, nil)
  MiniTest.expect.equality(rejected.error.code, -32602)

  local loaded
  assert(client:load_session({ sessionId = session_id }, function(result, err)
    loaded = { result = result, error = err }
  end))
  wait_for(function()
    return loaded ~= nil
  end)
  MiniTest.expect.equality(loaded, { result = { sessionId = session_id }, error = nil })

  local completed
  assert(client:prompt({ sessionId = session_id, prompt = { { type = "text", text = "hello" } } }, function(result, err)
    completed = { result = result, error = err }
  end))
  wait_for(function()
    return completed ~= nil
  end)
  MiniTest.expect.equality(completed, { result = { stopReason = "end_turn" }, error = nil })
  MiniTest.expect.equality(updates[1].params.update.content.text, "fixed response")
  MiniTest.expect.equality(updates[2].params.update.sessionUpdate, "turn_done")

  assert(client:close())
end

T["mock agent"]["completes a prompt after a permission response"] = function()
  local events = {}
  local ready
  local completed
  local api = track(assert(Session.new({ mock = mock_definition("permission") })), "dispose")
  local session = assert(api:create_session("mock", {
    cwd = project_root,
    on_event = function(event)
      events[#events + 1] = event
      if event.type == "permission_requested" then
        local sent, err = event.respond({ outcome = { outcome = "selected", optionId = "allow-once" } })
        MiniTest.expect.equality({ sent = sent, error = err }, { sent = true, error = nil })
      end
    end,
  }, function(value, err)
    ready = { session = value, error = err }
  end))
  wait_for(function()
    return ready ~= nil
  end)
  MiniTest.expect.equality(ready.error, nil)

  assert(session:prompt("permission please", function(result, err)
    completed = { result = result, error = err }
  end))
  wait_for(function()
    return completed ~= nil
  end)
  MiniTest.expect.equality(completed, {
    result = { stopReason = "end_turn" },
    error = nil,
  })
  local meaningful = {}
  for _, event in ipairs(events) do
    if event.type ~= "state_changed" and event.type ~= "recording_changed" then
      meaningful[#meaningful + 1] = event.type
    end
  end
  MiniTest.expect.equality(meaningful, {
    "admission_decided",
    "admission_settled",
    "prompt_dispatched",
    "permission_requested",
    "permission_resolved",
    "chunk",
    "turn_done",
  })

  assert(api:dispose())
end

T["mock agent"]["advertises commands through session/update and delivers them on the session"] = function()
  local events = {}
  local changed
  local ready
  local api = track(
    assert(Session.new({
      mock = mock_definition("echo", nil, {
        LOUISELM_MOCK_AVAILABLE_COMMANDS = nvim.json.encode({
          { name = "grill-me", description = "Stress-test an idea" },
        }),
      }),
    })),
    "dispose"
  )
  local session = assert(api:create_session("mock", {
    cwd = project_root,
    on_event = function(event)
      events[#events + 1] = event
      if event.type == "commands_changed" then
        changed = event
      end
    end,
  }, function(value, err)
    ready = { session = value, error = err }
  end))
  wait_for(function()
    return ready ~= nil
  end)
  MiniTest.expect.equality(ready.error, nil)

  wait_for(function()
    return changed ~= nil
  end)
  MiniTest.expect.equality(session:inspect().commands, { { name = "grill-me", description = "Stress-test an idea" } })

  MiniTest.expect.equality(changed.data, {
    commands = { { name = "grill-me", description = "Stress-test an idea" } },
    diagnostics = {},
  })

  assert(api:dispose())
end

local function echo_handoff(previous)
  local api = assert(Session.new({ source = mock_definition("echo"), target = mock_definition("echo") }))
  MiniTest.finally(function()
    local disposed, failure
    assert(api:dispose(function(ok, err)
      disposed, failure = ok, err
    end))
    wait_for(function()
      return disposed ~= nil
    end)
    assert(disposed, failure)
  end)
  local chat = assert(Chat.new(api, { agents = { "source", "target" } }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local source = assert(chat:new_session("source", { cwd = project_root }))
  wait_for(function()
    return source:inspect().status == "ready"
  end)
  assert(chat:submit(previous))
  wait_for(function()
    local state = source:inspect()
    local queue = source:queue_inspect()
    return state.status == "ready" and state.current_turn == 1 and not queue.pending and queue.active == nil
  end)
  local target = assert(chat:new_session("target", { cwd = project_root }))
  wait_for(function()
    return target:inspect().status == "ready"
  end)
  local buffer = assert(chat:open_handoff(target, source:inspect().id))
  return chat, source, target, buffer, api
end

T["mock agent"]["an old task in the source turn cannot authorize a Handoff"] = function()
  local previous = "old handoff\n- takeover task: previous task"
  local chat, source, target, buffer = echo_handoff(previous)
  local dispatched, echo = 0, nil
  target:on(function(event)
    if event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    elseif event.type == "chunk" then
      echo = event.data.content.text
    end
  end)
  local refusal = { false, "handoff takeover task must be filled in before submitting" }
  MiniTest.expect.equality({ chat:submit_handoff(buffer) }, refusal)
  nvim.api.nvim_buf_set_lines(buffer, 3, 4, false, {})
  MiniTest.expect.equality({ chat:submit_handoff(buffer) }, refusal)
  MiniTest.expect.equality(dispatched, 0)
  nvim.api.nvim_buf_set_lines(buffer, 3, 3, false, { "- takeover task: verify the change" })
  local reviewed = table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
  assert(reviewed:find(previous, 1, true))
  assert(chat:submit_handoff(buffer))
  wait_for(function()
    return echo ~= nil and target:inspect().status == "ready"
  end)
  MiniTest.expect.equality(echo == reviewed, true)
  MiniTest.expect.equality(dispatched, 1)
  MiniTest.expect.equality(source:inspect().current_turn, 1)
end

T["mock agent"]["recorder refusal preserves the edited Handoff until one explicit retry dispatches"] = function()
  -- The default layout keeps the queue outside the recorder fault.
  local original = nvim.env.XDG_STATE_HOME
  local private = nvim.fn.tempname()
  nvim.env.XDG_STATE_HOME = private
  local directory = private .. "/louiselm/usage"
  local saved = directory .. ".saved"
  local function restore()
    if nvim.fn.isdirectory(saved) == 1 then
      assert(nvim.fn.delete(directory) == 0)
      assert(nvim.fn.rename(saved, directory) == 0)
    end
  end
  MiniTest.finally(function()
    nvim.env.XDG_STATE_HOME = original
    restore()
  end)
  local chat, source, target, buffer, api = echo_handoff("source turn")
  nvim.api.nvim_buf_set_lines(buffer, 3, 5, false, { "- takeover task: check admission", "- constraints:  offline " })
  nvim.api.nvim_buf_set_lines(buffer, 7, 7, false, { "reviewed context", "" })
  local reviewed = nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
  local events, dispatched, echo = {}, 0, nil
  target:on(function(event)
    if event.type == "admission_settled" then
      events[#events + 1] = event.data.result
      events[#events + 1] = event.data.reason
    elseif event.type == "prompt_rejected" then
      events[#events + 1] = event.type
    elseif event.type == "state_changed" and event.data.status == "ready" then
      events[#events + 1] = "ready"
    elseif event.type == "prompt_dispatched" then
      dispatched = dispatched + 1
    elseif event.type == "chunk" then
      echo = event.data.content.text
    end
  end)
  local flushed
  api:flush_recording(function(err)
    flushed = err == nil
  end)
  wait_for(function()
    return flushed == true
  end)
  assert(nvim.fn.rename(directory, saved) == 0)
  assert(nvim.fn.writefile({}, directory) == 0)
  assert(chat:submit_handoff(buffer))
  wait_for(function()
    return target:inspect().status == "ready" and #events > 0
  end)
  restore()
  MiniTest.expect.equality(events, { "not_sent", "recording_failed", "prompt_rejected", "ready" })
  MiniTest.expect.equality(dispatched, 0)
  MiniTest.expect.equality(#chat.views[target:inspect().id].transcript:snapshot(), 0)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), true)
  wait_for(function()
    return nvim.bo[buffer].modifiable
  end)
  assert(nvim.deep_equal(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), reviewed))
  assert(chat:submit_handoff(buffer))
  wait_for(function()
    return echo ~= nil and target:inspect().status == "ready"
  end)
  MiniTest.expect.equality(echo == table.concat(reviewed, "\n"), true)
  MiniTest.expect.equality(dispatched, 1)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
  MiniTest.expect.equality(source:inspect().status, "ready")
  MiniTest.expect.equality(source:inspect().current_turn, 1)
end

T["mock agent"]["defers and consumes a hidden catalog once across the process boundary"] = function()
  local api = track(assert(Session.new({ mock = mock_definition("echo") }, "inject")), "dispose")
  local chat = assert(Chat.new(api, {
    agents = { "mock" },
    skill_catalog = "hidden catalog",
  }))
  local session = assert(chat:new_session("mock", { cwd = project_root }))
  local chunks = {}
  session:on(function(event)
    if event.type == "chunk" then
      chunks[#chunks + 1] = event.data.content.text
    end
  end)
  wait_for(function()
    return session:inspect().status == "ready"
  end)

  assert(chat:submit("/compact"))
  wait_for(function()
    return session:inspect().status == "ready" and #chunks == 1
  end)
  assert(chat:submit("hello"))
  wait_for(function()
    return session:inspect().status == "ready" and #chunks == 2
  end)
  assert(chat:submit("again"))
  wait_for(function()
    return session:inspect().status == "ready" and #chunks == 3
  end)

  MiniTest.expect.equality(chunks, { "/compact", "hidden catalog", "again" })
  chat:dispose()
  assert(api:dispose())
end

T["mock agent"]["replays agent_thought_chunk wire updates into a collapsed chat fold"] = function()
  local api = track(
    assert(Session.new({
      mock = mock_definition("echo", nil, {
        LOUISELM_MOCK_REPLAY_USER = "what did we decide last time",
        LOUISELM_MOCK_REPLAY_REASONING = "**planned** earlier",
      }),
    })),
    "dispose"
  )
  local chat = assert(Chat.new(api, { agents = { "mock" } }))
  local ready
  local session = assert(api:load_session("mock", "prior-acp", { cwd = project_root }, function(value, err)
    ready = { session = value, error = err }
  end))
  assert(chat:attach(session))
  wait_for(function()
    return ready ~= nil and ready.error == nil
  end)

  local buffer = chat:buffer()
  wait_for(function()
    for _, line in ipairs(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
      if line == "[thinking]" then
        return true
      end
    end
    return false
  end)
  wait_for(function()
    for index, line in ipairs(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
      if line == "[thinking]" and nvim.fn.foldclosedend(index) == index + 1 then
        return true
      end
    end
    return false
  end)

  local lines = nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
  local headers = {}
  for index, line in ipairs(lines) do
    if line == "[thinking]" then
      headers[#headers + 1] = index
    end
  end
  -- One fold per replay, even when the session is resumed again later.
  MiniTest.expect.equality(#headers, 1)
  local header = headers[1]
  MiniTest.expect.equality(lines[header + 1], "**planned** earlier")
  -- Neovim cannot close a single-line fold, so the header folds together with
  -- its content; the closed fold's default foldtext renders the header line.
  MiniTest.expect.equality({ nvim.fn.foldclosed(header), nvim.fn.foldclosedend(header) }, { header, header + 1 })
  MiniTest.expect.equality(
    { nvim.fn.foldclosed(header + 1), nvim.fn.foldclosedend(header + 1) },
    { header, header + 1 }
  )

  chat:dispose()
  assert(api:dispose())
end

T["mock agent"]["surfaces a simulated crash as a session error"] = function()
  local ready
  local completed
  local error_event
  local api = track(assert(Session.new({ mock = mock_definition("crash") })), "dispose")
  local session = assert(api:create_session("mock", {
    cwd = project_root,
    on_event = function(event)
      if event.type == "error" then
        error_event = event
      end
    end,
  }, function(value, err)
    ready = { session = value, error = err }
  end))
  wait_for(function()
    return ready ~= nil
  end)
  MiniTest.expect.equality(ready.error, nil)

  assert(session:prompt("crash", function(result, err)
    completed = { result = result, error = err }
  end))
  wait_for(function()
    return completed ~= nil
  end)
  MiniTest.expect.equality(completed.result, nil)
  MiniTest.expect.equality(completed.error, "agent process exited with code 23")
  MiniTest.expect.equality(error_event.data.message, "agent process exited with code 23")
  MiniTest.expect.equality(session:inspect().status, "error")

  assert(api:dispose())
end

T["mock agent"]["names a resource-not-found session/load failure rather than the raw ACP string"] = function()
  local ready
  local api = track(
    assert(Session.new({ mock = mock_definition("echo", nil, { LOUISELM_MOCK_FAIL_SESSION_LOAD = "1" }) })),
    "dispose"
  )
  local session = assert(api:load_session("mock", "expired-park", { cwd = project_root }, function(value, err)
    ready = { session = value, error = err }
  end))
  wait_for(function()
    return ready ~= nil
  end)

  MiniTest.expect.equality(ready.session, nil)
  MiniTest.expect.equality(
    ready.error,
    "the Agent no longer has this Park's session; it may have expired, been evicted from the Agent's"
      .. " session store, or the Agent was reinstalled or upgraded"
  )
  MiniTest.expect.equality(session:inspect().status, "error")
end

T["mock agent"]["resumes across the wire only after an explicit permission choice and ACK"] = function()
  local key = "io.github.euri10.louiselm.resumePermissions"
  local ledger = nvim.fn.tempname()
  local original_select = nvim.ui.select
  local api = assert(Session.new({
    mock = {
      provider = "test-service",
      command = "python3",
      args = { project_root .. "/tests/mock/resume_permissions.py", ledger },
    },
  }))
  local chat
  MiniTest.finally(function()
    nvim.ui.select = original_select
    if chat ~= nil then
      chat:dispose()
    end
    assert(api:dispose())
    nvim.fn.delete(ledger)
  end)
  local function requests(method)
    local result = {}
    for _, line in ipairs(nvim.fn.readfile(ledger)) do
      local request = nvim.json.decode(line)
      if request.method == method then
        result[#result + 1] = request.params
      end
    end
    return result
  end
  local ready
  local source = assert(api:load_session("mock", "retained-permissions", { cwd = project_root }, function(value, err)
    ready = { session = value, error = err }
  end))
  wait_for(function()
    return ready ~= nil
  end)
  MiniTest.expect.equality(ready.session, nil)
  MiniTest.expect.equality(source:inspect().status, "error")
  MiniTest.expect.equality(source:inspect().resume_permission_modes, {
    { id = "fixture-read-only", name = "Read Only", description = "No file changes" },
    { id = "fixture-full-access", name = "Full Access", description = "No approval prompts" },
  })
  MiniTest.expect.equality(#requests("session/load"), 1)
  MiniTest.expect.equality(requests("session/prompt"), {})

  chat = assert(Chat.new(api, { agents = { "mock" }, start_insert_on_switch = false }))
  assert(chat:attach(source))
  local source_id = source:inspect().id
  local original_buffer = chat:buffer()
  local view = chat.views[source_id]
  view.renderer:replace_prompt("staged draft")
  assert(chat:queue_context({ label = "notes", text = "retained fixture context" }))
  local pickers = {}
  nvim.ui.select = function(items, options, callback)
    pickers[#pickers + 1] = { items = items, options = options, callback = callback }
  end
  assert(chat:resume_session())
  wait_for(function()
    return #pickers == 1
  end)
  MiniTest.expect.equality(pickers[1].items[1].name, "Cancel")
  MiniTest.expect.equality(pickers[1].items[3].id, "fixture-full-access")
  pickers[1].callback(pickers[1].items[1])
  MiniTest.expect.equality(chat:buffer(), original_buffer)
  MiniTest.expect.equality(view.renderer:prompt_text(), "[context: notes] staged draft")
  MiniTest.expect.equality(view.draft.contexts[1].text, "retained fixture context")
  MiniTest.expect.equality(#requests("session/load"), 2)
  MiniTest.expect.equality(requests("session/prompt"), {})

  assert(chat:resume_session())
  MiniTest.expect.equality(#pickers, 2)
  MiniTest.expect.equality(#requests("session/load"), 2)
  pickers[2].callback(pickers[2].items[3])
  local loading = assert(view.resuming)
  view.renderer:set_prefix(view.draft.context_prefix, "edited while resuming")
  wait_for(function()
    local status = loading:inspect().status
    return status == "ready" or status == "error" or status == "disposed"
  end)
  MiniTest.expect.equality(loading:inspect().status, "ready")
  wait_for(function()
    return chat.current_id == loading:inspect().id
  end)
  local restored = chat.views[loading:inspect().id]
  MiniTest.expect.equality(restored.renderer:prompt_text(), "[context: notes] edited while resuming")
  MiniTest.expect.equality(restored.draft.contexts[1].text, "retained fixture context")
  MiniTest.expect.equality(requests("session/prompt"), {})
  local loads = requests("session/load")
  MiniTest.expect.equality(#loads, 3)
  for index, load in ipairs(loads) do
    MiniTest.expect.equality(load.sessionId, "retained-permissions")
    MiniTest.expect.equality(load.cwd, project_root)
    MiniTest.expect.equality(load._meta and load._meta[key], index == 3 and {
      version = 1,
      modeId = "fixture-full-access",
    } or nil)
  end
  local lines = nvim.api.nvim_buf_get_lines(assert(chat:buffer()), 0, -1, false)
  MiniTest.expect.equality(nvim.tbl_contains(lines, "replayed fixture history"), true)

  -- Only this explicit submission may send the retained draft/context.
  assert(chat:submit())
  wait_for(function()
    return loading:inspect().status == "ready" and #requests("session/prompt") > 0
  end)
  local prompts = requests("session/prompt")
  MiniTest.expect.equality(#prompts, 1)
  local wire_text = nvim.json.encode(prompts[1].prompt)
  MiniTest.expect.equality(wire_text:find("edited while resuming", 1, true) ~= nil, true)
  MiniTest.expect.equality(wire_text:find("retained fixture context", 1, true) ~= nil, true)
end

---Write an executable fake `br` and return the directory to put on `PATH`.
---@param behaviour string Shell body for the `create` branch.
---@return string directory
---@return string counter Path of the invocation counter file.
local function fake_br(behaviour)
  local directory = nvim.fn.tempname()
  nvim.fn.mkdir(directory, "p")
  local counter = directory .. "/count"
  local path = directory .. "/br"
  local handle = assert(io.open(path, "w"))
  handle:write(table.concat({
    "#!/bin/sh",
    "count=0",
    "if [ -f '" .. counter .. "' ]; then count=$(cat '" .. counter .. "'); fi",
    "count=$((count + 1))",
    "printf '%s' \"$count\" > '" .. counter .. "'",
    behaviour,
  }, "\n"))
  handle:close()
  nvim.fn.setfperm(path, "rwx------")
  return directory, counter
end

---Drive one prompt through a generating mock Agent and return its reply text.
---@param directory string Directory holding the fake `br`.
---@param count integer Generated-work attempts to request.
---@return table summary Decoded `{ created, refused }` reply.
local function generating_prompt(directory, count)
  local updates = {}
  local definition = mock_definition("echo", nil, {
    LOUISELM_MOCK_GENERATE_COUNT = tostring(count),
    PATH = directory .. ":" .. (nvim.env.PATH or ""),
  })
  local client = track(
    assert(Acp.connect(definition, {
      on_notification = function(message)
        updates[#updates + 1] = message
      end,
    })),
    "close"
  )
  local initialized
  assert(client:initialize(nil, function(_, err)
    initialized = { error = err }
  end))
  wait_for(function()
    return initialized ~= nil
  end)
  local created
  assert(client:new_session({ cwd = project_root, mcpServers = {} }, function(result, err)
    created = { result = result, error = err }
  end))
  wait_for(function()
    return created ~= nil
  end)
  local completed
  assert(client:prompt({
    sessionId = created.result.sessionId,
    prompt = { { type = "text", text = "review" } },
  }, function(result, err)
    completed = { result = result, error = err }
  end))
  wait_for(function()
    return completed ~= nil
  end)
  MiniTest.expect.equality(completed.error, nil)
  assert(client:close())
  return nvim.json.decode(updates[1].params.update.content.text)
end

T["mock agent"]["generates bounded work through the Run br shim"] = function()
  local directory, counter = fake_br('printf \'{"id":"generated-%s"}\\n\' "$count"')

  local summary = generating_prompt(directory, 3)

  MiniTest.expect.equality(summary.created, {
    '{"id":"generated-1"}',
    '{"id":"generated-2"}',
    '{"id":"generated-3"}',
  })
  MiniTest.expect.equality(summary.refused, nil)
  MiniTest.expect.equality(nvim.fn.readfile(counter)[1], "3")
end

T["mock agent"]["stops generating at the first refusal and reports it"] = function()
  -- The second create is refused the way an exhausted Run budget refuses one.
  local directory, counter = fake_br(table.concat({
    'if [ "$count" -gt 1 ]; then',
    "  echo 'Run generated-work budget is exhausted' >&2",
    "  exit 1",
    "fi",
    'printf \'{"id":"generated-%s"}\\n\' "$count"',
  }, "\n"))

  local summary = generating_prompt(directory, 4)

  -- A Run that has hit its ceiling must not keep hammering the broker: one
  -- refusal ends the round, and the reason survives to the caller so a budget
  -- Park is distinguishable from a broken broker.
  MiniTest.expect.equality(summary.created, { '{"id":"generated-1"}' })
  MiniTest.expect.equality(summary.refused, "Run generated-work budget is exhausted")
  MiniTest.expect.equality(nvim.fn.readfile(counter)[1], "2")
end

return T
