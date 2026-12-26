-- dotfiles-56pz.J2FgLEGK/del2.log, 6df9067d-2133-4ccb-82de-894ca4d18d56.
-- Recorded order and marker (louiselm-claude-denied-tool-k4vvz). Text, replay,
-- late metadata and controls are synthetic. The mock never runs a tool.
local updates = {
  { sessionUpdate = "tool_call", toolCallId = "a", title = "Terminal", status = "pending" },
  { sessionUpdate = "tool_call_update", toolCallId = "a", title = "example" },
  {
    sessionUpdate = "tool_call_update",
    toolCallId = "a",
    status = "failed",
    _meta = { claudeCode = { nonExecutionKind = "permission-rule" } },
    content = { { type = "content", content = { type = "text", text = "Unsafe path.\n" .. string.rep("x", 120) } } },
  },
  { sessionUpdate = "tool_call_update", toolCallId = "a", title = "updated", _meta = { unrelated = true } },
  -- Codex ACP src/__tests__/scenarios/data/air/command-failed.jsonl:7,
  -- session-1. The non-terminal variant uses rawOutput.exit_code.
  {
    sessionUpdate = "tool_call_update",
    toolCallId = "b",
    title = "exit 1",
    status = "failed",
    _meta = { terminal_exit = { exit_code = 1, terminal_id = "b" } },
  },
  { sessionUpdate = "tool_call", toolCallId = "c", title = "build", status = "cancelled" },
  {
    sessionUpdate = "tool_call",
    toolCallId = "d",
    title = "check",
    status = "completed",
    rawOutput = { exit_code = 0 },
  },
  {
    sessionUpdate = "tool_call",
    toolCallId = "e",
    title = "unknown",
    status = "failed",
    _meta = { claudeCode = { nonExecutionKind = "future" } },
    rawOutput = "permission-rule",
  },
  {
    sessionUpdate = "tool_call",
    toolCallId = "f",
    title = "malformed",
    status = "failed",
    _meta = { claudeCode = "permission-rule" },
  },
  {
    sessionUpdate = "tool_call",
    toolCallId = "g",
    title = "rejected",
    status = "failed",
    _meta = { claudeCode = { nonExecutionKind = "user-rejected" } },
  },
  {
    sessionUpdate = "tool_call",
    toolCallId = "h",
    title = "auto",
    status = "failed",
    _meta = { claudeCode = { nonExecutionKind = "automode-blocked" } },
    content = { { type = "content", content = { type = "text", text = "Check\tpath\r\n" .. string.rep("x", 120) } } },
  },
}
require("louiselm.dev.mock_agent").run({
  mode = "static",
  response = "OK",
  prompt_updates = updates,
  replay_updates = updates,
})
