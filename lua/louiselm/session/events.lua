---@alias louiselm.session.EventType
---| "chunk"
---| "user_chunk"
---| "thought_chunk"
---| "tool_call_started"
---| "tool_call_finished"
---| "permission_requested"
---| "permission_invalid"
---| "permission_cancelled"
---| "permission_resolved"
---| "interaction_requested"
---| "interaction_cancelled"
---| "interaction_retired"
---| "classifier_changed"
---| "reader_changed"
---| "config_options_changed"
---| "commands_changed"
---| "usage_updated"
---| "compaction_updated"
---| "recording_changed"
---| "prompt_rejected"
---| "prompt_dispatched"
---| "session_rewound"
---| "admission_decided"
---| "admission_settled"
---| "queue_changed"
---| "state_changed"
---| "answer_seen"
---| "turn_done"
---| "listener_failed"
---| "error"

---@class louiselm.session.EventBase
---@field session_id string Local session identifier.

---@class louiselm.session.StateChangedData
---@field status louiselm.session.Status Current lifecycle state.
---@field previous_status? louiselm.session.Status Previous state when the lifecycle changed, absent for refreshes.
---@field activity? string Current generic tool activity.
---@field unread_turn_id? string Answer completed by this transition.

---@class louiselm.session.AnswerSeenEvent: louiselm.session.EventBase
---@field type "answer_seen"
---@field data { turn_id: string } Exact completed answer acknowledged by this read.

---@class louiselm.session.StateChangedEvent: louiselm.session.EventBase
---@field type "state_changed"
---@field data louiselm.session.StateChangedData

---@class louiselm.session.ReaderOutcome
---@field parent_turn_id string
---@field job_id? string Adapter job identity, absent for direct decisions before the bridge.
---@field helper_turn_id? string
---@field attempts integer Jobs started, including interrupted jobs.
---@field status "direct"|"running"|"completed"|"fallback"|"cancelled"
---@field reason? string A disabled fallback means Reader off cancelled this job and requested a direct read.
---@field usage? louiselm.session.TurnUsage
---@field duration_ms? integer

---@class louiselm.session.ReaderState
---@field scope { files: integer, directories: integer, exclusions: integer } Standing rule counts. Names remain private.
---@field enabled boolean
---@field runtime "verified"|"unsupported" Main adapter v1 capability only. Worker acknowledgement is required for every job.
---@field agent string Configured candidate. Approval checked at job time.
---@field provider string
---@field model string
---@field requests integer
---@field min_bytes integer
---@field limits louiselm.session.SelectedContentLimits
---@field outcome? louiselm.session.ReaderOutcome

---@class louiselm.session.ReaderChangedEvent: louiselm.session.EventBase
---@field type "reader_changed"
---@field data louiselm.session.ReaderState

---@class louiselm.session.ConfigOptionsChangedEvent: louiselm.session.EventBase
---@field type "config_options_changed"
---@field data louiselm.session.ConfigOption[] Complete supported option state in agent order. Confirmed value changes are queued for persistence before publication; request attribution lives in option_events.

---@class louiselm.session.CommandsChangedData
---@field commands louiselm.session.AvailableCommand[] Complete supported command state in agent order.
---@field diagnostics string[] Messages for advertised entries skipped as malformed.

---@class louiselm.session.CommandsChangedEvent: louiselm.session.EventBase
---@field type "commands_changed"
---@field data louiselm.session.CommandsChangedData

---@class louiselm.session.UsageUpdatedData
---@field context louiselm.session.ContextUsage Current context usage.
---@field cost? louiselm.session.Cost Current cumulative cost, when reported.
---@field cumulative_usage? louiselm.session.CumulativeUsage Latest Session token report, independent of turn Usage.

---@class louiselm.session.UsageUpdatedEvent: louiselm.session.EventBase
---@field type "usage_updated"
---@field data louiselm.session.UsageUpdatedData

---@class louiselm.session.CompactionUpdatedEvent: louiselm.session.EventBase
---@field type "compaction_updated"
---@field data louiselm.session.Compaction Complete owned snapshot, with stable first-seen placement by ID.

---@class louiselm.session.RecordingChangedData
---@field error? louiselm.session.RecordingError Storage failure or unresolved Session Provider; active work continues, new dispatch requires correction/recovery.
---@field pending boolean Whether this registry has unacknowledged writes.

---@class louiselm.session.RecordingChangedEvent: louiselm.session.EventBase
---@field type "recording_changed"
---@field data louiselm.session.RecordingChangedData

---@class louiselm.session.PromptRejectedEvent: louiselm.session.EventBase
---@field type "prompt_rejected"
---@field data { turn_id: string, message: string } Asynchronous admission failure; no ACP prompt was sent.

---@class louiselm.session.PromptDispatchedEvent: louiselm.session.EventBase
---@field type "prompt_dispatched"
---@field data { turn_id: string, prompt: table[], display_text?: string, queue_entry?: louiselm.session.QueueEntry } Local in-memory content accepted by the transport, not proof of peer receipt. The optional caller-owned visible text excludes attached context. Never persisted in admission or usage records.

---@class louiselm.session.AdmissionDecisionEvent: louiselm.session.EventBase
---@field type "admission_decided"
---@field data louiselm.session.AdmissionDecisionData Payload-free selection before configuration, or the incomplete choice when admission terminates early.

---@class louiselm.session.AdmissionDecisionData
---@field turn_id string
---@field origin "auto"|"helper"|"manual"
---@field reason "baseline"|"qualified"|"parent_correlation"|"current_pair"
---@field requested { model?: string|boolean, effort?: string|boolean }
---@field parent_turn_id? string
---@field selection? louiselm.routing.SelectionDecision Exact Auto baseline, workload, approval and separate economic provenance.
---@field recovery? louiselm.session.RoutingRecovery Failed economical attempt behind this continuation; requested/settlement record its effective pair.

---@class louiselm.session.RoutingRecovery
---@field turn_id string Failed economical admission/turn identity; never a request to replay it.
---@field reason "not_sent"|"turn_failed"|"delivery_unknown" Observed local failure, never a correctness judgment.

---@class louiselm.routing.ClassifierScope
---@field provider string Access Provider.
---@field model string Helper Model, independent of the main request.
---@field input_bytes integer Encoded request bytes.
---@field recent_turns integer Complete local exchanges.

---@class louiselm.session.ClassifierState: louiselm.routing.ClassifierScope
---@field classifying boolean Waiting for advice. Scope fields give configured maxima.
---@field usage? louiselm.session.UsageTotals Recorded helper turn only. Missing metrics are unknown.

---@class louiselm.session.ClassifierChangedEvent: louiselm.session.EventBase
---@field type "classifier_changed"
---@field data {turn_id:string} Refresh inspect().classifier on startup or committed usage. The decision arrives on admission_decided.

---@class louiselm.routing.ClassifierReceipt
---@field disclosure? louiselm.routing.ClassifierScope Actual scope at helper dispatch. No proof of Provider receipt.
---@field outcome string Selected, declined or failed classifier attempt.
---@field deadline_ms integer Whole-job local allowance.
---@field elapsed_ms integer Observed monotonic duration.
---@field turn_id? string Join to helper admission, confirmed turn and observed spend. Missing usage is unknown.

---@class louiselm.routing.SelectionDecision
---@field classifier? louiselm.routing.ClassifierReceipt Absent for rules-only admission.
---@field reason "baseline"|"qualified"
---@field requested { model: string, effort?: string }
---@field baseline { model: string, effort?: string }
---@field rule? string Exact rule/workload key, when resolved.
---@field workload? louiselm.routing.ComparisonWorkload
---@field fallback_reason? string Typed reason a configured candidate was not selected.
---@field qualification? { report_id: string, policy_revision: string, revision: integer, approval_revision?: integer }
---@field economic_basis? louiselm.routing.ComparisonEconomics[] Approved figures, not factual usage.
---@field api_for_quota? louiselm.routing.ApiForQuotaAllowance

---@class louiselm.session.AdmissionSettlementEvent: louiselm.session.EventBase
---@field type "admission_settled"
---@field data { turn_id: string, result: "dispatched"|"not_sent"|"cancelled"|"uncertain", requested: { model?: string|boolean, effort?: string|boolean }, confirmed: { model?: string|boolean, effort?: string|boolean }, options: table<string, string|boolean>, requests: table<string, string|number>, reason?: string, elapsed_ms: integer } Payload-free terminal admission result and complete confirmed option tuple.

---@class louiselm.session.QueueChangedEvent: louiselm.session.EventBase
---@field type "queue_changed"
---@field data louiselm.session.QueueState Exact Session queue snapshot; contains submitted content.

---@class louiselm.session.PermissionData
---@field request_id string|number ACP request identifier.
---@field operation louiselm.permission.Request Normalized requested operation.
---@field policy_decision louiselm.permission.Decision Evaluated policy decision.
---@field remembered_decision? "allow" A saved approval that needs review because the Agent offered no one-time grant.
---@field permission_error? string Non-fatal remembered-permission lookup failure.
---@field options unknown[] Agent-advertised response options with distinct, non-empty IDs.
---@field toolCall? table Agent tool call payload.
---@field tool_call? table Alternate Agent tool call spelling.

---@class louiselm.session.PermissionEvent: louiselm.session.EventBase
---@field type "permission_requested"
---@field data louiselm.session.PermissionData
---@field respond fun(result: unknown, error?: louiselm.acp.JsonRpcError): boolean, string? Select one offered ID or cancel. An invalid selection cancels the request and returns false with a reason. For a later decision, take this function during delivery. If a listener throws, only handlers that took it and returned normally can still answer.

---@class louiselm.session.PermissionInvalidEvent: louiselm.session.EventBase
---@field type "permission_invalid"
---@field data { request_id: louiselm.acp.JsonRpcId, message: string } The Session cancelled an invalid offer before policy or review. The turn continues.

---@class louiselm.session.PermissionCancelledData
---@field request_ids (string|number)[] Exact ACP request IDs retired by the Session.

---@class louiselm.session.PermissionCancelledEvent: louiselm.session.EventBase
---@field type "permission_cancelled"
---@field data louiselm.session.PermissionCancelledData Cancellation, failure or Disposal retired these requests without a delivery claim.

---@class louiselm.session.PermissionResolvedEvent: louiselm.session.EventBase
---@field type "permission_resolved"
---@field data louiselm.session.PermissionCancelledData A client answered through the Session responder. Retire these requests and their Attention items.

---@class louiselm.session.QuestionOption
---@field label string Offered answer, preserved verbatim.
---@field description string Meaning of this option.
---@field preview? string Read-only content; returned verbatim for a selected single option.

---@class louiselm.session.Question
---@field question string Question text and wire answer key.
---@field options louiselm.session.QuestionOption[] Offered choices; empty permits freeform only.
---@field multi_select boolean Whether several labels may be selected.

---@class louiselm.session.InteractionData
---@field kind "question"|"plan_review"
---@field request_id louiselm.acp.JsonRpcId Agent request identifier.
---@field session_id string Agent-side Session identifier, distinct from the event's local session_id.
---@field tool_call_id string Tool awaiting the answer.
---@field mode? "default"|"plan" Present for questions.
---@field questions? louiselm.session.Question[] Present for questions, in Agent order.
---@field plan_content? string Optional proposed plan, absent for null.

---@class louiselm.session.QuestionAnnotation
---@field preview? string Verbatim preview of the selected single option.
---@field notes? string Freeform answer or notes.

---@class louiselm.session.QuestionAccepted
---@field outcome "accepted"
---@field answers table<string, string[]> Question text to selected labels; omit unanswered questions. Freeform-only is {"Other"} plus annotation notes.
---@field annotations? table<string, louiselm.session.QuestionAnnotation> Single-selection previews and freeform notes.

---@class louiselm.session.QuestionPartial
---@field outcome "chat_about_this"|"skip_interview" Plan mode only.
---@field partial_answers table<string, string> Question text to label (several labels joined with ", "); freeform-only is "Other", without notes.

---@class louiselm.session.InteractionCancelled
---@field outcome "cancelled"

---@class louiselm.session.PlanReviewResponse
---@field outcome "approved"|"cancelled"|"abandoned"
---@field feedback? string Only valid for cancelled plan reviews.

---@alias louiselm.session.InteractionResponse louiselm.session.QuestionAccepted|louiselm.session.QuestionPartial|louiselm.session.InteractionCancelled|louiselm.session.PlanReviewResponse

---@class louiselm.session.InteractionRequestedEvent: louiselm.session.EventBase
---@field type "interaction_requested"
---@field data louiselm.session.InteractionData Validated, owned snapshot; never persisted by default.
---@field claim fun(owner?: "chat"): boolean Claim asynchronous response ownership during event delivery. Desktop Chat views may share a chat claim; other consumers remain exclusive. Without a claim or synchronous answer, headless behavior cancels both kinds, never approves a plan.
---@field respond fun(result: louiselm.session.InteractionResponse): boolean, string? Validate/send once; malformed answers leave it pending, terminal cleanup makes late responses inert.

---@class louiselm.session.InteractionCancelledData
---@field request_ids (louiselm.acp.JsonRpcId)[] Requests answered by terminal cleanup.

---@class louiselm.session.InteractionCancelledEvent: louiselm.session.EventBase
---@field type "interaction_cancelled"
---@field data louiselm.session.InteractionCancelledData Retire consumer UI without responding again.

---@class louiselm.session.InteractionRetiredEvent: louiselm.session.EventBase
---@field type "interaction_retired"
---@field data louiselm.session.InteractionCancelledData The Session responder is no longer actionable; this does not assert delivery.

---@class louiselm.session.ToolResult
---@field outcome "completed"|"denied"|"failed"|"cancelled" Observed tool outcome, independent of the turn.
---@field reason? "permission_rule"|"auto_mode"|"user_rejected"|"operator"|"policy"|"exit" Structured evidence only.
---@field executed? boolean False for a proven refusal, true for a reported process exit, absent when unknown.
---@field exit_code? integer Reported process exit code, never parsed from text.

---@class louiselm.session.RewoundEvent: louiselm.session.EventBase
---@field type "session_rewound"
---@field data { index: integer, turn: integer, total: integer } First removed entry, first removed prompt and original prompt count.

---@class louiselm.session.GenericEvent: louiselm.session.EventBase
---@field type "chunk"|"user_chunk"|"thought_chunk"|"tool_call_started"|"tool_call_finished"|"turn_done"
---@field tool_result? louiselm.session.ToolResult Present on tool_call_finished, including during load.
---@field data unknown Event-specific payload. For "chunk"/"user_chunk"/"thought_chunk" this is
---the raw ACP `agent_message_chunk`/`user_message_chunk`/`agent_thought_chunk` update;
---"user_chunk" only arrives while replaying a resumed session's history via session/load, never
---for a live turn, while "thought_chunk" carries the agent's reasoning text (live or replayed).

---@class louiselm.session.ListenerFailedEvent: louiselm.session.EventBase
---@field type "listener_failed"
---@field data { event_type: louiselm.session.EventType|"session_observer"|"agent_limits", message: string } One diagnostic per failed delivery, including Session and Account limits observers. Contains no exception text or event payload. The turn continues.

---@class louiselm.session.ErrorEvent: louiselm.session.EventBase
---@field type "error"
---@field data { message: string, resets_at?: number, recovery?: louiselm.session.RoutingRecovery, can_continue?: boolean }
---Agent-reported turn failures emit it before settling
---back to ready/running/waiting_permission and do not emit "turn_done"; transport/protocol
---failures instead leave the Session in error. The prompt callback reports either failure.
---Economical failures also carry `recovery: louiselm.session.RoutingRecovery` and
---`can_continue: boolean`: true permits separately authorized queued work to continue;
---false requires operator recovery of the Agent/Session. No failed prompt is replayed.

---@alias louiselm.session.Event louiselm.session.RewoundEvent|louiselm.session.AnswerSeenEvent|louiselm.session.StateChangedEvent|louiselm.session.ClassifierChangedEvent|louiselm.session.ReaderChangedEvent|louiselm.session.ConfigOptionsChangedEvent|louiselm.session.CommandsChangedEvent|louiselm.session.UsageUpdatedEvent|louiselm.session.CompactionUpdatedEvent|louiselm.session.RecordingChangedEvent|louiselm.session.PromptRejectedEvent|louiselm.session.PromptDispatchedEvent|louiselm.session.AdmissionDecisionEvent|louiselm.session.AdmissionSettlementEvent|louiselm.session.QueueChangedEvent|louiselm.session.PermissionEvent|louiselm.session.PermissionInvalidEvent|louiselm.session.PermissionCancelledEvent|louiselm.session.PermissionResolvedEvent|louiselm.session.InteractionRequestedEvent|louiselm.session.InteractionCancelledEvent|louiselm.session.InteractionRetiredEvent|louiselm.session.ListenerFailedEvent|louiselm.session.ErrorEvent|louiselm.session.GenericEvent

---@alias louiselm.session.EventCallback fun(event: louiselm.session.Event)

---@class louiselm.session.EventEmitter
---@field listeners table<integer, louiselm.session.EventCallback>
---@field order integer[] Listener registration order.
---@field next_id integer Next listener identifier.
---@field on fun(self: louiselm.session.EventEmitter, callback: louiselm.session.EventCallback): fun() Remove the listener.
---@field emit fun(self: louiselm.session.EventEmitter, event: louiselm.session.Event): boolean, boolean Returns whether delivery failed and whether a healthy handler took the permission responder.
---@field clear fun(self: louiselm.session.EventEmitter)

local M = {}
local Emitter = {}
Emitter.__index = Emitter

---Create an event emitter with deterministic listener ordering.
---@return louiselm.session.EventEmitter emitter
function M.new()
  return setmetatable({ listeners = {}, order = {}, next_id = 1 }, Emitter)
end

---Subscribe to session events.
---@param self louiselm.session.EventEmitter
---@param callback louiselm.session.EventCallback Event callback.
---@return fun() unsubscribe Idempotent listener removal function.
function Emitter:on(callback)
  if type(callback) ~= "function" then
    error("session event callback must be a function")
  end
  local id = self.next_id
  self.next_id = id + 1
  self.listeners[id] = callback
  self.order[#self.order + 1] = id
  local active = true
  return function()
    if active then
      active = false
      self.listeners[id] = nil
    end
  end
end

-- An exception can contain arbitrary private data. Do not even stringify it.
local function listener_error()
  return "A Session event listener failed."
end

-- Bind arguments in the caller's closure. Plain Lua 5.1 ignores extra xpcall arguments.
local function call_listener(deliver)
  return xpcall(deliver, listener_error)
end

local function report_failure(emitter, session_id, event_type, failure)
  if failure and event_type ~= "listener_failed" then
    emitter:emit({
      type = "listener_failed",
      session_id = session_id,
      data = { event_type = event_type, message = failure },
    })
  end
end

---Deliver a registry update and report failures once on its source Session.
---@generic T
---@param session louiselm.session.Session
---@param source "session_observer"|"agent_limits"
---@param observers table<T, boolean>
---@param notify fun(observer: T)
function M.notify_observers(session, source, observers, notify)
  local failure
  for observer in pairs(observers) do
    local ok, err = call_listener(function()
      notify(observer)
    end)
    if not ok then
      failure = err
    end
  end
  report_failure(session.emitter, session.state.id, source, failure)
end

-- Chat and Inline take the responder during delivery and present it later.
-- Observers that only inspect the request must not keep a failed handler's
-- request alive. Give each listener a responder we can revoke independently.
---@param callback louiselm.session.EventCallback
---@param event louiselm.session.PermissionEvent
local function deliver_permission(callback, event)
  local taken, failed = false, false
  local function respond(result, err)
    if failed then
      return false, "permission listener failed"
    end
    return event.respond(result, err)
  end
  local delivery = setmetatable({ type = event.type, session_id = event.session_id, data = event.data }, {
    __index = function(_, key)
      if key == "respond" then
        taken = true
        return respond
      end
    end,
  })
  local ok, err = call_listener(function()
    callback(delivery)
  end)
  failed = not ok
  return ok, err, ok and taken
end

---Emit in subscription order. A faulty diagnostic listener cannot trigger another report.
---@param self louiselm.session.EventEmitter
---@param event louiselm.session.Event Event to deliver.
---@return boolean failed
---@return boolean taken
function Emitter:emit(event)
  local failure, taken = nil, false
  for _, id in ipairs(self.order) do
    local callback = self.listeners[id]
    if callback ~= nil then
      local ok, err, claimed
      if event.type == "permission_requested" then
        ok, err, claimed = deliver_permission(callback, event)
        taken = taken or claimed
      else
        ok, err = call_listener(function()
          callback(event)
        end)
      end
      if not ok then
        failure = err
      end
    end
  end
  report_failure(self, event.session_id, event.type, failure)
  return failure ~= nil, taken
end

---Remove all event listeners.
---@param self louiselm.session.EventEmitter
function Emitter:clear()
  self.listeners = {}
  self.order = {}
end

return M
