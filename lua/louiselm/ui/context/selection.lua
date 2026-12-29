local Markdown = require("louiselm.ui.context.markdown")
local M = {}

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@class louiselm.ui.Selection
---@field buffer integer Source buffer.
---@field mode string Visual mode, empty for restored marks without a known mode.
---@field lines string[] Selected text.
---@field start_row integer Zero-based first row.
---@field start_col integer Zero-based first byte.
---@field end_row integer Zero-based last row.
---@field end_col integer Exclusive byte offset on the last row.

local function visual_mode()
  local mode = nvim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    return mode
  end
end

---@param mode? string Active Visual mode, absent for completed marks.
---@return louiselm.ui.Selection?
local function capture(mode)
  -- <Cmd> runs inside Visual mode. The '< and '> marks still describe the
  -- previous selection until Visual mode ends (including when typing ':').
  local first = nvim.fn.getpos(mode and "v" or "'<")
  local last = nvim.fn.getpos(mode and "." or "'>")
  if first[2] == 0 or last[2] == 0 then
    return nil
  end
  if first[2] > last[2] or (first[2] == last[2] and first[3] > last[3]) then
    first, last = last, first
  end
  mode = mode or nvim.fn.visualmode()
  local kind = mode == "" and "v" or mode
  local lines = nvim.fn.getregion(first, last, { type = kind })
  local regions = nvim.fn.getregionpos(first, last, { type = kind, eol = true })
  if #lines == 0 or #regions == 0 then
    return nil
  end
  local start = regions[1][1]
  local finish = regions[#regions][1]
  local end_row = finish[2] - 1
  local length = #nvim.fn.getline(finish[2])
  local end_col = math.min(length, finish[3] - 1 + #lines[#lines])
  -- getregion omits the final line break that a Visual yank includes at
  -- inclusive EOL or at an exclusive endpoint in the next line's first column.
  if kind == "v" and finish[2] < nvim.api.nvim_buf_line_count(0) then
    local inclusive = nvim.o.selection == "inclusive" or nvim.deep_equal(first, last)
    if finish[2] < last[2] or (inclusive and last[3] == length + 1) then
      lines[#lines + 1] = ""
      end_row, end_col = end_row + 1, 0
    end
  end
  return {
    buffer = nvim.api.nvim_get_current_buf(),
    mode = mode,
    lines = lines,
    start_row = start[2] - 1,
    start_col = start[3] - 1,
    end_row = end_row,
    end_col = end_col,
  }
end

---Read the active Visual region, otherwise the completed marks in the given buffer.
---@param buffer? integer Buffer for completed marks, defaults to the current buffer.
---@return louiselm.ui.Selection? selection Nil without Visual marks.
---@return string? error_message Invalid buffer or region.
function M.capture(buffer)
  local mode = visual_mode()
  local ok, selection
  if mode or not buffer or buffer == 0 or buffer == nvim.api.nvim_get_current_buf() then
    ok, selection = pcall(capture, mode)
  else
    if not nvim.api.nvim_buf_is_loaded(buffer) then
      return nil, "selection source buffer is no longer loaded"
    end
    ok, selection = pcall(nvim.api.nvim_buf_call, buffer, capture)
  end
  if not ok then
    return nil, "could not capture visual selection: " .. tostring(selection)
  end
  if mode and not selection then
    return nil, "active visual selection is unavailable"
  end
  return selection, nil
end

---Capture the active Visual selection or the last selection in the source buffer.
---@param buffer? integer Source buffer for completed marks.
---@return louiselm.ui.ContextItem? item Selection context, or nil when no selection exists.
---@return string? error_message Selection or buffer error.
function M.current(buffer)
  local selection, err = M.capture(buffer)
  if not selection then
    return nil, err or "no visual selection"
  end
  local path = nvim.fs.normalize(nvim.api.nvim_buf_get_name(selection.buffer))
  local location =
    string.format("%s:%d-%d", path == "" and "[No Name]" or path, selection.start_row + 1, selection.end_row + 1)
  return {
    label = "selection: " .. location,
    text = "Selection from " .. location .. "\n" .. Markdown.quote(table.concat(selection.lines, "\n")),
  }
end

return M
