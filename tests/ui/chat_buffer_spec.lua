local MiniTest = require("mini.test")
local Buffer = require("louiselm.ui.chat.buffer")

---@diagnostic disable-next-line: undefined-global -- Neovim injects its runtime API.
local nvim = vim

local T = MiniTest.new_set()

local function buffer_lines(buffer)
  return nvim.api.nvim_buf_get_lines(buffer, 0, -1, false)
end

local function new_buffer(options)
  local state = { id = "buffer-test", agent = "claude", status = "ready", config_options = {} }
  local owner = Buffer.new(
    state,
    nvim.tbl_extend("keep", options or {}, {
      markdown_highlighting = false,
      on_prompt_edit = function() end,
      prompt_prefix = function()
        return ""
      end,
      on_enter = function() end,
      submit = function() end,
    })
  )
  MiniTest.finally(function()
    owner:dispose()
  end)
  owner:show(nvim.api.nvim_get_current_win(), false)
  return owner
end

T["line breaks at the end of a message never widen the gap before the next block"] =
  MiniTest.new_set({ parametrize = { { false }, { true } } })
T["line breaks at the end of a message never widen the gap before the next block"]["live and in replay"] = function(
  replay
)
  local owner = new_buffer()
  local function render(type, data)
    owner:render({ type = type, session_id = "buffer-test", data = data }, replay)
  end
  local first = nvim.api.nvim_buf_line_count(owner.buffer)
  render("chunk", { text = "\none" })
  render("chunk", { text = "\n" })
  render("chunk", { text = "\n" })
  render("chunk", { text = "two\n\n" })
  render("tool_call_started", { toolCallId = "a", title = "First", status = "completed" })
  render("chunk", { text = "three" })
  render("chunk", { text = "\n\n" })
  render("thought_chunk", { text = "plan" })
  render("chunk", { text = "four\n\n\n" })
  local rows = {}
  for index, line in ipairs(buffer_lines(owner.buffer)) do
    if index >= first then
      rows[#rows + 1] = line:find("First", 1, true) and "<tool>" or line
    end
  end
  MiniTest.expect.equality(rows, {
    "",
    "one",
    "",
    "two",
    "",
    "<tool>",
    "",
    "three",
    "",
    "[thinking]",
    "plan",
    "",
    "four",
    "",
    "> ",
  })
end

T["tool labels use the latest known status during replay"] = function()
  local facts =
    nvim.json.decode(table.concat(nvim.fn.readfile("android/app/src/test/resources/phone-session-facts.json"), "\n"))
  local owner = new_buffer()
  for status, label in pairs(facts.tools) do
    owner:render({
      type = "tool_call_started",
      session_id = "buffer-test",
      data = { toolCallId = status, status = status ~= "unknown" and status or nil },
    }, true)
    owner:render(
      { type = "tool_call_finished", session_id = "buffer-test", data = { toolCallId = status, title = "Updated" } },
      true
    )
    MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(owner.buffer), "Updated  " .. label), true)
  end
end

T["nested calls retain their own names, stable icon slot and readable state across undo"] = function()
  local owner = new_buffer({ markdown_highlighting = true })
  owner:append({ "before", "" })
  local function render(data)
    owner:render({
      type = data.status == "completed" and "tool_call_finished" or "tool_call_started",
      session_id = "buffer-test",
      data = data,
    })
  end
  render({
    toolCallId = "parent",
    title = "Agent",
    status = "in_progress",
    _meta = { claudeCode = { toolName = "Agent" } },
  })
  render({
    toolCallId = "child",
    title = "git\nstatus",
    status = "pending",
    _meta = { claudeCode = { toolName = "Bash", parentToolUseId = "parent" } },
  })
  local function check(label)
    local rows = buffer_lines(owner.buffer)
    local title = "Bash: git status"
    local expected = label == "Completed" and label .. " " .. title or title .. "  " .. label
    MiniTest.expect.equality(rows[9], "    " .. expected)
    local marks = nvim.api.nvim_buf_get_extmarks(owner.buffer, -1, { 8, 0 }, { 8, -1 }, { details = true })
    local width = 0
    for _, mark in ipairs(marks) do
      if mark[4].virt_text then
        MiniTest.expect.equality(mark[3], 4)
        width = width + nvim.fn.strdisplaywidth(mark[4].virt_text[1][1])
      elseif mark[4].conceal then
        MiniTest.expect.equality({ mark[3], mark[4].end_col }, { 4, 4 + #"Completed" })
        width = width + nvim.fn.strdisplaywidth(mark[4].conceal .. " ")
      end
    end
    MiniTest.expect.equality(width, 2)
  end
  check("Pending")
  render({ toolCallId = "child", status = "in_progress" })
  check("Running")
  render({ toolCallId = "child", status = "completed" })
  check("Completed")
  MiniTest.expect.equality(buffer_lines(owner.buffer)[8], "    Agent  Running")
  nvim.cmd("let &undolevels = &undolevels")
  nvim.api.nvim_buf_set_lines(owner.buffer, 5, 6, false, {})
  owner:reconcile()
  nvim.cmd("undo")
  owner:reconcile()
  check("Completed")
  nvim.api.nvim_win_set_cursor(0, { 9, 4 })
  MiniTest.expect.equality(owner:tool_at_cursor(), "child")
end

T["a compact success uses exactly the icon and gap at the wrap boundary"] = function()
  local owner = new_buffer({ markdown_highlighting = true })
  local columns = nvim.o.columns
  MiniTest.finally(function()
    nvim.o.columns = columns
  end)
  nvim.o.columns = 44
  nvim.wo[owner.window][0].wrap = true
  local title = ("x"):rep(38)
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "id", title = title, status = "completed" },
  })
  local function height()
    return nvim.api.nvim_win_text_height(owner.window, { start_row = 5, end_row = 5 }).all
  end
  MiniTest.expect.equality(height(), 1)
  nvim.wo[owner.window][0].conceallevel = 0
  owner:show(owner.window, false)
  MiniTest.expect.equality(nvim.wo[owner.window].conceallevel, 0)
  MiniTest.expect.equality(height(), 2)
  MiniTest.expect.equality(buffer_lines(owner.buffer)[6], "    Completed " .. title)
end

T["nonzero exit stays visible even when the group has already folded"] =
  MiniTest.new_set({ parametrize = { { true }, { false } } })
T["nonzero exit stays visible even when the group has already folded"]["on completion"] = function(late)
  local owner = new_buffer({ markdown_highlighting = true })
  local function complete(i, code)
    owner:render({
      type = "tool_call_finished",
      session_id = "buffer-test",
      data = { toolCallId = tostring(i), status = "completed", title = "check" },
      tool_result = { outcome = "completed", reason = "exit", exit_code = code, executed = true },
    })
  end
  complete(1, 0)
  complete(2, late and 0 or 7)
  complete(3, 0)
  owner:finish_turn()
  if late then
    MiniTest.expect.equality(nvim.fn.foldclosed(7), 6)
    complete(2, 7)
    owner:show(owner.window, false)
  end
  MiniTest.expect.equality(nvim.fn.foldclosed(7), -1)
  MiniTest.expect.equality(buffer_lines(owner.buffer)[7], "    check  Completed · Exit 7")
end

T["Markdown source"] = MiniTest.new_set({ parametrize = { { true }, { false } } })
T["Markdown source"]["keeps narrow and wide pipe tables literal as rows stream in"] = function(highlighting)
  local owner = new_buffer({ markdown_highlighting = highlighting })
  owner:replace_prompt("draft\n| untouched | prompt |")
  local wide = "| long | " .. string.rep("x", nvim.api.nvim_win_get_width(owner.window)) .. " |"
  local rows = { "| Name | Value |", "| --- | --- |", "| a | 中 |", "", "| a | b |", "| --- | --- |", wide }
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = table.concat(rows, "\n", 1, #rows - 1) } })
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "\n" .. wide } })

  -- Let scheduled display updates run before checking the transcript rows.
  local flushed = false
  nvim.schedule(function()
    flushed = true
  end)
  assert(nvim.wait(1000, function()
    return flushed
  end, 1))
  local first = nvim.fn.index(buffer_lines(owner.buffer), rows[1])
  local last = first + #rows - 1
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(owner.buffer, first, last + 1, true), rows)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_extmarks(owner.buffer, -1, { first, 0 }, { last, -1 }, {}), {})
  MiniTest.expect.equality(owner:prompt_text(), "draft\n| untouched | prompt |")
  MiniTest.expect.equality(nvim.bo[owner.buffer].filetype, "louiselm-session")
  MiniTest.expect.equality(nvim.treesitter.highlighter.active[owner.buffer] ~= nil, highlighting)
  if highlighting then
    MiniTest.expect.equality(nvim.treesitter.get_parser(owner.buffer):lang(), "markdown")
  end
end

T["Markdown source"]["leaves gT available for the previous tab"] = function(highlighting)
  local previous = nvim.api.nvim_get_current_tabpage()
  nvim.cmd.tabnew()
  local window = nvim.api.nvim_get_current_win()
  MiniTest.finally(function()
    if nvim.api.nvim_win_is_valid(window) then
      nvim.api.nvim_win_close(window, true)
    end
  end)
  new_buffer({ markdown_highlighting = highlighting })
  MiniTest.expect.equality(nvim.fn.maparg("gT", "n"), "")
  nvim.api.nvim_feedkeys("gT", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_tabpage(), previous)
end

T["Markdown keeps tool rows literal across reasoning, late updates and a table"] = function()
  local owner = new_buffer({ markdown_highlighting = true })
  owner:replace_prompt("draft")
  local function render(kind, data)
    owner:render({ type = kind, session_id = "buffer-test", data = data }, true)
  end
  render("user_chunk", { text = "question" })
  render("thought_chunk", { text = "last thought" })
  render("tool_call_started", { toolCallId = "a", title = "call(1,2,{foo=3})" })
  render("tool_call_finished", { toolCallId = "a", status = "completed" })
  render("tool_call_finished", { toolCallId = "b", status = "completed", title = "echo **literal**" })
  render("chunk", { text = "| Key | Value |\n| --- | --- |\n| a | b |" })
  local title = string.rep("call(1,2,{foo=3})", 10)
  render("tool_call_finished", { toolCallId = "c", status = "completed", title = title })
  owner:finish_turn()
  render("tool_call_finished", { toolCallId = "c", status = "completed", title = title .. " updated" })

  local tree = nvim.treesitter.get_parser(owner.buffer, "markdown"):parse()[1]
  local query = nvim.treesitter.query.parse("markdown", "(indented_code_block) @literal")
  local blocks = {}
  for _, node in query:iter_captures(tree:root(), owner.buffer, 0, -1) do
    blocks[#blocks + 1] = nvim.treesitter.get_node_text(node, owner.buffer)
  end
  MiniTest.expect.equality(#blocks, 2)
  assert(blocks[1]:find("call(1,2,{foo=3})", 1, true))
  assert(blocks[1]:find("echo **literal**", 1, true))
  assert(blocks[2]:find(title:sub(1, 100) .. "…", 1, true))
  assert(blocks[2]:find(title .. " updated", 1, true))
  MiniTest.expect.equality(owner:prompt_text(), "draft")
end

T["reply navigation skips actual tools and preserves indented examples in prose"] = function()
  local owner = new_buffer({ markdown_highlighting = true })
  owner:render({ type = "user_chunk", session_id = "buffer-test", data = { text = "Show an example" } }, true)
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "read", title = "Read", status = "completed" },
  })
  local example = "    Completed Read"
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = example } })
  owner:finish_turn()
  nvim.api.nvim_win_set_cursor(0, { 1, 0 })
  nvim.api.nvim_feedkeys("]x", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), example)
  MiniTest.expect.equality(owner:tool_at_cursor(), "read")
  nvim.api.nvim_feedkeys("]r", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), example)
  MiniTest.expect.equality(owner:tool_at_cursor(), nil)
end

local function reply_keys(keys, line, col)
  nvim.api.nvim_feedkeys(keys, "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), line)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0)[2], col or 0)
  MiniTest.expect.equality(nvim.api.nvim_get_mode().mode, "n")
end

T["transcript jumps use only the cursor of the invoking split"] = function()
  local view = new_buffer()
  view:accept_prompt("First", {}, "", false)
  view:accept_prompt("Second", {}, "", false)
  view:render({ type = "chunk", session_id = "buffer-test", data = { text = "Checking" } })
  view:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "read", title = "Read", status = "completed" },
  })
  view:render({ type = "chunk", session_id = "buffer-test", data = { text = "  Answer" } })
  view:finish_turn()
  view:usage("[usage] tokens")
  view:append({ "  Warning: sample" })
  view:replace_prompt("draft")
  local original = nvim.api.nvim_get_current_win()
  local draft = { nvim.api.nvim_buf_line_count(view.buffer), 3 }
  nvim.api.nvim_win_set_cursor(original, draft)
  nvim.cmd.vsplit()
  local split = nvim.api.nvim_get_current_win()
  MiniTest.finally(function()
    if nvim.api.nvim_win_is_valid(split) then
      nvim.api.nvim_win_close(split, true)
    end
  end)

  local function jump(keys, line, col)
    reply_keys(keys, line, col)
    MiniTest.expect.equality(nvim.api.nvim_get_current_win(), split)
    MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(original), draft)
  end
  jump("[u", "> Second")
  jump("]r", "  Answer", 2)
  jump("]e", "[usage] tokens")
  jump("]E", "  Warning: sample", 2)
  jump("]u", "  Warning: sample", 2)
  jump(nvim.keycode("<CR>"), "> draft", 2)
  jump("[E", "  Warning: sample", 2)
  jump("[e", "[usage] tokens")
  jump("[r", "  Answer", 2)
  jump("[x", "Read  Completed")
  jump("2[u", "> First")
  jump("]u", "> Second")
  jump("]x", "Read  Completed")
  MiniTest.expect.equality(view:prompt_text(), "draft")
end

T["marked answers start at their first visible text even without intervening activity"] = function()
  local view = new_buffer()
  view:accept_prompt("Question", {}, "", false)
  local function chunk(text, phase)
    view:render({
      type = "chunk",
      session_id = "buffer-test",
      data = { text = text, _meta = { codex = { phase = phase } } },
    })
  end
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  chunk("Checking", "commentary")
  chunk(" again", "commentary")
  chunk("\n  \n", "final_answer")
  reply_keys("]r", "> Question")
  chunk("  [answer]", "final_answer")
  reply_keys("]r", "  [answer]", 2)
  chunk("(doc)\n\n> quoted\n    code")
  reply_keys("G[r", "  [answer](doc)", 2)
  view:finish_turn()
  reply_keys("]r", "  [answer](doc)", 2)
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(view.buffer), "Checking again"), true)
end

T["unlabelled replies wait for completion and follow message IDs or activity"] = function()
  local view = new_buffer()
  local function chunk(text, id)
    view:render({
      type = "chunk",
      session_id = "buffer-test",
      data = { text = text, messageId = id, _meta = { jetbrains = 42, codex = false } },
    })
  end
  view:accept_prompt("Question", {}, "", false)
  chunk("Working", "one")
  chunk("  Direct", "two")
  chunk(" answer\n\nnext", "two")
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  reply_keys("]r", "> Question")
  view:finish_turn()
  reply_keys("]r", "  Direct answer", 2)
  view:queued_prompt("Queued", {})
  chunk("More work", {})
  view:render({ type = "thought_chunk", session_id = "buffer-test", data = { text = "idea" } })
  chunk("Last")
  chunk("\n\nparagraph")
  reply_keys("]r", "  Direct answer", 2)
  view:finish_turn()
  view:accept_prompt("Next", {}, "", false)
  chunk("\n\tLone\n\ncontinued")
  view:finish_turn()
  reply_keys("2]r", "\tLone", 1)
  reply_keys("2[r", "  Direct answer", 2)
  local messages = nvim.api.nvim_exec2("messages", { output = true }).output
  reply_keys("3]r", "  Direct answer", 2)
  reply_keys("[r", "  Direct answer", 2)
  reply_keys("]r", "Last")
  reply_keys("2[r", "Last")
  reply_keys("]r", "\tLone", 1)
  reply_keys("]r", "\tLone", 1)
  MiniTest.expect.equality(nvim.api.nvim_exec2("messages", { output = true }).output, messages)
  view:rewind(2)
  view:replace_prompt("draft\ncontinued")
  reply_keys("G[r", "  Direct answer", 2)
  reply_keys("]r", "  Direct answer", 2)
end

T["only rendered answers count, including a late terminal completion"] = function()
  local view = new_buffer({ markdown_highlighting = true })
  view:accept_prompt("First", { { label = "file", text = "not prose" } }, "", false)
  view:render({
    type = "chunk",
    session_id = "buffer-test",
    data = { text = "Progress", _meta = { codex = { phase = "commentary" } } },
  })
  view:render({ type = "chunk", session_id = "buffer-test", data = { text = " only" } })
  view:finish_turn()
  view:accept_prompt("Empty", {}, "", false)
  view:render({ type = "chunk", session_id = "buffer-test", data = { text = "  \n", messageId = 42, _meta = 42 } })
  view:finish_turn()
  view:accept_prompt("Thought", {}, "", false)
  view:render({ type = "thought_chunk", session_id = "buffer-test", data = { text = "reason" } })
  view:finish_turn()
  view:accept_prompt("Tool", {}, "", false)
  view:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "t", title = ("x"):rep(110), status = "completed" },
  })
  view:finish_turn()
  view:usage("[usage] tokens")
  view:append({ "Warning: warning", "continued" })
  nvim.api.nvim_win_set_cursor(0, { 1, 0 })
  reply_keys("]u", "> First")
  reply_keys("]r", "> First")
  view:accept_prompt("Terminal", {}, "", false)
  view:render({ type = "chunk", session_id = "buffer-test", data = { text = "Working" } })
  view:finish_turn()
  view:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "last", title = "task_complete", status = "completed", rawOutput = { content = "\nDone" } },
  })
  reply_keys("]r", "Done")
  reply_keys("[r", "Done")
  reply_keys("G[r", "Done")
end

T["terminal echoes match across chunks and reset on the next replayed prompt"] = function()
  local owner = new_buffer()
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "prefix shared " } })
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "answer suffix" } })
  owner:finish_turn()
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = {
      toolCallId = "late",
      title = "task_complete",
      status = "completed",
      rawOutput = { content = "shared answer" },
    },
  })
  local _, first_count = table.concat(buffer_lines(owner.buffer), "\n"):gsub("shared answer", "")
  MiniTest.expect.equality(first_count, 1)

  owner:render({ type = "user_chunk", session_id = "buffer-test", data = { text = "new request" } }, true)
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = {
      toolCallId = "next",
      title = "task_complete",
      status = "completed",
      rawOutput = { content = "shared answer" },
    },
  })
  owner:finish_turn()
  local _, next_count = table.concat(buffer_lines(owner.buffer), "\n"):gsub("shared answer", "")
  MiniTest.expect.equality(next_count, 2)
end

T["long standalone completed tool folds its full title"] = function()
  local owner = new_buffer()
  local title = ("long command "):rep(30)
  owner:render({ type = "tool_call_started", session_id = "buffer-test", data = { toolCallId = "long", title = title } })
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "long", status = "completed" },
  })
  owner:render({ type = "thought_chunk", session_id = "buffer-test", data = { text = "next" } })
  local lines = buffer_lines(owner.buffer)
  MiniTest.expect.equality(lines[6]:find(title, 1, true), nil)
  MiniTest.expect.equality(lines[7], "  " .. title)
  MiniTest.expect.equality(nvim.fn.foldclosed(6), 6)
  MiniTest.expect.equality(nvim.fn.foldclosedend(6), 7)
  nvim.api.nvim_win_set_cursor(owner.window, { 6, 0 })
  nvim.api.nvim_feedkeys("za", "mx", false)
  MiniTest.expect.equality(nvim.fn.foldclosed(6), -1)
  local updated = title .. " updated"
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "long", title = updated, status = "completed" },
  })
  lines = buffer_lines(owner.buffer)
  MiniTest.expect.equality(lines[6]:find(updated, 1, true), nil)
  MiniTest.expect.equality(lines[7], "  " .. updated)
  -- Statusless tool_call_update messages arrive as started events on replay.
  local replacement = "replacement " .. title
  owner:render({
    type = "tool_call_started",
    session_id = "buffer-test",
    data = { toolCallId = "long", title = replacement },
  })
  lines = buffer_lines(owner.buffer)
  MiniTest.expect.equality(lines[7], "  " .. replacement)
end

T["replay displays NUL in tool previews and folds without changing the original title"] = function()
  local owner = new_buffer()
  local prefix = ("x"):rep(98)
  local title = prefix .. string.char(0) .. "界tail"
  local data = { toolCallId = "nul", title = title, status = "completed" }
  owner:render({ type = "tool_call_finished", session_id = "buffer-test", data = data })
  -- The following statusless update reuses the cached title.
  owner:render({ type = "tool_call_started", session_id = "buffer-test", data = { toolCallId = "nul" } })
  MiniTest.expect.equality(buffer_lines(owner.buffer)[6], prefix .. "␀界…  Completed")
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "nul", status = "completed" },
  })
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "next" } })
  MiniTest.expect.equality(nvim.fn.foldclosedend(6), 7)
  MiniTest.expect.equality(buffer_lines(owner.buffer)[7], "  " .. prefix .. "␀界tail")
  MiniTest.expect.equality(data.title, title)
end

T["za hides only a submitted prompt from any line and reopens it without nesting"] = function()
  local view = new_buffer()
  local prompt = {}
  for i = 1, 100 do
    prompt[i] = "line " .. i
  end
  view:accept_prompt(table.concat(prompt, "\n"), {}, "", false)
  view:replace_prompt("draft\nnext")
  local original = buffer_lines(view.buffer)
  MiniTest.expect.equality(nvim.fn.foldlevel(6), 0)
  for _, row in ipairs({ 80, 6, 105 }) do
    nvim.api.nvim_win_set_cursor(0, { row, 0 })
    nvim.api.nvim_feedkeys("za", "mx", false)
    MiniTest.expect.equality({ nvim.fn.foldclosed(80), nvim.fn.foldclosedend(80) }, { 6, 105 })
    MiniTest.expect.equality(nvim.fn.foldlevel(80), 1)
    nvim.api.nvim_feedkeys("za", "mx", false)
    MiniTest.expect.equality(nvim.fn.foldclosed(80), -1)
    MiniTest.expect.equality(buffer_lines(view.buffer), original)
  end
  nvim.api.nvim_feedkeys("za", "mx", false)
  nvim.api.nvim_feedkeys('V"ay', "nx", false)
  MiniTest.expect.equality(nvim.fn.getreg("a"), "> " .. table.concat(prompt, "\n> ") .. "\n")
  nvim.api.nvim_feedkeys(nvim.keycode("/line 53<CR>"), "ntx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "> line 53")
  MiniTest.expect.equality(view:prompt_text(), "draft\nnext")
end

T["za uses wrapped rows in the current window and keeps the original bytes"] = function()
  local view = new_buffer()
  local columns = nvim.o.columns
  MiniTest.finally(function()
    nvim.o.columns = columns
  end)
  nvim.wo.foldtext = ""
  nvim.o.columns = 80
  local function rows()
    return nvim.api.nvim_win_text_height(0, { start_row = 5, end_row = 5 }).all
  end
  for _, case in ipairs({ { text = ("x"):rep(65536), rows = 820 }, { text = "a\t界界界界界", rows = 2 } }) do
    view:accept_prompt(case.text, {}, "", false)
    nvim.api.nvim_win_set_cursor(0, { 6, 0 })
    if case.rows == 2 then
      nvim.api.nvim_feedkeys("za", "mx", false)
      MiniTest.expect.equality(nvim.fn.foldlevel(6), 0)
      nvim.o.columns = 16
    end
    MiniTest.expect.equality(rows(), case.rows)
    nvim.api.nvim_feedkeys("za", "mx", false)
    MiniTest.expect.equality(rows(), 1)
    nvim.api.nvim_feedkeys('"ayy', "nx", false)
    MiniTest.expect.equality(nvim.fn.getreg("a"), "> " .. case.text .. "\n")
    nvim.api.nvim_feedkeys("za", "mx", false)
    MiniTest.expect.equality(rows(), case.rows)
    MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "> " .. case.text)
    MiniTest.expect.equality(nvim.wo.wrap, true)
    view:rewind(1)
  end
end

T["za only folds the prompt in the window where it was pressed"] = function()
  local view = new_buffer()
  view:accept_prompt("one\ntwo", {}, "", false)
  nvim.cmd.vsplit()
  local split = nvim.api.nvim_get_current_win()
  MiniTest.finally(function()
    if nvim.api.nvim_win_is_valid(split) then
      nvim.api.nvim_win_close(split, true)
    end
  end)
  nvim.api.nvim_win_set_cursor(split, { 6, 0 })
  nvim.api.nvim_feedkeys("za", "mx", false)
  MiniTest.expect.equality(nvim.fn.foldclosedend(6), 7)
  nvim.api.nvim_set_current_win(view.window)
  MiniTest.expect.equality(nvim.fn.foldlevel(6), 0)
  nvim.api.nvim_win_close(split, true)
  view:dispose()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(view.buffer), false)
  MiniTest.expect.equality(nvim.fn.foldlevel(6), 0)
end

T["undo returns a folded prompt to an editable draft and rewind leaves no stale fold"] = function()
  local view = new_buffer()
  local text = "one\ntwo\nthree"
  view:replace_prompt(text)
  nvim.cmd("let &undolevels = &undolevels")
  view:accept_prompt(text, {}, "", false)
  nvim.cmd("let &undolevels = &undolevels")
  nvim.api.nvim_feedkeys("G[uza", "mx", false)
  MiniTest.expect.equality(nvim.fn.foldclosedend(6), 8)
  nvim.cmd.undo()
  assert(nvim.wait(500, function()
    return nvim.fn.foldlevel(6) == 0
  end))
  MiniTest.expect.equality(view:prompt_text(), text)
  nvim.api.nvim_feedkeys("za", "mx", false)
  MiniTest.expect.equality(nvim.fn.foldlevel(6), 0)
  nvim.cmd.redo()
  view:reconcile()
  nvim.api.nvim_feedkeys("G[uza", "mx", false)
  MiniTest.expect.equality(nvim.fn.foldclosedend(6), 8)
  nvim.cmd.enew()
  view:rewind(1)
  view:accept_prompt("New", {}, "", false)
  view:render({ type = "chunk", session_id = "buffer-test", data = { text = "Answer" } })
  view:finish_turn()
  view:show(view.window, false)
  for row = 6, nvim.api.nvim_buf_line_count(view.buffer) do
    MiniTest.expect.equality(nvim.fn.foldlevel(row), 0)
  end
end

T["reopening shows the whole prompt and keeps context independent"] = function()
  local view = new_buffer()
  view:accept_prompt("one\ntwo", { { label = "file", text = "context" } }, "", false)
  nvim.api.nvim_feedkeys("G[uza", "mx", false)
  MiniTest.expect.equality(nvim.fn.foldclosedend(9), 10)
  nvim.cmd.enew()
  view:show(view.window, false)
  MiniTest.expect.equality(nvim.fn.foldclosed(9), -1)
  MiniTest.expect.equality(nvim.fn.foldclosedend(6), 8)
  nvim.api.nvim_feedkeys("G[uza", "mx", false)
  MiniTest.expect.equality(nvim.fn.foldclosedend(9), 10)
  nvim.api.nvim_win_set_cursor(0, { 6, 0 })
  nvim.api.nvim_feedkeys("za", "mx", false)
  MiniTest.expect.equality(nvim.fn.foldclosed(6), -1)
  MiniTest.expect.equality(nvim.fn.foldclosedend(9), 10)
end

T["disposing before scheduled undo cleanup leaves the next window alone"] = function()
  local view = new_buffer()
  view:replace_prompt("one\ntwo")
  nvim.cmd("let &undolevels = &undolevels")
  view:accept_prompt("one\ntwo", {}, "", false)
  nvim.cmd("let &undolevels = &undolevels")
  nvim.api.nvim_feedkeys("G[uza", "mx", false)
  nvim.cmd.undo()
  view:dispose()
  local next_view = new_buffer()
  next_view:accept_prompt("three\nfour", {}, "", false)
  nvim.api.nvim_feedkeys("G[uza", "mx", false)
  local settled = false
  nvim.schedule(function()
    settled = true
  end)
  assert(nvim.wait(500, function()
    return settled
  end))
  MiniTest.expect.equality(nvim.fn.foldclosedend(6), 7)
end

T["za on a standalone short tool does not raise a fold error"] = function()
  local owner = new_buffer()
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "short", title = "Read file", status = "completed" },
  })
  owner:finish_turn()
  nvim.api.nvim_win_set_cursor(owner.window, { 6, 0 })
  nvim.v.errmsg = ""
  nvim.api.nvim_feedkeys("za", "mx", false)
  MiniTest.expect.equality(nvim.v.errmsg, "")
  MiniTest.expect.equality(nvim.fn.foldlevel(6), 0)
end

T["reasoning folds follow edits and survive undo redo before showing again"] = function()
  local owner = new_buffer()
  owner:append({ "preceding line", "another line" })
  owner:render({ type = "thought_chunk", session_id = "buffer-test", data = { text = "first\nsecond" } })
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "answer" } })
  local original = buffer_lines(owner.buffer)
  nvim.cmd("let &undolevels = &undolevels")
  nvim.api.nvim_buf_set_lines(owner.buffer, 5, 7, false, {})
  nvim.cmd("let &undolevels = &undolevels")
  for _, action in ipairs({ "edited", "undo", "redo" }) do
    if action ~= "edited" then
      nvim.cmd(action)
    end
    nvim.cmd("normal! zE")
    owner:show(owner.window, false)
    local header = action == "undo" and 8 or 6
    MiniTest.expect.equality(nvim.fn.foldclosed(header), header)
    MiniTest.expect.equality(nvim.fn.foldclosedend(header), header + 2)
    nvim.api.nvim_win_set_cursor(owner.window, { 5, 0 })
    nvim.api.nvim_feedkeys("]x", "mx", false)
    MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "[thinking]")
    if action == "undo" then
      MiniTest.expect.equality(buffer_lines(owner.buffer), original)
    end
  end
end

T["tool and compaction updates retain their rows after transcript edits"] = function()
  local owner = new_buffer()
  owner:append({ "removed line" })
  owner:render({
    type = "tool_call_started",
    session_id = "buffer-test",
    data = { toolCallId = "read", title = "Read" },
  })
  owner:compaction({ id = "compact", status = "in_progress" })
  owner:replace_prompt("draft\nstill draft")
  nvim.api.nvim_buf_set_lines(owner.buffer, 5, 6, false, {})
  owner:show(owner.window, false)
  nvim.api.nvim_win_set_cursor(owner.window, { 6, 0 })
  MiniTest.expect.equality(owner:tool_at_cursor(), "read")
  nvim.api.nvim_win_set_cursor(owner.window, { 7, 0 })
  MiniTest.expect.equality(owner:compaction_at_cursor(), "compact")
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "read", status = "completed" },
  })
  MiniTest.expect.equality(owner:compaction({ id = "compact", status = "completed" }), false)
  MiniTest.expect.equality(buffer_lines(owner.buffer)[6], "Read  Completed")
  MiniTest.expect.equality(owner:prompt_text(), "draft\nstill draft")
end

T["prompt focus preserves the prefix while typing"] = MiniTest.new_set({
  parametrize = {
    { "enter", "", "" },
    { "enter", "", "draft\nsecond line" },
    { "enter", "[context] ", "" },
    { "enter", "[context] ", "draft" },
    { "show", "", "" },
    { "show", "", "draft" },
  },
})
T["prompt focus preserves the prefix while typing"]["with an attached UI"] = function(action, prefix, draft)
  local child = MiniTest.new_child_neovim()
  MiniTest.finally(function()
    child.stop()
  end)
  child.start({ "--noplugin", "-u", "NONE" })
  child.api.nvim_ui_attach(80, 24, { rgb = true })
  child.lua("vim.opt.runtimepath:prepend(...)", { nvim.fn.getcwd() })
  child.lua(
    [[
    local prefix, draft = ...
    local owner = require("louiselm.ui.chat.buffer").new({
      id = "prompt-focus-test", agent = "test", status = "ready", config_options = {},
    }, {
      markdown_highlighting = false,
      on_prompt_edit = function() end,
      prompt_prefix = function() return prefix end,
      on_enter = function() end,
      submit = function() error("typing must not submit") end,
    })
    _G.qa_prompt_owner = owner
    owner:replace_prompt(prefix .. draft)
    owner:append({ "previous reply", "" })
    owner:show(vim.api.nvim_get_current_win(), false)
  ]],
    { prefix, draft }
  )
  child.type_keys("gg")
  if action == "enter" then
    child.type_keys("<CR>")
  else
    child.lua([[
      vim.keymap.set("n", "<F5>", function()
        qa_prompt_owner:show(vim.api.nvim_get_current_win(), true)
      end)
    ]])
    child.type_keys("<F5>")
  end
  MiniTest.expect.equality(child.api.nvim_get_mode().mode, "i")
  child.type_keys("QA-CURSOR")
  MiniTest.expect.equality(child.lua_get("qa_prompt_owner:prompt_text()"), prefix .. "QA-CURSOR" .. draft)
  MiniTest.expect.equality(
    child.lua_get("vim.api.nvim_buf_get_lines(qa_prompt_owner.buffer, qa_prompt_owner.prompt_line, -1, false)[1]"),
    "> " .. prefix .. "QA-CURSOR" .. (draft:match("^[^\n]*") or "")
  )
  child.type_keys("<Esc>", "gg", "<CR>")
  MiniTest.expect.equality(child.api.nvim_get_mode().mode, "i")
  child.type_keys("again-")
  MiniTest.expect.equality(child.lua_get("qa_prompt_owner:prompt_text()"), prefix .. "again-QA-CURSOR" .. draft)
end

T["patches compaction rows in place without splitting subsequent prose"] = function()
  local owner = new_buffer()
  owner:compaction({ id = "same", status = "in_progress" })
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "after " } })
  owner:compaction({ id = "same", status = "completed", summary = { { type = "text", text = "summary" } } })
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "boundary" } })
  local count = 0
  for line, text in ipairs(buffer_lines(owner.buffer)) do
    if text:find("[compaction]", 1, true) then
      count = count + 1
      MiniTest.expect.equality(text:find("completed", 1, true) ~= nil, true)
      nvim.api.nvim_win_set_cursor(owner.window, { line, 0 })
      MiniTest.expect.equality(owner:compaction_at_cursor(), "same")
      MiniTest.expect.equality(owner:tool_at_cursor(), nil)
    end
  end
  MiniTest.expect.equality(count, 1)
  MiniTest.expect.equality(table.concat(buffer_lines(owner.buffer), "\n"):find("after boundary", 1, true) ~= nil, true)
end

T["preserves multiline prompts and drafts while prose streams between tool and reasoning blocks"] = function()
  local owner = new_buffer()
  owner:replace_prompt("first\nsecond")
  owner:accept_prompt("first\nsecond", {}, "", false)
  owner:replace_prompt("draft\nnext line")
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "hello\nwor" } })
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "ld" } })
  owner:render({
    type = "tool_call_started",
    session_id = "buffer-test",
    data = { toolCallId = "read", title = "Read" },
  })
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "read", status = "completed" },
  })
  owner:render({ type = "thought_chunk", session_id = "buffer-test", data = { text = "consider\nthis" } })
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "answer" } })
  owner:finish_turn()
  owner:reset_response()
  MiniTest.expect.equality(nvim.list_slice(buffer_lines(owner.buffer), 6), {
    "> first",
    "> second",
    "",
    "hello",
    "world",
    "",
    "Read  Completed",
    "[thinking]",
    "consider",
    "this",
    "",
    "answer",
    "",
    "> draft",
    "> next line",
  })
  MiniTest.expect.equality(owner:prompt_text(), "draft\nnext line")
  MiniTest.expect.equality(nvim.fn.foldclosed(14), 13)
  MiniTest.expect.equality(nvim.fn.foldclosedend(14), 15)
end

T["keeps context folds and prompt navigation behind the buffer API"] = function()
  local owner = new_buffer()
  owner:replace_prompt("question")
  owner:accept_prompt("question", { { label = "notes", text = "hidden\ncontext" } }, "", false)
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "answer" } })
  owner:finish_turn()
  owner:reset_response()
  MiniTest.expect.equality(nvim.fn.foldclosed(7), 6)
  MiniTest.expect.equality(nvim.fn.foldclosedend(7), 9)
  local lines = buffer_lines(owner.buffer)
  nvim.api.nvim_win_set_cursor(0, { #lines, 0 })
  nvim.api.nvim_feedkeys("[u", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "> question")
  nvim.api.nvim_feedkeys("]r", "mx", false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_line(), "answer")
end

T["updates one completed tool row across replay notifications and late payloads"] = function()
  local owner = new_buffer()
  -- louiselm-r141: proxy/sessions/01a07efc-1094-7873-9c89-91e31c3e6f52/log.jsonl
  -- lines 194-201: completed tool_call followed by titleless completed update.
  for _, id in ipairs({ "one", "two", "three" }) do
    owner:render({
      type = "tool_call_finished",
      session_id = "buffer-test",
      data = { toolCallId = id, title = "Read " .. id, status = "completed" },
    })
    owner:render({
      type = "tool_call_finished",
      session_id = "buffer-test",
      data = { toolCallId = id, status = "completed" },
    })
  end
  owner:finish_turn()
  local rows = {}
  for line, text in ipairs(buffer_lines(owner.buffer)) do
    nvim.api.nvim_win_set_cursor(0, { line, 0 })
    if owner:tool_at_cursor() then
      rows[#rows + 1] = text
      MiniTest.expect.equality(owner:tool_at_cursor(), ({ "one", "two", "three" })[#rows])
    end
  end
  MiniTest.expect.equality(rows, {
    "Read one  Completed",
    "Read two  Completed",
    "Read three  Completed",
  })
  local before = #buffer_lines(owner.buffer)
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "one", title = "Updated read", status = "failed" },
  })
  MiniTest.expect.equality(#buffer_lines(owner.buffer), before)
  MiniTest.expect.equality(
    table.concat(buffer_lines(owner.buffer), "\n"):find("Updated read  Failed", 1, true) ~= nil,
    true
  )
end

T["a titleless replay update still finds its tool after intervening prose"] = function()
  local owner = new_buffer()
  -- Synthetic interleaving of the completed call and late update from louiselm-r141 above.
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "read", title = "Read file", status = "completed" },
  }, true)
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "answer" } }, true)
  owner:render({
    type = "tool_call_finished",
    session_id = "buffer-test",
    data = { toolCallId = "read", status = "failed" },
  }, true)
  MiniTest.expect.equality(nvim.api.nvim_buf_get_lines(owner.buffer, -6, -1, false), {
    "Read file  Failed",
    "",
    "answer",
    "",
    "> ",
  })
end

T["renders hidden buffers and deletes buffer-local resources on repeated disposal"] = function()
  local entered, submitted, edited = 0, 0, 0
  local owner = new_buffer({
    markdown_highlighting = false,
    on_prompt_edit = function()
      edited = edited + 1
    end,
    prompt_prefix = function()
      return ""
    end,
    on_enter = function()
      entered = entered + 1
    end,
    submit = function()
      submitted = submitted + 1
    end,
  })
  owner:replace_prompt("draft")
  MiniTest.expect.equality(edited > 0, true)
  for _, mapping in ipairs(nvim.api.nvim_buf_get_keymap(owner.buffer, "i")) do
    if mapping.lhs == "<CR>" then
      mapping.callback()
    end
  end
  MiniTest.expect.equality(submitted, 1)
  local other = nvim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    if nvim.api.nvim_buf_is_valid(other) then
      nvim.api.nvim_buf_delete(other, { force = true })
    end
  end)
  nvim.api.nvim_set_current_buf(other)
  owner:render({ type = "chunk", session_id = "buffer-test", data = { text = "hidden response" } })
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), other)
  MiniTest.expect.equality(owner:prompt_text(), "draft")
  owner:show(nvim.api.nvim_get_current_win(), false)
  MiniTest.expect.equality(entered >= 2, true)
  MiniTest.expect.equality(nvim.tbl_contains(buffer_lines(owner.buffer), "hidden response"), true)
  owner:dispose()
  owner:dispose()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(owner.buffer), false)
  for _, autocmd in ipairs(nvim.api.nvim_get_autocmds({ event = { "BufEnter", "WinEnter" } })) do
    MiniTest.expect.equality(autocmd.buffer == owner.buffer, false)
  end
end

T["coalesces repeated nonterminal tool_call_started frames into one row"] = function()
  -- Live-shaped regression for louiselm-66qs: a long-running tool call emits
  -- many nonterminal tool_call_update frames for the same toolCallId with no
  -- title before the terminal completion. Each one used to append a fresh
  -- row, leaving a stale "(started)" duplicate behind the completed line.
  local owner = new_buffer()

  owner:render({
    type = "tool_call_started",
    session_id = "session-1",
    data = { toolCallId = "exec-1", title = "Run tests" },
  })
  for _ = 1, 17 do
    owner:render({
      type = "tool_call_started",
      session_id = "session-1",
      data = { toolCallId = "exec-1" },
    })
  end
  owner:render({
    type = "tool_call_finished",
    session_id = "session-1",
    data = { toolCallId = "exec-1", status = "completed" },
  })

  local lines = buffer_lines(owner.buffer)
  local tool_lines = nvim.tbl_filter(function(line)
    return line:find("Run tests", 1, true) ~= nil
  end, lines)
  MiniTest.expect.equality(tool_lines, { "Run tests  Completed" })
end

return T
