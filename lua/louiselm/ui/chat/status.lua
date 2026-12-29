---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local M = {}

local TOOL_LABELS = {
  pending = "Pending",
  in_progress = "Running",
  completed = "Completed",
  failed = "Failed",
  cancelled = "Cancelled",
  unknown = "Unknown",
}

local REASONS = {
  permission_rule = "Permission rule",
  auto_mode = "Auto mode",
  user_rejected = "Permission rejected",
  operator = "Operator decision",
  policy = "Permission policy",
}

-- Only display prose once a refusal is established. Keep full text in InspectTool.
local function explanation(content)
  if type(content) ~= "table" then
    return nil
  end
  for _, block in ipairs(content) do
    local part = type(block) == "table" and block.type == "content" and block.content
    if type(part) == "table" and part.type == "text" and type(part.text) == "string" then
      -- Claude wraps a plain safety message in a Markdown code fence.
      local text = nvim.fn.strcharpart(part.text, 0, 256):gsub("^%s*```%s*", ""):gsub("%s*```%s*$", "")
      text = nvim.trim(text:gsub("[%c%s]+", " "))
      if text ~= "" then
        local short = nvim.fn.strcharpart(text, 0, 72)
        return short == text and short or short .. "…"
      end
    end
  end
end

---@param result louiselm.session.ToolResult
---@param content? unknown
---@return string?
function M.tool_reason(result, content)
  if result.outcome == "completed" and result.exit_code == 0 then
    return nil
  end
  if result.outcome == "denied" then
    return explanation(content) or REASONS[result.reason]
  end
  return result.exit_code and "Exit " .. result.exit_code or REASONS[result.reason]
end

---@param result louiselm.session.ToolResult
---@param content? unknown
---@return string label
function M.tool_label(result, content)
  local label = result.outcome == "denied" and "Denied" or TOOL_LABELS[result.outcome]
  local reason = M.tool_reason(result, content)
  return label .. (reason and " · " .. reason or "")
end

---Use only the reported tool status, including during replay.
---@param value unknown Last reported status.
---@return string status
---@return string label
function M.tool_status(value)
  local status = type(value) == "string" and TOOL_LABELS[value] and value or "unknown"
  return status, TOOL_LABELS[status]
end

---@param value string
---@return string line
local function single_line(value)
  return (value:gsub("[\r\n]", " "))
end

---Return a human-readable label for an option's current value.
---For select options, resolves the wire value to its ConfigValue name when available.
---@param option louiselm.session.ConfigOption
---@return string
function M.option_display_value(option)
  if option.type == "select" and type(option.options) == "table" then
    for _, v in ipairs(option.options) do
      if v.value == option.current_value then
        return v.name
      end
    end
  end
  return tostring(option.current_value)
end

local ACP_HIGHLIGHT = "LouiselmAcpValue"
local DERIVED_HIGHLIGHT = "LouiselmDerivedValue"

local STATUS_HIGHLIGHTS = {
  ready = "LouiselmStatusReady",
  preparing = "LouiselmStatusActive",
  admitting = "LouiselmStatusActive",
  prompting = "LouiselmStatusActive",
  running = "LouiselmStatusActive",
  configuring = "LouiselmStatusActive",
  starting = "LouiselmStatusActive",
  waiting_permission = "LouiselmStatusWarning",
  cancelling = "LouiselmStatusWarning",
  disposing = "LouiselmStatusWarning",
  error = "LouiselmStatusError",
  disposed = "LouiselmStatusWarning",
}

-- Must be a plain dotted name Vim can resolve at click-dispatch time, not a
-- call expression: `v:lua.require('...').winbar_click` is silently never
-- invoked on a real click (louiselm-7ios). `command.lua` registers this
-- global as a stable forwarder to its own reassignable `M.winbar_click`.
local WINBAR_CLICK_HANDLER = "v:lua.__louiselm_winbar_click"
local LIMITS_CLICK_TARGET = 99
local OPTIONS_CLICK_TARGET = 98
local RESUME_CLICK_TARGET = 97

---@param value number
---@return string
local function format_number(value)
  if value % 1 == 0 then
    return string.format("%.0f", value)
  end
  return tostring(value)
end

---Round the Session's derived context percentage for display.
---@param percentage number Validated, clamped percentage.
---@return integer percent
function M.context_percent(percentage)
  return tonumber(string.format("%.0f", percentage)) --[[@as integer]]
end

---@param agent string
---@param acp_session_id string
---@return string
local function report_id(agent, acp_session_id)
  return agent .. "/" .. acp_session_id
end

---@param value string
---@return string
local function statusline_escape(value)
  return (single_line(value):gsub("%%", function()
    return "%%"
  end))
end

---Render a failure on one line, using local time for a known reset.
---@param title string Sanitized diagnostic.
---@param resets_at? number Unix seconds.
---@param queue_blocker? "paused"|"uncertain" Current queue state.
---@return string text Plain text, without statusline escapes.
function M.failure_text(title, resets_at, queue_blocker)
  if not resets_at then
    return single_line(title)
  end
  if os.time() >= resets_at then
    if queue_blocker == "uncertain" then
      return "Usage limit reset · Review :LouiselmQueue"
    elseif queue_blocker == "paused" then
      return "Usage limit reset · :LouiselmQueue → Continue queue"
    end
    return "Usage limit reset, you can continue"
  end
  return single_line(title) .. ", resets " .. os.date("%H:%M", math.ceil(resets_at))
end

local REQUEST_HINTS = {
  authentication = "Sign in outside Neovim, then run :LouiselmSessionNew",
  capacity = "At capacity · Try later or choose another Model",
  protocol = "ACP error · Run :checkhealth louiselm",
}

---@param state louiselm.session.State
---@return string? text
local function failure_label(state)
  if state.status == "error" and state.rpc_failure then
    return REQUEST_HINTS[state.rpc_failure]
  end
  local failure = state.session_failure
  if
    failure
    and (
      failure.severity == "error"
      or state.status == "ready"
      or state.status == "running"
      or state.status == "prompting"
    )
  then
    return M.failure_text(failure.title, failure.resets_at, state.queue_blocker)
  end
end

-- The phone shows the same words. tests/fixtures/session_status.json checks both sides.
local STATUS_LABELS = {
  ready = "Your turn",
  preparing = "Preparing",
  admitting = "Preparing",
  prompting = "Model responding",
  rewinding = "Rewinding conversation",
  running = "Model responding",
  configuring = "Starting",
  starting = "Starting",
  waiting_permission = "Permission needed",
  cancelling = "Stopping",
  disposing = "Closing",
  error = "Error",
}

---Describe one Session's state in the words shared with the phone.
---@param state louiselm.session.State
---@return string
local function turn_label(state)
  if state.stop_recovery then
    local siblings = state.stop_recovery.siblings
    return "No reply · :LouiselmCancel for options"
      .. (#siblings > 0 and " · Process shared with " .. table.concat(siblings, ", ") or "")
  end
  if state.status == "disposed" and state.disposal_reason ~= nil then
    return single_line(state.disposal_reason)
  end
  local failure = failure_label(state)
  if failure then
    return failure
  end
  if state.recording_error ~= nil then
    return "Recording failed — retry to recover"
  end
  if state.status == "ready" and state.source == "loaded" and state.queue_blocker == "uncertain" then
    return "Send blocked · Outcome unknown · :LouiselmQueue"
  end
  if state.status == "ready" and state.unread_turn_id then
    return "Unread answer"
  end
  return STATUS_LABELS[state.status] or "Unavailable"
end
M.turn_label = turn_label

---@param state louiselm.session.State
---@return table<string, string>
local function session_cells(state)
  local cells = {
    id = state.id,
    name = state.name ~= state.id and state.name or "",
    status = turn_label(state),
    skills = state.skills_policy and "skills: " .. state.skills_policy or "",
    agent = state.agent,
    loaded = state.source == "loaded" and "loaded" or "",
    identity = state.acp_session_id and report_id(state.agent, state.acp_session_id) or "",
  }
  if state.activity ~= nil then
    cells.activity = "activity=" .. state.activity
  end
  if state.context ~= nil then
    local stale = state.context.stale and " stale" or ""
    cells.context = string.format(
      "context=%s/%s (%.0f%%%s)",
      format_number(state.context.used),
      format_number(state.context.size),
      M.context_percent(state.context.percentage),
      stale
    )
  end
  if state.cost ~= nil then
    cells.cost = "cost=" .. format_number(state.cost.amount) .. " " .. state.cost.currency
  end
  return cells
end

---@param option louiselm.session.ConfigOption
---@return string
local function session_option_column(option)
  -- Agents use different ids/labels for effort, but advertise its shared meaning.
  if option.category == "thought_level" then
    return "category:thought_level"
  end
  -- model_config groups distinct controls; only matching labels share a column.
  if option.category == "model_config" then
    return "category:model_config:" .. option.name
  end
  return "option:" .. option.id
end

---Choose one colour for the Session list, picker and current turn.
---@param state louiselm.session.State
---@return string group
local function session_group(state)
  if state.status == "error" or (state.session_failure and state.session_failure.severity == "error") then
    return STATUS_HIGHLIGHTS.error
  end
  if state.unread_turn_id or state.session_failure then
    return "LouiselmStatusWarning"
  end
  return STATUS_HIGHLIGHTS[state.status] or "LouiselmStatusWarning"
end

---Render aligned picker labels from one opening's snapshots; inputs are unchanged.
---@param states louiselm.session.State[]
---@return string[] labels Labels in snapshot order; empty for no Sessions.
---@return {[1]: string, [2]?: string}[][] chunks Per-label text/highlight chunks whose
---text concatenates to the label; only the status cell carries a group.
function M.session_labels(states)
  local columns = { "id", "name", "status", "skills", "agent", "loaded" }
  local seen_options = {}
  local rows = {}
  local ambiguous = {}
  -- Freeze one opening so filtering and repeated rendering use the same widths/values.
  for _, state in ipairs(states) do
    local seen = {}
    for _, option in ipairs(state.config_options or {}) do
      local column = session_option_column(option)
      if seen[column] then
        ambiguous[column] = true
      end
      seen[column] = true
    end
  end
  for index, state in ipairs(states) do
    rows[index] = session_cells(state)
    for _, option in ipairs(state.config_options or {}) do
      local column = session_option_column(option)
      -- Ambiguous semantic matches fall back for the whole opening; retain every control.
      if ambiguous[column] then
        column = "option:" .. option.id
      end
      rows[index][column] = option.name .. "=" .. M.option_display_value(option)
      if not seen_options[column] then
        seen_options[column] = true
        columns[#columns + 1] = column
      end
    end
  end
  nvim.list_extend(columns, { "activity", "context", "cost", "identity" })

  local widths = {}
  for _, row in ipairs(rows) do
    for _, column in ipairs(columns) do
      -- Tabs depend on their starting column; normalize them before measuring cells.
      local value = single_line(row[column] or ""):gsub("\t", " ")
      row[column] = value
      widths[column] = math.max(widths[column] or 0, nvim.fn.strdisplaywidth(value))
    end
  end

  local labels = {}
  local chunks = {}
  for index, row in ipairs(rows) do
    local parts = {}
    local before, status_cell
    for _, column in ipairs(columns) do
      local width = widths[column]
      if width > 0 then
        local value = row[column]
        local cell = value .. string.rep(" ", width - nvim.fn.strdisplaywidth(value))
        if column == "status" then
          before = table.concat(parts, " · ") .. (#parts > 0 and " · " or "")
          status_cell = cell
        end
        parts[#parts + 1] = cell
      end
    end
    local label = table.concat(parts, " · ")
    labels[index] = label
    -- The status column is never empty ("Unavailable" fallback), so it always splits the label.
    local group = session_group(states[index])
    chunks[index] = {
      { before },
      { status_cell, group },
      { label:sub(#before + #status_cell + 1) },
    }
  end
  return labels, chunks
end

---@param state louiselm.session.State
---@return string raw
---@return string derived
local function context_display(state)
  local context = state.context
  if context == nil then
    return "", ""
  end
  local raw = "context=" .. format_number(context.used) .. "/" .. format_number(context.size)
  local derived = M.context_percent(context.percentage) .. "%"
  if context.stale then
    derived = derived .. " stale"
  end
  return raw, derived
end

---@param state louiselm.session.State
---@return string?
local function cost_display(state)
  if state.cost == nil then
    return nil
  end
  return "cost=" .. format_number(state.cost.amount) .. " " .. single_line(state.cost.currency)
end

---@param state louiselm.session.State
---@return string
local function header_identity(state)
  local agent = single_line(state.agent)
  local parts = {
    state.acp_session_id and report_id(agent, single_line(state.acp_session_id)) or agent,
  }
  if state.name ~= nil and state.name ~= state.id then
    parts[#parts + 1] = single_line(state.name)
  end
  parts[#parts + 1] = single_line(state.id)
  return "# " .. table.concat(parts, " · ")
end

---@class louiselm.ui.HeaderHighlight
---@field line integer Zero-based header line.
---@field start_col integer Zero-based byte column.
---@field end_col integer Exclusive zero-based byte column.
---@field group string Highlight group name.

---@param highlights louiselm.ui.HeaderHighlight[]
---@param line integer
---@param start_col integer
---@param text string
---@param group string
local function add_header_highlight(highlights, line, start_col, text, group)
  highlights[#highlights + 1] = {
    line = line,
    start_col = start_col,
    end_col = start_col + #text,
    group = group,
  }
end

local function reader_summary(reader)
  local summary = reader.enabled and "on" or "off"
  if reader.runtime == "unsupported" then
    summary = summary .. " unsupported"
  end
  local outcome = reader.outcome
  if outcome and outcome.status == "fallback" and outcome.reason == "disabled" then
    return summary .. " · cancelled · direct read"
  end
  if outcome then
    summary = summary .. " " .. outcome.status .. (outcome.reason and " " .. outcome.reason or "")
  end
  return summary
end

---Describe configured authority separately from the result of the last attempt.
---@param reader louiselm.session.ReaderState
---@return string label
function M.reader(reader)
  local limits = reader.limits
  return string.format(
    "%s · %s · %s %s/%s/%s · %d files, %d directories, %d exclusions · ≥%d B · %d jobs/turn · %d B in, %d B out · %d tokens · %g s",
    reader_summary(reader),
    reader.runtime == "verified" and "v1 verified" or "direct",
    reader.outcome and reader.outcome.status == "completed" and "approved" or "configured",
    single_line(reader.agent),
    single_line(reader.provider),
    single_line(reader.model),
    reader.scope.files,
    reader.scope.directories,
    reader.scope.exclusions,
    reader.min_bytes,
    reader.requests,
    limits.input_bytes,
    limits.output_bytes,
    limits.max_tokens,
    limits.timeout_ms / 1000
  )
end

local function routing_summary(state)
  local classifier = state.classifier
  if classifier and classifier.classifying then
    return "Classifying"
  end
  if state.auto_mode == "manual" then
    return classifier and "Classifier bypassed by pin" or "Classifier off"
  end
  if not classifier then
    return "Rules only · classifier off"
  end
  local decision = state.routing_decision
  local selection = decision and decision.selection
  local receipt = selection and selection.classifier
  if not receipt then
    return selection and "Rules" or "Rules first · classifier enabled"
  end
  local outcome = receipt.outcome
  if outcome == "selected" then
    return "Classified"
  end
  if outcome == "cancelled" then
    return "Classifier cancelled"
  end
  local label = ({ deadline = "timeout", no_candidate = "no eligible candidate" })[outcome]
  return "Baseline · classifier " .. (label or outcome:gsub("_", " "))
end

local function overhead(receipt, usage)
  local tokens = usage and usage.tokens
  local cost = usage and usage.costs[1]
  local parts = {
    receipt.elapsed_ms .. " ms",
    tokens and tokens.total_tokens and tokens.total_tokens.total .. " tokens" or "tokens unknown",
  }
  for _, key in ipairs({ "input", "output", "thought", "cached_read", "cached_write" }) do
    local metric = tokens and tokens[key .. "_tokens"]
    if metric then
      parts[#parts + 1] = key:gsub("_", " ") .. " " .. metric.total
    end
  end
  parts[#parts + 1] = cost and cost.total .. " " .. cost.currency or "cost unknown"
  return table.concat(parts, " · ")
end

---Read-only routing details. Keep standing permission separate from actual dispatch.
---@param state louiselm.session.State
---@return string[] lines Empty without routing controls.
function M.routing(state)
  if not state.auto_mode then
    return {}
  end
  local lines = { routing_summary(state) }
  local classifier = state.classifier
  local decision = state.routing_decision
  local selection = decision and decision.selection
  if selection and selection.fallback_reason ~= "selection_incomplete" then
    local pair = selection.requested
    local reason = selection.rule and " · " .. single_line(selection.rule) or ""
    if not selection.classifier and selection.fallback_reason then
      reason = reason .. " · baseline (" .. selection.fallback_reason:gsub("_", " ") .. ")"
    end
    local request = " · main request "
      .. single_line(pair.model)
      .. (pair.effort and " / " .. single_line(pair.effort) or "")
    if state.auto_mode == "manual" then
      lines[#lines + 1] = "Previous Auto decision" .. reason .. request
    else
      lines[1] = lines[1] .. reason .. request
    end
  end
  if classifier then
    local receipt = selection and selection.classifier
    if receipt then
      local sent = receipt.disclosure
      lines[#lines + 1] = sent
          and string.format(
            "Dispatched to %s · helper %s · %d B · %d recent exchange%s",
            single_line(sent.provider),
            single_line(sent.model),
            sent.input_bytes,
            sent.recent_turns,
            sent.recent_turns == 1 and "" or "s"
          )
        or "No recorded dispatch"
      lines[#lines + 1] = "Classifier overhead · " .. overhead(receipt, classifier.usage)
    end
    lines[#lines + 1] = "Classifier approval · Provider "
      .. single_line(classifier.provider)
      .. " · helper "
      .. single_line(classifier.model)
      .. " · independent of Reader"
    lines[#lines + 1] = string.format(
      "Prompt + workload names + Skill/phase + up to %d recent exchange%s · %d B · 2 s",
      classifier.recent_turns,
      classifier.recent_turns == 1 and "" or "s",
      classifier.input_bytes
    )
    lines[#lines + 1] = "Include helper charges in task cost · cancellation may still be billed"
  end
  return lines
end

---Render four diagnostic header lines and byte-based highlights without editor mutations.
---@param state louiselm.session.State
---@return string[] lines
---@return louiselm.ui.HeaderHighlight[] highlights Empty where no values are reported.
function M.session_header(state)
  local highlights = {}
  local display_text = "display=" .. turn_label(state)
  local session_parts = {
    "status=" .. tostring(state.status or "unknown"),
    display_text,
  }
  local plan = state.plan
  if plan then
    session_parts[#session_parts + 1] = ("Plan %d/%d"):format(plan.completed, plan.total)
    if plan.step then
      session_parts[#session_parts + 1] = plan.step .. (plan.active and " (in progress)" or " (next)")
    end
  end
  if state.skills_policy ~= nil then
    session_parts[#session_parts + 1] = "skills=" .. state.skills_policy
  end
  if state.source == "loaded" then
    session_parts[#session_parts + 1] = "source=loaded"
  end
  if state.auto_mode ~= nil then
    session_parts[#session_parts + 1] = "routing=" .. (state.auto_mode == "auto" and "Auto" or "Pinned")
  end
  nvim.list_extend(session_parts, M.routing(state))
  if state.reader then
    session_parts[#session_parts + 1] = "reader=" .. M.reader(state.reader)
  end
  if state.routing_recovery ~= nil then
    session_parts[#session_parts + 1] = "recovery=" .. (state.auto_mode == "auto" and "baseline" or "pinned")
  end
  local session_line = "Session: " .. table.concat(session_parts, " · ")
  local display_start = assert(session_line:find(display_text, 1, true)) - 1
  add_header_highlight(highlights, 1, display_start, display_text, session_group(state))

  local options_line = "ACP options:"
  for index, option in ipairs(state.config_options or {}) do
    options_line = options_line .. (index == 1 and " " or " · ")
    local option_text = single_line(option.name) .. "=" .. single_line(M.option_display_value(option))
    local start_col = #options_line
    options_line = options_line .. option_text
    add_header_highlight(highlights, 2, start_col, option_text, ACP_HIGHLIGHT)
  end

  local telemetry_line = "Telemetry:"
  local raw_context, derived_context = context_display(state)
  if raw_context ~= "" then
    telemetry_line = telemetry_line .. " "
    local raw_start = #telemetry_line
    telemetry_line = telemetry_line .. raw_context
    add_header_highlight(highlights, 3, raw_start, raw_context, ACP_HIGHLIGHT)
    telemetry_line = telemetry_line .. " ("
    local derived_start = #telemetry_line
    telemetry_line = telemetry_line .. derived_context
    add_header_highlight(highlights, 3, derived_start, derived_context, DERIVED_HIGHLIGHT)
    telemetry_line = telemetry_line .. ")"
  end
  local cost = cost_display(state)
  if cost ~= nil then
    telemetry_line = telemetry_line .. (raw_context == "" and " " or " · ")
    local cost_start = #telemetry_line
    telemetry_line = telemetry_line .. cost
    add_header_highlight(highlights, 3, cost_start, cost, ACP_HIGHLIGHT)
  end

  return { header_identity(state), session_line, options_line, telemetry_line }, highlights
end

---@param group string
---@param text string
---@return string
local function winbar_segment(group, text)
  return "%#" .. group .. "#" .. statusline_escape(text) .. "%*"
end

---@class louiselm.ui.WinbarEntry
---@field id string
---@field group string
---@field text string
---@field attention boolean
---@field overflow_glyph? string Glyph for a collapsible entry; absent for pinned permission/error entries.

---@param state louiselm.session.State
---@return louiselm.ui.WinbarEntry entry
local function background_winbar_entry(state)
  local label = state.name ~= nil and state.name ~= "" and state.name or state.agent
  label = single_line(label)
  local group = session_group(state)
  if group == STATUS_HIGHLIGHTS.error then
    local reason = failure_label(state)
    return {
      id = state.id,
      group = group,
      text = "✗ " .. label .. (reason and " · " .. reason or ""),
      attention = true,
    }
  end
  if state.status == "waiting_permission" then
    return { id = state.id, group = group, text = "! " .. label, attention = true }
  end
  if state.unread_turn_id then
    return { id = state.id, group = group, text = "● " .. label, attention = true, overflow_glyph = "●" }
  end
  if state.status == "ready" then
    return { id = state.id, group = group, text = "● " .. label, attention = false, overflow_glyph = "●" }
  end
  if state.status == "disposed" then
    return { id = state.id, group = group, text = "✗ " .. label, attention = true }
  end
  return { id = state.id, group = group, text = "… " .. label, attention = false, overflow_glyph = "…" }
end

---@param entries louiselm.ui.WinbarEntry[]
---@param visible integer Number of collapsible entries to keep individually labelled.
---@return louiselm.ui.WinbarEntry[]
local function collapsed_winbar_entries(entries, visible)
  local result = {} ---@type louiselm.ui.WinbarEntry[]
  local summaries = {} ---@type louiselm.ui.WinbarEntry[]
  local by_state = {} ---@type table<string, louiselm.ui.WinbarEntry>
  local counts = {} ---@type table<string, integer>
  local pinned = {} ---@type louiselm.ui.WinbarEntry[]
  for _, entry in ipairs(entries) do
    if entry.overflow_glyph == nil then
      pinned[#pinned + 1] = entry
    elseif visible > 0 then
      result[#result + 1] = entry
      visible = visible - 1
    else
      -- Color distinguishes unseen/seen dots; glyph distinguishes cancellation from completion.
      local key = entry.group .. entry.overflow_glyph
      local summary = by_state[key]
      if summary == nil then
        summary = { id = "", group = entry.group, text = "", attention = entry.attention }
        by_state[key] = summary
        summaries[#summaries + 1] = summary
      end
      counts[key] = (counts[key] or 0) + 1
      summary.text = "+" .. counts[key] .. entry.overflow_glyph
    end
  end
  nvim.list_extend(result, summaries)
  nvim.list_extend(result, pinned)
  return result
end

---@param entries louiselm.ui.WinbarEntry[]
---@return integer width
local function winbar_entries_width(entries)
  local width = math.max(0, #entries - 1) * 3
  for _, entry in ipairs(entries) do
    width = width + nvim.fn.strdisplaywidth(entry.text)
  end
  return width
end

---@param target integer
---@param group string
---@param text string
---@return string
local function clickable_winbar_segment(target, group, text)
  return "%" .. target .. "@" .. WINBAR_CLICK_HANDLER .. "@" .. winbar_segment(group, text) .. "%X"
end

---@class louiselm.ui.StatusLimits
---@field text string Rendered Limits summary.
---@field group string Highlight group.

---@class louiselm.ui.LimitsTarget
---@field agent string

---@class louiselm.ui.OptionsTarget
---@field session string Session whose options should be inspected.

---@class louiselm.ui.ResumeTarget
---@field resume string Stopped Session whose conversation should be resumed.

---Render the active Session segment from a snapshot and optional Limits summary.
---@param state louiselm.session.State
---@param limits? louiselm.ui.StatusLimits
---@param available? integer Display columns reserved for the active Session.
---@return string winbar
---@return string? limits_agent Absent when no Limits summary is supplied.
---@return boolean options_visible
---@return {first: integer, last: integer}? agent_span One-based display columns of the visible Agent name.
---@return boolean resume_visible
function M.session_winbar(state, limits, available)
  local options = state.config_options or {}
  local resume_visible = not state.temporary
    and state.rpc_failure ~= "authentication"
    and (state.status == "disposed" or state.status == "error")
    and state.acp_session_id ~= nil
  local completed_compactions = 0
  for _, entity in ipairs(state.compactions or {}) do
    if entity.status == "completed" then
      completed_compactions = completed_compactions + 1
    end
  end
  local model, effort
  for _, option in ipairs(options) do
    if option.category == "model" and model == nil then
      model = M.option_display_value(option)
    elseif option.category == "thought_level" and effort == nil then
      effort = "e=" .. M.option_display_value(option)
    end
  end
  local name = state.name ---@type string?
  if
    name == ""
    or name == state.id
    or name == state.acp_session_id
    or name == state.agent
    or (state.acp_session_id ~= nil and name == report_id(state.agent, state.acp_session_id))
  then
    name = nil
  end
  -- Remove telemetry, then effort/model, then limits/Agent/name. Critical turn
  -- state is last; native truncation only handles physically impossible widths.
  for stage = 0, 8 do
    local agent_span
    local fields = { winbar_segment(session_group(state), turn_label(state)) }
    local function add(text, group, target)
      if text ~= nil then
        fields[#fields + 1] = target and clickable_winbar_segment(target, group, text) or winbar_segment(group, text)
      end
    end
    if state.temporary then
      add("Temporary", "Normal")
    elseif resume_visible then
      add("Resume this Session", "LouiselmStatusReady", RESUME_CLICK_TARGET)
    end
    if stage < 7 then
      add(name, "Normal")
    end
    if stage < 6 then
      local prefix = table.concat(fields, " · ") .. " · "
      local first = nvim.api.nvim_eval_statusline(prefix, { maxwidth = 100000 }).width + 1
      agent_span = { first = first, last = first + nvim.fn.strdisplaywidth(single_line(state.agent)) - 1 }
      add(state.agent, "Normal")
    end
    local limits_visible = limits ~= nil and stage < 5
    if limits ~= nil and limits_visible then
      add(limits.text, limits.group, LIMITS_CLICK_TARGET)
    end
    local options_visible = #options > 0 and stage < 8
    if options_visible then
      local tokens = {}
      local hidden = #options
      if stage < 4 and model ~= nil then
        tokens[#tokens + 1] = model
        hidden = hidden - 1
      end
      if stage < 3 and effort ~= nil then
        tokens[#tokens + 1] = effort
        hidden = hidden - 1
      end
      if #tokens == 0 then
        tokens[1] = "opts"
      elseif hidden > 0 then
        tokens[#tokens + 1] = "+" .. hidden
      end
      if state.auto_mode ~= nil then
        table.insert(tokens, 1, state.auto_mode == "auto" and "Auto" or "Pinned")
      end
      add(table.concat(tokens, " "), ACP_HIGHLIGHT, OPTIONS_CLICK_TARGET)
    end
    if stage < 4 and state.auto_mode then
      add(routing_summary(state), DERIVED_HIGHLIGHT, OPTIONS_CLICK_TARGET)
    end
    if stage < 4 and state.reader then
      add("Reader " .. reader_summary(state.reader), DERIVED_HIGHLIGHT, OPTIONS_CLICK_TARGET)
    end
    if stage < 2 and state.context ~= nil then
      local _, derived = context_display(state)
      add("ctx " .. derived, DERIVED_HIGHLIGHT)
    end
    if stage < 2 and completed_compactions > 0 then
      add("compact ×" .. completed_compactions, DERIVED_HIGHLIGHT)
    end
    if stage < 1 then
      add(cost_display(state), ACP_HIGHLIGHT)
    end
    if fields[2] ~= nil then
      fields[2] = "%<" .. fields[2]
    end
    local bar = table.concat(fields, " · ")
    if
      available == nil
      or nvim.api.nvim_eval_statusline(bar, { maxwidth = 100000 }).width <= available
      or stage == 8
    then
      return bar, limits_visible and state.agent or nil, options_visible, agent_span, resume_visible
    end
  end
  error("winbar layout exhausted")
end

---Return the minimum space needed for collapsed background summaries.
---@param backgrounds louiselm.session.State[]
---@return integer width
function M.background_width(backgrounds)
  local entries = {}
  for _, background in ipairs(backgrounds) do
    entries[#entries + 1] = background_winbar_entry(background)
  end
  return winbar_entries_width(collapsed_winbar_entries(entries, 0))
end

---Lay out background summaries within the available width; inputs are unchanged.
---@param base string Active Session winbar segment.
---@param limits_agent string? Agent targeted by the base Limits segment.
---@param backgrounds louiselm.session.State[] Background Sessions in view order.
---@param available integer Display columns left after the base segment.
---@param options_session? string Active Session with a visible options block.
---@param resume_session? string Stopped Session with a visible resume action.
---@return string winbar
---@return table<integer, string|false|louiselm.ui.LimitsTarget|louiselm.ui.OptionsTarget|louiselm.ui.ResumeTarget> targets Session IDs, picker overflow or explicit action targets.
function M.layout_winbar(base, limits_agent, backgrounds, available, options_session, resume_session)
  local quiet = {} ---@type louiselm.ui.WinbarEntry[]
  local attention = {} ---@type louiselm.ui.WinbarEntry[]
  for _, background in ipairs(backgrounds) do
    local entry = background_winbar_entry(background)
    local entries = entry.attention and attention or quiet
    entries[#entries + 1] = entry
  end
  local targets = {} ---@type table<integer, string|false|louiselm.ui.LimitsTarget|louiselm.ui.OptionsTarget|louiselm.ui.ResumeTarget>
  if resume_session ~= nil then
    targets[RESUME_CLICK_TARGET] = { resume = resume_session }
  end
  if options_session ~= nil then
    targets[OPTIONS_CLICK_TARGET] = { session = options_session }
  end
  if limits_agent ~= nil then
    targets[LIMITS_CLICK_TARGET] = { agent = limits_agent }
  end
  if #quiet == 0 and #attention == 0 then
    return base, targets
  end

  local entries = {} ---@type louiselm.ui.WinbarEntry[]
  for _, entry in ipairs(quiet) do
    entries[#entries + 1] = entry
  end
  for _, entry in ipairs(attention) do
    entries[#entries + 1] = entry
  end
  if winbar_entries_width(entries) > available then
    local all = entries
    entries = collapsed_winbar_entries(all, 0)
    local visible = 0
    for _, entry in ipairs(all) do
      if entry.overflow_glyph ~= nil then
        visible = visible + 1
        local candidate = collapsed_winbar_entries(all, visible)
        if winbar_entries_width(candidate) > available then
          break
        end
        entries = candidate
      end
    end
  end

  local segments = {}
  for index, entry in ipairs(entries) do
    local target = index >= RESUME_CLICK_TARGET and index + 3 or index
    targets[target] = entry.id ~= "" and entry.id or false
    segments[index] = clickable_winbar_segment(target, entry.group, entry.text)
  end
  return base .. "%=" .. table.concat(segments, " · "), targets
end

return M
