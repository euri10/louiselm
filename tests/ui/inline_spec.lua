local MiniTest = require("mini.test")
local Inline = require("louiselm.ui.inline")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local function fake_session()
  local listeners = {}
  local session = { state = { id = "inline-1", agent = "claude", status = "ready" }, prompts = {}, disposed = false }

  function session:inspect()
    return self.state
  end

  function session:on(callback)
    listeners[#listeners + 1] = callback
    return function() end
  end

  function session:prompt(prompt)
    self.prompts[#self.prompts + 1] = prompt
    self.state.status = "prompting"
    return #self.prompts
  end

  function session:cancel()
    self.cancelled = true
    self.state.status = "cancelling"
    return true
  end

  function session:dispose()
    self.disposed = true
    return true
  end

  function session:emit(event)
    for _, listener in ipairs(listeners) do
      listener(event)
    end
  end

  return session
end

local function fake_api(session)
  return {
    create_session = function(_, _, options, ready_callback)
      session.state.working_dir = options.cwd or nvim.fn.getcwd()
      if ready_callback ~= nil then
        ready_callback(session)
      end
      return session
    end,
  }
end

local function new_buffer(lines)
  local buffer = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  nvim.api.nvim_set_current_buf(buffer)
  return buffer
end

T["inline"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
        if nvim.api.nvim_buf_is_valid(buffer) and nvim.api.nvim_buf_get_name(buffer) == "" then
          nvim.api.nvim_buf_delete(buffer, { force = true })
        end
      end
    end,
  },
})

T["inline"]["binds the workspace with the selection before waiting for input"] = function()
  local original = nvim.fn.getcwd()
  local other = nvim.fn.tempname()
  assert(nvim.fn.mkdir(other) == 1)
  MiniTest.finally(function()
    nvim.fn.chdir(original)
    nvim.fn.delete(other, "d")
  end)
  new_buffer({ "source" })
  for _, options in ipairs({ { agents = { "mock" } }, { agents = { "mock" }, cwd = other } }) do
    nvim.fn.chdir(original)
    local session = fake_session()
    local inline = assert(Inline.new(fake_api(session), options))
    MiniTest.finally(function()
      inline:dispose()
    end)
    local send = assert(inline:prepare())
    nvim.fn.chdir(other)
    assert(send("rewrite"))
    MiniTest.expect.equality(session:inspect().working_dir, options.cwd or original)
  end
end

local function drain()
  local done = false
  nvim.schedule(function()
    done = true
  end)
  assert(nvim.wait(1000, function()
    return done
  end, 1))
end

local function chunk(session, text)
  session:emit({ type = "chunk", data = { text = text } })
  drain()
end

local function complete(session)
  session:emit({ type = "turn_done", data = { stopReason = "end_turn" } })
  drain()
end

T["inline"]["replaces a visual selection once with the complete reply"] = function()
  local buffer = new_buffer({ "before old after" })
  nvim.api.nvim_feedkeys("gg0wve" .. nvim.keycode("<Esc>"), "nx!", false)
  local session = fake_session()
  local inline = assert(Inline.new(fake_api(session), { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)

  assert(inline:run("rewrite"))
  drain()
  MiniTest.expect.equality(session.prompts[1][1].text, "File: [No Name]\nSelected text:\nold")
  local tick = nvim.api.nvim_buf_get_changedtick(buffer)
  chunk(session, "This is ")
  chunk(session, "a sentence.")
  MiniTest.expect.equality(nvim.api.nvim_buf_get_changedtick(buffer), tick)
  complete(session)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), { "before This is a sentence. after" })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_changedtick(buffer), tick + 1)
end

T["inline"]["normalizes native Visual selections"] = MiniTest.new_set({
  parametrize = {
    {
      { "keep before", "first old", "second old", "keep after" },
      "ggjVj",
      "inclusive",
      "first old\nsecond old",
      { "keep before", "new", "value", "keep after" },
    },
    { { "aéz!", "next" }, "gg0lvj0", "exclusive", "éz!\n", { "anew", "valuenext" } },
    { { "aéz!", "next" }, "gg0lv$", "inclusive", "éz!\n", { "anew", "valuenext" } },
    { { "old", "" }, "ggVj", "inclusive", "old\n", { "new", "value" } },
    { { "", "keep" }, "ggV", "inclusive", "", { "new", "value", "keep" } },
    { { "aéz!" }, "gg0lv", "inclusive", "é", { "anew", "valuez!" } },
    { { "aéz!" }, "gg0lvl", "inclusive", "éz", { "anew", "value!" } },
    { { "aéz!" }, "gg0lvl", "exclusive", "é", { "anew", "valuez!" } },
    { { "aéz!" }, "gg0llvh", "exclusive", "é", { "anew", "valuez!" } },
  },
})

T["inline"]["normalizes native Visual selections"]["replaces exactly the selected range on completion"] = function(
  lines,
  keys,
  selection,
  context,
  expected
)
  local previous_selection = nvim.o.selection
  MiniTest.finally(function()
    nvim.o.selection = previous_selection
  end)
  nvim.o.selection = selection
  local buffer = new_buffer(lines)
  nvim.api.nvim_feedkeys(keys .. nvim.keycode("<Esc>"), "nx!", false)
  local session = fake_session()
  local inline = assert(Inline.new(fake_api(session), { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)

  assert(inline:run("rewrite"))
  assert(nvim.wait(100, function()
    return #session.prompts == 1
  end, 1))
  MiniTest.expect.equality(session.prompts[1][1].text, "File: [No Name]\nSelected text:\n" .. context)
  chunk(session, "new")
  chunk(session, "\nvalue")
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), lines)
  complete(session)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), expected)
end

local targets = MiniTest.new_set({
  parametrize = {
    { "ggjV", "old", "", "" },
    { "ggj0wve", "a old z", "a ", " z" },
  },
})
T["inline"]["pending target"] = targets

local function prepare(keys, line)
  local buffer = new_buffer({ "one", line, "keep" })
  nvim.api.nvim_feedkeys(keys .. nvim.keycode("<Esc>"), "nx!", false)
  local session = fake_session()
  local inline = assert(Inline.new(fake_api(session), { agents = { "mock" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)
  return buffer, session, inline, assert(inline:prepare())
end

targets["follows edits before submission and between multiline chunks"] = function(keys, line, left, right)
  local buffer, session, _, send = prepare(keys, line)
  nvim.api.nvim_buf_set_lines(buffer, 0, 0, true, { "intro" })
  assert(send("rewrite"))
  drain()
  chunk(session, "é\nnext")
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, true), { "intro", "one", line, "keep" })
  nvim.api.nvim_buf_set_lines(buffer, 0, 2, true, {})
  nvim.api.nvim_buf_set_text(buffer, 0, #left, 0, #left, { "prefix" })
  chunk(session, "!")
  complete(session)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, true), {
    left .. "prefixé",
    "next!" .. right,
    "keep",
  })
end

targets["rejects edits during input before creating a Session"] = function(keys, line, left)
  local buffer, _, inline, send = prepare(keys, line)
  nvim.api.nvim_buf_set_text(buffer, 1, #left + 1, 1, #left + 2, { "X" })
  MiniTest.expect.equality({ send("rewrite") }, { nil, "inline target changed, select the text again" })
  MiniTest.expect.equality(inline.session, nil)
end

targets["preserve edits inside the selection before and between chunks"] = function(keys, line, left, right)
  for _, partial in ipairs({ false, true }) do
    local buffer, session, _, send = prepare(keys, line)
    assert(send("rewrite"))
    drain()
    if partial then
      chunk(session, "new")
    end
    nvim.api.nvim_buf_set_text(buffer, 1, #left + 1, 1, #left + 2, { "X" })
    chunk(session, "late")
    chunk(session, "later")
    complete(session)
    MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, true), {
      "one",
      left .. "oXd" .. right,
      "keep",
    })
  end
end

targets["never retarget a deleted selection to identical text"] = function(keys, line)
  local buffer, session, _, send = prepare(keys, line)
  nvim.api.nvim_buf_set_lines(buffer, 2, 2, true, { line })
  assert(send("rewrite"))
  drain()
  nvim.api.nvim_buf_set_lines(buffer, 1, 2, true, {})
  chunk(session, "late")
  complete(session)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, true), { "one", line, "keep" })
end

T["inline"]["typing into an empty selected line prevents replacement"] = function()
  local buffer, session, _, send = prepare("ggjV", "")
  assert(send("rewrite"))
  drain()
  nvim.api.nvim_buf_set_text(buffer, 1, 0, 1, 0, { "typed" })
  chunk(session, "reply")
  complete(session)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, true), { "one", "typed", "keep" })
end

T["inline"]["unfinished replies"] = MiniTest.new_set({
  parametrize = {
    { "error" },
    { "prompt_rejected" },
    { "dispose" },
    { "turn_done", "cancelled" },
    { "turn_done", "max_tokens" },
    { "turn_done", "max_turn_requests" },
    { "turn_done", "refusal" },
    { "turn_done", "unknown" },
  },
})

T["inline"]["unfinished replies"]["discard partial and late output"] = function(kind, reason)
  local buffer, session, inline, send = prepare("ggjV", "original")
  assert(send("rewrite"))
  drain()
  local tick = nvim.api.nvim_buf_get_changedtick(buffer)
  chunk(session, "partial")
  if kind == "dispose" then
    inline:dispose()
  else
    session:emit({ type = kind, data = { stopReason = reason } })
  end
  chunk(session, "late")
  complete(session)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, true), { "one", "original", "keep" })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_changedtick(buffer), tick)
  MiniTest.expect.equality(inline.running, false)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_extmarks(buffer, inline.namespace, 0, -1, {}), {})
end

targets["drop queued output on cancellation"] = function(keys, line)
  local buffer, session, inline, send = prepare(keys, line)
  assert(send("rewrite"))
  drain()
  chunk(session, "partial")
  session:emit({ type = "chunk", data = { text = "late" } })
  assert(inline:cancel())
  MiniTest.expect.equality(nvim.api.nvim_buf_get_extmarks(buffer, inline.namespace, 0, -1, {}), {})
  local other = new_buffer({ "other" })
  complete(session)
  MiniTest.expect.equality(inline.running, false)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(other, 0, -1, true), { "other" })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, true), { "one", line, "keep" })
end

targets["warn on source deletion without writing partial or queued output"] = function(keys, line)
  local buffer, session, inline, send = prepare(keys, line)
  assert(send("rewrite"))
  drain()
  chunk(session, "partial")
  local before_delete = nvim.api.nvim_buf_get_lines(buffer, 0, -1, true)
  session:emit({ type = "chunk", data = { text = "late" } })
  nvim.api.nvim_buf_delete(buffer, { force = true })
  local other = new_buffer({ "other" })
  local messages = nvim.api.nvim_exec2("messages", { output = true }).output
  complete(session)
  local added = nvim.api.nvim_exec2("messages", { output = true }).output:sub(#messages + 1)
  local _, warnings = added:gsub("inline source buffer is no longer loaded", "")
  MiniTest.expect.equality(warnings, 1)
  MiniTest.expect.equality(inline.running, false)
  MiniTest.expect.equality(before_delete, { "one", line, "keep" })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(other, 0, -1, true), { "other" })
end

T["inline"]["superseded input cannot release a newer selection"] = function()
  local buffer, session, inline, stale = prepare("ggjV", "old")
  local send = assert(inline:prepare())
  MiniTest.expect.equality({ stale("stale") }, { nil, "inline selection is no longer pending" })
  assert(send("rewrite"))
  drain()
  chunk(session, "new")
  complete(session)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, true), { "one", "new", "keep" })
  inline:dispose()
  MiniTest.expect.equality(nvim.api.nvim_buf_get_extmarks(buffer, inline.namespace, 0, -1, {}), {})
end

T["inline"]["refuses a blockwise selection before starting a Session"] = function()
  local lines = { "abc first", "def second" }
  local buffer = new_buffer(lines)
  nvim.api.nvim_feedkeys("gg0" .. nvim.keycode("<C-v>") .. "jl" .. nvim.keycode("<Esc>"), "nx!", false)
  local session = fake_session()
  local inline = assert(Inline.new(fake_api(session), { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)

  MiniTest.expect.equality({ inline:run("rewrite") }, {
    nil,
    "inline does not support blockwise selections; use a characterwise or linewise selection",
  })
  MiniTest.expect.equality(inline.session, nil)
  MiniTest.expect.equality(session.prompts, {})
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), lines)
end

T["inline"]["inserts at the cursor when no selection exists"] = function()
  local buffer = new_buffer({ "hello" })
  nvim.api.nvim_win_set_cursor(0, { 1, 5 })
  local session = fake_session()
  local inline = assert(Inline.new(fake_api(session), { agents = { "claude" } }))

  assert(inline:run("complete"))
  nvim.wait(100, function()
    return #session.prompts == 1
  end, 1)
  session:emit({ type = "chunk", session_id = "inline-1", data = { content = { text = " world" } } })
  nvim.wait(100, function()
    return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "hell worldo"
  end, 1)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), { "hell worldo" })
  inline:dispose()
end

T["inline"]["cancels before scheduled submission and does not send the prompt"] = function()
  new_buffer({ "old" })
  local session = fake_session()
  local inline = assert(Inline.new(fake_api(session), { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)
  assert(inline:run("rewrite"))
  assert(inline:cancel())
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  assert(nvim.wait(100, function()
    return drained
  end, 1))
  MiniTest.expect.equality(session.prompts, {})
  MiniTest.expect.equality(session.disposed, true)
  MiniTest.expect.equality(inline.running, false)
end

T["inline"]["cancellation drops late chunks and permits another invocation after completion"] = function()
  local buffer = new_buffer({ "old" })
  local sessions = {}
  local api = {
    create_session = function(_, _, _, callback)
      local session = fake_session()
      sessions[#sessions + 1] = session
      nvim.schedule(function()
        callback(session)
      end)
      return session
    end,
  }
  local inline = assert(Inline.new(api, { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)
  assert(inline:run("first"))
  assert(nvim.wait(100, function()
    return #sessions[1].prompts == 1
  end, 1))
  sessions[1]:emit({ type = "chunk", session_id = "inline-1", data = { text = "new" } })
  assert(nvim.wait(100, function()
    return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "newold"
  end, 1))
  assert(inline:cancel())
  sessions[1]:emit({ type = "chunk", session_id = "inline-1", data = { text = " discarded" } })
  sessions[1]:emit({ type = "turn_done", session_id = "inline-1", data = {} })
  assert(nvim.wait(100, function()
    return not inline.running
  end, 1))
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), { "newold" })
  nvim.api.nvim_win_set_cursor(0, { 1, 0 })
  assert(inline:run("second"))
  assert(nvim.wait(100, function()
    return #sessions[2].prompts == 1
  end, 1))
  MiniTest.expect.equality(sessions[1].disposed, true)
  sessions[1]:emit({ type = "chunk", session_id = "inline-1", data = { text = "stale Session" } })
  sessions[2]:emit({ type = "chunk", session_id = "inline-1", data = { text = "next" } })
  assert(nvim.wait(100, function()
    return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "nextnewold"
  end, 1))
end

T["inline"]["an invalid permission warns without ending inline output or editing the source"] = function()
  local buffer = new_buffer({ "old" })
  local session = fake_session()
  local inline = assert(Inline.new(fake_api(session), { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)
  assert(inline:run("rewrite"))
  local function warn(message)
    session:emit({ type = "permission_invalid", session_id = "inline-1", data = { request_id = 9, message = message } })
  end
  local function messages()
    return nvim.api.nvim_exec2("messages", { output = true }).output
  end
  warn("Cancelled inline permission with duplicate option IDs.")
  session:emit({ type = "chunk", session_id = "inline-1", data = { text = "next" } })
  assert(nvim.wait(1000, function()
    return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "nextold"
  end))
  assert(messages():find("Cancelled inline permission with duplicate option IDs.", 1, true))
  warn("Late inline permission warning")
  inline:dispose()
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  assert(nvim.wait(1000, function()
    return drained
  end))
  MiniTest.expect.equality(messages():find("Late inline permission warning", 1, true), nil)
end

T["inline"]["disposal cancels queued permissions and cannot revive the source buffer"] = function()
  local buffer = new_buffer({ "old" })
  local session = fake_session()
  local inline = assert(Inline.new(fake_api(session), { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)
  assert(inline:run("rewrite"))
  local outcomes = {}
  session:emit({
    type = "permission_requested",
    session_id = "inline-1",
    data = {},
    respond = function(result)
      outcomes[#outcomes + 1] = result.outcome
      return true
    end,
  })
  session:emit({ type = "chunk", session_id = "inline-1", data = { text = "late" } })
  inline:dispose()
  assert(nvim.wait(100, function()
    return #outcomes == 1
  end, 1))
  MiniTest.expect.equality(outcomes, { { outcome = "cancelled" } })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), { "old" })
end

T["inline"]["rejects restored marks without a Visual mode before creating a Session"] = function()
  local buffer = new_buffer({ "old" })
  nvim.fn.visualmode(1)
  nvim.api.nvim_buf_set_mark(buffer, "<", 1, 0, {})
  nvim.api.nvim_buf_set_mark(buffer, ">", 1, 1, {})
  local inline = assert(Inline.new(fake_api(fake_session()), { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
  end)
  MiniTest.expect.equality({ inline:run("rewrite") }, {
    nil,
    "inline selection mode is unavailable; select the text again",
  })
  MiniTest.expect.equality(inline.session, nil)
end

T["inline"]["late startup failures"] = MiniTest.new_set({ parametrize = { { true }, { false } } })
T["inline"]["late startup failures"]["cannot change a replacement or disposed controller"] = function(replace)
  new_buffer({ "old" })
  local sessions, callbacks, messages = {}, {}, {}
  local original_notify = nvim.notify
  rawset(nvim, "notify", function(message)
    messages[#messages + 1] = message
  end)
  local api = {
    create_session = function(_, _, _, callback)
      local session = fake_session()
      session.state.status = "starting"
      sessions[#sessions + 1] = session
      callbacks[#callbacks + 1] = callback
      return session
    end,
  }
  local inline = assert(Inline.new(api, { agents = { "claude" } }))
  MiniTest.finally(function()
    inline:dispose()
    rawset(nvim, "notify", original_notify)
  end)
  assert(inline:run("first"))
  if replace then
    assert(inline:cancel())
    assert(inline:run("replacement"))
  else
    inline:dispose()
  end
  callbacks[1](nil, "late startup failure")
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  assert(nvim.wait(100, function()
    return drained
  end, 1))
  MiniTest.expect.equality(messages, {})
  if replace then
    MiniTest.expect.equality(inline.running, true)
    callbacks[2](sessions[2])
    assert(nvim.wait(100, function()
      return #sessions[2].prompts == 1
    end, 1))
  end
end

return T
