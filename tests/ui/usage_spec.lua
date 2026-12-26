local MiniTest = require("mini.test")
---@diagnostic disable-next-line: undefined-global -- Neovim test runtime.
local nvim = vim
local T = MiniTest.new_set()

local function page(rows, next_offset)
  return {
    timezone = "UTC",
    view = "summary",
    total = 2,
    next_offset = next_offset,
    mixed_turns = 1,
    excluded_mixed = 1,
    summary = {
      turns = 2,
      outcomes = { completed = 2 },
      tokens = { total_tokens = { samples = 1, average = 10, total = 10 } },
      costs = {},
    },
    rows = rows or {},
  }
end
local function open()
  local calls = {}
  local view = assert(require("louiselm.ui.usage").open({
    query = function(query, callback)
      local call = { query = query, callback = callback, cancelled = false }
      calls[#calls + 1] = call
      return function()
        call.cancelled = true
      end
    end,
  }))
  MiniTest.finally(function()
    view:dispose()
  end)
  return view, calls
end
local function text(view)
  return table.concat(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false), "\n")
end
local function deliver(call, value, err)
  local fired = false
  local timer = assert(nvim.uv.new_timer())
  timer:start(0, 0, function()
    assert(nvim.in_fast_event())
    call.callback(value, err)
    fired = true
    timer:close()
  end)
  assert(nvim.wait(1000, function()
    return fired
  end, 1))
  nvim.wait(10, function()
    return false
  end, 1)
end

T["recorded turn counts distinguish one from zero and many"] = function()
  local view, calls = open()
  for turns = 0, 2 do
    local result = page()
    result.summary.turns = turns
    result.summary.outcomes.completed = turns
    if turns > 0 then
      view:refresh()
    end
    deliver(calls[#calls], result)
    local label = turns == 1 and "1 turn" or turns .. " turns"
    assert(text(view):find("**" .. label .. "**", 1, true))
  end
end

T["daily usage uses native Markdown highlighting without changing the explorer filetype"] = function()
  local syntax_enabled = nvim.g.syntax_on ~= nil
  nvim.cmd.syntax("enable")
  MiniTest.finally(function()
    if not syntax_enabled then
      nvim.cmd.syntax("off")
    end
  end)
  local view, calls = open()
  view:set_query({ filters = { agent = "codex" }, bucket = "day" })
  deliver(
    calls[2],
    page({
      {
        dimensions = {},
        bucket_start = "2026-09-07T00:00:00Z",
        bucket_end = "2026-09-08T00:00:00Z",
        summary = page().summary,
      },
    })
  )
  MiniTest.expect.equality(nvim.bo[view.buffer].filetype, "louiselm_usage")
  MiniTest.expect.equality(nvim.bo[view.buffer].syntax, "markdown")
  MiniTest.expect.equality(text(view):find("# LouiseLM usage | summary | UTC", 1, true) == 1, true)
  MiniTest.expect.equality(text(view):find('**Filters:** `{"agent":"codex"}`', 1, true) ~= nil, true)
  MiniTest.expect.equality(text(view):find("**buckets:** `day`", 1, true) ~= nil, true)
  MiniTest.expect.equality(text(view):find("## Totals", 1, true) ~= nil, true)
  MiniTest.expect.equality(text(view):find("## Rows 1-1 of 2", 1, true) ~= nil, true)
  MiniTest.expect.equality(nvim.fn.synIDattr(nvim.fn.synID(1, 3, 1), "name"), "markdownH1")
  local line = nvim.api.nvim_get_current_line()
  MiniTest.expect.equality(line:find("### ", 1, true) == 1, true)
  MiniTest.expect.equality(line:find("[2026-09-07T00:00:00Z, 2026-09-08T00:00:00Z) UTC", 1, true) ~= nil, true)
  nvim.api.nvim_feedkeys(nvim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx!", false)
  MiniTest.expect.equality(calls[3].query.from, "2026-09-07T00:00:00Z")
  MiniTest.expect.equality(calls[3].query.until_time, "2026-09-08T00:00:00Z")
end

T["view recomputes filters pages and ignores superseded fast-event results"] = function()
  local view, calls = open()
  MiniTest.expect.equality(text(view):find("Loading", 1, true) ~= nil, true)
  view:set_query({ filters = { agent = "codex", ["option:enabled"] = false }, bucket = "day", limit = 1 })
  MiniTest.expect.equality(calls[2].query.filters["option:enabled"], false)
  MiniTest.expect.equality(calls[1].cancelled, true)
  deliver(calls[2], page({}, 1))
  MiniTest.expect.equality(text(view):find("coverage 1/2", 1, true) ~= nil, true)
  MiniTest.expect.equality(text(view):find("excluded", 1, true) ~= nil, true)
  local current = text(view)
  deliver(calls[1], nil, { code = "storage", message = "old failure" })
  MiniTest.expect.equality(text(view), current)
  view:next_page()
  MiniTest.expect.equality(calls[3].query.offset, 1)
  deliver(calls[3], page())
  view:previous_page()
  MiniTest.expect.equality(calls[4].query.offset, 0)
end

T["Markdown preserves recorded backticks and row navigation"] = function()
  local view, calls = open()
  local value = "model`with``ticks"
  view:set_query({ view = "dimensions" })
  deliver(calls[2], page({ { dimension = "model", value = value } }))
  MiniTest.expect.equality(text(view):find('```"' .. value .. '"```', 1, true) ~= nil, true)
  nvim.api.nvim_feedkeys(nvim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx!", false)
  MiniTest.expect.equality(calls[3].query.filters.model, value)
  view:set_query({ view = "events" })
  deliver(calls[4], page({ { kind = "options", data = { model = value } } }))
  MiniTest.expect.equality(text(view):find('**Data:** ```{"model":"' .. value .. '"}```', 1, true) ~= nil, true)
end

T["turn inspection shows human confirmation and evidence"] = function()
  local view, calls = open()
  view:set_query({ view = "turns", filters = { attribution = "human" } })
  deliver(
    calls[2],
    page({
      {
        id = "imported",
        agent = "sample",
        acp_session_id = "session",
        options = {},
        attribution = { source = "human", confirmer = "reviewer", reference = "review-123", batch_id = "batch" },
      },
    })
  )
  MiniTest.expect.equality(text(view):find('"reviewer"', 1, true) ~= nil, true)
  MiniTest.expect.equality(text(view):find('"review-123"', 1, true) ~= nil, true)
  view:enter(1)
  deliver(calls[3], page())
  MiniTest.expect.equality(text(view):find("**Attribution:**", 1, true) ~= nil, true)
  MiniTest.expect.equality(text(view):find('"batch"', 1, true) ~= nil, true)
end

T["previous-page key reverses a pending next-page read"] = function()
  local view, calls = open()
  view:set_query({ view = "turns", filters = { agent = "codex" }, limit = 1 })
  deliver(calls[2], page({}, 1))

  nvim.api.nvim_feedkeys("np", "mx!", false)
  MiniTest.expect.equality(#calls, 4)
  MiniTest.expect.equality(calls[3].query.offset, 1)
  MiniTest.expect.equality(calls[3].cancelled, true)
  MiniTest.expect.equality(calls[4].query.offset, 0)
  MiniTest.expect.equality(calls[4].query.filters, { agent = "codex" })
  deliver(calls[4], page({}, 1))
  local current = text(view)
  deliver(calls[3], nil, { code = "storage", message = "late next page" })
  MiniTest.expect.equality(text(view), current)

  nvim.api.nvim_feedkeys("p", "mx!", false)
  MiniTest.expect.equality(#calls, 4)
end

T["paging and back navigation select a returned turn for Enter"] = function()
  local view, calls = open()
  view:set_query({ view = "turns", limit = 1 })
  local first = { id = "first-turn", agent = "codex", acp_session_id = "session" }
  local second = { id = "second-turn", agent = "codex", acp_session_id = "session" }
  deliver(calls[2], page({ first }, 1))
  for index, line in ipairs(nvim.api.nvim_buf_get_lines(view.buffer, 0, -1, false)) do
    if line:find('"first-turn"', 1, true) then
      nvim.api.nvim_win_set_cursor(0, { index, 0 })
      break
    end
  end

  nvim.api.nvim_feedkeys("n", "mx!", false)
  deliver(calls[3], page({ second }))
  MiniTest.expect.equality(nvim.api.nvim_get_current_line():find('"second-turn"', 1, true) ~= nil, true)
  nvim.api.nvim_feedkeys(nvim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx!", false)
  MiniTest.expect.equality(calls[4].query.turn_id, "second-turn")
  deliver(calls[4], page())

  nvim.api.nvim_feedkeys(nvim.api.nvim_replace_termcodes("<BS>", true, false, true), "mx!", false)
  deliver(calls[5], page({ second }))
  MiniTest.expect.equality(nvim.api.nvim_get_current_line():find('"second-turn"', 1, true) ~= nil, true)
  nvim.api.nvim_feedkeys("p", "mx!", false)
  deliver(calls[6], page({ first }, 1))
  MiniTest.expect.equality(nvim.api.nvim_get_current_line():find('"first-turn"', 1, true) ~= nil, true)
end

T["completed results do not move focus or cursor in another buffer"] = function()
  local view, calls = open()
  local other = nvim.api.nvim_create_buf(false, true)
  local other_window = nvim.api.nvim_open_win(other, true, { split = "right" })
  MiniTest.finally(function()
    if nvim.api.nvim_win_is_valid(other_window) and #nvim.api.nvim_list_wins() > 1 then
      nvim.api.nvim_win_close(other_window, true)
    end
    if nvim.api.nvim_buf_is_valid(other) then
      nvim.api.nvim_buf_delete(other, { force = true })
    end
  end)
  nvim.api.nvim_buf_set_lines(other, 0, -1, false, { "other buffer", "keep cursor here" })
  nvim.api.nvim_win_set_cursor(0, { 2, 3 })
  deliver(calls[1], page({ { dimensions = { agent = "codex" } } }))
  MiniTest.expect.equality(view.disposed, false)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), other)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 2, 3 })
end

T["q returns to the unlisted entry buffer and ignores late reads"] = function()
  -- ChatBuffer is unlisted with bufhidden=hide; deletion fallback skips it.
  local origin = nvim.api.nvim_create_buf(false, true)
  nvim.bo[origin].bufhidden = "hide"
  nvim.api.nvim_buf_set_lines(origin, 0, -1, false, { "chat", "keep cursor here" })
  nvim.api.nvim_set_current_buf(origin)
  nvim.api.nvim_win_set_cursor(0, { 2, 3 })
  MiniTest.finally(function()
    if nvim.api.nvim_buf_is_valid(origin) then
      nvim.api.nvim_buf_delete(origin, { force = true })
    end
  end)
  local view, calls = open()
  deliver(calls[1], page())
  view:refresh()
  nvim.api.nvim_feedkeys("q", "mx!", false)
  MiniTest.expect.equality(view.disposed, true)
  MiniTest.expect.equality(calls[2].cancelled, true)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), origin)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 2, 3 })
  deliver(calls[2], page())
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), origin)
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 2, 3 })
end

T["disposal leaves another active window alone"] = function()
  local origin = nvim.api.nvim_get_current_buf()
  local view, calls = open()
  local other = nvim.api.nvim_create_buf(false, true)
  local other_window = nvim.api.nvim_open_win(other, true, { split = "right" })
  MiniTest.finally(function()
    if nvim.api.nvim_win_is_valid(other_window) and #nvim.api.nvim_list_wins() > 1 then
      nvim.api.nvim_win_close(other_window, true)
    end
    if nvim.api.nvim_buf_is_valid(other) then
      nvim.api.nvim_buf_delete(other, { force = true })
    end
  end)
  nvim.api.nvim_buf_set_lines(other, 0, -1, false, { "other buffer", "keep cursor" })
  nvim.api.nvim_win_set_cursor(0, { 2, 1 })
  view:dispose()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(view.buffer), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(origin), true)
  MiniTest.expect.equality(nvim.api.nvim_get_current_win(), other_window)
  MiniTest.expect.equality(nvim.api.nvim_get_current_buf(), other)
  deliver(calls[1], page())
  MiniTest.expect.equality(nvim.api.nvim_win_get_cursor(0), { 2, 1 })
end

T["closing does not revive a deleted entry buffer"] = function()
  local origin = nvim.api.nvim_create_buf(false, true)
  nvim.bo[origin].bufhidden = "hide"
  nvim.api.nvim_set_current_buf(origin)
  local view = open()
  nvim.api.nvim_buf_delete(origin, { force = true })
  view:dispose()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(origin), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(view.buffer), false)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(nvim.api.nvim_get_current_buf()), true)
end

T["group and turn navigation preserve query and show starting state and source"] = function()
  local view, calls = open()
  local row = {
    dimensions = { agent = "codex", model = "astra" },
    bucket_start = "2026-09-07T00:00:00Z",
    bucket_end = "2026-09-08T00:00:00Z",
    summary = { turns = 1, outcomes = {}, tokens = {}, costs = {} },
  }
  deliver(calls[1], page({ row }))
  view:enter(1)
  MiniTest.expect.equality(calls[2].query.view, "turns")
  MiniTest.expect.equality(calls[2].query.filters.model, "astra")
  MiniTest.expect.equality(calls[2].query.until_time, row.bucket_end)
  local turn = {
    id = "turn",
    agent = "codex",
    acp_session_id = "session",
    provider = "OpenAI",
    model = "astra",
    options = { enabled = false },
    prepared_at = row.bucket_start,
    mixed = true,
    summary = row.summary,
  }
  deliver(calls[2], page({ turn }))
  view:enter(1)
  MiniTest.expect.equality(calls[3].query.turn_id, "turn")
  deliver(
    calls[3],
    page({
      {
        kind = "options",
        observed_at = row.bucket_start,
        sequence = 1,
        data = {
          source = "response",
          request = { id = 7, option = "model", value = "terra" },
          previous_options = { model = "astra" },
          options = { model = "terra" },
        },
      },
    })
  )
  MiniTest.expect.equality(text(view):find("Starting options", 1, true) ~= nil, true)
  MiniTest.expect.equality(text(view):find("response", 1, true) ~= nil, true)
  MiniTest.expect.equality(text(view):find('"enabled":false', 1, true) ~= nil, true)
  view:back()
  MiniTest.expect.equality(calls[4].query.view, "turns")
  view:back()
  MiniTest.expect.equality(calls[5].query.view, nil)
end

T["empty errors retry and wipe invalidate queued delivery"] = function()
  local view, calls = open()
  local empty = page()
  empty.total, empty.summary.turns = 0, 0
  deliver(calls[1], empty)
  MiniTest.expect.equality(text(view):find("No matching history", 1, true) ~= nil, true)
  view:refresh()
  deliver(calls[2], nil, { code = "invalid", message = "invalid usage query" })
  MiniTest.expect.equality(text(view):find("invalid usage query", 1, true) ~= nil, true)
  view:refresh()
  local buffer = view.buffer
  nvim.api.nvim_buf_delete(buffer, { force = true })
  MiniTest.expect.equality(calls[3].cancelled, true)
  deliver(calls[3], page())
  MiniTest.expect.equality(view.disposed, true)
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
end

T["bucket drilldown keeps fractional range limits and dimension keys apply typed values"] = function()
  local view, calls = open()
  view:set_query({ from = "2026-09-07T00:00:00.500Z", until_time = "2026-09-07T00:00:00.900Z", bucket = "hour" })
  deliver(
    calls[2],
    page({ { dimensions = {}, bucket_start = "2026-09-07T00:00:00Z", bucket_end = "2026-09-07T01:00:00Z" } })
  )
  view:enter(1)
  MiniTest.expect.equality(calls[3].query.from, "2026-09-07T00:00:00.500Z")
  MiniTest.expect.equality(calls[3].query.until_time, "2026-09-07T00:00:00.900Z")
  deliver(calls[3], page())
  nvim.api.nvim_feedkeys("d", "mx!", false)
  MiniTest.expect.equality(calls[4].query.view, "dimensions")
  deliver(calls[4], page({ { dimension = "option:enabled", value = false } }))
  view:enter(1)
  MiniTest.expect.equality(calls[5].query.filters["option:enabled"], false)
  deliver(calls[5], page())
  nvim.api.nvim_feedkeys("b", "mx!", false)
  MiniTest.expect.equality(calls[6].query.bucket, "day")
end

T["command opens history with no Agent configuration and re-registration disposes it"] = function()
  local previous_state = nvim.env.XDG_STATE_HOME
  local state = nvim.fn.tempname()
  nvim.env.XDG_STATE_HOME = state
  MiniTest.finally(function()
    nvim.env.XDG_STATE_HOME = previous_state
    nvim.fn.delete(state, "rf")
  end)
  local Command = require("louiselm.ui.chat.command")
  Command.register()
  MiniTest.expect.equality(nvim.api.nvim_get_commands({ builtin = false }).LouiselmUsage ~= nil, true)
  nvim.api.nvim_cmd({ cmd = "LouiselmUsage" }, {})
  local buffer = nvim.api.nvim_get_current_buf()
  MiniTest.finally(function()
    Command.register()
  end)
  assert(nvim.wait(1000, function()
    return table.concat(nvim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n"):find("No matching history", 1, true)
      ~= nil
  end, 1))
  Command.register()
  MiniTest.expect.equality(nvim.api.nvim_buf_is_valid(buffer), false)
end
return T
