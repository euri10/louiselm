-- Stock Neovim Session and desktop Chat used by the isolated Answer fixture.
---@diagnostic disable-next-line: undefined-global -- Neovim supplies the fixture runtime.
local nvim = vim
local root = assert(nvim.env.LOUISELM_TEST_PROJECT)
nvim.opt.runtimepath:prepend(root)
local Session = require("louiselm.session")
local Louise = require("louiselm")
local Chat = require("louiselm.ui.chat")
local Decisions = require("louiselm.ui.chat.decisions")
local capture = assert(nvim.env.LOUISELM_TEST_CAPTURE)
local service = { capture }
local fault = nvim.env.LOUISELM_TEST_ANSWER_FAULT or ""
if fault ~= "" then
  service = {
    "/usr/bin/python3",
    root .. "/tests/fixtures/phone_answer_capture.py",
    capture,
    assert(nvim.env.LOUISELM_TEST_FAULT_MARKER),
    fault,
    assert(nvim.env.LOUISELM_TEST_ANSWER_PORT),
  }
end
local agent = {
  provider = "test-service",
  command = "/usr/bin/python3",
  args = { root .. "/tests/fixtures/phone_answer_agent.py" },
  env = {
    LOUISELM_TEST_PROJECT = root,
    LOUISELM_TEST_ACP_TRACE = assert(nvim.env.LOUISELM_TEST_ACP_TRACE),
    LOUISELM_TEST_INTERACTION = nvim.env.LOUISELM_TEST_INTERACTION,
  },
}
assert(Louise.setup({
  phone_control = { enabled = true },
  capture = { service = service },
  agents = { codex = agent },
}))
if nvim.env.LOUISELM_TEST_RESTART_ONLY == "1" then
  local stopped = false
  local restart_input = assert(nvim.uv.new_pipe(false))
  assert(restart_input:open(0) == 0)
  restart_input:read_start(function(err, data)
    assert(not err, err)
    if data == nil or data:find("stop", 1, true) then
      stopped = true
    end
  end)
  io.stdout:write("restarted\n")
  io.stdout:flush()
  assert(nvim.wait(300000, function()
    return stopped
  end))
  restart_input:close()
  nvim.cmd("qa!")
  return
end
local api = assert(Session.new({ codex = agent }, nil, { usage_directory = nvim.env.LOUISELM_TEST_USAGE }))
---@type louiselm.session.InteractionRequestedEvent?
local interaction, original
local completed, permission
---@return louiselm.session.InteractionRequestedEvent?
local function current_interaction()
  return interaction
end
local session = assert(api:create_session("codex", {
  cwd = root,
  name = "Answer fixture",
  on_event = function(event)
    if event.type == "interaction_requested" then
      interaction = event
      original = original or event
    elseif event.type == "permission_requested" then
      permission = event
    end
  end,
}))
local decisions = Decisions.new({
  is_visible = function()
    return true
  end,
  is_live = function()
    return true
  end,
  report_error = function(message)
    error(message)
  end,
})
local chat =
  assert(Chat.new(api, { markdown_highlighting = false, start_insert_on_switch = false, decisions = decisions }))
local attention
if (nvim.env.LOUISELM_TEST_INTERACTION or ""):match("^permission_") then
  nvim.opt.runtimepath:append(root .. "/tests")
  attention = require("permission_attention")(chat)
end
assert(chat:attach(session))
assert(nvim.wait(10000, function()
  return session:inspect().status == "ready" and Louise.phone_control_subject(session) ~= nil
end))
assert(session:prompt("fixture request", function(_, err)
  assert(err == nil, err)
  completed = true
end))
assert(nvim.wait(10000, function()
  return permission ~= nil or (interaction ~= nil and decisions:has_request(session, interaction.data.request_id, true))
end))
local permission_id = attention and attention.pending()
io.stdout:write(nvim.json.encode(assert(Louise.phone_control_subject(session))), "\n")
io.stdout:flush()
local closed = false
local input = assert(nvim.uv.new_pipe(false))
assert(input:open(0) == 0)
input:read_start(function(err, data)
  assert(not err, err)
  if data == nil or data:find("stop", 1, true) then
    closed = true
  elseif data:find("desktop", 1, true) then
    nvim.schedule(function()
      assert(not completed)
      local function choose(text)
        local line
        assert(
          nvim.wait(10000, function()
            for index, value in ipairs(nvim.api.nvim_buf_get_lines(0, 0, -1, false)) do
              if value:find(text, 1, true) then
                line = index
                return true
              end
            end
            return false
          end),
          "desktop decision missing " .. text
        )
        nvim.api.nvim_win_set_cursor(0, { line, 0 })
        nvim.api.nvim_feedkeys(nvim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx!", false)
      end
      if nvim.env.LOUISELM_TEST_INTERACTION == "plan" then
        choose("Approve")
      else
        choose("[ ] Green")
        assert(
          nvim.wait(10000, function()
            return table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("[x] Green", 1, true) ~= nil
          end),
          "desktop Green was not selected"
        )
        if nvim.env.LOUISELM_TEST_INTERACTION ~= "single" then
          choose("Next question")
          choose("[ ] Circle")
          choose("Next question")
        end
        choose("Submit answers")
      end
      io.stdout:write("desktop\n")
      io.stdout:flush()
    end)
  elseif data:find("replace", 1, true) then
    nvim.schedule(function()
      assert(session:cancel())
      assert(
        nvim.wait(10000, function()
          return completed and session:inspect().status == "ready"
        end),
        "cancelled turn did not settle"
      )
      interaction, completed = nil, false
      assert(session:prompt("second fixture request", function(_, prompt_err)
        assert(prompt_err == nil, prompt_err)
        completed = true
      end))
      assert(
        nvim.wait(10000, function()
          local current = current_interaction()
          return current ~= nil and decisions:has_request(session, current.data.request_id, true)
        end),
        "replacement question did not arrive"
      )
      local current, first = assert(current_interaction()), assert(original)
      assert(current.data.request_id == first.data.request_id, "fixture must reuse the ACP request ID")
      assert(not first.respond({ outcome = "accepted", answers = { ["Which QA color?"] = { "Green" } } }))
      io.stdout:write("replaced\n")
      io.stdout:flush()
    end)
  elseif data:find("pending", 1, true) then
    nvim.schedule(function()
      assert(not completed, "stale phone answer completed the replacement")
      assert(
        decisions:has_request(session, assert(current_interaction()).data.request_id, true),
        "replacement decision retired"
      )
      io.stdout:write("pending\n")
      io.stdout:flush()
    end)
  elseif data:find("verify", 1, true) then
    nvim.schedule(function()
      assert(
        nvim.wait(10000, function()
          return completed
        end),
        "original prompt did not complete"
      )
      if permission ~= nil then
        assert(attention).resolved(permission_id)
        assert(not permission.respond({ outcome = { outcome = "selected", optionId = "allow-test" } }))
        io.stdout:write("verified\n")
        io.stdout:flush()
        return
      end
      local current = assert(current_interaction())
      assert(not decisions:has_request(session, current.data.request_id, true), "desktop question still current")
      assert(not current.respond({ outcome = "accepted", answers = { ["Which QA color?"] = { "Green" } } }))
      local page, failure
      session:read_history({ before = 0, limit = 50, revision = 0 }, function(result, read_err)
        page, failure = result, read_err
      end)
      assert(nvim.wait(10000, function()
        return page ~= nil or failure ~= nil
      end))
      assert(page, failure)
      assert(page.current_interactions == nil, "question remains current in desktop history")
      local found = false
      for _, entry in ipairs(page.entries) do
        if
          entry.question == "Which QA color?" or (entry.kind == "plan" and entry.text:find("byvq approval QA", 1, true))
        then
          found = true
        end
      end
      assert(found, "question missing from desktop history")
      io.stdout:write("verified\n")
      io.stdout:flush()
    end)
  end
end)
assert(nvim.wait(300000, function()
  return closed
end))
input:close()
chat:dispose()
decisions:dispose()
assert(
  nvim.wait(10000, function()
    return completed
  end),
  "the fixture Agent did not finish its interaction"
)
local disposed, dispose_error
assert(api:dispose(function(ok, err)
  disposed, dispose_error = ok, err
end))
assert(
  nvim.wait(10000, function()
    return disposed ~= nil
  end),
  "the fixture Session did not finish disposal"
)
assert(disposed, dispose_error)
io.stdout:write("stopped\n")
io.stdout:flush()
nvim.cmd("qa!")
