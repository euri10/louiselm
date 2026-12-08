local MiniTest = require("mini.test")

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

-- Sanitized event order and field shapes from
-- ~/.local/state/acp-llm-adapter/proxy/sessions/01a244e5-1f30-7362-bb5e-108068da21bd/log.jsonl.
local session_id = "11111111-2222-4333-8444-555555555555"
local item = {
  subject_kind = "session",
  subject_id = session_id,
  kind = "turn_ready",
  source_operation_id = "8ffc0e0c-2d0b-41c2-acc5-3adb34f2efce",
  created_at_ms = 1796453601000,
}

local function frame(timestamp, direction, payload)
  return {
    timestamp = timestamp,
    session_id = session_id,
    kind = "frame",
    direction = direction,
    payload = payload,
  }
end

local function message(message_id, text, timestamp)
  return frame(timestamp or "2026-12-05T06:53:20.900Z", "agent_to_client", {
    jsonrpc = "2.0",
    method = "session/update",
    params = {
      sessionId = session_id,
      update = {
        sessionUpdate = "agent_message_chunk",
        messageId = message_id,
        content = { type = "text", text = text },
      },
    },
  })
end

local function events()
  return {
    frame("2026-12-05T06:53:20.000Z", "client_to_agent", {
      jsonrpc = "2.0",
      id = 4,
      method = "session/prompt",
      params = { sessionId = session_id, prompt = { { type = "text", text = "private prompt" } } },
    }),
    message("progress", "earlier progress", "2026-12-05T06:53:20.100Z"),
    frame("2026-12-05T06:53:20.500Z", "agent_to_client", {
      jsonrpc = "2.0",
      method = "session/update",
      params = { sessionId = session_id, update = { sessionUpdate = "tool_call", title = "private tool data" } },
    }),
    message("final", "Final "),
    message("final", "answer."),
    frame("2026-12-05T06:53:21.500Z", "agent_to_client", {
      jsonrpc = "2.0",
      id = 4,
      result = { stopReason = "end_turn" },
    }),
  }
end

local function encode(records)
  local lines = {}
  for _, record in ipairs(records) do
    lines[#lines + 1] = nvim.json.encode(record)
  end
  return table.concat(lines, "\n") .. "\n"
end

local function extract(records, candidate)
  local ok, history = pcall(require, "louiselm.workflow.attention_history")
  assert(ok, "recorded Attention result reader is unavailable: " .. tostring(history))
  local called, text, failure = false, nil, nil
  local cancel, start_error = history.extract(encode(records), "codex", candidate or item, function(value, err)
    called, text, failure = true, value, err
  end)
  assert(type(cancel) == "function", start_error)
  MiniTest.expect.equality(called, false)
  assert(nvim.wait(1000, function()
    return called
  end))
  return text, failure
end

T["shows only the matching completed answer without resuming the Session"] = function()
  local text, err = extract(events())
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(text, "Final answer.")
end

T["refuses changed, incomplete, or ambiguous recorded turns"] = function()
  local changed = nvim.deepcopy(item)
  changed.created_at_ms = changed.created_at_ms + 1000
  local text, err = extract(events(), changed)
  MiniTest.expect.equality(text, nil)
  MiniTest.expect.equality(err, "unmatched")

  local incomplete = events()
  table.remove(incomplete)
  text, err = extract(incomplete)
  MiniTest.expect.equality(text, nil)
  MiniTest.expect.equality(err, "incomplete")

  local ambiguous = events()
  ambiguous[#ambiguous + 1] = nvim.deepcopy(ambiguous[1])
  ambiguous[#ambiguous].timestamp = "2026-12-05T06:53:22.000Z"
  text, err = extract(ambiguous)
  MiniTest.expect.equality(text, nil)
  MiniTest.expect.equality(err, "ambiguous")

  local other_session = events()
  other_session[4].payload.params.sessionId = "other"
  text, err = extract(other_session)
  MiniTest.expect.equality(text, nil)
  MiniTest.expect.equality(err, "invalid")

  local not_final = events()
  local later_tool = nvim.deepcopy(not_final[3])
  later_tool.timestamp = "2026-12-05T06:53:21.100Z"
  table.insert(not_final, #not_final, later_tool)
  text, err = extract(not_final)
  MiniTest.expect.equality(text, nil)
  MiniTest.expect.equality(err, "incomplete")

  local reused_message = events()
  reused_message[2].payload.params.update.messageId = "final"
  text, err = extract(reused_message)
  MiniTest.expect.equality(text, nil)
  MiniTest.expect.equality(err, "ambiguous")
end

T["refuses duplicate JSON fields in recorded output"] = function()
  local bytes = encode(events())
  for _, duplicate in ipairs({ '"messageId":"final"', '"message\\u0049d":"final"' }) do
    local changed, replacements = bytes:gsub('"messageId":"final"', '"messageId":"final",' .. duplicate, 1)
    assert(replacements == 1)
    local called, text = false, nil
    assert(require("louiselm.workflow.attention_history").extract(changed, "codex", item, function(value)
      called, text = true, value
    end))
    assert(nvim.wait(1000, function()
      return called
    end))
    MiniTest.expect.equality(text, nil)
  end
end

T["cancellation suppresses a queued result"] = function()
  local history = require("louiselm.workflow.attention_history")
  local called = false
  local cancel = assert(history.extract(encode(events()), "codex", item, function()
    called = true
  end))
  cancel()
  nvim.wait(20)
  MiniTest.expect.equality(called, false)
end

T["reads a matching private log without following a Session directory link"] = function()
  local history = require("louiselm.workflow.attention_history")
  local root = nvim.fn.tempname()
  local directory = nvim.fs.joinpath(root, session_id)
  assert(nvim.fn.mkdir(directory, "p", 448) == 1)
  MiniTest.finally(function()
    nvim.fn.delete(root, "rf")
  end)
  local path = nvim.fs.joinpath(directory, "log.jsonl")
  local fd = assert(nvim.uv.fs_open(path, "w", 384))
  assert(nvim.uv.fs_write(fd, encode(events()), 0))
  assert(nvim.uv.fs_close(fd))

  local called, text, failure = false, nil, nil
  local cancel = assert(history.read_session(root, "codex", item, function(value, err)
    MiniTest.expect.equality(nvim.in_fast_event(), false)
    called, text, failure = true, value, err
  end))
  MiniTest.expect.equality(called, false)
  assert(nvim.wait(1000, function()
    return called
  end))
  MiniTest.expect.equality({ text, failure }, { "Final answer." })
  cancel()

  local linked_root = nvim.fn.tempname()
  assert(nvim.fn.mkdir(linked_root, "p", 448) == 1)
  MiniTest.finally(function()
    nvim.fn.delete(linked_root, "rf")
  end)
  assert(nvim.uv.fs_symlink(directory, nvim.fs.joinpath(linked_root, session_id)))
  called, text, failure = false, nil, nil
  assert(history.read_session(linked_root, "codex", item, function(value, err)
    called, text, failure = true, value, err
  end))
  assert(nvim.wait(1000, function()
    return called
  end))
  MiniTest.expect.equality(text, nil)
  MiniTest.expect.equality(failure, "unsupported")
end

return T
