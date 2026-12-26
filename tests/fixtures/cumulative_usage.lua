-- Claude ACP 0.120.1 src/tests/token-usage.test.ts:136, two invented Model IDs.
-- v1 order from ~/.cache/dotfiles-56pz.J2FgLEGK/fork2.log, Session
-- da148170-57d0-4d7f-ab1d-a809361a9d17 (louiselm-acp-token-usage-ja8st).
-- The second Model is absent from the foreground calls. Repeats are synthetic.
local function counts(fresh, calls)
  return {
    totalTokens = fresh + 1110 * calls,
    inputTokens = fresh + 1100 * calls,
    cachedReadTokens = 100 * calls,
    cachedWriteTokens = 1000 * calls,
    outputTokens = 10 * calls,
  }
end

local snapshot = counts(3, 2)
snapshot.models = {
  { model = "example-main", usage = counts(1, 1) },
  { model = "example-small", usage = counts(2, 1) },
}
local report = { sessionUpdate = "usage_update", used = 42, size = 1000, cumulativeUsage = snapshot }
return {
  prompt = "fixture",
  updates = { { sessionUpdate = "token_usage", model = "example-main", usage = counts(1, 1) }, report, report },
  legacy = { totalTokens = 1111, inputTokens = 1, cachedReadTokens = 100, cachedWriteTokens = 1000, outputTokens = 10 },
  expected = {
    total_tokens = 1111,
    input_tokens = 1,
    cached_read_tokens = 100,
    cached_write_tokens = 1000,
    output_tokens = 10,
  },
}
