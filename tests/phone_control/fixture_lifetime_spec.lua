local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function exercise(fixture, mode)
  require("needs_linux")("child process tracking with prctl and /proc")
  local result = nvim
    .system({
      "/usr/bin/python3",
      "-I",
      "tests/phone_control/fixture_lifetime.py",
      nvim.v.progpath,
      mode,
      fixture,
    })
    :wait()
  assert(result.code == 0, result.stderr)
end

for _, mode in ipairs({ "stop", "eof", "kill" }) do
  T["phone controller releases both mocks and inherited lock on " .. mode] = function()
    exercise("phone_control_headless.lua", mode)
  end
  T["recording controller releases its mock and inherited lock on " .. mode] = function()
    exercise("phone_voice_headless.lua", mode)
  end
  for _, name in ipairs({ "interaction", "settings", "permission" }) do
    T[name .. " controller releases its mocks and inherited lock on " .. mode] = function()
      exercise("phone_" .. name .. "_headless.lua", mode)
    end
  end
end

return T
