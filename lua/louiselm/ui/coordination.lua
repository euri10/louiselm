local Session = require("louiselm.session")
---@diagnostic disable-next-line: undefined-global -- Neovim owns the Chat buffers.
local nvim = vim
local M = {}

---@class louiselm.ui.CoordinatorProof
---@field identity string Resolved Agent and ACP ID.
---@field session louiselm.session.Session Original live Session for this request.
---@field valid fun(): boolean Live, non-revivable evidence for that origin.

---@class louiselm.ui.Appointment
---@field coordinator string Stable Agent/ACP identity.
---@field subject string Exact coordinator incarnation.
---@field issue string
---@field scope string
---@field turn? string Last launch, handback or coordinated admission.

local function identity(owner, session)
  if not session or owner.api:get_session(session.state.id) ~= session then
    return
  end
  if session.acp_session_id and session.option_observer_id then
    local actor, _, live = Session.identity(session.acp_session_id)
    if live == session then
      return actor
    end
  end
end

---Match a declared ACP ID across all registries, then pin this owner's ordinary Session.
---An editor client can impersonate a caller. The ID never authorizes a launch.
---@param owner louiselm.ui.SessionControl
---@param id string
---@return louiselm.ui.CoordinatorProof? proof
---@return string? error_message Unknown, ambiguous or foreign Session.
function M.declared(owner, id)
  local actor, err, session = Session.identity(id)
  if not session or not actor then
    return nil, err
  end
  if owner.api:get_session(session.state.id) ~= session then
    return nil, "coordinator belongs to a different Session owner"
  end
  if not session.option_observer_id then
    return nil, "ordinary coordinator required"
  end
  local subject = session.option_observer_id
  return {
    session = session,
    identity = actor,
    valid = function()
      return not owner.disposed and session.option_observer_id == subject and identity(owner, session) == actor
    end,
  }
end

---Bind a verified launch or a separate operator assignment to this incarnation.
---@param owner louiselm.ui.SessionControl
---@param coordinator? louiselm.session.Session
---@param issue? string
---@param scope? string
---@param turn? string
---@return louiselm.ui.Appointment? appointment Absent on invalid identity or assignment.
function M.appoint(owner, coordinator, issue, scope, turn)
  local actor = identity(owner, coordinator)
  if
    actor
    and coordinator
    and type(issue) == "string"
    and #issue <= 128
    and issue:find("%S")
    and not issue:find("[%z\r\n]")
    and type(scope) == "string"
    and #scope <= 65536
    and scope:find("%S")
    and not scope:find("%z")
  then
    return { coordinator = actor, subject = coordinator.option_observer_id, issue = issue, scope = scope, turn = turn }
  end
end

---Resolve an exact incarnation, independent of the current local number.
---@param owner louiselm.ui.SessionControl
---@param subject string Original registration's Session observation identity.
---@return louiselm.session.Session? session Missing or ambiguous bindings fail closed.
function M.resolve(owner, subject)
  local match
  for _, id in ipairs(owner.api:list_sessions()) do
    local session = owner.api:get_session(id)
    if session and session.option_observer_id == subject then
      if match or session.state.id ~= id then
        return
      end
      match = session
    end
  end
  return match
end

local function parent(owner, appointment)
  local session = M.resolve(owner, appointment.subject)
  if identity(owner, session) == appointment.coordinator then
    return session
  end
end

---Apply a dedicated editor command. Transfer keeps the original issue and scope.
---@param owner louiselm.ui.SessionControl
---@param args string[] Launch key, action, then the action-specific arguments.
---@return boolean? applied
---@return string? error_message Invalid syntax, stale participant or unavailable appointment.
function M.command(owner, args)
  local target, action = args[1], args[2]
  if #args == 2 and (action == "revoke" or action == "handback") then
    return owner:coordinate(target, action)
  end
  local launch = owner.operations[target]
  local current = launch and launch.appointment
  if action == "rescope" and #args >= 4 then
    if not current then
      return nil, "appointment required"
    end
    return owner:coordinate(target, action, parent(owner, current), args[3], table.concat(args, " ", 4))
  end
  if (action == "appoint" and #args >= 5) or (action == "transfer" and #args == 3) then
    local proof, err = M.declared(owner, args[3])
    if not proof then
      return nil, err
    end
    if action == "appoint" then
      return owner:coordinate(target, action, proof.session, args[4], table.concat(args, " ", 5))
    end
    if not current then
      return nil, "appointment required"
    end
    return owner:coordinate(target, action, proof.session, current.issue, current.scope)
  end
  return nil,
    "expected launch ID then appoint ACP_ID ISSUE SCOPE, transfer ACP_ID, rescope ISSUE SCOPE, revoke or handback"
end

---Recheck the original sender without consulting a later inbound request.
---@param owner louiselm.ui.SessionControl
---@param op louiselm.ui.SessionControlOperation
---@return boolean valid False on loss, revocation or coordinator replacement.
function M.verified(owner, op)
  return not owner.disposed
    and op.proof ~= nil
    and op.appointment ~= nil
    and op.proof.valid() == true
    and parent(owner, op.appointment) == op.proof.session
end

local function input(child)
  local revision
  for view, chat in pairs(child.chat_views or {}) do
    if
      chat.disposed
      or view.closing
      or view.resuming
      or view.replay_active
      or view.session ~= child
      or not nvim.api.nvim_buf_is_loaded(view.renderer.buffer)
      or revision
    then
      return nil, "ambiguous or unavailable Chat"
    end
    if view.pending_admission then
      return nil, "pending admission"
    end
    if #view.draft.contexts > 0 or view.draft.pending_skill then
      return nil, "staged context"
    end
    if view.renderer:prompt_text() ~= "" then
      return nil, "draft"
    end
    revision = view.input_revision
  end
  if not revision then
    return nil, "missing Chat"
  end
  return revision
end

-- Re-read the same criteria in the final synchronous transport veto. During
-- that check only our own exact turn may account for the busy state.
local function eligible(child, appointment, turn)
  local state = child.state
  if state.source ~= "new" then
    return nil, "reloaded Session"
  end
  if state.auto_mode == "auto" then
    return nil, "automatic option selection"
  end
  if child.permission_active or #child.permission_queue > 0 or #child.interactions > 0 then
    return nil, "pending decision"
  end
  local q = child:queue_inspect()
  if q.uncertain or q.uncertain_proposal then
    return nil, "uncertain queue"
  end
  if q.paused or q.recovery_review then
    return nil, "paused queue"
  end
  if q.replacement then
    return nil, "replacement"
  end
  if q.pending or q.active or #q.entries > 0 or q.disposed then
    return nil, "queued work"
  end
  if child.agent_running or state.activity then
    return nil, "active work"
  end
  if turn then
    if
      state.status ~= "prompting"
      or state.turn_id ~= turn
      or not child.admission
      or child.admission.id ~= turn
      or child.admission.settled
    then
      return nil, "admission changed"
    end
  else
    if state.turn_id ~= appointment.turn then
      return nil, "handback required"
    end
    if state.status ~= "ready" or not state.turn_id or (child.admission and not child.admission.settled) then
      return nil, "active work"
    end
  end
  local revision, err = input(child)
  if not revision then
    return nil, err
  end
  return {
    input = revision,
    queue = q.revision,
    options = nvim.deepcopy(state.config_options),
    policy = child.permission_policy.name,
    embedded = state.embedded_context,
  }
end

---Describe availability without creating a proposal or changing the relationship.
---@param owner louiselm.ui.SessionControl
---@param launch louiselm.ui.SessionControlOperation
---@param child louiselm.session.Session
---@return table coordination
---@return table? evidence
---@return louiselm.session.Session? coordinator
function M.inspect(owner, launch, child)
  local a = launch.appointment
  local result = { proposal = launch.outstanding }
  if not a then
    result.blocker = "appointment required"
  else
    local coordinator = parent(owner, a)
    if not coordinator or coordinator == child then
      result.blocker = "coordinator unavailable"
    else
      result.coordinator, result.issue = a.coordinator, a.issue
      local evidence, err = eligible(child, a)
      if not launch.terminal then
        err = "launch active"
      end
      if not err and evidence then
        result.revision = nvim.fn.sha256(table.concat({
          launch.subject,
          launch.generation or 0,
          child.state.turn_id,
          child.history.revision,
          evidence.queue,
          evidence.input,
        }, "/"))
      end
      result.blocker = err or (result.proposal and "proposal outstanding" or nil)
      return result, evidence, coordinator
    end
  end
  return result
end

---Check the exact reviewed state before approval and just before transport.
---@param owner louiselm.ui.SessionControl
---@param launch louiselm.ui.SessionControlOperation
---@param op louiselm.ui.SessionControlOperation
---@param child? louiselm.session.Session
---@param turn? string
---@return string? blocker
function M.check(owner, launch, op, child, turn)
  if not child or owner.disposed then
    return "child unavailable"
  end
  if launch.outstanding ~= op.request.id or launch.appointment ~= op.appointment or not op.appointment then
    return "appointment changed"
  end
  if not M.verified(owner, op) then
    return "verification lost"
  end
  if op.conflict then
    return op.conflict
  end
  local evidence, err = eligible(child, op.appointment, turn)
  if err then
    return err
  end
  if not nvim.deep_equal(evidence, op.evidence) then
    return "reviewed state changed"
  end
  if turn then
    if child.state.current_turn ~= op.previous_count + 1 then
      return "turn changed"
    end
  elseif M.inspect(owner, launch, child).revision ~= op.request.if_revision then
    return "stale revision"
  end
end

-- Encode each untrusted value as one JSON literal. A multiline instruction
-- cannot introduce another control or impersonate the permission summary.
local function label(session)
  return session.id .. "  " .. nvim.json.encode(session.name) .. "  " .. nvim.json.encode(session.identity)
end

local function present(lines, title, decide, done)
  local prompt = require("louiselm.ui.decision_prompt").new()
  local opened, failure = prompt:inspect(lines, title, function() end)
  if not opened or not prompt.buffer then
    prompt:dispose()
    return nil, failure or "review unavailable"
  end
  local function bind(key, action)
    nvim.keymap.set("n", key, function()
      if not prompt:contains_current() then
        return
      end
      if not nvim.deep_equal(lines, nvim.api.nvim_buf_get_lines(prompt.buffer, 0, -1, false)) then
        prompt:dispose()
        done("review contents changed")
        return
      end
      local applied, reason = decide(action)
      prompt:dispose()
      done(not applied and reason or nil)
    end, { buffer = prompt.buffer, silent = true, nowait = true })
  end
  bind("A", "approve_once")
  bind("R", "reject")
  return prompt
end

---Display the exact assignment only when requested in the owning editor.
---@param owner louiselm.ui.SessionControl
---@param id? string Operation key or oldest pending assignment.
---@param done fun(error_message?: string) Receives any decision failure.
---@return louiselm.ui.DecisionPrompt? prompt Caller disposes the review on retirement.
---@return string? error_message No pending assignment or presentation failure.
function M.present_assignment(owner, id, done)
  local review, err = owner:review_assignment(id)
  if not review then
    return nil, err
  end
  local encode = nvim.json.encode
  -- The manifest expands one set of launch settings and context for every row.
  local shared = review.requests[1]
  local lines = {
    "Coordinator  " .. encode(review.coordinator),
    "Approve all listed initial instructions once. Agent permissions stay unchanged.",
    "[A] Approve and launch    [R] Reject    [q] Leave pending",
    "",
    "Agent  " .. encode(shared.agent) .. "  Directory  " .. encode(shared.cwd),
    "Requested options  " .. encode(shared.options or {}),
    "Timeout (ms)  " .. encode(shared.timeout_ms == nil and 300000 or shared.timeout_ms),
  }
  if shared.task_phase then
    lines[#lines + 1] = "Task phase  "
      .. shared.task_phase
      .. "  Defaults unless overridden  "
      .. encode(review.defaults or {})
  end
  if shared.parent_turn_id then
    lines[#lines + 1] = "Parent turn  " .. encode(shared.parent_turn_id)
  end
  for index, request in ipairs(review.requests) do
    local assignment = request.coordination
    if not assignment then
      return nil, "assignment changed"
    end
    nvim.list_extend(lines, {
      "",
      ("Worker %d of %d  %s"):format(index, #review.requests, encode(request.name or request.id)),
      "Operation  " .. encode(request.id) .. "  Issue  " .. encode(assignment.issue),
      "Permitted work  " .. encode(assignment.scope),
      "Exact instruction  " .. encode(request.prompt),
    })
    if request.comparison then
      lines[#lines + 1] = "Coding comparison request  " .. encode(request.comparison)
    end
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "Context for every worker  " .. #(shared.context or {})
  for _, item in ipairs(shared.context or {}) do
    lines[#lines + 1] = encode(item.name) .. "  " .. encode(item.text)
  end
  return present(lines, "Review assignment", review.decide, done)
end

---Show a dedicated read-only review in the owning editor.
---The caller owns the returned prompt. Closing it leaves the proposal pending.
---@param owner louiselm.ui.SessionControl
---@param id string Exact action key.
---@param done fun(error_message?: string) Called after an explicit decision attempt.
---@return louiselm.ui.DecisionPrompt? prompt
---@return string? error_message Stale or unavailable review.
function M.present(owner, id, done)
  local review, err = owner:review(id)
  if not review then
    return nil, err
  end
  local encode = nvim.json.encode
  local lines = {
    "Proposal  " .. encode(id),
    "Coordinator  " .. label(review.coordinator),
    "Child  " .. label(review.child),
    "Issue  " .. encode(review.issue),
    "Previous turn  " .. review.previous_count .. "  " .. encode(review.previous_turn),
    "Request age at opening  " .. review.age_ms .. " ms",
    "",
    "Permitted work  " .. encode(review.scope),
    "Reject wider work and change the assignment separately.",
    "",
    "LouiseLM permission policy  " .. encode(review.permissions.policy),
    "Agent options  " .. encode(review.permissions.advertised),
    "Unadvertised upstream permissions are unknown. This decision changes no settings.",
    "",
    "Attached context  " .. #review.context,
  }
  for _, item in ipairs(review.context) do
    lines[#lines + 1] = encode(item.name) .. "  " .. encode(item.text)
  end
  lines[#lines + 1] = "Exact instruction  " .. encode(review.prompt)
  lines[#lines + 1] = "[A] Approve once and send now    [R] Reject    [q] Leave pending"
  return present(lines, "Review follow-up", review.decide, done)
end

return M
