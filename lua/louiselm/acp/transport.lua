local Config = require("louiselm.agent.config")
local Protocol = require("louiselm.acp.protocol")

---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim

---@class louiselm.acp.ProcessHandle
---@field pid? integer
---@field close? fun(self: louiselm.acp.ProcessHandle) Stop and escalate through the native process handle.
---@field write fun(self: louiselm.acp.ProcessHandle, data: string|nil)
---@field kill fun(self: louiselm.acp.ProcessHandle, signal: string)
---@field is_closing fun(self: louiselm.acp.ProcessHandle): boolean

---@class louiselm.acp.TransportOptions
---@field cwd? string Working directory for the agent process.
---@field env? table<string, string> Per-Session process environment overrides.
---@field on_message? fun(message: louiselm.acp.JsonRpcMessage) Called for each decoded message.
---@field on_error? fun(message: string) Called for protocol, stream, or process errors.
---@field on_stderr? fun(message: string) Called for agent stderr chunks.
---@field on_exit? fun(result: louiselm.agent.ProcessResult) Called once after process exit.

---@class louiselm.acp.CloseTimer
---@field close fun(self: louiselm.acp.CloseTimer)
---@field is_closing fun(self: louiselm.acp.CloseTimer): boolean

---@class louiselm.acp.Transport
---@field handle louiselm.acp.ProcessHandle
---@field buffer string
---@field closed boolean
---@field exited boolean Whether the owned process has exited.
---@field stop fun(): string? Bound to the handle returned at launch.
---@field await_exit boolean Whether close is asynchronous.
---@field close_error? string
---@field close_timer? louiselm.acp.CloseTimer
---@field waiters? fun(err?: string)[]
---@field options louiselm.acp.TransportOptions
---@field send fun(self: louiselm.acp.Transport, message: louiselm.acp.JsonRpcMessage): boolean, string?
---@field close fun(self: louiselm.acp.Transport, callback?: fun(err?: string)): boolean, string?
---@field is_open fun(self: louiselm.acp.Transport): boolean

local M = {}
local Transport = {}
Transport.__index = Transport
local EXIT_TIMEOUT_MS = 3000 -- SystemObj:close escalates after two seconds.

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
local function settle_close(self)
  local waiters = self.waiters
  self.waiters = nil
  if self.close_timer and not self.close_timer:is_closing() then
    self.close_timer:close()
  end
  self.close_timer = nil
  for _, callback in ipairs(waiters or {}) do
    callback(self.close_error)
  end
end

---@param self louiselm.acp.Transport
---@param result louiselm.agent.ProcessResult
local function on_exit(self, result)
  self.exited = true
  if self.closed then
    settle_close(self)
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

-- Only an unreaped leader pins its process group ID. Never retry by PID
-- after exit, even if a descendant holds a pipe open.
---@param handle louiselm.acp.ProcessHandle
---@param pid integer
---@return string? error_message
local function stop_group(handle, pid)
  if type(pid) ~= "number" or pid <= 1 or pid > 2147483647 or pid % 1 ~= 0 then
    return "invalid ACP process group"
  end
  if not handle:is_closing() then
    local sent, _, code = nvim.uv.kill(-pid, "sigterm")
    if not sent and code ~= "ESRCH" then
      return "could not stop ACP process group"
    end
  end
end

---Neovim reports ENOENT for a missing command, working directory or script interpreter alike.
---Checked only after a failed launch: `executable()` cannot see a PATH set for the Agent alone.
---@param command string
---@param cwd string?
---@param message string Launch error from `vim.system()`.
---@return string message
local function launch_error(command, cwd, message)
  if
    message:find("ENOENT", 1, true) == nil
    or nvim.fn.executable(command) == 1
    or (cwd ~= nil and nvim.uv.fs_stat(cwd) == nil)
  then
    return message
  end
  return ("command '%s' was not found; install it or fix PATH, then run :checkhealth louiselm"):format(command)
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
  local transport = setmetatable({
    buffer = "",
    closed = false,
    exited = false,
    options = options or {},
  }, Transport)

  local command = { normalized.command }
  for _, argument in ipairs(normalized.args) do
    command[#command + 1] = argument
  end
  -- On Unix libuv creates a new session and process group before exec.
  local grouped = system == nil and nvim.uv.os_uname().sysname ~= "Windows_NT"
  local process_options = {
    detach = grouped,
    stdin = true,
    stdout = function(err, data)
      on_stdout(transport, err, data)
    end,
    stderr = function(err, data)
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

  local call_ok, handle_or_error = pcall(system or nvim.system, command, process_options, function(result)
    on_exit(transport, result)
  end)
  if not call_ok then
    return nil, launch_error(normalized.command, process_options.cwd, tostring(handle_or_error))
  end
  ---@cast handle_or_error louiselm.acp.ProcessHandle
  local handle, pid = handle_or_error, handle_or_error.pid
  transport.handle = handle
  transport.await_exit = handle.close ~= nil
  transport.stop = function()
    -- Signal before closing input can release the leader. Even on error,
    -- finish cleanup with the original handle, never a replacement.
    local failure
    if transport.handle ~= handle or handle.pid ~= pid then
      failure = "ACP process identity changed before shutdown"
    elseif grouped and pid ~= nil then
      failure = stop_group(handle, pid)
    end
    local wrote, write_error = pcall(handle.write, handle, nil)
    if not wrote then
      failure = failure or tostring(write_error)
    end
    local ok, err
    if handle.close then
      ok, err = pcall(handle.close, handle)
    else
      ok, err = pcall(handle.kill, handle, "sigterm")
    end
    if not ok then
      return failure or tostring(err)
    end
    return failure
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

---Stop the Agent once. Neovim closes pipes and escalates a stalled process.
---@param self louiselm.acp.Transport
---@param callback? fun(err?: string) On success, wait for exit or a bounded failure.
---@return boolean started
---@return string? error_message Immediate shutdown failure.
function Transport:close(callback)
  if not self.closed then
    self.closed = true
    self.close_error = self.stop()
  end
  if self.close_error then
    return false, self.close_error
  end
  if callback then
    if self.exited or not self.await_exit then
      callback()
    elseif self.waiters then
      table.insert(self.waiters, callback)
    else
      self.waiters = { callback }
      self.close_timer = nvim.defer_fn(function()
        if self.waiters then
          self.close_error = "ACP process exit was not confirmed"
          settle_close(self)
        end
      end, EXIT_TIMEOUT_MS)
    end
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
