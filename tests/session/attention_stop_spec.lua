local MiniTest = require("mini.test")
local Lifecycle = require("louiselm.session.lifecycle")

local T = MiniTest.new_set()

T["stopped Attention requires Disposal and an observed unmanaged process exit"] = function()
  ---@type any -- These fixtures provide only the fields used by construction.
  local owner = { mcp = {}, recording = { queue = {} } }
  ---@type any
  local definition = { skills = { policy = "native" } }
  local session = Lifecycle.new(owner, "local-session", "agent", definition, { disable_mcp = true })
  session.state.status = "disposed"
  MiniTest.expect.equality(session:attention_stop_verified(), false)
  ---@type any -- Only transport exit evidence matters for this fixture.
  local client = { transport = { contained = false, exited = false } }
  session.client = client
  MiniTest.expect.equality(session:attention_stop_verified(), false)
  client.transport.exited = true
  MiniTest.expect.equality(session:attention_stop_verified(), true)
  client.transport.contained = true
  MiniTest.expect.equality(session:attention_stop_verified(), false)
  client.transport.contained = false
  session.state.status = "ready"
  MiniTest.expect.equality(session:attention_stop_verified(), false)
end

return T
