-- Structural ordering and approximate counts from the successful load in
-- ~/.local/state/acp-llm-adapter/proxy/sessions/01a216fd-02eb-7862-9812-9e04427565f9/log.jsonl
-- at 2026-12-08 07:08:54-07:09:04 UTC. Text, IDs, and exact interleaving are synthetic.
local updates = {}
for index = 1, 6142 do
  if index % 106 == 1 then
    updates[#updates + 1] = { sessionUpdate = "user_message_chunk", content = { type = "text", text = "user" } }
  end
  updates[#updates + 1] = {
    sessionUpdate = "tool_call",
    toolCallId = "tool-" .. index,
    status = "completed",
    title = "synthetic tool",
    rawInput = { command = string.rep("x", 700) },
  }
  if index <= 5818 then
    updates[#updates + 1] = { sessionUpdate = "tool_call_update", toolCallId = "tool-" .. index, _meta = {} }
  end
  if index <= 4934 then
    updates[#updates + 1] = { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = "thought" } }
  end
  if index % 24 == 0 and index <= 6072 then
    updates[#updates + 1] = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "answer" } }
  end
  if index % 361 == 0 then
    updates[#updates + 1] =
      { sessionUpdate = "compaction_update", compactionId = "compaction-" .. index, status = "completed" }
  end
end
require("louiselm.dev.mock_agent").run({ replay_updates = updates })
