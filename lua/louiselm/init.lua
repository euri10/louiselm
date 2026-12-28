local Config = require("louiselm.config")
local Health = require("louiselm.health")
local Schema = require("louiselm.schema")
local CaptureCommand = require("louiselm.capture.command")
local Command = require("louiselm.ui.chat.command")
local Keymaps = require("louiselm.ui.keymaps")
local Mcp = require("louiselm.mcp")

---@alias louiselm.SessionControlAction "start"|"resume"|"inspect"|"cancel"|"followup"|"withdraw"
---@alias louiselm.FollowupDelivery "pending"|"preparing"|"unconfirmed"|"not_sent"|"rejected"|"withdrawn"|"sent"|"uncertain"
---@alias louiselm.SessionControlPhase "pending"|"starting"|"configuring"|"admitting"|"running"|"cancelling"|"completed"|"failed"|"cancelled"|"timed_out"

---@alias louiselm.CodingComparison {kind:"tested_coding", task:string, check:string, retry_of:string?}

---@class louiselm.SessionControlRequest
---@field action louiselm.SessionControlAction
---@field coordination? {acp_session_id: string, issue: string, scope: string} Request initial assignment review with the caller's own live ACP ID. Omit for an immediate ordinary start.
---@field require_protection? true Require protected startup on start. Shared editor RPC always refuses this request.
---@field id string Caller-chosen key, at most 128 bytes; launches at most once per editor process, across repeated setup.
---@field target? string Original start operation for a follow-up. Never identifies the caller.
---@field if_revision? string Exact live coordination revision required for a follow-up.
---@field agent? string Configured Agent; required for start and resume.
---@field acp_session_id? string Raw ACP ID of the caller for followup and withdraw, or of the conversation to resume for resume.
---@field cwd? string Absolute working directory; required for start.
---@field resume_mode? string Explicit Agent-advertised replacement permissions for resume; never inferred.
---@field name? string Child display name, at most 256 bytes on one line.
---@field prompt? string Explicit non-empty task text; required for start and followup, at most 65536 bytes.
---@field context? {name: string, text: string}[] Up to 16 explicit text snapshots; prompt and context together at most 262144 bytes. Never consumes Chat drafts.
---@field comparison? louiselm.CodingComparison Eligible ordinary coding task and acceptance check IDs. retry_of names the failed attempt for a normal-Model rescue.
---@field task_phase? louiselm.routing.PhaseName Declared child task type on start. Omit for the original ordered options alone.
---@field options? {id: string, value: string|boolean}[] Up to 32 ordered advertised choices; Model before dependent effort.
---@field parent_turn_id? string Actual parent admission/turn identity; correlation does not grant authority.
---@field timeout_ms? integer|false Deadline from approval or immediate launch, default 300000, maximum 3600000; false explicitly disables it. Expiry disposes the still-owned child.
---@field result? boolean Include the bounded assistant-text tail on inspect only.

---@class louiselm.SessionControlBatchRequest
---@field action "batch" Submit all assignments for one operator decision. Returns ordered per-operation receipts.
---@field manifest {agent:string,task_phase?:louiselm.routing.PhaseName,cwd:string,coordination:{acp_session_id:string},tasks:{id:string,issue:string,scope:string,prompt:string,name?:string,comparison?:louiselm.CodingComparison}[],options?:{id:string,value:string|boolean}[],context?:{name:string,text:string}[],timeout_ms?:integer|false,parent_turn_id?:string,branch?:string} Coordinated helper manifest. Branch assertion runs in the helper.

---@class louiselm.SessionControlDiscoveryRequest
---@field action "discover"
---@field comparison_prices? true Request configured comparison prices alone. Excludes Session selectors.
---@field agent? string Select a configured Agent; omit to list every live Session.
---@field session_id? string Select an existing local Session of that Agent; never starts a probe.
---@field option_id? string Return only this advertised option; requires session_id.

---@class louiselm.SessionControlDiscovery
---@field comparison_prices? louiselm.routing.ComparisonPrices Current Agent and Model prices, only on explicit request.
---@field coding_comparison boolean Support for declared tested coding tasks.
---@field delegation_defaults boolean Supports task_phase on start and batch.
---@field followup_review string Editor command for one pending proposal ID.
---@field coordination_control string Editor command for appointment changes and handback by launch ID.
---@field assignment_review string Editor command for pending initial assignments.
---@field protection_blocker string Why protected delegation cannot use shared editor RPC.
---@field agents string[] Sorted configured names, at most 128; no commands, environments or credentials.
---@field sessions {agent: string, session_id: string, acp_session_id?: string, status: louiselm.session.Status, process?: "shared"|"dedicated", options: table<string, string|boolean>}[] At most 32 live Sessions. Process describes ordinary ACP allocation only and proves no authority.
---@field availability "available"|"unavailable"|"select_session" Option advertisements, not editor health: select_session means Sessions are listed; unavailable means none exist or the selected one advertises nothing.
---@field truncated boolean More Sessions exist; select an exact session_id.
---@field options? louiselm.session.ConfigOption[] Selected Session's current advertisement, with descriptions omitted; whole response at most 64 KiB.

---@class louiselm.SessionControlLive
---@field state "active"|"waiting"|"idle"|"unavailable" Current child evidence only. Idle leaves instructions and task acceptance unknown.
---@field coordination? {coordinator?: string, issue?: string, revision?: string, proposal?: string, blocker?: string} Ordinary launch only. A revision detects stale review, never authenticates the sender.
---@field identity? string Unique live Agent/ACP identity. Observation grants no authority.
---@field agent? string Configured Agent.
---@field session_id? string Current local Session.
---@field acp_session_id? string Current ACP identity.
---@field status? louiselm.session.Status Current lifecycle, independent of the operation phase.
---@field current_turn? integer Latest local attempt ordinal.
---@field turn_id? string Latest accepted attempt, including a later human turn.
---@field operation_id? string Present only when that turn belongs to this operation.
---@field blockers? {permission?: boolean, question?: boolean, plan_review?: boolean, paused?: boolean, recovery_review?: boolean, uncertain?: boolean} Current decisions and queue holds only.
---@field queue? {waiting: integer, active_status?: string, pending?: boolean, replacement?: string} Current submitted work without payloads.

---@class louiselm.SessionControlSnapshot
---@field id string Operation key, not a Session identity.
---@field revision integer Monotonic change counter for this operation's compact state.
---@field task_phase? louiselm.routing.PhaseName Declared task type, distinct from operation progress.
---@field comparison? {arm: "baseline"|"candidate", model: string, task: string, check: string, retry_of?: string} Test assignment at launch. Check results are recorded separately.
---@field sources? table<string, "explicit"|"phase"|"agent"|"comparison"> Source by advertised option ID at launch.
---@field phase louiselm.SessionControlPhase
---@field review? {operator_command: string, coordinator_watch: string[]} Pending only. Tell the operator the editor command and receipt ID. Pass the watch arguments to session-control in this same turn. Only the operator can approve.
---@field session_id? string Local child identity.
---@field acp_session_id? string Persistent Agent-side child identity.
---@field turn_id? string Stable admission/turn identity; not proof of dispatch.
---@field status? louiselm.session.Status Child status observed by this operation through terminal cleanup.
---@field current_turn? integer Latest observed local attempt ordinal.
---@field delivery? louiselm.FollowupDelivery Coordinated launch or follow-up delivery. An unconfirmed follow-up was written and awaits a reply. Never automatically replay an uncertain send.
---@field admission? string Admission settlement, including explicit uncertainty.
---@field options table<string, string|boolean> Confirmed current option values, not an advertised-choice catalog.
---@field buffer? integer Child transcript buffer; an untouched background view may be removed after pre-dispatch cleanup.
---@field error? string Failure description, at most 1024 bytes.
---@field code? "already_live"|"needs_resume_mode" Structured resume refusal.
---@field resume_permission_modes? louiselm.session.ResumePermissionMode[] Explicit Agent-advertised choices after a refused load.
---@field queue? {revision: integer, paused: boolean, uncertain: boolean, recovery_review?: boolean, active: boolean, active_status?: string, waiting: integer, replacement?: boolean, reason?: string} Payload-free queue state at successful resume.
---@field stop_reason? string Peer's completed-turn stop reason.
---@field live? louiselm.SessionControlLive Fresh on inspect, independent of the frozen receipt.
---@field activity? {sequence: integer, kind?: "output"|"tool_update"|"tool_finish", age_ms?: integer} Inspect only. Count and last event of this operation’s turn, with monotonic age at read.
---@field result? {text: string, truncated: boolean} Explicitly requested assistant-text tail, at most 8192 bytes.

---@class louiselm.Module
---@field setup fun(config?: louiselm.Config): boolean, louiselm.schema.Report? Validate configuration and register the plugin's owners and commands.
---@field session_control fun(request: louiselm.SessionControlRequest|louiselm.SessionControlBatchRequest|louiselm.SessionControlDiscoveryRequest): louiselm.SessionControlSnapshot|louiselm.SessionControlSnapshot[]|louiselm.SessionControlDiscovery|nil, string? Operate on children or discover existing advertisements through the configured owner.
---@field phone_control_subject fun(session: louiselm.session.Session): {controller_id: string, subject_id: string}?, string? Resolve an exact live Session on the current phone-control connection.
local M = {}

---Discover existing choices or create, resume, inspect or cancel a Session through the configured owner.
---Call on the main loop; asynchronous work is observed through compact snapshots.
---Exact starts and resumes reuse their operation across setup. Only the appointed live Session may propose or withdraw. Ordinary delegation trusts the declared ID. Only the operator reviews and approves in Neovim. Never replay a missing follow-up after restart.
---Failed or cancelled pre-dispatch children are disposed unless a different turn has taken over; dispatched or uncertain children are retained.
---@param request louiselm.SessionControlRequest|louiselm.SessionControlBatchRequest|louiselm.SessionControlDiscoveryRequest Data-only operation or read-only discovery request.
---@return louiselm.SessionControlSnapshot|louiselm.SessionControlSnapshot[]|louiselm.SessionControlDiscovery|nil snapshot State, not proof of task acceptance.
---@return string? error_message Invalid request, missing owner or unknown/conflicting operation.
function M.session_control(request)
  return Command.session_control(request)
end

---Resolve an exact live Session to the current phone-control connection's identities.
---A disconnected, disposed, or replaced Session cannot be resolved.
---@param session louiselm.session.Session Registry-owned live Session.
---@return {controller_id: string, subject_id: string}? identity Current connection-scoped identities.
---@return string? error_code `unavailable` or `stale_subject`.
function M.phone_control_subject(session)
  return Command.phone_control_subject(session)
end

---@param message string
---@param level integer
local function notify(message, level)
  -- Setup owns user-facing diagnostics; schema modules remain presentation-free.
  ---@diagnostic disable-next-line: undefined-global
  vim.notify(message, level)
end

---Validate configuration and allow startup only when it is valid.
---The annotated type is `lua/louiselm/types.lua`, generated from the schema by
---`./scripts/generate-luacats`; it drives editor completion here, while the runtime
---still validates the untouched user table and rejects anything the type misses.
---@param config louiselm.Config? User configuration to validate.
---@return boolean ok False and a report when validation fails; true when startup may continue.
---@return louiselm.schema.Report? report Full validation report on failure.
function M.setup(config)
  local schema = Config.schema

  local errors = Schema.validate(schema, config)
  -- Check references even when another section is malformed; report each
  -- structural field once and never hide an error by applying defaults first.
  if type(config) == "table" then
    local seen = {}
    for _, err in ipairs(errors) do
      if err.type == "unknown_key" and (err.path == "workflows" or err.path == "skills.management") then
        err.type, err.message = "validation_failed", "key was removed"
      end
      seen[err.path] = true
    end
    local _, reference_errors = Mcp.normalize(config.mcp, config.agents)
    for _, err in ipairs(require("louiselm.agent.helper").references(config.agents)) do
      reference_errors[#reference_errors + 1] = err
    end
    local agent = config.monthly_usage
    if type(agent) == "string" and (type(config.agents) ~= "table" or not config.agents[agent]) then
      reference_errors[#reference_errors + 1] = {
        path = "monthly_usage",
        type = "invalid_value",
        message = "choose a configured Agent",
      }
    end
    for _, err in ipairs(reference_errors) do
      if not seen[err.path] then
        errors[#errors + 1] = { type = "validation_failed", path = err.path, message = err.message }
        seen[err.path] = true
      end
    end
  end
  local report = Schema.report(errors)
  if not report.ok then
    -- Neovim provides the severity constants used by its notification API.
    ---@diagnostic disable-next-line: undefined-global
    local error_level = vim.log.levels.ERROR
    notify(report.text, error_level)
    return false, report
  end

  local transition_error
  -- Phone queue recovery and profile setup can both reach POSIX owner checks.
  if require("louiselm.is_windows")() then
    transition_error = Health.WINDOWS_ERROR
  ---@diagnostic disable-next-line: undefined-global -- Setup checks the running editor.
  elseif vim.fn.has("nvim-0.13") == 0 then
    transition_error = Health.VERSION_ERROR
  elseif #require("louiselm.session").exit_verdict() > 0 then
    transition_error = "live Sessions retain their configuration; close them before reconfiguring LouiseLM"
  else
    local capture_configured, capture_error = CaptureCommand.configure(config)
    if not capture_configured then
      transition_error = capture_error
    end
  end
  if transition_error ~= nil then
    report = Schema.report({ { type = "validation_failed", path = "", message = transition_error } })
    ---@diagnostic disable-next-line: undefined-global -- Setup reports a rejected lifecycle transition.
    notify(report.text, vim.log.levels.ERROR)
    return false, report
  end

  local registered, registration_error = Health.configure(config, schema)
  if not registered then
    error(registration_error)
  end
  local command_configured, command_error = Command.configure(config)
  if not command_configured then
    error(command_error)
  end
  local keymaps_configured, keymaps_error = Keymaps.configure(config)
  if not keymaps_configured then
    error(keymaps_error)
  end
  Command.surface_abandonment()
  Command.register()
  CaptureCommand.register()
  if config and config.profile_file then
    ---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
    local editor = vim
    local profile = require("louiselm.profile")
    for name, agent in editor.spairs(config.agents or {}) do
      local result = profile.check(editor.uv, agent, config.profile_file, true)
      if result.status ~= "delivered" then
        local path = result.path and " at " .. result.path or ""
        notify(
          "louiselm: " .. name .. " profile: " .. result.status .. path .. ". " .. result.reason,
          editor.log.levels.WARN
        )
      end
    end
  end
  return true
end

return M
