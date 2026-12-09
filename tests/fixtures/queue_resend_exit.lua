-- Resume an interrupted mock turn, explicitly resend it, then really quit.
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local root = nvim.fn.getcwd()
local directory = assert(nvim.env.LOUISELM_QUEUE_TEST_DIR)
local acp_id = assert(nvim.fn.readfile(directory .. "/ready")[1])
local peer_result = nvim.env.LOUISELM_QUEUE_TEST_PEER_RESULT == "1"
local api = assert(require("louiselm.session").new({
  mock = {
    provider = "test",
    command = nvim.v.progpath,
    args = {
      "--headless",
      "--noplugin",
      "-u",
      root .. "/tests/mock/init.lua",
      "-c",
      "lua require('louiselm.dev.mock_agent').run()",
    },
    env = { LOUISELM_MOCK_MODE = peer_result and "permission" or "hold" },
  },
}, nil, { usage_directory = directory }))
local session = assert(api:load_session("mock", acp_id, { cwd = root }))
assert(
  nvim.wait(10000, function()
    return session:inspect().status == "ready"
  end, 10),
  "Session did not resume"
)
local queue = session:queue_inspect()
assert(queue.recovery_review and queue.active, "missing interrupted instruction")
local permission
session:on(function(event)
  if event.type == "permission_requested" then
    permission = event
  end
end)
if not peer_result then
  local chat = assert(require("louiselm.ui.chat").new(api))
  assert(chat:attach(session))
  local buffer = chat:buffer()
  if buffer ~= nil then
    nvim.api.nvim_set_current_buf(buffer)
  end
end
local done, changed, failure
assert(session:queue_resolve_active(queue.active.id, queue.revision, "resend", function(ok, err)
  done, changed, failure = true, ok, err
end))
assert(
  nvim.wait(10000, function()
    return done
  end, 10),
  "decision did not finish"
)
assert(changed, failure)
assert(
  nvim.wait(10000, function()
    local current = session:queue_inspect()
    return current.active_status == "dispatched" and current.active_turn_id ~= nil and not current.pending
  end, 10),
  "resend was not dispatched"
)
local flushed
api:flush_recording(function(err)
  assert(err == nil, err)
  flushed = true
end)
assert(
  nvim.wait(10000, function()
    return flushed
  end, 10),
  "recording did not flush"
)
if peer_result then
  assert(
    nvim.wait(10000, function()
      return permission ~= nil
    end, 10),
    "mock permission request did not arrive"
  )
  nvim.fn.writefile({ assert(session:queue_inspect().active_turn_id) }, directory .. "/resent-turn")
  local recording = session.owner.recording
  local append = recording.append
  -- Hold the asynchronous recorder while the real peer response arrives.
  recording.busy = true
  recording.append = function(self, record, callback, exit_outcome)
    append(self, record, callback, exit_outcome)
    local data = rawget(record, "data")
    if rawget(record, "kind") == "outcome" and type(data) == "table" and data.peer_response then
      nvim.schedule(function()
        nvim.cmd("qa")
      end)
    end
  end
  assert(permission.respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
  nvim.wait(10000)
  error("peer outcome did not trigger editor exit")
end
if nvim.env.LOUISELM_QUEUE_TEST_OTHER_UNRESOLVED == "1" then
  local recording = assert(require("louiselm.session.recording").new(directory, function() end))
  flushed = false
  recording:append({
    id = "unrelated-unresolved-turn",
    agent = "mock",
    provider = "test",
    acp_session_id = acp_id,
    prepared_at = "2026-12-09T00:00:00Z",
    options = {},
  }, function(err)
    assert(err == nil, err)
    flushed = true
  end)
  assert(
    nvim.wait(10000, function()
      return flushed
    end, 10),
    "unrelated turn did not flush"
  )
end
if nvim.env.LOUISELM_QUEUE_TEST_OTHER_PREPARING == "1" then
  local other = assert(api:create_session("mock", { cwd = root }))
  assert(
    nvim.wait(10000, function()
      return other:inspect().status == "ready"
    end, 10),
    "other Session did not start"
  )
  local recording = session.owner.recording
  local append = recording.append
  -- Model a prepared fact and its asynchronous barrier still awaiting storage.
  recording.append = function(self, record, callback, exit_outcome)
    if rawget(record, "id") == nil then
      append(self, record, callback, exit_outcome)
    end
  end
  recording.flush = function() end
  assert(other:prompt("uncommitted prepared turn"))
  assert(other:inspect().status == "preparing")
end
if nvim.env.LOUISELM_QUEUE_TEST_LOCK == "1" then
  nvim.system({
    "python3",
    "-c",
    [[import pathlib, sqlite3, sys, time
directory = pathlib.Path(sys.argv[1])
database = sqlite3.connect(directory / "turns.sqlite3")
database.execute("BEGIN IMMEDIATE")
(directory / "locked").touch()
time.sleep(0.5)
database.commit()
database.close()]],
    directory,
  }, { detach = true, stdout = false, stderr = false })
  assert(
    nvim.wait(10000, function()
      return nvim.uv.fs_stat(directory .. "/locked") ~= nil
    end, 10),
    "recording lock was not held"
  )
end
if nvim.env.LOUISELM_QUEUE_TEST_UNSAFE == "1" then
  assert(nvim.uv.fs_chmod(directory .. "/turns.sqlite3", 420))
end
nvim.cmd("qa")
