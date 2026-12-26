local MiniTest = require("mini.test")
local T = MiniTest.new_set()
---@diagnostic disable-next-line: undefined-global -- Neovim runtime
local n = vim

local function exercise(kind, signal)
  local dir = n.fn.tempname()
  assert(n.fn.mkdir(dir, "p", 448) == 1)
  MiniTest.finally(function()
    n.fn.delete(dir, "rf")
  end)
  local result = n.system({
    n.v.progpath,
    "--headless",
    "--noplugin",
    "-u",
    "tests/minimal_init.lua",
    "-i",
    dir .. "/main.shada",
    "-c",
    "luafile tests/fixtures/phone_privacy.lua",
    "-c",
    "cquit",
  }, {
    cwd = n.fn.getcwd(),
    env = {
      LOUISELM_SETUP_TEST = dir,
      LOUISELM_SETUP_QR = kind == "QR" and "1" or "0",
      LOUISELM_SETUP_SIGNAL = signal and "1" or "0",
      XDG_STATE_HOME = dir,
      XDG_DATA_HOME = dir,
      XDG_CACHE_HOME = dir,
      XDG_CONFIG_HOME = dir,
      NVIM_LOG_FILE = dir .. "/editor.log",
      TMPDIR = dir,
    },
    timeout = 30000,
  }):wait()
  local function check(raw, source)
    assert(not raw:find("█▀▀▀█", 1, true) and not raw:gsub("%s", ""):find("04713926", 1, true), source)
  end
  check(result.stdout, "stdout")
  check(result.stderr, "stderr")
  if signal then
    assert(result.code ~= 0 and result.stderr:find("SIGTERM", 1, true))
    assert(n.fn.readfile(dir .. "/armed")[1] == "visible")
  else
    assert(result.code == 0 and result.signal == 0, result.stderr)
    assert(n.fn.readfile(dir .. "/left")[1] == "clean")
    assert(table.concat(n.fn.readfile(dir .. "/main.shada", "b")):find("shada control", 1, true))
  end
  for path, kind_of_file in n.fs.dir(dir, { depth = 10 }) do
    if kind_of_file == "file" then
      check(table.concat(n.fn.readfile(dir .. "/" .. path, "b"), "\n"), path)
    end
  end
end

for _, kind in ipairs({ "QR", "comparison" }) do
  T[kind .. " stays on screen only, including editor exit"] = function()
    exercise(kind, false)
  end
  T[kind .. " stays out of fatal signal output and recovery files"] = function()
    exercise(kind, true)
  end
end

return T
