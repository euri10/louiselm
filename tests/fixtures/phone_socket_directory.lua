local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

---Keep Unix socket paths within sun_path even when TMPDIR alone exceeds it.
---@return string directory Private to this case, removed even on failure.
return function()
  local directory = assert(nvim.uv.fs_mkdtemp("/tmp/louiselm-phone-XXXXXX"))
  MiniTest.finally(function()
    assert(nvim.fn.delete(directory, "rf") == 0)
  end)
  return directory
end
