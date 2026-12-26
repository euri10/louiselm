-- Codex ACP v1 AIR sends standalone deltas and, sometimes, a replacement
-- on exit. Keep intermediate text out of events, history and Chat.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local M = {}

---@class louiselm.session.TerminalOutput
---@field streams table<string, {parts:string[], bytes:integer, units:integer, truncated:boolean, replay_status?:string}>
---@field bytes integer Raw bytes reserved by open streams and completed results.

local COMMAND_LIMIT = 64 * 1024
local SESSION_LIMIT = 4 * 1024 * 1024

local function append(state, stream, text)
  -- Match the JavaScript adapter even when a partial stream was clipped.
  stream.units = stream.units + nvim.str_utfindex(text, "utf-16")
  if stream.truncated or text == "" then
    return
  end
  local size = math.min(COMMAND_LIMIT - stream.bytes, SESSION_LIMIT - state.bytes)
  if #text > size then
    stream.truncated = true
    -- Back up to a UTF-8 boundary without scanning the discarded suffix.
    while size > 0 and text:byte(size + 1) >= 128 and text:byte(size + 1) < 192 do
      size = size - 1
    end
    text = text:sub(1, size)
  end
  stream.parts[#stream.parts + 1] = text
  stream.bytes = stream.bytes + #text
  state.bytes = state.bytes + #text
end

local function replacement(content)
  if type(content) ~= "table" or not nvim.islist(content) or #content ~= 1 then
    return
  end
  local block = content[1]
  local part = type(block) == "table" and block.type == "content" and block.content
  if type(part) == "table" and part.type == "text" and type(part.text) == "string" then
    return part.text
  end
end

---Consume a negotiated command update. Return nil for stream-only frames.
---The caller owns the decoded update. Preserve unrelated content and metadata.
---@param session louiselm.session.Session
---@param update table
---@return table? update
function M.consume(session, update)
  local state = session.terminal_output
  local id = update.toolCallId
  local meta = update._meta
  if not state or type(id) ~= "string" or id == "" or type(meta) ~= "table" then
    return update
  end
  local delta, input, exit = meta.terminal_output_delta, meta.terminal_input, meta.terminal_exit
  local info = meta.terminal_info
  if type(info) == "table" and info.terminal_id == id and not exit then
    -- History starts with the final status, then sends a statusless exit.
    -- Publish a single finish when the output and exit code are available.
    if update.status == "completed" or update.status == "failed" then
      state.streams[id] = { parts = {}, bytes = 0, units = 0, truncated = false, replay_status = update.status }
      update.status = "in_progress"
    else
      state.streams[id] = nil
    end
  end
  if delta == nil and input == nil and exit == nil then
    return update
  end
  meta.terminal_output_delta, meta.terminal_input = nil, nil
  local open = session.transcript.open_tool_calls[id]
  if not open and session.transcript.finished_tool_calls[id] and update.sessionUpdate == "tool_call_update" then
    return nil
  end
  local exiting = type(exit) == "table" and exit.terminal_id == id
  local stream = state.streams[id] or { parts = {}, bytes = 0, units = 0, truncated = false }
  if (open or exiting) and type(delta) == "table" and delta.terminal_id == id and type(delta.data) == "string" then
    append(state, stream, delta.data)
    if not exiting then
      state.streams[id] = stream
    end
  end
  if not exiting then
    if update.status or update.content or update.title or update.rawOutput or update.rawInput then
      return update
    end
    return nil
  end
  state.streams[id] = nil
  update.status = update.status or stream.replay_status
  local final = replacement(update.content)
  if update.content ~= nil and not final then
    return update
  end
  if final and nvim.str_utfindex(final, "utf-16") > stream.units then
    state.bytes = state.bytes - stream.bytes
    stream = { parts = {}, bytes = 0, units = 0, truncated = false }
    append(state, stream, final)
  end
  local text = table.concat(stream.parts)
  if text ~= "" or stream.truncated then
    text = text:gsub("\r\n", "\n"):gsub("[%z\1-\8\11-\31\127]", "?"):gsub("\194[\128-\159]", "?")
    if stream.truncated then
      text = text .. "\n[output truncated]"
    end
    update.content = { { type = "content", content = { type = "text", text = text } } }
  end
  return update
end

return M
