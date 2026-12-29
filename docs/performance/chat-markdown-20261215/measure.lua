-- Isolated chat renderer experiment. See README.md for the bounded command.
---@diagnostic disable-next-line: undefined-global -- Neovim runtime.
local nvim = vim
local api = nvim.api
nvim.opt.rtp:prepend(nvim.fn.getcwd())
local Buffer = require("louiselm.ui.chat.buffer")

local mode = arg[1]
local modes = {
  natural = true,
  literal = true,
  root_gc = true,
  plain = true,
  root = true,
  parse = true,
  highlight = true,
  tables = true,
  full = true,
  replies = true,
}
assert(modes[mode], "unknown control")
local cycles = assert(tonumber(arg[2]))
local turns = assert(tonumber(arg[3]))
local automatic = mode == "natural" or mode == "literal"
local full = mode == "full" or automatic
local function ms()
  return nvim.uv.hrtime() / 1e6
end
local function sample()
  local data = { lua_kib = math.floor(collectgarbage("count")) }
  for _, line in ipairs(nvim.fn.readfile("/proc/self/smaps_rollup")) do
    local name, kib = line:match("^(%w+_?%w*):%s+(%d+)")
    if name == "Pss_Anon" then
      data.anon_kib = tonumber(kib)
    end
    if name == "Pss_File" then
      data.file_kib = tonumber(kib)
    end
    if name == "SwapPss" then
      data.swap_kib = tonumber(kib)
    end
  end
  assert(data.anon_kib and data.file_kib and data.swap_kib == 0, "missing or swapped sample")
  assert(data.anon_kib < 2100000, "stop below the process address space limit")
  return data
end

-- Keep the same full transcript in every control. The second viewport is
-- blank except in the reply projection. It uses the real highlighter and
-- table renderer without private LanguageTree methods.
local function run(cycle)
  local out = { mode = mode, cycle = cycle, turns = turns, empty = sample() }
  local state = { id = "test", agent = "mock", status = "ready", config_options = {} }
  local owner, buffer_error = Buffer.new(state, {
    markdown_highlighting = full,
    on_prompt_edit = function() end,
    prompt_prefix = function()
      return ""
    end,
    on_enter = function() end,
    submit = function() end,
  })
  assert(owner, buffer_error)
  local main = api.nvim_get_current_win()
  owner:show(main, false)
  local buf = owner.buffer
  local shadow = api.nvim_create_buf(false, true)
  local other = api.nvim_open_win(shadow, false, { split = "above", win = main })
  local target = mode == "replies" and shadow or buf
  if mode == "highlight" or mode == "replies" then
    nvim.treesitter.start(target, "markdown")
  end
  local tables
  if mode == "tables" or mode == "replies" then
    tables = require("louiselm.ui.chat.tables").new(target, function()
      return api.nvim_buf_line_count(target)
    end)
  end
  local parser
  local changes = 0
  if mode ~= "plain" then
    parser = assert(nvim.treesitter.get_parser(target, "markdown"))
    parser:register_cbs({
      on_changedtree = function()
        changes = changes + 1
      end,
    })
  end
  local function event(kind, data)
    owner:render({ type = kind, session_id = state.id, data = data }, true)
    if mode == "replies" and kind == "chunk" then
      local last = api.nvim_buf_line_count(shadow) - 1
      local col = #api.nvim_buf_get_lines(shadow, last, last + 1, false)[1]
      api.nvim_buf_set_text(shadow, last, col, last, col, nvim.split(data.text, "\n", { plain = true }))
    end
  end

  local function flush()
    local rows = api.nvim_buf_line_count(buf)
    api.nvim_win_set_cursor(main, { rows, 0 })
    if mode == "replies" then
      api.nvim_win_set_cursor(other, { api.nvim_buf_line_count(shadow), 0 })
    end
    -- Make parse coverage explicit. Redraw alone can race the table
    -- renderer's scheduled root parse during a burst of synthetic input.
    if parser and not automatic then
      if mode == "root" or mode == "root_gc" or mode == "tables" then
        parser:parse()
      else
        local last = api.nvim_buf_line_count(target)
        parser:parse({ math.max(0, last - api.nvim_win_get_height(main)), last })
      end
      assert(parser:is_valid(true))
    end
    nvim.cmd("redraw")
    nvim.wait(1)
  end
  local function mark()
    local report = sample()
    report.changes = changes
    report.bytes = api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf))
    return report
  end

  local sample = "call(123,456,{foo=333,bar=25})"
  local function tool(i)
    local id = "tool-" .. i
    event("tool_call_finished", { toolCallId = id, status = "completed", title = string.rep(sample, 230) .. i })
    event("tool_call_started", { toolCallId = id })
    if mode == "literal" then
      -- This synthetic pair always updates the row directly above the prompt.
      -- Include the extra edit in the cost. Never change the real renderer.
      local row = api.nvim_buf_line_count(buf) - 2
      if not nvim.startswith(api.nvim_buf_get_lines(buf, row, row + 1, false)[1], "    ") then
        api.nvim_buf_set_text(buf, row, 0, row, 0, { "    " })
      end
    end
  end
  local prose = "**Result** from the synthetic workspace.\n\n"
  local code = "~~~lua\nlocal count = 42\n~~~\n\n"
  local grid = "| key | value |\n| --- | ---: |\n| size | 42 |\n\n"
  local function answer(i, live)
    for _, text in ipairs({ prose, code, i % 5 == 0 and grid or "Checked the output.\n\n" }) do
      event("chunk", { text = text })
      if live then
        flush()
      end
    end
    owner:finish_turn()
  end

  local start = ms()
  for i = 1, 40 do
    event("user_chunk", { text = "Inspect sample " .. i })
    for j = 1, 20 do
      tool((i - 1) * 20 + j)
    end
    answer(i, false)
    if i % 10 == 0 then
      flush()
    end
  end
  out.replay = mark()
  out.replay.ms = math.floor(ms() - start)
  local rows = api.nvim_buf_line_count(buf)
  local function digest()
    return nvim.fn.sha256(table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  end
  local before = digest()
  start = ms()
  for i = 1, 16 do
    state.status = i % 2 == 1 and "running" or "ready"
    owner:header(state)
    flush()
  end
  out.headers = mark()
  out.headers.ms = math.floor(ms() - start)
  assert(rows == api.nvim_buf_line_count(buf) and before == digest(), "header updates changed the transcript")

  local times = {}
  out.stream = {}
  start = ms()
  for i = 1, turns do
    local t = ms()
    state.status = "running"
    owner:header(state)
    event("user_chunk", { text = "Continue " .. i })
    tool(800 + i * 2 - 1)
    tool(800 + i * 2)
    flush()
    answer(i, true)
    state.status = "ready"
    owner:header(state)
    flush()
    -- Diagnostic only. Test whether Lua collection affects native tree reuse.
    if mode == "root_gc" and i % 2 == 0 then
      collectgarbage("collect")
    end
    times[i] = math.floor(ms() - t + 0.5)
    if i % 5 == 0 or i == turns then
      out.stream[#out.stream + 1] = mark()
    end
  end
  out.stream_ms = math.floor(ms() - start)
  table.sort(times)
  out.p95_ms = times[math.ceil(#times * 0.95)]
  out.max_ms = times[#times]
  out.digest = digest()
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local count, indented = 0, 0
  for i, line in ipairs(lines) do
    if line:find(sample, 1, true) then
      count = count + 1
      if nvim.startswith(line, "    ") then
        indented = indented + 1
        lines[i] = line:sub(5)
      end
    end
  end
  assert(count == 800 + 2 * turns, "missing tool rows")
  if indented > 0 or mode == "literal" then
    assert(full and indented == count, "inconsistent tool indentation")
    out.normalized_digest = nvim.fn.sha256(table.concat(lines, "\n"))
    local tree = assert(parser):parse()[1]
    local query = nvim.treesitter.query.parse("markdown", "(indented_code_block) @literal")
    local blocks = 0
    for _ in query:iter_captures(tree:root(), buf, 0, -1) do
      blocks = blocks + 1
    end
    assert(blocks == 40 + turns, "missing literal code blocks: " .. blocks)
    out.blocks = blocks
  end
  out.parsed_bytes = parser and api.nvim_buf_get_offset(target, api.nvim_buf_line_count(target)) or 0
  out.children = parser and nvim.tbl_count(parser:children()) or 0
  local ns = api.nvim_get_namespaces()["louiselm.chat.tables"]
  out.table_marks = ns and #api.nvim_buf_get_extmarks(target, ns, 0, -1, {}) or 0
  if full or mode == "tables" or mode == "replies" then
    assert(out.table_marks == (8 + math.floor(turns / 5)) * 3, "missing table decorations: " .. out.table_marks)
  else
    assert(out.table_marks == 0)
  end
  if parser then
    assert(changes > 0, "parser inactive")
  end
  if mode == "highlight" or mode == "parse" or full or mode == "replies" then
    assert(out.children > 0, "no injected languages")
  end
  if tables then
    tables:dispose()
  end
  api.nvim_win_close(other, true)
  api.nvim_buf_delete(shadow, { force = true })
  owner:dispose()
  assert(not api.nvim_buf_is_valid(buf) and not api.nvim_buf_is_valid(shadow))
  return out
end

for cycle = 1, cycles do
  local report = run(cycle)
  nvim.wait(50)
  report.disposed = sample()
  print(nvim.json.encode(report))
end
