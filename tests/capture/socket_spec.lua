local MiniTest = require("mini.test")
local Socket = require("louiselm.capture.socket")
---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local T = MiniTest.new_set()

T["reads a private operator capability asynchronously"] = function()
  local path = nvim.fn.tempname()
  local capability = "12345678-1234-4234-8234-123456789abc"
  nvim.fn.writefile({ capability }, path, "b")
  local observed
  assert(Socket.read_operator_capability(path, function(value, error_message)
    MiniTest.expect.equality(nvim.in_fast_event(), false)
    observed = { value, error_message }
  end))
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return observed ~= nil
    end),
    true
  )
  MiniTest.expect.equality(observed, { capability, nil })
  nvim.fn.delete(path)
end

return T
