---@diagnostic disable-next-line: undefined-global -- Neovim injects its API.
local nvim = vim
local MiniTest = require("mini.test")
local T = MiniTest.new_set()
local eq = MiniTest.expect.equality
local api = nvim.api
local Decorations = require("louiselm.ui.chat.decorations")

local function buffer(decorations, agent)
  local view, buffer_error = require("louiselm.ui.chat.buffer").new({
    id = "session-1",
    name = "Offline maps",
    agent = agent or "Atlas",
    status = "ready",
    config_options = {},
    mcp = { servers = {}, status = "disabled" },
    source = "new",
    working_dir = nvim.fn.getcwd(),
    current_turn = 0,
    turn_options_changed = false,
    recording_pending = false,
    skills_policy = "off",
    embedded_context = false,
    commands = {},
    compactions = {},
  }, {
    markdown_highlighting = true,
    decorations = decorations,
    on_prompt_edit = function() end,
    prompt_prefix = function()
      return ""
    end,
    on_enter = function() end,
    submit = function() end,
  })
  assert(view, buffer_error)
  MiniTest.finally(function()
    view:dispose()
  end)
  view:show(api.nvim_get_current_win(), false)
  nvim.cmd("nohlsearch")
  return view
end

local function fixture(enabled)
  local view = buffer(enabled and Decorations.new())
  local function event(kind, data)
    view:render({ type = kind, session_id = "session-1", data = data }, true)
  end
  view:accept_prompt("Where is Tokyo?\nNear there!", {}, "", true)
  event("chunk", { text = "Tokyo is in Japan" })
  event("user_chunk", { text = "Check 東京 🌲" })
  event("thought_chunk", { text = "Find the tile." })
  for _, id in ipairs({ "a", "b" }) do
    event("tool_call_finished", { toolCallId = id, title = "Read tile", status = "completed" })
  end
  event("chunk", { text = "Found it." })
  view:finish_turn()
  view:replace_prompt("draft")
  view:queued_prompt("Save map", { { label = "stops", text = "Lake\nHill" } })
  event("chunk", { text = string.rep("A stop.\n", 95) })
  view:queue_indicator(2, false)
  nvim.cmd("normal! gg")
  return view
end

T["native columns survive movement within and across messages"] = function()
  local view = fixture()
  local function positions()
    local out = {}
    for _, keys in ipairs({ "6G0", "6G0w", "6G05lj", "6G05l3j", "9G05l2k", "6G05lgj", "6G02|", "6G0$" }) do
      nvim.cmd("normal! " .. keys)
      nvim.cmd("redraw!")
      out[#out + 1] = { api.nvim_win_get_cursor(0), nvim.fn.virtcol(".") }
    end
    return out
  end
  local before = positions()
  view:dispose()
  view = fixture(true)
  eq(positions(), before)
  api.nvim_feedkeys("gg]u", "mx", false)
  eq(api.nvim_get_current_line(), "> Where is Tokyo?")
  api.nvim_feedkeys("]u", "mx", false)
  eq(api.nvim_get_current_line(), "> Check 東京 🌲")
  api.nvim_feedkeys("]u", "mx", false)
  eq(api.nvim_get_current_line(), "> Save map")
end

T["search, Visual and yank see exactly the existing bytes"] = function()
  local view = fixture()
  local lines = api.nvim_buf_get_lines(view.buffer, 0, -1, false)
  local tick = api.nvim_buf_get_changedtick(view.buffer)
  view:dispose()
  view = fixture(true)
  api.nvim_feedkeys("gg/東京\r", "nx", false)
  eq(api.nvim_win_get_cursor(0), { 11, 8 })
  nvim.cmd("normal! yiW")
  eq(nvim.fn.getreg('"'), "東京")
  nvim.cmd("normal! 6G0Vjy")
  eq(nvim.fn.getreg('"'), "> Where is Tokyo?\n> Near there!\n")
  nvim.cmd("normal! 6G02lvey")
  eq(nvim.fn.getreg('"'), "Where")
  nvim.cmd("nohlsearch")
  eq(api.nvim_buf_get_lines(view.buffer, 0, -1, false), lines)
  eq(api.nvim_buf_get_changedtick(view.buffer), tick)
end

T["thinking, tools and context reopen and close without touching the draft"] = function()
  local view = fixture(true)
  for _, text in ipairs({ "[thinking]", "Read tile", "> [contexts:" }) do
    local start = nvim.fn.search("\\V" .. text, "cw")
    assert(start > 0)
    eq(nvim.fn.foldclosed(start), start)
    api.nvim_feedkeys("za", "mx", false)
    eq(nvim.fn.foldclosed(start), -1)
    if text == "Read tile" then
      eq(view:tool_at_cursor(), "a")
    end
    api.nvim_feedkeys("za", "mx", false)
    eq(nvim.fn.foldclosed(start), start)
  end
  eq(view:prompt_text(), "draft")
end

T["edit and undo preserve prompt boundaries and do not add an undo step"] = function()
  local view = fixture()
  local before = api.nvim_buf_get_lines(view.buffer, 0, -1, false)
  view:dispose()
  view = fixture(true)
  nvim.cmd("let &undolevels = &undolevels")
  api.nvim_feedkeys("GA two" .. nvim.keycode("<Esc>"), "nx!", false)
  eq(view:prompt_text(), "draft two")
  nvim.cmd("undo")
  eq(view:prompt_text(), "draft")
  eq(api.nvim_buf_get_lines(view.buffer, 0, -1, false), before)
  nvim.cmd("let &undolevels = &undolevels")
  nvim.cmd("normal! 6G2dd")
  nvim.cmd("redraw!")
  eq(view:prompt_text(), "draft")
  nvim.cmd("undo")
  eq(view:prompt_text(), "draft")
  eq(api.nvim_buf_get_lines(view.buffer, 0, -1, false), before)
end

T["scrolling over folds and wrap keeps the same viewport and cursor"] = function()
  local view = fixture()
  local function scroll()
    local out = {}
    nvim.cmd("normal! ggzt")
    for _, keys in ipairs({ "<C-d>", "<C-f>", "<C-u>", "<C-b>", "G", "gg" }) do
      api.nvim_feedkeys(nvim.keycode(keys), "nx", false)
      nvim.cmd("redraw!")
      out[#out + 1] = { nvim.fn.line("w0"), nvim.fn.line("w$"), api.nvim_win_get_cursor(0) }
    end
    return out
  end
  local first = scroll()
  assert(first[2][1] > 1)
  view:dispose()
  view = fixture(true)
  local shown = scroll()
  local gaps = {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(view.buffer, -1, 0, -1, { details = true })) do
    if mark[4].virt_lines then
      eq({ #mark[4].virt_lines, mark[4].virt_lines_above }, { 1, true })
      gaps[#gaps + 1] = mark[2]
    end
  end
  eq(#gaps, 3)
  view:dispose()
  -- Plain chat with the same empty rows must scroll the same way.
  view = fixture()
  local ns = api.nvim_create_namespace("test-gaps")
  for _, row in ipairs(gaps) do
    api.nvim_buf_set_extmark(view.buffer, ns, row, 0, { virt_lines = { { { "" } } }, virt_lines_above = true })
  end
  eq(shown, scroll())
end

local function screen()
  nvim.cmd("redraw!")
  local rows = {}
  for row = 1, nvim.o.lines do
    local cells = {}
    for col = 1, nvim.o.columns do
      cells[col] = nvim.fn.screenstring(row, col)
    end
    rows[row] = table.concat(cells)
  end
  return table.concat(rows, "\n")
end

local function contains(text, needle)
  return text:find(needle, 1, true) ~= nil
end

T["submitted messages stay plain alongside reply labels and closed activity"] = function()
  local view = fixture(true)
  nvim.wo[0][0].foldtext = ""
  local shown = screen()
  eq(contains(shown, "\n> Where is Tokyo?"), true)
  eq(contains(shown, "\n> Near there!"), true)
  eq(contains(shown, "\n> Check 東京 🌲"), true)
  eq(contains(shown, "▐"), false)
  eq(nvim.fn.hlexists("LouiselmBubble"), 0)
  for _, hook in ipairs(api.nvim_get_autocmds({ buffer = view.buffer, event = { "CursorMoved", "CursorMovedI" } })) do
    eq((hook.group_name or ""):match("^Louiselm"), nil)
  end
  eq(contains(shown, "\nAtlas "), true)
  eq(contains(shown, "▸  Thinking"), true)
  eq(contains(shown, "▸  2 tools"), true)
  eq(contains(shown, "> Save map"), true)
end

local function above_agent()
  local rows = nvim.split(screen(), "\n", { plain = true })
  local out = {}
  for index, row in ipairs(rows) do
    if row:match("^Atlas%s*$") then
      out[#out + 1] = { nvim.trim(rows[index - 2]), nvim.trim(rows[index - 1]) }
    end
  end
  return out
end

T["one empty row stands above every Agent name"] = function()
  for _, replay in ipairs({ false, true }) do
    local view = buffer(Decorations.new())
    nvim.wo[0][0].foldtext = ""
    local function event(kind, data)
      view:render({ type = kind, session_id = "session-1", data = data }, replay)
    end
    view:accept_prompt("Hi", {}, "", true)
    event("chunk", { text = "Direct\n\n" })
    event("thought_chunk", { text = "One.\nTwo." })
    event("chunk", { text = "After thinking" })
    for _, id in ipairs({ "a", "b" }) do
      event("tool_call_finished", { toolCallId = id, title = "Read tile", status = "completed" })
    end
    event("chunk", { text = "After tools" })
    view:finish_turn()
    eq(above_agent(), { { "> Hi", "" }, { "▸  Thinking", "" }, { "▸  2 tools", "" } })
    nvim.cmd("normal! zR")
    eq(#above_agent(), 3)
    for _, rows in ipairs(above_agent()) do
      eq({ rows[1] ~= "", rows[2] }, { true, "" })
    end
    view:dispose()
  end
end

T["removing an answer removes its empty row and undo restores both"] = function()
  local view = buffer(Decorations.new())
  view:accept_prompt("Hi", {}, "", true)
  view:render({ type = "chunk", session_id = "session-1", data = { text = "Answer" } })
  view:finish_turn()
  nvim.cmd("let &undolevels = &undolevels")
  eq(above_agent(), { { "> Hi", "" } })
  local row = nvim.fn.search("^Answer$", "cw")
  api.nvim_win_set_cursor(0, { row - 1, 0 })
  nvim.cmd("normal! 2dd")
  eq(above_agent(), {})
  for _, mark in ipairs(api.nvim_buf_get_extmarks(view.buffer, -1, 0, -1, { details = true })) do
    eq(mark[4].virt_lines ~= nil and not mark[4].invalid, false)
  end
  nvim.cmd("undo")
  eq(above_agent(), { { "> Hi", "" } })
end

T["Visual selection keeps plain prompts and reveals native folds"] = function()
  fixture(true)
  nvim.wo[0][0].foldtext = ""
  nvim.cmd("normal! 6GV")
  local selected = screen()
  api.nvim_feedkeys(nvim.keycode("<Esc>"), "nx", false)
  eq(contains(selected, "> Where is Tokyo?"), true)
  eq(contains(selected, "▐"), false)
  eq(contains(selected, "▸  2 tools"), false)
end

T["highlighted search shows native activity and plain messages"] = function()
  fixture(true)
  nvim.wo[0][0].foldtext = ""
  api.nvim_feedkeys("gg/Tokyo\r", "nx", false)
  local shown = screen()
  nvim.cmd("nohlsearch")
  eq(contains(shown, "> Check 東京"), true)
  eq(contains(shown, "▸  2 tools"), false)
  eq(contains(shown, "▐"), false)
end

T["a queued submission without an answer never labels the draft"] = function()
  local view = fixture(true)
  view:queued_prompt("Last one", {})
  nvim.cmd("normal! G")
  local shown = screen()
  eq(contains(shown, "Last one"), true)
  eq(contains(shown, "Atlas"), false)
end

T["quoted messages remain literal and streamed answers retain their label"] = function()
  local view = buffer(Decorations.new())
  view:accept_prompt("> quoted", {}, "", true)
  for _, text in ipairs({ "> a", " reply\n> still a reply" }) do
    view:render({ type = "chunk", session_id = "session-1", data = { text = text } })
  end
  view:replace_prompt("> draft")
  local shown = screen()
  eq(contains(shown, "\n> > quoted"), true)
  eq(contains(shown, "\nAtlas "), true)
  eq(contains(shown, "\n> a reply"), true)
  eq(contains(shown, "\n> still a reply"), true)
  eq(view:prompt_text(), "> draft")
end

T["queued prompts keep original text with tabs, spaces and combining marks"] = function()
  local view = buffer(Decorations.new())
  view:queued_prompt("first\n  second\né\ttab", {})
  nvim.cmd("normal! gg")
  local shown = screen()
  eq(contains(shown, "\n> first"), true)
  eq(contains(shown, "\n>   second"), true)
  eq(nvim.tbl_contains(api.nvim_buf_get_lines(view.buffer, 0, -1, false), "> é\ttab"), true)
end

T["custom fold text stays native"] = function()
  local view = fixture(true)
  nvim.wo[0][0].foldtext = "'custom'"
  local shown = screen()
  eq(contains(shown, "custom"), true)
  eq(contains(shown, "▸"), false)
  eq(view:prompt_text(), "draft")
end

T["closing one view preserves siblings and cleans up on the last wipeout"] = function()
  local owner = Decorations.new()
  local function hooks()
    local count = 0
    for _, hook in ipairs(api.nvim_get_autocmds({ event = "ColorScheme" })) do
      if (hook.group_name or ""):match("^LouiselmChatDecorations") then
        count = count + 1
      end
    end
    return count
  end
  local initial = hooks()
  for _ = 1, 2 do
    local first = buffer(owner)
    local second = buffer(owner, "North")
    eq(hooks(), initial + 1)
    first:dispose()
    first:dispose()
    eq(hooks(), initial + 1)
    second:accept_prompt("Keep me", {}, "", true)
    second:render({ type = "chunk", session_id = "session-1", data = { text = "Reply" } })
    eq(contains(screen(), "\nNorth "), true)
    second:dispose()
    eq(hooks(), initial)
  end
end

T["drawing failure retires one renderer and keeps draft and streaming usable"] = function()
  local owner = Decorations.new()
  local first = buffer(owner)
  local view = buffer()
  local function attached()
    for _, hook in ipairs(api.nvim_get_autocmds({ buffer = view.buffer, event = "BufWipeout" })) do
      if (hook.group_name or ""):match("^LouiselmChatDecorations") then
        return true
      end
    end
    return false
  end
  nvim.wo[0][0].foldtext = ""
  eq(attached(), false)
  -- Simulate a renderer supplying a stale namespace, without patching Neovim.
  owner:attach(nvim.tbl_extend("force", view, { fold_namespace = 2147483647 }), "Atlas")
  eq(attached(), true)
  view:accept_prompt("Keep this", {}, "", true)
  eq(contains(screen(), "> Keep this"), true)
  nvim.wait(500, function()
    return not attached()
  end, 5)
  eq(attached(), false)
  view:render({ type = "chunk", session_id = "session-1", data = { text = "Still here" } })
  view:replace_prompt("Working")
  eq(view:prompt_text(), "Working")
  eq(nvim.tbl_contains(api.nvim_buf_get_lines(view.buffer, 0, -1, false), "Still here"), true)
  first:show(api.nvim_get_current_win(), false)
  first:accept_prompt("Sibling", {}, "", true)
  first:render({ type = "chunk", session_id = "session-1", data = { text = "Answer" } })
  eq(contains(screen(), "\nAtlas "), true)
end

T["a closed long title is one tool and failed or running tools stay visible"] = function()
  local view = buffer(Decorations.new())
  nvim.wo[0][0].foldtext = ""
  view:accept_prompt("Run", {}, "", true)
  for _, status in ipairs({ "completed", "failed", "in_progress" }) do
    view:render({
      type = "tool_call_finished",
      session_id = "session-1",
      data = { toolCallId = status, title = status == "completed" and string.rep("a", 120) or status, status = status },
    })
    view:finish_turn()
  end
  local shown = screen()
  eq(contains(shown, "▸  2 tools"), false)
  eq(contains(shown, "failed"), true)
  eq(contains(shown, "in_progress"), true)
end

T["chat constructor rejects the removed switch"] = function()
  local Chat = require("louiselm.ui.chat")
  local registry = assert(require("louiselm.session").new({}))
  MiniTest.finally(function()
    registry:dispose()
  end)
  local chat, err = Chat.new(registry, nvim.tbl_extend("force", {}, { bubbles = false }))
  if chat then
    chat:dispose()
  end
  eq(err, "unknown chat option 'bubbles'")
end

T["a blank last line of submitted context preserves the plain prompt"] = function()
  local view = buffer(Decorations.new())
  view:accept_prompt("Check this", { { label = "note", text = "> quoted\n" } }, "", true)
  local shown = screen()
  eq(contains(shown, "> Check this"), true)
  eq(contains(shown, "▐"), false)
end

local function tools(count)
  local view = buffer(Decorations.new())
  nvim.wo[0][0].foldtext = ""
  view:accept_prompt("Run", {}, "", true)
  for i = 1, count do
    view:render({
      type = "tool_call_finished",
      session_id = "session-1",
      data = { toolCallId = tostring(i), title = "Step " .. i, status = "completed" },
    })
  end
  view:finish_turn()
  nvim.cmd("normal! gg")
  return view
end

T["a replaced row inside a closed group makes the tool count uncertain"] = function()
  local view = tools(3)
  local second = assert(view.tool_lines["2"])
  api.nvim_buf_set_lines(view.buffer, second, second + 1, false, { "replacement" })
  eq(nvim.fn.foldclosedend(second + 1), second + 2)
  eq(contains(screen(), "▸  3 tools"), false)
end

T["one hundred completed tools fit a summary"] = function()
  tools(100)
  eq(contains(screen(), "▸  100 tools"), true)
end

T["more than one hundred tools leave the native closed fold"] = function()
  tools(101)
  eq(contains(screen(), "▸"), false)
end
return T
