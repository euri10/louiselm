-- Isolated Session owner driven by the pinned receiver/Android settings test.
---@diagnostic disable-next-line: undefined-global -- Neovim provides the fixture runtime.
local nvim = vim
local root = assert(nvim.env.LOUISELM_TEST_PROJECT)
nvim.opt.runtimepath:prepend(root)
local Session = require("louiselm.session")
local Louise = require("louiselm")
local Chat = require("louiselm.ui.chat")
local options = {
  {
    id = "model",
    name = "Model",
    category = "model",
    type = "select",
    currentValue = "a",
    options = {
      { value = "a", name = "Model A" },
      { value = "b", name = "Model B" },
    },
  },
  {
    id = "effort",
    name = "Effort",
    category = "thought_level",
    type = "select",
    currentValue = "high",
    options = {
      { value = "high", name = "High" },
      { value = "medium", name = "Medium" },
    },
  },
  {
    id = "access",
    name = "Access",
    category = "mode",
    type = "select",
    currentValue = "full",
    options = {
      { value = "full", name = "Full access" },
      { value = "safe", name = "Ask first" },
    },
  },
  {
    id = "private",
    name = "Private",
    category = "other",
    type = "select",
    currentValue = "secret",
    options = {
      { value = "secret", name = "PRIVATE CONFIG" },
    },
  },
}
local missing = {
  {
    id = "model",
    name = "Model",
    category = "model",
    type = "select",
    currentValue = "c",
    options = {
      { value = "c", name = "Other model" },
    },
  },
}
local function definition(advertised, mode)
  return {
    provider = "test-service",
    command = nvim.v.progpath,
    args = {
      "--headless",
      "--noplugin",
      "-u",
      root .. "/tests/mock/init.lua",
      "-c",
      "lua require('louiselm.dev.mock_agent').run("
        .. nvim.inspect({ config_options = advertised, mode = mode })
        .. ")",
      -- ChildGuard can kill the controller. Quit when the mock returns on EOF.
      "-c",
      "qa!",
    },
  }
end
local agents = { codex = definition(options), missing = definition(missing), queue = definition({}, "hold") }
if nvim.env.LOUISELM_TEST_CLEANUP_OWNERS == "1" then
  agents.permission = definition({}, "permission")
  agents.stop = {
    provider = "test-service",
    command = "python3",
    args = { root .. "/tests/fixtures/session_progress_agent.py", "phone-stop" },
  }
  agents.question = definition({})
  agents.question.env = { LOUISELM_MOCK_INTERACTION_FILE = root .. "/tests/fixtures/grok_ask_user_question.json" }
end
assert(Louise.setup({
  phone_control = { enabled = true },
  capture = { service = { assert(nvim.env.LOUISELM_TEST_CAPTURE) } },
  agents = agents,
}))
local api = assert(Session.new(agents, nil, { usage_directory = nvim.env.LOUISELM_TEST_USAGE }))
local session = assert(api:create_session("codex", { cwd = root, name = "Settings" }))
local other = assert(api:create_session("missing", { cwd = root, name = "Missing settings" }))
local queued = assert(api:create_session("queue", { cwd = root, name = "Desktop queue" }))
local permission, question, stopping, desktop_permission, desktop_question
local permission_event, question_event, desktop_permission_event, desktop_question_event, stop_dispatched
local stop_client, original_cancel, held_cancel, release_cancel
if nvim.env.LOUISELM_TEST_CLEANUP_OWNERS == "1" then
  permission = assert(api:create_session("permission", {
    cwd = root,
    name = "Permission cleanup",
    on_event = function(event)
      if event.type == "permission_requested" then
        permission_event = event
      end
    end,
  }))
  question = assert(api:create_session("question", {
    cwd = root,
    name = "Question cleanup",
    on_event = function(event)
      if event.type == "interaction_requested" then
        assert(event.claim("chat"))
        question_event = event
      end
    end,
  }))
  stopping = assert(api:create_session("stop", {
    cwd = root,
    name = "Stop cleanup",
    on_event = function(event)
      if event.type == "prompt_dispatched" then
        stop_dispatched = true
      end
    end,
  }))
  desktop_permission = assert(api:create_session("permission", {
    cwd = root,
    name = "Desktop permission",
    on_event = function(event)
      if event.type == "permission_requested" then
        desktop_permission_event = event
      end
    end,
  }))
  desktop_question = assert(api:create_session("question", {
    cwd = root,
    name = "Desktop question",
    on_event = function(event)
      if event.type == "interaction_requested" then
        assert(event.claim("chat"))
        desktop_question_event = event
      end
    end,
  }))
end
assert(nvim.wait(10000, function()
  return session:inspect().status == "ready"
    and other:inspect().status == "ready"
    and queued:inspect().status == "ready"
    and Louise.phone_control_subject(session) ~= nil
    and Louise.phone_control_subject(other) ~= nil
    and Louise.phone_control_subject(queued) ~= nil
end))
if
  permission ~= nil
  and question ~= nil
  and stopping ~= nil
  and desktop_permission ~= nil
  and desktop_question ~= nil
then
  assert(nvim.wait(10000, function()
    return permission:inspect().status == "ready"
      and question:inspect().status == "ready"
      and Louise.phone_control_subject(permission) ~= nil
      and Louise.phone_control_subject(question) ~= nil
      and stopping:inspect().status == "ready"
      and Louise.phone_control_subject(stopping) ~= nil
      and desktop_permission:inspect().status == "ready"
      and desktop_question:inspect().status == "ready"
      and Louise.phone_control_subject(desktop_permission) ~= nil
      and Louise.phone_control_subject(desktop_question) ~= nil
  end))
  stop_client = assert(stopping.client)
  original_cancel = stop_client.cancel
  stop_client.cancel = function(client, params)
    if not release_cancel then
      held_cancel = params
      return true
    end
    return original_cancel(client, params)
  end
  assert(permission:prompt("permission cleanup fixture"))
  assert(question:prompt("question cleanup fixture"))
  assert(stopping:prompt("cancel"))
  assert(desktop_permission:prompt("desktop permission fixture"))
  assert(desktop_question:prompt("desktop question fixture"))
  assert(nvim.wait(10000, function()
    return permission_event ~= nil
      and question_event ~= nil
      and stop_dispatched
      and desktop_permission_event ~= nil
      and desktop_question_event ~= nil
  end))
end
local chat = assert(Chat.new(api, { agents = { "queue" }, start_insert_on_switch = false }))
assert(chat:attach(queued))
assert(chat:submit("Desktop active"))
assert(nvim.wait(10000, function()
  return queued:queue_inspect().active_status == "dispatched"
end))
assert(chat:submit("Desktop first"))
assert(chat:submit("Desktop second"))
assert(nvim.wait(10000, function()
  return #queued:queue_inspect().entries == 2 and not queued:queue_inspect().pending
end))
assert(chat:queue_context({ label = "private", text = "PRIVATE QUEUE CONTEXT" }))
chat.views[queued:inspect().id].renderer:replace_prompt("PRIVATE QUEUE DRAFT")
local target = assert(Louise.phone_control_subject(session))
io.stdout:write(
  nvim.json.encode({
    controller_id = target.controller_id,
    subject_id = target.subject_id,
    other_subject_id = assert(Louise.phone_control_subject(other)).subject_id,
    queue_subject_id = assert(Louise.phone_control_subject(queued)).subject_id,
    permission_subject_id = permission and assert(Louise.phone_control_subject(permission)).subject_id or nil,
    question_subject_id = question and assert(Louise.phone_control_subject(question)).subject_id or nil,
    stop_subject_id = stopping and assert(Louise.phone_control_subject(stopping)).subject_id or nil,
    desktop_permission_subject_id = desktop_permission
        and assert(Louise.phone_control_subject(desktop_permission)).subject_id
      or nil,
    desktop_question_subject_id = desktop_question
        and assert(Louise.phone_control_subject(desktop_question)).subject_id
      or nil,
  }),
  "\n"
)
io.stdout:flush()
local closed = false
local desktop_timer
if desktop_permission_event ~= nil and desktop_question_event ~= nil then
  local directory = assert(nvim.env.LOUISELM_TEST_CLEANUP_SYNC)
  local permission_done, question_done, cancel_done = false, false, false
  desktop_timer = assert(nvim.uv.new_timer())
  desktop_timer:start(
    20,
    20,
    nvim.schedule_wrap(function()
      if closed then
        return
      end
      if not permission_done and nvim.uv.fs_stat(directory .. "/desktop-permission") ~= nil then
        permission_done = true
        assert(desktop_permission_event.respond({ outcome = { outcome = "selected", optionId = "allow-once" } }))
        assert(nvim.fn.writefile({}, directory .. "/desktop-permission.done") == 0)
      end
      if not question_done and nvim.uv.fs_stat(directory .. "/desktop-question") ~= nil then
        question_done = true
        local answers = {}
        for _, item in ipairs(desktop_question_event.data.questions) do
          answers[item.question] = { item.options[1].label }
        end
        assert(desktop_question_event.respond({ outcome = "accepted", answers = answers }))
        assert(nvim.fn.writefile({}, directory .. "/desktop-question.done") == 0)
      end
      if not cancel_done and held_cancel ~= nil and nvim.uv.fs_stat(directory .. "/release-cancel") ~= nil then
        cancel_done, release_cancel = true, true
        assert(original_cancel(stop_client, held_cancel))
        assert(nvim.fn.writefile({}, directory .. "/release-cancel.done") == 0)
      end
    end)
  )
end
local input = assert(nvim.uv.new_pipe(false))
assert(input:open(0) == 0)
input:read_start(function(err, data)
  assert(not err, err)
  if data == nil or data:find("stop", 1, true) then
    closed = true
  elseif data:find("observe_model", 1, true) then
    nvim.schedule(function()
      local function observed()
        local state = session:inspect()
        if state.status == "ready" and state.config_options[1].current_value == "b" then
          session.owner.recording:flush(function(flush_error)
            assert(flush_error == nil)
            io.stdout:write("model confirmed\n")
            io.stdout:flush()
          end)
        else
          nvim.defer_fn(observed, 10)
        end
      end
      observed()
    end)
  elseif data:find("change", 1, true) then
    nvim.schedule(function()
      local changes = { { "model", "b" }, { "effort", "medium" }, { "access", "safe" } }
      local function apply(index)
        if index > #changes then
          local state = queued:queue_inspect()
          assert(queued:queue_move(state.entries[2].id, 1, state.revision, function(ok, failure)
            assert(ok, failure)
            assert(queued:cancel())
            local function settled()
              local current = queued:queue_inspect()
              if current.paused and not current.pending and queued:inspect().status == "ready" then
                io.stdout:write("acknowledged\n")
                io.stdout:flush()
              else
                nvim.defer_fn(settled, 10)
              end
            end
            settled()
          end))
          return
        end
        assert(session:set_config_option(changes[index][1], changes[index][2], function(_, failure)
          assert(failure == nil, failure)
          apply(index + 1)
        end))
      end
      apply(1)
    end)
  end
end)
assert(nvim.wait(300000, function()
  return closed
end))
input:close()
if nvim.env.LOUISELM_TEST_CLOSE == "1" then
  assert(session:inspect().status == "disposed")
  assert(queued:inspect().status == "disposed")
  assert(queued:queue_inspect().disposed)
  assert(other:inspect().status == "ready")
  local view = assert(chat.views[queued:inspect().id])
  assert(view.renderer:prompt_text() == "PRIVATE QUEUE DRAFT")
  assert(#view.draft.contexts == 1)
end
if desktop_timer ~= nil then
  desktop_timer:stop()
  desktop_timer:close()
end
chat:dispose()
nvim.opt.runtimepath:append(root .. "/tests")
require("phone_fixture")(api)
nvim.cmd("qa!")
