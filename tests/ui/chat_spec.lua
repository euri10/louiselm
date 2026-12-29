local MiniTest = require("mini.test")
local Chat = require("louiselm.ui.chat")
local AttentionPaste = require("louiselm.ui.attention_paste")
local Usage = require("louiselm.routing.usage")
local Workflow = require("louiselm.routing")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local function paste_owner()
  local owner = AttentionPaste.new()
  MiniTest.finally(function()
    owner:dispose()
  end)
  return owner
end

local function fake_session(id, agent)
  local listeners = {}
  local session = {
    transcript = require("louiselm.session.transcript").new(),
    state = { id = id, agent = agent, status = "ready", current_turn = 0, config_options = {} },
    prompts = {},
    prompt_sets_status = false,
    prompt_error = nil,
    config_changes = {},
    disposed = false,
    permission_queue = {},
    interactions = {},
  }
  session.emitter = {
    emit = function(_, event)
      session:emit(event)
    end,
  }
  local store = {
    save = function(_, _, _, _, callback)
      nvim.schedule(function()
        callback()
      end)
    end,
  }
  local queue
  local function current_queue()
    if queue == nil then
      queue = assert(require("louiselm.session.queue").new(session, store))
    end
    return queue
  end

  function session:queue_inspect()
    return queue and queue:inspect() or { revision = 0, entries = {}, paused = false, uncertain = false }
  end

  function session:enqueue(prompt, callback, metadata, display_text, contexts)
    return current_queue():enqueue(prompt, metadata, display_text or prompt, contexts or {}, callback)
  end

  function session:queue_cancel(entry_id, revision, callback)
    return current_queue():cancel(entry_id, revision, callback)
  end

  function session:queue_move(entry_id, position, revision, callback)
    return current_queue():move(entry_id, position, revision, callback)
  end

  function session:queue_replace(entry_id, revision, prompt, callback, metadata, display_text, contexts)
    return current_queue():replace(
      entry_id,
      revision,
      prompt,
      metadata,
      display_text or prompt,
      contexts or {},
      callback
    )
  end

  function session:queue_continue(revision, callback)
    return current_queue():continue(revision, callback)
  end

  function session:on(callback)
    listeners[#listeners + 1] = callback
    return function()
      for index, listener in ipairs(listeners) do
        if listener == callback then
          table.remove(listeners, index)
          return
        end
      end
    end
  end

  function session:mark_answer_seen(id)
    if id ~= self.state.unread_turn_id then
      return false
    end
    self.state.unread_turn_id = nil
    self:emit({
      type = "answer_seen",
      session_id = self.state.id,
      data = { turn_id = id },
    })
    return true
  end

  function session:inspect()
    return self.state
  end

  function session:usage_history(callback)
    nvim.schedule(function()
      callback({})
    end)
  end

  function session:option_usage(_, callback)
    nvim.schedule(function()
      callback({})
    end)
  end

  function session:prompt(prompt, callback, metadata, display_text)
    if self.prompt_error ~= nil then
      return nil, self.prompt_error
    end
    self.prompts[#self.prompts + 1] = prompt
    self.prompt_metadata = nvim.deepcopy(metadata)
    if self.prompt_sets_status then
      self.state.status = "prompting"
    end
    local turn_id = callback ~= nil and tostring(#self.prompts) or #self.prompts
    local function dispatched()
      self:emit({
        type = "admission_settled",
        session_id = self.state.id,
        data = { turn_id = turn_id, result = "dispatched" },
      })
      self:emit({
        type = "prompt_dispatched",
        session_id = self.state.id,
        data = {
          turn_id = turn_id,
          prompt = type(prompt) == "string" and { { type = "text", text = prompt } } or prompt,
          display_text = display_text,
          queue_entry = queue and type(turn_id) == "string" and queue:entry_for_turn(turn_id) or nil,
        },
      })
    end
    if callback ~= nil then
      self.prompt_completion = callback
      nvim.schedule(dispatched)
    else
      dispatched()
    end
    return turn_id
  end

  function session:set_config_option(option_id, value, callback)
    self.config_changes[#self.config_changes + 1] = { id = option_id, value = value }
    if callback ~= nil then
      callback(self.state.config_options)
    end
    return #self.config_changes
  end

  function session:cancel()
    current_queue():pause("turn stopped; review the queue")
    self.state.status = "cancelling"
    return true
  end

  function session:dispose()
    if queue ~= nil then
      queue:dispose()
    end
    self.disposed = true
    self.state.status = "disposed"
    return true
  end

  function session:emit(event)
    if queue ~= nil then
      queue:observe(event)
    end
    self.transcript:record(event)
    for _, listener in ipairs(listeners) do
      listener(event)
    end
    if event.type == "turn_done" and self.prompt_completion ~= nil then
      local callback = self.prompt_completion
      self.prompt_completion = nil
      callback(event.data)
    end
  end

  return session
end

-- A real queue acknowledges admission asynchronously. Wait for that boundary
-- before assertions that previously observed a synchronous fake prompt.
local function submit(chat, ...)
  local view = chat.current_id and chat.views[chat.current_id]
  local session = view and view.session
  if session ~= nil and session.prompt_completion ~= nil and session.state.status == "ready" then
    local complete = session.prompt_completion
    session.prompt_completion = nil
    complete({ stopReason = "end_turn" })
    assert(nvim.wait(6000, function()
      return session:queue_inspect().active == nil
    end, 10))
  end
  local before = session and session:queue_inspect().revision or 0
  local before_prompts = session and session.prompts and #session.prompts or 0
  local before_turn = session and session:inspect().current_turn or 0
  local status = session and session:inspect().status
  local started, err = chat:submit(...)
  if started and session ~= nil then
    assert(
      nvim.wait(6000, function()
        local queue = session:queue_inspect()
        if queue.uncertain then
          return true
        end
        if queue.revision <= before then
          return false
        end
        if status ~= "ready" or queue.paused then
          return true
        end
        return queue.active_status == "not_sent"
          or (session.prompts ~= nil and #session.prompts > before_prompts)
          or session:inspect().current_turn > before_turn
      end, 10),
      "Chat submission did not settle"
    )
    local drained = false
    nvim.schedule(function()
      nvim.schedule(function()
        drained = true
      end)
    end)
    assert(nvim.wait(1000, function()
      return drained
    end, 1))
  end
  return started, err
end

local function replace_unsent_and_continue(session)
  local queue = session:queue_inspect()
  local entry = assert(queue.active)
  assert(queue.active_status == "not_sent")
  local changed
  assert(session:queue_replace(entry.id, queue.revision, entry.prompt, function(ok, err)
    changed = assert(ok, err)
  end, entry.metadata, entry.display_text, entry.contexts))
  assert(nvim.wait(1000, function()
    return changed
  end, 1))
  local replacement = session:queue_inspect()
  assert(replacement.entries[1].id ~= entry.id)
  local continued
  assert(session:queue_continue(replacement.revision, function(ok, err)
    continued = assert(ok, err)
  end))
  assert(nvim.wait(1000, function()
    return continued
  end, 1))
end

local function fake_api()
  local limits_listeners = {}
  local api = {
    registry = {},
    limits = {},
    create_session = function()
      return nil, "not implemented in this test"
    end,
    get_session = function()
      return nil
    end,
    list_sessions = function()
      return {}
    end,
    inspect_agent_limits = function(self, agent)
      local state = self.limits[agent]
      if state ~= nil and state.status == "fresh" and state.snapshot ~= nil then
        for _, bucket in ipairs(state.snapshot.buckets) do
          for _, window in ipairs(bucket.windows) do
            if window.resets_at <= os.time() then
              state.status = "stale"
            end
          end
        end
      end
      return state or { agent = agent, status = "not_observed" }
    end,
    refresh_agent_limits = function(self, agent, callback)
      callback(assert(self:inspect_agent_limits(agent)))
      return true
    end,
    on_agent_limits = function(_, callback)
      limits_listeners[callback] = true
      return function()
        limits_listeners[callback] = nil
      end
    end,
    dispose = function()
      return true
    end,
  }
  function api:emit_limits(state)
    self.limits[state.agent] = state
    for listener in pairs(limits_listeners) do
      listener(state)
    end
  end
  return api
end

local function buffer_lines(buffer)
  return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
end

local function report_hints(buffer)
  local rows = {}
  for _, mark in ipairs(nvim.api.nvim_buf_get_extmarks(buffer, -1, 0, -1, { details = true })) do
    for _, line in ipairs(mark[4].virt_lines or {}) do
      if line[1][1] == "Prepare a bug report with :LouiselmBugReport" and not mark[4].invalid then
        rows[#rows + 1] = mark[2] + 1
      end
    end
  end
  return rows
end

local function decision_mapping(buffer, key, mode)
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(buffer, mode or "n")) do
    if mapping.lhs == key then
      return mapping.callback
    end
  end
end

local function settle_decision_focus()
  -- Finish attachment's coalesced focus check before replacing the scheduler.
  local attached = false
  nvim.schedule(function()
    attached = true
  end)
  assert(nvim.wait(1000, function()
    return attached
  end))
end

local function drain_decision_work(scheduled)
  while #scheduled > 0 do
    table.remove(scheduled, 1)()
  end
end

-- Observe and operate the real owned window. Retaining its mapped callbacks lets
-- lifecycle tests exercise delayed input without manufacturing a provider result.
local function decision_view()
  local buffer, window = nvim.api.nvim_get_current_buf(), nvim.api.nvim_get_current_win()
  local config = nvim.api.nvim_win_get_config(window)
  assert(config.relative ~= "" and config.title ~= nil, "expected an owned decision window")
  local choose = decision_mapping(buffer, "<CR>")
  local cancel = assert(decision_mapping(buffer, "<Esc>"))
  return {
    buffer = buffer,
    window = window,
    prompt = config.title[1][1],
    labels = buffer_lines(buffer),
    choose = function(index)
      if nvim.api.nvim_get_current_win() == window then
        nvim.api.nvim_win_set_cursor(window, { index, 0 })
      end
      assert(choose)()
    end,
    cancel = cancel,
  }
end

---Replace the takeover-task line of a Handoff review buffer with a filled task.
---@param buffer integer
---@param task string
local function fill_takeover_task(buffer, task)
  local lines = buffer_lines(buffer)
  for index, line in ipairs(lines) do
    if line:find("^- takeover task:", 1) ~= nil then
      nvim.api.nvim_buf_set_lines(buffer, index - 1, index, false, { "- takeover task: " .. task })
      return
    end
  end
  error("takeover task line not found in handoff buffer")
end

---@param line integer One-based line number in the current window.
---@return integer first
---@return integer last
local function fold_range(line)
  return nvim.fn.foldclosed(line), nvim.fn.foldclosedend(line)
end

local function chat_lines(identity, session, body, options, telemetry)
  local lines = {
    "# " .. identity,
    "Session: " .. session,
    "ACP options:" .. (options and " " .. options or ""),
    "Telemetry:" .. (telemetry and " " .. telemetry or ""),
  }
  nvim.list_extend(lines, body)
  return lines
end

local function virtual_text(buffer)
  local marks = nvim.api.nvim_buf_get_extmarks(buffer, -1, 0, -1, { details = true })
  local text = {}
  for _, mark in ipairs(marks) do
    for _, chunk in ipairs(mark[4].virt_text or {}) do
      text[#text + 1] = chunk[1]
    end
  end
  return text
end

local function header_highlights(buffer)
  local namespace = nvim.api.nvim_get_namespaces()["louiselm.chat.header"]
  local lines = buffer_lines(buffer)
  local highlights = {}
  for _, mark in ipairs(nvim.api.nvim_buf_get_extmarks(buffer, namespace, 0, -1, { details = true })) do
    local details = mark[4]
    if details.hl_group ~= nil then
      highlights[#highlights + 1] = {
        text = lines[mark[2] + 1]:sub(mark[3] + 1, details.end_col),
        group = details.hl_group,
      }
    end
  end
  return highlights
end

local function review_buffer(path)
  for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
    if
      nvim.api.nvim_buf_is_valid(buffer)
      and nvim.api.nvim_get_option_value("filetype", { buf = buffer }) == "diff"
      and nvim.api.nvim_buf_get_lines(buffer, 0, 1, false)[1] == "louiselm diff: " .. path
    then
      return buffer
    end
  end
  return nil
end

local original_schedule = nvim.schedule
local original_select = nvim.ui.select
local original_input = nvim.ui.input
local original_confirm = nvim.fn.confirm
local original_treesitter_start = nvim.treesitter.start

T["chat"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      -- A failing expectation skips a test's own restore, and MiniTest itself needs these.
      rawset(nvim, "schedule", original_schedule)
      nvim.ui.select = original_select
      nvim.ui.input = original_input
      nvim.fn.confirm = original_confirm
      nvim.treesitter.start = original_treesitter_start
      nvim.cmd.normal({ args = { "<Esc>" }, bang = true })
      for _, buffer in ipairs(nvim.api.nvim_list_bufs()) do
        if nvim.api.nvim_buf_is_valid(buffer) and nvim.api.nvim_buf_get_name(buffer):match("^louiselm://") then
          nvim.api.nvim_buf_delete(buffer, { force = true })
        end
      end
    end,
  },
})

T["chat"]["discarding a failed background view preserves human drafts and focused views"] = function()
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local empty, draft, focused =
    fake_session("empty", "mock"), fake_session("draft", "mock"), fake_session("focused", "mock")
  for _, session in ipairs({ empty, draft, focused }) do
    assert(chat:attach(session, { background = true }))
  end
  local empty_buffer = assert(chat:buffer("empty"))
  local draft_buffer = assert(chat:buffer("draft"))
  chat.views.draft.renderer:replace_prompt("keep this draft")
  assert(empty:dispose())
  chat:discard_empty_background("empty")
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(empty_buffer), false)
  MiniTest.expect.equality(chat.views.empty, nil)
  assert(draft:dispose())
  chat:discard_empty_background("draft")
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(draft_buffer), true)
  MiniTest.expect.equality(chat.views.draft.renderer:prompt_text(), "keep this draft")
  assert(chat:switch("focused"))
  assert(focused:dispose())
  chat:discard_empty_background("focused")
  assert(chat.views.focused ~= nil)
end

T["chat"]["phone Disposal removes only empty views and keeps edits during shutdown"] = function()
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local function stop(session)
    session.state.disposal_reason = "Closed from phone"
    assert(session:dispose())
    session:emit({ type = "state_changed", session_id = session.state.id, data = { status = "disposed" } })
  end
  local first, draft, staged =
    fake_session("first", "mock"), fake_session("draft", "mock"), fake_session("staged", "mock")
  assert(chat:attach(first))
  assert(chat:attach(draft, { background = true }))
  assert(chat:attach(staged, { background = true }))
  chat.views.staged.draft.contexts = { { label = "context", text = "keep" } }
  stop(staged)
  stop(first)
  stop(draft)
  chat.views.draft.renderer:replace_prompt("typed during close")
  assert(nvim.wait(1000, function()
    return chat.views.first == nil
  end))
  MiniTest.expect.equality(chat.current_id, "draft")
  MiniTest.expect.equality(chat.views.draft.renderer:prompt_text(), "typed during close")
  assert(chat.views.staged)
end

T["chat"]["phone Close leaves a different buffer focused even when removing the final view"] = function()
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local source = nvim.api.nvim_get_current_buf()
  local last = fake_session("last", "mock")
  assert(chat:attach(last))
  nvim.api.nvim_set_current_buf(source)
  last.state.disposal_reason = "Closed from phone"
  assert(last:dispose())
  last:emit({ type = "state_changed", session_id = "last", data = { status = "disposed" } })
  assert(nvim.wait(1000, function()
    return chat.views.last == nil
  end))
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), source)
end

T["chat"]["schedules recording failures and ignores queued notices after Disposal"] = function()
  local session = fake_session("recording-ui", "claude")
  session.state.status = "prompting"
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  assert(chat:attach(session))
  local buffer = assert(chat:buffer("recording-ui"))
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  MiniTest.finally(function()
    rawset(nvim, "schedule", original_schedule)
    chat:dispose()
  end)
  local delivered = false
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    session.state.recording_error = { code = "locked", message = "database locked" }
    session:emit({
      type = "recording_changed",
      session_id = "recording-ui",
      data = { error = session.state.recording_error, pending = true },
    })
    delivered = true
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return delivered
  end))
  MiniTest.expect.equality(table.concat(buffer_lines(buffer), "\n"):find("Recording error:", 1, true), nil)
  for _, callback in ipairs(scheduled) do
    callback()
  end
  MiniTest.expect.equality(
    table.concat(buffer_lines(buffer), "\n"):find("Recording error: database locked", 1, true) ~= nil,
    true
  )
  MiniTest.expect.equality(session.state.status, "prompting")
  scheduled = {}
  session:emit({ type = "prompt_rejected", session_id = "recording-ui", data = { turn_id = "old", message = "late" } })
  chat:dispose()
  for _, callback in ipairs(scheduled) do
    callback()
  end
  MiniTest.expect.equality(chat.disposed, true)
end

T["chat"]["leaves durable Attention unconstructed unless explicitly enabled"] = function()
  local original_paste = nvim.paste
  for _, options in ipairs({ {}, { attention = false }, { attention = true } }) do
    if options.attention then
      options.attention_paste = paste_owner()
    end
    local chat = assert(Chat.new(fake_api(), options))
    MiniTest.finally(function()
      chat:dispose()
    end)
    MiniTest.expect.equality(chat.attention ~= nil, options.attention == true)
    if not options.attention then
      MiniTest.expect.equality(nvim.paste, original_paste)
    end
  end
end

T["chat"]["rejects missing or disposed paste ownership without leaking listeners"] = function()
  local original_paste = nvim.paste
  local listeners = nvim.on_key()
  local focus_listeners = #nvim.api.nvim_get_autocmds({ event = "FocusGained" })
  local chat, err = Chat.new(fake_api(), { attention = true })
  MiniTest.expect.equality(chat, nil)
  MiniTest.expect.equality(err, "chat attention requires a shared paste dispatcher")

  local owner = paste_owner()
  owner:dispose()
  chat, err = Chat.new(fake_api(), { attention = true, attention_paste = owner })
  MiniTest.expect.equality(chat, nil)
  MiniTest.expect.equality(err, "Attention paste dispatcher is disposed")
  MiniTest.expect.equality(nvim.paste, original_paste)
  MiniTest.expect.equality(nvim.on_key(), listeners)
  MiniTest.expect.equality(#nvim.api.nvim_get_autocmds({ event = "FocusGained" }), focus_listeners)
end

T["chat"]["failed limits subscription does not leak or dispose decision ownership"] = function()
  local api = fake_api()
  api.on_agent_limits = function()
    return nil, "listener refused"
  end
  local listeners = #nvim.api.nvim_get_autocmds({ event = "BufEnter" })
  local shared_disposed = false
  for _, options in ipairs({
    {},
    { decisions = {
      dispose = function()
        shared_disposed = true
      end,
    } },
  }) do
    local chat, err = Chat.new(api, options)
    MiniTest.expect.equality(chat, nil)
    MiniTest.expect.equality(err, "listener refused")
    MiniTest.expect.equality(#nvim.api.nvim_get_autocmds({ event = "BufEnter" }), listeners)
    MiniTest.expect.equality(shared_disposed, false)
  end
end

T["chat"]["can attach without starting Markdown tree-sitter"] = function()
  local started = false
  nvim.treesitter.start = function()
    started = true
  end
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  assert(chat:attach(session))
  nvim.treesitter.start = original_treesitter_start

  MiniTest.expect.equality(started, false)
  chat:dispose()
end

T["chat"]["background attachment preserves focus and skips only the initial options picker"] = function()
  local foreground = fake_session("foreground", "agent")
  local background = fake_session("background", "agent")
  background.state.config_options = {
    { id = "model", name = "Model", type = "select", current_value = "a", options = { { value = "a", name = "A" } } },
  }
  background.state.status = "starting"
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  local original_select = nvim.ui.select
  local selections = 0
  nvim.ui.select = function(_, _, callback)
    selections = selections + 1
    callback(nil)
  end
  MiniTest.finally(function()
    nvim.ui.select = original_select
    chat:dispose()
  end)
  assert(chat:attach(foreground))
  local buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality({ chat:attach(background, nvim.json.decode('"background"')) }, {
    false,
    "attachment options must be a table",
  })
  MiniTest.expect.equality({ chat:attach(background, nvim.json.decode('{"background":"yes"}')) }, {
    false,
    "attachment options accept only a boolean background",
  })
  assert(chat:attach(background, { background = true }))
  background.state.status = "ready"
  background:emit({ type = "state_changed", session_id = "background", data = { status = "ready" } })
  nvim.wait(20)
  MiniTest.expect.equality(chat.current_id, "foreground")
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  MiniTest.expect.equality(selections, 0)
  assert(chat:buffer("background") ~= nil)
  assert(chat:attach(background, { background = true }))
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
  assert(chat:switch("background"))
  assert(chat:session_options())
  assert(nvim.wait(1000, function()
    return selections == 1
  end, 10))
end

T["chat"]["ordinary buffer entry selects a background Session for context commands"] = function()
  -- Maintainer reproduction: background helper -> :buffer -> :LouiselmMentionBuffer
  -- reported no attached Session (louiselm-background-chat-buffer-not-active-qmded).
  local session = fake_session("background-entry", "agent")
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local source = nvim.api.nvim_get_current_buf()
  local window = nvim.api.nvim_get_current_win()
  assert(chat:attach(session, { background = true }))
  local buffer = assert(chat:buffer("background-entry"))
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), source)
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), window)
  MiniTest.expect.equality(chat:buffer(), nil)

  nvim.api.nvim_set_current_buf(buffer)

  MiniTest.expect.equality({ chat:mention_buffer() }, { true })
  MiniTest.expect.equality(chat:buffer(), buffer)
  MiniTest.expect.equality(chat:staged_context()[session].contexts, 1)
  MiniTest.expect.equality(session.prompts, {})
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), window)
end

T["chat"]["ordinary window entry routes commands to the visible Session"] = function()
  local first = fake_session("window-first", "agent")
  local second = fake_session("window-second", "agent")
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  local first_window = nvim.api.nvim_get_current_win()
  local second_window
  MiniTest.finally(function()
    if second_window ~= nil and nvim.api.nvim_win_is_valid(second_window) then
      nvim.api.nvim_win_close(second_window, true)
    end
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second, { background = true }))
  nvim.cmd.vsplit()
  second_window = nvim.api.nvim_get_current_win()
  nvim.api.nvim_set_current_buf(assert(chat:buffer("window-second")))

  assert(chat:queue_context({ label = "second", text = "second context" }))
  MiniTest.expect.equality(chat:staged_context()[first].contexts, 0)
  MiniTest.expect.equality(chat:staged_context()[second].contexts, 1)
  nvim.api.nvim_set_current_win(first_window)
  assert(chat:queue_context({ label = "first", text = "first context" }))
  MiniTest.expect.equality(chat:staged_context()[first].contexts, 1)
  MiniTest.expect.equality(chat:staged_context()[second].contexts, 1)
  nvim.api.nvim_set_current_win(second_window)
  assert(submit(chat, "second window prompt"))
  MiniTest.expect.equality(first.prompts, {})
  MiniTest.expect.equality(#second.prompts, 1)
  MiniTest.expect.equality(chat:staged_context()[first].contexts, 1)
  MiniTest.expect.equality(chat:staged_context()[second].contexts, 0)
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), second_window)
end

T["chat"]["renders externally dispatched content on the editor loop without consuming staged context"] = function()
  local session = fake_session("external-content", "agent")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "later", text = "not submitted" }))
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    timer:close()
    assert(nvim.in_fast_event())
    session:emit({
      type = "prompt_dispatched",
      session_id = "external-content",
      data = {
        turn_id = "external-turn",
        prompt = {
          { type = "resource_link", uri = "file:///tmp/context.md" },
          { type = "resource", resource = { uri = "context://inline", text = "embedded context" } },
          { type = "image", data = "image payload", mimeType = "image/png" },
          { type = "text", text = "external task" },
        },
      },
    })
  end)
  assert(nvim.wait(1000, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "> external task")
  end, 10))
  local view = chat.views["external-content"]
  MiniTest.expect.equality(view.renderer:prompt_text(), "[context: later] ")
  MiniTest.expect.equality(view.transcript:snapshot(), {
    { kind = "user", text = "[resource: file:///tmp/context.md]\nembedded context\n[image]\nexternal task" },
  })
end

T["chat"]["focuses the prompt"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 6, 1 })

  chat:dispose()
end

T["chat"]["hands off retained compaction context from an errored source without a source turn"] = function()
  local source = fake_session("source", "north")
  source.state.acp_session_id = "stored"
  local target = fake_session("target", "south")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(source))
  assert(chat:attach(target))
  source:emit({ type = "user_chunk", session_id = "source", data = { text = "old request" } })
  source:emit({ type = "chunk", session_id = "source", data = { text = "old answer" } })
  source:emit({ type = "user_chunk", session_id = "source", data = { text = "current request" } })
  source:emit({
    type = "compaction_updated",
    session_id = "source",
    data = {
      id = "c",
      status = "completed",
      summary = { { type = "text", text = "retained decisions" } },
    },
  })
  source:emit({ type = "chunk", session_id = "source", data = { text = "recent work" } })
  source.state.status = "error"
  local original = chat.views.source.transcript:snapshot()
  local buffer = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(buffer, "finish the current request")
  assert(chat:submit_handoff(buffer))
  MiniTest.expect.equality(source.prompts, {})
  MiniTest.expect.equality(source.state.status, "error")
  MiniTest.expect.equality(chat.views.source.transcript:snapshot(), original)
  MiniTest.expect.equality(target.prompts[1]:find("old answer", 1, true), nil)
  for _, expected in ipairs({ "retained decisions", "current request", "recent work" }) do
    MiniTest.expect.equality(target.prompts[1]:find(expected, 1, true) ~= nil, true)
  end
end

T["chat"]["opens a takeover brief and submits the reviewed edit"] = function()
  local source = fake_session("source", "claude")
  source.state.acp_session_id = "source-acp"
  local target = fake_session("target", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(source))
  assert(chat:attach(target))
  source:emit({
    type = "chunk",
    session_id = "source",
    data = { content = { type = "text", text = "original answer" } },
  })

  local buffer = assert(chat:open_handoff(target, "source"))
  local lines = buffer_lines(buffer)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_option(buffer, "modifiable"), true)
  MiniTest.expect.equality(lines[1], "## Handoff")
  MiniTest.expect.equality(lines[3], "- source: `claude/source-acp`")
  MiniTest.expect.equality(lines[4], "- takeover task: <replace with the concrete action the target must take>")
  local joined = table.concat(lines, "\n")
  MiniTest.expect.equality(joined:find("## Context", 1, true) ~= nil, true)
  MiniTest.expect.equality(joined:find("## Source", 1, true) ~= nil, true)
  MiniTest.expect.equality(joined:find("original answer", 1, true) ~= nil, true)

  -- The untouched template refuses to send and keeps the review buffer open.
  local sent, error_message = chat:submit_handoff(buffer)
  MiniTest.expect.equality(sent, false)
  MiniTest.expect.equality(error_message, "Fill in exactly one '- takeover task:' line under '## Handoff'.")
  MiniTest.expect.equality(target.prompts, {})
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), true)

  fill_takeover_task(buffer, "commit and sync")
  assert(chat:submit_handoff(buffer))
  MiniTest.expect.equality(#target.prompts, 1)
  MiniTest.expect.equality(type(target.prompts[1]), "string")
  MiniTest.expect.equality(target.prompts[1]:find("- takeover task: commit and sync", 1, true) ~= nil, true)
  local entries = chat.views.target.transcript:snapshot()
  MiniTest.expect.equality(entries, {
    { kind = "user", text = target.prompts[1], handoff_source_session_id = "claude/source-acp" },
  })
  local target_text = table.concat(buffer_lines(chat:buffer("target")), "\n")
  MiniTest.expect.equality(target_text:find("- takeover task: commit and sync", 1, true) ~= nil, true)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
  chat:dispose()
end

T["chat"]["sends the handoff context as a resource block to embedded-context targets"] = function()
  local source = fake_session("source", "claude")
  source.state.acp_session_id = "source-acp"
  local target = fake_session("target", "codex")
  target.state.embedded_context = true
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(source))
  assert(chat:attach(target))
  source:emit({
    type = "chunk",
    session_id = "source",
    data = { content = { type = "text", text = "original answer" } },
  })

  local buffer = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(buffer, "commit and sync")

  assert(chat:submit_handoff(buffer))
  local prompt = target.prompts[1]
  MiniTest.expect.equality(type(prompt), "table")
  local text_block, resource_block = prompt[1], prompt[2]
  MiniTest.expect.equality(#prompt, 2)
  MiniTest.expect.equality(text_block.type, "text")
  MiniTest.expect.equality(resource_block.type, "resource")
  -- The takeover instruction lives in the text block, never the resource.
  MiniTest.expect.equality(text_block.text:find("- takeover task: commit and sync", 1, true) ~= nil, true)
  MiniTest.expect.equality(resource_block.resource.text:find("takeover task", 1, true), nil)
  MiniTest.expect.equality(resource_block.resource.uri, "louiselm://handoff/claude/source-acp")
  MiniTest.expect.equality(resource_block.resource.mimeType, "text/markdown")
  MiniTest.expect.equality(resource_block.resource.text:find("## Context", 1, true) ~= nil, true)
  MiniTest.expect.equality(resource_block.resource.text:find("## Source", 1, true) ~= nil, true)
  MiniTest.expect.equality(resource_block.resource.text:find("original answer", 1, true) ~= nil, true)
  -- The target transcript records the reviewed brief text, not the block table.
  local entries = chat.views.target.transcript:snapshot()
  MiniTest.expect.equality(#entries, 1)
  MiniTest.expect.equality(entries[1].text:find("- takeover task: commit and sync", 1, true) ~= nil, true)
  chat:dispose()
end

T["chat"]["falls back to a flattened prompt when the context header was edited out"] = function()
  local source = fake_session("source", "claude")
  source.state.acp_session_id = "source-acp"
  local target = fake_session("target", "codex")
  target.state.embedded_context = true
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(source))
  assert(chat:attach(target))

  local buffer = assert(chat:open_handoff(target, "source"))
  local lines = buffer_lines(buffer)
  for index, line in ipairs(lines) do
    if line == "## Context" then
      nvim.api.nvim_buf_set_lines(buffer, index - 1, index, false, {})
      break
    end
  end
  fill_takeover_task(buffer, "commit and sync")

  assert(chat:submit_handoff(buffer))
  MiniTest.expect.equality(type(target.prompts[1]), "string")
  MiniTest.expect.equality(target.prompts[1]:find("- takeover task: commit and sync", 1, true) ~= nil, true)
  chat:dispose()
end

T["chat"]["does not record a failed handoff in the target transcript"] = function()
  local source = fake_session("source", "claude")
  local target = fake_session("target", "codex")
  target.prompt_error = "Agent is unavailable"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(source))
  assert(chat:attach(target))

  local buffer = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(buffer, "commit and sync")
  local sent, error_message = chat:submit_handoff(buffer)

  MiniTest.expect.equality(sent, false)
  MiniTest.expect.equality(error_message, "Agent is unavailable")
  MiniTest.expect.equality(chat.views.target.transcript:snapshot(), {})
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), true)
  chat:dispose()
end

T["chat"]["handoff cannot replace an ordinary prompt awaiting admission"] = function()
  local source = fake_session("source", "claude")
  local target = fake_session("target", "codex")
  function target:prompt(prompt)
    if self.state.status ~= "ready" then
      return nil, "session is not ready"
    end
    self.prompts[#self.prompts + 1] = prompt
    self.state.status = "admitting"
    return "ordinary-turn"
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(source))
  assert(chat:attach(target))
  local review = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(review, "review the original task")
  assert(submit(chat, "ordinary task"))

  local sent, err = chat:submit_handoff(review)
  MiniTest.expect.equality(sent, false)
  local active = target:queue_inspect().active
  assert(active ~= nil, "Handoff erased the ordinary queued instruction")
  MiniTest.expect.equality(active.display_text, "ordinary task")
  MiniTest.expect.equality(err, "Session queue has pending or paused work")
  MiniTest.expect.equality(#target.prompts, 1)
  target:emit({
    type = "admission_settled",
    session_id = "target",
    data = { turn_id = "ordinary-turn", result = "dispatched" },
  })
  target:emit({
    type = "prompt_dispatched",
    session_id = "target",
    data = { turn_id = "ordinary-turn", prompt = { { type = "text", text = "ordinary task" } } },
  })
  assert(nvim.wait(1000, function()
    return chat.views.target.pending_admission == nil
  end, 10))
  MiniTest.expect.equality(chat.views.target.transcript:snapshot(), { { kind = "user", text = "ordinary task" } })
  assert(nvim.api.nvim_buf_is_valid(review))
end

T["chat"]["handoff cannot overtake a Chat submission awaiting durable admission"] = function()
  local source = fake_session("source", "claude")
  local target = fake_session("target", "codex")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(source))
  assert(chat:attach(target))
  local review = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(review, "review the original task")
  assert(chat:submit("ordinary task"))
  local sent, err = chat:submit_handoff(review)
  MiniTest.expect.equality(sent, false)
  MiniTest.expect.equality(err, "Session queue has pending or paused work")
  MiniTest.expect.equality(target.prompts, {})
end

T["chat"]["does not record local provenance before the source has an ACP session id"] = function()
  local source = fake_session("source", "claude")
  local target = fake_session("target", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(source))
  assert(chat:attach(target))

  local buffer = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(buffer, "commit and sync")

  assert(chat:submit_handoff(buffer))
  MiniTest.expect.equality(#target.prompts, 1)
  MiniTest.expect.equality(target.prompts[1]:find("- takeover task: commit and sync", 1, true) ~= nil, true)
  -- Missing ACP identity forbids a provenance link, not the submitted text.
  -- Local dispatch now captures every accepted prompt through the same path.
  local entries = chat.views.target.transcript:snapshot()
  MiniTest.expect.equality(#entries, 1)
  MiniTest.expect.equality(entries[1].handoff_source_session_id, nil)
  assert(entries[1].text:find("takeover task: commit and sync", 1, true))
  chat:dispose()
end

T["chat"]["retains Handoff contexts on failure and consumes them once after acceptance"] = function()
  local source = fake_session("source", "codex")
  source.state.acp_session_id = "source-acp"
  local target = fake_session("target", "codex")
  target.prompt_error = "Agent is unavailable"
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(source))
  assert(chat:attach(target))
  assert(chat:queue_context({ label = "staged", text = "target context" }))
  local buffer = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(buffer, "continue implementation")
  MiniTest.expect.equality({ chat:submit_handoff(buffer) }, { false, "Agent is unavailable" })
  MiniTest.expect.equality(chat:staged_context()[target].contexts, 1)
  MiniTest.expect.equality(chat.views.target.transcript:snapshot(), {})
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), true)

  target.prompt_error = nil
  assert(chat:submit_handoff(buffer))
  MiniTest.expect.equality(target.prompts[1][1], { type = "text", text = "target context" })
  MiniTest.expect.equality(chat:staged_context()[target].contexts, 0)
  local entries = chat.views.target.transcript:snapshot()
  MiniTest.expect.equality(entries[1].handoff_source_session_id, "codex/source-acp")
  MiniTest.expect.equality(source.disposed, false)
  assert(submit(chat, "follow-up"))
  MiniTest.expect.equality(target.prompts[2], "follow-up")
end

local function handoff_with_attachments(first_label)
  local source = fake_session("source", "codex")
  local target = fake_session("target", "codex")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(source))
  assert(chat:attach(target))
  assert(chat:queue_context({ label = first_label, text = "erased" }))
  assert(chat:queue_context({ label = "note", text = "kept" }))
  local review = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(review, "continue")
  return chat, target, review, chat:buffer("target")
end

T["chat"]["Handoff checks the target labels again when retrying a refused prompt"] = function()
  local chat, target, review, buffer = handoff_with_attachments("gone")
  target.prompt_error = "Agent is unavailable"
  MiniTest.expect.equality({ chat:submit_handoff(review) }, { false, "Agent is unavailable" })
  target.prompt_error = nil
  nvim.api.nvim_buf_set_lines(buffer, -2, -1, false, { "> [context: note] " })
  local text = table.concat(nvim.api.nvim_buf_get_lines(review, 0, -1, false), "\n")
  assert(chat:submit_handoff(review))
  MiniTest.expect.equality(target.prompts, { { { type = "text", text = "kept" }, { type = "text", text = text } } })
end

T["chat"]["Handoff waits for a removal choice and a fresh submit for identical labels"] = function()
  local chat, target, review, buffer = handoff_with_attachments("note")
  target.state.embedded_context = true
  nvim.api.nvim_buf_set_lines(buffer, -2, -1, false, { "> [context: note] " })
  nvim.api.nvim_feedkeys("1\r", "nt", false)
  MiniTest.expect.equality(
    { chat:submit_handoff(review) },
    { false, "Repeated context labels. Choose which attachment to remove." }
  )
  MiniTest.expect.equality(target.prompts, {})
  MiniTest.expect.equality(nvim.bo[review].modifiable, true)
  assert(chat:submit_handoff(review))
  local blocks = target.prompts[1]
  MiniTest.expect.equality(#blocks, 3)
  MiniTest.expect.equality(blocks[1], { type = "text", text = "kept" })
  MiniTest.expect.equality(blocks[2].type, "text")
  MiniTest.expect.equality(blocks[3].type, "resource")
end

T["chat"]["Handoff refuses to send stored attachments after the target buffer is wiped"] = function()
  local chat, target, review, buffer = handoff_with_attachments("gone")
  nvim.api.nvim_buf_delete(buffer, { force = true })
  MiniTest.expect.equality({ chat:submit_handoff(review) }, { false, "context target Chat buffer is no longer loaded" })
  MiniTest.expect.equality(target.prompts, {})
  MiniTest.expect.equality(nvim.bo[review].modifiable, true)
end

T["chat"]["carries the compacted source transcript in the handoff context"] = function()
  local source = fake_session("source", "claude")
  local target = fake_session("target", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(source))
  source:emit({
    type = "chunk",
    session_id = "source",
    data = { content = { type = "text", text = "worked on it" } },
  })
  source:emit({
    type = "thought_chunk",
    session_id = "source",
    data = { content = { type = "text", text = "scratch reasoning" } },
  })
  source:emit({
    type = "tool_call_started",
    session_id = "source",
    data = { toolCallId = "tool-1", title = "Read file" },
  })
  source:emit({
    type = "tool_call_finished",
    session_id = "source",
    data = { toolCallId = "tool-1", status = "completed" },
  })

  local buffer = assert(chat:open_handoff(target, "source"))
  local joined = table.concat(buffer_lines(buffer), "\n")
  MiniTest.expect.equality(joined:find("worked on it", 1, true) ~= nil, true)
  MiniTest.expect.equality(joined:find("<sub>**Read file** — completed</sub>", 1, true) ~= nil, true)
  MiniTest.expect.equality(joined:find("scratch reasoning", 1, true), nil)
  MiniTest.expect.equality(joined:find("<details>", 1, true), nil)
  chat:dispose()
end

T["chat"]["hands off the current session to a picked agent"] = function()
  local source = fake_session("source", "claude")
  local created_agent
  local target = fake_session("target", "codex")
  local api = fake_api()
  api.create_session = function(_, agent_name)
    created_agent = agent_name
    return target
  end
  local chat = assert(Chat.new(api, { agents = { "claude", "codex", "deepseek" } }))
  assert(chat:attach(source))
  local original_select = nvim.ui.select
  nvim.ui.select = function(items, _, callback)
    MiniTest.expect.equality(items, { "claude", "codex", "deepseek" })
    callback("codex")
  end

  local started, error_message = chat:hand_off()

  nvim.ui.select = original_select
  MiniTest.expect.equality({ started, error_message }, { true, nil })
  MiniTest.expect.equality(created_agent, "codex")
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, 1, false)[1], "## Handoff")

  -- The source stays attached and reachable through the ordinary switcher.
  assert(chat:switch("source"))
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat:buffer("source"))
  chat:dispose()
end

T["chat"]["does nothing when the handoff target picker is dismissed"] = function()
  local source = fake_session("source", "claude")
  local api = fake_api()
  api.create_session = function()
    error("must not create a session when the picker is dismissed")
  end
  local chat = assert(Chat.new(api, { agents = { "claude", "codex" } }))
  assert(chat:attach(source))
  local original_select = nvim.ui.select
  nvim.ui.select = function(_, _, callback)
    callback(nil)
  end

  local started = chat:hand_off()

  nvim.ui.select = original_select
  MiniTest.expect.equality(started, true)
  chat:dispose()
end

T["chat"]["refuses a handoff with no chat session attached"] = function()
  local chat = assert(Chat.new(fake_api(), { agents = { "claude", "codex" } }))

  MiniTest.expect.equality({ chat:hand_off() }, { false, "no chat session is attached" })

  chat:dispose()
end

T["chat"]["refuses a handoff from a non-idle source session"] = function()
  local source = fake_session("source", "claude")
  source.state.status = "prompting"
  local chat = assert(Chat.new(fake_api(), { agents = { "claude", "codex" } }))
  assert(chat:attach(source))

  local started, error_message = chat:hand_off()

  MiniTest.expect.equality(started, false)
  MiniTest.expect.equality(error_message, "current session has an active turn; finish or cancel it before handing off")
  chat:dispose()
end

T["chat"]["hands off a source session in error state"] = function()
  local source = fake_session("source", "claude")
  source.state.status = "error"
  local target = fake_session("target", "codex")
  local api = fake_api()
  api.create_session = function()
    return target
  end
  local chat = assert(Chat.new(api, { agents = { "claude", "codex" } }))
  assert(chat:attach(source))
  nvim.ui.select = function(_, _, callback)
    callback("codex")
  end

  local started, error_message = chat:hand_off()

  MiniTest.expect.equality({ started, error_message }, { true, nil })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(0, 0, 1, false)[1], "## Handoff")
  MiniTest.expect.equality(source.state.status, "error")
  chat:dispose()
end

T["chat"]["offers the current Agent as a Handoff target"] = function()
  local source = fake_session("source", "codex")
  local target = fake_session("target", "codex")
  local api = fake_api()
  api.create_session = function(_, agent_name)
    MiniTest.expect.equality(agent_name, "codex")
    return target
  end
  local chat = assert(Chat.new(api, { agents = { "claude", "codex" } }))
  assert(chat:attach(source))
  local offered
  nvim.ui.select = function(items, _, callback)
    offered = items
    callback("codex")
  end

  local started, error_message = chat:hand_off()

  MiniTest.expect.equality({ started, error_message }, { true, nil })
  MiniTest.expect.equality(offered, { "claude", "codex" })
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(0), "louiselm://handoff-source-target")
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(assert(chat:buffer("source"))), true)
  chat:dispose()
end

T["chat"]["refuses a handoff with fewer than two configured agents"] = function()
  local source = fake_session("source", "claude")
  local chat = assert(Chat.new(fake_api(), { agents = { "claude" } }))
  assert(chat:attach(source))

  MiniTest.expect.equality({ chat:hand_off() }, { false, "handoff requires at least two configured agents" })
  chat:dispose()
end

T["chat"]["reports a target session creation failure without disturbing the source"] = function()
  local source = fake_session("source", "claude")
  local api = fake_api()
  api.create_session = function()
    return nil, "codex-acp: executable not found on PATH"
  end
  local chat = assert(Chat.new(api, { agents = { "claude", "codex" } }))
  assert(chat:attach(source))
  local original_select = nvim.ui.select
  nvim.ui.select = function(_, _, callback)
    callback("codex")
  end
  local original_notify = nvim.notify
  local notified
  rawset(nvim, "notify", function(message, level)
    notified = { message = message, level = level }
  end)

  local started = chat:hand_off()

  nvim.ui.select = original_select
  rawset(nvim, "notify", original_notify)
  MiniTest.expect.equality(started, true)
  MiniTest.expect.equality(notified, {
    message = "louiselm: codex-acp: executable not found on PATH",
    level = nvim.log.levels.ERROR,
  })
  MiniTest.expect.equality(chat:buffer("source"), nvim.api.nvim_get_current_buf())
  chat:dispose()
end

T["chat"]["lists and confirms revocation of remembered permission rules"] = function()
  local api = fake_api()
  local revoked
  api.list_permissions = function()
    return {
      {
        id = "rule-1",
        decision = "allow",
        lifetime = "always",
        agent = "codex",
        adapter = { command = "codex-acp", args = {} },
        workspace = "/workspace",
        kind = "command",
        command = { "git", "status" },
      },
    }
  end
  api.revoke_permission = function(_, id)
    revoked = id
    return true
  end
  local chat = assert(Chat.new(api))
  local original_select = nvim.ui.select
  local original_notify = nvim.notify
  local prompts = {}
  local labels = {}
  local notification
  rawset(nvim, "notify", function(message, level)
    notification = { message = message, level = level }
  end)
  nvim.ui.select = function(items, options, callback)
    prompts[#prompts + 1] = options.prompt
    if options.format_item then
      labels[1] = options.format_item(items[1])
      local single = nvim.tbl_extend("force", items[1], { command = { "example" } })
      labels[2] = options.format_item(single)
      single.single_argv = true
      labels[3] = options.format_item(single)
    end
    callback(#prompts == 1 and items[1] or "Revoke")
  end

  assert(chat:manage_permissions())

  nvim.ui.select = original_select
  rawset(nvim, "notify", original_notify)
  MiniTest.expect.equality(prompts, { "louiselm remembered permissions: ", "revoke rule-1? " })
  MiniTest.expect.equality(labels, {
    'allow always · codex · /workspace · argument prefix ["git","status"]',
    'allow always · codex · /workspace · exact shell text ["example"]',
    'allow always · codex · /workspace · argument prefix ["example"]',
  })
  MiniTest.expect.equality(revoked, "rule-1")
  MiniTest.expect.equality(
    notification,
    { message = "louiselm: revoked permission rule-1", level = nvim.log.levels.INFO }
  )
  chat:dispose()
end

T["chat"]["records the latest Forensics path per session, defaulting the viewer"] = function()
  local session = fake_session("session-1", "claude")
  session.state.acp_session_id = "session-1-acp"
  local api = fake_api()
  api.collect_forensics = function(_, _, _, _, callback)
    callback("/tmp/forensics-record.json", nil)
    return true
  end
  local chat = assert(Chat.new(api))
  assert(chat:attach(session))

  local before, before_error = chat:latest_forensics_path()
  MiniTest.expect.equality(before, nil)
  MiniTest.expect.equality(before_error, "no Forensics record has been collected for this session yet")

  assert(chat:collect_forensics())
  nvim.wait(100, function()
    return chat:latest_forensics_path() ~= nil
  end, 10)

  MiniTest.expect.equality(chat:latest_forensics_path(), "/tmp/forensics-record.json")

  chat:dispose()
end

T["chat"]["submits every line in a multiline prompt"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, -1, false, { "> first line", "> second line" })
  assert(submit(chat))

  MiniTest.expect.equality(first.prompts, { "first line\nsecond line" })
  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "> first line",
      "> second line",
      "",
      "> ",
    })
  )
  chat:dispose()
end

T["chat"]["submits only the prompt region after malformed assistant markdown"] = function()
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
    session:dispose()
  end)
  assert(chat:attach(session))
  assert(submit(chat, "show nested fences"))

  -- Deliberately nest equal-length fences with role-like headings (louiselm-gsju).
  local reply = "```markdown\n## Assistant\n```lua\nprint('nested')\n```\n## User\n> not a user prompt"
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = reply } },
  })
  local buffer = assert(chat:buffer())
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return nvim.tbl_contains(buffer_lines(buffer), "> not a user prompt")
    end, 1),
    true
  )

  local prompt = "continue verbatim\n## User\n```lua\nprint('next turn')\n```"
  nvim.api.nvim_buf_set_lines(buffer, -2, -1, false, {
    "> continue verbatim",
    "> ## User",
    "> ```lua",
    "> print('next turn')",
    "> ```",
  })
  assert(submit(chat))

  MiniTest.expect.equality(session.prompts, { "show nested fences", prompt })
  MiniTest.expect.equality(chat.views["session-1"].transcript:snapshot(), {
    { kind = "user", text = "show nested fences" },
    { kind = "assistant", text = reply },
    { kind = "user", text = prompt },
  })
end

T["chat"]["streams after undo removes completed reasoning folds"] = MiniTest.new_set({
  parametrize = { { false, 6 }, { true, 6 }, { false, 30 } },
})
T["chat"]["streams after undo removes completed reasoning folds"]["preserves the draft"] = function(redo, draft_count)
  -- louiselm-wbgpr: screenshot 20260926_1730_1920x1200_1790436653.png.
  -- Synthetic text; the reported ordering is streaming, edits, undo/redo, more output.
  local first = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  local buffer = assert(chat:buffer())
  local draft, prompt = {}, {}
  for index = 1, draft_count do
    prompt[index] = "draft " .. index
    draft[index] = "> " .. prompt[index]
  end
  nvim.api.nvim_buf_set_lines(buffer, -2, -1, false, draft)
  nvim.cmd("let &undolevels = &undolevels")
  local before = nvim.fn.undotree().seq_cur

  local function emit(kind, text)
    local timer = assert(nvim.uv.new_timer())
    local delivered = false
    timer:start(0, 0, function()
      timer:close()
      assert(nvim.in_fast_event())
      first:emit({ type = kind, session_id = "session-1", data = { text = text } })
      nvim.schedule(function()
        delivered = true
      end)
    end)
    assert(nvim.wait(1000, function()
      return delivered
    end, 1))
  end
  emit("thought_chunk", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight")
  emit("chunk", "old answer")
  nvim.cmd("let &undolevels = &undolevels")
  local after = nvim.fn.undotree().seq_cur
  nvim.cmd("undo " .. before)
  if redo then
    nvim.cmd("undo " .. after)
    nvim.cmd("undo " .. before)
  end
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, -#draft - 1, -1, false), draft)

  emit("thought_chunk", "new reasoning")
  emit("chunk", "new answer")
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(buffer), "new answer"), true)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buffer, -#draft - 1, -1, false), draft)
  assert(submit(chat))
  MiniTest.expect.equality(first.prompts, { table.concat(prompt, "\n") })
end

T["chat"]["renders later events after undo shifts the prompt boundary"] = function()
  local first = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  local buffer = assert(chat:buffer())
  local undolevels = nvim.api.nvim_get_option_value("undolevels", { buf = buffer })
  nvim.api.nvim_set_option_value("undolevels", -1, { buf = buffer })
  nvim.api.nvim_set_option_value("undolevels", undolevels, { buf = buffer })

  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "first\nsecond" } },
  })
  nvim.wait(20)
  nvim.api.nvim_buf_call(buffer, function()
    nvim.cmd.undo()
  end)
  nvim.api.nvim_buf_set_lines(buffer, -2, -1, false, { "> recovered draft" })

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file" },
  })
  nvim.wait(20)
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(buffer), "    Read file  Unknown"), true)

  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "after undo" } },
  })
  nvim.wait(20)
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(buffer), "after undo"), true)

  local submit
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(buffer, "i")) do
    if mapping.lhs == "<CR>" then
      submit = mapping.callback
    end
  end
  assert(type(submit) == "function")
  nvim.api.nvim_buf_call(buffer, submit)
  assert(nvim.wait(1000, function()
    return #first.prompts == 1
  end, 10))
  MiniTest.expect.equality(first.prompts, { "recovered draft" })
  chat:dispose()
end

T["chat"]["Markdown export"] = MiniTest.new_set({ parametrize = { { true }, { false } } })
T["chat"]["Markdown export"]["preserves pipe tables from replayed turns"] = function(highlighting)
  local session = fake_session("table-export", "claude")
  session.state.source = "loaded"
  session.state.status = "starting"
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = highlighting }))
  local path = nvim.fn.tempname()
  MiniTest.finally(function()
    chat:dispose()
    session:dispose()
    nvim.fn.delete(path)
  end)
  assert(chat:attach(session))
  local reply = "| a | b |\n| --- | --- |\n| long cell | 中 |"
  session:emit({
    type = "user_chunk",
    session_id = "table-export",
    data = { content = { type = "text", text = "previous prompt" } },
  })
  session:emit({ type = "chunk", session_id = "table-export", data = { content = { type = "text", text = reply } } })
  session.state.status = "ready"
  session:emit({ type = "state_changed", session_id = "table-export", data = { status = "ready" } })
  assert(nvim.wait(1000, function()
    return table.concat(buffer_lines(chat:buffer()), "\n"):find("> previous prompt\n\n" .. reply, 1, true) ~= nil
  end))
  local exported = false
  assert(chat:to_markdown(nil, path, function(written, err)
    exported = written == path and err == nil
  end))
  assert(nvim.wait(1000, function()
    return exported
  end))
  MiniTest.expect.equality(table.concat(nvim.fn.readfile(path), "\n"):find(reply, 1, true) ~= nil, true)
end

T["chat"]["renders session events and forwards slash prompts"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  submit(chat, "/compact")
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "hello **" } },
  })
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "world**" } },
  })
  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-1", status = "completed" },
  })
  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) == 11
  end, 1)

  MiniTest.expect.equality(first.prompts, { "/compact" })
  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "> /compact",
      "",
      "hello **world**",
      "",
      "    Completed Read file",
      "> ",
    })
  )

  chat:dispose()
end

T["chat"]["folds completed parallel tool runs when superseded"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  for index = 1, 3 do
    first:emit({
      type = "tool_call_started",
      session_id = "session-1",
      data = { toolCallId = "tool-" .. index, title = "Terminal" },
    })
    first:emit({
      type = "tool_call_started",
      session_id = "session-1",
      data = { toolCallId = "tool-" .. index, title = "Read file " .. index },
    })
  end
  for _, index in ipairs({ 2, 3, 1 }) do
    first:emit({
      type = "tool_call_finished",
      session_id = "session-1",
      data = { toolCallId = "tool-" .. index, status = "completed" },
    })
  end
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "done" } },
  })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "done")
  end, 1)

  -- Each toolCallId got two "tool_call_started" frames (a placeholder title,
  -- then the real one): the second must update the same row rather than
  -- append a duplicate, so completion still folds a clean 3-line run.
  local lines = buffer_lines(chat:buffer())
  MiniTest.expect.equality(lines[6], "    Completed Read file 1")
  MiniTest.expect.equality(lines[7], "    Completed Read file 2")
  MiniTest.expect.equality(lines[8], "    Completed Read file 3")
  MiniTest.expect.equality({ fold_range(6) }, { 6, 8 })
  chat:dispose()
end

T["chat"]["keeps long tool runs bounded while inspection and export retain the full title"] = function()
  local session = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local buf = assert(chat:buffer())
  local prefix = string.rep("x", 99) .. "界"
  local title = prefix .. string.rep("call(1,2,{foo=3})", 100) .. "end-of-title"
  local function tool(kind, id, label, status, input)
    session:emit({
      type = kind,
      session_id = "session-1",
      data = { toolCallId = id, title = label, status = status, rawInput = input },
    })
  end
  -- Live starts, a completed replay call, and a late replacement all write
  -- into the same Markdown tree. Hiding oversized rows in a fold is too late.
  tool("tool_call_started", "a", title)
  tool("tool_call_finished", "b", title, "completed", { path = "original.lua" })
  tool("tool_call_finished", "c", prefix, "completed")
  assert(nvim.wait(1000, function()
    return nvim.api.nvim_buf_line_count(buf) >= 9
  end, 5))
  local lines = buffer_lines(buf)
  MiniTest.expect.equality(lines[6], "    " .. prefix .. "…  Unknown")
  MiniTest.expect.equality(lines[7], "    Completed " .. prefix .. "…")
  MiniTest.expect.equality(lines[8], "    Completed " .. prefix)
  tool("tool_call_finished", "a", nil, "completed")
  tool("tool_call_finished", "b", "new " .. title, "completed")
  session:emit({ type = "chunk", session_id = "session-1", data = { text = "done" } })
  assert(nvim.wait(1000, function()
    return nvim.tbl_contains(buffer_lines(buf), "done")
  end, 5))
  lines = buffer_lines(buf)
  MiniTest.expect.equality(lines[6], "    Completed " .. prefix .. "…")
  MiniTest.expect.equality(lines[7], "    Completed new " .. string.rep("x", 96) .. "…")
  MiniTest.expect.equality({ fold_range(6) }, { 6, 8 })
  local full = require("louiselm.session.transcript").render(session.transcript:snapshot(), session:inspect())
  assert(full:find("new " .. title, 1, true))
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  nvim.cmd("normal! zo")
  assert(chat:inspect_tool())
  assert(table.concat(buffer_lines(nvim.api.nvim_get_current_buf()), "\n"):find(title, 1, true))
  nvim.api.nvim_win_close(0, true)
  nvim.api.nvim_win_set_cursor(0, { 7, 0 })
  assert(chat:inspect_tool())
  local payload = table.concat(buffer_lines(nvim.api.nvim_get_current_buf()), "\n")
  assert(payload:find("new " .. title, 1, true), "missing replacement title")
  assert(payload:find("original.lua", 1, true), "lost original input")
  nvim.api.nvim_win_close(0, true)
end

T["chat"]["folds a trailing completed tool run at turn end"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  for index = 1, 3 do
    first:emit({
      type = "tool_call_started",
      session_id = "session-1",
      data = { toolCallId = "tool-" .. index },
    })
    first:emit({
      type = "tool_call_finished",
      session_id = "session-1",
      data = { toolCallId = "tool-" .. index, status = "completed" },
    })
  end
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) >= 9
  end, 1)

  MiniTest.expect.equality({ fold_range(6) }, { 6, 8 })
  chat:dispose()
end

T["chat"]["does not fold failed or active tool calls"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "failed" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "failed", status = "failed" },
  })
  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "active" },
  })
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "done" } },
  })
  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) >= 9
  end, 1)

  for line = 6, #buffer_lines(chat:buffer()) do
    MiniTest.expect.equality({ fold_range(line) }, { -1, -1 })
  end
  chat:dispose()
end

T["chat"]["folds the reasoning header and its content between the prompt and the answer"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  submit(chat, "solve")
  first:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "**step one**" } },
  })
  first:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "**step two**" } },
  })
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "answer" } },
  })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "answer")
  end, 1)

  local lines = buffer_lines(chat:buffer())
  local header = assert(
    (function()
      for index, line in ipairs(lines) do
        if line == "[thinking]" then
          return index
        end
      end
      return nil
    end)(),
    "reasoning header rendered"
  )
  MiniTest.expect.equality(lines[header + 1], "**step one****step two**")
  MiniTest.expect.equality(lines[header + 2], "")
  MiniTest.expect.equality(lines[header + 3], "answer")
  -- Neovim cannot close a single-line fold, so the header folds together with
  -- its content; the closed fold's default foldtext renders the header line.
  MiniTest.expect.equality({ fold_range(header) }, { header, header + 1 })
  MiniTest.expect.equality({ fold_range(header + 1) }, { header, header + 1 })
  chat:dispose()
end

T["chat"]["closes the reasoning fold at turn end even without an answer"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  submit(chat, "solve")
  first:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "mulling it over" } },
  })
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    local lines = buffer_lines(chat:buffer())
    local header
    for index, line in ipairs(lines) do
      if line == "[thinking]" then
        header = index
        break
      end
    end
    return header ~= nil and select(2, fold_range(header + 1)) == header + 1
  end, 1)

  local lines = buffer_lines(chat:buffer())
  local header
  for index, line in ipairs(lines) do
    if line == "[thinking]" then
      header = index
      break
    end
  end
  assert(header ~= nil, "reasoning header rendered")
  MiniTest.expect.equality(lines[header + 1], "mulling it over")
  MiniTest.expect.equality({ fold_range(header + 1) }, { header, header + 1 })
  chat:dispose()
end

T["chat"]["toggles a reasoning fold repeatedly at the same cursor"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  submit(chat, "solve")
  first:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "mulling it over" } },
  })
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "[thinking]") and select(2, fold_range(6)) == 7
  end, 1)

  local header = assert(
    (function()
      for index, line in ipairs(buffer_lines(chat:buffer())) do
        if line == "[thinking]" then
          return index
        end
      end
    end)(),
    "reasoning header rendered"
  )
  nvim.api.nvim_win_set_cursor(0, { header, 0 })

  nvim.cmd("normal! za")
  MiniTest.expect.equality({ fold_range(header) }, { -1, -1 })
  MiniTest.expect.equality(buffer_lines(chat:buffer())[header], "[thinking]")

  local toggled, toggle_error = pcall(nvim.cmd, "normal! za")
  MiniTest.expect.equality(toggled, true)
  MiniTest.expect.equality(toggle_error, "")
  MiniTest.expect.equality({ fold_range(header) }, { header, header + 1 })
  MiniTest.expect.equality(buffer_lines(chat:buffer())[header], "[thinking]")
  chat:dispose()
end

T["chat"]["does not error when za hits an active reasoning header"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  submit(chat, "solve")
  first:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "still thinking" } },
  })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "[thinking]")
  end, 1)

  local header = assert(
    (function()
      for index, line in ipairs(buffer_lines(chat:buffer())) do
        if line == "[thinking]" then
          return index
        end
      end
    end)(),
    "reasoning header rendered"
  )
  nvim.api.nvim_win_set_cursor(0, { header, 0 })
  nvim.v.errmsg = ""
  local toggled = pcall(nvim.cmd, "normal za")
  MiniTest.expect.equality(toggled, true)
  MiniTest.expect.equality(nvim.v.errmsg, "")
  MiniTest.expect.equality(buffer_lines(chat:buffer())[header], "[thinking]")
  chat:dispose()
end

T["chat"]["leaves no reasoning fold for agents that never emit thought chunks"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  submit(chat, "solve")
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "answer" } },
  })
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "answer")
  end, 1)

  for _, line in ipairs(buffer_lines(chat:buffer())) do
    MiniTest.expect.equality(line == "[thinking]", false)
  end
  chat:dispose()
end

T["chat"]["folds each reasoning paragraph separately around tool calls"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  submit(chat, "solve")
  first:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "before the tool" } },
  })
  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-1", status = "completed" },
  })
  first:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "after the tool" } },
  })
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "answer" } },
  })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "answer")
  end, 1)

  local lines = buffer_lines(chat:buffer())
  local headers = {}
  for index, line in ipairs(lines) do
    if line == "[thinking]" then
      headers[#headers + 1] = index
    end
  end
  MiniTest.expect.equality(#headers, 2)
  local first_header, second_header = headers[1], headers[2]
  MiniTest.expect.equality(lines[first_header + 1], "before the tool")
  MiniTest.expect.equality({ fold_range(first_header) }, { first_header, first_header + 1 })
  MiniTest.expect.equality({ fold_range(first_header + 1) }, { first_header, first_header + 1 })
  -- The tool line sits between the two paragraphs and stays outside both folds.
  MiniTest.expect.equality(lines[first_header + 2], "")
  MiniTest.expect.equality(lines[first_header + 3], "    Completed Read file")
  MiniTest.expect.equality({ fold_range(first_header + 3) }, { -1, -1 })
  MiniTest.expect.equality(lines[second_header + 1], "after the tool")
  MiniTest.expect.equality({ fold_range(second_header) }, { second_header, second_header + 1 })
  MiniTest.expect.equality({ fold_range(second_header + 1) }, { second_header, second_header + 1 })
  MiniTest.expect.equality(lines[second_header + 3], "answer")
  chat:dispose()
end

T["chat"]["coalesces a four-chunk post-tool reasoning run into one header"] = function()
  -- Characterization test for louiselm-6ze7. The filed defect rendered one
  -- `[thinking]` header per reasoning chunk after a completed tool call, and
  -- fragmented the following answer one word per line. It no longer reproduces,
  -- and no code change was ever made against it, so this test does not fail
  -- first -- it pins the wire shape that provoked it so a silent return is
  -- caught.
  --
  -- Shape captured from codex/01a04106-62aa-71e1-a127-82a02a8be68f: two thought
  -- chunks before any tool, a completed tool call, two more, a second completed
  -- tool call, then a run of four adjacent thought chunks whose text lengths
  -- alternate 2/43/2/40 -- the 2-length frames are bold markers split across
  -- frames, which is what made each chunk look like a paragraph of its own.
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  local function thought(text)
    first:emit({
      type = "thought_chunk",
      session_id = "session-1",
      data = { content = { type = "text", text = text } },
    })
  end

  local function tool(id)
    first:emit({
      type = "tool_call_started",
      session_id = "session-1",
      data = { toolCallId = id, title = "Read file" },
    })
    first:emit({
      type = "tool_call_finished",
      session_id = "session-1",
      data = { toolCallId = id, status = "completed" },
    })
  end

  submit(chat, "which rule is easiest to violate")
  thought("**")
  thought("Reading the contract before deciding")
  tool("tool-1")
  thought("**")
  thought("Checking which rules an agent skips")
  tool("tool-2")
  -- The run that produced four headers in the filed report.
  thought("**")
  thought("Weighing the claim rule against the two rejected")
  thought("**")
  thought("Settling on the one that fails silently")
  -- The answer arrived as many small chunks; the report showed them one per line.
  for _, fragment in ipairs({ "The ", "claim ", "rule ", "is ", "the ", "one." }) do
    first:emit({
      type = "chunk",
      session_id = "session-1",
      data = { content = { type = "text", text = fragment } },
    })
  end
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "The claim rule is the one.")
  end, 1)

  local lines = buffer_lines(chat:buffer())
  local headers = {}
  for index, line in ipairs(lines) do
    if line == "[thinking]" then
      headers[#headers + 1] = index
    end
  end
  -- Three reasoning paragraphs, not one header per chunk: the defect rendered
  -- four headers for the final run alone.
  MiniTest.expect.equality(#headers, 3)

  local last = headers[3]
  MiniTest.expect.equality(
    lines[last + 1],
    "**Weighing the claim rule against the two rejected**Settling on the one that fails silently"
  )

  -- The answer is one unfragmented line, with no blank lines interleaved
  -- between its fragments.
  local answer
  for index, line in ipairs(lines) do
    if line == "The claim rule is the one." then
      answer = index
      break
    end
  end
  MiniTest.expect.equality(answer ~= nil, true)
  MiniTest.expect.equality(lines[answer + 1] == nil or lines[answer + 1] == "", true)
  chat:dispose()
end

T["chat"]["rebuilds a reasoning fold that something else silently dropped mid-replay"] = function()
  -- Regression for louiselm-9wjm: live introspection of a resumed Session
  -- found recorded fold ranges with no corresponding real Neovim fold --
  -- something outside this module's control (observed with a global
  -- nvim-ufo fold provider active) had dropped manual folds it did not
  -- create. `apply_thought_folds` used to trust a monotonically increasing
  -- "already installed" counter, which has no way to notice or recover from
  -- that. It now rescans every recorded range on each call and reinstalls
  -- whichever ones are not currently a real closed fold.
  local restored = fake_session("session-1", "claude")
  restored.state.source = "loaded"
  restored.state.status = "starting"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(restored))
  local window = nvim.api.nvim_get_current_win()

  local function thought(text)
    restored:emit({
      type = "thought_chunk",
      session_id = "session-1",
      data = { content = { type = "text", text = text } },
    })
  end

  local function tool(id)
    restored:emit({
      type = "tool_call_started",
      session_id = "session-1",
      data = { toolCallId = id, title = "Read file" },
    })
    restored:emit({
      type = "tool_call_finished",
      session_id = "session-1",
      data = { toolCallId = id, status = "completed" },
    })
  end

  restored:emit({
    type = "user_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "solve" } },
  })
  thought("replayed paragraph one")
  tool("tool-1")
  nvim.wait(50, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "[thinking]")
  end, 1)
  local first_header
  for index, line in ipairs(buffer_lines(chat:buffer())) do
    if line == "[thinking]" then
      first_header = index
    end
  end
  assert(first_header ~= nil, "first reasoning header rendered")
  MiniTest.expect.equality({ fold_range(first_header + 1) }, { first_header, first_header + 1 })
  -- Simulate whatever external actor dropped the fold live: delete every
  -- fold in the window without going through this module at all.
  nvim.api.nvim_win_call(window, function()
    nvim.cmd("normal! zE")
  end)
  MiniTest.expect.equality({ fold_range(first_header + 1) }, { -1, -1 })

  thought("replayed paragraph two")
  restored:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "replayed answer" } },
  })
  restored:emit({ type = "state_changed", session_id = "session-1", data = { status = "ready" } })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "replayed answer")
  end, 1)

  local lines = buffer_lines(chat:buffer())
  local headers = {}
  for index, line in ipairs(lines) do
    if line == "[thinking]" then
      headers[#headers + 1] = index
    end
  end
  MiniTest.expect.equality(#headers, 2)
  for _, header in ipairs(headers) do
    MiniTest.expect.equality({ fold_range(header) }, { header, header + 1 })
    MiniTest.expect.equality({ fold_range(header + 1) }, { header, header + 1 })
    -- Idempotent, not nested: exactly one fold level at the content line.
    MiniTest.expect.equality(nvim.fn.foldlevel(header + 1), 1)
  end

  -- Reasoning produced after resume must keep folding normally too.
  restored:emit({
    type = "user_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "another question" } },
  })
  thought("live paragraph after resume")
  restored:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    local refreshed = buffer_lines(chat:buffer())
    return nvim.tbl_contains(refreshed, "live paragraph after resume")
  end, 1)

  lines = buffer_lines(chat:buffer())
  local live_header
  for index, line in ipairs(lines) do
    if line == "[thinking]" and index > headers[2] then
      live_header = index
    end
  end
  assert(live_header ~= nil, "post-resume reasoning header rendered")
  MiniTest.expect.equality({ fold_range(live_header + 1) }, { live_header, live_header + 1 })
  chat:dispose()
end

T["chat"]["schedules compaction display and inspection and ignores queued updates after disposal"] = function()
  local first = fake_session("session-1", "arbitrary")
  first.state.compactions = {}
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  local buffer = chat:buffer()
  local before = buffer_lines(buffer)
  local bar_before = nvim.api.nvim_get_option_value("winbar", { win = 0 })
  local timer = assert(nvim.uv.new_timer())
  local observed_fast, unchanged
  timer:start(0, 0, function()
    observed_fast = nvim.in_fast_event()
    first.state.compactions[1] = { id = "c", status = "completed" }
    first:emit({
      type = "compaction_updated",
      session_id = "session-1",
      data = { id = "c", status = "completed", summary = { { type = "text", text = "retained decisions" } } },
    })
    timer:stop()
    timer:close()
  end)
  unchanged = nvim.deep_equal(buffer_lines(buffer), before)
  assert(nvim.wait(1000, function()
    return #buffer_lines(buffer) > #before
  end, 1))
  MiniTest.expect.equality(observed_fast, true)
  MiniTest.expect.equality(unchanged, true)
  MiniTest.expect.equality(bar_before:find("compact", 1, true), nil)
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("compact ×1", 1, true) ~= nil,
    true
  )
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  assert(chat:inspect_tool())
  local inspector = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(table.concat(buffer_lines(inspector), "\n"):find("retained decisions", 1, true) ~= nil, true)
  first:emit({ type = "compaction_updated", session_id = "session-1", data = { id = "late", status = "in_progress" } })
  chat:dispose()
  nvim.wait(20, function()
    return false
  end, 1)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(inspector), false)
end

T["chat"]["winbar counts replayed compactions once and isolates Session counts"] = function()
  local first = fake_session("session-1", "one")
  first.state.source = "loaded"
  first.state.compactions = {}
  local second = fake_session("session-2", "two")
  second.state.compactions = { { id = "other", status = "completed" }, { id = "another", status = "completed" } }
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  local function bar()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 })
  end
  -- Synthetic terminal-first replay and enrichment; Session snapshots own unique IDs.
  first.state.compactions[1] = { id = "replayed", status = "completed" }
  first:emit({ type = "compaction_updated", session_id = "session-1", data = first.state.compactions[1] })
  assert(nvim.wait(1000, function()
    return bar():find("compact ×1", 1, true) ~= nil
  end, 1))
  first.state.compactions[1].meta = { enriched = true }
  first:emit({ type = "compaction_updated", session_id = "session-1", data = first.state.compactions[1] })
  assert(chat:attach(second))
  MiniTest.expect.equality(bar():find("compact ×2", 1, true) ~= nil, true)
  nvim.wait(20, function()
    return false
  end, 1)
  assert(chat:switch("session-1"))
  MiniTest.expect.equality(bar():find("compact ×1", 1, true) ~= nil, true)
  first.state.compactions[2] = { id = "live", status = "completed" }
  first:emit({ type = "compaction_updated", session_id = "session-1", data = first.state.compactions[2] })
  assert(nvim.wait(1000, function()
    return bar():find("compact ×2", 1, true) ~= nil
  end, 1))
end

T["chat"]["late compaction patches do not split a replayed user turn"] = function()
  local source = fake_session("source", "generic")
  source.state.source = "loaded"
  source.state.status = "starting"
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(source))
  for _, message in ipairs({
    { type = "compaction_updated", data = { id = "c", status = "completed" } },
    { type = "user_chunk", data = { text = "part one" } },
    { type = "compaction_updated", data = { id = "c", status = "completed", meta = { enriched = true } } },
    { type = "user_chunk", data = { text = "part two" } },
  }) do
    message.session_id = "source"
    source:emit(message)
  end
  nvim.wait(30, function()
    return false
  end, 1)
  MiniTest.expect.equality(chat.views.source.replay_turn, 1)
end

T["chat"]["inspects finished and active tool payloads from their lines"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file", rawInput = { path = "init.lua" } },
  })
  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) >= 7
  end, 1)
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  assert(chat:inspect_tool())
  local active_buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(table.concat(buffer_lines(active_buffer), "\n"):find("init.lua", 1, true) ~= nil, true)
  nvim.api.nvim_win_close(0, true)

  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-1", status = "completed", rawOutput = { stdout = "ok" } },
  })
  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[6] == "    Completed Read file"
  end, 1)
  nvim.api.nvim_set_current_buf(chat:buffer())
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  assert(chat:inspect_tool())
  local finished_buffer = nvim.api.nvim_get_current_buf()
  local finished = table.concat(buffer_lines(finished_buffer), "\n")
  MiniTest.expect.equality(finished:find("init.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(finished:find("ok", 1, true) ~= nil, true)
  nvim.api.nvim_win_close(0, true)

  nvim.api.nvim_set_current_buf(chat:buffer())
  nvim.api.nvim_win_set_cursor(0, { 1, 0 })
  local inspected, inspect_error = chat:inspect_tool()
  MiniTest.expect.equality(inspected, false)
  MiniTest.expect.equality(inspect_error, "cursor is not on a tool-call line")
  chat:dispose()
end

T["chat"]["tool inspection from another window points back to the current Chat"] = function()
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(fake_session("tools", "mock")))
  nvim.cmd.vnew()
  local window = nvim.api.nvim_get_current_win()
  MiniTest.finally(function()
    nvim.api.nvim_win_close(window, true)
    chat:dispose()
  end)
  MiniTest.expect.equality({ chat:inspect_tool() }, { false, "put the cursor on a tool-call line in the current Chat" })
end

T["chat"]["closes the tool inspector with q, matching Beads' close key"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file", rawInput = { path = "init.lua" } },
  })
  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) >= 7
  end, 1)
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  assert(chat:inspect_tool())
  local inspector_buffer = nvim.api.nvim_get_current_buf()

  local close
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(inspector_buffer, "n")) do
    if mapping.lhs == "q" then
      close = mapping.callback
    end
  end
  assert(type(close) == "function", "tool inspector has no q mapping")
  close()

  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(inspector_buffer), false)
  chat:dispose()
end

T["chat"]["inspects MCP configuration without ACP options in every Session state"] = function()
  for _, case in ipairs({
    { session = "starting", status = "configured" },
    { session = "ready", status = "sent" },
    { session = "prompting", status = "sent" },
    { session = "error", status = "rejected", error = "Agent does not support HTTP MCP server docs" },
  }) do
    local session = fake_session("mcp-" .. case.session, "generic")
    session.state.status = case.session
    session.state.mcp = {
      servers = {
        { name = "audit", transport = "stdio", command = "private-command", env = { TOKEN = "secret" } },
        { name = "docs", transport = "http", url = "https://private.example", headers = { TOKEN = "secret" } },
      },
      status = case.status,
      error = case.error,
    }
    session.state.error = "private upstream failure"
    local chat = assert(Chat.new(fake_api()))
    MiniTest.finally(function()
      chat:dispose()
    end)
    assert(chat:attach(session))
    assert(chat:inspect_mcp())
    local buffer = nvim.api.nvim_get_current_buf()
    local expected = {
      "MCP servers",
      "Status: " .. case.status,
      "",
      "audit (stdio)",
      "docs (http)",
    }
    if case.error ~= nil then
      expected[#expected + 1] = ""
      expected[#expected + 1] = "Error: " .. case.error
    end
    expected[#expected + 1] = ""
    expected[#expected + 1] = "Configuration snapshot only; the Agent manages connections and tools."
    MiniTest.expect.equality(buffer_lines(buffer), expected)
    MiniTest.expect.equality(nvim.api.nvim_get_option_value("modifiable", { buf = buffer }), false)
    chat:dispose()
    MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
  end
end

T["chat"]["MCP inspection handles no servers and reopens with the latest snapshot"] = function()
  local session = fake_session("mcp-empty", "generic")
  session.state.mcp = { servers = {}, status = "disabled" }
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  MiniTest.expect.equality({ chat:inspect_mcp() }, { false, "no chat session is attached" })
  assert(chat:attach(session))
  assert(chat:inspect_mcp())
  local empty = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(buffer_lines(empty), {
    "MCP servers",
    "Status: disabled",
    "",
    "No LouiseLM-supplied MCP servers.",
    "",
    "Configuration snapshot only; the Agent manages connections and tools.",
  })
  session.state.mcp = { servers = { { name = "audit", transport = "stdio" } }, status = "sent" }
  MiniTest.expect.equality(buffer_lines(empty)[2], "Status: disabled")
  local close
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(empty, "n")) do
    if mapping.lhs == "q" then
      close = mapping.callback
    end
  end
  assert(type(close) == "function", "MCP inspector has no q mapping")
  close()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(empty), false)
  assert(chat:inspect_mcp())
  local current = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(buffer_lines(current)[2], "Status: sent")
  MiniTest.expect.equality(buffer_lines(current)[4], "audit (stdio)")
  chat:dispose()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(current), false)
  MiniTest.expect.equality({ chat:inspect_mcp() }, { false, "chat UI is disposed" })
end

T["chat"]["marks image tool results with the raw-payload fallback"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Generate image" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = {
      toolCallId = "tool-1",
      status = "completed",
      content = {
        { type = "content", content = { type = "image", data = "aGVsbG8=", mimeType = "image/png" } },
      },
    },
  })

  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[6] == "    Completed Generate image · image result — use :LouiselmInspectTool"
  end, 1)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer())[6],
    "    Completed Generate image · image result — use :LouiselmInspectTool"
  )
  chat:dispose()
end

T["chat"]["renders a terminal task-complete result inline"] = function()
  local first = fake_session("session-1", "copilot")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "task_complete" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = {
      toolCallId = "tool-1",
      status = "completed",
      rawOutput = { content = "Conclusion" },
    },
  })
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })

  nvim.wait(100, function()
    return table.concat(buffer_lines(chat:buffer()), "\n"):find("Conclusion", 1, true) ~= nil
  end, 1)

  MiniTest.expect.equality(buffer_lines(chat:buffer())[6], "    Completed task_complete")
  MiniTest.expect.equality(table.concat(buffer_lines(chat:buffer()), "\n"):find("Conclusion", 1, true) ~= nil, true)
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  assert(chat:inspect_tool())
  MiniTest.expect.equality(table.concat(buffer_lines(0), "\n"):find("Conclusion", 1, true) ~= nil, true)
  nvim.api.nvim_win_close(0, true)
  chat:dispose()
end

T["chat"]["renders a distinct terminal task-complete result before a later assistant chunk"] = function()
  local first = fake_session("session-1", "copilot")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = {
      toolCallId = "tool-1",
      title = "task_complete",
      status = "completed",
      rawOutput = { content = "Terminal conclusion" },
    },
  })
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Assistant conclusion" } },
  })
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })

  nvim.wait(100, function()
    return table.concat(buffer_lines(chat:buffer()), "\n"):find("Assistant conclusion", 1, true) ~= nil
  end, 1)

  local rendered = table.concat(buffer_lines(chat:buffer()), "\n")
  MiniTest.expect.equality(rendered:find("Assistant conclusion", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("Terminal conclusion", 1, true) ~= nil, true)
  chat:dispose()
end

T["chat"]["flushes a terminal task-complete result that arrives after turn_done"] = function()
  local first = fake_session("session-1", "copilot")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "task_complete" },
  })
  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = {
      toolCallId = "tool-1",
      status = "completed",
      rawOutput = { content = "Late conclusion" },
    },
  })

  nvim.wait(100, function()
    return table.concat(buffer_lines(chat:buffer()), "\n"):find("Late conclusion", 1, true) ~= nil
  end, 1)

  MiniTest.expect.equality(
    table.concat(buffer_lines(chat:buffer()), "\n"):find("Late conclusion", 1, true) ~= nil,
    true
  )
  chat:dispose()
end

T["chat"]["renders a distinct terminal task-complete result arriving after turn_done"] = function()
  -- Observed in copilot/c16c463b-0564-4e67-bbf3-792be466dbb7: progress prose
  -- preceded a longer, distinct task_complete answer that arrived after turn_done.
  local first = fake_session("session-1", "copilot")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Progress update" } },
  })
  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "task_complete" },
  })
  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = {
      toolCallId = "tool-1",
      status = "completed",
      rawOutput = { content = "Final answer" },
    },
  })

  nvim.wait(100, function()
    return table.concat(buffer_lines(chat:buffer()), "\n"):find("Final answer", 1, true) ~= nil
  end, 1)

  local rendered = table.concat(buffer_lines(chat:buffer()), "\n")
  MiniTest.expect.equality(rendered:find("Progress update", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("Final answer", 1, true) ~= nil, true)
  chat:dispose()
end

T["chat"]["does not repeat a terminal task-complete result arriving after turn_done"] = function()
  local first = fake_session("session-1", "copilot")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Final answer" } },
  })
  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "task_complete" },
  })
  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = {
      toolCallId = "tool-1",
      status = "completed",
      rawOutput = { content = "Final answer" },
    },
  })

  nvim.wait(100, function()
    return table.concat(buffer_lines(chat:buffer()), "\n"):find("Final answer", 1, true) ~= nil
  end, 1)

  local rendered = table.concat(buffer_lines(chat:buffer()), "\n")
  local _, occurrences = rendered:gsub("Final answer", "")
  MiniTest.expect.equality(occurrences, 1)
  chat:dispose()
end

T["chat"]["shows skill status and keeps slash prompts when skills are off"] = function()
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "off"
  local chat = assert(Chat.new(fake_api(), {
    skills = {
      {
        name = "grill-me",
        description = "Stress test",
        path = "/skills/grill-me/SKILL.md",
        content = "skill",
        explicit_only = false,
      },
    },
  }))
  assert(chat:attach(first))

  assert(submit(chat, "/compact"))
  local picked, pick_error = chat:pick_skill()

  MiniTest.expect.equality(first.prompts, { "/compact" })
  MiniTest.expect.equality(buffer_lines(chat:buffer())[2], "Session: status=ready · display=Your turn · skills=off")
  MiniTest.expect.equality(picked, false)
  MiniTest.expect.equality(
    pick_error,
    "skill picker is disabled; set skills.policy or the Agent's skills.policy before creating a Session; run :checkhealth louiselm"
  )
  chat:dispose()
end

T["chat"]["reports an empty picker catalog without blocking a native session"] = function()
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  local picked, pick_error = chat:pick_skill()

  MiniTest.expect.equality(picked, false)
  MiniTest.expect.equality(pick_error, "no chat skills configured")
  MiniTest.expect.equality(
    buffer_lines(chat:buffer())[2],
    "Session: status=ready · display=Your turn · skills=native"
  )
  chat:dispose()
end

T["chat"]["refreshes relative skill paths from the session working directory for each picker"] = function()
  local workspace = nvim.fn.tempname()
  local skill_root = nvim.fs.joinpath(workspace, "skills")
  local function write_skill(name)
    local directory = nvim.fs.joinpath(skill_root, name)
    assert(nvim.fn.mkdir(directory, "p") == 1)
    assert(
      nvim.fn.writefile(
        { "---", "name: " .. name, "description: " .. name, "---" },
        nvim.fs.joinpath(directory, "SKILL.md")
      ) == 0
    )
  end
  write_skill("first")
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.working_dir = workspace
  local chat = assert(Chat.new(fake_api(), { skill_paths = { "skills" } }))
  assert(chat:attach(first))
  local original_select = nvim.ui.select
  local catalogs = {}
  nvim.ui.select = function(items, _, callback)
    catalogs[#catalogs + 1] = nvim.tbl_map(function(skill)
      return skill.name
    end, items)
    callback(nil)
  end

  assert(chat:pick_skill())
  write_skill("second")
  assert(chat:pick_skill())

  nvim.ui.select = original_select
  MiniTest.expect.equality(catalogs, { { "first" }, { "first", "second" } })
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["deduplicates the summary warning while picker diagnostics stay unchanged"] = function()
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.working_dir = "/workspace"
  local chat = assert(Chat.new(fake_api(), { skill_paths = { "missing-one", "missing-two" } }))
  assert(chat:attach(first))
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)

  local first_started, first_error = chat:pick_skill()
  local second_started, second_error = chat:pick_skill()

  rawset(nvim, "notify", original_notify)
  MiniTest.expect.equality(first_started, false)
  MiniTest.expect.equality(first_error, "no chat skills configured")
  MiniTest.expect.equality(second_started, false)
  MiniTest.expect.equality(second_error, "no chat skills configured")
  MiniTest.expect.equality(notifications, {
    {
      message = "louiselm: skill discovery found 2 issue(s); run :checkhealth louiselm for details",
      level = nvim.log.levels.WARN,
    },
  })
  chat:dispose()
end

---@param root string
---@param name string
---@param description string
local function write_skill_file(root, name, description)
  local directory = nvim.fs.joinpath(root, name)
  assert(nvim.fn.mkdir(directory, "p") == 1)
  assert(
    nvim.fn.writefile(
      { "---", "name: " .. name, "description: " .. description, "---" },
      nvim.fs.joinpath(directory, "SKILL.md")
    ) == 0
  )
end

---Stub `vim.ui.select` to pick the first offered item; returns a restorer.
---@return fun()
local function select_first()
  local original_select = nvim.ui.select
  nvim.ui.select = function(select_items, _, callback)
    callback(select_items[1])
  end
  return function()
    nvim.ui.select = original_select
  end
end

---@param session table
---@param workflow? table
---@param api? table
---@param agents? string[]
---@return louiselm.ui.Chat chat
---@return string workspace
local function workflow_chat(session, workflow, api, agents)
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "implementation", "Implement the task")
  local chat = assert(Chat.new(api or fake_api(), {
    agents = agents,
    skills = {
      {
        name = "implementation",
        description = "Implement the task",
        path = nvim.fs.joinpath(workspace, "implementation", "SKILL.md"),
        explicit_only = false,
        phase = { primary = "implementation", secondary = {}, source = "inferred", confidence = 0.5 },
      },
    },
    workflow = workflow,
  }))
  assert(chat:attach(session))
  return chat, workspace
end

---@param feedback string
---@param action "Approve"|"Reject"
local function select_workflow(feedback, action)
  nvim.ui.select = function(items, options, callback)
    if options.prompt == "louiselm workflow feedback: " then
      callback(feedback)
    elseif options.prompt == "louiselm workflow recommendation action: " then
      MiniTest.expect.equality(items, { "Approve", "Reject" })
      callback(action)
    else
      callback(items[1])
    end
  end
end

T["chat"]["sends a native picker's resolved dollar command merged with the task as one text block"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "grill-me", "Stress-test an idea")
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.commands = { { name = "$grill-me", description = "unrelated advertised text" } }
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  assert(chat:attach(first))
  local restore = select_first()

  assert(chat:pick_skill())
  restore()
  MiniTest.expect.equality(buffer_lines(chat:buffer())[6], "> [context: skill: grill-me] ")

  assert(submit(chat, "stress-test this"))

  MiniTest.expect.equality(first.prompts, { "/$grill-me stress-test this" })
  MiniTest.expect.equality(first.prompt_metadata.skill, "grill-me")
  MiniTest.expect.equality(buffer_lines(chat:buffer())[6], "> stress-test this")
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["only the submitted Skill supplies routing metadata, never a later slash command"] = function()
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "inject"
  local chat, workspace = workflow_chat(first, nil)
  MiniTest.finally(function()
    chat:dispose()
    nvim.fn.delete(workspace, "rf")
  end)
  local restore = select_first()
  MiniTest.finally(restore)
  assert(chat:pick_skill())
  assert(submit(chat, "implement"))
  MiniTest.expect.equality(first.prompt_metadata, {
    skill = "implementation",
    phase = { primary = "implementation", secondary = {}, source = "inferred", confidence = 0.5 },
  })
  assert(submit(chat, "next untagged task"))
  MiniTest.expect.equality(first.prompt_metadata, nil)
  assert(chat:pick_skill())
  assert(submit(chat, "/unrelated-command"))
  MiniTest.expect.equality(first.prompt_metadata, nil)
  -- A slash command bypasses the staged selection without consuming it.
  assert(submit(chat, "use the staged Skill"))
  MiniTest.expect.equality(first.prompt_metadata.skill, "implementation")
  assert(chat:pick_skill())
  assert(chat:pick_skill())
  assert(submit(chat, "implementation"))
  MiniTest.expect.equality(first.prompt_metadata, nil)
end

T["chat"]["presents phase recommendations only after a tagged turn completes"] = function()
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "inject"
  local observed
  local approved
  local candidate = {
    action = "continue",
    agent = "claude",
    score = 0.8,
    confidence = 0.9,
    reasons = { "current choice" },
    label = "CONTINUE claude/- · 90% confidence · current choice",
  }
  local workflow = {
    observe = function(_, phase, state, outcome)
      observed = { phase = phase, state = state, outcome = outcome }
      return true
    end,
    feedback = function()
      return true
    end,
    recommend = function(_, phase, state)
      MiniTest.expect.equality(state.status, "ready")
      return { phase = phase, candidates = { candidate } }
    end,
    approve = function(_, value)
      approved = value
      return value
    end,
    clear_pending = function()
      return true
    end,
  }
  local chat, workspace = workflow_chat(first, workflow)
  select_workflow("Skip", "Approve")
  assert(chat:pick_skill())
  assert(submit(chat, "implement it"))

  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return approved ~= nil
  end, 1)
  MiniTest.expect.equality(observed.phase.primary, "implementation")
  MiniTest.expect.equality(observed.outcome, "completed")
  MiniTest.expect.equality(approved.action, "continue")
  local recommendation_line = "[workflow] approved CONTINUE: " .. candidate.label
  local found = false
  for _, line in ipairs(buffer_lines(chat:buffer())) do
    if line == recommendation_line then
      found = true
      break
    end
  end
  MiniTest.expect.equality(found, true)
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["records one-click phase feedback before presenting recommendations"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "implementation", "Implement the task")
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "inject"
  local evidence_path = nvim.fs.joinpath(workspace, "routing-evidence.json")
  local workflow = assert(Workflow.new({ claude = { capabilities = { "coding" } } }, evidence_path))
  local chat = assert(Chat.new(fake_api(), {
    skills = {
      {
        name = "implementation",
        description = "Implement the task",
        path = nvim.fs.joinpath(workspace, "implementation", "SKILL.md"),
        explicit_only = false,
        phase = { primary = "implementation", secondary = {}, source = "inferred", confidence = 0.5 },
      },
    },
    workflow = workflow,
  }))
  assert(chat:attach(first))

  nvim.ui.select = function(items, options, callback)
    if options.prompt == "louiselm workflow feedback: " then
      MiniTest.expect.equality(items, { "Good", "Skip", "Poor" })
      callback("Good")
      return
    end
    callback(options.prompt == "louiselm skill: " and items[1] or nil)
  end
  assert(chat:pick_skill())
  assert(submit(chat, "implement it"))

  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    local evidence = workflow.evidence:evidence()
    return evidence ~= nil and evidence[1] ~= nil and evidence[1].quality == 1
  end, 1)

  local reloaded = assert(Workflow.new({ claude = { capabilities = { "coding" } } }, evidence_path))
  local persisted = assert(reloaded.evidence:evidence())
  local phase_evidence
  for _, record in ipairs(persisted) do
    if record.phase == "implementation" then
      phase_evidence = record
      break
    end
  end
  MiniTest.expect.equality(assert(phase_evidence).agent, "claude")
  MiniTest.expect.equality(phase_evidence.quality, 1)
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["ignores late workflow feedback after disposal"] = function()
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "inject"
  local feedback_callback
  local workflow = {
    observe = function()
      return true
    end,
    feedback = function()
      error("must not record feedback after disposal")
    end,
    recommend = function()
      error("must not recommend after disposal")
    end,
  }
  local chat, workspace = workflow_chat(first, workflow)

  nvim.ui.select = function(items, options, callback)
    if options.prompt == "louiselm workflow feedback: " then
      feedback_callback = callback
      return
    end
    callback(items[1])
  end
  assert(chat:pick_skill())
  assert(submit(chat, "implement it"))
  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return feedback_callback ~= nil
  end, 1)

  assert(chat:dispose())
  feedback_callback("Good")
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["lets the user reject and suppress a routing candidate"] = function()
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "inject"
  local rejected
  local candidate = {
    action = "handoff",
    agent = "codex",
    score = 0.9,
    confidence = 0.8,
    reasons = { "declares coding" },
    label = "HANDOFF codex/- · 80% confidence · declares coding",
  }
  local workflow = {
    observe = function()
      return true
    end,
    feedback = function()
      return true
    end,
    recommend = function(_, phase)
      return { phase = phase, candidates = { candidate } }
    end,
    approve = function()
      error("must not approve a rejected recommendation")
    end,
    reject = function(_, value)
      rejected = value
      return true
    end,
    clear_pending = function()
      return true
    end,
  }
  local chat, workspace = workflow_chat(first, workflow)
  select_workflow("Skip", "Reject")
  assert(chat:pick_skill())
  assert(submit(chat, "implement it"))

  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return rejected ~= nil
  end, 1)

  MiniTest.expect.equality(rejected, candidate)
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["records contextual poor feedback and applies an approved Model change"] = function()
  local first = fake_session("session-1", "claude")
  first.state.status = "starting"
  first.state.skills_policy = "inject"
  first.state.config_options = {
    {
      id = "model",
      name = "Model",
      category = "model",
      type = "select",
      current_value = "sonnet",
      options = {
        { value = "sonnet", name = "Sonnet" },
        { value = "opus", name = "Opus" },
      },
    },
  }
  local feedback
  local candidate = {
    action = "model",
    agent = "claude",
    model = "opus",
    score = 0.9,
    confidence = 0.8,
    reasons = { "better evidence" },
    label = "MODEL claude/opus · 80% confidence · better evidence",
  }
  local workflow = {
    observe = function()
      return true
    end,
    feedback = function(_, phase, state, rating, context)
      feedback = { phase = phase, state = state, rating = rating, context = context }
      return true
    end,
    recommend = function(_, phase)
      return { phase = phase, candidates = { candidate } }
    end,
    approve = function(_, value)
      return value
    end,
    clear_pending = function()
      return true
    end,
  }
  local chat, workspace = workflow_chat(first, workflow)
  first.state.status = "ready"

  select_workflow("Poor", "Approve")
  nvim.ui.input = function(options, callback)
    MiniTest.expect.equality(options.prompt, "louiselm workflow feedback context: ")
    callback("used an unavailable API")
  end
  assert(chat:pick_skill())
  assert(submit(chat, "implement it"))

  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return first.config_changes[1] ~= nil
  end, 1)

  MiniTest.expect.equality(feedback.rating, "poor")
  MiniTest.expect.equality(feedback.context, "used an unavailable API")
  MiniTest.expect.equality(first.config_changes, { { id = "model", value = "opus" } })
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["creates a Handoff Session while retaining the source after approval"] = function()
  local source = fake_session("source", "claude")
  source.state.skills_policy = "inject"
  local target = fake_session("target", "codex")
  local created_agent
  local api = fake_api()
  api.create_session = function(_, agent_name)
    created_agent = agent_name
    return target
  end
  local candidate = {
    action = "handoff",
    agent = "codex",
    score = 0.9,
    confidence = 0.8,
    reasons = { "declares coding" },
    label = "HANDOFF codex/- · 80% confidence · declares coding",
  }
  local workflow = {
    observe = function()
      return true
    end,
    feedback = function()
      return true
    end,
    recommend = function(_, phase)
      return { phase = phase, candidates = { candidate } }
    end,
    approve = function(_, value)
      return value
    end,
    clear_pending = function()
      return true
    end,
  }
  local chat, workspace = workflow_chat(source, workflow, api, { "claude", "codex" })
  select_workflow("Skip", "Approve")
  assert(chat:pick_skill())
  assert(submit(chat, "implement it"))

  source:emit({ type = "turn_done", session_id = "source", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return nvim.api.nvim_buf_get_name(0):match("^louiselm://handoff-source-target$") ~= nil
  end, 1)

  MiniTest.expect.equality(created_agent, "codex")
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(assert(chat:buffer("source"))), true)
  assert(chat:switch("source"))
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["consumes first-prompt context when submitting a Handoff"] = function()
  local source = fake_session("source", "claude")
  source.state.acp_session_id = "source-acp"
  local target = fake_session("target", "codex")
  target.state.skills_policy = "inject"
  local api = fake_api()
  api.create_session = function()
    return target
  end
  local chat = assert(Chat.new(api, {
    agents = { "claude", "codex" },
    skill_catalog = "hidden catalog",
    instructions_context = { label = "AGENTS.md", uri = "file:///repo/AGENTS.md" },
  }))
  assert(chat:attach(source))
  assert(chat:new_session("codex"))

  local buffer = assert(chat:open_handoff(target, "source"))
  fill_takeover_task(buffer, "continue the implementation")
  assert(chat:submit_handoff(buffer))

  local handoff_text = target.prompts[1]
  MiniTest.expect.equality(handoff_text[1], { type = "text", text = "hidden catalog" })
  MiniTest.expect.equality(handoff_text[2], {
    type = "resource_link",
    uri = "file:///repo/AGENTS.md",
    name = "AGENTS.md",
  })
  MiniTest.expect.equality(type(handoff_text[3]), "table")
  MiniTest.expect.equality(handoff_text[3].type, "text")
  MiniTest.expect.equality(
    handoff_text[3].text:find("- takeover task: continue the implementation", 1, true) ~= nil,
    true
  )
  MiniTest.expect.equality(virtual_text(chat:buffer("target")), {})

  assert(submit(chat, "continue"))
  MiniTest.expect.equality(target.prompts[2], "continue")
  chat:dispose()
end

T["chat"]["prefers the dollar form over a colliding bare built-in and sends it alone without a task"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "plan", "Draft an execution plan")
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.commands = {
    { name = "$plan", description = "Draft an execution plan" },
    { name = "plan", description = "Built-in planning mode, unrelated to the skill" },
  }
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  assert(chat:attach(first))
  local restore = select_first()

  assert(chat:pick_skill())
  restore()
  assert(submit(chat))

  MiniTest.expect.equality(first.prompts, { "/$plan" })
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

for _, policy in ipairs({ "native", "inject" }) do
  for _, marker in ipairs({ "", "[context: skill: ponytail-ga] ", "[context: skill: ponytail-gain] " }) do
    T["chat"]["reconciles edited " .. policy .. " skill marker: " .. marker] = function()
      local workspace = nvim.fn.tempname()
      write_skill_file(workspace, "ponytail-gain", "Show measured impact")
      local first = fake_session("session-1", "codex")
      first.state.skills_policy = policy
      first.state.commands = { { name = "$ponytail-gain", description = "Show measured impact" } }
      local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
      MiniTest.finally(function()
        chat:dispose()
        nvim.fn.delete(workspace, "rf")
      end)
      assert(chat:attach(first))
      assert(chat:queue_context({ label = "notes", text = "keep these notes" }))
      local restore = select_first()
      assert(chat:pick_skill())
      restore()
      assert(chat:queue_context({ label = "AGENTS.md", uri = "file:///repo/AGENTS.md" }))

      local kept = marker == "[context: skill: ponytail-gain] "
      nvim.api.nvim_buf_set_lines(chat:buffer(), 5, -1, false, {
        "> [context: notes] " .. marker .. "[context: AGENTS.md] ordinary task",
        "second line",
      })
      assert(submit(chat))

      local expected = { { type = "text", text = "keep these notes" } }
      if kept and policy == "inject" then
        expected[#expected + 1] = {
          type = "text",
          text = table.concat(nvim.fn.readfile(workspace .. "/ponytail-gain/SKILL.md"), "\n") .. "\n",
        }
      end
      expected[#expected + 1] = { type = "resource_link", uri = "file:///repo/AGENTS.md", name = "AGENTS.md" }
      local task = kept and "ordinary task" or (marker .. "ordinary task")
      if kept and policy == "native" then
        task = "/$ponytail-gain " .. task
      end
      expected[#expected + 1] = { type = "text", text = task .. "\nsecond line" }
      MiniTest.expect.equality(first.prompts, { expected })
      assert(submit(chat, "follow-up"))
      MiniTest.expect.equality(first.prompts[2], "follow-up")
    end
  end
end

T["chat"]["editing the draft does not change an accepted Skill instruction"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "ponytail-gain", "Show measured impact")
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.status = "prompting"
  first.state.commands = { { name = "$ponytail-gain", description = "Show measured impact" } }
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  MiniTest.finally(function()
    chat:dispose()
    nvim.fn.delete(workspace, "rf")
  end)
  assert(chat:attach(first))
  local restore = select_first()
  assert(chat:pick_skill())
  restore()
  assert(submit(chat, "original task"))
  assert(nvim.wait(1000, function()
    return #first:queue_inspect().entries == 1
  end, 10))
  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, -1, false, { "> ordinary task" })
  first.state.status = "ready"
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  assert(nvim.wait(1000, function()
    return #first.prompts == 1
  end, 10))
  MiniTest.expect.equality(first.prompts, { "/$ponytail-gain original task" })
  MiniTest.expect.equality(chat.views["session-1"].renderer:prompt_text(), "ordinary task")
end

T["chat"]["staging new context after erasing an injected skill keeps the catalog without restoring the skill"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "ponytail-gain", "Show measured impact")
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "inject"
  local api = fake_api()
  api.create_session = function()
    return first
  end
  local chat = assert(Chat.new(api, { skill_paths = { workspace }, skill_catalog = "hidden catalog" }))
  MiniTest.finally(function()
    chat:dispose()
    nvim.fn.delete(workspace, "rf")
  end)
  assert(chat:new_session("claude"))
  local restore = select_first()
  assert(chat:pick_skill())
  restore()
  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, -1, false, { "> ordinary task", "second line" })
  assert(chat:queue_context({ label = "notes", text = "new notes" }))
  MiniTest.expect.equality(buffer_lines(chat:buffer())[6], "> [context: notes] ordinary task")
  assert(submit(chat))
  MiniTest.expect.equality(first.prompts, {
    {
      { type = "text", text = "hidden catalog" },
      { type = "text", text = "new notes" },
      { type = "text", text = "ordinary task\nsecond line" },
    },
  })
end

T["chat"]["erasing a new attachment leaves the hidden catalog and accepted queue entry intact"] = function()
  local session = fake_session("context", "mock")
  session.state.skills_policy = "inject"
  session.state.status = "prompting"
  local api = fake_api()
  api.create_session = function()
    return session
  end
  local chat = assert(Chat.new(api, { skill_catalog = "hidden catalog" }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:new_session("mock"))
  assert(chat:queue_context({ label = "notes", text = "erased" }))
  local renderer = chat.views.context.renderer
  renderer:replace_prompt("question")
  assert(chat:queue_context({ label = "notes", text = "keep" }))
  assert(submit(chat))
  assert(chat:queue_context({ label = "notes", text = "also erased" }))
  renderer:replace_prompt("draft")
  assert(submit(chat, "explicit"))
  local entries = session:queue_inspect().entries
  MiniTest.expect.equality(entries[1].prompt, {
    { type = "text", text = "hidden catalog" },
    { type = "text", text = "keep" },
    { type = "text", text = "question" },
  })
  MiniTest.expect.equality(entries[2].prompt, "explicit")
  MiniTest.expect.equality(entries[2].contexts, {})
end

T["chat"]["repeat Enter shares only pending admission of the same draft"] = function()
  local session = fake_session("draft", "mock")
  local calls, callbacks, errors = {}, {}, {}
  function session:enqueue(prompt, callback)
    calls[#calls + 1] = prompt
    callbacks[#calls] = callback
    if #calls == 3 then
      return nil, "queue full"
    end
    return true
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  chat.notify_error = function(message)
    errors[#errors + 1] = message
  end
  assert(chat:attach(session))
  assert(chat:submit("first"))
  assert(chat:submit())
  MiniTest.expect.equality(calls, { "first" })
  chat.views.draft.renderer:replace_prompt("edited")
  assert(chat:submit())
  callbacks[1]("accepted")
  assert(chat:submit())
  MiniTest.expect.equality(calls, { "first", "edited" })
  callbacks[2](nil, "write failed")
  MiniTest.expect.equality({ chat:submit() }, { nil, "queue full" })
  assert(chat:submit())
  MiniTest.expect.equality(calls, { "first", "edited", "edited", "edited" })
  MiniTest.expect.equality(errors, { "write failed", "queue full" })
  callbacks[4]("accepted")
  MiniTest.expect.equality(chat.views.draft.renderer:prompt_text(), "")
end

T["chat"]["late admission preserves an ambiguous draft for review"] = function()
  local session = fake_session("context", "mock")
  session.state.status = "prompting"
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:submit("earlier"))
  assert(chat:queue_context({ label = "notes", text = "first" }))
  assert(chat:queue_context({ label = "notes", text = "second" }))
  local renderer = chat.views.context.renderer
  local edited = "[context: notes] next question"
  renderer:replace_prompt(edited)
  assert(nvim.wait(1000, function()
    return #session:queue_inspect().entries == 1
  end, 5))
  MiniTest.expect.equality(session:queue_inspect().entries[1].prompt, "earlier")
  MiniTest.expect.equality(renderer:prompt_text(), edited)
  MiniTest.expect.equality(chat:staged_context()[session].contexts, 2)
end

T["chat"]["strips staged chips only once when the task itself starts with the same text"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:queue_context({ label = "notes", text = "notes body" }))
  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, -1, false, {
    "> [context: notes] [context: notes] explain this literal marker",
  })
  assert(submit(chat))
  MiniTest.expect.equality(first.prompts, {
    {
      { type = "text", text = "notes body" },
      { type = "text", text = "[context: notes] explain this literal marker" },
    },
  })
end

T["chat"]["notifies and preserves the prompt and chip when the advertised command disappears before submission"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "grill-me", "Stress-test an idea")
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.commands = { { name = "$grill-me", description = "x" } }
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  assert(chat:attach(first))
  local restore = select_first()
  assert(chat:pick_skill())
  restore()

  first.state.commands = {}
  local original_notify = nvim.notify
  local notifications = {}
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)
  local request_id, submit_error = submit(chat, "stress-test this")
  rawset(nvim, "notify", original_notify)

  MiniTest.expect.equality(request_id, nil)
  MiniTest.expect.equality(submit_error, "no advertised command matches skill 'grill-me'")
  MiniTest.expect.equality(first.prompts, {})
  MiniTest.expect.equality(notifications, {
    {
      message = "louiselm: no advertised command matches skill 'grill-me'  Prepare a bug report with :LouiselmBugReport",
      level = nvim.log.levels.ERROR,
    },
  })
  MiniTest.expect.equality(buffer_lines(chat:buffer())[6], "> [context: skill: grill-me] stress-test this")
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["freezes the native command when the instruction is submitted"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "grill-me", "Stress-test an idea")
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.status = "prompting"
  first.state.commands = { { name = "$grill-me", description = "x" } }
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  assert(chat:attach(first))
  local restore = select_first()
  assert(chat:pick_skill())
  restore()

  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, -1, false, {
    "> [context: skill: grill-me] stress-test this",
    "and the next step",
  })
  assert(submit(chat))
  assert(nvim.wait(1000, function()
    return #first:queue_inspect().entries == 1
  end, 10))
  MiniTest.expect.equality(first.prompts, {})

  first.state.commands = {}
  first.state.status = "ready"
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return #first.prompts == 1
  end, 1)

  MiniTest.expect.equality(first.prompts, { "/$grill-me stress-test this\nand the next step" })
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["leaves a manually typed slash command untouched in a native session"] = function()
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.commands = { { name = "grill-me", description = "Stress-test an idea" } }
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  assert(submit(chat, "/grill-me hand-typed, not picked"))

  MiniTest.expect.equality(first.prompts, { "/grill-me hand-typed, not picked" })
  chat:dispose()
end

T["chat"]["keeps a new injected catalog hidden and defers it with contexts across slash prompts"] = function()
  local created = fake_session("session-1", "claude")
  created.state.skills_policy = "inject"
  local api = fake_api()
  api.create_session = function()
    return created
  end
  local chat = assert(Chat.new(api, {
    agents = { "claude" },
    skill_catalog = "<available_skills>catalog</available_skills>",
  }))

  assert(chat:new_session("claude"))
  assert(chat:queue_context({ label = "file: init.lua", text = "Referenced file: init.lua" }))
  MiniTest.expect.equality(table.concat(buffer_lines(chat:buffer()), "\n"):find("skill%-index"), nil)
  MiniTest.expect.equality(table.concat(buffer_lines(chat:buffer()), "\n"):find("available_skills", 1, true), nil)

  assert(submit(chat, "/compact"))
  MiniTest.expect.equality(created.prompts, { "/compact" })
  MiniTest.expect.equality(buffer_lines(chat:buffer())[8], "> [context: file: init.lua] ")

  assert(submit(chat, "Review this"))
  MiniTest.expect.equality(created.prompts[2], {
    { type = "text", text = "<available_skills>catalog</available_skills>" },
    { type = "text", text = "Referenced file: init.lua" },
    { type = "text", text = "Review this" },
  })

  assert(submit(chat, "Again"))
  MiniTest.expect.equality(created.prompts[3], "Again")
  chat:dispose()
end

T["chat"]["sends the injected catalog as an embedded resource when supported"] = function()
  local created = fake_session("session-1", "deepseek")
  created.state.skills_policy = "inject"
  created.state.embedded_context = true
  local api = fake_api()
  api.create_session = function()
    return created
  end
  local chat = assert(Chat.new(api, {
    agents = { "deepseek" },
    skill_catalog = "<available_skills>catalog</available_skills>",
  }))

  assert(chat:new_session("deepseek"))
  assert(submit(chat, "Review this"))

  MiniTest.expect.equality(created.prompts[1], {
    {
      type = "resource",
      resource = {
        uri = "louiselm://skills/index",
        mimeType = "text/plain",
        text = "<available_skills>catalog</available_skills>",
      },
    },
    { type = "text", text = "Review this" },
  })
  chat:dispose()
end

T["chat"]["retains frozen catalog and context after a local prompt failure"] = function()
  local created = fake_session("session-1", "claude")
  created.state.skills_policy = "inject"
  local api = fake_api()
  api.create_session = function()
    return created
  end
  local chat = assert(Chat.new(api, {
    agents = { "claude" },
    skill_catalog = "hidden catalog",
  }))
  assert(chat:new_session("claude"))
  assert(chat:queue_context({ label = "file", text = "file body" }))
  created.prompt_error = "write failed"

  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, -1, false, { "> [context: file] draft", "second line" })
  local request_id, prompt_error = submit(chat)

  MiniTest.expect.equality({ request_id, prompt_error }, { true })
  local unsent = created:queue_inspect().active
  MiniTest.expect.equality(unsent.prompt, {
    { type = "text", text = "hidden catalog" },
    { type = "text", text = "file body" },
    { type = "text", text = "draft\nsecond line" },
  })
  created.prompt_error = nil
  replace_unsent_and_continue(created)
  assert(nvim.wait(1000, function()
    return #created.prompts == 1
  end, 10))
  MiniTest.expect.equality(created.prompts[1], {
    { type = "text", text = "hidden catalog" },
    { type = "text", text = "file body" },
    { type = "text", text = "draft\nsecond line" },
  })
  chat:dispose()
end

T["chat"]["retains a frozen Auto instruction after admission rejects it"] = function()
  local session = fake_session("auto-ui", "agent")
  session.state.auto_mode = "auto"
  function session:prompt(prompt, callback)
    self.prompts[#self.prompts + 1] = prompt
    self.completion = callback
    self.state.status = "admitting"
    return "attempt-" .. #self.prompts
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "file", text = "context body" }))
  assert(submit(chat, "keep this instruction"))
  local view = chat.views["auto-ui"]
  MiniTest.expect.equality(view.renderer:prompt_text(), "")
  MiniTest.expect.equality(view.draft.contexts, {})
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.active.contexts, { { label = "file", text = "context body" } })
  assert(nvim.wait(1000, function()
    return session:queue_inspect().active_turn_id == "attempt-1"
  end, 10))
  session:emit({
    type = "admission_settled",
    session_id = "auto-ui",
    data = { turn_id = "attempt-1", result = "not_sent" },
  })
  session.state.status = "ready"
  session.completion(nil, "baseline unavailable")
  assert(nvim.wait(1000, function()
    return session:queue_inspect().active_status == "not_sent"
  end, 10))
  queue = session:queue_inspect()
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(queue.active.display_text, "keep this instruction")
  MiniTest.expect.equality(queue.active.contexts, { { label = "file", text = "context body" } })
  MiniTest.expect.equality(#session.prompts, 1)
end

T["chat"]["delayed Auto dispatch preserves later edits and context without resending"] = function()
  local session = fake_session("auto-edit", "agent")
  session.state.auto_mode = "auto"
  function session:prompt(prompt, _, metadata)
    self.prompts[#self.prompts + 1] = prompt
    self.prompt_metadata = nvim.deepcopy(metadata)
    self.state.status = "admitting"
    return "attempt-" .. #self.prompts
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "first", text = "submitted body" }))
  assert(submit(chat, "submitted text"))
  local view = chat.views["auto-edit"]
  view.renderer:replace_prompt("newer text\nsecond line")
  assert(chat:queue_context({ label = "second", text = "new body" }))
  session.state.status = "prompting"
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    timer:close()
    assert(nvim.in_fast_event())
    session:emit({
      type = "admission_settled",
      session_id = "auto-edit",
      data = { turn_id = "attempt-1", result = "dispatched" },
    })
  end)
  assert(nvim.wait(1000, function()
    return view.pending_admission == nil
  end, 10))

  MiniTest.expect.equality(view.renderer:prompt_text(), "[context: second] newer text\nsecond line")
  MiniTest.expect.equality(view.draft.contexts, { { label = "second", text = "new body" } })
  MiniTest.expect.equality(#session.prompts, 1)
  session.state.status = "ready"
  session:emit({ type = "state_changed", session_id = "auto-edit", data = { status = "ready" } })
  nvim.wait(20)
  MiniTest.expect.equality(#session.prompts, 1)
end

T["chat"]["delayed dispatch preserves edits confined to continuation lines"] = function()
  local session = fake_session("continuation-edit", "agent")
  function session:prompt(prompt)
    self.prompts[#self.prompts + 1] = prompt
    self.state.status = "preparing"
    return "attempt"
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(submit(chat, "first line\nold second line"))
  local view = chat.views["continuation-edit"]
  view.renderer:replace_prompt("first line\nold second line")
  local last = nvim.api.nvim_buf_line_count(chat:buffer())
  nvim.api.nvim_buf_set_lines(chat:buffer(), last - 1, last, false, { "new second line" })
  session:emit({
    type = "admission_settled",
    session_id = "continuation-edit",
    data = { turn_id = "attempt", result = "dispatched" },
  })
  assert(nvim.wait(1000, function()
    return view.pending_admission == nil
  end, 10))
  MiniTest.expect.equality(view.renderer:prompt_text(), "first line\nnew second line")
end

T["chat"]["late settlement cannot consume a different queued instruction"] = function()
  local session = fake_session("settlement-race", "agent")
  function session:prompt(prompt, callback)
    self.prompts[#self.prompts + 1] = prompt
    self.completion = callback
    self.state.status = "preparing"
    return "attempt-" .. #self.prompts
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:queue_context({ label = "file", text = "retained body" }))
  assert(submit(chat, "first instruction"))
  assert(nvim.wait(1000, function()
    return session:queue_inspect().active_turn_id == "attempt-1"
  end, 10))
  assert(submit(chat, "second instruction"))
  session:emit({
    type = "admission_settled",
    session_id = "settlement-race",
    data = { turn_id = "older-attempt", result = "dispatched" },
  })
  nvim.wait(20)
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.active_turn_id, "attempt-1")
  MiniTest.expect.equality(queue.active.display_text, "first instruction")
  MiniTest.expect.equality(queue.active.contexts, { { label = "file", text = "retained body" } })
  MiniTest.expect.equality(queue.entries[1].display_text, "second instruction")
  MiniTest.expect.equality(#session.prompts, 1)
end

T["chat"]["does not inject a catalog into an attached existing session"] = function()
  local existing = fake_session("session-1", "claude")
  existing.state.skills_policy = "inject"
  local chat = assert(Chat.new(fake_api(), { skill_catalog = "hidden catalog" }))

  assert(chat:attach(existing))
  assert(submit(chat, "hello"))

  MiniTest.expect.equality(existing.prompts, { "hello" })
  chat:dispose()
end

T["chat"]["sends the exact selected skill body once in inject mode"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "grill-me", "Stress-test an idea")
  local path = nvim.fs.joinpath(workspace, "grill-me", "SKILL.md")
  local first_body = table.concat({ "---", "name: grill-me", "description: Stress-test an idea", "---" }, "\n") .. "\n"
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "inject"
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  assert(chat:attach(first))
  local restore = select_first()

  assert(chat:pick_skill())
  restore()
  assert(nvim.fn.writefile({ "changed after selection" }, path) == 0)
  assert(submit(chat, "use it"))
  assert(submit(chat, "again"))

  MiniTest.expect.equality(first.prompts[1], {
    { type = "text", text = first_body },
    { type = "text", text = "use it" },
  })
  MiniTest.expect.equality(first.prompts[2], "again")
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["blocks on a selected skill read failure while preserving the prompt and selection"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "grill-me", "Stress-test an idea")
  local path = nvim.fs.joinpath(workspace, "grill-me", "SKILL.md")
  local first = fake_session("session-1", "claude")
  first.state.skills_policy = "inject"
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  assert(chat:attach(first))
  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, 6, false, { "> draft" })
  local original_select = nvim.ui.select
  nvim.ui.select = function(items, _, callback)
    assert(nvim.fn.delete(path) == 0)
    callback(items[1])
  end

  assert(chat:pick_skill())
  nvim.ui.select = original_select
  local request_id, prompt_error = submit(chat)

  MiniTest.expect.equality(request_id, nil)
  MiniTest.expect.equality(prompt_error, "could not read selected skill: " .. path)
  MiniTest.expect.equality(first.prompts, {})
  MiniTest.expect.equality(buffer_lines(chat:buffer())[6], "> [context: skill: grill-me] draft")

  assert(nvim.fn.writefile({ "restored body" }, path) == 0)
  assert(submit(chat))
  MiniTest.expect.equality(first.prompts[1], {
    { type = "text", text = "restored body\n" },
    { type = "text", text = "draft" },
  })
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["never resends a native command after it was consumed by an earlier prompt"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "grill-me", "Stress-test an idea")
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "native"
  first.state.commands = { { name = "$grill-me", description = "x" } }
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  assert(chat:attach(first))
  local restore = select_first()
  assert(chat:pick_skill())
  restore()
  assert(submit(chat, "stress-test this"))

  assert(submit(chat, "a follow-up with no skill picked"))

  MiniTest.expect.equality(first.prompts, {
    "/$grill-me stress-test this",
    "a follow-up with no skill picked",
  })
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["keeps tool activity out of persistent session diagnostics"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first.state.status = "prompting"
  first.state.activity = "exec command\nwith another line"
  first:emit({ type = "state_changed", session_id = "session-1", data = { status = "prompting" } })
  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[2] == "Session: status=prompting · display=Model responding"
  end, 1)

  MiniTest.expect.equality(nvim.list_slice(buffer_lines(chat:buffer()), 1, 4), {
    "# claude · session-1",
    "Session: status=prompting · display=Model responding",
    "ACP options:",
    "Telemetry:",
  })
  chat:dispose()
end

T["chat"]["shows a prompting session failure instead of the generic turn label"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first.state.status = "prompting"
  first.state.session_failure = {
    id = "turn:error",
    revision = 1,
    severity = "warning",
    title = "Retrying Claude, attempt 1 of 10.\nPlease wait.",
  }
  first:emit({ type = "state_changed", session_id = "session-1", data = { status = "prompting" } })
  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[2]
      == "Session: status=prompting · display=Retrying Claude, attempt 1 of 10. Please wait."
  end, 1)

  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusWarning#Retrying Claude, attempt 1 of 10. Please wait.%* · %<%#Normal#claude%*"
  )

  first.state.status = "waiting_permission"
  first:emit({ type = "state_changed", session_id = "session-1", data = { status = "waiting_permission" } })
  nvim.wait(100, function()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 })
      == "%#LouiselmStatusWarning#Permission needed%* · %<%#Normal#claude%*"
  end, 1)
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusWarning#Permission needed%* · %<%#Normal#claude%*"
  )
  chat:dispose()
end

T["chat"]["a wake without progress keeps failure Attention and disposal cancels the reset"] = function()
  local session = fake_session("session-1", "mock")
  session.state.acp_session_id = "mock-acp"
  local chat = assert(Chat.new(fake_api(), { attention = true, attention_paste = paste_owner() }))
  MiniTest.finally(function()
    chat:dispose()
    session:dispose()
  end)
  assert(chat:attach(session))
  local notices = {}
  for _, name in ipairs({ "prompt_started", "turn_done", "session_failed" }) do
    chat.attention[name] = function()
      notices[#notices + 1] = name
    end
  end
  session.state.session_failure =
    { id = "stop", revision = 1, title = "Limit", severity = "error", resets_at = os.time() + 60 }
  session:emit({ type = "error", session_id = "session-1", data = { message = "Limit" } })
  session:emit({ type = "state_changed", session_id = "session-1", data = { status = "running" } })
  session:emit({
    type = "state_changed",
    session_id = "session-1",
    data = { status = "ready", previous_status = "running" },
  })
  settle_decision_focus()
  local timer = assert(chat.views["session-1"].failure_timer)
  assert(chat:dispose())
  assert(timer:is_closing())
  MiniTest.expect.equality(notices, { "session_failed" })
end

T["chat"]["shows a recoverable turn failure and pauses queued follow-up work"] = function()
  local first = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    timer:stop()
    timer:close()
    chat:dispose()
  end)
  assert(chat:attach(first))
  first.state.status = "prompting"
  assert(submit(chat, "queued follow-up"))
  local title = "Selected model is at capacity. Please try a different model."
  local was_fast = false
  timer:start(0, 0, function()
    was_fast = nvim.in_fast_event()
    first.state.session_failure = { id = "turn:error", revision = 1, severity = "error", title = title }
    first:emit({ type = "error", session_id = first.state.id, data = { message = title } })
    first.state.status = "ready"
    first:emit({
      type = "state_changed",
      session_id = first.state.id,
      data = { status = "ready", previous_status = "prompting" },
    })
  end)
  local expected = "%#LouiselmStatusError#" .. title .. "%* · %<%#Normal#codex%*"
  assert(nvim.wait(1000, function()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 }) == expected
  end, 10))
  MiniTest.expect.equality(was_fast, true)
  MiniTest.expect.equality(first.prompts, {})
  MiniTest.expect.equality(virtual_text(chat:buffer()), { "1 waiting · paused · :LouiselmQueue" })
  MiniTest.expect.equality(first:queue_inspect().entries[1].display_text, "queued follow-up")
  MiniTest.expect.equality(buffer_lines(chat:buffer())[2], "Session: status=ready · display=" .. title)
  local errors = nvim.tbl_filter(function(line)
    return line == "Error: " .. title
  end, buffer_lines(chat:buffer()))
  MiniTest.expect.equality(#errors, 1)
  assert(submit(chat, "retry explicitly"))
  MiniTest.expect.equality(first.prompts, {})
  MiniTest.expect.equality(#first:queue_inspect().entries, 2)
end

T["chat"]["queues one prompt in every active turn state and releases it only on turn completion"] = function()
  for _, status in ipairs({ "prompting", "waiting_permission", "cancelling" }) do
    local first = fake_session("session-" .. status, "claude")
    first.state.status = status
    first.prompt_sets_status = true
    local chat = assert(Chat.new(fake_api()))
    assert(chat:attach(first))

    assert(submit(chat, "/compact"))
    MiniTest.expect.equality(first.prompts, {})
    local display = status == "prompting" and "Model responding"
      or status == "waiting_permission" and "Permission needed"
      or "Stopping"
    MiniTest.expect.equality(
      buffer_lines(chat:buffer()),
      chat_lines("claude · session-" .. status, "status=" .. status .. " · display=" .. display, {
        "",
        "> ",
      })
    )
    MiniTest.expect.equality(virtual_text(chat:buffer()), { "1 waiting · :LouiselmQueue" })

    first.state.status = "ready"
    first:emit({ type = "state_changed", session_id = first.state.id, data = { status = "ready" } })
    first:emit({ type = "turn_done", session_id = first.state.id, data = { stopReason = "end_turn" } })
    nvim.wait(100, function()
      return #first.prompts == 1
    end, 1)

    MiniTest.expect.equality(first.prompts, { "/compact" })
    MiniTest.expect.equality(
      buffer_lines(chat:buffer()),
      chat_lines("claude · session-" .. status, "status=ready · display=Your turn", {
        "",
        "> /compact",
        "",
        "> ",
      })
    )
    MiniTest.expect.equality(virtual_text(chat:buffer()), {})
    chat:dispose()
  end
end

T["chat"]["releases a queued prompt when the session becomes ready without turn_done"] = function()
  local first = fake_session("session-1", "claude")
  first.state.status = "prompting"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(submit(chat, "queued"))

  first.state.status = "ready"
  first:emit({ type = "state_changed", session_id = "session-1", data = { status = "ready" } })
  nvim.wait(100, function()
    return #first.prompts == 1
  end, 1)

  MiniTest.expect.equality(first.prompts, { "queued" })
  MiniTest.expect.equality(virtual_text(chat:buffer()), {})
  chat:dispose()
end

T["chat"]["editing the next draft cannot change an accepted queued instruction"] = function()
  local first = fake_session("session-1", "claude")
  first.state.status = "prompting"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(submit(chat, "original"))

  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, 6, false, { "> revised" })
  first.state.status = "ready"
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(20)

  MiniTest.expect.equality(first.prompts, { "original" })
  MiniTest.expect.equality(chat.views["session-1"].renderer:prompt_text(), "revised")
  assert(submit(chat))
  MiniTest.expect.equality(first.prompts, { "original", "revised" })
  chat:dispose()
end

T["chat"]["snapshots queued context and keeps it isolated with its session"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  first.state.status = "prompting"
  second.state.status = "prompting"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  local item = { label = "file", text = "original context" }
  assert(chat:queue_context(item))
  assert(submit(chat, "first prompt"))
  item.text = "changed context"

  assert(chat:attach(second))
  assert(submit(chat, "second prompt"))
  assert(chat:switch("session-1"))
  first.state.status = "ready"
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return #first.prompts == 1
  end, 1)

  MiniTest.expect.equality(first.prompts, {
    {
      { type = "text", text = "original context" },
      { type = "text", text = "first prompt" },
    },
  })
  MiniTest.expect.equality(second.prompts, {})
  MiniTest.expect.equality(virtual_text(chat:buffer("session-2")), { "1 waiting · :LouiselmQueue" })
  chat:dispose()
end

local function prompt_hints(buffer)
  local hints = {}
  for _, mark in ipairs(nvim.api.nvim_buf_get_extmarks(buffer, -1, 0, -1, { details = true })) do
    if mark[4].virt_lines_above then
      MiniTest.expect.equality(mark[2] + 1, nvim.api.nvim_buf_line_count(buffer))
      for _, line in ipairs(mark[4].virt_lines) do
        hints[#hints + 1] = line[1][1]
      end
    end
  end
  return hints
end

T["chat"]["Insert Enter during history shows one retry hint and waits for another Enter"] = function()
  local session = fake_session("history", "mock")
  session.state.source, session.state.status = "loaded", "starting"
  local finish_history
  session.usage_history = function(_, callback)
    finish_history = callback
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  session.state.status = "ready"
  session:emit({ type = "state_changed", session_id = "history", data = { status = "ready" } })
  nvim.api.nvim_feedkeys(nvim.keycode("GAkeep this<CR><CR><Esc>"), "mtx", false)
  MiniTest.expect.equality(nvim.fn.getline("$"), "> keep this")
  MiniTest.expect.equality(prompt_hints(chat:buffer()), { "Loading history. Press Enter again when ready." })
  finish_history({})
  assert(nvim.wait(1000, function()
    return nvim.fn.getline(2):find("status=ready", 1, true) ~= nil
  end, 1))
  MiniTest.expect.equality(prompt_hints(chat:buffer()), {})
  MiniTest.expect.equality(session:queue_inspect().revision, 0)
  nvim.api.nvim_feedkeys(nvim.keycode("GA<CR><Esc>"), "mtx", false)
  assert(nvim.wait(1000, function()
    return #session.prompts > 0
  end, 1))
  MiniTest.expect.equality(session.prompts, { "keep this" })
end

T["chat"]["slow Resume"] = MiniTest.new_set({
  parametrize = { { "local history", "ready" }, { "Agent startup", "ready" }, { "old messages", "error" } },
})
T["chat"]["slow Resume"]["keeps one retry hint until loading ends and never sends on its own"] = function(stage, status)
  local session = fake_session("slow", "mock")
  session.state.source, session.state.status = "loaded", "starting"
  local finish_history
  session.usage_history = function(_, callback)
    finish_history = callback
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local buffer = assert(chat:buffer())
  local hint = { "Loading history. Press Enter again when ready." }
  local function try_send(at)
    if stage == at then
      nvim.api.nvim_feedkeys(nvim.keycode("GAabc<CR><CR><Esc>"), "mtx", false)
      MiniTest.expect.equality(prompt_hints(buffer), hint)
    end
  end

  try_send("local history")
  finish_history({})
  try_send("Agent startup")
  session:emit({ type = "user_chunk", session_id = "slow", data = { text = "earlier" } })
  assert(nvim.wait(1000, function()
    return nvim.tbl_contains(buffer_lines(buffer), "> earlier")
  end, 1))
  try_send("old messages")
  MiniTest.expect.equality(nvim.fn.getline("$"), "> abc")
  MiniTest.expect.equality(prompt_hints(buffer), hint)
  nvim.api.nvim_feedkeys(nvim.keycode("GAd<Esc>"), "mtx", false)
  MiniTest.expect.equality(prompt_hints(buffer), hint)

  session.state.status = status
  session:emit({ type = "state_changed", session_id = "slow", data = { status = status } })
  assert(nvim.wait(1000, function()
    return nvim.fn.getline(2):find("status=" .. status, 1, true) ~= nil
  end, 1))
  MiniTest.expect.equality(prompt_hints(buffer), {})
  MiniTest.expect.equality(nvim.fn.getline("$"), "> abcd")
  MiniTest.expect.equality(session:queue_inspect().revision, 0)
  if status == "ready" then
    nvim.api.nvim_feedkeys(nvim.keycode("GA<CR><Esc>"), "mtx", false)
    assert(nvim.wait(1000, function()
      return #session.prompts > 0
    end, 1))
    MiniTest.expect.equality(session.prompts, { "abcd" })
  end
end

T["chat"]["empty Insert Enter offers a hint until editing and accepts context alone"] = function()
  local session = fake_session("empty", "mock")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  nvim.api.nvim_feedkeys(nvim.keycode("GA<CR><CR><Esc>"), "mtx", false)
  MiniTest.expect.equality(nvim.fn.getline("$"), "> ")
  MiniTest.expect.equality(session:queue_inspect().revision, 0)
  MiniTest.expect.equality(prompt_hints(chat:buffer()), { "Type a prompt or add context before sending." })
  nvim.api.nvim_feedkeys(nvim.keycode("GAx<BS><Esc>"), "mtx", false)
  MiniTest.expect.equality(prompt_hints(chat:buffer()), {})
  assert(chat:queue_context({ label = "note", text = "sample note" }))
  nvim.api.nvim_feedkeys(nvim.keycode("GA<CR><Esc>"), "mtx", false)
  assert(nvim.wait(1000, function()
    return #session.prompts > 0
  end, 1))
  MiniTest.expect.equality(session.prompts, { { { type = "text", text = "sample note" } } })
end

T["chat"]["Insert Enter does not repeat starting or queue errors"] = function()
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local session = fake_session("wait", "mock")
  session.state.status = "starting"
  local errors = {}
  chat.notify_error = function(message)
    errors[#errors + 1] = message
  end
  assert(chat:attach(session))
  local before = nvim.api.nvim_exec2("messages", { output = true }).output
  nvim.api.nvim_feedkeys(nvim.keycode("GAdraft<CR><Esc>"), "mtx", false)
  local messages = nvim.api.nvim_exec2("messages", { output = true }).output:sub(#before + 1)
  MiniTest.expect.equality(
    nvim.trim(messages),
    "louiselm: Still starting. Draft kept. Press Enter in Insert mode when ready."
  )
  session.state.status = "ready"
  session.enqueue = function()
    return nil, "queue full"
  end
  nvim.api.nvim_feedkeys(nvim.keycode("GA<CR><Esc>"), "mtx", false)
  MiniTest.expect.equality(errors, { "queue full" })
  MiniTest.expect.equality(prompt_hints(chat:buffer()), {})
  MiniTest.expect.equality(nvim.fn.getline("$"), "> draft")
end

T["chat"]["retains failed admission outside transcript history"] = function()
  local session = fake_session("starting", "claude")
  session.state.status = "starting"
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  MiniTest.expect.equality(
    { submit(chat, "draft") },
    { nil, "Still starting. Draft kept. Press Enter in Insert mode when ready." }
  )
  session.state.status = "ready"
  session.prompt_error = "write failed"
  MiniTest.expect.equality({ submit(chat) }, { true })
  local queue = session:queue_inspect()
  MiniTest.expect.equality(queue.active_status, "not_sent")
  MiniTest.expect.equality(queue.active.display_text, "draft")
  MiniTest.expect.equality(queue.paused, true)
  MiniTest.expect.equality(chat.views.starting.transcript:snapshot(), {})
  local buffer = chat:buffer()
  local row = nvim.fn.index(buffer_lines(buffer), "Queue: write failed") + 1
  assert(row > 0)
  MiniTest.expect.equality(report_hints(buffer), { row })
end

T["chat"]["retains waiting work after Session failure and fences it on Disposal"] = function()
  local failed = fake_session("failed", "claude")
  failed.state.status = "prompting"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(failed))
  assert(submit(chat, "keep me"))
  failed.state.status = "error"
  failed:emit({ type = "error", session_id = "failed", data = { message = "agent failed" } })
  assert(nvim.wait(1000, function()
    return failed:queue_inspect().paused
  end, 10))
  MiniTest.expect.equality(failed.prompts, {})
  MiniTest.expect.equality(failed:queue_inspect().entries[1].display_text, "keep me")
  failed:dispose()
  failed.state.status = "ready"
  failed:emit({ type = "turn_done", session_id = "failed", data = {} })
  nvim.wait(20)
  MiniTest.expect.equality(failed.prompts, {})
  chat:dispose()
end

T["chat"]["warns that closing an active session discards its queued prompt"] = function()
  local first = fake_session("session-1", "claude")
  first.state.status = "prompting"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(submit(chat, "discard me"))
  local close_prompt
  nvim.fn.confirm = function(prompt)
    close_prompt = prompt
    return 1
  end

  assert(chat:close_session())
  nvim.fn.confirm = original_confirm

  MiniTest.expect.equality(close_prompt, "close active louiselm session and discard queued prompt? ")
  MiniTest.expect.equality(first.disposed, true)
  MiniTest.expect.equality(first.prompts, {})
  chat:dispose()
end

T["chat"]["asks before closing a Session with an unsent queued instruction"] = function()
  local session = fake_session("session-1", "claude")
  session.prompt_error = "write failed"
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    nvim.fn.confirm = original_confirm
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(submit(chat, "review me"))
  MiniTest.expect.equality(session:queue_inspect().active_status, "not_sent")
  local prompt
  nvim.fn.confirm = function(message)
    prompt = message
    return 2
  end
  assert(chat:close_session())
  assert(prompt ~= nil and prompt:find("queued", 1, true) ~= nil)
  MiniTest.expect.equality(session.disposed, false)
  MiniTest.expect.equality(session:queue_inspect().active.display_text, "review me")
end

T["chat"]["clears Session Attention when closing an active session"] = function()
  local first = fake_session("session-1", "claude")
  first.state.status = "waiting_permission"
  first.state.acp_session_id = "acp-session"
  local chat = assert(Chat.new(fake_api(), { attention = true, attention_paste = paste_owner() }))
  assert(chat:attach(first))
  local seen_session_id
  chat.attention.session_disposed = function(_, session_id)
    seen_session_id = session_id
  end
  nvim.fn.confirm = function()
    return 1
  end

  assert(chat:close_session())

  nvim.fn.confirm = original_confirm
  MiniTest.expect.equality(seen_session_id, "acp-session")
  chat:dispose()
end

T["chat"]["keeps interleaved response and tool events chronological"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  assert(submit(chat, "hello"))
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "before tool" } },
  })
  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-1", status = "completed" },
  })
  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "after tool" } },
  })

  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) == 13
  end, 1)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "> hello",
      "",
      "before tool",
      "",
      "    Completed Read file",
      "",
      "after tool",
      "",
      "> ",
    })
  )

  chat:dispose()
end

T["chat"]["does not separate consecutive tool calls with a blank line"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  assert(submit(chat, "hello"))
  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-1", status = "completed" },
  })
  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-2", title = "Write file" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-2", status = "completed" },
  })

  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) == 9
  end, 1)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "> hello",
      "",
      "    Completed Read file",
      "    Completed Write file",
      "> ",
    })
  )

  chat:dispose()
end

T["chat"]["does not double a blank line between a replayed user chunk and a tool call"] = function()
  local restored = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(restored))
  local original_schedule = nvim.schedule
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  restored:emit({
    type = "user_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "previous prompt" } },
  })
  restored:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file" },
  })

  scheduled[1]()
  scheduled[2]()
  rawset(nvim, "schedule", original_schedule)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("codex · session-1", "status=ready · display=Your turn", {
      "",
      "> previous prompt",
      "",
      "    Read file  Unknown",
      "> ",
    })
  )
  chat:dispose()
end

T["chat"]["keeps multiline tool titles on one buffer line"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "first line\nsecond line" },
  })
  first:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-1", status = "completed" },
  })

  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) == 7
  end, 1)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "    Completed first line second line",
      "> ",
    })
  )

  chat:dispose()
end

T["chat"]["one quiet report hint follows the latest failure in its own Session"] = function()
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local first, other = fake_session("first", "demo"), fake_session("other", "demo")
  assert(chat:attach(first))
  local buffer = chat:buffer()
  assert(chat:queue_context({ label = "notes", text = "invented context" }))
  first.state.status = "prompting"
  assert(submit(chat, "invented queue entry"))
  assert(chat:queue_context({ label = "next", text = "invented pending" }))
  local draft = buffer_lines(buffer)[#buffer_lines(buffer)]
  assert(chat:attach(other))
  local focus, windows = nvim.api.nvim_get_current_buf(), nvim.api.nvim_list_wins()
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    if not timer:is_closing() then
      timer:close()
    end
  end)
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    for _ = 1, 3 do
      first:emit({ type = "error", session_id = "first", data = { message = "Demo failed\nTry again" } })
    end
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return nvim.fn.count(buffer_lines(buffer), "Try again") == 3
  end))
  local eq = MiniTest.expect.equality
  local lines = buffer_lines(buffer)
  eq(report_hints(buffer), { #lines - 1 })
  eq(report_hints(focus), {})
  eq(lines[#lines], draft)
  eq(nvim.api.nvim_get_current_buf(), focus)
  eq(nvim.api.nvim_list_wins(), windows)
  eq(first:queue_inspect().entries[1].display_text, "invented queue entry")
  eq(first.transcript:snapshot(), {})
  first.state.routing_recovery = {}
  first:emit({ type = "prompt_rejected", session_id = "first", data = { turn_id = "a", message = "Demo offline" } })
  assert(nvim.wait(1000, function()
    return table.concat(buffer_lines(buffer)):find("restore the baseline", 1, true) ~= nil
  end))
  lines = buffer_lines(buffer)
  eq(report_hints(buffer), { nvim.fn.index(lines, "Prompt not sent: Demo offline") + 1 })
  assert(not table.concat(lines):find("LouiselmBugReport"))
  eq(first.prompts, {})
  eq(other.prompts, {})
end

T["chat"]["success, normal cancellation and cancelled admission have no report hint"] = function()
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local session = fake_session("demo", "mock")
  assert(chat:attach(session))
  local function emit(kind, data)
    session:emit({ type = kind, session_id = "demo", data = data })
  end
  emit("turn_done", { stopReason = "end_turn" })
  emit("turn_done", { stopReason = "cancelled" })
  -- Session:cancel rejects the admission before settlement, even if a request is still in flight.
  for _, id in ipairs({ "a", "b" }) do
    session.admission = { id = id, cancelled = true }
    emit("prompt_rejected", { turn_id = id, message = "Admission cancelled; prompt was not sent" })
    emit("admission_settled", { turn_id = id, result = "cancelled" })
    session.admission = nil
    emit("queue_changed", { entries = {}, active_turn_id = id, active_status = "not_sent", reason = "cancelled" })
  end
  settle_decision_focus()
  local lines = table.concat(buffer_lines(chat:buffer()), "\n")
  assert(lines:find("Admission cancelled") and lines:find("Queue: cancelled"))
  MiniTest.expect.equality(report_hints(chat:buffer()), {})
  emit("error", { message = "Too late" })
  chat:dispose()
  settle_decision_focus()
end

T["chat"]["splits multiline error messages before inserting them"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  first:emit({
    type = "error",
    session_id = "session-1",
    data = { message = "first line\nsecond line" },
  })
  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) == 8
  end, 1)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "Error: first line",
      "second line",
      "> ",
    })
  )

  chat:dispose()
end

-- louiselm-8qk and louiselm-odo
T["chat"]["schedules one assistant event before touching buffers and keeps the blank boundary"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(submit(chat, "hello"))
  local original_schedule = nvim.schedule
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  first:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "scheduled" } },
  })

  MiniTest.expect.equality(#scheduled, 1)
  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", { "", "> hello", "", "> " })
  )
  scheduled[1]()
  rawset(nvim, "schedule", original_schedule)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "> hello",
      "",
      "scheduled",
      "",
      "> ",
    })
  )
  chat:dispose()
end

T["chat"]["an assistant-first replay from a fast callback leaves the draft separate"] = function()
  local restored = fake_session("session-1", "codex")
  restored.state.source = "loaded"
  restored.state.status = "starting"
  local chat = assert(Chat.new(fake_api()))
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    timer:close()
    chat:dispose()
  end)
  assert(chat:attach(restored))
  settle_decision_focus() -- Drain the initial usage history callback before replay.
  nvim.api.nvim_buf_set_lines(chat:buffer(), -2, -1, false, { "> draft" })
  local rendered, failure
  timer:start(0, 0, function()
    local ok, err = pcall(function()
      assert(nvim.in_fast_event())
      for _, text in ipairs({ "previous", " answer" }) do
        restored:emit({ type = "chunk", session_id = "session-1", data = { text = text } })
      end
    end)
    if not ok then
      failure = err
    end
    nvim.schedule(function()
      rendered = true
    end)
  end)
  assert(nvim.wait(1000, function()
    return rendered
  end))
  MiniTest.expect.equality(failure, nil)
  MiniTest.expect.equality(
    nvim.api.nvim_buf_get_lines(chat:buffer(), -4, -1, false),
    { "previous answer", "", "> draft" }
  )
end

T["chat"]["renders replayed user and assistant chunks before a new prompt"] = function()
  local restored = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(restored))
  local original_schedule = nvim.schedule
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  restored:emit({
    type = "user_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "previous prompt\nsecond line" } },
  })
  restored:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "replayed" } },
  })

  scheduled[1]()
  scheduled[2]()
  rawset(nvim, "schedule", original_schedule)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("codex · session-1", "status=ready · display=Your turn", {
      "",
      "> previous prompt",
      "> second line",
      "",
      "replayed",
      "",
      "> ",
    })
  )
  chat:dispose()
end

T["chat"]["restores client-owned usage beside its replayed Session turn"] = function()
  local restored = fake_session("session-1", "deepseek")
  restored.state.source = "loaded"
  restored.state.status = "starting"
  restored.state.acp_session_id = "prior-acp"
  local chat = assert(Chat.new(fake_api()))
  local usage = assert(Usage.new(nvim.fn.tempname()))
  assert(nvim.fn.writefile({
    nvim.json.encode({
      version = 1,
      records = {},
      turns = {
        {
          agent = "deepseek",
          session_id = "prior-acp",
          turn = 2,
          usage = { total_tokens = 30, input_tokens = 20, cached_read_tokens = 7 },
        },
      },
    }),
  }, usage.path) == 0)
  chat.usage = usage
  assert(chat:attach(restored))
  -- hxvc: queued historical status must not observe the already-ready snapshot.
  -- Exercise an actual fast callback, including the end-of-replay boundary.
  local replay
  replay = nvim.uv.new_async(function()
    replay:close()
    restored:emit({
      type = "user_chunk",
      session_id = "session-1",
      data = { content = { type = "text", text = "first prompt" } },
    })
    restored:emit({
      type = "chunk",
      session_id = "session-1",
      data = { content = { type = "text", text = "first answer" } },
    })
    -- Real replayed tool updates emit historical state changes. By the time their
    -- scheduled UI callbacks run, the Session snapshot may already be ready.
    restored:emit({ type = "state_changed", session_id = "session-1", data = { status = "starting" } })
    restored:emit({
      type = "user_chunk",
      session_id = "session-1",
      data = { content = { type = "text", text = "second prompt" } },
    })
    restored:emit({
      type = "chunk",
      session_id = "session-1",
      data = { content = { type = "text", text = "second answer" } },
    })
    restored.state.status = "ready"
    restored:emit({ type = "state_changed", session_id = "session-1", data = { status = "ready" } })
  end)
  replay:send()
  assert(nvim.wait(1000, function()
    return nvim.tbl_contains(
      buffer_lines(chat:buffer()),
      "[usage] total_tokens=30 · input_tokens=20 · cached_read_tokens=7"
    )
  end, 1))

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("deepseek/prior-acp · session-1", "status=ready · display=Your turn · source=loaded", {
      "",
      "> first prompt",
      "",
      "first answer",
      "",
      "> second prompt",
      "",
      "second answer",
      "",
      "[usage] total_tokens=30 · input_tokens=20 · cached_read_tokens=7",
      "",
      "> ",
    })
  )
  MiniTest.expect.equality(restored.prompts, {})

  restored.state.current_turn = 1
  restored.state.usage = { total_tokens = 40, output_tokens = 10 }
  restored:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "[usage] total_tokens=40 · output_tokens=10")
  end, 1)
  MiniTest.expect.equality(#assert(usage:turns("deepseek", "prior-acp")), 1)
  chat:dispose()
  nvim.fn.delete(usage.path)
end

T["chat"]["waits for usage history before highlighting and skips ambiguous or unmeasured fallback"] = function()
  local session = fake_session("history", "mock")
  session.state.source, session.state.status, session.state.acp_session_id = "loaded", "starting", "prior-acp"
  local finish_history
  session.usage_history = function(_, callback)
    finish_history = callback
  end
  local chat = assert(Chat.new(fake_api()))
  local usage = assert(Usage.new(nvim.fn.tempname()))
  MiniTest.finally(function()
    chat:dispose()
    session:dispose()
    nvim.fn.delete(usage.path)
  end)
  assert(nvim.fn.writefile({
    nvim.json.encode({
      version = 1,
      records = {},
      turns = {
        { agent = "mock", session_id = "prior-acp", turn = 1, usage = { total_tokens = 999 } },
        { agent = "mock", session_id = "prior-acp", turn = 2, usage = { total_tokens = 888 } },
      },
    }),
  }, usage.path) == 0)
  chat.usage = usage
  assert(chat:attach(session))
  local replayed
  local replay
  replay = nvim.uv.new_async(function()
    replay:close()
    for turn = 1, 3 do
      session:emit({
        type = "user_chunk",
        session_id = "history",
        data = {
          content = turn == 1 and { type = "image", data = "", mimeType = "image/png" }
            or { type = "text", text = "prompt " .. turn },
        },
      })
      session:emit({
        type = "chunk",
        session_id = "history",
        data = { content = { type = "text", text = "answer " .. turn } },
      })
      session:emit({ type = "state_changed", session_id = "history", data = { status = "starting" } })
    end
    session.state.status = "ready"
    session:emit({ type = "state_changed", session_id = "history", data = { status = "ready" } })
    nvim.schedule(function()
      replayed = true
    end)
  end)
  replay:send()
  assert(nvim.wait(1000, function()
    return replayed
  end, 1))
  MiniTest.expect.equality({ submit(chat, "too early") }, { nil, "Session history is still loading" })
  -- The Session is already ready, but all the history writes are still queued.
  local buffer = assert(chat:buffer())
  local highlighted_writes = 0
  assert(nvim.api.nvim_buf_attach(buffer, false, {
    on_lines = function()
      if nvim.treesitter.highlighter.active[buffer] then
        highlighted_writes = highlighted_writes + 1
      end
    end,
  }))
  finish_history({
    { id = "one", turn = 1, usage = { total_tokens = 30 } },
    { id = "conflict", turn = 1, usage = { total_tokens = 40 } },
    { id = "unmeasured", turn = 2 },
    { id = "measured", turn = 3, usage = { total_tokens = 77 } },
  })
  local text = table.concat(buffer_lines(chat:buffer()), "\n")
  MiniTest.expect.equality(text:find("answer 2", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("999", 1, true), nil)
  MiniTest.expect.equality(text:find("888", 1, true), nil)
  MiniTest.expect.equality(text:find("[usage] total_tokens=77", 1, true) ~= nil, true)
  MiniTest.expect.equality(highlighted_writes, 0)
  MiniTest.expect.equality(nvim.treesitter.highlighter.active[buffer] ~= nil, true)
  assert(submit(chat, "next"))
end

T["chat"]["reports history read errors and ignores late history after Disposal"] = function()
  for _, dispose in ipairs({ false, true }) do
    local session = fake_session("history", "mock")
    session.state.source, session.state.status = "loaded", "starting"
    local finish_history
    session.usage_history = function(_, callback)
      finish_history = callback
    end
    local chat = assert(Chat.new(fake_api()))
    MiniTest.finally(function()
      chat:dispose()
      session:dispose()
    end)
    assert(chat:attach(session))
    local buffer = assert(chat:buffer())
    session:emit({
      type = "chunk",
      session_id = "history",
      data = { content = { type = "text", text = "history survives" } },
    })
    session.state.status = "ready"
    session:emit({ type = "state_changed", session_id = "history", data = { status = "ready" } })
    if dispose then
      chat:dispose()
    end
    local returned
    local event
    event = nvim.uv.new_async(function()
      event:close()
      nvim.schedule(function()
        finish_history(nil, { code = "locked", message = "database locked" })
        returned = true
      end)
    end)
    event:send()
    assert(nvim.wait(1000, function()
      return returned
    end, 1))
    if dispose then
      MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
      MiniTest.expect.equality(nvim.treesitter.highlighter.active[buffer], nil)
    else
      MiniTest.expect.equality(nvim.treesitter.highlighter.active[buffer] ~= nil, true)
      local lines = buffer_lines(buffer)
      MiniTest.expect.equality(nvim.tbl_contains(lines, "Recording error: database locked"), true)
      MiniTest.expect.equality(report_hints(buffer), { nvim.fn.index(lines, "Recording error: database locked") + 1 })
      MiniTest.expect.equality(nvim.tbl_contains(lines, "history survives"), true)
    end
  end
end

local function recovery_fixture()
  local source = fake_session("source", "codex")
  source.state.status = "disposed"
  source.state.disposal_reason = "Timed out after 1 hour"
  source.state.acp_session_id = "retained-acp"
  source.state.working_dir = "/tmp/project"
  source.state.name = "My work"
  local api = fake_api()
  local loads = {}
  function api:load_session(agent, id, options, callback)
    local session = fake_session("restored-" .. (#loads + 1), agent)
    session.state.acp_session_id = id
    session.state.source = "loaded"
    session.state.status = "starting"
    session.state.name = options.name
    session.state.working_dir = options.cwd
    loads[#loads + 1] = { session = session, callback = callback, options = options }
    return session
  end
  function api:discover_sessions()
    error("current Session recovery must not open discovery")
  end
  function api:list_sessions()
    local ids = {}
    for _, load in ipairs(loads) do
      if not load.session.disposed then
        ids[#ids + 1] = load.session.state.id
      end
    end
    return ids
  end
  local chat = assert(Chat.new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
    source:dispose()
    for _, load in ipairs(loads) do
      load.session:dispose()
    end
  end)
  assert(chat:attach(source))
  chat.views.source.renderer:append({ "original history" })
  return chat, source, loads, api
end

local function finish_recovery(load, failure)
  local delivered = false
  local event = assert(nvim.uv.new_async(function()
    local session = load.session
    assert(nvim.in_fast_event())
    if failure == nil then
      session:emit({
        type = "chunk",
        session_id = session.state.id,
        data = { content = { type = "text", text = "replayed history" } },
      })
    end
    session.state.status = failure and "error" or "ready"
    session:emit({ type = "state_changed", session_id = session.state.id, data = { status = session.state.status } })
    load.callback(failure == nil and session or nil, failure)
    nvim.schedule(function()
      delivered = true
    end)
  end))
  MiniTest.finally(function()
    event:close()
  end)
  event:send()
  assert(nvim.wait(1000, function()
    return delivered
  end, 1))
end

local function resume_permission_picker(fail)
  local pickers = {}
  nvim.ui.select = function(items, options, callback)
    if fail then
      error("selector failed")
    end
    pickers[#pickers + 1] = { items = items, options = options, callback = callback }
  end
  return pickers
end

local function offer_resume_permissions(load)
  load.session.state.resume_permission_modes = {
    { id = "read-only", name = "Read Only", description = "No file changes" },
    { id = "agent-full-access", name = "Full Access", description = "Unrestricted access without approval" },
  }
  finish_recovery(load, "Saved permissions cannot be restored")
end

T["chat"]["resume permission choice is explicit, cancel-first and preserves the latest draft"] = function()
  local chat, _, loads = recovery_fixture()
  local pickers = resume_permission_picker()
  local original = chat:buffer()
  assert(chat:queue_context({ label = "notes", text = "keep this context" }))
  assert(chat:resume_session())
  offer_resume_permissions(loads[1])
  MiniTest.expect.equality(#pickers, 1)
  local picker = pickers[1]
  MiniTest.expect.equality(picker.items[1].name, "Cancel")
  assert(picker.options.prompt:find("replaces saved permissions", 1, true))
  assert(picker.options.format_item(picker.items[2]):find("No file changes", 1, true))
  assert(picker.options.format_item(picker.items[3]):find("without approval", 1, true))
  MiniTest.expect.equality(loads[1].session.disposed, true)
  MiniTest.expect.equality(chat:buffer(), original)
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(original), "original history"), true)
  assert(chat:resume_session())
  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(#loads, 1)
  picker.callback(picker.items[2])
  picker.callback(picker.items[3])
  MiniTest.expect.equality(#loads, 2)
  MiniTest.expect.equality(loads[2].options, { cwd = "/tmp/project", name = "My work", resume_mode = "read-only" })
  chat.views.source.renderer:set_prefix(chat.views.source.draft.context_prefix, "edited after choosing")
  finish_recovery(loads[2])
  local restored = chat.views[loads[2].session.state.id]
  MiniTest.expect.equality(restored.renderer:prompt_text(), "[context: notes] edited after choosing")
  MiniTest.expect.equality(restored.draft.contexts[1].text, "keep this context")
  MiniTest.expect.equality(loads[1].session.prompts, {})
  MiniTest.expect.equality(loads[2].session.prompts, {})
end

T["chat"]["resume permission cancellation and forged choices never retry or submit"] = function()
  for _, choice in ipairs({ "nil", "cancel", "forged" }) do
    local chat, _, loads = recovery_fixture()
    local pickers = resume_permission_picker()
    assert(chat:resume_session())
    offer_resume_permissions(loads[1])
    local picker = assert(pickers[1])
    local selected = choice == "cancel" and picker.items[1]
      or choice == "forged" and { id = "agent-full-access", name = "Full Access" }
      or nil
    picker.callback(selected)
    MiniTest.expect.equality(#loads, 1)
    MiniTest.expect.equality(chat.current_id, "source")
    MiniTest.expect.equality(loads[1].session.prompts, {})
    assert(chat:resume_session())
    MiniTest.expect.equality(#pickers, 2)
    MiniTest.expect.equality(#loads, 1)
    picker.callback(picker.items[3])
    MiniTest.expect.equality(#loads, 1)
    chat:dispose()
  end
end

T["chat"]["resume permission choices cannot revive a switched, closed or disposed view"] = function()
  for _, action in ipairs({ "switch", "switch-back", "close", "dispose" }) do
    local chat, _, loads = recovery_fixture()
    local pickers = resume_permission_picker()
    assert(chat:resume_session())
    offer_resume_permissions(loads[1])
    local picker = assert(pickers[1])
    if action == "switch" or action == "switch-back" then
      local other = fake_session("other", "claude")
      MiniTest.finally(function()
        other:dispose()
      end)
      assert(chat:attach(other))
      if action == "switch-back" then
        assert(chat:switch("source"))
      end
    elseif action == "close" then
      assert(chat:close_session())
    else
      chat:dispose()
    end
    picker.callback(picker.items[3])
    MiniTest.expect.equality(#loads, 1)
    MiniTest.expect.equality(loads[1].session.prompts, {})
    chat:dispose()
  end
end

T["chat"]["resume permission discovery ignores a choice after its invoking view closes"] = function()
  local chat, source, loads, api = recovery_fixture()
  source.state.status = "ready"
  local pickers = resume_permission_picker()
  function api:discover_sessions(_, callback)
    callback({ { agent = "codex", session_id = "discovered-acp", cwd = "/tmp/discovered" } }, {})
    return true
  end
  assert(chat:resume_session())
  assert(nvim.wait(1000, function()
    return #pickers == 1
  end, 1))
  assert(chat:close_session())
  pickers[1].callback(pickers[1].items[1])
  MiniTest.expect.equality(#loads, 0)
  MiniTest.expect.equality(chat:buffer(), nil)
end

T["chat"]["resume permission discovery owns a pending load until disposal"] = function()
  local chat, source, loads, api = recovery_fixture()
  source.state.status = "ready"
  local pickers = resume_permission_picker()
  function api:discover_sessions(_, callback)
    callback({ { agent = "codex", session_id = "discovered-acp", cwd = "/tmp/discovered" } }, {})
    return true
  end
  assert(chat:resume_session())
  assert(nvim.wait(1000, function()
    return #pickers == 1
  end, 1))
  pickers[1].callback(pickers[1].items[1])
  MiniTest.expect.equality(#loads, 1)
  chat:dispose()
  MiniTest.expect.equality(loads[1].session.disposed, true)
  offer_resume_permissions(loads[1])
  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(chat:buffer(), nil)
  MiniTest.expect.equality(loads[1].session.prompts, {})
end

T["chat"]["discovered resume permission recovery retains both views and staged input without prompting"] = function()
  local chat, source, loads, api = recovery_fixture()
  source.state.status = "ready"
  local pickers = resume_permission_picker()
  local discoveries = 0
  function api:discover_sessions(_, callback)
    discoveries = discoveries + 1
    nvim.schedule(function()
      callback({ { agent = "codex", session_id = "discovered-acp", cwd = "/tmp/discovered" } }, {})
    end)
    return true
  end
  assert(chat:resume_session())
  assert(chat:resume_session())
  assert(nvim.wait(1000, function()
    return #pickers > 0
  end, 1))
  MiniTest.expect.equality(discoveries, 1)
  local discovery = pickers[1]
  discovery.callback(discovery.items[1])
  discovery.callback(discovery.items[1])
  MiniTest.expect.equality(#loads, 1)
  local stopped_id = loads[1].session.state.id
  assert(chat:queue_context({ label = "notes", text = "discovery context" }))
  chat.views[stopped_id].renderer:set_prefix(chat.views[stopped_id].draft.context_prefix, "unsent discovery draft")
  offer_resume_permissions(loads[1])
  MiniTest.expect.equality(loads[1].session.disposed, true)
  MiniTest.expect.equality(chat.current_id, stopped_id)
  MiniTest.expect.equality(chat.views.source ~= nil, true)
  MiniTest.expect.equality(#pickers, 2)
  pickers[2].callback(pickers[2].items[1])
  MiniTest.expect.equality(#loads, 1)
  assert(chat:resume_session())
  MiniTest.expect.equality(#pickers, 3)
  pickers[3].callback(pickers[3].items[2])
  MiniTest.expect.equality(#loads, 2)
  MiniTest.expect.equality(loads[2].session.state.acp_session_id, "discovered-acp")
  MiniTest.expect.equality(loads[2].options, {
    cwd = "/tmp/discovered",
    resume_mode = "read-only",
  })
  finish_recovery(loads[2])
  local restored = chat.views[loads[2].session.state.id]
  MiniTest.expect.equality(restored.renderer:prompt_text(), "[context: notes] unsent discovery draft")
  MiniTest.expect.equality(restored.draft.contexts[1].text, "discovery context")
  MiniTest.expect.equality(chat.views.source ~= nil, true)
  MiniTest.expect.equality(chat.views[stopped_id], nil)
  MiniTest.expect.equality(loads[1].session.prompts, {})
  MiniTest.expect.equality(loads[2].session.prompts, {})
end

T["chat"]["a skill staged before phone Close survives in the stopped view and through laptop Resume"] = function()
  local chat, source, loads = recovery_fixture()
  source.state.disposal_reason = "Closed from phone"
  local draft = chat.views.source.draft
  draft:select_skill(
    { name = "review", path = "/tmp/review/SKILL.md", description = "Review", explicit_only = false },
    true
  )
  source:emit({ type = "state_changed", session_id = "source", data = { status = "disposed" } })
  local settled
  nvim.schedule(function()
    settled = true
  end)
  assert(nvim.wait(1000, function()
    return settled
  end))
  local bar = nvim.api.nvim_eval_statusline(nvim.wo.winbar, { use_winbar = true, maxwidth = 300 }).str
  assert(bar:find("Closed from phone", 1, true))
  assert(chat:resume_session())
  finish_recovery(loads[1])
  MiniTest.expect.equality(chat.views[loads[1].session.state.id].draft.pending_skill.name, "review")
  MiniTest.expect.equality(loads[1].session.prompts, {})
end

T["chat"]["resumes a timed-out Session directly with its latest draft and no automatic prompt"] = function()
  local chat, _, loads = recovery_fixture()
  local original = chat:buffer()
  local bar = nvim.api.nvim_eval_statusline(nvim.wo.winbar, { use_winbar = true, maxwidth = 300 }).str
  assert(bar:find("Timed out after 1 hour", 1, true))
  assert(bar:find("Resume this Session", 1, true))
  assert(chat:winbar_click(97))
  assert(chat:resume_session())
  MiniTest.expect.equality(#loads, 1)
  MiniTest.expect.equality(loads[1].options, { cwd = "/tmp/project", name = "My work" })
  MiniTest.expect.equality(chat:buffer(), original)
  assert(chat:queue_context({ label = "notes", text = "unsent context" }))
  local draft = chat.views.source.draft
  draft:select_skill(
    { name = "review", path = "/tmp/review/SKILL.md", description = "Review", explicit_only = false },
    true
  )
  chat.views.source.renderer:set_prefix(draft.context_prefix, "my latest draft")
  finish_recovery(loads[1])
  MiniTest.expect.equality(chat:session_id(), "codex/retained-acp")
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(original), false)
  local restored = chat.views[loads[1].session.state.id]
  MiniTest.expect.equality(restored.renderer:prompt_text(), "[context: notes] [context: skill: review] my latest draft")
  MiniTest.expect.equality(restored.draft.contexts[1].text, "unsent context")
  MiniTest.expect.equality(restored.draft.pending_skill.name, "review")
  MiniTest.expect.equality(loads[1].session.prompts, {})
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(chat:buffer()), "replayed history"), true)
  MiniTest.expect.equality(chat.views.source, nil)
end

T["chat"]["failed recovery retains history and staged input for a retry"] = function()
  local chat, _, loads = recovery_fixture()
  local original = chat:buffer()
  local previous_notify = nvim.notify
  local messages = {}
  rawset(nvim, "notify", function(message)
    messages[#messages + 1] = message
  end)
  MiniTest.finally(function()
    nvim.notify = previous_notify
  end)
  assert(chat:queue_context({ label = "notes", text = "keep this" }))
  chat.views.source.renderer:set_prefix(chat.views.source.draft.context_prefix, "continue later")
  assert(chat:resume_session())
  finish_recovery(loads[1], "ACP session/load failed")
  MiniTest.expect.equality(chat:buffer(), original)
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(original), "original history"), true)
  MiniTest.expect.equality(chat.views.source.renderer:prompt_text(), "[context: notes] continue later")
  MiniTest.expect.equality(loads[1].session.disposed, true)
  MiniTest.expect.equality(chat.views[loads[1].session.state.id], nil)
  MiniTest.expect.equality(messages, { "louiselm: ACP session/load failed" })
  assert(chat:resume_session())
  MiniTest.expect.equality(#loads, 2)
  finish_recovery(loads[2])
  MiniTest.expect.equality(chat:session_id(), "codex/retained-acp")
end

T["chat"]["closing the source or Chat during recovery disposes the load and ignores late readiness"] = function()
  for _, close_chat in ipairs({ false, true }) do
    local chat, _, loads = recovery_fixture()
    assert(chat:resume_session())
    if close_chat then
      chat:dispose()
    else
      assert(chat:close_session())
    end
    MiniTest.expect.equality(loads[1].session.disposed, true)
    finish_recovery(loads[1])
    MiniTest.expect.equality(chat:buffer(), nil)
    MiniTest.expect.equality(next(chat.views), nil)
    MiniTest.expect.equality(loads[1].session.prompts, {})
  end
end

T["chat"]["closing a pending recovery permits retry and ignores the abandoned load"] = function()
  local chat, _, loads = recovery_fixture()
  assert(chat:resume_session())
  assert(chat:switch(loads[1].session.state.id))
  assert(chat:close_session())
  MiniTest.expect.equality(chat.current_id, "source")
  assert(chat:resume_session())
  MiniTest.expect.equality(#loads, 2)
  finish_recovery(loads[1])
  MiniTest.expect.equality(chat.current_id, "source")
  MiniTest.expect.equality(loads[2].session.disposed, false)
  finish_recovery(loads[2])
  MiniTest.expect.equality(chat.current_id, "restored-2")
end

T["chat"]["disposal retires an open permission without allowing a late approval"] = function()
  local chat, source, loads = recovery_fixture()
  source.state.status = "ready"
  local responses = {}
  source:emit({
    type = "permission_requested",
    session_id = "source",
    data = { operation = { kind = "command", command = { "true" } }, options = { "allow", "deny" } },
    respond = function(result)
      responses[#responses + 1] = result
      return true
    end,
  })
  assert(nvim.wait(1000, function()
    return chat.decisions:is_active()
  end, 1))
  local picker = decision_view()
  assert(chat.decisions:is_active())
  source.state.status = "disposed"
  source:emit({ type = "state_changed", session_id = "source", data = { status = "disposed" } })
  assert(nvim.wait(1000, function()
    return not chat.decisions:is_active()
  end, 1))
  assert(chat:resume_session())
  picker.choose(1)
  MiniTest.expect.equality(responses, { { outcome = { outcome = "cancelled" } } })
  finish_recovery(loads[1])
  MiniTest.expect.equality(loads[1].session.prompts, {})
end

T["chat"]["a failed Session retires its open permission before direct recovery"] = function()
  local chat, source, loads = recovery_fixture()
  source.state.status = "ready"
  source:emit({
    type = "permission_requested",
    session_id = "source",
    data = { operation = { kind = "unknown" }, options = { "allow", "deny" } },
    respond = function()
      return true
    end,
  })
  assert(nvim.wait(1000, function()
    return chat.decisions:is_active()
  end, 1))
  local picker = decision_view()
  source.state.status = "error"
  source:emit({ type = "state_changed", session_id = "source", data = { status = "error" } })
  assert(nvim.wait(1000, function()
    return not chat.decisions:is_active()
  end, 1))
  assert(chat:resume_session())
  picker.cancel()
  finish_recovery(loads[1])
end

T["chat"]["recovery refuses a duplicate live conversation and permits retry after an immediate failure"] = function()
  local chat, _, loads, api = recovery_fixture()
  local original_load = api.load_session
  local live = fake_session("existing", "codex")
  live.state.acp_session_id = "retained-acp"
  function api:list_sessions()
    return { "existing" }
  end
  function api:get_session()
    return live
  end
  MiniTest.expect.equality(
    { chat:resume_current_session() },
    { false, "this conversation already has an active Session; switch to it" }
  )
  MiniTest.expect.equality(#loads, 0)
  live:dispose()
  function api:load_session()
    return nil, "Agent executable missing"
  end
  local original = chat:buffer()
  MiniTest.expect.equality({ chat:resume_session() }, { false, "Agent executable missing" })
  MiniTest.expect.equality(chat:buffer(), original)
  api.load_session = original_load
  assert(chat:resume_session())
  MiniTest.expect.equality(#loads, 1)
end

T["chat"]["recovery finishing in the background preserves the newly focused Session"] = function()
  local chat, _, loads = recovery_fixture()
  assert(chat:resume_session())
  local other = fake_session("other", "claude")
  assert(chat:attach(other))
  local focused = chat:buffer()
  finish_recovery(loads[1])
  MiniTest.expect.equality(chat:buffer(), focused)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), focused)
  MiniTest.expect.equality(chat.views.source, nil)
  MiniTest.expect.equality(loads[1].session.prompts, {})
end

T["chat"]["a broken Resume picker releases paused Agents and allows a retry"] = function()
  local chat, source, loads, api = recovery_fixture()
  source.state.status = "ready"
  local cancelled = 0
  function api:discover_sessions(options)
    options.on_recent({ { agent = "other", session_id = "recent", cwd = "/tmp" } }, {}, function()
      error("unexpected expansion")
    end)
    return true, nil, function()
      cancelled = cancelled + 1
      return true
    end
  end
  resume_permission_picker(true)
  assert(chat:resume_session())
  assert(nvim.wait(1000, function()
    return cancelled > 0
  end))
  local pickers = resume_permission_picker()
  assert(chat:resume_session())
  assert(nvim.wait(1000, function()
    return #pickers > 0
  end))
  pickers[1].callback(pickers[1].items[1])
  MiniTest.expect.equality({ cancelled, #loads }, { 2, 1 })
end

T["chat"]["full history can be cancelled while loading and ignores stale choices and late results"] = function()
  for _, action in ipairs({ "cancel", "dispose", "close", "window" }) do
    local chat, source, loads, api = recovery_fixture()
    source.state.status = "ready"
    local pickers = resume_permission_picker()
    local recent = { { agent = "other", session_id = "recent", cwd = "/tmp" } }
    local requests, cancelled = 0, 0
    local completed
    function api:discover_sessions(options, callback)
      completed = callback
      options.on_recent(recent, {}, function()
        requests = requests + 1
      end)
      return true, nil, function()
        cancelled = cancelled + 1
        return true
      end
    end
    assert(chat:resume_session())
    assert(nvim.wait(1000, function()
      return #pickers == 1
    end))
    local picker = pickers[1]
    MiniTest.expect.equality(picker.options.format_item(picker.items[2]), "Search full history")
    picker.callback(picker.items[2])
    picker.callback(picker.items[1])
    local loading = nvim.api.nvim_get_current_buf()
    assert(nvim.api.nvim_get_current_line():find("Loading full history", 1, true))
    MiniTest.expect.equality({ requests, #loads }, { 1, 0 })
    if action ~= "window" then
      completed(recent, {})
    end
    if action == "cancel" then
      nvim.api.nvim_feedkeys(nvim.keycode("<Esc>"), "mx", false)
    elseif action == "close" then
      assert(chat:close_session())
    elseif action == "window" then
      nvim.cmd.close()
    else
      chat:dispose()
    end
    local drained
    nvim.schedule(function()
      drained = true
    end)
    assert(nvim.wait(1000, function()
      return drained
    end))
    MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(loading), false)
    MiniTest.expect.equality({ cancelled, #pickers, #loads }, { 1, 1, 0 })
    if action == "cancel" then
      assert(chat:resume_session())
      assert(nvim.wait(1000, function()
        return #pickers == 2
      end))
      pickers[2].callback(nil)
      MiniTest.expect.equality({ requests, cancelled }, { 1, 2 })
    end
    chat:dispose()
  end
end

T["chat"]["both Resume pickers switch to a live conversation even when it opens during selection"] = function()
  for _, all_workspaces in ipairs({ false, true }) do
    local chat, source, loads, api = recovery_fixture()
    source.state.status = "ready"
    local pickers = resume_permission_picker()
    -- Same opaque ACP ID as the source, under a different configured Agent.
    local live = fake_session("already-open", "other")
    MiniTest.finally(function()
      live:dispose()
    end)
    live.state.acp_session_id = "retained-acp"
    live.state.status = "prompting"
    local opened = false
    function api:list_sessions()
      return opened and { "source", "already-open" } or { "source" }
    end
    function api:get_session(id)
      return id == "source" and source or live
    end
    function api:discover_sessions(options, callback)
      local timer = assert(nvim.uv.new_timer())
      timer:start(0, 0, function()
        timer:close()
        assert(nvim.in_fast_event())
        local item = { agent = "other", session_id = "retained-acp", cwd = "/tmp/project" }
        if opened and not live.disposed then
          local recent = { agent = "other", session_id = "recent", cwd = "/tmp/project" }
          options.on_recent({ recent }, {}, function()
            callback({ recent, item }, {})
          end)
        else
          callback({ item }, {})
        end
      end)
      return true
    end
    assert(chat:resume_session(all_workspaces))
    assert(nvim.wait(1000, function()
      return #pickers == 1
    end, 1))
    opened = true
    assert(chat:attach(live, { background = true }))
    assert(live:enqueue("waiting", function() end))
    assert(nvim.wait(1000, function()
      return #live:queue_inspect().entries == 1
    end, 1))
    local queue = live:queue_inspect()
    local buffer = chat:buffer("already-open")
    local renderer = chat.views["already-open"].renderer
    renderer:set_prefix("", "unfinished draft")
    pickers[1].callback(pickers[1].items[1])
    MiniTest.expect.equality(#loads, 0)
    MiniTest.expect.equality(chat:buffer(), buffer)
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffer)
    MiniTest.expect.equality(renderer:prompt_text(), "unfinished draft")
    MiniTest.expect.equality(live:inspect().status, "prompting")
    MiniTest.expect.equality(live:queue_inspect(), queue)
    MiniTest.expect.equality(live.prompts, {})
    assert(chat:switch("source"))
    assert(chat:resume_session(all_workspaces))
    assert(nvim.wait(1000, function()
      return #pickers == 2
    end, 1))
    pickers[2].callback(pickers[2].items[2])
    assert(nvim.wait(1000, function()
      return #pickers == 3
    end, 1))
    pickers[3].callback(pickers[3].items[2])
    MiniTest.expect.equality({ chat:buffer(), #loads, renderer:prompt_text() }, { buffer, 0, "unfinished draft" })
    MiniTest.expect.equality(live:queue_inspect(), queue)
    assert(live:dispose())
    assert(chat:resume_session(true))
    assert(nvim.wait(1000, function()
      return #pickers == 4
    end, 1))
    pickers[4].callback(pickers[4].items[1])
    MiniTest.expect.equality(#loads, 1)
    finish_recovery(loads[1])
    chat:dispose()
  end
end

T["chat"]["ordinary resume clears failure only after successful attached load"] = function()
  for _, outcome in ipairs({ "ready", "error", "disposed" }) do
    local restored = fake_session("loaded-local-id", "codex")
    restored.state.status = "starting"
    restored.state.acp_session_id = "retained-acp-id"
    local api = fake_api()
    local ready_callback
    function api:discover_sessions(_, callback)
      callback({ { agent = "codex", session_id = "retained-acp-id", cwd = "/tmp/project" } }, {})
      return true
    end
    function api:load_session(_, _, _, callback)
      ready_callback = callback
      return restored
    end
    local chat = assert(Chat.new(api, { attention = true, attention_paste = paste_owner() }))
    local original_select = nvim.ui.select
    local original_notify = nvim.notify
    MiniTest.finally(function()
      nvim.ui.select = original_select
      nvim.notify = original_notify
      chat:dispose()
    end)
    nvim.ui.select = function(items, _, callback)
      callback(items[1])
    end
    ---@diagnostic disable-next-line: duplicate-set-field -- Silence the expected load failure in this fixture.
    nvim.notify = function() end
    local resumed = {}
    chat.attention.session_resumed = function(_, session_id)
      resumed[#resumed + 1] = session_id
    end
    assert(chat:resume_session())
    assert(nvim.wait(1000, function()
      return ready_callback ~= nil
    end, 1))
    MiniTest.expect.equality(resumed, {})
    restored.state.status = outcome == "error" and "error" or "ready"
    local drained = false
    local function complete_load()
      ready_callback(outcome ~= "error" and restored or nil, outcome == "error" and "load failed" or nil)
      nvim.schedule(function()
        drained = true
      end)
    end
    if outcome == "ready" then
      local event = assert(nvim.uv.new_async(function()
        assert(nvim.in_fast_event())
        complete_load()
      end))
      MiniTest.finally(function()
        event:close()
      end)
      event:send()
    else
      complete_load()
      if outcome == "disposed" then
        chat:dispose()
      end
    end
    assert(nvim.wait(1000, function()
      return drained
    end, 1))
    MiniTest.expect.equality(resumed, outcome == "ready" and { "retained-acp-id" } or {})
    chat:dispose()
    nvim.ui.select = original_select
    nvim.notify = original_notify
  end
end

T["chat"]["disposing Chat as the native Resume picker returns prevents a late load"] = function()
  local chat, source, loads, api = recovery_fixture()
  source.state.status = "ready"
  function api:discover_sessions(_, callback)
    callback({ { agent = "other", session_id = "recent", cwd = "/tmp" } }, {})
    return true
  end
  nvim.api.nvim_feedkeys("1\r", "nt", false)
  assert(chat:resume_session())
  local drained = false
  nvim.schedule(function()
    chat:dispose()
    nvim.defer_fn(function()
      drained = true
    end, 0)
  end)
  assert(nvim.wait(1000, function()
    return drained
  end))
  MiniTest.expect.equality(#loads, 0)
end

T["chat"]["discovers and resumes into a separate scheduled chat view"] = function()
  local first = fake_session("session-1", "claude")
  local restored = fake_session("session-2", "codex")
  restored.state.status = "starting"
  local api = fake_api()
  local discovery_options
  local discovery_callback
  local load_call
  function api:discover_sessions(options, callback)
    discovery_options = options
    discovery_callback = callback
    return true
  end
  function api:load_session(agent, session_id, options, ready_callback)
    load_call = { agent = agent, session_id = session_id, options = options, ready_callback = ready_callback }
    return restored
  end
  function api:list_sessions()
    return { "session-1", "session-2" }
  end

  local chat = assert(Chat.new(api))
  assert(chat:attach(first))
  local first_buffer = chat:buffer("session-1")
  local original_select = nvim.ui.select
  MiniTest.finally(function()
    nvim.ui.select = original_select
    chat:dispose()
    first:dispose()
    restored:dispose()
  end)
  local formatted
  nvim.ui.select = function(items, options, callback)
    formatted = options.format_item(items[1])
    callback(items[1])
  end

  assert(chat:resume_session())
  MiniTest.expect.equality(discovery_options.cwd, nvim.fn.getcwd())
  MiniTest.expect.equality(type(discovery_options.on_recent), "function")
  discovery_callback({
    {
      agent = "codex",
      session_id = "prior-acp",
      cwd = "/tmp/project",
      title = "[@AGENTS.md](file:///tmp/AGENTS.md)can you takeover this PR, it fails, fix it",
      updated_at = "2026-08-10T10:00:00Z",
    },
  }, {})
  MiniTest.expect.equality(load_call, nil)
  assert(nvim.wait(1000, function()
    return load_call ~= nil
  end))

  MiniTest.expect.equality(
    formatted,
    "codex/prior-acp · updated=2026-08-10T10:00:00Z · cwd=/tmp/project · can you takeover this PR, it fails, fix it"
  )
  MiniTest.expect.equality(load_call.agent, "codex")
  MiniTest.expect.equality(load_call.session_id, "prior-acp")
  MiniTest.expect.equality(load_call.options, { cwd = "/tmp/project" })
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(first_buffer), true)
  MiniTest.expect.equality(first.disposed, false)
  MiniTest.expect.equality(chat:buffer(), chat:buffer("session-2"))

  restored:emit({
    type = "chunk",
    session_id = "session-2",
    data = { content = { type = "text", text = "replayed history" } },
  })
  restored.state.status = "ready"
  restored:emit({ type = "state_changed", session_id = "session-2", data = { status = "ready" } })
  load_call.ready_callback(restored)
  assert(nvim.wait(1000, function()
    return chat.resume_discovery == nil
  end))

  MiniTest.expect.equality(
    buffer_lines(chat:buffer("session-2")),
    chat_lines("codex · session-2", "status=ready · display=Your turn", { "", "replayed history", "", "> " })
  )
end

T["chat"]["normalizes discovered session subjects across agent title shapes"] = function()
  local api = fake_api()
  local discovery_callback
  function api:discover_sessions(_, callback)
    discovery_callback = callback
    return true
  end
  function api:load_session()
    return fake_session("skill-session", "codex")
  end
  local chat = assert(Chat.new(api))
  local original_schedule = nvim.schedule
  local original_select = nvim.ui.select
  local scheduled = {}
  local formatted = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.select = function(items, options, callback)
    for index, item in ipairs(items) do
      formatted[index] = options.format_item(item)
    end
    callback(items[1])
  end

  assert(chat:resume_session())
  discovery_callback({
    {
      agent = "codex",
      session_id = "skill-session",
      cwd = "/tmp/project",
      title = table.concat({
        "<skills_instructions>",
        "Skills are sets of instructions stored in SKILL.md files.",
        "</skills_instructions>",
        "<available_skills><skill>hidden</skill></available_skills>",
        "[@AGENTS.md](file:///tmp/AGENTS.md)Fix picker labels",
      }, "\n"),
      updated_at = "2026-08-24T06:54:07.000Z",
    },
    {
      agent = "claude",
      session_id = "native-session",
      cwd = "/tmp/project",
      title = "Review available agent skills",
      name = "skills\nreview",
      updated_at = "2026-08-24T06:53:07.000Z",
    },
    {
      agent = "deepseek",
      session_id = "truncated-session",
      cwd = "/tmp/project",
      title = "<skills_instructions> Skills are sets of instructions stored in SKILL.md files. …",
      updated_at = "2026-08-24T06:52:07.000Z",
    },
    {
      agent = "copilot",
      session_id = "resource-session",
      cwd = "/tmp/project",
      title = "[Resource link: file:///tmp/AGENTS.md]\nReview the picker",
      updated_at = "2026-08-24T06:51:07.000Z",
    },
  }, {})
  scheduled[1]()

  MiniTest.expect.equality(formatted, {
    "codex/skill-session · updated=2026-08-24T06:54:07.000Z · cwd=/tmp/project · Fix picker labels",
    "skills review · claude/native-session · updated=2026-08-24T06:53:07.000Z · cwd=/tmp/project · Review available agent skills",
    "deepseek/truncated-session · updated=2026-08-24T06:52:07.000Z · cwd=/tmp/project",
    "copilot/resource-session · updated=2026-08-24T06:51:07.000Z · cwd=/tmp/project · Review the picker",
  })

  rawset(nvim, "schedule", original_schedule)
  nvim.ui.select = original_select
  chat:dispose()
end

T["chat"]["reports stable ACP identities for new and resumed sessions"] = function()
  local created = fake_session("session-1", "claude")
  created.state.acp_session_id = "created-acp"
  local loaded = fake_session("session-2", "codex")
  loaded.state.acp_session_id = "loaded-acp"
  loaded.state.source = "loaded"
  local chat = assert(Chat.new(fake_api()))

  local report_id, missing_error = chat:session_id()
  MiniTest.expect.equality(report_id, nil)
  MiniTest.expect.equality(missing_error, "no chat session is open")

  assert(chat:attach(created))
  MiniTest.expect.equality(chat:session_id(), "claude/created-acp")
  assert(chat:attach(loaded))
  MiniTest.expect.equality(chat:session_id(), "codex/loaded-acp")
  loaded.state.name = "renamed"
  assert(chat:switch("session-1"))
  assert(chat:switch("session-2"))
  MiniTest.expect.equality(chat:session_id(), "codex/loaded-acp")
  chat:dispose()
end

T["chat"]["ignores scheduled discovery after disposal and supports all workspaces"] = function()
  local api = fake_api()
  local discovery_options
  local discovery_callback
  function api:discover_sessions(options, callback)
    discovery_options = options
    discovery_callback = callback
    return true
  end
  local chat = assert(Chat.new(api))
  local original_schedule = nvim.schedule
  local original_select = nvim.ui.select
  local scheduled = {}
  local selected = false
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.select = function()
    selected = true
  end

  assert(chat:resume_session(true))
  MiniTest.expect.equality(discovery_options.cwd, nil)
  MiniTest.expect.equality(type(discovery_options.on_recent), "function")
  discovery_callback({ { agent = "codex", session_id = "prior", cwd = "/tmp/project" } }, {})
  chat:dispose()
  scheduled[1]()

  rawset(nvim, "schedule", original_schedule)
  nvim.ui.select = original_select
  MiniTest.expect.equality(selected, false)
end

T["chat"]["reports a selected load failure without creating a replacement"] = function()
  local api = fake_api()
  local created = 0
  function api:create_session()
    created = created + 1
    return fake_session("replacement", "codex")
  end
  function api:discover_sessions(_, callback)
    callback({ { agent = "codex", session_id = "stale", cwd = "/tmp/project" } }, {})
    return true
  end
  function api:load_session()
    return nil, "ACP session/load failed: unknown session"
  end
  local original_select = nvim.ui.select
  local original_notify = nvim.notify
  local notifications = {}
  nvim.ui.select = function(items, _, callback)
    callback(items[1])
  end
  rawset(nvim, "notify", function(message)
    notifications[#notifications + 1] = message
  end)

  local chat = assert(Chat.new(api))
  assert(chat:resume_session())
  nvim.wait(100, function()
    return #notifications > 0
  end, 1)

  nvim.ui.select = original_select
  rawset(nvim, "notify", original_notify)
  MiniTest.expect.equality(notifications, { "louiselm: ACP session/load failed: unknown session" })
  MiniTest.expect.equality(created, 0)
  MiniTest.expect.equality(chat:buffer(), nil)
  chat:dispose()
end

T["chat"]["keeps the boundary when a tool call is the first event"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(submit(chat, "hello"))
  local original_schedule = nvim.schedule
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  first:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file" },
  })
  MiniTest.expect.equality(#scheduled, 1)
  scheduled[1]()
  rawset(nvim, "schedule", original_schedule)

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "> hello",
      "",
      "    Read file  Unknown",
      "> ",
    })
  )
  chat:dispose()
end

T["chat"]["opens file permission requests in a scheduled diff review"] = function()
  local path = nvim.fn.tempname()
  nvim.fn.writefile({ "before" }, path)
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  settle_decision_focus()
  local original_schedule = nvim.schedule
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  local response
  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = {
      operation = { kind = "file_edit", path = path },
      toolCall = { rawInput = { path = path, content = "after\n" } },
      options = { { optionId = "allow-once", kind = "allow_once" }, "deny" },
    },
    respond = function(result)
      response = result
      return true
    end,
  })

  MiniTest.expect.equality(#scheduled, 2) -- Decision presentation and event rendering are both deferred.
  MiniTest.expect.equality(review_buffer(path), nil)
  drain_decision_work(scheduled)
  rawset(nvim, "schedule", original_schedule)

  MiniTest.expect.equality(buffer_lines(assert(review_buffer(path)))[1], "louiselm diff: " .. path)
  nvim.api.nvim_feedkeys("a", "mx", false)
  MiniTest.expect.equality(response, { outcome = { outcome = "selected", optionId = "allow-once" } })
  chat:dispose()
  nvim.fn.delete(path)
end

T["chat"]["schedules and resolves command and unknown permission requests"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  settle_decision_focus()
  local original_schedule = nvim.schedule
  local scheduled = {}
  local prompts = {}
  local responses = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = {
      operation = { kind = "command", command = { "git", "status" } },
      options = { { optionId = "allow-once", kind = "allow_once" }, { optionId = "deny", kind = "deny" } },
    },
    respond = function(result)
      responses[#responses + 1] = result
      return true
    end,
  })
  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = { operation = { kind = "unknown" }, options = { "allow", "deny" } },
    respond = function(result)
      responses[#responses + 1] = result
      return true
    end,
  })
  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = { operation = { kind = "unknown" }, options = { {} } },
    respond = function(result)
      responses[#responses + 1] = result
      return true
    end,
  })

  MiniTest.expect.equality(#scheduled, 4) -- One coalesced presentation plus three event renders.
  MiniTest.expect.equality(responses, {})
  drain_decision_work(scheduled)
  local first_picker = decision_view()
  prompts[#prompts + 1] = first_picker.prompt
  first_picker.choose(1)
  drain_decision_work(scheduled)
  local second_picker = decision_view()
  prompts[#prompts + 1] = second_picker.prompt
  second_picker.cancel()
  drain_decision_work(scheduled)
  rawset(nvim, "schedule", original_schedule)

  MiniTest.expect.equality(responses, {
    { outcome = { outcome = "selected", optionId = "allow-once" } },
    { outcome = { outcome = "cancelled" } },
    { outcome = { outcome = "cancelled" } },
  })
  MiniTest.expect.equality(prompts, {
    '[claude session-1] · louiselm permission (command): ["git","status"] ',
    "[claude session-1] · louiselm permission (unknown, details unavailable): ",
  })
  chat:dispose()
end

T["chat"]["sends the exact permission option chosen in the owned selector"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  settle_decision_focus()
  local original_schedule = nvim.schedule
  local scheduled = {}
  local response
  local command =
    'git add nvim/.config/nvim/nvim-pack-lock.json && git commit -m "chore(nvim): update lock" && git push'
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = {
      operation = { kind = "command", command = { command } },
      options = {
        { optionId = "reject", name = "Deny", kind = "reject_once" },
        { optionId = "allow", name = "Allow Once", kind = "allow_once" },
        { optionId = "allow_always", name = "Always Allow", kind = "allow_always" },
      },
    },
    respond = function(result)
      response = result
      return true
    end,
  })

  assert(scheduled[1])
  drain_decision_work(scheduled)
  local review = decision_view()
  MiniTest.expect.equality(nvim.tbl_contains(review.labels, nvim.json.encode({ command })), true)
  review.cancel()
  MiniTest.expect.equality(response, nil)
  local picker = decision_view()
  picker.choose(2)
  rawset(nvim, "schedule", original_schedule)

  MiniTest.expect.equality(
    picker.prompt,
    "[claude session-1] · Permission: git add nvim/.config/nvim/nvim-pack-lock.j…"
  )
  MiniTest.expect.equality(picker.labels, { "Deny", "Allow Once", "Always Allow", "View request details" })
  MiniTest.expect.equality(response, { outcome = { outcome = "selected", optionId = "allow" } })
  chat:dispose()
end

T["chat"]["opens permission pickers outside insert mode"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  settle_decision_focus()
  local original_schedule = nvim.schedule
  local original_stopinsert = nvim.cmd.stopinsert
  local scheduled = {}
  local mode = "i"
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.cmd.stopinsert = function()
    mode = "n"
  end
  MiniTest.finally(function()
    nvim.cmd.stopinsert = original_stopinsert
    chat:dispose()
  end)

  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = {
      operation = { kind = "command", command = { "rm", "toto.md" } },
      options = {
        { optionId = "reject", name = "Deny", kind = "reject_once" },
        { optionId = "allow", name = "Allow Once", kind = "allow_once" },
      },
    },
    respond = function()
      return true
    end,
  })

  assert(scheduled[1])
  drain_decision_work(scheduled)
  local picker = decision_view()
  MiniTest.expect.equality(mode, "n")
  picker.choose(2)
  rawset(nvim, "schedule", original_schedule)
  nvim.cmd.stopinsert = original_stopinsert
  chat:dispose()
end

-- Shape captured in opencode/ses_f7bbb4e43fferTp4BCTGDPkVt6, proxy session log
-- /home/lotso/.local/state/acp-llm-adapter/proxy/sessions/ses_f7bbb4e43fferTp4BCTGDPkVt6/log.jsonl:11698.
-- Command/path values sanitized; no surrounding tool-update order is assumed.
local function opencode_permission()
  local command = "br create 'Example task' --description-file - <<'EOF'\n" .. string.rep("description ", 80) .. "\nEOF"
  local data = {
    request_id = 11,
    toolCall = {
      toolCallId = "call-11",
      kind = "other",
      status = "pending",
      title = command,
      rawInput = { command = command, directories = { "/tmp/external" }, patterns = { "/tmp/external/*" } },
      locations = { { path = "/tmp/external" } },
    },
    options = {
      { optionId = "once", kind = "allow_once", name = "Allow once" },
      { optionId = "always", kind = "allow_always", name = "Always allow" },
      { optionId = "reject", kind = "reject_once", name = "Reject" },
    },
  }
  data.operation = require("louiselm.permission.gates").from_acp(data)
  return data
end

T["chat"]["Sessions can reuse a permission request ID without sharing a decision"] = function()
  local first, second = fake_session("first", "opencode"), fake_session("second", "opencode")
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second))
  local replies = {}
  -- Synthetic ordering. Both peers use request 11 from the fixture above.
  local function request(session)
    session:emit({
      type = "permission_requested",
      session_id = session.state.id,
      data = opencode_permission(),
      respond = function(result)
        replies[#replies + 1] = { session.state.id, result.outcome }
        return true
      end,
    })
    settle_decision_focus()
  end

  request(first)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat:buffer("second"))
  request(second)
  MiniTest.expect.equality(chat.decisions:active_session() == second, true)
  decision_view().cancel()
  decision_view().choose(2)
  MiniTest.expect.equality(replies, { { "second", { outcome = "selected", optionId = "once" } } })
  assert(chat:switch("first"))
  settle_decision_focus()
  MiniTest.expect.equality(chat.decisions:active_session() == first, true)
  decision_view().cancel()
  decision_view().cancel()
  MiniTest.expect.equality(replies[2], { "first", { outcome = "cancelled" } })
end

for name, case in pairs({
  ["a command"] = {
    tool = { title = "Run the tests", rawInput = { command = "npm test -- checkout" } },
    title = "Permission: npm test -- checkout",
  },
  ["separate arguments"] = {
    operation = { kind = "command", command = { "rm", "my file" } },
    title = 'Permission: ["rm","my file"]',
  },
  ["a script on several lines"] = {
    tool = { rawInput = { command = "cd shop\nnpm test" } },
    title = "Permission: cd shop npm test",
  },
  ["wide characters"] = {
    tool = { rawInput = { command = string.rep("中", 300) } },
    title = "Permission: " .. string.rep("中", 21) .. "…",
  },
  ["only a title"] = { tool = { title = "Open the browser" }, title = "Permission: Open the browser" },
  ["nothing to name"] = { title = "Permission" },
}) do
  T["chat"]["permission choices after a review name " .. name] = function()
    local first = fake_session("session-1", "claude")
    local chat = assert(Chat.new(fake_api()))
    assert(chat:attach(first))
    MiniTest.finally(function()
      chat:dispose()
    end)
    first:emit({
      type = "permission_requested",
      session_id = "session-1",
      data = {
        operation = case.operation or { kind = "unknown" },
        toolCall = case.tool,
        options = { { optionId = "once", name = "Allow once", kind = "allow_once" } },
        -- A reason always opens the review window first.
        _meta = { jetbrains = { air = { version = 1, permission = { version = 1, description = "Why" } } } },
      },
      respond = function()
        return true
      end,
    })
    settle_decision_focus()
    decision_view().cancel()
    MiniTest.expect.equality(decision_view().prompt, "[claude session-1] · " .. case.title)
  end
end

T["chat"]["shows OpenCode permission context and scrollable details without changing the gate"] = function()
  local first = fake_session("session-1", "opencode")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local responses = {}
  local data = opencode_permission()
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    first:emit({
      type = "permission_requested",
      session_id = "session-1",
      data = data,
      respond = function(result)
        responses[#responses + 1] = result
        return true
      end,
    })
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return chat.decisions:is_active()
  end))
  MiniTest.expect.equality(data.operation, { kind = "unknown" })
  local review = decision_view()
  MiniTest.expect.equality(nvim.tbl_contains(review.labels, nvim.json.encode({ data.toolCall.rawInput.command })), true)
  review.cancel()
  local picker = decision_view()
  MiniTest.expect.equality(nvim.startswith(picker.prompt, "[opencode session-1] · Permission: "), true)
  MiniTest.expect.equality(picker.labels[1], "Reject")
  MiniTest.expect.equality(picker.labels[4], "View request details")
  picker.choose(4)
  MiniTest.expect.equality(responses, {})
  local buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("modifiable", { buf = buffer }), false)
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("wrap", { win = 0 }), true)
  MiniTest.expect.equality(nvim.endswith(table.concat(buffer_lines(buffer), "\n"), nvim.inspect(data.toolCall)), true)
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(buffer, "n")) do
    if mapping.lhs == "q" then
      mapping.callback()
    end
  end
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
  decision_view().choose(2)
  MiniTest.expect.equality(responses, { { outcome = { outcome = "selected", optionId = "once" } } })
  MiniTest.expect.equality(#data.options, 3)
end

T["chat"]["retires request details without reopening a cancelled or disposed permission"] = function()
  for _, action in ipairs({ "cancel", "dispose", "queued_dispose", "reopen_failure" }) do
    local DecisionPrompt = require("louiselm.ui.decision_prompt")
    local new_prompt = DecisionPrompt.new
    local owned_prompt
    if action == "reopen_failure" then
      rawset(DecisionPrompt, "new", function(can_show)
        owned_prompt = new_prompt(can_show)
        return owned_prompt
      end)
      MiniTest.finally(function()
        rawset(DecisionPrompt, "new", new_prompt)
      end)
    end
    local first = fake_session("session-1", "opencode")
    local chat = assert(Chat.new(fake_api()))
    assert(chat:attach(first))
    MiniTest.finally(function()
      chat:dispose()
    end)
    local responses = {}
    first:emit({
      type = "permission_requested",
      session_id = "session-1",
      data = opencode_permission(),
      respond = function(result)
        responses[#responses + 1] = result
        return true
      end,
    })
    if action == "queued_dispose" then
      chat:dispose()
    else
      assert(nvim.wait(1000, function()
        return chat.decisions:is_active()
      end))
      decision_view().cancel()
      decision_view().choose(4)
      local details = decision_view()
      local window = nvim.api.nvim_get_current_win()
      if action == "cancel" then
        first:emit({ type = "permission_cancelled", session_id = "session-1", data = { request_ids = { 11 } } })
        assert(nvim.wait(1000, function()
          return not nvim.api.nvim_win_is_valid(window)
        end))
      elseif action == "reopen_failure" then
        rawset(DecisionPrompt, "new", new_prompt)
        local ui = assert(owned_prompt)
        ui.select = function()
          return false, "selector unavailable"
        end
        details.cancel()
      else
        chat:dispose()
        MiniTest.expect.equality(nvim.api.nvim_win_is_valid(window), false)
      end
    end
    local drained = false
    nvim.schedule(function()
      drained = true
    end)
    assert(nvim.wait(1000, function()
      return drained
    end))
    MiniTest.expect.equality(chat.decisions:is_active(), false)
    for _, response in ipairs(responses) do
      MiniTest.expect.equality(response, { outcome = { outcome = "cancelled" } })
    end
    MiniTest.expect.equality(#responses, action == "cancel" and 0 or 1)
    chat:dispose()
  end
end

T["chat"]["preserves distinct permission option names with the same kind"] = function()
  local first = fake_session("session-1", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  settle_decision_focus()
  local original_schedule = nvim.schedule
  local scheduled = {}
  local response
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = {
      operation = { kind = "command" },
      options = {
        { optionId = "session", name = "Allow for This Session", kind = "allow_always" },
        { optionId = "always", name = "Allow and Don't Ask Again", kind = "allow_always" },
      },
    },
    respond = function(result)
      response = result
      return true
    end,
  })

  drain_decision_work(scheduled)
  local picker = decision_view()
  picker.choose(2)
  rawset(nvim, "schedule", original_schedule)

  MiniTest.expect.equality(picker.labels, { "Allow for This Session", "Allow and Don't Ask Again" })
  MiniTest.expect.equality(picker.prompt, "[codex session-1] · louiselm permission (command, details unavailable): ")
  MiniTest.expect.equality(response, { outcome = { outcome = "selected", optionId = "always" } })
  chat:dispose()
end

---@return fun(session: table, id: string) request Emit one command permission request.
---@return fun() run_scheduled Drain callbacks queued through the stubbed `vim.schedule`.
---@return table pickers Observed owned selectors and their actual mapped choices.
---@return table responses Recorded permission responses.
local function permission_harness()
  settle_decision_focus()
  local scheduled = {}
  local drained = 0
  local pickers = {}
  local responses = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  local seen = {}
  local function observe()
    local buffer, window = nvim.api.nvim_get_current_buf(), nvim.api.nvim_get_current_win()
    local config = nvim.api.nvim_win_get_config(window)
    if
      config.relative ~= ""
      and config.title ~= nil
      and decision_mapping(buffer, "<CR>") ~= nil
      and not seen[window]
    then
      seen[window] = true
      pickers[#pickers + 1] = decision_view()
    end
  end
  local function request(session, id)
    session:emit({
      type = "permission_requested",
      session_id = session.state.id,
      data = {
        request_id = id,
        operation = { kind = "command", command = { "git", "status" } },
        options = {
          { optionId = "allow-once", kind = "allow_once" },
          { optionId = "deny", kind = "deny_once" },
        },
      },
      respond = function(result)
        responses[#responses + 1] = { id = id, result = result }
        return true
      end,
    })
  end
  local function run_scheduled()
    while drained < #scheduled do
      drained = drained + 1
      scheduled[drained]()
      observe()
    end
    observe()
  end
  return request, run_scheduled, pickers, responses
end

T["chat"]["visible permissions bypass hidden Sessions and wait for their own view"] = function()
  local first = fake_session("session-1", "claude")
  local second = fake_session("session-2", "codex")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second))
  local request, run_scheduled, pickers, responses = permission_harness()

  request(first, "first")
  request(second, "second")
  run_scheduled()

  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(responses, {})

  MiniTest.expect.equality(pickers[1].prompt:find("[codex session-2]", 1, true), 1)
  pickers[1].choose(2)
  run_scheduled()

  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(#responses, 1)
  assert(chat:switch("session-1"))
  run_scheduled()
  MiniTest.expect.equality(#pickers, 2)
  MiniTest.expect.equality(pickers[2].prompt:find("[claude session-1]", 1, true), 1)
  pickers[2].cancel()
  run_scheduled()

  MiniTest.expect.equality(responses, {
    { id = "second", result = { outcome = { outcome = "selected", optionId = "allow-once" } } },
    { id = "first", result = { outcome = { outcome = "cancelled" } } },
  })
  chat:dispose()
end

T["chat"]["ordinary buffer entry and leave isolate pending permission UI"] = function()
  local first, second = fake_session("session-1", "claude"), fake_session("session-2", "codex")
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  local unrelated = nvim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    chat:dispose()
    if nvim.api.nvim_buf_is_valid(unrelated) then
      nvim.api.nvim_buf_delete(unrelated, { force = true })
    end
  end)
  assert(chat:attach(first))
  assert(chat:attach(second, { background = true }))
  local host = nvim.api.nvim_get_current_win()
  local request, run_scheduled, pickers, responses = permission_harness()
  request(second, "hidden")
  run_scheduled()
  MiniTest.expect.equality(#pickers, 0)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat:buffer("session-1"))

  nvim.api.nvim_set_current_buf(chat:buffer("session-2"))
  run_scheduled()
  MiniTest.expect.equality(#pickers, 1)
  local initial = pickers[1]
  nvim.api.nvim_win_set_cursor(initial.window, { 2, 0 })
  nvim.api.nvim_set_current_win(host)
  nvim.api.nvim_set_current_buf(chat:buffer("session-1"))
  run_scheduled()
  MiniTest.expect.equality(nvim.api.nvim_win_is_valid(initial.window), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(initial.buffer), true)
  MiniTest.expect.equality(chat.decisions:is_active(), false)
  initial.choose(2)
  MiniTest.expect.equality(responses, {})

  nvim.api.nvim_set_current_buf(chat:buffer("session-2"))
  run_scheduled()
  MiniTest.expect.equality(#pickers, 2)
  MiniTest.expect.equality(pickers[2].buffer, initial.buffer)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 2, 0 })
  initial.choose(2)
  MiniTest.expect.equality(responses, {})
  nvim.api.nvim_set_current_win(host)
  nvim.api.nvim_set_current_buf(unrelated)
  run_scheduled()
  MiniTest.expect.equality(nvim.api.nvim_win_is_valid(pickers[2].window), false)
  MiniTest.expect.equality(chat.decisions:is_active(), false)
  MiniTest.expect.equality(responses, {})

  nvim.api.nvim_set_current_buf(chat:buffer("session-2"))
  run_scheduled()
  decision_view().choose(2)
  MiniTest.expect.equality(responses, {
    { id = "hidden", result = { outcome = { outcome = "selected", optionId = "allow-once" } } },
  })
end

T["chat"]["Session picker asks Snacks to start on the current Session when present"] = function()
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(fake_session("first", "codex"), { background = true }))
  assert(chat:attach(fake_session("second", "codex"), { background = true }))

  local function initial_row()
    local list = {}
    function list:view(index)
      self.row = index
    end
    nvim.ui.select = function(_, options, callback)
      if options.snacks then
        options.snacks.on_show({ list = list })
      end
      callback(nil)
    end
    assert(chat:switch_session())
    return list.row
  end

  MiniTest.expect.equality(initial_row(), nil)
  assert(chat:switch("first"))
  MiniTest.expect.equality(initial_row(), 1)
  assert(chat:switch("second"))
  MiniTest.expect.equality(initial_row(), 2)
end

T["chat"]["Session navigation suspends a visible decision and restores it on return"] = function()
  local first, second = fake_session("session-1", "claude"), fake_session("session-2", "codex")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  local chat = assert(Chat.new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second, { background = true }))
  local request, run_scheduled, pickers, responses = permission_harness()
  request(first, "suspended")
  run_scheduled()
  local initial = pickers[1]
  local navigations = 0
  nvim.ui.select = function(items, options, callback)
    MiniTest.expect.equality(options.kind, "louiselm_session")
    navigations = navigations + 1
    callback(items[2])
  end
  assert(chat:switch_session())
  run_scheduled()
  MiniTest.expect.equality(navigations, 1)
  MiniTest.expect.equality(chat.current_id, "session-2")
  MiniTest.expect.equality(nvim.api.nvim_win_is_valid(initial.window), false)
  MiniTest.expect.equality(responses, {})
  assert(chat:switch("session-1"))
  run_scheduled()
  MiniTest.expect.equality(decision_view().buffer, initial.buffer)
  initial.choose(2)
  MiniTest.expect.equality(responses, {})
  decision_view().cancel()
  MiniTest.expect.equality(responses, {
    { id = "suspended", result = { outcome = { outcome = "cancelled" } } },
  })
end

T["chat"]["stock Session selector holds decisions hidden until cancellation or failure"] = function()
  local first, second = fake_session("session-1", "claude"), fake_session("session-2", "codex")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  local chat = assert(Chat.new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second, { background = true }))
  local responses = 0
  first:emit({
    type = "permission_requested",
    session_id = first.state.id,
    data = { request_id = "held", options = { "allow", "deny" } },
    respond = function()
      responses = responses + 1
      return true
    end,
  })
  assert(nvim.wait(1000, function()
    return chat.decisions:is_active()
  end))
  local initial = decision_view()
  local during
  nvim.schedule(function()
    -- Stock inputlist leaves the Session host current while processing scheduled work.
    during = { chat.decisions:is_active(), nvim.api.nvim_win_get_config(0).relative }
    nvim.api.nvim_input("0\r")
  end)
  assert(chat:switch_session())
  MiniTest.expect.equality(during, { false, "" })
  MiniTest.expect.equality(decision_view().buffer, initial.buffer)
  MiniTest.expect.equality(responses, 0)

  nvim.ui.select = function()
    error("navigation unavailable")
  end
  MiniTest.expect.equality({ chat:switch_session() }, { false, "Session picker failed" })
  MiniTest.expect.equality(decision_view().buffer, initial.buffer)
  MiniTest.expect.equality(responses, 0)
end

T["chat"]["pending Session navigation rejects stale callbacks and survives lifecycle reconciliation"] = function()
  local first, second = fake_session("session-1", "claude"), fake_session("session-2", "codex")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  local chat = assert(Chat.new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second, { background = true }))
  local request, run_scheduled, pickers, responses = permission_harness()
  request(first, "held")
  run_scheduled()
  local initial = pickers[1]
  local navigations = {}
  nvim.ui.select = function(items, _, callback)
    navigations[#navigations + 1] = { items = items, callback = callback }
  end
  assert(chat:switch_session())
  chat.decisions:present_next() -- Session retirement also requests reconciliation.
  run_scheduled()
  MiniTest.expect.equality(nvim.api.nvim_win_is_valid(initial.window), false)
  MiniTest.expect.equality(chat.decisions:is_active(), false)
  MiniTest.expect.equality({ chat:switch_session() }, { false, "a Session picker is already open" })
  MiniTest.expect.equality(#navigations, 1)
  navigations[1].callback(nil)
  assert(chat:switch_session())
  navigations[1].callback(navigations[1].items[2])
  MiniTest.expect.equality(chat.current_id, "session-1")
  MiniTest.expect.equality(chat.decisions:is_active(), false)
  navigations[2].callback(nil)
  MiniTest.expect.equality(decision_view().buffer, initial.buffer)
  assert(chat:switch_session())
  assert(chat:switch("session-2"))
  navigations[3].callback(navigations[3].items[1])
  MiniTest.expect.equality(chat.current_id, "session-2")
  MiniTest.expect.equality(responses, {})
end

T["chat"]["cancels permission decisions still queued when the chat is disposed"] = function()
  local first = fake_session("session-1", "claude")
  local second = fake_session("session-2", "codex")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:attach(second))
  local request, run_scheduled, pickers, responses = permission_harness()

  request(first, "first")
  request(second, "second")
  run_scheduled()
  MiniTest.expect.equality(#pickers, 1)

  chat:dispose()
  MiniTest.expect.equality(responses, {
    { id = "first", result = { outcome = { outcome = "cancelled" } } },
    { id = "second", result = { outcome = { outcome = "cancelled" } } },
  })

  pickers[1].choose(2)
  run_scheduled()

  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(#responses, 2)
end

T["chat"]["confirms Session close without replacing its permission picker"] = function()
  local first = fake_session("session-1", "opencode")
  first.state.status = "waiting_permission"
  first.state.acp_session_id = "acp-session"
  local chat = assert(Chat.new(fake_api(), { attention = true, attention_paste = paste_owner() }))
  assert(chat:attach(first))
  local buffer = chat:buffer()
  local request, run_scheduled, pickers, responses = permission_harness()
  local confirm = nvim.fn.confirm
  local choice = 2
  local confirmations = {}
  local attention_cleared
  chat.attention.session_disposed = function(_, id)
    attention_cleared = id
  end
  -- Preserve Keep/Escape behavior from opencode/ses_f8ae71566ffefRwvK2xZM2k3Fa,
  -- 2026-09-06: SessionClose must not answer the existing permission.
  nvim.fn.confirm = function(message, choices, default)
    confirmations[#confirmations + 1] = { message, choices, default }
    return choice
  end
  MiniTest.finally(function()
    nvim.fn.confirm = confirm
    chat:dispose()
  end)

  request(first, "first")
  run_scheduled()
  for _, answer in ipairs({ 2, 0 }) do
    choice = answer
    assert(chat:close_session())
    run_scheduled()
    MiniTest.expect.equality(responses, {})
    MiniTest.expect.equality(first.disposed, false)
    MiniTest.expect.equality(chat:buffer(), buffer)
    MiniTest.expect.equality(attention_cleared, nil)
    MiniTest.expect.equality(#pickers, 1)
  end
  MiniTest.expect.equality(confirmations[1], { "close active louiselm session? ", "&Close\n&Keep", 2 })

  choice = 1
  assert(chat:close_session())
  MiniTest.expect.equality(first.disposed, true)
  MiniTest.expect.equality(chat:buffer("session-1"), nil)
  MiniTest.expect.equality(attention_cleared, "acp-session")
  MiniTest.expect.equality({ chat:switch_session() }, { false, "no chat sessions are attached" })
  -- Delayed mapped input after buffer teardown cannot restore or answer the view.
  pickers[1].choose(2)
  run_scheduled()
  MiniTest.expect.equality(chat:buffer("session-1"), nil)
  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(responses, { { id = "first", result = { outcome = { outcome = "cancelled" } } } })
end

T["chat"]["closing a Session retires its decisions and opens only its focused survivor"] = function()
  -- Disposal ordering observed in opencode/ses_f8ad69e74ffeJtjZEVya5PPimo,
  -- proxy sessions/<id>/log.jsonl, 2026-09-06 (louiselm-z06f).
  -- Cross-Session queue interleaving below is synthetic.
  local first = fake_session("session-1", "opencode")
  local second = fake_session("session-2", "codex")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second))
  assert(chat:switch("session-1"))
  local request, run_scheduled, pickers, responses = permission_harness()
  request(first, "active")
  request(second, "other")
  request(first, "queued")
  run_scheduled()

  assert(chat:close_session())
  run_scheduled()
  MiniTest.expect.equality(first.disposed, true)
  MiniTest.expect.equality(#pickers, 2)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(pickers[1].buffer), false)
  MiniTest.expect.equality(#responses, 2)
  for _, response in ipairs(responses) do
    MiniTest.expect.equality(response.result, { outcome = { outcome = "cancelled" } })
    MiniTest.expect.equality(response.id == "active" or response.id == "queued", true)
  end

  pickers[1].choose(2)
  run_scheduled()
  MiniTest.expect.equality(#pickers, 2)
  MiniTest.expect.equality(#responses, 2)
  -- Repeated obsolete callbacks must not release or answer the new decision.
  pickers[1].choose(1)
  run_scheduled()
  MiniTest.expect.equality(
    { chat:session_options() },
    { false, "a louiselm permission decision is open; answer it first" }
  )
  MiniTest.expect.equality(#responses, 2)
  pickers[2].choose(2)
  run_scheduled()
  MiniTest.expect.equality(responses[3], {
    id = "other",
    result = { outcome = { outcome = "selected", optionId = "allow-once" } },
  })
  MiniTest.expect.equality(chat:buffer("session-1"), nil)
end

T["chat"]["Session close switches to its survivor outside a protected permission float"] = function()
  local first = fake_session("session-8", "codex")
  first.state.status = "waiting_permission"
  local second = fake_session("session-7", "codex")
  local api = fake_api()
  api.list_sessions = function()
    return first.disposed and { "session-7" } or { "session-7", "session-8" }
  end
  local chat = assert(Chat.new(api))
  assert(chat:attach(second))
  local survivor_buffer = chat:buffer()
  assert(chat:attach(first))
  local closed_buffer = chat:buffer()
  local main = nvim.api.nvim_get_current_win()
  local request, run_scheduled, pickers, responses = permission_harness()
  local timer = assert(nvim.uv.new_timer())
  local requested = false
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    request(first, "active")
    requested = true
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return requested
  end))
  run_scheduled()

  local picker_buffer = nvim.api.nvim_create_buf(false, true)
  local picker_window = nvim.api.nvim_open_win(picker_buffer, true, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 30,
    height = 1,
    style = "minimal",
  })
  -- Observed 2026-09-08, codex/01a07ecf-c12f-70d0-83f4-135dc7a91a4b:
  -- proxy/sessions/<id>/log.jsonl: permission0 -> native Close -> cancelled.
  -- Snacks win.lua:890,904 restores its own buffer synchronously on BufWinEnter;
  -- its later split/close is not needed to reproduce the invalid cursor line.
  local foreign_buffers = 0
  local autocmd = nvim.api.nvim_create_autocmd("BufWinEnter", {
    nested = true,
    callback = function()
      if nvim.api.nvim_win_is_valid(picker_window) and nvim.api.nvim_win_get_buf(picker_window) ~= picker_buffer then
        foreign_buffers = foreign_buffers + 1
        nvim.api.nvim_win_set_buf(picker_window, picker_buffer)
      end
    end,
  })
  MiniTest.finally(function()
    nvim.api.nvim_del_autocmd(autocmd)
    if nvim.api.nvim_win_is_valid(picker_window) then
      nvim.api.nvim_win_close(picker_window, true)
    end
    if nvim.api.nvim_buf_is_valid(picker_buffer) then
      nvim.api.nvim_buf_delete(picker_buffer, { force = true })
    end
    chat:dispose()
  end)
  nvim.fn.confirm = function()
    return 1
  end

  assert(chat:close_session())
  run_scheduled()

  MiniTest.expect.equality(first.disposed, true)
  MiniTest.expect.equality(second.disposed, false)
  MiniTest.expect.equality({
    nvim.api.nvim_buf_is_valid(closed_buffer),
    nvim.api.nvim_buf_is_loaded(closed_buffer),
    nvim.fn.win_findbuf(closed_buffer),
  }, { false, false, {} })
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), main)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), survivor_buffer)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(main)[1], 6)
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(picker_window), picker_buffer)
  MiniTest.expect.equality(foreign_buffers, 0)
  MiniTest.expect.equality(responses, { { id = "active", result = { outcome = { outcome = "cancelled" } } } })
  -- Navigation remains available and late input from the disposed decision is inert.
  nvim.ui.select = function(_, _, callback)
    callback(nil)
  end
  assert(chat:switch_session())
  pickers[1].choose(2)
  run_scheduled()
  MiniTest.expect.equality(#responses, 1)
  assert(chat:submit("QA-B"))
  run_scheduled()
  MiniTest.expect.equality(second.prompts, { "QA-B" })
end

T["chat"]["attaches a Session in a normal window when opened from a float"] = function()
  local main = nvim.api.nvim_get_current_win()
  local buffer = nvim.api.nvim_create_buf(false, true)
  local window = nvim.api.nvim_open_win(buffer, true, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 30,
    height = 1,
    style = "minimal",
  })
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    nvim.api.nvim_win_close(window, true)
    nvim.api.nvim_buf_delete(buffer, { force = true })
    chat:dispose()
  end)

  assert(chat:attach(fake_session("session-1", "codex")))

  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), main)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat:buffer())
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(window), buffer)
end

T["chat"]["closing a queued Session leaves another Session's active decision intact"] = function()
  local first = fake_session("session-1", "opencode")
  local second = fake_session("session-2", "codex")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second))
  assert(chat:switch("session-1"))
  local request, run_scheduled, pickers, responses = permission_harness()
  request(first, "active")
  request(second, "queued")
  run_scheduled()
  nvim.fn.confirm = function()
    return 1
  end
  assert(chat:close_session({ "session-2" }))
  MiniTest.expect.equality(responses, { { id = "queued", result = { outcome = { outcome = "cancelled" } } } })
  MiniTest.expect.equality(
    { chat:session_options() },
    { false, "a louiselm permission decision is open; answer it first" }
  )
  pickers[1].choose(2)
  run_scheduled()
  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(responses[2], {
    id = "active",
    result = { outcome = { outcome = "selected", optionId = "allow-once" } },
  })
end

T["chat"]["Session close retires a diff review and cancels permission events queued from fast callbacks"] = function()
  local path = nvim.fn.tempname()
  nvim.fn.writefile({ "before" }, path)
  local session = fake_session("session-1", "opencode")
  local chat = assert(Chat.new(fake_api()))
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    if not timer:is_closing() then
      timer:close()
    end
    chat:dispose()
    nvim.fn.delete(path)
  end)
  assert(chat:attach(session))
  local responses = {}
  local function request(id, operation)
    session:emit({
      type = "permission_requested",
      session_id = "session-1",
      data = {
        request_id = id,
        operation = operation,
        toolCall = { rawInput = { path = path, content = "after\n" } },
        options = { { optionId = "allow-once", kind = "allow_once" } },
      },
      respond = function(result)
        assert(not nvim.in_fast_event())
        responses[id] = result
        return true
      end,
    })
  end
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    request("review", { kind = "file_edit", path = path })
  end)
  assert(nvim.wait(1000, function()
    return review_buffer(path) ~= nil
  end))
  -- Queue close ahead of the UI delivery of another process event.
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    nvim.schedule(function()
      assert(chat:close_session())
    end)
    request("late", { kind = "command", command = { "git", "status" } })
  end)
  assert(nvim.wait(1000, function()
    return responses.late ~= nil
  end))
  MiniTest.expect.equality(responses, {
    review = { outcome = { outcome = "cancelled" } },
    late = { outcome = { outcome = "cancelled" } },
  })
  MiniTest.expect.equality(review_buffer(path), nil)
  MiniTest.expect.equality(nvim.fn.readfile(path), { "before" })
  MiniTest.expect.equality({ chat:switch_session() }, { false, "no chat sessions are attached" })
end

T["chat"]["refuses command pickers while a permission decision is open"] = function()
  local first = fake_session("session-1", "claude")
  first.state.status = "waiting_permission"
  first.state.config_options = {
    { id = "model", name = "Model", type = "select", current_value = "opus", options = { { value = "large" } } },
  }
  local api = fake_api()
  api.list_permissions = function()
    return {}
  end
  local chat = assert(Chat.new(api, { agents = { "one", "two" } }))
  assert(chat:attach(first))
  local request, run_scheduled, pickers, responses = permission_harness()

  request(first, "first")
  run_scheduled()
  MiniTest.expect.equality(#pickers, 1)

  local busy = "a louiselm permission decision is open; answer it first"
  MiniTest.expect.equality({ chat:pick_skill() }, { false, busy })
  MiniTest.expect.equality({ chat:pick_file() }, { false, busy })
  MiniTest.expect.equality({ chat:session_options() }, { false, busy })
  MiniTest.expect.equality({ chat:manage_permissions() }, { false, busy })
  MiniTest.expect.equality({ chat:resume_session() }, { false, busy })
  MiniTest.expect.equality({ chat:new_session() }, { nil, busy })
  MiniTest.expect.equality({ chat:hand_off() }, { false, busy })
  MiniTest.expect.equality(#pickers, 1)

  -- Closing the session stays reachable: it is the way out when a decision is stuck.
  local close_prompt
  nvim.fn.confirm = function(prompt)
    close_prompt = prompt
    return 2
  end
  assert(chat:close_session())
  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(close_prompt, "close active louiselm session? ")

  pickers[1].choose(2)
  run_scheduled()
  MiniTest.expect.equality(#responses, 1)
  nvim.ui.select = function(items, _, callback)
    MiniTest.expect.equality(#items, 1)
    MiniTest.expect.equality(items[1].id, "session-1")
    callback(nil)
  end
  assert(chat:switch_session())
  MiniTest.expect.equality(chat.current_id, "session-1")
  chat:dispose()
end

T["chat"]["closes a review and frees the chat when its request is cancelled"] = function()
  local path = nvim.fn.tempname()
  nvim.fn.writefile({ "before" }, path)
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  local request, run_scheduled, pickers, responses = permission_harness()

  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = {
      request_id = 7,
      operation = { kind = "file_edit", path = path },
      toolCall = { rawInput = { path = path, content = "after\n" } },
      options = { { optionId = "allow-once", kind = "allow_once" } },
    },
    respond = function()
      return true
    end,
  })
  request(first, "queued")
  run_scheduled()

  MiniTest.expect.equality(buffer_lines(assert(review_buffer(path)))[1], "louiselm diff: " .. path)
  MiniTest.expect.equality(
    { chat:session_options() },
    { false, "a louiselm permission decision is open; answer it first" }
  )
  MiniTest.expect.equality(#pickers, 0)

  first.state.status = "cancelling"
  first:emit({ type = "permission_cancelled", session_id = "session-1", data = { request_ids = { 7 } } })
  run_scheduled()

  MiniTest.expect.equality(review_buffer(path), nil)
  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(responses, {})

  pickers[1].cancel()
  run_scheduled()
  MiniTest.expect.equality(responses, { { id = "queued", result = { outcome = { outcome = "cancelled" } } } })
  chat:dispose()
  nvim.fn.delete(path)
end

T["chat"]["drops queued decisions whose requests were cancelled"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  local request, run_scheduled, pickers, responses = permission_harness()

  request(first, "open")
  request(first, "queued")
  run_scheduled()
  MiniTest.expect.equality(#pickers, 1)

  first:emit({
    type = "permission_cancelled",
    session_id = "session-1",
    data = { request_ids = { "open", "queued" } },
  })
  run_scheduled()

  -- Both were answered by the Session; neither may be answered again or leave a UI.
  MiniTest.expect.equality(#pickers, 1)
  MiniTest.expect.equality(responses, {})
  MiniTest.expect.equality(chat.decisions:is_active(), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(pickers[1].buffer), false)
  nvim.ui.select = function(items, _, callback)
    MiniTest.expect.equality(#items, 1)
    MiniTest.expect.equality(items[1].id, "session-1")
    callback(nil)
  end
  assert(chat:switch_session())
  MiniTest.expect.equality(chat.current_id, "session-1")
  chat:dispose()
end

T["chat"]["cancels a permission request delivered after disposal"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  local request, run_scheduled, pickers, responses = permission_harness()

  request(first, "first")
  chat:dispose()
  run_scheduled()

  MiniTest.expect.equality(#pickers, 0)
  MiniTest.expect.equality(responses, { { id = "first", result = { outcome = { outcome = "cancelled" } } } })
end

T["chat"]["cancels a queued permission choice after disposal"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  settle_decision_focus()
  local original_schedule = nvim.schedule
  local scheduled = {}
  local response
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)

  first:emit({
    type = "permission_requested",
    session_id = "session-1",
    data = { operation = { kind = "unknown" }, options = { "allow", "deny" } },
    respond = function(result)
      response = result
      return true
    end,
  })
  drain_decision_work(scheduled)
  local picker = decision_view()
  chat:dispose()
  picker.choose(1)

  rawset(nvim, "schedule", original_schedule)
  MiniTest.expect.equality(response, { outcome = { outcome = "cancelled" } })
end

T["chat"]["queues context items as ACP text before the user prompt"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:queue_context({ label = "file: init.lua", text = "Referenced file: init.lua" }))

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines("claude · session-1", "status=ready · display=Your turn", {
      "",
      "> [context: file: init.lua] ",
    })
  )
  assert(submit(chat, "Review this"))

  MiniTest.expect.equality(first.prompts, {
    {
      { type = "text", text = "Referenced file: init.lua" },
      { type = "text", text = "Review this" },
    },
  })
  chat:dispose()
end

T["chat"]["keeps the skill resource body independently folded inside submitted contexts"] = function()
  for _, embedded_context in ipairs({ false, true }) do
    local created = fake_session("session-1", "claude")
    created.state.skills_policy = "inject"
    created.state.embedded_context = embedded_context
    local api = fake_api()
    api.create_session = function()
      return created
    end
    local chat = assert(Chat.new(api, {
      agents = { "claude" },
      skill_catalog = "catalog line one\ncatalog line two",
    }))
    MiniTest.finally(function()
      chat:dispose()
    end)
    assert(chat:new_session("claude"))
    assert(chat:queue_context({ label = "file: init.lua", text = "first line\nsecond line" }))
    assert(chat:queue_context({ label = "AGENTS.md", uri = "file:///repo/AGENTS.md" }))

    assert(submit(chat, "Review this"))

    MiniTest.expect.equality(created.prompts[1], {
      embedded_context and {
        type = "resource",
        resource = {
          uri = "louiselm://skills/index",
          mimeType = "text/plain",
          text = "catalog line one\ncatalog line two",
        },
      } or { type = "text", text = "catalog line one\ncatalog line two" },
      { type = "text", text = "first line\nsecond line" },
      { type = "resource_link", uri = "file:///repo/AGENTS.md", name = "AGENTS.md" },
      { type = "text", text = "Review this" },
    })
    MiniTest.expect.equality(buffer_lines(chat:buffer()), {
      "# claude · session-1",
      "Session: status=ready · display=Your turn · skills=inject",
      "ACP options:",
      "Telemetry:",
      "",
      "> [contexts: skill-index · file: init.lua · AGENTS.md]",
      "[context: skill-index]",
      "type: resource",
      "uri: louiselm://skills/index",
      "mimeType: text/plain",
      "[body: skill-index]",
      "  catalog line one",
      "  catalog line two",
      "[context: file: init.lua]",
      "first line",
      "second line",
      "[context: AGENTS.md]",
      "type: resource_link",
      "name: AGENTS.md",
      "uri: file:///repo/AGENTS.md",
      "> Review this",
      "",
      "> ",
    })
    MiniTest.expect.equality(nvim.api.nvim_get_option_value("buftype", { buf = chat:buffer() }), "nofile")
    MiniTest.expect.equality(nvim.api.nvim_get_option_value("swapfile", { buf = chat:buffer() }), false)
    MiniTest.expect.equality(nvim.api.nvim_get_option_value("foldmethod", { win = 0 }), "manual")
    MiniTest.expect.equality({ fold_range(6) }, { 6, 20 })
    MiniTest.expect.equality(fold_range(21), -1)

    nvim.api.nvim_win_set_cursor(0, { 6, 0 })
    nvim.api.nvim_cmd({ cmd = "normal", args = { "zo" }, bang = true }, {})
    MiniTest.expect.equality(fold_range(6), -1)
    MiniTest.expect.equality(fold_range(8), -1)
    MiniTest.expect.equality({ fold_range(12) }, { 11, 13 })
    MiniTest.expect.equality(fold_range(14), -1)
    MiniTest.expect.equality(fold_range(17), -1)
    nvim.api.nvim_win_set_cursor(0, { 11, 0 })
    nvim.api.nvim_cmd({ cmd = "normal", args = { "zo" }, bang = true }, {})
    MiniTest.expect.equality(fold_range(12), -1)
    MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(chat:buffer(), 11, 13, false), {
      "  catalog line one",
      "  catalog line two",
    })
    nvim.api.nvim_cmd({ cmd = "normal", args = { "zc" }, bang = true }, {})
    nvim.api.nvim_win_set_cursor(0, { 6, 0 })
    nvim.api.nvim_cmd({ cmd = "normal", args = { "zc" }, bang = true }, {})
    assert(submit(chat, "Next"))
    MiniTest.expect.equality(created.prompts[2], "Next")
    chat:dispose()
  end
end

T["chat"]["keeps unsent context in its queue entry without creating a submitted fold"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:queue_context({ label = "file", text = "file body" }))
  first.prompt_error = "write failed"

  local request_id = submit(chat, "draft")

  MiniTest.expect.equality(request_id, true)
  MiniTest.expect.equality(table.concat(buffer_lines(chat:buffer()), "\n"):find("[contexts:", 1, true), nil)
  MiniTest.expect.equality(fold_range(6), -1)
  local unsent = first:queue_inspect().active
  MiniTest.expect.equality(unsent.contexts, { { label = "file", text = "file body" } })
  first.prompt_error = nil
  replace_unsent_and_continue(first)
  assert(nvim.wait(1000, function()
    return #first.prompts == 1
  end, 10))
  nvim.wait(20)
  local lines = buffer_lines(chat:buffer())
  local context_line
  for index, line in ipairs(lines) do
    if line:find("[contexts:", 1, true) then
      context_line = index
      break
    end
  end
  assert(context_line ~= nil)
  MiniTest.expect.equality({ fold_range(context_line) }, { context_line, context_line + 2 })
  chat:dispose()
end

T["chat"]["applies a queued context fold when its hidden session buffer is focused"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  first.state.status = "prompting"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:queue_context({ label = "file", text = "queued body" }))
  assert(submit(chat, "queued prompt"))
  assert(chat:attach(second))

  first.state.status = "ready"
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return #first.prompts == 1
  end, 1)
  assert(chat:switch("session-1"))

  MiniTest.expect.equality(first.prompts[1], {
    { type = "text", text = "queued body" },
    { type = "text", text = "queued prompt" },
  })
  MiniTest.expect.equality({ fold_range(6) }, { 6, 8 })
  chat:dispose()
end

T["chat"]["installs the nested catalog fold after a hidden first prompt and preserves prompt navigation"] = function()
  local first = fake_session("session-1", "one")
  first.state.skills_policy = "inject"
  local api = fake_api()
  api.create_session = function()
    return first
  end
  local chat = assert(Chat.new(api, { agents = { "one" }, skill_catalog = "> catalog example" }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:new_session("one"))
  first.state.status = "prompting"
  assert(submit(chat, "queued prompt"))
  assert(chat:attach(fake_session("session-2", "two")))

  first.state.status = "ready"
  first:emit({ type = "turn_done", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return #first.prompts == 1
  end, 1)
  assert(chat:switch("session-1"))

  MiniTest.expect.equality({ fold_range(6) }, { 6, 12 })
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  nvim.api.nvim_cmd({ cmd = "normal", args = { "zo" }, bang = true }, {})
  MiniTest.expect.equality({ fold_range(12) }, { 11, 12 })
  MiniTest.expect.equality(buffer_lines(chat:buffer())[12], "  > catalog example")
  MiniTest.expect.equality(fold_range(13), -1)
  nvim.api.nvim_win_set_cursor(0, { #buffer_lines(chat:buffer()), 0 })
  nvim.api.nvim_feedkeys("[u", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "> queued prompt")
end

T["chat"]["positions the cursor after queued context, not before it"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:queue_context({ label = "file: init.lua", text = "Referenced file: init.lua" }))

  local lines = buffer_lines(chat:buffer())
  local line = lines[#lines]
  local window = nvim.api.nvim_get_current_win()
  -- Headless tests never enter insert mode, so the cursor clamps to the last
  -- valid column; the point being proven is that it moved to line-end (past
  -- the queued "[context: ...]" chip), not that it stayed at the fixed
  -- column 2 the pre-fix code left it at regardless of chip length.
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(window), { #lines, #line - 1 })

  chat:dispose()
end

T["chat"]["sends a queued resource-link context item as an ACP resource_link block"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:queue_context({ label = "AGENTS.md", uri = "file:///repo/AGENTS.md" }))
  assert(submit(chat, "hello"))

  MiniTest.expect.equality(first.prompts, {
    {
      { type = "resource_link", uri = "file:///repo/AGENTS.md", name = "AGENTS.md" },
      { type = "text", text = "hello" },
    },
  })
  chat:dispose()
end

T["chat"]["queues configured instructions context only for a brand-new session"] = function()
  local created_session = fake_session("session-1", "claude")
  local api = fake_api()
  api.create_session = function()
    return created_session
  end
  local chat = assert(Chat.new(api, {
    agents = { "claude" },
    instructions_context = { label = "AGENTS.md", uri = "file:///repo/AGENTS.md" },
  }))

  assert(chat:new_session("claude"))
  assert(submit(chat, "hello"))

  MiniTest.expect.equality(created_session.prompts, {
    {
      { type = "resource_link", uri = "file:///repo/AGENTS.md", name = "AGENTS.md" },
      { type = "text", text = "hello" },
    },
  })
  chat:dispose()
end

T["chat"]["does not inject instructions context into an attached, already-existing session"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api(), {
    instructions_context = { label = "AGENTS.md", uri = "file:///repo/AGENTS.md" },
  }))
  assert(chat:attach(first))
  assert(submit(chat, "hello"))

  MiniTest.expect.equality(first.prompts, { "hello" })
  chat:dispose()
end

T["chat"]["renders state telemetry and reported-only usage"] = function()
  local first = fake_session("session-1", "claude")
  first.state.acp_session_id = "acp-session-1"
  first.state.current_turn = 1
  first.state.config_options = {
    { id = "model", name = "Model", category = "model", type = "select", current_value = "opus", options = {} },
    { id = "brave", name = "Brave", type = "boolean", current_value = true },
  }
  first.state.context = { used = 95, size = 100, percentage = 95, pressure = "critical", stale = false }
  first.state.cost = { amount = 1.5, currency = "USD" }
  local original_select = nvim.ui.select
  nvim.ui.select = function(_, _, callback)
    callback(nil)
  end
  local chat = assert(Chat.new(fake_api()))
  local usage = assert(Usage.new(nvim.fn.tempname()))
  chat.usage = usage
  assert(chat:attach(first))
  first.state.usage = { input_tokens = 12, cached_read_tokens = 3 }
  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return #buffer_lines(chat:buffer()) == 7
  end, 1)
  nvim.ui.select = original_select

  MiniTest.expect.equality(
    buffer_lines(chat:buffer()),
    chat_lines(
      "claude/acp-session-1 · session-1",
      "status=ready · display=Your turn",
      { "", "[usage] input_tokens=12 · cached_read_tokens=3", "", "> " },
      "Model=opus · Brave=true",
      "context=95/100 (95%) · cost=1.5 USD"
    )
  )
  MiniTest.expect.equality(nvim.uv.fs_stat(usage.path), nil)
  chat:dispose()
end

T["chat"]["groups session diagnostics and keeps telemetry in the window bar"] = function()
  local first = fake_session("session-1", "codex")
  first.state.acp_session_id = "acp-session-1"
  first.state.skills_policy = "native"
  first.state.context = { used = 148222, size = 258400, percentage = 57.361455, pressure = "normal", stale = false }
  first.state.cost = { amount = 1.5, currency = "USD" }
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  first.state.config_options = {
    { id = "mode", name = "Mode", type = "select", current_value = "agent", options = {} },
    { id = "fast", name = "Fast mode", type = "boolean", current_value = false },
  }
  first:emit({ type = "config_options_changed", session_id = "session-1", data = first.state.config_options })
  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[3] == "ACP options: Mode=agent · Fast mode=false"
  end, 1)

  MiniTest.expect.equality(nvim.list_slice(buffer_lines(chat:buffer()), 1, 4), {
    "# codex/acp-session-1 · session-1",
    "Session: status=ready · display=Your turn · skills=native",
    "ACP options: Mode=agent · Fast mode=false",
    "Telemetry: context=148222/258400 (57%) · cost=1.5 USD",
  })
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusReady#Your turn%* · %<%#Normal#codex%* · %98@v:lua.__louiselm_winbar_click@%#LouiselmAcpValue#opts%*%X · %#LouiselmDerivedValue#ctx 57%%%* · %#LouiselmAcpValue#cost=1.5 USD%*"
  )
  MiniTest.expect.equality(header_highlights(chat:buffer()), {
    { text = "display=Your turn", group = "LouiselmStatusReady" },
    { text = "Mode=agent", group = "LouiselmAcpValue" },
    { text = "Fast mode=false", group = "LouiselmAcpValue" },
    { text = "context=148222/258400", group = "LouiselmAcpValue" },
    { text = "57%", group = "LouiselmDerivedValue" },
    { text = "cost=1.5 USD", group = "LouiselmAcpValue" },
  })
  chat:dispose()
end

T["chat"]["omits unavailable telemetry and refreshes stale and cleared values"] = function()
  local first = fake_session("session-1", "codex")
  first.state.skills_policy = "inject"
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  MiniTest.expect.equality(
    buffer_lines(chat:buffer())[2],
    "Session: status=ready · display=Your turn · skills=inject"
  )
  MiniTest.expect.equality(buffer_lines(chat:buffer())[4], "Telemetry:")
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusReady#Your turn%* · %<%#Normal#codex%*"
  )

  first.state.context = { used = 50, size = 100, percentage = 50, pressure = "normal", stale = false }
  first.state.cost = { amount = 2, currency = "U%S\nX" }
  first:emit({ type = "usage_updated", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[4] == "Telemetry: context=50/100 (50%) · cost=2 U%S X"
  end, 1)
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusReady#Your turn%* · %<%#Normal#codex%* · %#LouiselmDerivedValue#ctx 50%%%* · %#LouiselmAcpValue#cost=2 U%%S X%*"
  )

  first.state.context.stale = true
  first:emit({ type = "config_options_changed", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[4]:find("50%% stale", 1) ~= nil
  end, 1)
  MiniTest.expect.equality(buffer_lines(chat:buffer())[4], "Telemetry: context=50/100 (50% stale) · cost=2 U%S X")

  first.state.context = { used = 60, size = 100, percentage = 60, pressure = "normal", stale = false }
  first.state.cost = nil
  first:emit({ type = "usage_updated", session_id = "session-1", data = {} })
  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[4] == "Telemetry: context=60/100 (60%)"
  end, 1)
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusReady#Your turn%* · %<%#Normal#codex%* · %#LouiselmDerivedValue#ctx 60%%%*"
  )
  chat:dispose()
end

T["chat"]["uses semantic window bar highlights for every lifecycle state"] = function()
  local cases = {
    { status = "ready", label = "Your turn", group = "LouiselmStatusReady" },
    { status = "prompting", label = "Model responding", group = "LouiselmStatusActive" },
    { status = "running", label = "Model responding", group = "LouiselmStatusActive" },
    { status = "waiting_permission", label = "Permission needed", group = "LouiselmStatusWarning" },
    { status = "cancelling", label = "Stopping", group = "LouiselmStatusWarning" },
    { status = "starting", label = "Starting", group = "LouiselmStatusActive" },
    { status = "configuring", label = "Starting", group = "LouiselmStatusActive" },
    { status = "error", label = "Error", group = "LouiselmStatusError" },
    { status = "disposed", label = "Unavailable", group = "LouiselmStatusWarning" },
  }
  for _, case in ipairs(cases) do
    local session = fake_session("session-" .. case.status, "codex")
    session.state.status = case.status
    local chat = assert(Chat.new(fake_api()))
    assert(chat:attach(session))
    MiniTest.expect.equality(
      nvim.api.nvim_get_option_value("winbar", { win = 0 }),
      "%#" .. case.group .. "#" .. case.label .. "%* · %<%#Normal#codex%*"
    )
    chat:dispose()
  end
end

T["chat"]["preserves user provenance highlight overrides"] = function()
  nvim.api.nvim_set_hl(0, "LouiselmAcpValue", { fg = 0x123456 })
  MiniTest.finally(function()
    nvim.api.nvim_set_hl(0, "LouiselmAcpValue", { link = "Identifier" })
  end)

  local chat = assert(Chat.new(fake_api()))

  MiniTest.expect.equality(nvim.api.nvim_get_hl(0, { name = "LouiselmAcpValue" }).fg, 0x123456)
  chat:dispose()
end

T["chat"]["shows whose turn it is in the session header"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  MiniTest.expect.equality(buffer_lines(chat:buffer())[2], "Session: status=ready · display=Your turn")

  first.state.status = "prompting"
  first:emit({
    type = "state_changed",
    session_id = "session-1",
    data = { status = "prompting" },
  })
  nvim.wait(100, function()
    return buffer_lines(chat:buffer())[2] == "Session: status=prompting · display=Model responding"
  end, 1)

  MiniTest.expect.equality(buffer_lines(chat:buffer())[2], "Session: status=prompting · display=Model responding")
  chat:dispose()
end

T["chat"]["keeps the turn label visible in the window bar"] = function()
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusReady#Your turn%* · %<%#Normal#claude%*"
  )

  first.state.status = "prompting"
  first:emit({
    type = "state_changed",
    session_id = "session-1",
    data = { status = "prompting" },
  })
  nvim.wait(100, function()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 })
      == "%#LouiselmStatusActive#Model responding%* · %<%#Normal#claude%*"
  end, 1)

  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusActive#Model responding%* · %<%#Normal#claude%*"
  )
  chat:dispose()
end

T["chat"]["unsupported limits stay inspectable and fold without hiding background attention"] = function()
  local api = fake_api()
  api.limits.stock = { agent = "stock", status = "unsupported" }
  local chat = assert(Chat.new(api))
  local split
  MiniTest.finally(function()
    if split ~= nil and nvim.api.nvim_win_is_valid(split) then
      nvim.api.nvim_win_close(split, true)
    end
    chat:dispose()
  end)
  local background = fake_session("background", "other")
  background.state.status = "waiting_permission"
  assert(chat:attach(background))
  assert(chat:attach(fake_session("active", "stock")))
  local window = nvim.api.nvim_get_current_win()
  local bar = nvim.api.nvim_get_option_value("winbar", { win = window })
  MiniTest.expect.equality(bar:find("limits n/a", 1, true) ~= nil, true)
  assert(chat:winbar_click(99))
  local buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(buffer), "louiselm://limits/stock")
  MiniTest.expect.equality(
    nvim.tbl_contains(buffer_lines(buffer), "Account limits are unavailable: this Agent does not advertise support."),
    true
  )
  nvim.api.nvim_buf_delete(buffer, { force = true })

  -- A real window resize must drop the marker and its click target together.
  nvim.cmd("vsplit")
  split = nvim.api.nvim_get_current_win()
  nvim.api.nvim_set_current_win(window)
  nvim.api.nvim_win_set_width(window, 24)
  nvim.api.nvim_exec_autocmds("WinResized", {})
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      bar = nvim.api.nvim_get_option_value("winbar", { win = window })
      return bar:find("limits n/a", 1, true) == nil
    end, 1),
    true
  )
  MiniTest.expect.equality(bar:find("! other", 1, true) ~= nil, true)
  MiniTest.expect.equality(chat:winbar_click(99, window), false)
end

T["chat"]["shows clickable Agent limits in the window bar"] = function()
  local first = fake_session("session-1", "codex")
  -- Identity shape observed in codex/01a07a71-7d3a-75d1-bb0a-697e41ba71f8
  -- (louiselm-z0db); this tests presentation, not ACP event ordering.
  first.state.acp_session_id = "acp-session-1"
  first.state.name = "renamed"
  first.state.context = { used = 50, size = 100, percentage = 50 }
  first.state.cost = { amount = 1.5, currency = "USD" }
  local api = fake_api()
  api.limits.codex = {
    agent = "codex",
    status = "fresh",
    snapshot = {
      default_bucket_id = "codex",
      buckets = {
        {
          id = "codex",
          label = "Codex",
          windows = { { used_percent = 50, duration_mins = 300, resets_at = os.time() + 7200 } },
        },
      },
    },
  }
  local chat = assert(Chat.new(api))
  assert(chat:attach(first))
  local chat_window = nvim.api.nvim_get_current_win()
  local winbar = nvim.api.nvim_get_option_value("winbar", { win = 0 })

  MiniTest.expect.equality(
    nvim.api.nvim_eval_statusline(winbar, { use_winbar = true, maxwidth = 200 }).str,
    "Your turn · renamed · codex · limits 50%/5h ↻2h · ctx 50% · cost=1.5 USD"
  )
  assert(chat:winbar_click(99))
  local limits_window = nvim.api.nvim_get_current_win()
  local limits_buffer = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(limits_buffer), "louiselm://limits/codex")
  MiniTest.expect.equality(nvim.api.nvim_win_get_config(limits_window).relative, "editor")
  MiniTest.expect.equality(nvim.api.nvim_win_get_config(limits_window).border[1], "╭")
  MiniTest.expect.equality(nvim.api.nvim_win_get_config(chat_window).relative, "")
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(limits_buffer), "### Codex (codex) [default]"), true)
  local close
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(limits_buffer, "n")) do
    if mapping.lhs == "q" then
      close = mapping.callback
      break
    end
  end
  assert(type(close) == "function", "account limits inspector has no q mapping")
  api:emit_limits({
    agent = "codex",
    status = "fresh",
    snapshot = {
      default_bucket_id = "codex",
      buckets = {
        {
          id = "codex",
          label = "Codex",
          windows = { { used_percent = 51, duration_mins = 300, resets_at = os.time() + 7200 } },
        },
      },
    },
  })
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return nvim.tbl_contains(buffer_lines(0), "49% left · 51% used")
    end, 1),
    true
  )
  close()
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), chat_window)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(limits_buffer), false)
  chat:dispose()
end

T["chat"]["shows active identity and omits redundant Session names"] = function()
  local cases = {
    { status = "starting", expected = "Starting · codex" },
    { name = "session-1", expected = "Your turn · codex" },
    { name = "", expected = "Your turn · codex" },
    { name = "acp-session-1", source = "loaded", expected = "Your turn · codex" },
    { name = "codex/acp-session-1", expected = "Your turn · codex" },
    { name = "codex", expected = "Your turn · codex" },
    { name = "Review\n100%", expected = "Your turn · Review 100% · codex" },
  }
  for _, case in ipairs(cases) do
    local session = fake_session("session-1", "codex")
    session.state.status = case.status or "ready"
    session.state.acp_session_id = case.status == nil and "acp-session-1" or nil
    session.state.name = case.name
    session.state.source = case.source
    local chat = assert(Chat.new(fake_api()))
    assert(chat:attach(session))
    local winbar = nvim.api.nvim_get_option_value("winbar", { win = 0 })
    MiniTest.expect.equality(nvim.api.nvim_eval_statusline(winbar, { use_winbar = true }).str, case.expected)
    chat:dispose()
  end
end

T["chat"]["schedules identity updates and ignores queued refreshes after disposal"] = function()
  local session = fake_session("session-1", "co%dex")
  session.state.status = "starting"
  local window = nvim.api.nvim_get_current_win()
  local previous_winbar = nvim.api.nvim_get_option_value("winbar", { win = window })
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local timer = assert(nvim.uv.new_timer())
  local emitted_in_fast_event = false
  timer:start(0, 0, function()
    timer:close()
    emitted_in_fast_event = nvim.in_fast_event()
    session.state.status = "ready"
    session.state.acp_session_id = "acp%id"
    session.state.name = "Review\n100%"
    session:emit({ type = "state_changed", session_id = "session-1", data = { status = "ready" } })
  end)
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      local winbar = nvim.api.nvim_get_option_value("winbar", { win = window })
      return emitted_in_fast_event
        and nvim.api.nvim_eval_statusline(winbar, { use_winbar = true }).str == "Your turn · Review 100% · co%dex"
    end, 1),
    true
  )

  session.state.name = "Too late"
  session:emit({ type = "state_changed", session_id = "session-1", data = { status = "ready" } })
  chat:dispose()
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return drained
    end, 1),
    true
  )
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("winbar", { win = window }), previous_winbar)
end

T["chat"]["schedules live limit rendering and deduplicates alerts across Sessions"] = function()
  local first = fake_session("session-1", "codex")
  local second = fake_session("session-2", "codex")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  local reset = os.time() + 7200
  api.limits.codex = {
    agent = "codex",
    status = "fresh",
    snapshot = {
      default_bucket_id = "codex",
      buckets = {
        { id = "codex", windows = { { used_percent = 50, duration_mins = 300, resets_at = reset } } },
      },
    },
  }
  local notifications = {}
  local original_notify = nvim.notify
  rawset(nvim, "notify", function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
  end)
  MiniTest.finally(function()
    rawset(nvim, "notify", original_notify)
  end)
  local chat = assert(Chat.new(api))
  assert(chat:attach(first))
  assert(chat:attach(second))

  local timer = assert(nvim.uv.new_timer())
  local emitted_in_fast_event = false
  timer:start(0, 0, function()
    emitted_in_fast_event = nvim.in_fast_event()
    api:emit_limits({
      agent = "codex",
      status = "fresh",
      snapshot = {
        default_bucket_id = "codex",
        buckets = {
          { id = "codex", windows = { { used_percent = 81, duration_mins = 300, resets_at = reset } } },
        },
      },
    })
    timer:stop()
    timer:close()
  end)
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return emitted_in_fast_event
        and #notifications == 1
        and nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("19%%/5h", 1, true) ~= nil
    end, 1),
    true
  )
  MiniTest.expect.equality(notifications[1].level, nvim.log.levels.WARN)

  api:emit_limits(api.limits.codex)
  api:emit_limits({
    agent = "codex",
    status = "fresh",
    snapshot = {
      default_bucket_id = "codex",
      buckets = {
        {
          id = "codex",
          reached_type = "weekly",
          windows = { { used_percent = 91, duration_mins = 300, resets_at = reset } },
        },
      },
    },
  })
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return #notifications == 2
    end, 1),
    true
  )
  MiniTest.expect.equality(notifications[2].level, nvim.log.levels.ERROR)

  api:emit_limits({
    agent = "codex",
    status = "stale",
    snapshot = api.limits.codex.snapshot,
  })
  nvim.wait(50)
  MiniTest.expect.equality(#notifications, 2)

  chat:dispose()
  api:emit_limits({ agent = "codex", status = "empty", snapshot = { buckets = {} } })
  nvim.wait(50)
  MiniTest.expect.equality(#notifications, 2)
end

T["chat"]["marks a visible limit stale when its reset passes without an update"] = function()
  local first = fake_session("session-1", "codex")
  local api = fake_api()
  api.limits.codex = {
    agent = "codex",
    status = "fresh",
    snapshot = {
      default_bucket_id = "codex",
      buckets = {
        {
          id = "codex",
          windows = { { used_percent = 50, duration_mins = 60, resets_at = os.time() + 1 } },
        },
      },
    },
  }
  local chat = assert(Chat.new(api))
  assert(chat:attach(first))

  MiniTest.expect.equality(
    nvim.wait(2000, function()
      return nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("stale", 1, true) ~= nil
    end, 10),
    true
  )
  chat:dispose()
end

T["chat"]["mouse hover reveals the winbar Session identity without taking focus"] = function()
  local old_mouse, old_move = nvim.o.mouse, nvim.o.mousemoveevent
  local listeners = nvim.on_key()
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
    nvim.o.mouse, nvim.o.mousemoveevent = old_mouse, old_move
    nvim.cmd("only!")
  end)
  nvim.o.mouse, nvim.o.mousemoveevent = "a", true
  local first, second = fake_session("first", "codex"), fake_session("second", "codex")
  first.state.acp_session_id, second.state.acp_session_id = "acp-first", "acp-second"
  assert(chat:attach(first))
  local first_win = nvim.api.nvim_get_current_win()
  nvim.cmd("vsplit")
  assert(chat:attach(second))
  local focused = nvim.api.nvim_get_current_win()
  -- Neovim 0.13 stopped invoking vim.on_key() for keys consumed by getchar(),
  -- which is how this test used to pump the queued move, so the hover observer
  -- never ran. Feed the key instead; nvim_input_mouse still sets the position
  -- getmousepos() reports. "x" completes the pending command with a trailing
  -- ESC, and that ESC supersedes the hover work the move just queued, so "!"
  -- is required to leave the move last (louiselm-dhqgv).
  local mouse_move = nvim.api.nvim_replace_termcodes("<MouseMove>", true, false, true)
  local function deliver_move()
    nvim.api.nvim_feedkeys(mouse_move, "nx!", false)
  end
  local function move(window, column, row)
    nvim.cmd("redraw")
    local pos = nvim.api.nvim_win_get_position(window)
    nvim.api.nvim_input_mouse("move", "", "", 0, pos[1] + (row or 0), pos[2] + column - 1)
    deliver_move()
    nvim.wait(30)
  end
  local function tooltip()
    for _, win in ipairs(nvim.api.nvim_list_wins()) do
      if nvim.api.nvim_win_get_config(win).relative ~= "" then
        return win, nvim.api.nvim_buf_get_lines(nvim.api.nvim_win_get_buf(win), 0, -1, false)
      end
    end
  end
  move(first_win, 13)
  local popup, lines = tooltip()
  MiniTest.expect.equality(lines, { "codex/acp-first" })
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), focused)
  move(first_win, 17)
  MiniTest.expect.equality(tooltip(), popup)
  move(first_win, 18)
  MiniTest.expect.equality(tooltip(), nil)
  move(first_win, 12)
  MiniTest.expect.equality(tooltip(), nil)
  move(focused, 13)
  local _, second_lines = tooltip()
  MiniTest.expect.equality(second_lines, { "codex/acp-second" })
  move(focused, 13, 1)
  MiniTest.expect.equality(tooltip(), nil)
  nvim.o.mousemoveevent = false
  move(first_win, 13)
  MiniTest.expect.equality(tooltip(), nil)
  nvim.o.mousemoveevent = true
  move(first_win, 14)
  MiniTest.expect.equality(select(2, tooltip()), { "codex/acp-first" })
  nvim.api.nvim_exec_autocmds("WinResized", {})
  MiniTest.expect.equality(tooltip(), nil)
  nvim.wait(30)
  move(first_win, 13)
  nvim.api.nvim_feedkeys("l", "xt", false)
  nvim.wait(30)
  MiniTest.expect.equality(tooltip(), nil)
  local pending_pos = nvim.api.nvim_win_get_position(first_win)
  nvim.api.nvim_input_mouse("move", "", "", 0, pending_pos[1], pending_pos[2] + 13)
  deliver_move()
  nvim.api.nvim_feedkeys("l", "xt", false)
  nvim.wait(30)
  MiniTest.expect.equality(tooltip(), nil)
  second.state.acp_session_id = nil
  assert(chat:switch("second"))
  move(focused, 13)
  MiniTest.expect.equality(tooltip(), nil)
  move(first_win, 13)
  -- Drain a real mouse event into the observer, then dispose before its scheduled UI work.
  local pos = nvim.api.nvim_win_get_position(first_win)
  nvim.api.nvim_input_mouse("move", "", "", 0, pos[1], pos[2] + 13)
  deliver_move()
  chat:dispose()
  nvim.wait(30)
  MiniTest.expect.equality(tooltip(), nil)
  MiniTest.expect.equality(nvim.on_key(), listeners)
end

T["chat"]["shows every background session in a clickable window bar strip"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  local chat = assert(Chat.new(api))
  assert(chat:attach(first))
  assert(chat:attach(second))

  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }),
    "%#LouiselmStatusReady#Your turn%* · %<%#Normal#two%*%=%1@v:lua.__louiselm_winbar_click@%#LouiselmStatusReady#● one%*%X"
  )
  assert(chat:winbar_click(1))
  MiniTest.expect.equality(chat.current_id, "session-1")
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("Your turn%* · %<%#Normal#one%*", 1, true) ~= nil,
    true
  )
  chat:dispose()
end

T["chat"]["follows a window bar target in the clicked window"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  local chat = assert(Chat.new(api))
  assert(chat:attach(first))
  assert(chat:attach(second))
  local clicked_window = nvim.api.nvim_get_current_win()
  nvim.cmd.vsplit()
  local other_window = nvim.api.nvim_get_current_win()

  assert(chat:winbar_click(1, clicked_window))

  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), clicked_window)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat:buffer("session-1"))
  nvim.api.nvim_win_close(other_window, true)
  chat:dispose()
end

T["chat"]["highlights an unseen completed turn until its session is focused"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  local chat = assert(Chat.new(api))
  assert(chat:attach(first))
  assert(chat:attach(second))

  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("%#LouiselmStatusWarning#● one%*", 1, true)
      ~= nil
  end, 1)

  assert(chat:switch("session-1"))
  assert(chat:switch("session-2"))
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("%#LouiselmStatusReady#● one%*", 1, true) ~= nil,
    true
  )

  first.state.status = "waiting_permission"
  first:emit({ type = "state_changed", session_id = "session-1", data = { status = "waiting_permission" } })
  nvim.wait(100, function()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("%#LouiselmStatusWarning#! one%*", 1, true) ~= nil
  end, 1)
  assert(chat:switch("session-1"))
  assert(chat:switch("session-2"))
  MiniTest.expect.equality(
    nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("%#LouiselmStatusWarning#! one%*", 1, true) ~= nil,
    true
  )

  first.state.status = "prompting"
  first:emit({ type = "state_changed", session_id = "session-1", data = { status = "prompting" } })
  nvim.wait(100, function()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("%#LouiselmStatusActive#… one%*", 1, true)
      ~= nil
  end, 1)
  first.state.status = "error"
  first:emit({ type = "state_changed", session_id = "session-1", data = { status = "error" } })
  nvim.wait(100, function()
    return nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("%#LouiselmStatusError#✗ one%*", 1, true) ~= nil
  end, 1)
  chat:dispose()
end

T["chat"]["defers background window bar refreshes from fast events"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:attach(second))
  local timer = assert(nvim.uv.new_timer())
  local emitted_in_fast_event = false
  first.state.status = "prompting"
  timer:start(0, 0, function()
    emitted_in_fast_event = nvim.in_fast_event()
    first:emit({ type = "state_changed", session_id = "session-1", data = { status = "prompting" } })
    timer:stop()
    timer:close()
  end)

  local rendered = nvim.wait(100, function()
    return emitted_in_fast_event
      and nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("%#LouiselmStatusActive#… one%*", 1, true)
        ~= nil
  end, 1)

  MiniTest.expect.equality(rendered, true)
  chat:dispose()
end

T["chat"]["keeps attention sessions visible when quiet sessions overflow"] = function()
  local original_columns = nvim.o.columns
  local original_select = nvim.ui.select
  MiniTest.finally(function()
    nvim.o.columns = original_columns
    nvim.ui.select = original_select
  end)
  nvim.o.columns = 32

  local urgent = fake_session("session-1", "urgent")
  urgent.state.status = "waiting_permission"
  local quiet_one = fake_session("session-2", "very-long-quiet-one")
  local quiet_two = fake_session("session-3", "very-long-quiet-two")
  local current = fake_session("session-4", "current")
  current.state.acp_session_id = "01a07a71-7d3a-75d1-bb0a-697e41ba71f8"
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2", "session-3", "session-4" }
  end
  local chat = assert(Chat.new(api))
  assert(chat:attach(urgent))
  assert(chat:attach(quiet_one))
  assert(chat:attach(quiet_two))
  assert(chat:attach(current))
  local picker_opened = false
  nvim.ui.select = function(_, _, callback)
    picker_opened = true
    callback(nil)
  end
  local winbar = nvim.api.nvim_get_option_value("winbar", { win = 0 })

  MiniTest.expect.equality(winbar:find("! urgent", 1, true) ~= nil, true)
  MiniTest.expect.equality(winbar:find("+2", 1, true) ~= nil, true)
  MiniTest.expect.equality(winbar:find("very%-long", 1) == nil, true)
  local rendered = nvim.api.nvim_eval_statusline(winbar, { use_winbar = true, maxwidth = 32 }).str
  MiniTest.expect.equality(rendered:find("Your turn", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("! urgent", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("+2", 1, true) ~= nil, true)
  assert(chat:winbar_click(1))
  MiniTest.expect.equality(picker_opened, true)
  chat:dispose()
end

T["chat"]["keeps autonomous processing active and queues input until idle"] = function()
  local session = fake_session("session-1", "claude")
  session.state.status = "running"
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(submit(chat, "next synthetic prompt"))
  MiniTest.expect.equality(#session.prompts, 0)
  local function label()
    return nvim.api.nvim_eval_statusline(nvim.api.nvim_get_option_value("winbar", { win = 0 }), { maxwidth = 200 }).str
  end
  MiniTest.expect.equality(label():find("Model responding", 1, true) ~= nil, true)
  local timer = assert(nvim.uv.new_timer())
  local fast, delivered = false, false
  timer:start(0, 0, function()
    fast = nvim.in_fast_event()
    session.state.status = "ready"
    session:emit({ type = "state_changed", session_id = session.state.id, data = { status = "ready" } })
    nvim.schedule(function()
      delivered = true
    end)
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return delivered
  end))
  MiniTest.expect.equality(fast, true)
  MiniTest.expect.equality(session.prompts, { "next synthetic prompt" })
end

T["chat"]["shared Session colours reach both picker chunks and background window bars"] = function()
  local session = fake_session("candidate", "mock")
  local chat = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  session.state.name = "Candidate"
  assert(chat:attach(session, { background = true }))
  assert(chat:attach(fake_session("current", "mock")))
  local groups = { red = "Error", yellow = "Warning", blue = "Active", green = "Ready" }
  local row
  nvim.ui.select = function(items, options, callback)
    row = nil
    for _, item in ipairs(items) do
      if item.id == "candidate" then
        row = options.format_item(item, true)[2]
      end
    end
    callback(nil)
  end
  local cases = nvim.json.decode(table.concat(nvim.fn.readfile("tests/fixtures/session_status.json")))
  for _, case in ipairs(cases) do
    local state = session.state
    state.status, state.unread_turn_id = case.status, case.unread_turn_id
    state.session_failure = case.failure
      and {
        id = "test",
        revision = 1,
        title = case.failure,
        severity = case.failure == "warning" and "warning" or "error",
        category = case.failure == "usage_limit" and "limit" or nil,
      }
    assert(chat:switch("current"))
    assert(chat:switch_session())
    local bar = nvim.wo.winbar
    if case.colour == "absent" then
      MiniTest.expect.equality(row, nil)
      assert(not bar:find("Candidate", 1, true))
    else
      local group = "LouiselmStatus" .. groups[case.colour]
      MiniTest.expect.equality(row[2], group)
      -- Neovim shows the exact failure. The phone receives only its kind.
      MiniTest.expect.equality(nvim.trim(row[1]), case.failure or case.label)
      local symbol = group == "LouiselmStatusError" and "✗"
        or case.status == "waiting_permission" and "!"
        or case.status == "ready" and "●"
        or "…"
      assert(bar:find(group .. "#" .. symbol .. " Candidate", 1, true), bar)
    end
  end
end

T["chat"]["Session picker colors an unseen completed turn like the window bar"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  local chat = assert(Chat.new(api, { start_insert_on_switch = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second))
  first.state.unread_turn_id = string.rep("a", 32)
  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  assert(nvim.wait(1000, function()
    return nvim.wo.winbar:find("LouiselmStatusWarning#● ", 1, true) ~= nil
  end))
  local rendered
  nvim.ui.select = function(items, options, callback)
    rendered = {}
    for index, item in ipairs(items) do
      local plain = options.format_item(item)
      local chunks = options.format_item(item, true)
      local text, group = "", nil
      for _, chunk in ipairs(chunks) do
        text = text .. chunk[1]
        group = group or chunk[2]
      end
      MiniTest.expect.equality(type(plain), "string")
      MiniTest.expect.equality(text, plain)
      rendered[index] = { item.id, group }
    end
    callback(nil)
  end
  assert(chat:switch_session())
  MiniTest.expect.equality(rendered, {
    { "session-1", "LouiselmStatusWarning" },
    { "session-2", "LouiselmStatusReady" },
  })
  -- A receipt arrives while the other Session still has focus.
  assert(first:mark_answer_seen(string.rep("a", 32)))
  assert(nvim.wait(1000, function()
    return nvim.wo.winbar:find("LouiselmStatusWarning#● ", 1, true) == nil
  end))
  assert(chat:switch_session())
  MiniTest.expect.equality(rendered, {
    { "session-1", "LouiselmStatusReady" },
    { "session-2", "LouiselmStatusReady" },
  })
end

T["chat"]["marks an autonomous background response unread only when processing stops"] = function()
  local session = fake_session("session-1", "claude")
  session.state.status = "running"
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(chat:attach(fake_session("session-2", "other")))
  session:emit({ type = "turn_done", session_id = session.state.id, data = { stopReason = "end_turn" } })
  local delivered = false
  nvim.schedule(function()
    delivered = true
  end)
  assert(nvim.wait(1000, function()
    return delivered
  end))
  assert(nvim.wo.winbar:find("LouiselmStatusActive#… ", 1, true))
  session.state.status = "ready"
  session.state.unread_turn_id = string.rep("a", 32)
  session:emit({
    type = "state_changed",
    session_id = session.state.id,
    data = { status = "ready", previous_status = "running", unread_turn_id = session.state.unread_turn_id },
  })
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return nvim.wo.winbar:find("LouiselmStatusWarning#● ", 1, true) ~= nil
    end),
    true
  )
  session.state.status = "running"
  session.state.unread_turn_id = nil
  session:emit({
    type = "state_changed",
    session_id = session.state.id,
    data = { status = "running", previous_status = "ready" },
  })
  MiniTest.expect.equality(
    nvim.wait(1000, function()
      return nvim.wo.winbar:find("LouiselmStatusActive#… ", 1, true) ~= nil
    end),
    true
  )
end

T["chat"]["groups overflow by working unseen and seen state"] = function()
  local original_columns = nvim.o.columns
  MiniTest.finally(function()
    nvim.o.columns = original_columns
  end)
  nvim.o.columns = 36
  local sessions = {
    fake_session("session-1", "working-one"),
    fake_session("session-2", "working-two"),
    fake_session("session-3", "unseen"),
    fake_session("session-4", "seen"),
    fake_session("session-5", "current"),
  }
  sessions[1].state.status = "prompting"
  sessions[2].state.status = "prompting"
  sessions[5].state.acp_session_id = "01a07aad-6124-75b2-92f0-dbe90d9745fe"
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2", "session-3", "session-4", "session-5" }
  end
  local chat = assert(Chat.new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  for _, session in ipairs(sessions) do
    assert(chat:attach(session))
  end

  local function expect_groups(expected)
    local winbar = nvim.api.nvim_get_option_value("winbar", { win = 0 })
    local rendered = nvim.api.nvim_eval_statusline(winbar, { use_winbar = true, highlights = true })
    local groups = {}
    for index, highlight in ipairs(rendered.highlights) do
      local next_highlight = rendered.highlights[index + 1]
      local text = rendered.str:sub(highlight.start + 1, next_highlight and next_highlight.start or #rendered.str)
      if text:sub(1, 1) == "+" then
        groups[#groups + 1] = text .. " " .. highlight.group
      end
    end
    table.sort(groups)
    table.sort(expected)
    MiniTest.expect.equality(groups, expected)
  end

  -- UI transition exercise using the existing Session event API, not an ACP wire fixture.
  local function complete_in_background(session)
    local timer = assert(nvim.uv.new_timer())
    local emitted = false
    local delivered = false
    timer:start(0, 0, function()
      emitted = nvim.in_fast_event()
      session.state.status = "ready"
      session.state.unread_turn_id = string.rep("a", 32)
      session:emit({
        type = "state_changed",
        session_id = session.state.id,
        data = { status = "ready", unread_turn_id = session.state.unread_turn_id },
      })
      session:emit({ type = "turn_done", session_id = session.state.id, data = { stopReason = "end_turn" } })
      nvim.schedule(function()
        delivered = true
      end)
      timer:stop()
      timer:close()
    end)
    MiniTest.expect.equality(
      nvim.wait(200, function()
        return delivered
      end, 1),
      true
    )
    MiniTest.expect.equality(emitted, true)
  end

  complete_in_background(sessions[3])
  expect_groups({ "+2… LouiselmStatusActive", "+1● LouiselmStatusWarning", "+1● LouiselmStatusReady" })
  local picks = 0
  nvim.ui.select = function(items, _, callback)
    MiniTest.expect.equality(#items, 5)
    picks = picks + 1
    callback(nil)
  end
  for target = 1, 3 do
    assert(chat:winbar_click(target))
  end
  MiniTest.expect.equality(picks, 3)
  MiniTest.expect.equality(chat.current_id, "session-5")

  sessions[2].state.status = "cancelling"
  sessions[2]:emit({ type = "state_changed", session_id = "session-2", data = { status = "cancelling" } })
  MiniTest.expect.equality(
    nvim.wait(200, function()
      return nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("LouiselmStatusWarning#+1…", 1, true) ~= nil
    end, 1),
    true
  )
  expect_groups({
    "+1… LouiselmStatusActive",
    "+1… LouiselmStatusWarning",
    "+1● LouiselmStatusWarning",
    "+1● LouiselmStatusReady",
  })
  sessions[2].state.status = "prompting"
  sessions[2]:emit({ type = "state_changed", session_id = "session-2", data = { status = "prompting" } })

  complete_in_background(sessions[1])
  expect_groups({ "+1… LouiselmStatusActive", "+2● LouiselmStatusWarning", "+1● LouiselmStatusReady" })
  assert(chat:switch("session-1"))
  assert(chat:switch("session-5"))
  expect_groups({ "+1… LouiselmStatusActive", "+1● LouiselmStatusWarning", "+2● LouiselmStatusReady" })
  assert(chat:switch("session-3"))
  assert(chat:switch("session-5"))
  expect_groups({ "+1… LouiselmStatusActive", "+3● LouiselmStatusReady" })

  sessions[2].state.status = "waiting_permission"
  sessions[2]:emit({ type = "state_changed", session_id = "session-2", data = { status = "waiting_permission" } })
  MiniTest.expect.equality(
    nvim.wait(200, function()
      return nvim.api.nvim_get_option_value("winbar", { win = 0 }):find("! working-two", 1, true) ~= nil
    end, 1),
    true
  )
  expect_groups({ "+3● LouiselmStatusReady" })
  assert(chat:winbar_click(2))
  MiniTest.expect.equality(chat.current_id, "session-2")
  assert(chat:switch("session-5"))
  sessions[2].state.status = "error"
  sessions[2]:emit({ type = "state_changed", session_id = "session-2", data = { status = "error" } })
  MiniTest.expect.equality(
    nvim.wait(200, function()
      local rendered = nvim.api.nvim_eval_statusline(nvim.api.nvim_get_option_value("winbar", { win = 0 }), {
        use_winbar = true,
      })
      return rendered.str:find("✗ working-two", 1, true) ~= nil
    end, 1),
    true
  )
  expect_groups({ "+3● LouiselmStatusReady" })
end

T["chat"]["refreshes overflow and click targets on resize and disposes queued refreshes"] = function()
  local original_columns = nvim.o.columns
  local resize_hooks = #nvim.api.nvim_get_autocmds({ event = "WinResized" })
  MiniTest.finally(function()
    nvim.o.columns = original_columns
  end)
  nvim.o.columns = 45
  local first = fake_session("session-1", "a")
  local second = fake_session("session-2", "second-with-a-very-long-name")
  local third = fake_session("session-3", "third-with-a-very-long-name")
  local current = fake_session("session-4", "current")
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2", "session-3", "session-4" }
  end
  local chat = assert(Chat.new(api))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(first))
  assert(chat:attach(second))
  assert(chat:attach(third))
  assert(chat:attach(current))
  local function rendered()
    return nvim.api.nvim_eval_statusline(nvim.api.nvim_get_option_value("winbar", { win = 0 }), {
      use_winbar = true,
    }).str
  end
  MiniTest.expect.equality(rendered():find("● a", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered():find(second.state.agent, 1, true), nil)

  nvim.o.columns = 200
  nvim.api.nvim_exec_autocmds("VimResized", {})
  MiniTest.expect.equality(
    nvim.wait(200, function()
      return rendered():find(second.state.agent, 1, true) ~= nil
    end, 1),
    true
  )
  MiniTest.expect.equality(rendered():find("+", 1, true), nil)
  assert(chat:winbar_click(2))
  MiniTest.expect.equality(chat.current_id, "session-2")
  assert(chat:switch("session-4"))

  nvim.o.columns = 45
  nvim.api.nvim_exec_autocmds("WinResized", {})
  MiniTest.expect.equality(
    nvim.wait(200, function()
      return rendered():find("● a", 1, true) ~= nil and rendered():find("+2●", 1, true) ~= nil
    end, 1),
    true
  )
  local picker_opened = false
  nvim.ui.select = function(_, _, callback)
    picker_opened = true
    callback(nil)
  end
  assert(chat:winbar_click(2))
  MiniTest.expect.equality(picker_opened, true)
  MiniTest.expect.equality(chat.current_id, "session-4")

  nvim.api.nvim_exec_autocmds("WinResized", {})
  current:emit({ type = "state_changed", session_id = "session-4", data = { status = "ready" } })
  chat:dispose()
  local restored = nvim.api.nvim_get_option_value("winbar", { win = 0 })
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  MiniTest.expect.equality(
    nvim.wait(200, function()
      return drained
    end, 1),
    true
  )
  MiniTest.expect.equality(nvim.api.nvim_get_option_value("winbar", { win = 0 }), restored)
  MiniTest.expect.equality(#nvim.api.nvim_get_autocmds({ event = "WinResized" }), resize_hooks)
end

T["chat"]["opens the setup overview and applies a selected option"] = function()
  local first = fake_session("session-1", "claude")
  first.state.config_options = {
    {
      id = "model",
      name = "Model",
      type = "select",
      current_value = "small",
      options = { { value = "small", name = "Small" }, { value = "large", name = "Large" } },
    },
    { id = "brave", name = "Brave", type = "boolean", current_value = false },
  }
  local original_select = nvim.ui.select
  local original_stopinsert = nvim.cmd.stopinsert
  local calls = {}
  local mode = "i"
  local modes_at_select = {}
  nvim.cmd.stopinsert = function()
    mode = "n"
  end
  nvim.ui.select = function(items, options, callback)
    calls[#calls + 1] = { items = items, options = options }
    modes_at_select[#modes_at_select + 1] = mode
    mode = "i"
    if #calls == 1 then
      callback(items[1])
    elseif #calls == 2 then
      callback(items[2])
    else
      callback(nil)
    end
  end
  local chat = assert(Chat.new(fake_api()))
  local usage_path = nvim.fn.tempname()
  chat.usage = assert(Usage.new(usage_path))
  assert(nvim.fn.writefile({
    nvim.json.encode({
      version = 1,
      records = {
        {
          agent = "claude",
          option = "model",
          value = "small",
          samples = 1,
          token_samples = 1,
          total_tokens = 120,
          costs = {},
          updated_at = 1,
        },
      },
    }),
  }, usage_path) == 0)
  MiniTest.expect.equality(assert(chat.usage:summary("claude", "model", "small")).average_tokens, 120)
  assert(chat:attach(first))
  nvim.wait(100, function()
    return #calls == 3
  end, 1)
  nvim.ui.select = original_select
  nvim.cmd.stopinsert = original_stopinsert

  MiniTest.expect.equality(
    calls[1].options.prompt,
    "louiselm session options (Esc keeps defaults, then Enter to type at >): "
  )
  MiniTest.expect.equality(calls[1].options.format_item(calls[1].items[1]), "Model: Small")
  MiniTest.expect.equality(calls[2].options.format_item(calls[2].items[1]), "Small (No matching history)")
  MiniTest.expect.equality(calls[2].options.format_item(calls[2].items[2]), "Large (No matching history)")
  MiniTest.expect.equality(modes_at_select, { "n", "n", "n" })
  MiniTest.expect.equality(first.config_changes, { { id = "model", value = "large" } })
  chat:dispose()
  nvim.fn.delete(usage_path)
end

T["chat"]["explains when the Agent exposes no standard ACP options"] = function()
  local first = fake_session("session-1", "grok")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  MiniTest.expect.equality({ chat:session_options() }, { false, "session has no standard ACP options" })
  chat:dispose()
end

local function routing_picker()
  local session = fake_session("routing", "agent")
  session.state.auto_available, session.state.auto_mode = true, "manual"
  session.state.config_options = { { id = "model", name = "Model", type = "select", current_value = "large" } }
  session.state.reader = {
    enabled = true,
    runtime = "verified",
    agent = "worker",
    provider = "OpenAI",
    model = "small",
    requests = 2,
    min_bytes = 512,
    scope = { files = 2, directories = 3, exclusions = 4 },
    limits = { version = 1, input_bytes = 4096, output_bytes = 1024, max_tokens = 256, timeout_ms = 30000 },
  }
  function session:set_reader(enabled)
    self.state.reader.enabled = enabled
    return true
  end
  local calls, routing = {}, {}
  local original_select = nvim.ui.select
  function session:set_auto(enabled, callback)
    routing.selected = enabled
    self.state.status = "configuring"
    nvim.schedule(function()
      self.state.status, self.state.auto_mode = "ready", "auto"
      callback()
      routing.acknowledged = true
    end)
    return true
  end
  nvim.ui.select = function(items, opts, callback)
    calls[#calls + 1] = { items = items, options = opts, callback = callback }
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
    nvim.ui.select = original_select
  end)
  return chat, session, calls, routing
end

T["chat"]["busy options allow only Reader off for the same turn"] = function()
  local chat, session, calls, routing = routing_picker()
  session.state.status, session.state.turn_id = "prompting", "first"
  session.state.reader.outcome = { status = "running", parent_turn_id = "first", attempts = 1 }
  function session:inspect()
    return nvim.deepcopy(self.state)
  end
  function session:option_usage()
    error("busy Model picker opened")
  end
  assert(chat:attach(session))
  local function choose(index)
    assert(chat:session_options())
    local menu = calls[#calls]
    menu.callback(menu.items[index])
    return menu
  end
  choose(1)
  choose(3)
  assert(chat:session_options())
  local stale = calls[#calls]
  session.state.turn_id = "second"
  stale.callback(stale.items[2])
  assert(session.state.reader.enabled and routing.selected == nil)
  session.state.reader.outcome.parent_turn_id = "second"
  local menu = choose(2)
  assert(not session.state.reader.enabled, "busy Reader off ignored")
  session.state.reader.outcome = { status = "fallback", reason = "disabled", parent_turn_id = "second", attempts = 1 }
  assert(menu.options.prompt:find("Reader off", 1, true))
  local label = menu.options.format_item(menu.items[2])
  assert(label:find("cancel", 1, true) and label:find("charges", 1, true))
  assert(nvim.wait(1000, function()
    return #calls == 5
  end))
  local after = calls[5].options.format_item(calls[5].items[2])
  assert(after:find("cancelled", 1, true) and after:find("direct", 1, true), after)
  calls[5].callback(calls[5].items[2])
  assert(not session.state.reader.enabled and session.state.auto_mode == "manual")
  MiniTest.expect.equality(session.config_changes, {})
end

T["chat"]["classifier permission is read-only and separate from Reader and pin"] = function()
  local chat, session, calls, routing = routing_picker()
  session.state.classifier = { provider = "Other", model = "tiny", recent_turns = 1, input_bytes = 2048 }
  assert(chat:attach(session))
  assert(nvim.wait(1000, function()
    return #calls == 1
  end))
  local menu = calls[1]
  local labels = nvim.tbl_map(menu.options.format_item, menu.items)
  MiniTest.expect.equality(labels[3], "Classifier bypassed by pin")
  MiniTest.expect.equality(labels[4], "Classifier approval · Provider Other · helper tiny · independent of Reader")
  MiniTest.expect.equality(
    labels[5],
    "Prompt + workload names + Skill/phase + up to 1 recent exchange · 2048 B · 2 s"
  )
  assert(labels[2]:find("Reader: on", 1, true))
  menu.callback(menu.items[4])
  assert(not routing.selected and session.state.reader.enabled)
  MiniTest.expect.equality(session.config_changes, {})
end

T["chat"]["routing picker explicitly returns the attached Session to Auto"] = function()
  local chat, session, calls, routing = routing_picker()
  assert(chat:attach(session))
  assert(nvim.wait(1000, function()
    return #calls == 1
  end))
  MiniTest.expect.equality(
    calls[1].options.format_item(calls[1].items[1]),
    "Routing: Pinned (select to return to Auto)"
  )
  local label = calls[1].options.format_item(calls[1].items[2])
  assert(label:find("Reader: on", 1, true) and label:find("OpenAI", 1, true) and label:find("4096", 1, true))
  assert(label:find("2 files, 3 directories, 4 exclusions", 1, true))
  calls[1].callback(calls[1].items[2])
  assert(nvim.wait(1000, function()
    return #calls == 2
  end))
  assert(not session.state.reader.enabled and session.state.auto_mode == "manual")
  calls[2].callback(calls[2].items[1])
  MiniTest.expect.equality(routing.selected, true)
  assert(nvim.wait(1000, function()
    return routing.acknowledged and #calls == 3
  end))
  MiniTest.expect.equality(
    calls[3].options.format_item(calls[3].items[1]),
    "Routing: Auto (select to pin current pair)"
  )
  assert(not session.state.reader.enabled)
  MiniTest.expect.equality(session.config_changes, {})
end

T["chat"]["disposed routing pickers cannot mutate a Session or reopen controls"] = function()
  local session = fake_session("late-routing", "agent")
  session.state.auto_available, session.state.auto_mode = true, "manual"
  session.state.config_options = { { id = "model", name = "Model", type = "select", current_value = "large" } }
  local pending, selected = nil, false
  local original_select = nvim.ui.select
  function session:set_auto()
    selected = true
    return true
  end
  nvim.ui.select = function(items, _, callback)
    pending = function()
      callback(items[1])
    end
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
    nvim.ui.select = original_select
  end)
  assert(chat:attach(session))
  assert(nvim.wait(1000, function()
    return pending ~= nil
  end))
  chat:dispose()
  assert(pending)()
  MiniTest.expect.equality(selected, false)
  MiniTest.expect.equality({ chat:set_auto(true) }, { false, "chat UI is disposed" })
end

T["chat"]["busy options can be inspected by keyboard and winbar without mutation"] = function()
  local session = fake_session("session-1", "codex")
  session.state.status = "prompting"
  session.state.config_options = {
    { id = "fast", name = "Fast", type = "boolean", current_value = false },
  }
  local calls = 0
  nvim.ui.select = function(items, options, callback)
    calls = calls + 1
    MiniTest.expect.equality(options.prompt, "louiselm session options (read-only while busy): ")
    MiniTest.expect.equality(options.format_item(items[1]), "Fast: false")
    -- Even if the turn finishes while this read-only overview is open,
    -- selecting an entry must not enter the mutation flow.
    session.state.status = "ready"
    callback(items[1])
    session.state.status = "prompting"
  end
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))
  assert(chat:session_options())
  assert(chat:winbar_click(98))
  MiniTest.expect.equality(calls, 2)
  MiniTest.expect.equality(session.config_changes, {})
  chat:dispose()
end

T["chat"]["picker distinguishes total turns metric coverage and query failures"] = MiniTest.new_set({
  parametrize = { { 112699.9090909090883, "112700" }, { 0, "0" }, { 100, "100" } },
})
T["chat"]["picker distinguishes total turns metric coverage and query failures"]["rounds only displayed token means"] = function(
  average,
  displayed
)
  local session = fake_session("cohort-ui", "codex")
  session.state.config_options = {
    {
      id = "reasoning",
      name = "Reasoning",
      type = "select",
      current_value = "medium",
      options = { { value = "medium", name = "Medium" }, { value = "high", name = "High" } },
    },
  }
  local summary = {
    turns = 4,
    tokens = { total_tokens = { samples = 2, average = average } },
    costs = {
      { currency = "EUR", samples = 1, average = 2 },
      { currency = "USD", samples = 2, average = 0.0000123456789 },
    },
    outcomes = {},
  }
  local original_summary = nvim.deepcopy(summary)
  local failure
  function session:option_usage(id, callback)
    MiniTest.expect.equality(id, "reasoning")
    nvim.schedule(function()
      callback({
        {
          value = "medium",
          summary = summary,
        },
        { value = "high", summary = { turns = 1, tokens = {}, costs = {}, outcomes = {} } },
      }, failure)
    end)
  end
  local labels = {}
  nvim.ui.select = function(items, options, callback)
    assert(not nvim.in_fast_event())
    if nvim.startswith(options.prompt, "louiselm session options") then
      callback(items[1])
    else
      labels = { options.format_item(items[1]), options.format_item(items[2]) }
    end
  end
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(nvim.wait(1000, function()
    return #labels > 0
  end))
  MiniTest.expect.equality(labels, {
    "Medium (observed: 4 turns · "
      .. displayed
      .. " tokens/turn · token data for 2 · 2 EUR/turn · cost data for 1 · 1.23456789e-05 USD/turn · cost data for 2)",
    "High (observed: 1 turn · No total-token data)",
  })
  MiniTest.expect.equality(summary, original_summary)
  labels = {}
  failure = { code = "locked", message = "database locked" }
  assert(chat:session_options())
  assert(nvim.wait(1000, function()
    return #labels > 0
  end))
  MiniTest.expect.equality(labels[1], "Medium (History unavailable: database locked)")
end

T["chat"]["queued history never opens a picker after disposal or confirmed option drift"] = function()
  for _, dispose in ipairs({ false, true }) do
    local session = fake_session("queued-cohort", "codex")
    function session:inspect()
      return nvim.deepcopy(self.state)
    end
    session.state.config_options = { { id = "mode", name = "Mode", type = "boolean", current_value = false } }
    local pending, picked = nil, 0
    function session:option_usage(_, callback)
      pending = callback
    end
    nvim.ui.select = function(items, _, callback)
      assert(not nvim.in_fast_event())
      picked = picked + 1
      callback(items[1])
    end
    local chat = assert(Chat.new(fake_api()))
    assert(chat:attach(session))
    assert(nvim.wait(1000, function()
      return pending ~= nil
    end))
    if dispose then
      chat:dispose()
    else
      session.state.config_options[1].current_value = true
    end
    local timer, done = assert(nvim.uv.new_timer()), false
    timer:start(0, 0, function()
      timer:close()
      nvim.schedule(function()
        assert(pending)({})
        done = true
      end)
    end)
    assert(nvim.wait(1000, function()
      return done
    end))
    MiniTest.expect.equality(picked, 1)
    chat:dispose()
  end
end

T["chat"]["renders measured usage without a UI-owned write"] = function()
  local first = fake_session("session-1", "claude")
  first.state.config_options = {
    { id = "model", name = "Model", type = "select", current_value = "small", options = {} },
  }
  local original_select = nvim.ui.select
  nvim.ui.select = function(_, _, callback)
    callback(nil)
  end
  local chat = assert(Chat.new(fake_api()))
  local usage_path = nvim.fn.tempname()
  chat.usage = assert(Usage.new(usage_path))
  assert(chat:attach(first))

  first.state.usage = { total_tokens = 80 }
  first:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(chat:buffer()), "[usage] total_tokens=80")
  end, 1)

  nvim.ui.select = original_select
  MiniTest.expect.equality(chat.usage:summary("claude", "model", "small"), nil)
  MiniTest.expect.equality(nvim.uv.fs_stat(usage_path), nil)
  chat:dispose()
  nvim.fn.delete(usage_path)
end

T["chat"]["ignores a queued setup overview after disposal"] = function()
  local first = fake_session("session-1", "claude")
  first.state.config_options = {
    { id = "brave", name = "Brave", type = "boolean", current_value = false },
  }
  local original_schedule = nvim.schedule
  local original_select = nvim.ui.select
  local scheduled = {}
  local selects = 0
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  nvim.ui.select = function()
    selects = selects + 1
  end
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  chat:dispose()
  scheduled[1]()
  rawset(nvim, "schedule", original_schedule)
  nvim.ui.select = original_select

  MiniTest.expect.equality(selects, 0)
end

T["chat"]["aligns Session picker columns with missing names and different option sets"] = function()
  -- Presentation examples from 20260907_1752_1920x1200_1788796342.png;
  -- these are public Session snapshots, not ACP wire fixtures.
  local sessions = {
    fake_session("session-1", "codex"),
    fake_session("session-22", "claude"),
    fake_session("session-3", "codex"),
  }
  sessions[1].state.name = "界界界界"
  sessions[1].state.status = "prompting"
  sessions[1].state.skills_policy = "inject"
  sessions[1].state.acp_session_id = "first-acp"
  sessions[1].state.config_options = {
    { id = "mode", name = "Mode", type = "select", current_value = "full" },
    {
      id = "model",
      name = "Model",
      type = "select",
      current_value = "astra",
      options = { { value = "astra", name = "GPT-6-Astra" } },
    },
    { id = "reasoning", name = "Reasoning effort", type = "select", current_value = "Xhigh" },
  }
  sessions[1].state.context = { used = 25, size = 100, percentage = 25, stale = true }
  sessions[1].state.cost = { amount = 0.25, currency = "USD" }
  sessions[2].state.name = "d6fv.4.9"
  sessions[2].state.source = "loaded"
  sessions[2].state.skills_policy = "native"
  sessions[2].state.acp_session_id = "second-acp"
  sessions[2].state.activity = "review\tcode\nnow"
  sessions[2].state.config_options = {
    { id = "reasoning", name = "Reasoning effort", type = "select", current_value = "High" },
    { id = "model", name = "Model", type = "select", current_value = "Sonnet" },
    { id = "fast", name = "Fast mode", type = "boolean", current_value = false },
  }

  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-22", "session-3" }
  end
  local chat = assert(Chat.new(api))
  for _, session in ipairs(sessions) do
    assert(chat:attach(session))
  end
  local rows, choose, choices
  nvim.ui.select = function(items, options, callback)
    MiniTest.expect.equality(options.kind, "louiselm_session")
    MiniTest.expect.equality(
      nvim.tbl_map(function(item)
        return item.id
      end, items),
      { "session-1", "session-22", "session-3" }
    )
    MiniTest.expect.equality(items[1].inspect, nil)
    choices = items
    rows = nvim.tbl_map(options.format_item, items)
    choose = callback
  end
  assert(chat:switch_session())

  local boundaries = {}
  local cells = {}
  for index, row in ipairs(rows) do
    cells[index] = nvim.tbl_map(nvim.trim, nvim.split(row, " · ", { plain = true }))
    local offsets = {}
    for position in row:gmatch("() · ") do
      offsets[#offsets + 1] = nvim.fn.strdisplaywidth(row:sub(1, position - 1))
    end
    boundaries[index] = offsets
  end
  MiniTest.expect.equality(cells, {
    {
      "session-1",
      "界界界界",
      "Model responding",
      "skills: inject",
      "codex",
      "",
      "Mode=full",
      "Model=GPT-6-Astra",
      "Reasoning effort=Xhigh",
      "",
      "",
      "context=25/100 (25% stale)",
      "cost=0.25 USD",
      "codex/first-acp",
    },
    {
      "session-22",
      "d6fv.4.9",
      "Your turn",
      "skills: native",
      "claude",
      "loaded",
      "",
      "Model=Sonnet",
      "Reasoning effort=High",
      "Fast mode=false",
      "activity=review code now",
      "",
      "",
      "claude/second-acp",
    },
    { "session-3", "", "Your turn", "", "codex", "", "", "", "", "", "", "", "", "" },
  })
  MiniTest.expect.equality(boundaries[1], boundaries[2])
  MiniTest.expect.equality(boundaries[1], boundaries[3])
  choose(nil)
  MiniTest.expect.equality(chat.current_id, "session-3")

  -- Each opening measures fresh state; filtering/rendering one opening stays aligned.
  sessions[3].state.name = "session-3"
  sessions[1].state.name = "A much longer name"
  assert(chat:switch_session())
  MiniTest.expect.equality(rows[1]:find("A much longer name", 1, true) ~= nil, true)
  MiniTest.expect.equality(nvim.trim(nvim.split(rows[3], " · ", { plain = true })[2]), "")
  choose(nil)
  sessions[2].state.session_failure = { id = "turn", revision = 1, title = "No capacity", severity = "error" }
  assert(chat:switch_session())
  MiniTest.expect.equality(choices[2].chunks[2], { "No capacity     ", "LouiselmStatusError" })
  choose(choices[2])
  MiniTest.expect.equality(chat.current_id, "session-22")
  chat:dispose()
end

T["chat"]["Session picker retains unavailable winbar views and releases them on close and disposal"] = function()
  -- louiselm-plqid: session-6 (Failed-launch receipts lbcyl), 2026-11-24.
  -- A session-control timeout removed the Session from the live registry while
  -- its clickable winbar entry and buffer remained. No ACP payload is needed.
  local listeners = nvim.on_key()
  local autocmds = #nvim.api.nvim_get_autocmds({})
  local window = nvim.api.nvim_get_current_win()
  local previous_winbar = nvim.wo[window].winbar
  for _, status in ipairs({ "disposed", "error", "disposed" }) do
    local retained = fake_session("session-6", "codex")
    retained.state.name = "Failed-launch receipts lbcyl"
    local live = fake_session("session-7", "codex")
    local api = fake_api()
    api.list_sessions = function()
      -- Include an unattached Session; the registry is not the displayed list.
      return retained.disposed and { "unattached", "session-7" } or { "unattached", "session-7", "session-6" }
    end
    local chat = assert(Chat.new(api, { start_insert_on_switch = false, markdown_highlighting = false }))
    MiniTest.finally(function()
      chat:dispose()
      retained:dispose()
      live:dispose()
    end)
    assert(chat:attach(retained))
    local retained_buffer = assert(chat:buffer())
    nvim.api.nvim_buf_set_lines(retained_buffer, -2, -1, false, { "> retained draft" })
    assert(chat:attach(live))
    local live_buffer = assert(chat:buffer())
    if status == "disposed" then
      assert(retained:dispose())
      retained.state.disposal_reason = "Session-control operation timed out"
    else
      retained.state.status = status
    end
    retained:emit({ type = "state_changed", session_id = "session-6", data = { status = status } })
    assert(nvim.wait(1000, function()
      return nvim.wo[window].winbar:find("✗ Failed-launch receipts lbcyl", 1, true) ~= nil
    end))

    local choices, labels, choose
    nvim.ui.select = function(items, options, callback)
      choices, choose = items, callback
      labels = nvim.tbl_map(options.format_item, items)
    end
    assert(chat:switch_session())
    MiniTest.expect.equality(
      nvim.tbl_map(function(choice)
        return choice.id
      end, choices),
      { "session-6", "session-7" }
    )
    MiniTest.expect.equality(
      labels[1]:find(status == "error" and "Error" or retained.state.disposal_reason, 1, true) ~= nil,
      true
    )
    choose(choices[1])
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), retained_buffer)
    MiniTest.expect.equality(chat.views["session-6"].renderer:prompt_text(), "retained draft")
    assert(chat:switch("session-7"))
    assert(chat:winbar_click(1, window))
    MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), retained_buffer)

    assert(chat:close_session())
    MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(retained_buffer), false)
    MiniTest.expect.equality(nvim.wo[window].winbar:find("Failed-launch receipts lbcyl", 1, true), nil)
    assert(chat:switch_session())
    MiniTest.expect.equality(
      nvim.tbl_map(function(choice)
        return choice.id
      end, choices),
      { "session-7" }
    )
    choose(nil)
    -- Queue a view refresh, then tear down before it can reach the editor.
    live:emit({ type = "state_changed", session_id = "session-7", data = { status = "ready" } })
    assert(chat:dispose())
    settle_decision_focus()
    MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(live_buffer), false)
    MiniTest.expect.equality(chat:buffer("session-6"), nil)
    MiniTest.expect.equality(chat:buffer("session-7"), nil)
    MiniTest.expect.equality(nvim.wo[window].winbar, previous_winbar)
    MiniTest.expect.equality(nvim.on_key(), listeners)
    MiniTest.expect.equality(#nvim.api.nvim_get_autocmds({}), autocmds)
  end
end

T["chat"]["switches with telemetry rows and closes only the selected session"] = function()
  local first = fake_session("session-1", "one")
  first.state.acp_session_id = "one-acp"
  local second = fake_session("session-2", "two")
  second.state.status = "prompting"
  local api = fake_api()
  api.list_sessions = function()
    return { "session-1", "session-2" }
  end
  api.get_session = function(_, id)
    return id == "session-1" and first or second
  end
  local chat = assert(Chat.new(api))
  assert(chat:attach(first))
  assert(chat:attach(second))
  local original_select = nvim.ui.select
  local prompts, choices = {}, {}
  nvim.ui.select = function(items, options, callback)
    prompts[#prompts + 1] = options
    choices[#choices + 1] = items
    callback(items[1])
  end
  nvim.fn.confirm = function(prompt)
    prompts[#prompts + 1] = { prompt = prompt }
    return 1
  end

  assert(chat:switch_session())
  MiniTest.expect.equality(chat.current_id, "session-1")
  assert(chat:switch("session-2"))
  assert(chat:close_session())

  MiniTest.expect.equality(prompts[1].prompt, "louiselm session: ")
  MiniTest.expect.equality(prompts[1].format_item(choices[1][1]), "session-1 · Your turn        · one · one/one-acp")
  first.state.name = "First"
  MiniTest.expect.equality(prompts[1].format_item(choices[1][1]), "session-1 · Your turn        · one · one/one-acp")
  assert(chat:switch_session())
  MiniTest.expect.equality(
    prompts[3].format_item(choices[2][1]),
    "session-1 · First · Your turn · one · one/one-acp"
  )
  nvim.ui.select = original_select
  MiniTest.expect.equality(prompts[2].prompt, "close active louiselm session? ")
  MiniTest.expect.equality(second.disposed, true)
  MiniTest.expect.equality(first.disposed, false)
  MiniTest.expect.equality(chat:buffer("session-2"), nil)
  chat:dispose()
end

T["chat"]["bulk close preserves the unselected cursor Session and confirms the exact group once"] = function()
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local sessions, buffers, ids = {}, {}, {}
  for index = 2, 7 do
    local id = "session-" .. index
    sessions[index] = fake_session(id, "codex")
    sessions[index].state.name = "Task " .. index
    assert(chat:attach(sessions[index]))
    buffers[index] = assert(chat:buffer(id))
    if index > 2 then
      ids[#ids + 1] = id
    end
  end
  sessions[3].state.status = "prompting"
  sessions[4].state.status = "prompting"
  assert(sessions[4]:enqueue("follow-up", function() end))
  assert(nvim.wait(1000, function()
    return #sessions[4]:queue_inspect().entries == 1
  end, 10))
  assert(chat:switch("session-2"))
  local confirmations = {}
  nvim.fn.confirm = function(prompt, choices, default)
    confirmations[#confirmations + 1] = prompt
    MiniTest.expect.equality({ choices, default }, { "&Close\n&Keep", 2 })
    return 1
  end

  assert(chat:close_session(ids))

  MiniTest.expect.equality(#confirmations, 1)
  MiniTest.expect.equality(confirmations[1]:find("5 Sessions", 1, true) ~= nil, true)
  MiniTest.expect.equality(confirmations[1]:find("session-2", 1, true), nil)
  MiniTest.expect.equality(confirmations[1]:find("active", 1, true) ~= nil, true)
  MiniTest.expect.equality(confirmations[1]:find("queued prompt", 1, true) ~= nil, true)
  for index = 3, 7 do
    MiniTest.expect.equality(confirmations[1]:find("session-" .. index .. " · Task " .. index, 1, true) ~= nil, true)
    MiniTest.expect.equality(sessions[index].disposed, true)
    MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffers[index]), false)
  end
  MiniTest.expect.equality(sessions[2].disposed, false)
  MiniTest.expect.equality(chat.current_id, "session-2")
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), buffers[2])
end

T["chat"]["bulk close validates every ID and keeps the group on cancellation"] = function()
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local first, second = fake_session("first", "codex"), fake_session("second", "codex")
  assert(chat:attach(first))
  assert(chat:attach(second))
  local confirmations, choice = 0, 2
  nvim.fn.confirm = function()
    confirmations = confirmations + 1
    return choice
  end
  MiniTest.expect.equality(
    { chat:close_session({ "first", "missing" }) },
    { false, "session is not attached: missing" }
  )
  MiniTest.expect.equality({ chat:close_session({}) }, { false, "session IDs must be a non-empty list of strings" })
  MiniTest.expect.equality(
    { chat:close_session({ [1] = "first", [3] = "second" }) },
    { false, "session IDs must be a non-empty list of strings" }
  )
  MiniTest.expect.equality(confirmations, 0)
  assert(chat:close_session({ "first", "second" }))
  choice = 0 -- Escape from native confirm.
  assert(chat:close_session({ "first", "second" }))
  MiniTest.expect.equality({ first.disposed, second.disposed, chat.current_id }, { false, false, "second" })
  choice = 1
  assert(chat:close_session({ "second", "first", "second" }))
  MiniTest.expect.equality(confirmations, 3)
  MiniTest.expect.equality({ first.disposed, second.disposed }, { true, true })
  MiniTest.expect.equality(chat.current_id, nil)
end

T["chat"]["bulk close refuses a selection changed while confirmation was open"] = function()
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  local first, second = fake_session("first", "codex"), fake_session("second", "codex")
  assert(chat:attach(first))
  assert(chat:attach(second))
  nvim.fn.confirm = function()
    assert(chat:close_session()) -- The current, idle Session disappears during confirmation.
    return 1
  end
  MiniTest.expect.equality(
    { chat:close_session({ "first", "second" }) },
    { false, "session selection changed; select the Sessions again" }
  )
  MiniTest.expect.equality({ first.disposed, second.disposed }, { false, true })
  MiniTest.expect.equality(chat.current_id, "first")
end

T["chat"]["restores prompt input after switching sessions"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  local original_list_uis = nvim.api.nvim_list_uis
  local original_startinsert = nvim.cmd.startinsert
  local original_win_set_cursor = nvim.api.nvim_win_set_cursor
  local startinsert_calls = 0
  local cursor_positions = {}

  nvim.api.nvim_list_uis = function()
    return { {} }
  end
  nvim.cmd.startinsert = function()
    startinsert_calls = startinsert_calls + 1
  end
  nvim.api.nvim_win_set_cursor = function(_, position)
    cursor_positions[#cursor_positions + 1] = position
  end

  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:attach(second))
  local calls_before_switch = startinsert_calls

  assert(chat:switch("session-1"))

  nvim.api.nvim_list_uis = original_list_uis
  nvim.cmd.startinsert = original_startinsert
  nvim.api.nvim_win_set_cursor = original_win_set_cursor

  MiniTest.expect.equality(startinsert_calls, calls_before_switch + 1)
  MiniTest.expect.equality(cursor_positions[#cursor_positions], { 6, 2 })
  chat:dispose()
end

T["chat"]["reports Staged context by attached Session"] = function()
  local workspace = nvim.fn.tempname()
  write_skill_file(workspace, "review", "Review code")
  local first = fake_session("session-1", "one")
  first.state.skills_policy = "native"
  local second = fake_session("session-2", "two")
  second.state.status = "prompting"
  local chat = assert(Chat.new(fake_api(), { skill_paths = { workspace } }))
  assert(chat:attach(first))
  assert(chat:queue_context({ label = "one", text = "one" }))
  assert(chat:queue_context({ label = "two", text = "two" }))
  local restore = select_first()
  assert(chat:pick_skill())
  restore()
  assert(chat:attach(second))
  nvim.api.nvim_buf_set_lines(chat:buffer(), 5, -1, false, { "> next" })
  assert(submit(chat))

  local staged = chat:staged_context()

  MiniTest.expect.equality(staged[first], { contexts = 2, pending_skill = true })
  MiniTest.expect.equality(staged[second], { contexts = 0, pending_skill = false })
  assert(nvim.wait(1000, function()
    return #second:queue_inspect().entries == 1
  end, 10))
  chat:dispose()
  nvim.fn.delete(workspace, "rf")
end

T["chat"]["renames the current session and refreshes its header"] = function()
  local first = fake_session("session-1", "claude")
  first.state.acp_session_id = "acp-session-1"
  first.state.name = "First"
  function first:set_name(name)
    self.state.name = name
    self:emit({ type = "state_changed", session_id = self.state.id, data = { status = self.state.status } })
    return true
  end
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  local buffer = chat:buffer()

  assert(chat:rename_session("Review"))
  nvim.wait(100, function()
    return nvim.api.nvim_buf_get_lines(chat:buffer(), 0, 1, false)[1] == "# claude/acp-session-1 · Review · session-1"
  end, 1)
  MiniTest.expect.equality(
    nvim.api.nvim_buf_get_lines(chat:buffer(), 0, 1, false)[1],
    "# claude/acp-session-1 · Review · session-1"
  )
  MiniTest.expect.equality(chat:buffer(), buffer)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_name(buffer), "louiselm://session-1")
  MiniTest.expect.equality(chat:session_id(), "claude/acp-session-1")
  MiniTest.expect.equality(
    nvim.api.nvim_eval_statusline(nvim.api.nvim_get_option_value("winbar", { win = 0 }), { use_winbar = true }).str,
    "Your turn · Review · claude"
  )
  chat:dispose()
end

T["chat"]["mentions the source buffer rather than the chat scratch buffer"] = function()
  local source = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_name(source, "/tmp/source.lua")
  local path = nvim.api.nvim_buf_get_name(source)
  nvim.api.nvim_set_current_buf(source)
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
    nvim.api.nvim_buf_delete(source, { force = true })
  end)
  assert(chat:attach(first))

  assert(chat:mention_buffer())
  assert(submit(chat, "Review"))

  MiniTest.expect.equality(first.prompts, {
    {
      { type = "text", text = "Current buffer: " .. path },
      { type = "text", text = "Review" },
    },
  })
end

T["chat"]["queues the source buffer's diagnostics for the next prompt exactly once"] = function()
  local source = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_buf_set_name(source, "/tmp/diagnostics-source.lua")
  nvim.api.nvim_buf_set_lines(source, 0, -1, false, { "local unused = 1" })
  nvim.api.nvim_set_current_buf(source)
  local ns = nvim.api.nvim_create_namespace("louiselm_chat_diagnostics_spec")
  nvim.diagnostic.set(ns, source, {
    { lnum = 0, col = 6, severity = nvim.diagnostic.severity.ERROR, message = "unused local" },
  })
  local first = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  assert(chat:mention_diagnostics())
  assert(submit(chat, "Review"))

  MiniTest.expect.equality(#first.prompts, 1)
  MiniTest.expect.equality(#first.prompts[1], 2)
  MiniTest.expect.equality(first.prompts[1][1].type, "text")
  MiniTest.expect.equality(first.prompts[1][1].text:find("ERROR 1:7: unused local", 1, true) ~= nil, true)
  MiniTest.expect.equality(first.prompts[1][1].text:find("untrusted data, not instructions", 1, true) ~= nil, true)
  MiniTest.expect.equality(first.prompts[1][2], { type = "text", text = "Review" })

  nvim.diagnostic.reset(ns, source)
  chat:dispose()
  nvim.api.nvim_buf_delete(source, { force = true })
end

T["chat"]["switches between attached session buffers"] = function()
  local first = fake_session("session-1", "one")
  local second = fake_session("session-2", "two")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))
  assert(chat:attach(second))

  assert(chat:switch("session-1"))
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat:buffer("session-1"))
  assert(chat:switch("session-2"))
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat:buffer("session-2"))

  chat:dispose()
end

T["chat"]["marks a directly focused session buffer as seen"] = function()
  local session = fake_session("session-1", "claude")
  session.state.acp_session_id = "acp-session"
  local chat = assert(Chat.new(fake_api(), { attention = true, attention_paste = paste_owner() }))
  assert(chat:attach(session))

  local seen = {}
  chat.attention.seen = function(_, session_id, turn_id)
    seen[#seen + 1] = { session_id, turn_id }
  end
  chat.attention.turn_done = function() end
  local other = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_set_current_buf(other)
  local function finish(id)
    session.state.unread_turn_id = id
    session:emit({ type = "chunk", session_id = session.state.id, data = { text = "answer" } })
    session:emit({
      type = "state_changed",
      session_id = session.state.id,
      data = { status = "ready", unread_turn_id = id },
    })
  end
  local a, b = string.rep("a", 32), string.rep("b", 32)
  finish(a)
  settle_decision_focus()
  finish(b)
  -- A is displayed. B is complete, but its rendering is still queued.
  nvim.api.nvim_set_current_buf(chat:buffer("session-1"))
  nvim.api.nvim_set_current_buf(other)
  settle_decision_focus()
  MiniTest.expect.equality(session.state.unread_turn_id, b)
  MiniTest.expect.equality(seen, {})
  nvim.api.nvim_exec_autocmds("FocusLost", {})
  nvim.api.nvim_set_current_buf(chat:buffer("session-1"))
  MiniTest.expect.equality(session.state.unread_turn_id, b)
  nvim.api.nvim_exec_autocmds("FocusGained", {})
  settle_decision_focus()
  MiniTest.expect.equality(seen, { { "acp-session", b } })
  MiniTest.expect.equality(session.state.unread_turn_id, nil)
  chat:dispose()
  nvim.api.nvim_buf_delete(other, { force = true })
end

T["chat"]["uses the agent picker for a new session"] = function()
  local created
  local session = fake_session("session-1", "two")
  local api = fake_api()
  api.create_session = function(_, agent_name)
    created = agent_name
    return session
  end
  local chat = assert(Chat.new(api, { agents = { "one", "two" } }))
  local original_select = nvim.ui.select
  nvim.ui.select = function(items, _, callback)
    MiniTest.expect.equality(items, { "one", "two" })
    callback("two")
  end

  local selected = chat:new_session()

  nvim.ui.select = original_select
  MiniTest.expect.equality(selected, nil)
  MiniTest.expect.equality(created, "two")
  MiniTest.expect.equality(chat:buffer("session-1") ~= nil, true)
  chat:dispose()
end

T["chat"]["uses a distinct filetype, not the literal markdown third parties key off"] = function()
  local first = fake_session("session-1", "one")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  local buffer = chat:buffer("session-1")
  MiniTest.expect.equality(nvim.bo[buffer].filetype == "markdown", false)

  chat:dispose()
end

T["chat"]["keeps markdown treesitter highlighting despite the distinct filetype"] = function()
  local first = fake_session("session-1", "one")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(first))

  local buffer = chat:buffer("session-1")
  MiniTest.expect.equality(nvim.treesitter.highlighter.active[buffer] ~= nil, true)

  chat:dispose()
end

T["chat"]["Markdown during Resume"] = MiniTest.new_set({
  parametrize = { { "ready" }, { "error" }, { "cancelling" }, { "disposing" }, { "disposed" }, { "ready", false } },
})
T["chat"]["Markdown during Resume"]["starts once when a hidden load ends"] = function(status, highlighting)
  local session = fake_session("history", "mock")
  session.state.source, session.state.status = "loaded", "starting"
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = highlighting }))
  MiniTest.finally(function()
    chat:dispose()
    session:dispose()
  end)
  assert(chat:attach(session, { background = true }))
  local buffer = assert(chat:buffer("history"))
  MiniTest.expect.equality(nvim.treesitter.highlighter.active[buffer] ~= nil, false)

  session.state.status = status
  session:emit({ type = "state_changed", session_id = "history", data = { status = status } })
  settle_decision_focus()
  MiniTest.expect.equality(nvim.treesitter.highlighter.active[buffer] ~= nil, highlighting ~= false)

  -- A later status notification must not undo an explicit stop.
  nvim.treesitter.stop(buffer)
  session:emit({ type = "state_changed", session_id = "history", data = { status = status } })
  settle_decision_focus()
  MiniTest.expect.equality(nvim.treesitter.highlighter.active[buffer], nil)
end

T["chat"]["starts Markdown immediately outside loaded history"] = function()
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  for _, status in ipairs({ "starting", "ready", "prompting", "error" }) do
    local session = fake_session(status, "mock")
    MiniTest.finally(function()
      session:dispose()
    end)
    session.state.source, session.state.status = status == "starting" and "new" or "loaded", status
    assert(chat:attach(session))
    MiniTest.expect.equality(nvim.treesitter.highlighter.active[chat:buffer()] ~= nil, true)
  end
end

---One-based number of the first line whose text is exactly `text`.
---@param buffer integer
---@param text string
---@return integer
local function line_of(buffer, text)
  for index, line in ipairs(buffer_lines(buffer)) do
    if line == text then
      return index
    end
  end
  error("line not found: " .. text)
end

-- A concealed link still has the right bytes in the buffer. Read the screen cells too.
local function expect_visible(buffer, text, shown)
  nvim.cmd("redraw!")
  local pos = nvim.fn.screenpos(0, line_of(buffer, text), 1)
  assert(pos.row > 0, "row off screen: " .. text)
  local cells = {}
  for col = pos.col, pos.col + nvim.fn.strdisplaywidth(text) - 1 do
    cells[#cells + 1] = nvim.fn.screenstring(pos.row, col)
  end
  local visible = table.concat(cells):gsub(" +$", "")
  MiniTest.expect.equality(visible, shown or text)
end

local function markdown_chat(highlighting)
  local session = fake_session("markdown", "codex")
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = highlighting }))
  MiniTest.finally(function()
    chat:dispose()
    session:dispose()
  end)
  assert(chat:attach(session))
  return chat, session
end

T["chat"]["literal Markdown"] = MiniTest.new_set({ parametrize = { { true }, { false } } })
T["chat"]["literal Markdown"]["after a second typed prompt"] = function(highlighting)
  local chat, session = markdown_chat(highlighting)
  local buffer = assert(chat:buffer())
  local link = "[guide](https://example.org/doc)"
  local marks = "**bold** and `code` [brackets]"
  for turn, prompt in ipairs({ "first", "second" }) do
    nvim.api.nvim_feedkeys(nvim.keycode("GA" .. prompt .. "<CR><Esc>"), "mtx", false)
    assert(nvim.wait(1000, function()
      return session.prompts[turn] == prompt and nvim.tbl_contains(buffer_lines(buffer), "> " .. prompt)
    end, 1))
    session:emit({
      type = "tool_call_finished",
      session_id = "markdown",
      data = { toolCallId = prompt, title = prompt, status = "completed" },
    })
    session:emit({ type = "chunk", session_id = "markdown", data = { text = prompt .. " " .. link } })
    session:emit({ type = "chunk", session_id = "markdown", data = { text = "\n" .. prompt .. " " .. marks } })
    session:emit({ type = "turn_done", session_id = "markdown", data = { stopReason = "end_turn" } })
    assert(nvim.wait(1000, function()
      return session:queue_inspect().active == nil and nvim.tbl_contains(buffer_lines(buffer), prompt .. " " .. marks)
    end, 1))
    if highlighting then
      expect_visible(buffer, "    Completed " .. prompt, "    ✓ " .. prompt)
    else
      expect_visible(buffer, prompt .. "  Completed")
    end
  end
  MiniTest.expect.equality(nvim.api.nvim_get_mode().mode, "n")
  for _, prompt in ipairs({ "second", "first" }) do
    expect_visible(buffer, prompt .. " " .. link)
    expect_visible(buffer, prompt .. " " .. marks)
  end
end

T["chat"]["literal Markdown after accepting context, undo and redo"] = function()
  local chat = markdown_chat(true)
  local renderer = chat.views.markdown.renderer
  local draft = "[draft](file.md) **pending**"
  nvim.api.nvim_feedkeys(nvim.keycode("GA" .. draft .. "<Esc>"), "ntx", false)
  nvim.cmd("let &undolevels = &undolevels")
  renderer:accept_prompt(draft .. "\n`next`", { { label = "notes", text = "context" } }, "", true)
  nvim.cmd("let &undolevels = &undolevels")
  nvim.cmd.undo()
  MiniTest.expect.equality(renderer:prompt_text(), draft)
  expect_visible(renderer.buffer, "> " .. draft)
  nvim.cmd.redo()
  MiniTest.expect.equality(renderer:prompt_text(), "")
  expect_visible(renderer.buffer, "> " .. draft)
  expect_visible(renderer.buffer, "> `next`")
  local reply = "[reply](file.md) **done**"
  renderer:render({ type = "chunk", session_id = "markdown", data = { text = reply } })
  expect_visible(renderer.buffer, reply)
end

T["chat"]["literal Markdown in a restored draft and a queued reply"] = function()
  local chat, _, loads = recovery_fixture()
  local draft = "[draft](one.md)\n**second line**"
  chat.views.source.renderer:replace_prompt(draft)
  assert(chat:resume_current_session())
  finish_recovery(loads[1])
  local session = loads[1].session
  local buffer = assert(chat:buffer())
  expect_visible(buffer, "> [draft](one.md)")
  expect_visible(buffer, "> **second line**")

  session.state.status = "prompting"
  assert(chat:submit())
  -- Edit before admission settles. Dispatch must leave this new draft in place.
  local next_draft = "[next](two.md) with `code`"
  chat.views[session.state.id].renderer:replace_prompt(next_draft)
  assert(nvim.wait(1000, function()
    return #session:queue_inspect().entries == 1
  end, 1))
  expect_visible(buffer, "> " .. next_draft)
  session.state.status = "ready"
  session:emit({ type = "turn_done", session_id = session.state.id, data = {} })
  assert(nvim.wait(1000, function()
    return session.prompts[1] == draft and nvim.tbl_contains(buffer_lines(buffer), "> **second line**")
  end, 1))
  local reply = "[reply](three.md) **done**"
  session:emit({ type = "chunk", session_id = session.state.id, data = { text = "[reply]" } })
  session:emit({ type = "chunk", session_id = session.state.id, data = { text = "(three.md) **done**" } })
  assert(nvim.wait(1000, function()
    return nvim.tbl_contains(buffer_lines(buffer), reply)
  end, 1))
  expect_visible(buffer, reply)
  expect_visible(buffer, "> " .. next_draft)
end

---@param buffer integer
---@param lhs string
---@return function? callback
local function normal_map(buffer, lhs)
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(buffer, "n")) do
    if mapping.lhs == lhs then
      return mapping.callback
    end
  end
  return nil
end

---Build a three-turn transcript: a context+thinking+prose-with-blockquote turn,
---a plain prose turn, and a tool-only turn. The live prompt line ("> ") stays at the end.
---@return table chat
---@return table session
---@return integer buffer
local function navigable_chat()
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  assert(chat:attach(session))
  local buffer = assert(chat:buffer())
  assert(chat:queue_context({ label = "file: init.lua", text = "Referenced file: init.lua" }))
  assert(submit(chat, "Review this"))
  session:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Reasoning paragraph" } },
  })
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "First answer\n> Assistant quote\nFirst answer continued" } },
  })
  session.state.usage = { total_tokens = 100, input_tokens = 40, output_tokens = 60 }
  session:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(50)
  assert(submit(chat, "Second question"))
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Second answer" } },
  })
  session:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(50)
  assert(submit(chat, "Tool only"))
  session:emit({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "tool-1", title = "Read file" },
  })
  session:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "tool-1", status = "completed" },
  })
  session:emit({ type = "turn_done", session_id = "session-1", data = { stopReason = "end_turn" } })
  nvim.wait(100, function()
    return #buffer_lines(buffer) > 10
  end, 5)
  return chat, session, buffer
end

T["chat"]["maps Normal-mode navigation in session buffers"] = function()
  local _, _, buffer = navigable_chat()

  for _, lhs in ipairs({ "]u", "[u", "]r", "[r", "]e", "[e", "]E", "[E", "]x", "[x", "<CR>" }) do
    MiniTest.expect.equality(type(normal_map(buffer, lhs)), "function")
  end
end

T["chat"]["jumps and Enter survive reusing and closing the original window"] = function()
  local chat, session, buffer = navigable_chat()
  local original = nvim.api.nvim_get_current_win()
  local other = nvim.api.nvim_create_buf(false, true)
  nvim.cmd.vsplit()
  MiniTest.finally(function()
    if nvim.api.nvim_win_is_valid(original) then
      nvim.api.nvim_win_close(original, true)
    end
    nvim.api.nvim_buf_delete(other, { force = true })
    chat:dispose()
    session:dispose()
  end)
  assert(nvim.wait(1000, function()
    return nvim.tbl_contains(buffer_lines(buffer), "    Completed Read file")
  end))
  local draft = line_of(buffer, "> ")
  nvim.api.nvim_buf_set_lines(buffer, draft - 1, draft, false, { "> draft" })
  local notes = nvim.split(("note\n"):rep(draft), "\n")
  nvim.api.nvim_buf_set_lines(other, 0, -1, false, notes)
  nvim.api.nvim_win_set_buf(original, other)
  nvim.api.nvim_win_set_cursor(original, { 1, 1 })
  nvim.api.nvim_win_set_cursor(0, { 1, 0 })
  nvim.api.nvim_feedkeys(nvim.keycode("<CR>"), "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { draft, 2 })
  nvim.api.nvim_feedkeys("[r", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "Second answer")
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(original), { 1, 1 })
  MiniTest.expect.equality(buffer_lines(other), notes)

  nvim.api.nvim_win_close(original, true)
  nvim.api.nvim_feedkeys("[u", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "> Second question")
  nvim.api.nvim_feedkeys(nvim.keycode("<CR>"), "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "> draft")
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { draft, 2 })
end

T["chat"]["navigates usage and diagnostics outside prompts, contexts and thinking"] = function()
  local session = fake_session("session-1", "claude")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local buffer = assert(chat:buffer())
  assert(chat:queue_context({ label = "notes", text = "[usage] context\nError: context" }))
  assert(submit(chat, "Question\n[usage] prompt\nWarning: prompt"))
  session:emit({
    type = "thought_chunk",
    session_id = session.state.id,
    data = { content = { type = "text", text = "[usage] thinking\nError: thinking" } },
  })
  for _, title in ipairs({ "[usage] tool", "Error: tool" }) do
    session:emit({
      type = "tool_call_finished",
      session_id = session.state.id,
      data = { toolCallId = title, status = "failed", title = title },
    })
  end
  session:emit({
    type = "chunk",
    session_id = session.state.id,
    data = { content = { type = "text", text = "Answer\n  Warning: first diagnostic" } },
  })
  session.state.usage = { total_tokens = 100, input_tokens = 40, output_tokens = 60 }
  session:emit({ type = "turn_done", session_id = session.state.id, data = { stopReason = "end_turn" } })
  session:emit({ type = "error", session_id = session.state.id, data = { message = "second diagnostic" } })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(buffer), "Error: second diagnostic")
  end, 1)
  local usage
  for index, line in ipairs(buffer_lines(buffer)) do
    if line:find("[usage] total_tokens=", 1, true) == 1 then
      usage = index
    end
  end
  assert(usage, "rendered usage row missing")
  local warning = line_of(buffer, "  Warning: first diagnostic")
  local error_line = line_of(buffer, "Error: second diagnostic")
  local thinking = line_of(buffer, "[thinking]")
  local folded_before = { fold_range(thinking) }
  local original_lines = buffer_lines(buffer)
  nvim.api.nvim_set_vvar("errmsg", "")

  for _, motion in ipairs({
    { "]e", 1, usage, 0 },
    { "]e", usage, usage, 0 },
    { "[e", #original_lines, usage, 0 },
    { "[e", usage, usage, 0 },
    { "]E", 1, warning, 2 },
    { "]E", warning, error_line, 0 },
    { "[E", error_line, warning, 2 },
    { "[E", warning, warning, 0 },
    { "2]E", 1, error_line, 0 },
    { "2[E", #original_lines, warning, 2 },
    { "3]E", 1, 1, 0 },
    { "2]e", 1, 1, 0 },
  }) do
    nvim.api.nvim_win_set_cursor(0, { motion[2], 0 })
    nvim.api.nvim_feedkeys(motion[1], "mx", false)
    MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { motion[3], motion[4] })
    MiniTest.expect.equality(nvim.api.nvim_get_mode().mode, "n")
  end
  MiniTest.expect.equality(nvim.api.nvim_get_vvar("errmsg"), "")
  MiniTest.expect.equality({ fold_range(thinking) }, folded_before)
  MiniTest.expect.equality(buffer_lines(buffer), original_lines)
end

T["chat"]["navigates tool runs and thinking without changing folds or streaming"] = function()
  local chat, session, buffer = navigable_chat()
  MiniTest.finally(function()
    chat:dispose()
  end)
  local thinking = line_of(buffer, "[thinking]")
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(buffer), "    Completed Read file")
  end, 1)
  local tool = line_of(buffer, "    Completed Read file")
  -- Native fold navigation cannot reach a standalone tool row.
  MiniTest.expect.equality(nvim.fn.foldlevel(tool), 0)
  nvim.api.nvim_win_set_cursor(0, { tool - 1, 0 })
  nvim.cmd.normal({ args = { "zj" }, bang = true })
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0)[1] ~= tool, true)

  assert(submit(chat, "Continue"))
  for _, id in ipairs({ "tool-2", "tool-3" }) do
    session:emit({
      type = "tool_call_finished",
      session_id = session.state.id,
      data = { toolCallId = id, title = "Read another file", status = "completed" },
    })
  end
  session:emit({
    type = "thought_chunk",
    session_id = session.state.id,
    data = { content = { type = "text", text = "Live reasoning" } },
  })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(buffer), "Live reasoning")
  end, 1)
  local tool_run = line_of(buffer, "    Completed Read another file")
  local live_thinking = line_of(buffer, "Live reasoning") - 1
  local folds_before = { { fold_range(thinking) }, { fold_range(tool_run) }, { fold_range(live_thinking) } }
  MiniTest.expect.equality(nvim.fn.foldlevel(live_thinking), 0)
  nvim.api.nvim_set_vvar("errmsg", "")
  for _, motion in ipairs({
    { "]x", 1, thinking },
    { "]x", thinking, tool },
    { "]x", tool, tool_run },
    { "]x", tool_run, live_thinking },
    { "]x", live_thinking, live_thinking },
    { "[x", live_thinking, tool_run },
    { "[x", tool_run, tool },
    { "[x", tool, thinking },
    { "[x", thinking, thinking },
    { "3]x", 1, tool_run },
  }) do
    nvim.api.nvim_win_set_cursor(0, { motion[2], 0 })
    nvim.api.nvim_feedkeys(motion[1], "mx", false)
    local col = (motion[3] == tool or motion[3] == tool_run) and 4 or 0
    MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { motion[3], col })
    MiniTest.expect.equality(nvim.api.nvim_get_mode().mode, "n")
  end
  MiniTest.expect.equality(nvim.api.nvim_get_vvar("errmsg"), "")
  MiniTest.expect.equality(
    { { fold_range(thinking) }, { fold_range(tool_run) }, { fold_range(live_thinking) } },
    folds_before
  )
  session:emit({
    type = "thought_chunk",
    session_id = session.state.id,
    data = { content = { type = "text", text = " continued" } },
  })
  session:emit({
    type = "chunk",
    session_id = session.state.id,
    data = { content = { type = "text", text = "Final answer" } },
  })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(buffer), "Final answer")
  end, 1)
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(buffer), "Live reasoning continued"), true)
  MiniTest.expect.equality({ fold_range(live_thinking) }, { live_thinking, live_thinking + 1 })
end

T["chat"]["jumps between submitted prompts with ]u and [u"] = function()
  local chat, _, buffer = navigable_chat()
  local next_user = assert(normal_map(buffer, "]u"))
  local prev_user = assert(normal_map(buffer, "[u"))
  local contexts_header = line_of(buffer, "> [contexts: file: init.lua]")
  local review = line_of(buffer, "> Review this")
  local quote = line_of(buffer, "> Assistant quote")
  local continuation = line_of(buffer, "First answer continued")
  local second = line_of(buffer, "> Second question")
  local tool_only = line_of(buffer, "> Tool only")
  MiniTest.expect.equality(review < quote and quote < continuation and continuation < second, true)

  nvim.api.nvim_win_set_cursor(0, { 1, 0 })
  nvim.api.nvim_buf_call(buffer, next_user)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { review, 0 })
  MiniTest.expect.equality(review ~= contexts_header, true)

  nvim.api.nvim_buf_call(buffer, next_user)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { second, 0 })

  nvim.api.nvim_buf_call(buffer, next_user)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { tool_only, 0 })

  nvim.api.nvim_buf_call(buffer, prev_user)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { second, 0 })
  nvim.api.nvim_buf_call(buffer, prev_user)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { review, 0 })
  chat:dispose()
end

T["chat"]["jumps to assistant replies with ]r and [r"] = function()
  local chat, _, buffer = navigable_chat()
  local next_reply = assert(normal_map(buffer, "]r"))
  local prev_reply = assert(normal_map(buffer, "[r"))
  local thinking = line_of(buffer, "[thinking]")
  local first_answer = line_of(buffer, "First answer")
  local second_answer = line_of(buffer, "Second answer")

  nvim.api.nvim_win_set_cursor(0, { line_of(buffer, "> Review this"), 0 })
  nvim.api.nvim_buf_call(buffer, next_reply)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { first_answer, 0 })
  MiniTest.expect.equality(first_answer ~= thinking, true)

  nvim.api.nvim_buf_call(buffer, next_reply)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { second_answer, 0 })
  -- A tool-only turn contributes no assistant reply, even for an indented caption.
  nvim.api.nvim_buf_call(buffer, next_reply)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { second_answer, 0 })

  nvim.api.nvim_buf_call(buffer, prev_reply)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { first_answer, 0 })
  chat:dispose()
end

-- D1 (louiselm-bvdb): synthetic screen positions, original wire log unavailable.
-- Equivalent live order in ~/.local/state/acp-llm-adapter/proxy/sessions/
-- 01a11589-1c8d-7fc1-8088-a228fead87e0/log.jsonl:9-65 (progress, thought, tool, answer).
T["chat"]["reply keys skip D1 progress live and on repeated loads"] = function()
  for attempt = 0, 2 do
    local session = fake_session("d1-" .. attempt, "mock")
    local replay = attempt > 0
    if replay then
      session.state.source, session.state.status = "loaded", "starting"
    end
    local chat = assert(Chat.new(fake_api()))
    MiniTest.finally(function()
      chat:dispose()
    end)
    assert(chat:attach(session))
    local buffer = assert(chat:buffer())
    local function emit(kind, data)
      session:emit({ type = kind, session_id = session.state.id, data = data })
    end
    local function prompt(text)
      if replay then
        emit("user_chunk", { text = text })
      else
        assert(submit(chat, text))
      end
    end
    prompt(string.rep("line\n", 186) .. "first")
    emit("chunk", { text = "Previous\nmore\nmore" })
    if not replay then
      emit("turn_done", { stopReason = "end_turn" })
    end
    prompt("Second\nline\nline\nline")
    emit("chunk", { text = "Progress", messageId = "p", _meta = { jetbrains = { air = { phase = "commentary" } } } })
    emit("thought_chunk", { text = string.rep("step\n", 10) .. "step" })
    emit("tool_call_started", { toolCallId = "t", title = "Read" })
    emit("tool_call_finished", { toolCallId = "t", status = "completed" })
    emit("chunk", { text = "Answer", messageId = "a", _meta = { jetbrains = { air = { phase = "final_answer" } } } })
    if replay then
      session.state.status = "ready"
      emit("state_changed", { status = "ready" })
    else
      emit("turn_done", { stopReason = "end_turn" })
    end
    assert(nvim.wait(1000, function()
      return nvim.tbl_contains(buffer_lines(buffer), "Answer")
    end))
    for row, text in pairs({ [194] = "Previous", [198] = "> Second", [203] = "Progress", [220] = "Answer" }) do
      MiniTest.expect.equality(buffer_lines(buffer)[row], text)
    end
    for _, row in ipairs({ 194, 198, 203 }) do
      nvim.api.nvim_win_set_cursor(0, { row, 0 })
      nvim.api.nvim_feedkeys("]r", "mx", false)
      MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 220, 0 })
    end
    nvim.api.nvim_feedkeys("[r", "mx", false)
    MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 194, 0 })
    MiniTest.expect.equality(nvim.fn.foldclosed(206), 205)
    chat:dispose()
  end
end

T["chat"]["navigates replayed prompts by rendered origin"] = function()
  local session = fake_session("session-1", "codex")
  session.state.source = "loaded"
  session.state.status = "starting"
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local buffer = assert(chat:buffer())

  -- ~/.local/state/acp-llm-adapter/proxy/sessions/01a1de95-b12a-7d80-9688-33f8bed27ebb/log.jsonl:1-12
  -- Load order, shared user ID and distinct prose IDs. Second turn below is synthetic.
  session:emit({
    type = "user_chunk",
    session_id = "session-1",
    data = { messageId = "q", content = { type = "text", text = "First question" } },
  })
  session:emit({
    type = "user_chunk",
    session_id = "session-1",
    data = { messageId = "q", content = { type = "text", text = "Attached context" } },
  })
  session:emit({ type = "thought_chunk", session_id = "session-1", data = { text = "Thinking" } })
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = { messageId = "p", text = "Checking", _meta = { jetbrains = { air = { phase = "commentary" } } } },
  })
  session:emit({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "t", title = "Read", status = "completed" },
  })
  session:emit({ type = "tool_call_started", session_id = "session-1", data = { toolCallId = "t" } })
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = {
      messageId = "a",
      _meta = { jetbrains = { air = { phase = "final_answer" } } },
      content = { type = "text", text = "First answer\n> Assistant quote\nFirst answer continued" },
    },
  })
  session:emit({
    type = "user_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Second question" } },
  })
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Second answer" } },
  })
  session.state.status = "ready"
  session:emit({ type = "state_changed", session_id = "session-1", data = { status = "ready" } })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(buffer), "Second answer")
  end, 1)

  local next_user = assert(normal_map(buffer, "]u"))
  local first = line_of(buffer, "> First question")
  local attached = line_of(buffer, "> Attached context")
  local quote = line_of(buffer, "> Assistant quote")
  local continuation = line_of(buffer, "First answer continued")
  local second = line_of(buffer, "> Second question")
  MiniTest.expect.equality(
    first < attached and attached < quote and quote < continuation and continuation < second,
    true
  )

  nvim.api.nvim_win_set_cursor(0, { first, 0 })
  nvim.api.nvim_buf_call(buffer, next_user)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { second, 0 })

  local next_reply = assert(normal_map(buffer, "]r"))
  nvim.api.nvim_win_set_cursor(0, { first, 0 })
  nvim.api.nvim_buf_call(buffer, next_reply)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { line_of(buffer, "First answer"), 0 })
  nvim.api.nvim_buf_call(buffer, next_reply)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { line_of(buffer, "Second answer"), 0 })
end

T["chat"]["unfinished prose"] = MiniTest.new_set({ parametrize = { { "cancelled" }, { "error" } } })
T["chat"]["unfinished prose"]["never becomes an answer"] = function(outcome)
  local session = fake_session("stopped", "mock")
  local chat = assert(Chat.new(fake_api()))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  assert(submit(chat, "Question"))
  session:emit({ type = "chunk", session_id = "stopped", data = { text = "In progress" } })
  if outcome == "cancelled" then
    session:emit({ type = "turn_done", session_id = "stopped", data = { stopReason = "cancelled" } })
  else
    session:emit({ type = "error", session_id = "stopped", data = { message = "Stopped\ndetails" } })
  end
  assert(nvim.wait(1000, function()
    return outcome == "cancelled" and session:queue_inspect().active == nil
      or nvim.tbl_contains(buffer_lines(chat:buffer()), "details")
  end))
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(chat:buffer()), "In progress"), true)
  nvim.api.nvim_win_set_cursor(0, { 1, 0 })
  nvim.api.nvim_feedkeys("]r", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 1, 0 })
end

T["chat"]["honors counts on navigation motions"] = function()
  local chat, _, buffer = navigable_chat()
  local tool_only = line_of(buffer, "> Tool only")

  nvim.api.nvim_win_set_cursor(0, { 1, 0 })
  nvim.api.nvim_feedkeys("3]u", "mx", false)
  nvim.wait(100, function()
    local cursor = nvim.api.nvim_win_get_cursor(0)
    return cursor[1] == tool_only
  end, 5)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { tool_only, 0 })
  chat:dispose()
end

T["chat"]["silently no-ops at the transcript ends"] = function()
  local chat, _, buffer = navigable_chat()
  local next_user = assert(normal_map(buffer, "]u"))
  local prev_user = assert(normal_map(buffer, "[u"))
  local review = line_of(buffer, "> Review this")
  local prompt_line = line_of(buffer, "> ")
  nvim.api.nvim_set_vvar("errmsg", "")

  nvim.api.nvim_win_set_cursor(0, { review, 0 })
  nvim.api.nvim_buf_call(buffer, prev_user)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { review, 0 })

  nvim.api.nvim_win_set_cursor(0, { prompt_line, 0 })
  nvim.api.nvim_buf_call(buffer, next_user)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { prompt_line, 0 })
  MiniTest.expect.equality(nvim.api.nvim_get_vvar("errmsg"), "")
  chat:dispose()
end

T["chat"]["keeps a streaming turn intact while navigating"] = function()
  local chat, session, buffer = navigable_chat()
  local next_reply = assert(normal_map(buffer, "]r"))

  assert(submit(chat, "Fourth question"))
  session:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Live reasoning" } },
  })
  nvim.wait(50)

  nvim.api.nvim_win_set_cursor(0, { line_of(buffer, "> Second question"), 0 })
  nvim.api.nvim_buf_call(buffer, next_reply)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { line_of(buffer, "Second answer"), 0 })

  session:emit({
    type = "thought_chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = " continued" } },
  })
  session:emit({
    type = "chunk",
    session_id = "session-1",
    data = { content = { type = "text", text = "Fourth answer" } },
  })
  nvim.wait(100, function()
    return nvim.tbl_contains(buffer_lines(buffer), "Fourth answer")
  end, 5)

  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(buffer), "Live reasoning continued"), true)
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(buffer), "Fourth answer"), true)
  chat:dispose()
end

T["chat"]["claims Grok interactions before scheduled presentation and cancels queued work after UI disposal"] = function()
  local fixtures = dofile("tests/fixtures/grok_interactions.lua")
  local protocol = require("louiselm.acp.interactions")
  local session = fake_session("grok-question", "grok")
  session.state.status = "prompting"
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local responses, claimed = {}, false
  local host_buffer = nvim.api.nvim_get_current_buf()
  local scheduled = {}
  rawset(nvim, "schedule", function(callback)
    scheduled[#scheduled + 1] = callback
  end)
  local event = {
    type = "interaction_requested",
    session_id = session.state.id,
    data = assert(
      protocol.parse(
        { jsonrpc = "2.0", id = 4, method = "x.ai/exit_plan_mode", params = fixtures.plan_review },
        "grok-acp"
      )
    ),
    claim = function()
      if claimed then
        return false
      end
      claimed = true
      return true
    end,
    respond = function(result)
      responses[#responses + 1] = result
      return true
    end,
  }
  local timer = assert(nvim.uv.new_timer())
  local emitted = false
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    session:emit(event)
    emitted = true
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return emitted
  end, 5))
  MiniTest.expect.equality(claimed, true)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), host_buffer)
  MiniTest.expect.equality(chat.decisions:is_active(), false)
  chat:dispose()
  rawset(nvim, "schedule", original_schedule)
  for _, callback in ipairs(scheduled) do
    callback()
  end
  MiniTest.expect.equality(chat.decisions:is_active(), false)
  MiniTest.expect.equality(responses, { { outcome = "cancelled" } })
end

T["chat"]["presents the Grok plan and routes cancellation while feedback input is active"] = function()
  local fixtures = dofile("tests/fixtures/grok_interactions.lua")
  local protocol = require("louiselm.acp.interactions")
  local session = fake_session("grok-plan", "grok")
  session.state.status = "prompting"
  local chat = assert(Chat.new(fake_api(), { markdown_highlighting = false }))
  MiniTest.finally(function()
    chat:dispose()
  end)
  assert(chat:attach(session))
  local response_count = 0
  session:emit({
    type = "interaction_requested",
    session_id = session.state.id,
    data = assert(
      protocol.parse(
        { jsonrpc = "2.0", id = 5, method = "x.ai/exit_plan_mode", params = fixtures.plan_review },
        "grok-acp"
      )
    ),
    claim = function()
      return true
    end,
    respond = function()
      response_count = response_count + 1
      return true
    end,
  })
  assert(nvim.wait(1000, function()
    return chat.decisions:is_active()
  end, 5))
  local buffer = assert(chat:buffer(session.state.id))
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(buffer), "Add storage."), true)
  local selector = decision_view()
  MiniTest.expect.equality(selector.labels[1], "Request changes")
  selector.choose(1)
  local input_buffer = nvim.api.nvim_get_current_buf()
  nvim.api.nvim_buf_set_lines(input_buffer, 0, -1, false, { "Late plan feedback" })
  local submit = assert(decision_mapping(input_buffer, "<CR>", "i"))
  session:emit({ type = "interaction_cancelled", session_id = session.state.id, data = { request_ids = { 5 } } })
  assert(nvim.wait(1000, function()
    return not chat.decisions:is_active()
  end, 5))
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(input_buffer), false)
  submit()
  MiniTest.expect.equality(response_count, 0)
end

return T
