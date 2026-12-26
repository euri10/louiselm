-- Synthetic values and ordering for a signed read. No Provider is involved.
---@diagnostic disable-next-line: undefined-global -- Neovim fixture runtime.
local nvim = vim
local root = assert(nvim.env.LOUISELM_TEST_PROJECT or nvim.uv.cwd())
local facts = nvim.json.decode(
  table.concat(nvim.fn.readfile(root .. "/android/app/src/test/resources/phone-session-facts.json"), "\n")
)
local permission = facts.permission
require("louiselm.dev.mock_agent").run({
  mode = "permission",
  prompt_updates = { { sessionUpdate = "usage_update", used = facts.context.used, size = facts.context.size } },
  permission = {
    toolCall = {
      kind = "execute",
      title = permission.title,
      rawInput = { command = nvim.json.decode(permission.command), path = "mock.txt" },
    },
    _meta = { jetbrains = { air = { version = 1, permission = { version = 1, description = permission.reason } } } },
    options = {
      { optionId = "allow-once", kind = "allow_once", name = permission.options[1] },
      { optionId = "reject", kind = "reject", name = permission.options[2] },
    },
  },
})
