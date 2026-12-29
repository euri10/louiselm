local MiniTest = require("mini.test")
local SessionOverview = require("louiselm.ui.session_overview")
local Chat = require("louiselm.ui.chat")

local T = MiniTest.new_set()

---@diagnostic disable-next-line: undefined-global -- `vim` is Neovim's injected runtime API.
local nvim = vim

local chats = {}

local function fake_session(id, agent, working_dir)
  local listeners = {}
  local session = {
    transcript = require("louiselm.session.transcript").new(),
    state = {
      id = id,
      agent = agent,
      status = "ready",
      current_turn = 0,
      config_options = {},
      working_dir = working_dir or nvim.fn.getcwd(),
    },
    prompts = {},
    disposed = false,
  }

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

  function session:inspect()
    return self.state
  end

  function session:queue_inspect()
    return { revision = 0, entries = {}, paused = false, uncertain = false }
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

  function session:prompt(prompt)
    self.prompts[#self.prompts + 1] = prompt
    return #self.prompts
  end

  function session:set_config_option(_, _, callback)
    if callback ~= nil then
      callback(self.state.config_options)
    end
    return 1
  end

  function session:cancel()
    return true
  end

  function session:dispose()
    self.disposed = true
    self.state.status = "disposed"
    return true
  end

  function session:emit(event)
    self.transcript:record(event)
    for _, listener in ipairs(listeners) do
      listener(event)
    end
  end

  return session
end

local function fake_api()
  return {
    registry = {},
    limits = {},
    create_session = function()
      return nil, "not implemented"
    end,
    get_session = function()
      return nil
    end,
    list_sessions = function()
      return {}
    end,
    inspect_agent_limits = function(_, agent)
      return { agent = agent, status = "not_observed" }
    end,
    refresh_agent_limits = function(self, agent, callback)
      callback(self:inspect_agent_limits(agent))
      return true
    end,
    on_agent_limits = function()
      return function() end
    end,
    dispose = function()
      return true
    end,
  }
end

local function new_chat()
  local instance = assert(Chat.new(fake_api(), { start_insert_on_switch = false }))
  chats[#chats + 1] = instance
  return instance
end

T["diff_parser"] = MiniTest.new_set()

T["diff_parser"]["parses single and multiple hunks with exact line numbers and stats"] = function()
  local diff = table.concat({
    "--- a/src/test.lua",
    "+++ b/src/test.lua",
    "@@ -10,4 +10,6 @@",
    " context",
    "-old line",
    "+new line 1",
    "+new line 2",
    "+new line 3",
    " context",
    "@@ -50 +52,2 @@",
    "-replaced",
    "+line A",
    "+line B",
  }, "\n")

  local hunks, added, deleted = SessionOverview.parse_diff_hunks(diff)
  MiniTest.expect.equality(#hunks, 2)
  MiniTest.expect.equality(hunks[1].start_line, 10)
  MiniTest.expect.equality(hunks[1].end_line, 15)
  MiniTest.expect.equality(hunks[1].added, 3)
  MiniTest.expect.equality(hunks[1].deleted, 1)

  MiniTest.expect.equality(hunks[2].start_line, 52)
  MiniTest.expect.equality(hunks[2].end_line, 53)
  MiniTest.expect.equality(hunks[2].added, 2)
  MiniTest.expect.equality(hunks[2].deleted, 1)

  MiniTest.expect.equality(added, 5)
  MiniTest.expect.equality(deleted, 2)
end

T["diff_parser"]["handles empty or malformed diff cleanly"] = function()
  local hunks, added, deleted = SessionOverview.parse_diff_hunks("")
  MiniTest.expect.equality(#hunks, 0)
  MiniTest.expect.equality(added, 0)
  MiniTest.expect.equality(deleted, 0)
end

T["diff_parser"]["retains creation deletion and no-newline hunk text"] = function()
  local created = "@@ -0,0 +1 @@\n+created\n"
  local deleted = "@@ -8,2 +9,0 @@\n-removed\n-final line\n\\ No newline at end of file"
  local hunks = SessionOverview.parse_diff_hunks("--- original\n+++ modified\n" .. created .. deleted)
  MiniTest.expect.equality(#hunks, 2)
  MiniTest.expect.equality({ hunks[1].diff, hunks[2].diff }, { created, deleted })
  MiniTest.expect.equality(hunks[2].new_count, 0)
end

T["diff_parser"]["counts header-like changes only inside the declared hunk ranges"] = function()
  local diff = table.concat({
    "--- a/one",
    "+++ b/one",
    "@@ -1,2 +1,2 @@",
    " context",
    "---old",
    "+++new",
    "--- a/two",
    "+++ b/two",
    "@@ -1 +1 @@",
    "--- a/literal",
    "\\ No newline at end of file",
    "+++ b/literal",
    "\\ No newline at end of file",
  }, "\n")
  local hunks, added, deleted = SessionOverview.parse_diff_hunks(diff)
  MiniTest.expect.equality({ #hunks, added, deleted }, { 2, 2, 2 })
  for _, hunk in ipairs(hunks) do
    MiniTest.expect.equality({ hunk.added, hunk.deleted }, { 1, 1 })
  end
end

T["extract_file_edit"] = MiniTest.new_set()

T["extract_file_edit"]["replacement lines"] = MiniTest.new_set({
  parametrize = {
    { "old\n", "new\n", 1, 1 },
    { "", "\n", 1, 0 },
    { "\n", "", 0, 1 },
    { "old", "new\n", 1, 1 },
    { "old\n", "new\nlast", 2, 1 },
    { "old\r\n", "new\r\n\r\n", 2, 1 },
  },
})

T["extract_file_edit"]["replacement lines"]["count only real lines on each side"] = function(old, new, added, deleted)
  local edit = assert(SessionOverview.extract_file_edit({
    status = "completed",
    rawInput = { path = "sample", oldText = old, newText = new, start_line = 7 },
  }))
  local hunk = edit.hunks[1]
  MiniTest.expect.equality({ edit.total_added, edit.total_deleted }, { added, deleted })
  MiniTest.expect.equality({ hunk.new_count, hunk.old_count }, { added, deleted })
  MiniTest.expect.equality({ hunk.start_line, hunk.end_line }, { 7, math.max(7, 6 + added) })
end

T["extract_file_edit"]["inserting or removing a line keeps the reported range and preview"] = function()
  local short, long = "red\nblue", "red\ngreen\nblue"
  for _, insert in ipairs({ true, false }) do
    local old, new = insert and short or long, insert and long or short
    local edit = assert(SessionOverview.extract_file_edit({
      status = "completed",
      rawInput = { path = "sample", oldText = old, newText = new, start_line = 7 },
    }))
    local hunk = edit.hunks[1]
    MiniTest.expect.equality({ hunk.start_line, hunk.end_line }, { 7, insert and 9 or 8 })
    MiniTest.expect.equality({ hunk.added, hunk.deleted }, insert and { 1, 0 } or { 0, 1 })
    assert(hunk.diff:find(insert and "+green" or "-green", 1, true))
  end
end

T["extract_file_edit"]["extracts from diff payload"] = function()
  local raw = {
    title = "Edit file",
    rawInput = {
      path = "lua/louiselm/test.lua",
      diff = "@@ -20,3 +20,5 @@\n context\n+add1\n+add2\n context",
    },
  }
  local edit = SessionOverview.extract_file_edit(raw)
  MiniTest.expect.equality(edit ~= nil, true)
  assert(edit ~= nil)
  MiniTest.expect.equality(edit.display_path, "lua/louiselm/test.lua")
  MiniTest.expect.equality(#edit.hunks, 1)
  MiniTest.expect.equality(edit.hunks[1].start_line, 20)
  MiniTest.expect.equality(edit.hunks[1].end_line, 24)
  MiniTest.expect.equality(edit.total_added, 2)
  MiniTest.expect.equality(edit.total_deleted, 0)
end

T["extract_file_edit"]["extracts from explicit line numbers"] = function()
  local raw = {
    title = "Edit file",
    rawInput = {
      path = "src/main.rs",
      start_line = 42,
      end_line = 50,
    },
  }
  local edit = SessionOverview.extract_file_edit(raw)
  MiniTest.expect.equality(edit ~= nil, true)
  assert(edit ~= nil)
  MiniTest.expect.equality(edit.hunks[1].start_line, 42)
  MiniTest.expect.equality(edit.hunks[1].end_line, 50)
end

T["extract_file_edit"]["extracts from new file content"] = function()
  local raw = {
    title = "Create new module",
    rawInput = {
      path = "/nonexistent/path/new_module.lua",
      content = "local M = {}\n\nfunction M.hello()\n  return 'world'\nend\n\nreturn M\n",
    },
  }
  local edit = SessionOverview.extract_file_edit(raw)
  MiniTest.expect.equality(edit ~= nil, true)
  assert(edit ~= nil)
  MiniTest.expect.equality(edit.is_new, true)
  MiniTest.expect.equality(edit.hunks[1].start_line, 1)
  MiniTest.expect.equality(edit.hunks[1].end_line, 7)
  MiniTest.expect.equality(edit.total_added, 7)
end

T["conflicts"] = MiniTest.new_set()

T["conflicts"]["identifies when multiple sessions modify the same file"] = function()
  local summary1 = {
    session_id = "session-1",
    agent = "claude",
    name = "session-1",
    status = "ready",
    working_dir = "/app",
    files = {
      {
        path = "/app/src/shared.lua",
        display_path = "src/shared.lua",
        hunks = { { start_line = 10, end_line = 20, added = 10, deleted = 2 } },
        total_added = 10,
        total_deleted = 2,
        is_new = false,
      },
    },
    total_files = 1,
    total_added = 10,
    total_deleted = 2,
  }

  local summary2 = {
    session_id = "session-2",
    agent = "deepseek",
    name = "session-2",
    status = "prompting",
    working_dir = "/app",
    files = {
      {
        path = "/app/src/shared.lua",
        display_path = "src/shared.lua",
        hunks = { { start_line = 15, end_line = 25, added = 5, deleted = 5 } },
        total_added = 5,
        total_deleted = 5,
        is_new = false,
      },
      {
        path = "/app/src/other.lua",
        display_path = "src/other.lua",
        hunks = { { start_line = 1, end_line = 5, added = 5, deleted = 0 } },
        total_added = 5,
        total_deleted = 0,
        is_new = false,
      },
    },
    total_files = 2,
    total_added = 10,
    total_deleted = 5,
  }

  SessionOverview.detect_conflicts({ summary1, summary2 })

  MiniTest.expect.equality(summary1.files[1].conflicts, { "session-2" })
  MiniTest.expect.equality(summary2.files[1].conflicts, { "session-1" })
  MiniTest.expect.equality(summary2.files[2].conflicts, nil)
end

T["rendering"] = MiniTest.new_set()

T["rendering"]["line-only editions do not borrow another edit's diff"] = function()
  local session = fake_session("line-only", "codex")
  session.edits = {
    { path = "/workspace/file.lua", diff = "@@ -1 +1 @@\n-before\n+after\n" },
    { path = "/workspace/file.lua", start_line = 42 },
  }
  local rows, targets = SessionOverview.render_session_buffer(SessionOverview.collect_session_summary(session))
  local found = false
  for row, target in pairs(targets) do
    if rows[row]:find("• L42", 1, true) then
      found = true
      MiniTest.expect.equality(target.diff, nil)
    end
  end
  MiniTest.expect.equality(found, true)
end

T["rendering"]["renders buffer lines and line jump targets"] = function()
  local summary = {
    session_id = "session-1",
    agent = "claude",
    name = "Task A",
    status = "ready",
    status_text = "Your turn",
    working_dir = "/app",
    files = {
      {
        path = "/app/src/auth.lua",
        display_path = "src/auth.lua",
        hunks = {
          { start_line = 42, end_line = 55, added = 14, deleted = 2 },
          { start_line = 100, end_line = 100, added = 1, deleted = 0 },
        },
        total_added = 15,
        total_deleted = 2,
        is_new = false,
        conflicts = { "session-2" },
      },
    },
    total_files = 1,
    total_added = 15,
    total_deleted = 2,
  }

  local lines, targets = SessionOverview.render_session_buffer(summary)
  local joined = table.concat(lines, "\n")
  MiniTest.expect.equality(joined:find("SESSION: Task A %(claude%)") ~= nil, true)
  MiniTest.expect.equality(joined:find("STATUS:  Your turn") ~= nil, true)
  MiniTest.expect.equality(joined:find("▾ src/auth.lua %(%+15 %-2%)") ~= nil, true)
  MiniTest.expect.equality(joined:find("⚠️  CONFLICT: also reported in: session%-2") ~= nil, true)
  MiniTest.expect.equality(joined:find("• L42%-55 %(%+14 %-2%)") ~= nil, true)
  MiniTest.expect.equality(joined:find("• L100 %(%+1 %-0%)") ~= nil, true)

  -- Targets point to lines
  local has_target_42 = false
  for _, target in pairs(targets) do
    if target.path == "/app/src/auth.lua" and target.line == 42 then
      has_target_42 = true
    end
  end
  MiniTest.expect.equality(has_target_42, true)
end

T["sidebar"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      for _, chat in ipairs(chats) do
        chat:dispose()
      end
      chats = {}
    end,
  },
})

-- Synthetic ACP sequence from louiselm-pun4i. The Session records each
-- notification before Chat receives it, including during load.
local function tool(session, id, fields, result)
  local finished = fields.status == "completed" or fields.status == "failed" or fields.status == "cancelled"
  session:emit({
    type = finished and "tool_call_finished" or "tool_call_started",
    session_id = session.state.id,
    data = nvim.tbl_extend("force", { sessionUpdate = "tool_call", toolCallId = id }, fields),
    tool_result = result,
  })
end

local function reported_paths(session)
  local paths = {}
  for _, file in ipairs(SessionOverview.collect_session_summary(session).files) do
    paths[#paths + 1] = file.path
  end
  return paths
end

T["sidebar"]["only completed edits count, including a path cleared at completion"] = function()
  local session = fake_session("reports", "mock", "/workspace")
  tool(session, "failed", {
    kind = "edit",
    status = "failed",
    rawInput = { path = "failed", oldText = "old", newText = "new" },
  })
  tool(session, "read", { kind = "read", status = "completed", rawInput = { path = "read", line = 2 } })
  tool(session, "cancel", { kind = "edit", status = "cancelled", rawInput = { path = "cancel", content = "new" } })
  tool(session, "control", {
    kind = "edit",
    status = "completed",
    rawInput = { path = "control", oldText = "old", newText = "new" },
  })
  tool(session, "early", { kind = "edit", status = "in_progress", locations = { { path = "early" } } })
  tool(session, "early", { sessionUpdate = "tool_call_update", status = "completed", locations = {} })
  MiniTest.expect.equality(reported_paths(session), { "/workspace/control", "/workspace/early" })
  MiniTest.expect.equality(session.transcript:snapshot()[5].raw.locations, {})
  local lines = SessionOverview.render_session_buffer(SessionOverview.collect_session_summary(session))
  assert(lines[3]:find("2 reported by Agent", 1, true), lines[3])
end

T["sidebar"]["keeps omitted and empty locations per Session and counts duplicate finishes once"] = function()
  local first = fake_session("first", "mock", "/one")
  local second = fake_session("second", "mock", "/two")
  for _, session in ipairs({ first, second }) do
    tool(session, "shared", { kind = "edit", status = "in_progress", locations = { { path = session.state.id } } })
  end
  tool(second, "shared", { sessionUpdate = "tool_call_update", status = "completed", locations = {} })
  tool(first, "shared", { sessionUpdate = "tool_call_update", status = "completed" })
  for _ = 1, 2 do
    tool(first, "twice", {
      kind = "edit",
      status = "completed",
      content = { { type = "diff", path = "typed", oldText = "old\n", newText = "new\n" } },
    })
  end
  MiniTest.expect.equality(reported_paths(first), { "/one/first", "/one/typed" })
  MiniTest.expect.equality(reported_paths(second), { "/two/second" })
  MiniTest.expect.equality(SessionOverview.collect_session_summary(first).total_added, 1)
end

T["sidebar"]["requires successful mutation evidence for typed and raw reports"] = function()
  local session = fake_session("evidence", "mock")
  local raw = { path = "text", oldText = "old", newText = "new" }
  local typed = { { type = "diff", path = "typed", oldText = "old\n", newText = "new\n" } }
  tool(session, "read", { kind = "read", status = "completed", content = typed })
  tool(session, "pending", { kind = "edit", status = "in_progress", rawInput = raw })
  tool(session, "unknown", { status = "completed", rawInput = { path = "other", line = 1 } })
  tool(session, "empty", { status = "completed", rawInput = { path = "empty", patch = "" } })
  tool(session, nil, { kind = "edit", status = "completed", rawInput = raw })
  tool(
    session,
    "exit",
    { kind = "edit", status = "completed", rawInput = raw },
    { outcome = "completed", exit_code = 1 }
  )
  tool(
    session,
    "deny",
    { kind = "edit", status = "completed", content = typed },
    { outcome = "denied", executed = false }
  )
  tool(session, "same", {
    kind = "edit",
    status = "completed",
    rawInput = { path = "same", oldText = "same", newText = "same" },
  })
  MiniTest.expect.equality(reported_paths(session), {})
end

T["sidebar"]["combines relative spellings of the same Session file"] = function()
  local session = fake_session("spelling", "mock", "/workspace")
  for _, path in ipairs({ "file", "./file" }) do
    tool(session, path, { kind = "edit", status = "completed", rawInput = { path = path, line = 1 } })
  end
  MiniTest.expect.equality(reported_paths(session), { "/workspace/file" })
end

T["sidebar"]["untyped patches need a changed line inside a hunk"] = function()
  local session = fake_session("patch", "mock", "/workspace")
  tool(session, "changed", {
    status = "completed",
    rawInput = { path = "changed", diff = "@@ -1 +1 @@\n---old\n+++new\n" },
  })
  tool(session, "context", {
    status = "completed",
    rawInput = { path = "context", diff = "--- a/path\n+++ b/path\n@@ -1 +1 @@\n same\n" },
  })
  MiniTest.expect.equality(reported_paths(session), { "/workspace/changed" })
  local summary = SessionOverview.collect_session_summary(session)
  MiniTest.expect.equality({ summary.total_added, summary.total_deleted }, { 1, 1 })
end

local function two_file_patch(first, second)
  local same = "@@ -1 +1 @@\n same\n"
  return "--- a/one\n+++ b/one\n" .. (first or same) .. "--- a/two\n+++ b/two\n" .. (second or same)
end

T["sidebar"]["an edit kind cannot turn an unchanged patch into a path-only report"] = function()
  local session = fake_session("patch", "mock", "/workspace")
  local same = "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n red\n"
  tool(session, "noop", { kind = "edit", status = "completed", rawInput = { path = "a.txt", patch = same } })
  tool(session, "empty", { kind = "edit", status = "completed", rawInput = { path = "empty", diff = "" } })
  tool(session, "two", { status = "completed", operation = { kind = "edit", path = "two", diff = two_file_patch() } })
  tool(session, "path", { kind = "edit", status = "completed", rawInput = { path = "only" } })
  MiniTest.expect.equality(reported_paths(session), { "/workspace/only" })
end

T["sidebar"]["multi-file patch headers alone do not report an edit"] = function()
  local session = fake_session("patch", "mock", "/workspace")
  tool(session, "context", { status = "completed", rawInput = { path = "one", patch = two_file_patch() } })
  local lines = SessionOverview.render_session_buffer(SessionOverview.collect_session_summary(session))
  MiniTest.expect.equality(lines[3], "FILES:   0 reported by Agent (+0 -0)")
  MiniTest.expect.equality(lines[6], "  (no edits reported yet)")
end

T["sidebar"]["only real header-like edits in either section trigger a file report"] = function()
  local session = fake_session("patch", "mock", "/workspace")
  tool(session, "context", { status = "completed", rawInput = { path = "unchanged", diff = two_file_patch() } })
  tool(session, "add", {
    status = "completed",
    rawInput = { path = "one", diff = two_file_patch("@@ -0,0 +1 @@\n+++ b/literal\n") },
  })
  tool(session, "delete", {
    status = "completed",
    rawInput = { path = "two", patch = two_file_patch(nil, "@@ -1 +0,0 @@\n--- a/literal\n") },
  })
  MiniTest.expect.equality(reported_paths(session), { "/workspace/one", "/workspace/two" })
  local summary = SessionOverview.collect_session_summary(session)
  MiniTest.expect.equality({ summary.total_added, summary.total_deleted }, { 1, 1 })
end

T["sidebar"]["raw replacements and ACP diff blocks count only the changed line"] = function()
  local session = fake_session("lines", "mock", "/workspace")
  local old, new = "red\ngreen\nblue\n", "red\nyellow\nblue\n"
  tool(session, "raw", {
    kind = "edit",
    status = "completed",
    rawInput = { path = "raw", oldText = old, newText = new },
  })
  tool(session, "block", {
    kind = "edit",
    status = "completed",
    content = { { type = "diff", path = "block", oldText = old, newText = new } },
  })
  local lines = SessionOverview.render_session_buffer(SessionOverview.collect_session_summary(session))
  MiniTest.expect.equality(lines[3], "FILES:   2 reported by Agent (+2 -2)")
  MiniTest.expect.equality(nvim.list_slice(lines, 6, 10), {
    "▾ raw (+1 -1)",
    "    • L1-3 (+1 -1)",
    "",
    "▾ block (+1 -1)",
    "    • L1-3 (+1 -1)",
  })
end

T["sidebar"]["counts each reported edit while listing each file once"] = function()
  local session = fake_session("lines", "mock", "/workspace")
  tool(session, "raw", {
    status = "completed",
    rawInput = { path = "plain", oldText = "old\n", newText = "new\n" },
  })
  tool(session, "typed", {
    kind = "edit",
    status = "completed",
    content = {
      { type = "diff", path = "prefix", oldText = "--old\n", newText = "++new\n" },
      { type = "diff", path = "prefix", oldText = "--two", newText = "++two" },
    },
  })
  tool(session, "path", { kind = "edit", status = "completed", locations = { { path = "unknown" } } })
  local summary = SessionOverview.collect_session_summary(session)
  MiniTest.expect.equality(reported_paths(session), { "/workspace/plain", "/workspace/prefix", "/workspace/unknown" })
  local lines = SessionOverview.render_session_buffer(summary)
  MiniTest.expect.equality(lines[3], "FILES:   3 reported by Agent (+3 -3)")
  MiniTest.expect.equality(nvim.list_slice(lines, 6, 14), {
    "▾ plain (+1 -1)",
    "    • L1 (+1 -1)",
    "",
    "▾ prefix (+2 -2)",
    "    • L1 (+1 -1)",
    "    • L1 (+1 -1)",
    "",
    "▾ unknown (+0 -0)",
    "    • (no line details)",
  })
end

local function loaded_file()
  local path = nvim.fn.tempname()
  assert(nvim.fn.writefile({ "before" }, path) == 0)
  local buffer = nvim.fn.bufadd(path)
  nvim.fn.bufload(buffer)
  nvim.bo[buffer].autoread = true
  MiniTest.finally(function()
    nvim.api.nvim_buf_delete(buffer, { force = true })
    nvim.fn.delete(path)
  end)
  return path, buffer
end

local function lines(buffer)
  return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
end

T["sidebar"]["checks only the clean live target after a fast event even with the sidebar closed"] = function()
  local path, buffer = loaded_file()
  local other, unrelated = loaded_file()
  local chat, session = new_chat(), fake_session("clean", "mock", nvim.fs.dirname(path))
  assert(chat:attach(session))
  local current = nvim.api.nvim_get_current_buf()
  assert(nvim.fn.writefile({ "after saved externally" }, path) == 0)
  assert(nvim.fn.writefile({ "unrelated change" }, other) == 0)
  local timer = assert(nvim.uv.new_timer())
  MiniTest.finally(function()
    if not timer:is_closing() then
      timer:close()
    end
  end)
  timer:start(0, 0, function()
    timer:close()
    assert(nvim.in_fast_event())
    tool(session, "read", { kind = "read", status = "completed", rawInput = { path = other, line = 1 } })
    tool(session, "edit", { kind = "edit", status = "in_progress", locations = { { path = nvim.fs.basename(path) } } })
    tool(session, "edit", { sessionUpdate = "tool_call_update", status = "completed", locations = {} })
  end)
  assert(
    nvim.wait(1000, function()
      return lines(buffer)[1] == "after saved externally"
    end, 5),
    "clean file stayed stale"
  )
  MiniTest.expect.equality(lines(unrelated), { "before" })
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), current)
  MiniTest.expect.equality(reported_paths(session), { path })
end

T["sidebar"]["multi-file headers alone do not warn about unsaved changes"] = function()
  local path, buffer = loaded_file()
  local chat, session = new_chat(), fake_session("patch", "mock")
  assert(chat:attach(session))
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "mine" })
  tool(session, "context", { status = "completed", rawInput = { path = path, patch = two_file_patch() } })
  tool(session, "typed", { kind = "edit", status = "completed", rawInput = { path = path, patch = two_file_patch() } })
  tool(session, "real", {
    status = "completed",
    rawInput = { path = path, diff = two_file_patch(nil, "@@ -1 +1 @@\n---old\n+++new\n") },
  })
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  assert(nvim.wait(1000, function()
    return drained
  end))
  local _, warnings = table.concat(lines(chat:buffer()), "\n"):gsub("unsaved changes", "")
  MiniTest.expect.equality(warnings, 1)
  MiniTest.expect.equality(lines(buffer), { "mine" })
end

T["sidebar"]["preserves unsaved changes and warns once per live call"] = function()
  local path, buffer = loaded_file()
  local chat, session = new_chat(), fake_session("dirty", "mock")
  assert(chat:attach(session))
  nvim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "user typed here" })
  assert(nvim.fn.writefile({ "after saved externally" }, path) == 0)
  for _, status in ipairs({ "failed", "cancelled", "completed", "completed" }) do
    tool(
      session,
      status,
      { kind = "edit", status = status, rawInput = { path = path, content = "after saved externally\n" } }
    )
  end
  local function warnings()
    local _, count = table.concat(lines(chat:buffer()), "\n"):gsub("unsaved changes", "")
    return count
  end
  assert(
    nvim.wait(1000, function()
      return warnings() > 0
    end, 5),
    "missing unsaved changes warning"
  )
  MiniTest.expect.equality(warnings(), 1)
  MiniTest.expect.equality(lines(buffer), { "user typed here" })
  MiniTest.expect.equality(nvim.bo[buffer].modified, true)
  MiniTest.expect.equality(nvim.fn.readfile(path), { "after saved externally" })
  MiniTest.expect.equality(reported_paths(session), { path })
end

T["sidebar"]["a queued status-only duplicate cannot hide or repeat a multi-file edit"] = function()
  local first, clean = loaded_file()
  local second, dirty = loaded_file()
  local chat, session = new_chat(), fake_session("duplicate", "mock")
  assert(chat:attach(session))
  nvim.api.nvim_buf_set_lines(dirty, 0, -1, false, { "mine" })
  assert(nvim.fn.writefile({ "external edit" }, first) == 0)
  tool(session, "both", {
    kind = "edit",
    status = "completed",
    content = {
      { type = "diff", path = first, oldText = "before", newText = "external edit" },
      { type = "diff", path = second, oldText = "before", newText = "other" },
    },
  })
  tool(session, "both", { sessionUpdate = "tool_call_update", status = "completed" })
  assert(
    nvim.wait(1000, function()
      return lines(clean)[1] == "external edit"
    end, 5),
    "the first finish lost its paths"
  )
  local _, warnings = table.concat(lines(chat:buffer()), "\n"):gsub("unsaved changes", "")
  MiniTest.expect.equality(warnings, 1)
  MiniTest.expect.equality(lines(dirty), { "mine" })
  MiniTest.expect.equality(reported_paths(session), { first, second })
end

T["sidebar"]["replay lists edits without touching buffers, then the next live edit refreshes"] = function()
  local path, buffer = loaded_file()
  local other, dirty = loaded_file()
  local chat, session = new_chat(), fake_session("history", "mock")
  session.state.source, session.state.status = "loaded", "starting"
  assert(chat:attach(session))
  nvim.api.nvim_buf_set_lines(dirty, 0, -1, false, { "mine" })
  assert(nvim.fn.writefile({ "later disk change" }, path) == 0)
  local fields = {
    kind = "edit",
    status = "completed",
    content = { { type = "diff", path = path, oldText = "older", newText = "old" } },
  }
  tool(session, "history", fields)
  tool(session, "other", { kind = "edit", status = "completed", rawInput = { path = other, line = 1 } })
  session.state.status = "ready"
  session:emit({ type = "state_changed", session_id = session.state.id, data = { status = "ready" } })
  assert(nvim.wait(1000, function()
    return not chat.views.history.replay_active
  end, 5))
  MiniTest.expect.equality(reported_paths(session), { path, other })
  MiniTest.expect.equality(lines(buffer), { "before" })
  MiniTest.expect.equality(lines(dirty), { "mine" })
  MiniTest.expect.equality(table.concat(lines(chat:buffer()), "\n"):find("unsaved changes", 1, true), nil)
  tool(session, "live", fields)
  assert(
    nvim.wait(1000, function()
      return lines(buffer)[1] == "later disk change"
    end, 5),
    "live edit after replay did not check the file"
  )
end

T["sidebar"]["disposal before a queued completion leaves the file alone"] = function()
  local path, buffer = loaded_file()
  local chat, session = new_chat(), fake_session("disposed", "mock")
  assert(chat:attach(session))
  assert(nvim.fn.writefile({ "later disk change" }, path) == 0)
  tool(session, "late", { kind = "edit", status = "completed", rawInput = { path = path, line = 1 } })
  chat:dispose()
  local drained = false
  nvim.schedule(function()
    drained = true
  end)
  assert(nvim.wait(1000, function()
    return drained
  end, 5))
  MiniTest.expect.equality(lines(buffer), { "before" })
end

T["sidebar"]["overview and active winbar follow the phone status table"] = function()
  local chat = new_chat()
  local session = fake_session("overview", "mock")
  assert(chat:attach(session))
  assert(chat:session_overview())
  local buf = nvim.api.nvim_get_current_buf()
  local groups = { red = "Error", yellow = "Warning", blue = "Active", green = "Ready" }
  local cases = nvim.json.decode(table.concat(nvim.fn.readfile("tests/fixtures/session_status.json")))
  for _, case in ipairs(cases) do
    local state = session.state
    state.status, state.unread_turn_id = case.status, case.unread_turn_id
    state.session_failure = case.failure
      and { title = case.label, severity = case.failure == "warning" and "warning" or "error" }
    if case.colour == "absent" then
      assert(not SessionOverview.refresh(chat))
      assert(not SessionOverview.is_open(chat))
    else
      local group = "LouiselmStatus" .. groups[case.colour]
      local bar = require("louiselm.ui.chat.status").session_winbar(state)
      assert(bar:find(group .. "#" .. case.label, 1, true), bar)
      assert(SessionOverview.refresh(chat))
      MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(buf, 1, 2, false), { "STATUS:  " .. case.label })
      local marks = nvim.api.nvim_buf_get_extmarks(buf, -1, { 1, 0 }, { 1, -1 }, { details = true })
      MiniTest.expect.equality(#marks, 1)
      MiniTest.expect.equality(marks[1][4].hl_group, group)
    end
  end
end

T["sidebar"]["completed Codex multi-file diffs populate and refresh the overview"] = function()
  -- Captured ordering/shape: proxy/sessions/01a0a0b7-147e-75e1-a37e-f3bf254b9764/log.jsonl:484-485
  -- under ~/.local/state/acp-llm-adapter/: two diffs, then a status-only completion.
  -- Paths and text are replaced; no rawInput was present in the captured call.
  local chat = new_chat()
  local session = fake_session("codex-edits", "codex", "/workspace")
  assert(chat:attach(session))
  assert(chat:session_overview())
  local buf = nvim.api.nvim_get_current_buf()
  local function text()
    return table.concat(nvim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  MiniTest.expect.equality(text():find("(no edits reported yet)", 1, true) ~= nil, true)
  local started = {
    toolCallId = "edit-1",
    kind = "edit",
    status = "in_progress",
    content = {
      { type = "diff", path = "/workspace/existing.lua", oldText = "same\nold\n", newText = "same\nnew\nextra\n" },
      { type = "diff", path = "/workspace/new.lua", oldText = nvim.NIL, newText = "created\n" },
    },
  }
  session:emit({ type = "tool_call_started", session_id = "codex-edits", data = started })
  SessionOverview.refresh(chat)
  MiniTest.expect.equality(text():find("(no edits reported yet)", 1, true) ~= nil, true)
  session:emit({
    type = "tool_call_finished",
    session_id = "codex-edits",
    data = { toolCallId = "edit-1", status = "completed" },
  })
  MiniTest.expect.equality(
    nvim.wait(200, function()
      return text():find("2 reported by Agent (+3 -1)", 1, true) ~= nil
    end),
    true
  )
  MiniTest.expect.equality(text():find("existing.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(text():find("new.lua", 1, true) ~= nil, true)
  assert(SessionOverview.close(chat))
  assert(chat:session_overview())
  buf = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(text():find("2 reported by Agent (+3 -1)", 1, true) ~= nil, true)
  -- Failed calls, malformed blocks and unchanged text must not create file entries.
  for index, block in ipairs({
    { type = "diff", path = "/workspace/failed.lua", oldText = "old\n", newText = "new\n" },
    { type = "diff", path = "/workspace/bad.lua", oldText = 42, newText = "new\n" },
    { type = "diff", path = "/workspace/same.lua", oldText = "same\n", newText = "same\n" },
  }) do
    session:emit({
      type = "tool_call_finished",
      session_id = "codex-edits",
      data = { toolCallId = "ignored-" .. index, status = index == 1 and "failed" or "completed", content = { block } },
    })
  end
  SessionOverview.refresh(chat)
  MiniTest.expect.equality(text():find("2 reported by Agent (+3 -1)", 1, true) ~= nil, true)
  chat:dispose()
end

T["sidebar"]["opens one left sidebar for the invoking Session and reuses it"] = function()
  local chat = new_chat()

  -- Create 5 sessions with distinct edits
  local sessions = {}
  for i = 1, 5 do
    local s = fake_session("session-" .. i, "agent-" .. i)
    s.edits = {
      {
        rawInput = {
          path = "/tmp/task_" .. i .. ".txt",
          diff = string.format("@@ -%d,5 +%d,8 @@\n context\n+edit%d\n context", i * 10, i * 10, i),
        },
      },
    }
    assert(chat:attach(s))
    sessions[i] = s
  end

  local tabpage = nvim.api.nvim_get_current_tabpage()
  local chat_win = nvim.api.nvim_get_current_win()
  local chat_buf = nvim.api.nvim_get_current_buf()
  local tab_count = #nvim.api.nvim_list_tabpages()
  local window_count = #nvim.api.nvim_tabpage_list_wins(tabpage)
  local opened, open_error = SessionOverview.open(chat)
  MiniTest.expect.equality(open_error, nil)
  MiniTest.expect.equality(opened, true)
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)

  MiniTest.expect.equality(nvim.api.nvim_get_current_tabpage(), tabpage)
  MiniTest.expect.equality(#nvim.api.nvim_list_tabpages(), tab_count)
  local wins = nvim.api.nvim_tabpage_list_wins(tabpage)
  MiniTest.expect.equality(#wins, window_count + 1)
  local sidebar_win = nvim.api.nvim_get_current_win()
  local sidebar_buf = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(nvim.api.nvim_win_get_position(sidebar_win)[2], 0)
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(chat_win), chat_buf)

  local function text()
    return table.concat(nvim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
  end
  MiniTest.expect.equality(text():find("SESSION: session-5", 1, true) ~= nil, true)
  MiniTest.expect.equality(text():find("task_5.txt", 1, true) ~= nil, true)
  MiniTest.expect.equality(text():find("task_1.txt", 1, true), nil)
  assert(chat:session_overview())
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), sidebar_win)
  MiniTest.expect.equality(#nvim.api.nvim_tabpage_list_wins(tabpage), window_count + 1)

  nvim.api.nvim_set_current_win(chat_win)
  assert(chat:switch("session-1"))
  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(sidebar_buf), false)
  assert(chat:session_overview())
  sidebar_buf = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(#nvim.api.nvim_tabpage_list_wins(tabpage), window_count + 1)
  MiniTest.expect.equality(text():find("task_1.txt", 1, true) ~= nil, true)
  MiniTest.expect.equality(text():find("task_5.txt", 1, true), nil)

  -- Close overview
  assert(SessionOverview.close(chat))
  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
  chat:dispose()
end

T["sidebar"]["chat:session_overview opens and refreshes live on events"] = function()
  local chat = new_chat()
  local s1 = fake_session("s1", "claude")
  local s2 = fake_session("s2", "codex")
  assert(chat:attach(s1))
  assert(chat:attach(s2))
  assert(chat:switch("s1"))

  assert(chat:session_overview())
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)

  local wins = nvim.api.nvim_tabpage_list_wins(0)
  MiniTest.expect.equality(#wins, 2)

  -- Initial state: no files modified
  local buf1 = nvim.api.nvim_win_get_buf(wins[1])
  local text1 = table.concat(nvim.api.nvim_buf_get_lines(buf1, 0, -1, false), "\n")
  MiniTest.expect.equality(text1:find("%(no edits reported yet%)") ~= nil, true)

  -- Emit tool call finished modifying a file on s1
  s1.edits = {
    {
      rawInput = {
        path = "lua/app.lua",
        start_line = 10,
        end_line = 25,
      },
    },
  }
  s1:emit({
    type = "tool_call_finished",
    session_id = "s1",
    data = { status = "completed" },
  })

  nvim.wait(50)

  text1 = table.concat(nvim.api.nvim_buf_get_lines(buf1, 0, -1, false), "\n")
  MiniTest.expect.equality(text1:find("app%.lua") ~= nil, true)
  MiniTest.expect.equality(text1:find("L10%-25") ~= nil, true)

  chat:dispose()
  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
end

T["sidebar"]["jump keymap reuses a numbered file window below the sidebar with chat on the right"] = function()
  local tmp_file = nvim.fn.tempname() .. ".lua"
  local content = {}
  for i = 1, 50 do
    content[#content + 1] = "line " .. i
  end
  nvim.fn.writefile(content, tmp_file)

  local chat = new_chat()
  local s1 = fake_session("s1", "claude")
  s1.edits = {
    {
      rawInput = {
        path = tmp_file,
        start_line = 35,
        end_line = 40,
      },
    },
  }
  assert(chat:attach(s1))
  local chat_win = nvim.api.nvim_get_current_win()
  local chat_buf = nvim.api.nvim_get_current_buf()
  assert(chat:session_overview())
  local sidebar_win = nvim.api.nvim_get_current_win()

  local buf = nvim.api.nvim_get_current_buf()
  local lines = nvim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local target_row = nil
  for row, line in ipairs(lines) do
    if line:find("L35%-40") ~= nil then
      target_row = row
      break
    end
  end
  assert(target_row ~= nil)

  nvim.api.nvim_win_set_cursor(0, { target_row, 0 })

  -- Trigger <CR> keymap
  local map = nil
  for _, m in ipairs(nvim.api.nvim_buf_get_keymap(buf, "n")) do
    if m.lhs == "<CR>" then
      map = m.callback
      break
    end
  end
  assert(type(map) == "function")
  map()

  local current_buf = nvim.api.nvim_get_current_buf()
  local current_path = nvim.fs.normalize(nvim.api.nvim_buf_get_name(current_buf))
  local expected_path = nvim.fs.normalize(tmp_file)
  MiniTest.expect.equality(current_path, expected_path)
  local cursor = nvim.api.nvim_win_get_cursor(0)
  MiniTest.expect.equality(cursor[1], 35)
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(chat_win), chat_buf)
  local file_win = nvim.api.nvim_get_current_win()
  MiniTest.expect.equality(nvim.fn.winlayout(), {
    "row",
    { { "col", { { "leaf", sidebar_win }, { "leaf", file_win } } }, { "leaf", chat_win } },
  })
  MiniTest.expect.equality(nvim.wo[file_win].number, true)
  MiniTest.expect.equality(nvim.wo[file_win].winbar, nvim.go.winbar)
  MiniTest.expect.equality(nvim.wo[sidebar_win].number, false)

  -- A second edition reuses the same file window and updates its cursor.
  s1.edits[1].rawInput.start_line = 12
  assert(SessionOverview.refresh(chat))
  nvim.api.nvim_set_current_win(sidebar_win)
  nvim.api.nvim_win_set_cursor(sidebar_win, { target_row, 0 })
  map()
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), file_win)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(file_win)[1], 12)
  MiniTest.expect.equality(#nvim.api.nvim_tabpage_list_wins(0), 3)

  -- Closing the file split does not leave a stale navigation destination.
  nvim.api.nvim_win_close(file_win, true)
  nvim.api.nvim_set_current_win(sidebar_win)
  map()
  file_win = nvim.api.nvim_get_current_win()
  MiniTest.expect.equality(nvim.fn.winlayout(), {
    "row",
    { { "col", { { "leaf", sidebar_win }, { "leaf", file_win } } }, { "leaf", chat_win } },
  })
  MiniTest.expect.equality(nvim.wo[file_win].number, true)

  SessionOverview.close(chat)
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(file_win), current_buf)
  nvim.api.nvim_win_close(file_win, true)
  chat:dispose()
  if nvim.api.nvim_buf_is_valid(current_buf) then
    nvim.api.nvim_buf_delete(current_buf, { force = true })
  end
  nvim.fn.delete(tmp_file)
end

T["sidebar"]["opens literal names in both new and reused file windows"] = function()
  local root, cwd = nvim.fn.tempname(), nvim.fn.getcwd()
  local chat = new_chat()
  local buffers = {}
  MiniTest.finally(function()
    chat:dispose()
    nvim.api.nvim_set_current_dir(cwd)
    for _, buffer in ipairs(buffers) do
      if nvim.api.nvim_buf_is_valid(buffer) then
        nvim.api.nvim_buf_delete(buffer, { force = true })
      end
    end
    nvim.fn.delete(root, "rf")
  end)
  assert(nvim.fn.mkdir(root) == 1)
  nvim.api.nvim_set_current_dir(root)
  local session = fake_session("overview-paths", "mock", root)
  session.edits = {}
  local names = { "first file.txt", "notes`touch marker`.md", "$HOME #%.txt" }
  for _, name in ipairs(names) do
    local path = nvim.fs.joinpath(root, name)
    assert(nvim.fn.writefile({ name }, path) == 0)
    table.insert(session.edits, { rawInput = { path = path, start_line = 1 } })
  end
  assert(chat:attach(session))
  assert(chat:session_overview())
  local sidebar = nvim.api.nvim_get_current_win()
  for _, name in ipairs(names) do
    nvim.api.nvim_set_current_win(sidebar)
    assert(nvim.fn.search("\\V" .. name, "w") > 0)
    nvim.api.nvim_feedkeys(nvim.keycode("<CR>"), "mx", false)
    table.insert(buffers, nvim.api.nvim_get_current_buf())
    MiniTest.expect.equality(nvim.fn.filereadable("marker"), 0)
    MiniTest.expect.equality(nvim.api.nvim_buf_get_name(0), nvim.fs.joinpath(root, name))
    MiniTest.expect.equality(nvim.api.nvim_get_current_line(), name)
  end
end

T["sidebar"]["file navigation preserves unrelated edits and a repurposed destination"] = function()
  local tmp_file = nvim.fn.tempname() .. ".lua"
  nvim.fn.writefile({ "return true" }, tmp_file)
  local chat = new_chat()
  local session = fake_session("file-windows", "codex")
  session.edits = { { rawInput = { path = tmp_file, start_line = 1 } } }
  assert(chat:attach(session))
  local chat_win = nvim.api.nvim_get_current_win()
  local unrelated = nvim.api.nvim_create_buf(true, false)
  nvim.api.nvim_buf_set_lines(unrelated, 0, -1, false, { "unsaved work" })
  local unrelated_win = nvim.api.nvim_open_win(unrelated, true, { split = "right", win = chat_win })
  nvim.api.nvim_set_current_win(chat_win)
  assert(chat:session_overview())
  local sidebar_win = nvim.api.nvim_get_current_win()
  local sidebar_buf = nvim.api.nvim_get_current_buf()
  for row, line in ipairs(nvim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
    if line:find("▾", 1, true) ~= nil then
      nvim.api.nvim_win_set_cursor(sidebar_win, { row, 0 })
      break
    end
  end
  local jump
  for _, map in ipairs(nvim.api.nvim_buf_get_keymap(sidebar_buf, "n")) do
    if map.lhs == "<CR>" then
      jump = map.callback
      break
    end
  end
  assert(type(jump) == "function")
  jump()
  local file_win = nvim.api.nvim_get_current_win()
  local file_buf = nvim.api.nvim_get_current_buf()
  MiniTest.expect.equality(nvim.fs.normalize(nvim.api.nvim_buf_get_name(file_buf)), nvim.fs.normalize(tmp_file))
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(unrelated_win), unrelated)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(unrelated, 0, -1, false), { "unsaved work" })
  MiniTest.expect.equality(nvim.bo[unrelated].modified, true)

  local inspector = nvim.api.nvim_create_buf(false, true)
  nvim.api.nvim_win_set_buf(file_win, inspector)
  nvim.api.nvim_set_current_win(sidebar_win)
  jump()
  local replacement_win = nvim.api.nvim_get_current_win()
  MiniTest.expect.equality(replacement_win ~= file_win, true)
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(file_win), inspector)
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(replacement_win), file_buf)
  MiniTest.expect.equality(nvim.api.nvim_win_get_position(replacement_win)[2], 0)
  MiniTest.expect.equality(nvim.wo[replacement_win].number, true)

  SessionOverview.close(chat)
  for _, win in ipairs({ unrelated_win, file_win, replacement_win }) do
    nvim.api.nvim_win_close(win, true)
  end
  for _, buf in ipairs({ unrelated, inspector, file_buf }) do
    nvim.api.nvim_buf_delete(buf, { force = true })
  end
  chat:dispose()
  nvim.fn.delete(tmp_file)
end

T["sidebar"]["q keymap closes overview"] = function()
  local chat = new_chat()
  local s1 = fake_session("s1", "claude")
  assert(chat:attach(s1))
  assert(chat:session_overview())
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)

  local buf = nvim.api.nvim_get_current_buf()
  local close_map = nil
  for _, m in ipairs(nvim.api.nvim_buf_get_keymap(buf, "n")) do
    if m.lhs == "q" then
      close_map = m.callback
      break
    end
  end
  assert(type(close_map) == "function")
  close_map()

  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
  chat:dispose()
end

T["sidebar"]["uses the focused chat buffer even when another Session was last switched"] = function()
  local chat = new_chat()
  assert(chat:attach(fake_session("focused", "codex")))
  local first_window = nvim.api.nvim_get_current_win()
  nvim.cmd("vsplit")
  local second_window = nvim.api.nvim_get_current_win()
  assert(chat:attach(fake_session("last-switched", "codex")))
  nvim.api.nvim_set_current_win(first_window)
  assert(chat:session_overview())
  local sidebar_buf = nvim.api.nvim_get_current_buf()
  local function text()
    return table.concat(nvim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
  end
  MiniTest.expect.equality(text():find("SESSION: focused", 1, true) ~= nil, true)
  assert(chat:session_overview())
  assert(SessionOverview.refresh(chat))
  MiniTest.expect.equality(text():find("SESSION: focused", 1, true) ~= nil, true)
  SessionOverview.close(chat)
  nvim.api.nvim_win_close(second_window, true)
end

T["sidebar"]["switching from the sidebar closes it before selecting the destination window"] = function()
  local chat = new_chat()
  local first = fake_session("first", "codex")
  assert(chat:attach(first))
  assert(chat:attach(fake_session("second", "codex")))
  assert(chat:switch("first"))
  local host = nvim.api.nvim_get_current_win()
  assert(chat:session_overview())
  local sidebar = nvim.api.nvim_get_current_win()
  first:emit({ type = "turn_done", session_id = "first" })

  assert(chat:switch("second"))
  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
  MiniTest.expect.equality(nvim.api.nvim_win_is_valid(sidebar), false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), host)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), chat:buffer("second"))
  nvim.wait(20)
  MiniTest.expect.equality(chat.overview, nil)
  assert(chat:switch("first"))
  MiniTest.expect.equality(chat.overview, nil)
end

T["sidebar"]["another visible chat closes the sidebar but own chat and file focus preserve it"] = function()
  local chat = new_chat()
  assert(chat:attach(fake_session("first", "codex")))
  local first_window = nvim.api.nvim_get_current_win()
  nvim.cmd("vsplit")
  local second_window = nvim.api.nvim_get_current_win()
  assert(chat:attach(fake_session("second", "codex")))
  nvim.api.nvim_set_current_win(first_window)
  assert(chat:session_overview())
  nvim.api.nvim_set_current_win(first_window)
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)

  local file = nvim.api.nvim_create_buf(true, false)
  local file_window = nvim.api.nvim_open_win(file, true, { split = "right", win = first_window })
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)
  nvim.api.nvim_set_current_win(first_window)
  nvim.api.nvim_win_close(file_window, true)
  nvim.api.nvim_buf_delete(file, { force = true })

  nvim.api.nvim_set_current_win(second_window)
  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), second_window)
  nvim.api.nvim_win_close(second_window, true)
end

T["sidebar"]["manual window close releases observers and queued events cannot revive it"] = function()
  local chat = new_chat()
  local session = fake_session("cleanup", "codex")
  assert(chat:attach(session))
  assert(chat:session_overview())
  local window = nvim.api.nvim_get_current_win()
  local buffer = nvim.api.nvim_get_current_buf()
  local group = chat.overview.augroup
  session:emit({ type = "state_changed", session_id = "cleanup", data = {} })
  nvim.api.nvim_win_close(window, true)
  MiniTest.expect.equality(
    nvim.wait(200, function()
      return chat.overview == nil
    end),
    true
  )
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
  MiniTest.expect.equality(nvim.fn.exists("#LouiselmOverview" .. buffer), 0)
  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
  assert(chat:session_overview())
  MiniTest.expect.equality(chat.overview.augroup ~= group, true)
  session:emit({ type = "state_changed", session_id = "cleanup", data = {} })
  chat:dispose()
  nvim.wait(20)
  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
end

T["sidebar"]["fast events refresh only after scheduling and keep other Sessions out"] = function()
  local chat = new_chat()
  local session = fake_session("fast", "codex")
  assert(chat:attach(session))
  assert(chat:attach(fake_session("background", "codex")))
  assert(chat:switch("fast"))
  assert(chat:session_overview())
  local buffer = nvim.api.nvim_get_current_buf()
  local function text()
    return table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
  end
  local timer = assert(nvim.uv.new_timer())
  local event_error
  timer:start(0, 0, function()
    timer:close()
    session.state.status = "prompting"
    local ok, err = pcall(session.emit, session, { type = "state_changed", session_id = "fast", data = {} })
    if not ok then
      event_error = err
    end
  end)
  MiniTest.expect.equality(
    nvim.wait(200, function()
      return event_error ~= nil or text():find("STATUS:  Model responding", 1, true) ~= nil
    end),
    true
  )
  MiniTest.expect.equality(event_error, nil)
  MiniTest.expect.equality(text():find("SESSION: background", 1, true), nil)
end

T["sidebar"]["disposing one chat leaves another chat sidebar open"] = function()
  local first = new_chat()
  assert(first:attach(fake_session("owner-a", "codex")))
  local host = nvim.api.nvim_get_current_win()
  assert(first:session_overview())
  nvim.api.nvim_set_current_win(host)
  local second = new_chat()
  assert(second:attach(fake_session("owner-b", "codex")))
  assert(second:session_overview())
  first:dispose()
  MiniTest.expect.equality(SessionOverview.is_open(second), true)
end

T["sidebar"]["missing and disposed subjects never fall back to another Session"] = function()
  local chat = new_chat()
  MiniTest.expect.equality({ chat:session_overview() }, { false, "no chat session is attached" })
  local subject = fake_session("retired", "codex")
  assert(chat:attach(subject))
  assert(chat:attach(fake_session("survivor", "codex")))
  assert(chat:switch("retired"))
  assert(chat:session_overview())
  subject:dispose()
  MiniTest.expect.equality(SessionOverview.refresh(chat), false)
  MiniTest.expect.equality(SessionOverview.is_open(chat), false)
  MiniTest.expect.equality({ chat:session_overview() }, { false, "session is disposed" })
  chat:dispose()
  MiniTest.expect.equality({ chat:session_overview() }, { false, "chat UI is disposed" })
end

T["sidebar"]["diff preview preserves the sidebar and chat"] = function()
  local chat = new_chat()
  local session = fake_session("preview", "codex")
  session.edits = { { rawInput = { path = "/tmp/overview-preview.lua", diff = "@@ -1 +1 @@\n-old\n+new" } } }
  assert(chat:attach(session))
  local host = nvim.api.nvim_get_current_win()
  local chat_buf = nvim.api.nvim_get_current_buf()
  assert(chat:session_overview())
  local buffer = nvim.api.nvim_get_current_buf()
  for row, line in ipairs(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
    if line:find("▾", 1, true) ~= nil then
      nvim.api.nvim_win_set_cursor(0, { row, 0 })
      break
    end
  end
  for _, map in ipairs(nvim.api.nvim_buf_get_keymap(buffer, "n")) do
    if map.lhs == "d" then
      map.callback()
      break
    end
  end
  MiniTest.expect.equality(nvim.api.nvim_win_get_config(0).relative, "editor")
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(host), chat_buf)
  local preview_buffer = nvim.api.nvim_get_current_buf()
  chat:dispose()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(preview_buffer), false)
end

T["sidebar"]["each historical hunk previews its own recorded change"] = function()
  -- Observed in proxy/sessions/01a0ad78-35bc-77a1-b528-8d9d8e1538b9/log.jsonl
  -- under ~/.local/state/acp-llm-adapter/:931-932 and 1610-1611:
  -- in-progress diff blocks followed by status-only completion, repeated for one file.
  -- Text/path are synthetic; multiple hunks and overlapping editions reproduce the UI defect.
  local chat = new_chat()
  local session = fake_session("history", "codex")
  local path = nvim.fn.tempname()
  MiniTest.finally(function()
    nvim.fn.delete(path)
  end)
  -- The disk has since changed again; historical previews must not depend on these bytes.
  nvim.fn.writefile({ "current disk content" }, path)
  assert(chat:attach(session))
  local host = nvim.api.nvim_get_current_win()
  local chat_buffer = nvim.api.nvim_get_current_buf()
  assert(chat:session_overview())
  local sidebar = chat.overview.window
  local buffer = chat.overview.buffer
  local original = "top\none\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nbottom\n"
  local first = original:gsub("top", "first top"):gsub("bottom", "first bottom")
  local second = first:gsub("first top", "second top")
  for index, change in ipairs({ { original, first }, { first, second } }) do
    session:emit({
      type = "tool_call_started",
      session_id = "history",
      data = {
        toolCallId = "edit-" .. index,
        kind = "edit",
        status = "in_progress",
        content = { { type = "diff", path = path, oldText = change[1], newText = change[2] } },
      },
    })
    session:emit({
      type = "tool_call_finished",
      session_id = "history",
      data = { toolCallId = "edit-" .. index, status = "completed" },
    })
  end
  assert(SessionOverview.refresh(chat))
  local open_diff
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(buffer, "n")) do
    if mapping.lhs == "d" then
      open_diff = mapping.callback
    end
  end
  assert(open_diff)
  local function preview_at(row)
    nvim.api.nvim_set_current_win(sidebar)
    nvim.api.nvim_win_set_cursor(sidebar, { row, 0 })
    open_diff()
    local preview = nvim.api.nvim_get_current_buf()
    MiniTest.expect.equality(nvim.api.nvim_win_get_config(0).relative, "editor")
    return table.concat(nvim.api.nvim_buf_get_lines(preview, 6, -1, false), "\n")
  end
  local previews = {}
  local header
  for row, line in ipairs(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
    if line:find("•", 1, true) then
      previews[#previews + 1] = preview_at(row)
    elseif line:find("▾", 1, true) then
      header = row
    end
  end
  local latest = "@@ -1,4 +1,4 @@\n-first top\n+second top\n one\n two\n three"
  local expected = {
    "@@ -1,4 +1,4 @@\n-top\n+first top\n one\n two\n three",
    "@@ -7,4 +7,4 @@\n six\n seven\n eight\n-bottom\n+first bottom",
    latest,
  }
  table.sort(previews)
  table.sort(expected)
  MiniTest.expect.equality(previews, expected)
  -- A file header retains the latest whole patch, rather than an arbitrary edition.
  MiniTest.expect.equality(preview_at(assert(header)), latest)
  MiniTest.expect.equality(nvim.fn.readfile(path), { "current disk content" })
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)
  MiniTest.expect.equality(nvim.api.nvim_win_get_buf(host), chat_buffer)
end

T["sidebar"]["historical preview has close controls and no apply action"] = function()
  local chat = new_chat()
  local session = fake_session("read-only", "codex")
  session.edits = { { path = nvim.fn.tempname(), diff = "@@ -0,0 +1 @@\n+recorded\n" } }
  assert(chat:attach(session))
  assert(chat:session_overview())
  local sidebar = chat.overview.window
  local buffer = chat.overview.buffer
  for row, line in ipairs(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
    if line:find("•", 1, true) then
      nvim.api.nvim_win_set_cursor(sidebar, { row, 0 })
      break
    end
  end
  nvim.api.nvim_feedkeys("d", "mx", false)
  local preview = nvim.api.nvim_get_current_buf()
  local mappings = {}
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(preview, "n")) do
    mappings[mapping.lhs] = mapping.desc
  end
  MiniTest.expect.equality(mappings.a, nil)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(preview, 2, 3, false), {
    "Recorded Session edit:  d/q = close",
  })
  nvim.api.nvim_feedkeys("q", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(preview), false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), sidebar)
  MiniTest.expect.equality(SessionOverview.is_open(chat), true)
end

T["extract_file_edit"]["extracts line range for text replacement"] = function()
  local tmp_file = nvim.fn.tempname() .. ".lua"
  local content = { "line 1", "line 2", "target to replace", "line 4", "line 5" }
  nvim.fn.writefile(content, tmp_file)

  local raw = {
    title = "Replace target line",
    rawInput = {
      path = tmp_file,
      old_str = "target to replace",
      new_str = "new line A\nnew line B",
    },
  }
  local edit = SessionOverview.extract_file_edit(raw)
  MiniTest.expect.equality(edit ~= nil, true)
  assert(edit ~= nil)
  MiniTest.expect.equality(edit.hunks[1].start_line, 3)
  MiniTest.expect.equality(edit.hunks[1].end_line, 4)
  MiniTest.expect.equality(edit.total_added, 2)
  MiniTest.expect.equality(edit.total_deleted, 1)
  MiniTest.expect.equality(edit.hunks[1].diff, edit.diff)

  nvim.fn.delete(tmp_file)
end

return T
