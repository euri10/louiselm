local Config = require("louiselm.agent.config")
local Protocol = require("louiselm.acp.protocol")
local Launch = require("louiselm.acp.launch")

---@class louiselm.acp.ProcessHandle
---@field write fun(self: louiselm.acp.ProcessHandle, data: string|nil)
---@field kill fun(self: louiselm.acp.ProcessHandle, signal: string)
---@field is_closing fun(self: louiselm.acp.ProcessHandle): boolean

---@class louiselm.acp.TransportOptions
---@field cwd? string Working directory for the agent process.
---@field env? table<string, string> Per-Session process environment overrides.
---@field launch_request? louiselm.acp.LaunchRequest Exact authorized installed-launcher request.
---@field on_message? fun(message: louiselm.acp.JsonRpcMessage) Called for each decoded message.
---@field on_error? fun(message: string) Called for protocol, stream, or process errors.
---@field on_stderr? fun(message: string) Called for agent stderr chunks.
---@field on_exit? fun(result: louiselm.agent.ProcessResult) Called once after process exit.

---@class louiselm.acp.Transport
---@field handle louiselm.acp.ProcessHandle
---@field buffer string
---@field closed boolean
---@field exited boolean Whether the owned process has exited.
---@field contained boolean Whether supervisor-owned cleanup is required.
---@field disposed_session? string Broker Session with a confirmed durable Disposal for this launch.
---@field options louiselm.acp.TransportOptions
---@field send fun(self: louiselm.acp.Transport, message: louiselm.acp.JsonRpcMessage): boolean, string?
---@field close fun(self: louiselm.acp.Transport): boolean, string?
---@field is_open fun(self: louiselm.acp.Transport): boolean

local M = {}
local Transport = {}
Transport.__index = Transport

---@param definition unknown
---@return louiselm.agent.Definition? normalized
---@return string? error_message
local function normalize_definition(definition)
  local normalized, errors = Config.normalize({ agent = definition })
  if normalized == nil then
    local first_error = errors[1]
    return nil, first_error.path .. ": " .. first_error.message
  end
  return normalized.agent
end

---@param self louiselm.acp.Transport
---@param message string
local function report_error(self, message)
  local on_error = self.options.on_error
  if on_error ~= nil then
    on_error(message)
  end
end

---@param self louiselm.acp.Transport
---@param chunk string
local function process_stdout(self, chunk)
  self.buffer = self.buffer .. chunk
  local start = 1
  while true do
    local newline = self.buffer:find("\n", start, true)
    if newline == nil then
      self.buffer = self.buffer:sub(start)
      return
    end

    local line = self.buffer:sub(start, newline - 1):gsub("\r$", "")
    if line == "" then
      report_error(self, "empty ACP message line")
    else
      local message, decode_error = Protocol.decode(line)
      if message == nil then
        report_error(self, decode_error or "invalid ACP message")
      else
        local on_message = self.options.on_message
        if on_message ~= nil then
          on_message(message)
        end
      end
    end
    start = newline + 1
  end
end

---@param self louiselm.acp.Transport
---@param err string?
---@param data string?
local function on_stdout(self, err, data)
  if err ~= nil then
    report_error(self, err)
    return
  end
  if data ~= nil and data ~= "" then
    process_stdout(self, data)
  end
end

---@param self louiselm.acp.Transport
---@param err string?
---@param data string?
local function on_stderr(self, err, data)
  if err ~= nil then
    report_error(self, err)
    return
  end
  if data ~= nil and data ~= "" then
    local callback = self.options.on_stderr
    if callback ~= nil then
      callback(data)
    end
  end
end

---@param self louiselm.acp.Transport
---@param result louiselm.agent.ProcessResult
local function on_exit(self, result)
  self.exited = true
  if self.closed then
    return
  end
  self.closed = true
  if self.buffer ~= "" then
    report_error(self, "incomplete ACP message at process exit")
    self.buffer = ""
  end
  local callback = self.options.on_exit
  if callback ~= nil then
    callback(result)
  end
end

---Start an ACP agent and connect its JSON-RPC stream.
---@param definition louiselm.agent.Definition Normalized or valid agent definition.
---@param options? louiselm.acp.TransportOptions Transport callbacks and process options.
---@param system? fun(command: string[], options: table, callback: fun(result: louiselm.agent.ProcessResult)): louiselm.acp.ProcessHandle Testable process boundary.
---@return louiselm.acp.Transport? transport
---@return string? error_message Validation or launch error.
function M.start(definition, options, system)
  local normalized, validation_error = normalize_definition(definition)
  if normalized == nil then
    return nil, validation_error
  end
  local launch_bytes
  if options and options.launch_request ~= nil then
    local launch_error
    launch_bytes, launch_error = Launch.encode(options.launch_request)
    if launch_bytes == nil then
      return nil, launch_error
    end
  end
  local transport = setmetatable({
    buffer = "",
    closed = false,
    exited = false,
    contained = launch_bytes ~= nil,
    options = options or {},
  }, Transport)

  local command = { normalized.command }
  for _, argument in ipairs(normalized.args) do
    command[#command + 1] = argument
  end
  -- Only the fixed installed launcher owns this pipe. The relay discards
  -- Agent stderr. Accept exactly one complete frame, never a diagnostic
  -- substring, ACP message or caller-supplied launch table after startup.
  local subject = options and options.launch_request and options.launch_request.session_id
  ---@diagnostic disable-next-line: undefined-global -- Neovim supplies SHA-256.
  local prefix = launch_bytes and ("LOUISELM_DISPOSAL/1 " .. vim.fn.sha256(launch_bytes) .. " ")
  ---@type string?
  local frame = prefix and ""
  local complete = false
  local process_options = {
    stdin = true,
    stdout = function(err, data)
      on_stdout(transport, err, data)
    end,
    stderr = function(err, data)
      if frame and prefix then
        if err or complete or (data and #frame + #data > #prefix + 65) then
          frame = nil
        elseif data then
          frame = frame .. data
        else
          complete = true
        end
      end
      on_stderr(transport, err, data)
    end,
    text = true,
  }
  if normalized.env ~= nil or transport.options.env ~= nil then
    local environment = {}
    for key, value in pairs(normalized.env or {}) do
      environment[key] = value
    end
    for key, value in pairs(transport.options.env or {}) do
      environment[key] = value
    end
    process_options.env = environment
  end
  if transport.options.cwd ~= nil then
    process_options.cwd = transport.options.cwd
  end
  if launch_bytes ~= nil then
    command = { "/usr/bin/sudo", "-n", "/usr/local/lib/louiselm/current/bin/louiselm-launch", "run" }
    -- The installed registry selects the Agent, environment and private cwd.
    process_options.cwd = "/"
    process_options.env = { PATH = "/usr/bin:/bin" }
    process_options.clear_env = true
  end

  ---@diagnostic disable-next-line: undefined-global -- vim.system is Neovim's stable process API.
  local call_ok, handle_or_error = pcall(system or vim.system, command, process_options, function(result)
    if
      complete
      and frame
      and prefix
      and result.code == 0
      and result.signal == 0
      and #frame == #prefix + 65
      and frame:sub(1, #prefix) == prefix
      and frame:sub(#prefix + 1):match("^[0-9a-f]+\n$")
    then
      transport.disposed_session = subject
    end
    on_exit(transport, result)
  end)
  if not call_ok then
    return nil, tostring(handle_or_error)
  end
  ---@cast handle_or_error louiselm.acp.ProcessHandle
  transport.handle = handle_or_error
  if launch_bytes ~= nil then
    local written, write_error = pcall(transport.handle.write, transport.handle, launch_bytes .. "\n")
    if not written then
      local closed, close_error = transport:close()
      return nil, closed and "could not write launch request" or (close_error or tostring(write_error))
    end
  end
  return transport
end

---Send one JSON-RPC message over the ACP stdio stream.
---@param self louiselm.acp.Transport
---@param message louiselm.acp.JsonRpcMessage Message to send.
---@return boolean sent
---@return string? error_message
function Transport:send(message)
  if self.closed then
    return false, "ACP transport is closed"
  end
  local encoded, encode_error = Protocol.encode(message)
  if encoded == nil then
    return false, encode_error
  end
  local call_ok, write_error = pcall(self.handle.write, self.handle, encoded .. "\n")
  if not call_ok then
    return false, tostring(write_error)
  end
  return true
end

---Close controller input; unmanaged agents also receive SIGTERM.
---@param self louiselm.acp.Transport
---@return boolean closed
---@return string? error_message
function Transport:close()
  if self.closed then
    return true
  end
  self.closed = true
  local write_ok, write_error = pcall(self.handle.write, self.handle, nil)
  if not write_ok then
    if self.contained then
      self.closed = false
    end
    return false, tostring(write_error)
  end
  if self.contained then
    -- EOF starts the supervisor's authenticated Park/settlement/disposal path.
    -- Killing sudo/the supervisor here could interrupt that cleanup proof.
    return true
  end
  local kill_ok, kill_error = pcall(self.handle.kill, self.handle, "sigterm")
  if not kill_ok then
    return false, tostring(kill_error)
  end
  return true
end

---Return whether the ACP process can still receive messages.
---@param self louiselm.acp.Transport
---@return boolean open
function Transport:is_open()
  if self.closed then
    return false
  end
  local call_ok, closing = pcall(self.handle.is_closing, self.handle)
  return call_ok and not closing
end

return M
