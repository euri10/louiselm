local Picker = require("louiselm.ui.picker")
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local M = {}
local api = nvim.api
local command = "LouiselmEditResend"

local function preview(text)
  return nvim.fn.strcharpart(text:gsub("%c", " "), 0, 64)
end

local function current(chat, view)
  return not chat.disposed
    and chat.views[chat.current_id] == view
    and not view.closing
    and not chat.decisions:is_active()
end

---Release this view's private edit buffer. Queued completions lose ownership.
---@param view louiselm.ui.ChatView
function M.close(view)
  local buffer = view.edit_buffer
  view.edit_buffer = nil
  if buffer and api.nvim_buf_is_valid(buffer) then
    api.nvim_buf_delete(buffer, { force = true })
  end
end

local function review(chat, view, choice)
  local buffer = api.nvim_create_buf(false, true)
  view.edit_buffer = buffer
  local pending, finished = false, false
  api.nvim_buf_set_name(buffer, "louiselm://edit-" .. view.renderer.buffer)
  nvim.bo[buffer].bufhidden = "hide"
  nvim.bo[buffer].swapfile = false
  api.nvim_buf_set_lines(buffer, 0, -1, false, nvim.split(choice.text, "\n", { plain = true }))
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buffer,
    callback = function()
      if view.edit_buffer == buffer then
        view.edit_buffer = nil
      end
    end,
  })
  local ns = api.nvim_create_namespace("louiselm.chat.edit")
  local range = choice.turn == choice.total and ("prompt %d"):format(choice.turn)
    or ("prompts %d–%d"):format(choice.turn, choice.total)
  local function hint(message, warning)
    api.nvim_buf_clear_namespace(buffer, ns, 0, -1)
    local lines = { { { message, "Title" } } }
    if finished then
      lines[#lines + 1] = { { "Copy draft with ggyG.  q  Close", "Comment" } }
    elseif warning then
      lines[#lines + 1] =
        { { "Replaces " .. range .. " and removes all replies and tools after the cut.", "WarningMsg" } }
      lines[#lines + 1] = { { "Background work may stop. File changes stay on disk.", "WarningMsg" } }
      lines[#lines + 1] =
        { { "Only this text will be sent. Your chat draft and staged context stay separate.", "Comment" } }
    end
    api.nvim_buf_set_extmark(buffer, ns, api.nvim_buf_line_count(buffer) - 1, 0, {
      right_gravity = false,
      virt_lines = lines,
    })
  end
  hint(("Edit prompt %d of %d    Ctrl-S  Review and resend    q  Cancel"):format(choice.turn, choice.total), true)
  local function close()
    if pending or view.edit_buffer ~= buffer then
      return
    end
    if api.nvim_get_current_buf() == buffer and api.nvim_buf_is_valid(view.renderer.buffer) then
      api.nvim_set_current_buf(view.renderer.buffer)
    end
    M.close(view)
    M.refresh(chat, view)
  end
  local function completed(outcome)
    if chat.disposed or view.edit_buffer ~= buffer then
      return
    end
    pending, finished = false, true
    if outcome == "sent" then
      close()
      return
    end
    nvim.bo[buffer].modifiable = true
    local message = outcome == "rewound"
        and "History rewound. Replacement did not finish. Check history before sending again."
      or outcome == "rejected" and "Agent rejected rewind. No replacement sent."
      or "Rewind uncertain. Resume and check history before sending."
    hint(message)
    if api.nvim_get_current_buf() ~= buffer then
      nvim.notify("louiselm: " .. message .. " Reopen the draft with :LouiselmEditResend.", nvim.log.levels.WARN)
    end
  end
  local function submit()
    if pending or finished or not current(chat, view) then
      return
    end
    local text = table.concat(api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
    if not text:find("%S") then
      nvim.notify("louiselm: Enter replacement text first.", nvim.log.levels.WARN)
      return
    end
    local tick = api.nvim_buf_get_changedtick(buffer)
    local warning = ("Replace %s from “%s” onward? Background work may stop. File changes stay on disk."):format(
      range,
      preview(choice.text)
    )
    Picker.select({ "Cancel", "Rewind and resend" }, { prompt = warning }, function(action)
      if action ~= "Rewind and resend" then
        return
      end
      if
        pending
        or finished
        or not current(chat, view)
        or view.edit_buffer ~= buffer
        or api.nvim_get_current_buf() ~= buffer
        or api.nvim_buf_get_changedtick(buffer) ~= tick
      then
        return
      end
      pending = true
      nvim.bo[buffer].modifiable = false
      hint("Waiting for rewind and replacement…")
      local started, err = view.session:edit_resend(choice, text, nvim.schedule_wrap(completed))
      if not started then
        pending = false
        nvim.bo[buffer].modifiable = true
        hint("Edit unavailable. Copy draft with ggyG.  q  Close")
        nvim.notify("louiselm: " .. err, nvim.log.levels.WARN)
      end
    end)
  end
  nvim.keymap.set("n", "<C-s>", submit, { buffer = buffer, desc = "Review edit and resend" })
  for _, key in ipairs({ "q", "<Esc>" }) do
    nvim.keymap.set("n", key, close, { buffer = buffer, desc = "Cancel edit" })
  end
  api.nvim_set_current_buf(buffer)
end

---Expose the command in this chat only while a prompt is eligible or a draft exists.
---@param chat louiselm.ui.Chat
---@param view louiselm.ui.ChatView
function M.refresh(chat, view)
  local session, buffer = view.session, view.renderer.buffer
  if chat.disposed or not session.editable_prompts or not api.nvim_buf_is_valid(buffer) then
    return
  end
  local enabled = view.edit_buffer ~= nil or #session:editable_prompts() > 0
  if enabled == (view.edit_enabled == true) then
    return
  end
  view.edit_enabled = enabled
  if not enabled then
    api.nvim_buf_del_user_command(buffer, command)
    return
  end
  api.nvim_buf_create_user_command(buffer, command, function()
    if not current(chat, view) then
      return
    end
    if view.edit_buffer then
      api.nvim_set_current_buf(view.edit_buffer)
      return
    end
    local choices = session:editable_prompts()
    if #choices == 0 then
      return
    end
    Picker.select(choices, {
      prompt = "Edit and resend an earlier prompt",
      format_item = function(item)
        return ("Prompt %d   %s"):format(item.turn, preview(item.text))
      end,
    }, function(choice)
      if
        choice
        and current(chat, view)
        and not view.edit_buffer
        and nvim.tbl_contains(session:editable_prompts(), function(item)
          return nvim.deep_equal(item, choice)
        end, { predicate = true })
      then
        review(chat, view, choice)
      end
    end)
  end, { desc = "Edit and resend an earlier prompt" })
end
return M
