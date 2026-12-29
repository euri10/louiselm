---@class louiselm.session.Api
---@field read_selected_content fun(self: louiselm.session.Api, job: louiselm.routing.ReaderJob, callback: fun(result?: louiselm.routing.ReaderResult, error?: louiselm.routing.ReaderError)): louiselm.routing.Reader?, louiselm.routing.ReaderError?
---@field create_session fun(self: louiselm.session.Api, agent_name: string, options?: louiselm.session.Options, ready_callback?: fun(session: louiselm.session.Session?, error?: string)): louiselm.session.Session?, string?
---@field load_session fun(self: louiselm.session.Api, agent_name: string, acp_session_id: string, options?: louiselm.session.Options, ready_callback?: fun(session: louiselm.session.Session?, error?: string)): louiselm.session.Session?, string?
---@field discover_sessions fun(self: louiselm.session.Api, options: louiselm.session.DiscoveryOptions?, callback: louiselm.session.DiscoveryCallback): boolean, string?, louiselm.session.CancelDiscovery?
---@field get_session fun(self: louiselm.session.Api, id: string): louiselm.session.Session?
---@field list_sessions fun(self: louiselm.session.Api): string[]
---@field inspect_agent_limits fun(self: louiselm.session.Api, agent_name: string): louiselm.session.LimitsState?, string?
---@field refresh_agent_limits fun(self: louiselm.session.Api, agent_name: string, callback: fun(state: louiselm.session.LimitsState, error?: string)): boolean, string?
---@field on_agent_limits fun(self: louiselm.session.Api, callback: fun(state: louiselm.session.LimitsState)): fun()?, string?
---@field list_permissions fun(self: louiselm.session.Api): louiselm.permission.Rule[]?, string?
---@field revoke_permission fun(self: louiselm.session.Api, id: string): boolean, string?
---@field collect_forensics fun(self: louiselm.session.Api, agent_name: string, acp_session_id: string, options?: louiselm.session.ForensicsOptions, callback?: louiselm.session.ForensicsCallback): boolean, string?
---@field dispose fun(self: louiselm.session.Api, callback?: fun(disposed: boolean, error_message?: string)): boolean, string?
---@field flush_recording fun(self: louiselm.session.Api, callback: louiselm.session.RecordingCallback) Retry/acknowledge queued facts, including final observations after Disposal.

---@class louiselm.session.ApiOptions
---@field mcp? louiselm.ConfigMcp Shared MCP catalog and optional default selection, validated and copied at construction.
---@field permission_store? louiselm.permission.Store Explicit remembered-permission store.
---@field forensics_directory? string Override the private Session Forensics directory.
---@field usage_directory? string Absolute private directory for durable turn recording; defaults to usage/ in the shared LouiseLM state directory.
---@field qualification_path? string Private comparison approval path; defaults to the shared routing qualification store.

---@class louiselm.routing.SubmissionMetadata
---@field parent_turn_id? string Helper ancestry; independent of routing.
---@field workload? string Explicit workload for this submission only.
---@field skill? string Sole selected Skill. For Reader, every supplied field among workload and skill must match the configured rule.
---@field phase? louiselm.routing.PhaseMetadata Explicit phase; inferred names cannot select a route.

---@class louiselm.session.ForensicsSource
---@field kind "acp_log"|"agent_transcript" Caller-declared evidence format; collection does not verify it.
---@field path string Exact absolute source path, at most 4096 bytes without NUL.

---@class louiselm.session.ForensicsOptions
---@field diagnosing_session_id? string Durable identity of the diagnosing Session.
---@field source? louiselm.session.ForensicsSource One caller-declared source for the named subject. Collection checks metadata asynchronously, never reads contents or verifies Session ownership.

---@alias louiselm.session.ForensicsCallback fun(path: string?, error_message: string?)

---@class louiselm.session.Module
---@field new fun(definitions: unknown, default_skills_policy?: unknown, options?: louiselm.session.ApiOptions): louiselm.session.Api?, louiselm.agent.ConfigError[] Create a headless session API.
---@field exit_verdict fun(): louiselm.session.ExitVerdict[] Inspect live Sessions across every headless API.
---@field identity fun(acp_session_id: string): string?, string?, louiselm.session.Session? Resolve the calling Session's `<agent>/<acp session id>` identity.
---@field identity_from_handle fun(handle: string): string?, string?, louiselm.session.Session? Resolve LOUISELM_SESSION_HANDLE when the caller exposes no ACP id.
---@field collect_forensics fun(agent_name: string, acp_session_id: string, options?: louiselm.session.ForensicsOptions, callback?: louiselm.session.ForensicsCallback): boolean, string? Collect Forensics for any live Session in this process.
---@field dispose_all fun(callback?: fun(disposed: boolean, error_message?: string)): boolean, string? Dispose every live Session in this Neovim process.
---@field abandon_all fun(): boolean, string? Stop this editor's Sessions and retain saved queues.

local M = {}
local Registry = require("louiselm.session.registry")

---Create a headless multi-session API for named ACP agents.
---@param definitions unknown Named agent definitions.
---@param default_skills_policy? unknown Global Agent Skills policy inherited by agents without an override.
---@param options? louiselm.session.ApiOptions Headless owner options.
---@return louiselm.session.Api? api
---@return louiselm.agent.ConfigError[] errors
function M.new(definitions, default_skills_policy, options)
  return Registry.new(definitions, default_skills_policy, options)
end

---Return a process-wide snapshot of live Sessions relevant to editor exit.
---@return louiselm.session.ExitVerdict[] verdict
function M.exit_verdict()
  return Registry.exit_verdict()
end

---Resolve the durable identity of the live Session a caller is running inside.
---
---Pass the ACP session id the calling interaction already exposes about itself.
---The result is independent of which chat view has focus, so it stays correct
---while concurrent Sessions run. Use it verbatim wherever a Session must be
---attributed; an unknown or ambiguous caller id is an error to resolve with the
---maintainer, never a reason to name another Session.
---@param acp_session_id string ACP session id exposed by the calling interaction.
---@return string? session_id Agent-scoped identity, `<agent>/<acp session id>`.
---@return string? error_message Why no single live Session answered for this caller.
---@return louiselm.session.Session? session Exact live instance for owner membership checks.
function M.identity(acp_session_id)
  return Registry.identity(acp_session_id)
end

---Resolve a dedicated Agent's own launch handle when its adapter exposes no ACP id.
---Requires a unique live handle and a unique ACP id after startup. Focus is irrelevant.
---@param handle string LOUISELM_SESSION_HANDLE from the calling tool shell.
---@return string? session_id Agent-scoped identity, `<agent>/<acp session id>`.
---@return string? error_message Why no single initialized Session answered.
---@return louiselm.session.Session? session Exact live instance for owner membership checks.
function M.identity_from_handle(handle)
  return Registry.identity_from_handle(handle)
end

---Collect Forensics for any live Session in this Neovim process.
---
---Use this when the diagnosing caller holds no headless API for the subject —
---notably when the chat UI that owns it is the thing being diagnosed. The
---subject is named by Agent plus ACP session id; unrelated Sessions are never
---inspected.
---@param agent_name string Configured Agent name of the subject Session.
---@param acp_session_id string Agent-side ACP session id of the subject Session.
---@param options? louiselm.session.ForensicsOptions Collection options.
---@param callback? louiselm.session.ForensicsCallback Completion boundary for the written path.
---@return boolean started
---@return string? error_message Why no live Session could be diagnosed.
function M.collect_forensics(agent_name, acp_session_id, options, callback)
  return Registry.collect_forensics(agent_name, acp_session_id, options, callback)
end

---Dispose every live Session in this Neovim process.
---@param callback? fun(disposed: boolean, error_message?: string)
---@return boolean started_or_disposed
---@return string? error_message First immediately observed failure, if any.
function M.dispose_all(callback)
  return Registry.dispose_all(callback)
end

---Stop Sessions during editor exit without marking saved queues disposed.
---@return boolean stopped
---@return string? error_message
function M.abandon_all()
  return Registry.abandon_all()
end

return M
