local MiniTest = require("mini.test")
local T = MiniTest.new_set()

T["draft allows only known actions and numeric versions"] = function()
  local draft = require("louiselm.bug_report").draft
  local blank = { "## Steps", "", "", "## Expected result", "", "", "## Actual result", "" }
  MiniTest.expect.equality(draft(), blank)
  local version = { major = 0, minor = 13, patch = 1, build = "/private" }
  local text = table.concat(draft("1.2.3", version, "LouiselmChat"), "\n")
  MiniTest.expect.equality(
    text,
    table.concat(blank, "\n") .. "\n\n- LouiseLM 1.2.3\n- Neovim 0.13.1\n- Action: LouiselmChat"
  )
  for _, invalid in ipairs({ "1.2.3\nprivate", "1.2", false, {}, 1 }) do
    MiniTest.expect.equality(draft(invalid, invalid, "LouiselmChat\nprivate"), blank)
  end
  for _, invalid in ipairs({ -1, "1", false, 1.5, math.huge }) do
    MiniTest.expect.equality(draft(nil, { major = 1, minor = invalid, patch = 0 }), blank)
  end
end

local check = require("louiselm.bug_report").check

T["refuses a late private key, credential or raw record without returning its contents"] = function()
  for _, line in ipairs({
    "-----BEGIN PRIVATE KEY-----",
    "-----BEGIN OPENSSH PRIVATE KEY-----",
    "  export API_KEY='invented-value'",
    '  "access_token" : "invented-value",',
    "password = invented-value",
    "token=<redacted> token=invented-value",
    "Authorization: BeArEr invented.token-123",
    "Authorization: Bearer abc",
    "Bearer abc123",
    'password="   invented passphrase"',
    '{"subject":{"agent":"invented"},"evidence_sources":[]}',
    '  "evidence_sources": [',
  }) do
    local text, problem = check({ "## Steps", "Example", "", "## Actual result", line, "After" })
    MiniTest.expect.equality(text, nil)
    MiniTest.expect.equality(problem, { line = 5, reason = "private" })
  end
end

T["bare token prefixes require a long value and a word boundary"] = function()
  for _, token in ipairs({
    "ghp_" .. ("Ab12"):rep(9),
    "github_pat_" .. ("Ab12_Cd3"):rep(6),
    "glpat-" .. ("Ab_9-"):rep(4),
    "sk-proj-" .. ("aB-9_"):rep(5),
    "AKIA" .. ("TEST"):rep(4),
  }) do
    for _, line in ipairs({ token, "sk-learn example `" .. token .. "`." }) do
      local text, problem = check({ "## Steps", "sk-learn", line })
      MiniTest.expect.equality(text, nil)
      MiniTest.expect.equality(problem, { line = 3, reason = "private" })
    end
  end
end

T["ordinary prose and placeholders retain all bytes and no implicit final newline"] = function()
  local lines = {
    "  I changed the API key. Is the Bearer token missing?  ",
    "The Bearer authentication prompt never opens.",
    "\tpassword=<password> token=[redacted] API_KEY=$API_KEY",
    "A clé • key: Tab. token=*** Bearer <token>",
    "sk-learn, task-list and risk-free. task-abcdefghijklmnop risk-abcdefghijklmnop",
    "Prefix examples: ghp_, github_pat_, glpat-, sk- and AKIA.",
    "sk-" .. ("x"):rep(15),
    "  ",
    "再試行",
  }
  MiniTest.expect.equality(check(lines), table.concat(lines, "\n"))
  lines[#lines + 1] = ""
  MiniTest.expect.equality(check(lines), table.concat(lines, "\n"))
end

T["empty, binary and oversized drafts fail closed even across a line boundary"] = function()
  local function reject(lines, reason, row)
    local text, problem = check(lines)
    MiniTest.expect.equality(text, nil)
    MiniTest.expect.equality(problem, { line = row, reason = reason })
  end
  reject({ "" }, "empty", 1)
  reject({ "ok", "a\0b" }, "invalid", 2)
  reject({ "ok", "a\rb" }, "invalid", 2)
  local long = string.rep("a", 65535)
  MiniTest.expect.equality(check({ long, "" }), long .. "\n")
  reject({ long, "b" }, "size", 2)
end

return T
