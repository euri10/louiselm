-- Isolated mock-ACP controller for the capture/Neovim phone-control gate.
---@diagnostic disable-next-line: undefined-global -- Neovim supplies the fixture runtime.
local nvim = vim
local root = assert(nvim.env.LOUISELM_TEST_PROJECT)
nvim.opt.runtimepath:prepend(root)
local Session = require("louiselm.session")
local Louise = require("louiselm")
local agent = {
  provider = "test-service",
  command = nvim.v.progpath,
  env = { LOUISELM_MOCK_MODE = "static", LOUISELM_TEST_PROJECT = root },
  args = {
    "--headless",
    "--noplugin",
    "-u",
    "NONE",
    "-c",
    "lua vim.opt.rtp:prepend(vim.env.LOUISELM_TEST_PROJECT); require('louiselm.dev.mock_agent').run()",
    -- ChildGuard can kill the controller. EOF then returns from run() into Neovim.
    "-c",
    "qa!",
  },
}
assert(Louise.setup({
  phone_control = { enabled = nvim.env.LOUISELM_TEST_PHONE_ACTIONS == "1" },
  capture = { service = { assert(nvim.env.LOUISELM_TEST_CAPTURE) } },
  agents = { codex = agent },
}))
local api =
  assert(Session.new({ codex = agent, private_agent = agent }, nil, { usage_directory = nvim.env.LOUISELM_TEST_USAGE }))
local session = assert(api:create_session("codex", { cwd = root, name = "same" }))
local other = assert(api:create_session("codex", { cwd = root, name = "same" }))
assert(nvim.wait(10000, function()
  return session:inspect().status == "ready"
    and other:inspect().status == "ready"
    and Louise.phone_control_subject(session) ~= nil
    and Louise.phone_control_subject(other) ~= nil
end))
-- Synthetic ordering between the mock prompt and its real answer. Exercise the
-- full signed read and receipt with thought text in only the selected Session.
local unsubscribe = session:on(function(event)
  if event.type == "prompt_dispatched" then
    session.emitter:emit({
      type = "thought_chunk",
      session_id = event.session_id,
      data = { content = { type = "text", text = "Compare trail reports" } },
    })
    -- Both owners send labels. Only the first has a long result.
    ---@type louiselm.session.GenericEvent
    local tool = {
      type = "tool_call_finished",
      session_id = event.session_id,
      data = {
        toolCallId = "trail",
        title = "Read map",
        status = "completed",
        kind = "execute",
        name = "lookup",
        locations = { { path = "map" } },
        _meta = { label = "local" },
        rawInput = { command = "lookup", description = "Read map" },
        rawOutput = nvim.env.LOUISELM_TEST_PHONE_ACTIONS == "1" and string.rep("trail ", 1500) or "open",
      },
    }
    session.emitter:emit(tool)
  end
end)
local finished = false
assert(session:prompt("fixture request", function(_, err)
  assert(err == nil, err)
  finished = true
end))
assert(nvim.wait(10000, function()
  return finished
end))
unsubscribe()
finished = false
assert(other:prompt("other fixture request", function(_, err)
  assert(err == nil, err)
  finished = true
end))
assert(nvim.wait(10000, function()
  return finished
end))
local hidden
if nvim.env.LOUISELM_TEST_HIDDEN then
  hidden = assert(api:load_session("private_agent", "excluded-acp-id", {
    cwd = nvim.env.LOUISELM_TEST_HIDDEN,
    name = "excluded-title",
  }))
  assert(nvim.wait(10000, function()
    return hidden:inspect().status == "ready" and Louise.phone_control_subject(hidden) ~= nil
  end))
end
local identity = assert(Louise.phone_control_subject(session))
io.stdout:write(
  nvim.json.encode({
    controller_id = identity.controller_id,
    subject_id = identity.subject_id,
    hidden_subject_id = hidden and assert(Louise.phone_control_subject(hidden)).subject_id,
    other_subject_id = assert(Louise.phone_control_subject(other)).subject_id,
  }),
  "\n"
)
io.stdout:flush()
local closed = false
local input = assert(nvim.uv.new_pipe(false))
assert(input:open(0) == 0)
input:read_start(function(_, data)
  if data == nil or data:find("stop", 1, true) then
    closed = true
  end
end)
assert(nvim.wait(300000, function()
  return closed
end))
input:close()
-- Disposal starts shutdown. Let Neovim reap all processes before leaving.
local first, second = session.client.transport.handle, other.client.transport.handle
local third = hidden and hidden.client.transport.handle
assert(api:dispose())
assert(
  nvim.wait(10000, function()
    return first:is_closing() and second:is_closing() and (not third or third:is_closing())
  end),
  "mock Agents did not exit"
)
nvim.cmd("qa!")
