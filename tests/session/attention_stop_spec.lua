local MiniTest = require("mini.test")
local Lifecycle = require("louiselm.session.lifecycle")

local T = MiniTest.new_set()

T["stopped Attention requires local Disposal and exact supervisor proof or unmanaged exit"] = function()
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
  client.transport.disposed_session = "previous"
  session.state.broker_session_id = "current"
  MiniTest.expect.equality(session:attention_stop_verified(), false)
  client.transport.disposed_session = "current"
  MiniTest.expect.equality(session:attention_stop_verified(), true)
  session.disposal_local_failure = "close failed"
  MiniTest.expect.equality(session:attention_stop_verified(), false)
  session.disposal_local_failure = nil
  client.transport.contained = false
  session.state.status = "ready"
  MiniTest.expect.equality(session:attention_stop_verified(), false)
end

return T
