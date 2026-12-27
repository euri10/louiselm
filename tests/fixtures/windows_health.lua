---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
nvim.opt.runtimepath:append(nvim.fn.getcwd())
nvim.env.XDG_STATE_HOME = nvim.fn.tempname()
local plugin = require("louiselm")

local function check()
  nvim.cmd("checkhealth louiselm")
  assert(
    nvim.wait(5000, function()
      return nvim.bo.filetype == "checkhealth" and not nvim.bo.modifiable
    end),
    "health report did not finish"
  )
  local report = table.concat(nvim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(report:find("ERROR Native Windows is unsupported. Use WSL2", 1, true), report)
  assert(not report:find("Failed to run healthcheck", 1, true), report)
  assert(not report:find("sqlite3", 1, true), report)
  nvim.cmd("bwipeout!")
end

check()
local ok, failure = plugin.setup({})
assert(not ok and failure and failure.text:find("Use WSL2", 1, true))
-- Even with a registered configuration, no further probes should run.
assert(require("louiselm.health").configure({}, require("louiselm.config").schema))
check()
