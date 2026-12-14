local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

for _, mode in ipairs({ "stop", "eof", "kill" }) do
  T["phone controller releases both mocks and inherited lock on " .. mode] = function()
    local result = nvim
      .system({
        "/usr/bin/python3",
        "-I",
        "tests/phone_control/fixture_lifetime.py",
        nvim.v.progpath,
        mode,
      })
      :wait()
    assert(result.code == 0, result.stderr)
  end
end

return T
