local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Controller = require("louiselm.phone_control.controller")

local T = MiniTest.new_set()
local controller_id = string.rep("1", 32)
local operation_id = string.rep("2", 32)

local function fixture(initial)
  local state = nvim.tbl_extend("force", {
    id = "session-1",
    agent = "mock",
    working_dir = nvim.uv.cwd(),
    status = "ready",
  }, initial or {})
  local owner = { sessions = {} }
  local session = { state = state, owner = owner, interactions = {} }
  function session:inspect()
    return nvim.deepcopy(self.state)
  end
  function session:on(callback)
    self.observe = callback
    return function()
      self.observe = nil
    end
  end
  owner.sessions[state.id] = session
  local controller =
    Controller.new({ service = { nvim.fn.getcwd() .. "/tests/fixtures/phone_control_verify_stub.sh" } })
  require("tests.fixtures.phone_control_history")(session, controller)
  assert(controller:attach(controller_id))
  local subject_id = assert(controller:track(session))
  local request = {
    v = 1,
    type = "read_session",
    controller_id = controller_id,
    grant = { projects = { assert(nvim.uv.fs_realpath(state.working_dir)) }, agents = { "mock" }, groups = { "read" } },
    period = {},
    proof = {},
    request = {
      controller_id = controller_id,
      subject_id = subject_id,
      operation_id = operation_id,
      action = 1,
      payload = "00000000000000000014",
      expected_revision = 0,
    },
  }
  MiniTest.finally(function()
    controller:dispose()
  end)
  return controller, session, request
end

local function read(controller, request)
  local result
  controller:read(nvim.json.encode(request), function(value)
    result = value
  end)
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  return result
end

T["long project labels have an intact authorized path on the live page"] = function()
  local root = nvim.fn.tempname()
  local directory = root .. string.rep("/nested", 80)
  nvim.fn.mkdir(directory, "p")
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local controller, _, frame = fixture({ working_dir = directory })
  MiniTest.expect.equality(read(controller, frame).project_path, nvim.uv.fs_realpath(directory))
end

T["v5 reports the shared failure and unread cases without guessing a sequence"] = function()
  local cases = nvim.json.decode(table.concat(nvim.fn.readfile("tests/fixtures/session_status.json"), "\n"))
  local controller, session, frame = fixture()
  for _, case in ipairs(cases) do
    session.state.status = case.status
    session.state.unread_turn_id = case.unread_turn_id
    session.state.session_failure = case.failure
      and {
        severity = case.failure == "warning" and "warning" or "error",
        category = case.failure == "usage_limit" and "limit" or "other",
        resets_at = 1798300800,
      }
    local page = read(controller, frame)
    if case.colour == "absent" then
      MiniTest.expect.equality(page.code, "stale_subject")
    else
      MiniTest.expect.equality(page.v, 5)
      MiniTest.expect.equality(page.failure, case.failure)
      MiniTest.expect.equality(page.failure_resets_at, case.failure == "usage_limit" and 1798300800 or nil)
      MiniTest.expect.equality(page.unread_turn_id, case.unread_turn_id)
      MiniTest.expect.equality(page.answer_seq, nil)
    end
  end
end

T["read-only receipts bind the projected entry and recheck the owner after verification"] = function()
  local turn = string.rep("a", 32)
  local controller, session, frame =
    fixture({ unread_turn_id = turn, unread_answer_index = 2, turn_id = string.rep("f", 32) })
  local answer = { kind = "assistant", text = "A" }
  session.transcript = { entries = { { kind = "reasoning" }, answer } }
  local item = { transcript = answer }
  session.history = { revision = 12, entries = { item }, transcript_entries = { [answer] = item } }
  controller.sessions[session].projection.revision = 12
  local entry = { kind = "message", role = "assistant", text = "A", seq = 1, truncated = false }
  local source = { replay = "not_applicable", missing = false }
  function session.history:read(_, callback)
    nvim.schedule(function()
      callback({ subject = "live", revision = self.revision, entries = { entry }, source = source })
    end)
    return function() end
  end
  local cleared = {}
  function session:mark_answer_seen(id)
    assert(id == self.state.unread_turn_id)
    cleared[#cleared + 1] = id
    self.state.unread_turn_id = nil
    self.history.revision = self.history.revision + 1
    return true
  end
  local receipt = nvim.deepcopy(frame)
  local request = receipt.request
  receipt.type, request.action, request.payload = "mark_answer_seen", 89, "01" .. turn
  request.expected_revision, request.interaction = 12, 0
  local confirm = { v = 1, type = "confirm_answer_seen", controller_id = controller_id, operation_id = operation_id }
  MiniTest.expect.equality(read(controller, receipt).code, "stale_subject")
  for _, change in ipairs({
    { entry, "truncated", true },
    { entry, "role", "user" },
    { entry, "text", "partial" },
    { entry, "seq", 2 },
    { item, "incomplete", true },
    { frame.request, "payload", "00000000000000020001" },
  }) do
    local target, key, value = change[1], change[2], change[3]
    local prior = target[key]
    target[key] = value
    MiniTest.expect.equality(read(controller, frame).answer_seq, nil)
    MiniTest.expect.equality(read(controller, receipt).code, "stale_subject")
    target[key] = prior
  end
  -- A resumed Session keeps these flags. Its new answers are still readable.
  source.replay, source.missing = "unverified", true
  session.state.session_failure = { severity = "warning", category = "limit" }
  local page = read(controller, frame)
  MiniTest.expect.equality(page.answer_seq, 1)
  MiniTest.expect.equality(page.unread_turn_id, turn)
  MiniTest.expect.equality(page.failure, "warning")
  request.interaction = 1
  MiniTest.expect.equality(read(controller, receipt).code, "malformed")
  request.interaction = 0
  request.expected_revision = 11
  MiniTest.expect.equality(read(controller, receipt).code, "stale_subject")
  request.expected_revision = 12
  local function prepare()
    MiniTest.expect.equality(read(controller, receipt).type, "answer_seen_prepared")
  end
  prepare()
  local wrong = nvim.tbl_extend("force", confirm, { operation_id = string.rep("e", 32) })
  MiniTest.expect.equality(read(controller, wrong).code, "stale_subject")
  MiniTest.expect.equality(read(controller, confirm).code, "stale_subject")
  prepare()
  MiniTest.expect.equality(read(controller, nvim.tbl_extend("force", confirm, { extra = true })).code, "malformed")
  prepare()
  MiniTest.expect.equality(read(controller, nvim.tbl_extend("force", confirm, { [""] = true })).code, "malformed")
  prepare()
  local prior = session.state.working_dir
  session.state.working_dir = "/"
  MiniTest.expect.equality(read(controller, confirm).code, "stale_subject")
  session.state.working_dir = prior
  prepare()
  session.history.revision = 13
  MiniTest.expect.equality(read(controller, confirm).code, "stale_subject")
  session.history.revision = 12
  prepare()
  session.state.unread_turn_id = string.rep("b", 32)
  session.history.revision = 13
  MiniTest.expect.equality(read(controller, confirm).code, "stale_subject")
  MiniTest.expect.equality(session.state.unread_turn_id, string.rep("b", 32))
  session.state.unread_turn_id, session.history.revision = turn, 12
  prepare()
  session.state.unread_turn_id = nil
  MiniTest.expect.equality(read(controller, confirm).code, "stale_subject")
  session.state.unread_turn_id = turn
  prepare()
  MiniTest.expect.equality(cleared, {})
  MiniTest.expect.equality(read(controller, confirm), {
    v = 1,
    type = "answer_seen",
    operation_id = operation_id,
    controller_id = controller_id,
    subject_id = request.subject_id,
    turn_id = turn,
    revision = 13,
  })
  MiniTest.expect.equality(read(controller, confirm).code, "stale_subject")
  MiniTest.expect.equality(cleared, { turn })
end

T["a shortened queue entry makes the live page incomplete"] = function()
  local controller, session, request = fixture()
  function session:queue_inspect()
    return {
      revision = 2,
      paused = true,
      uncertain = false,
      entries = { { id = string.rep("1", 32), display_text = string.rep("é", 1000) } },
    }
  end
  local page = read(controller, request)
  MiniTest.expect.equality(page.queue.entries[1].truncated, true)
  MiniTest.expect.equality(page.complete, false)
end

T["the queue view preserves exact Stop outcomes"] = function()
  local controller, session, request = fixture()
  local target = string.rep("ab", 16)
  function session:queue_inspect()
    return {
      revision = 3,
      paused = true,
      uncertain = false,
      entries = {},
      stop = { target_turn_id = target, status = "unknown" },
    }
  end
  MiniTest.expect.equality(read(controller, request).queue.stop, { target_turn_id = target, status = "unknown" })
end

T["observation started during configuration does not reveal an unacknowledged value"] = function()
  local controller, session, request = fixture({
    status = "configuring",
    config_options = {
      {
        id = "model",
        name = "Model",
        type = "select",
        category = "model",
        current_value = "b",
        options = {
          { value = "b", name = "Model B" },
        },
      },
    },
  })
  local result = read(controller, request)
  MiniTest.expect.equality(result.settings, { model = "", effort = "", mode = "" })
  session.state.status = "ready"
  session.history.revision = session.history.revision + 1
  session.observe({ type = "config_options_changed", data = session.state.config_options })
  MiniTest.expect.equality(read(controller, request).settings.model, "Model B")
end

T["reads supported setting choices only at the exact idle Session revision"] = function()
  local controller, session, request = fixture({
    config_options = {
      {
        id = "m",
        name = "Model",
        category = "model",
        type = "select",
        current_value = "a",
        options = { { value = "a", name = "A" }, { value = "b", name = "B" } },
      },
      { id = "secret", name = "Hidden", category = "other", type = "boolean", current_value = true },
    },
  })
  request.type, request.request.action, request.request.payload = "read_settings", 12, "01"
  request.request.expected_revision = controller.subjects[request.request.subject_id].projection.revision
  local page = read(controller, request)
  MiniTest.expect.equality(page.type, "session_settings")
  MiniTest.expect.equality(page.revision, request.request.expected_revision)
  MiniTest.expect.equality(page.options, {
    { category = "model", name = "Model", choices = { "A", "B" }, selected = 1 },
  })
  MiniTest.expect.equality(nvim.json.encode(page):find("secret", 1, true), nil)
  request.grant.groups = { "operate_sessions" }
  MiniTest.expect.equality(read(controller, request).code, "out_of_scope")
  request.grant.groups = { "read" }
  session.state.status = "configuring"
  MiniTest.expect.equality(read(controller, request).options, {})
  session.state.status = "running"
  session.state.turn_id = string.rep("a", 32)
  session.turn_config_id = session.state.turn_id
  session.turn_config_options = nvim.deepcopy(session.state.config_options)
  session.state.config_options[1].current_value = "b"
  local running = read(controller, request)
  MiniTest.expect.equality(running.options, {})
  MiniTest.expect.equality(
    running.turn,
    { id = session.state.turn_id, settings = { model = "A", effort = "", mode = "" } }
  )
  session.state.turn_id = string.rep("b", 32)
  MiniTest.expect.equality(read(controller, request).turn.id, session.turn_config_id)
  session.state.status = "ready"
  request.request.expected_revision = request.request.expected_revision + 1
  MiniTest.expect.equality(read(controller, request).code, "stale_subject")
end

T["accepts a verified exact controller and current scoped Session"] = function()
  local controller, _, request = fixture()
  local result = read(controller, request)
  MiniTest.expect.equality(result.type, "session_page")
  MiniTest.expect.equality(result.subject_id, request.request.subject_id)
  MiniTest.expect.equality(result.operation_id, operation_id)
end

T["exposes only the exact currently stoppable turn"] = function()
  local target = string.rep("a", 32)
  local controller, session, request = fixture({ status = "running", turn_id = target })
  MiniTest.expect.equality(read(controller, request).stop_turn_id, target)
  session.state.status = "ready"
  MiniTest.expect.equality(read(controller, request).stop_turn_id, nil)
end

T["refuses a queue change without a durable owner journal"] = function()
  local controller, session, request = fixture()
  request.type = "queue_move"
  request.grant.groups = { "operate_sessions" }
  request.request.action = 6
  request.request.expected_revision = 4
  local id = string.rep("a", 32)
  request.request.payload = "01" .. id .. "0002"
  request.request.payload_hash = nvim.fn.sha256((request.request.payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)))
  controller.registration = { generation = string.rep("b", 32) }
  local changed = false
  function session:queue_phone()
    changed = true
  end
  local result = read(controller, request)
  MiniTest.expect.equality({ result.type, result.code, changed }, { "error", "unavailable", false })
end

T["fails closed on verifier errors and independently checks scope and identity"] = function()
  local controller, session, request = fixture()
  request.request.operation_id = string.rep("f", 32)
  MiniTest.expect.equality(read(controller, request).code, "unauthenticated")
  request.request.operation_id = operation_id
  request.grant.agents = { "different" }
  MiniTest.expect.equality(read(controller, request).code, "out_of_scope")
  request.grant.agents = { "mock" }
  request.grant.groups = { "operate_sessions" }
  MiniTest.expect.equality(read(controller, request).code, "out_of_scope")
  request.grant.groups = { "read" }
  request.request.controller_id = string.rep("3", 32)
  MiniTest.expect.equality(read(controller, request).code, "stale_subject")
  request.request.controller_id = controller_id
  session.owner.sessions[session.state.id] = { state = session.state }
  MiniTest.expect.equality(read(controller, request).code, "stale_subject")
end

T["rejects non-verified output, subprocess failure, and project boundary escapes"] = function()
  local controller, session, request = fixture()
  request.request.operation_id = string.rep("e", 32)
  MiniTest.expect.equality(read(controller, request).code, "unavailable")
  request.request.operation_id = string.rep("d", 32)
  MiniTest.expect.equality(read(controller, request).code, "unavailable")
  request.request.operation_id = operation_id
  request.grant.projects = { assert(nvim.uv.fs_realpath(session.state.working_dir)) .. "-other" }
  MiniTest.expect.equality(read(controller, request).code, "out_of_scope")
  session.state.working_dir = "/path-that-cannot-exist/phone-control"
  MiniTest.expect.equality(read(controller, request).code, "unavailable")
end

T["refuses a late verifier result after Session disposal"] = function()
  local controller, session, request = fixture()
  local result
  controller:read(nvim.json.encode(request), function(value)
    result = value
  end)
  session.state.status = "disposed"
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  MiniTest.expect.equality(result.code, "stale_subject")
end

T["refuses a revision changed while verification is in flight"] = function()
  local controller, _, request = fixture()
  local projection = controller.subjects[request.request.subject_id].projection
  request.request.expected_revision = projection.revision
  local result
  controller:read(nvim.json.encode(request), function(value)
    result = value
  end)
  projection:record({ type = "state_changed", data = { status = "running" } })
  assert(nvim.wait(5000, function()
    return result ~= nil
  end))
  MiniTest.expect.equality(result.code, "stale_subject")
end

T["fences an owner page after a revision change or Session removal"] = function()
  for _, change in ipairs({ "revision", "untrack" }) do
    local controller, session, request = fixture()
    local reply
    function session.history:read(_, callback)
      reply = callback
      return function() end
    end
    local result
    controller:read(nvim.json.encode(request), function(value)
      result = value
    end)
    assert(nvim.wait(5000, function()
      return reply ~= nil
    end))
    if change == "revision" then
      controller.subjects[request.request.subject_id].projection:record({ type = "state_changed", data = {} })
    else
      controller:untrack(session)
    end
    reply({ subject = "owner", revision = 1, status = "ready", entries = {}, next_before = 0, complete = true })
    MiniTest.expect.equality(result.code, "stale_subject")
  end
end

T["cancels owner reads and suppresses late pages after reconnect"] = function()
  local controller, session, request = fixture()
  local reply, cancelled
  function session.history:read(_, callback)
    reply = callback
    return function()
      cancelled = true
    end
  end
  local called = false
  controller:read(nvim.json.encode(request), function()
    called = true
  end)
  assert(nvim.wait(5000, function()
    return reply ~= nil
  end))
  assert(controller:detach())
  assert(controller:attach(string.rep("3", 32)))
  reply({ subject = "owner", revision = 1, status = "ready", entries = {}, next_before = 0, complete = true })
  MiniTest.expect.equality(cancelled, true)
  MiniTest.expect.equality(called, false)
end

T["refuses a previously attached controller identity"] = function()
  local controller = fixture()
  controller:detach()
  local attached, err = controller:attach(controller_id)
  MiniTest.expect.equality(attached, false)
  MiniTest.expect.equality(err, "controller identity was already used")
end

T["disposal terminates an outstanding verifier and suppresses its callback"] = function()
  local controller, _, request = fixture()
  request.request.operation_id = string.rep("c", 32)
  local called = false
  controller:read(nvim.json.encode(request), function()
    called = true
  end)
  local pid = controller.process.pid
  controller:dispose()
  assert(nvim.wait(5000, function()
    return nvim.uv.kill(pid, 0) == nil
  end))
  nvim.wait(30)
  MiniTest.expect.equality(called, false)
end

T["reports verifier cancellation errors after invalidating authority"] = function()
  local controller = fixture()
  controller.process = {
    kill = function()
      error("synthetic kill failure")
    end,
  }
  local detached, err = controller:detach()
  MiniTest.expect.equality(detached, false)
  MiniTest.expect.equality(err, "could not stop phone-control verifier")
  MiniTest.expect.equality(controller.controller_id, nil)
end

T["returns an advancing cursor when escaped content exceeds the frame bound"] = function()
  local controller, _, request = fixture()
  local projection = controller.subjects[request.request.subject_id].projection
  for _ = 1, 20 do
    projection:record({
      type = "prompt_dispatched",
      data = { prompt = { { type = "text", text = string.rep("\1", 8192) } } },
    })
  end
  local page = read(controller, request)
  MiniTest.expect.equality(page.type, "session_page")
  MiniTest.expect.equality(#nvim.json.encode(page) + 1 <= 262144, true)
  MiniTest.expect.equality(#page.entries < 20, true)
  MiniTest.expect.equality(page.next_before, page.entries[1].seq)
  MiniTest.expect.equality(page.complete, true)
end

return T
