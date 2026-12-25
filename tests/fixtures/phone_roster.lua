-- Isolated, empty editor. The receiver deliberately has no write registrar.
---@diagnostic disable-next-line: undefined-global -- Headless Neovim.
local nvim = vim
nvim.opt.runtimepath:prepend(assert(nvim.env.LOUISELM_TEST_PROJECT))
local controller = require("louiselm.phone_control.controller").new({ service = { "false" } })
local transport = assert(require("louiselm.phone_control.transport").connect({
  controller = controller,
  allow_write = false,
  socket_path = nvim.env.HOME .. "/controller.sock",
  capability_path = nvim.env.HOME .. "/capability",
  retry_ms = 50,
}))
assert(nvim.fn.writefile({}, nvim.env.HOME .. "/started-" .. nvim.uv.os_getpid()) == 0)
nvim.wait(60000, function()
  return false
end)
assert(transport:dispose())
assert(controller:dispose())
