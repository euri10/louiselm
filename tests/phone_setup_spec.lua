local MiniTest = require("mini.test")
local T = MiniTest.new_set()
---@diagnostic disable-next-line: undefined-global -- Neovim runtime
local n = vim
local api = n.api

local function open()
  local dir = n.fn.tempname()
  assert(n.fn.mkdir(dir, "p", 448) == 1)
  local cmd = require("louiselm.capture.command")
  local previous = api.nvim_get_current_win()
  MiniTest.finally(function()
    if api.nvim_get_current_win() ~= previous then
      api.nvim_set_current_win(previous)
    end
    cmd.configure()
    cmd.register()
    n.fn.delete(dir, "rf")
  end)
  assert(cmd.configure({
    agents = { codex = {} },
    capture = { service = { "python3", "tests/fixtures/setup_phone.py", dir } },
  }))
  assert(cmd.register())
  n.cmd("LouiselmPhone")
  return dir
end

local function press(keys)
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function see(label)
  assert(
    n.wait(4000, function()
      return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find(label, 1, true) ~= nil
    end),
    label
  )
end

local function begin(mode)
  local dir = open()
  see("Pocket")
  press("j<CR>")
  see("Review choices")
  press("jjj<CR>")
  see("Start approval now")
  if mode then
    n.fn.writefile({}, dir .. "/" .. mode)
  end
  press("s")
  return dir
end

local function compare()
  local dir = begin()
  see("Compare codes")
  return dir
end

T["exact approval, verified disable, and forget"] = function()
  local dir = compare()
  assert(not n.bo.swapfile and not n.bo.modifiable)
  assert(not table.concat(api.nvim_buf_get_lines(0, 0, -1, false)):find("0471"))
  press("<CR>")
  assert(n.fn.filereadable(dir .. "/grant") == 0)
  press("approve<CR>")
  see("Ready")
  press("<CR>")
  see("Pocket")
  press("j<CR>")
  see("Turn off Session access")
  press("<CR>off<CR>")
  see("Session access is off")
  assert(n.fn.filereadable(dir .. "/grant") == 0)
  press("<Esc>")
  see("Pocket")
  press("j<CR>")
  see("Review choices")
  press("jjjj<CR>forget<CR>")
  see("Phone forgotten")
  assert(n.fn.filereadable(dir .. "/forgotten") == 1)
end

T["focus loss wipes a comparison, never approves"] = function()
  local dir = compare()
  local buf = api.nvim_get_current_buf()
  press("approve")
  api.nvim_exec_autocmds("FocusLost", {})
  assert(n.wait(2000, function()
    return not api.nvim_buf_is_valid(buf)
  end))
  assert(n.fn.filereadable(dir .. "/grant") == 0)
end

T["refusal ends only this offer"] = function()
  local dir = compare()
  press("refuse<CR>")
  see("Approval refused")
  assert(n.fn.filereadable(dir .. "/grant") == 0)
end

T["QR lives only in the private view"] = function()
  open()
  see("Pocket")
  press("<CR>")
  see("Scan QR code")
  local buf = api.nvim_get_current_buf()
  assert(not n.bo.swapfile and n.bo.bufhidden == "wipe")
  assert(not table.concat(api.nvim_buf_get_lines(buf, 0, -1, false)):find("█"))
  press("<Esc>")
  assert(n.wait(2000, function()
    return not api.nvim_buf_is_valid(buf)
  end))
end
T["Esc cancels and late callbacks cannot restore the window"] = function()
  local dir = begin("waiting")
  see("Waiting for both")
  local buf = api.nvim_get_current_buf()
  press("<Esc>")
  assert(n.wait(3000, function()
    return not api.nvim_buf_is_valid(buf) and n.tbl_contains(n.fn.readfile(dir .. "/calls"), "cancel")
  end))
  assert(not n.tbl_contains(n.fn.readfile(dir .. "/calls"), "approve"))
end

T["expired and foreign offers cannot be approved"] = function()
  for mode, label in pairs({ expired = "Time is up", foreign = "Approval not confirmed" }) do
    local dir = begin(mode)
    see(label)
    press("approve<CR>")
    assert(not n.tbl_contains(n.fn.readfile(dir .. "/calls"), "approve"))
    local buf = api.nvim_get_current_buf()
    press("<Esc>")
    assert(n.wait(2000, function()
      return not api.nvim_buf_is_valid(buf)
    end))
  end
end

T["lost approval reply inspects the exact grant without a retry"] = function()
  local dir = begin("lost")
  see("Compare codes")
  press("approv<CR>")
  assert(not table.concat(api.nvim_buf_get_lines(0, 0, -1, false)):find("› approv"))
  press("approve<CR>")
  see("Ready")
  local calls = n.fn.readfile(dir .. "/calls")
  assert(calls[#calls] == "inspect-grant" and n.fn.count(calls, "approve") == 1)
end

return T
