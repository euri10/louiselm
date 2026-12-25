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

T["a stopped background turn stays red across idle, another wake and focus until retry"] = function()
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
    assert(api:dispose())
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
  local failure = assert(state.session_failure, "idle discarded the rejection: " .. bar())
  MiniTest.expect.equality(errors, 1)
  MiniTest.expect.equality(failure.category, "limit")
  local reason = "Usage limit reached, resets " .. os.date("%H:%M", failure.resets_at)
  await(function()
    return bar():find("LouiselmStatusError#✗ " .. state.name .. " · " .. reason, 1, true) ~= nil
  end)
  local _, chunks = Status.session_labels({ state }, { true })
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

return T
