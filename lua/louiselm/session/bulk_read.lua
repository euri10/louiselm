---Turn-scoped bridge to the maintained adapter's local read_file consumer.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local Reader = require("louiselm.agent.reader")
local VERSION = 4
local M = { key = "io.github.euri10.louiselm.bulkRead" }

---@class louiselm.session.ReadTurn
---@field policy louiselm.session.ReaderPolicy
---@field id string
---@field disabled? boolean Retired for the remainder of this prompt.
---@field worker? louiselm.routing.Reader
---@field attempts integer
---@field sequence integer Parent-local recording order.
---@field started table<string,boolean> Spent job IDs, bounded by the turn cap.
---@field job_id? string Current bridge request.
---@field failed table<string,boolean> Turn-local digests only.
---@field answered? string Digest awaiting the adapter's source recheck.

---Only dedicated, unmanaged main Sessions on the advertised v1 contract qualify.
---@param session louiselm.session.Session
---@return boolean supported
function M.supported(session)
  local caps = session.client and session.client.agent_capabilities
  local meta = caps and caps._meta
  local cap = type(meta) == "table" and meta[M.key] or nil
  return type(cap) == "table"
    and cap.version == VERSION
    and not session.owner_run
    and not session.shared_member
    and not session.options.selected_content
    and not session.options.broker_session_id
    and not session.options.launch_request
end

---Project only the public status, never sources, options or questions.
---@param session louiselm.session.Session
---@return louiselm.session.ReaderState? state
function M.inspect(session)
  local policy = session.reader_policy
  if not policy then
    return nil
  end
  local route = policy.candidate
  return {
    enabled = policy.enabled,
    runtime = M.supported(session) and "verified" or "unsupported",
    agent = route.agent,
    provider = route.provider,
    model = route.model,
    scope = { files = #policy.paths, directories = #policy.directories, exclusions = #policy.exclude },
    min_bytes = policy.min_bytes,
    requests = policy.requests,
    limits = nvim.deepcopy(policy.limits),
    outcome = nvim.deepcopy(session.state.reader_outcome),
  }
end

local function publish(session)
  local data = M.inspect(session)
  if data and session.state.status ~= "disposed" then
    session.emitter:emit({ type = "reader_changed", session_id = session.state.id, data = data })
  end
end

local function dispose_worker(session, worker)
  local ok, err = worker:dispose()
  if not ok then
    session.disposal_local_failure = err or "reader disposal failed"
  end
end

---Change Session-local authority. Reject invalid or unsupported enablement.
---@param session louiselm.session.Session
---@param enabled boolean
---@return boolean accepted
---@return string? error_message
function M.set(session, enabled)
  if session.state.status == "disposed" then
    return false, "Session disposed"
  end
  if type(enabled) ~= "boolean" then
    return false, "reader selection must be a boolean"
  end
  local policy = session.reader_policy
  if not policy then
    return false, "this Agent has no reader route"
  end
  if enabled and not M.supported(session) then
    return false, "reader unsupported by this Session"
  end
  if policy.enabled == enabled then
    return true
  end
  policy.enabled = enabled
  if not enabled then
    local turn = session.read_turn
    if turn then
      turn.disabled = true
      if turn.worker then
        -- Disposal settles the pending read and publishes the change once.
        dispose_worker(session, turn.worker)
        return true
      end
    elseif session.admission and not session.admission.settled then
      -- Off then on during admission must not revive this submission.
      session.admission.reader_disabled = true
    end
  end
  publish(session)
  return true
end

---Resolve only validated local intent. Every supplied selector must agree.
---@param policy louiselm.session.ReaderPolicy?
---@param metadata louiselm.routing.SubmissionMetadata?
---@return string? workload Nil without an explicit match on this submission.
function M.match(policy, metadata)
  if not policy or not policy.enabled or not metadata or (not metadata.workload and not metadata.skill) then
    return nil
  end
  if metadata.workload ~= nil and metadata.workload ~= policy.workload then
    return nil
  end
  if metadata.skill ~= nil and metadata.skill ~= policy.skill then
    return nil
  end
  return policy.workload
end

-- Usage and cost belong only to the helper's turn. A later source rejection
-- changes the disposition of that job without creating another charge.
local function record(session, turn, decision)
  turn.sequence = turn.sequence + 1
  local policy, worker = turn.policy, turn.worker
  session.state.recording_pending = true
  session.owner.recording:append({
    kind = "reader",
    turn_id = turn.id,
    sequence = turn.sequence,
    observed_at = tostring(os.date("!%Y-%m-%dT%H:%M:%SZ")),
    data = {
      job_id = decision.job_id,
      helper_turn_id = decision.helper_turn_id,
      status = decision.status,
      reason = decision.reason,
      duration_ms = decision.duration_ms,
      attempts = decision.attempts,
      workload = policy.workload,
      policy_revision = policy.policy_revision,
      report_id = worker and worker.report_id,
      revision = worker and worker.revision,
      candidate = policy.candidate,
      limits = policy.limits,
      requests = policy.requests,
      min_bytes = policy.min_bytes,
    },
  })
end

---Bind this adapter prompt to a fresh parent admission. No route is accepted over ACP.
---@param session louiselm.session.Session
---@return table? meta Absent for ordinary prompts.
function M.begin(session)
  local policy, admission = session.reader_policy, session.admission
  if
    not policy
    or not policy.enabled
    or not M.supported(session)
    or not admission
    or admission.reader_disabled
    or admission.id ~= session.state.turn_id
    or admission.decision.parent_turn_id
  then
    return nil
  end
  local id = admission.id
  local turn = { id = id, policy = nvim.deepcopy(policy), attempts = 0, sequence = 0, failed = {}, started = {} }
  if admission.reader_workload ~= policy.workload or session.state.turn_options_changed then
    session.state.reader_outcome = {
      parent_turn_id = id,
      attempts = 0,
      status = "direct",
      reason = session.state.turn_options_changed and "options_changed" or "workload_unmatched",
    }
    record(session, turn, session.state.reader_outcome)
    return nil
  end
  session.read_turn = turn
  return {
    [M.key] = {
      version = VERSION,
      turnId = id,
      paths = policy.paths,
      directories = policy.directories,
      exclude = policy.exclude,
      minBytes = policy.min_bytes,
    },
  }
end

local function outcome(session, turn, status, reason, result)
  local worker = turn.worker
  local helper = worker and worker.session and worker.session.state
  session.state.reader_outcome = {
    parent_turn_id = turn.id,
    job_id = status ~= "direct" and turn.job_id or nil,
    helper_turn_id = helper and helper.turn_id,
    attempts = turn.attempts,
    status = status,
    reason = reason,
    usage = result and result.usage or (helper and helper.usage),
    duration_ms = worker and math.floor((nvim.uv.hrtime() - worker.started_ns) / 1000000) or nil,
  }
  record(session, turn, session.state.reader_outcome)
end

---Invalidate the comparison even during helper startup. Keep the parent
---request alive so disposal can reply with the direct-read fallback.
---@param session louiselm.session.Session
function M.options_changed(session)
  local turn = session.read_turn
  if not turn then
    return
  end
  if turn.worker then
    dispose_worker(session, turn.worker)
  elseif not session.state.reader_outcome then
    outcome(session, turn, "direct", "options_changed")
    publish(session)
  end
end

---Retire transport authority before cancelling its owned job.
---@param session louiselm.session.Session
function M.stop(session)
  local turn = session.read_turn
  session.read_turn = nil
  if turn and turn.worker then
    outcome(session, turn, "cancelled", "cancelled")
    dispose_worker(session, turn.worker)
    publish(session)
  end
end

local function valid(value, limit)
  return type(value) == "string" and #value <= limit and value:find("%S") and not value:find("%z")
end

local fields =
  { sessionId = true, turnId = true, jobId = true, path = true, question = true, content = true, wholeFile = true }

local function selected(session, turn, p)
  if
    type(p) ~= "table"
    or p.sessionId ~= session.acp_session_id
    or p.turnId ~= turn.id
    or type(p.jobId) ~= "string"
    or #p.jobId ~= 32
    or not p.jobId:match("^[0-9a-f]+$")
    or session.state.turn_id ~= turn.id
    or not valid(p.path, 512)
    or not valid(p.question, 4096)
    or type(p.wholeFile) ~= "boolean"
    or not valid(p.content, 131072)
    or p.content:find("\r", 1, true)
    or #p.content < turn.policy.min_bytes
    or not Reader.allowed(turn.policy, p.path)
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
  if turn.disabled then
    return reply({ reason = "disabled" })
  end
  if turn.worker then
    return reply({ reason = "busy" })
  end
  if turn.started[p.jobId] then
    return reply({ reason = "duplicate_job" })
  end
  local lines = nvim.split(p.content, "\n", { plain = true })
  if not p.wholeFile and (#lines >= 200 or nvim.fn.strchars(p.content) > 65536) then
    return reply({ reason = "ineligible" })
  end
  -- Length-delimited to keep distinct source/question boundaries unambiguous.
  local extent = p.wholeFile and "whole:" or "window:"
  turn.job_id = p.jobId
  local key = nvim.fn.sha256(extent .. #p.path .. ":" .. p.path .. #p.question .. ":" .. p.question .. p.content)
  local function fallback(reason)
    outcome(session, turn, "fallback", reason)
    turn.worker = nil
    publish(session)
    if session.read_turn == turn then
      reply({ reason = reason })
    end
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
    lines = lines,
    provenance = "sha256:" .. nvim.fn.sha256(p.content),
  }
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
    if session.read_turn ~= turn or session.owner.disposed then
      return
    end
    if turn.disabled then
      return fallback("disabled")
    end
    if session.state.turn_options_changed and failure and failure.code == "cancelled" then
      return fallback("options_changed")
    end
    if not result or #result.references == 0 or #result.missing_context > 0 or not result.answer:find("%S") then
      turn.failed[key] = true
      return fallback(failure and failure.code or "missing_evidence")
    end
    local references = {}
    for _, ref in ipairs(result.references) do
      references[#references + 1] = { first = ref.first_line, last = ref.last_line }
    end
    turn.answered = key
    outcome(session, turn, "completed", nil, result)
    turn.worker = nil
    publish(session)
    if session.read_turn == turn then
      reply({ answer = result.answer, references = references })
    end
  end, true)
  if not worker then
    return fallback(err and err.code or "invalid_job")
  end
  turn.worker = worker
  turn.started[p.jobId] = true
  turn.attempts = turn.attempts + 1
  outcome(session, turn, "running")
  publish(session)
end

local direct = {
  client_read = true,
  ordinary_read = true,
  read_size = true,
  unverified_path = true,
  instruction = true,
  excluded = true,
  outside_scope = true,
}

---The adapter can decline a read before delegation or reject a stale answer.
---Notifications never authorize delegation or supply free-form status text.
---@param session louiselm.session.Session
---@param output unknown
function M.report(session, output)
  local turn, last = session.read_turn, session.state.reader_outcome
  if not turn or turn.worker or turn.disabled or type(output) ~= "table" then
    return
  end
  local reason = output.reader
  if direct[reason] and output.readerJobId == nil then
    outcome(session, turn, "direct", reason)
    publish(session)
    return
  end
  if
    not turn.answered
    or not last
    or last.status ~= "completed"
    or last.parent_turn_id ~= turn.id
    or last.job_id ~= output.readerJobId
  then
    return
  end
  if reason == "answered" then
    turn.answered = nil
  elseif
    reason == "source_changed"
    or reason == "source_unavailable"
    or reason == "bridge_failed"
    or reason == "deadline"
    or reason == "invalid_answer"
  then
    turn.failed[turn.answered] = true
    turn.answered = nil
    last.status, last.reason = "fallback", reason
  else
    return
  end
  -- The adapter disposition refers back to the job, never another helper.
  record(session, turn, { job_id = last.job_id, status = last.status, reason = reason, attempts = turn.attempts })
  if reason ~= "answered" then
    publish(session)
  end
end

return M
