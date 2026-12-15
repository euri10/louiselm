-- Bounded variant of tests/fixtures/large_replay.lua. Same completed call
-- and late update ordering. Title sizes reflect the aggregate in louiselm-it8hj.
-- Every byte of content, ID and interleaving below is synthetic.
local updates = {}
for i = 1, 120 do
  if i % 20 == 1 then
    updates[#updates + 1] = { sessionUpdate = "user_message_chunk", content = { type = "text", text = "sample" } }
  end
  local id = "tool-" .. i
  updates[#updates + 1] = {
    sessionUpdate = "tool_call",
    toolCallId = id,
    status = "completed",
    title = string.rep("call(123,456,{foo=333,bar=25})", 40) .. i,
  }
  updates[#updates + 1] = { sessionUpdate = "tool_call_update", toolCallId = id, _meta = {} }
  if i % 20 == 0 then
    updates[#updates + 1] = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "reply" } }
  end
end
require("louiselm.dev.mock_agent").run({ replay_updates = updates })
