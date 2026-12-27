local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Session = require("louiselm.session")
local Louise = require("louiselm")
local Chat = require("louiselm.ui.chat")
local T = MiniTest.new_set()

T["setup serves a real headless Session and fences disposed incarnations"] = function()
  local root = nvim.fn.getcwd()
  local directory = nvim.fn.tempname()
  local workflow = directory .. "/louiselm/workflow"
  assert(nvim.fn.mkdir(workflow, "p") == 1)
  local capability = "00112233-4455-6677-8899-aabbccddeeff"
  assert(nvim.fn.writefile({ capability }, workflow .. "/operator-capability", "b") == 0)
  local previous_state = nvim.env.XDG_STATE_HOME
  nvim.env.XDG_STATE_HOME = directory
  local listener = assert(nvim.uv.new_pipe(false))
  assert(listener:bind(workflow .. "/phone-control.sock") == 0)
  local peer ---@type table?
  local responses, attaches, peers = {}, {}, {}
  assert(listener:listen(1, function(err)
    assert(not err)
    local connection = assert(nvim.uv.new_pipe(false))
    local buffer = ""
    peer = connection
    peers[#peers + 1] = connection
    assert(listener:accept(connection) == 0)
    connection:read_start(function(read_err, data)
      if data == nil then
        connection:close()
        return
      end
      assert(not read_err)
      buffer = buffer .. data
      while buffer:find("\n", 1, true) do
        local ending = buffer:find("\n", 1, true)
        local message = nvim.json.decode(buffer:sub(1, ending - 1))
        buffer = buffer:sub(ending + 1)
        if message.type == "attach" or message.type == "attach_write" then
          attaches[#attaches + 1] = message.type
          assert(message.capability == capability)
          connection:write(
            nvim.json.encode({ v = 1, type = "attached", controller_id = string.format("%032x", #attaches) }) .. "\n"
          )
        else
          responses[#responses + 1] = message
        end
      end
    end)
  end) == 0)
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
  local api, replacement_api, chat
  MiniTest.finally(function()
    if chat ~= nil then
      chat:dispose()
    end
    if replacement_api ~= nil then
      assert(replacement_api:dispose())
      local finished = false
      replacement_api:flush_recording(function()
        finished = true
      end)
      assert(nvim.wait(6000, function()
        return finished
      end))
    end
    if api ~= nil then
      assert(api:dispose())
      local finished = false
      api:flush_recording(function()
        finished = true
      end)
      assert(nvim.wait(6000, function()
        return finished
      end))
    end
    assert(Louise.setup({}))
    for _, connection in ipairs(peers) do
      if not connection:is_closing() then
        connection:close()
      end
    end
    if not listener:is_closing() then
      listener:close()
    end
    nvim.env.XDG_STATE_HOME = previous_state
    nvim.fn.delete(directory, "rf")
  end)
  local function wait_for_attach(count)
    assert(nvim.wait(4000, function()
      return #attaches >= count
    end))
  end
  assert(Louise.setup({}))
  wait_for_attach(1)
  assert(Louise.setup({ phone_control = { enabled = true } }))
  wait_for_attach(2)
  assert(Louise.setup({ phone_control = { enabled = false } }))
  wait_for_attach(3)
  assert(nvim.wait(2000, function()
    return peers[1]:is_closing() and peers[2]:is_closing()
  end))
  assert(peer):close()
  wait_for_attach(4)
  assert(Louise.setup({
    capture = { service = { root .. "/tests/fixtures/phone_control_verify_stub.sh" } },
    agents = { mock = definition },
  }))
  wait_for_attach(5)
  assert(peer):close()
  wait_for_attach(6)
  MiniTest.expect.equality(attaches, { "attach", "attach_write", "attach", "attach", "attach", "attach" })
  api = assert(Session.new({ mock = definition }, nil, { usage_directory = directory .. "/usage" }))
  local session = assert(api:create_session("mock", { cwd = root }))
  assert(nvim.wait(6000, function()
    return session:inspect().status == "ready" and Louise.phone_control_subject(session) ~= nil
  end))
  local identity = assert(Louise.phone_control_subject(session))
  local phone_text = string.char(1) .. "unguarded phone instruction"
  local phone_payload = (phone_text:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end))
  assert(peer):write(nvim.json.encode({
    v = 1,
    type = "send_prompt",
    controller_id = identity.controller_id,
    grant = { projects = { root }, agents = { "mock" }, groups = { "operate_sessions" } },
    period = {},
    proof = {},
    request = {
      controller_id = identity.controller_id,
      subject_id = identity.subject_id,
      operation_id = string.rep("a", 32),
      action = 3,
      interaction = 1,
      expected_revision = 1,
      payload = phone_payload,
      payload_hash = nvim.fn.sha256(phone_text),
    },
  }) .. "\n")
  assert(nvim.wait(6000, function()
    return #responses == 1
  end))
  MiniTest.expect.equality(responses[1], { v = 1, type = "error", code = "unsupported" })
  MiniTest.expect.equality(session:inspect().current_turn, 0)
  MiniTest.expect.equality(session:inspect().status, "ready")
  responses = {}
  local done = false
  assert(session:prompt("sent from headless", function(_, err)
    assert(err == nil, err)
    done = true
  end))
  assert(nvim.wait(6000, function()
    return done
  end))
  local view
  local ordering, dispatched_prompt = {}, nil
  session:on(function(event)
    if event.type == "state_changed" and event.data.status == "ready" and session:inspect().current_turn == 2 then
      -- The Session becomes ready before Chat handles its scheduled ready event.
      nvim.schedule(function()
        assert(chat:queue_context({ label = "private", text = "UNSENT CONTEXT" }))
        assert(chat:submit("UNSENT QUEUED"))
        view.renderer:replace_prompt("UNSENT DRAFT")
        ordering[#ordering + 1] = "queued"
      end)
    elseif event.type == "prompt_dispatched" and event.data.display_text == "UNSENT QUEUED" then
      ordering[#ordering + 1] = "dispatched"
      dispatched_prompt = event.data.prompt
    end
  end)
  chat = assert(Chat.new(api, { agents = { "mock" }, start_insert_on_switch = false }))
  assert(chat:attach(session))
  view = chat.views[session:inspect().id]
  assert(chat:queue_context({ label = "sent", text = "HIDDEN SENT CONTEXT" }))
  assert(chat:submit("visible typed message"))
  assert(nvim.wait(6000, function()
    return session:inspect().current_turn == 3
      and session:inspect().status == "ready"
      and session:queue_inspect().active == nil
      and not session.queue.busy
  end))
  local chat_idle = false
  nvim.schedule(function()
    chat_idle = true
  end)
  assert(nvim.wait(6000, function()
    return chat_idle
  end))
  assert(chat:queue_context({ label = "still private", text = "PRIVATE STAGED CONTEXT" }))
  assert(view.draft:select_skill({
    name = "private-native-skill",
    description = "private selection",
    explicit_only = false,
    path = "/not-read/SKILL.md",
    content = "PRIVATE NATIVE SKILL",
  }, true) == nil)
  view.renderer:replace_prompt("PRIVATE DESKTOP DRAFT")
  session.queue:pause("review before continuing")
  assert(nvim.wait(6000, function()
    return session:queue_inspect().paused and not session.queue.busy
  end))
  local queued
  assert(session:enqueue("ACCEPTED FIRST", function(id, err)
    queued = assert(id, err)
  end, nil, "ACCEPTED FIRST", { { text = "PRIVATE ACCEPTED CONTEXT" } }))
  assert(nvim.wait(6000, function()
    return queued ~= nil
  end))
  local second
  assert(session:enqueue("ACCEPTED SECOND", function(id, err)
    second = assert(id, err)
  end))
  assert(nvim.wait(6000, function()
    return second ~= nil
  end))
  local before_reads = session:queue_inspect()
  local request = {
    v = 1,
    type = "read_session",
    controller_id = identity.controller_id,
    grant = { projects = { assert(nvim.uv.fs_realpath(root)) }, agents = { "mock" }, groups = { "read" } },
    proof = {},
    period = {},
    request = {
      controller_id = identity.controller_id,
      subject_id = identity.subject_id,
      operation_id = string.rep("b", 32),
      action = 1,
      payload = "00000000000000000014",
      expected_revision = 0,
    },
  }
  assert(peer):write(nvim.json.encode(request) .. "\n")
  assert(nvim.wait(6000, function()
    return #responses == 1
  end))
  MiniTest.expect.equality(responses[1].type, "session_page")
  MiniTest.expect.equality(responses[1].entries[1].text, "sent from headless")
  MiniTest.expect.equality(responses[1].entries[2].role, "assistant")
  MiniTest.expect.equality(ordering, { "queued", "dispatched" })
  MiniTest.expect.no_equality(nvim.json.encode(dispatched_prompt):find("UNSENT CONTEXT", 1, true), nil)
  MiniTest.expect.equality(responses[1].entries[5].text, "UNSENT QUEUED")
  MiniTest.expect.equality(nvim.json.encode(responses[1]):find("UNSENT CONTEXT", 1, true), nil)
  MiniTest.expect.equality(nvim.json.encode(responses[1]):find("UNSENT DRAFT", 1, true), nil)
  MiniTest.expect.equality(nvim.json.encode(responses[1]):find("HIDDEN SENT CONTEXT", 1, true), nil)
  MiniTest.expect.equality(responses[1].entries[3].text, "visible typed message")
  MiniTest.expect.equality((responses[1].queue or {}).paused, true)
  MiniTest.expect.equality((responses[1].queue or {}).entries, {
    { id = queued, text = "ACCEPTED FIRST", truncated = false },
    { id = second, text = "ACCEPTED SECOND", truncated = false },
  })
  local private = {
    "PRIVATE STAGED CONTEXT",
    "PRIVATE DESKTOP DRAFT",
    "PRIVATE ACCEPTED CONTEXT",
    "PRIVATE NATIVE SKILL",
    "private-native-skill",
  }
  for _, marker in ipairs(private) do
    MiniTest.expect.equality(nvim.json.encode(responses[1]):find(marker, 1, true), nil)
  end
  MiniTest.expect.equality(view.draft.contexts[1].text, private[1])
  MiniTest.expect.equality(view.renderer:prompt_text(), private[2])
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "ACCEPTED FIRST")
  MiniTest.expect.equality(session:queue_inspect(), before_reads)
  MiniTest.expect.equality(assert(view.draft.pending_skill).content, private[4])
  local old_revision = responses[1].revision
  local moved
  assert(session:queue_move(second, 1, session:queue_inspect().revision, function(ok, err)
    moved = assert(ok, err)
  end))
  assert(nvim.wait(6000, function()
    return moved
  end))
  request.request.payload = "00000000000000000014"
  request.request.expected_revision = old_revision
  local stale_index = #responses + 1
  assert(peer):write(nvim.json.encode(request) .. "\n")
  assert(nvim.wait(6000, function()
    return #responses == stale_index
  end))
  MiniTest.expect.equality(responses[stale_index].code, "stale_subject")
  request.request.expected_revision = 0
  local fresh_index = #responses + 1
  assert(peer):write(nvim.json.encode(request) .. "\n")
  assert(nvim.wait(6000, function()
    return #responses == fresh_index
  end))
  MiniTest.expect.equality(responses[fresh_index].queue.entries[1].text, "ACCEPTED SECOND")
  MiniTest.expect.equality(responses[fresh_index].queue.entries[2].text, "ACCEPTED FIRST")
  MiniTest.expect.equality(session:inspect().current_turn, 3)

  request.request.payload = "00000000000000000002"
  local pages, queued_visible = 0, false
  repeat
    local response_index = #responses + 1
    assert(peer):write(nvim.json.encode(request) .. "\n")
    assert(nvim.wait(6000, function()
      return #responses == response_index
    end))
    local page = responses[response_index]
    MiniTest.expect.equality(page.type, "session_page")
    for _, marker in ipairs(private) do
      MiniTest.expect.equality(nvim.json.encode(page):find(marker, 1, true), nil)
    end
    for _, entry in ipairs(page.entries) do
      queued_visible = queued_visible or entry.text == "UNSENT QUEUED"
    end
    pages = pages + 1
    request.request.expected_revision = page.revision
    request.request.payload = string.format("%016x%04x", page.next_before, 2)
  until page.next_before == 0
  MiniTest.expect.no_equality(pages, 1)
  MiniTest.expect.equality(queued_visible, true)
  MiniTest.expect.equality(session:inspect().current_turn, 3)
  MiniTest.expect.equality(view.draft.contexts[1].text, private[1])
  MiniTest.expect.equality(view.renderer:prompt_text(), private[2])
  MiniTest.expect.equality(session:queue_inspect().entries[1].display_text, "ACCEPTED SECOND")
  MiniTest.expect.equality(assert(view.draft.pending_skill).content, private[4])
  local disposed
  assert(session:dispose(nil, function(ok, err)
    disposed = assert(ok, err)
  end))
  assert(nvim.wait(6000, function()
    return disposed
  end))
  local response_index = #responses + 1
  assert(peer):write(nvim.json.encode(request) .. "\n")
  assert(nvim.wait(6000, function()
    return #responses == response_index
  end))
  MiniTest.expect.equality(responses[response_index].code, "stale_subject")
  replacement_api = assert(Session.new({ mock = definition }, nil, { usage_directory = directory .. "/usage2" }))
  local replacement = assert(replacement_api:create_session("mock", { cwd = root }))
  assert(nvim.wait(6000, function()
    return replacement:inspect().status == "ready"
  end))
  MiniTest.expect.equality(replacement:inspect().id, "session-1")
  MiniTest.expect.no_equality(assert(Louise.phone_control_subject(replacement)).subject_id, identity.subject_id)
end

return T
