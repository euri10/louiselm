local Acp = require("louiselm.acp")

---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim

local M = {}
local CLOSE_TIMEOUT_MS = 5000

---@class louiselm.session.SharedProcess
---@field client louiselm.acp.Client
---@field members louiselm.session.SharedMember[]
---@field initialized? table
---@field retired? boolean Do not admit new work after uncertain cleanup.
---@field stopped? boolean

---@class louiselm.session.SharedMember
---@field process louiselm.session.SharedProcess
---@field session louiselm.session.Session
---@field handlers louiselm.acp.ClientOptions
---@field initialized fun(result: unknown, err?: louiselm.acp.JsonRpcError)
---@field opening? { deliver?: fun(result: unknown, err?: louiselm.acp.JsonRpcError) } Outstanding new/load response.
---@field opened? boolean
---@field closing? fun(err?: string)[]
---@field closed? boolean

local function find_member(process, id)
  if type(id) == "string" then
    for _, member in ipairs(process.members) do
      if member.session.acp_session_id == id then
        return member
      end
    end
  end
end

local function active_member(process)
  for _, member in ipairs(process.members) do
    if not member.closing then
      return member
    end
  end
end

---@param member louiselm.session.SharedMember
local function finish(member, err)
  if member.closed then
    return
  end
  member.closed = true
  local process = member.process
  if err then
    process.retired = true
  end
  if member.opening then
    member.opening.deliver = nil
  end
  if member.opened and member.session.acp_session_id then
    process.client:forget_session(member.session.acp_session_id)
  end
  for index, current in ipairs(process.members) do
    if current == member then
      table.remove(process.members, index)
      break
    end
  end
  local callbacks = member.closing
  member.closing = nil
  for _, callback in ipairs(callbacks or {}) do
    callback(err)
  end
end

-- Losing the single transport invalidates every turn. Take a snapshot because
-- failure callbacks can dispose a Session or start a replacement immediately.
---@param process louiselm.session.SharedProcess
local function stop(process, message, result)
  if process.stopped then
    return
  end
  process.stopped, process.retired = true, true
  local closed, err = process.client:close()
  if not closed then
    err = err or "could not close shared ACP process"
  end
  for _, member in ipairs(nvim.list_slice(process.members)) do
    if member.closing then
      finish(member, err or message)
    elseif not member.closed then
      if result then
        member.handlers.on_exit(result)
      else
        member.handlers.on_error(message)
      end
    end
  end
end

---@param process louiselm.session.SharedProcess
local function handlers(process, cwd)
  return {
    cwd = cwd,
    on_notification = function(message)
      local member
      if message.method == "session/update" then
        member = find_member(process, type(message.params) == "table" and message.params.sessionId)
      else
        -- Account notifications belong to the registry and are consumed once.
        member = active_member(process)
      end
      if member and not member.closing then
        member.handlers.on_notification(message)
      end
    end,
    on_request = function(request, respond)
      local member = find_member(process, type(request.params) == "table" and request.params.sessionId)
      if member and not member.closing then
        member.handlers.on_request(request, respond)
      else
        local sent = respond(nil, { code = -32602, message = "Unknown ACP Session" })
        if not sent then
          stop(process, "could not reject an unowned ACP request")
        end
      end
    end,
    -- Stderr is unscoped and can contain another worker's output.
    on_error = function()
      stop(process, "shared ACP connection failed")
    end,
    on_exit = function(result)
      stop(process, "shared ACP process exited", result)
    end,
  }
end

---@param session louiselm.session.Session
---@return louiselm.session.SharedProcess?
local function existing(session)
  for _, other in pairs(session.owner.sessions) do
    local member = other.shared_member
    if
      member
      and not member.closed
      and not member.process.retired
      and other.definition == session.definition
      and other.state.working_dir == session.state.working_dir
    then
      return member.process
    end
  end
end

---Join only workers in this registry. One initialize owns the connection even
---when several new/load operations arrive before its first response.
---@param session louiselm.session.Session
---@param options louiselm.acp.ClientOptions
---@param initialized fun(result: unknown, err?: louiselm.acp.JsonRpcError)
---@return boolean started
---@return string? error_message
function M.start(session, options, initialized)
  local process = existing(session)
  local first = process == nil
  if not process then
    local pending = { members = {} }
    local callbacks = handlers(pending, session.state.working_dir)
    callbacks.terminal_output = options.terminal_output
    local client, err = Acp.connect(session.definition, callbacks)
    if not client then
      return false, err
    end
    pending.client = client
    process = pending
  elseif find_member(process, session.load_session_id) then
    return false, "this ACP Session is already open or closing in the shared process"
  end
  local member = { process = process, session = session, handlers = options, initialized = initialized }
  session.shared_member = member
  session.client = process.client
  table.insert(process.members, member)
  if first then
    local id, err = process.client:initialize(nil, function(result, rpc_error)
      process.initialized = result
      if rpc_error then
        process.retired = true
      end
      for _, current in ipairs(nvim.list_slice(process.members)) do
        if not current.closed then
          current.initialized(result, rpc_error)
        end
      end
    end)
    if not id then
      return false, err
    end
  elseif process.initialized then
    nvim.schedule(function()
      if not member.closed then
        initialized(process.initialized)
      end
    end)
  end
  return true
end

---@param member louiselm.session.SharedMember
local function close_session(member)
  local client, id = member.process.client, member.session.acp_session_id
  if not id then
    finish(member, "cannot close an ACP Session without an identity")
    return
  end
  client:forget_session(id)
  local request = client:request("session/close", { sessionId = id }, function(result, err)
    if err or type(result) ~= "table" or nvim.islist(result) then
      finish(member, "Agent did not confirm ACP session/close")
    else
      finish(member)
    end
  end)
  if not request then
    finish(member, "could not send ACP session/close")
    return
  end
  member.session.schedule(CLOSE_TIMEOUT_MS, function()
    if not member.closed then
      finish(member, "timed out waiting for ACP session/close")
    end
  end)
end

---Route a new/load response even if the worker was cancelled during startup.
---After timeout keep only enough information to release a late Session.
---@param member louiselm.session.SharedMember
---@param callback fun(result: unknown, err?: louiselm.acp.JsonRpcError)
---@return fun(result: unknown, err?: louiselm.acp.JsonRpcError)
function M.opening(member, callback)
  local process, load_id = member.process, member.session.load_session_id
  local pending = {}
  member.opening = pending
  pending.deliver = function(result, err)
    member.opening = nil
    if not err then
      local id = load_id or (type(result) == "table" and result.sessionId)
      local other = find_member(process, id)
      if type(id) ~= "string" or id == "" or (other and other ~= member) then
        stop(process, "shared ACP process returned a missing or duplicate Session ID")
        return
      end
      member.session.acp_session_id = id
      member.opened = true
    end
    if not member.closing then
      callback(result, err)
    elseif member.opened then
      close_session(member)
    else
      finish(member)
    end
  end
  return function(result, err)
    if pending.deliver then
      pending.deliver(result, err)
    elseif not process.stopped and not err then
      -- Disposal already reported an unconfirmed close and retired the process.
      local id = load_id or (type(result) == "table" and result.sessionId)
      if type(id) == "string" and id ~= "" and not find_member(process, id) then
        process.client:request("session/close", { sessionId = id })
      end
    end
  end
end

---Close an individual ACP Session while peers remain. The last release takes
---down the transport and settles any outstanding closes during editor exit.
---@param member louiselm.session.SharedMember
---@param callback fun(err?: string)
function M.release(member, callback)
  local process = member.process
  if member.closed then
    callback()
    return
  end
  if member.closing then
    table.insert(member.closing, callback)
    return
  end
  member.closing = { callback }
  if process.stopped then
    finish(member)
  elseif not active_member(process) then
    stop(process)
  elseif member.opening then
    member.session.schedule(member.session.start_timeout_ms, function()
      if member.opening and not member.closed then
        finish(member, "timed out waiting for the ACP Session identity before session/close")
      end
    end)
  elseif member.opened then
    close_session(member)
  else
    finish(member)
  end
end

return M
