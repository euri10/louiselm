local MiniTest = require("mini.test")
local Command = require("louiselm.ui.chat.command")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local api = nvim.api
local eq = MiniTest.expect.equality
local T = MiniTest.new_set()

local function key(keys)
  api.nvim_feedkeys(nvim.keycode(keys), "mx", false)
end

local function lines()
  return api.nvim_buf_get_lines(0, 0, -1, false)
end

local function label(field)
  local parts = {}
  for _, chunk in ipairs(api.nvim_win_get_config(0)[field]) do
    parts[#parts + 1] = chunk[1]
  end
  return table.concat(parts)
end

local function draft()
  MiniTest.finally(Command.register)
  nvim.cmd("LouiselmBugReport")
  return api.nvim_get_current_buf()
end

T["edit and review the same literal Markdown, including long answers"] = function()
  local buf = draft()
  local version = nvim.version()
  eq(lines(), {
    "## Steps",
    "",
    "",
    "## Expected result",
    "",
    "",
    "## Actual result",
    "",
    "",
    "- LouiseLM " .. require("louiselm.version").version,
    ("- Neovim %d.%d.%d"):format(version.major, version.minor, version.patch),
  })
  assert(label("title"):find("1/2") and label("footer"):find("Enter Review") and label("footer"):find("q Cancel"))
  assert(nvim.wo.winbar:find("public"))
  eq(nvim.bo.buftype, "nofile")
  eq(nvim.bo.bufhidden, "wipe")
  eq({ nvim.bo.buflisted, nvim.bo.swapfile, nvim.bo.undofile, nvim.bo.modeline }, { false, false, false, false })
  eq(nvim.fn.swapname(buf), "")
  local clip = nvim.fn.getreg("+")
  key("iOpen the menu<CR>Choose café<Esc>")
  eq(lines()[2], "Open the menu")
  eq(lines()[3], "Choose café")
  local long = string.rep(" **字** [a](b)  ", 60)
  api.nvim_buf_set_lines(buf, 8, 9, false, { long, "  final line  " })
  local before = lines()
  local cursor = api.nvim_win_get_cursor(0)
  key("<CR>")
  assert(label("title"):find("2/2") and label("footer"):find("Esc Edit"))
  eq(nvim.bo.modifiable, false)
  eq({ nvim.wo.wrap, nvim.wo.foldenable, nvim.wo.conceallevel }, { true, false, 0 })
  eq(lines(), before)
  key("<Esc>")
  eq(nvim.bo.modifiable, true)
  eq(api.nvim_win_get_cursor(0), cursor)
  eq(lines(), before)
  key("A again<Esc><CR>")
  eq(lines()[3], "Choose café again")
  eq(nvim.fn.getreg("+"), clip)
end

T["repeat, resize, cancel and window close wipe only the owned draft"] = function()
  local columns, height = nvim.o.columns, nvim.o.lines
  MiniTest.finally(function()
    nvim.o.columns, nvim.o.lines = columns, height
  end)
  local count = #api.nvim_list_wins()
  local handlers = #api.nvim_get_autocmds({ event = "VimResized" })
  local first = draft()
  key("iA private example<Esc><CR>")
  nvim.o.columns, nvim.o.lines = 44, 13
  api.nvim_exec_autocmds("VimResized", {})
  assert(api.nvim_win_get_width(0) <= 42 and api.nvim_win_get_height(0) <= 11)
  assert(label("title"):find("2/2"))
  eq(lines()[2], "A private example")
  nvim.cmd("LouiselmBugReport")
  assert(not api.nvim_buf_is_valid(first))
  eq(lines()[2], "")
  local second = api.nvim_get_current_buf()
  key("q")
  assert(not api.nvim_buf_is_valid(second))
  nvim.cmd("LouiselmBugReport")
  local last = api.nvim_get_current_buf()
  api.nvim_win_close(0, true)
  assert(not api.nvim_buf_is_valid(last))
  eq(#api.nvim_list_wins(), count)
  eq(#api.nvim_get_autocmds({ event = "VimResized" }), handlers)
end

return T
