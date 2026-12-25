local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Session = require("louiselm.session")
local Controller = require("louiselm.phone_control.controller")
local T = MiniTest.new_set()

T["discovers real registry Sessions without Attention and fences replacements"] = function()
  local root = nvim.fn.getcwd()
  local directory = nvim.fn.tempname()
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
  local api = assert(Session.new({ mock = definition }, nil, { usage_directory = directory }))
  local replacement_api
  local controller = Controller.new({ service = { root .. "/tests/fixtures/phone_control_verify_stub.sh" } })
  local controller_id = string.rep("1", 32)
  MiniTest.finally(function()
    assert(controller:dispose())
    for _, owner in ipairs({ api, replacement_api }) do
      assert(owner:dispose())
      local finished = false
      owner:flush_recording(function()
        finished = true
      end)
      assert(nvim.wait(6000, function()
        return finished
      end))
    end
    nvim.fn.delete(directory, "rf")
    nvim.fn.delete(directory .. "-replacement", "rf")
  end)
  assert(controller:attach(controller_id))
  local first = assert(api:create_session("mock", { cwd = root, name = "same" }))
  local second = assert(api:create_session("mock", { cwd = root, name = "same" }))
  local first_id = assert(controller:track(first))
  local second_id = assert(controller:track(second))
  assert(nvim.wait(6000, function()
    return first:inspect().status == "ready" and second:inspect().status == "ready"
  end))
  local request = {
    v = 1,
    type = "list_sessions",
    controller_id = controller_id,
    grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "mock" }, groups = { "read" } },
    period = {},
    proof = {},
    request = {
      controller_id = controller_id,
      subject_id = string.rep("0", 32),
      operation_id = string.rep("2", 32),
      action = 49,
      payload = string.rep("0", 32) .. "32",
      expected_revision = 0,
    },
  }
  local function read()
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
  MiniTest.expect.equality(page.type, "session_list")
  MiniTest.expect.equality(#page.sessions, 2)
  local ids = {}
  for _, row in ipairs(page.sessions) do
    ids[row.subject_id] = row.name
  end
  MiniTest.expect.equality(ids[first_id], "same")
  MiniTest.expect.equality(ids[second_id], "same")

  assert(first:prompt("private message", function(_, err)
    assert(err == nil)
  end))
  assert(nvim.wait(6000, function()
    return first:inspect().unread_turn_id ~= nil
  end))
  local unread = read()
  local function card(list)
    for _, row in ipairs(list.sessions) do
      if row.subject_id == first_id then
        return row
      end
    end
    error("missing Session")
  end
  local turn = assert(first:inspect().unread_turn_id)
  MiniTest.expect.equality(card(unread).unread_turn_id, turn)
  MiniTest.expect.equality(nvim.json.encode(unread):find("private message", 1, true), nil)
  assert(first:mark_answer_seen(turn))
  local seen = read()
  assert(seen.list_revision > unread.list_revision)
  MiniTest.expect.equality(card(seen).unread_turn_id, nil)

  -- Tool calls publish state_changed too. Only a card change may restart a phone scan.
  assert(first:set_name("same"))
  MiniTest.expect.equality(read().list_revision, seen.list_revision)
  assert(first:set_name("other"))
  assert(first:set_name("same"))
  assert(read().list_revision > seen.list_revision)

  assert(first:dispose())
  controller:untrack(first)
  replacement_api = assert(Session.new({ mock = definition }, nil, { usage_directory = directory .. "-replacement" }))
  local replacement = assert(replacement_api:create_session("mock", { cwd = root, name = "same" }))
  local replacement_id = assert(controller:track(replacement))
  assert(nvim.wait(6000, function()
    return replacement:inspect().status == "ready"
  end))
  MiniTest.expect.equality(replacement:inspect().id, "session-1")
  MiniTest.expect.no_equality(replacement_id, first_id)
  request.type = "read_session"
  request.request.action = 1
  request.request.subject_id = first_id
  request.request.payload = "00000000000000000014"
  MiniTest.expect.equality(read().code, "stale_subject")
  controller:detach()
  assert(controller:attach(string.rep("3", 32)))
  MiniTest.expect.equality(read().code, "stale_subject")
end

-- A resumed Session keeps source "loaded" forever, but a new answer in it is still live.
T["identifies a live answer in a resumed Session but never a replayed one"] = function()
  local root = nvim.fn.getcwd()
  local directory = nvim.fn.tempname()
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
        "luafile tests/fixtures/history_replay.lua",
      },
    },
  }, nil, { usage_directory = directory }))
  local controller = Controller.new({ service = { root .. "/tests/fixtures/phone_control_verify_stub.sh" } })
  local controller_id = string.rep("1", 32)
  MiniTest.finally(function()
    assert(controller:dispose())
    assert(api:dispose())
    nvim.fn.delete(directory, "rf")
  end)
  assert(controller:attach(controller_id))
  local session = assert(api:load_session("mock", "replay-source"))
  local id = assert(controller:track(session))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready"
  end))
  local function read()
    local result
    controller:read(
      nvim.json.encode({
        v = 1,
        type = "read_session",
        controller_id = controller_id,
        grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "mock" }, groups = { "read" } },
        period = {},
        proof = {},
        request = {
          controller_id = controller_id,
          subject_id = id,
          operation_id = string.rep("2", 32),
          action = 1,
          payload = "00000000000000000014",
          expected_revision = 0,
        },
      }),
      function(value)
        result = value
      end
    )
    assert(nvim.wait(6000, function()
      return result ~= nil
    end))
    MiniTest.expect.equality(result.type, "session_page")
    return result
  end
  local replayed = read()
  MiniTest.expect.equality(replayed.source.replay, "unverified")
  MiniTest.expect.equality({ replayed.unread_turn_id, replayed.answer_seq }, {})
  assert(session:prompt("continue", function(_, err)
    assert(err == nil)
  end))
  assert(nvim.wait(6000, function()
    return session:inspect().unread_turn_id ~= nil
  end))
  local page = read()
  MiniTest.expect.equality(page.unread_turn_id, session:inspect().unread_turn_id)
  local seq = page.answer_seq
  assert(type(seq) == "number", "the live answer has no sequence")
  for _, entry in ipairs(replayed.entries) do
    assert(entry.seq ~= seq)
  end
end

T["a scan reaches its last page while multiple Agents run tools"] = function()
  local root = nvim.fn.getcwd()
  local dir = nvim.fn.tempname()
  assert(nvim.fn.mkdir(dir) == 1)
  local api = assert(Session.new({
    mock = { provider = "test", command = "python3", args = { root .. "/tests/fixtures/session_progress_agent.py" } },
  }, nil, { usage_directory = dir .. "/usage" }))
  local controller = Controller.new({ service = { root .. "/tests/fixtures/phone_control_verify_stub.sh" } })
  local function await(predicate)
    assert(nvim.wait(6000, predicate, 5))
  end
  MiniTest.finally(function()
    nvim.fn.writefile({}, dir .. "/finish")
    assert(controller:dispose())
    assert(api:dispose())
    local flushed = false
    api:flush_recording(function(err)
      assert(not err)
      flushed = true
    end)
    await(function()
      return flushed
    end)
    nvim.fn.delete(dir, "rf")
  end)
  local controller_id = string.rep("1", 32)
  assert(controller:attach(controller_id))
  local finished, ids = {}, {}
  for _ = 1, 3 do
    local session = assert(api:create_session("mock", { cwd = dir }))
    local id = assert(controller:track(session))
    table.insert(ids, id)
    session:on(function(event)
      if event.type == "tool_call_finished" then
        finished[id] = true
      end
    end)
    await(function()
      return session:inspect().status == "ready"
    end)
    assert(session:prompt("busy", function() end))
    await(function()
      return session:inspect().status == "prompting"
    end)
  end
  table.sort(ids)
  local grant = { projects = { assert(nvim.uv.fs_realpath(dir)) }, agents = { "mock" }, groups = { "read" } }
  local function read(after)
    local result
    require("louiselm.phone_control.discovery").list(controller, grant, {
      controller_id = controller_id,
      operation_id = string.rep("2", 32),
      payload = after .. "01",
    }, function(page)
      result = page
    end)
    await(function()
      return result ~= nil
    end)
    return result
  end
  local zero = string.rep("0", 32)
  local page = read(zero)
  local revision = page.list_revision
  nvim.fn.writefile({}, dir .. "/go")
  await(function()
    return nvim.tbl_count(finished) == #ids
  end)
  for i, id in ipairs(ids) do
    if i > 1 then
      page = read(page.next_after)
    end
    MiniTest.expect.equality(page.sessions[1].subject_id, id)
    MiniTest.expect.equality(page.list_revision, revision)
  end
  MiniTest.expect.equality(page.next_after, "")
  MiniTest.expect.equality(read(zero).list_revision, revision)
end

return T
