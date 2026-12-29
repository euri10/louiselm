---@class louiselm.session.ConfigValue
---@field value string Wire value identifier.
---@field name string Human-readable value name.
---@field description? string Optional agent-provided description.

---@class louiselm.session.ConfigOption
---@field id string Wire configuration identifier.
---@field name string Human-readable option name.
---@field description? string Optional agent-provided description.
---@field category? string Optional ACP semantic category.
---@field type "select"|"boolean" Supported input kind.
---@field current_value string|boolean Current agent-reported value.
---@field options? louiselm.session.ConfigValue[] Select values in agent order.

---@class louiselm.session.ContextUsage
---@field used number Tokens currently in context.
---@field size number Effective context window size.
---@field percentage number Derived percentage used, clamped to 100 when `used` exceeds `size`.
---@field pressure "normal"|"elevated"|"high"|"critical" Passive pressure state.
---@field stale boolean Whether a model change made this reading stale.

---@class louiselm.session.Cost
---@field amount number Agent-reported cumulative amount.
---@field currency string Agent-reported currency.

---@class louiselm.session.TurnUsage
---@field total_tokens? number
---@field input_tokens? number Fresh input, excluding cache reads and writes.
---@field output_tokens? number Generated tokens, including reasoning.
---@field thought_tokens? number
---@field cached_read_tokens? number
---@field cached_write_tokens? number

---@class louiselm.session.CumulativeUsage
---@field total louiselm.session.TurnUsage Agent-reported Session counts, including any Subagents and internal calls.
---@field models? { model: string, usage: louiselm.session.TurnUsage }[] Reported Model shares. Coverage may be partial.

---@class louiselm.session.SessionFailure
---@field id string Stable failure identifier.
---@field revision integer Monotonic revision for this identifier.
---@field severity "warning"|"error" Agent-provided urgency.
---@field title string Human-readable status title.
---@field category? string Recognized Agent-reported terminal failure category.
---@field resets_at? number Validated usage limit reset in Unix seconds.

---@class louiselm.session.DiscoveredSession
---@field agent string Configured agent definition name.
---@field session_id string Agent-side ACP session identifier.
---@field cwd string Authoritative primary workspace.
---@field title? string Agent-provided display title.
---@field name? string Custom name saved locally with this Session, never inferred.
---@field updated_at? string Agent-provided ISO 8601 activity timestamp.

local M = {}

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@param value unknown
---@return boolean
local function non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

---Classify one prompt callback. Callers must verify dispatch for that exact turn.
---A stop reason this version does not know still means that the Agent ended the
---turn. It is no proof of completion, and no reason to end the Session.
---@param result unknown ACP prompt result.
---@param turn_error? string Local or Agent failure.
---@param peer_ended? boolean True only for a confirmed Agent error reply.
---@return "completed"|"interrupted"|"unknown" outcome
function M.prompt_outcome(result, turn_error, peer_ended)
  if turn_error ~= nil then
    return peer_ended == true and "interrupted" or "unknown"
  end
  local reason = type(result) == "table" and result.stopReason
  if reason == "cancelled" then
    return "interrupted"
  end
  if reason == "end_turn" or reason == "max_tokens" or reason == "max_turn_requests" or reason == "refusal" then
    return "completed"
  end
  if type(reason) == "string" and reason ~= "" then
    return "interrupted"
  end
  return "unknown"
end

-- Parse the calendar once for both the UTC recording format and ACP reset
-- times. os.time would reinterpret the peer's clock in the editor's timezone.
---@param value string
---@return integer? seconds
---@return string? suffix
local function calendar(value)
  local year, month, day, hour, minute, second, suffix =
    value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
  if not year then
    return nil
  end
  year, month, day = tonumber(year), tonumber(month), tonumber(day)
  hour, minute, second = tonumber(hour), tonumber(minute), tonumber(second)
  local days = {
    31,
    (year % 4 == 0 and (year % 100 ~= 0 or year % 400 == 0)) and 29 or 28,
    31,
    30,
    31,
    30,
    31,
    31,
    30,
    31,
    30,
    31,
  }
  if month < 1 or month > 12 or day < 1 or day > days[month] or hour >= 24 or minute >= 60 or second >= 60 then
    return nil
  end
  local previous = year - 1
  local leaps = math.floor(previous / 4) - math.floor(previous / 100) + math.floor(previous / 400)
  local offset = (year - 1970) * 365 + (leaps - 477) + day - 1 -- 477 leap days through 1969.
  for index = 1, month - 1 do
    offset = offset + days[index]
  end
  return ((offset * 24 + hour) * 60 + minute) * 60 + second, suffix
end

---Validate a UTC timestamp and return its millisecond-sortable key.
---@param value unknown UTC timestamp with at most millisecond precision.
---@return string? key Nil for malformed dates or times.
function M.timestamp_key(value)
  if type(value) ~= "string" then
    return nil
  end
  local _, suffix = calendar(value)
  if suffix == nil or (suffix ~= "Z" and not suffix:match("^%.%d%d?%d?Z$")) then
    return nil
  end
  return value:sub(1, 19) .. ((suffix:match("%.(%d+)Z$") or "") .. "000"):sub(1, 3)
end

---Convert an RFC 3339 quota reset to Unix seconds, independent of local DST.
---@param value unknown
---@return number? seconds Nil for malformed or unzoned timestamps.
function M.reset_time(value)
  if type(value) ~= "string" then
    return nil
  end
  local seconds, suffix = calendar(value:upper())
  if seconds == nil or suffix == nil then
    return nil
  end
  local fraction = suffix:match("^%.%d+")
  if fraction then
    seconds = seconds + tonumber(fraction)
    suffix = suffix:sub(#fraction + 1)
  end
  if suffix == "Z" then
    return seconds
  end
  local sign, hour, minute = suffix:match("^([+-])(%d%d):(%d%d)$")
  if not sign or tonumber(hour) >= 24 or tonumber(minute) >= 60 then
    return nil
  end
  local offset = (tonumber(hour) * 60 + tonumber(minute)) * 60
  return seconds - (sign == "+" and offset or -offset)
end

---@param value unknown
---@return string? normalized
---@return boolean valid
local function optional_string(value)
  if value == nil or value == nvim.NIL then
    return nil, true
  end
  if type(value) == "string" then
    return value, true
  end
  return nil, false
end

---Read the opt-in Session activity extension; absent/unsupported versions are ignored.
---@param meta unknown Session update metadata.
---@return boolean? running False means authoritative idle, nil means absent/unsupported.
---@return string? error_message Malformed consumed state.
function M.session_activity(meta)
  if type(meta) ~= "table" then
    return nil
  end
  local value = meta["io.github.euri10.louiselm.sessionActivity"]
  if value == nil then
    return nil
  end
  if type(value) ~= "table" or type(value.version) ~= "number" then
    return nil, "malformed Session activity extension"
  end
  if value.version ~= 1 then
    return nil
  end
  if value.state == "idle" then
    return false
  end
  if value.state == "running" or value.state == "requires_action" then
    return true
  end
  return nil, "malformed Session activity state"
end

---@param value unknown
---@return boolean
local function absolute_path(value)
  if not non_empty_string(value) then
    return false
  end
  local call_ok, absolute = pcall(nvim.fs.abspath, value)
  return call_ok and absolute == value
end

---@param value table
---@return boolean
local function dense_array(value)
  local count = 0
  local maximum = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
      return false
    end
    count = count + 1
    maximum = math.max(maximum, key)
  end
  return count == maximum
end

---@param value unknown
---@return louiselm.session.ConfigValue[]? values
local function parse_values(value)
  if type(value) ~= "table" or not dense_array(value) then
    return nil
  end
  local values = {}
  local seen = {}
  for index, item in ipairs(value) do
    if type(item) ~= "table" or not non_empty_string(item.value) or not non_empty_string(item.name) then
      return nil
    end
    local description, valid = optional_string(item.description)
    if not valid or seen[item.value] then
      return nil
    end
    seen[item.value] = true
    values[index] = { value = item.value, name = item.name, description = description }
  end
  return values
end

---Validate and copy a complete agent-provided configuration option list.
---Unknown future option kinds are omitted; malformed supported kinds fail.
---@param value unknown
---@return louiselm.session.ConfigOption[]? options
---@return string? error_message
function M.config_options(value)
  if value == nil then
    return {}
  end
  if type(value) ~= "table" or not dense_array(value) then
    return nil, "configOptions must be an array"
  end
  local options = {}
  local seen = {}
  for _, item in ipairs(value) do
    if type(item) ~= "table" or not non_empty_string(item.type) then
      return nil, "config option must contain a type"
    end
    if item.type == "select" or item.type == "boolean" then
      local description, valid = optional_string(item.description)
      if
        not non_empty_string(item.id)
        or not non_empty_string(item.name)
        or not valid
        or (item.category ~= nil and not non_empty_string(item.category))
      then
        return nil, "config option has malformed common fields"
      end
      if seen[item.id] then
        return nil, "config option id is duplicated"
      end
      seen[item.id] = true
      local option = {
        id = item.id,
        name = item.name,
        description = description,
        category = item.category,
        type = item.type,
        current_value = item.currentValue,
      }
      if item.type == "boolean" then
        if type(item.currentValue) ~= "boolean" or item.options ~= nil then
          return nil, "boolean config option is malformed"
        end
      else
        local values = parse_values(item.options)
        if type(item.currentValue) ~= "string" or values == nil then
          return nil, "select config option is malformed"
        end
        local current_exists = false
        for _, current in ipairs(values) do
          if current.value == item.currentValue then
            current_exists = true
            break
          end
        end
        if not current_exists then
          return nil, "select config option currentValue is not available"
        end
        option.options = values
      end
      options[#options + 1] = option
    end
  end
  return options
end

---Validate and copy one ACP session/list page, ignoring unknown optional fields.
---@param value unknown ACP ListSessionsResponse value.
---@param agent string Configured agent definition name.
---@param cwd_filter? string Exact workspace to retain defensively.
---@return louiselm.session.DiscoveredSession[]? sessions
---@return string? next_cursor
---@return string? error_message
function M.discovery_page(value, agent, cwd_filter)
  if type(value) ~= "table" or type(value.sessions) ~= "table" or not dense_array(value.sessions) then
    return nil, nil, "response must contain a sessions array"
  end
  local next_cursor, cursor_valid = optional_string(value.nextCursor)
  if not cursor_valid then
    return nil, nil, "nextCursor must be a string"
  end

  local sessions = {}
  for _, item in ipairs(value.sessions) do
    if type(item) ~= "table" or not non_empty_string(item.sessionId) or not absolute_path(item.cwd) then
      return nil, nil, "session entry has malformed fields"
    end
    local title, title_valid = optional_string(item.title)
    local updated_at, updated_at_valid = optional_string(item.updatedAt)
    if not title_valid or not updated_at_valid then
      return nil, nil, "session entry has malformed fields"
    end
    if cwd_filter == nil or item.cwd == cwd_filter then
      sessions[#sessions + 1] = {
        agent = agent,
        session_id = item.sessionId,
        cwd = item.cwd,
        title = title,
        updated_at = updated_at,
      }
    end
  end
  return sessions, next_cursor
end

---Return whether a session discovery workspace is an absolute non-empty path.
---@param value unknown
---@return boolean valid
function M.discovery_cwd(value)
  return absolute_path(value)
end

---Find a supported configuration option by id.
---@param options louiselm.session.ConfigOption[]
---@param id string
---@return louiselm.session.ConfigOption? option
function M.find_option(options, id)
  for _, option in ipairs(options) do
    if option.id == id then
      return option
    end
  end
end

---Return the current model-category value, when advertised.
---@param options louiselm.session.ConfigOption[]
---@return string|boolean|nil value
function M.model_value(options)
  for _, option in ipairs(options) do
    if option.category == "model" then
      return option.current_value
    end
  end
end

---Validate and copy an agent-advertised command list, skipping malformed entries.
---A malformed top-level value is treated as empty rather than rejected, matching the wire
---format's own tolerance for a noisy or partially malformed command stream: the cache is always
---replaced with whatever is valid instead of failing the whole notification and going stale.
---@param value unknown
---@return louiselm.session.AvailableCommand[] commands Valid entries in agent order; duplicates are kept.
---@return string[] diagnostics One message per skipped malformed entry.
function M.available_commands(value)
  local diagnostics = {}
  if type(value) ~= "table" or not dense_array(value) then
    if value ~= nil then
      diagnostics[1] = "availableCommands must be an array"
    end
    return {}, diagnostics
  end
  local commands = {}
  for index, item in ipairs(value) do
    if type(item) == "table" and non_empty_string(item.name) and non_empty_string(item.description) then
      commands[#commands + 1] = { name = item.name, description = item.description }
    else
      diagnostics[#diagnostics + 1] = "skipped malformed available command at index " .. index
    end
  end
  return commands, diagnostics
end

---Whether Codex's ACP thread-status extension reports an error for the current turn.
---Wait for the prompt response's typed diagnostic. If it supplies only end_turn,
---this flag still prevents the failed turn from being reported as successful.
---@param value unknown ACP session update `_meta` value.
---@return boolean
function M.codex_system_error(value)
  if type(value) ~= "table" then
    return false
  end
  local codex = value.codex
  local thread_status = type(codex) == "table" and codex.threadStatus or nil
  return type(thread_status) == "table" and thread_status.type == "systemError"
end

---Reduce a replacement ACP plan to counts and one short step for this turn.
---@param entries unknown ACP plan entries.
---@return {completed: integer, total: integer, step?: string, active: boolean}? plan Nil for empty or malformed progress.
function M.plan(entries)
  if type(entries) ~= "table" or not nvim.islist(entries) or #entries == 0 then
    return nil
  end
  local completed, active, pending = 0, nil, nil
  for _, entry in ipairs(entries) do
    if type(entry) ~= "table" or not non_empty_string(entry.content) then
      return nil
    end
    if entry.status == "completed" then
      completed = completed + 1
    elseif entry.status == "in_progress" then
      active = active or entry.content
    elseif entry.status == "pending" then
      pending = pending or entry.content
    else
      return nil
    end
  end
  local step = active or pending
  if step then
    local last = nvim.str_byteindex(step, "utf-32", 60, false)
    step = step:sub(1, last):gsub("[%c%s]+", " ") .. (last < #step and "…" or "")
    if step:lower():find("%f[%a]data:") or step:find("://", 1, true) then
      step = nil
    end
  end
  return { completed = completed, total = #entries, step = step, active = active ~= nil }
end

local FAILURE_TITLE_LIMIT = 256
local FAILURE_CATEGORIES = { "access", "connection", "limit", "request", "service" }

---Validate the supported JetBrains AIR session-failure metadata fields.
---Unknown extension fields are deliberately ignored.
---@param value unknown ACP session update `_meta` value.
---@return louiselm.session.SessionFailure? failure
---@return string? error_message Malformed supported metadata; absent/unsupported extensions are ignored.
function M.session_failure(value)
  if type(value) ~= "table" then
    return nil
  end
  local jetbrains = value.jetbrains
  local air = type(jetbrains) == "table" and jetbrains.air or nil
  if type(air) ~= "table" or air.version ~= 1 or air.sessionFailure == nil then
    return nil
  end
  local failure = air.sessionFailure
  if
    type(failure) ~= "table"
    or not non_empty_string(failure.id)
    or type(failure.revision) ~= "number"
    or failure.revision < 1
    or failure.revision % 1 ~= 0
    or (failure.severity ~= "warning" and failure.severity ~= "error")
    or not non_empty_string(failure.title)
  then
    return nil, "malformed Session failure metadata"
  end
  local title = failure.title:gsub("%c+", " ")
  if nvim.str_byteindex(title, "utf-32", FAILURE_TITLE_LIMIT, false) < #title then
    title = title:sub(1, nvim.str_byteindex(title, "utf-32", FAILURE_TITLE_LIMIT - 1)) .. "…"
  end
  return {
    id = failure.id,
    revision = failure.revision,
    severity = failure.severity,
    category = failure.severity == "error"
        and nvim.tbl_contains(FAILURE_CATEGORIES, failure.category)
        and failure.category
      or nil,
    title = title,
    resets_at = failure.severity == "error" and failure.category == "limit" and M.reset_time(failure.resetsAt) or nil,
  }
end

---Read a Claude rejection candidate. A later report supersedes it, while
---ordinary usage frames carry no rate information and leave it alone.
---@param meta unknown ACP usage update metadata.
---@return louiselm.session.SessionFailure? candidate Only meaningful if work stops.
---@return boolean reported Whether to replace the previous candidate.
function M.claude_rejection(meta)
  if type(meta) ~= "table" or meta["_claude/rateLimit"] == nil then
    return nil, false
  end
  local info = meta["_claude/rateLimit"]
  if
    type(info) ~= "table"
    or info.status ~= "rejected"
    or (info.overageStatus ~= nil and info.overageStatus ~= "rejected")
    or (info.isUsingOverage ~= nil and info.isUsingOverage ~= false)
    or (info.overageInUse ~= nil and info.overageInUse ~= false)
  then
    return nil, true
  end
  local reset = info.resetsAt
  -- Unix seconds through year 9999, never milliseconds or arbitrary date input.
  if type(reset) ~= "number" or reset <= 0 or reset > 253402300799 or reset % 1 ~= 0 then
    reset = nil
  end
  return {
    id = "_claude/rateLimit",
    revision = 1,
    severity = "error",
    category = "limit",
    title = "Usage limit reached",
    resets_at = reset,
  },
    true
end

local function finite_nonnegative(value)
  return type(value) == "number" and value >= 0 and value < math.huge
end

---Validate one context/cost usage update.
---`used` above `size` is accepted rather than rejected: an over-full window is a
---real state agents report, notably on the first mid-turn update after
---session/load, where the agent streams its default window size until the turn
---result corrects it to the model's real one. Such an update is reported as a
---saturated context, not as a protocol violation.
---@param value unknown
---@return louiselm.session.ContextUsage? context
---@return louiselm.session.Cost? cost
---@return boolean cost_present
function M.usage_update(value)
  if
    type(value) ~= "table"
    or not finite_nonnegative(value.used)
    or not finite_nonnegative(value.size)
    or value.size == 0
  then
    return nil, nil, false
  end
  local percentage = math.min(value.used / value.size * 100, 100)
  local pressure = "normal"
  if percentage >= 95 then
    pressure = "critical"
  elseif percentage >= 90 then
    pressure = "high"
  elseif percentage >= 75 then
    pressure = "elevated"
  end
  local context = {
    used = value.used,
    size = value.size,
    percentage = percentage,
    pressure = pressure,
    stale = false,
  }
  if value.cost == nil then
    return context, nil, false
  end
  if value.cost == nvim.NIL then
    return context, nil, true
  end
  if
    type(value.cost) ~= "table"
    or not finite_nonnegative(value.cost.amount)
    or type(value.cost.currency) ~= "string"
    or value.cost.currency:match("^[A-Z][A-Z][A-Z]$") == nil
  then
    return nil, nil, false
  end
  return context, { amount = value.cost.amount, currency = value.cost.currency }, true
end

local USAGE_FIELDS = {
  { wire = "totalTokens", internal = "total_tokens" },
  { wire = "inputTokens", internal = "input_tokens" },
  { wire = "outputTokens", internal = "output_tokens" },
  { wire = "thoughtTokens", internal = "thought_tokens" },
  { wire = "cachedReadTokens", internal = "cached_read_tokens" },
  { wire = "cachedWriteTokens", internal = "cached_write_tokens" },
}

local MAX_TOKENS = 9007199254740991

local function usage_fields(value, per_call)
  if type(value) ~= "table" then
    return nil
  end
  local usage = {}
  for _, field in ipairs(USAGE_FIELDS) do
    local amount = value[field.wire]
    if amount ~= nil and not (per_call and amount == nvim.NIL) then
      if type(amount) ~= "number" or amount < 0 or amount % 1 ~= 0 or (per_call and amount > MAX_TOKENS) then
        return nil
      end
      usage[field.internal] = amount
    end
  end
  return usage
end

-- ACP calls and cumulative snapshots share the same inclusive wire units.
local function measurement(value)
  local call = usage_fields(value, true)
  if not call or not call.total_tokens then
    return nil
  end
  local total, input, output = call.total_tokens, call.input_tokens, call.output_tokens
  local read, write, thought = call.cached_read_tokens, call.cached_write_tokens, call.thought_tokens
  -- Missing parts establish lower bounds only. Never infer their counts.
  local cached = (read or 0) + (write or 0)
  if
    (input and output and input + output ~= total)
    or (input and cached > input)
    or (output and thought and thought > output)
    or (input or cached) + (output or thought or 0) > total
  then
    return nil
  end
  call.input_tokens = input and read and write and input - cached
  return call
end

---Read a replacement Session snapshot. Omission or malformed telemetry
---preserves the last valid report. Explicit JSON null clears the report.
---@param previous? louiselm.session.CumulativeUsage
---@param value unknown ACP usage_update.cumulativeUsage.
---@return louiselm.session.CumulativeUsage? snapshot
function M.cumulative_usage(previous, value)
  if value == nvim.NIL then
    return nil
  end
  local total = measurement(value)
  if not total then
    return previous
  end
  if value.models == nil or value.models == nvim.NIL then
    return { total = total }
  end
  if type(value.models) ~= "table" or not nvim.islist(value.models) then
    return previous
  end
  local models, seen, sums, covered = {}, {}, {}, {}
  for _, part in ipairs(value.models) do
    local id = type(part) == "table" and part.model
    if type(id) ~= "string" or not id:find("%S") or id:find("%c") or seen[id] then
      return previous
    end
    local usage = measurement(part.usage)
    if not usage then
      return previous
    end
    -- Compare inclusive wire counts. Unattributed tokens can explain
    -- a gap, but a fully reported split must agree in both directions.
    for _, field in ipairs(USAGE_FIELDS) do
      local key = field.wire
      if type(value[key]) == "number" and type(part.usage[key]) == "number" then
        sums[key] = (sums[key] or 0) + part.usage[key]
        covered[key] = (covered[key] or 0) + part.usage.totalTokens
        if sums[key] > value[key] or value[key] - sums[key] > value.totalTokens - covered[key] then
          return previous
        end
      end
    end
    seen[id] = true
    models[#models + 1] = { model = id, usage = usage }
  end
  return { total = total, models = models }
end

---Add one ACP token_usage measurement. Each update is new, even when equal.
---Only fields reported for every measured call can describe the whole turn.
---@param previous? louiselm.session.TurnUsage|false Prior sum, false after overflow.
---@param value unknown Inclusive ACP usage object.
---@return louiselm.session.TurnUsage|false|nil sum Unchanged on malformed input, false on overflow.
function M.add_token_usage(previous, value)
  if previous == false then
    return false
  end
  local call = measurement(value)
  if not call then
    return previous
  end
  local total = call.total_tokens
  if previous then
    if previous.total_tokens + total > MAX_TOKENS then
      return false
    end
    for _, field in ipairs(USAGE_FIELDS) do
      local key = field.internal
      call[key] = previous[key] and call[key] and previous[key] + call[key]
    end
  end
  return call
end

---Prefer measured calls. Older Agents report a single total with fresh input.
---@param value unknown Optional legacy PromptResponse.usage.
---@param calls? louiselm.session.TurnUsage|false Sum of call measurements, false on overflow.
---@return louiselm.session.TurnUsage? usage Absent for unmeasured or overflowed turns.
---@return boolean valid False on malformed legacy usage.
function M.turn_usage(value, calls)
  if calls ~= nil then
    return calls or nil, true
  end
  if value == nil or value == nvim.NIL then
    return nil, true
  end
  local usage = usage_fields(value, false)
  return usage, usage ~= nil
end

return M
