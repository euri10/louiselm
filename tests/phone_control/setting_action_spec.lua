local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local owner_reports = require("tests.fixtures.phone_owner_reports")
local Controller = require("louiselm.phone_control.controller")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")
local Session = require("louiselm.session")
local Permission = require("louiselm.permission")

local T = MiniTest.new_set()

local function registered_session()
  require("needs_linux")("PID namespaces and the boot clock in /proc")
  local root, directory = nvim.fn.getcwd(), nvim.fn.tempname()
  assert(nvim.fn.mkdir(directory, "p") == 1)
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
  local listener, pipe = assert(nvim.uv.new_pipe(false)), assert(nvim.uv.new_pipe(false))
  local peer
  assert(listener:bind(directory .. "/receiver.sock") == 0)
  assert(listener:listen(1, function(err)
    assert(not err)
    peer = assert(nvim.uv.new_pipe(false))
    assert(listener:accept(peer) == 0)
  end) == 0)
  pipe:connect(directory .. "/receiver.sock", function(err)
    assert(not err)
  end)
  assert(nvim.wait(5000, function()
    return peer ~= nil
  end))
  local namespace = assert(nvim.uv.fs_readlink("/proc/self/ns/pid"))
  local verifier = { "python3", root .. "/tests/fixtures/phone_clock_verifier.py", "healthy" }
  local process = assert(Process.new(nvim.uv.os_getpid(), namespace, verifier))
  local clock = Clock.new(verifier)
  for _, item in ipairs({ process, clock }) do
    local opened
    item:open(function(ok)
      opened = ok
    end)
    assert(nvim.wait(5000, function()
      return opened ~= nil
    end) and opened)
  end
  local advertised = {
    {
      id = "model",
      name = "Model",
      category = "model",
      type = "select",
      currentValue = "a",
      options = { { value = "a", name = "A" }, { value = "b", name = "B" } },
    },
    {
      id = "access",
      name = "Access",
      category = "mode",
      type = "select",
      currentValue = "safe",
      options = { { value = "safe", name = "Ask first" }, { value = "full", name = "Full access" } },
    },
  }
  local api = assert(Session.new({
    mock = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        root .. "/tests/mock/init.lua",
        "-c",
        "lua require('louiselm.dev.mock_agent').run("
          .. nvim.inspect({ config_options = advertised, mode = "permission" })
          .. ")",
      },
    },
  }, nil, { usage_directory = directory .. "/usage" }))
  local controller = Controller.new({ service = { "python3", root .. "/tests/fixtures/phone_control_owner_stub.py" } })
  MiniTest.finally(function()
    controller:dispose()
    local disposed, disposal_error
    assert(api:dispose(function(ok, err)
      disposed, disposal_error = ok, err
    end))
    assert(nvim.wait(6000, function()
      return disposed ~= nil
    end))
    assert(disposed, disposal_error)
    local flushed
    api:flush_recording(function()
      flushed = true
    end)
    assert(nvim.wait(6000, function()
      return flushed
    end))
    process:dispose()
    clock:dispose()
    for _, handle in ipairs({ listener, pipe, peer }) do
      if not handle:is_closing() then
        handle:close()
      end
    end
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
    nvim.fn.delete(directory, "rf")
  end)
  local session = assert(api:create_session("mock", { cwd = root }))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  local controller_id = string.rep("01", 16)
  assert(
    controller:attach(
      controller_id,
      { pipe = pipe, process = process, clock = clock, generation = string.rep("09", 16) }
    )
  )
  local subject = assert(controller:track(session))
  local payload = string.char(1, 1, 2)
  local request = {
    v = 1,
    type = "set_setting",
    controller_id = controller_id,
    grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "mock" }, groups = { "operate_sessions" } },
    period = {},
    proof = {},
    request = {
      controller_id = controller_id,
      subject_id = subject,
      operation_id = string.rep("02", 16),
      receiver_identity = string.rep("03", 32),
      grant_id = string.rep("04", 16),
      grant_revision = 1,
      period_id = string.rep("05", 16),
      action = 13,
      interaction = 1,
      expected_revision = controller.subjects[subject].projection.revision,
      payload = "010102",
      payload_hash = nvim.fn.sha256(payload),
    },
  }
  local function read(message)
    local result
    controller:read(nvim.json.encode(message), function(value)
      result = value
    end)
    assert(nvim.wait(6000, function()
      return result ~= nil
    end))
    return result
  end
  local function commit(operation, gate)
    return read({
      v = 2,
      type = "action_commit",
      controller_id = controller_id,
      operation_id = operation,
      gate_id = string.rep(gate, 16),
      remaining_ms = 5000,
    })
  end
  return session, request, read, commit, directory, controller, api, root, subject
end

T["Close needs current review, operate permission and the original work at gate use"] = function()
  local session, request, read, commit, directory, controller, api, root = registered_session()
  local worker = assert(api:create_session("mock", { cwd = root, delegated = true }))
  assert(nvim.wait(6000, function()
    return worker:inspect().status == "ready"
  end))
  assert(controller:track(worker))
  assert(worker:prompt("delegated work"))
  assert(nvim.wait(6000, function()
    return worker:inspect().status == "waiting_permission"
  end))
  local signed = request.request
  local function review()
    signed.action, request.type, signed.payload, signed.expected_revision = 1, "read_session", "00000000000000000001", 0
    local page = read(request)
    MiniTest.expect.equality(page.type, "session_page")
    signed.action, request.type, signed.payload, signed.expected_revision = 14, "close_session", "01", page.revision
    signed.payload_hash = nvim.fn.sha256(string.char(1))
  end
  request.grant.groups = { "read" }
  review()
  MiniTest.expect.equality(read(request).code, "out_of_scope")
  request.grant.groups = { "read", "operate_sessions" }
  signed.interaction = 0
  MiniTest.expect.equality(read(request).code, "malformed")
  signed.interaction = 1
  MiniTest.expect.equality(read(request).type, "action_prepared")
  local permission
  session:on(function(event)
    if event.type == "permission_requested" then
      permission = event
    end
  end)
  assert(session:prompt("new work"))
  assert(nvim.wait(6000, function()
    return permission ~= nil
  end))
  MiniTest.expect.equality(commit(signed.operation_id, "06").state, "fenced_no_effect")
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  signed.operation_id = string.rep("0a", 16)
  review()
  MiniTest.expect.equality(read(request).type, "action_prepared")
  local queued
  assert(session:enqueue("waiting", function(id, err)
    assert(id, err)
    queued = true
  end))
  assert(nvim.wait(6000, function()
    return queued and not session:queue_inspect().pending
  end))
  MiniTest.expect.equality(commit(signed.operation_id, "07").state, "fenced_no_effect")
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "waiting")
  assert(session.queue):pause("review before dispatch")
  assert(nvim.wait(6000, function()
    local queue = session:queue_inspect()
    return queue.paused and not queue.pending
  end))
  signed.operation_id = string.rep("0b", 16)
  review()
  MiniTest.expect.equality(read(request).type, "action_prepared")
  MiniTest.expect.equality(commit(signed.operation_id, "08").state, "accepted")
  assert(nvim.wait(6000, function()
    for _, report in ipairs(owner_reports(directory)) do
      if
        report.identity.operation_id == signed.operation_id
        and type(report.outcome) == "table"
        and report.outcome.completed
      then
        return true
      end
    end
    return false
  end))
  MiniTest.expect.equality(session:inspect().status, "disposed")
  assert(session:queue_inspect().disposed)
  MiniTest.expect.equality(worker:inspect().status, "waiting_permission")
  MiniTest.expect.equality(worker:inspect().config_options[2].current_value, "safe")
  assert(not permission.respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
end

---Deliver ordinary Agent output through the Session's own update path.
local function stream(session, text)
  local before = session.history.revision
  assert(session.client).options.on_notification({
    method = "session/update",
    params = {
      sessionId = session.acp_session_id,
      update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = text } },
    },
  })
  assert(session.history.revision > before)
end

-- Captured question in proxy Session 01a15350-f134-71f0-bd33-d506e3bb2f50,
-- log.jsonl:80. Its arrival during this review is synthetic.
local function ask_question(session)
  local request = nvim.json.decode(table.concat(nvim.fn.readfile("tests/fixtures/grok_ask_user_question.json"), "\n"))
  request.params.sessionId = session.acp_session_id
  local unsubscribe = session:on(function(event)
    if event.type == "interaction_requested" then
      assert(event.claim())
    end
  end)
  assert(session.client).options.on_request(request, function()
    return true
  end)
  unsubscribe()
  return assert(session.interactions[1].event)
end

local function writing_session(action)
  local session, request, read, commit = registered_session()
  request.grant.groups = { "read", "operate_sessions" }
  assert(session:prompt("busy"))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "waiting_permission"
  end))
  local function refresh()
    local message = nvim.deepcopy(request)
    message.type, message.request.action = "read_session", 1
    message.request.payload, message.request.expected_revision = "00000000000000000001", 0
    local page = read(message)
    MiniTest.expect.equality(page.type, "session_page")
    return page
  end
  local page = refresh()
  local signed = request.request
  signed.action, signed.expected_revision = action, page.revision
  request.type = ({ [3] = "send_prompt", [9] = "stop_turn", [10] = "stop_and_send" })[action]
  signed.payload = "01" .. (action == 3 and "" or assert(page.stop_turn_id)) .. (action == 9 and "" or "6e657874")
  signed.payload_hash = nvim.fn.sha256((signed.payload:gsub("..", function(pair)
    return string.char(tonumber(pair, 16))
  end)))
  local function prepare()
    MiniTest.expect.equality(read(request).type, "action_prepared")
  end
  return session, refresh, prepare, function()
    return commit(signed.operation_id, "06")
  end
end

for _, action in ipairs({ 3, 9, 10 }) do
  local name = ({ [3] = "Busy Send", [9] = "Stop", [10] = "Stop and send" })[action]
  T[name .. " survives output before refresh, preparation and gate use"] = function()
    local session, refresh, prepare, commit = writing_session(action)
    stream(session, "one ")
    refresh()
    stream(session, "two ")
    prepare()
    stream(session, "three ")
    local result = commit()
    MiniTest.expect.equality(result.state, action == 3 and "queued" or "accepted")
    if action == 3 then
      MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "next")
    end
  end

  if action ~= 9 then
    for _, change in ipairs({ "request", "queue", "turn", "status", "question", "pending queue" }) do
      T[name .. " refuses a changed " .. change .. " at gate use"] = function()
        local session, _, prepare, commit = writing_session(action)
        prepare()
        if change ~= "pending queue" then
          stream(session, "output")
        end
        if change == "pending queue" then
          -- A save can start without publishing a new revision.
          local inspect = session.queue_inspect
          function session:queue_inspect()
            local snapshot = inspect(self)
            snapshot.pending = true
            return snapshot
          end
        elseif change == "request" then
          -- A new permission can have identical labels.
          session.permission_event = nvim.deepcopy(assert(session.permission_event))
        elseif change == "question" then
          ask_question(session)
        elseif change == "queue" then
          local queued
          assert(session:enqueue("desktop", function(id, err)
            queued = assert(id, err)
          end))
          assert(nvim.wait(6000, function()
            return queued and not session:queue_inspect().pending
          end))
        elseif change == "turn" then
          session.state.turn_id = string.rep("ee", 16)
        else
          session.state.status = "cancelling"
        end
        local result = commit()
        MiniTest.expect.equality({ result.state, result.code }, { "fenced_no_effect", "stale_subject" })
        local queue = session:queue_inspect()
        MiniTest.expect.equality(#queue.entries, change == "queue" and 1 or 0)
        MiniTest.expect.equality(queue.replacement, nil)
      end
    end
  end
end

T["Close accepts new output but refuses a new request after the review"] = function()
  local session, request, read, commit = registered_session()
  request.grant.groups = { "read", "operate_sessions" }
  local signed = request.request
  local function review()
    signed.action, request.type, signed.payload, signed.expected_revision = 1, "read_session", "00000000000000000001", 0
    local page = read(request)
    signed.action, request.type, signed.payload, signed.expected_revision = 14, "close_session", "01", page.revision
    signed.payload_hash = nvim.fn.sha256(string.char(1))
  end
  assert(session:prompt("write for a long time"))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "waiting_permission"
  end))
  review()
  stream(session, "one ")
  local question = ask_question(session)
  MiniTest.expect.equality(read(request).type, "action_prepared")
  MiniTest.expect.equality(commit(signed.operation_id, "06").state, "fenced_no_effect")
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  assert(question.respond({ outcome = "cancelled" }))
  signed.operation_id = string.rep("0a", 16)
  review()
  stream(session, "two ")
  MiniTest.expect.equality(read(request).type, "action_prepared")
  stream(session, "three ")
  MiniTest.expect.equality(commit(signed.operation_id, "07").state, "accepted")
  assert(nvim.wait(6000, function()
    return session:inspect().status == "disposed"
  end))
end

for _, failure in ipairs({ "queue", "shutdown" }) do
  T["Close retains unknown after failed " .. failure] = function()
    local session, request, read, commit, directory = registered_session()
    request.grant.groups = { "read", "operate_sessions" }
    local signed = request.request
    if failure == "queue" then
      assert(session:prompt("busy"))
      assert(nvim.wait(6000, function()
        return session:inspect().status == "waiting_permission"
      end))
      local waiting
      assert(session:enqueue("waiting", function(id, err)
        assert(id, err)
        waiting = true
      end))
      assert(nvim.wait(6000, function()
        return waiting and not session:queue_inspect().pending
      end))
      session.owner.queue_store.save = function(_, _, _, snapshot, callback)
        assert(snapshot.state.disposed)
        nvim.schedule(function()
          callback("uncertain fence")
        end)
      end
    else
      local client = assert(session.client)
      local close = client.close
      client.close = function(self)
        assert(close(self))
        return false, "shutdown not confirmed"
      end
    end
    signed.action, request.type, signed.payload, signed.expected_revision = 1, "read_session", "00000000000000000001", 0
    local page = read(request)
    signed.action, request.type, signed.payload, signed.expected_revision = 14, "close_session", "01", page.revision
    signed.payload_hash = nvim.fn.sha256(string.char(1))
    MiniTest.expect.equality(read(request).type, "action_prepared")
    local result = commit(signed.operation_id, "07")
    assert(nvim.wait(6000, function()
      for _, report in ipairs(owner_reports(directory)) do
        if report.outcome == "unknown" then
          return true
        end
      end
      return false
    end))
    if failure == "queue" then
      assert(session:queue_inspect().uncertain)
      assert(session:abandon())
    end
    MiniTest.expect.equality(
      result.evidence,
      nvim.fn.sha256(
        "louiselm-phone-owner-accepted-v1:" .. signed.operation_id .. ":" .. signed.subject_id .. ":" .. failure
      )
    )
  end
end

T["a registered phone changes only the reviewed Session option and records its acknowledgement"] = function()
  local session, request, read, commit, directory, controller, api, root, subject = registered_session()
  local blocked_change, blocked_turn
  session:on(function(event)
    if event.type == "state_changed" and event.data.status == "configuring" then
      blocked_change = select(2, session:set_config_option("model", "a"))
      blocked_turn = select(2, session:prompt("must not race"))
    end
  end)
  MiniTest.expect.equality(read(request).code, "out_of_scope")
  request.grant.groups = { "read", "operate_sessions" }
  MiniTest.expect.equality(read(request).type, "action_prepared")
  MiniTest.expect.equality(commit(request.request.operation_id, "06").state, "accepted")
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready" and session:inspect().config_options[1].current_value == "b"
  end))
  MiniTest.expect.equality({ blocked_change, blocked_turn }, { "session is not idle", "session is not ready" })
  assert(nvim.wait(6000, function()
    for _, report in ipairs(owner_reports(directory)) do
      if
        report.identity.operation_id == request.request.operation_id
        and type(report.outcome) == "table"
        and report.outcome.completed
      then
        return true
      end
    end
    return false
  end))
  request.request.operation_id = string.rep("07", 16)
  MiniTest.expect.equality(read(request).type, "action_prepared")
  local stale = commit(request.request.operation_id, "08")
  MiniTest.expect.equality({ stale.state, stale.code }, { "fenced_no_effect", "stale_subject" })
  MiniTest.expect.equality(session:inspect().config_options[1].current_value, "b")

  local function select_full_access(target, subject_id, operation, gate)
    request.request.subject_id = subject_id
    request.request.operation_id = string.rep(operation, 16)
    request.request.expected_revision = controller.subjects[subject_id].projection.revision
    request.request.payload = "010202"
    request.request.payload_hash = nvim.fn.sha256(string.char(1, 2, 2))
    MiniTest.expect.equality(read(request).type, "action_prepared")
    MiniTest.expect.equality(commit(request.request.operation_id, gate).state, "accepted")
    assert(nvim.wait(6000, function()
      return target:inspect().status == "ready" and target:inspect().config_options[2].current_value == "full"
    end))
  end

  select_full_access(session, subject, "0a", "0b")
  local manual
  session:on(function(event)
    if event.type == "permission_requested" then
      manual = event
    end
  end)
  assert(session:prompt("manual policy"))
  assert(
    nvim.wait(6000, function()
      return manual ~= nil
    end),
    "Full access must not bypass LouiseLM's manual permission policy"
  )
  assert(manual.respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))

  local prompted, completed = false, false
  local auto = assert(api:create_session("mock", {
    cwd = root,
    permission_policy = assert(Permission.policy("auto-approve-scoped", { paths = { "mock.txt" } })),
    on_event = function(event)
      if event.type == "permission_requested" then
        prompted = true
      end
    end,
  }))
  assert(nvim.wait(6000, function()
    return auto:inspect().status == "ready"
  end))
  local auto_subject = assert(controller:track(auto))
  select_full_access(auto, auto_subject, "0c", "0d")
  assert(auto:prompt("automatic policy", function(_, err)
    assert(err == nil, err)
    completed = true
  end))
  assert(
    nvim.wait(6000, function()
      return completed
    end),
    "Full access must preserve scoped automatic approval"
  )
  MiniTest.expect.equality(prompted, false)
end

return T
