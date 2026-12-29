local Transcript = require("louiselm.session.transcript")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@class louiselm.ui.Handoff
---@field target_session louiselm.session.Session
---@field target_session_id string
---@field source_session_id? string Durable source Session identity.
---@field source_id string Local source Session id.
---@field unsubscribe? fun() Active only while waiting for this target's admission.
---@field uncertain? boolean Delivery could not be established. Keep the text for inspection.

---@class louiselm.ui.HandoffOptions
---@field submit fun(review: louiselm.ui.Handoff, text: string, content: string|table[]): string?, string? Return the target's admission ID or an immediate refusal.
---@field focus fun(session_id: string) Focus an attached target after closing a review.

---@class louiselm.ui.Handoffs
---@field options louiselm.ui.HandoffOptions
---@field reviews table<integer, louiselm.ui.Handoff>
---@field disposed boolean
local Handoffs = {}
Handoffs.__index = Handoffs
local M = {}

---Construct a review-buffer owner without creating editor resources.
---@param options louiselm.ui.HandoffOptions
---@return louiselm.ui.Handoffs handoffs
function M.new(options)
  return setmetatable({ options = options, reviews = {}, disposed = false }, Handoffs)
end

---@param self louiselm.ui.Handoffs
---@param buffer integer
local function release(self, buffer)
  local review = self.reviews[buffer]
  self.reviews[buffer] = nil
  if review and review.unsubscribe then
    review.unsubscribe()
  end
end

local function close_handoff(self, buffer)
  release(self, buffer)
  if nvim.api.nvim_buf_is_valid(buffer) then
    nvim.api.nvim_buf_delete(buffer, { force = true })
  end
end

---Placeholder marking an unfilled takeover task in a Handoff review buffer;
---`submit_handoff` refuses to send while this exact text is still present.
local HANDOFF_TASK_PLACEHOLDER = "<replace with the concrete action the target must take>"

---Open a Handoff review buffer for another session: an editable three-section
---brief — a `## Handoff` takeover-task template first, the compacted source
---transcript as `## Context`, and `## Source` metadata — that `submit_handoff`
---validates and sends.
---@param self louiselm.ui.Handoffs
---@param target_session louiselm.session.Session Session that will receive the reviewed prompt.
---@param source_state louiselm.session.State Attached source Session snapshot.
---@param entries louiselm.session.TranscriptEntry[] Source transcript snapshot.
---@return integer? buffer
---@return string? error_message Validation or session state error.
function Handoffs:open(target_session, source_state, entries)
  if self.disposed then
    return nil, "Handoff reviews are disposed"
  end
  if
    type(target_session) ~= "table"
    or type(target_session.inspect) ~= "function"
    or type(target_session.prompt) ~= "function"
    or type(target_session.on) ~= "function"
  then
    return nil, "handoff requires a target session"
  end
  local source_id = source_state.id
  local target_state = target_session:inspect()
  if type(target_state) ~= "table" or type(target_state.id) ~= "string" then
    return nil, "target session has invalid state"
  end
  if target_state.id == source_id then
    return nil, "handoff target must differ from source session"
  end

  for buffer, review in pairs(self.reviews) do
    if review.source_id == source_id and review.target_session == target_session then
      nvim.api.nvim_set_current_buf(buffer)
      return buffer
    end
  end

  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_name(buffer, "louiselm://handoff-" .. source_id .. "-" .. target_state.id)
  nvim.api.nvim_set_option_value("buftype", "nofile", { buf = buffer })
  nvim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buffer })
  nvim.api.nvim_set_option_value("swapfile", false, { buf = buffer })
  nvim.api.nvim_set_option_value("filetype", "markdown", { buf = buffer })
  local user_turns = 0
  for _, entry in ipairs(entries) do
    if entry.kind == "user" then
      user_turns = user_turns + 1
    end
  end
  local context = Transcript.render_handoff(entries, source_state)
  local source_ref = source_state.acp_session_id ~= nil and (source_state.agent .. "/" .. source_state.acp_session_id)
    or source_state.agent
  local brief = table.concat({
    "## Handoff",
    "",
    "- source: `" .. source_ref:gsub("[\r\n]+", " ") .. "`",
    "- takeover task: " .. HANDOFF_TASK_PLACEHOLDER,
    "- constraints: (none)",
    "",
    "## Context",
    "",
    context,
    "## Source",
    "",
    "- agent: " .. source_state.agent,
    "- acp session: " .. (source_state.acp_session_id or "none"),
    "- user turns: " .. tostring(user_turns),
    "",
  }, "\n")
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, nvim.split(brief, "\n", { plain = true }))
  nvim.api.nvim_buf_set_extmark(buffer, nvim.api.nvim_create_namespace("louiselm.handoff"), 0, 0, {
    right_gravity = false,
    virt_lines = {
      { { "Ctrl-S  Send (Insert or Normal)", "Comment" } },
      { { "q or Esc  Cancel (Normal)", "Comment" } },
    },
  })
  self.reviews[buffer] = {
    target_session = target_session,
    target_session_id = target_state.id,
    source_session_id = source_state.acp_session_id and (source_state.agent .. "/" .. source_state.acp_session_id)
      or nil,
    source_id = source_id,
  }
  nvim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buffer,
    callback = function()
      release(self, buffer)
    end,
  })
  nvim.api.nvim_set_current_buf(buffer)
  local function submit()
    local started, err = self:submit(buffer)
    if not started and err and self.reviews[buffer] then
      nvim.notify("louiselm: " .. err, nvim.log.levels.WARN)
    end
  end
  local opts = { buffer = buffer, silent = true, desc = "Submit louiselm handoff" }
  nvim.keymap.set("n", "<C-s>", submit, opts)
  -- Leave Insert before reporting errors so 'showmode' cannot hide them.
  nvim.keymap.set("n", "<Plug>(LouiselmHandoffSubmit)", submit, opts)
  nvim.keymap.set("i", "<C-s>", "<Esc><Plug>(LouiselmHandoffSubmit)", opts)
  nvim.keymap.set("n", "q", function()
    self:abandon(buffer)
  end, { buffer = buffer, silent = true, desc = "Abandon louiselm handoff" })
  nvim.keymap.set("n", "<Esc>", function()
    self:abandon(buffer)
  end, { buffer = buffer, silent = true, desc = "Abandon louiselm handoff" })
  return buffer
end

---Validate only the opening Handoff section. Even without the Context heading,
---a transcript or compaction summary starts a new section and can contain its
---own Handoff, task lines and Context headings.
---@param lines string[]
---@return boolean valid
---@return integer? context_line First line of the optional resource.
local function parse_handoff(lines)
  if lines[1] ~= "## Handoff" then
    return false
  end
  local found = false
  for index = 2, #lines do
    local line = lines[index]
    if line:match("^%s*#") then
      return found, line == "## Context" and index or nil
    end
    -- Require the instruction in the opening list, before any examples or
    -- quoted material. Keep checking for duplicates throughout the section.
    if not found and line:match("%S") and not line:match("^%-%s+") then
      return false
    end
    local value = line:match("^%-%s+takeover task:%s*(.-)%s*$")
    if value then
      if found or value == "" or value:find(HANDOFF_TASK_PLACEHOLDER, 1, true) then
        return false
      end
      found = true
    end
  end
  return found
end

local PENDING = "Handoff admission is pending"
local UNCERTAIN = "Handoff delivery is uncertain. Check the target Session before sending again."

---@param self louiselm.ui.Handoffs
---@param buffer integer
---@param handoff louiselm.ui.Handoff
---@param text string
---@param content string|table[]
---@return boolean started
---@return string? error_message
local function admit(self, buffer, handoff, text, content)
  -- The target need not have a ChatView. Listen before prompt() because
  -- admission may settle synchronously, before it returns the turn ID.
  local turn_id, send_error
  local early = {}
  local unsubscribe
  ---@param result? string
  local function settle(result)
    if self.reviews[buffer] ~= handoff or handoff.unsubscribe ~= unsubscribe then
      return
    end
    unsubscribe()
    handoff.unsubscribe = nil
    if result == "dispatched" then
      local current = nvim.api.nvim_get_current_buf() == buffer
      close_handoff(self, buffer)
      if current then
        self.options.focus(handoff.target_session_id)
      end
      return
    end
    nvim.bo[buffer].modifiable = true
    if result then
      handoff.uncertain = result == "uncertain"
      nvim.notify(
        handoff.uncertain and UNCERTAIN or "Handoff not sent. Review and retry with <C-s>.",
        nvim.log.levels.WARN
      )
    end
  end
  unsubscribe = handoff.target_session:on(function(event)
    if event.type ~= "admission_settled" then
      return
    end
    if turn_id == nil then
      early[event.data.turn_id] = event.data.result
    elseif event.data.turn_id == turn_id then
      nvim.schedule(function()
        settle(event.data.result)
      end)
    end
  end)
  handoff.unsubscribe = unsubscribe
  nvim.bo[buffer].bufhidden = "hide"
  nvim.bo[buffer].modifiable = false
  turn_id, send_error = self.options.submit(handoff, text, content)
  if turn_id == nil then
    settle(nil)
    return false, send_error or "handoff prompt could not be sent"
  end
  if early[turn_id] then
    settle(early[turn_id])
  end
  return true
end

---Start admission only with one filled task in the opening Handoff list.
---Refusal leaves the review editable. Uncertain delivery blocks resubmission.
---@param self louiselm.ui.Handoffs
---@param buffer integer Handoff buffer returned by `open_handoff`.
---@return boolean started
---@return string? error_message Validation or target-session error.
function Handoffs:submit(buffer)
  local handoff = self.reviews[buffer]
  if handoff == nil or not nvim.api.nvim_buf_is_valid(buffer) then
    return false, "handoff buffer is not open"
  end
  if handoff.unsubscribe then
    return false, PENDING
  end
  if handoff.uncertain then
    return false, UNCERTAIN
  end
  local lines = nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
  local text = table.concat(lines, "\n")
  if text:match("%S") == nil then
    return false, "handoff prompt must be a non-empty string"
  end
  local valid, context_line = parse_handoff(lines)
  if not valid then
    return false, "Fill in exactly one '- takeover task:' line under '## Handoff'."
  end
  ---@type string|table[]
  local content = text
  if context_line and handoff.target_session:inspect().embedded_context == true then
    content = {
      { type = "text", text = table.concat(lines, "\n", 1, context_line - 1) },
      {
        type = "resource",
        resource = {
          uri = "louiselm://handoff/" .. (handoff.source_session_id or handoff.source_id),
          mimeType = "text/markdown",
          text = table.concat(lines, "\n", context_line),
        },
      },
    }
  end
  return admit(self, buffer, handoff, text, content)
end

---Discard a review unless admission is still pending.
---@param self louiselm.ui.Handoffs
---@param buffer integer Handoff buffer returned by `open_handoff`.
---@return boolean abandoned
---@return string? error_message Validation error.
function Handoffs:abandon(buffer)
  local handoff = self.reviews[buffer]
  if handoff == nil then
    return false, "handoff buffer is not open"
  end
  if handoff.unsubscribe then
    return false, PENDING
  end
  close_handoff(self, buffer)
  self.options.focus(handoff.target_session_id)
  return true
end

---Close all reviews without sending or disposing either Session.
---@param self louiselm.ui.Handoffs
function Handoffs:dispose()
  self.disposed = true
  for buffer in pairs(self.reviews) do
    close_handoff(self, buffer)
  end
end

return M
