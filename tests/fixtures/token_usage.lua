-- ACP shapes and ordering from codex-acp v2.18.0 docs/token-usage.md,
-- src/CodexEventHandler.ts and data/token-usage-multiple-updates.json.
-- louiselm-acp-token-usage-ja8st comments 9784/9811, reviewer Session
-- codex/01a2b112-e8b7-7913-8315-0942741f177e, recorded 3/1/0 calls, no
-- response usage on opt-in, quota on both paths. Native counters below are
-- synthetic. The equal calls and redundant legacy response are stress cases.
local function counts(total, input, read, write, output, thoughts)
  return {
    totalTokens = total,
    inputTokens = input,
    cachedReadTokens = read,
    cachedWriteTokens = write,
    outputTokens = output,
    thoughtTokens = thoughts,
  }
end

local function call(...)
  return { sessionUpdate = "token_usage", usage = counts(...) }
end

local context = { sessionUpdate = "usage_update", used = 50, size = 1000 }
local turns = {
  {
    prompt = "two commands",
    updates = {
      call(50, 40, 30, 0, 10, 4),
      context,
      { sessionUpdate = "tool_call", toolCallId = "one", status = "completed" },
      call(50, 40, 30, 0, 10, 4),
      context,
      { sessionUpdate = "tool_call", toolCallId = "two", status = "completed" },
      call(56, 44, 30, 5, 12, 4),
      { sessionUpdate = "usage_update", used = 56, size = 1000 },
    },
    legacy = counts(156, 29, 90, 5, 32, 12),
  },
  {
    prompt = "short reply",
    updates = { call(10, 8, 3, 1, 2, 0), { sessionUpdate = "usage_update", used = 10, size = 1000 } },
    legacy = counts(10, 4, 3, 1, 2, 0),
  },
  { prompt = "/status", updates = {} },
}

-- Native thread totals include cached input. The first snapshot predates
-- these prompts, as on a resumed thread.
local native = {
  { total = 90, input = 70, read = 12, write = 8, output = 20, thoughts = 4 },
  { total = 246, input = 194, read = 102, write = 13, output = 52, thoughts = 16 },
  { total = 256, input = 202, read = 105, write = 14, output = 54, thoughts = 16 },
}
for index = 1, 2 do
  local before, after = native[index], native[index + 1]
  local read, write = after.read - before.read, after.write - before.write
  turns[index].expected = {
    total_tokens = after.total - before.total,
    input_tokens = after.input - before.input - read - write,
    cached_read_tokens = read,
    cached_write_tokens = write,
    output_tokens = after.output - before.output,
    thought_tokens = after.thoughts - before.thoughts,
  }
  local usage = turns[index].legacy
  turns[index].quota = {
    token_count = {
      totalTokens = usage.totalTokens,
      inputTokens = usage.inputTokens,
      cachedInputTokens = usage.cachedReadTokens,
      cacheWriteInputTokens = usage.cachedWriteTokens,
      outputTokens = usage.outputTokens,
      reasoningOutputTokens = usage.thoughtTokens,
    },
  }
end

return turns
