local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Controller = require("louiselm.phone_control.controller")

local T = MiniTest.new_set()
local controller_id = string.rep("1", 32)
local zero = string.rep("0", 32)

local function fixture()
  local root = assert(nvim.uv.fs_realpath(nvim.uv.cwd()))
  local owner = { sessions = {}, order = {} }
  function owner:list_sessions()
    return nvim.deepcopy(self.order)
  end
  function owner:get_session(id)
    return self.sessions[id]
  end
  local controller =
    Controller.new({ service = { nvim.fn.getcwd() .. "/tests/fixtures/phone_control_verify_stub.sh" } })
  assert(controller:attach(controller_id))
  local function add(id, agent, cwd, name)
    local session =
      { owner = owner, state = { id = id, name = name, agent = agent, working_dir = cwd, status = "ready" } }
    require("tests.fixtures.phone_control_history")(session, controller)
    function session:inspect()
      return nvim.deepcopy(self.state)
    end
    owner.sessions[id] = session
    owner.order[#owner.order + 1] = id
    return session, assert(controller:track(session))
  end
  MiniTest.finally(function()
    assert(controller:dispose())
  end)
  local request = {
    v = 1,
    type = "list_sessions",
    controller_id = controller_id,
    grant = { projects = { root }, agents = { "mock" }, groups = { "read" } },
    period = {},
    proof = {},
    request = {
      controller_id = controller_id,
      subject_id = zero,
      operation_id = string.rep("2", 32),
      action = 49,
      payload = zero .. "32",
      expected_revision = 0,
    },
  }
  return controller, owner, add, request, root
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

T["lists only scoped live Sessions with exact incarnation identities"] = function()
  local controller, owner, add, request, root = fixture()
  local first, first_id = add("session-1", "mock", root, "same")
  first.state.staged_context = { "private desktop context" }
  first.state.unsent_draft = "private desktop draft"
  local _, second_id = add("session-2", "mock", root, "same")
  add("session-3", "other", root, "hidden agent")
  add("session-4", "mock", "/tmp", "hidden project")
  local page = read(controller, request)
  MiniTest.expect.equality(page.type, "session_list")
  MiniTest.expect.equality(page.controller_id, controller_id)
  MiniTest.expect.equality(page.hidden_count, 2)
  MiniTest.expect.equality(#page.sessions, 2)
  local by_id = {}
  for _, row in ipairs(page.sessions) do
    by_id[row.subject_id] = row
  end
  MiniTest.expect.equality(by_id[first_id].name, "same")
  MiniTest.expect.equality(by_id[second_id].name, "same")
  MiniTest.expect.equality(by_id[first_id].agent, "mock")
  MiniTest.expect.equality(by_id[first_id].project, root)
  MiniTest.expect.equality(by_id[first_id].status, "ready")
  MiniTest.expect.equality(nvim.json.encode(page):find("private desktop", 1, true), nil)
  owner.sessions[first.state.id] = nil
  page = read(controller, request)
  MiniTest.expect.equality(#page.sessions, 1)
  MiniTest.expect.equality(page.sessions[1].subject_id, second_id)
  request.grant.groups = { "operate_sessions" }
  MiniTest.expect.equality(read(controller, request).code, "out_of_scope")
end

T["only the scope count changes the list when hidden Sessions start or end"] = function()
  local controller, _, add, request, root = fixture()
  local before = read(controller, request)
  MiniTest.expect.equality(before.hidden_count, 0)
  local secret, id = add("secret", "private-agent", "/tmp", "private-name")
  secret.state.acp_session_id = "private-id"
  local hidden = read(controller, request)
  MiniTest.expect.equality({ hidden.hidden_count, hidden.sessions, hidden.unchecked }, { 1, {}, false })
  assert(hidden.list_revision > before.list_revision)
  for _, private in ipairs({ id, "private-name", "private-agent", "/tmp", "private-id", "ready" }) do
    MiniTest.expect.equality(nvim.json.encode(hidden):find(private, 1, true), nil)
  end
  secret.state.status = "running"
  secret.state.working_dir = root
  MiniTest.expect.equality(read(controller, request), hidden)
  secret.state.status = "disposed"
  local closed = read(controller, request)
  MiniTest.expect.equality(closed.hidden_count, 0)
  assert(closed.list_revision > hidden.list_revision)
end

T["the selected subject keeps its name when desktop work starts"] = function()
  local controller, _, add, request, root = fixture()
  local session, id = add("session-1", "mock", root, "QA History Trial")
  local function check(status)
    local page = read(controller, request)
    local row = page.sessions[1]
    MiniTest.expect.equality(
      { page.controller_id, row.subject_id, row.name, row.status },
      { controller_id, id, "QA History Trial", status }
    )
  end
  check("ready")
  session.state.status = "running"
  request.request.operation_id = string.rep("3", 32)
  check("running")
end

T["pages by subject identity and refuses a replaced controller"] = function()
  local controller, _, add, request, root = fixture()
  local _, first_id = add("session-1", "mock", root, string.rep("x", 1000))
  local _, second_id = add("session-2", "mock", root, "same")
  add("outside", "mock", "/tmp", "excluded")
  request.request.payload = zero .. "01"
  local first = read(controller, request)
  MiniTest.expect.equality(#first.sessions, 1)
  MiniTest.expect.equality(first.next_after, first.sessions[1].subject_id)
  request.request.payload = first.next_after .. "01"
  local second = read(controller, request)
  MiniTest.expect.equality({ first.hidden_count, second.hidden_count }, { 1, 1 })
  MiniTest.expect.equality(#second.sessions, 1)
  MiniTest.expect.no_equality(second.sessions[1].subject_id, first.sessions[1].subject_id)
  MiniTest.expect.equality(second.next_after, "")
  local all = { [first.sessions[1].subject_id] = true, [second.sessions[1].subject_id] = true }
  MiniTest.expect.equality(all[first_id] and all[second_id], true)
  local long = first.sessions[1].subject_id == first_id and first.sessions[1] or second.sessions[1]
  MiniTest.expect.equality(#long.name, 512)
  MiniTest.expect.equality(long.truncated, true)
  controller:detach()
  assert(controller:attach(string.rep("3", 32)))
  MiniTest.expect.equality(read(controller, request).code, "stale_subject")
end

T["rejects a Session-read payload in a discovery request"] = function()
  local controller, _, _, request = fixture()
  request.request.payload = "00000000000000000014"
  MiniTest.expect.equality(read(controller, request).code, "malformed")
end

local function json_file(path)
  return nvim.json.decode(table.concat(nvim.fn.readfile(path), "\n"))
end

T["produces the shared closed card and advances on card, membership and scope changes"] = function()
  local controller, _, add, request, root = fixture()
  local expected = json_file("android/app/src/test/resources/session-list-v3.json")
  request.grant.agents = { "codex" }
  local session, id = add("session-5", "codex", root, "same 🌿")
  local state = session.state
  state.acp_session_id = "prior-acp"
  state.session_failure = { severity = "error", category = "limit", title = "private" }
  state.turn_id = string.rep("b", 32)
  state.unread_turn_id = string.rep("a", 32)
  expected.sessions[1].subject_id = id
  expected.sessions[1].project = root
  MiniTest.expect.equality(read(controller, request), expected)
  local revision = expected.list_revision
  local function changed()
    local page = read(controller, request)
    assert(page.list_revision > revision)
    revision = page.list_revision
    return page.sessions
  end
  state.unread_turn_id = nil
  MiniTest.expect.equality(changed()[1].unread_turn_id, nil)
  state.session_failure = nil
  MiniTest.expect.equality(changed()[1].failure, nil)
  state.name = "renamed"
  MiniTest.expect.equality(changed()[1].name, "renamed")
  state.status = "running"
  MiniTest.expect.equality(changed()[1].status, "running")
  state.acp_session_id = nil
  MiniTest.expect.equality(changed()[1].session_id, nil)
  add("two", "codex", root, "two")
  MiniTest.expect.equality(#changed(), 2)
  request.grant.projects = { "/tmp" }
  MiniTest.expect.equality(#changed(), 0)
end

T["preserves the shared colour inputs and excludes disposed Sessions"] = function()
  local controller, _, add, request, root = fixture()
  local session = add("one", "mock", root, "limit error")
  local state = session.state
  for _, case in ipairs(json_file("tests/fixtures/session_status.json")) do
    state.status, state.unread_turn_id = case.status, case.unread_turn_id
    state.session_failure = case.failure
      and {
        severity = case.failure == "usage_limit" and "error" or case.failure,
        category = case.failure == "usage_limit" and "limit" or nil,
        title = "unrelated",
      }
    local rows = read(controller, request).sessions
    if case.colour == "absent" then
      MiniTest.expect.equality(#rows, 0)
    else
      local row = rows[1]
      MiniTest.expect.equality(
        { row.status, row.failure, row.unread_turn_id },
        { case.status, case.failure, case.unread_turn_id }
      )
    end
  end
end

T["only a confirmed limit carries a whole reset time the service accepts"] = function()
  local controller, _, add, request, root = fixture()
  local state = add("one", "mock", root, "limit").state
  for _, case in ipairs({
    { "error", "limit", 1798300800, 1798300800 },
    { "error", "limit", 1798300800.25, 1798300801 },
    { "error", "limit", -5, nil },
    { "error", "limit", 253402300800, nil },
    { "error", "limit", nil, nil },
    { "warning", "limit", 1798300800, nil },
    { "error", "service", 1798300800, nil },
  }) do
    state.session_failure = { severity = case[1], category = case[2], resets_at = case[3], title = "t" }
    MiniTest.expect.equality(read(controller, request).sessions[1].failure_resets_at, case[4])
  end
end

T["copy fields stay independent across UTF-8 limits and long projects"] = function()
  local controller, _, add, request, root = fixture()
  local prefix = string.rep("x", 509)
  local session = add("one", "mock", root, prefix .. "🌿")
  session.state.acp_session_id = string.rep("x", 8187)
  local row = read(controller, request).sessions[1]
  MiniTest.expect.equality(
    { row.name, row.name_truncated, row.truncated, #row.session_id },
    { prefix, true, true, 8192 }
  )
  session.state.name = prefix .. "雪"
  session.state.acp_session_id = string.rep("x", 8188)
  row = read(controller, request).sessions[1]
  MiniTest.expect.equality(row.session_id, nil)
  MiniTest.expect.equality({ row.name, row.name_truncated, row.truncated }, { prefix .. "雪", false, false })
  local directory = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(directory, "rf")
  end)
  local deep = directory .. string.rep("/" .. string.rep("a", 180), 3)
  assert(nvim.fn.mkdir(deep, "p") == 1)
  session.state.working_dir = deep
  request.grant.projects = { assert(nvim.uv.fs_realpath(directory)) }
  row = read(controller, request).sessions[1]
  MiniTest.expect.equality({ #row.project, row.name_truncated, row.truncated }, { 512, false, true })
end

T["byte-limited continuations remain ordered and share a revision over the entire list"] = function()
  local controller, _, add, request, root = fixture()
  local sessions = {}
  for i = 1, 50 do
    local session, id = add(tostring(i), "mock", root, "same")
    session.state.acp_session_id = string.rep("x", 8187)
    sessions[id] = session
  end
  local first = read(controller, request)
  assert(#nvim.json.encode(first) + 1 <= 262144)
  assert(#first.sessions > 0 and #first.sessions < 50)
  MiniTest.expect.equality(first.next_after, first.sessions[#first.sessions].subject_id)
  request.request.payload = first.next_after .. "32"
  local second = read(controller, request)
  MiniTest.expect.equality(second.list_revision, first.list_revision)
  MiniTest.expect.equality(second.next_after, "")
  local all = nvim.list_extend(first.sessions, second.sessions)
  MiniTest.expect.equality(#all, 50)
  local previous = zero
  for _, row in ipairs(all) do
    assert(row.subject_id > previous and sessions[row.subject_id])
    previous = row.subject_id
  end
  sessions[all[1].subject_id].state.name = "earlier row changed"
  assert(read(controller, request).list_revision > second.list_revision)
end

T["scope resolution rechecks registry, project, attachment and membership at delivery"] = function()
  local controller, owner, add, request, root = fixture()
  local session = add("one", "mock", root, "one")
  local function during(change)
    local result
    require("louiselm.phone_control.discovery").list(controller, request.grant, request.request, function(page)
      result = page
    end)
    assert(result == nil)
    change()
    assert(nvim.wait(5000, function()
      return result ~= nil
    end))
    MiniTest.expect.equality(result, { v = 1, type = "error", code = "stale_subject" })
  end
  during(function()
    session.state.working_dir = "/tmp"
  end)
  session.state.working_dir = root
  during(function()
    owner.sessions.one = nil
  end)
  owner.sessions.one = session
  during(function()
    add("two", "mock", root, "two")
  end)
  during(function()
    assert(controller:attach(string.rep("3", 32)))
  end)
end

T["a deleted project hides only its own Session until the folder returns"] = function()
  local controller, _, add, request, root = fixture()
  local folder = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(folder, "d")
  end)
  assert(nvim.fn.mkdir(folder) == 1)
  table.insert(request.grant.projects, assert(nvim.uv.fs_realpath(folder)))
  local _, hidden = add("gone", "mock", folder, "secret name")
  local _, visible = add("here", "mock", root, "visible")
  local before = read(controller, request)
  assert(nvim.fn.delete(folder, "d") == 0)
  local partial = read(controller, request)
  MiniTest.expect.equality(partial.type, "session_list")
  MiniTest.expect.equality(partial.hidden_count, 0)
  assert(partial.unchecked and partial.list_revision > before.list_revision)
  MiniTest.expect.equality(#partial.sessions, 1)
  MiniTest.expect.equality(partial.sessions[1].subject_id, visible)
  for _, private in ipairs({ folder, hidden, "secret name" }) do
    MiniTest.expect.equality(nvim.json.encode(partial):find(private, 1, true), nil)
  end
  MiniTest.expect.equality(read(controller, request).list_revision, partial.list_revision)
  assert(nvim.fn.mkdir(folder) == 1)
  local restored = read(controller, request)
  MiniTest.expect.equality(restored.unchecked, false)
  assert(#restored.sessions == 2 and restored.list_revision > partial.list_revision)
end

return T
