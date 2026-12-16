---Turn-scoped bridge to the maintained adapter's local read_file consumer.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local M = { key = "io.github.euri10.louiselm.bulkRead" }

---@class louiselm.session.ReaderPolicy
---@field enabled boolean
---@field paths string[]
---@field min_bytes integer
---@field requests integer
---@field workload string
---@field policy_revision string
---@field candidate louiselm.routing.ComparisonRoute
---@field limits louiselm.session.SelectedContentLimits

---@class louiselm.session.ReadTurn
---@field policy louiselm.session.ReaderPolicy
---@field id string
---@field worker? louiselm.routing.Reader
---@field attempts integer
---@field failed table<string,boolean> Turn-local digests only.

---@class louiselm.session.ReaderOutcome
---@field parent_turn_id string
---@field helper_turn_id? string
---@field attempts integer Jobs started, including interrupted jobs.
---@field status "running"|"completed"|"fallback"|"cancelled"
---@field reason? string
---@field usage? louiselm.session.TurnUsage
---@field duration_ms? integer

---Only dedicated, unmanaged main Sessions on the advertised v1 contract qualify.
---@param session louiselm.session.Session
---@return boolean supported
function M.supported(session)
  local meta = session.client and session.client.agent_capabilities._meta
  local cap = type(meta) == "table" and meta[M.key] or nil
  return type(cap) == "table"
    and cap.version == 1
    and not session.owner_run
    and not session.shared_member
    and not session.options.selected_content
    and not session.options.broker_session_id
    and not session.options.launch_request
end

---Bind this adapter prompt to a fresh parent admission. No route is accepted over ACP.
---@param session louiselm.session.Session
---@return table? meta Absent for ordinary prompts.
function M.begin(session)
  local policy = session.reader_policy
  if
    not policy
    or not policy.enabled
    or not M.supported(session)
    or (session.admission and session.admission.decision.parent_turn_id)
  then
    return nil
  end
  local id = session.state.turn_id
  if not id then
    return nil
  end
  session.read_turn = { id = id, policy = nvim.deepcopy(policy), attempts = 0, failed = {} }
  return { [M.key] = { version = 1, turnId = id, paths = policy.paths, minBytes = policy.min_bytes } }
end

local function outcome(session, turn, status, reason, result)
  local worker = turn.worker
  local helper = worker and worker.session and worker.session.state
  session.state.reader_outcome = {
    parent_turn_id = turn.id,
    helper_turn_id = helper and helper.turn_id,
    attempts = turn.attempts,
    status = status,
    reason = reason,
    usage = result and result.usage or (helper and helper.usage),
    duration_ms = worker and math.floor((nvim.uv.hrtime() - worker.started_ns) / 1000000) or nil,
  }
end

---Retire transport authority before cancelling its owned job.
---@param session louiselm.session.Session
function M.stop(session)
  local turn = session.read_turn
  session.read_turn = nil
  if turn and turn.worker then
    outcome(session, turn, "cancelled", "cancelled")
    local ok, err = turn.worker:dispose()
    if not ok then
      session.disposal_local_failure = err or "reader disposal failed"
    end
  end
end

local function valid(value, limit)
  return type(value) == "string" and #value <= limit and value:find("%S") and not value:find("%z")
end

local fields = { sessionId = true, turnId = true, path = true, question = true, content = true }
local instructions = { ["agents.md"] = true, ["skill.md"] = true, ["claude.md"] = true, ["gemini.md"] = true }

local function selected(session, turn, p)
  if
    type(p) ~= "table"
    or p.sessionId ~= session.acp_session_id
    or p.turnId ~= turn.id
    or session.state.turn_id ~= turn.id
    or not valid(p.path, 512)
    or not valid(p.question, 4096)
    or not valid(p.content, 131072)
    or p.content:find("\r", 1, true)
    or #p.content < turn.policy.min_bytes
    or not nvim.tbl_contains(turn.policy.paths, p.path)
    or instructions[(p.path:match("[^/]+$") or ""):lower()]
  then
    return false
  end
  for k in pairs(p) do
    if not fields[k] then
      return false
    end
  end
  return true
end

---Answer one authenticated parent request using only editor-owned routing authority.
---@param session louiselm.session.Session
---@param p unknown
---@param reply fun(result:table)
function M.request(session, p, reply)
  local turn = session.read_turn
  if not turn or not M.supported(session) or not selected(session, turn, p) or session.state.turn_options_changed then
    return reply({ reason = "ineligible" })
  end
  if turn.worker then
    return reply({ reason = "busy" })
  end
  -- Length-delimited to keep distinct source/question boundaries unambiguous.
  local key = nvim.fn.sha256(#p.path .. ":" .. p.path .. #p.question .. ":" .. p.question .. p.content)
  local function fallback(reason)
    outcome(session, turn, "fallback", reason)
    turn.worker = nil
    reply({ reason = reason })
  end
  if turn.failed[key] then
    return fallback("already_failed")
  end
  if turn.attempts >= turn.policy.requests then
    return fallback("request_limit")
  end
  local identity = session.state.turn_identity
  if not identity or not identity.model then
    return fallback("unknown_route")
  end
  local baseline = nvim.deepcopy(identity)
  for _, opt in ipairs(session.state.config_options) do
    if opt.category == "model" then
      baseline.model_option_id = opt.id
    end
  end
  local policy = turn.policy
  local scope = {
    workload = { kind = "reader", id = policy.workload },
    policy_revision = policy.policy_revision,
    baseline = baseline,
    candidate = policy.candidate,
  }
  local source = {
    id = "read",
    path = p.path,
    first_line = 1,
    lines = nvim.split(p.content, "\n", { plain = true }),
    provenance = "sha256:" .. nvim.fn.sha256(p.content),
  }
  if #source.lines >= 200 then
    return reply({ reason = "ineligible" })
  end
  if #p.content > policy.limits.input_bytes then
    return fallback("input_limit")
  end
  local job = {
    scope = scope,
    question = p.question,
    sources = { source },
    limits = policy.limits,
    parent_turn_id = turn.id,
    parent_allowance_ms = policy.limits.timeout_ms,
  }
  local worker, err = require("louiselm.routing.reader").start(session.owner, job, function(result, failure)
    if session.read_turn ~= turn then
      return
    end
    if not result or #result.references == 0 or #result.missing_context > 0 or not result.answer:find("%S") then
      turn.failed[key] = true
      return fallback(failure and failure.code or "missing_evidence")
    end
    local references = {}
    for _, ref in ipairs(result.references) do
      references[#references + 1] = { first = ref.first_line, last = ref.last_line }
    end
    outcome(session, turn, "completed", nil, result)
    turn.worker = nil
    reply({ answer = result.answer, references = references })
  end, true)
  if not worker then
    return fallback(err and err.code or "invalid_job")
  end
  turn.worker = worker
  turn.attempts = turn.attempts + 1
  outcome(session, turn, "running")
end

return M
