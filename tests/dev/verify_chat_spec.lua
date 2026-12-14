local MiniTest = require("mini.test")
local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- Neovim injects vim.
local nvim = vim
local scripts = "skills/louiselm-verify-chat/scripts/"

local function private_home()
  local home = nvim.fn.tempname()
  nvim.fn.mkdir(home, "p", 448)
  MiniTest.finally(function()
    nvim.fn.delete(home, "rf")
  end)
  return home
end

local function verify(home, receipt)
  return nvim
    .system({
      nvim.v.progpath,
      "--headless",
      "--noplugin",
      "-u",
      "NONE",
      "-l",
      scripts .. "first-chat.lua",
    }, {
      cwd = nvim.fn.getcwd(),
      clear_env = true,
      env = {
        PATH = nvim.env.PATH,
        HOME = home,
        XDG_STATE_HOME = home .. "/state",
        LOUISELM_VERIFY_EVIDENCE = receipt,
      },
      text = true,
    })
    :wait(35000)
end

T["first chat exits cleanly and retains the visible reply receipt"] = function()
  local home = private_home()
  local receipt = home .. "/evidence.json"
  local result = verify(home, receipt)
  assert(result.code == 0, result.stderr)
  local evidence = nvim.json.decode(nvim.fn.readfile(receipt)[1])
  MiniTest.expect.equality(evidence.turn, 1)
  MiniTest.expect.equality(evidence.reply_visible, true)
end

local function refuse_disposal()
  local home = private_home()
  local first = verify(home, home .. "/first.json")
  assert(first.code == 0, first.stderr)
  -- Refuse only the final queue update, after the mock has answered.
  local trigger = nvim
    .system({
      "sqlite3",
      home .. "/state/louiselm/queues/queues.sqlite3",
      [[CREATE TRIGGER reject_dispose BEFORE UPDATE ON queues
      WHEN NEW.payload LIKE '%"disposed":true%'
      BEGIN SELECT RAISE(ABORT, 'disposal refused'); END;]],
    }, { cwd = home, env = { HOME = home }, text = true })
    :wait()
  assert(trigger.code == 0, trigger.stderr)
  return home
end

T["a failed queue disposal fails verification but retains the receipt"] = function()
  local home = refuse_disposal()
  local receipt = home .. "/evidence.json"
  local result = verify(home, receipt)
  assert(result.code ~= 0)
  local errors = result.stderr or ""
  assert(errors:match("cleanup failed:.-queue storage outcome is uncertain"), errors)
  MiniTest.expect.equality(nvim.json.decode(nvim.fn.readfile(receipt)[1]).reply_visible, true)
end

T["a receipt write error and failed queue disposal are both reported"] = function()
  local home = refuse_disposal()
  local result = verify(home, home .. "/missing/receipt.json")
  assert(result.code ~= 0)
  local errors = result.stderr or ""
  assert(errors:match("E482:.-cleanup failed:.-queue storage outcome is uncertain"), errors)
  assert(not errors:find("mock Agent exit was not confirmed", 1, true), errors)
end

local dispose = dofile(scripts .. "cleanup.lua")

T["a scheduled disposal failure is reported even after a successful start"] = function()
  local ok, err = pcall(dispose, function(done)
    nvim.schedule(function()
      done(false, "queue fence failed")
    end)
    return true
  end, 1000)
  assert(not ok and tostring(err):find("queue fence failed", 1, true), tostring(err))
end

T["immediate failure still waits for outstanding disposal"] = function()
  local settled = false
  local ok, err = pcall(dispose, function(done)
    nvim.schedule(function()
      settled = true
      done(false, "close failed")
    end)
    return false, "close failed"
  end, 1000)
  assert(settled)
  assert(not ok and tostring(err):find("close failed", 1, true), tostring(err))
end

T["missing disposal callback times out"] = function()
  local ok, err = pcall(dispose, function()
    return true
  end, 20)
  assert(not ok and tostring(err):find("Session disposal timed out", 1, true), tostring(err))
end

return T
