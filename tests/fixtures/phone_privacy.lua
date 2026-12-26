-- Each run owns a real editor, its files and the in-memory clipboard from minimal_init.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime
local n = vim
local api, fn = n.api, n.fn
local dir = assert(n.env.LOUISELM_SETUP_TEST)
local qr = n.env.LOUISELM_SETUP_QR == "1"
local digits, blocks = "04713926", "█▀▀▀█"
local wanted = qr and blocks or "0471 3926"

local function clean(value, source)
  local text = type(value) == "string" and value or n.inspect(value)
  assert(not text:find(blocks, 1, true) and not text:gsub("%s", ""):find(digits, 1, true), source)
end

local function screen()
  n.cmd("redraw!")
  local cells = {}
  for row = 1, n.o.lines do
    for col = 1, n.o.columns do
      cells[#cells + 1] = fn.screenstring(row, col)
    end
  end
  return table.concat(cells)
end

local function audit()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) then
      clean(api.nvim_buf_get_name(buf), "buffer name")
      clean(api.nvim_buf_get_lines(buf, 0, -1, false), "buffer")
      clean(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true }), "extmarks")
      clean(fn.getbufvar(buf, ""), "buffer variables")
    end
  end
  for _, win in ipairs(api.nvim_list_wins()) do
    clean(fn.getwinvar(win, ""), "window variables")
  end
  clean(fn.gettabvar(fn.tabpagenr(), ""), "tab variables")
  clean(fn.eval("g:"), "global variables")
  clean(n.diagnostic.get(), "diagnostics")
  clean({ n.v.errmsg, n.v.statusmsg, n.v.warningmsg }, "status")
  clean(api.nvim_exec2("messages", { output = true }).output, "messages")
  for _, kind in ipairs({ ":", "/", "=", "@", ">" }) do
    for i = 1, fn.histnr(kind) do
      clean(fn.histget(kind, i), "history")
    end
  end
  for reg in ('"0123456789abcdefghijklmnopqrstuvwxyz-+*./:%#'):gmatch(".") do
    clean(fn.getreg(reg), "register " .. reg)
  end
  assert(fn.getreg("+") == "clipboard control" and fn.getreg("*") == "selection control")
end

n.env.XDG_STATE_HOME = dir
n.o.verbosefile, n.o.verbose = dir .. "/verbose.log", 15
n.o.undodir, n.o.directory, n.o.backupdir = dir, dir, dir
n.o.undofile, n.o.swapfile = true, true
fn.setreg("+", "clipboard control")
fn.setreg("*", "selection control")
-- Confirm the child really writes both kinds of file and exports history at shutdown.
n.cmd.edit(fn.fnameescape(dir .. "/control"))
api.nvim_buf_set_lines(0, 0, -1, false, { "undo control" })
n.cmd.write()
n.cmd.preserve()
assert(fn.filereadable(fn.undofile(dir .. "/control")) == 1 and fn.filereadable(fn.swapname(0)) == 1)
fn.histadd(":", "shada control")
require("louiselm.capture.phone").register({ "python3", "tests/fixtures/setup_phone.py", dir }, { "fixture" })

local function press(keys)
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function see(label)
  assert(
    n.wait(5000, function()
      return table.concat(api.nvim_buf_get_lines(0, 0, -1, false)):find(label, 1, true) ~= nil
    end),
    label
  )
end

local endings = { "cancel", "close", "error", qr and "focus" or "expiry", "exit" }
if n.env.LOUISELM_SETUP_SIGNAL == "1" then
  endings = { "signal" }
end
for _, ending in ipairs(endings) do
  n.cmd("LouiselmPhone")
  see("Pocket")
  local buf = api.nvim_get_current_buf()
  if qr then
    press("<CR>")
    see("Scan QR code")
  else
    press("j<CR>")
    see("Review choices")
    press("jjj<CR>")
    see("Start approval now")
    if ending == "expiry" then
      fn.writefile({}, dir .. "/short")
    end
    press("s")
    see("Compare codes")
    if ending == "cancel" then
      press("approve1<CR>")
      assert(not n.tbl_contains(fn.readfile(dir .. "/calls"), "approve"))
      press(digits)
      clean(api.nvim_buf_get_lines(buf, 0, -1, false), "typed digits")
      press("<CR>")
      assert(fn.filereadable(dir .. "/grant") == 0)
    end
  end
  assert(screen():find(wanted, 1, true), "private display missing")
  assert(fn.swapname(buf) == "" and #fn.undotree().entries == 0)
  audit()
  if ending == "signal" then
    fn.writefile({ "visible" }, dir .. "/armed")
    assert(n.uv.kill(fn.getpid(), "sigterm") == 0)
    n.wait(2000)
    error("child survived SIGTERM")
  elseif ending == "exit" then
    api.nvim_create_autocmd("VimLeavePre", {
      once = true,
      callback = function()
        audit()
        clean(screen(), "exit screen")
        fn.writefile({ "clean" }, dir .. "/left")
      end,
    })
    n.cmd("qa!")
  elseif ending == "close" then
    api.nvim_win_close(0, true)
  elseif ending == "focus" then
    api.nvim_exec_autocmds("FocusLost", {})
  else
    if ending == "error" then
      fn.writefile({}, dir .. "/fault")
      see(qr and "Cannot reach the receiver" or "Approval not confirmed")
      fn.delete(dir .. "/fault")
    elseif ending == "expiry" then
      see("Time is up")
      fn.delete(dir .. "/short")
    end
    if ending ~= "cancel" then
      clean(screen(), "retired page")
      audit()
    end
    press("<Esc>")
  end
  assert(n.wait(2000, function()
    return not api.nvim_buf_is_valid(buf)
  end))
  clean(screen(), "closed view")
  audit()
end
