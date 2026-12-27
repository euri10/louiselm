---@diagnostic disable-next-line: undefined-global -- Neovim owns process and filesystem effects.
local nvim = vim
local Validation = require("louiselm.session.validation")
local Comparison = require("louiselm.routing.comparison")
local UsageQuery = require("louiselm.session.usage_query")

---@alias louiselm.session.RecordingErrorCode "invalid"|"unavailable"|"permissions"|"locked"|"corrupt"|"conflict"|"storage"|"attribution"
---@class louiselm.session.RecordingError
---@field code louiselm.session.RecordingErrorCode
---@field message string Sanitized, never includes SQL or recorded values.

---@class louiselm.session.PreparedTurn: louiselm.session.TurnIdentity
---@field id string Random durable turn identifier, independent of editor and replay ordinals.
---@field acp_session_id string Agent-side conversation identity.
---@field prepared_at string UTC timestamp.
---@field cost_baseline? louiselm.session.Cost Last observed cumulative cost before admission.

---@class louiselm.session.TurnObservation
---@field turn_id string Prepared turn identifier.
---@field sequence integer Monotonic within this turn; starts at 1.
---@field kind "dispatch"|"cost"|"cancel_requested"|"outcome"|"reader"
---@field observed_at string UTC timestamp.
---@field data table Normalized metadata only; see docs/turn-recording.md.

---@class louiselm.session.AdmissionObservation
---@field kind "admission"
---@field phase "decision"|"settlement"
---@field turn_id string Stable admission and eventual turn identity; a prepared turn may never exist.
---@field agent string Configured Agent.
---@field acp_session_id string Agent-side Session identity.
---@field observed_at string UTC timestamp.
---@field data table Payload-free decision or settlement metadata.

---@class louiselm.session.OptionRequest
---@field id string|number ACP request answered by this response.
---@field option string Explicitly requested option ID; other changes are not attributed to this request.
---@field value string|boolean Explicitly requested typed value.

---@class louiselm.session.OptionTransition
---@field kind "options"
---@field id string Stable event identity, retained across write retries.
---@field observer_id string Random identity of this live Session observation stream.
---@field sequence integer Observation order within that stream, independent of timestamp ties.
---@field agent string Configured Agent.
---@field acp_session_id string Agent-side Session identity.
---@field observed_at string UTC observation timestamp.
---@field previous_options table<string, string|boolean> Values before this confirmed replacement.
---@field options table<string, string|boolean> Values after this confirmed replacement.
---@field source "notification"|"response" Observed ACP source, never inferred intent.
---@field request? louiselm.session.OptionRequest Present only for the matched response.
---@field turn_id? string Active attempt affected by this transition; its starting tuple stays immutable.

---@alias louiselm.session.RecordingCallback fun(error?: louiselm.session.RecordingError)
---@class louiselm.session.RoutingPreference
---@field mode "auto"|"manual"
---@field pair? { model?: string|boolean, effort?: string|boolean } Complete confirmed pair; required for manual mode.
---@field recovery? louiselm.session.RoutingRecovery Pending continuation intent; manual mode retains authority over its pair.
---@alias louiselm.session.RoutingPreferenceCallback fun(preference: louiselm.session.RoutingPreference?, error?: louiselm.session.RecordingError)
---@class louiselm.session.ReplayUsage
---@field id string Durable turn ID; the ordinal is only a presentation association.
---@field turn integer Observed transcript position of the dispatched prompt.
---@field usage? louiselm.session.TurnUsage Reported completion usage, absent for unmeasured/unobserved outcomes.
---@alias louiselm.session.UsageHistoryCallback fun(records: louiselm.session.ReplayUsage[]?, error?: louiselm.session.RecordingError)
---@class louiselm.session.RecordingWrite
---@field sql string Encoded immutable transaction fragment.
---@field error? louiselm.session.RecordingError Invalid metadata fences the queue; it cannot become a successful admission barrier.
---@field callback? louiselm.session.RecordingCallback Cleared after its first acknowledgement, including failure.
---@field exit_outcome? boolean The dispatched turn's prepared fact is already durable.

---@class louiselm.session.RecordingStore
---@field directory string Private storage directory.
---@field path string SQLite database path.
---@field queue louiselm.session.RecordingWrite[] Unacknowledged writes, retained on failure.
---@field busy boolean Whether a bounded write is scheduled/running.
---@field error? louiselm.session.RecordingError Last failed write.
---@field changed fun(error: louiselm.session.RecordingError?, pending: boolean) Main-loop observer.
---@field append fun(self: louiselm.session.RecordingStore, record: louiselm.session.PreparedTurn|louiselm.session.TurnObservation|louiselm.session.OptionTransition|louiselm.session.AdmissionObservation, callback?: louiselm.session.RecordingCallback, exit_outcome?: boolean)
---@field flush fun(self: louiselm.session.RecordingStore, callback: louiselm.session.RecordingCallback)
---@field usage_history fun(self: louiselm.session.RecordingStore, agent: string, acp_session_id: string, callback: louiselm.session.UsageHistoryCallback)
---@field usage_summaries fun(self: louiselm.session.RecordingStore, cohorts: louiselm.session.UsageCohort[], callback: louiselm.session.UsageSummariesCallback)
---@field usage_query fun(self: louiselm.session.RecordingStore, query: louiselm.session.UsageQuery, callback: louiselm.session.UsageQueryCallback): fun()
---@field apply_import fun(self: louiselm.session.RecordingStore, selection: louiselm.session.ImportSelection, declaration: louiselm.session.ImportDeclaration, callback: louiselm.session.ImportApplyCallback): fun()
---@field withdraw_import fun(self: louiselm.session.RecordingStore, batch_id: string, audit: louiselm.session.ImportWithdrawal, callback: louiselm.session.ImportWithdrawalCallback)
---@field grade_comparison fun(self: louiselm.session.RecordingStore, id:string, grade:string, callback:louiselm.routing.TrialCallback)
---@field comparison_report fun(self: louiselm.session.RecordingStore, callback:louiselm.routing.TrialCallback, prices?:louiselm.routing.ComparisonPrices)
---@field reserve_comparison fun(self: louiselm.session.RecordingStore, item: louiselm.routing.ComparisonReservation, callback: louiselm.routing.TrialCallback)
---@field bind_comparison fun(self: louiselm.session.RecordingStore, id:string, turn_id:string)
---@field save_routing_preference fun(self: louiselm.session.RecordingStore, agent: string, acp_session_id: string, preference: louiselm.session.RoutingPreference, callback: louiselm.session.RecordingCallback)
---@field routing_preference fun(self: louiselm.session.RecordingStore, agent: string, acp_session_id: string, callback: louiselm.session.RoutingPreferenceCallback): fun()
---@field save_session_name fun(self: louiselm.session.RecordingStore, agent: string, acp_session_id: string, name: string, callback?: louiselm.session.RecordingCallback)
---@field session_name fun(self: louiselm.session.RecordingStore, agent: string, acp_session_id: string, callback: fun(name: string?, error?: louiselm.session.RecordingError)): fun()
---@field session_names fun(self: louiselm.session.RecordingStore, callback: fun(names: table<string, table<string, string>>?, error?: louiselm.session.RecordingError)): fun()
---@field queue_reconciliation fun(self: louiselm.session.RecordingStore, agent: string, acp_session_id: string, turn_id: string?, callback: fun(unresolved: boolean?, outcome: string?, error?: louiselm.session.RecordingError), options?: louiselm.session.QueueEvidence): fun()
---@field record_exit_outcomes fun(self: louiselm.session.RecordingStore, callback: fun(error?: string)): boolean, string?

---@class louiselm.session.UsageCohort
---@field agent string Exact configured Agent.
---@field provider string Resolved service for this candidate.
---@field options table<string, string|boolean> Complete typed tuple; no widening or legacy fallback.
---@class louiselm.session.UsageMetric
---@field samples integer Turns reporting this measurement.
---@field average number Mean over measured turns only.
---@class louiselm.session.UsageCurrency: louiselm.session.UsageMetric
---@field currency string Reported currency; never combined across currencies.
---@class louiselm.session.CohortSummary
---@field turns integer Dispatched turns, including unmeasured and unobserved completions.
---@field outcomes table<string, integer> Counts by observed outcome; unobserved means no terminal observation.
---@field tokens table<string, louiselm.session.UsageMetric> Reported token fields, absent when unmeasured.
---@field costs louiselm.session.UsageCurrency[] Complete reported deltas in currency order.
---@alias louiselm.session.UsageSummariesCallback fun(summaries: louiselm.session.CohortSummary[]?, error?: louiselm.session.RecordingError)

local Routing = require("louiselm.routing.routing")
local M = {}
local Store = {}
Store.__index = Store

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS turns (
  id TEXT PRIMARY KEY NOT NULL,
  agent TEXT NOT NULL, provider TEXT NOT NULL, acp_session_id TEXT NOT NULL,
  prepared_at TEXT NOT NULL, options TEXT NOT NULL, model TEXT, cost_baseline TEXT
) STRICT;
CREATE INDEX IF NOT EXISTS turns_session ON turns(agent, acp_session_id, prepared_at);
CREATE TABLE IF NOT EXISTS turn_events (
  turn_id TEXT NOT NULL REFERENCES turns(id), sequence INTEGER NOT NULL CHECK(sequence > 0),
  kind TEXT NOT NULL CHECK(kind IN ('dispatch','cost','cancel_requested','outcome')),
  observed_at TEXT NOT NULL, data TEXT NOT NULL,
  PRIMARY KEY(turn_id, sequence)
) STRICT;
CREATE UNIQUE INDEX IF NOT EXISTS turn_terminal ON turn_events(turn_id) WHERE kind = 'outcome';
CREATE TABLE IF NOT EXISTS reader_events (
  turn_id TEXT NOT NULL REFERENCES turns(id), sequence INTEGER NOT NULL CHECK(sequence > 0),
  observed_at TEXT NOT NULL, data TEXT NOT NULL,
  PRIMARY KEY(turn_id, sequence)
) STRICT;
CREATE TABLE IF NOT EXISTS option_events (
  id TEXT PRIMARY KEY NOT NULL,
  observer_id TEXT NOT NULL, sequence INTEGER NOT NULL CHECK(sequence > 0),
  agent TEXT NOT NULL, acp_session_id TEXT NOT NULL, observed_at TEXT NOT NULL,
  previous_options TEXT NOT NULL, options TEXT NOT NULL,
  source TEXT NOT NULL CHECK(source IN ('notification','response')), request TEXT,
  turn_id TEXT REFERENCES turns(id),
  UNIQUE(observer_id, sequence)
) STRICT;
CREATE INDEX IF NOT EXISTS option_events_turn ON option_events(turn_id);
CREATE TABLE IF NOT EXISTS admission_events (
  turn_id TEXT NOT NULL, phase TEXT NOT NULL CHECK(phase IN ('decision','settlement')),
  agent TEXT NOT NULL, acp_session_id TEXT NOT NULL, observed_at TEXT NOT NULL, data TEXT NOT NULL,
  PRIMARY KEY(turn_id, phase)
) STRICT;
CREATE TABLE IF NOT EXISTS routing_preferences (
  agent TEXT NOT NULL, acp_session_id TEXT NOT NULL, preference TEXT NOT NULL,
  PRIMARY KEY(agent, acp_session_id)
) STRICT;
CREATE TABLE IF NOT EXISTS session_names (
  agent TEXT NOT NULL, acp_session_id TEXT NOT NULL, name TEXT NOT NULL,
  PRIMARY KEY(agent, acp_session_id)
) STRICT;
CREATE TABLE IF NOT EXISTS import_batches (
  id TEXT PRIMARY KEY NOT NULL, digest TEXT NOT NULL, declaration TEXT NOT NULL,
  selection TEXT NOT NULL, sources TEXT NOT NULL
) STRICT;
CREATE TABLE IF NOT EXISTS import_withdrawals (
  batch_id TEXT PRIMARY KEY NOT NULL REFERENCES import_batches(id),
  actor TEXT NOT NULL, withdrawn_at TEXT NOT NULL, reference TEXT NOT NULL
) STRICT;
CREATE TABLE IF NOT EXISTS import_turns (
  turn_id TEXT PRIMARY KEY NOT NULL REFERENCES turns(id),
  batch_id TEXT NOT NULL REFERENCES import_batches(id), evidence_key TEXT NOT NULL UNIQUE,
  fingerprint TEXT NOT NULL, evidence TEXT NOT NULL,
  connection_id TEXT NOT NULL, session_digest TEXT NOT NULL,
  first_line INTEGER NOT NULL, last_line INTEGER NOT NULL, dispatch_line INTEGER NOT NULL,
  mixed INTEGER NOT NULL CHECK(mixed IN (0,1)),
  telemetry_gap INTEGER NOT NULL CHECK(telemetry_gap IN (0,1))
) STRICT;
CREATE TABLE IF NOT EXISTS import_options (
  event_id TEXT PRIMARY KEY NOT NULL REFERENCES option_events(id),
  batch_id TEXT NOT NULL REFERENCES import_batches(id), evidence TEXT NOT NULL
) STRICT;
]]

---@param code louiselm.session.RecordingErrorCode
---@return louiselm.session.RecordingError
local function failure(code)
  local messages = {
    invalid = "invalid turn recording metadata",
    unavailable = "turn recording requires sqlite3 >= 3.38 with JSON support on PATH",
    permissions = "turn recording needs an owned private directory (0700) and regular database (0600)",
    locked = "turn recording database is locked; retry after the writer finishes",
    corrupt = "turn recording database is corrupt or has an unsupported schema",
    conflict = "turn recording conflicts with an existing immutable fact",
    storage = "turn recording failed; check storage access and free space, then retry",
  }
  return { code = code, message = messages[code] }
end

-- Values never enter SQL grammar or CLI dot commands, even with quotes/NUL/newlines.
---@param value string?
---@return string
local function sql_text(value)
  if value == nil then
    return "NULL"
  end
  return "CAST(X'"
    .. value:gsub(".", function(byte)
      return string.format("%02x", byte:byte())
    end)
    .. "' AS TEXT)"
end

---@param value unknown
---@return string
local function json(value)
  if type(value) ~= "table" then
    return nvim.json.encode(value)
  end
  if #value > 0 and nvim.islist(value) then
    local items = {}
    for index, item in ipairs(value) do
      items[index] = json(item)
    end
    return "[" .. table.concat(items, ",") .. "]"
  end
  local keys = {}
  for key in pairs(value) do
    if type(key) ~= "string" then
      error("record metadata must be an object")
    end
    keys[#keys + 1] = key
  end
  table.sort(keys)
  local fields = {}
  for _, key in ipairs(keys) do
    fields[#fields + 1] = nvim.json.encode(key) .. ":" .. json(value[key])
  end
  return "{" .. table.concat(fields, ",") .. "}"
end

local function nonempty(value)
  return type(value) == "string" and value ~= ""
end

local function finite(value)
  return type(value) == "number" and value >= 0 and value < math.huge
end

---@param value unknown
---@return boolean
local function tuple_valid(value)
  if type(value) ~= "table" then
    return false
  end
  for key, item in pairs(value) do
    if not nonempty(key) or (type(item) ~= "string" and type(item) ~= "boolean") then
      return false
    end
  end
  return true
end

local function cost_valid(value)
  return value == nil
    or value == nvim.NIL
    or (
      type(value) == "table"
      and finite(value.amount)
      and type(value.currency) == "string"
      and value.currency:match("^[A-Z][A-Z][A-Z]$") ~= nil
      and nvim.tbl_count(value) == 2
    )
end

-- Keep the operator's disclosure lists and the helper's metering out of
-- parent records. Project only the fields needed to audit the decision.
local function reader_data(data)
  local route = data.candidate
  if
    not ({ running = true, direct = true, completed = true, fallback = true, cancelled = true })[data.status]
    or (data.job_id ~= nil and (not nonempty(data.job_id) or #data.job_id ~= 32 or not data.job_id:match("^[0-9a-f]+$")))
    or (data.helper_turn_id ~= nil and not nonempty(data.helper_turn_id))
    or (data.reason ~= nil and (not nonempty(data.reason) or not data.reason:match("^[a-z_]+$")))
    or (data.duration_ms ~= nil and not finite(data.duration_ms))
    or not finite(data.attempts)
    or not finite(data.requests)
    or data.attempts > data.requests
    or not finite(data.min_bytes)
    or not nonempty(data.workload)
    or not nonempty(data.policy_revision)
    or (data.report_id ~= nil and not nonempty(data.report_id))
    or (data.revision ~= nil and not finite(data.revision))
    or not require("louiselm.session.selected_content").valid(data.limits)
    or type(route) ~= "table"
    or not nonempty(route.agent)
    or not nonempty(route.provider)
    or not nonempty(route.model)
    or not nonempty(route.model_option_id)
    or not tuple_valid(route.options)
  then
    return nil
  end
  return {
    job_id = data.job_id,
    helper_turn_id = data.helper_turn_id,
    status = data.status,
    reason = data.reason,
    duration_ms = data.duration_ms,
    attempts = data.attempts,
    workload = data.workload,
    policy_revision = data.policy_revision,
    report_id = data.report_id,
    revision = data.revision,
    candidate = {
      agent = route.agent,
      provider = route.provider,
      model = route.model,
      model_option_id = route.model_option_id,
      options = route.options,
    },
    limits = data.limits,
    requests = data.requests,
    min_bytes = data.min_bytes,
  }
end

local TOKEN_FIELDS = {
  total_tokens = true,
  input_tokens = true,
  output_tokens = true,
  thought_tokens = true,
  cached_read_tokens = true,
  cached_write_tokens = true,
}

---@param record louiselm.session.PreparedTurn|louiselm.session.TurnObservation|louiselm.session.OptionTransition|louiselm.session.AdmissionObservation
---@param condition? string Internal SQL admission predicate.
---@param ids? table<string,string> Internal SQL expressions resolving existing import identities.
---@return string?
local function record_sql(record, condition, ids)
  if type(record) ~= "table" then
    return nil
  end
  local columns, values, table_name, key, equal
  if record.kind == "admission" then
    if
      not nonempty(record.turn_id)
      or not nonempty(record.agent)
      or not nonempty(record.acp_session_id)
      or not nonempty(record.observed_at)
      or (record.phase ~= "decision" and record.phase ~= "settlement")
      or type(record.data) ~= "table"
    then
      return nil
    end
    local data = record.data
    if record.phase == "decision" then
      local pair = data.requested
      if
        (data.origin ~= "auto" and data.origin ~= "helper" and data.origin ~= "manual")
        or type(pair) ~= "table"
        or (pair.model ~= nil and type(pair.model) ~= "string" and type(pair.model) ~= "boolean")
        or (pair.effort ~= nil and type(pair.effort) ~= "string" and type(pair.effort) ~= "boolean")
        or (data.origin == "auto" and (not nonempty(pair.model) or (data.reason ~= "baseline" and data.reason ~= "qualified")))
        or (data.reason == "qualified" and data.selection == nil)
        or (data.selection ~= nil and (data.origin ~= "auto" or not Routing.valid_selection(data.selection) or data.selection.reason ~= data.reason or data.selection.requested.model ~= pair.model or data.selection.requested.effort ~= pair.effort))
        or (data.origin == "helper" and (data.reason ~= "parent_correlation" or not nonempty(data.parent_turn_id)))
        or (data.origin == "manual" and (data.reason ~= "current_pair" or data.parent_turn_id ~= nil))
        or (data.parent_turn_id ~= nil and not nonempty(data.parent_turn_id))
        or (data.recovery ~= nil and not Routing.valid_recovery(data.recovery))
      then
        return nil
      end
      data = {
        origin = data.origin,
        reason = data.reason,
        requested = pair,
        parent_turn_id = data.parent_turn_id,
        selection = data.selection,
        recovery = data.recovery,
      }
    else
      local requests_valid = type(data.requests) == "table"
      if requests_valid then
        for option, id in pairs(data.requests) do
          if not nonempty(option) or not (nonempty(id) or (finite(id) and id % 1 == 0)) then
            requests_valid = false
            break
          end
        end
      end
      if
        not ({ dispatched = true, not_sent = true, cancelled = true, uncertain = true })[data.result]
        or type(data.confirmed) ~= "table"
        or not tuple_valid(data.options)
        or not requests_valid
        or not finite(data.elapsed_ms)
        or data.elapsed_ms % 1 ~= 0
        or (
          data.reason ~= nil
          and not ({
            admission_rejected = true,
            attribution_changed = true,
            baseline_unavailable = true,
            cancelled = true,
            configuration_mismatch = true,
            configuration_unknown = true,
            delivery_unknown = true,
            disposed = true,
            recording_failed = true,
            selection_changed = true,
          })[data.reason]
        )
      then
        return nil
      end
      data = {
        result = data.result,
        confirmed = data.confirmed,
        options = data.options,
        requests = data.requests,
        reason = data.reason,
        elapsed_ms = data.elapsed_ms,
      }
    end
    columns = { "turn_id", "phase", "agent", "acp_session_id", "observed_at", "data" }
    values = {
      sql_text(record.turn_id),
      sql_text(record.phase),
      sql_text(record.agent),
      sql_text(record.acp_session_id),
      sql_text(record.observed_at),
      sql_text(json(data)),
    }
    table_name, key = "admission_events", "turn_id,phase"
  elseif record.kind == "options" then
    if
      not nonempty(record.id)
      or not nonempty(record.observer_id)
      or not finite(record.sequence)
      or record.sequence < 1
      or record.sequence % 1 ~= 0
      or not nonempty(record.agent)
      or not nonempty(record.acp_session_id)
      or not nonempty(record.observed_at)
      or not tuple_valid(record.previous_options)
      or not tuple_valid(record.options)
      or (record.turn_id ~= nil and not nonempty(record.turn_id))
    then
      return nil
    end
    local request = record.request
    if record.source == "response" then
      if
        type(request) ~= "table"
        or not nonempty(request.option)
        or (type(request.value) ~= "string" and type(request.value) ~= "boolean")
        or not (nonempty(request.id) or (finite(request.id) and request.id % 1 == 0))
      then
        return nil
      end
      request = { id = request.id, option = request.option, value = request.value }
    elseif record.source ~= "notification" or request ~= nil then
      return nil
    end
    columns = {
      "id",
      "observer_id",
      "sequence",
      "agent",
      "acp_session_id",
      "observed_at",
      "previous_options",
      "options",
      "source",
      "request",
      "turn_id",
    }
    values = {
      sql_text(record.id),
      sql_text(record.observer_id),
      tostring(record.sequence),
      sql_text(record.agent),
      sql_text(record.acp_session_id),
      sql_text(record.observed_at),
      sql_text(json(record.previous_options)),
      sql_text(json(record.options)),
      sql_text(record.source),
      sql_text(request and json(request) or nil),
      sql_text(record.turn_id),
    }
    table_name, key = "option_events", "id"
  elseif record.id ~= nil then
    if
      not nonempty(record.id)
      or not nonempty(record.agent)
      or not nonempty(record.provider)
      or not nonempty(record.acp_session_id)
      or not nonempty(record.prepared_at)
      or not tuple_valid(record.options)
      or not cost_valid(record.cost_baseline)
      or (record.model ~= nil and type(record.model) ~= "string" and type(record.model) ~= "boolean")
    then
      return nil
    end
    columns = { "id", "agent", "provider", "acp_session_id", "prepared_at", "options", "model", "cost_baseline" }
    values = {
      sql_text(record.id),
      sql_text(record.agent),
      sql_text(record.provider),
      sql_text(record.acp_session_id),
      sql_text(record.prepared_at),
      sql_text(json(record.options)),
      sql_text(record.model ~= nil and json(record.model) or nil),
      sql_text(record.cost_baseline ~= nil and json(record.cost_baseline) or nil),
    }
    table_name, key = "turns", "id"
  else
    if
      not nonempty(record.turn_id)
      or not finite(record.sequence)
      or record.sequence < 1
      or record.sequence % 1 ~= 0
      or not nonempty(record.observed_at)
      or type(record.data) ~= "table"
    then
      return nil
    end
    local data = record.data
    if record.kind == "reader" then
      local decision = reader_data(data)
      if not decision then
        return nil
      end
      data = decision
    elseif record.kind == "dispatch" then
      if type(data.request_id) ~= "string" and type(data.request_id) ~= "number" then
        return nil
      end
      if
        data.transcript_turn ~= nil
        and (not finite(data.transcript_turn) or data.transcript_turn < 1 or data.transcript_turn % 1 ~= 0)
      then
        return nil
      end
      data = { request_id = data.request_id, transcript_turn = data.transcript_turn }
    elseif record.kind == "cost" then
      if data.cost == nil or not cost_valid(data.cost) then
        return nil
      end
      data = { cost = data.cost }
    elseif record.kind == "cancel_requested" then
      data = {}
    elseif record.kind == "outcome" then
      local outcomes = { completed = true, cancelled = true, failed = true, disposed = true, not_sent = true }
      if not outcomes[data.outcome] or type(data.peer_response) ~= "boolean" then
        return nil
      end
      local usage
      if data.usage ~= nil then
        if type(data.usage) ~= "table" then
          return nil
        end
        usage = {}
        for field, amount in pairs(data.usage) do
          if not TOKEN_FIELDS[field] or not finite(amount) or amount % 1 ~= 0 then
            return nil
          end
          usage[field] = amount
        end
      end
      data = { outcome = data.outcome, peer_response = data.peer_response, usage = usage }
    else
      return nil
    end
    columns = { "turn_id", "sequence", "observed_at", "data" }
    values = {
      sql_text(record.turn_id),
      tostring(record.sequence),
      sql_text(record.observed_at),
      sql_text(json(data)),
    }
    table_name, key = "reader_events", "turn_id,sequence"
    if record.kind ~= "reader" then
      table_name = "turn_events"
      table.insert(columns, 3, "kind")
      table.insert(values, 3, sql_text(record.kind))
    end
  end
  equal = {}
  for index, column in ipairs(columns) do
    if ids and ids[column] then
      values[index] = ids[column]
    end
    equal[#equal + 1] = table_name .. "." .. column .. " IS excluded." .. column
  end
  -- A conflicting retry deliberately violates NOT NULL, rolling back the batch.
  local checked = columns[#columns]
  if table_name == "turns" or table_name == "option_events" then
    checked = "options"
  elseif table_name == "admission_events" then
    checked = "data"
  end
  return "INSERT INTO "
    .. table_name
    .. "("
    .. table.concat(columns, ",")
    .. ") SELECT "
    .. table.concat(values, ",")
    .. " WHERE "
    .. (condition or "1")
    .. " ON CONFLICT("
    .. key
    .. ") DO UPDATE SET "
    .. checked
    .. " = CASE WHEN "
    .. table.concat(equal, " AND ")
    .. " THEN excluded."
    .. checked
    .. " ELSE NULL END;"
end

---@param self louiselm.session.RecordingStore
---@param create boolean Whether this is a writer preparing a new store.
---@return louiselm.session.RecordingError?
local function private_store(self, create)
  if create then
    local ok, result = pcall(nvim.fn.mkdir, self.directory, "p", 448)
    if not ok or (result == 0 and nvim.uv.fs_lstat(self.directory) == nil) then
      return failure("permissions")
    end
  end
  local stat = nvim.uv.fs_lstat(self.directory)
  local uid = nvim.uv.getuid()
  if stat == nil or stat.type ~= "directory" or stat.uid ~= uid or stat.mode % 512 ~= 448 then
    return failure("permissions")
  end
  if create then
    local fd, _, code = nvim.uv.fs_open(self.path, "wx", 384)
    if fd ~= nil then
      if not nvim.uv.fs_close(fd) then
        return failure("storage")
      end
    elseif code ~= "EEXIST" then
      return failure("storage")
    end
  end
  stat = nvim.uv.fs_lstat(self.path)
  if stat == nil or stat.type ~= "file" or stat.uid ~= uid or stat.nlink ~= 1 or stat.mode % 512 ~= 384 then
    return failure("permissions")
  end
  for _, suffix in ipairs({ "-journal", "-wal", "-shm" }) do
    local sidecar, _, stat_code = nvim.uv.fs_lstat(self.path .. suffix)
    if sidecar ~= nil then
      if sidecar.type ~= "file" or sidecar.uid ~= uid or sidecar.nlink ~= 1 or sidecar.mode % 512 ~= 384 then
        return failure("permissions")
      end
    elseif stat_code ~= "ENOENT" then
      return failure("storage")
    end
  end
  return nil
end

---@param stderr string
---@return louiselm.session.RecordingError
local function sqlite_error(stderr)
  if stderr:find("CHECK constraint failed: active_import_batch", 1, true) then
    return { code = "conflict", message = "Withdrawn evidence requires a new confirmed import" }
  end
  if stderr:find("CHECK constraint failed: known_import_batch", 1, true) then
    return { code = "invalid", message = "Unknown import batch" }
  end
  if stderr:find("locked", 1, true) then
    return failure("locked")
  end
  if stderr:find("NOT NULL constraint", 1, true) or stderr:find("UNIQUE constraint", 1, true) then
    return failure("conflict")
  end
  if
    stderr:find("not a database", 1, true)
    or stderr:find("malformed", 1, true)
    or stderr:find("CHECK constraint", 1, true)
  then
    return failure("corrupt")
  end
  if stderr:find("no such function", 1, true) or stderr:find("unknown option", 1, true) then
    return failure("unavailable")
  end
  return failure("storage")
end

local function write_header()
  return {
    ".timeout 1000",
    "PRAGMA journal_mode=DELETE;",
    "PRAGMA synchronous=EXTRA;",
    "PRAGMA foreign_keys=ON;",
    "PRAGMA trusted_schema=OFF;",
    "BEGIN IMMEDIATE;",
    "CREATE TEMP TABLE recording_guard(ok INTEGER NOT NULL CHECK(ok = 1));",
    "INSERT INTO recording_guard SELECT (CAST(sqlite_version() AS INTEGER) > 3 OR"
      .. " (CAST(sqlite_version() AS INTEGER) = 3 AND CAST(substr(sqlite_version(),3) AS INTEGER) >= 38)) AND json_valid('{}')"
      .. " AND (SELECT journal_mode = 'delete' FROM pragma_journal_mode)"
      .. " AND (SELECT synchronous = 3 FROM pragma_synchronous)"
      .. " AND (SELECT foreign_keys = 1 FROM pragma_foreign_keys)"
      .. " AND (SELECT user_version IN (0,1,2,3,4,5,6,7) FROM pragma_user_version);",
    -- A missing audit table in a current store must never reactivate history.
    "INSERT INTO recording_guard SELECT user_version<7 OR EXISTS(SELECT 1 FROM sqlite_schema"
      .. " WHERE type='table' AND name='import_withdrawals') FROM pragma_user_version;",
    SCHEMA,
    "PRAGMA user_version=7;",
  }
end

---@param self louiselm.session.RecordingStore
local function drain(self)
  if self.busy or #self.queue == 0 then
    return
  end
  self.busy = true
  nvim.schedule(function()
    self.changed(self.error, true)
    local count = #self.queue
    local function finished(err)
      self.busy = false
      self.error = err
      local callbacks = {}
      for index = 1, err ~= nil and #self.queue or count do
        local item = self.queue[index]
        if item.callback then
          callbacks[#callbacks + 1] = item.callback
          item.callback = nil
        end
      end
      if err == nil then
        self.queue = nvim.list_slice(self.queue, count + 1)
      end
      self.changed(err, #self.queue > 0)
      for _, callback in ipairs(callbacks) do
        callback(err)
      end
      if err == nil then
        drain(self)
      end
    end
    for index = 1, count do
      if self.queue[index].error ~= nil then
        finished(self.queue[index].error)
        return
      end
    end
    if nvim.fn.executable("sqlite3") ~= 1 then
      finished(failure("unavailable"))
      return
    end
    local private_error = private_store(self, true)
    if private_error then
      finished(private_error)
      return
    end
    local sql = write_header()
    for index = 1, count do
      sql[#sql + 1] = self.queue[index].sql
    end
    sql[#sql + 1] = "COMMIT;"
    local started, process_or_error = pcall(
      nvim.system,
      { "sqlite3", "-batch", "-bail", "-json", "-nofollow", "-init", "/dev/null", self.path },
      {
        cwd = self.directory,
        env = {},
        text = true,
        stdin = table.concat(sql, "\n"),
        timeout = 5000,
      },
      nvim.schedule_wrap(function(result)
        if result.code == 0 then
          finished(nil)
        else
          finished(sqlite_error(result.stderr or ""))
        end
      end)
    )
    if not started or process_or_error == nil then
      -- Spawn details may contain paths/environment; expose only a typed failure.
      finished(failure("unavailable"))
    end
  end)
end

---Construct a private asynchronous recorder; construction performs no I/O.
---@param directory string Absolute private directory; database is turns.sqlite3.
---@param changed fun(error: louiselm.session.RecordingError?, pending: boolean) Called on the main loop.
---@return louiselm.session.RecordingStore? store
---@return louiselm.session.RecordingError? error
function M.new(directory, changed)
  if not nonempty(directory) or nvim.fs.abspath(directory) ~= directory then
    return nil, failure("invalid")
  end
  return setmetatable({
    directory = directory,
    path = nvim.fs.joinpath(directory, "turns.sqlite3"),
    queue = {},
    busy = false,
    changed = changed,
  }, Store),
    nil
end

---Queue an immutable normalized fact. Callback fires once on the main loop.
---Failure retains the encoded write for flush/retry; identical retries are idempotent.
---Extra caller fields are omitted, never persisted. No raw ACP payload is accepted.
---@param self louiselm.session.RecordingStore
---@param record louiselm.session.PreparedTurn|louiselm.session.TurnObservation|louiselm.session.OptionTransition|louiselm.session.AdmissionObservation
---@param callback? louiselm.session.RecordingCallback
---@param exit_outcome? boolean The dispatched turn's prepared fact is already durable.
function Store:append(record, callback, exit_outcome)
  local reserved = false
  if type(record) == "table" then
    for _, id in ipairs({ record.id or "", record.turn_id or "" }) do
      if type(id) == "string" and (id:match("^import:sha256:") or id:match("^import%-option:sha256:")) then
        reserved = true
      end
    end
  end
  local ok, sql = false, nil
  if not reserved then
    ok, sql = pcall(record_sql, record)
  end
  local invalid
  if not ok or sql == nil then
    sql = ""
    invalid = failure("invalid")
  end
  self.queue[#self.queue + 1] = {
    sql = sql,
    error = invalid,
    callback = callback,
    exit_outcome = invalid == nil and exit_outcome == true and rawget(record, "kind") == "outcome" or nil,
  }
  -- Active work may keep appending after a failure; only explicit flush retries it.
  if self.error == nil then
    drain(self)
  end
end

---Retry pending immutable writes and acknowledge the barrier asynchronously.
---Later writes are ordered after this barrier. No write is dropped after a failed ACK.
---@param self louiselm.session.RecordingStore
---@param callback louiselm.session.RecordingCallback
function Store:flush(callback)
  self.queue[#self.queue + 1] = { sql = "", callback = callback }
  drain(self)
end

---Start an independent final write before the editor stops its event loop.
---Only normalized outcomes for already-prepared dispatched turns are passed to
---the child process. Concurrent identical writes are safe and never replay work.
---@param self louiselm.session.RecordingStore
---@param callback fun(error?: string) Completion while the editor is still running.
---@return boolean started
---@return string? error_message
function Store:record_exit_outcomes(callback)
  if type(callback) ~= "function" then
    return false, failure("invalid").message
  end
  local pending = {}
  for _, item in ipairs(self.queue) do
    if item.exit_outcome then
      pending[#pending + 1] = item.sql
    end
  end
  if #pending == 0 then
    nvim.schedule(callback)
    return true
  end
  local err = private_store(self, true)
  if err ~= nil then
    return false, err.message
  end
  local sql = write_header()
  table.remove(sql, 1)
  for _, statement in ipairs(pending) do
    sql[#sql + 1] = statement
  end
  sql[#sql + 1] = "COMMIT;"
  local started, process = pcall(
    nvim.system,
    {
      "sqlite3",
      "-batch",
      "-bail",
      "-json",
      "-nofollow",
      "-init",
      "/dev/null",
      self.path,
      ".timeout 1000",
      table.concat(sql, "\n"),
    },
    { cwd = self.directory, env = {}, detach = true, stdout = false, stderr = false },
    nvim.schedule_wrap(function(result)
      if result.code == 0 then
        callback()
      else
        callback(failure("storage").message)
      end
    end)
  )
  if not started or process == nil then
    return false, failure("unavailable").message
  end
  return true
end

---@param self louiselm.session.RecordingStore
---@param query string
---@param callback fun(rows: table[]?, error?: louiselm.session.RecordingError)
---@return fun() cancel Suppress delivery and terminate this read's SQLite process.
local function read(self, query, callback)
  local cancelled = false
  local running ---@type {kill: fun(self: table, signal: integer)}?
  nvim.schedule(function()
    if cancelled then
      return
    end
    local stat, _, code = nvim.uv.fs_lstat(self.path)
    if stat == nil then
      if code == "ENOENT" then
        callback({})
      else
        callback(nil, failure("storage"))
      end
      return
    end
    local err = private_store(self, false)
    if err ~= nil then
      callback(nil, err)
      return
    end
    local sql = [[
.timeout 1000
PRAGMA trusted_schema=OFF;
PRAGMA foreign_keys=ON;
PRAGMA synchronous=EXTRA;
BEGIN;
CREATE TEMP TABLE history_guard(ok INTEGER NOT NULL CHECK(ok=1));
INSERT INTO history_guard SELECT
  (CAST(sqlite_version() AS INTEGER)>3 OR
    (CAST(sqlite_version() AS INTEGER)=3 AND CAST(substr(sqlite_version(),3) AS INTEGER)>=38))
  AND json_valid('{}')
  AND (SELECT user_version IN (1,2,3,4,5,6,7) FROM pragma_user_version)
  AND (SELECT journal_mode='delete' FROM pragma_journal_mode)
  AND (SELECT synchronous=3 FROM pragma_synchronous)
  AND (SELECT foreign_keys=1 FROM pragma_foreign_keys);
]] .. query .. [[
COMMIT;
]]
    local started, process = pcall(
      nvim.system,
      { "sqlite3", "-readonly", "-batch", "-bail", "-json", "-nofollow", "-init", "/dev/null", self.path },
      { cwd = self.directory, env = {}, text = true, stdin = sql, timeout = 5000 },
      nvim.schedule_wrap(function(result)
        if cancelled then
          return
        end
        running = nil
        if result.code ~= 0 then
          callback(nil, sqlite_error(result.stderr or ""))
          return
        end
        local ok, records =
          pcall(nvim.json.decode, result.stdout ~= "" and result.stdout or "[]", { luanil = { object = true } })
        if not ok or type(records) ~= "table" then
          callback(nil, failure("corrupt"))
          return
        end
        callback(records)
      end)
    )
    if not started or process == nil then
      callback(nil, failure("unavailable"))
    else
      running = process
    end
  end)
  return function()
    cancelled = true
    if running ~= nil then
      running:kill(15)
      running = nil
    end
  end
end

local ImportSQL = require("louiselm.session.usage_import_sql")

-- Older stores have no import tables. Probe without migrating, then require the
-- same schema inside the actual snapshot so a concurrent migration cannot hide
-- imported rows from a successful query.
local function read_active(self, query, callback, attribution)
  local cancelled = false
  local cancel_read
  cancel_read = read(self, "SELECT user_version AS version FROM pragma_user_version;", function(rows, err)
    if cancelled then
      return
    end
    if not rows or #rows == 0 then
      callback(rows, err)
      return
    end
    local version = rows[1].version
    local setup = "INSERT INTO history_guard SELECT (SELECT user_version FROM pragma_user_version)="
      .. tostring(version)
      .. ";\n"
      .. (
        version >= 7 and ImportSQL.active
        or [[
CREATE TEMP VIEW active_turns AS SELECT * FROM turns;
CREATE TEMP VIEW active_options AS SELECT * FROM option_events;
]]
      )
    if attribution then
      setup = setup .. attribution(version)
    end
    cancel_read = read(self, setup .. query, callback)
  end)
  return function()
    cancelled = true
    if cancel_read then
      cancel_read()
    end
  end
end

---@class louiselm.session.QueueEvidence
---@field await_exit? boolean Allow an in-flight exit write to finish.
---@field rebooted? boolean The saved dispatch predates the current boot.
---@field reviewed_turns? string[] Prior operator decisions for this Session and workspace.
---@field not_sent? boolean The saved queue proves the active instruction never reached transport.

---Read payload-free terminal evidence before a saved queue can be continued.
---A prior decision settles only its queue obligation. An interrupted dispatch
---still has no observed outcome in the turn history.
---@param self louiselm.session.RecordingStore
---@param agent string
---@param acp_session_id string
---@param turn_id string?
---@param callback fun(unresolved: boolean?, outcome: string?, error?: louiselm.session.RecordingError)
---@param options? louiselm.session.QueueEvidence
---@return fun() cancel Suppress pending reads and callback.
function Store:queue_reconciliation(agent, acp_session_id, turn_id, callback, options)
  options = options or {}
  local sql = string.format(
    [[
WITH subject AS (
  SELECT id,agent,acp_session_id FROM active_turns WHERE agent=%s AND acp_session_id=%s
), missing AS (
  SELECT s.id, (SELECT count(*)=1 FROM turn_events d WHERE d.turn_id=s.id AND d.kind='dispatch') AS dispatched
  FROM subject s LEFT JOIN turn_events e ON e.turn_id=s.id AND e.kind='outcome'
  WHERE e.turn_id IS NULL
), pending AS (
  SELECT * FROM missing m
  WHERE NOT dispatched OR NOT EXISTS (SELECT 1 FROM json_each(%s) WHERE value=m.id)
)
SELECT count(*)>0 AS unresolved,
       count(*)=1 AND min(id) IS %s AND min(dispatched) AS interrupted,
       EXISTS(SELECT 1 FROM subject WHERE id=%s) AS recorded,
       (SELECT json_extract(e.data,'$.outcome') FROM subject s JOIN turn_events e ON e.turn_id=s.id
        WHERE s.id=%s AND e.kind='outcome' AND (
          (json_extract(e.data,'$.peer_response')=1 AND json_extract(e.data,'$.outcome')<>'not_sent')
          OR (json_extract(e.data,'$.outcome')='not_sent' AND json_extract(e.data,'$.peer_response')=0
              AND NOT EXISTS (SELECT 1 FROM turn_events d WHERE d.turn_id=s.id AND d.kind='dispatch')
              AND EXISTS (SELECT 1 FROM admission_events a WHERE a.turn_id=s.id AND a.phase='settlement'
                          AND a.agent=s.agent AND a.acp_session_id=s.acp_session_id
                          AND json_extract(a.data,'$.result') IN ('not_sent','cancelled')))
          OR (json_extract(e.data,'$.outcome')='disposed' AND json_extract(e.data,'$.peer_response')=0)
        )) AS outcome
FROM pending;
]],
    sql_text(agent),
    sql_text(acp_session_id),
    sql_text(json(options.reviewed_turns or {})),
    sql_text(turn_id),
    sql_text(turn_id),
    sql_text(turn_id)
  )
  local attempts, cancelled = 0, false
  local cancel_read, timer
  local function reconcile()
    if cancelled then
      return
    end
    cancel_read = read_active(self, sql, function(rows, err)
      cancel_read = nil
      if err ~= nil or rows == nil then
        callback(nil, nil, err or failure("storage"))
        return
      end
      if #rows == 0 then
        -- A first admission can fail before the database is even created.
        if options.not_sent then
          callback(false)
        else
          callback(nil, nil, failure("storage"))
        end
        return
      end
      local row = rows[1]
      if
        #rows ~= 1
        or (row.unresolved ~= 0 and row.unresolved ~= 1)
        or (row.interrupted ~= 0 and row.interrupted ~= 1)
        or (row.recorded ~= 0 and row.recorded ~= 1)
        or (row.outcome ~= nil and (type(row.outcome) ~= "string" or row.outcome == "interrupted"))
      then
        callback(nil, nil, failure("corrupt"))
        return
      end
      -- A missing turn is expected before recording succeeds. A recorded
      -- turn with no proof of non-delivery must not be treated as missing.
      if options.not_sent and row.recorded == 1 and row.outcome ~= "not_sent" then
        callback(true)
        return
      end
      if options.rebooted and row.interrupted == 1 and row.outcome == nil then
        callback(false, "interrupted")
        return
      end
      -- Allow the exit writer's one-second SQLite lock timeout plus startup;
      -- only the evidence read is retried, never the instruction.
      if options.await_exit and row.unresolved == 1 and row.outcome == nil and attempts < 15 then
        attempts = attempts + 1
        timer = nvim.defer_fn(function()
          timer = nil
          reconcile()
        end, 100)
        return
      end
      callback(row.unresolved == 1, row.outcome)
    end)
  end
  reconcile()
  return function()
    cancelled = true
    if cancel_read ~= nil then
      cancel_read()
      cancel_read = nil
    end
    if timer ~= nil then
      if not timer:is_closing() then
        timer:stop()
        timer:close()
      end
      timer = nil
    end
  end
end

local function read_usage(self, query, callback)
  return read_active(self, query, callback, function(version)
    local imported = version >= 6
        and [[
INSERT INTO history_guard SELECT NOT EXISTS (
 SELECT 1 FROM import_turns i LEFT JOIN import_batches b ON b.id=i.batch_id
 LEFT JOIN turns t ON t.id=i.turn_id
 WHERE b.id IS NULL OR t.id IS NULL OR json_type(i.evidence) IS NOT 'object'
 OR json_type(b.declaration) IS NOT 'object' OR json_type(b.selection) IS NOT 'object'
 OR json_type(b.sources) IS NOT 'array' OR json_type(b.declaration,'$.bindings') IS NOT 'object'
 OR json_type(b.declaration,'$.confirmer') IS NOT 'text' OR json_extract(b.declaration,'$.confirmer')=''
 OR json_type(b.declaration,'$.confirmed_at') IS NOT 'text'
 OR json_type(b.declaration,'$.reference') IS NOT 'text' OR json_extract(b.declaration,'$.reference')=''
);
INSERT INTO history_guard SELECT NOT EXISTS (
 SELECT 1 FROM import_options i LEFT JOIN import_batches b ON b.id=i.batch_id
 LEFT JOIN option_events e ON e.id=i.event_id
 WHERE b.id IS NULL OR e.id IS NULL OR json_type(i.evidence) IS NOT 'object'
);
INSERT INTO history_guard SELECT NOT EXISTS (
 SELECT 1 FROM turns t LEFT JOIN import_turns i ON i.turn_id=t.id
 WHERE t.id GLOB 'import:sha256:*' AND i.turn_id IS NULL
);
INSERT INTO history_guard SELECT NOT EXISTS (
 SELECT 1 FROM option_events e LEFT JOIN import_options i ON i.event_id=e.id
 WHERE e.id GLOB 'import-option:sha256:*' AND i.event_id IS NULL
);
CREATE TEMP TABLE imported_usage AS
SELECT i.turn_id,i.mixed,i.telemetry_gap,
 json_object('source','human','batch_id',b.id,'digest',b.digest,
  'confirmer',json_extract(b.declaration,'$.confirmer'),
  'confirmed_at',json_extract(b.declaration,'$.confirmed_at'),
  'reference',json_extract(b.declaration,'$.reference'),
  'selection',json(b.selection),'sources',json(b.sources),'evidence',json(i.evidence)) AS attribution
FROM import_turns i JOIN import_batches b ON b.id=i.batch_id;
CREATE TEMP TABLE imported_options AS
SELECT i.event_id,json_object('source','human','batch_id',b.id,'evidence',json(i.evidence)) AS attribution
FROM import_options i JOIN import_batches b ON b.id=i.batch_id;
]]
      or [[
CREATE TEMP TABLE imported_usage(turn_id TEXT,mixed INTEGER,telemetry_gap INTEGER,attribution TEXT);
CREATE TEMP TABLE imported_options(event_id TEXT,attribution TEXT);
]]
    return imported
      .. [[
CREATE TEMP VIEW usage_turns AS
SELECT t.*,CASE WHEN i.turn_id IS NULL THEN 'machine' ELSE 'human' END AS attribution_source,
 i.attribution,coalesce(i.telemetry_gap,0) AS telemetry_gap,coalesce(i.mixed,0) AS import_mixed
FROM active_turns t LEFT JOIN imported_usage i ON i.turn_id=t.id;
]]
  end)
end

---@param value unknown
---@return boolean
local function valid_preference(value)
  if type(value) ~= "table" or (value.mode ~= "auto" and value.mode ~= "manual") then
    return false
  end
  for key in pairs(value) do
    if key ~= "mode" and key ~= "pair" and key ~= "recovery" then
      return false
    end
  end
  if value.recovery ~= nil and not Routing.valid_recovery(value.recovery) then
    return false
  end
  if value.mode == "auto" then
    return value.pair == nil
  end
  if type(value.pair) ~= "table" then
    return false
  end
  for key, item in pairs(value.pair) do
    if (key ~= "model" and key ~= "effort") or (not nonempty(item) and type(item) ~= "boolean") then
      return false
    end
  end
  return true
end

---@param self louiselm.session.RecordingStore
---@param sql string
---@param callback? louiselm.session.RecordingCallback
local function save_mutable(self, sql, callback)
  self.queue[#self.queue + 1] = { sql = sql, callback = callback }
  -- A failed writer must acknowledge refusal too; its queued choice remains retryable.
  if self.error ~= nil then
    local err = self.error
    self.queue[#self.queue].callback = nil
    if callback ~= nil then
      nvim.schedule(function()
        callback(err)
      end)
    end
  else
    drain(self)
  end
end

---Save mutable Session routing authority through the existing private writer.
---This never rewrites historical turn, option, admission or Forensics facts.
---@param self louiselm.session.RecordingStore
---@param agent string Configured Agent.
---@param acp_session_id string Exact ACP Session identity.
---@param preference louiselm.session.RoutingPreference
---@param callback louiselm.session.RecordingCallback Main-loop durable acknowledgement, once.
function Store:save_routing_preference(agent, acp_session_id, preference, callback)
  if not nonempty(agent) or not nonempty(acp_session_id) or not valid_preference(preference) then
    nvim.schedule(function()
      callback(failure("invalid"))
    end)
    return
  end
  save_mutable(
    self,
    "INSERT INTO routing_preferences(agent,acp_session_id,preference) VALUES("
      .. sql_text(agent)
      .. ","
      .. sql_text(acp_session_id)
      .. ","
      .. sql_text(json(preference))
      .. ") ON CONFLICT(agent,acp_session_id) DO UPDATE SET preference=excluded.preference;",
    callback
  )
end

---Queue an explicit display name in private storage, scoped to one Agent/ACP identity.
---Failures remain visible through the store observer and retryable with flush.
---@param self louiselm.session.RecordingStore
---@param agent string Configured Agent.
---@param acp_session_id string Exact ACP Session identity.
---@param name string Non-empty custom display name, never an inferred default.
---@param callback? louiselm.session.RecordingCallback Main-loop durable acknowledgement, once.
function Store:save_session_name(agent, acp_session_id, name, callback)
  if not nonempty(agent) or not nonempty(acp_session_id) or not nonempty(name) then
    nvim.schedule(function()
      local err = failure("invalid")
      self.changed(err, #self.queue > 0)
      if callback ~= nil then
        callback(err)
      end
    end)
    return
  end
  save_mutable(
    self,
    "INSERT INTO session_names(agent,acp_session_id,name) VALUES("
      .. sql_text(agent)
      .. ","
      .. sql_text(acp_session_id)
      .. ","
      .. sql_text(name)
      .. ") ON CONFLICT(agent,acp_session_id) DO UPDATE SET name=excluded.name;",
    callback
  )
end

---Read one custom name without creating or migrating a store.
---Missing/pre-feature names return nil; malformed state returns an explicit error.
---@param self louiselm.session.RecordingStore
---@param agent string Configured Agent.
---@param acp_session_id string Exact ACP Session identity.
---@param callback fun(name: string?, error?: louiselm.session.RecordingError) Main-loop result, once.
---@return fun() cancel Suppress delivery and terminate the current read.
function Store:session_name(agent, acp_session_id, callback)
  local cancelled = false
  local cancel_read
  cancel_read = read(self, "SELECT user_version AS version FROM pragma_user_version;", function(rows, err)
    if cancelled then
      return
    end
    if not nonempty(agent) or not nonempty(acp_session_id) then
      callback(nil, failure("invalid"))
      return
    end
    if err ~= nil or rows == nil or #rows == 0 or rows[1].version < 5 then
      callback(nil, err)
      return
    end
    cancel_read = read(
      self,
      "SELECT name FROM session_names WHERE agent="
        .. sql_text(agent)
        .. " AND acp_session_id="
        .. sql_text(acp_session_id)
        .. ";",
      function(records, query_error)
        if cancelled then
          return
        end
        if query_error ~= nil or records == nil or #records == 0 then
          callback(nil, query_error)
        elseif not nonempty(records[1].name) then
          callback(nil, failure("corrupt"))
        else
          callback(records[1].name)
        end
      end
    )
  end)
  return function()
    cancelled = true
    cancel_read()
  end
end

---Read every saved custom name without creating or migrating a store.
---Missing/pre-feature stores return an empty map; malformed state returns an explicit error.
---@param self louiselm.session.RecordingStore
---@param callback fun(names: table<string, table<string, string>>?, error?: louiselm.session.RecordingError) Names by Agent, then ACP Session id; main-loop result, once.
---@return fun() cancel Suppress delivery and terminate the current read.
function Store:session_names(callback)
  local cancelled = false
  local cancel_read
  cancel_read = read(self, "SELECT user_version AS version FROM pragma_user_version;", function(rows, err)
    if cancelled then
      return
    end
    if err ~= nil or rows == nil then
      callback(nil, err)
      return
    end
    if #rows == 0 or rows[1].version < 5 then
      callback({})
      return
    end
    cancel_read = read(self, "SELECT agent,acp_session_id,name FROM session_names;", function(records, query_error)
      if cancelled then
        return
      end
      if query_error ~= nil or records == nil then
        callback(nil, query_error)
        return
      end
      local names = {}
      for _, record in ipairs(records) do
        if not nonempty(record.agent) or not nonempty(record.acp_session_id) or not nonempty(record.name) then
          callback(nil, failure("corrupt"))
          return
        end
        names[record.agent] = names[record.agent] or {}
        names[record.agent][record.acp_session_id] = record.name
      end
      callback(names)
    end)
  end)
  return function()
    cancelled = true
    cancel_read()
  end
end

---Read saved authority for one configured Agent and ACP Session without migrating history.
---Missing/pre-feature stores return nil; malformed state returns an explicit error.
---@param self louiselm.session.RecordingStore
---@param agent string Configured Agent.
---@param acp_session_id string Exact ACP Session identity.
---@param callback louiselm.session.RoutingPreferenceCallback Main-loop result, once.
---@return fun() cancel Suppress delivery and terminate the current read.
function Store:routing_preference(agent, acp_session_id, callback)
  local cancelled = false
  local cancel_read
  cancel_read = read(self, "SELECT user_version AS version FROM pragma_user_version;", function(rows, err)
    if cancelled then
      return
    end
    if err ~= nil or rows == nil or #rows == 0 or rows[1].version < 4 then
      callback(nil, err)
      return
    end
    if not nonempty(agent) or not nonempty(acp_session_id) then
      callback(nil, failure("invalid"))
      return
    end
    cancel_read = read(
      self,
      "SELECT preference FROM routing_preferences WHERE agent="
        .. sql_text(agent)
        .. " AND acp_session_id="
        .. sql_text(acp_session_id)
        .. ";",
      function(records, query_error)
        if cancelled then
          return
        end
        if query_error ~= nil or records == nil or #records == 0 then
          callback(nil, query_error)
          return
        end
        local ok, preference = pcall(nvim.json.decode, records[1].preference, { luanil = { object = true } })
        if not ok or not valid_preference(preference) then
          callback(nil, failure("corrupt"))
        else
          callback(preference)
        end
      end
    )
  end)
  return function()
    cancelled = true
    cancel_read()
  end
end

---Read committed presentation associations for exactly one Agent/ACP Session.
---Does not flush, create, migrate, or write history. Missing stores return an empty
---list; old dispatches without an observed ordinal remain unassociated. Results
---include unmeasured turns so callers cannot substitute legacy measurements.
---@param self louiselm.session.RecordingStore
---@param agent string Configured Agent.
---@param acp_session_id string Agent-side conversation identity.
---@param callback louiselm.session.UsageHistoryCallback Called once on the main loop, including errors.
function Store:usage_history(agent, acp_session_id, callback)
  if not nonempty(agent) or not nonempty(acp_session_id) then
    nvim.schedule(function()
      callback(nil, failure("invalid"))
    end)
    return
  end
  read_active(self, [[
SELECT t.id, json_extract(d.data,'$.transcript_turn') AS turn,
       json_extract(o.data,'$.usage') AS usage
FROM active_turns t JOIN turn_events d ON d.turn_id=t.id AND d.kind='dispatch'
LEFT JOIN turn_events o ON o.turn_id=t.id AND o.kind='outcome'
WHERE t.agent=]] .. sql_text(agent) .. " AND t.acp_session_id=" .. sql_text(acp_session_id) .. [[
 AND json_type(d.data,'$.transcript_turn')='integer'
 AND json_extract(d.data,'$.transcript_turn')>0
ORDER BY turn,t.id;
]], function(records, err)
    if records == nil then
      callback(nil, err)
      return
    end
    for _, record in ipairs(records) do
      if record.usage ~= nil then
        local decoded, usage = pcall(nvim.json.decode, record.usage)
        if not decoded or type(usage) ~= "table" then
          callback(nil, failure("corrupt"))
          return
        end
        for field, value in pairs(usage) do
          if not TOKEN_FIELDS[field] or not finite(value) or value % 1 ~= 0 then
            callback(nil, failure("corrupt"))
            return
          end
        end
        record.usage = usage
      end
    end
    callback(records)
  end)
end

---Query exact candidate cohorts together in one read-only SQLite snapshot.
---SQL owns all counts and means. Excludes unsent attempts and option-changing
---turns; absent telemetry stays absent. Missing stores yield empty summaries.
---Does not flush or write; callers needing pending observations must flush first.
---@param self louiselm.session.RecordingStore
---@param cohorts louiselm.session.UsageCohort[] Closed filters; Agent, Provider and complete typed options only.
---@param callback louiselm.session.UsageSummariesCallback Called once on the main loop, including validation/storage failures.
function Store:usage_summaries(cohorts, callback)
  local values, summaries = {}, {}
  local valid = type(cohorts) == "table" and nvim.islist(cohorts) and #cohorts > 0
  for index, cohort in ipairs(valid and cohorts or {}) do
    if
      type(cohort) ~= "table"
      or nvim.tbl_count(cohort) ~= 3
      or not nonempty(cohort.agent)
      or not nonempty(cohort.provider)
      or not tuple_valid(cohort.options)
    then
      valid = false
      break
    end
    values[#values + 1] = "("
      .. index
      .. ","
      .. sql_text(cohort.agent)
      .. ","
      .. sql_text(cohort.provider)
      .. ","
      .. sql_text(json(cohort.options))
      .. ")"
    summaries[index] = { turns = 0, outcomes = {}, tokens = {}, costs = {} }
  end
  if not valid then
    nvim.schedule(function()
      callback(nil, failure("invalid"))
    end)
    return
  end
  read_usage(self, [[
CREATE TEMP TABLE cohort_turns AS
WITH candidates(candidate,agent,provider,options) AS (VALUES ]] .. table.concat(values, ",") .. [[)
SELECT c.candidate,t.*,o.data AS outcome_data
FROM candidates c JOIN usage_turns t ON t.agent=c.agent AND t.provider=c.provider AND t.options=c.options
LEFT JOIN turn_events o ON o.turn_id=t.id AND o.kind='outcome'
WHERE EXISTS (SELECT 1 FROM turn_events d WHERE d.turn_id=t.id AND d.kind='dispatch')
AND t.import_mixed=0 AND NOT EXISTS (SELECT 1 FROM active_options e WHERE e.turn_id=t.id);

]] .. UsageQuery.metrics .. [[
SELECT * FROM metrics ORDER BY candidate,kind,name;
]], function(rows, err)
    if rows == nil then
      callback(nil, err)
      return
    end
    for _, row in ipairs(rows) do
      local summary = summaries[row.candidate]
      if
        summary == nil
        or not finite(row.samples)
        or row.samples % 1 ~= 0
        or (row.kind ~= "turns" and row.kind ~= "outcome" and row.kind ~= "token" and row.kind ~= "cost")
        or ((row.kind == "token" or row.kind == "cost") and not finite(row.average))
      then
        callback(nil, failure("corrupt"))
        return
      end
      if row.kind == "turns" then
        summary.turns = row.samples
      elseif row.kind == "outcome" then
        summary.outcomes[row.name] = row.samples
      elseif row.kind == "token" then
        summary.tokens[row.name] = { samples = row.samples, average = row.average }
      else
        summary.costs[#summary.costs + 1] = { currency = row.name, samples = row.samples, average = row.average }
      end
    end
    callback(summaries)
  end)
end

---Explore committed facts in a bounded read-only snapshot. SQL owns all metrics.
---Missing history returns an empty page. Invalid queries and storage failures
---return typed errors; callbacks run once on the main loop. Never flushes or writes.
---@param self louiselm.session.RecordingStore
---@param query louiselm.session.UsageQuery
---@param callback louiselm.session.UsageQueryCallback
---@return fun() cancel Suppresses delivery and terminates this read, without affecting writes or other readers.
function Store:usage_query(query, callback)
  local sql = UsageQuery.build(query, sql_text)
  if sql == nil then
    local cancelled = false
    nvim.schedule(function()
      if not cancelled then
        callback(
          nil,
          { code = "invalid", message = "invalid usage query; check dimensions, UTC range and page bounds" }
        )
      end
    end)
    return function()
      cancelled = true
    end
  end
  local view = query.view or "summary"
  return read_usage(self, sql, function(rows, err)
    if rows == nil then
      callback(nil, err)
      return
    end
    if #rows == 0 then
      callback({
        timezone = "UTC",
        view = view,
        total = 0,
        mixed_turns = 0,
        excluded_mixed = 0,
        summary = { turns = 0, outcomes = {}, tokens = {}, costs = {} },
        rows = {},
      })
      return
    end
    local ok, page = pcall(nvim.json.decode, rows[1].result, { luanil = { object = true } })
    if not ok or type(page) ~= "table" or type(page.rows) ~= "table" or type(page.summary) ~= "table" then
      callback(nil, failure("corrupt"))
      return
    end
    callback(page)
  end)
end

local function valid_digest(value)
  return type(value) == "string" and #value == 71 and value:match("^sha256:[0-9a-f]+$") ~= nil
end

local function valid_declaration(value)
  if type(value) ~= "table" or nvim.tbl_count(value) ~= 5 or type(value.bindings) ~= "table" then
    return false
  end
  if nvim.tbl_count(value.bindings) > 16 then
    return false
  end
  for source, binding in pairs(value.bindings) do
    if
      type(source) ~= "string"
      or not source:match("^[1-9][0-9]*$")
      or tonumber(source) > 16
      or type(binding) ~= "table"
      or nvim.tbl_count(binding) ~= 2
      or not Validation.import_string(binding.agent, 128)
      or not Validation.import_string(binding.provider, 128)
    then
      return false
    end
  end
  return valid_digest(value.digest)
    and Validation.import_string(value.confirmer, 256)
    and Validation.import_string(value.reference, 512)
    and Validation.timestamp_key(value.confirmed_at) ~= nil
end

local function matches_bindings(selection, declaration)
  local count = 0
  for index, source in ipairs(selection.sources) do
    local binding = declaration.bindings[tostring(index)]
    if source.kind == "acp" then
      count = count + 1
      if not binding or binding.agent ~= source.proposal.agent or binding.provider ~= source.proposal.provider then
        return false
      end
    elseif binding then
      return false
    end
  end
  return nvim.tbl_count(declaration.bindings) == count
end

local function transaction(self, sql, create, callback)
  if nvim.fn.executable("sqlite3") ~= 1 then
    callback(nil, failure("unavailable"))
    return
  end
  local err = private_store(self, create)
  if err then
    callback(nil, err)
    return
  end
  local started, process = pcall(
    nvim.system,
    {
      "sqlite3",
      "-batch",
      "-bail",
      "-json",
      "-nofollow",
      "-init",
      "/dev/null",
      self.path,
    },
    { cwd = self.directory, env = {}, text = true, stdin = table.concat(sql, "\n"), timeout = 5000 },
    nvim.schedule_wrap(function(result)
      if result.code ~= 0 then
        callback(nil, sqlite_error(result.stderr or ""))
        return
      end
      local decoded, rows = pcall(nvim.json.decode, result.stdout ~= "" and result.stdout or "[]")
      if not decoded or type(rows) ~= "table" then
        callback(nil, failure("corrupt"))
        return
      end
      callback(rows)
    end)
  )
  if not started or process == nil then
    callback(nil, failure("unavailable"))
  end
end

---@alias louiselm.routing.TrialCallback fun(result:table?, error?:louiselm.session.RecordingError)

local function trial_write(self, query, callback)
  local sql = write_header()
  table.insert(sql, 1, ".output /dev/null")
  sql[#sql + 1] = ".output stdout"
  sql[#sql + 1] = query
  sql[#sql + 1] = "COMMIT;"
  nvim.schedule(function()
    transaction(self, sql, true, function(rows, err)
      if not rows then
        callback(nil, err)
      elseif #rows ~= 1 or rows[1].arm == "conflict" then
        callback(nil, failure("conflict"))
      else
        callback(rows[1])
      end
    end)
  end)
end

---Reserve a coding task once across editors. Conflicts never choose a fresh arm.
---@param item louiselm.routing.ComparisonReservation Validated launch metadata.
---@param callback louiselm.routing.TrialCallback Main-loop assignment or storage error.
function Store:reserve_comparison(item, callback)
  trial_write(self, Comparison.assignment(item, sql_text), callback)
end

---Bind an owned attempt to its exact admitted turn. Failures fence the regular writer.
---@param id string Reserved operation.
---@param turn_id string Durable turn identity.
function Store:bind_comparison(id, turn_id)
  save_mutable(
    self,
    "UPDATE coding_trials SET turn_id="
      .. sql_text(turn_id)
      .. " WHERE id="
      .. sql_text(id)
      .. " AND turn_id IS NULL; INSERT INTO recording_guard SELECT changes()=1;"
  )
end

---Record one externally verified test verdict. An uncertain or cancelled turn cannot authorize rescue.
---@param id string Original operation key.
---@param grade "pass"|"fail" Coordinator's check result, never inferred from completion.
---@param callback louiselm.routing.TrialCallback Main-loop acknowledgment or refusal.
function Store:grade_comparison(id, grade, callback)
  if not nonempty(id) or #id > 128 or (grade ~= "pass" and grade ~= "fail") then
    nvim.schedule(function()
      callback(nil, failure("invalid"))
    end)
    return
  end
  local key, value = sql_text(id), sql_text(grade)
  trial_write(self, Comparison.schema .. [[
UPDATE coding_trials SET graded=strftime('%Y-%m-%dT%H:%M:%fZ','now'),grade=]] .. value .. [[
 WHERE id=]] .. key .. [[ AND grade IS NULL AND arm IN ('baseline','candidate')
 AND EXISTS(SELECT 1 FROM turn_events e WHERE e.turn_id=coding_trials.turn_id AND e.kind='outcome'
 AND json_extract(e.data,'$.peer_response')=1 AND (json_extract(e.data,'$.outcome')='completed'
 OR (json_extract(e.data,'$.outcome')='failed' AND ]] .. value .. [[='fail')));
SELECT id,arm,grade,task,check_id FROM coding_trials WHERE id=]] .. key .. " AND grade=" .. value .. ";", callback)
end

---Read measured costs and coverage by original task assignment, including retries.
---@param callback louiselm.routing.TrialCallback Main-loop report or sanitized storage error.
---@param prices? louiselm.routing.ComparisonPrices Validated prices for this read only.
function Store:comparison_report(callback, prices)
  read(self, "SELECT name FROM sqlite_schema WHERE type='table' AND name='coding_trials';", function(tables, err)
    if not tables then
      callback(nil, err)
      return
    end
    local report = {
      result = "no clear result",
      quota = "unknown",
      unlinked_overhead = "unknown",
      promotion = "requires operator approval",
    }
    if #tables == 0 then
      report.status = "no enrollment"
      callback(report)
      return
    end
    read_usage(self, UsageQuery.coding_report, function(rows, reason)
      if not rows then
        callback(nil, reason)
        return
      end
      for _, row in ipairs(rows) do
        for _, name in ipairs({ "attempts", "usage", "charges" }) do
          local ok, data = pcall(nvim.json.decode, row[name], { luanil = { object = true } })
          if not ok or type(data) ~= "table" then
            callback(nil, failure("corrupt"))
            return
          end
          row[name] = data
        end
        Comparison.price_arm(row, prices)
        report[row.arm] = row
      end
      if not report.baseline or not report.candidate then
        callback(nil, failure("corrupt"))
        return
      end
      local baseline, candidate = report.baseline.cost_per_accepted_task, report.candidate.cost_per_accepted_task
      if
        report.baseline.tasks == 20
        and report.candidate.tasks == 20
        and baseline
        and candidate
        and report.baseline.cost_basis == report.candidate.cost_basis
        and baseline.currency == candidate.currency
        -- Different summation orders can differ below the precision of the JSON report.
        and nvim.json.encode(baseline.amount) ~= nvim.json.encode(candidate.amount)
      then
        local kind = report.baseline.cost_basis == "computed" and "estimated" or "observed API"
        report.result = "lower "
          .. kind
          .. " cost per accepted task on "
          .. (baseline.amount < candidate.amount and "baseline" or "candidate")
      end
      callback(report)
    end)
  end)
end

---Record the first withdrawal atomically. Invalid requests and failed writes
---return a sanitized error and are never queued for automatic retry.
---@param batch_id string Confirmed import identity.
---@param audit louiselm.session.ImportWithdrawal
---@param callback louiselm.session.ImportWithdrawalCallback Scheduled once.
function Store:withdraw_import(batch_id, audit, callback)
  if type(callback) ~= "function" then
    error("import withdrawal requires a callback")
  end
  if
    not valid_digest(batch_id)
    or type(audit) ~= "table"
    or nvim.tbl_count(audit) ~= 3
    or not Validation.import_string(audit.actor, 256)
    or not Validation.import_string(audit.reference, 512)
    or not Validation.timestamp_key(audit.withdrawn_at)
  then
    nvim.schedule(function()
      callback(nil, { code = "invalid", message = "Invalid import batch or withdrawal audit" })
    end)
    return
  end
  local id = sql_text(batch_id)
  local sql = write_header()
  table.insert(sql, 1, ".output /dev/null")
  sql[#sql + 1] = "CREATE TEMP TABLE withdrawal_guard(ok INTEGER CONSTRAINT known_import_batch CHECK(ok=1));"
  sql[#sql + 1] = "INSERT INTO withdrawal_guard SELECT EXISTS(SELECT 1 FROM import_batches WHERE id=" .. id .. ");"
  sql[#sql + 1] = "INSERT INTO import_withdrawals(batch_id,actor,withdrawn_at,reference) VALUES("
    .. table.concat({ id, sql_text(audit.actor), sql_text(audit.withdrawn_at), sql_text(audit.reference) }, ",")
    .. ") ON CONFLICT(batch_id) DO NOTHING;"
  sql[#sql + 1] = ".output stdout"
  sql[#sql + 1] = "SELECT batch_id,actor,withdrawn_at,reference FROM import_withdrawals WHERE batch_id=" .. id .. ";"
  sql[#sql + 1] = "COMMIT;"
  nvim.schedule(function()
    transaction(self, sql, false, function(rows, err)
      if not rows then
        callback(nil, err)
      elseif #rows ~= 1 then
        callback(nil, failure("corrupt"))
      else
        callback(rows[1])
      end
    end)
  end)
end

local function run_import(self, report, sql, entries, batch_id, transition_entries, callback)
  transaction(self, sql, true, function(decisions, err)
    if not decisions then
      callback(nil, err)
      return
    end
    local applied = {
      batch_id = batch_id,
      digest = report.digest,
      counts = { admitted = 0, existing = 0, excluded = report.counts.exclusions },
      exclusions = nvim.deepcopy(report.exclusions),
    }
    local by_key = {}
    for _, entry in ipairs(entries) do
      by_key[entry.key] = entry
    end
    local seen = 0
    for _, decision in ipairs(decisions) do
      local entry = by_key[decision.key]
      local transition = transition_entries[decision.key]
      if not entry and not transition then
        callback(nil, failure("corrupt"))
        return
      end
      if entry then
        seen = seen + 1
        by_key[decision.key] = nil
      end
      if entry and (decision.decision == "admitted" or decision.decision == "existing") then
        applied.counts[decision.decision] = applied.counts[decision.decision] + 1
      else
        applied.counts.excluded = applied.counts.excluded + 1
        if #applied.exclusions < 256 then
          applied.exclusions[#applied.exclusions + 1] = {
            source = entry and entry.candidate.evidence.dispatch.source or transition.source,
            reason = decision.decision,
            evidence = entry and entry.candidate.evidence.dispatch or transition,
          }
        end
      end
    end
    if seen ~= #entries then
      callback(nil, failure("corrupt"))
      return
    end
    callback(applied)
  end)
end

-- Bounded previews can contain thousands of normalized facts. Yield while
-- encoding them so preparing the transaction cannot monopolize Neovim.
local function write_import(self, report, declaration, callback, retry, cancelled, begin_write)
  local worker = coroutine.create(function()
    return ImportSQL.build(report, declaration, sql_text, json, record_sql, write_header)
  end)
  local function step()
    if cancelled() then
      return
    end
    local ok, sql, entries, batch_id, transitions = coroutine.resume(worker)
    if not ok then
      callback(nil, failure("invalid"))
    elseif coroutine.status(worker) ~= "dead" then
      nvim.schedule(step)
    elseif not sql then
      callback(nil, failure("invalid"))
    elseif self.busy or #self.queue > 0 then
      retry()
    else
      require("louiselm.session.usage_import").preview(report.selection, function(current, err)
        if cancelled() then
          return
        elseif not current then
          callback(nil, err)
        elseif current.digest ~= declaration.digest then
          callback(nil, { code = "changed", message = "Import evidence or selection changed since confirmation" })
        elseif self.busy or #self.queue > 0 then
          retry()
        else
          begin_write()
          run_import(self, report, sql, entries, batch_id, transitions, callback)
        end
      end)
    end
  end
  step()
end

---Revalidate a frozen preview and atomically apply its confirmed attribution.
---Callbacks are scheduled; a failed transaction is never queued for implicit retry.
---@param selection louiselm.session.ImportSelection
---@param declaration louiselm.session.ImportDeclaration
---@param callback louiselm.session.ImportApplyCallback
---@return fun() cancel Cancels before the write starts; an accepted write finishes and reports its result.
function Store:apply_import(selection, declaration, callback)
  if type(callback) ~= "function" then
    error("import apply requires a callback")
  end
  local cancelled, writing = false, false
  local cancel_preview
  local confirmed = valid_declaration(declaration) and nvim.deepcopy(declaration) or nil
  if not confirmed then
    nvim.schedule(function()
      if not cancelled then
        callback(nil, { code = "invalid", message = "Invalid import declaration" })
      end
    end)
  else
    local function revalidate(input)
      cancel_preview = require("louiselm.session.usage_import").preview(input, function(report, err)
        if cancelled then
          return
        end
        if not report then
          callback(nil, err)
        elseif report.digest ~= confirmed.digest then
          callback(nil, { code = "changed", message = "Import evidence or selection changed since confirmation" })
        elseif not matches_bindings(report.selection, confirmed) then
          callback(nil, { code = "invalid", message = "Import declaration does not match the reviewed attribution" })
        elseif self.busy or #self.queue > 0 then
          -- A local dispatch may still be queued. Acknowledge it first, then
          -- re-read the reviewed evidence after the asynchronous barrier.
          self:flush(function(flush_error)
            if not cancelled then
              if flush_error then
                callback(nil, flush_error)
              else
                revalidate(report.selection)
              end
            end
          end)
        else
          write_import(self, report, confirmed, callback, function()
            revalidate(report.selection)
          end, function()
            return cancelled
          end, function()
            writing = true
          end)
        end
      end)
    end
    revalidate(selection)
  end
  return function()
    if not writing then
      cancelled = true
      if cancel_preview then
        cancel_preview()
      end
    end
  end
end

return M
