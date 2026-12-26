local M = {}
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim

---@class louiselm.session.Cursors
---@field removed_tools table<string, boolean> Ignore late updates for cut tools.
---@field prior table<integer, table> Last entity before each prompt, restored on a cut.
---@field positions table<integer, string> Eligible prompt entry to opaque cursor ID.
---@field seen table<string, table|boolean> Never rebind an old ID to a new prompt.
---@field last? table Last addressable ACP entity
---@field live? table Anchor immediately before an unanswered live prompt
---@field incomplete? integer Most recent replay prompt with non-text or missing content.
---@field replay? string Current replayed user message
---@field next_user? table Cursor announced just before its replayed message

local function valid(value)
  return type(value) == "string" and value:find("%S") and not value:find("%c")
end

local function object(value)
  return type(value) == "table" and not nvim.islist(value)
end

local function entity(kind, id)
  if valid(id) then
    return { kind = kind, id = id }
  end
end

---Track entity boundaries in transcript order, without deriving meaning from cursor IDs.
---@param session louiselm.session.Session Owner after transcript ingestion
---@param event louiselm.session.Event
function M.observe(session, event)
  local c = session.cursors
  local kind, data = event.type, event.data
  local index = #session.transcript.entries
  if kind == "prompt_dispatched" then
    c.prior[index] = c.last
    c.live, c.last, c.replay = c.last, nil, nil
  elseif kind == "user_chunk" then
    local id = data.messageId
    if c.replay ~= id then
      c.prior[index] = c.last
    end
    c.replay = valid(id) and id or nil
    c.last = entity("user_message", id)
    local entry = session.transcript.entries[index]
    if
      not c.replay
      or not entry
      or entry.kind ~= "user"
      or type(data.content) ~= "table"
      or data.content.type ~= "text"
      or type(data.content.text) ~= "string"
    then
      if entry and entry.kind == "user" then
        c.incomplete, c.positions[index] = index, nil
      end
    elseif c.next_user and c.next_user.id == c.replay and index > 1 and c.incomplete ~= index then
      c.positions[index] = c.next_user.cursor
    end
    c.next_user = nil
  elseif kind == "chunk" or kind == "thought_chunk" then
    c.last = entity(kind == "chunk" and "agent_message" or "agent_thought", data.messageId)
    c.live, c.replay, c.next_user = nil, nil, nil
  elseif kind == "tool_call_started" or kind == "tool_call_finished" then
    if data.sessionUpdate == "tool_call" then
      c.last = entity("tool_call", data.toolCallId)
      c.live, c.replay, c.next_user = nil, nil, nil
    end
  elseif kind == "compaction_updated" then
    c.last = entity("compaction", data.id)
    c.positions, c.live, c.replay, c.next_user = {}, nil, nil, nil
  elseif kind == "state_changed" and data.status == "ready" then
    c.live, c.replay, c.next_user = nil, nil, nil
  end
end

---Accept only an explicit rewind grant at the current prompt boundary.
---@param session louiselm.session.Session Already matched by ACP Session ID
---@param update table ACP cursor_update
function M.update(session, update)
  local c, id = session.cursors, update.cursorId
  if not valid(id) then
    return
  end
  local a, caps = update.anchor, update.capabilities
  local grant = object(a) and object(caps) and object(caps.rewind)
  local anchor = grant
      and {
        kind = a.type,
        position = a.position,
        message = a.messageId,
        tool = a.toolCallId,
        compaction = a.compactionId,
      }
    or false
  if c.seen[id] ~= nil then
    -- A conflicting announcement or revocation cannot move a previously offered cut.
    if not nvim.deep_equal(c.seen[id], anchor) then
      for index, cursor in pairs(c.positions) do
        if cursor == id then
          c.positions[index] = nil
        end
      end
      if c.next_user and c.next_user.cursor == id then
        c.next_user = nil
      end
    end
    return
  end
  c.seen[id] = anchor
  if not grant then
    return
  end
  local key = a.type == "tool_call" and a.toolCallId or a.type == "compaction" and a.compactionId or a.messageId
  if
    not valid(key)
    or (a.messageId and a.type ~= "user_message" and a.type ~= "agent_message" and a.type ~= "agent_thought")
    or (a.toolCallId and a.type ~= "tool_call")
    or (a.compactionId and a.type ~= "compaction")
  then
    return
  end
  local entries = session.transcript.entries
  local index = #entries
  if session.state.status == "starting" and a.position == "before" and a.type == "user_message" then
    if c.replay == key and index > 1 and c.incomplete ~= index and entries[index].kind == "user" then
      c.positions[index] = id
    else
      c.next_user = { id = key, cursor = id }
    end
  elseif
    a.position == "after"
    and c.live
    and c.live.kind == a.type
    and c.live.id == key
    and index > 1
    and entries[index].kind == "user"
  then
    c.positions[index] = id
  end
end

---Return a fresh list, empty while work is pending or the queue is uncertain.
---@param session louiselm.session.Session
---@return louiselm.session.EditablePrompt[]
function M.prompts(session)
  local queue = session:queue_inspect()
  if
    session.rewind_pending
    or session.state.status ~= "ready"
    or session.disposal_callbacks
    or #session.interactions > 0
    or session.permission_active
    or queue.active
    or queue.pending
    or queue.uncertain
    or queue.uncertain_proposal
    or queue.replacement
    or #queue.entries > 0
  then
    return {}
  end
  local prompts, turn = {}, 0
  for index, entry in ipairs(session.transcript.entries) do
    if entry.kind == "user" then
      turn = turn + 1
      local id = session.cursors.positions[index]
      if id and entry.text and entry.text:find("%S") then
        prompts[#prompts + 1] = {
          subject = session.option_observer_id,
          revision = session.history.revision,
          index = index,
          turn = turn,
          cursor_id = id,
          text = entry.text,
        }
      end
    end
  end
  for _, prompt in ipairs(prompts) do
    prompt.total = turn
  end
  return prompts
end

---Apply only an outstanding matching cut. Retire the removed entities and their indexes.
---@param session louiselm.session.Session
---@param id unknown ACP cursorId
---@return louiselm.session.EditablePrompt? cut Nil for unsolicited, late or contradictory updates.
function M.cut(session, id)
  local pending = session.rewind_pending
  if not pending or pending.cut or pending.choice.cursor_id ~= id then
    return
  end
  local choice = pending.choice
  local c, transcript = session.cursors, session.transcript
  if c.positions[choice.index] ~= id then
    return
  end
  pending.cut = true
  local removed = {}
  c.last = c.prior[choice.index]
  c.incomplete = nil
  for index = #transcript.entries, choice.index, -1 do
    local entry = transcript.entries[index]
    removed[entry] = true
    if entry.kind == "tool_call" and entry.id then
      transcript.open_tool_calls[entry.id], transcript.finished_tool_calls[entry.id] = nil, nil
      c.removed_tools[entry.id] = true
    end
    transcript.entries[index], c.positions[index], c.prior[index] = nil, nil, nil
  end
  for turn, entry in pairs(transcript.dispatched) do
    if removed[entry] then
      transcript.dispatched[turn] = nil
    end
  end
  transcript.break_text = true
  c.live, c.next_user, c.replay = nil, nil, nil
  session.transcript_turn = choice.turn - 1
  session.state.unread_turn_id, session.state.unread_answer_index = nil, nil
  session.state.activity = nil
  return choice
end

return M
