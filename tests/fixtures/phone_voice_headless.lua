-- Isolated mock-ACP Session owner for the voice job boundary; never submits a prompt.
---@diagnostic disable-next-line: undefined-global -- Neovim provides the fixture runtime.
local nvim = vim
local root = assert(nvim.env.LOUISELM_TEST_PROJECT)
nvim.opt.runtimepath:prepend(root)
local Session = require("louiselm.session")
local Louise = require("louiselm")
local agent = {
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
    -- If ChildGuard kills the controller, run() returns on stdin EOF.
    "-c",
    "qa!",
  },
}
assert(Louise.setup({
  -- The phone opens the voice recorder from Reply, which a read-only Session does not show.
  phone_control = { enabled = true },
  capture = { service = { assert(nvim.env.LOUISELM_TEST_CAPTURE) } },
  agents = { codex = agent },
}))
local api = assert(Session.new({ codex = agent }, nil, { usage_directory = nvim.env.LOUISELM_TEST_USAGE }))
local session = assert(api:create_session("codex", { cwd = root, name = "voice fixture" }))
assert(nvim.wait(10000, function()
  return session:inspect().status == "ready" and Louise.phone_control_subject(session) ~= nil
end))
local identity = assert(Louise.phone_control_subject(session))
io.stdout:write(nvim.json.encode(identity), "\n")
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
local transcript = session.transcript:snapshot()
local mock = session.client.transport.handle
assert(api:dispose())
assert(
  nvim.wait(10000, function()
    return mock:is_closing()
  end),
  "recording mock did not exit"
)
for _, entry in ipairs(transcript) do
  assert(entry.kind ~= "user", "voice activity submitted a Session prompt")
end
nvim.cmd("qa!")
