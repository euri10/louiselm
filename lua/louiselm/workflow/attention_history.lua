---Read a single unambiguous recorded turn without starting an Agent.
---@diagnostic disable-next-line: undefined-global -- Neovim supplies JSON and scheduling.
local nvim = vim
local Key = require("louiselm.workflow.attention_key")
local RegularFile = require("louiselm.workflow.read_regular_file")
local Validation = require("louiselm.session.validation")
local M = {}

local MAX_FILE_BYTES = 16 * 1024 * 1024
local MAX_LINE_BYTES = 256 * 1024
local MAX_LINES = 50000
local MAX_ANSWER_BYTES = 65536
local BATCH_BYTES, BATCH_LINES = 128 * 1024, 100
local content_updates = {
  agent_message_chunk = true,
  agent_thought_chunk = true,
  user_message_chunk = true,
  tool_call = true,
  tool_call_update = true,
  plan = true,
}

-- vim.json.decode accepts duplicate keys. Scan each bounded line first so an
-- overwritten Session identity or message boundary is never treated as proof.
local function unique_fields(line)
  local cursor, length = 1, #line
  local function whitespace()
    while cursor <= length and line:sub(cursor, cursor):match("^[ \t\r\n]$") do
      cursor = cursor + 1
    end
  end
  local function read_string()
    if line:sub(cursor, cursor) ~= '"' then
      return nil
    end
    local start = cursor
    cursor = cursor + 1
    while cursor <= length do
      local byte = line:byte(cursor)
      if byte == 34 then
        cursor = cursor + 1
        local ok, value = pcall(nvim.json.decode, line:sub(start, cursor - 1))
        return ok and type(value) == "string" and value or nil
      end
      cursor = cursor + (byte == 92 and 2 or 1)
    end
    return nil
  end
  local parse
  parse = function(depth)
    if depth > 128 then
      return false
    end
    whitespace()
    local char = line:sub(cursor, cursor)
    if char == "{" then
      cursor = cursor + 1
      whitespace()
      if line:sub(cursor, cursor) == "}" then
        cursor = cursor + 1
        return true
      end
      local seen = {}
      while true do
        whitespace()
        local key = read_string()
        if key == nil or seen[key] then
          return false
        end
        seen[key] = true
        whitespace()
        if line:sub(cursor, cursor) ~= ":" then
          return false
        end
        cursor = cursor + 1
        if not parse(depth + 1) then
          return false
        end
        whitespace()
        char = line:sub(cursor, cursor)
        cursor = cursor + 1
        if char == "}" then
          return true
        elseif char ~= "," then
          return false
        end
      end
    elseif char == "[" then
      cursor = cursor + 1
      whitespace()
      if line:sub(cursor, cursor) == "]" then
        cursor = cursor + 1
        return true
      end
      while true do
        if not parse(depth + 1) then
          return false
        end
        whitespace()
        char = line:sub(cursor, cursor)
        cursor = cursor + 1
        if char == "]" then
          return true
        elseif char ~= "," then
          return false
        end
      end
    elseif char == '"' then
      return read_string() ~= nil
    end
    local start = cursor
    while cursor <= length and not line:sub(cursor, cursor):match("^[,%]%} \t\r\n]$") do
      cursor = cursor + 1
    end
    return cursor > start
  end
  if not parse(0) then
    return false
  end
  whitespace()
  return cursor > length
end

local function valid_id(value)
  return (type(value) == "string" and #value > 0 and #value <= 256 and not value:find("[%z\1-\31\127]"))
    or (type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge and value % 1 == 0)
end

local function copy_item(item)
  return type(item) == "table"
      and {
        subject_kind = item.subject_kind,
        subject_id = item.subject_id,
        kind = item.kind,
        source_operation_id = item.source_operation_id,
        created_at_ms = item.created_at_ms,
      }
    or nil
end

local function canonical_uuid(value)
  if type(value) ~= "string" or #value ~= 36 or not value:match("^[0-9a-f%-]+$") then
    return false
  end
  local compact = value:gsub("-", "")
  return #compact == 32
    and value:sub(9, 9) == "-"
    and value:sub(14, 14) == "-"
    and value:sub(19, 19) == "-"
    and value:sub(24, 24) == "-"
end

local function initial(bytes, agent, item)
  if
    type(bytes) ~= "string"
    or #bytes == 0
    or #bytes > MAX_FILE_BYTES
    or bytes:sub(-1) ~= "\n"
    or type(agent) ~= "string"
    or agent == ""
    or type(item) ~= "table"
    or item.subject_kind ~= "session"
    or item.kind ~= "turn_ready"
    or type(item.subject_id) ~= "string"
    or item.subject_id == ""
    or type(item.created_at_ms) ~= "number"
    or item.created_at_ms ~= item.created_at_ms
    or item.created_at_ms < 1
    or item.created_at_ms > 9007199254740991
    or item.created_at_ms % 1 ~= 0
  then
    return nil, "invalid"
  end
  if item.source_operation_id ~= Key.legacy_turn(agent, item.subject_id, 1) then
    return nil, "unmatched"
  end
  local ok, creation_second = pcall(os.date, "!%Y-%m-%dT%H:%M:%S", math.floor(item.created_at_ms / 1000))
  if not ok or type(creation_second) ~= "string" then
    return nil, "invalid"
  end
  return {
    cursor = 1,
    count = 0,
    subject_id = item.subject_id,
    creation_second = creation_second,
    completed = false,
    message_ids = {},
    parts = {},
    answer_bytes = 0,
  }
end

local function consume(state, line)
  state.count = state.count + 1
  if state.count > MAX_LINES or #line > MAX_LINE_BYTES or not unique_fields(line) then
    return "invalid"
  end
  local decoded, event = pcall(nvim.json.decode, line)
  if not decoded or type(event) ~= "table" or event.session_id ~= state.subject_id then
    return "invalid"
  end
  local timestamp = Validation.timestamp_key(event.timestamp)
  if timestamp == nil or (state.previous ~= nil and timestamp < state.previous) then
    return "invalid"
  end
  state.previous = timestamp
  if event.kind ~= "frame" then
    return nil
  end
  local payload = event.payload
  if type(payload) ~= "table" or payload.jsonrpc ~= "2.0" then
    return "invalid"
  end
  if event.direction == "client_to_agent" and payload.method == "session/prompt" then
    if state.request_id ~= nil then
      return "ambiguous"
    end
    if not valid_id(payload.id) or type(payload.params) ~= "table" or payload.params.sessionId ~= state.subject_id then
      return "invalid"
    end
    state.request_id = payload.id
  elseif state.request_id ~= nil and event.direction == "agent_to_client" and payload.method == "session/update" then
    local params = payload.params
    if type(params) ~= "table" or params.sessionId ~= state.subject_id or type(params.update) ~= "table" then
      return "invalid"
    end
    local update = params.update
    if content_updates[update.sessionUpdate] then
      if state.completed then
        return "ambiguous"
      end
      state.last_content_is_answer = update.sessionUpdate == "agent_message_chunk"
      if not state.last_content_is_answer then
        state.current_message, state.parts, state.answer_bytes = nil, {}, 0
      end
    end
    if update.sessionUpdate == "agent_message_chunk" then
      local id, content = update.messageId, update.content
      if
        type(id) ~= "string"
        or not valid_id(id)
        or type(content) ~= "table"
        or content.type ~= "text"
        or type(content.text) ~= "string"
        or content.text:find("%z")
      then
        return "invalid"
      end
      if id ~= state.current_message then
        if state.message_ids[id] then
          return "ambiguous"
        end
        state.message_ids[id], state.current_message, state.parts, state.answer_bytes = true, id, {}, 0
      end
      state.answer_bytes = state.answer_bytes + #content.text
      if state.answer_bytes > MAX_ANSWER_BYTES then
        return "invalid"
      end
      state.parts[#state.parts + 1] = content.text
    end
  elseif
    state.request_id ~= nil
    and event.direction == "agent_to_client"
    and payload.method == nil
    and payload.id == state.request_id
  then
    if state.completed then
      return "ambiguous"
    end
    if
      type(payload.result) ~= "table"
      or payload.result.stopReason ~= "end_turn"
      or not state.last_content_is_answer
    then
      return "incomplete"
    end
    if event.timestamp:sub(1, 19) ~= state.creation_second then
      return "unmatched"
    end
    state.completed = true
  end
  return nil
end

---Extract the exact final text for a turn-ready item from a complete proxy log.
---
---Only a single-prompt log with a matching first-turn key, completed response and
---creation second is accepted. Multi-turn or uncertain logs remain unavailable.
---Processing is scheduled in bounded batches; cancellation suppresses delivery.
---@param bytes string Complete newline-terminated proxy Session log.
---@param agent string Configured Agent name.
---@param item table Exact turn-ready Attention item, copied before scheduling.
---@param callback fun(text: string?, error_code: string?) Called on the main loop unless cancelled.
---@return fun()? cancel Suppress a pending callback.
---@return string? error_code `invalid` if the callback is not a function.
function M.extract(bytes, agent, item, callback)
  if type(callback) ~= "function" then
    return nil, "invalid"
  end
  local candidate = copy_item(item)
  local cancelled, finished, state = false, false, nil
  local function finish(text, err)
    if not cancelled and not finished then
      finished = true
      callback(text, err)
    end
  end
  local function next_batch()
    if cancelled or finished then
      return
    end
    if state == nil then
      local err
      state, err = initial(bytes, agent, candidate)
      if state == nil then
        finish(nil, err)
        return
      end
    end
    local lines, read_bytes = 0, 0
    while state.cursor <= #bytes and lines < BATCH_LINES and read_bytes < BATCH_BYTES do
      local newline = bytes:find("\n", state.cursor, true)
      if newline == nil then
        finish(nil, "invalid")
        return
      end
      local line = bytes:sub(state.cursor, newline - 1)
      read_bytes, lines, state.cursor = read_bytes + #line + 1, lines + 1, newline + 1
      local err = consume(state, line)
      if err ~= nil then
        finish(nil, err)
        return
      end
    end
    if state.cursor <= #bytes then
      nvim.schedule(next_batch)
    elseif state.request_id == nil or not state.completed or #state.parts == 0 or state.answer_bytes == 0 then
      finish(nil, "incomplete")
    else
      finish(table.concat(state.parts), nil)
    end
  end
  nvim.schedule(next_batch)
  return function()
    cancelled = true
  end, nil
end

local function same_directory(a, b)
  return a and b and a.type == "directory" and b.type == "directory" and a.dev == b.dev and a.ino == b.ino
end

---Read and extract one matching proxy Session log under a trusted root.
---Session directories and log files must be real, unchanged filesystem entries.
---@param root string Absolute proxy `sessions` directory.
---@param agent string Configured Agent name.
---@param item table Exact turn-ready Attention item, copied before I/O.
---@param callback fun(text: string?, error_code: string?, digest: string?) Called on the main loop unless cancelled.
---@return fun()? cancel Suppress a pending callback while still closing opened files.
---@return string? error_code `invalid` if the callback is not a function.
function M.read_session(root, agent, item, callback)
  if type(callback) ~= "function" then
    return nil, "invalid"
  end
  local cancelled, finished, cancel_extract = false, false, nil
  local candidate = copy_item(item)
  local function finish(text, err, digest)
    if not cancelled and not finished then
      finished = true
      callback(text, err, digest)
    end
  end
  local function directory(path, next_step)
    local started, request = pcall(
      nvim.uv.fs_lstat,
      path,
      nvim.schedule_wrap(function(err, stat)
        if cancelled or finished then
          return
        end
        if err or stat == nil then
          finish(nil, "unreadable")
        elseif stat.type ~= "directory" then
          finish(nil, "unsupported")
        else
          next_step(stat)
        end
      end)
    )
    if not started or request == nil then
      nvim.schedule(function()
        finish(nil, "unreadable")
      end)
    end
  end
  local function start()
    if cancelled then
      return
    end
    if
      type(root) ~= "string"
      or root == ""
      or root:find("%z")
      or nvim.fs.abspath(root) ~= nvim.fs.normalize(root)
      or candidate == nil
      or candidate.subject_kind ~= "session"
      or candidate.kind ~= "turn_ready"
      or not canonical_uuid(candidate.subject_id)
      or type(agent) ~= "string"
      or agent == ""
    then
      finish(nil, "invalid")
      return
    end
    if candidate.source_operation_id ~= Key.legacy_turn(agent, candidate.subject_id, 1) then
      finish(nil, "unmatched")
      return
    end
    local session_dir = nvim.fs.joinpath(root, candidate.subject_id)
    local path = nvim.fs.joinpath(session_dir, "log.jsonl")
    directory(root, function(root_before)
      directory(session_dir, function(session_before)
        RegularFile.read(path, MAX_FILE_BYTES, function(bytes, status)
          if cancelled or finished then
            return
          end
          if bytes == nil then
            finish(nil, status)
            return
          end
          directory(session_dir, function(session_after)
            directory(root, function(root_after)
              if not same_directory(root_before, root_after) or not same_directory(session_before, session_after) then
                finish(nil, "changed")
                return
              end
              local digest = nvim.fn.sha256(bytes)
              cancel_extract = M.extract(bytes, agent, candidate, function(text, extract_error)
                finish(text, extract_error, text ~= nil and digest or nil)
              end)
            end)
          end)
        end)
      end)
    end)
  end
  nvim.schedule(start)
  return function()
    cancelled = true
    if cancel_extract ~= nil then
      cancel_extract()
    end
  end, nil
end

return M
