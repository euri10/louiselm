---Bounded, closed conversation projection owned by one live Session.

---@diagnostic disable-next-line: undefined-global -- Neovim provides JSON and UTF-8 facilities.
local nvim = vim
local Display = require("louiselm.permission.display")
local Gates = require("louiselm.permission.gates")
local Limits = require("louiselm.ui.limits")
local Status = require("louiselm.ui.chat.status")
local M = {}
local Projection = {}
Projection.__index = Projection

local STRING_LIMIT = 8192
local ENTRY_LIMIT = 512

---@param value unknown
---@return string text
---@return boolean truncated
local function bounded(value)
  if type(value) ~= "string" then
    return "", true
  end
  local index = 1
  while index <= #value and index <= STRING_LIMIT do
    local first = value:byte(index)
    local width = first < 128 and 1
      or (first >= 194 and first <= 223 and 2)
      or (first >= 224 and first <= 239 and 3)
      or (first >= 240 and first <= 244 and 4)
    if first == 0 or not width or index + width - 1 > #value then
      return "", true
    end
    if index + width - 1 > STRING_LIMIT then
      return value:sub(1, index - 1), true
    end
    for offset = 1, width - 1 do
      local byte = value:byte(index + offset)
      if byte < 128 or byte > 191 then
        return "", true
      end
      if
        offset == 1
        and (
          (first == 224 and byte < 160)
          or (first == 237 and byte > 159)
          or (first == 240 and byte < 144)
          or (first == 244 and byte > 143)
        )
      then
        return "", true
      end
    end
    index = index + width
  end
  return value:sub(1, index - 1), index <= #value
end

---Project an accumulated transcript thought for a scoped phone read.
---@param seq integer History sequence.
---@param value unknown Transcript text. Invalid text is marked truncated.
---@return louiselm.session.HistoryThinking
function M.thinking(seq, value)
  local text, truncated = bounded(value)
  return { kind = "thinking", seq = seq, text = text, truncated = truncated }
end

---Project only committed queue display text and owner-reported state.
---@param state louiselm.session.QueueState Native Session queue snapshot.
---@return table queue Bounded current-only fields; unacknowledged proposals are excluded.
function M.queue(state)
  local function entry(value)
    local text, truncated = bounded(value.display_text)
    local low, high = 0, #text
    while low < high do
      local middle = math.floor((low + high + 1) / 2)
      local finish = middle
      while finish > 0 and text:byte(finish + 1) and text:byte(finish + 1) >= 128 and text:byte(finish + 1) < 192 do
        finish = finish - 1
      end
      if #nvim.json.encode({ text = text:sub(1, finish) }) <= 512 then
        low = middle
      else
        high = middle - 1
      end
    end
    while low > 0 and text:byte(low + 1) and text:byte(low + 1) >= 128 and text:byte(low + 1) < 192 do
      low = low - 1
    end
    return { id = value.id, text = text:sub(1, low), truncated = truncated or low < #text }
  end
  local entries = {}
  for _, value in ipairs(state.entries) do
    entries[#entries + 1] = entry(value)
  end
  local result = { revision = state.revision, paused = state.paused, uncertain = state.uncertain, entries = entries }
  if state.active ~= nil then
    result.active = { entry = entry(state.active), status = state.active_status }
  end
  if state.replacement ~= nil then
    result.replacement = {
      entry = entry(state.replacement.entry),
      status = state.replacement.status,
      cancellation = state.replacement.cancellation,
    }
    if state.replacement.phone_operation_id ~= nil then
      result.replacement.target_turn_id = state.replacement.target_turn_id
      result.replacement.phone_operation_id = state.replacement.phone_operation_id
    end
  end
  if state.stop ~= nil then
    result.stop = { target_turn_id = state.stop.target_turn_id, status = state.stop.status }
  end
  return result
end

---Project a validated Session reading without inferring missing counts.
---@param context? louiselm.session.ContextUsage Current Session context.
---@return table? reading Absent for invalid or unrepresentable counts.
function M.context(context)
  local function count(value)
    return type(value) == "number" and value >= 0 and value <= 9007199254740991 and value % 1 == 0
  end
  if not context or not count(context.used) or not count(context.size) or context.size == 0 then
    return nil
  end
  return {
    used = context.used,
    size = context.size,
    percent = Status.context_percent(context.percentage),
    stale = context.stale,
  }
end

---Read only the selected account summary. Never fetch a report on a phone read.
---@param state? louiselm.session.LimitsState Existing Agent observation.
---@param now? integer Unix seconds for relative reset times.
---@return table limits Unknown without an observation, unavailable if too large.
function M.limits(state, now)
  if not state or state.status == "not_observed" or state.status == "empty" then
    return { status = "unknown" }
  end
  local status = state.status
  if status == "fresh" or status == "stale" or status == "loading" then
    if state.snapshot or state.quota_exceeded then
      local text, invalid = bounded(Limits.summary(state, now, true))
      if invalid or #text > 2048 or not text:find("%S") then
        return { status = "unavailable" }
      end
      return { status = status, summary = text }
    elseif status == "fresh" then
      return { status = "unavailable" }
    end
  end
  return { status = status }
end

---Select display-only fields from the Session's active permission event.
---@param data louiselm.session.PermissionData Active request owned by the Session.
---@return louiselm.session.CurrentPermission permission Bounded display fields; no response authority.
function M.permission(data)
  local tool = data.toolCall or data.tool_call
  local title, incomplete = bounded(type(tool) == "table" and tool.title or nil)
  local command
  local is_command = Gates.is_command(tool) or data.operation.kind == "command" or Gates.command_input(tool) ~= nil
  if is_command then
    local argv = Display.argv(data)
    if type(argv) == "table" and #argv <= 50 then
      local size = 0
      for _, arg in ipairs(argv) do
        size = size + (type(arg) == "string" and #arg or STRING_LIMIT + 1)
      end
      if size <= STRING_LIMIT then
        local text, invalid = bounded(Display.command(data))
        if not invalid then
          command = text
        end
      end
    end
    incomplete = incomplete or command == nil
  end
  local reason, invalid = Display.reason(data)
  if reason then
    reason, invalid = bounded(reason)
    if invalid then
      reason = nil
    end
  end
  incomplete = incomplete or invalid
  local options, size = {}, 0
  if type(data.options) ~= "table" then
    incomplete = true
  else
    local count = 0
    for key in pairs(data.options) do
      count = count + 1
      if count > 50 or type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
        incomplete = true
        break
      end
    end
    for index, option in ipairs(data.options) do
      if index > 50 then
        incomplete = true
        break
      end
      local label, shortened = bounded(type(option) == "table" and option.name or nil)
      size = size + #label
      if size > 16384 then
        incomplete = true
        break
      end
      options[#options + 1] = label
      incomplete = incomplete or shortened or not label:find("%S") or Gates.select_response(option) == nil
    end
    incomplete = incomplete or count ~= #options
  end
  incomplete = incomplete or not title:find("%S") or #options == 0
  return {
    kind = is_command and "command" or "other",
    command = command,
    reason = reason,
    title = title,
    options = options,
    incomplete = incomplete,
  }
end

-- Only these Agent-advertised categories belong in the phone status view.
local function settings(options)
  local result = { model = "", effort = "", mode = "" }
  local categories = { model = "model", thought_level = "effort", mode = "mode" }
  local seen = {}
  for _, option in ipairs(options or {}) do
    local key = categories[option.category]
    if key ~= nil then
      if seen[key] then
        result[key] = ""
      else
        seen[key] = true
        local value
        if option.type == "select" then
          for _, choice in ipairs(option.options or {}) do
            if choice.value == option.current_value then
              value = choice.name
              break
            end
          end
        elseif option.type == "boolean" and type(option.current_value) == "boolean" then
          value = option.name .. ": " .. tostring(option.current_value)
        end
        local label, invalid = bounded(value)
        if not invalid and #label <= 256 and not label:find("%c") then
          result[key] = label
        end
      end
    end
  end
  return result
end

---Project the labels from a dispatched turn's retained advertisement.
---@param options louiselm.session.ConfigOption[] Exact options used at dispatch.
---@return table settings Model, effort and mode labels, or empty strings when unavailable.
function M.turn_settings(options)
  return settings(options)
end

-- The displayed order and selection lookup must be derived from the same
-- complete advertisement; a revision binds the phone's indices to it.
local function setting_entries(options)
  local categories = { "model", "thought_level", "mode" }
  local selected = {}
  for _, option in ipairs(options or {}) do
    for _, category in ipairs(categories) do
      if option.category == category then
        selected[category] = selected[category] == nil and option or false
      end
    end
  end
  local result = {}
  local function label(value)
    local text, invalid = bounded(value)
    if invalid or text == "" or #text > 256 or text:find("%c") then
      return nil
    end
    return text
  end
  for _, category in ipairs(categories) do
    local option = selected[category]
    if option and type(option.id) == "string" and option.id ~= "" then
      local name = label(option.name)
      local choices, values, current, seen = {}, {}, nil, {}
      if option.type == "boolean" and type(option.current_value) == "boolean" then
        choices, values = { "true", "false" }, { true, false }
        current = option.current_value and 1 or 2
      elseif option.type == "select" and type(option.options) == "table" and #option.options <= 50 then
        for index, choice in ipairs(option.options) do
          local text = type(choice) == "table" and label(choice.name) or nil
          if text == nil or seen[text] or type(choice.value) ~= "string" or choice.value == "" then
            choices = {}
            break
          end
          choices[index], values[index], seen[text] = text, choice.value, true
          if choice.value == option.current_value then
            current = index
          end
        end
      end
      if name ~= nil and current ~= nil and #choices > 0 then
        result[#result + 1] = {
          display = { category = category, name = name, choices = choices, selected = current },
          id = option.id,
          values = values,
        }
      end
    end
  end
  return result
end

---Project the supported, unambiguous choices for one confirmed advertisement.
---@param options louiselm.session.ConfigOption[] Agent-advertised options.
---@return table[] choices Display-only choices, ordered Model, effort, mode.
function M.setting_choices(options)
  local result = {}
  for _, entry in ipairs(setting_entries(options)) do
    result[#result + 1] = entry.display
  end
  return result
end

---Resolve indices from the same advertisement used for the displayed choices.
---@param options louiselm.session.ConfigOption[] Agent-advertised options.
---@param option_index integer One-based displayed option index.
---@param choice_index integer One-based displayed choice index.
---@return table? selection Exact native option id and value, or nil when invalid.
function M.setting_selection(options, option_index, choice_index)
  local entry = setting_entries(options)[option_index]
  if entry == nil or entry.values[choice_index] == nil then
    return nil
  end
  return { id = entry.id, value = entry.values[choice_index] }
end

local function add(self, entry)
  entry.seq = self.next_sequence
  self.next_sequence = self.next_sequence + 1
  self.entries[#self.entries + 1] = entry
  if #self.entries > ENTRY_LIMIT then
    table.remove(self.entries, 1)
    self.omitted = true
  end
end

local function message(self, role, text, merge)
  local incoming, incoming_truncated = bounded(text)
  local last = self.entries[#self.entries]
  if merge and last and last.kind == "message" and last.role == role then
    local value, truncated = bounded(last.text .. incoming)
    last.text = value
    last.truncated = last.truncated or truncated or incoming_truncated
  else
    add(self, { kind = "message", role = role, text = incoming, truncated = incoming_truncated })
  end
end

-- These describe a command. They are neither its text nor its output.
local COMMAND_METADATA = { description = true, timeout = true, timeout_ms = true, run_in_background = true }

local function tool_fields(self, value, names, metadata)
  if type(value) == "string" then
    return bounded(value)
  end
  if type(value) ~= "table" then
    self.omitted = true
    return "", false
  end
  local parts, allowed, truncated = {}, {}, false
  for _, name in ipairs(names) do
    allowed[name] = true
    if value[name] ~= nil then
      if type(value[name]) == "string" then
        local text, shortened = bounded(value[name])
        parts[#parts + 1] = name .. ": " .. text
        truncated = truncated or shortened
      else
        self.omitted = true
      end
    end
  end
  for name in pairs(value) do
    if not allowed[name] and not (metadata and metadata[name]) then
      self.omitted = true
      break
    end
  end
  local text, shortened = bounded(table.concat(parts, "\n"))
  return text, truncated or shortened
end

local function tool(self, data, result)
  local id = data.toolCallId or data.tool_call_id
  if type(id) ~= "string" or id == "" then
    self.omitted = true
    return
  end
  local safe_id, invalid_id = bounded(id)
  if invalid_id then
    self.omitted = true
    return
  end
  id = safe_id
  local entry
  for _, current in ipairs(self.entries) do
    if current.kind == "tool" and current.id == id then
      entry = current
      break
    end
  end
  if entry == nil then
    entry = { kind = "tool", id = id, title = "", status = "unknown", content = "", truncated = false }
    add(self, entry)
  end
  if data.title ~= nil then
    local truncated
    entry.title, truncated = bounded(data.title)
    entry.truncated = entry.truncated or truncated
  end
  if data.status ~= nil then
    entry.status = Status.tool_status(data.status)
    entry.outcome, entry.reason = nil, nil
    if entry.status == "failed" and result and result.outcome == "denied" and result.executed == false then
      entry.outcome = "denied"
      entry.reason = Status.tool_reason(result, data.content)
    end
    if entry.status == "unknown" then
      self.omitted = true
    end
  end
  local raw_input = data.rawInput or data.raw_input
  if raw_input ~= nil then
    local truncated
    local metadata = type(raw_input) == "table" and type(raw_input.command) == "string" and COMMAND_METADATA
    entry._input, truncated =
      tool_fields(self, raw_input, { "command", "path", "filePath", "file_path", "query", "content" }, metadata)
    entry.truncated = entry.truncated or truncated
  end
  local raw_output = data.rawOutput or data.raw_output
  if raw_output ~= nil then
    local truncated
    entry._output, truncated = tool_fields(self, raw_output, { "stdout", "stderr", "content", "text" })
    entry.truncated = entry.truncated or truncated
  end
  if data.content ~= nil then
    local parts, size = {}, 0
    if type(data.content) == "table" then
      for index, block in ipairs(data.content) do
        local content = type(block) == "table" and block.content or nil
        if index > 50 then
          entry.truncated = true
          break
        elseif type(content) == "table" and content.type == "text" and type(content.text) == "string" then
          local part, truncated = bounded(content.text)
          size = size + #part + (#parts > 0 and 1 or 0)
          parts[#parts + 1] = part
          entry.truncated = entry.truncated or truncated
          if size > STRING_LIMIT then
            entry.truncated = true
            break
          end
        else
          self.omitted = true
        end
      end
    else
      self.omitted = true
    end
    local truncated
    entry._details, truncated = bounded(table.concat(parts, "\n"))
    entry.truncated = entry.truncated or truncated
  end
  local parts = {}
  if entry._input and entry._input ~= "" then
    parts[#parts + 1] = "Input: " .. entry._input
  end
  if entry._output and entry._output ~= "" then
    parts[#parts + 1] = "Output: " .. entry._output
  end
  if entry._details and entry._details ~= "" then
    parts[#parts + 1] = entry._details
  end
  local truncated
  entry.content, truncated = bounded(table.concat(parts, "\n"))
  entry.truncated = entry.truncated or truncated
end

local function interaction(self, data)
  local request_id, id_truncated = bounded(tostring(data.request_id or ""))
  if data.kind == "plan_review" then
    if data.plan_content == nil then
      self.omitted = true
    end
    local text, truncated = bounded(data.plan_content or "")
    add(self, { kind = "plan", request_id = request_id, text = text, truncated = id_truncated or truncated })
  elseif data.kind == "question" and type(data.questions) == "table" then
    for _, question in ipairs(data.questions) do
      local text, truncated = bounded(question.question)
      local entry = {
        kind = "question",
        request_id = request_id,
        question = text,
        options = {},
        mode = data.mode,
        multi_select = question.multi_select == true,
        truncated = id_truncated or truncated,
      }
      local size = 0
      for index, option in ipairs(question.options or {}) do
        if index > 50 then
          entry.truncated = true
          break
        end
        local label, label_truncated = bounded(option.label)
        local description, description_truncated = bounded(option.description or "")
        local preview, preview_truncated = bounded(option.preview or "")
        size = size + #label + #description + #preview
        if size > 16384 then
          entry.truncated = true
          break
        end
        entry.options[#entry.options + 1] = { label = label, description = description, preview = preview }
        entry.truncated = entry.truncated or label_truncated or description_truncated or preview_truncated
      end
      add(self, entry)
    end
  else
    self.omitted = true
  end
end

---Record a typed Session event without retaining raw ACP objects or drafts.
---@param event table Typed Session event.
function Projection:record(event)
  local data = event.data
  if event.type == "config_options_changed" then
    self.settings = settings(type(data) == "table" and data or {})
    self.revision = self.revision + 1
    return
  end
  if event.type == "state_changed" then
    self.revision = self.revision + 1
    return
  end
  if type(data) ~= "table" then
    return
  end
  if event.type == "prompt_dispatched" then
    local visible = data.display_text
    if visible == nil and type(data.prompt) == "table" and #data.prompt == 1 then
      local block = data.prompt[1]
      if type(block) == "table" and block.type == "text" then
        visible = block.text
      end
    end
    if type(visible) == "string" and visible ~= "" then
      message(self, "user", visible, false)
    else
      self.omitted = true
    end
  elseif event.type == "chunk" or event.type == "user_chunk" then
    local content = data.content
    local text = data.text or (type(content) == "table" and content.text)
    if type(text) == "string" then
      message(self, event.type == "chunk" and "assistant" or "user", text, true)
    else
      self.omitted = true
    end
  elseif event.type == "tool_call_started" or event.type == "tool_call_finished" then
    tool(self, data, event.tool_result)
  elseif event.type == "interaction_requested" then
    interaction(self, data)
  else
    return
  end
  self.revision = self.revision + 1
end

---Return an exact-revision page in ascending sequence order.
---@param before integer Exclusive cursor, or zero for newest.
---@param limit integer Maximum number of entries.
---@param expected_revision integer Exact revision, or zero for current.
---@return table? page Closed page fields.
---@return string? error_code Stale cursor, revision, or disposed Session.
function Projection:page(before, limit, expected_revision)
  local status = self.status()
  if status == "disposed" then
    return nil, "stale_subject"
  end
  if expected_revision ~= 0 and expected_revision ~= self.revision then
    return nil, "stale_subject"
  end
  local last = #self.entries
  if before ~= 0 then
    local found = false
    for index, entry in ipairs(self.entries) do
      if entry.seq == before then
        last = index - 1
        found = true
        break
      end
    end
    if not found then
      return nil, "stale_subject"
    end
  end
  local first = math.max(1, last - limit + 1)
  local entries = {}
  local complete = not self.omitted
  for index = first, last do
    local entry = self.entries[index]
    local copy = nvim.deepcopy(entry)
    copy._input, copy._output, copy._details = nil, nil, nil
    entries[#entries + 1] = copy
    complete = complete and not entry.truncated
  end
  return {
    revision = self.revision,
    status = status,
    settings = nvim.deepcopy(self.settings),
    entries = entries,
    next_before = first > 1 and self.entries[first].seq or 0,
    complete = complete,
  }
end

---Create an empty projection with the owning Session's current status and confirmed options.
---@param status fun(): string Current Session status.
---@param options? louiselm.session.ConfigOption[] Current Agent-confirmed options.
---@return table projection
function M.new(status, options)
  return setmetatable({
    status = status,
    settings = settings(options),
    entries = {},
    next_sequence = 1,
    revision = 1,
    omitted = false,
  }, Projection)
end

return M
