---@diagnostic disable-next-line: undefined-global -- Neovim injects its API.
local nvim = vim
local M = {}
local api = nvim.api
local MAX_LINES, MAX_BYTES = 8, 2048

---Return the widest body in display cells, or nil to let Neovim wrap a band.
---@param lines string[] Submitted rows including the existing prefix.
---@param width integer Available text columns, excluding gutters.
---@return integer?
function M.layout(lines, width)
  if width < 34 or #lines > MAX_LINES or api.nvim_strwidth("▐▌▄▟▂▃▆▅") ~= 8 then
    return nil
  end
  local widest = 0
  for _, line in ipairs(lines) do
    if line:sub(1, 2) ~= "> " or line:find("%c") or line:find("\194[\128-\159]") then
      return nil
    end
    widest = math.max(widest, api.nvim_strwidth(line:sub(3)))
  end
  if widest > 0 and widest <= math.floor(width * 0.72) then
    return widest
  end
end

local function colors()
  local function group(name)
    return api.nvim_get_hl(0, { name = name, link = false })
  end
  local normal = group("Normal")
  local accent = group("Function").fg or normal.fg or 0x808080
  local base = normal.bg or (nvim.o.background == "dark" and 0x202020 or 0xffffff)
  local bg = 0
  for _, shift in ipairs({ 1, 256, 65536 }) do
    local low = math.floor(base / shift) % 256
    local high = math.floor(accent / shift) % 256
    bg = bg + shift * math.floor(0.82 * low + 0.18 * high)
  end
  api.nvim_set_hl(0, "LouiselmBubble", { bg = bg, fg = normal.fg })
  api.nvim_set_hl(0, "LouiselmBubbleEdge", { bg = base, fg = bg })
  api.nvim_set_hl(0, "LouiselmBubbleEdgeReverse", { bg = bg, fg = base })
  api.nvim_set_hl(0, "LouiselmBubbleMarker", { fg = group("DiagnosticOk").fg, bold = true })
  api.nvim_set_hl(0, "LouiselmBubbleActivity", { fg = group("Comment").fg, bg = base })
  api.nvim_set_hl(0, "LouiselmBubbleAgent", { fg = normal.fg, bold = true })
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

-- Inline padding changes the columns used by j, k and |. Only cover text
-- while reading. Selection, search and the prompt under the cursor keep
-- Neovim's own glyphs, matches and columns.
---@param view louiselm.ui.ChatBuffer
local function draw(ns, view, agent, win, top, bottom)
  local buf = view.buffer
  local info = nvim.fn.getwininfo(win)[1]
  local width = info.width - info.textoff
  local cursor = api.nvim_win_get_cursor(win)[1] - 1
  local agent_width = api.nvim_strwidth(agent)
  local reveal = revealing()
  local function mark(row, opts)
    opts.ephemeral = true
    opts.priority = opts.priority or 120
    api.nvim_buf_set_extmark(buf, ns, row, 0, opts)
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
            mark(row, {
              virt_text = { { text .. string.rep(" ", width - api.nvim_strwidth(text)), "LouiselmBubbleActivity" } },
              virt_text_win_col = 0,
            })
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
        mark(row, { virt_text = { { agent, "LouiselmBubbleAgent" } }, virt_text_win_col = 0 })
      end
    end
  end
  -- A context ending in a newline has a blank final row, but the row
  -- belongs to the fold and cannot supply a bubble edge.
  local function after_context(first)
    if #view.context_folds == 0 then
      return false
    end
    local anchors = api.nvim_buf_get_extmarks(
      buf,
      view.fold_namespace,
      { first - 1, 0 },
      { first - 1, -1 },
      { overlap = true, details = true, limit = 4 }
    )
    for _, anchor in ipairs(anchors) do
      local d = anchor[4]
      -- Fold anchors invalidate on deletion. The buffer-wide Markdown mark does not.
      if d.invalidate and not d.invalid and d.end_row == first then
        return true
      end
    end
    return #anchors == 4
  end

  local function paint(first, stop)
    local lines, inner
    if
      not reveal
      and width >= 34
      and (cursor < first or cursor >= stop)
      and info.leftcol == 0
      and first > 0
      and stop < count
      and bytes(stop, stop + 1) == 1
      and bytes(first - 1, first) == 1
      and stop - first <= MAX_LINES
      and bytes(first, stop) <= MAX_BYTES
      and not after_context(first)
    then
      lines = api.nvim_buf_get_lines(buf, first, stop, false)
      inner = M.layout(lines, width)
    end
    if not inner or width - inner - 7 <= agent_width then
      mark(first, { end_row = stop, end_col = 0, hl_group = "LouiselmBubble", hl_eol = true })
      local begin = math.max(top, first)
      for row = begin, math.min(stop - 1, bottom, begin + info.height) do
        if bytes(row, row + 1) > 1 then
          mark(row, { end_col = 1, priority = 130, hl_group = "LouiselmBubbleMarker" })
        end
      end
      return
    end
    local left = width - inner - 7
    local edge = "LouiselmBubbleEdge"
    local pad, span = string.rep(" ", left), string.rep("▄", inner)
    mark(first - 1, { virt_text = { { "▂▃" .. span .. "▃▂", edge } }, virt_text_win_col = left + 1 })
    for i, line in ipairs(lines) do
      local body = line:sub(3)
      local text = "  " .. body .. string.rep(" ", inner + 2 - api.nvim_strwidth(body))
      mark(first + i - 1, {
        virt_text = { { pad, "Normal" }, { "▐", edge }, { text, "LouiselmBubble" }, { "▌", edge } },
        virt_text_pos = "overlay",
        virt_text_hide = true,
      })
    end
    -- Invert the blocks for the lower curve. The phone keeps a square tip.
    mark(stop, {
      virt_text = { { "▆▅" .. span .. "▄▄▟", "LouiselmBubbleEdgeReverse" } },
      virt_text_win_col = left + 1,
    })
  end
  for _, range in ipairs(ranges(view.prompt_namespace, info.height + 4)) do
    local first, d = range[2], range[4]
    if
      not d.invalid
      and range[3] == 0
      and d.end_col == 0
      and d.end_row
      and d.end_row > first
      and d.end_row <= count
    then
      paint(first, d.end_row)
    end
  end
end

---@class louiselm.ui.Bubbles
---@field package views table<integer, {view: louiselm.ui.ChatBuffer, agent: string, failed?: string}>
---@field package ns integer
---@field package group? integer
local Bubbles = {}
Bubbles.__index = Bubbles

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
    nvim.notify("LouiseLM: could not draw bubbles. Using plain chat for this Session.", nvim.log.levels.WARN)
  end)
end

local function install(self)
  local group = api.nvim_create_augroup("LouiselmBubbles" .. self.ns, {})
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
function Bubbles:answer(buf, first)
  local entry = self.views[buf]
  if entry and not entry.failed and first > 0 then
    guard(self, buf, api.nvim_buf_set_extmark, buf, self.ns, first - 1, 0, {
      end_row = first + 1,
      end_col = 0,
      invalidate = true,
      -- Streaming replaces the first answer row, sometimes with several rows.
      end_right_gravity = true,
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
  -- Only the focused window moves. WinEnter rechecks its own cursor.
  local previous
  local function moved()
    local win = api.nvim_get_current_win()
    local row = api.nvim_win_get_cursor(win)[1] - 1
    local old = previous
    if old and row >= old[1] and row < old[2] then
      return
    end
    -- Only entering or leaving a short prompt changes its shape.
    local function refresh(first, stop)
      api.nvim__redraw({ win = win, range = { math.max(0, first - 1), stop + 1 } })
    end
    if old then
      previous = nil
      refresh(old[1], old[2])
    end
    local ranges = api.nvim_buf_get_extmarks(
      buf,
      view.prompt_namespace,
      { row, 0 },
      { row, -1 },
      { details = true, overlap = true, limit = 3 }
    )
    for _, range in ipairs(ranges) do
      local first, d = range[2], range[4]
      if not d.invalid and d.end_row and row < d.end_row and d.end_row - first <= MAX_LINES then
        previous = { first, d.end_row }
        refresh(first, d.end_row)
        break
      end
    end
  end
  api.nvim_create_autocmd("WinLeave", {
    group = self.group,
    buffer = buf,
    callback = function()
      previous = nil
    end,
  })
  api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter" }, {
    group = self.group,
    buffer = buf,
    callback = function()
      guard(self, buf, moved)
    end,
  })
end

---Attach one renderer until buffer wipeout. A failed attachment leaves plain chat.
---@param view louiselm.ui.ChatBuffer
---@param agent string Configured Agent name.
function Bubbles:attach(view, agent)
  self.views[view.buffer] = { view = view, agent = agent }
  guard(self, view.buffer, attach, self, view)
end

---Create a chat-owned provider. No callbacks are registered until attachment.
---@return louiselm.ui.Bubbles owner
function M.new()
  return setmetatable({ views = {}, ns = api.nvim_create_namespace("") }, Bubbles)
end

return M
