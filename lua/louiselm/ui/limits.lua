---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local M = {}

---@param value number
---@return string
local function percent(value)
  if value > 0 and value < 1 then
    return "<1%"
  end
  return string.format("%g%%", value)
end

---@param minutes integer
---@param expanded? boolean Use full labels in Session Details.
---@return string
local function duration(minutes, expanded)
  local divisor, unit = 1, "minute"
  if minutes % 1440 == 0 then
    divisor, unit = 1440, "day"
  elseif minutes % 60 == 0 then
    divisor, unit = 60, "hour"
  end
  local count = minutes / divisor
  if expanded then
    return tostring(count) .. " " .. unit .. (count == 1 and "" or "s")
  end
  return string.format("%g%s", count, unit:sub(1, 1))
end

---@param timestamp number
---@param now integer
---@param expanded? boolean Use full labels in Session Details.
---@return string
local function relative_reset(timestamp, now, expanded)
  local seconds = math.max(0, timestamp - now)
  if seconds < 3600 then
    return string.format("%dm", math.max(1, math.ceil(seconds / 60)))
  end
  if seconds < 86400 then
    if expanded then
      local minutes = math.ceil(seconds / 60)
      return string.format("%dh", math.floor(minutes / 60))
        .. (minutes % 60 > 0 and string.format(" %dm", minutes % 60) or "")
    end
    return string.format("%dh", math.ceil(seconds / 3600))
  end
  return string.format("%dd %dh", math.floor(seconds / 86400), math.floor(seconds % 86400 / 3600))
end

---@param timestamp integer
---@param now integer
---@return string
local function relative_age(timestamp, now)
  local seconds = math.max(0, now - timestamp)
  if seconds < 60 then
    return "just now"
  end
  if seconds < 3600 then
    return string.format("%dm ago", math.floor(seconds / 60))
  end
  if seconds < 86400 then
    return string.format("%dh ago", math.floor(seconds / 3600))
  end
  return string.format("%dd ago", math.floor(seconds / 86400))
end

---@param value number
---@return string
local function remaining_percent(value)
  if value > 0 and value < 1 then
    return "<1%"
  end
  return string.format("%.0f%%", math.max(0, value))
end

---@param value string
---@return string
local function plain(value)
  return (value:gsub("[%c]", " "))
end

---@param meter louiselm.session.LimitMeter
---@param expanded? boolean Use full labels in Session Details.
---@return string?
local function period(meter, expanded)
  return meter.duration_mins and duration(meter.duration_mins, expanded) or meter.window
end

---@param meter louiselm.session.LimitMeter
---@return integer
local function meter_rank(meter)
  if meter.status == "exceeded" then
    return 3
  elseif meter.used_percent and meter.used_percent >= 90 then
    return 2
  elseif meter.status == "warning" or (meter.used_percent and meter.used_percent >= 80) then
    return 1
  end
  return 0
end

---@param meter louiselm.session.LimitMeter
---@return string
local function amounts(meter)
  local parts = {}
  local unit = meter.unit and " " .. plain(meter.unit) or ""
  for _, key in ipairs({ "remaining", "used", "limit" }) do
    if meter[key] ~= nil then
      parts[#parts + 1] = tostring(meter[key]) .. unit .. " " .. key
    end
  end
  return table.concat(parts, " · ")
end

---@param bucket louiselm.session.LimitBucket
---@return integer rank
local function bucket_rank(bucket)
  if bucket.reached_type ~= nil or bucket.state == "exhausted" then
    return 3
  end
  local rank = 0
  for _, window in ipairs(bucket.windows) do
    rank = math.max(rank, meter_rank(window))
  end
  return rank
end

---@param snapshot louiselm.session.LimitsSnapshot
---@return louiselm.session.LimitBucket?
---@return louiselm.session.LimitBucket? exhausted Additional pool whose exhaustion must stay visible.
local function summary_bucket(snapshot)
  local default
  local urgent
  local urgent_rank = 0
  for _, bucket in ipairs(snapshot.buckets) do
    if bucket.id == snapshot.default_bucket_id then
      default = bucket
    else
      local rank = bucket_rank(bucket)
      if rank > urgent_rank then
        urgent = bucket
        urgent_rank = rank
      end
    end
  end
  local first = snapshot.buckets[1]
  -- An exhausted extra allowance can coexist with a usable plan.
  if not default and urgent and urgent.state == "exhausted" and first.state == "available" and #first.windows > 0 then
    return first, urgent
  end
  return urgent or default or first
end

---@param meter louiselm.session.LimitMeter
---@param now integer
---@param expanded? boolean Use full labels in Session Details.
---@return string
local function meter_summary(meter, now, expanded)
  local text = meter.used_percent and remaining_percent(100 - meter.used_percent) or amounts(meter)
  if expanded and meter.used_percent then
    text = text .. " left"
  end
  if meter.status == "exceeded" or meter.status == "warning" then
    text = meter.status .. (text ~= "" and " " .. text or "")
  elseif text == "" then
    text = meter.status or "unknown"
  end
  local length = period(meter, expanded)
  if length then
    text = expanded and (length .. " · " .. text) or text .. "/" .. length
  end
  if meter.resets_at then
    if expanded and meter.resets_at <= now then
      text = text .. " · reset time passed"
    else
      text = text .. (expanded and " · resets in " or " ↻") .. relative_reset(meter.resets_at, now, expanded)
    end
  end
  return text
end

---@param state louiselm.session.LimitsState
---@param now? integer
---@param expanded? boolean Use full labels in Session Details.
---@return string? text
---@return string? highlight_group
function M.summary(state, now, expanded)
  if state.quota_exceeded then
    local reset = state.quota_exceeded.resets_at
    local suffix = reset and reset > (now or os.time()) and " ↻" .. relative_reset(reset, now or os.time()) or ""
    return "quota exceeded" .. suffix, "LouiselmStatusError"
  end
  if state.status == "unsupported" then
    return "limits n/a", "Comment"
  end
  if state.status == "not_observed" then
    return nil, nil
  end
  if state.snapshot == nil then
    if state.status == "loading" then
      return "limits loading", "LouiselmStatusActive"
    end
    return "limits unavailable", "LouiselmStatusError"
  end
  if state.status == "unlimited" or state.snapshot.unlimited then
    return "limits unlimited", "LouiselmStatusReady"
  end
  if state.status == "empty" or #state.snapshot.buckets == 0 then
    return "limits not reported", "Comment"
  end
  local bucket, exhausted = summary_bucket(state.snapshot)
  if bucket == nil then
    return nil, nil
  end
  local windows = bucket.windows
  -- The extension has a default bucket and complete, unordered windows.
  -- ACP quota has no default and supplies its own display order.
  if state.snapshot.default_bucket_id then
    windows = nvim.list_slice(windows)
    table.sort(windows, function(left, right)
      return left.duration_mins < right.duration_mins
    end)
  end
  local label = plain(bucket.label or bucket.id)
  local fields = expanded and {} or { "limits" }
  if bucket.id ~= state.snapshot.default_bucket_id or label:lower() ~= state.agent:lower() then
    fields[1] = expanded and label or fields[1] .. " " .. label
  end
  local repeated = bucket.state == "exhausted" and #windows == 1 and windows[1].status == "exceeded"
  if bucket.state and not repeated and (bucket.state ~= "available" or #windows == 0) then
    fields[#fields + 1] = bucket.state
  end
  for index = 1, math.min(2, #windows) do
    fields[#fields + 1] = meter_summary(windows[index], now or os.time(), expanded)
  end
  if #windows > 2 then
    fields[#fields + 1] = "+" .. (#windows - 2)
  end
  if exhausted then
    fields[#fields + 1] = (expanded and "" or "· ") .. plain(exhausted.label or exhausted.id) .. " exhausted"
  end
  if not expanded and (state.status == "stale" or state.status == "loading") then
    fields[#fields + 1] = state.status
  end
  -- A usable plan sets the colour; an exhausted extra pool is noted, not alarmed.
  local rank = bucket_rank(bucket)
  local group = rank >= 2 and "LouiselmStatusError" or rank == 1 and "LouiselmStatusWarning" or "LouiselmStatusReady"
  if state.status == "stale" or state.status == "loading" or bucket.state == "unavailable" then
    group = "LouiselmStatusWarning"
  end
  return table.concat(fields, expanded and " · " or " "), group
end

---@class louiselm.ui.LimitsAlert
---@field message string
---@field level "warning"|"error"

---@param state louiselm.session.LimitsState
---@param seen table<string, integer> Highest emitted threshold rank by window/reset cycle.
---@param now? integer
---@return louiselm.ui.LimitsAlert[] alerts
---@return table<string, integer> next_seen
function M.threshold_alerts(state, seen, now)
  if state.status == "empty" or state.status == "unlimited" then
    return {}, {}
  end
  if state.status ~= "fresh" or state.snapshot == nil then
    return {}, seen
  end
  local alerts = {}
  local next_seen = {}
  for _, bucket in ipairs(state.snapshot.buckets) do
    local name = plain(state.agent) .. " " .. plain(bucket.label or bucket.id)
    local exceeded = false
    local reached_window
    if bucket.reached_type ~= nil then
      for _, window in ipairs(bucket.windows) do
        if window.used_percent and (reached_window == nil or window.used_percent > reached_window.used_percent) then
          reached_window = window
        end
      end
    end
    for _, window in ipairs(bucket.windows) do
      local key =
        table.concat({ bucket.id, window.id or tostring(window.duration_mins), tostring(window.resets_at) }, "\0")
      local previous_rank = seen[key] or 0
      local rank = window == reached_window and 3 or meter_rank(window)
      exceeded = exceeded or rank == 3
      next_seen[key] = window.resets_at and math.max(previous_rank, rank) or rank
      if rank > previous_rank and rank > 0 then
        local prefix = name .. " " .. plain(window.label or period(window) or window.id or "")
        local reset = window.resets_at and "; resets in " .. relative_reset(window.resets_at, now or os.time()) or ""
        local message
        if rank == 3 then
          local reason = bucket.reached_type and " (" .. plain(bucket.reached_type) .. ")" or ""
          message = prefix .. " limit reached" .. reason .. reset
        elseif window.used_percent then
          message = prefix .. " has " .. remaining_percent(100 - window.used_percent) .. " remaining" .. reset
        else
          message = prefix .. " quota warning" .. reset
        end
        alerts[#alerts + 1] = { message = message, level = rank >= 2 and "error" or "warning" }
      end
    end
    if bucket.state == "exhausted" then
      local key = bucket.id .. "\0"
      if not exceeded and not seen[key] then
        alerts[#alerts + 1] = { message = name .. " exhausted", level = "error" }
      end
      next_seen[key] = 3
    end
  end
  return alerts, next_seen
end

---@param timestamp number
---@param now integer
---@return string
local function reset_time(timestamp, now)
  local relative = timestamp <= now and "reset time passed" or "in " .. relative_reset(timestamp, now)
  return relative .. " (" .. os.date("%Y-%m-%d %H:%M %Z", timestamp) .. ")"
end

local USAGE_PREFIX = "[Enter] Open usage page: "

---Render the inspector and identify actionable rows independently of Agent text.
---@param state louiselm.session.LimitsState
---@param now? integer Current Unix time for deterministic rendering.
---@return string[] lines
---@return table<string, string> links HTTPS destinations keyed by buffer line number.
function M.render(state, now)
  now = now or os.time()
  local links = {}
  local lines = {
    "# Account limits",
    "",
    "Agent: " .. state.agent,
    "Status: " .. state.status:gsub("_", " "),
  }
  if state.updated_at ~= nil then
    lines[#lines + 1] = "Updated: "
      .. os.date("%Y-%m-%d %H:%M:%S %Z", state.updated_at)
      .. " ("
      .. relative_age(state.updated_at, now)
      .. ")"
  end
  if state.error ~= nil then
    lines[#lines + 1] = "Note: " .. plain(state.error)
  end
  local rejection = state.quota_exceeded
  if rejection then
    local scope = rejection.pool_id and " · " .. plain(rejection.pool_id) or ""
    if rejection.meter_id then
      scope = scope .. " / " .. plain(rejection.meter_id)
    end
    lines[#lines + 1] = "Quota exceeded" .. scope
    if rejection.resets_at then
      lines[#lines + 1] = "Resets: " .. reset_time(rejection.resets_at, now)
    end
  end
  if state.status == "unsupported" then
    lines[#lines + 1] = "Account limits are unavailable: this Agent does not advertise support."
  elseif state.status == "not_observed" then
    lines[#lines + 1] = "Account limits have not been observed: start a Session with this Agent to check support."
  end

  local snapshot = state.snapshot
  if snapshot == nil then
    return lines, links
  end
  if snapshot.unlimited then
    lines[#lines + 1] = "Account limits: unlimited"
  end
  if #snapshot.buckets == 0 then
    if state.status == "empty" then
      lines[#lines + 1] = "The Agent reported no limits data."
      lines[#lines + 1] = "Some Agents only report limits during a new turn, even after you resume a Session."
    else
      lines[#lines + 1] = "Metered buckets: none"
    end
  else
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Buckets"
    for _, bucket in ipairs(snapshot.buckets) do
      local name = plain(bucket.label or bucket.id)
      local suffix = bucket.label ~= nil and " (" .. plain(bucket.id) .. ")" or ""
      if bucket.id == snapshot.default_bucket_id then
        suffix = suffix .. " [default]"
      end
      lines[#lines + 1] = ""
      lines[#lines + 1] = "### " .. name .. suffix
      if state.status == "fresh" and bucket.url then
        lines[#lines + 1] = USAGE_PREFIX .. bucket.url
        links[tostring(#lines)] = bucket.url
      end
      if bucket.state then
        lines[#lines + 1] = "State: " .. bucket.state
      end
      if bucket.description then
        lines[#lines + 1] = plain(bucket.description)
      end
      for _, window in ipairs(bucket.windows) do
        local title = window.label or window.id
        if title then
          lines[#lines + 1] = plain(title) .. (window.status and " · " .. window.status or "")
        end
        if window.used_percent then
          local remaining = math.max(0, 100 - window.used_percent)
          lines[#lines + 1] = percent(remaining) .. " left · " .. percent(window.used_percent) .. " used"
        end
        local quantity = amounts(window)
        if quantity ~= "" then
          lines[#lines + 1] = quantity
        end
        local length = period(window)
        local timing = length and "Window: " .. length or ""
        if window.resets_at then
          timing = timing .. (length and " · " or "") .. "Resets: " .. reset_time(window.resets_at, now)
        end
        if timing ~= "" then
          lines[#lines + 1] = timing
        end
      end
      if bucket.reached_type ~= nil then
        local reached = "Reached: " .. bucket.reached_type
        if snapshot.reset_credits ~= nil and snapshot.reset_credits.available_count > 0 then
          reached = reached .. " · Reset credits available: " .. snapshot.reset_credits.available_count
        end
        lines[#lines + 1] = reached
      end
      if bucket.plan_type ~= nil then
        lines[#lines + 1] = "Plan: " .. bucket.plan_type
      end
      if bucket.credits ~= nil then
        if bucket.credits.unlimited then
          lines[#lines + 1] = "Credits: unlimited"
        elseif bucket.credits.balance ~= nil then
          lines[#lines + 1] = "Credits: " .. tostring(bucket.credits.balance)
        end
      end
    end
  end
  if snapshot.reset_credits ~= nil then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Reset credits: " .. snapshot.reset_credits.available_count
    for _, credit in ipairs(snapshot.reset_credits.credits or {}) do
      local label = credit.title or credit.id or "reset credit"
      if credit.expires_at ~= nil then
        label = label .. " · Expires: " .. reset_time(credit.expires_at, now)
      end
      lines[#lines + 1] = "- " .. label
      if credit.description ~= nil then
        lines[#lines + 1] = "  " .. credit.description
      end
    end
  end
  return lines, links
end

local function inspector_height(lines)
  return math.min(lines, math.max(1, nvim.o.lines - 4))
end

---Replace a read-only limits buffer with the current state.
---@param buffer integer
---@param state louiselm.session.LimitsState
---@return boolean updated False when the buffer no longer exists.
function M.update(buffer, state)
  if not nvim.api.nvim_buf_is_valid(buffer) then
    return false
  end
  local lines, links = M.render(state)
  nvim.api.nvim_set_option_value("modifiable", true, { buf = buffer })
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  nvim.api.nvim_set_option_value("modifiable", false, { buf = buffer })
  nvim.b[buffer].louiselm_usage_links = links
  local window = nvim.fn.bufwinid(buffer)
  if window ~= -1 then
    nvim.api.nvim_win_set_height(window, inspector_height(#lines))
  end
  return true
end

---Create and focus a read-only account-limits detail buffer.
---@param agent_name string Configured Agent name.
---@param state louiselm.session.LimitsState Current observation state.
---@param opener? fun(url: string): table?, string? Launch the URL and return a handle or a launch error.
---@return integer buffer
function M.open(agent_name, state, opener)
  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_name(buffer, "louiselm://limits/" .. agent_name)
  nvim.api.nvim_set_option_value("buftype", "nofile", { buf = buffer })
  nvim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buffer })
  nvim.api.nvim_set_option_value("swapfile", false, { buf = buffer })
  nvim.api.nvim_set_option_value("filetype", "louiselm-limits", { buf = buffer })
  M.update(buffer, state)
  local lines = nvim.api.nvim_buf_line_count(buffer)
  local width = math.min(100, math.max(1, nvim.o.columns - 4))
  local window = nvim.api.nvim_open_win(buffer, true, {
    relative = "editor",
    row = 1,
    col = 2,
    width = width,
    height = inspector_height(lines),
    style = "minimal",
    border = "rounded",
    title = " Account limits ",
    title_pos = "center",
  })
  nvim.api.nvim_set_option_value("wrap", true, { win = window })
  local function open_usage()
    if nvim.api.nvim_get_current_buf() ~= buffer then
      return
    end
    local row = nvim.api.nvim_win_get_cursor(0)[1]
    local url = nvim.b[buffer].louiselm_usage_links[tostring(row)]
    if not url or nvim.api.nvim_get_current_line() ~= USAGE_PREFIX .. url then
      return
    end
    local ok, handle, err = pcall(opener or nvim.ui.open, url)
    if not ok or not handle or err then
      -- Both launch errors and exceptions may include the full URL.
      nvim.notify("louiselm: could not open usage page, check your default browser", nvim.log.levels.WARN)
    end
  end
  nvim.keymap.set("n", "<CR>", open_usage, { buffer = buffer, silent = true, desc = "Open usage page" })
  local function close()
    if nvim.api.nvim_buf_is_valid(buffer) then
      nvim.api.nvim_buf_delete(buffer, { force = true })
    end
  end
  nvim.keymap.set("n", "q", close, { buffer = buffer, silent = true, nowait = true, desc = "Close account limits" })
  nvim.keymap.set("n", "<Esc>", close, { buffer = buffer, silent = true, nowait = true, desc = "Close account limits" })
  return buffer
end

return M
