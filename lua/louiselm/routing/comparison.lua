local M = {}

---Check the validated declaration and opt-in. Never infer eligibility from text.
---@param request louiselm.SessionControlRequest
---@param defaults? louiselm.agent.DelegationDefaults
---@return boolean eligible Manual options always bypass enrollment.
function M.eligible(request, defaults)
  return request.task_phase == "implementation"
    and request.comparison ~= nil
    and request.comparison.kind == "tested_coding"
    and defaults ~= nil
    and defaults.trial_model ~= nil
    and #(request.options or {}) == 0
end

---@class louiselm.routing.ComparisonReservation
---@field id string Unique operation key.
---@field agent string
---@field provider string
---@field normal string
---@field cheaper string
---@field task string
---@field check string
---@field retry_of? string
---@field day string UTC calendar day at enrollment.
---@field draw integer Uniform draw from 0 to 3.

-- One study per private usage store. The writer holds BEGIN IMMEDIATE across
-- selection and insertion, including when two editors launch at once.
M.schema = [[
CREATE TABLE IF NOT EXISTS coding_trials (
 id TEXT PRIMARY KEY NOT NULL, agent TEXT NOT NULL, provider TEXT NOT NULL,
 normal TEXT NOT NULL, cheaper TEXT NOT NULL, task TEXT NOT NULL, check_id TEXT NOT NULL,
 retry_of TEXT UNIQUE REFERENCES coding_trials(id), arm TEXT NOT NULL,
 started TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
 turn_id TEXT UNIQUE, grade TEXT, graded TEXT
) STRICT;
CREATE UNIQUE INDEX IF NOT EXISTS first_coding_attempt ON coding_trials(task) WHERE retry_of IS NULL;
]]

---Build one atomic assignment for the recorder. Only a failed check admits a rescue.
---@param item louiselm.routing.ComparisonReservation
---@param quote fun(text:string?):string Recorder SQL literal encoder.
---@return string sql Uses only encoded external values.
function M.assignment(item, quote)
  local args = {}
  for _, key in ipairs({ "id", "agent", "provider", "normal", "cheaper", "task", "check", "retry_of", "day" }) do
    args[#args + 1] = quote(item[key])
  end
  args[#args + 1] = item.draw == 0 and "1" or "0"
  return M.schema
    .. [[
CREATE TEMP TABLE proposal AS SELECT * FROM (WITH input(id,agent,provider,normal,cheaper,task,check_id,retry_of,day,draw)
 AS (VALUES(]]
    .. table.concat(args, ",")
    .. [[)),
 counts AS (SELECT count(*) FILTER(WHERE arm='baseline') AS baseline,
 count(*) FILTER(WHERE arm='candidate') AS candidate,
 coalesce(max(rowid) FILTER(WHERE arm='candidate'),0) AS last_candidate
 FROM coding_trials WHERE retry_of IS NULL)
SELECT i.*,CASE
 WHEN EXISTS(SELECT 1 FROM coding_trials t WHERE t.id=i.id OR
   (t.task=i.task AND i.retry_of IS NULL)) THEN 'conflict'
 WHEN i.retry_of IS NULL AND (i.day>='2027-02-28' OR (baseline>=20 AND candidate>=20)) THEN 'ended'
 WHEN EXISTS(SELECT 1 FROM coding_trials t WHERE t.agent<>i.agent OR t.provider<>i.provider
   OR t.normal<>i.normal OR t.cheaper<>i.cheaper) THEN 'conflict'
 WHEN i.retry_of IS NOT NULL THEN coalesce((SELECT arm FROM coding_trials t
   WHERE t.id=i.retry_of AND t.grade='fail' AND t.task=i.task AND t.check_id=i.check_id
   AND NOT EXISTS(SELECT 1 FROM coding_trials a WHERE a.retry_of=t.id)), 'conflict')
 WHEN candidate<20 AND i.draw=1 AND (SELECT count(*) FROM coding_trials t
   WHERE t.rowid>last_candidate AND t.retry_of IS NULL
   AND EXISTS(SELECT 1 FROM turn_events e WHERE e.turn_id=t.turn_id AND e.kind='dispatch'))>=3 THEN 'candidate'
 WHEN baseline<20 THEN 'baseline' ELSE 'ordinary' END AS arm FROM input i, counts);
INSERT INTO coding_trials(id,agent,provider,normal,cheaper,task,check_id,retry_of,arm)
 SELECT id,agent,provider,normal,cheaper,task,check_id,retry_of,arm FROM proposal WHERE arm NOT IN ('conflict','ended');
SELECT arm, CASE WHEN arm='candidate' AND retry_of IS NULL THEN cheaper ELSE normal END AS model FROM proposal;
]]
end

---@alias louiselm.routing.ComparisonPrices table<string, table<string, louiselm.ConfigAgentsValueComparisonPricesValue>>

-- Reconcile each turn independently. Reads can be inside or outside input.
-- New cache writes are fresh input. Thought tokens are never added to output.
---@param usage? louiselm.session.TurnUsage
local function split(usage)
  if not usage then
    return
  end
  local input, output, total = usage.input_tokens, usage.output_tokens, usage.total_tokens
  local read, written = usage.cached_read_tokens, usage.cached_write_tokens or 0
  if not input or not output or not total or not read then
    return
  end
  if usage.thought_tokens and usage.thought_tokens > output then
    return
  end
  if total == input + output then
    if read + written > input then
      return
    end
  elseif total ~= input + read + written + output then
    return
  end
  return { uncached_input = total - output - read, cached_input = read, output = output }
end

---Price one decoded arm in place. Incomplete or incompatible charges cannot rank it.
---@param row table Comparison arm including validated turn measurements.
---@param prices? louiselm.routing.ComparisonPrices Current configured prices by Agent and Model.
function M.price_arm(row, prices)
  local total, currency, basis = 0, nil, nil
  local counts = { uncached_input = 0, cached_input = 0, output = 0 }
  local complete = row.unobserved == 0 and row.usage.turns > 0
  row.unknown_cost = row.unobserved
  for _, charge in ipairs(row.charges) do
    local tokens = split(charge.usage)
    charge.tokens = tokens
    if tokens then
      for key, value in pairs(tokens) do
        counts[key] = counts[key] + value
      end
    else
      complete = false
    end
    local rates = prices and prices[charge.agent]
    local price = rates and rates[charge.model]
    if charge.amount then
      charge.basis = "reported"
    elseif tokens and price and charge.estimable == 1 then
      local amount = (
        tokens.uncached_input * price.uncached_input
        + tokens.cached_input * price.cached_input
        + tokens.output * price.output
      ) / price.unit
      if amount < math.huge then
        charge.basis, charge.price, charge.amount, charge.currency = "computed", price, amount, price.currency
      end
    end
    charge.usage, charge.estimable = nil, nil
    if charge.amount then
      currency = currency and currency ~= charge.currency and "mixed" or charge.currency
      basis = basis and basis ~= charge.basis and "mixed" or charge.basis
      if currency ~= "mixed" and basis ~= "mixed" then
        total = total + charge.amount
      end
    else
      charge.basis = "unknown"
      row.unknown_cost = row.unknown_cost + 1
    end
  end
  row.cost_basis = basis or "unknown"
  row.tokens = complete and counts or nil
  if
    row.unknown_cost == 0
    and row.accepted_tasks == row.tasks
    and row.tasks > 0
    and row.mixed == 0
    and row.initial_tuples == 1
    and row.mismatches == 0
    and currency
    and currency ~= "mixed"
    and basis ~= "mixed"
    and total < math.huge
  then
    row.cost_per_accepted_task = { currency = currency, amount = total / row.tasks }
  end
end

return M
