local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Control = require("louiselm.ui.session_control")
local T = MiniTest.new_set({ parametrize = { {}, { true } } })
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function wait_for(description, predicate)
  assert(nvim.wait(6000, predicate, 10), description)
end

local function pid(state)
  return assert(tonumber(state.acp_session_id:match("^(%d+)%-")))
end

local function fixture(share, with_chat)
  local directory = nvim.fn.tempname()
  nvim.fn.mkdir(directory, "p")
  local api, err = Session.new({
    mock = {
      provider = "test",
      command = "python3",
      args = { nvim.fn.getcwd() .. "/tests/mock/shared_delegation.py", directory .. "/pids" },
      share_delegated_process = share,
    },
  }, nil, { usage_directory = directory .. "/usage" })
  assert(api, nvim.inspect(err))
  local chat = with_chat and assert(require("louiselm.ui.chat").new(api))
  local permissions, chunks = {}, {}
  local control = Control.new(api, function(session)
    local id = session:inspect().id
    session:on(function(event)
      if event.type == "permission_requested" then
        permissions[id] = event
      elseif event.type == "chunk" then
        chunks[id] = (chunks[id] or "") .. event.data.content.text
      end
    end)
    if chat then
      assert(chat:attach(session, { background = true }))
      return chat:buffer(id)
    end
    return 100 + #api:list_sessions()
  end)
  MiniTest.finally(function()
    control:dispose()
    if chat then
      chat:dispose()
    end
    local disposed, disposal_error
    assert(api:dispose(function(ok, failure)
      disposed, disposal_error = ok, failure
    end))
    wait_for("API disposal", function()
      return disposed ~= nil
    end)
    assert(disposed, disposal_error)
    local flushed, recording_error
    api:flush_recording(function(failure)
      flushed, recording_error = true, failure
    end)
    wait_for("recording cleanup", function()
      return flushed
    end)
    assert(not recording_error, recording_error and recording_error.message)
    nvim.fn.delete(directory, "rf")
  end)
  return api, control, directory, permissions, chunks
end

T["only opted-in delegated Sessions share a process and keep it until the last close"] = function(share)
  local api, control, directory, permissions, chunks = fixture(share)
  local function inspect(id)
    local state = assert(control:request({ action = "inspect", id = id, result = true }))
    assert(state.phase ~= "failed", state.error)
    return state
  end

  local coordinator = assert(api:create_session("mock", { cwd = directory }))
  wait_for("coordinator ready", function()
    return coordinator:inspect().status == "ready"
  end)
  local coordinator_pid = pid(coordinator:inspect())
  -- Queue both starts before either Agent can finish initialization.
  for _, id in ipairs({ "left", "right" }) do
    assert(
      control:request({ action = "start", id = id, agent = "mock", cwd = directory, prompt = id, timeout_ms = false })
    )
  end
  wait_for("both independent permissions", function()
    return permissions[inspect("left").session_id] ~= nil and permissions[inspect("right").session_id] ~= nil
  end)
  local left, right = inspect("left"), inspect("right")
  local left_pid, right_pid = pid(left), pid(right)
  local found = assert(Control.discover(api, { mock = {} }, { action = "discover" }))
  MiniTest.expect.equality(#found.sessions, 3)
  for _, row in ipairs(found.sessions) do
    local pooled = share and row.session_id ~= coordinator.state.id
    MiniTest.expect.equality(row.process, pooled and "shared" or "dedicated")
  end
  if share then
    MiniTest.expect.equality(right_pid, left_pid)
  else
    assert(right_pid ~= left_pid)
  end
  assert(left_pid ~= coordinator_pid and right_pid ~= coordinator_pid)
  assert(left.acp_session_id ~= right.acp_session_id)
  for _, worker in ipairs({ left, right }) do
    MiniTest.expect.equality(permissions[worker.session_id].data.request_id, "ask:" .. worker.acp_session_id)
    MiniTest.expect.equality(worker.result.text, worker.id)
  end

  -- The peer sends history before acknowledging session/load while both turns are pending.
  assert(control:request({
    action = "resume",
    id = "recover",
    agent = "mock",
    cwd = directory,
    acp_session_id = "saved-worker",
  }))
  wait_for("worker resumed", function()
    return inspect("recover").phase == "completed"
  end)
  local recovered = inspect("recover")
  local recovered_pid = assert(tonumber(chunks[recovered.session_id]:match("^history from (%d+)$")))
  if share then
    MiniTest.expect.equality(recovered_pid, left_pid)
  else
    assert(recovered_pid ~= left_pid and recovered_pid ~= right_pid)
  end
  assert(recovered_pid ~= coordinator_pid)
  MiniTest.expect.equality(#nvim.fn.readfile(directory .. "/pids"), share and 2 or 4)
  MiniTest.expect.equality(chunks[left.session_id], "left")
  MiniTest.expect.equality(chunks[right.session_id], "right")

  assert(control:request({ action = "cancel", id = "left" }))
  wait_for("left turn cancelled", function()
    return inspect("left").phase == "cancelled"
  end)
  local function close(worker)
    local session = assert(api:get_session(worker.session_id))
    local result
    assert(session:dispose(nil, function(ok, err)
      result = { ok = ok, err = err, fast = nvim.in_fast_event() }
    end))
    assert(not result, "disposal callback ran inline")
    wait_for("worker disposed", function()
      return result ~= nil
    end)
    assert(result.ok, result.err)
    assert(not result.fast, "disposal callback ran on a fast event")
    MiniTest.expect.equality(session:inspect().status, "disposed")
  end
  close(left)
  assert(permissions[right.session_id].respond({ outcome = { outcome = "selected", optionId = "allow" } }))
  wait_for("right turn completed", function()
    return inspect("right").phase == "completed"
  end)
  MiniTest.expect.equality(
    inspect("right").result.text,
    share and ("right after closing " .. left.acp_session_id) or "right done"
  )
  close(right)
  MiniTest.expect.equality(nvim.uv.kill(recovered_pid, 0), 0)
  close(recovered)
  for _, worker_pid in ipairs({ left_pid, right_pid, recovered_pid }) do
    wait_for("last close stops the worker process", function()
      return nvim.uv.kill(worker_pid, 0) == nil
    end)
  end
  MiniTest.expect.equality(nvim.uv.kill(coordinator_pid, 0), 0)
end

T["coordination follows individual Sessions under either process policy"] = function(share)
  local caller
  local api, control, directory, permissions = fixture(share, true)
  local function launch(id)
    return control:request({
      action = "start",
      id = id,
      agent = "mock",
      cwd = directory,
      prompt = id,
      coordination = caller and { acp_session_id = caller.acp_session_id, issue = "test-1", scope = "Read" },
    })
  end
  local function complete(id)
    assert(launch(id))
    if caller then
      assert(assert(control:review_assignment(id)).decide("approve_once"))
    end
    local function inspect()
      local snapshot = assert(control:request({ action = "inspect", id = id }))
      assert(snapshot.phase ~= "failed", snapshot.error)
      return snapshot
    end
    wait_for("worker permission", function()
      return permissions[inspect().session_id] ~= nil
    end)
    assert(permissions[inspect().session_id].respond({ outcome = { outcome = "selected", optionId = "allow" } }))
    wait_for("worker completed", function()
      return inspect().phase == "completed"
    end)
    return assert(api:get_session(inspect().session_id))
  end
  local coordinator = assert(api:create_session("mock", { cwd = directory }))
  wait_for("coordinator ready", function()
    return coordinator:inspect().status == "ready"
  end)
  local ordinary = complete("ordinary")
  caller = coordinator
  local left, right = complete("one"), complete("two")
  local pool = pid(ordinary:inspect())
  for _, worker in ipairs({ left, right }) do
    MiniTest.expect.equality(pid(worker:inspect()) == pool, share == true)
  end
  assert(control:coordinate("ordinary", "appoint", coordinator, "test-1", "Read"))
  assert(control:coordinate("one", "transfer", ordinary, "test-1", "Read"))
  caller = right
  local snapshot = assert(control:request({ action = "inspect", id = "one" }))
  local assignment = assert(snapshot.live.coordination)
  MiniTest.expect.equality(assignment.coordinator, "mock/" .. ordinary.acp_session_id)
  local sent, reason = control:request({
    action = "followup",
    id = "sibling",
    acp_session_id = caller.acp_session_id,
    target = "one",
    if_revision = assignment.revision,
    prompt = "Read",
  })
  MiniTest.expect.equality(sent, nil)
  MiniTest.expect.equality(reason, "different coordinator")
  local request = {
    action = "followup",
    id = "approved",
    target = "one",
    acp_session_id = ordinary.acp_session_id,
    if_revision = assignment.revision,
    prompt = "Read",
  }
  assert(control:request(request))
  permissions[left.state.id] = nil
  assert(assert(control:review("approved")).decide("approve_once"))
  wait_for("second permission", function()
    return permissions[left.state.id] ~= nil
  end)
  assert(permissions[left.state.id].respond({ outcome = { outcome = "selected", optionId = "allow" } }))
  wait_for("follow-up delivered", function()
    return assert(control:request({ action = "inspect", id = "approved" })).phase == "completed"
  end)
  MiniTest.expect.equality(left.state.current_turn, 2)
  MiniTest.expect.equality(right.state.current_turn, 1)
  caller = ordinary
  local another = complete("third")
  MiniTest.expect.equality(pid(another:inspect()) == pool, share == true)
end

return T
