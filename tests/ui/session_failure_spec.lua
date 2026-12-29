local MiniTest = require("mini.test")
local Session = require("louiselm.session")
local Chat = require("louiselm.ui.chat")
local Status = require("louiselm.ui.chat.status")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function await(predicate)
  assert(nvim.wait(6000, predicate, 10), "mock ACP did not settle")
end

local function fixture()
  local dir = nvim.fn.tempname()
  assert(nvim.fn.mkdir(dir, "p") == 1)
  local api = assert(Session.new({
    mock = {
      provider = "test",
      env = { LOUISELM_SYNTHETIC_COUNTS = dir },
      command = "python3",
      args = { nvim.fn.getcwd() .. "/tests/fixtures/session_progress_agent.py" },
    },
  }, nil, { usage_directory = dir .. "/usage" }))
  local chat = assert(Chat.new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
    local disposed, disposal_error
    assert(api:dispose(function(ok, err)
      disposed, disposal_error = ok, err
    end))
    await(function()
      return disposed ~= nil
    end)
    assert(disposed, disposal_error)
    local flushed
    api:flush_recording(function(err)
      assert(not err)
      flushed = true
    end)
    await(function()
      return flushed
    end)
    nvim.fn.delete(dir, "rf")
  end)
  local current = assert(api:create_session("mock", { cwd = dir }))
  local other = assert(api:create_session("mock", { cwd = dir }))
  return api, chat, current, other, dir
end

T["a late view restores an unread answer and only its actual display clears all views"] = function()
  local api, chat, current, other = fixture()
  assert(chat:attach(current))
  await(function()
    return current:inspect().status == "ready" and other:inspect().status == "ready"
  end)
  local first = assert(other:prompt("first"))
  await(function()
    return other:inspect().status == "ready"
  end)
  MiniTest.expect.equality(other:inspect().unread_turn_id, first)
  assert(chat:attach(other, { background = true }))
  local id = other:inspect().id
  assert(nvim.tbl_contains(nvim.api.nvim_buf_get_lines(chat:buffer(id), 0, -1, false), "first answer"))
  assert(chat:switch(current:inspect().id))
  assert(nvim.wo.winbar:find("LouiselmStatusWarning#● ", 1, true))
  local second = assert(Chat.new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    second:dispose()
  end)
  assert(second:attach(other))
  MiniTest.expect.equality(other:inspect().unread_turn_id, nil)
  local ready = false
  other:on(function(event)
    if event.type == "turn_done" then
      ready = true
    end
  end)
  assert(other:prompt("focused"))
  await(function()
    return ready
      and other:inspect().unread_turn_id == nil
      and nvim.tbl_contains(nvim.api.nvim_buf_get_lines(second:buffer(), 0, -1, false), "focused answer")
  end)
  second:dispose()
  assert(chat:switch(current:inspect().id))
  local last = assert(other:prompt("latest"))
  await(function()
    return other:inspect().unread_turn_id == last and nvim.wo.winbar:find("LouiselmStatusWarning#● ", 1, true)
  end)
  assert(not other:mark_answer_seen(first))
  MiniTest.expect.equality(other:inspect().unread_turn_id, last)
  nvim.api.nvim_set_current_buf(chat:buffer(id))
  MiniTest.expect.equality(other:inspect().unread_turn_id, nil)
end

T["a stopped background turn stays red across idle, another wake and focus until retry"] = function()
  local _, chat, current, other, dir = fixture()
  assert(chat:attach(current))
  assert(chat:attach(other, { background = true }))
  await(function()
    return current:inspect().status == "ready" and other:inspect().status == "ready"
  end)
  local idle, errors = 0, 0
  other:on(function(event)
    if event.type == "state_changed" and event.data.previous_status == "running" and event.data.status == "ready" then
      idle = idle + 1
    elseif event.type == "error" then
      errors = errors + 1
    end
  end)
  local function bar()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 })
  end
  assert(other:prompt("background limit"))
  await(function()
    return idle == 2
  end)
  local state = other:inspect()
  MiniTest.expect.equality(state.unread_turn_id, nil)
  local failure = assert(state.session_failure, "idle discarded the rejection: " .. bar())
  MiniTest.expect.equality(errors, 1)
  MiniTest.expect.equality(failure.category, "limit")
  local reason = "Usage limit reached, resets " .. os.date("%H:%M", failure.resets_at)
  await(function()
    return bar():find("LouiselmStatusError#✗ " .. state.name .. " · " .. reason, 1, true) ~= nil
  end)
  local _, chunks = Status.session_labels({ state })
  MiniTest.expect.equality(chunks[1][2], { reason, "LouiselmStatusError" })
  assert(chat:switch(state.id))
  local buf = chat:buffer()
  await(function()
    return bar():find("LouiselmStatusError#" .. reason, 1, true) ~= nil
  end)
  local lines = nvim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local row = nvim.fn.index(lines, "Error: " .. reason)
  MiniTest.expect.equality(nvim.fn.count(lines, "Error: " .. reason), 1)
  local marks = nvim.api.nvim_buf_get_extmarks(buf, -1, { row, 0 }, { row, -1 }, { details = true })
  assert(nvim.tbl_contains(marks, function(mark)
    return mark[4].hl_group == "LouiselmStatusError"
  end, { predicate = true }))
  await(function()
    return bar():find("LouiselmStatusError#Usage limit reset, you can continue", 1, true) ~= nil
  end)
  MiniTest.expect.equality(#nvim.fn.readfile(dir .. "/" .. state.acp_session_id), 1)
  assert(other:prompt("retry"))
  await(function()
    return other:inspect().status == "ready" and bar():find("LouiselmStatusReady#Your turn", 1, true) ~= nil
  end)
  MiniTest.expect.equality(other:inspect().session_failure, nil)
end

T["queued limit"] = MiniTest.new_set({ parametrize = { { true }, { false } } })
T["queued limit"]["reset explains Continue until the queue is explicitly resumed"] = function(waiting)
  local _, chat, current, _, dir = fixture()
  assert(chat:attach(current))
  await(function()
    return current:inspect().status == "ready"
  end)
  local requests = dir .. "/" .. current:inspect().acp_session_id
  assert(chat:submit("limit"))
  await(function()
    local queue = current:queue_inspect()
    return queue.paused
      and not queue.pending
      and queue.active == nil
      and nvim.wo.winbar:find("Usage limit reset", 1, true) ~= nil
  end)
  local reset_bar = nvim.wo.winbar
  if waiting then
    assert(chat:submit("next question"))
    await(function()
      local queue = current:queue_inspect()
      return #queue.entries == 1 and not queue.pending
    end)
  end
  local queue = current:queue_inspect()
  assert(queue.paused and not queue.uncertain)
  MiniTest.expect.equality(#nvim.fn.readfile(requests), 1)
  local paused_bar = nvim.wo.winbar
  nvim.api.nvim_feedkeys("1\r", "nt", false)
  assert(chat:manage_queue())
  await(function()
    local now = current:queue_inspect()
    return not now.pending and not now.paused and now.active == nil and #now.entries == 0
  end)
  MiniTest.expect.equality(#nvim.fn.readfile(requests), waiting and 2 or 1)
  if waiting then
    assert(nvim.tbl_contains(nvim.api.nvim_buf_get_lines(chat:buffer(), 0, -1, false), "next question answer"))
  else
    await(function()
      return nvim.wo.winbar:find("Usage limit reset, you can continue", 1, true) ~= nil
    end)
  end
  local instruction = "Usage limit reset · :LouiselmQueue → Continue queue"
  assert(reset_bar:find(instruction, 1, true), reset_bar)
  assert(paused_bar:find(instruction, 1, true), paused_bar)
end

return T
