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

return T
