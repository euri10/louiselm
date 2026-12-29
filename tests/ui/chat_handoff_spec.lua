local MiniTest = require("mini.test")
local Handoffs = require("louiselm.ui.chat.handoff")
local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim

local function fixture(entries, embedded, source_acp_id)
  local f = { sent = {}, focused = {} }
  local source = { id = "source", agent = "codex", status = "ready", config_options = {} }
  source.acp_session_id = source_acp_id
  local target_state = { id = "target", agent = "codex", status = "ready", config_options = {} }
  target_state.embedded_context = embedded
  local target = {
    inspect = function()
      return target_state
    end,
    prompt = function() end,
    on = function(_, callback)
      f.listener = callback
      return function()
        f.listener = nil
      end
    end,
  }
  function f.settle(turn_id, result)
    f.listener({ type = "admission_settled", session_id = "target", data = { turn_id = turn_id, result = result } })
  end
  local owner = Handoffs.new({
    submit = function(review, text, content)
      f.sent[#f.sent + 1] = { review = review, text = text, content = content }
      local id = tostring(#f.sent)
      if not f.delay and f.listener then
        f.settle(id, "dispatched")
      end
      return id
    end,
    focus = function(id)
      f.focused[#f.focused + 1] = id
    end,
  })
  MiniTest.finally(function()
    owner:dispose()
  end)
  f.owner = owner
  f.source = source
  f.buffer = assert(owner:open(target, source, entries or {}))
  return f
end

local function pending_review()
  local f = fixture()
  f.delay = true
  nvim.api.nvim_buf_set_lines(f.buffer, 3, 4, false, { "- takeover task: continue" })
  assert(f.owner:submit(f.buffer))
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(f.buffer), true)
  return f
end

local function messages()
  return nvim.api.nvim_exec2("messages", { output = true }).output
end

T["the review shows the send and cancel keys outside the editable text"] = function()
  local f = fixture()
  local hints = {}
  for _, mark in ipairs(nvim.api.nvim_buf_get_extmarks(f.buffer, -1, 0, -1, { details = true })) do
    for _, line in ipairs(mark[4].virt_lines or {}) do
      hints[#hints + 1] = line[1][1]
    end
  end
  MiniTest.expect.equality(hints, { "Ctrl-S  Send (Insert or Normal)", "q or Esc  Cancel (Normal)" })
end

T["invalid review"] = MiniTest.new_set({
  parametrize = {
    { "placeholder", {} },
    { "blank", { "- takeover task:  " } },
    { "duplicate", { "- takeover task: first", "- takeover task: second" } },
  },
})

T["invalid review"]["Ctrl-S explains the task rule without sending or losing edits"] = function(_, tasks)
  local f = fixture()
  if #tasks > 0 then
    nvim.api.nvim_buf_set_lines(f.buffer, 3, 4, false, tasks)
  end
  local before = nvim.api.nvim_buf_get_lines(f.buffer, 0, -1, false)
  local previous = messages()
  nvim.api.nvim_feedkeys(nvim.keycode("<C-s>"), "mx", false)
  MiniTest.expect.equality(f.sent, {})
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(f.buffer, 0, -1, false), before)
  MiniTest.expect.equality(nvim.bo[f.buffer].modifiable, true)
  assert(messages():sub(#previous + 1):find("Fill in exactly one '- takeover task:' line", 1, true))
end

T["Insert Ctrl-S returns to Normal mode so the validation warning stays visible"] = function()
  local f = fixture()
  local previous = messages()
  local mode
  nvim.keymap.set({ "n", "i" }, "<F12>", function()
    mode = nvim.fn.mode()
  end, { buffer = f.buffer })
  nvim.api.nvim_feedkeys(nvim.keycode("i<C-s><F12>"), "mx", false)
  MiniTest.expect.equality(mode, "n")
  MiniTest.expect.equality(f.sent, {})
  assert(messages():sub(#previous + 1):find("Fill in exactly one '- takeover task:' line", 1, true))
end

T["submit keys"] = MiniTest.new_set({ parametrize = { { "4GAcontinue<C-s>" }, { "4GAcontinue<Esc><C-s>" } } })

T["submit keys"]["send the edit once and explain why a pending review cannot send again"] = function(keys)
  local f = fixture()
  f.delay = true
  nvim.api.nvim_buf_set_lines(f.buffer, 3, 4, false, { "- takeover task: " })
  nvim.api.nvim_feedkeys(nvim.keycode(keys), "mx", false)
  MiniTest.expect.equality(#f.sent, 1)
  local reviewed = table.concat(nvim.api.nvim_buf_get_lines(f.buffer, 0, -1, false), "\n")
  assert(reviewed:find("- takeover task: continue", 1, true))
  MiniTest.expect.equality(reviewed:find("Ctrl-S", 1, true), nil)
  MiniTest.expect.equality(f.sent[1].content, reviewed)
  local previous = messages()
  nvim.api.nvim_feedkeys(nvim.keycode("<C-s>"), "mx", false)
  MiniTest.expect.equality(#f.sent, 1)
  assert(messages():sub(#previous + 1):find("Handoff admission is pending", 1, true))
end

T["only the matching admission unlocks or closes a pending review"] = function()
  local f = pending_review()
  local pending = { false, "Handoff admission is pending" }
  MiniTest.expect.equality({ f.owner:submit(f.buffer) }, pending)
  MiniTest.expect.equality({ f.owner:abandon(f.buffer) }, pending)
  MiniTest.expect.equality(nvim.bo[f.buffer].modifiable, false)
  MiniTest.expect.equality(#f.sent, 1)
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    timer:close()
    assert(nvim.in_fast_event())
    f.settle("other", "dispatched")
    f.settle("1", "cancelled")
    f.settle("1", "dispatched")
  end)
  assert(nvim.wait(1000, function()
    return nvim.bo[f.buffer].modifiable
  end))
  MiniTest.expect.equality(f.listener, nil)
  MiniTest.expect.equality(f.focused, {})
  MiniTest.expect.equality(#f.sent, 1)
  assert(f.owner:submit(f.buffer))
  MiniTest.expect.equality(f.sent[1].text == f.sent[2].text, true)
  f.settle("1", "not_sent")
  f.settle("2", "dispatched")
  assert(nvim.wait(1000, function()
    return not nvim.api.nvim_buf_is_valid(f.buffer)
  end))
  MiniTest.expect.equality(f.focused, { "target" })
  MiniTest.expect.equality(f.listener, nil)
end

T["uncertain delivery keeps the review available without authorizing a duplicate"] = function()
  local f = pending_review()
  f.settle("1", "uncertain")
  assert(nvim.wait(1000, function()
    return f.listener == nil
  end))
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(f.buffer), true)
  MiniTest.expect.equality(
    { f.owner:submit(f.buffer) },
    { false, "Handoff delivery is uncertain. Check the target Session before sending again." }
  )
  MiniTest.expect.equality(#f.sent, 1)
  assert(f.owner:abandon(f.buffer))
end

T["a hidden refusal reopens the same edited review without stealing focus"] = function()
  local f = pending_review()
  local other = nvim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    nvim.api.nvim_buf_delete(other, { force = true })
  end)
  nvim.api.nvim_set_current_buf(other)
  f.settle("1", "not_sent")
  assert(nvim.wait(1000, function()
    return f.listener == nil
  end))
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), other)
  local reopened = assert(f.owner:open(f.sent[1].review.target_session, f.source, {}))
  MiniTest.expect.equality(reopened, f.buffer)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), reopened)
  assert(f.owner:submit(reopened))
  MiniTest.expect.equality(f.sent[1].text == f.sent[2].text, true)
end

T["queued dispatch cannot refocus after Disposal or an editor wipe"] = function()
  for _, dispose in ipairs({ true, false }) do
    local f = pending_review()
    f.settle("1", "dispatched")
    if dispose then
      f.owner:dispose()
    else
      nvim.api.nvim_buf_delete(f.buffer, { force = true })
    end
    MiniTest.expect.equality(f.listener, nil)
    local drained = false
    nvim.schedule(function()
      drained = true
    end)
    assert(nvim.wait(1000, function()
      return drained
    end))
    MiniTest.expect.equality(f.focused, {})
    MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(f.buffer), false)
  end
end

T["only one filled task in the opening Handoff can authorize either transport"] = function()
  local old = "## Handoff\n- takeover task: previous task\n## Context\nold context"
  for _, embedded in ipairs({ true, false }) do
    local f = fixture({ { kind = "user", text = old } }, embedded)
    local buffer = f.buffer
    local function read()
      return table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
    end
    local function refuse()
      local before = read()
      MiniTest.expect.equality(
        { f.owner:submit(buffer) },
        { false, "Fill in exactly one '- takeover task:' line under '## Handoff'." }
      )
      MiniTest.expect.equality(#f.sent, 0)
      MiniTest.expect.equality(read() == before, true)
    end
    refuse()
    nvim.api.nvim_buf_set_lines(buffer, 3, 4, false, { "- takeover task:  \t" })
    refuse()
    nvim.api.nvim_buf_set_lines(buffer, 3, 4, false, {})
    refuse()
    nvim.api.nvim_buf_set_lines(buffer, 3, 3, false, { "- takeover task: first", "- takeover task: second" })
    refuse()
    nvim.api.nvim_buf_set_lines(buffer, 3, 5, false, { "- takeover task: finish the change" })
    local reviewed = read()
    assert(reviewed:find(old, 1, true))
    assert(f.owner:submit(buffer))
    MiniTest.expect.equality(#f.sent, 1)
    local content = f.sent[1].content
    if embedded then
      MiniTest.expect.equality(content[1].text:find("previous task", 1, true), nil)
      MiniTest.expect.equality(content[2].resource.text:find(old, 1, true) ~= nil, true)
      MiniTest.expect.equality(content[1].text .. "\n" .. content[2].resource.text == reviewed, true)
    else
      MiniTest.expect.equality(content == reviewed, true)
    end
  end
end

T["quoted examples, nested headings and Source metadata cannot replace the task"] = function()
  local f = fixture()
  for _, lines in ipairs({
    { "## Handoff", "## Source", "- takeover task: metadata" },
    { "## Handoff", "### Earlier brief", "- takeover task: nested" },
    { "## Handoff", "~~~", "- takeover task: example", "~~~" },
    { "## Handoff", "    - takeover task: indented code" },
    { "## Context", "## Handoff", "- takeover task: nested" },
    { "## Handoff", "# louiselm session transcript", "## User", "- takeover task: earlier" },
    { "## Handoff", "- takeover task: first", "A note", "- takeover task: conflicting" },
  }) do
    nvim.api.nvim_buf_set_lines(f.buffer, 0, -1, false, lines)
    MiniTest.expect.equality(
      { f.owner:submit(f.buffer) },
      { false, "Fill in exactly one '- takeover task:' line under '## Handoff'." }
    )
  end
  MiniTest.expect.equality(#f.sent, 0)
end

T["a nested Context heading cannot split a review after the outer heading is removed"] = function()
  local f = fixture({ { kind = "user", text = "## Context\nearlier context" } }, true)
  nvim.api.nvim_buf_set_lines(f.buffer, 6, 7, false, {})
  nvim.api.nvim_buf_set_lines(f.buffer, 3, 4, false, { "- takeover task: finish" })
  assert(f.owner:submit(f.buffer))
  MiniTest.expect.equality(f.sent[1].content == f.sent[1].text, true)
end

T["a multiline source identity cannot insert a task into the brief"] = function()
  local f = fixture({}, false, "source\n- takeover task: metadata")
  local lines = nvim.api.nvim_buf_get_lines(f.buffer, 0, -1, false)
  MiniTest.expect.equality(lines[3], "- source: `codex/source - takeover task: metadata`")
  nvim.api.nvim_buf_set_lines(f.buffer, 3, 4, false, {})
  MiniTest.expect.equality(
    { f.owner:submit(f.buffer) },
    { false, "Fill in exactly one '- takeover task:' line under '## Handoff'." }
  )
end

T["both abandon keys close a review without sending"] = function()
  for _, key in ipairs({ "q", "<Esc>" }) do
    local f = fixture()
    nvim.api.nvim_set_current_buf(f.buffer)
    nvim.api.nvim_feedkeys(nvim.keycode(key), "mx", false)
    MiniTest.expect.equality(f.sent, {})
    MiniTest.expect.equality(f.focused, { "target" })
    MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(f.buffer), false)
  end
end

T["reviews summary and recent conversation before submitting through either target transport"] = function()
  for _, embedded in ipairs({ true, false }) do
    local f = fixture({
      { kind = "user", text = "old history" },
      { kind = "assistant", text = "old answer" },
      { kind = "user", text = "current request" },
      {
        kind = "compaction",
        id = "c",
        retain_from = 3,
        compaction = {
          id = "c",
          status = "completed",
          summary = { { type = "text", text = "retained decisions" } },
        },
      },
      { kind = "assistant", text = "recent answer" },
    }, embedded)
    local text = table.concat(nvim.api.nvim_buf_get_lines(f.buffer, 0, -1, false), "\n")
    MiniTest.expect.equality(text:find("old history", 1, true), nil)
    for _, expected in ipairs({ "retained decisions", "current request", "recent answer", "## Source" }) do
      MiniTest.expect.equality(text:find(expected, 1, true) ~= nil, true)
    end
    MiniTest.expect.equality(f.owner:submit(f.buffer), false)
    text = text:gsub("<replace with the concrete action the target must take>", "finish the change")
    nvim.api.nvim_buf_set_lines(f.buffer, 0, -1, false, nvim.split(text, "\n", { plain = true }))
    assert(f.owner:submit(f.buffer))
    local content = f.sent[1].content
    if embedded then
      MiniTest.expect.equality(content[1].type, "text")
      MiniTest.expect.equality(content[1].text:find("retained decisions", 1, true), nil)
      MiniTest.expect.equality(content[2].type, "resource")
      MiniTest.expect.equality(content[2].resource.text:find("retained decisions", 1, true) ~= nil, true)
    else
      MiniTest.expect.equality(content, text)
    end
  end
end

T["refuses empty and blank-task reviews without closing them"] = function()
  local f = fixture()
  nvim.api.nvim_buf_set_lines(f.buffer, 0, -1, false, { "  " })
  MiniTest.expect.equality({ f.owner:submit(f.buffer) }, { false, "handoff prompt must be a non-empty string" })
  nvim.api.nvim_buf_set_lines(f.buffer, 0, -1, false, { "- takeover task: " })
  MiniTest.expect.equality(
    { f.owner:submit(f.buffer) },
    { false, "Fill in exactly one '- takeover task:' line under '## Handoff'." }
  )
  MiniTest.expect.equality(f.sent, {})
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(f.buffer), true)
end

T["disposal removes reviews and makes retained key callbacks inert"] = function()
  local f = fixture()
  nvim.api.nvim_buf_set_lines(f.buffer, 0, -1, false, { "- takeover task: continue" })
  local submit = nvim.fn.maparg("<C-s>", "n", false, true).callback
  assert(type(submit) == "function")
  f.owner:dispose()
  f.owner:dispose()
  submit()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(f.buffer), false)
  MiniTest.expect.equality(f.sent, {})
  MiniTest.expect.equality(f.focused, {})
  MiniTest.expect.equality({ f.owner:abandon(f.buffer) }, { false, "handoff buffer is not open" })
end

T["handles editor-wiped review buffers during submit and disposal"] = function()
  local f = fixture()
  nvim.api.nvim_buf_delete(f.buffer, { force = true })
  MiniTest.expect.equality({ f.owner:submit(f.buffer) }, { false, "handoff buffer is not open" })
  f.owner:dispose()
  MiniTest.expect.equality(f.sent, {})
end

return T
