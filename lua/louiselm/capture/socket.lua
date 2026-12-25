---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim
local M = {}

---Stop reads and close an open pipe; an absent or closing pipe is a no-op.
---@param pipe? table Libuv-compatible pipe handle.
function M.close_pipe(pipe)
  if pipe ~= nil and not pipe:is_closing() then
    pipe:read_stop()
    pipe:close()
  end
end

---Drain pending requests before notifying them, including on reentrant disposal.
---@param client {pending: table<string, fun(value: nil, error_message: string)>} Mutated in place.
---@param message string Failure delivered to each pending callback.
function M.fail_pending(client, message)
  local pending = client.pending
  client.pending = {}
  for _, callback in pairs(pending) do
    callback(nil, message)
  end
end

---Buffer partial frames and schedule complete lines in order on the main loop.
---The protocol handler owns validation and must ignore disposed clients.
---@param client {buffer: string} Mutated in place.
---@param chunk string Received bytes.
---@param handle_line fun(client: table, line: string)
function M.consume(client, chunk, handle_line)
  client.buffer = client.buffer .. chunk
  while true do
    local newline = client.buffer:find("\n", 1, true)
    if newline == nil then
      return
    end
    local line = client.buffer:sub(1, newline - 1)
    client.buffer = client.buffer:sub(newline + 1)
    nvim.schedule(function()
      handle_line(client, line)
    end)
  end
end

---Read the daemon-managed operator capability asynchronously without exposing it to Agent config.
---@param path string Capability file path.
---@param callback fun(capability: string?, error_message?: string) Called on Neovim's main loop.
---@param uv? table Testable libuv boundary.
---@return boolean started
---@return string? error_message
function M.read_operator_capability(path, callback, uv)
  if type(path) ~= "string" or path == "" then
    return false, "operator capability path must be a non-empty string"
  end
  if type(callback) ~= "function" then
    return false, "operator capability callback must be a function"
  end
  uv = uv or nvim.uv
  local finished = false
  local function finish(capability, error_message)
    if finished then
      return
    end
    finished = true
    nvim.schedule(function()
      callback(capability, error_message)
    end)
  end
  uv.fs_open(path, "r", 384, function(open_error, descriptor)
    if open_error ~= nil or descriptor == nil then
      finish(nil, "could not open operator capability")
      return
    end
    uv.fs_fstat(descriptor, function(stat_error, stat)
      if
        stat_error ~= nil
        or type(stat) ~= "table"
        or type(stat.size) ~= "number"
        or stat.size < 1
        or stat.size > 128
      then
        uv.fs_close(descriptor, function() end)
        finish(nil, "operator capability file is invalid")
        return
      end
      uv.fs_read(descriptor, stat.size, 0, function(read_error, value)
        uv.fs_close(descriptor, function() end)
        if
          read_error ~= nil
          or type(value) ~= "string"
          or value:match(
              "^[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]$"
            )
            == nil
        then
          finish(nil, "operator capability file is invalid")
          return
        end
        finish(value)
      end)
    end)
  end)
  return true
end

return M
