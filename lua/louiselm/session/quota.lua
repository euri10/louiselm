local Validation = require("louiselm.session.validation")

---@diagnostic disable-next-line: undefined-global -- Neovim provides vim.
local nvim = vim
local M = {}

---@param value unknown
---@return boolean
local function present(value)
  return value ~= nil and value ~= nvim.NIL
end

---@param value unknown
---@return boolean
local function identifier(value)
  return type(value) == "string" and value ~= ""
end

-- A bad optional link must not invalidate the pool's measurements. Accept
-- plain host names only and keep the original spelling for display and open.
---@param value unknown
---@return string?
local function usage_url(value)
  if type(value) ~= "string" or value:find("[^%w%-._~:/?#@!$&'()*+,;=%%]") then
    return nil
  end
  local uri = nvim.uri.parse(value)
  if not uri or uri.scheme ~= "https" or uri.user or not uri.host or #uri.host > 253 or uri.port == 0 then
    return nil
  end
  -- Reject encoded authorities and numeric forms browsers can reinterpret as IP addresses.
  local authority = value:match("^%a+://([^/?#]+)")
  if not authority or authority:lower() ~= uri.host .. (uri.port and ":" .. uri.port or "") then
    return nil
  end
  local suffix = uri.host:match("([^.]+)$")
  if not suffix or suffix:match("^%d+$") or suffix:match("^0x%x*$") then
    return nil
  end
  for label in (uri.host .. "."):gmatch("(.-)%.") do
    if #label == 0 or #label > 63 or label:find("[^%w%-]") or label:find("^%-") or label:find("%-$") then
      return nil
    end
  end
  if value:find("#.*#") or value:gsub("%%%x%x", ""):find("%%") or nvim.uri.decode(value):find("%c") then
    return nil
  end
  return value
end

-- ISO 8601 date M is a calendar month, time M is a minute. Keep calendar
-- periods and sub-minute windows verbatim rather than rounding their length.
---@param value string
---@return integer|string? period Exact minutes or the original period, nil for malformed data.
local function duration(value)
  if value:sub(1, 1) ~= "P" or #value < 3 then
    return nil
  end
  local rest = value:sub(2)
  local minutes, calendar, time = 0, false, false
  local units = "YMWD"
  while rest ~= "" do
    if not time and rest:sub(1, 1) == "T" then
      time, units, rest = true, "HMS", rest:sub(2)
    end
    local digits, unit, tail = rest:match("^(%d+%.?%d*)([A-Z])(.*)$")
    local index = unit and units:find(unit, 1, true)
    if not index or digits:sub(-1) == "." or (digits:find("%.") and tail ~= "") then
      return nil
    end
    local amount = tonumber(digits)
    if amount == nil or amount == math.huge then
      return nil
    end
    if unit == "Y" or (unit == "M" and not time) then
      calendar = true
    else
      local scale = { W = 10080, D = 1440, H = 60, M = 1, S = 1 / 60 }
      minutes = minutes + amount * scale[unit]
    end
    units, rest = units:sub(index + 1), tail
  end
  if minutes == math.huge then
    return nil
  end
  if calendar or minutes == 0 or minutes % 1 ~= 0 then
    return value
  end
  return minutes
end

---@param raw unknown
---@return louiselm.session.LimitMeter? meter
local function meter(raw)
  if type(raw) ~= "table" or not identifier(raw.meterId) then
    return nil
  end
  ---@type louiselm.session.LimitMeter
  local result = { id = raw.meterId }
  for _, key in ipairs({ "label", "unit", "status" }) do
    if present(raw[key]) and type(raw[key]) ~= "string" then
      return nil
    end
  end
  result.label = identifier(raw.label) and raw.label or nil
  result.unit = identifier(raw.unit) and raw.unit or nil
  if raw.status == "ok" or raw.status == "warning" or raw.status == "exceeded" then
    result.status = raw.status
  end
  for _, key in ipairs({ "usedPercent", "used", "limit", "remaining" }) do
    local amount = raw[key]
    if present(amount) then
      if type(amount) ~= "number" or not (math.abs(amount) < math.huge) or (key == "usedPercent" and amount < 0) then
        return nil
      end
      result[key == "usedPercent" and "used_percent" or key] = amount
    end
  end
  if present(raw.window) then
    local period = type(raw.window) == "string" and duration(raw.window) or nil
    if period == nil then
      return nil
    elseif type(period) == "string" then
      result.window = period
    else
      result.duration_mins = period
    end
  end
  if present(raw.resetsAt) then
    result.resets_at = Validation.reset_time(raw.resetsAt)
    if result.resets_at == nil then
      return nil
    end
  end
  return result
end

---Normalize a full ACP quota snapshot, preserving pool and meter order.
---@param value unknown
---@return louiselm.session.LimitsSnapshot? snapshot
---@return string? error_message Which part of the snapshot was invalid.
function M.snapshot(value)
  if type(value) ~= "table" or type(value.pools) ~= "table" or not nvim.islist(value.pools) then
    return nil, "quota snapshot must contain a pools array"
  end
  local buckets, ids = {}, {}
  for _, pool in ipairs(value.pools) do
    if type(pool) ~= "table" or not identifier(pool.poolId) or ids[pool.poolId] then
      return nil, "quota pool identifiers must be non-empty and unique"
    end
    ids[pool.poolId] = true
    if type(pool.meters) ~= "table" or not nvim.islist(pool.meters) then
      return nil, "quota pool must contain a meters array"
    end
    ---@type louiselm.session.LimitBucket
    local bucket = { id = pool.poolId, url = usage_url(pool.url), windows = {} }
    for _, key in ipairs({ "label", "description", "state" }) do
      if present(pool[key]) then
        if type(pool[key]) ~= "string" then
          return nil, "malformed quota pool " .. key
        end
        bucket[key] = pool[key]
      end
    end
    if bucket.state ~= nil and bucket.state ~= "available" and bucket.state ~= "exhausted" then
      bucket.state = "unavailable"
    end
    local seen = {}
    for _, raw in ipairs(pool.meters) do
      local row = meter(raw)
      if row == nil or seen[row.id] then
        return nil, "malformed or duplicate quota meter"
      end
      seen[row.id] = true
      bucket.windows[#bucket.windows + 1] = row
    end
    buckets[#buckets + 1] = bucket
  end
  return { buckets = buckets }
end

---Correlate optional -32003 details without attributing a rejection to another
---pool or interpreting Agent-specific error data. A reset is usable on its own.
---@param snapshot? louiselm.session.LimitsSnapshot
---@param data unknown
---@return louiselm.session.QuotaExceeded details Empty for an unscoped rejection.
function M.exceeded(snapshot, data)
  if type(data) ~= "table" then
    return {}
  end
  local details = { resets_at = Validation.reset_time(data.resetsAt) }
  if snapshot and identifier(data.poolId) then
    for _, bucket in ipairs(snapshot.buckets) do
      if bucket.id == data.poolId then
        details.pool_id = bucket.id
        for _, row in ipairs(bucket.windows) do
          if row.id and row.id == data.meterId then
            details.meter_id = row.id
            break
          end
        end
        break
      end
    end
  end
  return details
end

return M
