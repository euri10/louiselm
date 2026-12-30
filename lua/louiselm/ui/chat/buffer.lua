local Status = require("louiselm.ui.chat.status")
local BugReport = require("louiselm.ui.bug_report")
local chunk_text = require("louiselm.session.transcript").chunk_text

---@diagnostic disable-next-line: undefined-global -- Neovim injects its runtime API.
local nvim = vim

---@class louiselm.ui.ChatBufferOptions
---@field decorations? louiselm.ui.ChatDecorations Optional window decorations.
---@field markdown_highlighting boolean Enable Markdown highlighting explicitly.
---@field replay_active? boolean Defer the parser during history writes, keeping Markdown layout and reveal marks.
---@field on_prompt_edit fun() Observe changes to the private editable prompt.
---@field prompt_prefix fun(): string Current caller-owned visible context prefix.
---@field commands? fun(): louiselm.session.AvailableCommand[] Latest commands for this Session.
---@field on_enter fun() Mark the owning view as seen.
---@field submit fun() Submit through Chat coordination.

---@class louiselm.ui.ChatBuffer
---@field buffer integer Scratch buffer for the session.
---@field window integer Window displaying the session.
---@field failed_send_tick? integer Unchanged failed send in the continuously focused buffer.
---@field package decorations? louiselm.ui.ChatDecorations Optional window decorations.
---@field package prompt_line integer Zero-based prompt line.
---@field package prompt_mark integer Extmark tracking the prompt boundary through buffer edits.
---@field package prompt_namespace integer Extmark namespace for the prompt boundary.
---@field package transcript_tail integer? Zero-based last rendered transcript line.
---@field package message? { id?: string, phase?: string, tail?: integer, breaks?: string } Current prose stream and its deferred trailing newlines.
---@field package reply? { candidate?: integer, mark?: integer } Last unlabelled start or selected answer for the submitted turn.
---@field package reply_namespace integer Undo-restored answer rows.
---@field package pending_terminal_completion? string Text from a terminal completion tool, flushed at turn end or immediately if it arrives after turn end.
---@field package turn_prose string Assistant chunk text rendered during the current turn; suppresses a terminal-completion echo only when that exact text was already shown.
---@field package turn_done_fired boolean Whether `turn_done` already ran for the current turn; a terminal completion arriving after this flushes immediately instead of waiting for a `turn_done` that already passed.
---@field package last_block_kind ("prose"|"tool"|"reasoning")? Kind of the most recently rendered transcript block; separates adjacent prose, reasoning, and tool blocks with a blank line.
---@field package trailing_blank boolean Whether the line at `transcript_tail` is already a blank separator, counted as part of `transcript_tail` itself; meaningful only while `last_block_kind == "prose"`, since a completed prose block is the only thing that always leaves one behind.
---@field package tool_indent string Four spaces for Markdown code blocks, empty for plain text.
---@field tool_lines table<string, integer> Zero-based rendered tool lines by ID.
---@field tool_ids table<integer, string> Tool-call IDs by zero-based rendered line.
---@field tool_marks table<string, integer> Undo-restored tool row anchors by ID.
---@field package compaction_lines table<string, integer> Compaction rows by ID, separate from tool IDs.
---@field package compaction_ids table<integer, string> Compaction IDs by zero-based rendered line.
---@field package compaction_marks table<string, integer> Undo-restored compaction row anchors by ID.
---@field package tool_labels table<string, string> Latest display label including any short reason.
---@field tool_statuses table<string, string> Latest tool status by ID.
---@field package tool_names table<string, string> Structured names can precede title and status updates.
---@field tool_success table<string, boolean> Plain completions eligible for compact display and folding.
---@field package tool_titles table<string, string> Tool titles by ID.
---@field package context_folds louiselm.ui.ContextFold[] Submitted context fold ranges in this live buffer.
---@field package rewind_lines table<integer, integer> First stale manual fold row per window.
---@field package fold_counts table<integer, integer> Number of context folds installed in each window.
---@field tool_folds louiselm.ui.ToolFold[] Completed tool-call fold ranges in this live buffer.
---@field package tool_fold_counts table<integer, integer> Number of tool folds installed in each window.
---@field package tool_fold_run louiselm.ui.ToolFoldRun? Contiguous rendered tool paragraph awaiting a boundary.
---@field thought_folds louiselm.ui.ThoughtFold[] Reasoning fold ranges in this live buffer.
---@field fold_namespace integer Undo-restored anchors for completed fold ranges.
---@field package thought_run louiselm.ui.ThoughtFoldRun? Contiguous reasoning paragraph awaiting a boundary; first is its header line, last its final content line.
---@field package queue_mark integer? Extmark showing queued prompt state.
---@field package queue_namespace integer Extmark namespace for queued prompt state.
---@field package replay_prompt_mark integer? Range extmark for the current replayed user turn.
---@field package header_namespace integer Header highlight namespace.
---@field header fun(self: louiselm.ui.ChatBuffer, state: louiselm.session.State)
---@field append fun(self: louiselm.ui.ChatBuffer, lines: string[])
---@field usage fun(self: louiselm.ui.ChatBuffer, line: string)
---@field prompt_text fun(self: louiselm.ui.ChatBuffer): string
---@field replace_prompt fun(self: louiselm.ui.ChatBuffer, text: string)
---@field rewind fun(self: louiselm.ui.ChatBuffer, count: integer)
---@field reconcile fun(self: louiselm.ui.ChatBuffer)
---@field close_reasoning fun(self: louiselm.ui.ChatBuffer)
---@field clear_queue_indicator fun(self: louiselm.ui.ChatBuffer)
---@field queue_indicator fun(self: louiselm.ui.ChatBuffer, count: integer, paused: boolean)
---@field set_prefix fun(self: louiselm.ui.ChatBuffer, prefix: string, text: string)
---@field accept_prompt fun(self: louiselm.ui.ChatBuffer, text: string, contexts: louiselm.ui.ContextItem[], next_prefix: string, focus: boolean)
---@field queued_prompt fun(self: louiselm.ui.ChatBuffer, text: string, contexts: louiselm.ui.ContextItem[])
---@field render fun(self: louiselm.ui.ChatBuffer, event: louiselm.session.GenericEvent, replay_active?: boolean, continuing_prompt?: boolean)
---@field compaction fun(self: louiselm.ui.ChatBuffer, entity: louiselm.session.Compaction): boolean
---@field finish_turn fun(self: louiselm.ui.ChatBuffer, cancelled?: boolean)
---@field reset_response fun(self: louiselm.ui.ChatBuffer)
---@field error fun(self: louiselm.ui.ChatBuffer, message: string)
---@field failure fun(self: louiselm.ui.ChatBuffer, message: string, send?: boolean): integer
---@field tool_at_cursor fun(self: louiselm.ui.ChatBuffer): string?
---@field compaction_at_cursor fun(self: louiselm.ui.ChatBuffer): string?
---@field show fun(self: louiselm.ui.ChatBuffer, window: integer, start_insert: boolean)
---@field dispose fun(self: louiselm.ui.ChatBuffer)

---@class louiselm.ui.ContextFold
---@field first integer Zero-based first folded line.
---@field last integer Zero-based last folded line.
---@field mark? integer Undo-restored range extmark.

---@class louiselm.ui.ToolFoldRun
---@field first integer Zero-based first rendered tool line.
---@field last integer Zero-based last rendered tool line.

---@class louiselm.ui.ToolFold
---@field first integer Zero-based first folded line.
---@field last integer Zero-based last folded line.
---@field mark? integer Undo-restored range extmark.

---@class louiselm.ui.ThoughtFoldRun
---@field first integer Zero-based rendered reasoning header line.
---@field last integer Zero-based last rendered reasoning content line.

---@class louiselm.ui.ThoughtFold
---@field first integer Zero-based first folded line.
---@field last integer Zero-based last folded line.
---@field mark? integer Undo-restored range extmark.

local M = {}
local Buffer = {}
Buffer.__index = Buffer

-- Submitted context ends at the next marked user-prompt range.
local CONTEXTS_HEADER_PREFIX = "> [contexts:"
local HEADER_LINE_COUNT = 4
local TOOL_TITLE_CHARS = 100

---@param value string
---@return string line
local function single_line(value)
  -- Vimscript sees a string containing NUL as a Blob, even past the preview limit.
  return (value:gsub("[\r\n]", " "):gsub("%z", "␀"))
end

---@param value unknown
---@return string? text
local function field(value, name)
  if type(value) == "table" and type(value[name]) == "string" and value[name] ~= "" then
    return value[name]
  end
  return nil
end

---@param view louiselm.ui.ChatBuffer
---@param line integer
local function mark_prompt(view, line)
  view.prompt_line = line
  view.prompt_mark = nvim.api.nvim_buf_set_extmark(view.buffer, view.prompt_namespace, line, 0, {
    id = view.prompt_mark,
    right_gravity = false,
  })
end

---@param view louiselm.ui.ChatBuffer
---@param line integer
---@param value string
local function set_line(view, line, value)
  nvim.api.nvim_buf_set_lines(view.buffer, line, line + 1, false, { value })
  -- Replacing the row immediately above a left-gravity mark moves it back.
  -- This renderer-owned write keeps the prompt on its original row.
  mark_prompt(view, view.prompt_line)
end

-- Local mappings shadow global ones, including when a user has assigned
-- another action to a default key. Fall back to the command in that case.
---@param buffer integer
---@return string
local function first_prompt_keys(buffer)
  local seen, keys = {}, {}
  local mappings = nvim.api.nvim_buf_get_keymap(buffer, "n")
  for _, mapping in ipairs(nvim.list_extend(mappings, nvim.api.nvim_get_keymap("n"))) do
    if not seen[mapping.lhs] then
      seen[mapping.lhs] = true
      local rhs = (mapping.rhs or ""):lower()
      local command = rhs:match("^<cmd>(louiselm%a+)<cr>$") or rhs:match("^:(louiselm%a+)<cr>$")
      if command then
        keys[command] = mapping.lhs:gsub(" ", "<Space>")
      end
    end
  end
  return ("Esc for Normal · Stop %s · Switch %s"):format(
    keys.louiselmcancel or ":LouiselmCancel",
    keys.louiselmsessionswitch or ":LouiselmSessionSwitch"
  )
end

---Update diagnostic header values from a Session snapshot.
---@param self louiselm.ui.ChatBuffer
---@param state louiselm.session.State
function Buffer:header(state)
  local lines, highlights = Status.session_header(state)
  nvim.api.nvim_buf_set_lines(self.buffer, 0, HEADER_LINE_COUNT, false, lines)
  nvim.api.nvim_buf_clear_namespace(self.buffer, self.header_namespace, 0, -1)
  if
    state.source ~= "loaded"
    and state.current_turn == 0
    and self.transcript_tail == nil
    and (state.status == "starting" or state.status == "ready")
  then
    local hint = state.status == "starting" and "Starting · Draft kept. Wait for ready before sending."
      or "Ready · Normal Enter moves to > · Insert Enter sends"
    nvim.api.nvim_buf_set_extmark(self.buffer, self.header_namespace, HEADER_LINE_COUNT - 1, 0, {
      virt_lines = { { { hint, "DiagnosticInfo" } }, { { first_prompt_keys(self.buffer), "Comment" } } },
    })
  end
  for _, highlight in ipairs(highlights) do
    nvim.api.nvim_buf_add_highlight(
      self.buffer,
      self.header_namespace,
      highlight.group,
      highlight.line,
      highlight.start_col,
      highlight.end_col
    )
  end
end

-- Anchor only after the fold's text exists. Neovim moves and restores the
-- range through edits/undo; Lua's original line numbers cannot do that.
---@param view louiselm.ui.ChatBuffer
---@param fold louiselm.ui.ContextFold|louiselm.ui.ToolFold|louiselm.ui.ThoughtFold
local function anchor_fold(view, fold)
  fold.mark = nvim.api.nvim_buf_set_extmark(view.buffer, view.fold_namespace, fold.first, 0, {
    end_row = fold.last + 1,
    end_col = 0,
    right_gravity = true,
    end_right_gravity = false,
    invalidate = true,
  })
end

---@param view louiselm.ui.ChatBuffer
---@param fold louiselm.ui.ContextFold|louiselm.ui.ToolFold|louiselm.ui.ThoughtFold
---@return boolean valid
local function resolve_fold(view, fold)
  if fold.mark == nil then
    return false
  end
  local position = nvim.api.nvim_buf_get_extmark_by_id(view.buffer, view.fold_namespace, fold.mark, { details = true })
  local details = position[3]
  if details == nil or details.invalid or details.end_row == nil then
    return false
  end
  fold.first, fold.last = position[1], details.end_row - 1
  return fold.first < fold.last and fold.last < nvim.api.nvim_buf_line_count(view.buffer)
end

-- Native theme groups follow :colorscheme without a per-view autocmd.
local TOOL_ICONS = {
  pending = { "○", "Comment" },
  in_progress = { "◐", "DiagnosticInfo" },
  unknown = { " ", "Comment" },
  completed = { "✓", "DiagnosticOk" },
  denied = { "⊘", "DiagnosticWarn" },
  failed = { "✗", "DiagnosticError" },
  cancelled = { "■", "Comment" },
}

---@param view louiselm.ui.ChatBuffer
---@param marks table<string, integer>
---@param id string
---@param line integer
local function anchor_row(view, marks, id, line)
  local icon = marks == view.tool_marks and view.tool_indent ~= "" and TOOL_ICONS[view.tool_statuses[id]]
  local col = icon and #view.tool_indent or 0
  local opts = {
    id = marks[id],
    end_row = line + 1,
    end_col = 0,
    right_gravity = true,
    end_right_gravity = false,
    invalidate = true,
  }
  if icon and view.tool_success[id] then
    -- Replace the word in place. Concealing a suffix can wrap an extra
    -- blank cell, and a virtual icon alone disappears from copied text.
    opts.end_row = line
    opts.end_col = col + #view.tool_labels[id]
    opts.conceal = icon[1]
    opts.hl_group = icon[2]
    opts.priority = nvim.hl.priorities.treesitter + 2
  elseif icon then
    opts.virt_text = { { icon[1] .. " ", icon[2] } }
    opts.virt_text_pos = "inline"
  end
  marks[id] = nvim.api.nvim_buf_set_extmark(view.buffer, view.fold_namespace, line, col, opts)
end

---@param view louiselm.ui.ChatBuffer
---@param marks table<string, integer>
---@return table<string, integer> lines
---@return table<integer, string> ids
local function resolve_rows(view, marks)
  local lines, ids = {}, {}
  for id, mark in pairs(marks) do
    local position = nvim.api.nvim_buf_get_extmark_by_id(view.buffer, view.fold_namespace, mark, { details = true })
    local details = position[3]
    if details ~= nil and not details.invalid and position[1] < view.prompt_line then
      lines[id], ids[position[1]] = position[1], id
    end
  end
  return lines, ids
end

---@param view louiselm.ui.ChatBuffer
---@param win integer
---@param folds louiselm.ui.ContextFold[]
---@param counts table<integer, integer>
local function apply_incremental_folds(view, win, folds, counts)
  if not nvim.api.nvim_win_is_valid(win) or nvim.api.nvim_win_get_buf(win) ~= view.buffer then
    return
  end
  nvim.api.nvim_set_option_value("foldmethod", "manual", { win = win })
  nvim.api.nvim_set_option_value("foldenable", true, { win = win })
  local applied = counts[win] or 0
  nvim.api.nvim_win_call(win, function()
    for index = applied + 1, #folds do
      local fold = folds[index]
      if resolve_fold(view, fold) then
        nvim.api.nvim_cmd({ cmd = "fold", range = { fold.first + 1, fold.last + 1 } }, {})
      end
    end
  end)
  counts[win] = #folds
end

-- A late result can supersede an apparent success after its group folded.
-- Retire only that automatic fold, including for windows yet to show it.
---@param view louiselm.ui.ChatBuffer
---@param line integer
local function reveal_tool(view, line)
  for _, fold in ipairs(view.tool_folds) do
    if fold.mark and resolve_fold(view, fold) and fold.first <= line and line <= fold.last then
      nvim.api.nvim_buf_del_extmark(view.buffer, view.fold_namespace, fold.mark)
      fold.mark = nil
      for _, win in ipairs(nvim.fn.win_findbuf(view.buffer)) do
        nvim.api.nvim_win_call(win, function()
          if nvim.fn.foldclosed(line + 1) == fold.first + 1 then
            nvim.api.nvim_cmd({ cmd = "foldopen", range = { line + 1 } }, {})
          end
        end)
      end
      return
    end
  end
end

---@param view louiselm.ui.ChatBuffer
local function close_tool_fold_run(view)
  local run = view.tool_fold_run
  if run == nil then
    return
  end
  if run.first == run.last and run.last == view.transcript_tail then
    local id = view.tool_ids[run.first]
    local title = id and view.tool_titles[id]
    if title ~= nil and nvim.fn.strchars(title) > TOOL_TITLE_CHARS and view.tool_success[id] then
      nvim.api.nvim_buf_set_lines(view.buffer, run.last + 1, run.last + 1, false, { view.tool_indent .. "  " .. title })
      view.transcript_tail = run.last + 1
      run.last = run.last + 1
      view.tool_ids[run.last] = id
      mark_prompt(view, view.prompt_line + 1)
      anchor_row(view, view.tool_marks, id, run.first)
    end
  end
  local fold_first
  local added = false
  for line = run.first, run.last + 1 do
    local id = view.tool_ids[line]
    if id ~= nil and view.tool_success[id] then
      fold_first = fold_first or line
    elseif fold_first ~= nil then
      if line - fold_first > 1 then
        local fold = { first = fold_first, last = line - 1 }
        anchor_fold(view, fold)
        view.tool_folds[#view.tool_folds + 1] = fold
        added = true
      end
      fold_first = nil
    end
  end
  if added then
    apply_incremental_folds(view, view.window, view.tool_folds, view.tool_fold_counts)
  end
  view.tool_fold_run = nil
end

---Reinstall every recorded reasoning fold that is not currently a real
---fold in `win`. Unlike the incremental context/tool fold appliers, this
---rescans the full `thought_folds` history on every call instead of trusting
---a "folds already installed" counter: something outside this module's
---control can silently drop a manual fold (observed for replayed reasoning
---paragraphs during `session/load`, louiselm-9wjm), and a counter that only
---ever advances has no way to notice or recover from that. Checking
---`foldlevel` first preserves manually opened folds and keeps repeated calls
---idempotent: re-issuing `:fold` nests another fold even when the existing
---fold is open.
---@param view louiselm.ui.ChatBuffer
---@param win integer
local function apply_thought_folds(view, win)
  if not nvim.api.nvim_win_is_valid(win) or nvim.api.nvim_win_get_buf(win) ~= view.buffer then
    return
  end
  nvim.api.nvim_set_option_value("foldmethod", "manual", { win = win })
  nvim.api.nvim_set_option_value("foldenable", true, { win = win })
  nvim.api.nvim_win_call(win, function()
    for _, fold in ipairs(view.thought_folds) do
      if resolve_fold(view, fold) and nvim.fn.foldlevel(fold.first + 1) == 0 then
        nvim.api.nvim_cmd({ cmd = "fold", range = { fold.first + 1, fold.last + 1 } }, {})
      end
    end
  end)
end

---Close the current reasoning paragraph: fold the `[thinking]` header together
---with its content lines. Neovim cannot close a fold spanning a single line, so
---the header is folded along with the content rather than left outside it;
---Neovim's default foldtext then renders the fold's first line, `[thinking]`,
---as the closed summary. A paragraph with no content lines yet has nothing to
---fold.
---@param view louiselm.ui.ChatBuffer
local function close_thought_fold_run(view)
  local run = view.thought_run
  if run == nil then
    return
  end
  if run.last > run.first then
    local fold = { first = run.first, last = run.last }
    anchor_fold(view, fold)
    view.thought_folds[#view.thought_folds + 1] = fold
    apply_thought_folds(view, view.window)
  end
  view.thought_run = nil
end

local function toggle_chat_fold()
  local line = nvim.api.nvim_win_get_cursor(0)[1] - 1
  if nvim.fn.foldlevel(line + 1) == 0 then
    return
  end
  nvim.cmd("normal! za")
end

---@param view louiselm.ui.ChatBuffer
---@param line integer Zero-based rendered tool line.
local function record_tool_line(view, line)
  local run = view.tool_fold_run
  if run ~= nil and line ~= run.last + 1 then
    close_tool_fold_run(view)
    run = nil
  end
  if run == nil then
    view.tool_fold_run = { first = line, last = line }
  else
    run.last = line
  end
end

---@param view louiselm.ui.ChatBuffer
---@param first_line integer Inclusive zero-based start.
---@param end_line integer Exclusive zero-based end.
---@param id? integer Existing range to extend.
---@return integer mark_id
local function mark_submitted_prompt(view, first_line, end_line, id)
  if not id then
    view.reply = {}
    view.turn_prose, view.turn_done_fired = "", false
    view.pending_terminal_completion = nil
    view:reset_response()
  end
  return nvim.api.nvim_buf_set_extmark(view.buffer, view.prompt_namespace, first_line, 0, {
    id = id,
    end_row = end_line,
    end_col = 0,
    right_gravity = false,
    end_right_gravity = false,
    invalidate = true,
  })
end

---@param view louiselm.ui.ChatBuffer
---@param text string
---@param contexts louiselm.ui.ContextItem[]
---@param start_line integer
---@return string[] lines
---@return integer prompt_start
local function submitted_layout(view, text, contexts, start_line)
  local lines = {}
  if #contexts > 0 then
    local labels = {}
    for index, item in ipairs(contexts) do
      labels[index] = single_line(item.label)
    end
    lines[1] = "> [contexts: " .. table.concat(labels, " · ") .. "]"
    for _, item in ipairs(contexts) do
      lines[#lines + 1] = "[context: " .. single_line(item.label) .. "]"
      if item.uri == "louiselm://skills/index" and item.text ~= nil then
        lines[#lines + 1] = "type: resource"
        lines[#lines + 1] = "uri: " .. item.uri
        lines[#lines + 1] = "mimeType: text/plain"
        local body_first = start_line + #lines
        lines[#lines + 1] = "[body: " .. single_line(item.label) .. "]"
        for _, line in ipairs(nvim.split(item.text, "\n", { plain = true })) do
          lines[#lines + 1] = "  " .. line
        end
        view.context_folds[#view.context_folds + 1] = {
          first = body_first,
          last = start_line + #lines - 1,
        }
      elseif item.text ~= nil then
        nvim.list_extend(lines, nvim.split(item.text, "\n", { plain = true }))
      else
        lines[#lines + 1] = "type: resource_link"
        lines[#lines + 1] = "name: " .. item.label
        lines[#lines + 1] = "uri: " .. item.uri
      end
    end
    view.context_folds[#view.context_folds + 1] = {
      first = start_line,
      last = start_line + #lines - 1,
    }
  end
  local first_prompt_line = start_line + #lines
  for _, line in ipairs(nvim.split(text, "\n", { plain = true })) do
    lines[#lines + 1] = "> " .. line
  end
  return lines, first_prompt_line
end

---@param view louiselm.ui.ChatBuffer
---@param text string
---@param contexts louiselm.ui.ContextItem[]
---@return integer line_count
local function replace_submitted_prompt(view, text, contexts)
  local previous_folds = #view.context_folds
  local lines, first_prompt_line = submitted_layout(view, text, contexts, view.prompt_line)
  nvim.api.nvim_buf_set_lines(view.buffer, view.prompt_line, -1, false, lines)
  for index = previous_folds + 1, #view.context_folds do
    anchor_fold(view, view.context_folds[index])
  end
  mark_submitted_prompt(view, first_prompt_line, view.prompt_line + #lines)
  apply_incremental_folds(view, view.window, view.context_folds, view.fold_counts)
  return #lines
end

---@param view louiselm.ui.ChatBuffer
---@return integer line
local function current_prompt_line(view)
  view:reconcile()
  return view.prompt_line
end

---Reconcile Lua-side indexes after undo moved the prompt marker.
---@param self louiselm.ui.ChatBuffer
function Buffer:reconcile()
  -- Undo restores the extmark but not these Lua-side indexes.
  local position = nvim.api.nvim_buf_get_extmark_by_id(self.buffer, self.prompt_namespace, self.prompt_mark, {})
  if #position ~= 2 or position[1] == self.prompt_line then
    return
  end
  self.prompt_line = position[1]
  self.transcript_tail = self.prompt_line - 1
  self:reset_response()
  self.reply = nil
  self.trailing_blank = false
  self.thought_run = nil
  self.tool_fold_run = nil
  -- Retain surviving row identities without letting late updates hit the draft.
  self.tool_lines, self.tool_ids = resolve_rows(self, self.tool_marks)
  self.compaction_lines, self.compaction_ids = resolve_rows(self, self.compaction_marks)
end

---Read the editable prompt after resolving its undo-restored extmark.
---@param self louiselm.ui.ChatBuffer
---@return string text Without prompt chevrons.
function Buffer:prompt_text()
  local lines = nvim.api.nvim_buf_get_lines(self.buffer, current_prompt_line(self), -1, false)
  for index, line in ipairs(lines) do
    if line:sub(1, 2) == "> " then
      lines[index] = line:sub(3)
    elseif index == 1 and line:sub(1, 1) == ">" then
      -- Typing with `i` on the marker's space moves that space after the text.
      lines[index] = line:sub(2)
    end
  end
  return table.concat(lines, "\n")
end

---@param view louiselm.ui.ChatBuffer
---@param text string
---@return integer line_count
local function replace_prompt(view, text)
  local prompt_line = current_prompt_line(view)
  local lines = nvim.split(text, "\n", { plain = true })
  for index, line in ipairs(lines) do
    lines[index] = "> " .. line
  end
  nvim.api.nvim_buf_set_lines(view.buffer, prompt_line, -1, false, lines)
  mark_prompt(view, prompt_line)
  return #lines
end

---@param value unknown
---@return string
local function tool_id(value)
  if type(value) == "table" then
    if type(value.toolCallId) == "string" and value.toolCallId ~= "" then
      return value.toolCallId
    end
    if type(value.tool_call_id) == "string" and value.tool_call_id ~= "" then
      return value.tool_call_id
    end
  end
  return "unknown"
end

---@param value unknown
---@return boolean has_image Whether an ACP tool payload contains an image block.
local function tool_has_image(value)
  if type(value) ~= "table" then
    return false
  end
  if value.type == "image" then
    return true
  end
  for _, nested in pairs(value) do
    if tool_has_image(nested) then
      return true
    end
  end
  return false
end

---@param value unknown
---@param title string? Tool title from this update or its preceding start event.
---@return string? text
local function terminal_completion_text(value, title)
  if type(value) ~= "table" or title ~= "task_complete" then
    return nil
  end
  local raw_output = value.rawOutput
  if type(raw_output) ~= "table" or type(raw_output.content) ~= "string" or raw_output.content == "" then
    return nil
  end
  return raw_output.content
end

---@param view louiselm.ui.ChatBuffer
---@param lines string[]
---@return integer insertion_line
local function insert_transcript(view, lines)
  local replacement = {}
  for _, line in ipairs(lines) do
    for _, part in ipairs(nvim.split(line, "\n", { plain = true })) do
      replacement[#replacement + 1] = part
    end
  end
  local insertion_line = view.transcript_tail == nil and view.prompt_line or view.transcript_tail + 1
  nvim.api.nvim_buf_set_lines(view.buffer, insertion_line, insertion_line, false, replacement)
  view.transcript_tail = insertion_line + #replacement - 1
  mark_prompt(view, view.prompt_line + #replacement)
  return insertion_line
end

---Render a dispatched queued entry before the unrelated editable draft.
---@param self louiselm.ui.ChatBuffer
---@param text string
---@param contexts louiselm.ui.ContextItem[]
function Buffer:queued_prompt(text, contexts)
  local insertion = self.transcript_tail == nil and self.prompt_line or self.transcript_tail + 1
  local previous_folds = #self.context_folds
  local lines, prompt_start = submitted_layout(self, text, contexts, insertion)
  local last = insertion + #lines
  lines[#lines + 1] = ""
  insert_transcript(self, lines)
  for index = previous_folds + 1, #self.context_folds do
    anchor_fold(self, self.context_folds[index])
  end
  mark_submitted_prompt(self, prompt_start, last)
  apply_incremental_folds(self, self.window, self.context_folds, self.fold_counts)
end

---@param view louiselm.ui.ChatBuffer
---@param line integer Zero-based answer row.
local function mark_reply(view, line)
  local reply = view.reply
  if reply then
    reply.mark = nvim.api.nvim_buf_set_extmark(view.buffer, view.reply_namespace, line, 0, {
      id = reply.mark,
      end_row = line + 1,
      end_col = 0,
      end_right_gravity = false,
      invalidate = true,
    })
  end
end

local function first_nonblank(first, lines)
  for index, line in ipairs(lines) do
    if line:find("%S") then
      return first + index - 1
    end
  end
end

---Render a terminal-completion tool's retained text inline unless that exact
---text was already streamed during the current turn.
---@param view louiselm.ui.ChatBuffer
---@param text string
local function flush_terminal_completion(view, text)
  if view.turn_prose:find(text, 1, true) ~= nil then
    return
  end
  local lines = {}
  if view.last_block_kind == "tool" or view.last_block_kind == "reasoning" then
    lines[#lines + 1] = ""
  end
  nvim.list_extend(lines, nvim.split(text, "\n", { plain = true }))
  lines[#lines + 1] = ""
  local first = insert_transcript(view, lines)
  local answer = first_nonblank(first, lines)
  if answer then
    mark_reply(view, answer)
  end
  if view.decorations then
    view.decorations:answer(view.buffer, first + (lines[1] == "" and 1 or 0))
  end
  view.last_block_kind = "prose"
  view.trailing_blank = true
end

---Insert a usage row with its surrounding separators.
---@param self louiselm.ui.ChatBuffer
---@param line string
function Buffer:usage(line)
  local insertion_line = self.transcript_tail == nil and self.prompt_line or self.transcript_tail + 1
  local before = insertion_line > 0
      and nvim.api.nvim_buf_get_lines(self.buffer, insertion_line - 1, insertion_line, false)[1]
    or nil
  local after = nvim.api.nvim_buf_get_lines(self.buffer, insertion_line, insertion_line + 1, false)[1]
  local lines = {}
  if before ~= nil and before ~= "" then
    lines[#lines + 1] = ""
  end
  lines[#lines + 1] = line
  if after ~= nil and after ~= "" then
    lines[#lines + 1] = ""
  end
  insert_transcript(self, lines)
end

---Collect the Normal-mode navigation targets in the transcript history above
---the live prompt, in document order. A `prompt` target is the first line of
---each range recorded at a trusted user-prompt render boundary. Reply rows
---are recorded by the renderer, independent of how their text looks.
---Usage/diagnostic rows exclude submitted context, prompts and thinking.
---Activity targets are thinking headers and the first row of each tool run,
---including single tools and reasoning that has not become a fold yet.
---@param view louiselm.ui.ChatBuffer
---@param kind string "prompt", "reply", "usage", "diagnostic" or "activity"
---@return integer[] targets Zero-based lines in document order.
local function navigation_targets(view, kind)
  local stop = current_prompt_line(view)
  local targets = {}
  if kind == "reply" then
    for _, mark in ipairs(nvim.api.nvim_buf_get_extmarks(view.buffer, view.reply_namespace, 0, -1, { details = true })) do
      if not mark[4].invalid and mark[2] < stop then
        targets[#targets + 1] = mark[2]
      end
    end
    return targets
  end
  local lines = nvim.api.nvim_buf_get_lines(view.buffer, 0, stop, false)
  local prompt_lines = {}
  local prompt_starts = {}
  for _, mark in ipairs(nvim.api.nvim_buf_get_extmarks(view.buffer, view.prompt_namespace, 0, -1, { details = true })) do
    local details = mark[4]
    if details.end_row ~= nil and details.invalid ~= true then
      prompt_starts[mark[2]] = true
      for line = mark[2], details.end_row - 1 do
        prompt_lines[line] = true
      end
    end
  end
  local thinking_lines = {}
  local thinking_starts = {}
  for _, fold in ipairs(view.thought_folds) do
    if resolve_fold(view, fold) then
      thinking_starts[fold.first] = true
      for line = fold.first, fold.last do
        thinking_lines[line] = true
      end
    end
  end
  local run = view.thought_run
  if run ~= nil then
    thinking_starts[run.first] = true
    for line = run.first, run.last do
      thinking_lines[line] = true
    end
  end
  local in_context_block = false
  for index, line in ipairs(lines) do
    local zero_based = index - 1
    if line:sub(1, #CONTEXTS_HEADER_PREFIX) == CONTEXTS_HEADER_PREFIX then
      in_context_block = true
    elseif prompt_lines[zero_based] then
      in_context_block = false
      if prompt_starts[zero_based] and kind == "prompt" then
        targets[#targets + 1] = zero_based
      end
    else
      local text = line:match("^%s*(.*)$")
      if not in_context_block then
        if
          kind == "activity"
          and (thinking_starts[zero_based] or (view.tool_ids[zero_based] and not view.tool_ids[zero_based - 1]))
        then
          targets[#targets + 1] = zero_based
        elseif
          not thinking_lines[zero_based]
          and not view.tool_ids[zero_based]
          and (
            (kind == "usage" and text:sub(1, 8) == "[usage] ")
            or (kind == "diagnostic" and (text:sub(1, 6) == "Error:" or text:sub(1, 8) == "Warning:"))
          )
        then
          targets[#targets + 1] = zero_based
        end
      end
    end
  end
  return targets
end

---Move the cursor to the count-th target of `kind` in `direction` from the
---cursor. A motion with no further target is a silent no-op; landing is on
---the target's first non-blank column.
---@param view louiselm.ui.ChatBuffer
---@param kind string "prompt", "reply", "usage", "diagnostic" or "activity"
---@param direction integer 1 forward, -1 backward
---@param count integer
local function navigate_transcript(view, kind, direction, count)
  local targets = navigation_targets(view, kind)
  local cursor_line = nvim.api.nvim_win_get_cursor(0)[1] - 1
  local remaining = count
  local selected
  if direction > 0 then
    for _, target in ipairs(targets) do
      if target > cursor_line then
        remaining = remaining - 1
        if remaining == 0 then
          selected = target
          break
        end
      end
    end
  else
    for index = #targets, 1, -1 do
      local target = targets[index]
      if target < cursor_line then
        remaining = remaining - 1
        if remaining == 0 then
          selected = target
          break
        end
      end
    end
  end
  if selected == nil then
    return
  end
  local line = nvim.api.nvim_buf_get_lines(view.buffer, selected, selected + 1, false)[1] or ""
  nvim.api.nvim_win_set_cursor(0, { selected + 1, #(line:match("^%s*")) })
end

---Append diagnostic or transcript rows, preserving the editable prompt.
---@param self louiselm.ui.ChatBuffer
---@param lines string[]
function Buffer:append(lines)
  insert_transcript(self, lines)
end

---Replace the editable prompt and retain its boundary marker.
---@param self louiselm.ui.ChatBuffer
---@param text string Including any caller-owned context prefix.
function Buffer:replace_prompt(text)
  replace_prompt(self, text)
end

---Finish the current reasoning paragraph and restore its fold.
---@param self louiselm.ui.ChatBuffer
function Buffer:close_reasoning()
  close_thought_fold_run(self)
end

---Clear the queued-prompt indicator without changing semantic draft content.
---@param self louiselm.ui.ChatBuffer
function Buffer:clear_queue_indicator()
  if self.queue_mark ~= nil and nvim.api.nvim_buf_is_valid(self.buffer) then
    nvim.api.nvim_buf_del_extmark(self.buffer, self.queue_namespace, self.queue_mark)
  end
  self.queue_mark = nil
end

---Show the Session queue without treating the editable prompt as submitted.
---@param self louiselm.ui.ChatBuffer
---@param count integer
---@param paused boolean
function Buffer:queue_indicator(count, paused)
  self:clear_queue_indicator()
  self.queue_mark = nvim.api.nvim_buf_set_extmark(self.buffer, self.queue_namespace, self.prompt_line, -1, {
    virt_text = { { string.format("%d waiting%s · :LouiselmQueue", count, paused and " · paused" or ""), "Comment" } },
    virt_text_pos = "eol",
  })
end

---Render a changed context prefix without changing the caller's draft content.
---@param self louiselm.ui.ChatBuffer
---@param prefix string New visible prefix.
---@param text string Reconciled user text without context chips.
function Buffer:set_prefix(prefix, text)
  replace_prompt(self, prefix .. text)
  if nvim.api.nvim_get_current_buf() == self.buffer then
    nvim.api.nvim_win_set_cursor(0, { self.prompt_line + 1, 2 + #prefix })
  end
end

---Render an accepted prompt, its submitted contexts and the next editable prompt.
---@param self louiselm.ui.ChatBuffer
---@param text string
---@param contexts louiselm.ui.ContextItem[]
---@param next_prefix string Context prefix retained for slash prompts.
---@param focus boolean Whether to move the cursor when this buffer is current.
function Buffer:accept_prompt(text, contexts, next_prefix, focus)
  local prompt_line_count = replace_submitted_prompt(self, text, contexts)
  local response_line = self.prompt_line + prompt_line_count
  nvim.api.nvim_buf_set_lines(self.buffer, response_line, response_line, false, { "", "> " .. next_prefix })
  self.transcript_tail = response_line
  mark_prompt(self, response_line + 1)
  if focus and nvim.api.nvim_get_current_buf() == self.buffer then
    nvim.api.nvim_win_set_cursor(0, { self.prompt_line + 1, 2 + #next_prefix })
  end
end

---Insert or patch a compaction row without disturbing later streamed prose.
---@param self louiselm.ui.ChatBuffer
---@param entity louiselm.session.Compaction Validated Session snapshot.
---@return boolean inserted Whether this is a new timeline boundary.
function Buffer:compaction(entity)
  local view = self
  local text = "[compaction] "
    .. single_line(entity.id)
    .. " ("
    .. single_line(entity.status)
    .. ") — :LouiselmInspectTool"
  local line = view.compaction_lines[entity.id]
  if line ~= nil then
    set_line(view, line, text)
    anchor_row(view, view.compaction_marks, entity.id, line)
    return false
  else
    close_thought_fold_run(view)
    close_tool_fold_run(view)
    line = insert_transcript(view, { text })
    view.compaction_lines[entity.id] = line
    view.compaction_ids[line] = entity.id
    anchor_row(view, view.compaction_marks, entity.id, line)
    view:reset_response()
    return true
  end
end

local function message_phase(data)
  local meta = type(data) == "table" and data._meta
  if type(meta) ~= "table" then
    return nil
  end
  local air = type(meta.jetbrains) == "table" and meta.jetbrains.air
  local first, second = field(air, "phase"), field(meta.codex, "phase")
  if first == "commentary" or second == "commentary" then
    return "commentary"
  elseif first == "final_answer" or second == "final_answer" then
    return "final_answer"
  end
  return nil
end

---@param view louiselm.ui.ChatBuffer
---@param data unknown
---@param text string
local function render_prose(view, data, text)
  view.turn_prose = view.turn_prose .. text
  close_tool_fold_run(view)
  close_thought_fold_run(view)
  local id, phase = field(data, "messageId"), message_phase(data)
  local message, reply = view.message, view.reply
  -- A peer can start a new message without a tool or a newline. Missing
  -- metadata on a later chunk does not end the current message.
  if not message or (id and id ~= message.id) or (phase and phase ~= message.phase) then
    message = { id = id, phase = phase }
    view.message = message
    if reply then
      reply.candidate = nil
    end
  end
  -- Hold trailing newlines until more text follows within this message.
  text = (message.breaks or "") .. text
  local body = text:gsub("\n+$", "")
  message.breaks = text:sub(#body + 1)
  if body == "" then
    return
  end
  local lines = nvim.split(body, "\n", { plain = true })
  local first = message.tail
  if first == nil then
    if view.last_block_kind == "tool" or view.last_block_kind == "reasoning" then
      insert_transcript(view, { "" })
    end
    lines[#lines + 1] = ""
    first = insert_transcript(view, lines)
    if view.decorations then
      view.decorations:answer(view.buffer, first)
    end
    message.tail = first + #lines - 2
    view.last_block_kind = "prose"
    view.trailing_blank = true
  else
    -- Append without replacing the row carrying the answer mark.
    nvim.api.nvim_buf_set_text(view.buffer, first, -1, first, -1, lines)
    message.tail = first + #lines - 1
    view.transcript_tail = message.tail + 1
    mark_prompt(view, view.prompt_line + #lines - 1)
  end
  if reply and not reply.mark and not reply.candidate and message.phase ~= "commentary" then
    reply.candidate = first_nonblank(first, lines)
    if reply.candidate and message.phase == "final_answer" then
      mark_reply(view, reply.candidate)
    end
  end
end

---Apply one already-scheduled streaming event; never records or queues Session events.
---@param self louiselm.ui.ChatBuffer
---@param event louiselm.session.GenericEvent User/prose/reasoning chunk or tool update.
---@param replay_active? boolean Whether user chunks belong to loaded history.
---@param continuing_prompt? boolean Whether this user chunk extends the current replayed prompt.
function Buffer:render(event, replay_active, continuing_prompt)
  local view = self
  if event.type == "user_chunk" then
    local text = chunk_text(event.data)
    if text == nil then
      return
    end
    local lines = nvim.split(text, "\n", { plain = true })
    for index, line in ipairs(lines) do
      lines[index] = "> " .. line
    end
    local prompt_line_count = #lines
    lines[#lines + 1] = ""
    local insertion_line = insert_transcript(view, lines)
    local first_prompt_line = insertion_line
    local prompt_mark
    if continuing_prompt and view.replay_prompt_mark ~= nil then
      local position = nvim.api.nvim_buf_get_extmark_by_id(
        view.buffer,
        view.prompt_namespace,
        view.replay_prompt_mark,
        { details = true }
      )
      local details = position[3]
      if #position == 3 and type(details) == "table" and details.invalid ~= true then
        first_prompt_line = position[1]
        prompt_mark = view.replay_prompt_mark
      end
    end
    local mark = mark_submitted_prompt(view, first_prompt_line, insertion_line + prompt_line_count, prompt_mark)
    if replay_active then
      view.replay_prompt_mark = mark
    end
  elseif event.type == "chunk" then
    local text = chunk_text(event.data, true)
    if text ~= nil then
      render_prose(view, event.data, text)
    end
  elseif event.type == "thought_chunk" then
    local text = chunk_text(event.data)
    if text == nil or text == "" then
      return
    end
    view.pending_terminal_completion = nil
    close_tool_fold_run(view)
    local run = view.thought_run
    if run == nil then
      -- A reasoning paragraph starts with a `[thinking]` header; its content lines
      -- are folded beneath the header once the paragraph ends (the assistant's
      -- answer, a tool call, or the turn boundary). Until then it streams like a
      -- response: later chunks append to the paragraph's last content line.
      local lines = { "[thinking]" }
      if view.last_block_kind == "prose" and not view.trailing_blank then
        table.insert(lines, 1, "")
      end
      insert_transcript(view, lines)
      run = { first = view.transcript_tail, last = view.transcript_tail }
      view.thought_run = run
      -- Inserting below the submitted prompt invalidates its response bookkeeping,
      -- exactly like a tool paragraph does.
      view.message = nil
      view.last_block_kind = "reasoning"
    end
    if run.last == run.first then
      local lines = nvim.split(text, "\n", { plain = true })
      nvim.api.nvim_buf_set_lines(view.buffer, run.first + 1, run.first + 1, false, lines)
      run.last = run.first + #lines
      view.transcript_tail = run.last
      mark_prompt(view, view.prompt_line + #lines)
    else
      local current = nvim.api.nvim_buf_get_lines(view.buffer, run.last, run.last + 1, false)[1] or ""
      local lines = nvim.split(current .. text, "\n", { plain = true })
      nvim.api.nvim_buf_set_lines(view.buffer, run.last, run.last + 1, false, lines)
      local added = #lines - 1
      run.last = run.last + added
      view.transcript_tail = run.last
      mark_prompt(view, view.prompt_line + added)
    end
  elseif event.type == "tool_call_started" or event.type == "tool_call_finished" then
    close_thought_fold_run(view)
    local status = field(event.data, "status")
    local id = tool_id(event.data)
    local line = view.tool_lines[id]
    local meta = type(event.data) == "table" and event.data._meta
    local name = field(type(meta) == "table" and meta.claudeCode, "toolName") or field(event.data, "toolName")
    if name then
      name = nvim.trim(single_line(name))
      if name ~= "" then
        view.tool_names[id] = nvim.fn.strcharpart(name, 0, TOOL_TITLE_CHARS + 1)
      end
    end
    local new_title = field(event.data, "title")
    if new_title ~= nil then
      view.tool_titles[id] = single_line(new_title)
    end
    local title = view.tool_titles[id]
    -- Markdown parses even folded rows. Bound the caption before its first
    -- write and keep the full title for completion text and standalone folds.
    name = view.tool_names[id]
    local detail = title or name or "Tool"
    if name and title and title ~= name and not nvim.startswith(title, name .. ":") then
      detail = name .. ": " .. title
    end
    local prefix = nvim.fn.strcharpart(detail, 0, TOOL_TITLE_CHARS)
    detail = prefix .. (#prefix < #detail and "…" or "")
    local completion_text
    local started = event.type == "tool_call_started"
    local label
    if event.tool_result then
      status = event.tool_result.outcome
      label = Status.tool_label(event.tool_result, event.data.content)
    elseif type(event.data) == "table" and event.data.status == nil and view.tool_labels[id] then
      status, label = view.tool_statuses[id], view.tool_labels[id]
    else
      status, label = Status.tool_status(status)
    end
    view.tool_statuses[id], view.tool_labels[id] = status, label
    if event.tool_result or (type(event.data) == "table" and event.data.status ~= nil) then
      local code = event.tool_result and event.tool_result.exit_code
      local success = status == "completed" and (code == nil or code == 0)
      if line and view.tool_success[id] and not success then
        reveal_tool(view, line)
      end
      view.tool_success[id] = success
    end
    local compact = view.tool_indent ~= "" and view.tool_success[id]
    local line_text = view.tool_indent .. (compact and label .. " " .. detail or detail .. "  " .. label)
    if not started and status == "completed" then
      completion_text = terminal_completion_text(event.data, title)
      if tool_has_image(event.data) then
        line_text = line_text .. " · image result — use :LouiselmInspectTool"
      end
    end
    -- Replay can send more updates even after a completed tool_call.
    if line ~= nil and line < nvim.api.nvim_buf_line_count(view.buffer) then
      if new_title ~= nil and title ~= nil and view.tool_ids[line + 1] == id then
        nvim.api.nvim_buf_set_lines(view.buffer, line + 1, line + 2, false, { view.tool_indent .. "  " .. title })
      end
      set_line(view, line, line_text)
      if started then
        view.last_block_kind = "tool"
      end
    else
      local lines = { line_text }
      -- Indented code cannot interrupt a Markdown paragraph. A tool group
      -- needs a separator only when the previous block ends in nonblank text.
      local tail = view.transcript_tail
      local separate = view.last_block_kind == "prose" and not view.trailing_blank
      if view.tool_indent ~= "" and tail ~= nil and not view.tool_ids[tail] then
        separate = nvim.api.nvim_buf_get_lines(view.buffer, tail, tail + 1, false)[1] ~= ""
      end
      if separate then
        table.insert(lines, 1, "")
      end
      insert_transcript(view, lines)
      view.tool_lines[id] = view.transcript_tail
      view.tool_ids[view.transcript_tail] = id
      record_tool_line(view, view.transcript_tail)
      view.last_block_kind = "tool"
    end
    if completion_text ~= nil then
      -- Copilot in Autopilot can emit the completed task_complete update after
      -- turn_done already ran (louiselm-zufj): that flush point will not fire
      -- again for this turn, so a late completion must flush immediately here.
      if view.turn_done_fired then
        flush_terminal_completion(view, completion_text)
      else
        view.pending_terminal_completion = completion_text
      end
    end
    local tool_line = view.tool_lines[id]
    if tool_line ~= nil then
      anchor_row(view, view.tool_marks, id, tool_line)
    end
    view.message = nil
  end
end

-- Neovim keeps manual folds for hidden buffers. A removed tool fold can
-- reappear over the draft when the review closes. Retire only the cut suffix.
local function restore_folds(view, win)
  local first = view.rewind_lines[win]
  if not first then
    return
  end
  view.rewind_lines[win] = nil
  nvim.api.nvim_win_call(win, function()
    local saved = nvim.fn.winsaveview()
    for line = first + 1, nvim.api.nvim_buf_line_count(view.buffer) do
      if nvim.fn.foldlevel(line) > 0 then
        nvim.api.nvim_win_set_cursor(win, { line, 0 })
        nvim.cmd("normal! zD")
      end
    end
    nvim.fn.winrestview(saved)
  end)
  apply_incremental_folds(view, win, view.context_folds, view.fold_counts)
  apply_incremental_folds(view, win, view.tool_folds, view.tool_fold_counts)
  apply_thought_folds(view, win)
end

---Drop the rewound suffix at trusted prompt marks, including submitted context.
---A late attachment may only have rendered the end of the conversation.
---@param self louiselm.ui.ChatBuffer
---@param count integer Number of removed prompts.
function Buffer:rewind(count)
  self:reconcile()
  local prompts = navigation_targets(self, "prompt")
  local first = prompts[#prompts - count + 1] or HEADER_LINE_COUNT + 1
  for _, fold in ipairs(self.context_folds) do
    if resolve_fold(self, fold) and fold.last + 1 == first then
      first = fold.first
    end
  end
  for _, folds in ipairs({ self.context_folds, self.tool_folds, self.thought_folds }) do
    for i = #folds, 1, -1 do
      if folds[i].first >= first then
        table.remove(folds, i)
      end
    end
  end
  for win, n in pairs(self.fold_counts) do
    self.fold_counts[win] = math.min(n, #self.context_folds)
  end
  for win, n in pairs(self.tool_fold_counts) do
    self.tool_fold_counts[win] = math.min(n, #self.tool_folds)
    self.rewind_lines[win] = math.min(first, self.rewind_lines[win] or first)
  end
  for id, line in pairs(self.tool_lines) do
    if line >= first then
      self.tool_marks[id], self.tool_success[id], self.tool_titles[id] = nil, nil, nil
      self.tool_labels[id], self.tool_names[id], self.tool_statuses[id] = nil, nil, nil
    end
  end
  self.pending_terminal_completion, self.replay_prompt_mark = nil, nil
  nvim.api.nvim_buf_clear_namespace(self.buffer, self.fold_namespace, first, self.prompt_line)
  nvim.api.nvim_buf_clear_namespace(self.buffer, self.prompt_namespace, first, self.prompt_line)
  nvim.api.nvim_buf_clear_namespace(self.buffer, self.reply_namespace, first, self.prompt_line)
  nvim.api.nvim_buf_set_lines(self.buffer, first, self.prompt_line, false, {})
  self:reconcile()
  self:reset_response()
  for _, win in ipairs(nvim.fn.win_findbuf(self.buffer)) do
    restore_folds(self, win)
  end
end

---Close folds, flush terminal text and settle an unlabelled answer at completion.
---@param self louiselm.ui.ChatBuffer
---@param cancelled? boolean A cancelled turn cannot promote unlabelled progress.
function Buffer:finish_turn(cancelled)
  self.failed_send_tick = nil
  close_tool_fold_run(self)
  close_thought_fold_run(self)
  local terminal_completion = self.pending_terminal_completion
  self.pending_terminal_completion = nil
  if terminal_completion ~= nil then
    flush_terminal_completion(self, terminal_completion)
  end
  local reply = self.reply
  if not cancelled and reply and not reply.mark and reply.candidate then
    mark_reply(self, reply.candidate)
  end
  self.turn_done_fired = true
end

---Forget active response coordinates after completion or error.
---@param self louiselm.ui.ChatBuffer
function Buffer:reset_response()
  self.message = nil
  self.last_block_kind = nil
end

---Keep a single display-only hint below the final line, outside the editable text.
---@param self louiselm.ui.ChatBuffer
---@param message string Existing diagnostic including its prefix.
---@param send? boolean Whether this is a known failed send.
---@return integer first Zero-based first row of the message.
function Buffer:failure(message, send)
  local first = insert_transcript(self, { message })
  local last = self.transcript_tail
  nvim.api.nvim_buf_set_extmark(self.buffer, nvim.api.nvim_create_namespace("louiselm.chat.bug_report"), last, 0, {
    id = 1,
    end_row = last + 1,
    end_right_gravity = false,
    invalidate = true,
    undo_restore = false,
    virt_lines = { { { BugReport.HINT, "Comment" } } },
  })
  if send and self.buffer == nvim.api.nvim_get_current_buf() then
    self.failed_send_tick = nvim.api.nvim_buf_get_changedtick(self.buffer)
  end
  return first
end

---Render a Session error and stop the current streaming paragraph.
---@param self louiselm.ui.ChatBuffer
---@param message string
function Buffer:error(message)
  self.pending_terminal_completion = nil
  self.reply = nil
  close_thought_fold_run(self)
  local line = self:failure("Error: " .. message)
  nvim.api.nvim_buf_set_extmark(self.buffer, nvim.api.nvim_create_namespace("louiselm.chat.errors"), line, 0, {
    end_row = self.transcript_tail + 1,
    end_col = 0,
    invalidate = true,
    hl_group = "LouiselmStatusError",
    end_right_gravity = false,
  })
  self:reset_response()
end

---Return the tool ID under the current cursor, or nil for non-tool rows.
---@param self louiselm.ui.ChatBuffer
---@return string? id
function Buffer:tool_at_cursor()
  local cursor = nvim.api.nvim_win_get_cursor(0)
  return self.tool_ids[cursor[1] - 1]
end

---Return the compaction ID under the cursor, or nil on another row.
---@param self louiselm.ui.ChatBuffer
---@return string? id
function Buffer:compaction_at_cursor()
  local cursor = nvim.api.nvim_win_get_cursor(self.window)
  return self.compaction_ids[cursor[1] - 1]
end

---Show this buffer in the selected window and install its context/tool folds.
---@param self louiselm.ui.ChatBuffer
---@param window integer Normal window chosen by Chat.
---@param start_insert boolean Whether to enter Insert mode when a UI is attached.
function Buffer:show(window, start_insert)
  self:reconcile()
  self.window = window
  nvim.api.nvim_set_current_win(window)
  nvim.api.nvim_win_set_buf(window, self.buffer)
  if self.tool_indent ~= "" and self.tool_fold_counts[window] == nil then
    local options = nvim.wo[window][0]
    options.conceallevel = 1
    options.concealcursor = "nc"
  end
  nvim.api.nvim_win_set_cursor(window, { self.prompt_line + 1, 2 })
  if start_insert and #nvim.api.nvim_list_uis() > 0 then
    nvim.cmd.startinsert()
    nvim.api.nvim_win_set_cursor(window, { self.prompt_line + 1, 2 })
  end
  apply_incremental_folds(self, self.window, self.context_folds, self.fold_counts)
  apply_incremental_folds(self, self.window, self.tool_folds, self.tool_fold_counts)
  apply_thought_folds(self, self.window)
end

---Delete the owned buffer and its buffer-local handlers; safe to repeat.
---@param self louiselm.ui.ChatBuffer
function Buffer:dispose()
  self:clear_queue_indicator()
  if nvim.api.nvim_buf_is_valid(self.buffer) then
    nvim.api.nvim_buf_delete(self.buffer, { force = true })
  end
end

local function complete_command(view, options)
  local cursor = nvim.api.nvim_win_get_cursor(0)
  local line = nvim.api.nvim_get_current_line()
  local prefix = "> " .. options.prompt_prefix()
  local typed = line:sub(#prefix + 1)
  if
    not nvim.startswith(line, prefix)
    or not typed:match("^/%S*$")
    or cursor[2] ~= #line
    or cursor[1] ~= current_prompt_line(view) + 1
    or nvim.fn.complete_info({ "mode" }).mode ~= ""
  then
    return
  end
  local matches = {}
  for _, command in ipairs(options.commands()) do
    local word = "/" .. command.name
    if nvim.startswith(word, typed) and word ~= typed and not word:find("[%s%c]") then
      matches[#matches + 1] = { word = word, menu = command.description:gsub("%c", " ") }
    end
  end
  if #matches == 0 then
    return
  end
  local flags = nvim.opt.completeopt:get()
  -- complete() otherwise inserts the first match immediately, even for "/".
  if not nvim.list_contains(flags, "noselect") and not nvim.list_contains(flags, "noinsert") then
    table.insert(matches, 1, { word = typed, menu = "Keep typing" })
  end
  nvim.fn.complete(#prefix + 1, matches)
end

---@param buffer integer
---@param state louiselm.session.State Initial Session snapshot.
---@param options louiselm.ui.ChatBufferOptions Host callbacks and display settings.
---@return louiselm.ui.ChatBuffer buffer
local function configure(buffer, state, options)
  local window = nvim.api.nvim_get_current_win()
  -- Setting a name that belongs to an unloaded buffer can wipe that buffer.
  local occupied = {}
  for _, existing in ipairs(nvim.api.nvim_list_bufs()) do
    occupied[nvim.api.nvim_buf_get_name(existing)] = true
  end
  local base = "louiselm://" .. state.id
  local name, suffix = base, buffer
  while occupied[name] do
    name = base .. "/view-" .. suffix
    suffix = suffix + 1
  end
  nvim.api.nvim_buf_set_name(buffer, name)
  nvim.api.nvim_set_option_value("buftype", "nofile", { buf = buffer })
  nvim.api.nvim_set_option_value("bufhidden", "hide", { buf = buffer })
  nvim.api.nvim_set_option_value("swapfile", false, { buf = buffer })
  -- Not the literal "markdown": that filetype is what third-party
  -- filetype-keyed integrations (image.nvim's markdown integration, at
  -- least) key off of, and they cannot tell this live, ever-growing
  -- transcript apart from a real markdown file a user is editing -- causing
  -- e.g. a full buffer re-parse on every keystroke looking for images that
  -- will never exist here. Highlighting is attached explicitly below,
  -- decoupled from `filetype`, so this buffer opts back into only what it
  -- actually wants.
  nvim.api.nvim_set_option_value("filetype", "louiselm-session", { buf = buffer })
  nvim.treesitter.language.register("markdown", "louiselm-session")
  if options.markdown_highlighting and not options.replay_active then
    nvim.treesitter.start(buffer, "markdown")
  end
  local header = Status.session_header(state)
  local notice = state.temporary and "Temporary · No Codex transcript or Resume · Other records and files may remain"
    or ""
  local initial_lines = nvim.list_extend(header, { notice, "> " })
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, initial_lines)

  local view = setmetatable({
    buffer = buffer,
    window = window,
    prompt_line = HEADER_LINE_COUNT + 1,
    transcript_tail = nil,
    reply_namespace = nvim.api.nvim_create_namespace("louiselm.chat.reply"),
    turn_prose = "",
    turn_done_fired = false,
    last_block_kind = nil,
    trailing_blank = false,
    tool_indent = options.markdown_highlighting and "    " or "",
    tool_lines = {},
    tool_ids = {},
    tool_marks = {},
    compaction_lines = {},
    compaction_ids = {},
    compaction_marks = {},
    tool_labels = {},
    tool_statuses = {},
    tool_names = {},
    tool_success = {},
    tool_titles = {},
    context_folds = {},
    fold_counts = {},
    rewind_lines = {},
    tool_folds = {},
    tool_fold_counts = {},
    tool_fold_run = nil,
    thought_folds = {},
    fold_namespace = nvim.api.nvim_create_namespace("louiselm.chat.folds"),
    thought_run = nil,
    queue_mark = nil,
    queue_namespace = nvim.api.nvim_create_namespace("louiselm.chat.queued_prompt"),
    replay_prompt_mark = nil,
    prompt_namespace = nvim.api.nvim_create_namespace("louiselm.chat.prompt"),
    header_namespace = nvim.api.nvim_create_namespace("louiselm.chat.header"),
  }, Buffer)
  if options.markdown_highlighting then
    -- Level one keeps fenced lines. Reveal Markdown punctuation everywhere
    -- including the draft. Only the higher-priority success icon wins.
    nvim.api.nvim_buf_set_extmark(buffer, view.fold_namespace, 0, 0, {
      end_row = #initial_lines,
      end_col = 0,
      right_gravity = false,
      -- Keep the end at EOF when a prompt replacement includes the last row.
      end_right_gravity = true,
      conceal = false,
      priority = nvim.hl.priorities.treesitter + 1,
    })
  end
  mark_prompt(view, view.prompt_line)
  if options.commands then
    -- Trigger only on typing. TextChangedI also fires when Ctrl-E dismisses
    -- the menu, and InsertCharPre itself runs under textlock.
    nvim.api.nvim_create_autocmd("InsertCharPre", {
      buffer = buffer,
      callback = function()
        if
          nvim.v.char == "/"
          or nvim.startswith(nvim.api.nvim_get_current_line(), "> " .. options.prompt_prefix() .. "/")
        then
          nvim.schedule(function()
            if nvim.api.nvim_get_current_buf() == buffer and nvim.fn.mode() == "i" then
              complete_command(view, options)
            end
          end)
        end
      end,
    })
  end
  nvim.api.nvim_create_autocmd({ "BufLeave", "WinLeave", "FocusLost" }, {
    buffer = buffer,
    callback = function()
      view.failed_send_tick = nil
    end,
  })
  if options.decorations then
    view.decorations = options.decorations
    options.decorations:attach(view, state.agent)
  end
  nvim.api.nvim_buf_attach(buffer, false, {
    on_lines = function(_, _, _, _, last_line)
      if last_line > view.prompt_line then
        options.on_prompt_edit()
      end
    end,
  })
  nvim.keymap.set("n", "za", function()
    toggle_chat_fold()
  end, { buffer = buffer, silent = true, desc = "Toggle chat fold" })
  nvim.keymap.set("n", "]u", function()
    navigate_transcript(view, "prompt", 1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Next submitted prompt" })
  nvim.keymap.set("n", "[u", function()
    navigate_transcript(view, "prompt", -1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Previous submitted prompt" })
  nvim.keymap.set("n", "]r", function()
    navigate_transcript(view, "reply", 1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Next assistant reply" })
  nvim.keymap.set("n", "[r", function()
    navigate_transcript(view, "reply", -1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Previous assistant reply" })
  nvim.keymap.set("n", "]e", function()
    navigate_transcript(view, "usage", 1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Next usage entry" })
  nvim.keymap.set("n", "[e", function()
    navigate_transcript(view, "usage", -1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Previous usage entry" })
  nvim.keymap.set("n", "]E", function()
    navigate_transcript(view, "diagnostic", 1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Next error or warning" })
  nvim.keymap.set("n", "[E", function()
    navigate_transcript(view, "diagnostic", -1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Previous error or warning" })
  nvim.keymap.set("n", "]x", function()
    navigate_transcript(view, "activity", 1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Next tool run or thinking block" })
  nvim.keymap.set("n", "[x", function()
    navigate_transcript(view, "activity", -1, nvim.v.count1)
  end, { buffer = buffer, silent = true, desc = "Previous tool run or thinking block" })
  nvim.keymap.set("n", "<CR>", function()
    local prompt_line = current_prompt_line(view)
    if #nvim.api.nvim_list_uis() > 0 then
      nvim.cmd.startinsert()
    end
    -- Insert mode permits the position just past an empty prompt's prefix.
    nvim.api.nvim_win_set_cursor(0, { prompt_line + 1, 2 + #options.prompt_prefix() })
  end, { buffer = buffer, silent = true, desc = "Jump to the louiselm prompt" })
  nvim.api.nvim_create_autocmd("BufWinEnter", {
    buffer = buffer,
    callback = function()
      restore_folds(view, nvim.api.nvim_get_current_win())
    end,
  })
  nvim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    buffer = buffer,
    callback = options.on_enter,
    desc = "Mark viewed LouiseLM Session Attention as seen",
  })
  nvim.keymap.set("i", "<CR>", options.submit, { buffer = buffer, silent = true, desc = "Submit louiselm prompt" })
  return view
end

---Create the scratch buffer, coordinates, buffer-local handlers and navigation keys.
---@param state louiselm.session.State Initial Session snapshot.
---@param options louiselm.ui.ChatBufferOptions Host callbacks and display settings.
---@return louiselm.ui.ChatBuffer? buffer
---@return string? error_message Buffer creation failure.
function M.new(state, options)
  local buffer
  local ok, result = pcall(function()
    buffer = nvim.api.nvim_create_buf(false, true)
    return configure(buffer, state, options)
  end)
  if ok then
    return result
  end
  if buffer and nvim.api.nvim_buf_is_valid(buffer) then
    nvim.api.nvim_buf_delete(buffer, { force = true })
  end
  -- Autocommand exceptions can contain private text.
  local code = type(result) == "string" and result:match("Vim[^:]*:(E%d+):")
  return nil,
    "could not create the Chat buffer" .. (code and " (" .. code .. ")" or "") .. ". Check your buffer autocommands."
end

return M
