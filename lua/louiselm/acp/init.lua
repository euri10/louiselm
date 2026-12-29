local Protocol = require("louiselm.acp.protocol")
local Transport = require("louiselm.acp.transport")
local Version = require("louiselm.version")

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

---@class louiselm.acp.ClientOptions
---@field cwd? string Working directory for the agent process.
---@field env? table<string, string> Per-Session process environment overrides.
---@field terminal_output? boolean The Session consumer handles Codex v1 terminal output deltas.
---@field identity_handle? string Dedicated Session launch handle. Omit for shared processes and discovery.
---@field identity_agent? string Configured Agent key for offline attribution on a dedicated launch.
---@field on_notification? fun(message: louiselm.acp.JsonRpcNotification) Called for agent notifications.
---@field on_request? fun(message: louiselm.acp.JsonRpcRequest, respond: fun(result: unknown, error?: louiselm.acp.JsonRpcError): boolean, string?) Owns agent responses when set; otherwise requests receive -32601 and send failures reach on_error.
---@field on_error? fun(message: string) Called for transport or protocol errors.
---@field on_stderr? fun(message: string) Called for agent stderr chunks.
---@field on_exit? fun(result: louiselm.agent.ProcessResult) Called once after process exit.

---@class louiselm.acp.Client
---@field transport louiselm.acp.Transport
---@field next_id integer
---@field pending table<string|number, { callback?: fun(result: unknown, error?: louiselm.acp.JsonRpcError), session_id?: string, timer?: louiselm.acp.CloseTimer }>
---@field forget_session fun(self: louiselm.acp.Client, session_id: string)
---@field initialized boolean
---@field agent_capabilities table<string, unknown> Capabilities reported during initialization.
---@field options louiselm.acp.ClientOptions
---@field request fun(self: louiselm.acp.Client, method: string, params?: unknown, callback?: fun(result: unknown, error?: louiselm.acp.JsonRpcError)): string|number?, string?
---@field notify fun(self: louiselm.acp.Client, method: string, params?: unknown): boolean, string?
---@field initialize fun(self: louiselm.acp.Client, params?: table, callback?: fun(result: unknown, error?: louiselm.acp.JsonRpcError)): string|number?, string?
---@field new_session fun(self: louiselm.acp.Client, params: table, callback?: fun(result: unknown, error?: louiselm.acp.JsonRpcError)): string|number?, string?
---@field load_session fun(self: louiselm.acp.Client, params: table, callback?: fun(result: unknown, error?: louiselm.acp.JsonRpcError)): string|number?, string?
---@field list_sessions fun(self: louiselm.acp.Client, params?: table, callback?: fun(result: unknown, error?: louiselm.acp.JsonRpcError)): string|number?, string?
---@field prompt fun(self: louiselm.acp.Client, params: table, callback?: fun(result: unknown, error?: louiselm.acp.JsonRpcError)): string|number?, string?
---@field set_config_option fun(self: louiselm.acp.Client, params: table, callback?: fun(result: unknown, error?: louiselm.acp.JsonRpcError)): string|number?, string?
---@field cancel fun(self: louiselm.acp.Client, params: table): boolean, string?
---@field respond fun(self: louiselm.acp.Client, id: louiselm.acp.JsonRpcId, result: unknown, rpc_error?: louiselm.acp.JsonRpcError): boolean, string?
---@field supports_close fun(self: louiselm.acp.Client): boolean
---@field close_session fun(self: louiselm.acp.Client, id: string, schedule: fun(ms: integer, callback: fun())|nil, callback: fun(err?: string))
---@field close fun(self: louiselm.acp.Client, callback?: fun(err?: string)): boolean, string?
---@field is_open fun(self: louiselm.acp.Client): boolean

local M = { PROTOCOL_VERSION = 1 }
local Client = {}
Client.__index = Client
local CLOSE_TIMEOUT_MS = 2000

---@param callback fun()
local function dispatch(callback)
  if nvim.in_fast_event() then
    nvim.schedule(callback)
  else
    callback()
  end
end

---@param client louiselm.acp.Client
---@param id louiselm.acp.JsonRpcId
local function retire_request(client, id)
  local pending = client.pending[id]
  client.pending[id] = nil
  if pending and pending.timer and not pending.timer:is_closing() then
    pending.timer:close()
  end
  return pending
end

---@param client louiselm.acp.Client
---@param message louiselm.acp.JsonRpcMessage
local function receive_message(client, message)
  if message.method ~= nil then
    if message.id ~= nil then
      ---@cast message louiselm.acp.JsonRpcRequest
      local on_request = client.options.on_request
      dispatch(function()
        if on_request ~= nil then
          on_request(message, function(result, rpc_error)
            return client:respond(message.id, result, rpc_error)
          end)
        else
          local sent, send_error = client:respond(message.id, nil, { code = -32601, message = "Method not found" })
          if not sent and client.options.on_error ~= nil then
            client.options.on_error(send_error or "could not respond to unsupported ACP request")
          end
        end
      end)
      return
    end
    ---@cast message louiselm.acp.JsonRpcNotification
    local on_notification = client.options.on_notification
    if on_notification ~= nil then
      on_notification(message)
    end
    return
  end

  local pending = retire_request(client, message.id)
  if pending == nil then
    return
  end
  local callback = pending.callback
  if callback == nil then
    return
  end
  if message.error ~= nil then
    callback(nil, message.error)
  else
    callback(message.result)
  end
end

---@param client louiselm.acp.Client
---@return true|nil initialized
---@return string? error_message
local function require_initialized(client)
  if not client.initialized then
    return nil, "ACP client is not initialized"
  end
  return true
end

---@param options louiselm.acp.ClientOptions
---@return louiselm.acp.TransportOptions
local function transport_options(options)
  return {
    cwd = options.cwd,
    -- Mask inherited and configured identities even for discovery and shared processes.
    env = nvim.tbl_extend("force", options.env or {}, {
      LOUISELM_SESSION_HANDLE = options.identity_handle or "",
      LOUISELM_AGENT_NAME = options.identity_agent or "",
    }),
    on_message = function(message)
      -- Assigned by connect before a process can answer a request.
    end,
    on_error = options.on_error,
    on_stderr = options.on_stderr,
    on_exit = options.on_exit,
  }
end

---Connect to an ACP agent process without starting a protocol request.
---@param definition louiselm.agent.Definition Agent command and process configuration.
---@param options? louiselm.acp.ClientOptions Client callbacks and working directory.
---@return louiselm.acp.Client? client
---@return string? error_message Validation or launch error.
function M.connect(definition, options)
  local client = setmetatable({
    next_id = 1,
    pending = {},
    initialized = false,
    agent_capabilities = {},
    options = options or {},
  }, Client)
  local callbacks = transport_options(client.options)
  callbacks.on_message = function(message)
    receive_message(client, message)
  end
  local transport, start_error = Transport.start(definition, callbacks)
  if transport == nil then
    return nil, start_error
  end
  client.transport = transport
  return client
end

---Send a request and invoke its callback once on response unless the Session was retired.
---@param self louiselm.acp.Client
---@param method string Method name.
---@param params? unknown Method parameters.
---@param callback? fun(result: unknown, error?: louiselm.acp.JsonRpcError) Response callback.
---@return string|number? id Request identifier, or nil on validation/write failure.
---@return string? error_message Validation or write error.
function Client:request(method, params, callback)
  local id = self.next_id
  local request, request_error = Protocol.request(id, method, params)
  if request == nil then
    return nil, request_error
  end
  self.next_id = id + 1
  self.pending[id] = {
    callback = callback,
    session_id = type(params) == "table" and params.sessionId or nil,
  }
  local sent, send_error = self.transport:send(request)
  if not sent then
    self.pending[id] = nil
    return nil, send_error
  end
  return id
end

---Release pending callbacks for a retired Session on a still-live connection.
---@param self louiselm.acp.Client
---@param session_id string
function Client:forget_session(session_id)
  for id, pending in pairs(self.pending) do
    if pending.session_id == session_id then
      retire_request(self, id)
    end
  end
end

---Send a notification without waiting for a response.
---@param self louiselm.acp.Client
---@param method string Method name.
---@param params? unknown Method parameters.
---@return boolean sent
---@return string? error_message Validation or write error.
function Client:notify(method, params)
  local notification, notification_error = Protocol.notification(method, params)
  if notification == nil then
    return false, notification_error
  end
  return self.transport:send(notification)
end

---Negotiate ACP protocol version and capabilities.
---@param self louiselm.acp.Client
---@param params? table Explicit ACP initialize parameters replace LouiseLM's default capabilities.
---@param callback? fun(result: unknown, error?: louiselm.acp.JsonRpcError) Called with the initialize result.
---@return string|number? id Request identifier, or nil on validation/write failure.
---@return string? error_message Validation or write error.
function Client:initialize(params, callback)
  if self.initialized then
    return nil, "ACP client is already initialized"
  end
  if params == nil then
    params = {
      protocolVersion = M.PROTOCOL_VERSION,
      clientCapabilities = {
        fs = { readTextFile = false, writeTextFile = false },
        _meta = {
          terminal_output_delta = self.options.terminal_output or nil,
          ["io.github.euri10.louiselm.sessionActivity"] = { version = 1 },
          jetbrains = {
            air = { version = 1, capabilities = { "sessionFailure" } },
          },
        },
        session = {
          configOptions = { boolean = {} },
          compaction = nvim.empty_dict(),
          tokenUsage = nvim.empty_dict(),
          cursors = nvim.empty_dict(),
          rewind = nvim.empty_dict(),
        },
        terminal = false,
      },
      clientInfo = { name = "louiselm.nvim", version = Version.version },
    }
  end
  return self:request("initialize", params, function(result, rpc_error)
    if rpc_error ~= nil then
      if callback ~= nil then
        callback(result, rpc_error)
      end
      return
    end
    if type(result) ~= "table" or result.protocolVersion ~= M.PROTOCOL_VERSION then
      local error_response = {
        code = -32600,
        message = "agent selected an unsupported ACP protocol version",
      }
      if callback ~= nil then
        callback(nil, error_response)
      end
      return
    end
    self.initialized = true
    self.agent_capabilities = type(result.agentCapabilities) == "table" and result.agentCapabilities or {}
    if callback ~= nil then
      callback(result)
    end
  end)
end

---Create a new ACP session.
---@param self louiselm.acp.Client
---@param params table Session parameters.
---@param callback? fun(result: unknown, error?: louiselm.acp.JsonRpcError) Response callback.
---@return string|number? id Request identifier, or nil on failure.
---@return string? error_message Validation or write error.
function Client:new_session(params, callback)
  local initialized, initialization_error = require_initialized(self)
  if not initialized then
    return nil, initialization_error
  end
  return self:request("session/new", params, callback)
end

---Load an existing ACP session.
---@param self louiselm.acp.Client
---@param params table Session parameters.
---@param callback? fun(result: unknown, error?: louiselm.acp.JsonRpcError) Response callback.
---@return string|number? id Request identifier, or nil on failure.
---@return string? error_message Validation or write error.
function Client:load_session(params, callback)
  local initialized, initialization_error = require_initialized(self)
  if not initialized then
    return nil, initialization_error
  end
  if self.agent_capabilities.loadSession ~= true then
    return nil, "ACP agent does not support session/load"
  end
  return self:request("session/load", params, callback)
end

---List sessions known to an ACP agent that advertises discovery support.
---@param self louiselm.acp.Client
---@param params? table Optional workspace filter and pagination cursor.
---@param callback? fun(result: unknown, error?: louiselm.acp.JsonRpcError) Response callback.
---@return string|number? id Request identifier, or nil on failure.
---@return string? error_message Validation or write error.
function Client:list_sessions(params, callback)
  local initialized, initialization_error = require_initialized(self)
  if not initialized then
    return nil, initialization_error
  end
  local session_capabilities = self.agent_capabilities.sessionCapabilities
  if type(session_capabilities) ~= "table" or type(session_capabilities.list) ~= "table" then
    return nil, "ACP agent does not support session/list"
  end
  return self:request("session/list", params or nvim.empty_dict(), callback)
end

---Submit a prompt to an ACP session.
---@param self louiselm.acp.Client
---@param params table Prompt parameters.
---@param callback? fun(result: unknown, error?: louiselm.acp.JsonRpcError) Response callback.
---@return string|number? id Request identifier, or nil on failure.
---@return string? error_message Validation or write error.
function Client:prompt(params, callback)
  local initialized, initialization_error = require_initialized(self)
  if not initialized then
    return nil, initialization_error
  end
  return self:request("session/prompt", params, callback)
end

---Change one ACP session configuration option.
---@param self louiselm.acp.Client
---@param params table Session id, option id, and typed value.
---@param callback? fun(result: unknown, error?: louiselm.acp.JsonRpcError) Response callback.
---@return string|number? id Request identifier, or nil on failure.
---@return string? error_message Validation or write error.
function Client:set_config_option(params, callback)
  local initialized, initialization_error = require_initialized(self)
  if not initialized then
    return nil, initialization_error
  end
  return self:request("session/set_config_option", params, callback)
end

---Cancel the active prompt turn for an ACP session.
---@param self louiselm.acp.Client
---@param params table Cancellation parameters.
---@return boolean sent
---@return string? error_message Validation or write error.
function Client:cancel(params)
  local initialized, initialization_error = require_initialized(self)
  if not initialized then
    return false, initialization_error
  end
  return self:notify("session/cancel", params)
end

---Respond to an ACP request sent by the agent.
---@param self louiselm.acp.Client
---@param id louiselm.acp.JsonRpcId Request identifier; vim.NIL preserves explicit JSON null.
---@param result unknown Result value, ignored when error is supplied.
---@param rpc_error? louiselm.acp.JsonRpcError Error response instead of a result.
---@return boolean sent
---@return string? error_message Validation or write error.
function Client:respond(id, result, rpc_error)
  local response
  if rpc_error ~= nil then
    response = Protocol.error_response(id, rpc_error.code, rpc_error.message, rpc_error.data)
  else
    response = Protocol.response(id, result)
  end
  return self.transport:send(response)
end

---Only an advertised capability object enables session/close.
---@param self louiselm.acp.Client
---@return boolean supported
function Client:supports_close()
  local caps = self.agent_capabilities.sessionCapabilities
  return type(caps) == "table" and type(caps.close) == "table" and not nvim.islist(caps.close)
end

---Retire this Session's outstanding requests and bound its close handshake.
---@param self louiselm.acp.Client
---@param id string ACP Session ID.
---@param schedule (fun(ms: integer, callback: fun()))? Optional test clock.
---@param callback fun(err?: string) Acknowledgement or a payload-free failure.
function Client:close_session(id, schedule, callback)
  self:forget_session(id)
  local request = self:request("session/close", { sessionId = id }, function(result, err)
    if err or type(result) ~= "table" or nvim.islist(result) then
      callback("Agent did not confirm ACP session/close")
    else
      callback()
    end
  end)
  if not request then
    callback("could not send ACP session/close")
    return
  end
  local pending = self.pending[request]
  if pending then
    local function timeout()
      if self.pending[request] == pending then
        self.pending[request] = nil
        callback("timed out waiting for ACP session/close")
      end
    end
    if schedule then
      schedule(CLOSE_TIMEOUT_MS, timeout)
    else
      pending.timer = nvim.defer_fn(timeout, CLOSE_TIMEOUT_MS)
    end
  end
end

---Close the ACP connection and terminate its agent process.
---@param self louiselm.acp.Client
---@param callback? fun(err?: string) On success, wait for exit or a bounded failure.
---@return boolean started
---@return string? error_message Process close error.
function Client:close(callback)
  return self.transport:close(callback)
end

---Return whether the ACP process is available for writes.
---@param self louiselm.acp.Client
---@return boolean open
function Client:is_open()
  return self.transport:is_open()
end

return M
