local Report = require("louiselm.bug_report")
local Release = require("louiselm.version")
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local api = nvim.api
local M = {}

local function clipboard(text)
  if nvim.fn.has("clipboard") ~= 1 then
    return nil
  end
  return nvim.fn.setreg("+", text, "v")
end

local warnings = {
  private = "may contain private data",
  invalid = "has a control character",
  empty = "needs text",
  size = "exceeds 64 KiB",
}

---@class louiselm.ui.BugReview
---@field cursor integer[]
---@field tick integer
---@field note? string
---@field copying? boolean

local function layout()
  local width = math.max(1, math.min(80, nvim.o.columns - 4))
  local height = math.max(1, math.min(18, nvim.o.lines - 5))
  return {
    relative = "editor",
    row = math.floor((nvim.o.lines - height - 2) / 2),
    col = math.floor((nvim.o.columns - width - 2) / 2),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
  }
end

---Open a local draft. Closing the window discards it without saving.
---@param action? string Only a recognized command is included.
---@param copy? fun(text: string): integer? Clipboard write. Zero means success, nil means unavailable.
---@return fun() dispose Close the draft if it is still open.
function M.open(action, copy)
  local buf = api.nvim_create_buf(false, true)
  local options = nvim.bo[buf]
  options.bufhidden = "wipe"
  options.undofile = false
  options.formatoptions = ""
  options.textwidth = 0
  options.wrapmargin = 0
  api.nvim_buf_set_lines(buf, 0, -1, false, Report.draft(Release.version, nvim.version(), action))
  local win = api.nvim_open_win(buf, true, layout())
  local view = nvim.wo[win]
  view.winfixbuf = true
  view.wrap = true
  view.smoothscroll = true
  view.foldenable = false
  view.conceallevel = 0
  view.list = false
  -- Keep Markdown literal, even with a concealing Markdown filetype plugin.
  nvim.fn.matchadd("Title", "^## .*", 10, -1, { window = win })
  api.nvim_win_set_cursor(win, { 2, 0 })

  local review ---@type louiselm.ui.BugReview?
  local function draw(typing)
    local box = layout()
    box.title = { { " Bug report ", "Title" }, { review and " 2/2  Review " or " 1/2  Edit ", "IncSearch" } }
    if review then
      box.footer = {
        { " y ", "Special" },
        { "Copy only  " },
        { "Esc ", "Special" },
        { "Edit  " },
        { "q ", "Special" },
        { "Cancel " },
      }
    elseif typing then
      box.footer = { { " Enter ", "Special" }, { "New line  " }, { "Esc ", "Special" }, { "Finish typing " } }
    else
      box.footer = {
        { " i ", "Special" },
        { "Type  " },
        { "Enter ", "Special" },
        { "Review  " },
        { "q ", "Special" },
        { "Cancel " },
      }
    end
    api.nvim_win_set_config(win, box)
    view.winbar = review and review.note
      or box.width >= 65 and " GitHub issues are public. Leave out secrets, paths and logs."
      or " GitHub is public. No secrets or logs."
  end

  local function current(snapshot)
    return review == snapshot and api.nvim_get_current_win() == win and api.nvim_get_current_buf() == buf
  end

  ---@param snapshot louiselm.ui.BugReview
  local function share(snapshot)
    if not current(snapshot) or snapshot.copying then
      return
    end
    local function note(message)
      snapshot.note = " " .. message
      view.winbar = snapshot.note
    end
    if options.modifiable or api.nvim_buf_get_changedtick(buf) ~= snapshot.tick then
      note("Draft changed. Esc to review again.")
      return
    end
    -- Check the byte count before pulling a potentially huge paste into Lua.
    local bytes = api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf))
    if bytes > Report.MAX_BYTES + 1 then
      note("Over 64 KiB. Esc to shorten it.")
      return
    end
    local text, problem = Report.check(api.nvim_buf_get_lines(buf, 0, -1, false))
    if problem then
      snapshot.cursor = { problem.line, 0 }
      api.nvim_win_set_cursor(win, snapshot.cursor)
      note(("Line %d %s. Esc to edit."):format(problem.line, warnings[problem.reason]))
      return
    end
    snapshot.copying = true
    local ok, result = pcall(copy or clipboard, text)
    snapshot.copying = false
    if not current(snapshot) then
      return
    end
    if not ok or result ~= 0 then
      note(ok and result == nil and "Clipboard unavailable. Esc to edit." or "Copy failed. Check your clipboard.")
      return
    end
    note("Report copied. Check before sharing.")
  end

  local function close()
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end
  local keys = { buffer = buf, silent = true, nowait = true }
  nvim.keymap.set("n", "q", close, keys)
  nvim.keymap.set("n", "<CR>", function()
    if not review then
      local snapshot = { cursor = api.nvim_win_get_cursor(win), tick = api.nvim_buf_get_changedtick(buf) }
      review = snapshot
      options.modifiable = false
      api.nvim_win_set_cursor(win, { 1, 0 })
      nvim.keymap.set("n", "y", function()
        share(snapshot)
      end, keys)
      draw()
    end
  end, keys)
  nvim.keymap.set("n", "<Esc>", function()
    if review then
      nvim.keymap.del("n", "y", { buffer = buf })
      options.modifiable = true
      api.nvim_win_set_cursor(win, review.cursor)
      review = nil
      draw()
    end
  end, keys)
  api.nvim_create_autocmd({ "InsertEnter", "InsertLeave" }, {
    buffer = buf,
    callback = function(event)
      draw(event.event == "InsertEnter")
    end,
  })
  local resize = api.nvim_create_autocmd("VimResized", {
    callback = function()
      draw(api.nvim_get_mode().mode == "i")
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      api.nvim_del_autocmd(resize)
    end,
  })
  draw()
  return close
end

return M
