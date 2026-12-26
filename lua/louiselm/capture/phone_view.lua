---@diagnostic disable-next-line: undefined-global -- Neovim runtime
local n = vim
local api = n.api
local M = {}

---@class louiselm.capture.PhonePage
---@field title string
---@field step? integer
---@field note? string
---@field rows? string[]
---@field choices? string[]
---@field footer? string Next step. Words between backticks are keys or text to type.
---@field hint? string Same markup as footer.
---@field secret? string[] Rendered only as virtual text.
---@field enter? fun(index:integer, text:string)
---@field back? fun()
---@field start? fun()
---@field toggle? fun(index:integer)
---@field typing? boolean
---@field index? integer Row selected first when this page replaces a different one.
---@field fit? boolean Refuse to draw in a window too small to show every row.

---Open an owned, non-editable setup float. Loss of focus retires it immediately.
---@param disposed fun() Invalidate pending work when the view is lost.
---@return fun(page:louiselm.capture.PhonePage) draw Replaces all text and mappings' targets.
---@return fun() close
function M.open(disposed)
  local buf = api.nvim_create_buf(false, true)
  local ns = api.nvim_create_namespace("louiselm_phone")
  local width = math.min(88, n.o.columns - 4)
  local height = math.min(23, n.o.lines - 5)
  local function layout(w, h)
    return {
      relative = "editor",
      row = math.floor((n.o.lines - h - 2) / 2),
      col = math.floor((n.o.columns - w - 2) / 2),
      width = w,
      height = h,
      style = "minimal",
      border = "rounded",
    }
  end
  for name, colors in pairs({
    Panel = { fg = "#D8E2ED", bg = "#171E29" },
    Edge = { fg = "#85A8CF", bg = "#171E29" },
    Pick = { fg = "#FFFFFF", bg = "#28405A", bold = true },
    Heading = { fg = "#FFFFFF", bold = true },
    Accent = { fg = "#9CCAFF", bold = true },
    Key = { fg = "#FFD166", bold = true },
    Step = { fg = "#FFFFFF", bg = "#28405A", bold = true },
    Code = { fg = "#FFFFFF", bg = "#253448", bold = true },
    QR = { fg = "#000000", bg = "#FFFFFF" },
  }) do
    api.nvim_set_hl(0, "LouiselmPhone" .. name, colors)
  end
  local win = api.nvim_open_win(buf, true, layout(width, height))
  n.bo[buf].bufhidden = "wipe"
  n.bo[buf].swapfile = false
  n.bo[buf].undolevels = -1
  n.wo[win].wrap = true
  n.wo[win].list = false
  n.wo[win].winfixbuf = true
  n.wo[win].scrolloff = 0
  n.wo[win].sidescrolloff = 0
  n.wo[win].winhighlight = "Normal:LouiselmPhonePanel,FloatBorder:LouiselmPhoneEdge"
  local dead = false
  local page ---@type louiselm.capture.PhonePage
  local index, typed = 1, ""
  -- Persistent virtual text is readable through nvim_buf_get_extmarks, even on a scratch buffer.
  local private_rows = {}
  api.nvim_set_decoration_provider(ns, {
    on_win = function(_, window, buffer)
      return window == win and buffer == buf and not dead
    end,
    on_range = function(_, _, _, first, _, last, last_col)
      for row, mark in pairs(private_rows) do
        if row >= first and (row < last or (row == last and last_col > 0)) then
          api.nvim_buf_set_extmark(buf, ns, row, 0, mark)
        end
      end
    end,
  })
  local function close()
    if dead then
      return
    end
    dead = true
    private_rows, page = {}, { title = "" }
    api.nvim_set_decoration_provider(ns, {})
    disposed()
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
    if api.nvim_win_is_valid(win) and not api.nvim_win_get_config(win).external then
      n.schedule(function()
        if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
          api.nvim_win_close(win, true)
        end
      end)
    end
  end
  local group = api.nvim_create_augroup("LouiselmPhone" .. buf, { clear = true })
  api.nvim_create_autocmd(
    { "BufLeave", "BufHidden", "BufWipeout", "WinLeave" },
    { group = group, buffer = buf, callback = close }
  )
  api.nvim_create_autocmd({ "FocusLost", "VimResized", "ExitPre", "VimLeavePre", "VimSuspend" }, {
    group = group,
    callback = function(event)
      close()
      if event.event == "ExitPre" then
        n.cmd("redraw!")
      end
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      api.nvim_del_augroup_by_id(group)
    end,
  })
  local function paint()
    if dead then
      return
    end
    local secrets = page.secret or {}
    local qr = #secrets > 1
    local w = math.max(width, n.fn.strdisplaywidth(secrets[1] or "") + 2)
    local items = #(page.rows or {}) + #(page.choices or {})
    local h = math.max(height, #secrets + 8)
    if not qr then
      h = math.max(h, #secrets + items + 11)
      if not page.fit then
        h = math.min(h, n.o.lines - 3)
      end
    end
    if w > n.o.columns - 2 or h > n.o.lines - 3 then
      page = {
        title = qr and "Enlarge Neovim to show the full QR code" or "Enlarge Neovim to show every folder and Agent",
        note = "Then reopen :LouiselmPhone.",
      }
      secrets, w, h = {}, width, height
    end
    api.nvim_win_set_config(win, layout(w, h))
    local lines, marks, typeable = {}, {}, {}
    local function line(value, style)
      lines[#lines + 1] = "  " .. value
      if style then
        marks[#lines] = style
      end
    end
    local function instruction(value, style)
      local plain, at = "", 1
      for before, word, after in value:gmatch("([^`]*)`([^`]+)`()") do
        plain = plain .. before
        typeable[#typeable + 1] = { #lines, #plain + 2, #plain + 2 + #word }
        plain, at = plain .. word, after
      end
      line(plain .. value:sub(at), style)
    end
    local step = page.step
    line(
      "LouiseLM   /   Phone access"
        .. (step and string.rep(" ", math.max(1, w - 43)) .. "Step " .. step .. " of 4" or ""),
      "Accent"
    )
    line(
      string.rep("━", step and math.floor((w - 4) * step / 4) or 0)
        .. string.rep("─", w - 4 - (step and math.floor((w - 4) * step / 4) or 0)),
      "Accent"
    )
    if not qr and h >= 22 then
      line("")
    end
    line(page.title, "Heading")
    line(page.note or "")
    if not qr and h >= 22 then
      line("")
    end
    local first = #lines
    for _ in ipairs(secrets) do
      line("")
    end
    local choices = page.choices or {}
    local compact = #secrets + 2 * (#choices + #(page.rows or {})) + 11 > h or h < 20
    local function item(text, style)
      if not compact then
        line("")
      end
      line(text, style)
    end
    for _, row in ipairs(page.rows or {}) do
      item(row)
    end
    local selected = 1
    for i, choice in ipairs(choices) do
      item((i == index and "› " or "  ") .. choice, i == index and "Pick" or nil)
      if i == index then
        selected = #lines
      end
    end
    if page.typing then
      if h >= 22 then
        line("")
      end
      line("› " .. typed, "Heading")
    end
    local spill = 0
    for _, value in ipairs(lines) do
      spill = spill + math.floor((n.fn.strdisplaywidth(value) - 1) / w)
    end
    while #lines + spill < h - 3 do
      line("")
    end
    line(string.rep("─", w - 4))
    instruction(page.footer or "`Enter`   Continue", page.typing and "Step" or "Accent")
    instruction(page.hint or (page.back and "`Esc`   Back" or "`Esc`   Close"))
    n.bo[buf].modifiable = true
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    n.bo[buf].modifiable = false
    for i, style in pairs(marks) do
      api.nvim_buf_set_extmark(
        buf,
        ns,
        i - 1,
        0,
        { hl_group = "LouiselmPhone" .. style, end_row = i, hl_eol = true, priority = 100 }
      )
    end
    for _, word in ipairs(typeable) do
      api.nvim_buf_set_extmark(
        buf,
        ns,
        word[1],
        word[2],
        { end_col = word[3], hl_group = "LouiselmPhoneKey", priority = 200 }
      )
    end
    private_rows = {}
    for i, text in ipairs(secrets) do
      private_rows[first + i - 1] = {
        ephemeral = true,
        virt_text = { { text, qr and "LouiselmPhoneQR" or "LouiselmPhoneCode" } },
        virt_text_win_col = math.floor((w - n.fn.strdisplaywidth(text)) / 2),
      }
    end
    api.nvim_win_set_cursor(win, { selected, 0 })
  end
  local function draw(next_page)
    if dead then
      return
    end
    if next_page.title ~= (page and page.title) then
      typed, index = "", next_page.index or 1
    end
    page = next_page
    paint()
  end
  local function key(k)
    if dead or not page then
      return
    end
    if k == "<Esc>" then
      (page.back or close)()
    elseif k == "<CR>" then
      local text = typed
      typed = ""
      if text ~= "" then
        paint()
      end
      if page.enter then
        page.enter(index, text)
      end
    elseif page.typing then
      if k == "<BS>" then
        typed = typed:sub(1, -2)
      elseif #typed < 10 then
        -- Count invalid keystrokes so that e.g. approve1 cannot become approve.
        typed = typed .. (k:match("%d") and "*" or k)
      end
      paint()
    elseif k == "s" and page.start then
      page.start()
    elseif k == "<Space>" and page.toggle then
      page.toggle(index)
    elseif page.choices and #page.choices > 0 then
      if k == "j" or k == "<Down>" then
        index = math.min(index + 1, #page.choices)
      elseif k == "k" or k == "<Up>" then
        index = math.max(index - 1, 1)
      end
      paint()
    end
  end
  local keys = { "<CR>", "<Esc>", "<BS>", "<Space>", "<Up>", "<Down>", "<C-C>" }
  for i = 33, 126 do
    keys[#keys + 1] = string.char(i)
  end
  for _, k in ipairs(keys) do
    n.keymap.set("n", k, function()
      key(k == "<C-C>" and "<Esc>" or k)
    end, { buffer = buf, nowait = true, silent = true })
  end
  return draw, close
end
return M
