local Acp = require("louiselm.acp")
local Shared = require("louiselm.session.shared_process")
local Interactions = require("louiselm.acp.interactions")
local Projection = require("louiselm.phone_control.projection")
local PhoneAdmissionGate = require("louiselm.phone_control.admission_gate")
local PhoneInteractionPayload = require("louiselm.phone_control.interaction_payload")
local Permission = require("louiselm.permission")
local Events = require("louiselm.session.events")
local Rewind = require("louiselm.session.rewind")
local TerminalOutput = require("louiselm.session.terminal_output")
local Transcript = require("louiselm.session.transcript")
local History = require("louiselm.session.history")
local Validation = require("louiselm.session.validation")
local Compaction = require("louiselm.session.compaction")
local Provider = require("louiselm.agent.provider")
local Classifier = require("louiselm.routing.classifier")
local Routing = require("louiselm.routing.routing")
local BulkRead = require("louiselm.session.bulk_read")
local SelectedContent = require("louiselm.session.selected_content")
local ResumePermissions = require("louiselm.session.resume_permissions")
local Queue = require("louiselm.session.queue")
local Mcp = require("louiselm.mcp")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@alias louiselm.session.EditOutcome "sent"|"rejected"|"uncertain"|"rewound"

---@class louiselm.session.EditablePrompt
---@field subject string Session incarnation
---@field revision integer History reviewed by the operator
---@field cursor_id string Opaque ACP position
---@field index integer First transcript entry to remove
---@field turn integer One-based prompt number
---@field total integer Prompt count before the cut
---@field text string Visible prompt without newly staged material

---@class louiselm.session.ResumePermissionMode
---@field id string Opaque Agent-advertised replacement mode identifier.
---@field name string Display name; choosing it replaces the saved policy.
---@field description? string Agent-advertised summary of the replacement permissions.

---@alias louiselm.session.Status "starting"|"ready"|"rewinding"|"admitting"|"configuring"|"preparing"|"prompting"|"running"|"waiting_permission"|"cancelling"|"disposing"|"error"|"disposed"
---@alias louiselm.session.Prompt string|table

---@class louiselm.session.TurnIdentity
---@field agent string Configured Agent at prompt start.
---@field provider string Resolved access/quota service at prompt start.
---@field model? string|boolean Advertised Model value, when present; never inferred from its name.
---@field options table<string, string|boolean> Complete supported option tuple at prompt start.

---@class louiselm.session.State
---@field mcp louiselm.session.McpState Safe snapshot of configured MCP servers and ACP forwarding, never connection health.
---@field id string Local session identifier.
---@field name string User-facing session name.
---@field source "new"|"loaded" Whether the session was created or restored.
---@field agent string Named agent definition.
---@field acp_session_id? string Agent-side conversation identifier, once available.
---@field temporary? boolean True for a live-only conversation requested without a Codex transcript.
---@field status louiselm.session.Status Lifecycle state.
---@field rpc_failure? "authentication"|"capacity"|"protocol" Reason for a terminal ACP request failure, without peer text.
---@field stop_recovery? {revision: integer, siblings: string[]} Silent Stop offer and other local Session IDs sharing this process.
---@field disposal_reason? string Operator-facing reason retained after explicit disposal.
---@field working_dir string ACP working directory.
---@field current_turn integer Accepted prompt attempts in this local Session, including failed admission; not durable identity.
---@field turn_identity? louiselm.session.TurnIdentity Owned identity for the latest accepted attempt; later option changes never rewrite it.
---@field turn_options_changed boolean Whether the current/last attempt had confirmed value changes; unsuitable for fixed-option comparisons.
---@field unread_turn_id? string Nonzero 16-byte lowercase hex ID of the unseen live answer.
---@field unread_answer_index? integer One-based transcript entry of that answer, independent of history page sequence.
---@field turn_id? string Durable identity of the latest accepted prompt attempt; independent of local turn ordinal.
---@field recording_error? louiselm.session.RecordingError Storage failure or unresolved current Provider; subsequent dispatch requires recovery.
---@field recording_pending boolean Whether the registry has unacknowledged writes.
---@field config_options louiselm.session.ConfigOption[] Supported agent-advertised options in priority order.
---@field auto_mode? "auto"|"manual" Durable Session authority; absent for ordinary Sessions without routing preferences.
---@field auto_available? boolean Whether this Agent configures a baseline for explicit return to Auto.
---@field manual_pair? { model?: string|boolean, effort?: string|boolean } Whole effective pair protected after an operator option change.
---@field routing_decision? louiselm.session.AdmissionDecisionData Latest published routing decision for this attempt. Requested options may still be unconfirmed.
---@field classifier? louiselm.session.ClassifierState Standing conversation grant, separate from Reader.
---@field reader? louiselm.session.ReaderState
---@field reader_outcome? louiselm.session.ReaderOutcome Automatic reader decision or last job in this turn. Absent usage is unknown.
---@field routing_recovery? louiselm.session.RoutingRecovery Next authorized continuation uses baseline in Auto; retained until a continuation completes.
---@field context? louiselm.session.ContextUsage Latest agent-reported context state.
---@field cost? louiselm.session.Cost Latest agent-reported cumulative cost.
---@field cumulative_usage? louiselm.session.CumulativeUsage Latest Session token report, independent of turn Usage.
---@field usage? louiselm.session.TurnUsage Measured calls or legacy usage for the last settled turn.
---@field activity? string Current generic tool activity.
---@field plan? {completed: integer, total: integer, step?: string, active: boolean} Latest progress with the first active or pending step.
---@field session_failure? louiselm.session.SessionFailure Latest Agent-provided Session failure status.
---@field queue_blocker? "paused"|"uncertain" Queue pause or uncertain outcome, without the queued content.
---@field resume_permission_modes? louiselm.session.ResumePermissionMode[] Explicit replacement choices after a refused load; no mode has been selected.
---@field skills_policy louiselm.skills.Policy Effective session-static Agent Skills policy.
---@field embedded_context boolean Whether the Agent accepts embedded resource prompt context.
---@field commands louiselm.session.AvailableCommand[] Latest agent-advertised commands, replaced wholesale on each update.
---@field compactions louiselm.session.Compaction[] Compaction snapshots in first-seen order, including replay.

---@class louiselm.session.McpState
---@field servers louiselm.mcp.Summary[] Names and transports only; never commands, URLs, arguments or credentials.
---@field status "disabled"|"configured"|"sent"|"rejected" Whether the frozen selection was forwarded over ACP.
---@field error? string Safe startup failure without peer payloads.

---@class louiselm.session.AvailableCommand
---@field name string Command name as advertised by the agent.
---@field description string Human-readable command description.

---@class louiselm.session.Options
---@field delegated? boolean Mark an ordinary worker eligible for the Agent's opt-in process sharing.
---@field cwd? string Working directory for the ACP session.
---@field env? table<string, string> Per-Session Agent process environment overrides. LOUISELM_AGENT_NAME and LOUISELM_SESSION_HANDLE are reserved.
---@field name? string Display name. Saved locally except on temporary Sessions.
---@field temporary? boolean Only for creation. Require advertised Codex ephemeral support and omit the Codex transcript. No Resume.
---@field on_event? louiselm.session.EventCallback Initial event listener.
---@field selected_content? louiselm.session.SelectedContentLimits Immutable tool-less one-attempt contract; unsupported Agents fail before session/new.
---@field resume_mode? string Explicit replacement permission mode for a load only; the Agent must acknowledge it. Never inferred from defaults.
---@field disable_mcp? boolean Suppress LouiseLM-supplied MCP servers, for example during transcript replay. Does not control Agent-native configuration.
---@field permission_policy? louiselm.permission.Policy Policy for agent-requested operations.
---@field permission_store? louiselm.permission.Store Remembered-permission owner.
---@field schedule? fun(delay_ms: integer, callback: fun()) Testable scheduling boundary; defaults to `vim.defer_fn`.
---@field start_timeout_ms? integer Startup inactivity-check interval in milliseconds; defaults to 20000. A full interval without progress fails startup.

---@class louiselm.session.PermissionEntry
---@field data table ACP permission request parameters enriched with louiselm metadata.
---@field respond fun(result: unknown, rpc_error?: louiselm.acp.JsonRpcError): boolean, string? Raw ACP responder.
---@field answered boolean Whether a response was already written for this request.

---@class louiselm.session.InteractionEntry
---@field data louiselm.session.InteractionData Owned request retained for response validation.
---@field respond fun(result: unknown): boolean, string? Raw ACP responder.
---@field answered boolean Whether terminal ownership was settled, including a failed write.
---@field claimed boolean Whether an asynchronous consumer owns the response.
---@field claim_owner? "chat" Whether the claim is shared by desktop Chat views.
---@field event? louiselm.session.InteractionRequestedEvent Live request for newly attached views.
---@field history_first? integer First bounded history entry belonging to this exact request.
---@field history_last? integer Last bounded history entry belonging to this exact request.
---@field history_incomplete? boolean Whether its display projection omitted information.

---@class louiselm.session.Session
---@field reader_policy? louiselm.session.ReaderPolicy
---@field read_turn? louiselm.session.ReadTurn
---@field state louiselm.session.State Internal mutable state.
---@field emitter louiselm.session.EventEmitter Event subscribers.
---@field recent louiselm.routing.Recent Bounded local classifier context.
---@field classifier_clock? louiselm.routing.ClassifierClock Monotonic deadline source.
---@field helper_revision? integer Approved main choices to recheck at classifier transport.
---@field rewind_pending? { choice: louiselm.session.EditablePrompt, callback: fun(outcome: louiselm.session.EditOutcome), cut?: boolean }
---@field edit_resend fun(self: louiselm.session.Session, choice: louiselm.session.EditablePrompt, text: string, callback: fun(outcome: louiselm.session.EditOutcome)): boolean, string?
---@field cursors louiselm.session.Cursors
---@field editable_prompts fun(self: louiselm.session.Session): louiselm.session.EditablePrompt[]
---@field terminal_output? louiselm.session.TerminalOutput Negotiated command output owned by this Session.
---@field transcript louiselm.session.Transcript Conversation owned for this Session's lifetime.
---@field history louiselm.session.History Bounded projection of this Session's owned conversation.
---@field client louiselm.acp.Client? ACP client.
---@field shared_member? louiselm.session.SharedMember Internal registration for a delegated worker sharing its ACP connection.
---@field stop_watch? {progress?: boolean, revision?: integer} Owned by one pending Stop.
---@field stop_revision? integer Distinguishes successive offers even within one turn.
---@field attention_stop_verified fun(self: louiselm.session.Session): boolean Confirmed process exit.
---@field acp_session_id string? Agent-side session identifier.
---@field load_session_id string? Agent-side session identifier to load.
---@field routing_read? fun() Cancel a pending routing preference read.
---@field name_read? fun() Cancel a pending custom name read.
---@field custom_name? string Explicit name supplied during this live Session, taking precedence over a pending restore.
---@field prompt_callback? fun(result: unknown, error?: string, peer_ended?: boolean) Current prompt completion callback. `peer_ended` is true only when the Agent itself ended the turn with an error.
---@field admission? louiselm.session.Admission Admission ownership until a terminal settlement.
---@field recording_turn? { id: string, sequence: integer, finished: boolean, dispatched: boolean, peer_response?: boolean, calls?: louiselm.session.TurnUsage|false } Active recording identity and measured calls.
---@field identity_handle? string Random handle for the dedicated Agent process, valid only during this Session.
---@field option_observer_id string Random identity of this live observation stream.
---@field option_sequence integer Number of confirmed value transitions observed outside replay.
---@field transcript_turn integer Observed replay turns plus locally dispatched prompts, excluding unsent attempts.
---@field replay_user_open boolean Consecutive historical user chunks belong to one prompt.
---@field attribution_error? louiselm.session.RecordingError Unresolved current Provider; cleared only by a confirmed correction.
---@field ready_callback? fun(session: louiselm.session.Session?, error?: string) Session startup callback.
---@field ready_callback_called boolean Whether startup callback ran.
---@field answering_id? string Prompt or autonomous work eligible to produce a live answer.
---@field answering_index? integer Last assistant entry produced by this work.
---@field mark_answer_seen fun(self: louiselm.session.Session, turn_id: string): boolean Acknowledge only this still-unread answer.
---@field turn_done_turn integer? Turn for which the completion event was emitted.
---@field codex_turn_failed? boolean Active prompt received systemError before its terminal response.
---@field pending_limit? louiselm.session.SessionFailure Unconfirmed rejection for the current work only.
---@field agent_running? boolean Agent-reported processing, independent of the client prompt response; nil until observed.
---@field owner louiselm.session.Registry Registry that owns this session.
---@field definition louiselm.agent.Definition Agent process definition.
---@field options louiselm.session.Options Session options.
---@field mcp_servers louiselm.mcp.WireServer[] Owned ACP configuration; never included in inspectable state or recordings.
---@field permission_policy louiselm.permission.Policy Policy for agent-requested operations.
---@field permission_store louiselm.permission.Store Remembered-permission owner.
---@field schedule fun(delay_ms: integer, callback: fun()) Testable scheduling boundary.
---@field start_timeout_ms integer Startup inactivity-check interval in milliseconds.
---@field package start_progress integer Progress observed while starting.
---@field stderr_buffer string Recent stderr output from the agent process, most-recent-last.
---@field rejected_tools table<string, "operator"|"policy"> Sent refusals awaiting the matching tool result this turn.
---@field permission_active? louiselm.session.PermissionEntry Permission request published for a decision.
---@field permission_event? louiselm.session.PermissionEvent Live request for newly attached views.
---@field permission_queue louiselm.session.PermissionEntry[] Permission requests waiting for the active one.
---@field interactions louiselm.session.InteractionEntry[] Pending vendor interactions, in arrival order.
---@field queue? louiselm.session.Queue Session-owned submitted instructions.
---@field queue_pause_reason? string Pause retained if a queue identity could not yet be allocated.
---@field chat_views? table<table, louiselm.ui.Chat> Attached desktop view owners.
---@field turn_config_id? string Identity of the last dispatched turn.
---@field turn_config_options? louiselm.session.ConfigOption[] Advertisement used for the last dispatched turn.
---@field disposal_callbacks? louiselm.session.DisposalCallback[] In-flight Disposal observers.
---@field disposal_local_failure? string A prior local shutdown failure cannot be hidden by a retry.
---@field start fun(self: louiselm.session.Session): boolean, string?
---@field on fun(self: louiselm.session.Session, callback: louiselm.session.EventCallback): fun()
---@field inspect fun(self: louiselm.session.Session): louiselm.session.State
---@field read_history fun(self: louiselm.session.Session, request: louiselm.session.HistoryRequest, callback: louiselm.session.HistoryCallback): fun()
---@field usage_history fun(self: louiselm.session.Session, callback: louiselm.session.UsageHistoryCallback)
---@field option_usage fun(self: louiselm.session.Session, option_id: string, callback: louiselm.session.OptionUsageCallback)
---@field set_name fun(self: louiselm.session.Session, name: string): boolean, string? Rename the session.
---@field prompt fun(self: louiselm.session.Session, prompt: louiselm.session.Prompt, callback?: fun(result: unknown, error?: string, peer_ended?: boolean), correlation?: louiselm.routing.SubmissionMetadata, display_text?: string, before_dispatch?: fun(turn_id: string): boolean, string?): string?, string?
---@field prompt_phone fun(self: louiselm.session.Session, text: string, gate: table, callback?: fun(result: unknown, error?: string, peer_ended?: boolean), identity?: table): string?, string? Admit phone text through the registered one-use gate.
---@field phone_subjects? table<string, string> Every phone subject and controller bound to this live Session.
---@field phone_queue_authorizers? table<table, fun(entry: table, deliver: fun(gate: table?, done?: fun(sent: boolean))): boolean> Live receiver checks for an admitted phone queue entry.
---@field answer_phone fun(self: louiselm.session.Session, subject: string, revision: integer, sequence: integer, option_index: integer|string, gate: table): string, string? Answer an exact displayed interaction through the registered gate. Success means local transport acceptance only.
---@field queue_inspect fun(self: louiselm.session.Session): louiselm.session.QueueState
---@field enqueue fun(self: louiselm.session.Session, prompt: louiselm.session.Prompt, callback: fun(id: string?, error_message?: string), correlation?: louiselm.routing.SubmissionMetadata, display_text?: string, contexts?: table[]): boolean, string?
---@field queue_cancel fun(self: louiselm.session.Session, id: string, revision: integer, callback: fun(changed: boolean, error_message?: string)): boolean, string?
---@field queue_move fun(self: louiselm.session.Session, id: string, position: integer, revision: integer, callback: fun(changed: boolean, error_message?: string)): boolean, string?
---@field queue_replace fun(self: louiselm.session.Session, id: string, revision: integer, prompt: louiselm.session.Prompt, callback: fun(changed: boolean, error_message?: string), correlation?: louiselm.routing.SubmissionMetadata, display_text?: string, contexts?: table[]): boolean, string?
---@field queue_continue fun(self: louiselm.session.Session, revision: integer, callback: fun(changed: boolean, error_message?: string)): boolean, string? Resume a reviewed queue. A held unsent instruction keeps its context and goes first. The callback confirms the queue change, not dispatch.
---@field queue_resolve_active fun(self: louiselm.session.Session, id: string, revision: integer, choice: "drop"|"resend", callback: fun(changed: boolean, error_message?: string)): boolean, string?
---@field queue_phone fun(self: louiselm.session.Session, request: table, revision: integer, gate: table, identity: table, callback: fun(changed: boolean, error_message?: string)): boolean, string? Apply a reviewed phone queue action through its registered gate.
---@field set_reader fun(self: louiselm.session.Session, enabled: boolean): boolean, string?
---@field set_auto fun(self: louiselm.session.Session, enabled: boolean, callback?: fun(error?: string)): boolean, string?
---@field cancel fun(self: louiselm.session.Session): boolean, string?
---@field stop fun(self: louiselm.session.Session, turn_id: string): boolean, string? Stop an exact reviewed turn.
---@field stop_and_send fun(self: louiselm.session.Session, turn_id: string, prompt: louiselm.session.Prompt, callback: fun(id: string?, error_message?: string), correlation?: louiselm.routing.SubmissionMetadata, display_text?: string, contexts?: table[]): boolean, string? Reserve one replacement and stop the exact turn.
---@field set_config_option fun(self: louiselm.session.Session, id: string, value: string|boolean, callback?: fun(options: louiselm.session.ConfigOption[]?, error?: string)): string|number?, string?
---@field set_config_option_phone fun(self: louiselm.session.Session, id: string, value: string|boolean, gate: table?, callback: fun(options: louiselm.session.ConfigOption[]?, error?: string)): string|number?, string?, boolean? Submit a reviewed phone option through its one-use gate.
---@field dispose fun(self: louiselm.session.Session, reason?: string, callback?: louiselm.session.DisposalCallback): boolean, string?
---@field abandon fun(self: louiselm.session.Session): boolean, string? Stop this editor's Session while retaining its saved queue.

---@alias louiselm.session.UnfencedRelease fun(): boolean, string?
---@alias louiselm.session.DisposalCallback fun(disposed: boolean, error_message?: string, release_unfenced?: louiselm.session.UnfencedRelease)

-- ACP `RequestError.resourceNotFound`: the agent-side session store no longer
-- has this session id, distinct from any other session/load failure mode.
local ACP_RESOURCE_NOT_FOUND = -32002

-- A hung agent process (or a proxy wrapping one) never exits and never speaks
-- ACP: without a bound, a Session stuck "starting" stays there forever with
-- no error (louiselm-8hau).
local DEFAULT_START_TIMEOUT_MS = 20000
local STOP_CHECK_MS = 5000

-- Keep only the most recent stderr output so an agent that prints
-- continuously cannot grow this without bound; the failure text that matters
-- is almost always the last thing printed before exit.
local STDERR_BUFFER_LIMIT = 4096

local M = {}
local Session = {}
Session.__index = Session

---@class louiselm.session.Admission
---@field id string
---@field origin "auto"|"helper"|"manual"
---@field requested { model?: string|boolean, effort?: string|boolean }
---@field requests table<string, string|number>
---@field started_at integer
---@field in_flight boolean
---@field cancelled boolean
---@field settled boolean
---@field guard? { definition: louiselm.agent.Definition, revision?: integer, context_changed?: boolean, expected_options?: table<string, string|boolean> } Owned Auto selection snapshot; never persisted.
---@field decision louiselm.session.AdmissionDecisionData Owned pending or final decision.
---@field stop_classifier? fun(reason:string) Revoke pending advice and release its Session.
---@field reader_disabled? boolean Reader was switched off before dispatch.
---@field reader_workload? string Submission match frozen before asynchronous routing. Never persisted.
---@field cancel_usage? fun() Retire the exact helper turn read on replacement or Disposal.
---@field classifier_usage? louiselm.session.UsageTotals
---@field decision_recorded boolean Whether its immutable decision has been published.
---@field display_text? string Caller-owned visible prompt, distinct from attached context.

---@param options louiselm.session.ConfigOption[]
---@param category string
---@return louiselm.session.ConfigOption?
local function category_option(options, category)
  for _, option in ipairs(options) do
    if option.category == category then
      return option
    end
  end
end

---@param self louiselm.session.Session
---@return { model?: string|boolean, effort?: string|boolean }
local function current_pair(self)
  local model = category_option(self.state.config_options, "model")
  local effort = category_option(self.state.config_options, "thought_level")
  return { model = model and model.current_value, effort = effort and effort.current_value }
end

---@return string? id
---@return string? error_message
local function random_id()
  local bytes, err = nvim.uv.random(16)
  if bytes == nil then
    return nil, "could not allocate random identity: " .. tostring(err)
  end
  if bytes == string.rep("\0", 16) then
    return nil, "could not allocate nonzero identity"
  end
  return (bytes:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end))
end

-- Claude's SDK default for recent models streams signature-only "thinking"
-- blocks (`display = "omitted"`, empty text), so a Claude Session never shows
-- a `[thinking]` fold unless something requests summarized display.
--
-- Sent to every Agent, not just a Claude-shaped one. `_meta` is ACP's
-- extensibility namespace: the schema types it as an open record of arbitrary
-- keys and the protocol requires that "implementations MUST NOT make
-- assumptions about values at these keys", so a vendor-namespaced
-- `claudeCode` entry is exactly what a non-Claude Agent is obliged to ignore.
--
-- Gating this on `transcript_layout == "claude"` was tried first and shipped
-- inert (louiselm-5tuq): that field is an optional Provenance hint whose
-- absence `session/locator.lua` treats as "search every layout", so the
-- ordinary configuration that omits it silently lost the feature with no
-- diagnostic. Keying off the agent's config name is worse still, since those
-- are arbitrary user labels rather than identity (louiselm-h00g).
local CLAUDE_THINKING_DEFAULT = { type = "adaptive", display = "summarized" }

---@param definition louiselm.agent.Definition
---@return table meta
local function session_meta(definition)
  local options = definition.options
  local meta = type(options) == "table" and options._meta or nil
  local result = nvim.deepcopy(meta) or {}
  local claude_code = result.claudeCode
  local claude_options = type(claude_code) == "table" and claude_code.options or nil
  if type(claude_options) == "table" and claude_options.thinking ~= nil then
    return result
  end
  result.claudeCode = result.claudeCode or {}
  result.claudeCode.options = result.claudeCode.options or {}
  result.claudeCode.options.thinking = CLAUDE_THINKING_DEFAULT
  return result
end

-- A JSON-RPC error can echo credentials or prompt text in either field.
-- Use the code and only recognize known reasons. Never copy peer prose.
local RPC_REASONS = {
  [-32700] = "Parse error",
  [-32600] = "Invalid request",
  [-32601] = "Method not found",
  [-32602] = "Invalid parameters",
  [-32603] = "Internal error",
}

---Return a safe reason and recovery category for a validated ACP error.
---@param err louiselm.acp.JsonRpcError
---@return string reason
---@return "authentication"|"capacity"|"protocol" kind
function M.rpc_reason(err)
  local message = err.message:sub(1, 256):lower()
  if err.code == -32000 or message == "authentication required" then
    return "Authentication required", "authentication"
  end
  if message:find("at capacity", 1, true) or message:find("no capacity", 1, true) or message:match("^capacity") then
    return "Agent at capacity", "capacity"
  end
  if message == "agent selected an unsupported acp protocol version" then
    return "Agent selected an unsupported ACP protocol version", "protocol"
  end
  return RPC_REASONS[err.code] or ("ACP error " .. err.code), "protocol"
end

-- A shared worker can still own the writer after acknowledging session/close.
-- Recognize the refusal without copying any part of the error into the notice.
local function writer_conflict(err, session_id)
  if type(err) ~= "table" or type(err.data) ~= "table" then
    return false
  end
  local data = err.data
  if data.threadId ~= nil and data.threadId ~= session_id then
    return false
  end
  if data.reason ~= nil then
    return err.code == -32600 and data.reason == "thread_active_writer"
  end
  return err.code == -32603
    and err.message == "Internal error"
    and type(data.details) == "string"
    and data.details:match("^thread %S+ already has an active writer$") ~= nil
end

-- Use the identity selected for Resume. Discovery IDs are opaque, so only
-- display bounded, unambiguous identifiers in the startup diagnostic.
local function writer_conflict_message(agent, session_id)
  local subject = "This Session"
  if #agent + #session_id <= 256 and agent:match("^[%w_.-]+$") and session_id:match("^[%w_.-]+$") then
    subject = "Session " .. agent .. "/" .. session_id
  end
  return subject
    .. " is still in use. Close it in the other client before resuming. If you just closed a shared worker, retry in about a minute"
end

-- Claude v1 reports a refusal as failed. Use only explicit non-execution
-- kinds and successfully sent decisions for this call, never tool output text.
local REFUSALS = {
  ["permission-rule"] = "permission_rule",
  ["user-rejected"] = "user_rejected",
  ["automode-blocked"] = "auto_mode",
}

---@param self louiselm.session.Session
---@param update table
---@return louiselm.session.ToolResult
local function tool_result(self, update)
  local id = update.toolCallId or update.tool_call_id
  local rejected = self.rejected_tools[id]
  if type(id) == "string" then
    self.rejected_tools[id] = nil
  end
  local meta = update._meta
  local claude = type(meta) == "table" and meta.claudeCode
  local kind = type(claude) == "table" and claude.nonExecutionKind
  local reason = rejected or REFUSALS[kind]
  if update.status == "failed" and reason then
    return { outcome = "denied", reason = reason, executed = false }
  end
  local output = update.rawOutput
  local code = type(output) == "table" and output.exit_code or nil
  local terminal = type(meta) == "table" and meta.terminal_exit
  if type(terminal) == "table" and type(id) == "string" and terminal.terminal_id == id and not claude then
    -- Claude AIR can synthesize 1 on refusal. Only use a matching command exit.
    code = terminal.exit_code
  end
  if type(code) == "number" and code % 1 == 0 and code >= -2147483648 and code <= 2147483647 then
    return { outcome = update.status, reason = "exit", exit_code = code, executed = true }
  end
  return { outcome = update.status }
end

---@param self louiselm.session.Session
---@param event_type louiselm.session.EventType
---@param data unknown
---@param respond? fun(result: unknown, error?: louiselm.acp.JsonRpcError): boolean, string?
local function emit(self, event_type, data, respond)
  if
    self.state.status == "disposed"
    and event_type ~= "interaction_cancelled"
    and event_type ~= "permission_cancelled"
    and not (event_type == "state_changed" and type(data) == "table" and data.status == "disposed")
  then
    return
  end
  if event_type == "tool_call_finished" and type(data) == "table" then
    if self.terminal_output and type(data.toolCallId) == "string" then
      self.terminal_output.streams[data.toolCallId] = nil
    end
    self.emitter:emit({
      type = event_type,
      session_id = self.state.id,
      data = data,
      tool_result = tool_result(self, data),
    })
  elseif respond ~= nil then
    self.emitter:emit({ type = event_type, session_id = self.state.id, data = data, respond = respond })
  else
    self.emitter:emit({ type = event_type, session_id = self.state.id, data = data })
  end
end

---@param self louiselm.session.Session
---@param cancel boolean Send cancellation replies while the transport is still available.
---@return string? failure First write failure, after retiring every request.
local function retire_permissions(self, cancel)
  local outstanding = self.permission_queue
  local active = self.permission_active
  self.permission_queue = {}
  self.permission_active = nil
  self.permission_event = nil
  if active ~= nil then
    table.insert(outstanding, 1, active)
  end
  local request_ids, failure = {}, nil
  for _, entry in ipairs(outstanding) do
    if not entry.answered then
      entry.answered = true
      if cancel then
        local sent, err = entry.respond({ outcome = { outcome = "cancelled" } })
        if not sent then
          failure = failure or err or "could not cancel ACP permission request"
        end
      end
      request_ids[#request_ids + 1] = entry.data.request_id
    end
  end
  if #request_ids > 0 then
    emit(self, "permission_cancelled", { request_ids = request_ids })
  end
  return failure
end

---@param self louiselm.session.Session
---@param data string Raw stderr chunk from the agent process.
local function buffer_stderr(self, data)
  local combined = self.stderr_buffer .. data
  if #combined > STDERR_BUFFER_LIMIT then
    combined = combined:sub(#combined - STDERR_BUFFER_LIMIT + 1)
  end
  self.stderr_buffer = combined
end

---@param self louiselm.session.Session
---@param status louiselm.session.Status
local function set_status(self, status)
  if self.state.status == status then
    return
  end
  local previous_status = self.state.status
  self.stop_watch = nil
  self.state.status = status
  local completed
  if status == "ready" then
    local failure = self.state.session_failure
    if self.answering_id and self.answering_index and not (failure and failure.severity == "error") then
      completed = self.answering_id
      self.state.unread_turn_id = completed
      self.state.unread_answer_index = self.answering_index
      -- A later chunk cannot extend the already completed entry.
      self.transcript.break_text = true
    end
    self.answering_id, self.answering_index = nil, nil
  elseif status == "disposed" or status == "disposing" then
    self.state.rpc_failure = nil
    self.state.unread_turn_id, self.state.unread_answer_index = nil, nil
  end
  if status == "disposed" or status == "disposing" or status == "error" or status == "cancelling" then
    self.answering_id, self.answering_index = nil, nil
    BulkRead.stop(self)
  end
  emit(
    self,
    "state_changed",
    { status = status, previous_status = previous_status, activity = self.state.activity, unread_turn_id = completed }
  )
end

-- One timer per pending Stop, even if the Agent streams while winding down.
-- Silence is never proof of cancellation. Only offer a choice.
---@param self louiselm.session.Session
local function watch_stop(self)
  if self.state.status ~= "cancelling" then
    return
  end
  local watch = {}
  self.stop_watch = watch
  local function check()
    if self.stop_watch ~= watch then
      return
    end
    if watch.progress then
      watch.progress = false
      self.schedule(STOP_CHECK_MS, check)
      return
    end
    self.stop_revision = (self.stop_revision or 0) + 1
    watch.revision = self.stop_revision
    emit(self, "state_changed", { status = "cancelling", activity = self.state.activity })
  end
  self.schedule(STOP_CHECK_MS, check)
end

---@param self louiselm.session.Session
local function stop_progress(self)
  local watch = self.stop_watch
  if watch and watch.revision then
    watch_stop(self)
    emit(self, "state_changed", { status = "cancelling", activity = self.state.activity })
  elseif watch then
    watch.progress = true
  end
end

---@type fun(self: louiselm.session.Session, result: "dispatched"|"not_sent"|"cancelled"|"uncertain", reason?: string)
local settle_admission

---@type fun(self: louiselm.session.Session, reason: "not_sent"|"turn_failed"|"delivery_unknown")
local recover_economical

---@param self louiselm.session.Session
---@return boolean cleared
local function clear_session_failure(self)
  self.pending_limit = nil
  if self.state.session_failure == nil then
    return false
  end
  self.state.session_failure = nil
  return true
end

---@param self louiselm.session.Session
---@param kind "dispatch"|"cost"|"cancel_requested"|"outcome"
---@param data table Normalized metadata only.
local function record_observation(self, kind, data)
  local turn = self.recording_turn
  if turn == nil or turn.finished then
    return
  end
  turn.sequence = turn.sequence + 1
  if kind == "outcome" then
    turn.finished = true
    turn.peer_response = data.peer_response == true
    -- RPC errors and disposal can end a measured turn without a prompt result.
    data.usage = data.usage or turn.calls or nil
    self.state.usage = data.usage
  end
  self.state.recording_pending = true
  local observation = {
    turn_id = turn.id,
    sequence = turn.sequence,
    kind = kind,
    observed_at = tostring(os.date("!%Y-%m-%dT%H:%M:%SZ")),
    data = data,
  }
  self.owner.recording:append(observation, nil, kind == "outcome" and turn.dispatched)
end

---Retire ownership before any write or event can reenter the Session. A dead transport
---cannot receive the cancellation, but consumers must still retire their authority.
---@param self louiselm.session.Session
---@return string? error_message First cancellation write failure, without request content.
local function cancel_interactions(self)
  local outstanding = self.interactions
  self.interactions = {}
  local request_ids, failure = {}, nil
  for _, entry in ipairs(outstanding) do
    if not entry.answered then
      entry.answered = true
      request_ids[#request_ids + 1] = entry.data.request_id
    end
  end
  for _, entry in ipairs(outstanding) do
    local sent, err = entry.respond({ outcome = "cancelled" })
    if not sent then
      failure = failure or err or "could not cancel xAI interaction"
    end
  end
  if #request_ids > 0 then
    emit(self, "interaction_cancelled", { request_ids = request_ids })
  end
  return failure
end

---@param self louiselm.session.Session
---@param message string
---@param details? {peer_response?: boolean, safe_startup?: boolean, rpc_failure?: "authentication"|"capacity"|"protocol"}
local function fail(self, message, details)
  if self.state.status == "disposed" or self.state.status == "disposing" or self.state.status == "error" then
    return
  end
  local peer_response = details and details.peer_response
  local private_startup = self.state.status == "starting" and #self.mcp_servers > 0
  if private_startup and (self.state.mcp.error ~= nil or not (details and details.safe_startup)) then
    self.state.mcp.status = "rejected"
    message = self.state.mcp.error
      or "Session startup failed with configured MCP servers; check Agent and server configuration"
    self.state.mcp.error = message
  end
  local turn = self.recording_turn
  recover_economical(
    self,
    turn ~= nil and turn.dispatched and (peer_response and "turn_failed" or "delivery_unknown") or "not_sent"
  )
  if self.admission ~= nil and not self.admission.settled then
    settle_admission(
      self,
      "uncertain",
      self.admission.origin == "auto" and "configuration_unknown" or "delivery_unknown"
    )
    if self.state.status == "disposed" then
      return
    end
  end
  record_observation(self, "outcome", { outcome = "failed", peer_response = peer_response == true })
  clear_session_failure(self)
  local pending = self.rewind_pending
  self.rewind_pending = nil
  self.state.rpc_failure = details and details.rpc_failure
  set_status(self, "error")
  if pending then
    pending.callback("uncertain")
  end
  local interaction_error = cancel_interactions(self)
  if interaction_error ~= nil then
    message = message .. "; interaction cleanup failed" .. (private_startup and "" or ": " .. interaction_error)
  end
  local permission_error = retire_permissions(self, self.shared_member ~= nil)
  if permission_error ~= nil then
    message = message .. "; permission cleanup failed" .. (private_startup and "" or ": " .. permission_error)
  end
  local client = self.client
  if self.shared_member then
    Shared.release(self.shared_member, function(err)
      self.disposal_local_failure = self.disposal_local_failure or err
    end)
  elseif client ~= nil then
    local closed, close_error = client:close()
    if not closed then
      message = message
        .. "; ACP cleanup failed"
        .. (private_startup and "" or ": " .. (close_error or "unknown error"))
    end
  end
  local prompt_callback = self.prompt_callback
  self.prompt_callback = nil
  emit(
    self,
    "error",
    { message = message, recovery = nvim.deepcopy(self.state.routing_recovery), can_continue = false }
  )
  if prompt_callback ~= nil then
    prompt_callback(nil, message)
  end
  if not self.ready_callback_called then
    self.ready_callback_called = true
    local callback = self.ready_callback
    if callback ~= nil then
      callback(nil, message)
    end
  end
end

-- Only locally constructed diagnostics without peer or process text use this path.
local function fail_local(self, message)
  fail(self, message, { safe_startup = true })
end

-- Malformed results have no useful peer error code. Record a terminal
-- prompt response only when that request actually returned.
local function fail_protocol(self, message, peer_response)
  fail(self, message, { safe_startup = true, peer_response = peer_response, rpc_failure = "protocol" })
end

local function fail_request(self, method, err)
  local reason, kind = M.rpc_reason(err)
  fail(
    self,
    "ACP " .. method .. " failed: " .. reason,
    { rpc_failure = kind, peer_response = method == "session/prompt" }
  )
end

---@param self louiselm.session.Session
---@return boolean active
local function prompt_active(self)
  return self.state.status == "prompting"
    or self.state.status == "waiting_permission"
    or self.state.status == "cancelling"
end

---@param self louiselm.session.Session
---@return louiselm.session.Status
local function settled_status(self)
  return self.agent_running and "running" or "ready"
end

---@param self louiselm.session.Session
---@param result unknown
---@param turn_error? string Failed turn diagnostic; the ACP connection remains usable.
local function complete_turn(self, result, turn_error)
  if self.state.status == "disposed" or self.state.status == "disposing" or self.state.status == "error" then
    return
  end
  BulkRead.stop(self)
  local completing = self.turn_done_turn ~= self.state.current_turn
  self.turn_done_turn = self.state.current_turn
  local interaction_error = cancel_interactions(self)
  if interaction_error ~= nil then
    fail(self, interaction_error)
    return
  end
  if self.state.status == "disposed" or self.state.status == "error" then
    return
  end
  local callback = self.prompt_callback
  self.prompt_callback = nil
  if completing then
    if turn_error or (type(result) == "table" and result.stopReason == "cancelled") then
      self.answering_id, self.answering_index = nil, nil
    end
    if turn_error ~= nil then
      emit(self, "error", {
        message = turn_error,
        resets_at = self.state.session_failure and self.state.session_failure.resets_at,
        recovery = nvim.deepcopy(self.state.routing_recovery),
        can_continue = self.state.routing_recovery ~= nil,
      })
      if self.state.status == "disposed" or self.state.status == "error" then
        return
      end
    else
      clear_session_failure(self)
    end
    if self.permission_active == nil and #self.permission_queue == 0 then
      set_status(self, settled_status(self))
    else
      set_status(self, "waiting_permission")
    end
    if turn_error == nil then
      emit(self, "turn_done", result)
    end
  end
  if callback ~= nil and self.state.status ~= "disposed" then
    -- An error reply, or a result with a readable stop reason, proves that the
    -- Agent ended the turn. A failure label on a malformed result does not.
    local peer_ended = turn_error ~= nil and (type(result) ~= "table" or type(result.stopReason) == "string")
    callback(turn_error == nil and result or nil, turn_error, peer_ended or nil)
  end
end

---@param self louiselm.session.Session
---@param message string Sanitized admission error.
local function reject_prompt(self, message, reason)
  recover_economical(self, "not_sent")
  record_observation(self, "outcome", { outcome = "not_sent", peer_response = false })
  local admission = self.admission
  if admission ~= nil and not admission.settled then
    settle_admission(self, "not_sent", reason or "admission_rejected")
  end
  local completion = self.prompt_callback
  local turn_id = self.state.turn_id
  self.prompt_callback = nil
  if admission == nil then
    set_status(self, settled_status(self))
  end
  emit(self, "prompt_rejected", { turn_id = turn_id, message = message })
  if admission ~= nil then
    if self.state.status == "disposed" or self.state.status == "error" then
      return
    end
    set_status(self, settled_status(self))
  end
  if completion then
    completion(nil, message)
  end
end

---@param options louiselm.session.ConfigOption[]
---@return table<string, string|boolean>
local function option_values(options)
  local values = {}
  for _, option in ipairs(options) do
    values[option.id] = option.current_value
  end
  return values
end

-- The decision write follows the helper outcome in the same store. Read its
-- committed observations once, without delaying admission or estimating spend.
---@param self louiselm.session.Session
---@param admission louiselm.session.Admission
---@return louiselm.session.RecordingCallback?
local function classifier_usage(self, admission)
  local selection = admission.decision.selection
  local receipt = selection and selection.classifier
  if not receipt or not receipt.disclosure or not receipt.turn_id then
    return
  end
  local function current()
    return self.admission == admission and self.state.status ~= "disposed" and not self.disposal_callbacks
  end
  return function(err)
    if err or not current() then
      return
    end
    admission.cancel_usage = self.owner.recording:usage_query({ turn_id = receipt.turn_id }, function(page)
      if not current() then
        return
      end
      admission.cancel_usage = nil
      if page and page.summary.turns == 1 then
        admission.classifier_usage = page.summary
        emit(self, "classifier_changed", { turn_id = admission.id })
      end
    end)
  end
end

local function retire_usage(self)
  local admission = self.admission
  if admission and admission.cancel_usage then
    admission.cancel_usage()
    admission.cancel_usage = nil
  end
end

---@param self louiselm.session.Session
---@param admission louiselm.session.Admission
local function record_decision(self, admission)
  if admission.decision_recorded then
    return
  end
  admission.decision_recorded = true
  self.state.recording_pending = true
  self.owner.recording:append({
    kind = "admission",
    phase = "decision",
    turn_id = admission.id,
    agent = self.state.agent,
    acp_session_id = self.acp_session_id,
    observed_at = tostring(os.date("!%Y-%m-%dT%H:%M:%SZ")),
    data = admission.decision,
  }, classifier_usage(self, admission))
  emit(self, "admission_decided", nvim.deepcopy(admission.decision))
end

settle_admission = function(self, result, reason)
  local admission = self.admission
  if admission == nil or admission.settled then
    return
  end
  admission.settled = true
  admission.display_text = nil
  if admission.stop_classifier then
    admission.stop_classifier("cancelled")
  end
  -- Cancellation/Disposal may finish before the asynchronous approval lookup.
  -- Preserve this attempt and its helper ancestry without inventing a selection.
  record_decision(self, admission)
  local model, effort
  for _, option in ipairs(self.state.config_options) do
    if option.category == "model" then
      model = option.current_value
    elseif option.category == "thought_level" then
      effort = option.current_value
    end
  end
  local data = {
    result = result,
    confirmed = { model = model, effort = effort },
    options = option_values(self.state.config_options),
    requests = nvim.deepcopy(admission.requests),
    reason = reason,
    elapsed_ms = math.max(0, math.floor((nvim.uv.hrtime() - admission.started_at) / 1000000)),
  }
  self.state.recording_pending = true
  self.owner.recording:append({
    kind = "admission",
    phase = "settlement",
    turn_id = admission.id,
    agent = self.state.agent,
    acp_session_id = self.acp_session_id,
    observed_at = tostring(os.date("!%Y-%m-%dT%H:%M:%SZ")),
    data = data,
  })
  emit(
    self,
    "admission_settled",
    nvim.deepcopy({
      turn_id = admission.id,
      result = result,
      requested = admission.requested,
      confirmed = data.confirmed,
      options = data.options,
      requests = data.requests,
      reason = reason,
      elapsed_ms = data.elapsed_ms,
    })
  )
end

-- Queue before publishing accepted state: reentrant observers may submit,
-- Cancel, Dispose, or receive another update, and must not overtake this fact.
---@param self louiselm.session.Session
---@param options louiselm.session.ConfigOption[] Validated complete replacement.
---@param request? louiselm.session.OptionRequest Matched response only.
local function accept_options(self, options, request)
  local previous = option_values(self.state.config_options)
  local values = option_values(options)
  local previous_model = Validation.model_value(self.state.config_options)
  self.state.config_options = options
  if self.state.context ~= nil and previous_model ~= Validation.model_value(options) then
    self.state.context.stale = true
  end
  local changed = not nvim.deep_equal(previous, values)
  if self.state.status == "starting" or (not changed and request == nil) then
    return
  end
  local provider, provider_error = Provider.resolve(self.definition.provider, values)
  self.attribution_error = provider == nil
      and {
        code = "attribution",
        message = "agents." .. self.state.agent .. ".provider: " .. provider_error,
      }
    or nil
  self.state.recording_error = nvim.deepcopy(self.owner.recording.error or self.attribution_error)
  self.state.recording_pending = true
  self.option_sequence = self.option_sequence + 1
  local turn = self.recording_turn
  local turn_id = turn ~= nil and not turn.finished and turn.id or nil
  if turn_id ~= nil and changed then
    self.state.turn_options_changed = true
  end
  local observed_at = os.date("!%Y-%m-%dT%H:%M:%SZ")
  ---@cast observed_at string -- This date format returns text, never a date table.
  self.owner.recording:append({
    kind = "options",
    id = self.option_observer_id .. ":" .. self.option_sequence,
    observer_id = self.option_observer_id,
    sequence = self.option_sequence,
    agent = self.state.agent,
    acp_session_id = self.acp_session_id,
    observed_at = observed_at,
    previous_options = previous,
    options = values,
    source = request ~= nil and "response" or "notification",
    request = request,
    turn_id = turn_id,
  })
  if turn_id ~= nil and changed then
    BulkRead.options_changed(self)
  end
end

---@param self louiselm.session.Session
---@param meta unknown
local function handle_session_info(self, meta)
  -- History is not live activity. Idle cannot settle a client prompt.
  if self.state.status == "starting" then
    return
  end
  local running, activity_error = Validation.session_activity(meta)
  if activity_error ~= nil then
    fail_local(self, activity_error)
    return
  end
  local turn = self.recording_turn
  local prompting = turn ~= nil and not turn.finished
  if prompting and Validation.codex_system_error(meta) then
    -- Wait for the terminal diagnostic in the prompt response.
    self.codex_turn_failed = true
  end
  local failure = Validation.session_failure(meta)
  if running ~= nil then
    -- A native wake can produce another answer without a client prompt.
    -- Keep its identity separate from the last recorded prompt attempt.
    if running and not self.agent_running and not prompting and self.state.status == "ready" then
      local id, err = random_id()
      if not id then
        fail_local(self, err or "could not identify autonomous work")
        return
      end
      self.answering_id = id
      self.state.plan = nil
      self.transcript.break_text = true
      self.state.unread_turn_id, self.state.unread_answer_index = nil, nil
    end
    self.agent_running = running
    if running then
      Classifier.invalidate(self)
    else
      self.state.activity = nil
      if not prompting then
        if self.pending_limit and (not failure or failure.severity ~= "error") then
          failure = self.pending_limit
        end
        self.pending_limit = nil
      end
    end
  end

  local current = self.state.session_failure
  if failure and current then
    local stale = current.id == failure.id and failure.revision <= current.revision
    if stale or (current.severity == "error" and failure.severity == "warning") then
      failure = nil
    end
  end
  if failure and self.state.status ~= "cancelling" then
    if failure.severity == "error" then
      self.pending_limit = nil
    end
    self.state.session_failure = failure
    -- Prompt failures emit exactly once from complete_turn. For background
    -- work, pause queued sends before publishing the transition to ready.
    if not prompting and failure.severity == "error" and (not current or current.severity ~= "error") then
      emit(self, "error", { message = failure.title, resets_at = failure.resets_at })
    end
    emit(self, "state_changed", { status = self.state.status, activity = self.state.activity })
  end
  local status = self.state.status
  if
    running ~= nil
    and (status == "ready" or status == "running" or (status == "cancelling" and not prompting and not running))
  then
    set_status(self, settled_status(self))
  end
end

---@param self louiselm.session.Session
local function emit_usage(self)
  local state = self.state
  emit(
    self,
    "usage_updated",
    nvim.deepcopy({
      context = state.context,
      cost = state.cost,
      cumulative_usage = state.cumulative_usage,
    })
  )
end

---@param self louiselm.session.Session
---@param message louiselm.acp.JsonRpcNotification
local function handle_notification(self, message)
  if self.state.status == "disposed" or self.state.status == "disposing" or self.state.status == "error" then
    return
  end
  self.owner:handle_agent_notification(self, message)
  if message.method ~= "session/update" or type(message.params) ~= "table" then
    return
  end
  local params = message.params
  ---@cast params table
  if params.sessionId ~= self.acp_session_id then
    return
  end
  local update = params.update
  if type(update) ~= "table" or type(update.sessionUpdate) ~= "string" then
    fail_local(self, "malformed ACP session/update notification")
    return
  end

  local update_type = update.sessionUpdate
  stop_progress(self)
  if update_type == "tool_call_update" or update_type == "tool_call" then
    update = TerminalOutput.consume(self, update)
    if not update then
      return
    end
  end
  local is_agent_progress = update_type == "agent_message_chunk"
    or update_type == "agent_thought_chunk"
    or update_type == "tool_call"
    or update_type == "tool_call_update"
  if self.load_session_id ~= nil and self.state.status == "starting" then
    self.start_progress = self.start_progress + 1
    if update_type == "user_message_chunk" then
      if self.replay_user_open and self.cursors.replay and self.cursors.replay ~= update.messageId then
        self.transcript.break_text, self.replay_user_open = true, false
      end
      if not self.replay_user_open then
        self.transcript_turn = self.transcript_turn + 1
        self.replay_user_open = true
      end
    elseif is_agent_progress then
      self.replay_user_open = false
    end
  end
  if is_agent_progress and clear_session_failure(self) then
    emit(self, "state_changed", { status = self.state.status, activity = self.state.activity })
  end
  if update_type == "plan" then
    self.state.plan = Validation.plan(update.entries)
    emit(self, "state_changed", { status = self.state.status, activity = self.state.activity })
  elseif update_type == "session_rewound" then
    local cut = Rewind.cut(self, update.cursorId)
    if cut then
      self.state.plan = nil
      emit(self, "session_rewound", { index = cut.index, turn = cut.turn, total = cut.total })
    end
  elseif update_type == "cursor_update" then
    Rewind.update(self, update)
  elseif update_type == "agent_message_chunk" then
    emit(self, "chunk", update)
  elseif update_type == "user_message_chunk" then
    -- A few Agents echo the live prompt as a user message. The local client
    -- already records it; only forward user messages outside an active turn,
    -- where they represent session/load replay history.
    if not prompt_active(self) then
      if self.state.plan then
        self.state.plan = nil
        emit(self, "state_changed", { status = self.state.status, activity = self.state.activity })
      end
      emit(self, "user_chunk", update)
    end
  elseif update_type == "agent_thought_chunk" then
    -- Agent reasoning text (Codex `reasoning` summary deltas, Claude thinking blocks).
    -- Same content shape as agent_message_chunk, but it is not part of the answer
    -- itself: consumers fold or export it separately instead of streaming it as prose.
    emit(self, "thought_chunk", update)
  elseif update_type == "tool_call" or update_type == "tool_call_update" then
    if type(update.toolCallId) == "string" then
      if update_type == "tool_call_update" and self.cursors.removed_tools[update.toolCallId] then
        return
      end
      if update_type == "tool_call" then
        self.cursors.removed_tools[update.toolCallId] = nil
      end
    end
    local status = update.status
    if status == "completed" or status == "failed" or status == "cancelled" then
      self.state.activity = nil
      BulkRead.report(self, update.rawOutput)
      emit(self, "tool_call_finished", update)
    else
      self.state.activity = type(update.title) == "string" and update.title or "tool"
      emit(self, "tool_call_started", update)
    end
    emit(self, "state_changed", { status = self.state.status, activity = self.state.activity })
  elseif update_type == "compaction_update" or update_type == "compaction_summary_chunk" then
    local index = #self.state.compactions + 1
    for position, entity in ipairs(self.state.compactions) do
      if entity.id == update.compactionId then
        index = position
        break
      end
    end
    local entity, compaction_error = Compaction.apply(self.state.compactions[index], update)
    if entity == nil then
      fail_local(self, compaction_error or "malformed ACP compaction update")
      return
    end
    if index > #self.state.compactions then
      self.replay_user_open = false
    end
    self.state.compactions[index] = entity
    emit(self, "compaction_updated", nvim.deepcopy(entity))
  elseif update_type == "config_option_update" then
    local options = Validation.config_options(update.configOptions)
    if options == nil then
      fail_local(self, "malformed ACP config_option_update notification")
      return
    end
    local changed = self.admission
      and not self.admission.settled
      and not nvim.deep_equal(self.state.config_options, options)
    accept_options(self, options)
    if changed then
      Classifier.invalidate(self)
    end
    emit(self, "config_options_changed", nvim.deepcopy(options))
  elseif update_type == "token_usage" then
    local turn = self.recording_turn
    if turn and turn.dispatched and not turn.finished then
      turn.calls = Validation.add_token_usage(turn.calls, update.usage)
    end
  elseif update_type == "usage_update" then
    local context, cost, cost_present = Validation.usage_update(update)
    if context == nil then
      -- Telemetry only: nothing in the prompt lifecycle or permission handling
      -- depends on this frame, so an unparseable one marks the existing context
      -- stale (if any) rather than destroying an otherwise healthy Session.
      if self.state.context ~= nil then
        self.state.context.stale = true
        emit_usage(self)
      end
      return
    end
    if self.state.status == "running" or self.state.status == "prompting" then
      local candidate, reported = Validation.claude_rejection(update._meta)
      if reported then
        self.pending_limit = candidate
      end
    end
    self.state.context = context
    self.state.cumulative_usage = Validation.cumulative_usage(self.state.cumulative_usage, update.cumulativeUsage)
    if cost_present then
      self.state.cost = cost
      record_observation(self, "cost", { cost = cost or nvim.NIL })
    end
    emit_usage(self)
  elseif update_type == "available_commands_update" then
    local commands, diagnostics = Validation.available_commands(update.availableCommands)
    self.state.commands = commands
    emit(self, "commands_changed", { commands = nvim.deepcopy(commands), diagnostics = diagnostics })
  elseif update_type == "session_info_update" then
    handle_session_info(self, update._meta)
  end
end

---@type fun(self: louiselm.session.Session)
local pump_permissions

---Write one ACP permission response and publish the next queued request.
---@param self louiselm.session.Session
---@param entry louiselm.session.PermissionEntry Request being answered.
---@param result unknown ACP permission result.
---@param rpc_error? louiselm.acp.JsonRpcError Protocol error returned instead of a result.
---@return boolean sent
---@return string? error_message ACP write error; the request stays outstanding.
local function send_permission(self, entry, result, rpc_error)
  local sent, send_error = entry.respond(result, rpc_error)
  if not sent then
    return false, send_error
  end
  entry.answered = true
  if self.permission_active == entry then
    self.permission_active = nil
    self.permission_event = nil
  end
  emit(self, "permission_resolved", { request_ids = { entry.data.request_id } })
  pump_permissions(self)
  if self.permission_active == nil and self.state.status == "waiting_permission" then
    local turn = self.recording_turn
    local completed = self.turn_done_turn == self.state.current_turn
      or (self.agent_running ~= nil and (turn == nil or turn.finished))
    local status = completed and settled_status(self) or "prompting"
    set_status(self, status)
  end
  return true
end

---Answer one published permission request, remembering a supported local scope first.
---@param self louiselm.session.Session
---@param entry louiselm.session.PermissionEntry Request being answered.
---@param result unknown ACP permission result.
---@param rpc_error? louiselm.acp.JsonRpcError Protocol error returned instead of a result.
---@return boolean sent
---@return string? error_message Duplicate or invalid response, remembered-permission, or ACP write failure.
local function respond_permission(self, entry, result, rpc_error)
  if entry.answered then
    return false, "permission request was already answered"
  end
  if rpc_error ~= nil then
    return send_permission(self, entry, nil, rpc_error)
  end
  local data = entry.data
  local selected_decision, lifetime, choice_error = Permission.gates.remembered_choice(data, result)
  if choice_error ~= nil then
    local sent, err = send_permission(self, entry, { outcome = { outcome = "cancelled" } })
    if not sent then
      return false, err
    end
    return false, "Permission request cancelled because " .. choice_error .. "."
  end
  -- Without a command/file scope, only the Agent can remember this choice.
  if selected_decision ~= nil and lifetime ~= nil and data.operation.kind ~= "unknown" then
    local _, remember_error = self.permission_store:remember({
      session_id = self.state.id,
      agent = self.state.agent,
      adapter = { command = self.definition.command, args = self.definition.args },
      workspace = self.state.working_dir,
    }, data.operation, selected_decision, lifetime)
    if remember_error ~= nil then
      local cancelled, cancel_error = send_permission(self, entry, { outcome = { outcome = "cancelled" } })
      local message = "permission choice was cancelled because it could not be remembered: " .. remember_error
      if not cancelled then
        message = message .. "; cancellation failed: " .. (cancel_error or "unknown error")
      end
      return false, message
    end
  end
  return send_permission(self, entry, result)
end

---Automatic replies have no caller to receive a write failure or retry the request.
---@param self louiselm.session.Session
---@param respond fun(result: unknown, error?: louiselm.acp.JsonRpcError): boolean, string?
---@param result unknown
---@param rpc_error? louiselm.acp.JsonRpcError
---@return boolean sent
local function send_automatic_permission(self, respond, result, rpc_error)
  local sent, err = respond(result, rpc_error)
  if not sent then
    fail(self, err or "could not send ACP permission response")
  end
  return sent
end

---Answer a queued request from remembered permissions, or annotate it for a human decision.
---Remembered rules are read here rather than on arrival so that a choice made for one
---request also covers the parallel requests still queued behind it.
---@param self louiselm.session.Session
---@param entry louiselm.session.PermissionEntry Queued request.
---@return boolean handled Whether an automatic reply was attempted, including a terminal write failure.
local function apply_remembered_permission(self, entry)
  local data = entry.data
  if data.policy_decision ~= "ask" then
    return false
  end
  local remembered, remembered_error = self.permission_store:evaluate({
    session_id = self.state.id,
    agent = self.state.agent,
    adapter = { command = self.definition.command, args = self.definition.args },
    workspace = self.state.working_dir,
  }, data.operation)
  if remembered == nil then
    data.permission_error = remembered_error or "remembered permission lookup failed"
    return false
  end
  if remembered == "ask" then
    return false
  end
  local response = Permission.gates.response(data, remembered)
  if response == nil then
    data.remembered_decision = remembered
    return false
  end
  entry.answered = true
  send_automatic_permission(self, entry.respond, response)
  return true
end

---Publish the next permission request that still needs a human decision.
---Agents may ask for several parallel tool calls at once, but a decision UI can host
---only one choice, and a request the client never answers blocks the agent forever.
---@param self louiselm.session.Session
pump_permissions = function(self)
  while self.permission_active == nil do
    if self.state.status == "disposed" or self.state.status == "error" then
      return
    end
    local entry = table.remove(self.permission_queue, 1)
    if entry == nil then
      return
    end
    if not apply_remembered_permission(self, entry) then
      self.permission_active = entry
      set_status(self, "waiting_permission")
      if self.permission_active == entry and self.state.status ~= "disposed" then
        local event = {
          type = "permission_requested",
          session_id = self.state.id,
          data = entry.data,
          respond = function(result, rpc_error)
            return respond_permission(self, entry, result, rpc_error)
          end,
        }
        self.permission_event = event
        local failed, taken = self.emitter:emit(event)
        -- A synchronous answer may already have published a different request.
        if failed and not taken and self.permission_active == entry then
          local sent, err = send_permission(self, entry, { outcome = { outcome = "cancelled" } })
          if not sent then
            entry.answered = true -- Shared Session cleanup must not retry this write.
            fail(self, err or "could not cancel ACP permission request")
          end
        end
      end
    end
  end
end

---@param self louiselm.session.Session
---@param entry louiselm.session.InteractionEntry
---@param result louiselm.session.InteractionResponse
---@return boolean sent
---@return string? error_message
local function answer_interaction(self, entry, result)
  if entry.answered then
    return false, "interaction request was already answered"
  end
  local response, validation_error = Interactions.response(entry.data, result)
  if response == nil then
    return false, validation_error
  end
  entry.answered = true
  for index, pending in ipairs(self.interactions) do
    if pending == entry then
      table.remove(self.interactions, index)
      break
    end
  end
  local sent, err = entry.respond(response)
  emit(self, "interaction_retired", { request_ids = { entry.data.request_id } })
  if not sent then
    fail(self, err or "could not answer xAI interaction")
  end
  return sent, err
end

---@param self louiselm.session.Session
---@param request louiselm.acp.JsonRpcRequest
---@param respond fun(result: unknown, error?: louiselm.acp.JsonRpcError): boolean, string?
local function handle_request(self, request, respond)
  if type(request.params) == "table" and request.params.sessionId == self.acp_session_id then
    stop_progress(self)
  end
  if request.method == "_louiselm/bulkRead" then
    BulkRead.request(self, request.params, function(result)
      local sent, err = respond(result)
      if not sent then
        fail(self, err or "could not answer bulk read")
      end
    end)
    return
  end
  local late = self.state.status == "disposed"
    or self.state.status == "error"
    or self.state.status == "cancelling"
    or (self.state.current_turn > 0 and self.turn_done_turn == self.state.current_turn and not self.agent_running)
  if request.method ~= "session/request_permission" then
    local data, parse_error = Interactions.parse(request, self.acp_session_id)
    if data == nil then
      local sent, err = respond(nil, parse_error)
      if not sent then
        fail(self, err or "could not reject ACP request")
      end
      return
    end
    if late then
      local sent, err = respond({ outcome = "cancelled" })
      if not sent then
        fail(self, err or "could not cancel late interaction")
      end
      return
    end
    local entry = { data = data, respond = respond, answered = false, claimed = false }
    self.interactions[#self.interactions + 1] = entry
    local event = {
      type = "interaction_requested",
      session_id = self.state.id,
      data = nvim.deepcopy(data),
      respond = function(result)
        return answer_interaction(self, entry, result)
      end,
      claim = function(owner)
        if entry.answered or (entry.claimed and not (owner == "chat" and entry.claim_owner == "chat")) then
          return false
        end
        entry.claimed = true
        entry.claim_owner = owner == "chat" and "chat" or nil
        return true
      end,
    }
    entry.event = event
    self.emitter:emit(event)
    if not entry.claimed and not entry.answered then
      answer_interaction(self, entry, { outcome = "cancelled" })
    end
    return
  end
  if type(request.params) ~= "table" or request.params.sessionId ~= self.acp_session_id then
    send_automatic_permission(self, respond, nil, { code = -32602, message = "malformed ACP permission request" })
    return
  end
  if late then
    send_automatic_permission(self, respond, { outcome = { outcome = "cancelled" } })
    return
  end
  local _, options_error = Permission.gates.index_options(request.params.options)
  if options_error ~= nil then
    if send_automatic_permission(self, respond, { outcome = { outcome = "cancelled" } }) then
      emit(self, "permission_invalid", {
        request_id = request.id,
        message = "Permission request cancelled because " .. options_error .. ".",
      })
    end
    return
  end
  local data = {}
  for key, value in pairs(request.params) do
    data[key] = value
  end
  data.request_id = request.id
  data.operation = Permission.gates.from_acp(data, self.state.working_dir)
  local decision, policy_error = Permission.gates.check(self.permission_policy, data.operation)
  if decision == nil then
    send_automatic_permission(self, respond, nil, {
      code = -32602,
      message = "invalid ACP permission request: " .. (policy_error or "permission policy failed"),
    })
    return
  end
  data.policy_decision = decision
  -- All three response paths (interactive, remembered and automatic) converge
  -- here. Only a successful write can establish a local refusal.
  local tool = data.toolCall or data.tool_call
  local id = type(tool) == "table" and (tool.toolCallId or tool.tool_call_id)
  if type(id) == "string" and id ~= "" then
    local send = respond
    respond = function(result, rpc_error)
      local sent, err = send(result, rpc_error)
      if sent and rpc_error == nil then
        local rejected = Permission.gates.remembered_choice(data, result) == "deny"
        self.rejected_tools[id] = decision == "deny" and "policy" or rejected and "operator" or nil
      end
      return sent, err
    end
  end
  if decision ~= "ask" then
    local automatic_response = Permission.gates.response(data, decision)
    if automatic_response ~= nil then
      send_automatic_permission(self, respond, automatic_response)
      return
    end
  end
  self.permission_queue[#self.permission_queue + 1] = { data = data, respond = respond, answered = false }
  pump_permissions(self)
end

---@param self louiselm.session.Session
---@param result louiselm.agent.ProcessResult
local function handle_exit(self, result)
  if self.state.status == "disposed" then
    return
  end
  local message
  if result.signal ~= nil and result.signal ~= 0 then
    message = "agent process exited with signal " .. result.signal
  else
    message = "agent process exited with code " .. tostring(result.code)
  end
  local stderr = self.stderr_buffer:match("^%s*(.-)%s*$")
  if self.state.status == "starting" and #self.mcp_servers > 0 then
    self.state.mcp.error = message
  elseif #self.mcp_servers == 0 and stderr ~= "" then
    message = message .. ": " .. stderr
  end
  fail(self, message)
end

---@param self louiselm.session.Session
---@param callback? fun(error?: string) Required when the operation depends on durable routing authority.
local function save_routing(self, callback)
  if self.acp_session_id == nil then
    if callback ~= nil then
      callback("Session routing preferences require an ACP Session identity")
    end
    return
  end
  local preference =
    { mode = self.state.auto_mode, pair = self.state.manual_pair, recovery = self.state.routing_recovery }
  ---@cast preference louiselm.session.RoutingPreference -- Callers own a routing mode before saving it.
  self.owner.recording:save_routing_preference(self.state.agent, self.acp_session_id, preference, function(err)
    if self.state.status == "disposed" or self.state.status == "disposing" or self.state.status == "error" then
      return
    end
    -- Observation-only saves report storage errors through recording_changed;
    -- they cannot change the outcome already observed from the Agent.
    if callback ~= nil then
      callback(err and "could not save Session routing preference: " .. err.message or nil)
    end
  end)
end

recover_economical = function(self, reason)
  local admission, turn = self.admission, self.recording_turn
  if admission == nil or admission.decision.reason ~= "qualified" or (turn ~= nil and turn.finished) then
    return
  end
  local recovery = self.state.routing_recovery
  if recovery ~= nil then
    return
  end
  self.state.routing_recovery = { turn_id = admission.id, reason = reason }
  save_routing(self)
end

---@param self louiselm.session.Session
---@param pair { model?: string|boolean, effort?: string|boolean }
---@param ready fun()
local function restore_manual_pair(self, pair, ready)
  local function finish()
    if not nvim.deep_equal(current_pair(self), pair) then
      fail_local(
        self,
        "saved pinned Model/effort pair is not confirmed; restore its availability in the Agent before resuming"
      )
      return
    end
    ready()
  end
  local function restore(category, value, next_step)
    local option = category_option(self.state.config_options, category)
    if (option == nil and value == nil) or (option ~= nil and option.current_value == value) then
      next_step()
      return
    end
    local supported = option ~= nil and option.type == "boolean" and type(value) == "boolean"
    for _, choice in ipairs(option and option.options or {}) do
      supported = supported or choice.value == value
    end
    if not supported or option == nil or self.client == nil then
      fail_local(
        self,
        "saved pinned " .. category .. " is unavailable; restore its availability in the Agent before resuming"
      )
      return
    end
    local params = { sessionId = self.acp_session_id, configId = option.id, value = value }
    if option.type == "boolean" then
      params.type = "boolean"
    end
    local request_id, request_error
    request_id, request_error = self.client:set_config_option(params, function(result, rpc_error)
      if self.state.status ~= "starting" then
        return
      end
      self.start_progress = self.start_progress + 1
      if rpc_error ~= nil then
        fail_request(self, "pinned configuration", rpc_error)
        return
      end
      local options, options_error = Validation.config_options(type(result) == "table" and result.configOptions)
      if options == nil or type(result) ~= "table" or result.configOptions == nil then
        fail_local(
          self,
          "ACP pinned configuration returned malformed configOptions: " .. (options_error or "missing configOptions")
        )
        return
      end
      accept_options(self, options)
      local confirmed = Validation.find_option(options, option.id)
      if confirmed == nil or confirmed.current_value ~= value then
        fail_local(self, "ACP pinned configuration did not confirm requested " .. category)
        return
      end
      emit(self, "config_options_changed", nvim.deepcopy(options))
      if self.state.status == "starting" then
        next_step()
      end
    end)
    if request_id == nil then
      fail(self, request_error or "ACP pinned configuration request could not be sent")
    end
  end
  restore("model", pair.model, function()
    restore("thought_level", pair.effort, finish)
  end)
end

---@param self louiselm.session.Session
---@param ready fun()
local function initialize_routing(self, ready)
  local function saved(err)
    if self.state.status ~= "starting" then
      return
    end
    if err ~= nil then
      fail_local(self, err)
    else
      ready()
    end
  end
  if self.load_session_id == nil then
    if self.state.auto_mode == nil then
      ready()
    else
      if self.state.auto_mode == "manual" then
        self.state.manual_pair = current_pair(self)
      end
      save_routing(self, saved)
    end
    return
  end
  local function read_preference()
    if self.state.status ~= "starting" then
      return
    end
    self.routing_read = self.owner.recording:routing_preference(
      self.state.agent,
      self.load_session_id,
      function(preference, err)
        self.routing_read = nil
        if self.state.status ~= "starting" then
          return
        end
        if err ~= nil then
          fail_local(self, "could not restore Session routing preference: " .. err.message)
          return
        end
        if preference ~= nil then
          if preference.mode == "auto" and self.definition.auto == nil then
            fail_local(
              self,
              "saved Auto choice requires agents."
                .. self.state.agent
                .. ".auto; configure its baseline before resuming"
            )
            return
          end
          self.state.auto_mode = preference.mode
          self.state.manual_pair = nvim.deepcopy(preference.pair)
          self.state.routing_recovery = nvim.deepcopy(preference.recovery)
          if preference.mode == "manual" then
            ---@cast preference { mode: "manual", pair: { model?: string|boolean, effort?: string|boolean } }
            restore_manual_pair(self, preference.pair, ready)
          else
            ready()
          end
        elseif self.definition.auto ~= nil then
          -- An old Session never inherits a newly enabled Agent default.
          self.state.auto_mode = "manual"
          self.state.manual_pair = current_pair(self)
          save_routing(self, saved)
        else
          ready()
        end
      end
    )
  end
  if #self.owner.recording.queue > 0 then
    self.owner.recording:flush(function(err)
      if self.state.status ~= "starting" then
        return
      end
      if err ~= nil then
        fail_local(self, "could not restore Session routing preference: " .. err.message)
      else
        read_preference()
      end
    end)
  else
    read_preference()
  end
end

---@param self louiselm.session.Session
---@param ready fun()
local function initialize_name(self, ready)
  if self.state.status ~= "starting" then
    return
  end
  if self.custom_name ~= nil and not self.state.temporary then
    self.owner.recording:save_session_name(self.state.agent, self.acp_session_id, self.custom_name, function(err)
      if self.state.status ~= "starting" then
        return
      end
      if err ~= nil then
        fail_local(self, "could not save Session name: " .. err.message)
      else
        ready()
      end
    end)
  elseif self.load_session_id ~= nil then
    self.name_read = self.owner.recording:session_name(self.state.agent, self.load_session_id, function(name, err)
      self.name_read = nil
      if self.state.status ~= "starting" then
        return
      end
      if err ~= nil then
        fail_local(self, "could not restore Session name: " .. err.message)
        return
      end
      -- A rename made while the read was pending owns the live name and its queued write.
      if name ~= nil and self.custom_name == nil then
        self.state.name = name
      end
      ready()
    end)
  else
    ready()
  end
end

---@param self louiselm.session.Session
---@param ready fun()
local function initialize_queue(self, ready)
  if self.load_session_id == nil then
    ready()
    return
  end
  self.owner.queue_store:load(self.state.agent, self.load_session_id, self.state.working_dir, function(records, err)
    if self.state.status ~= "starting" then
      return
    end
    local queue, restore_error = Queue.restore(self, self.owner.queue_store, records, err)
    self.queue = queue
    if restore_error ~= nil then
      self.queue_pause_reason = restore_error
    end
    if queue ~= nil and records ~= nil and #records == 1 and restore_error == nil then
      queue:reconcile(records[1], function()
        if self.state.status == "starting" then
          ready()
        end
      end)
    else
      ready()
    end
  end)
end

---@param self louiselm.session.Session
---@param result unknown
---@param rpc_error? louiselm.acp.JsonRpcError
local function handle_initialized(self, result, rpc_error)
  if self.state.status ~= "starting" then
    return
  end
  self.start_progress = self.start_progress + 1
  if rpc_error ~= nil then
    fail_request(self, "initialize", rpc_error)
    return
  end
  if type(result) ~= "table" then
    fail_protocol(self, "ACP initialize returned a malformed result")
    return
  end
  local client = self.client
  if client == nil then
    fail_local(self, "ACP client disappeared during initialization")
    return
  end
  local member = self.shared_member
  if member and not client:supports_close() then
    fail_local(self, "Agent must advertise session/close for share_delegated_process")
    return
  end
  if self.state.temporary then
    local caps = client.agent_capabilities.sessionCapabilities
    local meta = type(caps) == "table" and caps._meta
    local ephemeral = type(meta) == "table" and meta.ephemeral
    if type(ephemeral) ~= "table" or nvim.islist(ephemeral) then
      fail_local(self, "Agent does not advertise temporary Sessions. Choose an Agent with Codex ephemeral support.")
      return
    end
  end
  local prompt_capabilities = client.agent_capabilities.promptCapabilities
  for _, server in ipairs(self.mcp_servers) do
    local capabilities = client.agent_capabilities.mcpCapabilities
    if server.type == "http" and (type(capabilities) ~= "table" or capabilities.http ~= true) then
      local message = "Agent does not advertise HTTP MCP support required by server '" .. server.name .. "'"
      self.state.mcp.error = message
      fail(self, message)
      return
    end
  end
  local selected_content = self.options.selected_content
  if selected_content ~= nil then
    local meta = client.agent_capabilities._meta
    local capability = type(meta) == "table" and meta[SelectedContent.key] or nil
    if type(capability) ~= "table" or capability.version ~= 1 then
      fail_local(self, "Agent does not enforce selected-content Sessions")
      return
    end
  end
  self.state.embedded_context = type(prompt_capabilities) == "table" and prompt_capabilities.embeddedContext == true
  local method = self.load_session_id == nil and "new" or "load"
  local request_id, request_error
  local on_session_ready = function(session_result, session_error)
    if self.state.status ~= "starting" then
      return
    end
    self.start_progress = self.start_progress + 1
    if session_error ~= nil then
      if self.load_session_id ~= nil and writer_conflict(session_error, self.load_session_id) then
        fail_local(self, writer_conflict_message(self.state.agent, self.load_session_id))
        return
      end
      local modes = method == "load" and ResumePermissions.from_error(session_error) or nil
      local unmaterialized = method == "load"
        and type(session_error) == "table"
        and session_error.code == -32600
        and type(session_error.data) == "table"
        and session_error.data.reason == "resume_unmaterialized_unavailable"
      if modes ~= nil or unmaterialized then
        self.state.resume_permission_modes = modes
        local message = unmaterialized
            and "This Session has no saved prompt history and its permissions cannot be verified; start a new Session"
          or "Saved permissions could not be preserved; choose a replacement mode or cancel Resume"
        fail_local(self, message)
        return
      end
      if method == "load" and type(session_error) == "table" and session_error.code == ACP_RESOURCE_NOT_FOUND then
        fail_local(
          self,
          "the Agent no longer has this Session; it may have expired, been evicted from the Agent's"
            .. " session store, or the Agent was reinstalled or upgraded"
        )
        return
      end
      if #self.mcp_servers > 0 then
        -- A peer may echo the server URL or credentials in its startup error.
        -- Keep the protocol code and stage, never its untrusted payload.
        local message = "Agent rejected session/" .. method .. " with configured MCP servers"
        if type(session_error) == "table" then
          message = message .. " (ACP error " .. session_error.code .. ")"
        end
        self.state.mcp.error = message
      end
      fail_request(self, "session/" .. method, session_error)
      return
    end
    if self.load_session_id == nil then
      if
        type(session_result) ~= "table"
        or type(session_result.sessionId) ~= "string"
        or session_result.sessionId == ""
      then
        fail_protocol(self, "ACP session/new returned a malformed result")
        return
      end
      self.acp_session_id = session_result.sessionId
    elseif type(session_result) ~= "table" or session_result == nvim.NIL then
      fail_protocol(self, "ACP session/load returned a malformed result")
      return
    end
    if
      self.options.resume_mode ~= nil and not ResumePermissions.acknowledged(session_result, self.options.resume_mode)
    then
      fail_local(self, "Agent did not confirm the selected replacement permissions")
      return
    end
    if selected_content ~= nil then
      local meta = session_result._meta
      if type(meta) ~= "table" or not nvim.deep_equal(meta[SelectedContent.key], selected_content) then
        fail_local(self, "Agent did not confirm selected-content limits")
        return
      end
    end
    local options, options_error
    if self.load_session_id ~= nil and session_result.configOptions == nil then
      options = nvim.deepcopy(self.state.config_options)
    else
      local config_options
      if type(session_result) == "table" and session_result ~= nvim.NIL then
        config_options = session_result.configOptions
      end
      options, options_error = Validation.config_options(config_options)
    end
    if options == nil then
      fail_local(
        self,
        "ACP session/" .. method .. " returned malformed configOptions: " .. (options_error or "invalid options")
      )
      return
    end
    self.state.config_options = options
    initialize_routing(self, function()
      initialize_name(self, function()
        initialize_queue(self, function()
          set_status(self, "ready")
          if not self.ready_callback_called and self.state.status ~= "disposed" then
            self.ready_callback_called = true
            local callback = self.ready_callback
            if callback ~= nil then
              callback(self)
            end
          end
        end)
      end)
    end)
  end
  if member then
    on_session_ready = Shared.opening(member, on_session_ready)
  end
  local meta = session_meta(self.definition)
  if self.state.temporary then
    meta.codex = meta.codex or {}
    meta.codex.ephemeral = true
  end
  if self.options.resume_mode ~= nil then
    meta[ResumePermissions.key] = { version = 1, modeId = self.options.resume_mode }
  end
  if selected_content ~= nil then
    meta[SelectedContent.key] = nvim.deepcopy(selected_content)
  end
  local params = { cwd = self.state.working_dir, mcpServers = self.mcp_servers, _meta = meta }
  if self.load_session_id == nil then
    request_id, request_error = client:new_session(params, on_session_ready)
  else
    self.acp_session_id = self.load_session_id
    params.sessionId = self.load_session_id
    request_id, request_error = client:load_session(params, on_session_ready)
  end
  if request_id == nil then
    if member then
      member.opening = nil
    end
    fail(self, "ACP session/" .. method .. " failed: " .. (request_error or "request could not be sent"))
  elseif #self.mcp_servers > 0 and self.state.status ~= "error" and self.state.status ~= "disposed" then
    self.state.mcp.status = "sent"
  end
end

-- Claude can still finish a tool after session/cancel. Only the prompt answer
-- tells us which calls need a local finish. Stop at this dispatch so replay
-- and earlier turns are untouched.
---@param self louiselm.session.Session
---@param turn_id string
local function finish_cancelled_tools(self, turn_id)
  local transcript = self.transcript
  local prompt = transcript.dispatched[turn_id]
  if prompt == nil then
    return
  end
  for index = #transcript.entries, 1, -1 do
    local entry = transcript.entries[index]
    if entry == prompt then
      break
    end
    if entry.kind == "tool_call" and entry.id ~= nil and transcript.open_tool_calls[entry.id] == entry then
      self.state.activity = nil
      emit(self, "tool_call_finished", {
        sessionUpdate = "tool_call_update",
        toolCallId = entry.id,
        status = "cancelled",
      })
    end
  end
end

---@param self louiselm.session.Session
---@param result unknown
---@param rpc_error? louiselm.acp.JsonRpcError
local function handle_prompt_result(self, result, rpc_error)
  if self.state.status == "disposed" or self.state.status == "disposing" or self.state.status == "error" then
    return
  end
  local turn_error, usage
  if rpc_error ~= nil and rpc_error.code == -32003 then
    -- A quota rejection settles the turn. Keep the connection alive for
    -- quota/status_update and an operator-initiated retry after reset.
    turn_error = "Quota exceeded"
    local data = rpc_error.data
    self.state.session_failure = {
      id = "quota_exceeded",
      revision = 1,
      severity = "error",
      category = "limit",
      title = turn_error,
      resets_at = type(data) == "table" and Validation.reset_time(data.resetsAt) or nil,
    }
    self.owner:quota_exceeded(self, data)
  elseif rpc_error ~= nil then
    fail_request(self, "session/prompt", rpc_error)
    return
  elseif type(result) ~= "table" then
    fail_protocol(self, "ACP session/prompt returned a malformed result", true)
    return
  else
    local failure, failure_error = Validation.session_failure(result._meta)
    if failure_error ~= nil then
      fail_protocol(self, "ACP session/prompt returned " .. failure_error, true)
      return
    end
    local usage_valid
    usage, usage_valid = Validation.turn_usage(result.usage, self.recording_turn and self.recording_turn.calls)
    if not usage_valid then
      fail_protocol(self, "ACP session/prompt returned malformed usage", true)
      return
    end
    if result.stopReason ~= "cancelled" and (not failure or failure.severity ~= "error") then
      local current = self.state.session_failure
      failure = current and current.severity == "error" and current or self.pending_limit
    end
    if failure ~= nil and failure.severity == "error" then
      self.state.session_failure = failure
      turn_error = failure.title
    elseif self.codex_turn_failed then
      -- Some peers report only systemError plus a normal-looking end_turn.
      -- Preserve the failed outcome even when no detailed diagnostic is sent.
      turn_error = "Codex agent reported a system error for this turn"
      self.state.session_failure = { id = "systemError", revision = 1, severity = "error", title = turn_error }
    end
  end
  self.pending_limit = nil
  local cancelled = turn_error == nil and result.stopReason == "cancelled"
  local completed_turn_id = self.state.turn_id
  if turn_error ~= nil then
    recover_economical(self, "turn_failed")
  elseif not cancelled and self.admission ~= nil and self.admission.decision.recovery ~= nil then
    self.state.routing_recovery = nil
    save_routing(self)
  end
  record_observation(self, "outcome", {
    outcome = turn_error ~= nil and "failed" or (cancelled and "cancelled" or "completed"),
    peer_response = true,
    usage = usage,
  })
  if cancelled and completed_turn_id ~= nil then
    finish_cancelled_tools(self, completed_turn_id)
  end
  complete_turn(self, result, turn_error)
  if self.queue ~= nil and completed_turn_id ~= nil then
    self.queue:target_result(completed_turn_id, cancelled, turn_error ~= nil)
  end
end

---@param owner louiselm.session.Registry
---@param id string
---@param agent_name string
---@param definition louiselm.agent.Definition
---@param options louiselm.session.Options
---@param ready_callback? fun(session: louiselm.session.Session?, error?: string)
---@param load_session_id? string Existing ACP session identifier to load.
---@return louiselm.session.Session
function M.new(owner, id, agent_name, definition, options, ready_callback, load_session_id)
  ---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
  local working_dir = options.cwd or vim.fn.getcwd()
  -- These consumers intentionally cannot acquire desktop MCP capabilities.
  local mcp_servers = (options.disable_mcp or options.selected_content ~= nil) and {}
    or Mcp.resolve(owner.mcp, definition.mcp_servers)
  local mcp_summaries = {}
  for _, server in ipairs(mcp_servers) do
    mcp_summaries[#mcp_summaries + 1] = { name = server.name, transport = server.type or "stdio" }
  end
  local session = setmetatable({
    state = {
      mcp = { servers = mcp_summaries, status = #mcp_servers == 0 and "disabled" or "configured" },
      id = id,
      name = options.name or load_session_id or id,
      temporary = options.temporary,
      source = load_session_id == nil and "new" or "loaded",
      agent = agent_name,
      status = "starting",
      working_dir = working_dir,
      current_turn = 0,
      turn_options_changed = false,
      recording_pending = #owner.recording.queue > 0,
      recording_error = nvim.deepcopy(owner.recording.error),
      config_options = {},
      auto_mode = load_session_id == nil
          and definition.auto ~= nil
          and (definition.auto.default ~= false and "auto" or "manual")
        or nil,
      auto_available = definition.auto ~= nil and true or nil,
      commands = {},
      compactions = {},
      skills_policy = definition.skills.policy,
      embedded_context = false,
    },
    emitter = Events.new(),
    cursors = { prior = {}, positions = {}, seen = {}, removed_tools = {} },
    transcript = Transcript.new(),
    terminal_output = definition.terminal_output and { streams = {}, bytes = 0 } or nil,
    rejected_tools = {},
    recent = { turns = {} },
    owner = owner,
    definition = definition,
    reader_policy = not options.selected_content and definition.reader and nvim.deepcopy(definition.reader) or nil,
    options = options,
    mcp_servers = mcp_servers,
    acp_session_id = load_session_id,
    load_session_id = load_session_id,
    custom_name = options.name,
    permission_policy = options.permission_policy or Permission.policy(),
    permission_store = options.permission_store or Permission.store(),
    permission_queue = {},
    interactions = {},
    ready_callback = ready_callback,
    ready_callback_called = false,
    turn_done_turn = nil,
    option_observer_id = "",
    option_sequence = 0,
    transcript_turn = 0,
    replay_user_open = false,
    start_progress = 0,
    schedule = options.schedule or function(delay_ms, callback)
      nvim.defer_fn(callback, delay_ms)
    end,
    start_timeout_ms = options.start_timeout_ms or DEFAULT_START_TIMEOUT_MS,
    stderr_buffer = "",
  }, Session)
  session.history = History.new(session)
  session:on(function(event)
    local assistant_index = session.transcript:record(event)
    if assistant_index and session.answering_id then
      session.answering_index = assistant_index
    end
    Rewind.observe(session, event)
    Classifier.observe(session, event)
    session.history:record(event)
    if session.queue ~= nil then
      session.queue:observe(event)
    end
  end)
  if options.on_event ~= nil then
    session:on(options.on_event)
  end
  return session
end

---Start ACP initialization and creation or loading of the agent-side session.
---@param self louiselm.session.Session
---@return boolean started
---@return string? error_message Immediate connection or request error.
function Session:start()
  local observer_id, identity_error = random_id()
  if observer_id == nil then
    fail(self, identity_error or "could not allocate option observation identity")
    return false, identity_error
  end
  self.option_observer_id = observer_id
  local options = {
    cwd = self.state.working_dir,
    env = self.options.env,
    terminal_output = self.terminal_output ~= nil,
    on_notification = function(message)
      if self.state.status ~= "disposing" then
        handle_notification(self, message)
      end
    end,
    on_request = function(request, respond)
      if self.state.status ~= "disposing" then
        handle_request(self, request, respond)
      end
    end,
    on_error = function(message)
      fail(self, "ACP transport error: " .. message, { rpc_failure = "protocol" })
    end,
    on_exit = function(result)
      if self.state.status ~= "disposing" then
        handle_exit(self, result)
      end
    end,
    on_stderr = function(data)
      buffer_stderr(self, data)
    end,
  }
  local function initialized(result, rpc_error)
    handle_initialized(self, result, rpc_error)
  end
  local function start_failed(err)
    local message = ("could not start Agent '%s': %s"):format(self.state.agent, err or "unknown error")
    fail(self, message)
    return false, message
  end
  if self.options.delegated and self.definition.share_delegated_process then
    local started, err = Shared.start(self, options, initialized)
    if not started then
      return start_failed(err)
    end
  else
    -- The Agent process starts before session/new assigns an ACP id.
    -- Only a dedicated process can carry a per-Session handle.
    local handle, handle_error = random_id()
    if handle == nil then
      fail(self, handle_error or "could not allocate Session handle")
      return false, handle_error
    end
    self.identity_handle = handle
    options.identity_handle = handle
    -- A sandboxed tool may know its ACP id but have no editor socket.
    -- Only export names that form one unambiguous actor component.
    options.identity_agent = self.state.agent:match("^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$")
    local client, connect_error = Acp.connect(self.definition, options)
    if client == nil then
      return start_failed(connect_error)
    end
    self.client = client
    local request_id, request_error = client:initialize(nil, initialized)
    if request_id == nil then
      fail(self, request_error or "ACP initialize request could not be sent")
      return false, request_error
    end
  end
  local progress = self.start_progress
  local function check_startup()
    if self.state.status ~= "starting" then
      return
    end
    if progress ~= self.start_progress then
      progress = self.start_progress
      self.schedule(self.start_timeout_ms, check_startup)
      return
    end
    fail_local(self, "Session startup made no progress for " .. self.start_timeout_ms .. "ms")
  end
  self.schedule(self.start_timeout_ms, check_startup)
  return true
end

---Subscribe to typed events from this session.
---@param self louiselm.session.Session
---@param callback louiselm.session.EventCallback Event callback.
---@return fun() unsubscribe Idempotent listener removal function.
function Session:on(callback)
  return self.emitter:on(callback)
end

---Acknowledge the exact live answer. Stale and duplicate reads have no effect.
---@param self louiselm.session.Session
---@param turn_id string ID from the displayed answer.
---@return boolean changed False unless the ID still matches.
function Session:mark_answer_seen(turn_id)
  if not turn_id or self.state.unread_turn_id ~= turn_id then
    return false
  end
  self.state.unread_turn_id, self.state.unread_answer_index = nil, nil
  emit(self, "answer_seen", { turn_id = turn_id })
  return true
end

---Return a snapshot of inspectable session state.
---@param self louiselm.session.Session
---@return louiselm.session.State state Copy of current state.
function Session:inspect()
  local state = nvim.deepcopy(self.state)
  local queue = self.queue and self.queue.state
  if queue and queue.uncertain then
    state.queue_blocker = "uncertain"
  elseif queue and queue.paused then
    state.queue_blocker = "paused"
  end
  local revision = self.stop_watch and self.stop_watch.revision
  if revision then
    local siblings = {}
    if self.shared_member then
      for _, member in ipairs(self.shared_member.process.members) do
        if member.session ~= self and not member.closing then
          siblings[#siblings + 1] = member.session.state.id
        end
      end
    end
    state.stop_recovery = { revision = revision, siblings = siblings }
  end
  state.reader = BulkRead.inspect(self)
  local admission = self.admission
  if admission and admission.decision_recorded and state.auto_available then
    state.routing_decision = nvim.deepcopy(admission.decision)
  end
  local policy = self.definition.auto and self.definition.auto.classifier
  if policy then
    state.classifier = {
      provider = policy.route.provider,
      model = policy.route.model,
      input_bytes = policy.limits.input_bytes,
      recent_turns = policy.recent_turns,
      classifying = admission ~= nil and admission.stop_classifier ~= nil,
      usage = admission and nvim.deepcopy(admission.classifier_usage),
    }
  end
  state.acp_session_id = self.acp_session_id
  ---@cast state louiselm.session.State
  return state
end

---Confirm owned process exit after local Disposal.
---@param self louiselm.session.Session
---@return boolean verified
function Session:attention_stop_verified()
  local transport = self.client and self.client.transport or nil
  if self.state.status ~= "disposed" or self.disposal_local_failure or not transport or not transport.exited then
    return false
  end
  return true
end

---List prompts with an explicit same-Session rewind grant. Empty when unavailable.
---@return louiselm.session.EditablePrompt[]
function Session:editable_prompts()
  return Rewind.prompts(self)
end

---Rewind the reviewed position and send the text once after both peer confirmations.
---The callback runs once unless disposed. Reload after an uncertain result.
---@param self louiselm.session.Session
---@param choice louiselm.session.EditablePrompt Unchanged result from editable_prompts.
---@param text string Replacement prompt, without other staged material.
---@param callback fun(outcome: louiselm.session.EditOutcome)
---@return boolean started
---@return string? error_message Immediate refusal, before sending a request.
function Session:edit_resend(choice, text, callback)
  if type(text) ~= "string" or not text:find("%S") or text:find("%z") or type(callback) ~= "function" then
    return false, "Edit and resend requires text and a completion callback"
  end
  local reviewed
  for _, current in ipairs(self:editable_prompts()) do
    if nvim.deep_equal(current, choice) then
      reviewed = current
      break
    end
  end
  local client = self.client
  if not reviewed or not client then
    return false, "Prompt no longer editable. Check the Session and queue, then choose again."
  end
  local pending = { choice = reviewed, callback = callback }
  self.rewind_pending = pending
  local request, err = client:request("session/rewind", {
    sessionId = self.acp_session_id,
    cursorId = reviewed.cursor_id,
  }, function(result, rpc_error)
    if self.rewind_pending ~= pending then
      return
    end
    if rpc_error and not pending.cut and (rpc_error.code == -32602 or rpc_error.code == -32601) then
      self.cursors.positions = {}
      self.rewind_pending = nil
      set_status(self, settled_status(self))
      callback("rejected")
      return
    end
    if not pending.cut or rpc_error or type(result) ~= "table" or nvim.islist(result) then
      fail_local(self, "Rewind result uncertain. Resume the Session and check history before retrying.")
      return
    end
    set_status(self, settled_status(self))
    if self.rewind_pending ~= pending then
      return
    end
    self.rewind_pending = nil
    if self.state.status ~= "ready" or self.agent_running or #self.transcript.entries ~= reviewed.index - 1 then
      callback("rewound")
      return
    end
    local turn = self:prompt(text, function(reply, failure)
      if failure or type(reply) ~= "table" or reply.stopReason == "cancelled" then
        callback("rewound")
      else
        callback("sent")
      end
    end)
    if not turn then
      callback("rewound")
    end
  end)
  if not request then
    self.rewind_pending = nil
    return false, err
  end
  set_status(self, "rewinding")
  self.schedule(30000, function()
    if self.rewind_pending == pending then
      fail_local(self, "Rewind timed out. Resume the Session and check history before retrying.")
    end
  end)
  return true
end

---Inspect the submitted instructions owned by this exact Session.
---@param self louiselm.session.Session
---@return louiselm.session.QueueState state Fresh snapshot, including frozen payloads.
function Session:queue_inspect()
  return self.queue and self.queue:inspect()
    or {
      revision = 0,
      entries = {},
      paused = self.queue_pause_reason ~= nil,
      uncertain = false,
      pending = false,
      reason = self.queue_pause_reason,
    }
end

---Submit frozen work to the Session queue. The callback acknowledges durable
---admission, not ACP dispatch or completion; it runs asynchronously once.
---@param self louiselm.session.Session
---@param prompt louiselm.session.Prompt
---@param callback fun(id: string?, error_message?: string)
---@param correlation? louiselm.routing.SubmissionMetadata
---@param display_text? string
---@param contexts? table[]
---@return boolean started
---@return string? error_message
local function enqueue(self, prompt, callback, correlation, display_text, contexts, phone_origin)
  if
    self.rewind_pending ~= nil
    or self.disposal_callbacks ~= nil
    or self.state.status == "starting"
    or self.state.status == "disposed"
    or self.state.status == "error"
  then
    return false, "session is not available for queue admission"
  end
  if self.queue == nil then
    local queue, err = Queue.new(self, self.owner.queue_store)
    if queue == nil then
      return false, err
    end
    self.queue = queue
    if self.queue_pause_reason ~= nil then
      queue:pause(self.queue_pause_reason)
      self.queue_pause_reason = nil
    end
  end
  return self.queue:enqueue(
    prompt,
    correlation,
    display_text or (type(prompt) == "string" and prompt or ""),
    contexts or {},
    callback,
    phone_origin
  )
end

function Session:enqueue(prompt, callback, correlation, display_text, contexts)
  return enqueue(self, prompt, callback, correlation, display_text, contexts)
end

---Cancel one reviewed waiting entry; running work is never modified.
---@param self louiselm.session.Session
---@param id string
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Session:queue_cancel(id, revision, callback)
  if self.queue == nil then
    return false, "waiting entry no longer exists"
  end
  return self.queue:cancel(id, revision, callback)
end

---Reorder one reviewed waiting entry.
---@param self louiselm.session.Session
---@param id string
---@param position integer
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Session:queue_move(id, position, revision, callback)
  if self.queue == nil then
    return false, "waiting entry no longer exists"
  end
  return self.queue:move(id, position, revision, callback)
end

---Replace one reviewed waiting entry with a new frozen identity.
---@param self louiselm.session.Session
---@param id string
---@param revision integer
---@param prompt louiselm.session.Prompt
---@param callback fun(changed: boolean, error_message?: string)
---@param correlation? louiselm.routing.SubmissionMetadata
---@param display_text? string
---@param contexts? table[]
---@return boolean started
---@return string? error_message
local function queue_replace(self, id, revision, prompt, callback, correlation, display_text, contexts)
  if self.queue == nil then
    return false, "waiting entry no longer exists"
  end
  return self.queue:replace(
    id,
    revision,
    prompt,
    correlation,
    display_text or (type(prompt) == "string" and prompt or ""),
    contexts or {},
    callback
  )
end

function Session:queue_replace(id, revision, prompt, callback, correlation, display_text, contexts)
  return queue_replace(self, id, revision, prompt, callback, correlation, display_text, contexts)
end

---Continue a paused, reviewed queue only when its outcome is known.
---@param self louiselm.session.Session
---@param revision integer
---@param callback fun(changed: boolean, error_message?: string)
---@return boolean started
---@return string? error_message
function Session:queue_continue(revision, callback)
  if self.queue == nil then
    return false, "Session has no queue"
  end
  return self.queue:continue(revision, callback)
end

---Record a decision to drop or resend one interrupted, fenced instruction.
---A resend is attempted once in this editor and is never replayed on restart.
---@param self louiselm.session.Session
---@param id string Reviewed entry identity.
---@param revision integer Reviewed queue revision.
---@param choice "drop"|"resend" Operator decision.
---@param callback fun(changed: boolean, error_message?: string) Durable decision acknowledgement.
---@return boolean started
---@return string? error_message
function Session:queue_resolve_active(id, revision, choice, callback)
  if self.queue == nil then
    return false, "Session has no queue"
  end
  return self.queue:resolve_active(id, revision, choice, callback)
end

---Apply one reviewed phone queue mutation at the serialized authority boundary.
function Session:queue_phone(request, revision, gate, identity, callback)
  if
    self.queue == nil
    or type(request) ~= "table"
    or type(gate) ~= "table"
    or type(identity) ~= "table"
    or self.owner.sessions[self.state.id] ~= self
  then
    return false, "phone queue unavailable"
  end
  local reviewed = nvim.deepcopy(request)
  local phone = { gate = gate, request = reviewed }
  if reviewed.action == 5 then
    return self.queue:cancel(reviewed.id, revision, callback, phone)
  elseif reviewed.action == 6 then
    return self.queue:move(reviewed.id, reviewed.position, revision, callback, phone)
  elseif reviewed.action == 7 then
    local origin = {
      grant_id = identity.grant_id,
      grant_revision = identity.grant_revision,
      receiver_identity = identity.receiver_identity,
    }
    return self.queue:replace(reviewed.id, revision, reviewed.text, nil, reviewed.text, {}, callback, origin, phone)
  elseif reviewed.action == 8 then
    return self.queue:continue(revision, callback, phone)
  end
  return false, "invalid phone queue action"
end

---Read a bounded, closed history page from this exact live Session.
---The first page returns an incarnation and revision; continuations must use
---both. Updates, disposal or a replacement Session refuse stale reads. The
---reader examines at most 50 entries and returns at most 240 KiB of encoded
---entries per page. It never reads raw archives; source limitations are explicit.
---It grants no remote authority. The callback is scheduled on the main loop and
---cancellation suppresses delivery. Errors are `malformed`, `stale_subject` or
---`unavailable`.
---@param self louiselm.session.Session
---@param request louiselm.session.HistoryRequest Cursor, limit and expected revision.
---@param callback louiselm.session.HistoryCallback Page or closed error code.
---@return fun() cancel Suppress a queued callback.
function Session:read_history(request, callback)
  return self.history:read(request, callback)
end

---Answer one complete current interaction at its original ACP responder.
---The gate checks the registered receiver and signed answer without yielding.
---Local transport acceptance is not evidence of peer receipt or turn completion.
---@param subject string Native Session incarnation from the history page.
---@param revision integer Exact nonzero page revision.
---@param sequence integer History sequence of the displayed interaction.
---@param option_index integer|string One-based offered choice or exact signed structured payload.
---@param gate table Registered one-use admission gate.
---@return "sent"|"not_sent"|"unknown" outcome Local transport acceptance, pre-write refusal, or attempted write failure.
---@return string? error_code Closed refusal code, never proof of peer outcome.
function Session:answer_phone(subject, revision, sequence, option_index, gate)
  if nvim.in_fast_event() then
    return "not_sent", "unavailable"
  end
  if
    self.disposal_callbacks ~= nil
    or self.state.status == "disposed"
    or self.state.status == "disposing"
    or self.state.status == "error"
    or self.state.status == "cancelling"
    or self.owner.sessions[self.state.id] ~= self
  then
    return "not_sent", "stale_subject"
  end
  if type(option_index) == "string" then
    local decoded = PhoneInteractionPayload.decode(option_index)
    if decoded == nil or decoded.sequence ~= sequence or decoded.response == nil then
      return "not_sent", "unavailable"
    end
    local pending = self.history:current_question(subject, revision, sequence, "plan_review")
      or self.history:current_question(subject, revision, sequence, "question_set")
    if pending == nil then
      return "not_sent", "stale_subject"
    end
    local result = decoded.response
    if pending.data.kind == "plan_review" then
      for key in pairs(result) do
        if key ~= "outcome" and key ~= "feedback" then
          return "not_sent", "unavailable"
        end
      end
    else
      result = PhoneInteractionPayload.question_response(pending.data, result)
    end
    local response = result and Interactions.response(pending.data, result) or nil
    if
      response == nil or not PhoneAdmissionGate.check_answer(gate, self, subject, revision, sequence, option_index)
    then
      return "not_sent", "unavailable"
    end
    local sent = answer_interaction(self, pending, response)
    if not sent then
      return "unknown", "unavailable"
    end
    return "sent"
  end
  local pending = self.history:current_question(subject, revision, sequence)
  local permission = self.permission_active
  local permission_data = permission and permission.data or nil
  local permission_answer = false
  if pending == nil and permission_data ~= nil then
    permission_answer = subject == self.option_observer_id
      and revision == self.history.revision
      and sequence == revision
      and self.state.status == "waiting_permission"
      and self.permission_event ~= nil
      and not Projection.permission(permission_data).incomplete
  end
  if type(option_index) ~= "number" or option_index < 1 or option_index % 1 ~= 0 then
    return "not_sent", "stale_subject"
  end
  if pending == nil then
    if not permission_answer or permission_data == nil or permission == nil then
      return "not_sent", "stale_subject"
    end
    local selected = permission_data.options[option_index]
    local response = Permission.gates.select_response(selected)
    if
      response == nil or not PhoneAdmissionGate.check_answer(gate, self, subject, revision, sequence, option_index)
    then
      return "not_sent", "unavailable"
    end
    local sent = respond_permission(self, permission, response)
    return sent and "sent" or "unknown", sent and nil or "unavailable"
  end
  local question = pending.data.questions[1]
  local selected = question.options[option_index]
  if selected == nil then
    return "not_sent", "stale_subject"
  end
  local result = { outcome = "accepted", answers = { [question.question] = { selected.label } } }
  if selected.preview ~= nil then
    result.annotations = { [question.question] = { preview = selected.preview } }
  end
  local response = Interactions.response(pending.data, result)
  if response == nil then
    return "not_sent", "unavailable"
  end
  if not PhoneAdmissionGate.check_answer(gate, self, subject, revision, sequence, option_index) then
    return "not_sent", "unavailable"
  end
  local sent = answer_interaction(self, pending, response)
  if not sent then
    return "unknown", "unavailable"
  end
  return "sent"
end

---Read committed usage associations for this Session, even before load completes.
---Await pending registry writes first; loading history never records it again.
---Missing or ambiguous associations must
---not be inferred from timestamps, attempt counts, or the current option tuple.
---@param self louiselm.session.Session
---@param callback louiselm.session.UsageHistoryCallback Called once on the main loop; invalid identity/storage errors are typed.
function Session:usage_history(callback)
  local store = self.owner.recording
  if #store.queue > 0 then
    store:flush(function(err)
      if err ~= nil then
        callback(nil, err)
      else
        store:usage_history(self.state.agent, self.acp_session_id, callback)
      end
    end)
  else
    store:usage_history(self.state.agent, self.acp_session_id, callback)
  end
end

---@class louiselm.session.OptionUsage
---@field value string|boolean Candidate advertised value.
---@field provider? string Resolved candidate Provider.
---@field summary? louiselm.session.CohortSummary Exact matching committed history.
---@field error? louiselm.session.RecordingError Candidate attribution failure.
---@alias louiselm.session.OptionUsageCallback fun(candidates: louiselm.session.OptionUsage[]?, error?: louiselm.session.RecordingError)

---Read usage for each advertised value, holding every other active option fixed.
---Resolves Provider separately per candidate. Snapshots options at invocation;
---callers must discard results if the confirmed configuration changes meanwhile.
---Flushes pending observations first. Never reads legacy marginal history.
---@param self louiselm.session.Session
---@param option_id string Advertised option ID.
---@param callback louiselm.session.OptionUsageCallback Called once on the main loop; invalid options, storage and attribution failures are typed.
function Session:option_usage(option_id, callback)
  local option
  for _, candidate in ipairs(self.state.config_options) do
    if candidate.id == option_id then
      option = candidate
      break
    end
  end
  if self.state.status == "disposed" or option == nil then
    nvim.schedule(function()
      callback(nil, { code = "invalid", message = "Session option is unavailable" })
    end)
    return
  end
  local values = option_values(self.state.config_options)
  local choices = option.type == "boolean" and { { value = true }, { value = false } } or option.options or {}
  local candidates, cohorts, indices = {}, {}, {}
  for index, choice in ipairs(choices) do
    local tuple = nvim.deepcopy(values)
    tuple[option_id] = choice.value
    local provider, err = Provider.resolve(self.definition.provider, tuple)
    candidates[index] = { value = choice.value, provider = provider }
    if provider == nil then
      candidates[index].error = { code = "attribution", message = err }
    else
      indices[#indices + 1] = index
      cohorts[#cohorts + 1] = { agent = self.state.agent, provider = provider, options = tuple }
    end
  end
  local store = self.owner.recording
  local function query(err)
    if err ~= nil then
      callback(nil, err)
      return
    end
    if #cohorts == 0 then
      callback(candidates)
      return
    end
    store:usage_summaries(cohorts, function(summaries, query_error)
      if summaries == nil then
        callback(nil, query_error)
        return
      end
      for index, summary in ipairs(summaries) do
        candidates[indices[index]].summary = summary
      end
      callback(candidates)
    end)
  end
  if #store.queue > 0 then
    store:flush(query)
  else
    nvim.schedule(function()
      query(nil)
    end)
  end
end

---Set the display name and queue its persistence without changing the ACP session.
---Temporary names stay in memory. Other names set before the ACP identity arrives are saved during startup. Persistence
---completion/failure is reported through recording_changed; failed writes remain retryable.
---@param self louiselm.session.Session
---@param name string New non-empty session name.
---@return boolean renamed
---@return string? error_message
function Session:set_name(name)
  if self.state.status == "disposed" then
    return false, "session is disposed"
  end
  if type(name) ~= "string" or name == "" then
    return false, "session name must be a non-empty string"
  end
  self.state.name = name
  self.custom_name = name
  if self.acp_session_id ~= nil and not self.state.temporary then
    self.owner.recording:save_session_name(self.state.agent, self.acp_session_id, name)
  end
  emit(self, "state_changed", { status = self.state.status, activity = self.state.activity })
  return true
end

---@param self louiselm.session.Session
---@param callback fun(valid: boolean)
---@param configuring? boolean The requested pair is still being established.
local function verify_selection(self, callback, configuring)
  local admission = self.admission
  if admission == nil then
    callback(true)
    return
  end
  if self.helper_revision then
    self.owner.qualification:revision(function(revision, err)
      callback(err == nil and revision == self.helper_revision)
    end)
    return
  end
  local guard = admission.guard
  if guard == nil then
    callback(true)
    return
  end
  local function finish(revision, err)
    if self.admission ~= admission or admission.settled or self.state.status == "disposed" then
      return
    end
    callback(
      err == nil
        and not guard.context_changed
        and (guard.revision == nil or revision == guard.revision)
        and self.state.auto_mode == "auto"
        and nvim.deep_equal(guard.definition, self.definition)
        and (
          configuring
          or guard.expected_options == nil
          or nvim.deep_equal(guard.expected_options, option_values(self.state.config_options))
        )
    )
  end
  if guard.revision == nil then
    finish(nil, nil)
  else
    self.owner.qualification:revision(finish)
  end
end

---@param self louiselm.session.Session
---@param prompt table
---@param turn_id string
---@param provider string
---@param before_dispatch? fun(turn_id: string): boolean, string?
local function prepare_prompt(self, prompt, turn_id, provider, before_dispatch)
  local client = self.client
  if client == nil then
    fail(self, "session has no ACP client")
    return
  end
  local values = option_values(self.state.config_options)
  local prepared_config_options = nvim.deepcopy(self.state.config_options)
  self.state.turn_identity = {
    agent = self.state.agent,
    provider = provider,
    model = Validation.model_value(self.state.config_options),
    options = values,
  }
  self.recording_turn = { id = turn_id, sequence = 0, finished = false, dispatched = false }
  local prepared = nvim.deepcopy(self.state.turn_identity)
  prepared.id, prepared.acp_session_id = turn_id, self.acp_session_id
  prepared.prepared_at = os.date("!%Y-%m-%dT%H:%M:%SZ")
  prepared.cost_baseline = nvim.deepcopy(self.state.cost)
  self.state.recording_pending = true
  -- Queue the initial fact immediately, so Cancellation/Disposal observations
  -- cannot overtake it. flush also retries any earlier failed registry writes.
  self.owner.recording:append(prepared)
  set_status(self, "preparing")
  if self.admission ~= nil then
    record_decision(self, self.admission)
  end
  self.owner.recording:flush(function(err)
    if self.state.status ~= "preparing" or self.state.turn_id ~= turn_id then
      return
    end
    if err ~= nil then
      reject_prompt(self, err.message, "recording_failed")
      return
    end
    local turn = self.recording_turn
    if turn == nil or turn.finished then
      return
    end
    if self.agent_running then
      reject_prompt(self, "Agent started processing while preparing; submit the prompt after it becomes idle")
      return
    end
    set_status(self, "prompting")
    -- A state observer may dispose/cancel synchronously before the write.
    if self.state.status ~= "prompting" then
      return
    end
    verify_selection(self, function(valid)
      if self.state.status ~= "prompting" or self.state.turn_id ~= turn_id then
        return
      end
      if not valid then
        reject_prompt(self, "Auto selection changed while preparing; submit the prompt again", "selection_changed")
        return
      end
      if self.agent_running then
        reject_prompt(self, "Agent started processing while preparing; submit the prompt after it becomes idle")
        return
      end
      if
        self.queue ~= nil
        and self.queue.replacement_turn_id == turn_id
        and not self.queue:replacement_authorized(turn_id)
      then
        reject_prompt(self, "replacement authorization changed before dispatch", "cancelled")
        return
      end
      if
        self.queue ~= nil
        and self.queue.phone_queue_turn_id == turn_id
        and not self.queue:phone_queue_authorized(turn_id)
      then
        reject_prompt(self, "phone queue authority changed before dispatch", "cancelled")
        return
      end
      local current_values = option_values(self.state.config_options)
      local current_provider = Provider.resolve(self.definition.provider, current_values)
      if
        not nvim.deep_equal(current_values, prepared.options)
        or Validation.model_value(self.state.config_options) ~= prepared.model
        or current_provider ~= prepared.provider
        or not nvim.deep_equal(self.state.cost, prepared.cost_baseline)
      then
        reject_prompt(
          self,
          "Session attribution changed while preparing; submit the prompt again",
          "attribution_changed"
        )
        return
      end
      if before_dispatch then
        local ok, accepted, reason = pcall(before_dispatch, turn_id)
        if not ok then
          reason = "dispatch check failed"
        end
        if self.state.status ~= "prompting" or self.state.turn_id ~= turn_id then
          return
        end
        if not ok or accepted ~= true then
          reject_prompt(self, reason or "reviewed instruction changed before dispatch", "cancelled")
          return
        end
      end
      local request_id, request_error = client:prompt(
        { sessionId = self.acp_session_id, prompt = prompt, _meta = BulkRead.begin(self) },
        function(result, rpc_error)
          handle_prompt_result(self, result, rpc_error)
        end
      )
      if request_id == nil then
        -- A failed transport write cannot prove that the peer received nothing.
        fail(self, request_error or "ACP prompt request could not be sent")
        return
      end
      turn.dispatched = true
      local had_plan = self.state.plan ~= nil
      self.state.plan = nil
      self.answering_id = turn_id
      local superseded = self.state.unread_turn_id
      self.state.unread_turn_id, self.state.unread_answer_index = nil, nil
      -- A refused admission did no work and must leave the stop visible.
      local cleared = clear_session_failure(self)
      self.turn_config_id = turn_id
      self.turn_config_options = prepared_config_options
      self.transcript_turn = self.transcript_turn + 1
      record_observation(self, "dispatch", { request_id = request_id, transcript_turn = self.transcript_turn })
      local display_text = self.admission and self.admission.display_text or nil
      settle_admission(self, "dispatched")
      emit(self, "prompt_dispatched", {
        turn_id = turn_id,
        prompt = nvim.deepcopy(prompt),
        display_text = display_text,
        queue_entry = self.queue and self.queue:entry_for_turn(turn_id) or nil,
      })
      if cleared or superseded or had_plan then
        emit(self, "state_changed", { status = self.state.status, activity = self.state.activity })
      end
    end)
  end)
end

---@param option louiselm.session.ConfigOption?
---@param value string?
---@return boolean
local function advertised(option, value)
  if option == nil or option.type ~= "select" then
    return false
  end
  for _, choice in ipairs(option.options or {}) do
    if choice.value == value then
      return true
    end
  end
  return false
end

---@param self louiselm.session.Session
---@param prompt table
---@param turn_id string
---@param before_dispatch? fun(turn_id: string): boolean, string?
local function configure_auto(self, prompt, turn_id, before_dispatch)
  local admission = self.admission
  if admission == nil or admission.origin ~= "auto" or admission.id ~= turn_id or self.state.status ~= "admitting" then
    return
  end
  if
    type(admission.requested.model) ~= "string"
    or (admission.requested.effort ~= nil and type(admission.requested.effort) ~= "string")
  then
    reject_prompt(self, "Auto baseline configuration is invalid", "baseline_unavailable")
    return
  end
  local requested = admission.requested
  ---@cast requested { model: string, effort?: string } -- An Auto admission owns the validated Agent baseline.
  local model = category_option(self.state.config_options, "model")
  if not advertised(model, requested.model) then
    reject_prompt(self, "Auto baseline Model is not advertised by this Agent", "baseline_unavailable")
    return
  end
  local function finish()
    if self.state.status ~= "admitting" or self.admission ~= admission then
      return
    end
    local effort = category_option(self.state.config_options, "thought_level")
    if (effort == nil and requested.effort ~= nil) or (effort ~= nil and not advertised(effort, requested.effort)) then
      reject_prompt(self, "Auto baseline effort is not supported by this Agent's current Model", "baseline_unavailable")
      return
    end
    model = category_option(self.state.config_options, "model")
    if
      model == nil
      or model.current_value ~= requested.model
      or (effort ~= nil and effort.current_value ~= requested.effort)
    then
      reject_prompt(self, "Auto baseline configuration is not confirmed", "configuration_mismatch")
      return
    end
    local values = option_values(self.state.config_options)
    local provider, provider_error = Provider.resolve(self.definition.provider, values)
    if provider == nil then
      reject_prompt(self, "agents." .. self.state.agent .. ".provider: " .. provider_error, "baseline_unavailable")
      return
    end
    verify_selection(self, function(valid)
      if self.state.status ~= "admitting" or self.admission ~= admission then
        return
      end
      if valid then
        prepare_prompt(self, prompt, turn_id, provider, before_dispatch)
      else
        reject_prompt(self, "Auto selection changed while preparing; submit the prompt again", "selection_changed")
      end
    end)
  end
  local function write_option(option, value, next_step)
    if option.current_value == value then
      next_step()
      return
    end
    local client = self.client
    if client == nil then
      fail(self, "session has no ACP client")
      return
    end
    local params = { sessionId = self.acp_session_id, configId = option.id, value = value }
    admission.in_flight = true
    local request_id, request_error
    request_id, request_error = client:set_config_option(params, function(result, rpc_error)
      if self.state.status == "disposed" or self.state.status == "error" or self.admission ~= admission then
        return
      end
      admission.in_flight = false
      if rpc_error ~= nil then
        fail_request(self, "Auto configuration", rpc_error)
        return
      end
      local options, options_error = Validation.config_options(type(result) == "table" and result.configOptions)
      if type(result) ~= "table" or result.configOptions == nil then
        options, options_error = nil, "missing configOptions"
      end
      if options == nil then
        fail(self, "ACP Auto configuration returned malformed configOptions: " .. (options_error or "invalid options"))
        return
      end
      ---@cast request_id string|number
      accept_options(self, options, { id = request_id, option = option.id, value = value })
      emit(self, "config_options_changed", nvim.deepcopy(options))
      if self.state.status == "disposed" or self.state.status == "error" then
        return
      end
      local confirmed = Validation.find_option(options, option.id)
      if confirmed == nil or confirmed.current_value ~= value then
        reject_prompt(self, "ACP Auto configuration did not confirm requested " .. option.id, "configuration_mismatch")
        return
      end
      if admission.cancelled then
        settle_admission(self, "cancelled", "cancelled")
        set_status(self, settled_status(self))
        return
      end
      next_step()
    end)
    if request_id == nil then
      admission.in_flight = false
      fail(self, request_error or "ACP Auto configuration request could not be sent")
    else
      admission.requests[option.id] = request_id
    end
  end
  local function set_option(option, value, next_step)
    if
      not (
        admission.decision.selection
        and admission.decision.selection.classifier
        and admission.decision.reason == "qualified"
      )
    then
      write_option(option, value, next_step)
      return
    end
    verify_selection(self, function(valid)
      if self.state.status ~= "admitting" or self.admission ~= admission then
        return
      end
      if not valid or self.agent_running then
        reject_prompt(self, "Auto selection changed while preparing; submit the prompt again", "selection_changed")
        return
      end
      write_option(option, value, next_step)
    end, true)
  end
  set_option(model, requested.model, function()
    if self.state.status ~= "admitting" then
      return
    end
    local effort = category_option(self.state.config_options, "thought_level")
    if effort == nil then
      finish()
    elseif not advertised(effort, requested.effort) then
      reject_prompt(self, "Auto baseline effort is not supported by this Agent's current Model", "baseline_unavailable")
    else
      set_option(effort, requested.effort, finish)
    end
  end)
end

---@param self louiselm.session.Session
---@param prompt table[]
---@param metadata? louiselm.routing.SubmissionMetadata
---@param callback fun(selection: louiselm.routing.SelectionDecision)
local function select_auto(self, prompt, metadata, callback)
  local admission = self.admission
  if admission == nil then
    return
  end
  local definition, options = nvim.deepcopy(self.definition), nvim.deepcopy(self.state.config_options)
  admission.guard = { definition = definition }
  local auto = definition.auto
  if auto == nil then
    return
  end
  local baseline = { model = auto.model, effort = auto.effort }
  local function fallback(reason)
    callback({ reason = "baseline", requested = baseline, baseline = baseline, fallback_reason = reason })
  end
  if self.state.routing_recovery ~= nil then
    fallback("economical_failure")
    return
  end
  local scope, reason =
    Routing.scope({ agent = self.state.agent, definition = definition, options = options, metadata = metadata })
  if scope == nil then
    if
      auto.classifier
      and not (metadata and (metadata.workload or metadata.parent_turn_id))
      and (reason == "workload_unknown" or reason == "rule_missing")
    then
      Classifier.start(self, admission, options, prompt, metadata or {}, function(selection)
        if
          self.state.auto_mode ~= "auto"
          or not nvim.deep_equal(definition, self.definition)
          or not nvim.deep_equal(options, self.state.config_options)
        then
          reject_prompt(self, "Auto selection changed while preparing; submit the prompt again", "selection_changed")
          return
        end
        if selection then
          callback(selection)
        elseif admission.decision.selection then
          admission.decision.selection.fallback_reason = reason
          callback(admission.decision.selection)
        end
      end)
      return
    end
    fallback(reason)
    return
  end
  self.owner.qualification:revision(function(revision, revision_error)
    if self.admission ~= admission or self.state.status ~= "admitting" then
      return
    end
    if revision == nil or revision_error ~= nil then
      fallback("approval_unavailable")
      return
    end
    admission.guard.revision = revision
    local lookup = {
      workload = scope.workload,
      baseline = scope.baseline,
      candidate = scope.candidate,
      policy_revision = scope.policy_revision,
    }
    self.owner.qualification:lookup(lookup, revision, function(approved, lookup_error)
      if self.admission ~= admission or self.state.status ~= "admitting" then
        return
      end
      if
        not nvim.deep_equal(definition, self.definition) or not nvim.deep_equal(options, self.state.config_options)
      then
        reject_prompt(self, "Auto selection changed while preparing; submit the prompt again", "selection_changed")
        return
      end
      local selection = Routing.select(scope, approved)
      if lookup_error ~= nil then
        selection.fallback_reason = "approval_unavailable"
      end
      if selection.qualification ~= nil then
        selection.qualification.approval_revision = revision
      end
      if selection.reason == "qualified" then
        admission.guard.expected_options = scope.candidate.options
      end
      callback(selection)
    end)
  end)
end

local function prompt_session(self, prompt, callback, correlation, display_text, phone_gate, before_dispatch)
  if self.rewind_pending or self.disposal_callbacks ~= nil then
    return nil, "session is not ready"
  end
  if #self.interactions > 0 then
    return nil, "session is waiting for an interaction"
  end
  if self.state.status ~= "ready" then
    return nil, "session is not ready"
  end
  if display_text ~= nil and type(display_text) ~= "string" then
    return nil, "display_text must be a string"
  end
  if type(prompt) == "string" then
    if display_text == nil then
      display_text = prompt
    end
    prompt = { { type = "text", text = prompt } }
  elseif type(prompt) ~= "table" then
    return nil, "prompt must be a string or table"
  end
  if not Routing.valid_metadata(correlation) then
    return nil, "invalid prompt routing metadata"
  end
  if self.client == nil then
    return nil, "session has no ACP client"
  end
  local provider, provider_error
  local auto = self.state.auto_mode == "auto" and self.definition.auto or nil
  if auto == nil then
    if self.state.manual_pair ~= nil then
      if not nvim.deep_equal(current_pair(self), self.state.manual_pair) then
        return nil, "operator-pinned Model/effort pair is no longer confirmed"
      end
    end
    provider, provider_error = Provider.resolve(self.definition.provider, option_values(self.state.config_options))
    if provider == nil then
      return nil, "agents." .. self.state.agent .. ".provider: " .. provider_error
    end
  end
  local turn_id, identity_error = random_id()
  if turn_id == nil then
    return nil, identity_error
  end
  prompt = nvim.deepcopy(prompt)
  if phone_gate ~= nil and not PhoneAdmissionGate.check(phone_gate, self, display_text) then
    return nil, "phone admission unavailable"
  end
  self.codex_turn_failed = nil
  self.rejected_tools = {}
  self.state.current_turn = self.state.current_turn + 1
  self.state.turn_id = turn_id
  if self.queue ~= nil and self.queue.replacement_starting and self.queue.replacement_turn_id == nil then
    self.queue.replacement_turn_id = turn_id
  end
  if self.queue ~= nil and self.queue.phone_queue_starting and self.queue.phone_queue_turn_id == nil then
    self.queue.phone_queue_turn_id = turn_id
  end
  self.state.turn_identity = nil
  self.state.reader_outcome = nil
  self.state.turn_options_changed = false
  self.state.usage = nil
  self.turn_done_turn = nil
  self.prompt_callback = callback
  self.recording_turn = nil
  retire_usage(self)
  self.admission = nil
  local origin = auto ~= nil and "auto"
    or (correlation ~= nil and correlation.parent_turn_id ~= nil and "helper" or "manual")
  local requested
  if auto ~= nil then
    requested = { model = auto.model, effort = auto.effort }
  else
    local model = category_option(self.state.config_options, "model")
    local effort = category_option(self.state.config_options, "thought_level")
    requested = { model = model and model.current_value, effort = effort and effort.current_value }
  end
  local decision = {
    turn_id = turn_id,
    origin = origin,
    reason = origin == "auto" and "baseline" or (origin == "helper" and "parent_correlation" or "current_pair"),
    requested = requested,
    parent_turn_id = correlation and correlation.parent_turn_id or nil,
    recovery = nvim.deepcopy(self.state.routing_recovery),
    selection = auto and {
      reason = "baseline",
      requested = requested,
      baseline = requested,
      fallback_reason = "selection_incomplete",
    } or nil,
  }
  local admission = {
    id = turn_id,
    origin = origin,
    requested = requested,
    requests = {},
    started_at = nvim.uv.hrtime(),
    in_flight = false,
    cancelled = false,
    settled = false,
    decision = decision,
    decision_recorded = false,
    reader_workload = BulkRead.match(self.reader_policy, correlation),
    display_text = display_text,
  }
  self.admission = admission
  if origin == "manual" then
    prepare_prompt(self, prompt, turn_id, provider, before_dispatch)
  else
    -- Reserve the Session before publishing a decision to reentrant listeners.
    self.state.status = "admitting"
    local function publish(selection)
      if self.state.status ~= "admitting" or self.admission ~= admission then
        return
      end
      if selection ~= nil then
        admission.requested = selection.requested
        decision.reason, decision.requested, decision.selection = selection.reason, selection.requested, selection
      end
      record_decision(self, admission)
      if self.state.status == "admitting" then
        emit(self, "state_changed", { status = "admitting", previous_status = "ready" })
      end
      self.owner.recording:flush(function(err)
        if self.state.status ~= "admitting" or self.admission ~= admission then
          return
        end
        if err ~= nil then
          reject_prompt(self, err.message, "recording_failed")
        elseif auto == nil then
          local current_provider, current_error =
            Provider.resolve(self.definition.provider, option_values(self.state.config_options))
          if current_provider == nil then
            reject_prompt(self, "agents." .. self.state.agent .. ".provider: " .. current_error, "attribution_changed")
          else
            prepare_prompt(self, prompt, turn_id, current_provider, before_dispatch)
          end
        else
          configure_auto(self, prompt, turn_id, before_dispatch)
        end
      end)
    end
    if auto == nil then
      publish(nil)
    else
      select_auto(self, prompt, nvim.deepcopy(correlation), publish)
      if admission.stop_classifier then
        emit(self, "classifier_changed", { turn_id = admission.id })
      end
    end
  end
  return turn_id
end

---Admit a prompt under the current pair or exact approved Auto workload rule.
---Every submission settles under the returned ID even if no turn dispatches.
---@param self louiselm.session.Session
---@param prompt louiselm.session.Prompt Text or ACP prompt content table.
---@param callback? fun(result: unknown, error?: string, peer_ended?: boolean) Called once unless disposed. Only an Agent error reply sets peer_ended.
---@param correlation? louiselm.routing.SubmissionMetadata Optional helper ancestry and explicit routing metadata; the parent need not have dispatched.
---@param display_text? string Caller-owned visible prompt text, excluding attached context; defaults to a string prompt.
---@param before_dispatch? fun(turn_id: string): boolean, string? Synchronous read-only veto immediately before transport. Only true permits dispatch.
---@return string? turn_id Stable local admission and eventual turn ID, never proof of peer receipt.
---@return string? error_message Immediate validation, state, Provider, or random identity error.
function Session:prompt(prompt, callback, correlation, display_text, before_dispatch)
  if before_dispatch ~= nil and type(before_dispatch) ~= "function" then
    return nil, "before_dispatch must be a function"
  end
  return prompt_session(self, prompt, callback, correlation, display_text, nil, before_dispatch)
end

---Admit the exact phone text through its one-use registered gate.
---@param text string Phone-authored text without desktop draft or context.
---@param gate table Gate bound to this Session, revision, payload and live receiver.
---@param callback? fun(result: unknown, error?: string, peer_ended?: boolean) Called once on completion or failure. Only an Agent error reply sets peer_ended.
---@return string? turn_id Stable local admission ID.
---@return string? error_message Immediate refusal.
function Session:prompt_phone(text, gate, callback, identity)
  if type(text) ~= "string" or type(gate) ~= "table" or self.owner.sessions[self.state.id] ~= self then
    return nil, "phone admission unavailable"
  end
  local queue = self.queue
  if
    queue ~= nil
    and not queue.recovered
    and queue.state.recovery_review
    and queue.state.uncertain
    and not queue.busy
    and #queue.operations == 0
    and self.state.status == "ready"
  then
    -- This is a new, separately authorized phone Send. The interrupted entry
    -- stays untouched until the desktop operator decides its outcome.
    return prompt_session(self, text, callback, nil, text, gate)
  end
  local waiting = queue ~= nil
    and (
      queue.pause_requested
      or queue.state.paused
      or queue.state.uncertain
      or queue.busy
      or #queue.operations > 0
      or #queue.state.entries > 0
      or queue.state.active ~= nil
      or queue.state.replacement ~= nil
    )
  if self.state.status ~= "ready" or waiting then
    if not PhoneAdmissionGate.check(gate, self, text) then
      return nil, "phone admission unavailable"
    end
    local phone_origin = type(identity) == "table"
        and {
          grant_id = identity.grant_id,
          grant_revision = identity.grant_revision,
          receiver_identity = identity.receiver_identity,
          action_identity = nvim.deepcopy(identity),
        }
      or nil
    if phone_origin == nil then
      return nil, "phone admission unavailable"
    end
    local started, error_message = enqueue(self, text, function(id, err)
      if callback ~= nil then
        callback(id, err)
      end
    end, nil, text, {}, phone_origin)
    if not started then
      return nil, error_message
    end
    return "queued"
  end
  return prompt_session(self, text, callback, nil, text, gate)
end

local function cancel_turn(self, replacing)
  if
    self.state.status == "ready"
    and self.queue ~= nil
    and (
      self.queue.busy
      or #self.queue.operations > 0
      or #self.queue.state.entries > 0
      or self.queue.state.active ~= nil
      or self.queue.state.replacement ~= nil
    )
  then
    self.queue:pause("turn stopped; review the queue")
    return true
  end
  if
    self.state.status == "admitting"
    or self.state.status == "preparing"
    or self.state.status == "prompting"
    or self.state.status == "running"
    or self.state.status == "waiting_permission"
    or self.state.status == "cancelling"
  then
    if self.queue == nil then
      self.queue = Queue.new(self, self.owner.queue_store)
    end
    if self.queue ~= nil then
      self.queue:pause("turn stopped; review the queue")
    else
      self.queue_pause_reason = "turn stopped; review the queue"
    end
  end
  if
    self.state.status == "admitting"
    or (
      self.state.status == "cancelling"
      and self.admission ~= nil
      and not self.admission.settled
      and self.recording_turn == nil
    )
  then
    local admission = self.admission
    if admission == nil then
      return false, "Auto admission is unavailable"
    end
    if admission.cancelled then
      return true
    end
    admission.cancelled = true
    local message = "Admission cancelled; prompt was not sent"
    local completion = self.prompt_callback
    self.prompt_callback = nil
    emit(self, "prompt_rejected", { turn_id = admission.id, message = message })
    if completion ~= nil then
      completion(nil, message)
    end
    if admission.in_flight then
      set_status(self, "cancelling")
    else
      settle_admission(self, "cancelled", "cancelled")
      set_status(self, settled_status(self))
    end
    return true
  end
  if
    self.state.status == "preparing"
    or (self.state.status == "prompting" and self.recording_turn ~= nil and not self.recording_turn.dispatched)
  then
    record_observation(self, "outcome", { outcome = "not_sent", peer_response = false })
    settle_admission(self, "cancelled", "cancelled")
    complete_turn(self, { stopReason = "cancelled" })
    return true
  end
  if
    self.state.status ~= "prompting"
    and self.state.status ~= "running"
    and self.state.status ~= "waiting_permission"
    and self.state.status ~= "cancelling"
  then
    return false, "session is not prompting"
  end
  local client = self.client
  if client == nil then
    return false, "session has no ACP client"
  end
  set_status(self, "cancelling")
  local sent, send_error = client:cancel({ sessionId = self.acp_session_id })
  if not sent then
    local message = send_error or "ACP cancel request could not be sent"
    fail(self, message)
    return false, message
  end
  record_observation(self, "cancel_requested", {})
  local permission_error = retire_permissions(self, true)
  local interaction_error = cancel_interactions(self)
  local cancellation_error = permission_error or interaction_error
  if cancellation_error ~= nil then
    fail(self, cancellation_error)
    return false, cancellation_error
  end
  clear_session_failure(self)
  if not replacing and not self.stop_watch then
    watch_stop(self)
  end
  return true
end

local function tracked_cancel(self, target, replacing)
  if self.queue == nil then
    local queue, err = Queue.new(self, self.owner.queue_store)
    if queue == nil then
      return false, err
    end
    self.queue = queue
  end
  local queue = self.queue
  local local_only = self.state.status == "admitting"
    or self.state.status == "preparing"
    or (self.state.status == "prompting" and self.recording_turn ~= nil and not self.recording_turn.dispatched)
  queue:record_stop(target, "requesting")
  local sent, err = cancel_turn(self, replacing)
  queue:record_stop(target, sent and (local_only and "not_sent" or "requested") or "unknown")
  return sent, err
end

---Request cancellation of the active prompt or autonomous agent processing.
---@param self louiselm.session.Session
---@return boolean sent
---@return string? error_message ACP write or state error.
function Session:cancel()
  local vetoed = false
  if self.queue ~= nil and self.state.turn_id ~= nil then
    vetoed = self.queue:veto_replacement(self.state.turn_id)
  end
  if vetoed and self.state.status == "cancelling" then
    watch_stop(self)
    if not self.queue.stop_pending then
      self.queue:record_stop(self.state.turn_id, "vetoed")
    end
    return true
  end
  if self.queue ~= nil and self.state.turn_id ~= nil and self.turn_done_turn ~= self.state.current_turn then
    return tracked_cancel(self, self.state.turn_id)
  end
  return cancel_turn(self)
end

---Stop one reviewed turn; a late request never retargets a later turn.
---@param self louiselm.session.Session
---@param turn_id string Exact turn returned by prompt or inspect.
---@return boolean sent
---@return string? error_message Stale turn, lifecycle, or ACP write error.
function Session:stop(turn_id)
  if type(turn_id) ~= "string" or turn_id == "" then
    return false, "invalid turn identity"
  end
  local vetoed = self.queue ~= nil and self.queue:veto_replacement(turn_id)
  if self.state.turn_id ~= turn_id and not vetoed then
    return false, "turn changed; review it again"
  end
  if self.state.turn_id == turn_id and self.turn_done_turn == self.state.current_turn and not vetoed then
    return false, "turn already completed"
  end
  if vetoed and self.state.status == "ready" then
    self.queue:record_stop(turn_id, "vetoed")
    return true
  end
  if vetoed and self.state.status == "cancelling" then
    watch_stop(self)
    if not self.queue.stop_pending then
      self.queue:record_stop(turn_id, "vetoed")
    end
    return true
  end
  return tracked_cancel(self, turn_id)
end

---Reserve a frozen replacement and request cancellation of the exact active turn.
---The callback acknowledges durable reservation, not cancellation or dispatch.
---@param self louiselm.session.Session
---@param turn_id string Exact currently active turn.
---@param prompt louiselm.session.Prompt
---@param callback fun(id: string?, error_message?: string)
---@param correlation? louiselm.routing.SubmissionMetadata
---@param display_text? string
---@param contexts? table[]
---@return boolean started
---@return string? error_message Stale turn, unavailable queue, or validation error.
local function stop_and_send(self, turn_id, prompt, callback, correlation, display_text, contexts, phone_authority)
  if
    type(turn_id) ~= "string"
    or turn_id == ""
    or self.state.turn_id ~= turn_id
    or self.turn_done_turn == self.state.current_turn
  then
    return false, "turn changed; review it again"
  end
  if
    self.state.status ~= "admitting"
    and self.state.status ~= "preparing"
    and self.state.status ~= "prompting"
    and self.state.status ~= "running"
    and self.state.status ~= "waiting_permission"
  then
    return false, "turn is not active"
  end
  if self.queue == nil then
    local queue, err = Queue.new(self, self.owner.queue_store)
    if queue == nil then
      return false, err
    end
    self.queue = queue
  end
  return self.queue:stop_and_send(
    turn_id,
    prompt,
    correlation,
    display_text or (type(prompt) == "string" and prompt or ""),
    contexts or {},
    callback,
    function()
      return tracked_cancel(self, turn_id, true)
    end,
    phone_authority
  )
end

function Session:stop_and_send(turn_id, prompt, callback, correlation, display_text, contexts)
  return stop_and_send(self, turn_id, prompt, callback, correlation, display_text, contexts)
end

---Reserve a phone's exact frozen replacement under its first live gate.
function Session:stop_and_send_phone(turn_id, text, authority, gate, callback)
  if
    type(text) ~= "string"
    or type(callback) ~= "function"
    or self.owner.sessions[self.state.id] ~= self
    or type(authority) ~= "table"
    or not PhoneAdmissionGate.check_stop_and_send(gate, self, turn_id, text, authority.operation_id)
  then
    return false, "phone admission unavailable"
  end
  local phone = {
    operation_id = authority.operation_id,
    grant_id = authority.grant_id,
    grant_revision = authority.grant_revision,
    period_id = authority.period_id,
    receiver_identity = authority.receiver_identity,
    controller_id = authority.controller_id,
    subject_id = authority.subject_id,
  }
  return stop_and_send(self, turn_id, text, callback, nil, text, {}, phone)
end

---Apply a fresh phone gate to one acknowledged reserved replacement.
function Session:authorize_phone_replacement(target, entry, operation, authority, gate, callback)
  if self.owner.sessions[self.state.id] ~= self or self.queue == nil then
    return false, "phone admission unavailable"
  end
  return self.queue:authorize_phone_replacement(target, entry, operation, authority, gate, callback)
end

local function set_config_option(self, id, value, callback, phone_gate)
  if self.state.status ~= "ready" then
    return nil, "session is not idle"
  end
  if type(id) ~= "string" or id == "" then
    return nil, "config option id must be a non-empty string"
  end
  local option = Validation.find_option(self.state.config_options, id)
  if option == nil then
    return nil, "unknown config option '" .. id .. "'"
  end
  if option.type == "boolean" then
    if type(value) ~= "boolean" then
      return nil, "boolean config option requires a boolean value"
    end
  else
    if type(value) ~= "string" then
      return nil, "select config option requires a string value"
    end
    local available = false
    for _, item in ipairs(option.options or {}) do
      if item.value == value then
        available = true
        break
      end
    end
    if not available then
      return nil, "config option value is not available"
    end
  end
  local client = self.client
  if client == nil then
    return nil, "session has no ACP client"
  end
  if phone_gate ~= nil and not PhoneAdmissionGate.prepare_setting(phone_gate, self, id, value) then
    return nil, "phone admission unavailable", false
  end
  local params = { sessionId = self.acp_session_id, configId = id, value = value }
  if option.type == "boolean" then
    params.type = "boolean"
  end
  set_status(self, "configuring")
  if self.state.status ~= "configuring" then
    return nil, "session is no longer configuring", false
  end
  if
    phone_gate ~= nil
    and (
      self.owner.sessions[self.state.id] ~= self or not PhoneAdmissionGate.check_setting(phone_gate, self, id, value)
    )
  then
    set_status(self, settled_status(self))
    return nil, "phone admission unavailable", false
  end
  local request_id, request_error
  request_id, request_error = client:set_config_option(params, function(result, rpc_error)
    if self.state.status == "disposed" then
      return
    end
    if rpc_error ~= nil then
      local reason, kind = M.rpc_reason(rpc_error)
      local message = "ACP session/set_config_option failed: " .. reason
      if self.state.auto_mode ~= nil then
        fail(self, message, { rpc_failure = kind })
        if callback ~= nil then
          callback(nil, message)
        end
        return
      end
      set_status(self, settled_status(self))
      if callback ~= nil then
        callback(nil, message)
      end
      return
    end
    local options, options_error = Validation.config_options(type(result) == "table" and result.configOptions)
    if options == nil then
      local message = "ACP session/set_config_option returned malformed configOptions: "
        .. (options_error or "invalid options")
      fail(self, message)
      if callback ~= nil then
        callback(nil, message)
      end
      return
    end
    ---@cast request_id string|number -- ACP returns the ID before receiving the asynchronous response.
    accept_options(self, options, { id = request_id, option = id, value = value })
    local confirmed = Validation.find_option(options, id)
    if confirmed == nil or confirmed.current_value ~= value then
      local message = "ACP session/set_config_option did not confirm requested " .. id
      if self.state.auto_mode ~= nil then
        fail(self, message)
      else
        set_status(self, settled_status(self))
        if self.state.status ~= "disposed" then
          emit(self, "config_options_changed", nvim.deepcopy(self.state.config_options))
        end
      end
      if callback ~= nil and self.state.status ~= "disposed" then
        callback(nil, message)
      end
      return
    end
    local function changed(err)
      if
        err == nil
        and self.state.manual_pair ~= nil
        and not nvim.deep_equal(current_pair(self), self.state.manual_pair)
      then
        err = "operator-pinned Model/effort pair changed before its preference was saved"
      end
      if err ~= nil then
        fail(self, err)
      else
        set_status(self, settled_status(self))
        emit(self, "config_options_changed", nvim.deepcopy(self.state.config_options))
      end
      if callback ~= nil and self.state.status ~= "disposed" then
        callback(err == nil and nvim.deepcopy(self.state.config_options) or nil, err)
      end
    end
    if self.state.auto_mode ~= nil and (option.category == "model" or option.category == "thought_level") then
      self.state.manual_pair = current_pair(self)
      self.state.auto_mode = "manual"
      save_routing(self, changed)
    else
      changed()
    end
  end)
  if request_id == nil then
    set_status(self, settled_status(self))
    return nil, request_error or "ACP config option request could not be sent", true
  end
  return request_id, nil, true
end

---Change a supported option while the session is idle and replace all local options from the response.
---@param id string Option identifier.
---@param value string|boolean New value matching the advertised option kind.
---@param callback? fun(options: louiselm.session.ConfigOption[]?, error?: string) Called with the confirmed replacement list or an error.
---@return string|number? request_id ACP request identifier.
---@return string? error_message Validation, lifecycle, or write error.
function Session:set_config_option(id, value, callback)
  local request, err = set_config_option(self, id, value, callback)
  return request, err
end

---Apply an exact phone-reviewed option at the registered admission boundary.
---@param id string Agent-advertised option identifier.
---@param value string|boolean Reviewed value.
---@param gate table? One-use current phone authority; nil is refused.
---@param callback fun(options: louiselm.session.ConfigOption[]?, error?: string) Agent acknowledgement.
---@return string|number? request_id ACP request identifier.
---@return string? error_message Validation, lifecycle, or write error.
---@return boolean? attempted True if an ACP write was attempted and its effect may be uncertain.
function Session:set_config_option_phone(id, value, gate, callback)
  if type(gate) ~= "table" or self.owner.sessions[self.state.id] ~= self then
    return nil, "phone admission unavailable", false
  end
  return set_config_option(self, id, value, callback, gate)
end

---Disable cancels automatic reading immediately. An active parent continues with
---a permitted direct read. Sent data and charges cannot be recalled.
---Enable applies to future eligible submissions only.
---@param self louiselm.session.Session
---@param enabled boolean
---@return boolean accepted
---@return string? error_message
function Session:set_reader(enabled)
  return BulkRead.set(self, enabled)
end

---Persist Auto baseline admission or pin the current effective pair in this Session.
---The Session stays configuring until durable acknowledgement; Disposal suppresses late delivery.
---@param self louiselm.session.Session
---@param enabled boolean
---@param callback? fun(error?: string) Asynchronous durable acknowledgement.
---@return boolean accepted
---@return string? error_message
function Session:set_auto(enabled, callback)
  if self.state.status ~= "ready" then
    return false, "session is not idle"
  end
  if type(enabled) ~= "boolean" then
    return false, "Auto selection must be a boolean"
  end
  if self.definition.auto == nil then
    return false, "this Agent has no Auto baseline"
  end
  set_status(self, "configuring")
  if self.state.status ~= "configuring" then
    return false, "Session was disposed during routing selection"
  end
  if enabled then
    self.state.auto_mode = "auto"
    self.state.manual_pair = nil
  else
    self.state.auto_mode = "manual"
    self.state.manual_pair = current_pair(self)
  end
  save_routing(self, function(err)
    if err ~= nil then
      fail(self, err)
    else
      set_status(self, settled_status(self))
    end
    if callback ~= nil and self.state.status ~= "disposed" then
      callback(err)
    end
  end)
  return true
end

---@param self louiselm.session.Session
---@param reason? string
---@param callback? louiselm.session.DisposalCallback
---@param abandoning? boolean Editor exit cannot rely on another event loop iteration.
local function dispose(self, reason, callback, abandoning)
  if self.state.status == "disposed" then
    local err = self.disposal_local_failure
    if callback ~= nil then
      nvim.schedule(function()
        callback(err == nil, err)
      end)
    end
    return err == nil, err
  end
  if reason ~= nil and (type(reason) ~= "string" or reason == "" or reason:find("[%z\r\n]")) then
    return false, "disposal reason must be a non-empty single-line string without NUL"
  end
  if callback ~= nil and type(callback) ~= "function" then
    return false, "Disposal callback must be a function"
  end
  if self.disposal_callbacks ~= nil then
    if callback ~= nil then
      self.disposal_callbacks[#self.disposal_callbacks + 1] = callback
    end
    return true
  end
  self.rewind_pending = nil
  self.disposal_callbacks = callback and { callback } or {}
  local function notify_callbacks(disposed, err, release_unfenced)
    local callbacks = self.disposal_callbacks or {}
    self.disposal_callbacks = nil
    for _, notify in ipairs(callbacks) do
      notify(disposed, err, release_unfenced)
    end
  end
  local queue = self.queue
  local needs_fence = queue ~= nil and (queue.busy or queue.state.revision > 0 or queue.state.uncertain)
  record_observation(self, "outcome", { outcome = "disposed", peer_response = false })
  retire_usage(self)
  self.recent = { turns = {} }
  settle_admission(self, "cancelled", "disposed")
  clear_session_failure(self)
  self.state.disposal_reason = reason
  local member = self.shared_member
  local client = self.client
  local dedicated = not member and not abandoning and client or nil
  local close_id = dedicated and dedicated:is_open() and dedicated:supports_close() and self.acp_session_id
  local stopping = dedicated and (close_id or dedicated.transport.await_exit)
  local retire_now = stopping and not close_id and not needs_fence
  local cancel = member
    and (
      self.state.status == "prompting"
      or self.state.status == "waiting_permission"
      or self.state.status == "running"
    )
  set_status(self, (needs_fence or member or stopping) and "disposing" or "disposed")
  if cancel and self.client then
    local sent, err = self.client:cancel({ sessionId = self.acp_session_id })
    if not sent then
      self.disposal_local_failure = err or "could not cancel shared ACP Session"
    end
  end
  local interaction_error = cancel_interactions(self)
  self.permission_store:clear_session(self.state.id)
  local permission_error = retire_permissions(self, member ~= nil)
  self.prompt_callback = nil
  if self.routing_read ~= nil then
    self.routing_read()
    self.routing_read = nil
  end
  if self.name_read ~= nil then
    self.name_read()
    self.name_read = nil
  end
  local closed, close_error = true, nil
  if client ~= nil and not member and not stopping then
    closed, close_error = client:close()
  end
  if not closed or interaction_error ~= nil or permission_error ~= nil then
    self.disposal_local_failure = self.disposal_local_failure
      or close_error
      or interaction_error
      or permission_error
      or "Session process close could not be confirmed"
  end
  local function finish(fence_error)
    if fence_error ~= nil then
      local message = fence_error
      if self.disposal_local_failure ~= nil then
        message = message .. "; local Session shutdown failed: " .. self.disposal_local_failure
      end
      set_status(self, "error")
      emit(self, "error", { message = message, can_continue = false })
      local release_unfenced
      if self.disposal_local_failure == nil and queue ~= nil then
        release_unfenced = function()
          local current = self.owner:get_session(self.state.id)
          if self.state.status ~= "error" or self.queue ~= queue or (current ~= nil and current ~= self) then
            return false, "Session changed before its local view was released"
          end
          queue:detach()
          if current == self then
            self.owner:remove_session(self.state.id)
          end
          self.emitter:clear()
          return true
        end
      end
      notify_callbacks(false, message, release_unfenced)
      return
    end
    set_status(self, "disposed")
    if retire_now then
      self.owner.stopping[self.state.id] = nil
    else
      self.owner:remove_session(self.state.id)
    end
    self.emitter:clear()
    if needs_fence then
      notify_callbacks(self.disposal_local_failure == nil, self.disposal_local_failure)
    else
      nvim.schedule(function()
        notify_callbacks(self.disposal_local_failure == nil, self.disposal_local_failure)
      end)
    end
  end
  -- Freeze the queue immediately, even while awaiting a remote close.
  local queue_error
  local waiting = (needs_fence and 1 or 0) + ((member or stopping) and 1 or 0)
  local function completed()
    waiting = waiting - 1
    if waiting == 0 then
      if nvim.in_fast_event() then
        nvim.schedule(function()
          finish(queue_error)
        end)
      else
        finish(queue_error)
      end
    end
  end
  if queue ~= nil then
    if needs_fence then
      queue:dispose(function(err)
        queue_error = err
        completed()
      end)
    else
      queue:dispose()
    end
  end
  if member then
    Shared.release(member, function(err)
      self.disposal_local_failure = self.disposal_local_failure or err
      completed()
    end)
  elseif stopping and dedicated then
    local function stop(err)
      local function stopped(exit_error)
        self.disposal_local_failure = self.disposal_local_failure or exit_error or err
        completed()
      end
      local started, failure = dedicated:close(stopped)
      if not started then
        stopped(failure)
      end
    end
    if close_id then
      dedicated:close_session(close_id, self.options.schedule, stop)
    else
      -- No queue fence or protocol reply can keep this Session live. Retire
      -- it for history, Resume and editor exit while still awaiting the process.
      if retire_now then
        self.owner.stopping[self.state.id] = self
        self.owner:remove_session(self.state.id)
      end
      stop()
    end
  elseif not needs_fence then
    finish()
  end
  if needs_fence or self.state.status == "disposing" then
    return true
  end
  return self.disposal_local_failure == nil, self.disposal_local_failure
end

---Stop this Session and fence its saved queue before reporting completed Disposal.
---When supplied, the callback runs once on the main loop after completion or a shutdown error.
---A failed queue fence may offer an explicit local release that leaves saved
---queue disposition unconfirmed and never reports successful Disposal.
---@param self louiselm.session.Session
---@param reason? string Non-empty, single-line explanation retained in the terminal snapshot.
---@param callback? louiselm.session.DisposalCallback
---@return boolean started_or_disposed
---@return string? error_message Invalid input or immediate process close error.
function Session:dispose(reason, callback)
  return dispose(self, reason, callback)
end

---Close this editor's Session on exit while leaving its saved queue for review.
---@param self louiselm.session.Session
---@return boolean stopped
---@return string? error_message
function Session:abandon()
  if self.state.status == "disposing" then
    if self.client and not self.shared_member then
      return self.client:close()
    end
    return true
  end
  if self.queue ~= nil then
    self.queue:detach()
    self.queue = nil
  end
  return dispose(self, nil, nil, true)
end

return M
