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

local function controlled(copy, opener)
  local dispose = require("louiselm.ui.bug_report").open(nil, copy, opener)
  MiniTest.finally(dispose)
  return dispose
end

local function mapping(lhs)
  for _, map in ipairs(api.nvim_buf_get_keymap(0, "n")) do
    if map.lhs == lhs then
      return assert(map.callback)
    end
  end
  error("missing " .. lhs)
end

local function private_diagnostics(value)
  local history = api.nvim_exec2("messages", { output = true }).output
  for _, text in ipairs({ history, nvim.wo.winbar, nvim.v.errmsg, nvim.v.warningmsg, nvim.v.statusmsg }) do
    assert(not text:find(value, 1, true), "diagnostic exposed an answer")
  end
  for _, kind in ipairs({ ":", "/", "=", "@", ">" }) do
    for i = 1, nvim.fn.histnr(kind) do
      assert(not nvim.fn.histget(kind, i):find(value, 1, true), "history exposed an answer")
    end
  end
end

T["y writes the exact review to the test clipboard in character mode"] = function()
  local launches = 0
  controlled(nil, function()
    launches = launches + 1
    return {}
  end)
  local report = { "  **menu**", "", "\t字 é  " }
  api.nvim_buf_set_lines(0, 0, -1, false, report)
  key("<CR>")
  assert(label("footer"):find("y Copy only"))
  key("y")
  eq(nvim.fn.getreg("+"), table.concat(report, "\n"))
  eq(nvim.fn.getregtype("+"), "v")
  assert(nvim.wo.winbar:find("copied"))
  key("<Esc>")
  api.nvim_buf_set_lines(0, -1, -1, false, { "" })
  key("<CR>y")
  eq(nvim.fn.getreg("+"), table.concat(report, "\n") .. "\n")
  eq(launches, 0)
end

T["y refuses a pasted secret, keeps it editable and checks the correction"] = function()
  local calls = {}
  controlled(function(text)
    calls[#calls + 1] = text
    return 0
  end)
  local value = "invented-cobalt-72"
  local report = { "Initial", "middle", "final", "token=" .. value }
  api.nvim_buf_set_lines(0, 0, -1, false, report)
  key("<CR>y")
  eq(calls, {})
  assert(nvim.wo.winbar:find("Line 4") and nvim.wo.winbar:find("private"))
  private_diagnostics(value)
  key("<Esc>")
  eq(lines(), report)
  eq(api.nvim_win_get_cursor(0)[1], 4)
  report[4] = "corrected"
  api.nvim_buf_set_lines(0, 3, 4, false, { report[4] })
  eq(calls, {})
  key("<CR>y")
  eq(calls, { table.concat(report, "\n") })
end

T["failed clipboard requests leave the review available and never echo payloads"] = function()
  local calls = 0
  controlled(function(text)
    calls = calls + 1
    if calls == 1 then
      return nil
    elseif calls == 2 then
      return 1
    elseif calls == 3 then
      error(text)
    end
    return 0
  end)
  api.nvim_buf_set_lines(0, 1, 2, false, { "invented-poppy-14" })
  key("<CR>")
  for _, reason in ipairs({ "unavailable", "failed", "failed" }) do
    key("y")
    assert(nvim.wo.winbar:find(reason) and not nvim.wo.winbar:find("paste"))
    private_diagnostics("invented-poppy-14")
    eq(nvim.bo.modifiable, false)
  end
  key("y")
  assert(nvim.wo.winbar:find("copied"))
  eq(calls, 4)
end

T["oversize, changed, old, cancelled, repeated and disposed reviews cannot copy"] = function()
  local calls = 0
  local dispose = controlled(function()
    calls = calls + 1
    return 0
  end)
  api.nvim_buf_set_lines(0, 0, -1, false, { string.rep("x", 65537) })
  key("<CR>y")
  assert(nvim.wo.winbar:find("64 KiB"))
  local stale = mapping("y")
  key("<Esc>")
  api.nvim_buf_set_lines(0, 0, -1, false, { "changed" })
  key("<CR>")
  stale()
  nvim.bo.modifiable = true
  api.nvim_buf_set_lines(0, 0, -1, false, { "not reviewed" })
  nvim.bo.modifiable = false
  key("y")
  assert(nvim.wo.winbar:find("changed"))
  key("<Esc><CR>")
  local retired = mapping("y")
  dispose()
  retired()
  eq(calls, 0)
  local prior = nvim.fn.getreg("+")
  draft()
  key("<CR>")
  local previous = mapping("y")
  nvim.cmd("LouiselmBugReport")
  key("<CR>")
  previous()
  local cancelled = mapping("y")
  key("q")
  cancelled()
  eq(nvim.fn.getreg("+"), prior)
end

local form = "https://github.com/euri10/louiselm/issues/new?template=bug_report.yml"

T["Enter copies exactly once before opening only the empty form, y just copies"] = function()
  assert(nvim.fn.filereadable(".github/ISSUE_TEMPLATE/bug_report.yml") == 1)
  local calls = {}
  controlled(function(...)
    calls[#calls + 1] = { "copy", ... }
    return 0
  end, function(...)
    calls[#calls + 1] = { "open", ... }
    return {}
  end)
  key("iMy café & #tag<CR> ?x=1  <Esc><CR>")
  local report = table.concat(lines(), "\n")
  assert(label("footer"):find("Enter Copy report and open GitHub"))
  assert(label("footer"):find("y Copy only") and label("footer"):find("Esc Edit"))
  assert(nvim.wo.winbar:find("public") and nvim.wo.winbar:find("title"))
  eq(calls, {})
  key("y")
  eq(calls, { { "copy", report } })
  key("<CR>")
  eq(calls, { { "copy", report }, { "copy", report }, { "open", form } })
  assert(nvim.wo.winbar:find("Paste") and nvim.wo.winbar:find("Create"))
  private_diagnostics("My café")
  key("<Esc>q")
  eq(#calls, 3)
end

T["Enter and y share the guard, correction needs a new review, cancelled keys expire"] = function()
  local copies, launches = {}, 0
  controlled(function(text)
    copies[#copies + 1] = text
    return 0
  end, function()
    launches = launches + 1
    return {}
  end)
  local bare = "sk-" .. ("example9"):rep(3)
  local messages = api.nvim_exec2("messages", { output = true }).output
  for _, invalid in ipairs({ "password=invented-berry42", bare, "a\0b", string.rep("a", 65537) }) do
    api.nvim_buf_set_lines(0, 0, -1, false, { "steps", invalid })
    key("<CR><CR>y")
    assert(nvim.wo.winbar:find("Line 2") or nvim.wo.winbar:find("64 KiB"))
    assert(not nvim.wo.winbar:find("LouiselmBugReport"))
    eq(api.nvim_exec2("messages", { output = true }).output, messages)
    private_diagnostics("invented-berry42")
    private_diagnostics(bare)
    key("<Esc>")
    eq(lines()[2], invalid)
  end
  api.nvim_buf_set_lines(0, 1, 2, false, { "revised" })
  key("<CR>")
  local prior = mapping("<CR>")
  key("<Esc>A again<Esc><CR>")
  prior()
  eq({ copies, launches }, { {}, 0 })
  key("<CR>")
  eq({ copies, launches }, { { "steps\nrevised again" }, 1 })
  local retired = mapping("<CR>")
  key("q")
  retired()
  eq({ #copies, launches }, { 1, 1 })
end

T["Enter stops on unavailable, refused and throwing clipboard providers"] = function()
  local copies, launches = 0, 0
  controlled(function(text)
    copies = copies + 1
    if copies == 1 then
      return nil
    elseif copies == 2 then
      return 1
    end
    error(text)
  end, function()
    launches = launches + 1
    return {}
  end)
  key("iSecretless sample<Esc><CR>")
  for _, reason in ipairs({ "unavailable", "failed", "failed" }) do
    key("<CR>")
    assert(nvim.wo.winbar:find(reason) and not nvim.wo.winbar:lower():find("paste"))
    private_diagnostics("Secretless sample")
  end
  eq({ copies, launches }, { 3, 0 })
end

T["narrow reviews show the line, controls and sharing consequences after resizing"] = function()
  local columns = nvim.o.columns
  MiniTest.finally(function()
    nvim.o.columns = columns
  end)
  controlled(function()
    return 0
  end, function()
    return {}
  end)
  local function narrow()
    nvim.o.columns = 44
    api.nvim_exec_autocmds("VimResized", {})
    local width = api.nvim_win_get_width(0)
    assert(nvim.fn.strdisplaywidth(label("footer")) <= width and label("footer"):find("Esc Edit"))
    return api.nvim_eval_statusline(
      nvim.wo.winbar,
      { winid = api.nvim_get_current_win(), use_winbar = true, maxwidth = width }
    ).str
  end
  api.nvim_buf_set_lines(0, 7, 8, false, { "password=invented-berry42" })
  key("<CR><CR>")
  assert(narrow():find("Line 8"))
  key("<Esc>")
  nvim.o.columns = columns
  api.nvim_exec_autocmds("VimResized", {})
  api.nvim_buf_set_lines(0, 7, 8, false, { "Nothing opens." })
  key("<CR><CR>")
  local message = narrow()
  assert(message:find("Paste") and message:find("Create") and message:lower():find("copied"))
end

T["launch refusal and exception explain manual recovery with no retry or leaked error"] = function()
  local copies, launches = 0, 0
  controlled(function()
    copies = copies + 1
    return 0
  end, function()
    launches = launches + 1
    if launches == 1 then
      return nil, "invented-launch-path"
    end
    error("invented-launch-path")
  end)
  key("iTry Tab<Esc><CR>")
  for count = 1, 2 do
    key("<CR>")
    assert(nvim.wo.winbar:find("copied") and nvim.wo.winbar:find("open"))
    assert(api.nvim_exec2("messages", { output = true }).output:find(form, 1, true))
    private_diagnostics("invented-launch-path")
    eq({ copies, launches }, { count, count })
    eq(lines()[2], "Try Tab")
  end
  key("<Esc>")
  assert(nvim.bo.modifiable)
end

T["a clipboard callback cannot re-enter or open a retired or changed review"] = function()
  for _, action in ipairs({ "again", "edit", "dispose" }) do
    local copies, launches = 0, 0
    local dispose
    dispose = controlled(function()
      copies = copies + 1
      if copies == 1 then
        if action == "again" then
          mapping("<CR>")()
        elseif action == "edit" then
          nvim.bo.modifiable = true
          api.nvim_buf_set_lines(0, 0, -1, false, { "new draft" })
          nvim.bo.modifiable = false
        else
          dispose()
        end
      end
      return 0
    end, function()
      launches = launches + 1
      return {}
    end)
    key("<CR><CR>")
    eq({ copies, launches }, { 1, action == "again" and 1 or 0 })
    dispose()
  end
end

return T
