-- Disposable desktop owner for the Android Session-creation integration test.
---@diagnostic disable-next-line: undefined-global -- Neovim supplies the fixture runtime.
local nvim = vim
local root = assert(nvim.env.LOUISELM_TEST_PROJECT)
nvim.opt.runtimepath:prepend(root)
local Session = require("louiselm.session")
local Louise = require("louiselm")
local observed = {}
local unsubscribe = require("louiselm.session.registry").observe_sessions(function(session, present)
  if present then
    observed[#observed + 1] = session
  end
end)
local agent = {
  provider = "test-service",
  command = assert(nvim.env.LOUISELM_TEST_AGENT_WRAPPER),
  version = { command = "/usr/bin/printf", args = { "mock 1.0.0\n" } },
  env = { LOUISELM_MOCK_MODE = "static", LOUISELM_TEST_AGENT_MARKER = assert(nvim.env.LOUISELM_TEST_AGENT_MARKER) },
  args = {
    nvim.v.progpath,
    "--headless",
    "--noplugin",
    "-u",
    root .. "/tests/mock/init.lua",
    "-c",
    "lua vim.opt.rtp:prepend(vim.env.LOUISELM_TEST_PROJECT); require('louiselm.dev.mock_agent').run()",
  },
}
assert(Louise.setup({
  phone_control = { enabled = true },
  capture = { service = { assert(nvim.env.LOUISELM_TEST_CAPTURE) } },
  agents = { codex = agent },
}))
local replacement
if nvim.env.LOUISELM_TEST_REPLACEMENT == "1" then
  local api = assert(Session.new({ codex = agent }, nil, { usage_directory = nvim.env.LOUISELM_TEST_USAGE }))
  replacement = assert(api:create_session("codex", { cwd = assert(nvim.env.LOUISELM_TEST_CWD) }))
end
local input = assert(nvim.uv.new_pipe(false))
assert(input:open(0) == 0)
local commands = {}
input:read_start(function(err, data)
  assert(not err, err)
  commands[#commands + 1] = data or "stop\n"
end)
local stopped = false
while not stopped do
  assert(
    nvim.wait(300000, function()
      return #commands > 0
    end),
    "Android fixture timed out"
  )
  local command = table.remove(commands, 1)
  if command:find("inspect", 1, true) then
    local ready = nvim.wait(15000, function()
      local live = Session.exit_verdict()
      return #live == 1
        and live[1].session:inspect().status == "ready"
        and Louise.phone_control_subject(live[1].session) ~= nil
        and (replacement ~= nil or next(live[1].session.chat_views or {}) ~= nil)
    end)
    if not ready then
      local states = {}
      for _, item in ipairs(observed) do
        local state = item:inspect()
        local identity, identity_error = Louise.phone_control_subject(item)
        states[#states + 1] = {
          id = state.id,
          status = state.status,
          error = state.error,
          attached = next(item.chat_views or {}) ~= nil,
          identity = identity,
          identity_error = identity_error,
        }
      end
      error("expected one ready, discoverable Session: " .. nvim.inspect(states))
    end
    local live = Session.exit_verdict()
    local current = live[1].session
    local state = current:inspect()
    io.stdout:write(
      nvim.json.encode({
        count = #live,
        id = state.id,
        agent = state.agent,
        cwd = state.working_dir,
        turns = state.current_turn,
        attached = next(current.chat_views or {}) ~= nil,
        identity = Louise.phone_control_subject(current),
      }),
      "\n"
    )
    io.stdout:flush()
  elseif command:find("stop", 1, true) then
    stopped = true
  else
    error("unexpected fixture command")
  end
end
input:close()
unsubscribe()
local disposed = false
assert(Session.dispose_all(function(ok)
  assert(ok)
  disposed = true
end))
assert(
  nvim.wait(15000, function()
    return disposed
  end),
  "Session disposal timed out"
)
assert(#Session.exit_verdict() == 0)
nvim.cmd("qa!")
