local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local Config = require("louiselm.config")
local Schema = require("louiselm.schema")
local PhoneControl = require("louiselm.phone_control")

local previous_state
local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      previous_state = nvim.env.LOUISELM_CAPTURE_STATE_DIR
      nvim.env.LOUISELM_CAPTURE_STATE_DIR = nvim.fn.tempname()
    end,
    post_case = function()
      nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous_state
    end,
  },
})

T["ordinary setup observes Sessions without granting phone authority"] = function()
  MiniTest.expect.equality(Config.enabled({}, "phone_control"), false)
  MiniTest.expect.equality(Config.enabled({ phone_control = {} }, "phone_control"), false)
  MiniTest.expect.equality(Config.schema.fields.phone_control.fields.enabled.default, false)
  MiniTest.expect.equality(Schema.validate(Config.schema, { phone_control = {} }), {})
  local owner = assert(PhoneControl.start({}))
  MiniTest.finally(function()
    owner:dispose()
  end)
  MiniTest.expect.equality(owner.controller.controller_id, nil)
  MiniTest.expect.equality(PhoneControl.start(nil), nil)
  MiniTest.expect.equality(Schema.validate(Config.schema, { phone_control = { enabled = true } }), {})
  MiniTest.expect.equality(Config.enabled({ phone_control = { enabled = true } }, "phone_control"), true)
end

T["capture-enabled setup still observes Sessions with actions off"] = function()
  local owner = assert(PhoneControl.start({ capture = { enabled = true } }))
  MiniTest.finally(function()
    owner:dispose()
  end)
  local reader = assert(PhoneControl.start({ capture = { enabled = true }, phone_control = { enabled = false } }))
  MiniTest.finally(function()
    reader:dispose()
  end)
  MiniTest.expect.equality(reader.controller.registration, nil)
end

T["repeated owners dispose safely while the service is unavailable"] = function()
  for _ = 1, 3 do
    local owner = assert(PhoneControl.start({ phone_control = { enabled = true } }))
    owner:dispose()
    owner:dispose()
  end
end

T["the channel follows the capture state directory override"] = function()
  local previous = nvim.env.LOUISELM_CAPTURE_STATE_DIR
  local directory = nvim.fn.tempname()
  nvim.env.LOUISELM_CAPTURE_STATE_DIR = directory
  local owner = assert(PhoneControl.start({ phone_control = { enabled = true } }))
  MiniTest.finally(function()
    owner:dispose()
    nvim.env.LOUISELM_CAPTURE_STATE_DIR = previous
  end)
  MiniTest.expect.equality(owner.transport.socket_path, directory .. "/louiselm/workflow/phone-control.sock")
end

return T
