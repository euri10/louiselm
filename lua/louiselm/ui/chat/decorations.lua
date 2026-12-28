---@diagnostic disable-next-line: undefined-global -- Neovim injects its API.
local nvim = vim
local M = {}
local api = nvim.api

local function colors()
  local normal = api.nvim_get_hl(0, { name = "Normal", link = false })
  local comment = api.nvim_get_hl(0, { name = "Comment", link = false })
  local base = normal.bg or (nvim.o.background == "dark" and 0x202020 or 0xffffff)
  api.nvim_set_hl(0, "LouiselmChatActivity", { fg = comment.fg, bg = base })
  api.nvim_set_hl(0, "LouiselmChatAgent", { fg = normal.fg, bold = true })
end

-- Only trust fold IDs owned by the renderer. Its arrays are appended in
-- document order. A stale coordinate after an edit leaves the native fold.
local function owns(folds, row, stop, id)
  local low, high = 1, #folds
  while low <= high do
    local mid = math.floor((low + high) / 2)
    local fold = folds[mid]
    if fold.first == row then
      return fold.mark == id and fold.last + 1 == stop
    elseif fold.first < row then
      low = mid + 1
    else
      high = mid - 1
    end
  end
  return false
end

---@param view louiselm.ui.ChatBuffer
local function summary(view, row, stop, id)
  if owns(view.thought_folds, row, stop, id) then
    return "Thinking"
  end
  -- The renderer expands a standalone long title to a second row. Only
  -- distinct, anchored successes can form a group.
  if stop - row > 100 or not owns(view.tool_folds, row, stop, id) then
    return nil
  end
  local count = 0
  for line = row, stop - 1 do
    local tool = view.tool_ids[line]
    if not tool or not view.tool_success[tool] or view.tool_statuses[tool] ~= "completed" then
      return nil
    end
    if view.tool_lines[tool] == line then
      local mark = view.tool_marks[tool]
      local pos = mark and api.nvim_buf_get_extmark_by_id(view.buffer, view.fold_namespace, mark, { details = true })
      if not pos or pos[1] ~= line or pos[3].invalid then
        return nil
      end
      count = count + 1
    elseif view.tool_ids[line - 1] ~= tool then
      return nil
    end
  end
  if count >= 2 then
    return count .. " tools"
  end
end

local function selecting(mode)
  return mode and mode:match("^[vV\22sS\19]") ~= nil
end

local function revealing()
  local mode = api.nvim_get_mode().mode
  return selecting(mode)
    or (mode == "c" and nvim.fn.getcmdtype():match("[/?]"))
    or (nvim.v.hlsearch == 1 and nvim.fn.getreg("/") ~= "")
end

---@param view louiselm.ui.ChatBuffer
local function draw(ns, view, agent, win, top, bottom)
  local buf = view.buffer
  local info = nvim.fn.getwininfo(win)[1]
  local width = info.width - info.textoff
  local agent_width = api.nvim_strwidth(agent)
  local reveal = revealing()
  local function label_row(row, text, group)
    api.nvim_buf_set_extmark(buf, ns, row, 0, {
      ephemeral = true,
      priority = 120,
      virt_text = { { text, group } },
      virt_text_win_col = 0,
    })
  end
  local function bytes(a, b)
    return api.nvim_buf_get_offset(buf, b) - api.nvim_buf_get_offset(buf, a)
  end
  local count = api.nvim_buf_line_count(buf)
  local start = { math.max(0, top - 1), 0 }
  local finish = { bottom + 2, 0 }
  local function ranges(namespace, limit)
    return api.nvim_buf_get_extmarks(buf, namespace, start, finish, { details = true, overlap = true, limit = limit })
  end

  if not reveal and width >= 15 and nvim.wo[win].foldtext == "" then
    local function activity()
      for _, anchor in ipairs(ranges(view.fold_namespace, info.height * 3)) do
        local id, row, d = anchor[1], anchor[2], anchor[4]
        local stop = d.end_row
        if not d.invalid and stop and stop > row + 1 and anchor[3] == 0 and d.end_col == 0 then
          local label = summary(view, row, stop, id)
          if label and nvim.fn.foldclosed(row + 1) == row + 1 and nvim.fn.foldclosedend(row + 1) == stop then
            local text = "▸  " .. label
            label_row(row, text .. string.rep(" ", width - api.nvim_strwidth(text)), "LouiselmChatActivity")
          end
        end
      end
    end
    if win == api.nvim_get_current_win() then
      activity()
    else
      api.nvim_win_call(win, activity)
    end
  end

  if width >= agent_width + 2 then
    for _, anchor in ipairs(ranges(ns, info.height + 4)) do
      local row, d = anchor[2], anchor[4]
      if
        not d.invalid
        and d.end_row
        and d.end_row >= row + 2
        and row + 1 < count
        and bytes(row, row + 1) == 1
        and bytes(row + 1, row + 2) > 1
      then
        label_row(row, agent, "LouiselmChatAgent")
      end
    end
  end
end

---@class louiselm.ui.ChatDecorations
---@field package views table<integer, {view: louiselm.ui.ChatBuffer, agent: string, failed?: string}>
---@field package ns integer
---@field package group? integer
local Decorations = {}
Decorations.__index = Decorations

-- A bad draw must never escape into Neovim's redraw loop or prevent a
-- response from streaming. Retire only the affected renderer after textlock.
local function detach(self, buf)
  self.views[buf] = nil
  if not next(self.views) and self.group then
    api.nvim_set_decoration_provider(self.ns, {})
    api.nvim_del_augroup_by_id(self.group)
    self.group = nil
  end
end

local function guard(self, buf, fn, ...)
  local ok, err = pcall(fn, ...)
  if ok then
    return
  end
  local entry = self.views[buf]
  if not entry or entry.failed then
    return
  end
  entry.failed = tostring(err)
  nvim.schedule(function()
    if self.views[buf] ~= entry then
      return
    end
    if api.nvim_buf_is_valid(buf) then
      if self.group then
        api.nvim_clear_autocmds({ group = self.group, buffer = buf })
      end
      api.nvim_buf_clear_namespace(buf, self.ns, 0, -1)
      api.nvim__redraw({ buf = buf, valid = false })
    end
    detach(self, buf)
    nvim.notify(
      "LouiseLM: could not draw reply labels and activity summaries. Using plain chat for this Session.",
      nvim.log.levels.WARN
    )
  end)
end

local function install(self)
  local group = api.nvim_create_augroup("LouiselmChatDecorations" .. self.ns, {})
  self.group = group
  api.nvim_set_decoration_provider(self.ns, {
    on_win = function(_, win, buf, top, bottom)
      local entry = self.views[buf]
      if entry and not entry.failed then
        guard(self, buf, draw, self.ns, entry.view, entry.agent, win, top, bottom)
      end
      return false
    end,
  })
  api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      for buf in pairs(self.views) do
        guard(self, buf, colors)
      end
    end,
  })
  api.nvim_create_autocmd("ModeChanged", {
    group = group,
    callback = function()
      local before, after = nvim.v.event.old_mode, nvim.v.event.new_mode
      if before ~= "c" and after ~= "c" and selecting(before) == selecting(after) then
        return
      end
      for buf in pairs(self.views) do
        guard(self, buf, api.nvim__redraw, { buf = buf, valid = false })
      end
    end,
  })
end

---Track the separator and first answer row as one undoable range. The
---separator alone cannot distinguish an answer from a draft or review.
---@param buf integer Chat buffer.
---@param first integer Zero-based answer start. Missing separators are ignored.
function Decorations:answer(buf, first)
  local entry = self.views[buf]
  if entry and not entry.failed and first > 0 then
    -- The Agent name covers the separator. Draw one empty row above it, so
    -- tools or a prompt never touch the name. The chat text stays the same.
    local separator = api.nvim_buf_get_lines(buf, first - 1, first, false)[1] == ""
    guard(self, buf, api.nvim_buf_set_extmark, buf, self.ns, first - 1, 0, {
      end_row = first + 1,
      end_col = 0,
      invalidate = true,
      -- Streaming replaces the first answer row, sometimes with several rows.
      end_right_gravity = true,
      virt_lines = separator and { { { "" } } } or nil,
      virt_lines_above = separator or nil,
    })
  end
end

local function attach(self, view)
  local buf = view.buffer
  if not self.group then
    install(self)
  end
  colors()
  api.nvim_create_autocmd("BufWipeout", {
    group = self.group,
    buffer = buf,
    once = true,
    callback = function()
      detach(self, buf)
    end,
  })
end

---Attach one renderer until buffer wipeout. A failed attachment leaves plain chat.
---@param view louiselm.ui.ChatBuffer
---@param agent string Configured Agent name.
function Decorations:attach(view, agent)
  self.views[view.buffer] = { view = view, agent = agent }
  guard(self, view.buffer, attach, self, view)
end

---Create a chat-owned provider. No callbacks are registered until attachment.
---@return louiselm.ui.ChatDecorations owner
function M.new()
  return setmetatable({ views = {}, ns = api.nvim_create_namespace("") }, Decorations)
end

return M
