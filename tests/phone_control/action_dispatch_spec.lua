local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Action = require("louiselm.phone_control.action")
local Journal = require("louiselm.phone_control.action_journal")
local Projection = require("louiselm.phone_control.projection")
local Session = require("louiselm.session")
local Chat = require("louiselm.ui.chat")

local T = MiniTest.new_set()

T["queue changes report only durable results and retain uncertainty"] = function()
  for _, scenario in ipairs({ "completed", "stale", "unknown" }) do
    local reports, owner = {}, { sessions = {} }
    local session = { owner = owner, queue = { state = { uncertain = scenario == "unknown" } } }
    function session:inspect()
      return { id = "s", status = "ready" }
    end
    function session:queue_phone(queue, revision, gate, identity, callback)
      MiniTest.expect.equality({ queue.action, revision, gate, identity.action }, { 8, 4, {}, 8 })
      nvim.schedule(function()
        callback(scenario == "completed", scenario == "stale" and "queue changed; review it again" or nil)
      end)
      return true
    end
    owner.sessions.s = session
    local journal = {}
    function journal:run(message, callback)
      reports[#reports + 1] = message
      nvim.schedule(function()
        callback({ v = message.v, type = message.type == "begin" and "begun" or "recorded" })
      end)
    end
    local action = Action.new({
      journal = journal,
      generation = string.rep("09", 16),
      session = session,
      projection = {
        page = function()
          error("queue revision is not a Session page revision")
        end,
      },
      current = function()
        return true
      end,
      authorize = function(done)
        nvim.schedule(function()
          done({ gate = {}, release = function() end })
        end)
      end,
    })
    local identity = {
      action = 8,
      operation_id = string.rep("01", 16),
      expected_revision = 4,
      payload_hash = nvim.fn.sha256(string.char(1)),
    }
    local result
    action:queue(identity, { action = 8, payload = string.char(1) }, function(value)
      result = value
    end)
    assert(nvim.wait(5000, function()
      return result ~= nil
    end))
    if scenario == "unknown" then
      MiniTest.expect.equality({ result.code, #reports }, { "unavailable", 1 })
    else
      local state = scenario == "completed" and "completed" or "fenced_no_effect"
      MiniTest.expect.equality(result.state, state)
      MiniTest.expect.equality(reports[2].outcome[state].evidence, result.evidence)
    end
    action:dispose()
  end
end

T["Answer records only a successful local write and leaves failed writes unknown"] = function()
  for _, result in ipairs({ "sent", "not_sent", "unknown" }) do
    local calls, responses = {}, 0
    local journal = {}
    function journal:run(message, callback)
      calls[#calls + 1] = message
      nvim.schedule(function()
        callback({ v = 1, type = message.type == "begin" and "begun" or "recorded" })
      end)
    end
    local owner = { sessions = {} }
    local session = { owner = owner }
    function session:inspect()
      return { id = "s", status = "prompting" }
    end
    function session:answer_phone(subject, revision, sequence, index, gate)
      responses = responses + 1
      MiniTest.expect.equality({ subject, revision, sequence, index, gate }, { "history", 1, 12, 2, {} })
      return result, result == "not_sent" and "stale_subject" or "unavailable"
    end
    owner.sessions.s = session
    local action = Action.new({
      journal = journal,
      generation = string.rep("09", 16),
      session = session,
      projection = {
        page = function()
          return {}
        end,
      },
      current = function()
        return true
      end,
      authorize = function(done)
        nvim.schedule(function()
          done({ gate = {}, release = function() end })
        end)
      end,
    })
    local payload = string.char(1, 0, 0, 0, 0, 0, 0, 0, 12, 2)
    local identity = {
      action = 4,
      operation_id = string.rep("01", 16),
      expected_revision = 1,
      payload_hash = nvim.fn.sha256(payload),
    }
    local outcome
    action:answer(identity, { subject = "history", sequence = 12, option_index = 2, payload = payload }, function(value)
      outcome = value
    end)
    assert(nvim.wait(5000, function()
      return outcome ~= nil
    end))
    MiniTest.expect.equality(responses, 1)
    if result == "sent" then
      MiniTest.expect.equality(outcome.state, "accepted")
      MiniTest.expect.equality(calls[2].outcome.accepted.evidence, outcome.evidence)
    elseif result == "not_sent" then
      MiniTest.expect.equality(outcome.state, "fenced_no_effect")
      MiniTest.expect.equality(outcome.code, "stale_subject")
    else
      MiniTest.expect.equality(outcome.code, "unavailable")
      MiniTest.expect.equality(#calls, 1)
      MiniTest.expect.equality(action.admitted, true)
    end
    action:dispose()
  end
end

T["the native Session refuses a forged phone gate before changing its turn"] = function()
  local root, directory = nvim.fn.getcwd(), nvim.fn.tempname()
  local api = assert(Session.new({
    mock = {
      provider = "test-service",
      command = nvim.v.progpath,
      env = { LOUISELM_MOCK_MODE = "static" },
      args = {
        "--headless",
        "--noplugin",
        "-u",
        root .. "/tests/mock/init.lua",
        "-c",
        "lua require('louiselm.dev.mock_agent').run()",
      },
    },
  }, nil, { usage_directory = directory .. "/usage" }))
  MiniTest.finally(function()
    assert(api:dispose())
    local finished = false
    api:flush_recording(function()
      finished = true
    end)
    assert(nvim.wait(6000, function()
      return finished
    end))
    nvim.fn.delete(directory, "rf")
  end)
  local session = assert(api:create_session("mock", { cwd = root }))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  local initial = session:inspect().current_turn
  local called = false
  local turn = session:prompt_phone("phone text", {
    check = function()
      called = true
      return true
    end,
  })
  MiniTest.expect.equality(turn, nil)
  MiniTest.expect.equality(called, false)
  MiniTest.expect.equality(session:inspect().current_turn, initial)
  MiniTest.expect.equality(session:inspect().status, "ready")
end

T["an action without a bound generation cannot reserve or authorize"] = function()
  local called = false
  local session = {}
  local action = Action.new({
    journal = {
      run = function()
        called = true
      end,
    },
    session = session,
    projection = {},
    current = function()
      return true
    end,
    authorize = function()
      called = true
    end,
  })
  MiniTest.finally(function()
    action:dispose()
  end)
  local text = "phone text"
  local result
  action:send(
    {
      action = 3,
      operation_id = string.rep("01", 16),
      expected_revision = 1,
      payload_hash = nvim.fn.sha256(string.char(1) .. text),
    },
    text,
    function(value)
      result = value
    end
  )
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  MiniTest.expect.equality(result.code, "unavailable")
  MiniTest.expect.equality(called, false)
end

T["a stale Session is durably fenced before the refusal is returned"] = function()
  local calls, released, prompt_count = {}, 0, 0
  local journal = {}
  function journal:run(message, callback)
    calls[#calls + 1] = message
    nvim.schedule(function()
      callback({ v = 1, type = message.type == "begin" and "begun" or "recorded" })
    end)
  end
  local owner = { sessions = {} }
  local session = { owner = owner }
  function session:inspect()
    return { id = "s", status = "ready" }
  end
  function session:prompt_phone()
    prompt_count = prompt_count + 1
  end
  owner.sessions.s = session
  local action = Action.new({
    journal = journal,
    generation = string.rep("09", 16),
    session = session,
    projection = {
      page = function()
        return nil
      end,
    },
    current = function()
      return true
    end,
    authorize = function(done)
      nvim.schedule(function()
        done({
          gate = {},
          release = function()
            released = released + 1
          end,
        })
      end)
    end,
  })
  local text = "phone text"
  local identity = {
    action = 3,
    operation_id = string.rep("01", 16),
    expected_revision = 1,
    payload_hash = nvim.fn.sha256(string.char(1) .. text),
  }
  local result
  action:send(identity, text, function(value)
    result = value
  end)
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  MiniTest.expect.equality(result.state, "fenced_no_effect")
  MiniTest.expect.equality(result.code, "stale_subject")
  MiniTest.expect.equality(calls[1].v, 2)
  MiniTest.expect.equality(calls[1].generation, string.rep("09", 16))
  MiniTest.expect.equality(calls[2].outcome.fenced_no_effect.evidence, result.evidence)
  MiniTest.expect.equality(prompt_count, 0)
  MiniTest.expect.equality(released, 1)
  action:dispose()
end

T["a lost owner report never confirms or repeats an admitted prompt"] = function()
  local prompts, callbacks, released = 0, 0, 0
  local journal = {}
  function journal:run(message, callback)
    nvim.schedule(function()
      if message.type == "begin" then
        callback({ v = 1, type = "begun" })
        callback({ v = 1, type = "begun" })
      else
        callback({ v = 1, type = "error", code = "unavailable" })
      end
    end)
  end
  local owner = { sessions = {} }
  local session = { owner = owner }
  function session:on()
    return function() end
  end
  function session:inspect()
    return { id = "s", status = "ready" }
  end
  function session:prompt_phone()
    prompts = prompts + 1
    return "turn-1"
  end
  owner.sessions.s = session
  local action = Action.new({
    journal = journal,
    generation = string.rep("09", 16),
    session = session,
    projection = {
      page = function()
        return {}
      end,
    },
    current = function()
      return true
    end,
    authorize = function(done)
      nvim.schedule(function()
        done({
          gate = {},
          release = function()
            released = released + 1
          end,
        })
      end)
    end,
  })
  local text = "phone text"
  local identity = {
    action = 3,
    operation_id = string.rep("01", 16),
    expected_revision = 1,
    payload_hash = nvim.fn.sha256(string.char(1) .. text),
  }
  local result
  action:send(identity, text, function(value)
    callbacks = callbacks + 1
    result = value
  end)
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  MiniTest.expect.equality(result.code, "unavailable")
  MiniTest.expect.equality(prompts, 1)
  MiniTest.expect.equality(callbacks, 1)
  MiniTest.expect.equality(released, 1)
  action:dispose()
end

local function exercise_real_session(initialized)
  local binary = nvim.env.LOUISELM_TEST_CAPTURE
  if binary == nil or binary == "" then
    MiniTest.skip("set LOUISELM_TEST_CAPTURE to the built capture executable")
  end
  local root, directory = nvim.fn.getcwd(), nvim.fn.tempname()
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
  local definition = {
    provider = "test-service",
    command = nvim.v.progpath,
    env = { LOUISELM_MOCK_MODE = "static" },
    args = {
      "--headless",
      "--noplugin",
      "-u",
      root .. "/tests/mock/init.lua",
      "-c",
      "lua require('louiselm.dev.mock_agent').run()",
    },
  }
  local api = assert(Session.new({ mock = definition }, nil, { usage_directory = directory .. "/usage" }))
  local journal = Journal.new({ service = { nvim.fn.fnamemodify(binary, ":p") } })
  local chat, action, unsubscribe
  MiniTest.finally(function()
    if action then
      action:dispose()
    end
    if unsubscribe then
      unsubscribe()
    end
    if chat then
      chat:dispose()
    end
    journal:dispose()
    assert(api:dispose())
    local finished = false
    api:flush_recording(function()
      finished = true
    end)
    assert(nvim.wait(6000, function()
      return finished
    end))
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
    nvim.fn.delete(directory, "rf")
  end)
  local receiver, generation =
    require("tests.fixtures.phone_control_journal")(nvim.fn.fnamemodify(binary, ":p"), directory, initialized)
  local session = assert(api:create_session("mock", { cwd = root }))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  chat = assert(Chat.new(api, { agents = { "mock" }, start_insert_on_switch = false }))
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "private", text = "UNSENT CONTEXT" }))
  local view = chat.views[session:inspect().id]
  view.renderer:replace_prompt("UNSENT DRAFT")
  local projection = Projection.new(function()
    return session:inspect().status
  end)
  unsubscribe = session:on(function(event)
    projection:record(event)
  end)
  local text = "Reply from phone"
  local identity = {
    operation_id = string.rep("01", 16),
    receiver_identity = receiver,
    controller_id = string.rep("03", 16),
    subject_id = string.rep("04", 16),
    action = 3,
    payload_hash = nvim.fn.sha256(string.char(1) .. text),
    grant_id = string.rep("06", 16),
    grant_revision = 1,
    period_id = string.rep("07", 16),
    expected_revision = projection.revision,
    project = assert(nvim.uv.fs_realpath(root)),
    agent = "mock",
    recorded_at_ms = 1000,
  }
  local options = require("tests.fixtures.phone_admission_gate")()
  options.session = session
  options.projection = projection
  options.expected_revision = identity.expected_revision
  options.payload_hash = identity.payload_hash
  options.controller_id = identity.controller_id
  options.operation_id = identity.operation_id
  local authorizations, releases = 0, 0
  action = Action.new({
    journal = journal,
    generation = generation,
    session = session,
    projection = projection,
    current = function()
      return true
    end,
    authorize = function(done)
      authorizations = authorizations + 1
      nvim.schedule(function()
        done({
          gate = assert(require("louiselm.phone_control.admission_gate").registered(options)),
          release = function()
            releases = releases + 1
          end,
        })
      end)
    end,
  })
  local function send()
    local result
    action:send(identity, text, function(value)
      result = value
    end)
    assert(nvim.wait(6000, function()
      return result ~= nil
    end))
    return result
  end
  local initial_turn = session:inspect().current_turn
  local first = send()
  if not initialized then
    local unavailable = { v = 1, type = "error", code = "unavailable" }
    MiniTest.expect.equality(first, unavailable)
    MiniTest.expect.equality(send(), unavailable)
    MiniTest.expect.equality(session:inspect().current_turn, initial_turn)
    MiniTest.expect.equality(session:inspect().status, "ready")
    MiniTest.expect.equality({ authorizations, releases }, { 0, 0 })
    MiniTest.expect.equality(view.renderer:prompt_text(), "UNSENT DRAFT")
    local contents = table.concat(nvim.api.nvim_buf_get_lines(view.renderer.buffer, 0, -1, false), "\n")
    MiniTest.expect.equality(contents:find(text, 1, true), nil)
    MiniTest.expect.equality(contents:find("UNSENT CONTEXT", 1, true), nil)
    return
  end
  MiniTest.expect.equality(first.state, "accepted")
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  local phases
  local function inspect_phases()
    journal:run({ v = 1, type = "inspect_phases", identity = identity }, function(result)
      if result.type == "action_phases" and result.completed_evidence ~= "" then
        phases = result
      else
        nvim.defer_fn(inspect_phases, 20)
      end
    end)
  end
  inspect_phases()
  assert(nvim.wait(6000, function()
    return phases ~= nil
  end))
  MiniTest.expect.equality(phases.accepted_evidence, first.evidence)
  MiniTest.expect.equality(#phases.dispatched_evidence, 64)
  MiniTest.expect.equality(#phases.completed_evidence, 64)
  MiniTest.expect.equality(session:inspect().current_turn, 1)
  MiniTest.expect.equality(view.renderer:prompt_text(), "UNSENT DRAFT")
  local lines = nvim.api.nvim_buf_get_lines(view.renderer.buffer, 0, -1, false)
  MiniTest.expect.equality(table.concat(lines, "\n"):find(text, 1, true) ~= nil, true)
  MiniTest.expect.equality(table.concat(lines, "\n"):find("UNSENT CONTEXT", 1, true), nil)
  MiniTest.expect.equality(send().type, "existing")
  MiniTest.expect.equality(session:inspect().current_turn, 1)
  MiniTest.expect.equality(releases, 1)
end

T["an uninitialized owner leaves the real Session and desktop draft untouched"] = function()
  exercise_real_session(false)
end

T["one explicit phone action enters the real Session without consuming the desktop draft"] = function()
  exercise_real_session(true)
end

return T
