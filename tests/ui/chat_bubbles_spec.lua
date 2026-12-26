---@diagnostic disable-next-line: undefined-global -- Neovim injects its API.
local nvim = vim
local MiniTest = require("mini.test")
local T = MiniTest.new_set()
local eq = MiniTest.expect.equality
local api = nvim.api
local Bubbles = require("louiselm.ui.chat.bubbles")

T["measure cells, preserve complete lines, reject unsafe padding"] = function()
  local layout = Bubbles.layout
  eq(layout({ "> Lake", "> 東京 🌲" }, 70), 7)
  eq(layout({ "> É", "> é" }, 50), 1)
  eq(layout({ "> Lake" }, 33), nil)
  eq(layout({ "> >  " }, 34), 3)
  eq(layout({ "> " }, 34), nil)
  eq(layout({ "> a\1" }, 34), nil)
  eq(layout({ "> a\194\133" }, 34), nil)
  eq(layout({ "> " .. string.rep("a", 37) }, 50), nil)
  eq(layout({ "> " .. string.rep("a", 36) }, 50), 36)
  eq(layout({ "> " .. string.rep("a", 39) }, 50), nil)
  local rows = nvim.split(string.rep("> Lake\n", 8), "\n", { trimempty = true })
  eq(layout(rows, 34), 4)
  rows[9] = "> Lake"
  eq(layout(rows, 34), nil)
  eq(layout({ "> a\tb" }, 70), nil)
  eq(layout({ "> a", "", "> b" }, 70), nil)
  eq(layout({ "a changed line" }, 70), nil)
  local option = nvim.o.ambiwidth
  MiniTest.finally(function()
    nvim.o.ambiwidth = option
  end)
  nvim.o.ambiwidth = "double"
  eq(layout({ "> Lake" }, 70), nil)
end

local function buffer(bubbles, agent)
  local view = require("louiselm.ui.chat.buffer").new({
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
    bubbles = bubbles,
    on_prompt_edit = function() end,
    prompt_prefix = function()
      return ""
    end,
    on_enter = function() end,
    submit = function() end,
  })
  MiniTest.finally(function()
    view:dispose()
  end)
  view:show(api.nvim_get_current_win(), false)
  nvim.cmd("nohlsearch")
  return view
end

local function fixture(enabled)
  local view = buffer(enabled and Bubbles.new())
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
  local before = scroll()
  assert(before[2][1] > 1)
  view:dispose()
  view = fixture(true)
  eq(scroll(), before)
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

T["three-step edges, answer labels and completed activity use existing rows"] = function()
  fixture(true)
  nvim.wo[0][0].foldtext = ""
  local shown = screen()
  eq(contains(shown, "▐  Where is Tokyo?  ▌"), true)
  eq(contains(shown, "▂▃" .. string.rep("▄", 15) .. "▃▂"), true)
  eq(contains(shown, "▆▅" .. string.rep("▄", 15) .. "▄▄▟"), true)
  eq(contains(shown, "\nAtlas "), true)
  eq(contains(shown, "▸  Thinking"), true)
  eq(contains(shown, "▸  2 tools"), true)
  eq(contains(shown, "> Save map"), true)
end

T["cursor reveals a whole message and no other"] = function()
  fixture(true)
  nvim.cmd("normal! 6G")
  local shown = screen()
  eq(contains(shown, "> Near there!"), true)
  eq(contains(shown, "▐  Check 東京 🌲  ▌"), true)
end

T["Visual selection reveals every prompt and native folds"] = function()
  fixture(true)
  nvim.wo[0][0].foldtext = ""
  nvim.cmd("normal! 6GV")
  local selected = screen()
  api.nvim_feedkeys(nvim.keycode("<Esc>"), "nx", false)
  eq(contains(selected, "> Where is Tokyo?"), true)
  eq(contains(selected, "▐"), false)
  eq(contains(selected, "▸  2 tools"), false)
end

T["highlighted search reveals other messages too"] = function()
  fixture(true)
  api.nvim_feedkeys("gg/Tokyo\r", "nx", false)
  local shown = screen()
  nvim.cmd("nohlsearch")
  eq(contains(shown, "> Check 東京"), true)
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

T["only submitted ranges move and streamed answers retain their label"] = function()
  local view = buffer(Bubbles.new())
  view:accept_prompt("> quoted", {}, "", true)
  for _, text in ipairs({ "> a", " reply\n> still a reply" }) do
    view:render({ type = "chunk", session_id = "session-1", data = { text = text } })
  end
  view:replace_prompt("> draft")
  local shown = screen()
  eq(contains(shown, "▐  > quoted  ▌"), true)
  eq(contains(shown, "\nAtlas "), true)
  eq(contains(shown, "\n> a reply"), true)
  eq(contains(shown, "\n> still a reply"), true)
  eq(view:prompt_text(), "> draft")
end

T["byte bound includes prefixes and newlines even for narrow combining text"] = function()
  local view = buffer(Bubbles.new())
  local line = "x" .. string.rep("́", 126)
  local body = table.concat(nvim.fn["repeat"]({ line }, 8), "\n")
  eq(#body + 17, 2048)
  view:accept_prompt(body, {}, "", true)
  view:queued_prompt(body .. "y", {})
  nvim.cmd("normal! gg")
  local shown = screen()
  local _, sides = shown:gsub("▐", "")
  eq(sides, 8)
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
  local owner = Bubbles.new()
  local function hooks()
    local count = 0
    for _, hook in ipairs(api.nvim_get_autocmds({ event = "ColorScheme" })) do
      if (hook.group_name or ""):match("^LouiselmBubbles") then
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
    eq(contains(screen(), "▐  Keep me  ▌"), true)
    second:dispose()
    eq(hooks(), initial)
  end
end

T["drawing failure retires one renderer and keeps draft and streaming usable"] = function()
  local owner = Bubbles.new()
  local first = buffer(owner)
  local view = buffer()
  local function handlers()
    return #api.nvim_get_autocmds({ buffer = view.buffer, event = "CursorMoved" })
  end
  local initial = handlers()
  -- Simulate a renderer supplying a stale namespace, without patching Neovim.
  owner:attach(nvim.tbl_extend("force", view, { prompt_namespace = 2147483647 }), "Atlas")
  eq(handlers(), initial + 1)
  view:accept_prompt("Keep this", {}, "", true)
  eq(contains(screen(), "> Keep this"), true)
  assert(nvim.wait(500, function()
    return handlers() == initial
  end, 5))
  view:render({ type = "chunk", session_id = "session-1", data = { text = "Still here" } })
  view:replace_prompt("Working")
  eq(view:prompt_text(), "Working")
  eq(nvim.tbl_contains(api.nvim_buf_get_lines(view.buffer, 0, -1, false), "Still here"), true)
  first:show(api.nvim_get_current_win(), false)
  first:accept_prompt("Sibling", {}, "", true)
  eq(contains(screen(), "▐  Sibling  ▌"), true)
end

T["a closed long title is one tool and failed or running tools stay visible"] = function()
  local view = buffer(Bubbles.new())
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

T["chat constructor defaults on, rejects invalid choices and skips attachment when off"] = function()
  local Chat = require("louiselm.ui.chat")
  local registry = assert(require("louiselm.session").new({}))
  MiniTest.finally(function()
    registry:dispose()
  end)
  local _, err = Chat.new(registry, nvim.tbl_extend("force", {}, { bubbles = 0 }))
  eq(err, "chat bubbles must be a boolean")
  for _, options in ipairs({ {}, { bubbles = true }, { bubbles = false } }) do
    local chat = assert(Chat.new(registry, options))
    MiniTest.finally(function()
      chat:dispose()
    end)
    local view = buffer(chat.bubbles)
    local hooks = api.nvim_get_autocmds({ buffer = view.buffer, event = "CursorMoved" })
    local installed = false
    for _, hook in ipairs(hooks) do
      if (hook.group_name or ""):match("^LouiselmBubbles") then
        installed = true
      end
    end
    eq(installed, options.bubbles ~= false)
    view:dispose()
    chat:dispose()
  end
end

T["a blank last line of submitted context is not a separator"] = function()
  local view = buffer(Bubbles.new())
  view:accept_prompt("Check this", { { label = "note", text = "> quoted\n" } }, "", true)
  local shown = screen()
  eq(contains(shown, "> Check this"), true)
  eq(contains(shown, "▐"), false)
end

local function tools(count)
  local view = buffer(Bubbles.new())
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
