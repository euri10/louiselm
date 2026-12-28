local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Controller = require("louiselm.phone_control.controller")
local Projection = require("louiselm.phone_control.projection")
local Permission = require("louiselm.permission")
local answer_gate = require("tests.fixtures.phone_answer_gate")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function observe_attention(api, session)
  local chat = assert(require("louiselm.ui.chat").new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local observer = require("permission_attention")(chat)
  assert(chat:attach(session, { background = true }))
  return observer, chat
end

T["a late phone read follows the desktop permission responder"] = function()
  local root = nvim.fn.getcwd()
  local directory = nvim.fn.tempname()
  local api = assert(Session.new({
    mock = {
      provider = "test-service",
      command = nvim.v.progpath,
      args = {
        "--headless",
        "--noplugin",
        "-u",
        "NONE",
        "-c",
        "lua vim.opt.rtp:prepend(vim.env.LOUISELM_TEST_PROJECT)",
        "-c",
        "lua require('louiselm.dev.mock_agent').run()",
      },
      env = { LOUISELM_MOCK_MODE = "permission", LOUISELM_TEST_PROJECT = root },
    },
  }, nil, { usage_directory = directory }))
  local controller = Controller.new({ service = { root .. "/tests/fixtures/phone_control_verify_stub.sh" } })
  MiniTest.finally(function()
    assert(controller:dispose())
    assert(api:dispose())
    local flushed = false
    api:flush_recording(function()
      flushed = true
    end)
    assert(nvim.wait(6000, function()
      return flushed
    end))
    nvim.fn.delete(directory, "rf")
  end)
  local workspace = directory .. "/project"
  assert(nvim.fn.mkdir(workspace, "p", 448) == 1)
  local path = workspace .. "/mock.txt"
  assert(nvim.fn.writefile({ "old" }, path) == 0)
  local permission
  local session = assert(api:create_session("mock", {
    cwd = workspace,
    on_event = function(event)
      if event.type == "permission_requested" then
        permission = event
      end
    end,
  }))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  local observer, chat = observe_attention(api, session)
  assert(session:prompt("fixture request", function() end))
  assert(nvim.wait(6000, function()
    return permission ~= nil
  end))
  local controller_id = string.rep("1", 32)
  assert(controller:attach(controller_id))
  local subject_id = assert(controller:track(session))
  local request = {
    v = 1,
    type = "read_session",
    controller_id = controller_id,
    grant = { projects = { assert(nvim.uv.fs_realpath(workspace)) }, agents = { "mock" }, groups = { "read" } },
    proof = {},
    period = {},
    request = {
      controller_id = controller_id,
      subject_id = subject_id,
      operation_id = string.rep("2", 32),
      action = 1,
      payload = "00000000000000000032",
      expected_revision = 0,
    },
  }
  local function read(revision)
    request.request.expected_revision = revision or 0
    local result
    controller:read(nvim.json.encode(request), function(value)
      result = value
    end)
    assert(nvim.wait(6000, function()
      return result ~= nil
    end))
    return result
  end
  local page = read()
  MiniTest.expect.equality(page.type, "session_page")
  MiniTest.expect.equality(
    page.current_permission,
    { kind = "other", title = "Edit mock file", options = { "Allow once", "Reject" }, incomplete = false }
  )
  local encoded = nvim.json.encode(page)
  MiniTest.expect.equality(encoded:find("mock.txt", 1, true), nil)
  MiniTest.expect.equality(encoded:find("allow-once", 1, true), nil)
  local id = observer.pending()
  assert(chat:switch(session:inspect().id))
  assert(nvim.wait(6000, function()
    return nvim.bo.filetype == "diff"
  end))
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, 1, false), { "louiselm diff: " .. path })
  nvim.api.nvim_feedkeys("a", "mx!", false)
  observer.resolved(id)
  MiniTest.expect.equality(read(page.revision).code, "stale_subject")
  MiniTest.expect.equality(read().current_permission, nil)
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  permission = nil
  assert(session:prompt("another request", function() end))
  assert(nvim.wait(6000, function()
    return permission ~= nil
  end))
  local waiting = read()
  MiniTest.expect.equality(waiting.current_permission.title, "Edit mock file")
  assert(session:cancel())
  MiniTest.expect.equality(read(waiting.revision).code, "stale_subject")
  MiniTest.expect.equality(read().current_permission, nil)
  local automatic, completed = false, false
  local policy = assert(Permission.policy("auto-approve-scoped", { paths = { path } }))
  local auto_session = assert(api:create_session("mock", {
    cwd = workspace,
    permission_policy = policy,
    on_event = function(event)
      if event.type == "permission_requested" then
        automatic = true
      end
    end,
  }))
  assert(nvim.wait(6000, function()
    return auto_session:inspect().status == "ready"
  end))
  assert(auto_session:prompt("automatic", function(_, err)
    assert(err == nil, err)
    completed = true
  end))
  assert(nvim.wait(6000, function()
    return completed
  end))
  MiniTest.expect.equality(automatic, false)
end

T["a phone permission answer uses the live ACP request boundary"] = function()
  local root = nvim.fn.getcwd()
  local directory = nvim.fn.tempname()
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
        "lua require('louiselm.dev.mock_agent').run()",
      },
      env = { LOUISELM_MOCK_MODE = "permission" },
    },
  }, nil, { usage_directory = directory }))
  MiniTest.finally(function()
    local disposed = false
    assert(api:dispose(function(ok)
      disposed = ok
    end))
    assert(nvim.wait(6000, function()
      return disposed
    end))
    local flushed = false
    api:flush_recording(function()
      flushed = true
    end)
    assert(nvim.wait(6000, function()
      return flushed
    end))
    nvim.fn.delete(directory, "rf")
  end)
  local permission
  local session = assert(api:create_session("mock", {
    cwd = root,
    on_event = function(event)
      if event.type == "permission_requested" then
        permission = event
      end
    end,
  }))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  local observer, chat = observe_attention(api, session)
  local attention = assert(chat.attention)
  assert(session:prompt("permission answer"))
  assert(nvim.wait(6000, function()
    return permission ~= nil
  end))
  local page
  session:read_history({ before = 0, limit = 50, revision = 0 }, function(result)
    page = result
  end)
  assert(nvim.wait(6000, function()
    return page ~= nil
  end))
  local id = observer.pending()
  local outcome, reason = session:answer_phone(page.subject, page.revision, page.revision, 1, {})
  MiniTest.expect.equality({ outcome, reason }, { "not_sent", "unavailable" })
  MiniTest.expect.equality(session:inspect().status, "waiting_permission")
  MiniTest.expect.equality(observer.pending(), id)
  local gate, peer = answer_gate(session, page, page.revision, 1)
  local witness = ""
  peer:read_start(function(err, chunk)
    assert(err == nil, err)
    witness = witness .. (chunk or "")
  end)
  MiniTest.expect.equality(session:answer_phone(page.subject, page.revision, page.revision, 1, gate), "sent")
  assert(nvim.wait(6000, function()
    return witness:sub(-1) == "\n"
  end))
  MiniTest.expect.equality(nvim.json.decode(witness), {
    v = 2,
    type = "gate_use",
    controller_id = string.rep("01", 16),
    operation_id = string.rep("02", 16),
    gate_id = string.rep("03", 16),
  })
  MiniTest.expect.equality(permission.respond({ outcome = { outcome = "cancelled" } }), false)
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready" and nvim.tbl_count(attention.entries) > 0
  end))
  observer.resolved(id)
  local _, ready = next(attention.entries)
  assert(ready)
  MiniTest.expect.equality(ready.kind, "turn_ready")
  assert(session:mark_answer_seen(ready.turn_id))
  assert(nvim.wait(6000, function()
    return next(attention.entries) == nil
  end))
end

T["permission display bounds and marks missing fields"] = function()
  local choices = {}
  for index = 1, 51 do
    choices[index] = { name = "choice " .. index, optionId = "private" }
  end
  local view = Projection.permission({
    request_id = 1,
    operation = { kind = "unknown" },
    policy_decision = "ask",
    toolCall = { title = string.rep("é", 5000), rawInput = { env = "secret" } },
    options = choices,
  })
  MiniTest.expect.equality(#view.title, 8192)
  MiniTest.expect.equality(#view.options, 50)
  MiniTest.expect.equality(view.incomplete, true)
  MiniTest.expect.equality(nvim.json.encode(view):find("secret", 1, true), nil)
  MiniTest.expect.equality(
    Projection.permission({
      request_id = 1,
      operation = { kind = "unknown" },
      policy_decision = "ask",
      options = { {} },
    }),
    { kind = "other", title = "", options = { "" }, incomplete = true }
  )
  MiniTest.expect.equality(
    Projection.permission({
      request_id = 1,
      operation = { kind = "unknown" },
      policy_decision = "ask",
      toolCall = { title = "title" },
      options = {},
    }),
    { kind = "other", title = "title", options = {}, incomplete = true }
  )
end

return T
