local Report = require("louiselm.bug_report")
local Release = require("louiselm.version")
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local api = nvim.api
local M = {}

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
---@return fun() dispose Close the draft if it is still open.
function M.open(action)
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

  local cursor ---@type integer[]? Saved for the return from review.
  local function draw(typing)
    local box = layout()
    box.title = { { " Bug report ", "Title" }, { cursor and " 2/2  Review " or " 1/2  Edit ", "IncSearch" } }
    if cursor then
      box.footer = { { " Esc ", "Special" }, { "Edit  " }, { "q ", "Special" }, { "Cancel " } }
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
    view.winbar = box.width >= 65 and " GitHub issues are public. Leave out secrets, paths and logs."
      or " GitHub is public. No secrets or logs."
  end

  local function close()
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end
  local keys = { buffer = buf, silent = true, nowait = true }
  nvim.keymap.set("n", "q", close, keys)
  nvim.keymap.set("n", "<CR>", function()
    if not cursor then
      cursor = api.nvim_win_get_cursor(win)
      options.modifiable = false
      api.nvim_win_set_cursor(win, { 1, 0 })
      draw()
    end
  end, keys)
  nvim.keymap.set("n", "<Esc>", function()
    if cursor then
      options.modifiable = true
      api.nvim_win_set_cursor(win, cursor)
      cursor = nil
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
