---Pass nil to release the pending selection when input is cancelled.
---@alias louiselm.ui.InlineSubmission fun(prompt: string?, agent_name?: string): string|number?, string?

---@class louiselm.ui.InlineTarget
---@field buffer integer
---@field mark integer
---@field expected string Original selected bytes or text already inserted at the cursor.
---@field chunks? string[] Pending replacement. Cursor insertions stream directly.

---@class louiselm.ui.InlineOptions
---@field agents? string[] Agent names shown when starting a session.
---@field cwd? string Override the working directory captured with each selection.
---@field decisions? louiselm.ui.Decisions Shared permission owner; the caller retains its lifecycle.

---@class louiselm.ui.Inline
---@field api louiselm.session.Api Headless session API.
---@field agents string[] Configured agent names.
---@field cwd string? Working directory for new sessions.
---@field session louiselm.session.Session? Session used by the assistant.
---@field unsubscribe fun()? Session listener removal function.
---@field disposed boolean Whether the controller has been disposed.
---@field running boolean Whether a prompt is active.
---@field namespace integer Extmark namespace for Inline edits.
---@field target louiselm.ui.InlineTarget? Pending selection or streamed replacement.
---@field decisions louiselm.ui.Decisions Permission presentation and responders.
---@field owns_decisions boolean Whether Disposal owns the permission controller.
---@field buffer integer? Buffer being edited.
---@field new fun(api: louiselm.session.Api, options?: louiselm.ui.InlineOptions): louiselm.ui.Inline?, string?
---@field prepare fun(self: louiselm.ui.Inline): louiselm.ui.InlineSubmission?, string? Capture the target before asking for input.
---@field run fun(self: louiselm.ui.Inline, prompt: string, agent_name?: string): string|number?, string? Start the prompt; returns the session id while startup is pending.
---@field dispose fun(self: louiselm.ui.Inline): boolean
---@field cancel fun(self: louiselm.ui.Inline): boolean, string? Cancel this inline turn without affecting other Sessions.

local Selection = require("louiselm.ui.context.selection")
local Decisions = require("louiselm.ui.chat.decisions")
local M = {}
local Inline = {}
Inline.__index = Inline

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@param value unknown
---@return string[]? agents
---@return string? error_message
local function copy_agents(value)
  if value == nil then
    return {}, nil
  end
  if type(value) ~= "table" then
    return nil, "inline agents must be a string[]"
  end
  local agents = {}
  for index, agent in ipairs(value) do
    if type(agent) ~= "string" or agent == "" then
      return nil, "inline agents must be a string[]"
    end
    agents[index] = agent
  end
  if #agents == 0 then
    return nil, "inline agents must not be empty"
  end
  return agents, nil
end

local TARGET_CHANGED = "inline target changed, select the text again"

-- Keep adjacent insertions outside the range. An empty insertion point moves as one.
local function track(namespace, buffer, row, col, end_row, end_col, id)
  return nvim.api.nvim_buf_set_extmark(buffer, namespace, row, col, {
    id = id,
    end_row = end_row,
    end_col = end_col,
    right_gravity = true,
    end_right_gravity = row == end_row and col == end_col,
    invalidate = true,
    undo_restore = false,
  })
end

---@param self louiselm.ui.Inline
local function release(self)
  local target = self.target
  self.target = nil
  if target and nvim.api.nvim_buf_is_loaded(target.buffer) then
    nvim.api.nvim_buf_del_extmark(target.buffer, self.namespace, target.mark)
  end
end

---@param self louiselm.ui.Inline
local function finish(self)
  release(self)
  self.running = false
end

---@param target louiselm.ui.InlineTarget
local function resolve(namespace, target)
  local buffer = target.buffer
  if not nvim.api.nvim_buf_is_loaded(buffer) then
    return nil, "inline source buffer is no longer loaded"
  end
  if not nvim.bo[buffer].modifiable then
    return nil, "inline source buffer is not modifiable"
  end
  local position = nvim.api.nvim_buf_get_extmark_by_id(buffer, namespace, target.mark, { details = true })
  local row, col, details = position[1], position[2], position[3]
  if not details or details.invalid or details.end_row >= nvim.api.nvim_buf_line_count(buffer) then
    return nil, TARGET_CHANGED
  end
  -- A zero-width mark still spans zero bytes after typing on a selected empty line.
  local lines = target.chunks and target.expected == "" and nvim.api.nvim_buf_get_lines(buffer, row, row + 1, true)
    or nvim.api.nvim_buf_get_text(buffer, row, col, details.end_row, details.end_col, {})
  if table.concat(lines, "\n") ~= target.expected then
    return nil, TARGET_CHANGED
  end
  return position, nil
end

---@param self louiselm.ui.Inline
---@param target louiselm.ui.InlineTarget
local function apply(self, target, text)
  local position, err = resolve(self.namespace, target)
  if not position then
    release(self)
    nvim.notify("louiselm: " .. err, nvim.log.levels.WARN)
    return
  end
  local row, col, details = position[1], position[2], position[3]
  local lines = nvim.split(text, "\n", { plain = true })
  if target.chunks then
    nvim.api.nvim_buf_set_text(target.buffer, row, col, details.end_row, details.end_col, lines)
    return
  end
  -- Cursor insertion appends each chunk after the verified prefix.
  local first, byte = details.end_row, details.end_col
  nvim.api.nvim_buf_set_text(target.buffer, first, byte, first, byte, lines)
  local last = first + #lines - 1
  local limit = #lines == 1 and byte + #text or #lines[#lines]
  target.mark = track(self.namespace, target.buffer, row, col, last, limit, target.mark)
  target.expected = target.expected .. text
end

---@param self louiselm.ui.Inline
---@param session louiselm.session.Session
---@param event louiselm.session.Event
local function handle_event(self, session, event)
  if self.disposed or self.session ~= session or not self.running then
    return
  end
  local target = self.target
  if event.type == "chunk" and target then
    local data = event.data
    local text = type(data) == "table" and data.text or nil
    if text == nil and type(data) == "table" and type(data.content) == "table" then
      text = data.content.text
    end
    if type(text) ~= "string" or text == "" then
      return
    end
    if target.chunks then
      table.insert(target.chunks, text)
    else
      apply(self, target, text)
    end
  elseif event.type == "permission_invalid" then
    nvim.notify("louiselm: " .. event.data.message, nvim.log.levels.WARN)
  elseif event.type == "turn_done" or event.type == "error" or event.type == "prompt_rejected" then
    -- Limits, refusals and cancellation can all end a turn with partial text.
    if event.type == "turn_done" and type(event.data) == "table" and event.data.stopReason == "end_turn" then
      if target and target.chunks and #target.chunks > 0 then
        apply(self, target, table.concat(target.chunks))
      end
    end
    finish(self)
  end
end

---Create an inline assistant using the headless session API.
---@param api louiselm.session.Api Headless session API.
---@param options? louiselm.ui.InlineOptions Agent and working-directory options.
---@return louiselm.ui.Inline? inline
---@return string? error_message
function M.new(api, options)
  if type(api) ~= "table" then
    return nil, "inline requires a session API"
  end
  if options ~= nil and type(options) ~= "table" then
    return nil, "inline options must be a table"
  end
  if options ~= nil and options.decisions ~= nil and type(options.decisions) ~= "table" then
    return nil, "inline decisions must be a permission controller"
  end
  local agents, agents_error = copy_agents(options and options.agents)
  if agents == nil then
    return nil, agents_error
  end
  if options and options.cwd ~= nil and type(options.cwd) ~= "string" then
    return nil, "inline cwd must be a string"
  end
  local inline = setmetatable({
    api = api,
    agents = agents,
    cwd = options and options.cwd,
    unsubscribe = nil,
    disposed = false,
    running = false,
    namespace = nvim.api.nvim_create_namespace("louiselm.inline"),
    owns_decisions = options == nil or options.decisions == nil,
  }, Inline)
  inline.decisions = options and options.decisions
    or Decisions.new({
      is_visible = function(session)
        return not inline.disposed and inline.session == session and inline.buffer == nvim.api.nvim_get_current_buf()
      end,
      is_live = function(session)
        return not inline.disposed
          and inline.session == session
          and inline.buffer ~= nil
          and nvim.api.nvim_buf_is_valid(inline.buffer)
      end,
      report_error = function(_, message)
        nvim.notify("louiselm: " .. message, nvim.log.levels.ERROR)
      end,
    })
  return inline, nil
end

---@param self louiselm.ui.Inline
---@param target louiselm.ui.InlineTarget
---@param context string
---@param cwd string
---@param prompt string
---@param agent_name? string
---@return string|number?, string?
local function submit(self, target, context, cwd, prompt, agent_name)
  if type(prompt) ~= "string" or prompt == "" then
    return nil, "inline prompt must be a non-empty string"
  end
  agent_name = agent_name or self.agents[1]
  if type(agent_name) ~= "string" or agent_name == "" then
    return nil, "no inline agent configured"
  end
  local _, err = resolve(self.namespace, target)
  if err then
    return nil, err
  end
  self.buffer = target.buffer
  if self.unsubscribe ~= nil then
    self.unsubscribe()
    self.unsubscribe = nil
  end
  if self.session ~= nil then
    self.decisions:retire(self.session)
    self.session:dispose()
    self.session = nil
  end
  self.running = true
  local session, session_error
  local function ready(ready_session, ready_error)
    nvim.schedule(function()
      if self.disposed or session == nil or self.session ~= session or self.target ~= target then
        return
      end
      if ready_session == nil then
        finish(self)
        nvim.notify("louiselm: " .. (ready_error or "inline session failed to start"), nvim.log.levels.ERROR)
        return
      end
      local request_id, prompt_error = ready_session:prompt({
        { type = "text", text = context },
        { type = "text", text = prompt },
      })
      if request_id == nil then
        finish(self)
        nvim.notify("louiselm: " .. (prompt_error or "inline prompt failed"), nvim.log.levels.ERROR)
      end
    end)
  end
  session, session_error = self.api:create_session(agent_name, { cwd = cwd }, ready)
  if session == nil then
    return nil, session_error
  end
  self.session = session
  self.unsubscribe = session:on(function(event)
    if event.type == "permission_requested" then
      self.decisions:request(session, event.data, event.respond, true)
    elseif event.type == "permission_cancelled" then
      self.decisions:cancel(session, type(event.data) == "table" and event.data.request_ids or nil)
    else
      nvim.schedule(function()
        handle_event(self, session, event)
      end)
    end
  end)
  self.decisions:present_next()
  return session:inspect().id, nil
end

---Capture the source and return a submission bound to it, without starting a Session.
---@param self louiselm.ui.Inline
---@return louiselm.ui.InlineSubmission? send Submit once or pass nil to cancel. A new capture supersedes pending input.
---@return string? error_message Unsupported or unavailable selection.
function Inline:prepare()
  if self.disposed then
    return nil, "inline UI is disposed"
  end
  if self.running then
    return nil, "inline prompt is already running"
  end
  release(self)
  local target, err = Selection.capture()
  if err then
    return nil, err
  end
  if not target then
    local cursor = nvim.api.nvim_win_get_cursor(0)
    target = {
      buffer = nvim.api.nvim_get_current_buf(),
      mode = "",
      lines = { nvim.api.nvim_get_current_line() },
      start_row = cursor[1] - 1,
      start_col = cursor[2],
      end_row = cursor[1] - 1,
      end_col = cursor[2],
    }
  elseif target.mode == "\22" then
    return nil, "inline does not support blockwise selections; use a characterwise or linewise selection"
  elseif target.mode ~= "v" and target.mode ~= "V" then
    return nil, "inline selection mode is unavailable; select the text again"
  end
  local cwd = self.cwd or nvim.fn.getcwd()
  local path = nvim.fs.normalize(nvim.api.nvim_buf_get_name(target.buffer))
  local selected = table.concat(target.lines, "\n")
  local context = "File: " .. (path == "" and "[No Name]" or path) .. "\nSelected text:\n" .. selected
  local pending = {
    buffer = target.buffer,
    mark = track(self.namespace, target.buffer, target.start_row, target.start_col, target.end_row, target.end_col),
    expected = target.mode == "" and "" or selected,
    chunks = target.mode ~= "" and {} or nil,
  }
  self.target = pending
  local function send(prompt, agent_name)
    if self.target ~= pending or self.running then
      return nil, "inline selection is no longer pending"
    end
    if prompt == nil then
      release(self)
      return nil, nil
    end
    local id, message = submit(self, pending, context, cwd, prompt, agent_name)
    if not id then
      finish(self)
    end
    return id, message
  end
  return send, nil
end

---Start an inline prompt and replace the current selection with its response.
---@param self louiselm.ui.Inline
---@param prompt string Instruction for the agent.
---@param agent_name? string Configured agent name.
---@return string|number? request_id ACP request id, or nil on failure.
---@return string? error_message Validation, lifecycle, or session error.
function Inline:run(prompt, agent_name)
  if prompt == nil then
    return nil, "inline prompt must be a non-empty string"
  end
  local send, err = self:prepare()
  if not send then
    return nil, err
  end
  return send(prompt, agent_name)
end

---Cancel this inline turn and discard late output; startup cancellation disposes its unsent Session.
---@param self louiselm.ui.Inline
---@return boolean cancelled Whether cancellation succeeded.
---@return string? error_message Lifecycle or ACP cancellation failure.
function Inline:cancel()
  if self.disposed then
    return false, "inline UI is disposed"
  end
  local session = self.session
  if session == nil or not self.running then
    return false, "no inline prompt is running"
  end
  local status = session:inspect().status
  if status == "starting" or status == "ready" then
    finish(self)
    self.decisions:retire(session)
    session:dispose()
    self.session = nil
    self.decisions:present_next()
    return true
  end
  local sent, err = session:cancel()
  if sent then
    release(self)
  end
  return sent, err
end

---Dispose the inline controller and its active session.
---@param self louiselm.ui.Inline
---@return boolean disposed Always true.
function Inline:dispose()
  if self.disposed then
    return true
  end
  self.disposed = true
  finish(self)
  if self.unsubscribe ~= nil then
    self.unsubscribe()
    self.unsubscribe = nil
  end
  if self.session ~= nil then
    self.decisions:retire(self.session)
    self.session:dispose()
    self.session = nil
  end
  if self.owns_decisions then
    self.decisions:dispose()
  else
    self.decisions:present_next()
  end
  return true
end

return M
