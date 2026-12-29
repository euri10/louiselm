local Agent = require("louiselm.agent")
local Acp = require("louiselm.acp")
local Permission = require("louiselm.permission")
local Events = require("louiselm.session.events")
local Lifecycle = require("louiselm.session.lifecycle")
local Limits = require("louiselm.session.limits")
local Quota = require("louiselm.session.quota")
local Validation = require("louiselm.session.validation")
local ForensicsStore = require("louiselm.forensics.store")
local Provenance = require("louiselm.output_provenance")
local Recording = require("louiselm.session.recording")
local QueueStore = require("louiselm.session.queue_store")
local Paths = require("louiselm.paths")
local Qualification = require("louiselm.routing.qualification")
local SelectedContent = require("louiselm.session.selected_content")
local ResumePermissions = require("louiselm.session.resume_permissions")
local Mcp = require("louiselm.mcp")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@class louiselm.session.DiscoveryOptions
---@field cwd? string Exact ACP workspace filter; omit to discover every workspace.
---@field on_recent? fun(sessions: louiselm.session.DiscoveredSession[], errors: louiselm.session.DiscoveryError[], more: fun()) Pause after each Agent's first matching page if any cursor remains. Call more for the full list or cancel discovery to release the Agents.

---@alias louiselm.session.CancelDiscovery fun(): (cancelled: boolean, error_message: string?)

---@class louiselm.session.DiscoveryError
---@field agent? string Configured agent definition name; absent for local store failures.
---@field message string Sanitized discovery failure.

---@alias louiselm.session.DiscoveryCallback fun(sessions: louiselm.session.DiscoveredSession[], errors: louiselm.session.DiscoveryError[])

---@class louiselm.session.DiscoveryState
---@field id integer
---@field clients table<string, louiselm.acp.Client>
---@field finished table<string, boolean>
---@field remaining integer
---@field sessions louiselm.session.DiscoveredSession[]
---@field errors louiselm.session.DiscoveryError[]
---@field callback louiselm.session.DiscoveryCallback
---@field done boolean
---@field cancel_names? fun() Pending saved-name read; delivery waits for it.

---@class louiselm.session.Registry: louiselm.session.Api
---@field definitions louiselm.agent.Definitions Normalized named definitions.
---@field mcp louiselm.mcp.Config Owned MCP catalog and default selection.
---@field sessions table<string, louiselm.session.Session> Live sessions by local id.
---@field stopping table<string, louiselm.session.Session> Retired Sessions still awaiting process exit.
---@field readers table<louiselm.routing.Reader, boolean> Owned reading jobs, including pending qualification reads.
---@field order string[] Session ids in creation order.
---@field next_id integer Next local session number.
---@field next_discovery_id integer Next discovery operation number.
---@field discoveries table<integer, louiselm.session.DiscoveryState> Active adapter discovery operations.
---@field agent_limits table<string, louiselm.session.LimitsState> Last observed account-limit state by Agent.
---@field agent_limits_listeners table<fun(state: louiselm.session.LimitsState), boolean> Agent-limit observers.
---@field permission_store louiselm.permission.Store Remembered rules owned by this registry.
---@field forensics_store louiselm.forensics.Store Immutable Session Forensics records.
---@field forensics_reads table<fun(), boolean> Owned current-provenance reads awaiting collection.
---@field recording louiselm.session.RecordingStore Shared durable writer; failed writes gate subsequent prompts.
---@field queue_store louiselm.session.QueueStore Private queue payload storage.
---@field qualification louiselm.routing.Qualification Durable comparison approvals used by Auto admission.
---@field disposed boolean Whether this registry is closed.
---@field disposing? boolean Whether Session fences are still settling.
---@field disposal_error? string Failed close or unresolved fence.
---@field disposal_callbacks? fun(disposed: boolean, error_message?: string)[] Waiting shutdown observers.
---@field create_session fun(self: louiselm.session.Registry, agent_name: string, options?: louiselm.session.Options, ready_callback?: fun(session: louiselm.session.Session?, error?: string)): louiselm.session.Session?, string?
---@field load_session fun(self: louiselm.session.Registry, agent_name: string, acp_session_id: string, options?: louiselm.session.Options, ready_callback?: fun(session: louiselm.session.Session?, error?: string)): louiselm.session.Session?, string?
---@field discover_sessions fun(self: louiselm.session.Registry, options: louiselm.session.DiscoveryOptions?, callback: louiselm.session.DiscoveryCallback): boolean, string?, louiselm.session.CancelDiscovery?
---@field get_session fun(self: louiselm.session.Registry, id: string): louiselm.session.Session?
---@field list_sessions fun(self: louiselm.session.Registry): string[]
---@field inspect_agent_limits fun(self: louiselm.session.Registry, agent_name: string): louiselm.session.LimitsState?, string?
---@field refresh_agent_limits fun(self: louiselm.session.Registry, agent_name: string, callback: fun(state: louiselm.session.LimitsState, error?: string)): boolean, string?
---@field on_agent_limits fun(self: louiselm.session.Registry, callback: fun(state: louiselm.session.LimitsState)): fun()?, string?
---@field handle_agent_notification fun(self: louiselm.session.Registry, session: louiselm.session.Session, message: louiselm.acp.JsonRpcNotification)
---@field quota_exceeded fun(self: louiselm.session.Registry, session: louiselm.session.Session, data: unknown)
---@field list_permissions fun(self: louiselm.session.Registry): louiselm.permission.Rule[]?, string?
---@field revoke_permission fun(self: louiselm.session.Registry, id: string): boolean, string?
---@field collect_forensics fun(self: louiselm.session.Registry, agent_name: string, acp_session_id: string, options?: louiselm.session.ForensicsOptions, callback?: louiselm.session.ForensicsCallback): boolean, string?
---@field dispose fun(self: louiselm.session.Registry, callback?: fun(disposed: boolean, error_message?: string)): boolean, string?
---@field remove_session fun(self: louiselm.session.Registry, id: string)

local M = {}
local Registry = {}
Registry.__index = Registry

---Run one explicit, qualified selected-content question in a distinct tool-less Session.
---The caller owns selected snapshots, parent allowance and cancellation; no paid trial
---authority is inferred. Unsupported Agent runtimes fail before sending content.
---@param self louiselm.session.Registry
---@param job louiselm.routing.ReaderJob
---@param callback fun(result?: louiselm.routing.ReaderResult, error?: louiselm.routing.ReaderError)
---@return louiselm.routing.Reader? reader
---@return louiselm.routing.ReaderError? error
function Registry:read_selected_content(job, callback)
  return require("louiselm.routing.reader").start(self, job, callback)
end
local registries = {} ---@type louiselm.session.Registry[]
local session_observers = {} ---@type table<fun(session: louiselm.session.Session, present: boolean, existing: boolean), boolean>

local function publish_session(session, present, initial)
  local observers = initial and { [initial] = true } or session_observers
  Events.notify_observers(session, "session_observer", observers, function(callback)
    callback(session, present, initial ~= nil)
  end)
end

---Observe Session creation and removal across explicitly owned registries.
---The returned function releases the observer; callbacks run on the creating
---or disposing Session's existing event boundary. The third argument distinguishes
---initial enumeration, whose earlier events were not observed, from new Sessions.
---@param callback fun(session: louiselm.session.Session, present: boolean, existing: boolean)
---@return fun() unsubscribe
function M.observe_sessions(callback)
  session_observers[callback] = true
  for _, registry in ipairs(registries) do
    for _, id in ipairs(registry.order) do
      local session = registry.sessions[id]
      if session ~= nil then
        publish_session(session, true, callback)
      end
    end
  end
  return function()
    session_observers[callback] = nil
  end
end

---@class louiselm.session.ExitVerdict
---@field session louiselm.session.Session Live Session represented by this verdict.
---@field agent string Configured Agent name.
---@field acp_session_id? string Agent-side Session identifier, once initialized.
---@field recoverable boolean Whether this Session can use ACP session/load.
---@field unread_turn_id? string Unseen answer at the exit boundary, before abandonment.
---@field turn_active boolean Whether a prompt or autonomous agent processing is still active.

---@param self louiselm.session.Registry
---@param source louiselm.session.Session
---@param state louiselm.session.LimitsState
---@return louiselm.session.LimitsState state
local function set_agent_limits(self, source, state)
  self.agent_limits[state.agent] = state
  Events.notify_observers(source, "agent_limits", self.agent_limits_listeners, function(listener)
    listener(nvim.deepcopy(state))
  end)
  return state
end

---@param definitions unknown
---@param default_skills_policy? unknown
---@return louiselm.agent.Definitions? normalized
---@return louiselm.agent.ConfigError[] errors
local function normalize_definitions(definitions, default_skills_policy)
  local normalized, errors = Agent.normalize(definitions, default_skills_policy)
  -- Session metadata is validated before asynchronous initialization. Nested
  -- caller edits must not change the lifetime or permissions sent afterwards.
  for _, definition in pairs(normalized or {}) do
    if definition.options then
      definition.options._meta = nvim.deepcopy(definition.options._meta)
    end
  end
  return normalized, errors
end

---@param value unknown
---@return boolean
local function valid_permission_store(value)
  return type(value) == "table"
    and type(value.evaluate) == "function"
    and type(value.remember) == "function"
    and type(value.list) == "function"
    and type(value.revoke) == "function"
    and type(value.clear_session) == "function"
end

---@param value table
---@return boolean
local function has_only_permission_store(value)
  for key in pairs(value) do
    if
      key ~= "permission_store"
      and key ~= "forensics_directory"
      and key ~= "usage_directory"
      and key ~= "qualification_path"
      and key ~= "mcp"
    then
      return false
    end
  end
  return true
end

---@param options louiselm.session.ConfigOption[]
---@return table<string, string|boolean>
local function forensics_options(options)
  local result = {}
  for _, option in ipairs(options) do
    if option.type == "boolean" or option.type == "select" then
      result[option.id] = option.current_value
    end
  end
  return result
end

---@param output string
---@return string? branch
---@return string[] dirty_files
local function git_status(output)
  local branch
  local dirty_files = {}
  for line in output:gmatch("[^\n]+") do
    if line:sub(1, 2) == "##" then
      local upstream = line:find("...", 4, true)
      branch = line:sub(4, upstream and upstream - 1):gsub("^No commits yet on ", "")
    elseif #dirty_files < 100 and #line >= 4 then
      local path = line:sub(4)
      if path:sub(1, 1) == '"' then
        path = path:gsub('^"(.*)"$', "%1")
      end
      dirty_files[#dirty_files + 1] = path
    end
  end
  return branch, dirty_files
end

---@param value unknown
---@return boolean
local function valid_options(value)
  if value == nil then
    return true
  end
  if type(value) ~= "table" then
    return false
  end
  ---@cast value table
  for key in pairs(value) do
    if
      key ~= "cwd"
      and key ~= "delegated"
      and key ~= "env"
      and key ~= "name"
      and key ~= "on_event"
      and key ~= "permission_policy"
      and key ~= "schedule"
      and key ~= "start_timeout_ms"
      and key ~= "selected_content"
      and key ~= "resume_mode"
      and key ~= "temporary"
      and key ~= "disable_mcp"
    then
      return false
    end
  end
  if value.env ~= nil then
    if type(value.env) ~= "table" then
      return false
    end
    for key, item in pairs(value.env) do
      if type(key) ~= "string" or type(item) ~= "string" then
        return false
      end
    end
  end
  return (value.cwd == nil or type(value.cwd) == "string")
    and (value.delegated == nil or type(value.delegated) == "boolean")
    and (value.temporary == nil or type(value.temporary) == "boolean")
    and (value.disable_mcp == nil or type(value.disable_mcp) == "boolean")
    and (value.name == nil or (type(value.name) == "string" and value.name ~= ""))
end

---Create a registry after strictly normalizing named agent definitions.
---@param definitions unknown Named agent definitions.
---@param default_skills_policy? unknown Global Agent Skills policy inherited by agents without an override.
---@param options? louiselm.session.ApiOptions Headless owner options.
---@return louiselm.session.Registry? registry
---@return louiselm.agent.ConfigError[] errors
function M.new(definitions, default_skills_policy, options)
  if options ~= nil and (type(options) ~= "table" or not has_only_permission_store(options)) then
    return nil, { { path = "session", message = "unknown session API option" } }
  end
  local normalized, errors = normalize_definitions(definitions, default_skills_policy)
  local mcp, mcp_errors = Mcp.normalize(options and options.mcp, definitions)
  for _, err in ipairs(mcp_errors) do
    errors[#errors + 1] = err
  end
  for _, err in ipairs(require("louiselm.agent.helper").references(definitions)) do
    errors[#errors + 1] = err
  end
  if normalized == nil or mcp == nil or #errors > 0 then
    return nil, errors
  end
  local permission_store = options and options.permission_store or Permission.store()
  if not valid_permission_store(permission_store) then
    return nil, { { path = "session.permission_store", message = "permission_store is malformed" } }
  end
  local forensics_directory = options and options.forensics_directory or nvim.fs.joinpath(Paths.state(), "forensics")
  local forensics_store, forensics_error = ForensicsStore.new(forensics_directory)
  if forensics_store == nil then
    return nil, { { path = "session.forensics_directory", message = forensics_error or "invalid directory" } }
  end
  local qualification, qualification_error = Qualification.new(
    options and options.qualification_path
      or nvim.fs.joinpath(Paths.state(), "routing-evidence.json.qualifications.json")
  )
  if qualification == nil then
    return nil,
      { { path = "session.qualification_path", message = qualification_error or "invalid qualification path" } }
  end
  local registry = setmetatable({
    definitions = normalized,
    mcp = mcp,
    sessions = {},
    stopping = {},
    readers = {},
    order = {},
    next_id = 1,
    next_discovery_id = 1,
    discoveries = {},
    agent_limits = {},
    agent_limits_listeners = {},
    permission_store = permission_store,
    forensics_store = forensics_store,
    qualification = qualification,
    queue_store = QueueStore.new(nvim.fs.joinpath(options and options.usage_directory or Paths.state(), "queues")),
    forensics_reads = {},
    disposed = false,
  }, Registry)
  local recording, recording_error = Recording.new(
    options and options.usage_directory or nvim.fs.joinpath(Paths.state(), "usage"),
    function(err, pending)
      for _, session in pairs(registry.sessions) do
        session.state.recording_error = nvim.deepcopy(err or session.attribution_error)
        session.state.recording_pending = pending
        session.emitter:emit({
          type = "recording_changed",
          session_id = session.state.id,
          data = { error = nvim.deepcopy(session.state.recording_error), pending = pending },
        })
      end
    end
  )
  if recording == nil then
    return nil,
      {
        {
          path = "session.usage_directory",
          message = recording_error and recording_error.message or "invalid recording directory",
        },
      }
  end
  registry.recording = recording
  registries[#registries + 1] = registry
  return registry, {}
end

---Acknowledge pending turn facts or retry failed writes without submitting work.
---May run after Disposal to drain final facts. Callback is asynchronous and fires once.
---@param self louiselm.session.Registry
---@param callback louiselm.session.RecordingCallback
function Registry:flush_recording(callback)
  self.recording:flush(callback)
end

---Visit every live Session of this Neovim process, in registry then creation order.
---Disposed and errored Sessions are not live: they answer for no caller and
---survive no editor exit.
---Read by reference so polling identity never copies unrelated Session payloads.
---@param visit fun(session: louiselm.session.Session)
local function each_live_session(visit)
  for _, registry in ipairs(registries) do
    for _, id in ipairs(registry.order) do
      local session = registry.sessions[id]
      if session and session.state.status ~= "disposed" and session.state.status ~= "error" then
        visit(session)
      end
    end
  end
end

---Return a process-wide snapshot of live Sessions relevant to editor exit.
---@return louiselm.session.ExitVerdict[] verdict
function M.exit_verdict()
  local verdict = {}
  each_live_session(function(session)
    local state = session.state
    local capabilities = session.client and session.client.agent_capabilities or {}
    verdict[#verdict + 1] = {
      session = session,
      agent = state.agent,
      acp_session_id = session.acp_session_id,
      recoverable = not state.temporary and capabilities.loadSession == true,
      unread_turn_id = state.unread_turn_id,
      turn_active = state.status == "admitting"
        or state.status == "preparing"
        or state.status == "prompting"
        or state.status == "running"
        or state.status == "waiting_permission"
        or state.status == "cancelling"
        or state.status == "disposing",
    }
  end)
  return verdict
end

---@param field "acp_session_id"|"identity_handle"
---@param value string
---@return louiselm.session.Session[]
local function identity_matches(field, value)
  local matches = {}
  each_live_session(function(session)
    if session.state.status ~= "disposing" and session[field] == value then
      matches[#matches + 1] = session
    end
  end)
  return matches
end

---Resolve the durable identity of the live Session a caller is running inside.
---
---The caller supplies the ACP session id its own interaction already exposes;
---this matches it against live Sessions across every headless API in the
---process. The answer depends on nothing but that id, so concurrent Sessions
---each resolve to their own identity and a chat focus change cannot alias one
---onto another. An unknown or ambiguous id is an error, never a fallback to
---whichever Session is at hand (louiselm-hmmc).
---@param acp_session_id string ACP session id exposed by the calling interaction.
---@return string? session_id Agent-scoped identity, `<agent>/<acp session id>`.
---@return string? error_message Why no single live Session answered for this caller.
---@return louiselm.session.Session? session Exact live instance for owner membership checks.
function M.identity(acp_session_id)
  if type(acp_session_id) ~= "string" or acp_session_id == "" then
    return nil, "acp_session_id must be a non-empty string"
  end
  local matches = identity_matches("acp_session_id", acp_session_id)
  if #matches == 0 then
    return nil, "no live Session has ACP session id " .. acp_session_id
  end
  if #matches > 1 then
    return nil,
      string.format("%d live Sessions have ACP session id %s; ask which one is calling", #matches, acp_session_id)
  end
  return matches[1].state.agent .. "/" .. acp_session_id, nil, matches[1]
end

---Resolve a dedicated Agent process's launch handle against live Sessions.
---The handle identifies a launch. The resulting ACP id must still be unique.
---@param handle string LOUISELM_SESSION_HANDLE from the calling tool shell.
---@return string? session_id Agent-scoped identity, `<agent>/<acp session id>`.
---@return string? error_message Why no single initialized Session answered.
---@return louiselm.session.Session? session Exact live instance.
function M.identity_from_handle(handle)
  if type(handle) ~= "string" or #handle ~= 32 or not handle:match("^[0-9a-f]+$") then
    return nil, "invalid Session handle"
  end
  local matches = identity_matches("identity_handle", handle)
  if #matches == 0 then
    return nil, "no live Session has this handle"
  end
  if #matches > 1 then
    return nil, "multiple live Sessions have this handle"
  end
  local session = matches[1]
  if session.state.status == "starting" or session.acp_session_id == nil then
    return nil, "Session is still starting"
  end
  return M.identity(session.acp_session_id)
end

---Collect Forensics for a subject Session owned by any headless API in this process.
---
---Diagnosis must not depend on the chat that is broken, so the caller names the
---subject by Agent plus ACP session id rather than holding its API. Collection
---itself stays the owning registry's: it alone holds the subject's private
---record directory and live client state.
---@param agent_name string Configured Agent name of the subject Session.
---@param acp_session_id string Agent-side ACP session id of the subject Session.
---@param options? louiselm.session.ForensicsOptions Collection options.
---@param callback? louiselm.session.ForensicsCallback Completion boundary for the written path.
---@return boolean started
---@return string? error_message Why no live Session could be diagnosed.
function M.collect_forensics(agent_name, acp_session_id, options, callback)
  if type(agent_name) ~= "string" or agent_name == "" then
    return false, "agent name must be a non-empty string"
  end
  if type(acp_session_id) ~= "string" or acp_session_id == "" then
    return false, "ACP session id must be a non-empty string"
  end
  for _, registry in ipairs(registries) do
    if not registry.disposed then
      for _, id in ipairs(registry.order) do
        local session = registry.sessions[id]
        local state = session and session:inspect() or nil
        if state ~= nil and state.agent == agent_name and state.acp_session_id == acp_session_id then
          return registry:collect_forensics(agent_name, acp_session_id, options, callback)
        end
      end
    end
  end
  return false, string.format("no live Session has ACP session id %s for Agent %s", acp_session_id, agent_name)
end

---Dispose every Session registry created in this Neovim process.
---@param callback? fun(disposed: boolean, error_message?: string)
---@return boolean started_or_disposed
---@return string? error_message First immediate failure, if any.
function M.dispose_all(callback)
  if callback ~= nil and type(callback) ~= "function" then
    return false, "Disposal callback must be a function"
  end
  local first_error
  local current = {}
  for index, registry in ipairs(registries) do
    current[index] = registry
  end
  local remaining, scanning = 0, true
  local function finish()
    if not scanning and remaining == 0 and callback ~= nil then
      local notify = callback
      callback = nil
      nvim.schedule(function()
        notify(first_error == nil, first_error)
      end)
    end
  end
  for _, registry in ipairs(current) do
    remaining = remaining + 1
    local settled = false
    local function complete(ok, err)
      if settled then
        return
      end
      settled = true
      if not ok and first_error == nil then
        first_error = err or "registry Disposal failed"
      end
      remaining = remaining - 1
      finish()
    end
    local started, err = registry:dispose(complete)
    if not started then
      complete(false, err)
    elseif not registry.disposing then
      complete(registry.disposal_error == nil, registry.disposal_error)
    end
  end
  scanning = false
  finish()
  return first_error == nil, first_error
end

---Stop Sessions for editor exit while preserving their saved waiting queues.
---@return boolean stopped
---@return string? error_message
function M.abandon_all()
  local current = {}
  for index, registry in ipairs(registries) do
    current[index] = registry
  end
  local failure
  for _, registry in ipairs(current) do
    for _, id in ipairs(registry:list_sessions()) do
      local session = registry.sessions[id]
      if session ~= nil then
        local ok, err = session:abandon()
        if not ok then
          failure = failure or err
        end
      end
    end
    local recorded, record_error = registry.recording:record_exit_outcomes(function(err)
      if err ~= nil then
        registry.disposal_error = registry.disposal_error or err
      end
    end)
    if not recorded then
      failure = failure or record_error
    end
    local _, err = registry:dispose()
    failure = failure or err
  end
  return failure == nil, failure
end

---@param self louiselm.session.Registry
---@param agent_name string
---@param acp_session_id string
---@param options? louiselm.session.ForensicsOptions
---@param callback? louiselm.session.ForensicsCallback
---@return boolean started
---@return string? error_message
function Registry:collect_forensics(agent_name, acp_session_id, options, callback)
  if self.disposed then
    return false, "session registry is disposed"
  end
  if type(agent_name) ~= "string" or agent_name == "" or self.definitions[agent_name] == nil then
    return false, "unknown agent '" .. tostring(agent_name) .. "'"
  end
  if type(acp_session_id) ~= "string" or acp_session_id == "" then
    return false, "ACP session id must be a non-empty string"
  end
  if options ~= nil and type(options) ~= "table" then
    return false, "forensics options must be a table"
  end
  options = options or {}
  local source
  if options.source ~= nil then
    if type(options.source) ~= "table" then
      return false, "Forensics source must contain only kind and path"
    end
    for key in pairs(options.source) do
      if key ~= "kind" and key ~= "path" then
        return false, "Forensics source must contain only kind and path"
      end
    end
    if options.source.kind ~= "acp_log" and options.source.kind ~= "agent_transcript" then
      return false, "Forensics source kind must be acp_log or agent_transcript"
    end
    local path = options.source.path
    if type(path) ~= "string" or path:sub(1, 1) ~= "/" or #path > 4096 or path:find("%z") then
      return false, "Forensics source path must be an absolute path of at most 4096 bytes without NUL"
    end
    source = {
      kind = options.source.kind,
      path = path,
      state = "inaccessible",
      mutable = true,
      reason = "Caller-declared source; contents and Session identity not verified",
    }
  end
  if
    options.diagnosing_session_id ~= nil
    and (type(options.diagnosing_session_id) ~= "string" or options.diagnosing_session_id == "")
  then
    return false, "diagnosing Session ID must be a non-empty string"
  end
  if callback ~= nil and type(callback) ~= "function" then
    return false, "forensics callback must be a function"
  end
  local subject
  for _, id in ipairs(self.order) do
    local session = self.sessions[id]
    local state = session and session:inspect() or nil
    if state ~= nil and state.agent == agent_name and state.acp_session_id == acp_session_id then
      subject = state
      break
    end
  end
  if subject == nil then
    return false, "ACP Session is not owned by this registry"
  end
  local client = self.sessions[subject.id] and self.sessions[subject.id].client or nil
  local capabilities = client and client.agent_capabilities or {}
  local nvim_version = nvim.version()
  local record = {
    -- `tostring()` on the raw hrtime() double renders in scientific notation
    -- (e.g. "2.0264597271177e+14") once it exceeds a handful of significant
    -- digits; %d forces plain-integer formatting instead.
    id = string.format("%d-%d", os.time(), nvim.uv.hrtime()),
    observed_at = os.time(),
    subject = { agent = agent_name, acp_session_id = acp_session_id },
    diagnosing_session = options.diagnosing_session_id,
    provenance_binding = { kind = "not_managed" },
    observations = {
      agent = agent_name,
      cwd = subject.working_dir,
      options = forensics_options(subject.config_options),
      model = Validation.model_value(subject.config_options),
      neovim_version = string.format("%d.%d.%d", nvim_version.major, nvim_version.minor, nvim_version.patch),
      capabilities = {
        load_session = capabilities.loadSession == true,
        list_sessions = type(capabilities.sessionCapabilities) == "table"
          and type(capabilities.sessionCapabilities.list) == "table",
        embedded_context = subject.embedded_context == true,
      },
      dirty_files = {},
    },
    evidence_sources = {
      { kind = "acp_log", state = "omitted", mutable = true, reason = "ACP adapter did not advertise a log path" },
      { kind = "git", state = "unsupported", mutable = true, reason = "Git status is unavailable" },
    },
  }
  if source ~= nil then
    record.evidence_sources[source.kind == "acp_log" and 1 or 3] = source
  end
  local function persist()
    if self.disposed then
      return
    end
    local cancel
    cancel = Provenance.read(record.provenance_binding, function(value)
      self.forensics_reads[cancel] = nil
      if self.disposed then
        return
      end
      record.output_provenance = value
      local path, write_error = self.forensics_store:write(record)
      if callback ~= nil then
        callback(path, write_error)
      end
    end)
    self.forensics_reads[cancel] = true
  end
  local function finish()
    if self.disposed then
      return
    end
    if source == nil then
      persist()
      return
    end
    local selected = source
    local function unavailable(error_message, reason)
      local missing = error_message ~= nil
        and (error_message:match("^ENOENT:") ~= nil or error_message:match("^ENOTDIR:") ~= nil)
      selected.state = missing and "absent" or "inaccessible"
      selected.reason = selected.reason .. (missing and "; selected path is missing" or "; " .. reason)
      persist()
    end
    nvim.uv.fs_lstat(selected.path, function(error_message, stat)
      nvim.schedule(function()
        if self.disposed then
          return
        end
        if error_message ~= nil or stat == nil then
          unavailable(error_message, "metadata is unreadable")
        elseif stat.type ~= "file" then
          selected.reason = selected.reason .. "; selected path is not a regular file"
          persist()
        else
          -- Access checks only metadata. Export separately validates and reads
          -- its selected ranges; presence here never certifies source contents.
          nvim.uv.fs_access(selected.path, "R", function(access_error)
            nvim.schedule(function()
              if self.disposed then
                return
              end
              if access_error ~= nil then
                unavailable(access_error, "selected file is unreadable")
              else
                selected.state = "present"
                persist()
              end
            end)
          end)
        end
      end)
    end)
  end
  local cwd = subject.working_dir
  if type(cwd) ~= "string" or cwd == "" then
    nvim.schedule(finish)
  else
    nvim.system({ "git", "-C", cwd, "status", "--porcelain=v1", "--branch" }, { text = true }, function(result)
      if result.code == 0 then
        local branch, dirty_files = git_status(result.stdout or "")
        record.observations.git_branch = branch
        record.observations.dirty_files = dirty_files
        record.evidence_sources[2].state = "present"
        record.evidence_sources[2].reason = nil
        nvim.system({ "git", "-C", cwd, "rev-parse", "HEAD" }, { text = true }, function(commit_result)
          if commit_result.code == 0 then
            record.observations.git_commit = (commit_result.stdout or ""):match("^%s*(.-)%s*$")
          end
          nvim.schedule(finish)
        end)
      else
        nvim.schedule(finish)
      end
    end)
  end
  return true
end

---@param load_id string? Existing ACP session id to load.
---@param self louiselm.session.Registry
---@param agent_name string Named configured agent.
---@param options? louiselm.session.Options Working directory and initial listener.
---@param ready_callback? fun(session: louiselm.session.Session?, error?: string) Called once when initialization completes.
---@return louiselm.session.Session? session
---@return string? error_message
local function start_session(self, agent_name, options, ready_callback, load_id)
  if self.disposed then
    return nil, "session registry is disposed"
  end
  if type(agent_name) ~= "string" or agent_name == "" then
    return nil, "agent name must be a non-empty string"
  end
  local definition = self.definitions[agent_name]
  if definition == nil then
    return nil, "unknown agent '" .. agent_name .. "'"
  end
  if not valid_options(options) then
    return nil, "session options are malformed or contain an unknown field"
  end
  if options == nil then
    options = {}
  end
  if options.resume_mode ~= nil then
    if load_id == nil or not ResumePermissions.valid_mode(options.resume_mode) then
      return nil, "resume_mode requires a valid explicit mode for a load"
    end
  end
  local configured_meta = definition.options and definition.options._meta
  local codex = type(configured_meta) == "table" and configured_meta.codex or nil
  if type(codex) == "table" and codex.ephemeral == true then
    return nil, "remove _meta.codex.ephemeral from Agent defaults and request temporary on a new Session"
  end
  if options.temporary then
    if load_id ~= nil then
      return nil, "temporary requires a new Session and cannot change saved history"
    end
    if
      configured_meta ~= nil
      and (
        type(configured_meta) ~= "table"
        or (configured_meta.codex ~= nil and type(configured_meta.codex) ~= "table")
      )
    then
      return nil, "temporary requires object metadata in Agent options._meta.codex"
    end
  end
  if type(configured_meta) == "table" and configured_meta[ResumePermissions.key] ~= nil then
    return nil, "replacement permissions require an explicit load_session resume_mode, not Agent defaults"
  end
  if options.on_event ~= nil and type(options.on_event) ~= "function" then
    return nil, "session option on_event must be a function"
  end
  if options.selected_content ~= nil then
    if load_id ~= nil or not SelectedContent.valid(options.selected_content) then
      return nil, "selected-content Sessions require valid new-session limits"
    end
    definition = nvim.deepcopy(definition)
    definition.auto = nil
  end
  if options.schedule ~= nil and type(options.schedule) ~= "function" then
    return nil, "session option schedule must be a function"
  end
  if options.start_timeout_ms ~= nil then
    local value = options.start_timeout_ms
    if type(value) ~= "number" or value < 0 or value % 1 ~= 0 then
      return nil, "session option start_timeout_ms must be a non-negative integer"
    end
  end

  local permission_policy, policy_error = Permission.policy(options.permission_policy)
  if permission_policy == nil then
    return nil, "invalid session permission policy: " .. (policy_error or "invalid policy")
  end
  local session_options = {
    delegated = options.delegated == true
      and (options.cwd == nil or Validation.discovery_cwd(options.cwd))
      and options.selected_content == nil
      and options.env == nil
      and options.permission_policy == nil
      and not options.disable_mcp,
    cwd = options.cwd,
    env = options.env,
    name = options.name,
    on_event = options.on_event,
    selected_content = options.selected_content and nvim.deepcopy(options.selected_content) or nil,
    temporary = options.temporary,
    resume_mode = options.resume_mode,
    disable_mcp = options.disable_mcp,
    permission_policy = permission_policy,
    permission_store = self.permission_store,
    schedule = options.schedule,
    start_timeout_ms = options.start_timeout_ms,
  }

  local id = "session-" .. self.next_id
  self.next_id = self.next_id + 1
  local session = Lifecycle.new(self, id, agent_name, definition, session_options, ready_callback, load_id)
  self.sessions[id] = session
  self.order[#self.order + 1] = id
  publish_session(session, true)
  local started, start_error = session:start()
  if not started then
    self:remove_session(id)
    return nil, start_error
  end
  return session
end

---Create and asynchronously initialize a new session for a named agent.
---@param self louiselm.session.Registry
---@param agent_name string Named configured agent.
---@param options? louiselm.session.Options Working directory and initial listener.
---@param ready_callback? fun(session: louiselm.session.Session?, error?: string) Called once when initialization completes.
---@return louiselm.session.Session? session New session, or nil on immediate failure.
---@return string? error_message Validation or immediate startup error.
function Registry:create_session(agent_name, options, ready_callback)
  return start_session(self, agent_name, options, ready_callback, nil)
end

---Load and asynchronously initialize an existing ACP session.
---@param self louiselm.session.Registry
---@param agent_name string Named configured agent.
---@param acp_session_id string Agent-side session identifier to load.
---@param options? louiselm.session.Options Working directory and initial listener.
---@param ready_callback? fun(session: louiselm.session.Session?, error?: string) Called once when loading completes.
---@return louiselm.session.Session? session Loaded session, or nil on immediate failure.
---@return string? error_message Validation or immediate startup error.
function Registry:load_session(agent_name, acp_session_id, options, ready_callback)
  if type(acp_session_id) ~= "string" or acp_session_id == "" then
    return nil, "ACP session id must be a non-empty string"
  end
  return start_session(self, agent_name, options, ready_callback, acp_session_id)
end

---@param result louiselm.agent.ProcessResult
---@return string
local function exit_message(result)
  if result.signal ~= nil and result.signal ~= 0 then
    return "ACP agent exited with signal " .. tostring(result.signal)
  end
  return "ACP agent exited with code " .. tostring(result.code)
end

---@param sessions louiselm.session.DiscoveredSession[]
local function sort_discovered_sessions(sessions)
  table.sort(sessions, function(left, right)
    local left_updated = left.updated_at or ""
    local right_updated = right.updated_at or ""
    if left_updated ~= right_updated then
      return left_updated > right_updated
    end
    if left.agent ~= right.agent then
      return left.agent < right.agent
    end
    if left.session_id ~= right.session_id then
      return left.session_id < right.session_id
    end
    return left.cwd < right.cwd
  end)
end

---@param self louiselm.session.Registry
---@param discovery louiselm.session.DiscoveryState
local function cancel_discovery(self, discovery)
  discovery.done = true
  self.discoveries[discovery.id] = nil
  if discovery.cancel_names ~= nil then
    discovery.cancel_names()
    discovery.cancel_names = nil
  end
  local first_error
  for name, client in pairs(discovery.clients) do
    discovery.clients[name] = nil
    local _, close_error = client:close()
    first_error = first_error or close_error
  end
  return first_error == nil, first_error
end

---Discover sessions from all configured Agents, following each opaque cursor unless paused by on_recent.
---@param self louiselm.session.Registry
---@param options louiselm.session.DiscoveryOptions? Optional exact workspace filter and recent results callback.
---@param callback louiselm.session.DiscoveryCallback Called once with the complete list and any failures not already reported.
---@return boolean started
---@return string? error_message Validation or immediate startup error.
---@return louiselm.session.CancelDiscovery? cancel Stop pending reads and suppress delivery. Returns false and the first close error on failure.
function Registry:discover_sessions(options, callback)
  if self.disposed then
    return false, "session registry is disposed"
  end
  if options ~= nil and type(options) ~= "table" then
    return false, "discovery options must be a table"
  end
  options = options or {}
  for key in pairs(options) do
    if key ~= "cwd" and key ~= "on_recent" then
      return false, "unknown discovery option '" .. tostring(key) .. "'"
    end
  end
  if options.cwd ~= nil and not Validation.discovery_cwd(options.cwd) then
    return false, "discovery cwd must be an absolute path"
  end
  local on_recent = options.on_recent
  if on_recent ~= nil and type(on_recent) ~= "function" then
    return false, "discovery on_recent must be a function"
  end
  if type(callback) ~= "function" then
    return false, "discovery callback must be a function"
  end

  local names = {}
  for name in pairs(self.definitions) do
    names[#names + 1] = name
  end
  table.sort(names)

  local discovery = {
    id = self.next_discovery_id,
    clients = {},
    finished = {},
    remaining = #names,
    sessions = {},
    errors = {},
    callback = callback,
    done = false,
  }
  self.next_discovery_id = self.next_discovery_id + 1
  self.discoveries[discovery.id] = discovery

  -- A paused Agent still owns its client and counts toward remaining until it finishes.
  local paused = {} ---@type table<string, {sessions: louiselm.session.DiscoveredSession[], resume: fun()}>
  local waiting = false
  local complete

  local function more()
    if not waiting or discovery.done then
      return
    end
    waiting = false
    on_recent = nil
    local pending = paused
    paused = {}
    for _, name in ipairs(names) do
      if pending[name] then
        pending[name].resume()
      end
    end
    -- A paused Agent may have exited while the user was choosing.
    complete()
  end

  local function deliver(saved, err)
    if discovery.done then
      return
    end
    discovery.cancel_names = nil
    local sessions = discovery.sessions
    if next(paused) then
      -- Leave each Agent's partial list private until it finishes successfully.
      sessions = nvim.deepcopy(sessions)
      for _, page in pairs(paused) do
        nvim.list_extend(sessions, nvim.deepcopy(page.sessions))
      end
    end
    if saved == nil then
      discovery.errors[#discovery.errors + 1] = {
        message = "could not read saved Session names: " .. (err and err.message or "unknown error"),
      }
    else
      for _, session in ipairs(sessions) do
        session.name = saved[session.agent] and saved[session.agent][session.session_id]
      end
    end
    sort_discovered_sessions(sessions)
    -- Agent failures sort by Agent; local failures without one follow them.
    table.sort(discovery.errors, function(left, right)
      if left.agent == nil or right.agent == nil then
        return right.agent == nil and left.agent ~= nil
      end
      return left.agent < right.agent
    end)
    if on_recent and next(paused) then
      waiting = true
      local errors = discovery.errors
      discovery.errors = {}
      on_recent(sessions, errors, more)
      return
    end
    discovery.done = true
    self.discoveries[discovery.id] = nil
    discovery.callback(sessions, discovery.errors)
  end

  complete = function()
    if discovery.done or waiting or discovery.remaining > nvim.tbl_count(paused) or discovery.cancel_names ~= nil then
      return
    end
    if #discovery.sessions == 0 and not next(paused) then
      deliver({})
      return
    end
    -- Custom names live only in the local store; Agents list their own titles.
    discovery.cancel_names = self.recording:session_names(deliver)
  end

  for _, name in ipairs(names) do
    local client ---@type louiselm.acp.Client?
    local listed = {}
    local cursors = {}
    local finish ---@type fun(message?: string)

    finish = function(message)
      if discovery.done or discovery.finished[name] then
        return
      end
      discovery.finished[name] = true
      paused[name] = nil
      local active_client = discovery.clients[name]
      discovery.clients[name] = nil
      if active_client ~= nil then
        local _, close_error = active_client:close()
        if message == nil and close_error ~= nil then
          message = "could not close ACP discovery agent: " .. close_error
        end
      end
      if message ~= nil then
        discovery.errors[#discovery.errors + 1] = { agent = name, message = message }
      else
        for _, session in ipairs(listed) do
          discovery.sessions[#discovery.sessions + 1] = session
        end
      end
      discovery.remaining = discovery.remaining - 1
      complete()
    end

    local function request_page(cursor)
      if discovery.done or discovery.finished[name] then
        return
      end
      local active_client = client
      if active_client == nil then
        finish("ACP client disappeared during session discovery")
        return
      end
      local params = nvim.empty_dict()
      if options.cwd ~= nil then
        params.cwd = options.cwd
      end
      if cursor ~= nil then
        params.cursor = cursor
      end
      local request_id, request_error = active_client:list_sessions(params, function(result, rpc_error)
        if discovery.done or discovery.finished[name] then
          return
        end
        if rpc_error ~= nil then
          finish("ACP session/list failed: " .. Lifecycle.rpc_reason(rpc_error))
          return
        end
        local page, next_cursor, validation_error = Validation.discovery_page(result, name, options.cwd)
        if page == nil then
          finish("ACP session/list returned malformed data: " .. (validation_error or "invalid response"))
          return
        end
        for _, session in ipairs(page) do
          listed[#listed + 1] = session
        end
        if next_cursor == nil then
          finish()
          return
        end
        if cursors[next_cursor] then
          finish("ACP session/list repeated a pagination cursor")
          return
        end
        cursors[next_cursor] = true
        if on_recent and #page > 0 then
          paused[name] = {
            sessions = listed,
            resume = function()
              request_page(next_cursor)
            end,
          }
          complete()
          return
        end
        request_page(next_cursor)
      end)
      if request_id == nil then
        finish(request_error or "ACP session/list request could not be sent")
      end
    end

    local connect_error
    client, connect_error = Acp.connect(self.definitions[name], {
      cwd = options.cwd,
      on_error = function(message)
        finish("ACP transport error: " .. message)
      end,
      on_exit = function(result)
        finish(exit_message(result))
      end,
    })
    if client == nil then
      finish(connect_error or "could not connect to ACP agent")
    elseif discovery.finished[name] then
      client:close()
    else
      discovery.clients[name] = client
      local request_id, request_error = client:initialize(nil, function(_, rpc_error)
        if discovery.done or discovery.finished[name] then
          return
        end
        if rpc_error ~= nil then
          finish("ACP initialize failed: " .. Lifecycle.rpc_reason(rpc_error))
          return
        end
        request_page(nil)
      end)
      if request_id == nil then
        finish(request_error or "ACP initialize request could not be sent")
      end
    end
  end
  complete()
  return true, nil, function()
    return cancel_discovery(self, discovery)
  end
end

---Look up a live session by its local id.
---@param self louiselm.session.Registry
---@param id string Local session identifier.
---@return louiselm.session.Session? session
function Registry:get_session(id)
  return self.sessions[id]
end

---Return live session ids in creation order.
---@param self louiselm.session.Registry
---@return string[] ids
function Registry:list_sessions()
  local ids = {}
  for _, id in ipairs(self.order) do
    if self.sessions[id] ~= nil then
      ids[#ids + 1] = id
    end
  end
  return ids
end

---@param snapshot louiselm.session.LimitsSnapshot
---@return louiselm.session.LimitsStatus
local function snapshot_status(snapshot)
  if snapshot.unlimited then
    return "unlimited"
  end
  if #snapshot.buckets == 0 then
    return "empty"
  end
  return "fresh"
end

---@param snapshot louiselm.session.LimitsSnapshot
---@return boolean
local function snapshot_expired(snapshot)
  local now = os.time()
  for _, bucket in ipairs(snapshot.buckets) do
    for _, window in ipairs(bucket.windows) do
      if window.resets_at ~= nil and window.resets_at <= now then
        return true
      end
    end
  end
  return false
end

---@param self louiselm.session.Registry
---@param agent_name string
---@return louiselm.session.Session? source
---@return louiselm.session.LimitsCapability? capability
---@return boolean observed
local function limits_source(self, agent_name)
  local observed = false
  local fallback, extension
  for _, id in ipairs(self.order) do
    local session = self.sessions[id]
    local state = session and session:inspect() or nil
    local client = session and session.client or nil
    if
      state ~= nil
      and state.agent == agent_name
      and state.status ~= "disposed"
      and state.status ~= "disposing"
      and state.status ~= "error"
      and client ~= nil
      and client.initialized
    then
      observed = true
      local capability = Limits.capability(client.agent_capabilities)
      if capability ~= nil and capability.read_method == "quota/status" then
        return session, capability, true
      elseif capability ~= nil and fallback == nil then
        fallback, extension = session, capability
      end
    end
  end
  return fallback, extension, observed
end

-- Multiple live Sessions can straddle an adapter upgrade. An extension
-- response can still be in flight when a quota connection takes precedence.
---@param self louiselm.session.Registry
---@param agent_name string
---@param capability louiselm.session.LimitsCapability
---@return boolean
local function superseded(self, agent_name, capability)
  if capability.read_method == "quota/status" then
    return false
  end
  local _, selected = limits_source(self, agent_name)
  return selected ~= nil and selected.read_method == "quota/status"
end

---@param self louiselm.session.Registry
---@param source louiselm.session.Session
---@param message string
---@param rejection? louiselm.session.QuotaExceeded
---@return louiselm.session.LimitsState state
local function limits_failure(self, source, message, rejection)
  local agent_name = source.state.agent
  local previous = self.agent_limits[agent_name]
  local state = {
    agent = agent_name,
    status = previous ~= nil and previous.snapshot ~= nil and "stale" or "unavailable",
    snapshot = previous and previous.snapshot or nil,
    updated_at = previous and previous.updated_at or nil,
    error = message,
    quota_exceeded = rejection or (previous and previous.quota_exceeded),
  }
  return set_agent_limits(self, source, state)
end

---@param self louiselm.session.Registry
---@param source louiselm.session.Session
---@param value unknown
---@param capability louiselm.session.LimitsCapability
---@return louiselm.session.LimitsState state
---@return string? error_message
local function accept_limits(self, source, value, capability)
  local snapshot, validation_error = Limits.snapshot(value, capability)
  if snapshot == nil then
    local message = "malformed ACP account limits snapshot: " .. (validation_error or "invalid data")
    return limits_failure(self, source, message), message
  end
  local state = {
    agent = source.state.agent,
    status = snapshot_status(snapshot),
    snapshot = snapshot,
    updated_at = os.time(),
  }
  return set_agent_limits(self, source, state)
end

---Return the current Agent-level account-limit state without starting or refreshing an Agent.
---@param self louiselm.session.Registry
---@param agent_name string Configured Agent name.
---@return louiselm.session.LimitsState? state
---@return string? error_message Validation failure.
function Registry:inspect_agent_limits(agent_name)
  if self.disposed then
    return nil, "session registry is disposed"
  end
  if type(agent_name) ~= "string" or agent_name == "" or self.definitions[agent_name] == nil then
    return nil, "unknown agent '" .. tostring(agent_name) .. "'"
  end
  local source, _, observed = limits_source(self, agent_name)
  local state = self.agent_limits[agent_name]
  if state ~= nil and state.snapshot ~= nil and snapshot_expired(state.snapshot) then
    state.status = "stale"
    state.error = "account limits reset time passed without a confirmed refresh"
  end
  if state ~= nil then
    if source == nil then
      if state.snapshot ~= nil then
        state.status = "stale"
      elseif state.status == "loading" then
        state.status = "unavailable"
      end
      state.error = state.error or "no live limits-capable Session"
    end
    return nvim.deepcopy(state)
  end
  if source ~= nil then
    return { agent = agent_name, status = "loading" }
  end
  if observed then
    return { agent = agent_name, status = "unsupported" }
  end
  return { agent = agent_name, status = "not_observed" }
end

---Refresh account limits through one live capability-advertising Session for an Agent.
---@param self louiselm.session.Registry
---@param agent_name string Configured Agent name.
---@param callback fun(state: louiselm.session.LimitsState, error?: string) Completion callback.
---@return boolean started
---@return string? error_message Validation or immediate transport failure.
function Registry:refresh_agent_limits(agent_name, callback)
  if type(callback) ~= "function" then
    return false, "account limits callback must be a function"
  end
  local current, inspect_error = self:inspect_agent_limits(agent_name)
  if current == nil then
    return false, inspect_error
  end
  local source, capability = limits_source(self, agent_name)
  if source == nil or capability == nil then
    callback(current)
    return true
  end
  local previous = self.agent_limits[agent_name]
  local loading = {
    agent = agent_name,
    status = "loading",
    snapshot = previous and previous.snapshot or nil,
    updated_at = previous and previous.updated_at or nil,
    quota_exceeded = previous and previous.quota_exceeded,
  }
  set_agent_limits(self, source, loading)
  local client = source.client
  if client == nil then
    local state = limits_failure(self, source, "ACP account limits source disappeared")
    callback(nvim.deepcopy(state), state.error)
    return true
  end
  local source_id = source:inspect().id
  local request_id, request_error = client:request(
    capability.read_method,
    nvim.empty_dict(),
    function(result, rpc_error)
      if self.disposed or self.sessions[source_id] ~= source then
        return
      end
      if superseded(self, agent_name, capability) then
        callback(nvim.deepcopy(self.agent_limits[agent_name]))
        return
      end
      if rpc_error ~= nil then
        local message
        local rejection
        if capability.read_method ~= "quota/status" then
          message = "ACP account limits read failed: " .. Lifecycle.rpc_reason(rpc_error)
        elseif rpc_error.code == -32003 then
          message = "Quota exceeded"
          rejection = Quota.exceeded(self.agent_limits[agent_name].snapshot, rpc_error.data)
        else
          message = "ACP quota/status failed (error " .. rpc_error.code .. ")"
        end
        local state = limits_failure(self, source, message, rejection)
        callback(nvim.deepcopy(state), message)
        return
      end
      local state, validation_error = accept_limits(self, source, result, capability)
      callback(nvim.deepcopy(state), validation_error)
    end
  )
  if request_id == nil then
    local message = "ACP account limits read failed: " .. (request_error or "request could not be sent")
    local state = limits_failure(self, source, message)
    callback(nvim.deepcopy(state), message)
    return false, message
  end
  return true
end

---Record a rejected prompt separately from the last good quota snapshot.
---@param self louiselm.session.Registry
---@param session louiselm.session.Session
---@param data unknown Optional JSON-RPC error details.
function Registry:quota_exceeded(session, data)
  local client = session.client
  local capability = client and Limits.capability(client.agent_capabilities)
  if not capability or capability.read_method ~= "quota/status" then
    return
  end
  local agent = session.state.agent
  local state = self:inspect_agent_limits(agent)
  if state then
    state.quota_exceeded = Quota.exceeded(state.snapshot, data)
    set_agent_limits(self, session, state)
  end
end

---Subscribe to accepted Agent-level account-limit state changes.
---@param self louiselm.session.Registry
---@param callback fun(state: louiselm.session.LimitsState) Observer; may run in an ACP fast-event callback.
---@return fun()? unsubscribe
---@return string? error_message Validation or lifecycle failure.
function Registry:on_agent_limits(callback)
  if self.disposed then
    return nil, "session registry is disposed"
  end
  if type(callback) ~= "function" then
    return nil, "account limits listener must be a function"
  end
  self.agent_limits_listeners[callback] = true
  local subscribed = true
  return function()
    if not subscribed then
      return
    end
    subscribed = false
    self.agent_limits_listeners[callback] = nil
  end
end

---Accept an account-limits notification from a live, negotiated connection.
---@param self louiselm.session.Registry
---@param session louiselm.session.Session Source Session.
---@param message louiselm.acp.JsonRpcNotification Raw ACP notification.
function Registry:handle_agent_notification(session, message)
  if self.disposed or type(message) ~= "table" then
    return
  end
  local session_state = session:inspect()
  if
    session_state.status == "disposed"
    or session_state.status == "disposing"
    or session_state.status == "error"
    or self.sessions[session_state.id] ~= session
  then
    return
  end
  local client = session.client
  local capability = client and client.initialized and Limits.capability(client.agent_capabilities) or nil
  if capability == nil or message.method ~= capability.updated_method then
    return
  end
  if superseded(self, session_state.agent, capability) then
    return
  end
  accept_limits(self, session, message.params, capability)
end

---List persistent and live remembered permission rules.
---@param self louiselm.session.Registry
---@return louiselm.permission.Rule[]? rules
---@return string? error_message State read or validation failure.
function Registry:list_permissions()
  return self.permission_store:list()
end

---Revoke one remembered permission rule.
---@param self louiselm.session.Registry
---@param id string Stable rule identifier.
---@return boolean revoked
---@return string? error_message Validation or persistence failure.
function Registry:revoke_permission(id)
  return self.permission_store:revoke(id)
end

---Stop every live Session and acknowledge registry Disposal after all fences settle.
---@param self louiselm.session.Registry
---@param callback? fun(disposed: boolean, error_message?: string)
---@return boolean started_or_disposed
---@return string? error_message First immediately observed error, if any.
function Registry:dispose(callback)
  if callback ~= nil and type(callback) ~= "function" then
    return false, "Disposal callback must be a function"
  end
  if self.disposing then
    if callback ~= nil then
      self.disposal_callbacks[#self.disposal_callbacks + 1] = callback
    end
    return true
  end
  if self.disposed then
    if callback ~= nil then
      nvim.schedule(function()
        callback(self.disposal_error == nil, self.disposal_error)
      end)
    end
    return self.disposal_error == nil, self.disposal_error
  end
  self.disposed = true
  self.disposing = true
  self.disposal_callbacks = callback and { callback } or {}
  for cancel in pairs(self.forensics_reads) do
    cancel()
    self.forensics_reads[cancel] = nil
  end
  self.agent_limits_listeners = {}
  local first_error
  for reader in pairs(self.readers) do
    local _, close_error = reader:dispose()
    if first_error == nil and close_error ~= nil then
      first_error = close_error
    end
  end
  for _, discovery in pairs(self.discoveries) do
    local _, close_error = cancel_discovery(self, discovery)
    first_error = first_error or close_error
  end
  local ids = self:list_sessions()
  nvim.list_extend(ids, nvim.tbl_keys(self.stopping))
  local remaining, scanning = 0, true
  local function finish()
    if scanning or remaining ~= 0 then
      return
    end
    self.disposing = false
    self.disposal_error = first_error
    if first_error == nil then
      for index, registry in ipairs(registries) do
        if registry == self then
          table.remove(registries, index)
          break
        end
      end
    end
    local callbacks = self.disposal_callbacks or {}
    self.disposal_callbacks = nil
    nvim.schedule(function()
      for _, notify in ipairs(callbacks) do
        notify(first_error == nil, first_error)
      end
    end)
  end
  for _, id in ipairs(ids) do
    local session = self.sessions[id] or self.stopping[id]
    if session ~= nil then
      remaining = remaining + 1
      local settled = false
      local function completed(ok, close_error)
        if settled then
          return
        end
        settled = true
        if not ok and first_error == nil then
          first_error = close_error or "Session Disposal failed"
        end
        remaining = remaining - 1
        finish()
      end
      local started, close_error = session:dispose(nil, completed)
      if not started then
        completed(false, close_error)
      elseif session:inspect().status == "disposed" then
        completed(close_error == nil, close_error)
      end
    end
  end
  scanning = false
  finish()
  return first_error == nil, first_error
end

---Remove one disposed session from the registry.
---@param self louiselm.session.Registry
---@param id string Local session identifier.
function Registry:remove_session(id)
  local session = self.sessions[id]
  self.sessions[id] = nil
  if session ~= nil then
    publish_session(session, false)
  end
  for index, current_id in ipairs(self.order) do
    if current_id == id then
      table.remove(self.order, index)
      return
    end
  end
end

return M
