---@diagnostic disable-next-line: undefined-global -- Neovim owns scheduling and identities.
local nvim = vim
local Routing = require("louiselm.routing.routing")
local Validation = require("louiselm.session.validation")
local PhoneAdmissionGate = require("louiselm.phone_control.admission_gate")

---@class louiselm.session.QueueEntry
---@field id string Immutable admission identity.
---@field prompt string|table Frozen ACP content.
---@field display_text string Visible submitted text.
---@field contexts table[] Frozen presentation context.
---@field metadata? louiselm.routing.SubmissionMetadata Frozen routing correlation.
---@field phone_origin? table Original phone grant needed to check queued work.

---@class louiselm.session.QueueReplacement
---@field entry louiselm.session.QueueEntry Frozen replacement payload.
---@field target_turn_id string Exact turn targeted by cancellation.
---@field cancellation "requesting"|"requested"|"acknowledged"|"completed"|"not_sent"|"unknown" Evidence about the target turn, separate from replacement delivery.
---@field status "cancelling"|"acknowledged"|"admitting"|"dispatched"|"unsent"|"uncertain" Evidence for the replacement, never a promise of completion.
---@field turn_id? string Replacement admission identity, when known.
---@field reason? string Why the replacement is unavailable.
---@field phone_operation_id? string Phone operation whose second authority check is required.
---@field phone_authority? table Original phone grant, period and Session identities.
---@field dispatch_identity? table Payload-free action 11 identity for this replacement only.

---@class louiselm.session.QueueStop
---@field target_turn_id string Exact reviewed turn.
---@field status "requesting"|"requested"|"acknowledged"|"completed"|"failed"|"not_sent"|"unknown"|"vetoed" Cancellation evidence, not an undo claim.

---@class louiselm.session.QueueState
---@field revision integer Revision of the committed queue.
---@field pending? boolean A local admission or edit awaits acknowledgement.
---@field entries louiselm.session.QueueEntry[] Waiting entries in acceptance order.
---@field active? louiselm.session.QueueEntry Frozen instruction in admission, in flight or held before dispatch.
---@field active_status? "admitting"|"dispatched"|"not_sent"|"uncertain" Distinct local dispatch evidence for the active entry.
---@field active_turn_id? string Stable admission identity, not proof of peer receipt.
---@field replacement? louiselm.session.QueueReplacement Reserved Stop-and-send instruction, separate from ordinary waiting places.
---@field stop? louiselm.session.QueueStop Latest exact Stop and its observed outcome.
---@field paused boolean Explicit review is needed before draining.
---@field reason? string Why draining is unavailable or paused.
---@field uncertain boolean A storage or delivery outcome is unresolved.
---@field recovery_review? boolean A fenced, interrupted active turn awaits an operator decision.
---@field uncertain_proposal? { entries: louiselm.session.QueueEntry[], active?: louiselm.session.QueueEntry, active_status?: string, replacement?: louiselm.session.QueueReplacement } Proposed state whose durable write was not acknowledged.
---@field disposed? boolean Explicit Disposal fenced this queue.

---@class louiselm.session.Queue
---@field session louiselm.session.Session
---@field store louiselm.session.QueueStore
---@field id string
---@field state louiselm.session.QueueState
---@field operations { run: fun(), cancel?: fun(error_message: string) }[]
---@field busy boolean
---@field stopped boolean
---@field pause_requested boolean
---@field recovered? boolean A saved queue awaits identity and outcome reconciliation.
---@field waiting_owner? boolean Resume found another live owner. Recheck on Send.
---@field fencing? boolean The saved owner may already be this process before the write reply.
---@field checking_owner? boolean Hold admissions until the saved revision is fenced.
---@field cancel_reconciliation? fun() Cancel the pending evidence read on Disposal.
---@field detached? boolean Local work was stopped without fencing the saved queue.
---@field current_turn_id? string Active queued admission in this live Session.
---@field replacement_target? string Target reserved by a live Stop-and-send operation.
---@field replacement_turn_id? string Live replacement admission, if started.
---@field replacement_starting? boolean The replacement prompt call is reentrantly publishing its new turn.
---@field replacement_dispatched? boolean Local transport accepted the replacement prompt.
---@field replacement_cancel_requested? boolean The target's cancellation was requested by this operation.
---@field replacement_vetoed? boolean A plain Stop won before replacement dispatch.
---@field stop_target? string Exact live turn for the latest cancellation request.
---@field stop_pending? boolean A peer cancellation outcome is still outstanding.
---@field phone_gate? table Fresh phone authority for a pending replacement.
---@field phone_dispatch_identity? table Action 11 identity awaiting durable admission.
---@field phone_dispatch_done? fun(outcome: string, turn_id?: string) Replacement dispatch result.
---@field phone_queue_gate? table Current one-use permit for ordinary phone work.
---@field phone_queue_turn_id? string Exact admitted queued turn.
---@field phone_queue_starting? boolean Queue prompt is publishing its new turn.
---@field phone_queue_done? fun(sent: boolean) Complete the receiver permit request.
---@field resend_once? { id: string, revision?: integer } Only an interrupted turn needs a revision-bound override of the pause.
---@field resend_entry_id? string Interrupted entry already subject to a Resend once decision.
---@field disposal_callback? fun(error_message?: string)
---@field inspect fun(self: louiselm.session.Queue): louiselm.session.QueueState
---@field enqueue fun(self: louiselm.session.Queue, prompt: string|table, metadata: louiselm.routing.SubmissionMetadata?, display_text: string, contexts: table[], callback: fun(id: string?, error_message?: string), phone_origin?: table): boolean, string?
---@field cancel fun(self: louiselm.session.Queue, id: string, revision: integer, callback: fun(changed: boolean, error_message?: string), phone?: table): boolean, string?
---@field move fun(self: louiselm.session.Queue, id: string, position: integer, revision: integer, callback: fun(changed: boolean, error_message?: string), phone?: table): boolean, string?
---@field replace fun(self: louiselm.session.Queue, id: string, revision: integer, prompt: string|table, metadata: louiselm.routing.SubmissionMetadata?, display_text: string, contexts: table[], callback: fun(changed: boolean, error_message?: string), phone_origin?: table, phone?: table): boolean, string?
---@field continue fun(self: louiselm.session.Queue, revision: integer, callback: fun(changed: boolean, error_message?: string), phone?: table): boolean, string?
---@field resolve_active fun(self: louiselm.session.Queue, id: string, revision: integer, choice: string, callback: fun(changed: boolean, error_message?: string)): boolean, string?
---@field pause fun(self: louiselm.session.Queue, reason: string)
---@field observe fun(self: louiselm.session.Queue, event: louiselm.session.Event)
---@field reconcile fun(self: louiselm.session.Queue, snapshot: table, callback: fun())
---@field dispose fun(self: louiselm.session.Queue, callback?: fun(error_message?: string))
---@field detach fun(self: louiselm.session.Queue)
---@field entry_for_turn fun(self: louiselm.session.Queue, turn_id: string): louiselm.session.QueueEntry?
---@field stop_and_send fun(self: louiselm.session.Queue, target: string, prompt: string|table, metadata: louiselm.routing.SubmissionMetadata?, display_text: string, contexts: table[], callback: fun(id: string?, error_message?: string), cancel: (fun(): boolean, string?), phone_authority?: table): boolean, string?
---@field veto_replacement fun(self: louiselm.session.Queue, target: string): boolean
---@field target_result fun(self: louiselm.session.Queue, target: string, cancelled: boolean, failed?: boolean)
---@field replacement_authorized fun(self: louiselm.session.Queue, turn_id: string): boolean
---@field authorize_phone_replacement fun(self: louiselm.session.Queue, target: string, entry: string, operation: string, authority: table, gate: table, callback: fun(outcome: string, turn_id?: string)): boolean, string?
---@field record_stop fun(self: louiselm.session.Queue, target: string, status: string)
---@field phone_queue_authorized fun(self: louiselm.session.Queue, turn_id: string): boolean

local M = {}
local Queue = {}
Queue.__index = Queue

local function identity()
  local bytes, err = nvim.uv.random(16)
  if bytes == nil then
    return nil, "could not allocate queue identity: " .. tostring(err)
  end
  return (bytes:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end))
end

local function valid_phone_authority(value)
  if type(value) ~= "table" then
    return false
  end
  for _, name in ipairs({ "operation_id", "grant_id", "period_id", "controller_id", "subject_id" }) do
    local field = value[name]
    if type(field) ~= "string" or #field ~= 32 or field:match("^[0-9a-f]+$") == nil or field == string.rep("0", 32) then
      return false
    end
  end
  return type(value.receiver_identity) == "string"
    and #value.receiver_identity == 64
    and value.receiver_identity:match("^[0-9a-f]+$") ~= nil
    and type(value.grant_revision) == "number"
    and value.grant_revision > 0
    and value.grant_revision <= 9007199254740991
    and value.grant_revision % 1 == 0
end

local function valid_phone_action(value, action)
  if type(value) ~= "table" or value.action ~= action then
    return false
  end
  local fields = {
    operation_id = true,
    controller_id = true,
    subject_id = true,
    grant_id = true,
    grant_revision = true,
    period_id = true,
    receiver_identity = true,
    action = true,
    expected_revision = true,
    recorded_at_ms = true,
    payload_hash = true,
    project = true,
    agent = true,
  }
  for key in pairs(value) do
    if not fields[key] then
      return false
    end
  end
  if not valid_phone_authority(value) then
    return false
  end
  for _, name in ipairs({ "expected_revision", "recorded_at_ms" }) do
    local number = value[name]
    if
      type(number) ~= "number"
      or number < (name == "expected_revision" and 1 or 0)
      or number > 9007199254740991
      or number % 1 ~= 0
    then
      return false
    end
  end
  return type(value.payload_hash) == "string"
    and #value.payload_hash == 64
    and value.payload_hash:match("^[0-9a-f]+$") ~= nil
    and type(value.project) == "string"
    and value.project:sub(1, 1) == "/"
    and not value.project:find("\0", 1, true)
    and type(value.agent) == "string"
    and value.agent ~= ""
    and not value.agent:find("\0", 1, true)
end

local function valid_phone_origin(value)
  if type(value) ~= "table" then
    return false
  end
  for key in pairs(value) do
    if key ~= "grant_id" and key ~= "grant_revision" and key ~= "receiver_identity" and key ~= "action_identity" then
      return false
    end
  end
  return type(value.grant_id) == "string"
    and #value.grant_id == 32
    and value.grant_id:match("^[0-9a-f]+$") ~= nil
    and value.grant_id ~= string.rep("0", 32)
    and type(value.grant_revision) == "number"
    and value.grant_revision > 0
    and value.grant_revision <= 9007199254740991
    and value.grant_revision % 1 == 0
    and type(value.receiver_identity) == "string"
    and #value.receiver_identity == 64
    and value.receiver_identity:match("^[0-9a-f]+$") ~= nil
    and value.receiver_identity ~= string.rep("0", 64)
    and (
      value.action_identity == nil
      or (
        valid_phone_action(value.action_identity, 3)
        and value.action_identity.grant_id == value.grant_id
        and value.action_identity.grant_revision == value.grant_revision
        and value.action_identity.receiver_identity == value.receiver_identity
      )
    )
end

local function phone_origin_matches(value, prompt)
  return value == nil
    or (
      valid_phone_origin(value)
      and (
        value.action_identity == nil
        or (type(prompt) == "string" and nvim.fn.sha256(string.char(1) .. prompt) == value.action_identity.payload_hash)
      )
    )
end

local function phone_report(entry, outcome, turn_id, dispatch_identity)
  local action = dispatch_identity or (entry and entry.phone_origin and entry.phone_origin.action_identity)
  if action == nil then
    return nil
  end
  return { identity = nvim.deepcopy(action), entry_id = entry.id, outcome = outcome, turn_id = turn_id or "" }
end

local function replacement_report(replacement, outcome)
  if replacement == nil or replacement.dispatch_identity == nil then
    return nil
  end
  local turn = outcome ~= "unknown" and replacement.turn_id or nil
  return phone_report(replacement.entry, outcome, turn, replacement.dispatch_identity)
end

-- A saved in-flight entry can become unknown only after its former owner is
-- proven dead and the queue revision is fenced by the store.
function M.recovery_phone_report(snapshot)
  if type(snapshot) ~= "table" or type(snapshot.state) ~= "table" then
    return nil
  end
  local state, entry = snapshot.state, snapshot.state.active
  local replacement = state.replacement
  if
    state.disposed ~= true
    and type(replacement) == "table"
    and (replacement.status == "admitting" or replacement.status == "dispatched" or replacement.status == "uncertain")
    and valid_phone_action(replacement.dispatch_identity, 11)
    and replacement.dispatch_identity.project == snapshot.working_dir
    and replacement.dispatch_identity.agent == snapshot.agent
    and type(replacement.entry) == "table"
    and type(replacement.entry.id) == "string"
    and #replacement.entry.id == 32
    and replacement.entry.id:match("^[0-9a-f]+$") ~= nil
  then
    return replacement_report(replacement, "unknown")
  end
  if
    state.disposed == true
    or type(entry) ~= "table"
    or (state.active_status ~= "admitting" and state.active_status ~= "dispatched" and state.active_status ~= "uncertain")
    or type(entry.id) ~= "string"
    or #entry.id ~= 32
    or entry.id:match("^[0-9a-f]+$") == nil
    or not phone_origin_matches(entry.phone_origin, entry.prompt)
    or type(entry.phone_origin) ~= "table"
    or type(entry.phone_origin.action_identity) ~= "table"
  then
    return nil
  end
  local action = entry.phone_origin.action_identity
  if action.project ~= snapshot.working_dir or action.agent ~= snapshot.agent then
    return nil
  end
  return phone_report(entry, "unknown")
end

---@param session louiselm.session.Session
---@param store louiselm.session.QueueStore
---@return louiselm.session.Queue? queue
---@return string? error_message
function M.new(session, store)
  local id, err = identity()
  if id == nil then
    return nil, err
  end
  local queue = setmetatable({
    session = session,
    store = store,
    id = id,
    state = { revision = 0, entries = {}, paused = false, uncertain = false },
    operations = {},
    busy = false,
    stopped = false,
    pause_requested = false,
  }, Queue)
  ---@cast queue louiselm.session.Queue
  if type(store.path) == "string" then
    require("louiselm.session.queue_store").hold(queue, store.path)
  end
  return queue
end

local function restore_saved(queue, records, error_message)
  queue.recovered = true
  if error_message == nil and records ~= nil and #records == 1 then
    local saved = records[1]
    local state = saved.state
    local valid = type(state.entries) == "table"
      and nvim.islist(state.entries)
      and #state.entries <= 20
      and type(state.paused) == "boolean"
      and type(state.uncertain) == "boolean"
    local seen = {}
    local function valid_entry(entry)
      return type(entry) == "table"
        and type(entry.id) == "string"
        and #entry.id == 32
        and entry.id:match("^%x+$") ~= nil
        and not seen[entry.id]
        and (type(entry.prompt) == "string" or type(entry.prompt) == "table")
        and type(entry.display_text) == "string"
        and type(entry.contexts) == "table"
        and nvim.islist(entry.contexts)
        and Routing.valid_metadata(entry.metadata)
        and phone_origin_matches(entry.phone_origin, entry.prompt)
    end
    for _, entry in ipairs(valid and state.entries or {}) do
      valid = valid and valid_entry(entry)
      if valid then
        seen[entry.id] = true
      end
    end
    if state.active ~= nil then
      valid = valid
        and valid_entry(state.active)
        and (state.active_status == "admitting" or state.active_status == "dispatched" or state.active_status == "not_sent" or state.active_status == "uncertain")
        and (state.active_turn_id == nil or type(state.active_turn_id) == "string")
      if valid then
        seen[state.active.id] = true
      end
    else
      valid = valid and state.active_status == nil and state.active_turn_id == nil
    end
    if state.replacement ~= nil then
      local replacement = state.replacement
      valid = valid
        and type(replacement) == "table"
        and valid_entry(replacement.entry)
        and type(replacement.target_turn_id) == "string"
        and replacement.target_turn_id ~= ""
        and ({
          requesting = true,
          requested = true,
          acknowledged = true,
          completed = true,
          not_sent = true,
          unknown = true,
        })[replacement.cancellation]
        and ({
          cancelling = true,
          acknowledged = true,
          admitting = true,
          dispatched = true,
          unsent = true,
          uncertain = true,
        })[replacement.status]
        and (replacement.dispatch_identity == nil or valid_phone_action(replacement.dispatch_identity, 11))
        and (replacement.turn_id == nil or type(replacement.turn_id) == "string")
        and (replacement.phone_operation_id == nil or (type(replacement.phone_operation_id) == "string" and #replacement.phone_operation_id == 32 and replacement.phone_operation_id:match(
          "^[0-9a-f]+$"
        ) ~= nil and replacement.phone_operation_id ~= string.rep("0", 32)))
        and (
          (replacement.phone_operation_id == nil and replacement.phone_authority == nil)
          or (
            valid_phone_authority(replacement.phone_authority)
            and replacement.phone_authority.operation_id == replacement.phone_operation_id
          )
        )
    end
    if state.stop ~= nil then
      valid = valid
        and type(state.stop) == "table"
        and type(state.stop.target_turn_id) == "string"
        and state.stop.target_turn_id ~= ""
        and ({
          requesting = true,
          requested = true,
          acknowledged = true,
          completed = true,
          failed = true,
          not_sent = true,
          unknown = true,
          vetoed = true,
        })[state.stop.status]
    end
    if valid then
      queue.id = saved.queue_id
      queue.state = nvim.deepcopy(state)
      queue.resend_entry_id = saved.resend_entry_id
      -- A previous owner's review flag is not an ownership fence.
      queue.state.recovery_review = nil
      local replacement = queue.state.replacement
      local stop = queue.state.stop
      if stop ~= nil and (stop.status == "requesting" or stop.status == "requested") then
        stop.status = "unknown"
      end
      if replacement ~= nil then
        if replacement.cancellation == "requesting" or replacement.cancellation == "requested" then
          replacement.cancellation = "unknown"
        end
        if replacement.status == "cancelling" or replacement.status == "acknowledged" then
          replacement.status = "unsent"
          replacement.reason = "replacement was not dispatched before restart"
        elseif replacement.status == "admitting" or replacement.status == "dispatched" then
          replacement.status = "uncertain"
          replacement.reason = "replacement dispatch outcome requires reconciliation"
        end
      end
    else
      error_message = "saved queue is malformed"
    end
  elseif error_message == nil then
    error_message = "several saved queues match this Session"
  end
  queue.state.paused = true
  queue.state.uncertain = true
  queue.state.reason = error_message or "saved queue requires Session and outcome reconciliation"
  queue.pause_requested = true
  return error_message
end

---Restore a saved queue for review only. ACP load alone cannot prove whether
---the former owner delivered an in-flight instruction or was disposed.
---@param session louiselm.session.Session
---@param store louiselm.session.QueueStore
---@param records table[]?
---@param error_message? string
---@return louiselm.session.Queue? queue
---@return string? error_message
function M.restore(session, store, records, error_message)
  if error_message == nil and records ~= nil and #records == 0 then
    return nil
  end
  local queue, err = M.new(session, store)
  if queue == nil then
    return nil, err
  end
  return queue, restore_saved(queue, records, error_message)
end

---@param self louiselm.session.Queue
---@return louiselm.session.QueueState
function Queue:inspect()
  local state = nvim.deepcopy(self.state)
  state.pending = self.busy or #self.operations > 0
  return state
end

---Return the frozen entry associated with this exact live turn, when queued.
---@param self louiselm.session.Queue
---@param turn_id string
---@return louiselm.session.QueueEntry? entry
function Queue:entry_for_turn(turn_id)
  if self.current_turn_id == turn_id and self.state.active ~= nil then
    return nvim.deepcopy(self.state.active)
  end
  if self.replacement_turn_id == turn_id and self.state.replacement ~= nil then
    return nvim.deepcopy(self.state.replacement.entry)
  end
end

local function publish(self)
  self.session.emitter:emit({ type = "queue_changed", session_id = self.session.state.id, data = self:inspect() })
end

local function settled_stop(status)
  return status == "acknowledged" or status == "completed" or status == "not_sent"
end

local function empty_and_certain(state)
  return #state.entries == 0 and state.active == nil and state.replacement == nil and not state.uncertain
end

---Fence the dead former owner and reconcile recorded turn outcomes. Failure
---leaves the saved payload visible and execution unavailable.
---@param self louiselm.session.Queue
---@param snapshot table
---@param callback fun()
function Queue:reconcile(snapshot, callback)
  self.store:owner_dead(snapshot.owner, function(dead, live)
    if self.stopped then
      callback()
      return
    end
    self.waiting_owner = live
    if not dead then
      if not live then
        self.state.reason = "Could not verify the old Neovim. Check that it has closed."
      elseif snapshot.owner.pid == nvim.uv.os_getpid() then
        self.state.reason = "This Session is already open here. Send from the original Session."
      else
        self.state.reason = "This Session is open in another Neovim. Close it and send again."
      end
      callback()
      return
    end
    local function uncertain(reason)
      self.state.reason = reason
      local report = M.recovery_phone_report(snapshot)
      if report == nil then
        callback()
        return
      end
      self.store:record_phone_report(self.id, self.state.revision, report, function(err)
        if err ~= nil then
          self.state.reason = "queue recovery evidence could not be retained"
        elseif not self.stopped then
          publish(self)
        end
        callback()
      end)
    end
    -- Background activity belonged to the exited editor. It cannot settle
    -- any saved instruction or replace the recorded outcome check below.
    local saved = snapshot.state
    local empty = empty_and_certain(saved) and (saved.stop == nil or settled_stop(saved.stop.status))
    if type(snapshot.agent_running) ~= "boolean" or (snapshot.agent_running and not empty) then
      uncertain("former Agent activity has no settled outcome")
      return
    end
    local state = self:inspect()
    if state.replacement ~= nil then
      if
        state.replacement.status ~= "cancelling"
        and state.replacement.status ~= "acknowledged"
        and state.replacement.status ~= "unsent"
      then
        uncertain("replacement dispatch outcome requires reconciliation")
        return
      end
      state.replacement.status = "unsent"
      state.replacement.reason = "replacement was not dispatched before restart"
    end
    if state.active ~= nil and state.active_status ~= "not_sent" and state.active_turn_id == nil then
      uncertain("queued dispatch outcome requires reconciliation")
      return
    end
    local unresolved_stop = state.stop ~= nil and state.stop.status == "unknown" and state.stop.target_turn_id or nil
    if unresolved_stop ~= nil and state.active_turn_id ~= nil and state.active_turn_id ~= unresolved_stop then
      uncertain("multiple turn outcomes require reconciliation")
      return
    end
    -- Taking ownership changes the saved owner. Retain the dispatch boot
    -- until the operator decides, and prove it again on every Resume.
    local dispatch_boot
    if state.active ~= nil and unresolved_stop == nil and state.replacement == nil then
      if state.active_status == "dispatched" then
        dispatch_boot = snapshot.owner.boot
      elseif state.active_status == "uncertain" and snapshot.state.recovery_review == true then
        dispatch_boot = snapshot.interrupted_boot
      end
    end
    local session = self.session:inspect()
    self.cancel_reconciliation = self.session.owner.recording:queue_reconciliation(
      session.agent,
      session.acp_session_id,
      state.active_turn_id or unresolved_stop,
      function(unresolved, outcome, err)
        self.cancel_reconciliation = nil
        if self.stopped then
          callback()
          return
        end
        if
          err ~= nil
          or unresolved ~= false
          or (state.active ~= nil and state.active_status ~= "not_sent" and outcome == nil)
          or (unresolved_stop ~= nil and outcome == nil)
        then
          uncertain("saved queue has unresolved turn outcomes")
          return
        end
        if outcome == "not_sent" and (state.active_status == "dispatched" or state.active_status == "uncertain") then
          uncertain("saved queue has conflicting dispatch evidence")
          return
        end
        local review = (outcome == "disposed" or outcome == "interrupted")
          and state.active ~= nil
          and state.active_status ~= "not_sent"
          and unresolved_stop == nil
        if
          outcome ~= nil
          and outcome ~= "not_sent"
          and outcome ~= "completed"
          and outcome ~= "cancelled"
          and outcome ~= "failed"
          and not review
        then
          uncertain("saved queue has an unsupported turn outcome")
          return
        end
        local report
        if review then
          state.active_status = "uncertain"
          report = phone_report(state.active, "unknown")
        elseif state.active ~= nil and state.active_status ~= "not_sent" then
          if outcome == "not_sent" then
            state.active_status = "not_sent"
          else
            report = phone_report(
              state.active,
              outcome == "completed" and "completed" or "unknown",
              outcome == "completed" and state.active_turn_id or nil
            )
            state.active, state.active_status, state.active_turn_id = nil, nil, nil
          end
        end
        if unresolved_stop ~= nil then
          state.stop.status = outcome == "cancelled" and "acknowledged"
            or (outcome == "not_sent" and "not_sent" or (outcome == "failed" and "failed" or "completed"))
        end
        -- Only saved work needs review; a settled, empty queue resumes
        -- draining so the next Send is not held behind Continue (louiselm-pdwh1).
        state.uncertain = review
        state.paused = not empty_and_certain(state)
        state.recovery_review = review or nil
        state.reason = review and "interrupted instruction requires a drop or resend decision"
          or (state.paused and "restored queue requires review and Continue" or nil)
        state.revision = state.revision + 1
        self.fencing = true
        self.store:save(self.id, self.state.revision, {
          queue_id = self.id,
          agent = session.agent,
          acp_session_id = session.acp_session_id,
          working_dir = session.working_dir,
          agent_running = false,
          interrupted_boot = outcome == "interrupted" and dispatch_boot or nil,
          state = state,
          phone_reports = { report },
        }, function(save_error)
          self.fencing = nil
          if save_error == nil and not self.stopped then
            self.state = state
            self.recovered = false
            self.pause_requested = state.paused
            publish(self)
          elseif save_error ~= nil then
            self.state.reason = "former queue ownership could not be fenced"
          end
          callback()
        end)
      end,
      {
        await_exit = state.active ~= nil and state.active_status == "dispatched" and unresolved_stop == nil,
        rebooted = self.store:previous_boot(dispatch_boot),
        reviewed_turns = snapshot.reviewed_turns,
        not_sent = state.active_status == "not_sent" and unresolved_stop == nil,
      }
    )
  end, snapshot.queue_id or self.id, self)
end

local pump
local persist_disposal

local function mark_uncertain(self, state, err)
  self.state.paused = true
  self.state.uncertain = true
  self.state.recovery_review = nil
  self.state.reason = err
  self.state.uncertain_proposal = {
    entries = nvim.deepcopy(state.entries),
    active = nvim.deepcopy(state.active),
    active_status = state.active_status,
    replacement = nvim.deepcopy(state.replacement),
  }
end

local function next_operation(self)
  if self.busy or self.stopped or self.checking_owner then
    return
  end
  local operation = table.remove(self.operations, 1)
  if operation ~= nil then
    operation.run()
  else
    pump(self)
  end
end

-- Persist before publishing admission, edits, or dispatch. A lost write reply
-- is unknown: do not retry it or dispatch any later entry.
local function commit(self, state, callback, reports, options)
  self.busy = true
  local session = self.session:inspect()
  local snapshot = {
    queue_id = self.id,
    agent = session.agent,
    acp_session_id = session.acp_session_id,
    working_dir = session.working_dir,
    agent_running = self.session.agent_running == true,
    state = state,
    phone_reports = reports,
    operator_decision = options and options.operator_decision,
  }
  self.store:save(self.id, self.state.revision, snapshot, function(err, failure)
    self.busy = false
    if self.stopped then
      if self.detached then
        return
      end
      if err == nil then
        self.state = state
        persist_disposal(self)
      elseif self.disposal_callback ~= nil then
        mark_uncertain(self, state, err)
        local finish = self.disposal_callback
        self.disposal_callback = nil
        finish(err)
      end
      return
    end
    if err ~= nil and failure == "not_started" and options and options.enqueue then
      -- Refuse the new submission. Earlier work still needs its own callbacks.
      err = err .. " Restore it and send again."
    elseif err ~= nil then
      mark_uncertain(self, state, err)
      local pending = self.operations
      self.operations = {}
      for _, operation in ipairs(pending) do
        if operation.cancel ~= nil then
          operation.cancel(err)
        end
      end
    else
      self.state = state
    end
    publish(self)
    if self.stopped then
      return
    end
    if callback ~= nil then
      callback(err)
    end
    next_operation(self)
  end)
end

persist_disposal = function(self)
  if self.busy then
    return
  end
  local function finish(err)
    local callback = self.disposal_callback
    self.disposal_callback = nil
    if callback ~= nil then
      callback(err)
    end
  end
  if self.recovered then
    nvim.schedule(function()
      finish("saved queue ownership must be reconciled before Disposal can be confirmed")
    end)
    return
  end
  if self.state.uncertain then
    nvim.schedule(function()
      finish("queue outcome requires reconciliation before Disposal can be confirmed")
    end)
    return
  end
  if self.state.revision == 0 then
    nvim.schedule(function()
      finish()
    end)
    return
  end
  local state = self:inspect()
  state.disposed, state.paused = true, true
  local reports = {}
  for _, entry in ipairs(state.entries) do
    local report = phone_report(entry, "removed")
    if report ~= nil then
      reports[#reports + 1] = report
    end
  end
  if state.active ~= nil then
    local report = phone_report(state.active, state.active_status == "not_sent" and "removed" or "unknown")
    if report ~= nil then
      reports[#reports + 1] = report
    end
  end
  if state.stop ~= nil and (state.stop.status == "requesting" or state.stop.status == "requested") then
    state.stop.status = "unknown"
  end
  if state.replacement ~= nil then
    local replacement = state.replacement
    if replacement.cancellation == "requesting" or replacement.cancellation == "requested" then
      replacement.cancellation = "unknown"
    end
    if self.replacement_dispatched or replacement.status == "dispatched" or replacement.status == "uncertain" then
      replacement.status = "uncertain"
      replacement.reason = "Session disposed after replacement dispatch; outcome is unknown"
      reports[#reports + 1] = replacement_report(replacement, "unknown")
      state.uncertain = true
    else
      replacement.status = "unsent"
      replacement.reason = "Session disposed before replacement dispatch"
    end
    state.reason = replacement.reason
  end
  state.revision = state.revision + 1
  local session = self.session:inspect()
  self.busy = true
  self.store:save(self.id, self.state.revision, {
    queue_id = self.id,
    agent = session.agent,
    acp_session_id = session.acp_session_id,
    working_dir = session.working_dir,
    agent_running = self.session.agent_running == true,
    state = state,
    phone_reports = reports,
  }, function(err)
    self.busy = false
    if err == nil then
      self.state = state
      publish(self)
    else
      self.state.paused = true
      self.state.uncertain = true
      self.state.reason = err
    end
    finish(err)
  end)
end

local function enqueue_operation(self, operation, cancel)
  self.operations[#self.operations + 1] = { run = operation, cancel = cancel }
  nvim.schedule(function()
    next_operation(self)
  end)
end

---Persist the latest exact cancellation state in Session owner order.
---@param self louiselm.session.Queue
---@param target string
---@param status string
function Queue:record_stop(target, status)
  if self.stopped or self.state.uncertain then
    return
  end
  if status == "requesting" or status == "vetoed" then
    self.stop_target = target
  elseif self.stop_target ~= target then
    return
  end
  local stopping_replacement = self.replacement_turn_id == target
  self.stop_pending = status == "requesting" or status == "requested"
  self.pause_requested = true
  enqueue_operation(self, function()
    if self.stop_target ~= target then
      next_operation(self)
      return
    end
    local state = self:inspect()
    if
      state.stop ~= nil
      and state.stop.target_turn_id == target
      and (status == "requesting" or status == "requested")
      and (state.stop.status == "acknowledged" or state.stop.status == "completed" or state.stop.status == "failed")
    then
      next_operation(self)
      return
    end
    state.stop = { target_turn_id = target, status = status }
    -- The turn callback and earlier admissions precede this operation.
    -- A replacement still needs review even if its callback just removed it.
    state.paused = stopping_replacement or not settled_stop(status) or not empty_and_certain(state)
    if not state.paused then
      state.reason = nil
      self.pause_requested = false
    end
    state.revision = state.revision + 1
    commit(self, state)
  end)
end

local function valid_entry(prompt, metadata, display_text, contexts)
  if type(prompt) ~= "string" and type(prompt) ~= "table" then
    return false
  end
  return type(display_text) == "string"
    and type(contexts) == "table"
    and nvim.islist(contexts)
    and Routing.valid_metadata(metadata)
end

-- The old editor may have saved more work since Resume. Reload the exact
-- queue and let reconcile compete for that revision before admitting Send.
local function recheck_owner(self)
  self.checking_owner = true
  local session = self.session:inspect()
  local function finish()
    self.checking_owner = nil
    next_operation(self)
  end
  self.store:load(session.agent, session.acp_session_id, session.working_dir, function(records, err)
    if self.stopped then
      return
    end
    if err or records == nil or #records ~= 1 or records[1].queue_id ~= self.id then
      self.state.reason = err or "The saved queue changed. Resume the Session again."
      finish()
      return
    end
    if restore_saved(self, records) ~= nil then
      finish()
      return
    end
    self:reconcile(records[1], finish)
  end)
end

---Admit one frozen instruction asynchronously. Its callback reports the committed
---entry ID, or an error; unknown storage outcomes never authorize a retry.
---@param self louiselm.session.Queue
---@param prompt string|table
---@param metadata? louiselm.routing.SubmissionMetadata
---@param display_text string
---@param contexts table[]
---@param callback fun(id: string?, error_message?: string)
---@return boolean started
---@return string? error_message
function Queue:enqueue(prompt, metadata, display_text, contexts, callback, phone_origin)
  if self.stopped or self.session.state.status == "disposed" then
    return false, "Session is disposed"
  end
  if self.checking_owner then
    return false, "Checking the saved queue. Wait for Send to finish."
  end
  -- A phone action is bound to the reviewed revision. It cannot authorize
  -- a different queue state loaded while checking the old owner.
  if self.state.uncertain and (not self.waiting_owner or phone_origin ~= nil) then
    return false, self.state.reason or "queue outcome is uncertain"
  end
  if
    not valid_entry(prompt, metadata, display_text, contexts)
    or type(callback) ~= "function"
    or not phone_origin_matches(phone_origin, prompt)
  then
    return false, "invalid queue submission"
  end
  local id, err = identity()
  if id == nil then
    return false, err
  end
  local entry = nvim.deepcopy({
    id = id,
    prompt = prompt,
    metadata = metadata,
    display_text = display_text,
    contexts = contexts,
    phone_origin = phone_origin,
  })
  enqueue_operation(self, function()
    if self.state.uncertain then
      callback(nil, self.state.reason)
      next_operation(self)
      return
    end
    if #self.state.entries >= 20 then
      callback(nil, "Session queue is full (20 waiting instructions)")
      next_operation(self)
      return
    end
    local state = self:inspect()
    state.revision = state.revision + 1
    state.entries[#state.entries + 1] = entry
    commit(self, state, function(error_message)
      callback(error_message == nil and id or nil, error_message)
    end, { phone_report(entry, "queued") }, { enqueue = true })
  end, function(error_message)
    callback(nil, error_message)
  end)
  if self.waiting_owner then
    recheck_owner(self)
  end
  return true
end

local function replacement_unsent(self, target, reason, cancellation)
  enqueue_operation(self, function()
    local state = self:inspect()
    if state.replacement == nil or state.replacement.target_turn_id ~= target then
      next_operation(self)
      return
    end
    state.replacement.status, state.replacement.reason = "unsent", reason
    if
      cancellation ~= nil
      and (
        cancellation ~= "unknown"
        or state.replacement.cancellation == "requesting"
        or state.replacement.cancellation == "requested"
      )
    then
      state.replacement.cancellation = cancellation
    end
    state.paused, state.reason = true, reason
    state.revision = state.revision + 1
    commit(self, state)
  end)
end

local function finish_phone_dispatch(self, outcome)
  local callback = self.phone_dispatch_done
  self.phone_dispatch_done, self.phone_gate, self.phone_dispatch_identity = nil, nil, nil
  if callback ~= nil then
    callback(outcome, self.replacement_turn_id)
  end
end

local function finish_phone_queue(self, sent)
  local callback = self.phone_queue_done
  self.phone_queue_done, self.phone_queue_gate, self.phone_queue_turn_id = nil, nil, nil
  if callback ~= nil then
    callback(sent)
  end
end

---Recheck the original phone grant at the queued turn's transport boundary.
function Queue:phone_queue_authorized(turn_id)
  local entry = self.state.active
  return self.phone_queue_turn_id == turn_id
    and not self.stopped
    and not self.pause_requested
    and self.session.queue == self
    and self.session.owner.sessions[self.session.state.id] == self.session
    and entry ~= nil
    and entry.phone_origin ~= nil
    and PhoneAdmissionGate.check_queued(self.phone_queue_gate, self.session, entry)
end

local function cancellation_requested(self, target)
  enqueue_operation(self, function()
    local state = self:inspect()
    if
      state.replacement == nil
      or state.replacement.target_turn_id ~= target
      or state.replacement.cancellation ~= "requesting"
    then
      next_operation(self)
      return
    end
    state.replacement.cancellation = "requested"
    state.revision = state.revision + 1
    commit(self, state)
  end)
end

---Reserve one frozen replacement independently of ordinary queue capacity.
---The cancellation request follows durable admission, never the reverse.
---@param self louiselm.session.Queue
---@param target string
---@param prompt string|table
---@param metadata? louiselm.routing.SubmissionMetadata
---@param display_text string
---@param contexts table[]
---@param callback fun(id: string?, error_message?: string)
---@param cancel fun(): boolean, string?
---@return boolean started
---@return string? error_message
function Queue:stop_and_send(target, prompt, metadata, display_text, contexts, callback, cancel, phone_authority)
  if self.stopped or self.state.uncertain then
    return false, self.state.reason or "queue is unavailable"
  end
  if self.replacement_target ~= nil or self.state.replacement ~= nil then
    return false, "a replacement is already reserved"
  end
  if
    type(target) ~= "string"
    or target == ""
    or not valid_entry(prompt, metadata, display_text, contexts)
    or type(callback) ~= "function"
    or (phone_authority ~= nil and not valid_phone_authority(phone_authority))
  then
    return false, "invalid replacement"
  end
  local id, err = identity()
  if id == nil then
    return false, err
  end
  local entry =
    nvim.deepcopy({ id = id, prompt = prompt, metadata = metadata, display_text = display_text, contexts = contexts })
  self.replacement_target, self.replacement_vetoed = target, false
  self.replacement_cancel_requested = false
  self.replacement_dispatched = false
  self.pause_requested = true
  enqueue_operation(self, function()
    if
      self.session.state.turn_id ~= target
      or self.session.turn_done_turn == self.session.state.current_turn
      or self.replacement_vetoed
    then
      self.replacement_target = nil
      callback(nil, "target turn changed or was stopped; review again")
      next_operation(self)
      return
    end
    local state = self:inspect()
    state.paused, state.reason = true, "stopping turn; review the queue"
    state.replacement = {
      entry = entry,
      target_turn_id = target,
      status = "cancelling",
      cancellation = "requesting",
      phone_operation_id = phone_authority and phone_authority.operation_id or nil,
      phone_authority = nvim.deepcopy(phone_authority),
    }
    state.revision = state.revision + 1
    commit(self, state, function(save_error)
      if save_error ~= nil then
        callback(nil, save_error)
        return
      end
      if self.replacement_vetoed then
        replacement_unsent(self, target, "replacement stopped before dispatch")
      elseif self.session.state.turn_id ~= target or self.session.turn_done_turn == self.session.state.current_turn then
        replacement_unsent(self, target, "target completed before cancellation", "unknown")
      else
        local turn = self.session.recording_turn
        self.replacement_cancel_requested = turn ~= nil and turn.dispatched
        local sent, cancel_error = cancel()
        if not sent then
          self.replacement_cancel_requested = false
          replacement_unsent(self, target, cancel_error or "cancellation request failed", "unknown")
        elseif not self.replacement_cancel_requested then
          replacement_unsent(self, target, "target was not sent; cancellation was not acknowledged", "not_sent")
        else
          cancellation_requested(self, target)
        end
      end
      callback(id)
    end)
  end, function(error_message)
    callback(nil, error_message)
  end)
  return true
end

---Fence a reserved replacement before its actual transport write.
---@param self louiselm.session.Queue
---@param target string
---@return boolean vetoed
function Queue:veto_replacement(target)
  local replacement = self.state.replacement
  if self.replacement_target ~= target and (replacement == nil or replacement.target_turn_id ~= target) then
    return false
  end
  local current = self.session.state.turn_id
  if current ~= target then
    if self.replacement_turn_id == nil then
      if not self.replacement_starting then
        return false
      end
    elseif current ~= self.replacement_turn_id then
      return false
    end
  end
  local turn = self.session.recording_turn
  if current ~= target and turn ~= nil and turn.dispatched then
    return false
  end
  self.replacement_vetoed = true
  self.pause_requested = true
  replacement_unsent(self, target, "replacement stopped before dispatch")
  finish_phone_dispatch(self, "not_sent")
  return true
end

---Record the actual prompt response for the exact targeted turn.
---@param self louiselm.session.Queue
---@param target string
---@param cancelled boolean
---@param failed? boolean
function Queue:target_result(target, cancelled, failed)
  if self.stop_target == target then
    self:record_stop(target, cancelled and "acknowledged" or (failed and "failed" or "completed"))
  end
  if self.replacement_target ~= target then
    return
  end
  enqueue_operation(self, function()
    local state = self:inspect()
    if
      state.replacement == nil
      or state.replacement.target_turn_id ~= target
      or (state.replacement.status ~= "cancelling" and state.replacement.status ~= "unsent")
    then
      next_operation(self)
      return
    end
    state.replacement.cancellation = cancelled and "acknowledged" or "completed"
    if
      cancelled
      and self.replacement_cancel_requested
      and not self.replacement_vetoed
      and state.replacement.status == "cancelling"
    then
      state.replacement.status = "acknowledged"
      state.reason = "cancellation acknowledged; ordinary queue remains paused"
    else
      state.replacement.status = "unsent"
      state.replacement.reason = cancelled and "replacement stopped before dispatch"
        or "target did not acknowledge cancellation"
      state.reason = state.replacement.reason
    end
    state.paused = true
    state.revision = state.revision + 1
    commit(self, state)
  end)
end

---Recheck the live desktop authorization immediately before the transport write.
---@param self louiselm.session.Queue
---@param turn_id string
---@return boolean authorized
function Queue:replacement_authorized(turn_id)
  local replacement = self.state.replacement
  local allowed = self.replacement_turn_id == turn_id
    and replacement ~= nil
    and replacement.status == "admitting"
    and not self.replacement_vetoed
    and not self.state.uncertain
    and not self.stopped
    and self.session.state.turn_id == turn_id
    and self.session.permission_active == nil
    and #self.session.permission_queue == 0
    and #self.session.interactions == 0
  if not allowed or replacement == nil then
    return false
  end
  if replacement.phone_operation_id ~= nil then
    return PhoneAdmissionGate.check_replacement(
      self.phone_gate,
      self.session,
      replacement.target_turn_id,
      replacement.entry.id,
      replacement.phone_operation_id
    )
  end
  return true
end

---Authorize one acknowledged phone replacement with a fresh gate.
function Queue:authorize_phone_replacement(target, entry, operation, authority, gate, callback)
  local replacement = self.state.replacement
  if
    self.stopped
    or self.state.uncertain
    or self.phone_gate ~= nil
    or replacement == nil
    or replacement.status ~= "acknowledged"
    or replacement.cancellation ~= "acknowledged"
    or replacement.target_turn_id ~= target
    or replacement.entry.id ~= entry
    or replacement.phone_operation_id ~= operation
    or not valid_phone_action(authority, 11)
    or replacement.phone_authority == nil
    or replacement.phone_authority.grant_id ~= authority.grant_id
    or replacement.phone_authority.grant_revision ~= authority.grant_revision
    or replacement.phone_authority.period_id ~= authority.period_id
    or replacement.phone_authority.receiver_identity ~= authority.receiver_identity
    or replacement.phone_authority.controller_id ~= authority.controller_id
    or replacement.phone_authority.subject_id ~= authority.subject_id
    or self.replacement_vetoed
    or self.session.state.turn_id ~= target
    or self.session.state.status ~= "ready"
    or type(callback) ~= "function"
  then
    return false, "replacement is no longer available"
  end
  if not PhoneAdmissionGate.prepare_replacement(gate, self.session, target, entry, operation) then
    return false, "phone admission unavailable"
  end
  self.phone_gate, self.phone_dispatch_done = gate, callback
  self.phone_dispatch_identity = nvim.deepcopy(authority)
  nvim.schedule(function()
    next_operation(self)
  end)
  return true
end

local function change(self, revision, callback, apply, phone, recovery)
  if self.stopped or (self.state.uncertain and not (recovery and self.state.recovery_review)) then
    return false, self.state.reason or "queue is unavailable"
  end
  if type(revision) ~= "number" or revision % 1 ~= 0 or type(callback) ~= "function" then
    return false, "invalid queue revision or callback"
  end
  enqueue_operation(self, function()
    if revision ~= self.state.revision then
      callback(false, "queue changed; review it again")
      next_operation(self)
      return
    end
    local state = self:inspect()
    local ok, err, report, decision = apply(state)
    if not ok then
      callback(false, err)
      next_operation(self)
      return
    end
    if phone ~= nil and not PhoneAdmissionGate.check_queue(phone.gate, self.session, phone.request, revision) then
      callback(false, "phone admission unavailable")
      next_operation(self)
      return
    end
    state.revision = state.revision + 1
    commit(self, state, function(error_message)
      callback(error_message == nil, error_message)
    end, { report }, { operator_decision = decision })
  end, function(error_message)
    callback(false, error_message)
  end)
  return true
end

---Record an operator decision for one fenced, interrupted instruction.
---@param self louiselm.session.Queue
---@param id string
---@param revision integer
---@param choice "drop"|"resend"
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Queue:resolve_active(id, revision, choice, callback)
  if choice ~= "drop" and choice ~= "resend" then
    return false, "invalid recovery decision"
  end
  return change(self, revision, function(changed, err)
    if changed then
      self.pause_requested = self.state.paused
      if choice == "resend" then
        self.resend_entry_id = id
        self.resend_once = { id = id, revision = self.state.revision }
      end
    end
    callback(changed, err)
  end, function(state)
    if self.recovered or not state.recovery_review or state.active == nil or state.active.id ~= id then
      return false, "interrupted instruction no longer awaits a decision"
    end
    local decision = { entry_id = id, turn_id = state.active_turn_id, choice = choice }
    state.recovery_review, state.uncertain = nil, false
    state.paused = #state.entries > 0 or state.replacement ~= nil or state.stop ~= nil
    state.reason = state.paused and "restored queue requires review and Continue" or nil
    if choice == "drop" then
      state.active, state.active_status, state.active_turn_id = nil, nil, nil
    else
      -- A desktop operator's new decision is not the original phone's authority.
      state.active.phone_origin = nil
      state.active_status, state.active_turn_id = "not_sent", nil
    end
    return true, nil, nil, decision
  end, nil, true)
end

local function find(entries, id)
  for index, entry in ipairs(entries) do
    if entry.id == id then
      return index
    end
  end
end

---Cancel one exact waiting entry at the reviewed revision.
---@param self louiselm.session.Queue
---@param id string
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Queue:cancel(id, revision, callback, phone)
  return change(self, revision, function(changed, err)
    if changed and self.state.replacement == nil then
      self.replacement_target, self.replacement_turn_id = nil, nil
    end
    callback(changed, err)
  end, function(state)
    if state.replacement ~= nil and state.replacement.entry.id == id and state.replacement.status == "unsent" then
      state.replacement = nil
      return true
    end
    local index = find(state.entries, id)
    if index == nil then
      if state.active ~= nil and state.active.id == id and state.active_status == "not_sent" then
        local report = phone_report(state.active, "removed")
        state.active, state.active_status, state.active_turn_id = nil, nil, nil
        return true, nil, report
      end
      return false, "waiting entry no longer exists"
    end
    local entry = table.remove(state.entries, index)
    return true, nil, phone_report(entry, "removed")
  end, phone)
end

---Move one exact waiting entry to a one-based position at the reviewed revision.
---@param self louiselm.session.Queue
---@param id string
---@param position integer
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Queue:move(id, position, revision, callback, phone)
  return change(self, revision, callback, function(state)
    local index = find(state.entries, id)
    if index == nil then
      return false, "waiting entry no longer exists"
    end
    if type(position) ~= "number" or position % 1 ~= 0 or position < 1 or position > #state.entries then
      return false, "invalid queue position"
    end
    table.insert(state.entries, position, table.remove(state.entries, index))
    return true
  end, phone)
end

---Replace a waiting entry with a new frozen identity in the same position.
---@param self louiselm.session.Queue
---@param id string
---@param revision integer
---@param prompt string|table
---@param metadata? louiselm.routing.SubmissionMetadata
---@param display_text string
---@param contexts table[]
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Queue:replace(id, revision, prompt, metadata, display_text, contexts, callback, phone_origin, phone)
  if not valid_entry(prompt, metadata, display_text, contexts) or not phone_origin_matches(phone_origin, prompt) then
    return false, "invalid queue submission"
  end
  local new_id, err = identity()
  if new_id == nil then
    return false, err
  end
  local replacement = nvim.deepcopy({
    id = new_id,
    prompt = prompt,
    metadata = metadata,
    display_text = display_text,
    contexts = contexts,
    phone_origin = phone_origin,
  })
  return change(self, revision, callback, function(state)
    local index = find(state.entries, id)
    if index == nil then
      if state.active ~= nil and state.active.id == id and state.active_status == "not_sent" then
        if #state.entries >= 20 then
          return false, "Session queue is full (20 waiting instructions)"
        end
        local report = phone_report(state.active, "removed")
        table.insert(state.entries, 1, replacement)
        state.active, state.active_status, state.active_turn_id = nil, nil, nil
        return true, nil, report
      end
      return false, "waiting entry no longer exists"
    end
    local report = phone_report(state.entries[index], "removed")
    state.entries[index] = replacement
    return true, nil, report
  end, phone)
end

---Pause draining immediately and persist the pause in operation order.
---@param self louiselm.session.Queue
---@param reason string
function Queue:pause(reason)
  if self.stopped then
    return
  end
  self.resend_once = nil
  self.pause_requested = true
  enqueue_operation(self, function()
    if self.state.paused or self.state.uncertain or self.state.revision == 0 then
      self.state.paused = true
      self.state.reason = reason
      publish(self)
      next_operation(self)
      return
    end
    local state = self:inspect()
    state.paused, state.reason = true, reason
    state.revision = state.revision + 1
    commit(self, state)
  end)
end

---Continue a reviewed queue, admitting a held unsent entry before waiting work.
---@param self louiselm.session.Queue
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Queue:continue(revision, callback, phone)
  return change(self, revision, function(changed, err)
    if changed then
      self.pause_requested = false
      if self.state.active ~= nil then
        -- Later waiting entries can change the revision before the pump runs.
        self.resend_once = { id = self.state.active.id }
      end
    end
    callback(changed, err)
  end, function(state)
    if state.uncertain then
      return false, "queue outcome requires reconciliation"
    end
    if
      state.active ~= nil
      and (not state.paused or state.active_status ~= "not_sent" or state.active.id == self.resend_entry_id)
    then
      return false, "active queue entry has not settled"
    end
    if state.replacement ~= nil then
      return false, "replacement requires review"
    end
    if
      state.stop ~= nil
      and (state.stop.status == "requesting" or state.stop.status == "requested" or state.stop.status == "unknown")
    then
      return false, "cancellation outcome requires reconciliation"
    end
    state.paused, state.reason = false, nil
    return true
  end, phone)
end

local function dispatch_replacement(self)
  local state = self:inspect()
  local replacement = state.replacement
  if replacement == nil or replacement.status ~= "acknowledged" then
    return false
  end
  if replacement.phone_operation_id ~= nil and self.phone_gate == nil then
    return false
  end
  if self.replacement_vetoed or self.session.state.turn_id ~= replacement.target_turn_id then
    replacement_unsent(self, replacement.target_turn_id, "replacement no longer authorized")
    finish_phone_dispatch(self, "not_sent")
    return true
  end
  if
    self.session.state.status ~= "ready"
    or self.state.active ~= nil
    or self.session.permission_active ~= nil
    or #self.session.permission_queue > 0
    or #self.session.interactions > 0
  then
    return false
  end
  replacement.status = "admitting"
  replacement.dispatch_identity = self.phone_dispatch_identity
  state.revision = state.revision + 1
  commit(self, state, function(err)
    if err ~= nil or self.stopped then
      finish_phone_dispatch(self, err ~= nil and "unknown" or "not_sent")
      return
    end
    if
      self.replacement_vetoed
      or self.session.state.turn_id ~= replacement.target_turn_id
      or self.session.state.status ~= "ready"
    then
      replacement_unsent(self, replacement.target_turn_id, "replacement no longer authorized")
      finish_phone_dispatch(self, "not_sent")
      return
    end
    local entry = replacement.entry
    self.replacement_starting = true
    local turn_id, prompt_error
    turn_id, prompt_error = self.session:prompt(entry.prompt, function(result, turn_error, peer_ended)
      if self.stopped then
        return
      end
      local outcome = Validation.prompt_outcome(result, turn_error, peer_ended)
      enqueue_operation(self, function()
        local completed = self:inspect()
        local current = completed.replacement
        if current == nil or current.entry.id ~= entry.id or current.turn_id ~= turn_id then
          next_operation(self)
          return
        end
        local dispatched = current.status == "dispatched"
        local report = dispatched and replacement_report(current, outcome) or nil
        if current.status == "uncertain" or (dispatched and outcome == "unknown") then
          current.status = "uncertain"
          current.reason = "replacement delivery outcome is unknown"
          completed.uncertain = true
        elseif not dispatched then
          current.status = "unsent"
          current.reason = turn_error or "replacement stopped before dispatch"
        else
          completed.replacement = nil
          self.replacement_target, self.replacement_turn_id = nil, nil
        end
        completed.paused = outcome ~= "completed" or not empty_and_certain(completed)
        if completed.paused then
          completed.reason = turn_error or "replacement settled; review the queue"
        else
          completed.reason = nil
          self.pause_requested = false
        end
        completed.revision = completed.revision + 1
        commit(self, completed, nil, { report })
      end)
    end, entry.metadata, entry.display_text)
    self.replacement_starting = false
    if turn_id == nil then
      replacement_unsent(self, replacement.target_turn_id, prompt_error or "replacement was not sent")
      finish_phone_dispatch(self, "not_sent")
      return
    end
    self.replacement_turn_id = turn_id
    enqueue_operation(self, function()
      local admitting = self:inspect()
      if admitting.replacement == nil or admitting.replacement.entry.id ~= entry.id then
        next_operation(self)
        return
      end
      admitting.replacement.turn_id = turn_id
      admitting.revision = admitting.revision + 1
      commit(self, admitting)
    end)
  end)
  return true
end

pump = function(self)
  local session = self.session
  if not self.stopped and not self.busy and not self.state.uncertain and dispatch_replacement(self) then
    return
  end
  local resend = self.resend_once
  if
    resend ~= nil
    and (
      (resend.revision ~= nil and self.state.revision ~= resend.revision)
      or (resend.revision == nil and (self.pause_requested or self.state.paused))
      or self.state.active == nil
      or self.state.active.id ~= resend.id
      or self.state.active_status ~= "not_sent"
    )
  then
    self.resend_once = nil
    resend = nil
  end
  if
    self.stopped
    or self.busy
    or (resend == nil and (self.pause_requested or self.state.paused))
    or self.state.uncertain
    or (resend == nil and (self.state.active ~= nil or #self.state.entries == 0))
    or session.state.status ~= "ready"
    or session.permission_active ~= nil
    or #session.permission_queue > 0
    or #session.interactions > 0
  then
    return
  end
  local state = self:inspect()
  if resend == nil then
    state.active = table.remove(state.entries, 1)
  end
  state.active_status, state.active_turn_id = "admitting", nil
  self.current_turn_id = nil
  state.revision = state.revision + 1
  commit(self, state, function(err)
    if err ~= nil or self.stopped then
      self.resend_once = nil
      return
    end
    local entry = self.state.active
    local dispatch_started = false
    local function dispatch(gate, done)
      if dispatch_started or self.stopped or self.state.active == nil or self.state.active.id ~= entry.id then
        if done ~= nil then
          done(false)
        end
        return
      end
      dispatch_started = true
      if entry.phone_origin ~= nil and gate == nil then
        local blocked = self:inspect()
        if #blocked.entries < 20 then
          table.insert(blocked.entries, 1, blocked.active)
          blocked.active, blocked.active_status = nil, nil
        else
          blocked.active_status = "not_sent"
        end
        blocked.paused = true
        blocked.reason = "phone queue authority requires review"
        blocked.revision = blocked.revision + 1
        self.pause_requested = true
        commit(self, blocked, function()
          if done ~= nil then
            done(false)
          end
        end)
        return
      end
      if self.pause_requested and (resend == nil or self.resend_once ~= resend) then
        local paused = self:inspect()
        if #paused.entries < 20 then
          table.insert(paused.entries, 1, paused.active)
          paused.active, paused.active_status = nil, nil
        else
          paused.active_status = "not_sent"
        end
        paused.paused = true
        paused.reason = paused.reason or "queue stopped before dispatch"
        paused.revision = paused.revision + 1
        commit(self, paused, function()
          if done ~= nil then
            done(false)
          end
        end)
        return
      end
      self.resend_once = nil
      self.phone_queue_gate, self.phone_queue_done = gate, done
      self.phone_queue_starting = gate ~= nil
      local turn_id, prompt_error
      turn_id, prompt_error = session:prompt(entry.prompt, function(result, turn_error, peer_ended)
        if self.stopped then
          return
        end
        local outcome = Validation.prompt_outcome(result, turn_error, peer_ended)
        enqueue_operation(self, function()
          local completed = self:inspect()
          if completed.active == nil or completed.active.id ~= entry.id or completed.active_turn_id ~= turn_id then
            next_operation(self)
            return
          end
          local dispatched = completed.active_status == "dispatched"
          local delivery_unknown = completed.active_status == "uncertain" or (dispatched and outcome == "unknown")
          local not_sent = not delivery_unknown and not dispatched
          local report = dispatched and phone_report(completed.active, outcome, outcome ~= "unknown" and turn_id or nil)
            or nil
          if delivery_unknown or not_sent then
            completed.active_status = delivery_unknown and "uncertain" or "not_sent"
            completed.uncertain = delivery_unknown
          else
            completed.active, completed.active_status, completed.active_turn_id = nil, nil, nil
            self.current_turn_id = nil
          end
          local cancelled = turn_error == nil and type(result) == "table" and result.stopReason == "cancelled"
          if outcome ~= "completed" and not (cancelled and dispatched and empty_and_certain(completed)) then
            completed.paused = true
            completed.reason = turn_error or (delivery_unknown and "turn outcome is unknown" or "turn cancelled")
            self.pause_requested = true
          end
          completed.revision = completed.revision + 1
          commit(self, completed, nil, { report })
        end)
      end, entry.metadata, entry.display_text)
      self.phone_queue_starting = false
      if turn_id == nil then
        local unsent = self:inspect()
        unsent.active_status, unsent.paused = "not_sent", true
        unsent.reason = prompt_error or "queued prompt was not sent"
        unsent.revision = unsent.revision + 1
        self.pause_requested = true
        commit(self, unsent, function()
          finish_phone_queue(self, false)
        end)
      else
        self.current_turn_id = turn_id
        enqueue_operation(self, function()
          if self.state.active == nil or self.state.active.id ~= entry.id then
            next_operation(self)
            return
          end
          local admitting = self:inspect()
          admitting.active_turn_id = turn_id
          admitting.revision = admitting.revision + 1
          commit(self, admitting)
        end)
      end
    end
    if entry.phone_origin ~= nil then
      local authorizers = {}
      for _, authorize in pairs(session.phone_queue_authorizers or {}) do
        authorizers[#authorizers + 1] = authorize
      end
      local function attempt(index)
        local authorize = authorizers[index]
        if authorize == nil then
          dispatch(nil)
          return
        end
        local started = authorize(entry, function(gate, done)
          if gate == nil and done == nil then
            attempt(index + 1)
          else
            dispatch(gate, done)
          end
        end)
        if not started then
          attempt(index + 1)
        end
      end
      attempt(1)
    else
      dispatch()
    end
  end)
end

---Observe Session lifecycle events without answering typed requests.
---@param self louiselm.session.Queue
---@param event louiselm.session.Event
function Queue:observe(event)
  if event.type == "error" or event.type == "prompt_rejected" then
    self:pause("turn failed; review the queue")
    if self.stop_pending and self.stop_target ~= nil then
      self:record_stop(self.stop_target, "unknown")
    end
    if self.replacement_target ~= nil and self.replacement_turn_id == nil then
      replacement_unsent(
        self,
        self.replacement_target,
        "target cancellation outcome is unknown; replacement was not sent",
        "unknown"
      )
    end
  elseif event.type == "turn_done" and type(event.data) == "table" and event.data.stopReason == "cancelled" then
    -- The queued turn's callback checks dispatch and earlier admissions in order.
    if self.current_turn_id == nil or self.current_turn_id ~= self.session.state.turn_id then
      self:pause("turn cancelled; review the queue")
    end
  elseif event.type == "admission_settled" and self.replacement_turn_id == event.data.turn_id then
    local data = event.data
    if data.result == "dispatched" then
      self.replacement_dispatched = true
    end
    enqueue_operation(self, function()
      local state = self:inspect()
      if state.replacement == nil or state.replacement.turn_id ~= data.turn_id then
        next_operation(self)
        return
      end
      state.replacement.status = data.result == "dispatched" and "dispatched"
        or (data.result == "uncertain" and "uncertain" or "unsent")
      state.revision = state.revision + 1
      local report = data.result == "dispatched" and replacement_report(state.replacement, "dispatched")
        or (data.result == "uncertain" and replacement_report(state.replacement, "unknown") or nil)
      commit(self, state, function(err)
        finish_phone_dispatch(
          self,
          (err ~= nil or data.result == "uncertain") and "unknown"
            or (data.result == "dispatched" and "sent" or "not_sent")
        )
      end, { report })
    end)
  elseif event.type == "admission_settled" and self.state.active ~= nil then
    local data = event.data
    enqueue_operation(self, function()
      if self.state.active == nil or self.state.active_turn_id ~= data.turn_id then
        next_operation(self)
        return
      end
      local state = self:inspect()
      state.active_status = data.result == "dispatched" and "dispatched"
        or (data.result == "uncertain" and "uncertain" or "not_sent")
      local report = data.result == "dispatched" and phone_report(state.active, "dispatched", data.turn_id)
        or (data.result == "uncertain" and phone_report(state.active, "unknown") or nil)
      state.revision = state.revision + 1
      commit(self, state, function(err)
        if self.phone_queue_turn_id == data.turn_id then
          finish_phone_queue(self, err == nil and data.result == "dispatched")
        end
      end, { report })
    end)
  elseif event.type == "turn_done" or (event.type == "state_changed" and event.data.status == "ready") then
    nvim.schedule(function()
      if not self.stopped then
        next_operation(self)
      end
    end)
  end
end

---Stop future queue effects and durably fence saved work before acknowledging Disposal.
---@param self louiselm.session.Queue
---@param callback? fun(error_message?: string)
function Queue:dispose(callback)
  if self.stopped then
    if callback ~= nil then
      nvim.schedule(function()
        callback("queue Disposal is already pending or requires reconciliation")
      end)
    end
    return
  end
  self.stopped = true
  if self.cancel_reconciliation ~= nil then
    self.cancel_reconciliation()
    self.cancel_reconciliation = nil
  end
  finish_phone_dispatch(self, "unknown")
  finish_phone_queue(self, false)
  self.pause_requested = true
  self.disposal_callback = callback
  local pending = self.operations
  self.operations = {}
  for _, operation in ipairs(pending) do
    if operation.cancel ~= nil then
      operation.cancel("Session Disposal stopped queue admission")
    end
  end
  persist_disposal(self)
end

---Stop in-memory work without fencing saved entries as disposed.
---@param self louiselm.session.Queue
function Queue:detach()
  self.detached = true
  self.stopped = true
  if self.cancel_reconciliation ~= nil then
    self.cancel_reconciliation()
    self.cancel_reconciliation = nil
  end
  self.pause_requested = true
  self.operations = {}
end

return M
