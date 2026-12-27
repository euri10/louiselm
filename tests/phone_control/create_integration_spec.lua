local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local owner_reports = require("tests.fixtures.phone_owner_reports")
local Controller = require("louiselm.phone_control.controller")
local Clock = require("louiselm.phone_control.boot_clock")
local Process = require("louiselm.phone_control.process_identity")
local Registry = require("louiselm.session.registry")
local Session = require("louiselm.session")

local T = MiniTest.new_set()

local function create_session(startup_failure)
  require("needs_linux")("PID namespaces and the boot clock in /proc")
  local root = assert(nvim.uv.fs_realpath(nvim.fn.getcwd()))
  local directory = nvim.fn.tempname()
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
  assert(nvim.wait(3000, function()
    return peer ~= nil
  end))
  local verifier = { "python3", root .. "/tests/fixtures/phone_clock_verifier.py", "healthy" }
  local process = assert(Process.new(nvim.uv.os_getpid(), assert(nvim.uv.fs_readlink("/proc/self/ns/pid")), verifier))
  local clock = Clock.new(verifier)
  local function open(object)
    local result
    object:open(function(ok)
      result = ok
    end)
    assert(nvim.wait(3000, function()
      return result ~= nil
    end))
    assert(result)
  end
  open(process)
  open(clock)
  local definition = {
    provider = "test-service",
    command = startup_failure and "/bin/false" or nvim.v.progpath,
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
  local chat = assert(require("louiselm.ui.chat").new(api, { markdown_highlighting = false }))
  local attachment_error
  local controller = Controller.new({
    service = { nvim.fn.exepath("python3"), root .. "/tests/fixtures/phone_control_owner_stub.py" },
    agents = { mock = definition },
    registry = api,
    on_created = function(created)
      local ok, attached, err = pcall(chat.attach, chat, created, { background = true })
      attachment_error = not ok and tostring(attached) or (type(err) == "string" and err or nil)
      return ok and attached == true, attachment_error
    end,
  })
  local unsubscribe = Registry.observe_sessions(function(session, present)
    if present then
      controller:track(session)
    else
      controller:untrack(session)
    end
  end)
  MiniTest.finally(function()
    unsubscribe()
    assert(controller:dispose())
    assert(chat:dispose())
    assert(api:dispose())
    local flushed = false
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
  local controller_id, subject_id, operation = string.rep("01", 16), string.rep("02", 16), string.rep("03", 16)
  assert(controller:attach(controller_id, {
    pipe = pipe,
    process = process,
    clock = clock,
    generation = string.rep("09", 16),
  }))
  local payload = string.char(1) .. string.rep(string.char(4), 16) .. "mock"
  local message = {
    v = 1,
    type = "create_session",
    controller_id = controller_id,
    grant = { projects = { root }, agents = { "mock" }, groups = { "read", "operate_sessions" } },
    period = {},
    proof = {},
    create_project = { id = string.rep("04", 16), path = root, agent = "mock" },
    request = {
      controller_id = controller_id,
      subject_id = subject_id,
      operation_id = operation,
      receiver_identity = string.rep("05", 32),
      grant_id = string.rep("06", 16),
      grant_revision = 1,
      period_id = string.rep("07", 16),
      action = 51,
      interaction = 1,
      expected_revision = 0,
      payload = (payload:gsub(".", function(byte)
        return string.format("%02x", byte:byte())
      end)),
      payload_hash = nvim.fn.sha256(payload),
    },
  }
  local function read(value)
    local result
    controller:read(nvim.json.encode(value), function(response)
      result = response
    end)
    assert(nvim.wait(6000, function()
      return result ~= nil
    end))
    return result
  end
  local wrong_project = nvim.deepcopy(message)
  wrong_project.create_project.id = string.rep("05", 16)
  MiniTest.expect.equality(read(wrong_project).code, "malformed")
  local unapproved_agent = nvim.deepcopy(message)
  unapproved_agent.grant.agents = { "other" }
  MiniTest.expect.equality(read(unapproved_agent).code, "out_of_scope")
  local revoked = nvim.deepcopy(message)
  revoked.grant.groups = { "read" }
  MiniTest.expect.equality(read(revoked).code, "out_of_scope")
  MiniTest.expect.equality(api:list_sessions(), {})
  local prepared = read(message)
  MiniTest.expect.equality(prepared.type, "action_prepared")
  MiniTest.expect.equality(api:list_sessions(), {})
  local result = read({
    v = 2,
    type = "action_commit",
    controller_id = controller_id,
    operation_id = operation,
    gate_id = string.rep("08", 16),
    remaining_ms = 5000,
  })
  if startup_failure then
    assert(result.state == "accepted" or result.code == "unavailable")
    local reports = directory .. "/owner-reports.jsonl"
    assert(nvim.wait(6000, function()
      for _, report in ipairs(owner_reports(directory)) do
        if report.outcome == "unknown" then
          return true
        end
      end
      return false
    end))
    MiniTest.expect.equality(api:list_sessions(), {})
    assert(not table.concat(nvim.fn.readfile(reports), "\n"):find('"completed"', 1, true))
    return
  end
  MiniTest.expect.equality(result.state, "accepted")
  local shown = nvim.wait(6000, function()
    local subject = controller.subjects[subject_id]
    return subject ~= nil
      and subject.session:inspect().status == "ready"
      and chat:buffer(subject.session:inspect().id) ~= nil
  end)
  assert(shown, nvim.inspect(attachment_error))
  local session = controller.subjects[subject_id].session
  MiniTest.expect.equality(api:get_session(session:inspect().id), session)
  assert(chat:buffer(session:inspect().id) ~= nil)
  MiniTest.expect.equality(session:inspect().agent, "mock")
  MiniTest.expect.equality(session:inspect().working_dir, root)
  MiniTest.expect.equality(session:inspect().current_turn, 0)
  MiniTest.expect.equality(#api:list_sessions(), 1)
  local listing = nvim.deepcopy(message)
  listing.type = "list_sessions"
  listing.request.action = 49
  listing.request.subject_id = string.rep("0", 32)
  listing.request.operation_id = string.rep("0d", 16)
  listing.request.payload = string.rep("0", 32) .. "32"
  local page = read(listing)
  MiniTest.expect.equality(page.type, "session_list")
  MiniTest.expect.equality(
    { page.sessions[1].subject_id, page.sessions[1].agent, page.sessions[1].project },
    { subject_id, "mock", root }
  )
  local replay = nvim.deepcopy(message)
  replay.request.operation_id = string.rep("0a", 16)
  MiniTest.expect.equality(read(replay).code, "stale_subject")
  MiniTest.expect.equality(#api:list_sessions(), 1)
  local pending = nvim.deepcopy(message)
  pending.request.subject_id = string.rep("0b", 16)
  pending.request.operation_id = string.rep("0c", 16)
  MiniTest.expect.equality(read(pending).type, "action_prepared")
  assert(controller:detach())
  assert(nvim.wait(6000, function()
    return next(controller.actions) == nil
  end))
  MiniTest.expect.equality(#api:list_sessions(), 1)
end

T["registered creation waits for its gate and starts one real registry Session"] = function()
  create_session(false)
end

T["failed Agent startup is cleaned up and never reported completed"] = function()
  create_session(true)
end

return T
